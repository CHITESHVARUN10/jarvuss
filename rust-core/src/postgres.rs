//! A bounded libpq session for the serial stats queue and connection checks.
use libloading::Library;
use std::{
    ffi::{c_char, c_int, c_void, CStr, CString},
    path::PathBuf,
    ptr::{null, NonNull},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

type Handle = *mut c_void;
type Result<T> = std::result::Result<T, String>;

macro_rules! api {
    ($($field:ident: $symbol:literal => $ty:ty),+ $(,)?) => {
        struct Api {
            _library: Library,
            $($field: $ty,)+
        }
        impl Api {
            fn load() -> Result<Self> {
                // Match the installed PostgreSQL client. Load only fixed
                // locations, independent of connection or account settings.
                let mut paths = Vec::new();
                for prefix in ["/opt/homebrew", "/usr/local"] {
                    paths.push(PathBuf::from(format!("{prefix}/opt/libpq/lib/libpq.5.dylib")));
                    paths.push(PathBuf::from(format!("{prefix}/lib/libpq.5.dylib")));
                    for version in (14..=19).rev() {
                        paths.push(PathBuf::from(format!(
                            "{prefix}/opt/postgresql@{version}/lib/postgresql/libpq.5.dylib"
                        )));
                    }
                }
                let lib = paths.iter().filter(|p| p.is_file())
                    .find_map(|p| unsafe { Library::new(p).ok() })
                    .ok_or("PostgreSQL client library unavailable. Install PostgreSQL or libpq.")?;
                unsafe {
                    Ok(Self {
                        $($field: *lib.get(concat!($symbol, "\0").as_bytes())
                            .map_err(|_| "Unsupported PostgreSQL client library")?,)+
                        _library: lib,
                    })
                }
            }
        }
    }
}
api! {
    connect: "PQconnectdbParams" => unsafe extern "C" fn(*const *const c_char, *const *const c_char, c_int) -> Handle,
    status: "PQstatus" => unsafe extern "C" fn(Handle) -> c_int,
    error: "PQerrorMessage" => unsafe extern "C" fn(Handle) -> *const c_char,
    finish: "PQfinish" => unsafe extern "C" fn(Handle),
    nonblocking: "PQsetnonblocking" => unsafe extern "C" fn(Handle, c_int) -> c_int,
    socket: "PQsocket" => unsafe extern "C" fn(Handle) -> c_int,
    send: "PQsendQuery" => unsafe extern "C" fn(Handle, *const c_char) -> c_int,
    send_params: "PQsendQueryParams" => unsafe extern "C" fn(Handle, *const c_char, c_int, *const u32,
        *const *const c_char, *const c_int, *const c_int, c_int) -> c_int,
    flush: "PQflush" => unsafe extern "C" fn(Handle) -> c_int,
    consume: "PQconsumeInput" => unsafe extern "C" fn(Handle) -> c_int,
    busy: "PQisBusy" => unsafe extern "C" fn(Handle) -> c_int,
    result: "PQgetResult" => unsafe extern "C" fn(Handle) -> Handle,
    result_status: "PQresultStatus" => unsafe extern "C" fn(Handle) -> c_int,
    result_error: "PQresultErrorField" => unsafe extern "C" fn(Handle, c_int) -> *const c_char,
    tuples: "PQntuples" => unsafe extern "C" fn(Handle) -> c_int,
    fields: "PQnfields" => unsafe extern "C" fn(Handle) -> c_int,
    value: "PQgetvalue" => unsafe extern "C" fn(Handle, c_int, c_int) -> *const c_char,
    is_null: "PQgetisnull" => unsafe extern "C" fn(Handle, c_int, c_int) -> c_int,
    clear: "PQclear" => unsafe extern "C" fn(Handle),
}
fn client() -> Result<&'static Api> {
    static API: OnceLock<Api> = OnceLock::new();
    if let Some(api) = API.get() { return Ok(api); }
    let api = Api::load()?;
    Ok(API.get_or_init(|| api))
}

struct Connection {
    api: &'static Api,
    handle: NonNull<c_void>,
}
// Every use of PGconn requires exclusive access. The session's mutex
// serializes use even if callers move the handle between queue threads.
unsafe impl Send for Connection {}
impl Drop for Connection {
    fn drop(&mut self) { unsafe { (self.api.finish)(self.handle.as_ptr()) } }
}

impl Connection {
    fn connect(config: &PostgresSession) -> Result<Self> {
        let api = client()?;
        let options = std::env::var("PGOPTIONS").unwrap_or_default();
        let options = format!("{options} -c statement_timeout=8000 -c standard_conforming_strings=on");
        let pairs = [("host", config.host.as_str()), ("port", &config.port),
            ("dbname", &config.database), ("user", &config.user), ("password", &config.password),
            ("options", &options), ("connect_timeout", "5"), ("client_encoding", "UTF8")];
        let keys: Vec<_> = pairs.iter().map(|(k, _)| CString::new(*k).expect("static libpq key")).collect();
        let values: Vec<_> = pairs.iter().map(|(_, v)| CString::new(*v))
            .collect::<std::result::Result<_, _>>().map_err(|_| "Invalid PostgreSQL configuration")?;
        let keys: Vec<_> = keys.iter().map(|v| v.as_ptr()).chain([null()]).collect();
        let values: Vec<_> = values.iter().map(|v| v.as_ptr()).chain([null()]).collect();
        let handle = unsafe { (api.connect)(keys.as_ptr(), values.as_ptr(), 0) };
        let connection = Self { api, handle: NonNull::new(handle).ok_or("PostgreSQL connection unavailable")? };
        if unsafe { (api.status)(handle) } != 0 || unsafe { (api.nonblocking)(handle, 1) } != 0 {
            let description = unsafe { CStr::from_ptr((api.error)(handle)) }.to_string_lossy();
            // Diagnostics reach setup UI/logs. Never echo connection secrets.
            let description = if config.password.is_empty() { description.into_owned() }
                else { description.replace(&config.password, "[redacted]") };
            return Err(description.trim().chars().take(300).collect());
        }
        Ok(connection)
    }

    fn wait(&self, events: libc::c_short, deadline: Instant) -> Result<()> {
        let mut socket = libc::pollfd {
            fd: unsafe { (self.api.socket)(self.handle.as_ptr()) }, events, revents: 0,
        };
        if socket.fd < 0 { return Err("PostgreSQL connection closed".into()); }
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() { return Err("PostgreSQL query timed out".into()); }
            let rc = unsafe { libc::poll(&mut socket, 1, remaining.as_millis().max(1) as c_int) };
            if rc > 0 && socket.revents & events != 0 { return Ok(()); }
            if rc > 0 { return Err("PostgreSQL connection closed".into()); }
            if rc < 0 && std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
                return Err("PostgreSQL connection interrupted".into());
            }
        }
    }

    fn query(&mut self, sql: CString, parameters: Vec<Option<CString>>) -> Result<PostgresQuery> {
        let handle = self.handle.as_ptr();
        let api = self.api;
        let pointers: Vec<_> = parameters.iter()
            .map(|p| p.as_ref().map_or(null(), |s| s.as_ptr())).collect();
        let sent = unsafe {
            if pointers.is_empty() {
                (api.send)(handle, sql.as_ptr())
            } else {
                (api.send_params)(handle, sql.as_ptr(), pointers.len() as c_int, null(), pointers.as_ptr(),
                    null(), null(), 0)
            }
        };
        if sent != 1 { return Err("PostgreSQL could not send the query".into()); }
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            match unsafe { (api.flush)(handle) } {
                0 => break,
                1 => self.wait(libc::POLLOUT, deadline)?,
                _ => return Err("PostgreSQL connection closed while sending the query".into()),
            }
        }
        let mut outcome = PostgresQuery { rows: vec![], error: None };
        loop {
            if unsafe { (api.consume)(handle) } != 1 {
                return Err("PostgreSQL connection closed while reading the query".into());
            }
            if unsafe { (api.busy)(handle) } != 0 {
                self.wait(libc::POLLIN, deadline)?;
                continue;
            }
            let row_set = unsafe { (api.result)(handle) };
            if row_set.is_null() { return Ok(outcome); }
            unsafe {
                match (api.result_status)(row_set) {
                    1 => {}, // PGRES_COMMAND_OK
                    2 => { // PGRES_TUPLES_OK
                        outcome.rows = (0..(api.tuples)(row_set)).map(|row| {
                            (0..(api.fields)(row_set)).map(|col| {
                                ((api.is_null)(row_set, row, col) == 0).then(|| {
                                    CStr::from_ptr((api.value)(row_set, row, col)).to_string_lossy().into_owned()
                                })
                            }).collect()
                        }).collect();
                    }
                    _ => {
                        let code = (api.result_error)(row_set, b'C' as c_int);
                        let state = if code.is_null() { "unknown".into() } else { CStr::from_ptr(code).to_string_lossy() };
                        outcome.error = Some(format!("PostgreSQL rejected the query ({state})"));
                    }
                }
                (api.clear)(row_set);
            }
        }
    }
}

#[derive(uniffi::Record)]
pub struct PostgresQuery {
    pub rows: Vec<Vec<Option<String>>>,
    pub error: Option<String>,
}

#[derive(uniffi::Object)]
pub struct PostgresSession {
    host: String,
    port: String,
    database: String,
    user: String,
    password: String,
    connection: Mutex<Option<Connection>>,
}

#[uniffi::export]
impl PostgresSession {
    #[uniffi::constructor]
    pub fn new(host: String, port: String, database: String, user: String, password: String) -> Self {
        Self { host, port, database, user, password, connection: Mutex::new(None) }
    }

    pub fn upsert_usage_batches(&self, payload: String) -> PostgresQuery {
        self.query(crate::stats::UPSERT_USAGE_BATCHES.into(), vec![Some(payload)])
    }

    pub fn query(&self, sql: String, bindings: Vec<Option<String>>) -> PostgresQuery {
        let run = || {
            let sql = CString::new(sql).map_err(|_| "Invalid SQL text")?;
            let bindings = bindings.into_iter().map(|v| v.map(CString::new).transpose())
                .collect::<std::result::Result<Vec<_>, _>>().map_err(|_| "Invalid SQL parameter")?;
            let mut connection = self.connection.lock().map_err(|_| "PostgreSQL session unavailable")?;
            if connection.as_ref().is_some_and(|c| unsafe { (c.api.status)(c.handle.as_ptr()) != 0 }) {
                *connection = None;
            }
            if connection.is_none() { *connection = Some(Connection::connect(self)?); }
            let result = connection.as_mut().expect("connected").query(sql, bindings);
            // A lost response may follow a committed write. Drop the
            // connection and let the caller decide whether to retry.
            if result.is_err() { *connection = None; }
            result
        };
        run().unwrap_or_else(|error| PostgresQuery { rows: vec![], error: Some(error) })
    }
}

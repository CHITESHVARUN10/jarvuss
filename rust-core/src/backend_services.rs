//! Database connection services. Spotify is controlled entirely by macOS.
use crate::backend_config::{Config, Credentials};
use rand::Rng;
use serde_json::{json, Value};
use std::collections::HashMap;
#[derive(Debug)]
pub struct ApiError { pub status: u16, pub detail: String }
impl ApiError { pub fn new(status: u16, detail: impl Into<String>) -> Self { Self { status, detail: detail.into() } } }
impl From<String> for ApiError { fn from(v: String) -> Self { Self::new(500, v) } }
type Result<T> = std::result::Result<T, ApiError>;
fn text<'a>(v: &'a HashMap<String, String>, key: &str) -> &'a str { v.get(key).map(String::as_str).unwrap_or("") }
fn value(v: &Value, key: &str) -> String { v[key].as_str().unwrap_or("").to_string() }
pub fn random_token() -> String { let bytes: [u8; 32] = rand::rng().random(); bytes.iter().map(|b| format!("{b:02x}")).collect() }
pub struct Services<C: Credentials> { pub config: Config<C> }
impl<C: Credentials> Services<C> {
    pub fn new(config: Config<C>) -> Self { Self { config } }
    pub fn postgres_status(&self) -> Result<Value> {
        let v = self.config.load(&["PGPASSWORD"])?;
        let missing: Vec<_> = ["PGHOST", "PGPORT", "PGDATABASE", "PGUSER"]
            .into_iter()
            .filter(|k| text(&v, k).trim().is_empty())
            .collect();
        Ok(
            json!({"status":"ok","configured":missing.is_empty(),"host":text(&v,"PGHOST").trim(),"port":if text(&v,"PGPORT").trim().is_empty(){"5432"}else{text(&v,"PGPORT").trim()},"database":text(&v,"PGDATABASE").trim(),"user":text(&v,"PGUSER").trim(),"password_present":!text(&v,"PGPASSWORD").is_empty(),"missing":missing}),
        )
    }
    pub fn postgres_save(&self, payload: &Value) -> Result<Value> {
        let mut updates = HashMap::new();
        for (key, field) in [
            ("PGHOST", "host"),
            ("PGPORT", "port"),
            ("PGDATABASE", "database"),
            ("PGUSER", "user"),
        ] {
            let mut v = value(payload, field).trim().to_owned();
            if key == "PGPORT" && v.is_empty() {
                v = "5432".into();
            }
            if v.is_empty() {
                return Err(ApiError::new(400, "host, database and user are required"));
            }
            updates.insert(key.into(), v);
        }
        let password = value(payload, "password");
        if !password.is_empty() {
            updates.insert("PGPASSWORD".into(), password);
        }
        self.config.save(updates)?;
        Ok(json!({"status":"ok","message":"Postgres credentials saved."}))
    }
    pub fn postgres_test(&self, payload: &Value) -> Result<Value> {
        let v = self.config.load(&["PGPASSWORD"])?;
        let missing: Vec<_> = ["PGHOST", "PGPORT", "PGDATABASE", "PGUSER"]
            .into_iter()
            .filter(|k| text(&v, k).trim().is_empty())
            .collect();
        if !missing.is_empty() {
            return Err(ApiError::new(
                400,
                format!("missing: {}", missing.join(", ")),
            ));
        }
        let password = value(payload, "password");
        let session = crate::postgres::PostgresSession::new(
            text(&v, "PGHOST").trim().to_owned(), text(&v, "PGPORT").trim().to_owned(),
            text(&v, "PGDATABASE").trim().to_owned(), text(&v, "PGUSER").trim().to_owned(),
            if password.is_empty() { text(&v, "PGPASSWORD").to_owned() } else { password },
        );
        let result = session.query("SELECT 1".into(), vec![]);
        if let Some(detail) = result.error { return Err(ApiError::new(500, detail)); }
        if result.rows != [vec![Some("1".into())]] { return Err(ApiError::new(500, "SELECT 1 returned no value")); }
        Ok(json!({"status":"ok","message":"Connection OK — SELECT 1 returned 1."}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend_config::tests::FakeCredentials;
    fn service(dir: &std::path::Path) -> Services<FakeCredentials> { Services::new(Config { directory: dir.to_owned(), credentials: FakeCredentials::default(), defaults: HashMap::new() }) }
    #[test]
    fn postgres_save_retains_blank_password_and_reports_presence() {
        let dir = tempfile::tempdir().unwrap();
        let s = service(dir.path());
        let mut v =
            json!({"host":" localhost ","database":"test","user":"test","password":"synthetic"});
        s.postgres_save(&v).unwrap();
        v["password"] = json!("");
        s.postgres_save(&v).unwrap();
        let status = s.postgres_status().unwrap();
        assert_eq!(status["port"], "5432");
        assert_eq!(status["configured"], true);
        assert_eq!(status["password_present"], true);
        assert!(!status.to_string().contains("synthetic"));
    }
}

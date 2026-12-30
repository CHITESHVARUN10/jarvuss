from __future__ import annotations

import os
from pathlib import Path
from typing import Any, Dict

import logging

from fastapi import FastAPI, HTTPException
from fastapi.responses import JSONResponse
from runtime_config import RuntimeConfig, data_directory, read_env
from local_auth import HEADER, authorized, create_token

BASE_DIR = Path(__file__).resolve().parent
PROJECT_ROOT = BASE_DIR.parent
_runtime_config = RuntimeConfig()


def _repo_env_file() -> Path:
    override = os.environ.get("JARVIS_ENV_FILE")
    if override:
        return Path(override).expanduser()
    return PROJECT_ROOT / ".env"


ENV_FILE = _repo_env_file()

import sys
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

app = FastAPI(title="Jarvis Helper Service", version="2.1.0")
logger = logging.getLogger("uvicorn.error.jarvis")
app.state.auth_token = None


@app.on_event("startup")
def initialize_local_auth():
    app.state.auth_token = create_token(data_directory())


@app.middleware("http")
async def require_local_auth(request, call_next):
    if not authorized(app.state.auth_token, request.headers.get(HEADER)):
        return JSONResponse(status_code=401, content={"detail": "Local authentication required"})
    return await call_next(request)



# Learned intent parser (t5-small int8 ONNX) — lazy-loaded on first request;
# missing model degrades to 503 and the app falls back to the rule router.
from intent_router_model import router as intent_router  # noqa: E402

app.include_router(intent_router)

def _load_env_values(secret_keys=None) -> dict[str, str]:
    defaults = {**read_env(BASE_DIR / ".env"), **read_env(_repo_env_file()), **os.environ}
    return _runtime_config.load(defaults) if secret_keys is None else _runtime_config.load(defaults, secret_keys=secret_keys)


def _persist_env_updates(updates: dict[str, str]) -> None:
    # Kept as a compatibility wrapper; never writes or executes .env files.
    try:
        _runtime_config.save(updates)
    except Exception as error:
        raise HTTPException(status_code=500, detail=f"Could not save connection settings: {error}") from error


# ──────────────────────────────────────────────────────────────────────
# Endpoints
# ──────────────────────────────────────────────────────────────────────

@app.get("/health")
def health() -> dict[str, Any]:
    return {"status": "ok", "api_version": 4,
            "credential_owner_pid": int(os.environ.get("JARVIS_CREDENTIAL_OWNER_PID", "0"))}


def _postgres_values() -> dict[str, str]:
    env = _load_env_values({"PGPASSWORD"})
    return {key: (str(env.get(key, "") or "") if key == "PGPASSWORD"
                  else str(env.get(key, "") or "").strip()) for key in _PG_ALL_KEYS}


def _postgres_missing(values: dict[str, str]) -> list[str]:
    return [key for key in _PG_REQUIRED_KEYS if not values.get(key)]


@app.get("/postgres/status")
def postgres_status() -> Dict[str, Any]:
    values = _postgres_values()
    missing = _postgres_missing(values)
    return {
        "status": "ok",
        "configured": not missing,
        "host": values["PGHOST"],
        "port": values["PGPORT"] or "5432",
        "database": values["PGDATABASE"],
        "user": values["PGUSER"],
        "password_present": bool(values["PGPASSWORD"]),
        "missing": missing,
    }


@app.post("/postgres/credentials")
def postgres_save_credentials(payload: Dict[str, Any]) -> Dict[str, Any]:
    host = str(payload.get("host", "") or "").strip()
    port = str(payload.get("port", "") or "").strip() or "5432"
    database = str(payload.get("database", "") or "").strip()
    user = str(payload.get("user", "") or "").strip()
    password = str(payload.get("password", "") or "")
    if not host or not database or not user:
        raise HTTPException(
            status_code=400, detail="host, database and user are required"
        )
    updates = {
        "PGHOST": host,
        "PGPORT": port,
        "PGDATABASE": database,
        "PGUSER": user,
    }
    if password:
        updates["PGPASSWORD"] = password
    _persist_env_updates(updates)
    return {"status": "ok", "message": "Postgres credentials saved."}


@app.post("/postgres/test")
def postgres_test(payload: Dict[str, Any]) -> Dict[str, Any]:
    import shutil
    import subprocess

    values = _postgres_values()
    override_password = str(payload.get("password", "") or "")
    missing = _postgres_missing(values)
    if missing:
        raise HTTPException(
            status_code=400, detail=f"missing: {', '.join(missing)}"
        )
    candidates = ["/opt/homebrew/bin/psql", "/opt/homebrew/opt/postgresql@18/bin/psql",
                  "/usr/local/bin/psql", "/usr/local/opt/postgresql@18/bin/psql", "/usr/bin/psql"]
    psql = shutil.which("psql") or next((path for path in candidates if os.access(path, os.X_OK)), candidates[-1])
    env = dict(os.environ)
    env["PGPASSWORD"] = override_password or values["PGPASSWORD"]
    env["PGCONNECT_TIMEOUT"] = "5"
    env["PGOPTIONS"] = (env.get("PGOPTIONS", "") + " -c statement_timeout=8000")
    try:
        proc = subprocess.run(
            [psql, "-h", values["PGHOST"], "-p", values["PGPORT"] or "5432",
             "-d", values["PGDATABASE"], "-U", values["PGUSER"],
             "-X", "-w", "-v", "ON_ERROR_STOP=1", "-tAc", "SELECT 1"],
            capture_output=True, text=True, timeout=10, env=env,
        )
    except subprocess.TimeoutExpired:
        raise HTTPException(status_code=500, detail="connection timed out after 10s")
    except OSError as exc:
        raise HTTPException(status_code=500, detail=f"could not run psql: {exc}")
    if proc.returncode != 0 or proc.stdout.strip() != "1":
        detail = (proc.stderr or proc.stdout).strip()[:300] or "connection refused"
        raise HTTPException(status_code=500, detail=detail)
    return {"status": "ok", "message": "Connection OK — SELECT 1 returned 1."}


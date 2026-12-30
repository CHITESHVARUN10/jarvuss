from __future__ import annotations

import os
from pathlib import Path
from typing import Any

import logging

from fastapi import FastAPI
from fastapi.responses import JSONResponse
from runtime_config import data_directory
from local_auth import HEADER, authorized, create_token

BASE_DIR = Path(__file__).resolve().parent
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


# ──────────────────────────────────────────────────────────────────────
# Endpoints
# ──────────────────────────────────────────────────────────────────────

@app.get("/health")
def health() -> dict[str, Any]:
    return {"status": "ok", "api_version": 5,
            "owner_pid": int(os.environ.get("JARVIS_OWNER_PID", "0"))}

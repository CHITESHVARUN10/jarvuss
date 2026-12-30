# Jarvis local services and Python reference

The packaged app uses `JarvisBackend`, the native Rust helper, to share the command
model with developer tools. The app itself runs that model in-process. Native Spotify
playback, SQLite history and macOS adapters live in Swift. The app requires macOS 26.0
or later.

`helper_service.py` remains a development reference for differential tests and optional legacy Web API playback endpoints. These Python
endpoints are not included in the native app bundle. App-facing lookup routes
are implemented by Rust; the app never uses Web API playback writes.

See [migration, compatibility and benchmark evidence](../docs/native-runtime-migration.md).

## Run the development reference

From the repository root:

```zsh
python3 -m venv backend/venv
backend/venv/bin/pip install -r backend/requirements.txt
backend/venv/bin/python -m uvicorn helper_service:app --app-dir backend --host 127.0.0.1 --port 8000
```

Use `scripts/package_jarvis_app.zsh` to build and provision the packaged app.
Its build-time environment lives outside the signed
bundle; it never installs a venv in Application Support at app startup.

Jarvis keeps its files in `~/Library/Application Support/Jarvis`
(`JARVIS_DATA_DIR` overrides). The health handshake identifies the owning app
process, so helpers left behind by a previous session are restarted.

The intent parser falls back explicitly
when its token limit is exceeded; it does not execute a truncated request.

Lightweight regression tests require no speech models:

```zsh
python3 -m venv /tmp/jarvis-tests
/tmp/jarvis-tests/bin/pip install -r backend/requirements-test.txt
/tmp/jarvis-tests/bin/python -B -m unittest discover -s backend/tests -v
```

See the [user guide](../docs/user-guide.md) for the endpoint list.

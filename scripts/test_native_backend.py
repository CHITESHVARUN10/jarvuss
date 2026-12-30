#!/usr/bin/env python3
"""Isolated native-helper integration tests. Uses temporary settings, synthetic
credentials and an ephemeral loopback port. Never touches user connections,
Keychain, Spotify, PostgreSQL, or the installed/running app.
"""
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
RUNTIME_ASSETS = Path(os.environ.get("JARVIS_NATIVE_TEST_RUNTIME", ROOT / ".build/native-runtime"))


class NativeBackendTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="jarvis-native-test-")
        cls.root = Path(cls.tmp.name)
        cls.data = cls.root / "data"
        cls.data.mkdir()
        cls.backend = cls.root / "backend"
        cls.backend.mkdir()
        for path in (ROOT / "backend").glob("*.py"):
            shutil.copy2(path, cls.backend / path.name)
        native = cls.root / "native"
        native.mkdir()
        (native / "libonnxruntime.1.31.0.dylib").symlink_to(RUNTIME_ASSETS / "libonnxruntime.1.31.0.dylib")
        cls.secrets = {}

        class Broker(socketserver.StreamRequestHandler):
            def handle(self):
                request = json.loads(self.rfile.readline(65537))
                if request.get("token") != "synthetic-broker-token":
                    self.wfile.write(b'{"ok":false}\n')
                    return
                if request["operation"] == "get":
                    result = {"ok": True, "values": {key: cls.secrets.get(key) for key in request["keys"]}}
                else:
                    cls.secrets.update(request["values"])
                    result = {"ok": True}
                self.wfile.write(json.dumps(result).encode() + b"\n")

        cls.broker = socketserver.ThreadingUnixStreamServer(str(cls.root / "broker.sock"), Broker)
        cls.broker_thread = threading.Thread(target=cls.broker.serve_forever, daemon=True)
        cls.broker_thread.start()
        env = {"PATH": os.environ["PATH"], "HOME": str(Path.home()),
               "JARVIS_DATA_DIR": str(cls.data), "JARVIS_BACKEND_PORT": "0",
               "JARVIS_CREDENTIAL_SOCKET": str(cls.root / "broker.sock"),
               "JARVIS_CREDENTIAL_TOKEN": "synthetic-broker-token"}
        cls.log = (cls.root / "helper.log").open("w+")
        cls.process = subprocess.Popen([str(ROOT / "rust-core/target/release/jarvis-backend"),
                                        "--backend-dir", str(cls.backend)], env=env,
                                       stdout=cls.log, stderr=cls.log)
        deadline = time.monotonic() + 15
        cls.port = None
        while time.monotonic() < deadline:
            cls.log.flush()
            match = re.search(r"ready port=(\d+)", (cls.root / "helper.log").read_text())
            if match:
                cls.port = int(match[1])
                break
            if cls.process.poll() is not None:
                raise RuntimeError("Isolated native helper exited")
            time.sleep(0.02)
        if cls.port is None:
            raise RuntimeError("Isolated native helper did not start")
        cls.token = (cls.data / "backend_auth.token").read_text()

    @classmethod
    def tearDownClass(cls):
        cls.process.send_signal(signal.SIGTERM)
        cls.process.wait(timeout=10)
        cls.log.close()
        cls.broker.shutdown()
        cls.broker.server_close()
        cls.tmp.cleanup()

    def request(self, method, path, payload=None, authenticated=True, content_type="application/json"):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        headers = {"Content-Type": content_type}
        if authenticated:
            headers["X-Jarvis-Token"] = self.token
        body = payload if isinstance(payload, bytes) or payload is None else json.dumps(payload)
        connection.request(method, path, body, headers)
        response = connection.getresponse()
        status, body = response.status, response.read()
        connection.close()
        return status, json.loads(body or b"null")

    def test_unauthenticated_requests_cannot_read_or_mutate(self):
        for method, path in [("GET", "/health"), ("GET", "/spotify/token"),
                             ("POST", "/postgres/credentials"), ("POST", "/parse_intent")]:
            self.assertEqual(self.request(method, path, {}, False)[0], 401)

    def test_health_runs_without_python_worker(self):
        status, result = self.request("GET", "/health")
        self.assertEqual(status, 200)
        self.assertEqual(result["runtime"], "rust")
        self.assertEqual(result["api_version"], 4)

    def test_postgres_contract_preserves_password(self):
        values = dict(host="localhost", port="", database="synthetic", user="example", password="fake-password")
        self.assertEqual(self.request("POST", "/postgres/credentials", values)[0], 200)
        values["password"] = ""
        self.assertEqual(self.request("POST", "/postgres/credentials", values)[0], 200)
        status, result = self.request("GET", "/postgres/status")
        self.assertEqual(status, 200)
        self.assertEqual(result["port"], "5432")
        self.assertTrue(result["password_present"])
        self.assertTrue(result["configured"])
        self.assertNotIn("fake-password", json.dumps(result))
        self.assertNotIn("fake-password", (self.data / "connection_settings.json").read_text())

    def test_removed_spotify_api_has_no_routes_or_unauthenticated_callbacks(self):
        for path in ["/spotify/status", "/spotify/token", "/spotify/connect-url", "/spotify/native-target", "/spotify/callback", "/callback"]:
            self.assertEqual(self.request("GET", path)[0], 404)
            self.assertEqual(self.request("GET", path, authenticated=False)[0], 401)
        self.assertEqual(self.request("POST", "/spotify/credentials", {"client_id": "unused"})[0], 404)
        self.assertEqual(self.request("POST", "/spotify/play", {})[0], 404)

    def test_removed_voice_api_has_no_routes(self):
        self.assertEqual(self.request("GET", "/stats")[0], 404)
        for path in ["/enroll", "/verify", "/reset", "/voice/warmup"]:
            self.assertEqual(self.request("POST", path, {})[0], 404)
        self.assertFalse((self.data / "embeddings.npy").exists())


if __name__ == "__main__":
    unittest.main()

"""Loopback HTTP fixture only. It never contacts an Artifactory instance."""
import base64
import collections
import hashlib
import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

SCRIPT = Path(__file__).with_name("pro.sh").resolve()
PASS = 'local-test password with "quotes" and \\backslash'
AUTH = "Basic " + base64.b64encode(f"admin:{PASS}".encode()).decode()
ROOT = "/artifactory/"
REPO = "myapp-local"
PACKAGE_DIR = f"{REPO}/myapp/"


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def send(self, code, payload=b""):
        if isinstance(payload, dict):
            payload = json.dumps(payload).encode()
        self.send_response(code)
        self.end_headers()
        if payload:
            self.wfile.write(payload)

    def is_auth(self):
        if self.headers.get("Authorization") == AUTH:
            return True
        self.send(401)
        return False

    def do_GET(self):
        if not self.is_auth():
            return
        path = self.path.removeprefix(ROOT)
        if path == f"api/storage/{PACKAGE_DIR}":
            names = set(k.removeprefix(PACKAGE_DIR).split("/")[0] for k in self.server.store)
            return self.send(200, {"children": [{"uri": f"/{n}", "folder": True} for n in names]})
        if path.startswith("api/storage/"):
            payload = self.server.store.get(path.removeprefix("api/storage/"))
            if payload is None:
                return self.send(404)
            return self.send(200, {"checksums": {"sha256": hashlib.sha256(payload).hexdigest()}})
        payload = self.server.store.get(path)
        if payload is None:
            return self.send(404)
        return self.send(200, payload)

    def do_PUT(self):
        if not self.is_auth():
            return
        path = self.path.removeprefix(ROOT)
        payload = self.rfile.read(int(self.headers["Content-Length"]))
        if hashlib.sha256(payload).hexdigest() != self.headers.get("X-Checksum-Sha256"):
            return self.send(400)
        self.server.store[path] = payload
        self.send(201)

    def do_DELETE(self):
        self.server.deletes += 1
        self.send(403)


class Smoke(unittest.TestCase):
    def test_pipeline_and_retention_on_fixture(self):
        with tempfile.TemporaryDirectory() as work, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            app = Path(work) / "myapp"
            app.mkdir()
            (app / "main.py").write_text("print('hello')\n")
            server.store = {}
            server.deletes = 0
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            env = os.environ | dict(
                ART_URL=f"http://127.0.0.1:{server.server_port}/artifactory",
                ART_USER="admin",
                ART_PASSWORD=PASS,
                ART_APP_DIR=str(app),
                ART_NO_PROMPT="1",
            )
            for key in ["ART_STATE_DIR", "ART_DEPLOY_DIR"]:
                env.pop(key, None)

            def run(*args, expected=0, **overrides):
                result = subprocess.run(
                    ["bash", str(SCRIPT), *args],
                    capture_output=True, text=True, cwd=work, env=env | overrides, timeout=15,
                )
                combined = result.stdout + result.stderr
                self.assertEqual(result.returncode, expected, combined)
                self.assertNotIn(PASS, combined)
                return combined

            try:
                for v in ("1.0.2", "1.0.9", "1.0.10"):
                    run("prepare", v)
                    self.assertIn("HTTP 201", run("pipeline", v))
                    self.assertEqual((Path(work) / "deploy/VERSION").read_text().strip(), v)
                retention = run("retention")
                self.assertIn("К удалению:\n1.0.2\nОстанутся:\n1.0.9\n1.0.10", retention)
                self.assertEqual(server.deletes, 0)
                self.assertIn("HTTP 401", run("publish", "1.0.2", expected=1, ART_PASSWORD="deliberately-wrong"))
                self.assertIn("не подготовлена", run("pipeline", "9.9.9", expected=1))
                self.assertEqual(len(server.store), 3)
            finally:
                server.shutdown()
                thread.join()


if __name__ == "__main__":
    unittest.main()

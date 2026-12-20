"""Run in the FlareSolverr image stage with FLARESOLVERR_LAUNCHER set.

FLARESOLVERR_SMOKE=1 additionally exercises the real browser against local HTML.
No external indexer or challenge-solving endpoint is contacted.
"""

import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request

import psutil


LAUNCHER = os.environ.get("FLARESOLVERR_LAUNCHER", "docker/flaresolverr-launcher.py")


class LauncherTest(unittest.TestCase):
    def check_shutdown(self, mode):
        with tempfile.TemporaryDirectory() as directory:
            pidfile = Path(directory) / "pids.json"
            service = """
import json, os, subprocess, sys, time
child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(300)'],
                         start_new_session=True)
with open(sys.argv[1], 'w') as out:
    json.dump([os.getpid(), child.pid], out)
time.sleep(0.5 if sys.argv[2] == 'exit' else 300)
sys.exit(7)
"""
            runner = "import runpy, sys; sys.exit(runpy.run_path(sys.argv[1])['run'](sys.argv[2:]))"
            proc = subprocess.Popen(
                [sys.executable, "-c", runner, LAUNCHER, sys.executable, "-c",
                 service, str(pidfile), mode],
                stdin=subprocess.PIPE,
            )
            try:
                deadline = time.monotonic() + 10
                while not pidfile.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue(pidfile.exists(), "service did not start")
                pids = json.loads(pidfile.read_text())
                if mode == "eof":
                    proc.stdin.close()
                elif mode == "stop":
                    proc.stdin.write(b"stop\n")
                    proc.stdin.flush()
                elif mode == "signal":
                    proc.terminate()
                self.assertEqual(proc.wait(timeout=10), 7 if mode == "exit" else 0)
                self.assertFalse(any(psutil.pid_exists(pid) for pid in pids), pids)
            finally:
                if not proc.stdin.closed:
                    proc.stdin.close()
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=10)

    def test_port_closed(self):
        self.check_shutdown("eof")

    def test_explicit_stop(self):
        self.check_shutdown("stop")

    def test_launcher_terminated(self):
        self.check_shutdown("signal")

    def test_service_crash_reaps_detached_child(self):
        self.check_shutdown("exit")

    @unittest.skipUnless(os.environ.get("FLARESOLVERR_SMOKE") == "1", "browser smoke opt-in")
    def test_real_browser_as_unprivileged_user(self):
        class Page(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"<html><body>mydia-browser-smoke</body></html>")

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        proc = subprocess.Popen(
            [LAUNCHER], stdin=subprocess.PIPE,
            env={**os.environ, "PORT": "18191"}, user=1000, group=1000,
        )
        children = []
        try:
            deadline = time.monotonic() + 60
            while time.monotonic() < deadline:
                self.assertIsNone(proc.poll(), "FlareSolverr failed during browser startup")
                try:
                    with urllib.request.urlopen("http://127.0.0.1:18191/health", timeout=1):
                        break
                except OSError:
                    time.sleep(0.2)
            else:
                self.fail("FlareSolverr did not become ready")

            listeners = psutil.net_connections(kind="tcp")
            self.assertTrue(any(c.laddr == ("127.0.0.1", 18191) for c in listeners))
            self.assertFalse(any(c.laddr == ("0.0.0.0", 18191) for c in listeners))
            payload = json.dumps({
                "cmd": "request.get", "url": f"http://127.0.0.1:{server.server_port}",
                "maxTimeout": 30000,
            }).encode()
            request = urllib.request.Request(
                "http://127.0.0.1:18191/v1", data=payload,
                headers={"Content-Type": "application/json"},
            )
            with urllib.request.urlopen(request, timeout=40) as response:
                body = json.load(response)
            self.assertEqual(body["status"], "ok")
            self.assertIn("mydia-browser-smoke", body["solution"]["response"])
            children = psutil.Process(proc.pid).children(recursive=True)
        finally:
            proc.stdin.close()
            proc.wait(timeout=10)
            server.shutdown()
            server.server_close()
        self.assertFalse(any(child.is_running() for child in children))


if __name__ == "__main__":
    unittest.main()

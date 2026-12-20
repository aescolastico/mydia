#!/opt/flaresolverr/venv/bin/python3
"""Keep the browser tree tied to the BEAM Port's stdin lifetime."""

import ctypes
import os
import select
import signal
import subprocess
import sys
import tempfile

import psutil


def stop_children():
    # Linux subreaping also catches Chromium processes that detach themselves
    # from the service's process group or outlive their immediate parent.
    children = psutil.Process().children(recursive=True)
    for child in reversed(children):
        try:
            child.terminate()
        except psutil.NoSuchProcess:
            pass
    _, alive = psutil.wait_procs(children, timeout=2)
    for child in alive:
        try:
            child.kill()
        except psutil.NoSuchProcess:
            pass
    psutil.wait_procs(alive, timeout=2)
    # Reap adopted grandchildren too, so repeated enable/disable never leaks
    # zombies into a container whose PID 1 is the BEAM.
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
            if pid == 0:
                break
        except ChildProcessError:
            break


def run(command):
    if sys.platform == "linux":
        if ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "Could not enable child subreaping")

    def shutdown(_signum, _frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)

    with tempfile.TemporaryDirectory(prefix="mydia-flaresolverr-") as home:
        env = dict(os.environ)
        env.update(
            HOME=home,
            HOST="127.0.0.1",
            LOG_LEVEL="warning",
            LOG_HTML="false",
            HEADLESS="true",
            PROMETHEUS_ENABLED="false",
        )
        try:
            child = subprocess.Popen(
                command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                env=env,
                start_new_session=True,
            )
            while child.poll() is None:
                if select.select([sys.stdin], [], [], 0.2)[0]:
                    # Either an explicit stop or EOF when the Port/BEAM dies.
                    return 0
            return child.returncode
        finally:
            stop_children()


if __name__ == "__main__":
    sys.exit(run([sys.executable, "-u", "/opt/flaresolverr/src/flaresolverr.py"]))

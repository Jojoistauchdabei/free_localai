"""Exercise FLINT router queue saturation with a controllable mock node.

Run from the repository root with ``python3 tool/test_flint_queue.py``.
Only the Dart router and Python standard library are required.
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import threading
import time
import urllib.error
import urllib.request


ROOT = Path(__file__).resolve().parents[1]


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_for(predicate, description, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except (OSError, urllib.error.URLError):
            pass
        time.sleep(0.025)
    raise TimeoutError(f"Timed out waiting for {description}")


class MockNode(BaseHTTPRequestHandler):
    gate = None
    started = None
    calls = 0
    calls_lock = threading.Lock()

    def log_message(self, *_args):
        pass

    def do_GET(self):
        if self.path != "/health":
            self.send_error(404)
            return
        body = json.dumps({"status": "ok", "loaded": True}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        self.rfile.read(length)
        with self.calls_lock:
            type(self).calls += 1
            call = type(self).calls
        if call == 1:
            self.started.set()
            if not self.gate.wait(10):
                self.send_error(504, "Test gate timed out")
                return
        body = json.dumps({"call": call, "ok": True}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def get_json(url):
    with urllib.request.urlopen(url, timeout=3) as response:
        return response.status, json.load(response)


def send_job(url, name):
    request = urllib.request.Request(
        url,
        data=json.dumps({"test": name}).encode(),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        return response.status, json.load(response)


def main():
    MockNode.gate = threading.Event()
    MockNode.started = threading.Event()
    MockNode.calls = 0
    backend = ThreadingHTTPServer(("127.0.0.1", 0), MockNode)
    backend_thread = threading.Thread(target=backend.serve_forever, daemon=True)
    backend_thread.start()

    router_port = free_port()
    router_url = f"http://127.0.0.1:{router_port}"
    router = subprocess.Popen(
        ["dart", "flint_router.dart"],
        cwd=ROOT,
        env={
            **os.environ,
            "FLINT_NODES": f"http://127.0.0.1:{backend.server_port}",
            "FLINT_ROUTER_HOST": "127.0.0.1",
            "FLINT_ROUTER_PORT": str(router_port),
            "FLINT_QUEUE_SIZE": "1",
            "FLINT_QUEUE_SECONDS": "10",
        },
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    first_result = []
    second_result = []
    errors = []

    def submit(result):
        try:
            result.append(send_job(router_url + "/v1/test", "work"))
        except Exception as error:  # surfaced in the main thread below
            errors.append(error)

    try:
        wait_for(lambda: get_json(router_url + "/health")[1]["nodes_up"] == 1,
                 "mock node registration")

        first = threading.Thread(target=submit, args=(first_result,))
        first.start()
        wait_for(MockNode.started.is_set, "first request to reach mock node")

        second = threading.Thread(target=submit, args=(second_result,))
        second.start()
        wait_for(lambda: get_json(router_url + "/health")[1]["queued"] == 1,
                 "second request to occupy the one slot")

        try:
            send_job(router_url + "/v1/test", "overflow")
            raise AssertionError("Over-limit request unexpectedly succeeded")
        except urllib.error.HTTPError as error:
            assert error.code == 429, f"Expected 429, got {error.code}"
            payload = json.load(error)
            assert payload["error"] == "Inference queue full", payload

        MockNode.gate.set()
        first.join(timeout=10)
        second.join(timeout=10)
        assert not first.is_alive() and not second.is_alive(), "Jobs did not finish"
        assert not errors, f"Request failed: {errors}"
        assert len(first_result) == len(second_result) == 1
        assert all(status == 200 for status, _ in first_result + second_result)
        assert MockNode.calls == 2, f"Overflow reached mock node ({MockNode.calls} calls)"

        _, health = get_json(router_url + "/health")
        assert health["queued"] == 0, health
        assert health["nodes"][0]["successes"] == 2, health
        print("PASS queue limit=1: one active + one queued; overflow rejected with 429")
    finally:
        MockNode.gate.set()
        router.terminate()
        try:
            router.wait(timeout=3)
        except subprocess.TimeoutExpired:
            router.kill()
            router.wait()
        backend.shutdown()
        backend.server_close()
        backend_thread.join(timeout=2)
        if router.returncode not in (0, -15):
            stderr = router.stderr.read() if router.stderr else ""
            if stderr:
                print(stderr)


if __name__ == "__main__":
    main()

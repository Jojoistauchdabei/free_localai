"""Deterministic router failover test using two in-process mock replicas."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import threading
import time
import unittest
import urllib.error
import urllib.request


ROOT = Path(__file__).resolve().parents[1]


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class MockReplica(BaseHTTPRequestHandler):
    fail_inference = False
    status = 503
    requests = 0

    def log_message(self, *_args):
        pass

    def do_GET(self):
        if self.path != "/health":
            self.send_error(404)
            return
        data = json.dumps({"status": "ok", "loaded": True}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        type(self).requests += 1
        length = int(self.headers.get("Content-Length", "0"))
        self.rfile.read(length)
        if type(self).fail_inference:
            self.send_response(type(self).status)
            data = b'{"error":"mock replica unavailable"}'
        else:
            self.send_response(200)
            data = b'{"id":"mock","choices":[{"message":{"role":"assistant","content":"ok"}}]}'
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class RouterFailoverTest(unittest.TestCase):
    def setUp(self):
        self.servers = []
        self.threads = []
        for failing in (True, False):
            handler = type("ReplicaHandler", (MockReplica,),
                           {"fail_inference": failing, "requests": 0})
            server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
            server.daemon_threads = True
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            self.servers.append(server)
            self.threads.append(thread)

        self.router_port = free_port()
        nodes = ",".join(f"http://127.0.0.1:{s.server_port}" for s in self.servers)
        self.router = subprocess.Popen(
            ["dart", "flint_router.dart"], cwd=ROOT,
            env={**os.environ, "FLINT_NODES": nodes,
                 "FLINT_ROUTER_HOST": "127.0.0.1",
                 "FLINT_ROUTER_PORT": str(self.router_port)},
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )
        self.base = f"http://127.0.0.1:{self.router_port}"
        self.wait_ready()

    def tearDown(self):
        if hasattr(self, "router"):
            self.router.terminate()
            try:
                self.router.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.router.kill()
                self.router.wait()
            if self.router.stderr:
                self.router.stderr.close()
        for server in self.servers:
            server.shutdown()
            server.server_close()
        for thread in self.threads:
            thread.join(timeout=1)

    def wait_ready(self):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if self.router.poll() is not None:
                error = self.router.stderr.read().decode(errors="replace")
                self.fail(f"router exited during startup: {error}")
            try:
                with urllib.request.urlopen(self.base + "/health", timeout=0.3) as response:
                    state = json.load(response)
                if state["nodes_up"] == 2:
                    return
            except (OSError, ValueError):
                time.sleep(0.02)
        self.fail("router did not report both mock replicas ready")

    def test_chat_retries_second_replica_after_first_returns_5xx(self):
        body = json.dumps({"model": "mock", "messages": [
            {"role": "user", "content": "fail over"}
        ]}).encode()
        request = urllib.request.Request(
            self.base + "/v1/chat/completions", data=body,
            headers={"Content-Type": "application/json"}, method="POST")
        with urllib.request.urlopen(request, timeout=3) as response:
            result = json.load(response)
            headers = response.headers

        self.assertEqual(result["choices"][0]["message"]["content"], "ok")
        self.assertEqual(headers["x-flint-node"], "1")
        self.assertEqual(headers["x-flint-attempts"], "2")
        self.assertEqual(self.servers[0].RequestHandlerClass.requests, 1)
        self.assertEqual(self.servers[1].RequestHandlerClass.requests, 1)

    def test_node_timeout_is_final(self):
        self.servers[0].RequestHandlerClass.status = 504
        request = urllib.request.Request(
            self.base + "/v1/chat/completions", data=b"{}", method="POST")
        with self.assertRaises(urllib.error.HTTPError) as raised:
            urllib.request.urlopen(request, timeout=3)
        with raised.exception as error:
            self.assertEqual(error.code, 504)
        self.assertEqual(self.servers[1].RequestHandlerClass.requests, 0,
                         "another node would need just as long")


if __name__ == "__main__":
    unittest.main(verbosity=2)

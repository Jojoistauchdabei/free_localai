"""Exercise the compiled Flint CLI. Optional FLINT_BRIDGE enables HTTP smoke tests."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
from threading import Thread
import time
import urllib.error
import urllib.request

binary = str(Path(sys.argv[1]).resolve())
env = {k: v for k, v in os.environ.items() if not k.startswith("FLINT_")}


def run(*args, expected=0, **extra):
    result = subprocess.run([binary, *args], env={**env, **extra}, capture_output=True,
                            timeout=10, text=True)
    assert result.returncode == expected, (args, result.stderr, result.stdout)
    return result.stdout


class Ready(BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == "/health"
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"status":"ok","loaded":true}')


with HTTPServer(("127.0.0.1", 0), Ready) as server:
    thread = Thread(target=server.handle_request, daemon=True)
    thread.start()
    assert json.loads(run("status", "--port", str(server.server_port)))["loaded"]
    thread.join(timeout=3)

assert "FLINT_N_CTX" in run("--help")
for invalid in [["--model", "file", "--port", "0"], ["--unknown"], ["serve"],
                ["--model=x", "--cluster=bad:70000"], ["--model=x", "--require-cluster"],
                ["--model=x", "--host=0.0.0.0"], ["--model=x", "--local-weight=NaN"]]:
    run(*invalid, expected=64)
run("--model=x", expected=64, FLINT_N_CTX="broken")
with tempfile.TemporaryDirectory() as tmp:
    model = Path(tmp) / "smoke.gguf"
    model.write_bytes(b"bad")
    run("check", "--model", str(model), expected=64)
    if "FLINT_BRIDGE" not in os.environ:
        print("CLI validation passed. Set FLINT_BRIDGE for HTTP tests.")
        sys.exit(0)
    # No weights are loaded. A bound, non-listening port keeps the required
    # RPC worker unavailable, so the real bridge stays in the recovery state.
    model.write_bytes(b"GGUF")
    key = Path(tmp) / "key"
    key.write_text("test-only-token\n")
    flags = ["--model", str(model), "--bridge", os.environ["FLINT_BRIDGE"],
             "--api-key-file", str(key), "--ctx=512"]
    assert "OK" in run("check", *flags, FLINT_N_CTX="bad")
    with socket.socket() as worker:
        worker.bind(("127.0.0.1", 0))
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = str(listener.getsockname()[1])
        process = subprocess.Popen([binary, "serve", *flags, "--port", port,
                                    "--cluster", f"127.0.0.1:{worker.getsockname()[1]}",
                                    "--require-cluster"], env=env, stdout=subprocess.PIPE, text=True)
        try:
            for _ in range(100):
                assert process.poll() is None
                health = run("status", "--port", port, expected=1)
                if health:
                    break
                time.sleep(.05)
            assert json.loads(health) == {"status": "recovering", "loaded": False}
            for path, code, auth, data in [("models", 401, False, None),
                                           ("models", 200, True, None),
                                           ("chat/completions", 400, True, b"{"),
                                           ("chat/completions", 413, True, b"x" * (8*1024*1024+1))]:
                headers = {"Authorization": "Bearer test-only-token"} if auth else {}
                req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/{path}", data, headers)
                try:
                    response = urllib.request.urlopen(req, timeout=5)
                except urllib.error.HTTPError as error:
                    response = error
                with response:
                    assert response.status == code, response.status
                    if code == 200:
                        assert json.load(response)["data"][0]["id"] == "smoke"
        finally:
            process.terminate()
            process.wait(timeout=5)
            assert "test-only-token" not in process.stdout.read()
print("Flint CLI and HTTP checks passed")

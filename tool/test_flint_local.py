"""Run two CPU replicas and a temporary loopback router using a local GGUF."""
import concurrent.futures
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time
import urllib.request

processes = []


def start(*args, **env):
    process = subprocess.Popen(args, env={**os.environ, **env},
                               cwd=Path(__file__).resolve().parents[1])
    processes.append(process)
    return process


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def url(number):
    return f"http://127.0.0.1:{number}"


def ready(number, process):
    for _ in range(600):
        if process.poll() is not None:
            raise RuntimeError(
                f"Process exited before http://127.0.0.1:{number}/health became ready "
                f"(exit {process.returncode}): {' '.join(map(str, process.args))}"
            )
        try:
            with urllib.request.urlopen(url(number) + "/health", timeout=1) as r:
                if json.load(r)["status"] == "ok":
                    return
        except OSError:
            pass
        time.sleep(.1)
    raise TimeoutError(
        f"Timed out waiting for http://127.0.0.1:{number}/health; "
        f"process still running: {' '.join(map(str, process.args))}"
    )


def agent(role):
    body = dict(model="local", stream=True, max_tokens=60, temperature=0,
                messages=[dict(role="system", content=role),
                          dict(role="user", content="Give one test for a local inference queue.")])
    request = urllib.request.Request(url(router) + "/v1/chat/completions",
                                     json.dumps(body).encode(), {"Content-Type": "application/json"})
    try:
        response = urllib.request.urlopen(request, timeout=90)
    except Exception as exc:
        raise RuntimeError(f"Inference request failed for role {role!r}: {exc}") from exc
    with response as r:
        text = ""
        first_content_at = None
        completed_at = None
        started_at = time.monotonic()
        for line in r:
            if line.strip() == b"data: [DONE]":
                completed_at = time.monotonic()
                break
            if line.startswith(b"data: "):
                try:
                    delta = json.loads(line[6:])["choices"][0]["delta"].get("content") or ""
                except (ValueError, KeyError, IndexError, TypeError) as exc:
                    raise AssertionError(f"Malformed SSE data for role {role!r}: {line!r}") from exc
                if delta and first_content_at is None:
                    first_content_at = time.monotonic()
                text += delta
        else:
            raise AssertionError(f"SSE stream ended without data: [DONE] for role {role!r}")
        if first_content_at is None:
            raise AssertionError(f"SSE stream completed without any content for role {role!r}")
        if first_content_at >= completed_at:
            raise AssertionError(f"No content arrived before stream completion for role {role!r}")
        if not text.strip():
            raise AssertionError(f"Inference returned only whitespace for role {role!r}")
        try:
            node = int(r.headers["x-flint-node"])
            attempts = int(r.headers["x-flint-attempts"])
        except (KeyError, ValueError) as exc:
            raise AssertionError(f"Missing or invalid Flint routing headers for role {role!r}") from exc
        print(role, node, f"first token {first_content_at - started_at:.2f}s", text[:120])
        return node, attempts


if __name__ == "__main__":
    server, model = map(os.path.abspath, sys.argv[1:])
    router = port()
    replicas = []
    addresses = []
    try:
        for _ in range(2):
            number = port()
            p = start(server, "-m", model, "--host", "127.0.0.1", "--port", str(number),
                      "-ngl", "0", "-t", "3", "-c", "2048", "-np", "1", "--alias", "local")
            ready(number, p)
            replicas.append(p)
            addresses.append(url(number))
        service = start("dart", "flint_router.dart", FLINT_NODES=",".join(addresses),
                        FLINT_ROUTER_PORT=str(router), FLINT_ROUTER_HOST="127.0.0.1")
        ready(router, service)
        with concurrent.futures.ThreadPoolExecutor(3) as pool:
            jobs = [pool.submit(agent, role) for role in
                    ("You test latency.", "You test failures.", "You test fairness.")]
            for _ in range(100):
                with urllib.request.urlopen(url(router) + "/health", timeout=2) as r:
                    health = json.load(r)
                if health["queued"] == 1 and all(n["busy"] for n in health["nodes"]):
                    break
                time.sleep(.01)
            else:
                raise AssertionError(health)
            results = [job.result() for job in jobs]
            assert {node for node, attempts in results} == {0, 1}
        # Pick the next round-robin target from the actual dispatch counts.
        with urllib.request.urlopen(url(router) + "/health") as r:
            counts = [n["successes"] for n in json.load(r)["nodes"]]
        victim = counts.index(1)
        replicas[victim].kill()
        replicas[victim].wait()
        node, attempts = agent("You test recovery.")
        assert node != victim and attempts in (1, 2)
        restored = start(*replicas[victim].args)
        ready(int(addresses[victim].split(":")[-1]), restored)
        for _ in range(80):
            with urllib.request.urlopen(url(router) + "/health", timeout=2) as r:
                if json.load(r)["nodes_up"] == 2:
                    break
            time.sleep(.1)
        else:
            raise AssertionError("Replica failed to rejoin")
        assert agent("You test rejoining.")[0] == victim
        print("PASS parallel, queued, SSE, replica loss and rejoin; attempts", attempts)
    finally:
        for p in reversed(processes):
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()

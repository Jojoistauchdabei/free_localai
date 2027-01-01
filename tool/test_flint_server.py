"""Exercise flint_server.dart over HTTP against a scripted native bridge.

Run from the repository root with ``python3 tool/test_flint_server.py``.
Needs dart and a C compiler. No model and no real engine are used.
"""

import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]

# The last message decides what the fake engine does:
#   "late"  the answer arrives between an empty take and the next state check
#   "hang"  runs until it is stopped, and then ends only 300 ms later
#   other   is echoed
BRIDGE = r"""
#include <stdlib.h>
#include <string.h>
#include <time.h>
static char text[65536];
static int state, load_state, loads, hang, late;
static long stopped_at;
static long now_ms(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
int plm_load_start(const char *m, const char *p, int c, int t, int g, void (*cb)(float)) {
    const char *fail = getenv("FAKE_LOAD_FAILURES");
    load_state = ++loads > (fail ? atoi(fail) : 0) ? 2 : 3;
    return 0;
}
int plm_load_state(void) { return load_state; }
const char *plm_load_error(void) { return "scripted"; }
int plm_context_size(void) { return 512; }
int plm_generate_chat_start(const char **roles, const char **contents, int n, double a,
                            double b, int c, double d, double e, int f, int max_tokens) {
    if (state == 1) return -1;
    const char *last = contents[n - 1];
    hang = !strcmp(last, "hang");
    late = !strcmp(last, "late");
    stopped_at = 0;
    if (!strcmp(last, "max_tokens")) text[0] = '0' + max_tokens % 10, text[1] = 0;
    else strcpy(text, hang || late ? "" : last);
    state = hang || late ? 1 : 2;
    return 0;
}
int plm_generate_state(void) {
    if (hang && state == 1 && stopped_at && now_ms() - stopped_at > 300) state = 2;
    return state;
}
int plm_generate_take(char *out, int cap) {
    int n = (int)strlen(text);
    if (n >= cap) n = cap - 1;
    if (n) {
        memcpy(out, text, n); out[n] = 0;
        memmove(text, text + n, strlen(text + n) + 1);
        return n;
    }
    if (late) { late = 0; strcpy(text, "last piece"); state = 2; return 0; }
    return plm_generate_state() == 1 ? 0 : -1;
}
int plm_generate_tokens(void) { return 3; }
const char *plm_generate_error(void) { return ""; }
void plm_set_quiet(int q) {}
void plm_set_cluster(const char **e, const float *w, int n, float l) {}
void plm_stop(void) { if (!stopped_at) stopped_at = now_ms(); }
void plm_free(void) { load_state = 0; }
int plm_tokens_used(void) { return 5; }
int plm_version(void) { return 3; }
"""


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class FlintServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.tmp.cleanup)
        folder = Path(cls.tmp.name)
        (folder / "bridge.c").write_text(BRIDGE)
        cls.bridge = folder / "libfake.so"
        subprocess.run(["cc", "-shared", "-fPIC", "-o", cls.bridge, folder / "bridge.c"],
                       check=True)
        cls.model = folder / "model.gguf"
        cls.model.write_bytes(b"GGUF")
        cls.url = cls.start(cls)

    def start(self, **extra):
        port = free_port()
        env = {k: v for k, v in os.environ.items() if not k.startswith("FLINT_")}
        process = subprocess.Popen(
            ["dart", "flint_server.dart", "--model", str(self.model), "--bridge",
             str(self.bridge), "--port", str(port)],
            cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            env={**env, "FLINT_GENERATION_SECONDS": "1", "FLINT_RELOAD_SECONDS": "1", **extra})
        cleanup = self.addClassCleanup if isinstance(self, type) else self.addCleanup
        cleanup(lambda: (process.kill(), process.wait()))
        url = f"http://127.0.0.1:{port}"
        for _ in range(600):
            try:
                urllib.request.urlopen(url + "/health", timeout=1).close()
                return url
            except OSError:
                time.sleep(0.05)
        raise TimeoutError("flint_server did not start")

    def ask(self, content, **options):
        body = {"messages": [{"role": "user", "content": content}], **options}
        request = urllib.request.Request(self.url + "/v1/chat/completions",
                                         json.dumps(body).encode())
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                return response.status, response.headers["content-type"], response.read()
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.headers["content-type"], error.read()

    def answer(self, content, **options):
        status, _, body = self.ask(content, **options)
        self.assertEqual(status, 200, body)
        return json.loads(body)["choices"][0]["message"]["content"]

    def test_unicode_json_and_stream(self):
        text = "Grüße — 世界 🦊"
        self.assertEqual(self.answer(text), text)
        status, kind, body = self.ask(text, stream=True)
        self.assertEqual(status, 200)
        self.assertEqual(kind, "text/event-stream; charset=utf-8")
        first = body.decode("utf-8").split("\n\n")[0]
        self.assertEqual(json.loads(first[6:])["choices"][0]["delta"]["content"], text)
        self.assertTrue(body.endswith(b"data: [DONE]\n\n"))

    def test_code_survives_cleanup(self):
        for text in (
            "List<Message> all; Map<Key, Time> m; List<Thread> t;",
            "<details><summary>More</summary><time>12:00</time></details>",
            "let y = a <| b |> c",
            "```xml\n<answer>1</answer>\n<|im_end|>\n```",
            "The marker `<think>` opens a thought.",
            'XML: <answer id="1">x</answer>',
        ):
            self.assertEqual(self.answer(text), text)

    def test_control_marks_are_removed(self):
        for text, expected in (
            ("<think>why</think>42", "42"),
            ("42<|im_end|>", "42"),
            ("<answer>42</answer>", "42"),
            ("42</answer>", "42"),
            ("<|assistant|><think>half a thought", "half a thought"),
        ):
            self.assertEqual(self.answer(text), expected)

    def test_reasoning_only_answers_keep_the_notice(self):
        for text in ("", "<think>never closed", "<think></think>", "<think",
                     "<think>a</think><answer></answer>", "<|im_end|>"):
            self.assertIn("returned no visible answer", self.answer(text), text)

    def test_content_parts_and_token_limit(self):
        parts = [{"type": "text", "text": "one"}, {"type": "text", "text": "two"}]
        self.assertEqual(self.answer(parts), "one\ntwo")
        image = [{"type": "image_url", "image_url": {"url": "data:,"}}]
        status, _, body = self.ask(image)
        self.assertEqual(status, 400)
        self.assertIn(b"image_url", body)
        self.assertEqual(self.answer("max_tokens", max_completion_tokens=7), "7")
        self.assertEqual(self.answer("max_tokens", max_tokens=8), "8")

    def test_last_piece_is_not_lost(self):
        self.assertEqual(self.answer("late"), "last piece")

    def test_timeout_is_an_error_and_frees_the_engine(self):
        status, _, body = self.ask("hang")
        self.assertEqual(status, 504, body)
        self.assertIn(b"timed out after 1 s", body)
        self.assertEqual(self.answer("next"), "next")
        with urllib.request.urlopen(self.url + "/health") as response:
            self.assertEqual(json.load(response)["recoveries"], 1, "only the initial load")

    def test_recovers_from_a_failed_load_without_requests(self):
        url = self.start(FAKE_LOAD_FAILURES="2")
        for _ in range(100):
            with urllib.request.urlopen(url + "/health") as response:
                if json.load(response)["loaded"]:
                    return
            time.sleep(0.1)
        self.fail("The model was never loaded again")


if __name__ == "__main__":
    unittest.main()

# Engine soak report — 2027-01-01

## Setup

Models were read from the internal external-SSD volume mounted at
`/run/media/jonas/3f293501-5960-416b-9343-df6f615bce26`. Each model was run for
300 seconds using a repeating five-prompt mix. OpenCode used a no-tools agent
for the HTTP engines. The llama.cpp checks called the app's Linux FFI engine
from a Flutter test host because the installed desktop app exposes no separate
llama.cpp CLI endpoint.

The recorded pass count means a completed run returned nonempty text. It does
not assert that every answer was factually correct. It also does not establish
that the app is 100% error-free.

## Results

| Engine | Model | Duration | Runs | Nonempty/completed | Findings |
| --- | --- | ---: | ---: | ---: | --- |
| Flint (`flint_server`) | Bonsai-8B-Q1_0 | 300 s | 88 | 88 | Every OpenCode call recovered from one HTTP 503 `busy: another generation is running` retry before returning text. |
| Flint (`flint_server`) | DeepSeek-V4-Pro-Qwen3.5-4B Q2_K | 300 s | 78 | 42 | 36 calls ended with OpenCode exit 1 and empty text. Some nonempty outputs were malformed control/reasoning text. Fail. |
| Tarkh (`quanta_core`) | Inkling-2-Mini-Tarkh-v2 | 300 s | 24 | 24 | No retries or failed calls observed. Health stayed loaded; RSS about 6.8 GiB. |
| Tarkh (`quanta_core`) | Qwen4-35B-A3B-Tarkh-v2-M + PLE | 300 s | 41 | 39 | Two OpenCode calls exited 1 despite producing text. No retry observed. |
| llama.cpp (app Linux FFI bridge) | Bonsai-8B-Q1_0 | 300 s | 1,415 | 1,415 | No empty responses or runtime exceptions; it repeatedly answered “No” to whether 2 is even, so response quality fails. |
| llama.cpp (app Linux FFI bridge) | LFM2.5-1.2B Q4_K_M | 300 s | 3,380 | 3,380 | No empty responses or runtime exceptions; several basic answers were factually wrong, so response quality fails. |

## Engine loading checks

- Flint's installed `flint_server check` accepted Bonsai-8B and DeepSeek-4B.
- Tarkh rejected Bonsai-8B because it is not the Inkling-2 architecture. The
  intended Inkling-2 and Qwen4 Tarkh files both loaded with their required
  metadata/PLE and served requests.
- The app bridge loaded both GGUF models through the external SSD and completed
  the full soak duration.

## Persistent OpenCode session checks

These runs continued one OpenCode session by session ID, so conversation
history grew during each five-minute interval.

| App model | Compaction setup | Duration | Turns | Agent errors/retries | Correctness misses |
| --- | --- | ---: | ---: | ---: | ---: |
| Bonsai-8B-Q1_0 | Same model | 300 s | 235 | 0 / 0 | 2 |
| LFM2.5-1.2B Q4_K_M | Same model | 300 s | 194 | 100 / 0 | 72 |
| LFM2.5-1.2B Q4_K_M | Separate Qwen4-35B-A3B Tarkh model | 300 s | 254 | 0 / 0 | 25 |

## Persistent Flint sessions after server fixes

The updated Flint binary was exercised through OpenCode in one continuing
session per model. The same small prompt mix was used throughout each run.

| Flint model | Server change | Duration | Turns | OpenCode errors / retries | Empty outputs | Fallback notices |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Bonsai-8B-Q1_0 | Bounded generation queue | 300 s | 227 | 0 / 0 | 0 | 0 |
| DeepSeek-V4-Pro-Qwen3.5-4B Q2_K | Queue, before output normalization | 300 s | 86 | 19 / 0 | 19 | 0 |
| DeepSeek-V4-Pro-Qwen3.5-4B Q2_K | Queue + reasoning handling, 64-token cap | 300 s | 131 | 0 / 0 | 0 | 65 |
| DeepSeek-V4-Pro-Qwen3.5-4B Q2_K | Queue + markup handling, 512-token cap | 300 s | 31 | 0 / 0 | 0 | 23 |
| DeepSeek-V4-Pro-Qwen3.5-4B Q2_K | Fresh run of installed Flint build, 512-token cap | 300 s | 31 | 0 / 0 | 0 | 19 incorrect/fallback answers |
| Tarkh Qwen4-35B-A3B + PLE | Persistent session, Qwen compaction | 300 s | 68 | 0 / 0 | 0 | 0 |

Three simultaneous OpenCode requests against Bonsai also completed without
503 retries. For DeepSeek, OpenCode logs identified the prior failure as
`Response remained empty after two continuations`; Flint itself remained
healthy and did not restart. The Q2 model often emits incomplete
reasoning/answer markup. The updated server removes leaked control tags when
possible and returns a clear diagnostic when no visible answer remains. Both
output limits kept the OpenCode session alive. In the 512-token runs, the
model returned wrong answers or a diagnostic on many turns; this is a quality
issue, while OpenCode and the engine process remained alive. A fresh five-minute
run of the installed Flint build completed 31 turns with no OpenCode errors,
retries, or empty API responses; health stayed loaded and the recovery count
did not increase.

Without a separate compaction model, LFM2.5 began failing at turn 95 with
OpenCode `compaction.failed: Compaction summary did not match the required
template`; subsequent turns in that session failed. Setting
`agents.compaction.model` to the Qwen4 Tarkh provider made the same LFM model
continue past compaction. The summary turn took about 37 seconds, then the
session continued through the rest of the five-minute run.

## Status

The app's OpenAI server was updated so overlapping text requests go through
`InferenceService`'s existing generation queue instead of being rejected with
429 whenever another text request is active. Text/image exclusion remains in
place. The regression suite now verifies that overlapping agent requests are
accepted; `flutter test test/openai_server_service_test.dart` passed (35 tests).

Flint now serializes text requests through a bounded 32-request waiting queue
instead of returning `503 busy` for ordinary agent overlap. It also avoids
empty assistant responses when a model emits only reasoning markup.
`dart analyze flint_server.dart` passed, the updated executable compiled, and the
persistent OpenCode runs above passed their runtime stability checks.

OpenCode global configuration selects `tarkh-local/quanta-local` for
compaction. The installed Qwen4-35B-A3B Tarkh engine is running at loopback
port 4173 with a 32k context; its provider limit is set to match. The configured
`privatelm-chat` agent returned `READY`, and `privatelm-agent` completed a read
tool call followed by a response in the continued session. The five-minute LFM
compaction test used this provider and passed without agent errors or retries.
A current-user-config smoke call encountered an unrelated PostHog MCP 401 before
model inference; the local isolated OpenCode config (no remote MCP) reached the
engine and completed normally.
The Qwen service is now managed by the enabled user unit
`privatelm-quanta.service`. It waits for the SSD model and PLE files, runs with
32k context, and restarts on process failure. I verified recovery by killing its
main process: systemd incremented `NRestarts` to 1, reloaded the model, and the
health endpoint returned `status=ok`. An OpenCode smoke request after restart
returned `READY` with `reason=stop`.

`flutter build linux --release` succeeded. The bundle was installed to
`~/.local/opt/privatelm`, including the app-side API queue fix and the updated
`quanta_core`; the updated `flint_server` was installed separately. A rollback
copy of the previous installation is at
`~/.local/share/privatelm-backups/privatelm-2027-01-01`. The targeted
`openai_server_service_test.dart` suite passed (35 tests), and the installed
app binary has no missing shared-library dependencies.

Overall status: **not 100% error-free**. The app/API queue error, Flint busy
rejections, and OpenCode empty-response session abort have mitigations verified
in tests. Small and low-quantized model answer quality remains poor, as shown
by the DeepSeek fallback notices and correctness misses. A follow-up 300-second isolated-call run against the saved backup binary (41 completed, 1 failed) reproduced one OpenCode `output-limit` error. The saved binary hashes equal the installed binary, so this was not an old-versus-new engine comparison. The failing call returned 64 tokens on each of three steps and OpenCode then stopped with `Response still truncated after two output token limit continuations`; the engine process stayed up and the next call succeeded. Replaying the same prompt through the installed 32k-context provider with its configured 1024-token output limit completed with `reason=stop` and no error. This identifies the reproduced failure as a too-small per-call output cap, not a Tarkh crash. The two older exit-1 events may have had the same trigger, but their logs were not captured, so that remains unconfirmed.

## Qwen 4 and DeepSeek V4.1 follow-up

Each completed run used one continuing OpenCode text agent with tools disabled.
Tarkh used the installed loopback service. LocalMaxxer used PrivateLM's
LocalMaxxerEngine from the free_localai-merge checkout in a Flutter test host,
with a temporary SSE adapter and the installed lmx-engine. These runs do not
cover the desktop model picker or tool calls. The original checkout lacked this adapter. The synchronized main branch includes it.

A first Qwen LocalMaxxer harness omitted usage and reached 4,100 tokens in a
4,096-token context after 139 successful turns. The repeat sent native token
counts, set the OpenCode input limit to 3,300, allowed 256 output tokens and
used Tarkh Qwen for compaction. These settings applied to the test profile.

Both DeepSeek V4.1 Flash (deepseek41) and the separate DeepSeek Qwen3.5
distill (qwen35) triggered an uncaught Inkling-2 architecture error in
quanta_core during loading. The Linux app now reads general.architecture
before unloading the current model and rejects these two GGUF architectures.
This guard does not add native DeepSeek support to Tarkh.

| Engine | Model | Seconds | Completed turns | Errors / retries |
| --- | --- | ---: | ---: | ---: |
| Tarkh | Qwen4 35B A3B v2-M + PLE, 32K context, 1024 output | 300 | 245 | 0 / 0 |
| Tarkh | DeepSeek V4.1 Flash IQ1_S | Load failed | 0 | Native abort, exit 134 |
| LocalMaxxer | Qwen4 35B A3B Merged IQ2_XXS | 300 | 185 | 0 / 0 |
| LocalMaxxer | DeepSeek V4.1 Flash IQ1_S + engram | 300 | 117 | 0 / 0 |

LocalMaxxer Qwen 4 median generation rate was 33.9 tokens/s across 60 generations of at least ten tokens.
LocalMaxxer DeepSeek V4.1 median generation rate was 14.8 tokens/s across 35 generations of at least ten tokens.

## Integrated Linux build

The normal PrivateLM app now offers LocalMaxxer for matching installed profiles.
The Tarkh client can use the DeepSeek V4.1 compatibility backend on Linux.
LocalMaxxer performs inference. The standalone quanta_core binary remains
incompatible with deepseek41. The earlier guard still rejects qwen35.

The app agent received streamed text and the live test verified unload. A
continuing OpenCode text session using this backend completed 154 turns in
300 seconds with no errors, empty responses or retries. The regression run
passed 92 tests with three skips. These results cover text requests only.

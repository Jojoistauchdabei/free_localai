# OpenCode with local PrivateLM Turbo (experimental, optional)

Run privatelm_tools.py with aiohttp 3.14.5 and jsonschema 4.26.0.
The local user service privatelm-tools listens on 127.0.0.1:18081.
It needs the DeepSeek model loaded in PrivateLM on 127.0.0.1:8080
with the local API enabled. It does not forward API keys or execute tools.
Use the private loopback profile only. Do not expose either port externally.

Configure OpenCode's privatelm provider with @ai-sdk/openai-compatible,
baseURL http://127.0.0.1:18081/v1 and tool_call enabled for the model.
The adapter serializes requests, buffers one model reply before returning
OpenAI chat chunks and validates one call per turn against the supplied
schema. External schema references are unsupported. Tool selection and
argument accuracy depend on the model. Keep client approval checks enabled
for commands and edits.

A malformed call never runs and is not guessed. The model is told what was
wrong and gets two more tries, then the request fails with HTTP 422.
Finished calls in the history are context only, so a session survives a
change of model, agent or tool set.

## Agent setup

OpenCode's default agent sends about 11000 tokens of instructions, skills
and tools. On an RX 5700 XT that took 190 seconds to read. Use an agent with
a short prompt that denies everything except the tools it needs. Denying
single tools is not enough: without `execute`, others appear directly.

    "privatelm-agent": {
      "mode": "primary",
      "prompt": "You are a coding agent working in the user's project. ...",
      "permission": {"*": "deny", "read": "allow", "glob": "allow",
        "grep": "allow", "edit": "ask", "write": "ask", "shell": "ask"}
    }

The engine reuses its cache only if a prompt starts with the whole previous
one. The adapter therefore replays the model's own words, including rejected
tries, and never rewrites earlier messages. Restarting the adapter or using
two sessions at once costs one full read of the history.

Run `python -B -m unittest discover -s tool -p 'test_privatelm_tools*.py'`
in the adapter environment to check request and response handling.

## Slow prompts and cancellation

A configured 256K context is a capacity, not a latency guarantee. For
DeepSeek, budget the fully templated input, effective output limit and
eight reserved tokens. Cached input still occupies context. The app
caps the requested output at its configured reply limit. Turbo retains
the supplied history. Reduce it explicitly if the request exceeds budget.

The app ends a turn after 300 seconds without engine progress. The adapter
has a 1800-second deadline including queue time as a backstop. For slow
streams it emits SSE comments every five seconds until the complete
response is validated. These are keepalives, not generated tokens.
A timeout before headers returns HTTP 504. After headers it emits an
error event without a success terminator. Client/agent deadlines may
still end a turn earlier. Avoid concurrent calls and automatic retries.

The engine logs input and reused token counts at generation start and
time to first token on completion. Start time includes IPC, tokenization
and cache preparation. Prefill progress counts already reused tokens.
A slow prefill reports progress and does not count as a stall.
Try a shorter history or smaller tool catalog first.

Run the additional loopback tests with
`python -B -m unittest discover -s tool -p test_prefill.py`.

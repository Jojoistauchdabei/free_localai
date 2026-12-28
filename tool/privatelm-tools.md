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

Run `python -B -m unittest discover -s tool -p 'test_privatelm_tools*.py'`
in the adapter environment to check request and response handling.

## Slow prompts and cancellation

A configured 256K context is a capacity, not a latency guarantee. For
DeepSeek, budget the fully templated input, effective output limit and
eight reserved tokens. Cached input still occupies context. The app
caps the requested output at its configured reply limit. Turbo retains
the supplied history. Reduce it explicitly if the request exceeds budget.

The adapter has one 300-second deadline including queue time. For slow
streams it emits SSE comments every five seconds until the complete
response is validated. These are keepalives, not generated tokens.
A timeout before headers returns HTTP 504. After headers it emits an
error event without a success terminator. Client/agent deadlines may
still end a turn earlier. Avoid concurrent calls and automatic retries.

The engine logs input and reused token counts at generation start and
time to first token on completion. Start time includes IPC, tokenization
and cache preparation. Prefill progress counts already reused tokens.
A slow prefill can outlast the deadline even with a small output limit.
Try a shorter history or smaller tool catalog first.

Run the additional loopback tests with
`python -B -m unittest discover -s tool -p test_prefill.py`.

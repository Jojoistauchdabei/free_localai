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

# Changelog

## Unreleased

- Streams fail with `PrivateLmConnectionException` when the server falls silent
  for `requestTimeout` or closes the connection before the answer is complete.

## 0.1.0

- Initial release: `PrivateLmClient` for the local OpenAI-compatible API
  (health, models, capabilities, chat, completions, streaming).
- `ChatProvider` abstraction with `PrivateLmChatProvider`.
- Multimodal messages (text, image, audio), typed errors and SSE parsing.

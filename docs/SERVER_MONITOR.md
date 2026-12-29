# Live activity in the Server tab

Shows what the local API server is doing: overall state, running requests, the
last 50 finished ones and the last 100 events. `ServerMonitor`
(`lib/services/server_monitor.dart`) is fed by `OpenAiServerService` and only
observes: it starts no inference and does not change scheduling. A second
request for the local model is still answered with 429.

## What is measured

| Value | Meaning | Available for |
|---|---|---|
| Waited for model | prompt handed over → engine starts | local models |
| Prompt processing | engine starts → first output | local models |
| Time to first output | request received → first output | all |
| Output tokens, tokens/s | one engine callback = one token; speed without the first token | llama.cpp, unless `stop` is used |
| Output characters | text sent to the client | all |
| Context after last reply | reported by the engine | local models |

Everything else reads “Not reported”: no engine tells the app the number of
prompt tokens or the progress within prompt processing, LiteRT-LM and System AI
deliver text chunks, and a mesh device's queue is not visible.

The request ID is the `id` of the API response.

## Privacy

- Off by default: prompt and reply text is not stored at all. The switch is not
  saved, so it is off again after a restart; switching it off wipes the text.
- Whether text is recorded is decided when a request arrives. A request that
  arrived while the switch was off, or whose text was wiped, never gets text.
- Only accepted requests (valid API key, if one is required) made directly on
  this device are recorded: loopback connection, local host name, no proxy
  headers. A tunnel that hides all of these cannot be told apart.
- Only the last user message and the reply, at most 4,000 characters each, in
  memory. No log, file, export or endpoint. Headers and keys are never passed in.
- The API key in use and common key, password, e-mail, card and IBAN formats are
  masked. This is best effort, not a guarantee.

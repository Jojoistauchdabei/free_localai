# Agent runs with local DeepSeek: results and limits (2026-12-29)

Synthetic tasks in throwaway folders, run with `opencode-deepseek --auto` on
an RX 5700 XT. "Solved" means a scripted check passed. For pages that is only
"complete file, script parses", nobody looked at them in a browser.

| Series | State | Solved | Notes |
|---|---|---|---|
| 1 | eb6c12e | 7 of 9 | cut short by an edit to the running test script |
| 2 | before 0ed5fd3 | 5 of 8 | stopped for a fix: a closing message claimed files that did not exist |
| 3 | 2d0c48c | 11 of 13 | both page tasks hit the 15 minute limit, one of them with a valid file; one task solved wrongly |
| 4 | 4ff9dae | 2 of 2 | pages only, 13 and 6 min, both ended with "Stopped"; then interrupted |
| 5 | current | 3 of 3 | pages only, 5 to 10 min, one "Stopped"; a fourth was interrupted |

The code changed between the series and each task ran once or a few times, so
these are not success rates. The current state has only been tried on pages.
Renaming, scripts and shell tasks have not been repeated with it.

## Known limits

- The model is heavily compressed. It skips parts of a task, copies its own
  mistakes and can report a success that is not there. Check the results.
- Closing messages list the requested calls, but only for runs that ended in
  a circle. An ordinary final answer is the model's own word.
- Pages take 5 to 13 minutes. Long sessions have not been tested on purpose.
- Restarting the engine loses its chats. Reading 41,739 tokens again took 22
  minutes. Restarting only the adapter kept nearly all of the cache.
- Another program that fills the graphics memory can reset the card and end
  the engine (seen once). It came back on its own when memory was free. The
  20 minute wait for that case has only been tested with a mock.
- One request at a time: tests delay every other session.

## Rules for testing

Test only when the user says that their own work is finished. A quiet minute
proves nothing: a long loop pauses between steps. Never install or restart on
a timer. Use synthetic folders and token counts, not private chats.

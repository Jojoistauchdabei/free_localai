# Flint-Kontextgrenzen

## Tatsächliches Verhalten

- `FLINT_N_CTX` setzt den llama.cpp-Kontext beim Laden; Standard ist **8192 Tokens**. `bridge.contextSize()` liefert die geladene Größe (z. B. für `/v1/cluster`).
- `/v1/models` meldet dagegen direkt `nCtx` als `context_window` und hart codiert `max_completion_tokens: 2048`. Der Server prüft, ob `max_tokens` zwischen 1 und 2048 liegt.
- `/v1/chat/completions` übernimmt alle `messages` und `max_tokens` (Standard **512**) ohne Tokenzählung, Trunkierung oder Begrenzung auf den verbleibenden Kontext. Die native Bridge rendert das Chat-Template und tokenisiert erst danach.
- Das Prompt- und Antwortbudget teilen sich `n_ctx`: Ist beim Dekodieren kein Platz mehr, schlägt `llama_decode` mit `context full` fehl. Die Recovery lädt das Modell neu und wiederholt dieselbe Anfrage unverändert; ein zu langer Prompt wird dadurch nicht passend gemacht.
- `prompt_tokens`/`completion_tokens` werden nach erfolgreicher Generierung aus Bridge-Zählern gemeldet. Sie verhindern keinen Überlauf. Bei Fehlern gibt der Server 503 zurück.

## Empfehlungen

1. Vor dem Start jedes Requests die tatsächlich geladene Kontextgröße verwenden und das gerenderte Prompt-Tokenbudget plus gewünschtes `max_tokens` dagegen prüfen. Eine Reserve für Template-/Sondertokens einplanen.
2. `max_tokens` auf einen gültigen positiven Wert begrenzen und höchstens auf `n_ctx - prompt_tokens - Reserve` setzen; Requests ohne verbleibendes Antwortbudget mit einem klaren 400-Fehler ablehnen.
3. Bei zu langen Verläufen ältere Turns gezielt zusammenfassen oder entfernen; Systemanweisungen und jüngste Turns erhalten. Nicht blind abschneiden.
4. `context_window` und `max_completion_tokens` in `/v1/models` aus der geladenen Konfiguration ableiten und die wirksame Grenze konsistent ausweisen.

Die Prüfung muss nach Anwendung des Chat-Templates stattfinden: Die rohe Länge der Nachrichten in Zeichen oder die Anzahl der Nachrichten ist kein verlässliches Tokenmaß.

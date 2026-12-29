# Ressourcenparameter des Flint-Servers

Die Angaben beziehen sich auf `flint_server.dart`. Die Umgebungsvariablen sind optional; ungültige Integer- und Dezimalwerte fallen auf den jeweiligen Default zurück.

| Parameter | Default | Wirkung und Grenzen im Servercode |
| --- | ---: | --- |
| `FLINT_N_THREADS` | `9` | Threadzahl beim Laden des Modells. `0` wird an die Bridge als Auto-Modus weitergegeben. Der Server prüft keine Unter- oder Obergrenze. |
| `FLINT_N_CTX` | `8192` | Kontextgröße beim Modellladen; `/v1/models` meldet diesen Wert als `context_window`. Keine Werteprüfung im Dart-Server. |
| `FLINT_N_GPU_LAYERS` | `0` | GPU-Layerzahl beim Modellladen. Im lokalen GPU-Pfad ohne RPC setzt die mitgelieferte Bridge Werte `<= 0` auf `-1`; der Server validiert den Wert nicht selbst. |
| `FLINT_LOCAL_WEIGHT` | `1.0` | Die mitgelieferte Bridge speichert den Wert in `g_cluster_local_weight`, verwendet ihn aber nicht zur Berechnung des Splits. |
| `FLINT_CLUSTER_WEIGHTS` | leer | Kommagetrennte Worker-Gewichte. Fehlende Einträge erhalten `1.0`; nicht parsebare Einträge ebenfalls. Zusätzliche Einträge ohne passenden Worker werden nicht benutzt. Keine Bereichsprüfung. |
| `FLINT_CLUSTER` | leer | Kommagetrennte Worker-Endpunkte. Jeder Worker wird vor Registrierung mit einem TCP-Verbindungs-Timeout von 400 ms geprüft. Ein fehlender Port wird als `50052` verwendet. |
| `FLINT_REQUIRE_CLUSTER` | `false` | Bei aktivem Wert (`1`, `true` oder `yes`, ohne Beachtung der Groß-/Kleinschreibung für Text) schlägt das Laden fehl, falls Cluster-Endpunkte konfiguriert sind und keiner erreichbar ist. |

## Anfrage- und Zeitlimits

- Chat-Completions verwenden `max_tokens=512`, `temperature=0.7`, `top_p=0.95` und `top_k=40`, wenn der Request diese Werte nicht übergibt. `max_tokens` wird nicht gegen eine Obergrenze geklemmt; `/v1/models` kündigt unabhängig davon `max_completion_tokens=2048` an.
- Nach 120 Sekunden fordert der Server beim nächsten leeren Lesevorgang mit laufender Generierung einen Stopp an. Das ist keine garantierte Laufzeitgrenze. Das Modellladen wartet höchstens 240 Sekunden auf den Bridge-Status.
- Die Bridge führt jeweils nur eine Generierung aus. Bei bereits laufender Generierung antwortet der Server mit HTTP 503 (`busy`).
- Für die Ausgabe wird ein nativer Puffer von 8192 Bytes verwendet; Text kann in mehreren gelesenen Teilen anfallen. Der Server setzt keine maximale Request-Größe oder Nachrichten-/Prompt-Tokenzahl fest.

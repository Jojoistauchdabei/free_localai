# Lokale und verteilte Inferenz mit Flint

Jeder Knoten lädt eine vollständige Kopie desselben Modells. Der Router verteilt Anfragen, prüft aber keine Modellnamen. Das Aufteilen eines einzelnen Modells über RPC bleibt Aufgabe des Flint-Servers.

```bash
FLINT_NODES=http://127.0.0.1:8081,http://127.0.0.1:8082 dart flint_router.dart
curl http://127.0.0.1:8090/health
```

OpenAI-Clients verwenden http://127.0.0.1:8090/v1 als Basis. Der Router akzeptiert /v1/* und /health. Für die administrative Wiederherstellung direkt den Knoten ansprechen. Der Router bietet keine eigene Authentifizierung oder TLS und leitet den Authorization-Header nur mit `FLINT_FORWARD_AUTH=1` weiter. Bei geschützten Knoten diesen Schalter setzen und auf allen Knoten denselben Schlüssel konfigurieren. Nur vertrauenswürdige Knoten eintragen. FLINT_ROUTER_HOST ist standardmäßig 127.0.0.1, FLINT_ROUTER_PORT ist 8090. Die vorhandene systemd-Vorlage überschreibt den Host mit 0.0.0.0 und öffnet damit alle IPv4-Schnittstellen.

Pro Knoten läuft eine Anfrage. Die älteste passende Anfrage bekommt den nächsten freien Platz. FLINT_QUEUE_SIZE begrenzt wartende und gerade eingelesene Anfragen zusammen (32, bei Überlast 429). Maximal 8 MiB je Anfrage. FLINT_QUEUE_SECONDS begrenzt die Wartezeit pro Einreihung (120, danach 503). Die Warteschlange liegt im RAM. Die Antwort darf höchstens 120 Sekunden am Stück ausbleiben.

Alle drei Sekunden prüft der Router freie Knoten auf HTTP 200 mit JSON-Status ok und loaded ungleich false. Ohne bereiten Knoten meldet /health HTTP 503. Bei Verbindungsfehlern oder 5xx vor Antwortbeginn werden GET und Chat-Completions höchstens einmal pro Replik versucht. X-Flint-Node zählt ab 0, X-Flint-Attempts ab 1. Angefangene Streams werden bei Fehlern beendet. Clients sollten das abschließende SSE-Ereignis [DONE] prüfen. Die zeitliche Auflösung hängt vom Backend ab. flint_server.dart liefert den Text aktuell am Ende der Generierung.

## Integrationstest

```bash
python3 tool/test_flint_local.py /pfad/zu/llama-server /pfad/zum/modell.gguf
```

Der Test startet zwei CPU-Prozesse auf Loopback, benötigt Speicher für zwei Modellinstanzen und beendet die Testdienste anschließend. Er prüft Parallelität, Warteschlange, SSE, Ausfall und Wiederaufnahme.

Zum Betrieb einzelner Flint-Knoten siehe [Ressourcenparameter](flint-resources.md) und [Kontextgrenzen](flint-context.md).

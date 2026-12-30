# Flint-Server per CLI betreiben

Die eigenständige CLI startet einen OpenAI-kompatiblen Modellknoten. Im Projektverzeichnis zuerst die Flutter-Abhängigkeiten installieren. Der Linux-Release-Build stellt die native Bridge und ihre Bibliotheken bereit.

```bash
flutter pub get
flutter build linux --release
dart compile exe flint_server.dart -o build/flint_server
export LD_LIBRARY_PATH="$PWD/build/linux/x64/release/bundle/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export FLINT_MODEL=/srv/models/model.gguf
build/flint_server --help
build/flint_server check
build/flint_server serve --threads 0 --ctx 8192
```

Im Linux-Release liegt `flint_server` neben der App. Die CLI sucht `lib/libplm_bridge.so` relativ zur ausführbaren Datei und anschließend im lokalen Linux-Release-Build. Ohne Unterbefehl startet ebenfalls `serve`. Für andere Installationsorte `--bridge /pfad/libplm_bridge.so` setzen. `check` prüft die Konfiguration, die ersten vier GGUF-Bytes und die benötigten Bridge-Symbole. Erst `serve` lädt die Gewichte und prüft die RPC-Verbindungen. Ein vorübergehender Ladefehler lässt die HTTP-Schnittstelle für Diagnose und Wiederherstellung erreichbar.

In einem zweiten Terminal die Bereitschaft und die Modellliste prüfen.

```bash
build/flint_server status --port 8081
curl -fsS http://127.0.0.1:8081/v1/models
```

`status` fragt innerhalb von fünf Sekunden `/health` ab und schreibt die JSON-Antwort auf stdout. Exitcode 0 bedeutet bereit, 1 bedeutet nicht bereit oder Laufzeitfehler und 64 steht für eine ungültige Eingabe. Bei `0.0.0.0` bzw. `::` prüft die CLI die lokale Loopback-Adresse. Für `status` sind weder Modell noch Bridge erforderlich.

## Zugriff und Migration

Standard ist `127.0.0.1:8081`. Bestehende Dienste mit LAN-Bindung benötigen jetzt einen Schlüssel. Eine nur für den Dienst lesbare Datei mit einem zufällig generierten Token anlegen und den Pfad konfigurieren. Die Datei enthält eine Zeile ohne Leerzeichen.

```bash
build/flint_server serve --host 0.0.0.0 --api-key-file /etc/flint/api-key
```

Alternativ akzeptiert der Server `FLINT_API_KEY`. Die Schlüsseldatei hat Vorrang. Clients senden `Authorization: Bearer <Token>`. Ohne gültigen Schlüssel liefert `/health` nur Status und Ladezustand, alle anderen Routen antworten mit 401. Auch `POST /v1/recover` verwendet denselben Schlüssel. Zugriff auf diese administrative Route am Reverse Proxy einschränken. Der Server selbst spricht HTTP. Außerhalb des lokalen Rechners TLS am Proxy oder einen geschützten Tunnel verwenden. `--allow-unauthenticated` erlaubt ausdrücklich einen offenen Listener in isolierten Testnetzen.

Bei Einsatz des [Routers](flint-router.md) für geschützte Knoten `FLINT_FORWARD_AUTH=1` am Router setzen. Die [systemd-Vorlage](../tool/flint-node.service) bindet standardmäßig an Loopback. Vor der Installation Benutzer, Arbeitsverzeichnis und Modellpfade anpassen.

## Konfiguration

CLI-Optionen überschreiben die Umgebung. Fehlerhafte Werte brechen den Start ab. Die vollständige Zuordnung der Variablen zeigt `--help`.

| Option | Umgebung | Standard und Bedeutung |
| --- | --- | --- |
| `--model` | `FLINT_MODEL` | Erforderlicher GGUF-Pfad |
| `--model-id` | `FLINT_MODEL_ID` | Dateiname ohne .gguf |
| `--threads` | `FLINT_N_THREADS` | 9, zulässig 0 bis 1024, 0 für automatische Wahl |
| `--ctx` | `FLINT_N_CTX` | 8192, positive 32-Bit-Ganzzahl |
| `--gpu-layers` | `FLINT_N_GPU_LAYERS` | 0, im lokalen GPU-Pfad behandelt die Bridge Werte von −1 bis 0 als −1 |
| `--cluster` | `FLINT_CLUSTER` | Kommagetrennte DNS-Namen oder IPv4-Adressen mit optionalem Port, Standardport 50052, Verbindungsprüfung je 400 ms |
| `--cluster-weights` | `FLINT_CLUSTER_WEIGHTS` | Nichtnegative Gewichte in Worker-Reihenfolge, fehlende Werte am Ende erhalten 1 |
| `--local-weight` | `FLINT_LOCAL_WEIGHT` | 1, die Bridge speichert den Wert, verwendet ihn derzeit aber nicht für den Split |
| `--require-cluster` | `FLINT_REQUIRE_CLUSTER` | Aus, bei Aktivierung muss mindestens ein konfigurierter Worker erreichbar sein |

## Lastgrenzen und Tests

Chat-Anfragen sind auf 8 MiB und 30 Sekunden Inaktivität beim Lesen begrenzt. `max_tokens` liegt zwischen 1 und 2048, Standard 512. Das tatsächliche [Kontextbudget](flint-context.md) hängt zusätzlich vom Prompt ab. Während einer Generierung oder Wiederherstellung erhalten konkurrierende Generierungs- und Wiederherstellungsanfragen HTTP 503. Die Bridge wartet bis zu 240 Sekunden auf das Laden. Nach 120 Sekunden fordert der Server beim nächsten leeren Lesevorgang einen Generierungsstopp an.

Der Integrationstest verwendet einen absichtlich nicht erreichbaren lokalen Worker, damit er keine Modellgewichte benötigt. Ohne `FLINT_BRIDGE` laufen nur die CLI-Validierungen.

```bash
FLINT_BRIDGE="$PWD/build/linux/x64/release/bundle/lib/libplm_bridge.so" \
  python3 tool/test_flint_cli.py build/flint_server
```

# Tarkh-Engine in PrivateLM

[Tarkh](https://github.com/RubenTorney/tarkh) (`quanta_core`) ist eine lokale
Inferenz-Engine für `.tarkh`- und GGUF-Modelle mit einer
OpenAI-kompatiblen HTTP-API. PrivateLM bindet sie auf zwei Wegen ein:

| Weg | Wo | Was |
| --- | --- | --- |
| **Netzwerk** | Android, iPad, iPhone, Linux, macOS, Windows | Die App verbindet sich mit einem Tarkh-Server. Das Modell liegt nur auf dem Host-Gerät. |
| **Lokal** | Android und Apple-Builds mit eingebetteter Engine | PrivateLM startet `quanta_core` auf dem Gerät. |

## Qwen4 35B direkt in PrivateLM starten

1. **Modelle → Import** öffnen. Unter Android per Ordnerimport die Dateien
   `Qwen4-35B-A3B-Tarkh-v2-M.tarkh` und `qwen4_ple.tarkh` auswählen.
   Im Tarkh-Ordner liegen sie unter `Android/media/dev.quanta.quanta_app/models`.
   Der Import kopiert beide Dateien in den App-Speicher (rund 13 GiB).
   Linux erkennt die Dateien im Unterordner `models` des Dokumentenordners.
2. **Qwen4 35B-A3B (Tarkh M) → Load** wählen und auf „Loaded · Tarkh engine“ warten.
3. **Chat** oder **Agent → Agent** öffnen. Der Agent verwendet denselben
   lokalen Endpunkt. Die Modellansicht beendet die Engine beim Entladen.
   Ein separat gestarteter Server ist für diesen Ablauf unnötig.

Das CPU-Profil verwendet auf Android 2048 und unter Linux 4096 Kontexttokens.
Für Qwen4 ist spekulatives Decoding in diesen Profilen deaktiviert.
Die beiden Geräte rechnen unabhängig voneinander.
Der Linux-App-Service verwendet standardmäßig einen Worker je physischem
CPU-Kern, höchstens 12; Android bleibt bei 4 Workern.

Der Menüeintrag „PrivateLM – Qwen4 Tarkh“ startet die App mit
`PRIVATELM_TARKH_AUTOLOAD` für das installierte Qwen4-Modell. Die App lädt es
nach dem ersten UI-Frame über den normalen Model-Controller, sodass Chat und
Agent denselben eingebetteten Loopback-Server verwenden. Für eine andere Datei
kann die Umgebungsvariable beim Start der App auf deren Modell-Dateinamen
gesetzt werden.

Linux-Builds finden `quanta_core` beim CMake-Aufruf über PATH oder
`~/.local/bin` und kopieren die Datei ins Bundle. Fehlt sie, baut
`tool/package_linux_engines.sh` sie aus dem festen Tarkh-Commit. Ohne diese
Datei bleibt der Servermodus verfügbar. Für Android vor dem APK-Build Abschnitt 4 beachten.
Auf einem Entwicklungssystem mit SDK 37 kann der Android-Build mit
`ORG_GRADLE_PROJECT_privatelmSdk=37` gestartet werden.

## Optionaler Netzwerkbetrieb

Für eine Installation des Qwen4-Tarkh-Servers samt Modell auf einem anderen
Linux-Rechner oder einem bereits eingerichteten Proxmox-LXC siehe
[SSH-Deployment](DEPLOY_TARKH_SSH.md).

## 1. Server starten (Host-Gerät)

Auf einem Linux-Rechner / Raspberry Pi / Server:

```bash
tool/tarkh_server.sh /pfad/zum/modell.gguf
# oder mit .tarkh:
tool/tarkh_server.sh /pfad/zum/modell.tarkh
```

Das Skript startet `quanta_core --server` auf `0.0.0.0:8080`. Alternativ als
systemd-Dienst: `tool/tarkh-server.service` anpassen und installieren.

## 2. Servermodell auswählen

Unter **Settings → Tarkh server** die Adresse eintragen oder mit
**Find servers on LAN** auswählen. Bei Bedarf den API-Key eintragen.
**Test connection & list models** zeigt die angebotenen Modelle.
Das gewünschte Modell auswählen und mit **Save & use for chat** bestätigen.
Der Chat sendet Nachrichten an diesen Server. Eine lokale Kopie ist dafür
nicht erforderlich.

## 3. Modelle über die Modellliste laden

1. Unter **Models → Import** das Modell und bei Bedarf seine Begleitdateien
   importieren. In **My models** beim Hauptmodell auf **Load** tippen.
2. Für `.tarkh` verwendet die App direkt Tarkh. Bei GGUF erscheint die
   Engine-Auswahl, wenn auch Tarkh verfügbar ist. Auf Geräten ohne lokale
   Tarkh-Engine muss der Server ein eindeutig passendes Modell anbieten.
3. **Cancel** bricht den Ladevorgang ab. Ein bereits gestarteter nativer
   Aufruf kann noch kurz laufen. Sobald die Bereinigung abgeschlossen ist,
   steht **Load** wieder zur Verfügung.
4. **Use in chat** öffnet den Chat. **Unload** beendet eine lokale
   Tarkh-Sitzung und stellt den lokalen Chatmodus wieder her.

Die App sucht im selben Ordner nach Begleitdateien derselben erkannten
Modellfamilie. Diese Dateien erscheinen nicht als eigene Modelle.

| Datei | Zweck |
| --- | --- |
| `*.tarkh` | Hauptmodell |
| `qwen4_ple.tarkh` | PLE-Tabelle mit eigenständigem Namensbestandteil `ple` |
| `*dflash2*.pack` | DFLASH-2-Drafter (Speed) |
| `*eagle3*.pack/.bin` | EAGLE-3-Drafter (Speed) |

Für die beste Geschwindigkeit die **für quanta_core angepassten
`.tarkh`-Modelle** verwenden (z. B. aus der Tarkh-App unter
`Android/media/dev.quanta.quanta_app/models`), nicht beliebige GGUF-Dateien:
quanta_core liest GGUF nur für unterstützte Architekturen.

## 4. Native Builds

### Android

```bash
tool/build_tarkh_android.sh   # baut quanta_core und legt es in jniLibs ab
flutter build apk --release --split-per-abi
```

Die Engine wird als `libquanta_core.so` / `libquanta_core_i8mm.so` in
`android/app/src/main/jniLibs/arm64-v8a/` installiert und von
`TarkhEngineProcess.kt` als Kindprozess gestartet. Voraussetzungen: Tarkh
Checkout (`TARKH_REPO`, Standard `/home/jonas/tarkh`) und Android NDK
28.2.13676358.

### iPad / iPhone

Die Apple-Engine wird auf dem **macOS-GitHub-Runner** gebaut und in den
Runner gelinkt – auf Linux ist das nicht möglich:

```bash
# auf macOS mit Xcode (CI macht das automatisch):
TARKH_REPO=/pfad/zu/tarkh tool/build_tarkh_apple.sh
flutter build ios --release --no-codesign
```

`tool/build_tarkh_apple.sh` erzeugt `QuantaCore.xcframework`
(iphoneos + iphonesimulator, arm64) und legt es in
`local_plugins/tarkh_flutter_apple/ios/Frameworks/`. Das Pod
`tarkh_flutter_apple` linkt die Engine force-geladen in den Runner, damit
Dart FFI über `DynamicLibrary.process()` die `quanta_*`-Symbole findet.
`TarkhAppleEngineService` startet den eingebetteten Server auf einem
Loopback-Port; der Rest läuft über denselben HTTP-Weg wie bei einem
entfernten Tarkh-Host.

Beide iOS-Jobs ([flint-app-all-platforms.yml](../.github/workflows/flint-app-all-platforms.yml)
und [release.yml](../.github/workflows/release.yml)) bauen die Engine auf
`macos-latest` automatisch mit. Ohne die Engine funktioniert die App auf dem
iPad weiterhin als Netzwerk-Client eines anderen Tarkh-Hosts.

## Lizenz

`quanta_core` steht unter AGPL-3.0, PrivateLM unter MIT. Das reine
Ansprechen über HTTP trennt beide Werke. Wird `quanta_core` nativ in die App
eingebettet (Android-Weg oben), entsteht ein kombiniertes Werk – dann greift
die AGPL für die Kombination. Das ist bei einer Weitergabe zu beachten.


## DeepSeek V4.1 unter Linux

Für DeepSeek V4.1 Flash Cloudroom IQ1_S bietet die normale App bei eingerichtetem
[LocalMaxxer-Profil](../tool/localmaxxer.md) die Auswahl „Tarkh · LocalMaxxer backend“.
Die Tarkh-Schnittstelle der App verwendet dabei LocalMaxxer für die Berechnung.
Beide verknüpften GGUF-Dateien und eine aktivierte Grafikkarte sind erforderlich.
Der lokale Endpunkt unterstützt Text und Streaming. Das eigenständige
quanta_core kann diese Gewichte weiterhin nicht laden.

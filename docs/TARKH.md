# Tarkh-Engine in PrivateLM

[Tarkh](https://github.com/RubenTorney/tarkh) (`quanta_core`) ist eine lokale
Inferenz-Engine für `.tarkh`- und GGUF-Modelle mit einer
OpenAI-kompatiblen HTTP-API. PrivateLM bindet sie auf zwei Wegen ein:

| Weg | Wo | Was |
| --- | --- | --- |
| **Netzwerk** | Android, iPad, iPhone, Linux, macOS, Windows | Die App verbindet sich mit einem Tarkh-Server. Das Modell liegt nur auf dem Host-Gerät. |
| **Lokal** | Android und Apple-Builds mit eingebetteter Engine | PrivateLM startet `quanta_core` auf dem Gerät. |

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

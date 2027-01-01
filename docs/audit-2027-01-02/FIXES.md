# Stand der Korrekturen (Branch fix/audit-2027-01-02, Basis e85d708)

Grundlage sind [README.md](README.md) und die zweite Prüfung mit 79 Befunden aus dem Chat „Go-Loop und Inaktivitätsschutz“.
Alle Fixes wurden mit Attrappen und synthetischen Daten geprüft, nicht mit echten Modellen oder auf Geräten.

## Behoben und im Host getestet
- **Agent:** Ziel bleibt über „continue“ und Neustarts erhalten, Zeichenbudget wird eingehalten, echter Kontext bei Tarkh/DeepSeek, abgeschnittene Schritte werden nicht ausgeführt, Stop beim App-Speichern und beim Prozessstart.
- **Chat:** Bildserien mit eigener Laufkennung, keine doppelte Frage bei entfernten Modellen, Stoppsequenzen, Sortierung. DOCX liefert Text.
- **DeepSeek/Tarkh:** Stop erreicht die Engine, Keepalive beim Einlesen, überarbeiteter Endtext, Kürzung sichtbar. Live-Text für Clients mit dem Header `x-privatelm-revisions`, sonst der fertige Text.
- **API:** Temperatur, `response_format`, ganzer Verlauf, übliche Werkzeugschemas, 503 statt EOF bei App-Stop, LocalMaxxer im Servermonitor.
- **OpenCode-Brücke:** `finish_reason=length` und `usage` kommen an, erledigte Aufrufe werden aus gemischten Listen entfernt, Sperre nicht mehr beim Warten auf Grafikspeicher.
- **Flint:** UTF-8, Code bleibt in Antworten erhalten, 504 bei Zeitlimit, letztes Textstück, Neuladen nach Ladefehler, Inhaltslisten.
- **Mesh:** Masterwahl, Gerätekennung, Host-Ausfall nach etwa 30 bis 45 s, LAN-Adresse, SSH-Hostschlüssel (Trust on first use).
- **Daten:** `plm-node sync` (vertauschte Inhalte, Symlinks, Überlappung), ComfyUI-Update, Hive-Sicherung, Modell-Hashes, gemischte Versionen, Begleitdateien, Import, Pause bei LAN-Quellen, Jarvis-Backup.
- **Oberfläche:** Artefaktkarte, CSP der Vorschau, Bilder speichern unter Linux, Webclient, Modellparameter.
- **SDK:** Stream-Zeitlimit und Verbindungsabbruch.

## Geändert, aber auf dem Zielsystem ungetestet
- iOS/macOS: Prompt-Cache, Stop, Bildfehler, Chatformate, Entitlements, Gerätesuche, Laden von Tarkh. Nicht mit Xcode gebaut.
- Android: Signaturprüfung 9/10, Downloads auf 9, Gemini Nano, Neustart-Hinweis, LiteRT-Kennungen. Kotlin kompiliert, kein Gradle-Build.
- Windows: VC++-Laufzeit, OpenMP, OpenSSL entfernt, DLL-Prüfung im CI, RAM-Erkennung.
- Cluster: Schichtverteilung an entfernte Worker in `plm_bridge.cpp`.
- CI: `quanta_core` wird für Linux mitgebaut (AGPL-3.0, Lizenz und Quelle liegen bei).

## Offen
- iOS rechnet GGUF weiter nur auf der CPU (`inference_android.dart`, `gpu.vulkanSupported`). Braucht einen Gerätetest.
- Direkte Stream-Clients der App-API mit LocalMaxxer können bei einer Überarbeitung den ersten Entwurf behalten.
- Bilder auf anderen Geräten: Stop wirkt im Chat, das andere Gerät rechnet weiter.
- Jarvis streamt mit `agent=true` nicht.
- Modelle mit Extra-Shard verteilen ohne feste GPU-Schichtzahl nichts. Desktop-Worker melden nur RAM.
- Flint meldet am Tokenlimit `stop` statt `length`.
- Werkzeugschemas mit `$ref`, `allOf` und `pattern` ergeben weiter 400.
- Vorschau: Seitennavigation per Skript ist außerhalb der eingebetteten nativen Ansicht nicht blockiert.
- Windows zeigt ohne Shell keinen Agent-Tab mehr. Die Shell lief dort auch vorher nicht.
- Native DeepSeek-Unterstützung in `quanta_core` fehlt, die App nutzt LocalMaxxer.

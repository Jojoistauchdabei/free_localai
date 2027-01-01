# PrivateLM · Funktionsprüfung vom 2. Januar 2027

Stand der Korrekturen: [FIXES.md](FIXES.md).

Geprüfter Stand `e85d708`, Linux, Flutter 3.47.9. Der Bericht beschreibt den Stand vor Korrekturen. Keine Änderungen an der Produktlogik. Ein maschinelles Inventar (nicht eingecheckt) erfasste alle 3.976 versionierten Pfade. Der maschinelle Durchlauf hat 128.778 Textzeilen außerhalb von local_plugins und 1.388.473 darin gezählt und nach Arbeitsmarkierungen gesucht. Das ist keine manuelle Prüfung jeder Zeile. Die gezielten Reviews betrachten zusammenhängende Abläufe. Keine Aussage über fehlerfreie Funktion aller Geräte.

## Reproduziert

Die [vier Diagnoseprogramme](probes.dart.txt) lassen sich als test/tmp_audit_e85d708_test.dart mit flutter test --no-pub test/tmp_audit_e85d708_test.dart -r expanded wiederholen. Sie protokollieren Istwerte, ein grüner Exit bedeutet nur, dass die Diagnose ausgeführt wurde. [Rohprotokoll](probes.log). Die Testdaten sind synthetisch und isolieren einzelne Funktionen.

| Priorität | Beobachtung und Auswirkung | Fundstelle | Abnahmekriterium |
|---|---|---|---|
| Hoch | Nach zwölf Befehl/Ergebnis-Paaren fehlt das ursprüngliche Ziel beim Fortsetzen, selbst bei 100.000 Zeichen Budget. Der Nutzer wird trotzdem zum Fortsetzen aufgefordert. | lib/controllers/agent_controller.dart 370–377, 459–527 | Fortsetzung nach zwölf Schritten und Neustart enthält das ursprüngliche Ziel genau einmal. |
| Hoch | Bei 2.000 Zeichen Budget liefert fitTurns 4.000. Ziel und letztes Paar werden gemeinsam zu groß. Die Berechnung reserviert trotzdem mindestens 256 Antworttokens. | lib/controllers/agent_controller.dart 505–517, 695–698 | Ziel und Ergebnis explizit kürzen oder Überlauf anzeigen. Eingabe und Antwort passen ins Fenster. |
| Hoch | Simulierter LocalMaxxer-Stream liefert A, nach redo lautet die finale Antwort B. Der Tarkh-Adapter sendet den alten Text und ignoriert den endgültigen Rückgabewert im Stream. | lib/services/localmaxxer_engine.dart 456–466, lib/services/tarkh_deepseek_backend.dart 137–156 | Bei Revisionen muss die sichtbare Antwort mit dem Endtext übereinstimmen. Revidierbare Ausgabe bis zum Abschluss puffern. |
| Hoch | Ein lokaler Testserver meldet finish_reason=length. TarkhEngine gibt nur „partial“ zurück, ohne Kürzung anzuzeigen. | lib/services/runtimes/engines/tarkh_engine.dart 594–645 | Endegrund aus JSON und SSE bis in die UI erhalten. [OpenAI-Referenz](https://developers.openai.com/api/reference/resources/chat/subresources/completions/streaming-events) |
| Hoch | Mit Flints HTTP-Schreibweise führt „Grüße — 世界“ zu Invalid argument und null übertragenen Bytes. Reproduziert am identischen Dart-Schreibpfad, ohne GGUF. | flint_server.dart 539–542 | UTF-8 explizit setzen und Umlaute, CJK und Emoji durch einen echten Client lesen. [Dart](https://api.dart.dev/dart-io/HttpResponse-class.html), [SSE-Standard](https://html.spec.whatwg.org/multipage/server-sent-events.html) |

## Hohe Priorität aus der Codeprüfung

Diese Punkte beschreiben konkrete Fehlerpfade. Die Eintrittshäufigkeit ist unbekannt. Es wurden weder Benutzerdateien gelöscht noch Geräteausfälle erzwungen.

| Ablauf | Fundstelle | Gegenprobe oder Korrektur |
|---|---|---|
| ComfyUI ignoriert Fehler beim Kopieren von user und löscht anschließend das alte Verzeichnis vor der Umbenennung. Einstellungen und Workflows können verloren gehen. | lib/services/comfy/comfy_studio_service.dart 265–270, 359–362 | Fehlende Quelle separat behandeln. Bei Kopierfehler abbrechen. Neues Verzeichnis prüfen, altes bis zum erfolgreichen Wechsel behalten. |
| Nach erfolgreichem Laden und anschließendem Isolate-Ausfall bleibt das erfolgreiche Lade-Future erhalten. Der nächste Bildauftrag wartet am toten Port. | lib/services/sd_isolate_processor.dart 112–116, 189–200, 216–246 | Worker nach dem Laden beenden, nächsten Job zeitnah ablehnen und Neustart prüfen. |
| Langsame DeepSeek-Promptverarbeitung meldet intern Fortschritt, sendet aber vor dem ersten Text keine Daten. Der Tarkh-Client kann nach drei Minuten abbrechen. | lib/services/localmaxxer_engine.dart 448–451, lib/services/tarkh_deepseek_backend.dart 117–139, lib/services/runtimes/engines/tarkh_engine.dart 413–428, 550, 604 | Test mit mehr als 180 s aktivem Prefill. HTTP-Header und Fortschrittskommentare senden, Stillstand separat begrenzen. |
| Flint fordert nach 120 s Stop an und meldet anschließend nur Zustand 3 als Fehler. Der native Stop ist asynchron. Ein Teilresultat kann als Erfolg erscheinen und die nächste Anfrage auf eine laufende Generation treffen. | flint_server.dart 262–290, 497–509, bridge/plm_bridge.cpp 2102–2110 | Timeout explizit melden, Ende und geleerte Ausgabe abwarten, Folgeauftrag prüfen. |
| Zwischen leerer nativer Abholung und Statusprüfung kann das letzte Textstück eintreffen. Der zweite Statuscheck beendet dann die Schleife vor dem Abholen. | flint_server.dart 265–271, bridge/plm_bridge.cpp 1618–1631 | Nur der atomare Rückgabewert -1 signalisiert fertig und leer. Test mit erzwungenem Wechsel zwischen den Abfragen. |
| Bei Stillstand nach dem ersten Token wird der vorhandene Text ohne Kürzungsflag abgeschlossen. Wartende Jobs sind von allen Watchdogs ausgenommen. | lib/services/inference_android.dart 1127–1134, 1203–1223 | Warteschlangenfrist von Generierungsfrist trennen. Stillstand muss dem Client als Abbruch erkennbar sein. |
| App-Stop storniert dasselbe Handle wie ein Clientabbruch. Die JSON-API kehrt vor Prüfung des Stopzählers zurück. | lib/services/inference_service.dart 481–487, 682–687 und openai_server_service_io.dart 659–662, 1128–1131 | Bei verbundenem Client Stop auslösen und eindeutige Antwort statt EOF verlangen. |
| Bildserien teilen Abbruchflag, Eingabefeld und Sitzungskennung. B kann das Flag während einer Pause von A zurücksetzen. A arbeitet dann im falschen Chat weiter. | lib/controllers/chat_controller.dart 393–395, 754–789 | A in der Einsekundenpause wechseln, B starten. Jede Fortsetzung an eigene Laufkennung binden. |
| Stop während Process.start findet noch keinen Prozess. Nach der Rückkehr kann ein bereits abgebrochener Computerauftrag weiterlaufen. | lib/services/computer/computer_agent.dart 341–358 und linux_desktop.dart 413–442 | Verzögerten Start simulieren und nach dem Start die Auftragskennung neu prüfen. |
| Beim Speichern einer Agenten-App wird standardmäßig überschrieben. Stop während der asynchronen Dateiarbeit kann die Rückmeldung verwerfen, aber die Änderung bleibt. | lib/controllers/agent_controller.dart 389, 610–625, lib/services/apps_service.dart 137–154 | Vor endgültigem Austausch Abbruch prüfen und bereits erfolgte Änderungen eindeutig melden. |
| Jarvis schreibt späte Ereignisse in das letzte Element der gerade sichtbaren Sitzung. Nach „+ Neu“ kann die Liste leer sein. | jarvis/web/src/pages/Chat.tsx 92–113, 192–210, 233 | Antwort anhand von Sitzung und Nachricht zuordnen. Wechsel und Reset bei laufendem Stream testen. [React-Zustandsmodell](https://react.dev/learn/state-as-a-snapshot) |
| ComfyUI wiederholt History-Anfragen bei Kommunikationsfehlern ohne Endfrist. Der Abbruch wird erst nach erfolgreichen Abfragen geprüft. | lib/services/comfy/comfy_studio_service.dart 661–663, 797–822, 868–879 | Timeout auch für Antwortkörper. Abbruch vor jedem erneuten Versuch auswerten. |

## Weitere Funktionslücken

- AgentController nimmt für alle eingebetteten Tarkh-Modelle 4.096 Tokens an. Das DeepSeek-Backend meldet 262.144. Die Dokumentgrenze liegt separat bei 6.000 Zeichen. Siehe lib/controllers/agent_controller.dart 546–562 und chat_controller.dart 705–707. Der geladene Kontext sollte die Berechnung bestimmen. Auch [OpenCode](https://opencode.ai/docs/compaction/) unterscheidet Kontext und Eingabelimit.
- cancelTarkhLoad setzt ein Flag. Während local.start wartet der Controller bis zum Abschluss, bei LocalMaxxer potenziell zehn Minuten. Siehe lib/controllers/model_controller.dart 66–73, 1207 und lib/services/localmaxxer_engine.dart 214.
- Flint entfernt gültige HTML-Tags wie summary und time aus Codeantworten. Siehe flint_server.dart 603–618. Mit einem HTML-Rundlauf prüfen. Die Fallback-Diagnose zählt im früheren Soak als nichtleerer Text, nicht als inhaltliche Antwort.
- Der Servermonitor ordnet jeden lokalen Nicht-LiteRT-Lauf llama zu, auch LocalMaxxer. Siehe lib/services/openai_server_service_io.dart 327–330. Die einfachen Chatpfade 646–658 und 1355–1366 reichen die angeforderte Temperatur nicht an die Inferenz weiter.
- Der GPU-Fehlerpfad markiert den Kontext als verloren, während plm_is_loaded noch positiv sein kann. Siehe bridge/plm_bridge.cpp 1598–1609, 1655–1658, 2099.
- Die Computer-Vision-Auswahl berücksichtigt externe Projektoren unvollständig. Siehe lib/widgets/computer_button.dart 51–54 und lib/controllers/model_controller.dart 234–247, 382–383, 994–1011.
- Linux-Texteingabe schreibt beide Zwischenablagen, stellt nur eine wieder her. Siehe lib/services/computer/linux_desktop.dart 239–302.
- Jarvis setzt agent=true, der Server liefert dann die fertige Antwort als ein Ereignis. Der Streamingtest verwendet agent=false. Siehe jarvis/web/src/pages/Chat.tsx 139, jarvis/core/app.py 1018–1089 und jarvis/tests/test_integrations.py 244.
- Wake-on-LAN zeigt bei HTTP 200 auch bei ok=false Erfolg. Memory kann nach einem UPDATE ohne Treffer den Entwurf verwerfen. Siehe jarvis/web/src/pages/Devices.tsx 19–22, Memory.tsx 24–32 und jarvis/core/app.py 1161–1165, 1321–1323.

## OpenCode und SDK

[Zwei zusätzliche Diagnosen](adapter_probe.py) laufen mit PYTHONPATH=tool und aiohttp gegen die vorhandene lokale Testattrappe. Es werden keine echten Werkzeuge ausgeführt.

1. Der simulierte Upstream liefert Text „partial“, finish_reason=length und 22 Tokens. Die Brücke antwortet sowohl im JSON als auch im Stream mit stop und ohne usage. Auch stream_options.include_usage=true hilft nicht. Damit verliert OpenCode den Kürzungshinweis. Ursache in tool/privatelm_tools.py 624–647. Das Upstream-Ergebnis einschließlich Verbrauch und Endegrund bis zur Antwort durchreichen. Die [Streaming-Referenz](https://developers.openai.com/api/reference/resources/chat/subresources/completions/streaming-events) beschreibt das separate usage-Ereignis.
2. check_repeat erkennt einen bereits erledigten Schreibaufruf neben einem neuen Leseaufruf. Die Rückgabe enthält weiter beide Aufrufe. Der Client könnte erneut schreiben. Siehe tool/privatelm_tools.py 321–326, 518. Gemischte Listen auf neue Aufrufe reduzieren oder als Ganzes zur Korrektur zurückgeben.
3. Statische Prüfung des SDK in sdk/privatelm_sdk/lib/src/client.dart 228, 301–356. Ein Timeout für die HTTP-Antwort schützt den nachfolgenden Stream nicht. EOF ohne Abschluss wird nicht zuverlässig als Fehler erkennbar. Testserver nach Headern schweigen lassen und separat nach dem ersten Delta schließen.
4. Eine globale Sperre umfasst auch Wartezeiten auf freien Grafikspeicher in tool/privatelm_tools.py 506, 588–592. Folgende Aufträge können ihr Zeitbudget vor dem ersten Versuch verbrauchen.

## Daten, Plattformen und Auslieferung

Die folgenden Hinweise stammen aus dem Quellcode, ohne reale Lösch-, Update- oder Mobilgerätetests.

- **Backups**. jarvis/scripts/backup.sh 25–31 verwendet feste Pfade und unterdrückt Kopierfehler. jarvis/core/app.py 46–48 erlaubt abweichende Pfade. Das Archiv kann bei abweichender Datenbank leer oder unvollständig sein. Ein Fehler am ersten NAS stoppt das Skript vor dem zweiten. Abnahme per Wiederherstellung aus beiden Zielen mit benutzerdefiniertem Datenordner.
- **Chatdaten**. lib/services/box_check.dart 47–51, 77–84 stuft überlange Datensätze als abgebrochenen letzten Schreibvorgang ein. Bei beschädigter Länge eines früheren Datensatzes und fehlgeschlagener Sicherung könnte Hive spätere Einträge verwerfen. Vor automatischer Wiederherstellung die Sicherung garantieren. Löschmarken in hive_service.dart 136–149, 171–179 werden getrennt von der Löschung geschrieben.
- **Linux**. linux/CMakeLists.txt 205–210 übernimmt quanta_core nur bei lokalem Fund. Der Linux-Job in .github/workflows/release.yml 305–340 und tool/package_linux_engines.sh 5–19 liefern es nicht explizit mit. Ohne Nachbarbinary deaktiviert tarkh_local_engine_service.dart 26–37 die Auswahl. Das hier installierte Bundle enthält es. Das CI-Artefakt wurde nicht geprüft.
- **iOS**. local_plugins/llama_flutter_android/ios/Classes/LlamaIosWrapper.mm 166–195 verschiebt den Kontext nur einmal. 3.900 verwendete Positionen plus 1.500 neue minus 1.024 ergeben 4.376 bei Kapazität 4.096. Decode-Abbruch 272–282 und LlamaFlutterAndroidPlugin.swift 99–103 können als normales Ende erscheinen. Das erneute Senden setzt zudem das Stop-Flag vor Ende der früheren Generation zurück.
- **iOS Vision**. Die Dart-Seite folgert aus Projektorpfad und erfolgreichem Modellstart Bildfähigkeit. GeneratedMessages.g.swift 74–99, 114–125 und LlamaFlutterAndroidPlugin.swift 38–52, 126 transportieren Projektor und Bild nicht vollständig.
- **Android LiteRT**. local_plugins/flutter_litert_lm/lib/flutter_litert_lm_method_channel.dart 77–86 startet die Arbeit vor der Listener-Registrierung. FlutterLitertLmPlugin.kt 228–275 sendet an eine optionale Senke und gibt für countTokens fest -1 zurück. Kein belegter aktueller App-Aufrufer der Zählfunktion.
- **Android-Updates**. lib/services/update_service.dart 82–84, 331–347, 373–404 speichert die Download-ID nur im Arbeitsspeicher. Nach Prozessende kann die Zuordnung fehlen. Neustart mit laufendem Download und bereits fertiger Datei prüfen.

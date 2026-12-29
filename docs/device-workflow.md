# Handy-PC-Workflows (Skydive-ähnlich)

Dieses Dokument beschreibt nutzbare Abläufe zwischen PrivateLM auf einem
Android-Handy und einem Linux-PC. Es trennt vorhandene Funktionen von
Funktionen, die für einen durchgängigen Skydive-ähnlichen Ablauf noch fehlen.
„Skydive-ähnlich“ meint hier: eine Aufgabe am einen Gerät beginnen, Ressourcen
des anderen Geräts nutzen und den Stand nachvollziehbar zurückbekommen.

## Voraussetzungen und Grenzen

- Handy und PC sind im selben vertrauenswürdigen LAN. Für den ersten Aufbau
  USB-ADB verwenden, wenn das LAN nicht vertrauenswürdig ist.
- PrivateLM ist auf beiden Geräten installiert. Auf dem PC müssen Flutter und
  die Linux-Desktop-Abhängigkeiten verfügbar sein, falls lokal gebaut wird.
- Auf dem Host liegt ein Modell, das der gewählte Engine-Pfad unterstützt.
  Dateien nur aus einer eigenen oder anderweitig autorisierten Quelle nutzen.
- Der PrivateLM-API-Server verwendet Port `8080`. Er ist standardmäßig nicht
  für andere Geräte freigegeben. LAN-Zugriff nur bewusst aktivieren und mit
  einem API-Key absichern.
- Tarkh kann ein Modell im LAN bereitstellen. Für den vollständigen Ablauf und
  Engine-Einschränkungen siehe [Tarkh-Engine](TARKH.md).
- Ein gemeinsamer Chat- oder Task-Verlauf zwischen zwei Installationen ist
  derzeit nicht dokumentiert. Lokale Hive-Daten bleiben auf ihrem Gerät.
  ADB-Steuerung aus dem Testdokument ist keine allgemeine Fernsteuerung.

## 16 konkrete Abläufe

### 1. PC-Modell vom Handy aus per Tarkh verwenden

1. Auf dem PC im Repository ein unterstütztes Modell starten:
   `tool/tarkh_server.sh /pfad/zum/modell.gguf`.
2. PC und Handy ins gleiche LAN bringen und die private PC-IP ermitteln.
3. In PrivateLM auf dem Handy **Modelle** öffnen und das Modell laden. Falls
   die automatische LAN-Erkennung den PC nicht findet, in den Tarkh-Server-
   Einstellungen die Host-Adresse `http://<PC-IP>:8080` eintragen.
4. Im Chat eine harmlose kurze Anfrage senden. Antwort und Modellanzeige
   prüfen; bei Fehler zuerst `/health` vom Handy-Netz aus auf dem PC prüfen.
5. Für einen kontrollierten Abschluss den Tarkh-Prozess auf dem PC beenden.

**Ergebnis:** Inferenz läuft auf dem PC, Eingabe und Anzeige auf dem Handy.
Das Modell wird nicht auf das Handy kopiert. Für direkte Nutzung mit einer
GGUF-Datei kann die App beim Laden eine Engine-Auswahl anbieten.

### 2. Handy-Modell vom PC per PrivateLM-API verwenden

1. Auf dem Handy ein kleines Testmodell importieren und laden.
2. **Server** öffnen. Netzwerkzugriff explizit einschalten, einen API-Key
   setzen und speichern; dann den lokalen API-Server starten.
3. Die angezeigte Handy-IP und Port `8080` notieren. Im PC-Client als
   OpenAI-kompatible Basis-URL `http://<HANDY-IP>:8080/v1` eintragen und den
   API-Key als Bearer-Key verwenden.
4. `/health` und `/v1/models` abrufen, anschließend eine kurze Testanfrage
   stellen. Nur synthetischen Testtext verwenden.
5. Server am Handy stoppen und Netzwerkzugriff wieder ausschalten.

**Ergebnis:** Der PC sendet Anfragen an das auf dem Handy geladene Modell.
Client und Server müssen im selben LAN sein. Zugangsdaten nicht in Shell-
Argumenten oder Git speichern.

### 3. API-Verbindung sicher über USB testen

1. Auf einem Testhandy USB-Debugging aktivieren, verbinden und den PC-ADB-
   Fingerprint am Handy bestätigen. `adb devices -l` ausführen und genau die
   Test-Seriennummer auswählen.
2. Den Server auf dem Handy wie in Ablauf 2 starten, aber keinen LAN-Zugriff
   freigeben, sofern die App diesen Loopback-Testpfad zulässt.
3. Einen Host-Port weiterleiten:
   `adb -s "$SERIAL" forward --no-rebind tcp:18080 tcp:8080`.
4. Den API-Smoke-Test auf `18080` ausführen; danach die Weiterleitung mit
   `adb -s "$SERIAL" forward --remove tcp:18080` entfernen.

**Ergebnis:** Der PC prüft den API-Dienst über die USB-Debugging-Verbindung,
ohne den Dienst im LAN anzubieten. Details und Testreport-Felder stehen in
[UI- und API-Smoke-Tests](UI_TESTING.md).

### 4. Tarkh auf dem Handy starten und vom PC nutzen

1. Auf dem Android-Handy **Einstellungen → Tarkh server → Lokal auf diesem
   Gerät** öffnen und den lokalen Server starten.
2. Handy-IP im WLAN ermitteln und vom PC aus `http://<HANDY-IP>:8080/health`
   erreichen.
3. Auf dem PC einen kompatiblen Tarkh-Client oder PrivateLM als Client auf
   diesen Host zeigen lassen und eine kurze Anfrage senden.
4. Nach dem Test den Serverdienst auf dem Handy stoppen.

**Ergebnis:** Das Handy hostet Tarkh; der PC nutzt das Modell über das LAN.
Verfügbarkeit und Verhalten im Hintergrund hängen von Android und dem
Foreground-Service ab.

### 5. Modell nur einmal auf dem PC verwalten

1. Modell und zugehörige Tarkh-Dateien auf dem PC ablegen.
2. Tarkh auf dem PC starten und das Handy als Client verbinden (Ablauf 1).
3. Für neue Modelle die Host-Konfiguration aktualisieren und den Dienst neu
   starten; auf dem Handy Verbindung und Modellliste prüfen.
4. Revision/Hash des Modells in einem eigenen Testprotokoll festhalten.

**Ergebnis:** Der gemeinsame Host vermeidet parallele Modellkopien. Die App
veröffentlicht keine geräteübergreifende Inventar- oder Revisionsverwaltung;
Hashes müssen derzeit separat notiert werden.

### 6. Handy als Chat-Fernbedienung für den PC-Host

1. Tarkh auf dem PC starten und Handy damit verbinden (Ablauf 1).
2. Auf dem Handy Chat öffnen, Prompt eingeben und die Antwort dort lesen.
3. Für PC-seitige Logs parallel das Host-Terminal beobachten.
4. Am Ende den Chat lokal auf dem Handy behalten und den Hostprozess beenden.

**Ergebnis:** Der PC rechnet, das Handy bedient PrivateLM. Der Chatverlauf
wandert nicht automatisch in die PC-Installation.

### 7. PC als lokale API für ein zweites Handy

1. Auf dem PC in PrivateLM ein Testmodell laden und **Server** öffnen.
2. LAN-Zugriff einschalten, API-Key setzen und Server starten.
3. Auf dem zweiten Handy als OpenAI-kompatible benutzerdefinierte API
   `http://<PC-IP>:8080/v1` sowie den Key eintragen.
4. `/v1/models` prüfen und einen kurzen Prompt senden.
5. Server stoppen und LAN-Zugriff deaktivieren.

**Ergebnis:** Ein PC-Modell bedient ein zweites Handy über die lokale API.
Firewallregeln können den Zugriff blockieren; keinen offenen ungeschützten
Port im fremden oder öffentlichen Netz verwenden.

### 8. Verbindung und Erreichbarkeit vor einer Sitzung prüfen

1. Beide Geräte im selben WLAN verbinden; VPN-/Gastnetz-Isolation für den
   Test ausschließen.
2. Den Hostdienst starten und `/health` von der Client-Seite abrufen.
3. Bei Tarkh die App-Erkennung verwenden; alternativ die Host-Adresse in den
   Tarkh-Einstellungen eintragen.
4. Nach erfolgreicher Anfrage den Hostnamen, Port und Modellrevision im
   privaten Testprotokoll notieren.

**Ergebnis:** Fehler in Netzwerk, Dienst oder Modell lassen sich eingrenzen.
Automatische Discovery deckt nicht jedes Router- oder VLAN-Setup ab.

### 9. Modell und Serverzustand diagnostizieren

1. Auf dem Host prüfen, ob der Modellprozess läuft und `/health` antwortet.
2. `/v1/models` sowie `/v1/server/capabilities` abrufen.
3. Angefragte Modell-ID mit exakt gelisteter ID vergleichen. Für einen
   reproduzierbaren Test zusätzlich Modellhash und App-Build notieren.
4. Erst dann eine Anfrage mit kurzer Ausgabe senden; bei `busy` aktive
   Generierung beenden oder warten.

**Ergebnis:** Modell-ID-, Bereitschafts- und Kapazitätsfehler sind getrennt
sichtbar. Das ist keine Latenz- oder Qualitätsbewertung.

### 10. Leistung mit identischer Aufgabe vergleichen

1. Auf PC und Handy dieselbe autorisierte Modellrevision bereitstellen oder
   denselben Tarkh-Host nutzen.
2. Kontext, Sampling, Backend und GPU-Einstellungen notieren und konstant
   halten.
3. Dieselbe feste, harmlose Testanfrage mehrfach ausführen; kalten Start und
   wiederholte warme Anfrage getrennt erfassen.
4. Build-ID, Modellhash, erste Textlatenz, Gesamtdauer und verfügbaren
   Speicherwert pro Gerät dokumentieren.

**Ergebnis:** Ein einfacher reproduzierbarer Vergleich. Ohne echte Token-
Nutzungsdaten keine Token-pro-Sekunde-Aussage aus Zeichenrate ableiten.

### 11. Testbuild auf dem Handy installieren und UI prüfen

1. APK aus dem gewünschten Build erzeugen und nur auf einem Testprofil oder
   Testgerät installieren.
2. Mit `adb devices -l` die explizite Seriennummer identifizieren und APK
   installieren; keine bestehende Installation mit fremder Signatur entfernen.
3. `tool/ui_smoke/android_smoke.py` gegen dieses Gerät ausführen und eindeutige
   Build-ID sowie neuen Ergebnisdateinamen angeben.
4. Report auf Navigationsergebnisse und Gerätedaten prüfen.

**Ergebnis:** Der vorhandene Test navigiert durch die Kernansichten. Er
beweist weder Synchronisierung noch Fernsteuerung oder visuelle Qualität.

### 12. PC-Build ohne Handy als Baseline verwenden

1. Flutter-Abhängigkeiten installieren und `flutter analyze` ausführen.
2. Die in [UI-Tests](UI_TESTING.md) aufgeführten gezielten Flutter-Tests und
   Python-Smoke-Tests starten.
3. Wenn Linux-Desktop-Abhängigkeiten vorhanden sind, `flutter build linux
   --debug` ausführen.
4. Ein isoliertes Datenverzeichnis für einen UI-Start verwenden und
   Testdaten nicht mit normalen Chats vermischen.

**Ergebnis:** Eine günstige PC-seitige Regression-Baseline. Ein erfolgreicher
Build ersetzt keinen echten Handy-PC-Netzwerktest.

### 13. Handy-PC-Modelltest über ADB-Portweiterleitung

1. Ein Testhandy mit ADB verbinden und eine explizite `$SERIAL` festlegen.
2. PrivateLM auf dem Handy starten, Modell laden und API-Dienst starten.
3. Port `18080` auf `8080` weiterleiten und
   `tool/ui_smoke/local_api_smoke.py --port 18080` mit Build-ID ausführen.
4. Für Generation die exakte Modell-ID und Revision/Hash mitgeben.
5. Weiterleitung entfernen und Server stoppen.

**Ergebnis:** Wiederholbarer lokaler Modell-/API-Test ohne WLAN-Freigabe.
Nur den tatsächlichen Installations-Build als Build-ID verwenden.

### 14. Web-Seite am Handy-Agenten öffnen und prüfen

1. In der PrivateLM-Agent-Ansicht eine harmlose öffentliche oder lokale
   Test-URL angeben.
2. Agent-WebView auf unterstützten Plattformen öffnen lassen und sichtbaren
   Seitentext bzw. URL prüfen.
3. Auf Linux/PC kann die Agent-Shell zusätzlich für lokale Diagnose verwendet
   werden; auf dem Handy steht diese Shell laut App-Hinweis nicht bereit.

**Ergebnis:** WebView-Arbeit ist auf dem Gerät möglich. Das ist keine
Fernsteuerung des PC-Desktops und erteilt keine Berechtigung für beliebige
PC-Dateien oder Apps.

### 15. Fehler sauber zwischen Handy- und PC-Seite eingrenzen

1. Auf beiden Geräten Uhrzeit, App-Build, Netzwerk und Modellrevision
   notieren.
2. Host lokal mit `/health` prüfen, dann Verbindung von der Client-Seite.
3. Bei API-Fehlern Statuscode und Serverlog prüfen; API-Key nicht in den
   Report kopieren.
4. Fehler mit synthetischem Prompt reproduzieren und private Chats, Schlüssel
   und vollständige Logs vor Weitergabe entfernen.

**Ergebnis:** Ein datensparsamer Supportfall mit klarer Host-/Client-Zuordnung.
Ein gemeinsamer Korrelations- oder Sitzungsbezeichner ist derzeit nicht
beschrieben.

### 16. Testlauf beenden und Ressourcen freigeben

1. Aktive Generierung stoppen oder auslaufen lassen.
2. API-/Tarkh-Server auf dem Host stoppen und ADB-Weiterleitungen entfernen.
3. LAN-Zugriff und temporäre Firewallregeln zurücksetzen.
4. Testreports lokal sichern; Testprofil oder synthetische Chats nach Bedarf
   zurücksetzen.

**Ergebnis:** Kein offener Testdienst bleibt unnötig erreichbar. Eine
automatische Bereinigung über beide Geräte gibt es derzeit nicht.

## Offene Referenzfragen

Vor einer weitergehenden Implementierung müssen Produktreferenz und
Abnahmekriterien geklärt werden:

1. Welche konkrete Skydive-Referenz ist gemeint (Produkt, Repo, URL oder
   vorhandener Screenshot)? Welche Bedienabläufe sollen exakt nachgebildet
   werden?
2. Bedeutet „Handy-PC-Workflow“ Fernbedienung des PC-Desktops, gemeinsame
   Agentenaufgaben, Modell-Inferenz über LAN oder alles davon?
3. Soll ein Ablauf auf beliebigen Android/iOS- und Desktop-Geräten laufen,
   oder ist die Zielkombination Android + Linux fest?
4. Welche Daten müssen synchronisiert werden: Chats, Dateien, Aufgaben,
   Modellmetadaten, Agent-Status oder nur Verbindungs-/Ergebnisstatus?
5. Ist LAN-only die Vorgabe? Falls Zugriff außerhalb des LAN nötig ist: Welche
   vertrauenswürdige Vermittlung, Authentifizierung und Schlüsselverwaltung
   ist vorgesehen?
6. Welche Geräteaktionen darf der PC-Agent ausführen (nur lesen, WebView,
   App-UI, Shell)? Wie werden Freigabe und sichtbarer Nutzerauftrag gestaltet?
7. Wie sollen Offline-Arbeit, Konflikte, Wiederverbindung und doppelte
   Aufgabenausführung behandelt werden?
8. Welche messbaren Akzeptanzwerte gelten für Setupzeit, Antwortzeit,
   Synchronisationsdauer, Datenverlust und Ressourcennutzung?
9. Welche Referenzfälle und Testdaten dürfen in CI bzw. auf echten Geräten
   verwendet werden? Welche Plattform-/Hardwarematrix ist verbindlich?
10. Wie werden Freigabe, Ablauf und Widerruf von Handy-PC-Paarungen umgesetzt,
    und wie wird ein kompromittiertes Gerät entfernt?

## Zugehörige Dokumentation

- [UI- und API-Smoke-Tests](UI_TESTING.md)
- [Tarkh-Engine und LAN-Modellnutzung](TARKH.md)
- [Builds und Releases](BUILD_AND_RELEASE.md)

# Tarkh/Qwen4 auf einem Linux-Host per SSH installieren

`tool/deploy_tarkh_ssh.sh` überträgt `quanta_core` und Qwen4 35B-A3B samt PLE
auf einen bereits erreichbaren Linux-Rechner. Das funktioniert auch in einem
Proxmox-LXC, sofern der Container bereits läuft, eine IP-Adresse und SSH hat
und der SSH-Benutzer einen systemd-User-Manager verwenden kann. Das Skript
erstellt keinen LXC und ändert keine Proxmox-Hosteinstellungen.

## Voraussetzungen

- Auf dem Ziel: Linux x86_64, `openssh-server`, `rsync`, systemd mit
  `systemctl --user`, genügend RAM und freier Speicherplatz für die Modelldateien.
- Auf dem PC, von dem aus installiert wird: `ssh`, `rsync`, die ausführbare
  Tarkh-Engine `quanta_core` und die zwei lokalen Modell-Dateien.
- SSH-Zugang per Schlüssel ist eingerichtet. Die Verbindung vorher prüfen:
  `ssh user@IP 'systemctl --user status'`.
- Port 8080 (oder der gewählte Port) ist für die PrivateLM-Clients erreichbar.
  Nur im vertrauenswürdigen LAN/VPN freigeben, nicht ungeschützt ins Internet.

Die Voreinstellungen verwenden die bereits lokal genutzten Pfade:

```text
~/.local/opt/privatelm-qwen4/quanta_core
~/Dokumente/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh
~/Dokumente/models/qwen4_ple.tarkh
```

## Installation

Einen ausreichend langen API-Key setzen und den SSH-Benutzer samt IP oder
DNS-Namen des Linux-Hosts angeben:

```bash
export TARKH_API_KEY='hier-einen-eigenen-langen-key-einsetzen'
tool/deploy_tarkh_ssh.sh ai@192.168.1.50
```

Oder Dateien und Laufzeitoptionen explizit setzen:

```bash
TARKH_API_KEY='eigenen-langen-key-einsetzen' \
tool/deploy_tarkh_ssh.sh ai@192.168.1.50 \
  --core ~/.local/bin/quanta_core \
  --model ~/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh \
  --ple ~/models/qwen4_ple.tarkh \
  --port 8080 --threads 8 --context 2048
```

Der erste Lauf überträgt ungefähr 13 GiB und kann je nach Netzwerk dauern.
`rsync --partial` behält unvollständige Dateien für einen erneuten Lauf bei.
Das Skript installiert die Dateien unter `~/.local/opt/privatelm-tarkh` und
`~/.local/share/privatelm/models`, legt einen User-Service an und startet ihn.
Der API-Key liegt in `~/.config/privatelm-tarkh.env` mit Dateirechten nur für
den Zielbenutzer. Er wird beim Start von quanta_core als `LLAMA_API_KEY`
gelesen. Aktuelle Limits/Parameter: CPU-Profil, spekulatives Decoding aus,
4 Threads und 2048 Kontexttokens (per Optionen anpassbar).

## PrivateLM verbinden und prüfen

In PrivateLM unter **Modelle → Importieren / Tarkh-Server** die Serveradresse
`http://192.168.1.50:8080` und denselben API-Key eintragen. Im Modellmenü das
vom Server angebotene Qwen4-Modell auswählen. Danach können Chat und Agents
das aktive Tarkh-Modell verwenden. Die PrivateLM-App selbst bleibt auf dem PC
oder Smartphone; der LXC betreibt die Inference-Engine ohne grafische Sitzung.

Auf dem Ziel den Dienst prüfen:

```bash
ssh ai@192.168.1.50 'systemctl --user status privatelm-tarkh.service'
ssh ai@192.168.1.50 'journalctl --user -u privatelm-tarkh.service -n 80 --no-pager'
```

Falls der Dienst nach einem Container-Neustart automatisch laufen soll,
aktiviert ein Administrator einmalig lingering für den SSH-Benutzer:

```bash
sudo loginctl enable-linger ai
```

Das Modell ist groß und der Engine-Prozess belegt zusätzlich RAM für Gewichte,
KV-Cache und Runtime. Vor dem Start ausreichend RAM/Swap und freien
Speicherplatz im LXC planen. Für GPU-Passthrough ist ein passender Host-Treiber
und Zugriff auf die Geräte im Container separat einzurichten; das Deployment
startet zunächst im CPU-Modus.

## Aktualisieren und entfernen

Das Installationsskript erneut ausführen, um Engine und Modelldateien zu
aktualisieren. Dienst und Dateien entfernen:

```bash
ssh ai@192.168.1.50 'systemctl --user disable --now privatelm-tarkh.service; rm -f ~/.config/systemd/user/privatelm-tarkh.service ~/.config/privatelm-tarkh.env; rm -rf ~/.local/opt/privatelm-tarkh ~/.local/share/privatelm/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh ~/.local/share/privatelm/models/qwen4_ple.tarkh; systemctl --user daemon-reload'
```

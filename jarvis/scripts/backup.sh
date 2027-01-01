#!/usr/bin/env bash
# JARVIS Backup – versionierte Snapshots auf QNAP (RAID5) und Synology (RAID1).
# Läuft als Benutzer jarvis auf dem AI-LXC. Wird täglich 03:30 vom JARVIS-Core-Scheduler gestartet.
# Liest dieselben Pfad-Variablen wie core/app.py. Bei manuellem Start mit eigenen
# Pfaden daher zuerst jarvis.env laden.
# Exit 0 nur, wenn alles gesichert und auf beiden Zielen angekommen ist.
set -euo pipefail

STAMP="$(date +%Y%m%d-%H%M%S)"
SRC="${JARVIS_ROOT:-/opt/jarvis}"
DATA="${JARVIS_DATA:-$SRC/data}"
DB="${JARVIS_DB:-$DATA/jarvis.db}"
WORKSPACE="${JARVIS_WORKSPACE:-$SRC/workspace}"
TMP="$(mktemp -d /tmp/jarvis-backup.XXXXXX)"
SNAP="jarvis-$STAMP.tar.gz"
QNAP_TARGET=/share/CACHEDEV1_DATA/Backup_JARVIS
SYN_TARGET=/volume1/Jonas/Backup_JARVIS
QNAP="admin@192.168.1.60"
SYN="jonas@192.168.1.9"
KEEP_DAYS="${JARVIS_BACKUP_KEEP_DAYS:-30}"

trap 'rm -rf "$TMP"' EXIT

echo "[backup] $STAMP start"

incomplete=0
# stage <Quelle> <Name im Archiv> [tar-Optionen]: kopiert ein Verzeichnis.
# tar meldet 1, wenn sich eine Datei währenddessen ändert (z. B. ein Log). Das ist kein Kopierfehler.
stage() {
  local from="$1" to="$TMP/stage/$2" rc
  shift 2
  mkdir -p "$to"
  set +e
  tar -C "$from" "$@" -cf - . | tar -C "$to" -xpf -
  rc=("${PIPESTATUS[@]}")
  set -e
  if (( rc[0] > 1 || rc[1] != 0 )); then
    echo "[backup] FEHLER: $from nicht vollständig kopiert" >&2
    incomplete=1
  fi
}

# Ohne Datenbank kein Snapshot.
if [[ ! -s "$DB" ]]; then
  echo "[backup] FEHLER: Datenbank $DB fehlt oder ist leer" >&2
  exit 1
fi

# Staging: konsistenter DB-Dump (WAL-sicher) + ausgewählte Verzeichnisse, dann ein Archiv.
# Im Archiv liegt die Datenbank immer unter data/, auch wenn sie woanders liegt.
if [[ "$DB" == "$DATA"/* ]]; then rel="${DB#"$DATA"/}"; else rel="$(basename "$DB")"; fi
stage "$DATA" data --anchored --no-wildcards \
  --exclude="./$rel" --exclude="./$rel-wal" --exclude="./$rel-shm" --exclude="./$rel-journal"
stage "$SRC/core" core --anchored --exclude=./venv
stage "$SRC/web" web
stage "$WORKSPACE" workspace
stage "$SRC/scripts" scripts
mkdir -p "$(dirname "$TMP/stage/data/$rel")"
sqlite3 "$DB" ".backup '$TMP/stage/data/$rel'"
tar czf "$TMP/$SNAP" -C "$TMP/stage" .

echo "[backup] Archiv: $(du -h "$TMP/$SNAP" | cut -f1)"

# Secrets optional verschlüsselt mitsichern (nie im Klartext)
if [[ -n "${JARVIS_BACKUP_PASSPHRASE:-}" && -d "$SRC/secrets" ]]; then
  tar czf - -C "$SRC" secrets \
    | openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:JARVIS_BACKUP_PASSPHRASE \
      -out "$TMP/secrets-$STAMP.tar.gz.enc"
  echo "[backup] Secrets verschlüsselt gesichert"
fi

# upload <host> <dir> <Datei>: erst nach vollständiger Übertragung unter dem endgültigen Namen.
# cat statt scp: funktioniert auch auf alten DSM/QTS-Versionen ohne scp/sftp
upload() {
  local name size
  name="$(basename "$3")"
  size="$(wc -c < "$3")"
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$1" "cd '$2/snapshots' && cat > '$name.part' && \
    [ \"\$(wc -c < '$name.part')\" -eq $size ] && mv '$name.part' '$name'" < "$3"
}

push() {
  local host="$1" dir="$2"
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "mkdir -p '$dir/snapshots'" || return 1
  upload "$host" "$dir" "$TMP/$SNAP" || return 1
  if [[ -f "$TMP/secrets-$STAMP.tar.gz.enc" ]]; then
    upload "$host" "$dir" "$TMP/secrets-$STAMP.tar.gz.enc" || return 1
  fi
  # Ein unvollständiger Snapshot darf keine alten verdrängen.
  (( incomplete )) && return 0
  ssh -o BatchMode=yes -o ConnectTimeout=8 "$host" "cd '$dir/snapshots' && find . -name 'jarvis-*.tar.gz*' -mtime +$KEEP_DAYS -delete; find . -name 'secrets-*.enc*' -mtime +$KEEP_DAYS -delete; ls -1t | head -3"
}

failed=()
for target in "$QNAP:$QNAP_TARGET" "$SYN:$SYN_TARGET"; do
  host="${target%%:*}"
  dir="${target#*:}"
  if push "$host" "$dir"; then
    echo "[backup] hochgeladen -> $host:$dir/snapshots"
  else
    echo "[backup] FEHLER: $host nicht gesichert" >&2
    failed+=("$host")
  fi
done

if (( incomplete || ${#failed[@]} )); then
  echo "[backup] FEHLGESCHLAGEN: unvollständig=$incomplete, Ziele ohne Snapshot: ${failed[*]:-keine}" >&2
  exit 1
fi
echo "[backup] fertig"

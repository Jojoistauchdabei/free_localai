#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Deploy the Tarkh Qwen4 server to an existing Linux host or Proxmox LXC over SSH.

Usage:
  tool/deploy_tarkh_ssh.sh user@host [--core FILE] [--model FILE] [--ple FILE]
                                  [--port PORT] [--threads N] [--context N]

Defaults:
  core:   quanta_core beside this script's repo, or ~/.local/opt/privatelm-qwen4/quanta_core
  model:  ~/Dokumente/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh
  ple:    ~/Dokumente/models/qwen4_ple.tarkh
  port:   8080
  threads: 4
  context: 2048

Set TARKH_API_KEY in the local environment before running. The server binds to
0.0.0.0 and requires this key. The remote host must have SSH, rsync and a
systemd user manager. This deploys the headless Tarkh inference service and
the Qwen4 model; use PrivateLM on a PC/phone as the client UI. The model files
are large (about 13 GiB total), so the first transfer can take a while.
EOF
}

if [[ $# -eq 1 && ( "$1" == '-h' || "$1" == '--help' ) ]]; then usage; exit 0; fi
[[ $# -ge 1 ]] || { usage >&2; exit 2; }
target=$1
shift
core=${TARKH_CORE:-}
model=${TARKH_MODEL:-}
ple=${TARKH_PLE:-}
port=${TARKH_PORT:-8080}
threads=${TARKH_THREADS:-4}
context=${TARKH_CONTEXT:-2048}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --core) core=${2:?missing path after --core}; shift 2 ;;
    --model) model=${2:?missing path after --model}; shift 2 ;;
    --ple) ple=${2:?missing path after --ple}; shift 2 ;;
    --port) port=${2:?missing port after --port}; shift 2 ;;
    --threads) threads=${2:?missing count after --threads}; shift 2 ;;
    --context) context=${2:?missing size after --context}; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
if [[ -z "$core" ]]; then
  for candidate in "$repo/quanta_core" "$HOME/.local/opt/privatelm-qwen4/quanta_core"; do
    if [[ -x "$candidate" ]]; then core=$candidate; break; fi
  done
fi
model=${model:-$HOME/Dokumente/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh}
ple=${ple:-$HOME/Dokumente/models/qwen4_ple.tarkh}
api_key=${TARKH_API_KEY:-}

[[ -n "$core" && -x "$core" ]] || { echo 'quanta_core executable not found; pass --core.' >&2; exit 1; }
[[ -f "$model" ]] || { echo "Model not found: $model" >&2; exit 1; }
[[ -f "$ple" ]] || { echo "Qwen4 PLE file not found: $ple" >&2; exit 1; }
[[ -n "$api_key" ]] || { echo 'Set TARKH_API_KEY before deploying.' >&2; exit 1; }
[[ "$api_key" =~ ^[A-Za-z0-9._~-]{16,256}$ ]] || { echo 'TARKH_API_KEY must be 16-256 characters from A-Z, a-z, 0-9, dot, underscore, tilde or hyphen.' >&2; exit 2; }
[[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]] || { echo 'Invalid port.' >&2; exit 2; }
[[ "$threads" =~ ^[0-9]+$ && "$threads" -ge 1 ]] || { echo 'Invalid thread count.' >&2; exit 2; }
[[ "$context" =~ ^[0-9]+$ && "$context" -ge 256 ]] || { echo 'Invalid context size.' >&2; exit 2; }
command -v ssh >/dev/null || { echo 'ssh is required.' >&2; exit 1; }
command -v rsync >/dev/null || { echo 'rsync is required.' >&2; exit 1; }

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
install -m 0755 "$core" "$stage/quanta_core"
ssh "$target" 'mkdir -p "$HOME/.local/opt/privatelm-tarkh/bin" "$HOME/.local/share/privatelm/models" "$HOME/.config/systemd/user"'
rsync -av "$stage/quanta_core" "$target:.local/opt/privatelm-tarkh/bin/quanta_core"
rsync -av --partial "$model" "$ple" "$target:.local/share/privatelm/models/"
ssh "$target" 'chmod 0644 "$HOME/.local/share/privatelm/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh" "$HOME/.local/share/privatelm/models/qwen4_ple.tarkh"'

printf 'LLAMA_API_KEY=%s\n' "$api_key" | ssh "$target" 'umask 077; mkdir -p "$HOME/.config"; cat > "$HOME/.config/privatelm-tarkh.env"'
ssh "$target" "cat > \"\$HOME/.config/systemd/user/privatelm-tarkh.service\" <<'UNIT'
[Unit]
Description=PrivateLM Qwen4 Tarkh inference server
After=network.target

[Service]
Type=simple
EnvironmentFile=%h/.config/privatelm-tarkh.env
ExecStart=%h/.local/opt/privatelm-tarkh/bin/quanta_core --model %h/.local/share/privatelm/models/Qwen4-35B-A3B-Tarkh-v2-M.tarkh --ple-file %h/.local/share/privatelm/models/qwen4_ple.tarkh --server --host 0.0.0.0 --port $port --threads $threads --compute-mode cpu --no-spec --ctx $context
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload && systemctl --user enable --now privatelm-tarkh.service"

printf 'Deployed to %s. Server URL: http://%s:%s\n' "$target" "${target#*@}" "$port"
printf 'In PrivateLM, set this URL and the TARKH_API_KEY value you supplied.\n'

#!/usr/bin/env bash
# Runs the synthetic test build on a virtual display inside a sandbox: own
# loopback (no LAN, no host ports), no GPU, empty home, no host sockets.
#   sandbox.sh <bundle dir> <work dir> [WIDTHxHEIGHT]
# Then run commands inside with:  sandbox.sh exec <work dir> <command…>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"

if [ "$1" = exec ]; then
  work="$(realpath "$2")"; shift 2
  id="$$-$RANDOM"
  printf '%q ' "$@" > "$work/jobs/$id.tmp"
  mv "$work/jobs/$id.tmp" "$work/jobs/$id.job"
  for _ in $(seq 250); do
    if [ -f "$work/jobs/$id.rc" ]; then
      cat "$work/jobs/$id.out"
      rc="$(cat "$work/jobs/$id.rc")"; rm -f "$work/jobs/$id".*
      exit "$rc"
    fi
    sleep 0.1
  done
  echo "sandbox did not answer" >&2; exit 1
fi

bundle="$(realpath "$1")"; work="$(realpath "$2")"; size="${3:-1280x900}"
rm -rf "$work/jobs"; mkdir -p "$work/jobs" "$work/home" "$work/shots"
exec nice -n 10 bwrap --unshare-all --die-with-parent --new-session \
  --ro-bind /usr /usr --symlink usr/lib /lib --symlink usr/lib /lib64 \
  --symlink usr/bin /bin --symlink usr/bin /sbin \
  --ro-bind /etc/fonts /etc/fonts --ro-bind /etc/ld.so.cache /etc/ld.so.cache \
  --ro-bind-try /etc/localtime /etc/localtime --ro-bind /etc/passwd /etc/passwd \
  --ro-bind-try /etc/dbus-1 /etc/dbus-1 --ro-bind-try /etc/xdg /etc/xdg \
  --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run \
  --bind "$work" /qa --ro-bind "$bundle" /app --ro-bind "$here" /tool \
  --clearenv --setenv PATH /usr/bin --setenv HOME /qa/home \
  --setenv XDG_RUNTIME_DIR /qa/home/run --setenv LANG C.UTF-8 \
  --setenv PLM_QA 1 --setenv PLM_QA_DIR /qa --setenv PRIVATELM_DATA_DIR /qa/home/data \
  --setenv LIBGL_ALWAYS_SOFTWARE 1 --setenv __GLX_VENDOR_LIBRARY_NAME mesa \
  --setenv __EGL_VENDOR_LIBRARY_FILENAMES /usr/share/glvnd/egl_vendor.d/50_mesa.json --setenv KWIN_COMPOSE Q --setenv GDK_BACKEND x11 --setenv SCREEN "$size" \
  --chdir /qa \
  bash -c '
    mkdir -m1777 /tmp/.X11-unix; mkdir -p -m700 "$XDG_RUNTIME_DIR"; mkdir -p "$PRIVATELM_DATA_DIR"
    exec dbus-run-session -- kwin_wayland --virtual --width '"${size%x*}"' \
      --height '"${size#*x}"' --no-lockscreen --no-global-shortcuts \
      --exit-with-session "/tool/session.sh"' > "$work/sandbox.log" 2>&1

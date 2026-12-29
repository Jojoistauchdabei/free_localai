#!/usr/bin/env bash
# Inside the sandbox: starts the app and runs queued jobs.
# Its own X screen without a window manager: input and sizes are exact.
Xwayland :5 -geometry "$SCREEN" -noreset > /qa/x.log 2>&1 &
export DISPLAY=:5
until [ -S /tmp/.X11-unix/X5 ]; do sleep 0.1; done
/app/privatelm > /qa/app.log 2>&1 &
while :; do
  for job in /qa/jobs/*.job; do
    [ -f "$job" ] || continue
    base="${job%.job}"; mv "$job" "$base.run"
    ( bash "$base.run" > "$base.out" 2>&1; echo $? > "$base.rc.tmp"
      mv "$base.rc.tmp" "$base.rc" ) &
  done
  sleep 0.1
done

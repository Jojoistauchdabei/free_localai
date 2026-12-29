# Trying the app without a model, GPU or network

`app.dart` starts the real app with a synthetic model and one synthetic mesh
device. `sandbox.sh` runs it on a virtual display in a bubblewrap sandbox with
its own loopback, no GPU device, no LAN and an empty home, so it cannot reach an
installed PrivateLM or anything it serves. Linux only; needs `bwrap`,
`kwin_wayland`, `Xwayland`, ImageMagick and `python-xlib`.

    flutter build linux --debug -t tool/server_monitor_qa/app.dart
    mkdir -p /var/tmp/plm-qa
    tool/server_monitor_qa/sandbox.sh build/linux/x64/debug/bundle /var/tmp/plm-qa 1600x1100 &
    run="tool/server_monitor_qa/sandbox.sh exec /var/tmp/plm-qa"
    echo load > /var/tmp/plm-qa/command             # "load" the synthetic model
    $run python3 /tool/ui.py resize 1280 860 -- click 533 830 -- shot server
    $run python3 /tool/client.py "[slow] hello"     # see app.dart for directives

Screenshots end up in `shots/` of the work directory. The full Linux build also
compiles llama.cpp; for UI work that section of `linux/CMakeLists.txt` can be
removed in a throwaway copy, since nothing here loads the native library.

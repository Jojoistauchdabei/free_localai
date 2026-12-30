#!/usr/bin/env bash
# Run after flutter build linux --release, before archiving the bundle.
set -euo pipefail
cd "$(dirname "$0")/.."
bundle=build/linux/x64/release/bundle
test -x "$bundle/privatelm"
test -s "$bundle/lib/libplm_bridge.so"
src=local_plugins/sd_flutter_android/android/src/main/cpp/stable-diffusion.cpp
cmake -S "$src" \
  -B build/sd-desktop -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DSD_BUILD_EXAMPLES=ON -DSD_BUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF
cmake --build build/sd-desktop --target sd-cli -j2
install -m 755 build/sd-desktop/bin/sd-cli "$bundle/sd-cli"
dart compile exe flint_server.dart -o "$bundle/flint_server"
"$bundle/flint_server" --help >/dev/null
"$bundle/sd-cli" --version
install -Dm644 "$src/LICENSE" "$bundle/data/licenses/stable-diffusion.cpp.txt"
install -Dm644 "$src/ggml/LICENSE" "$bundle/data/licenses/sd-ggml.txt"
FLINT_BRIDGE="$PWD/$bundle/lib/libplm_bridge.so" python3 tool/test_flint_cli.py "$bundle/flint_server"

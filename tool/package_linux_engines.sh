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
# CMake only copies a quanta_core that is installed on the build machine.
# Otherwise build it from the same pinned source as the iOS engine. It is a
# separate program under AGPL-3.0, so its license and source go along.
if [[ ! -x "$bundle/quanta_core" ]]; then
  commit=da22d06d52ca565d2516dbdec007c58e049e956a   # match release.yml
  tarkh=build/tarkh-desktop
  git init -q "$tarkh"
  git -C "$tarkh" fetch -q --depth 1 https://github.com/RubenTorney/tarkh "$commit"
  git -C "$tarkh" checkout -q --force FETCH_HEAD
  # Same Haswell+ baseline as llama.cpp in linux/CMakeLists.txt.
  "${CXX:-g++}" -std=c++20 -O3 -march=x86-64-v3 -fno-math-errno -fno-trapping-math -pthread \
    "$tarkh/quanta_core/main.cpp" -ldl -o build/quanta_core
  install -m 755 build/quanta_core "$bundle/quanta_core"
  install -Dm644 "$tarkh/LICENSE" "$bundle/data/licenses/quanta_core.txt"
  { cat "$tarkh/NOTICE"; echo; echo "Source: https://github.com/RubenTorney/tarkh/tree/$commit"; } \
    > "$bundle/data/licenses/quanta_core-NOTICE.txt"
fi
"$bundle/quanta_core" --help >/dev/null
dart compile exe flint_server.dart -o "$bundle/flint_server"
"$bundle/flint_server" --help >/dev/null
"$bundle/sd-cli" --version
install -Dm644 "$src/LICENSE" "$bundle/data/licenses/stable-diffusion.cpp.txt"
install -Dm644 "$src/ggml/LICENSE" "$bundle/data/licenses/sd-ggml.txt"
FLINT_BRIDGE="$PWD/$bundle/lib/libplm_bridge.so" python3 tool/test_flint_cli.py "$bundle/flint_server"

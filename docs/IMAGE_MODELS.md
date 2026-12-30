# Local image generation

Select a complete Stable Diffusion checkpoint in **Models**, load it, then send
a prompt in local chat. An image model takes precedence over a text model in
local chat. Unload the image model to return to text. The built-in HTTP server
uses the same model and single generation slot. See [the image API](../README.md#local-image-generation-api).

Android uses the existing native sd.cpp runtime. iOS uses Metal or Core ML.
Desktop clients use a separate stable-diffusion.cpp executable. Desktop
selection remembers a local file, and the worker loads its weights for each
request. The first generation verifies that sd.cpp can run the checkpoint.
Use a full SD 1.x checkpoint in safetensors format or a supported full image
GGUF tagged as an image model in the catalogue. A standalone diffusion
transformer, LoRA, VAE or text encoder needs other components and cannot be
used on its own. Desktop selection does not download additional weights.

## Build the Linux bundle

From the repository root with Flutter, CMake, Ninja and a C++ compiler installed,
run the following after any Flutter clean step.

```sh
src=local_plugins/sd_flutter_android/android/src/main/cpp/stable-diffusion.cpp
git submodule update --init --recursive -- "$src"
cmake -S "$src" -B build/sd-desktop -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DSD_BUILD_EXAMPLES=ON -DSD_BUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF
cmake --build build/sd-desktop --target sd-cli -j2
flutter build linux --release
test -x build/linux/x64/release/bundle/sd-cli
```

Linux packaging includes the worker when present at configure time. Release
CI can also run `bash tool/package_linux_engines.sh` after the Flutter build
to compile and install both the worker and the standalone server CLI. A desktop
install can also use an executable next to the app (sd-cli.exe on Windows)
or the absolute path in `PRIVATELM_SD_CLI`. Set the variable before starting
the app. Use a trusted native executable from the pinned source with support
for `--disable-image-metadata`. The app does not search the shell PATH.
Apple sandbox and signing restrictions apply to auxiliary executables.

## Operation

The app requests a square PNG, drains worker output for progress and checks
the returned dimensions and PNG decoding. Desktop jobs time out after 15
minutes. Cancelling terminates the worker. Android native jobs may finish in
the background and keep the slot occupied. If the worker exits early, check
available memory, model completeness and executable permissions. Start with
a 256-pixel image on machines with limited memory.

The desktop prompt is a process argument and may be visible to local process
monitoring tools. The worker runs in a per-job temporary directory, removed
after completion. Generated images saved to chat follow normal chat retention.
Run `flutter test test/desktop_image_runner_test.dart` for the worker contract
tests. These tests use a fixture executable, so validate a real checkpoint
on the target device before deployment.

For a Linux smoke test with real weights, supply a trusted complete checkpoint.
This renders a 256-pixel image with two steps and checks PNG decoding.

```sh
PRIVATELM_SD_CLI="$PWD/build/sd-desktop/bin/sd-cli" \
PRIVATELM_SD_TEST_MODEL=/absolute/path/to/model.safetensors \
flutter test test/local_image_desktop_test.dart
```

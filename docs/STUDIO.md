# Studio (ComfyUI)

The Studio tab creates pictures and 3D objects with a ComfyUI that the app
installs and runs itself. It exists on Linux x64 only.

## Use

1. **Set up** downloads ComfyUI, Python and the PyTorch build for the card.
   Set aside about 14 GB.
2. Choose a kind and download its model. Interrupted downloads continue, and
   every file is checked against its SHA-256.
3. Write a prompt (or choose a photo for 3D) and press **Create**.

**Open ComfyUI** (top right) starts the full interface in the browser. It runs
as long as the app does. Drag a Studio picture into it to get its workflow.

| Kind | Model | License |
|---|---|---|
| Fast image | FLUX.2 klein 4B | Apache 2.0 |
| Text in image | Qwen-Image 2.1 Turbo | Qwen Research License |
| 3D object | Dust 2B | CC BY-NC 4.0 (non-commercial) |

## Graphics cards

The supported card with the most memory is used.

| Card | PyTorch |
|---|---|
| NVIDIA GTX 16 / RTX 20 and newer | CUDA 13.0 |
| NVIDIA GTX 900 and 10 series | CUDA 12.6 |
| AMD RX 5000, 6000, 7000, 9000 and Ryzen AI | ROCm 7.13 from AMD's wheel index |

Only the AMD RX 5700 XT (gfx1010) has been tested. `privatelm_amd.py` holds the
fixes that card needs: real free VRAM, bf16 text generation, int8 fallback.

## Files

Everything is in `~/.local/share/privatelm/comfyui` (`PRIVATELM_COMFY_DIR`
overrides it): `app`, `venv`, `python`, `models`, `input`, `output`. Models in
Comfy Desktop's `~/ComfyUI-Shared/models` are used as well, but never changed.

The versions are pinned in `lib/services/comfy/comfy_catalog.dart`. Changing a
pin makes the app offer the setup again; user nodes and workflows are kept.

## Tests

`flutter test test/comfy_studio_test.dart` needs no graphics card. The live
test installs and runs the real thing:

```bash
PRIVATELM_COMFY_LIVE=install,flux,qwen,dust \
  flutter test --reporter expanded test/comfy_studio_live_test.dart
```

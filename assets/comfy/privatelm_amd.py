"""PrivateLM's fixes for AMD cards. Installed as a custom node, no nodes of its own.

- ROCm reports only this process's VRAM use on some cards (seen on gfx1010), so
  ComfyUI overcommits when the desktop or a chat model also uses the card.
- Cards without bf16 generate text in fp32, which does not fit into 8 GB.
- Cards without int8 matmul in hipBLASLt fail on int8 models.
"""
import logging
import os

import torch

NODE_CLASS_MAPPINGS = {}

MARGIN = 300 * 1024**2


def _patch_free_memory(pci):
    base = f"/sys/bus/pci/devices/{pci}/mem_info_vram_"
    original = torch.cuda.mem_get_info

    def mem_get_info(device=None):
        free, total = original(device)
        try:
            with open(base + "used") as used, open(base + "total") as size:
                real = int(size.read()) - int(used.read()) - MARGIN
            free = max(0, min(free, real))
        except (OSError, ValueError):
            pass
        return free, total

    torch.cuda.mem_get_info = mem_get_info


def _patch_generate_dtype():
    import comfy.model_management
    import comfy.text_encoders.llama as llama

    original = getattr(llama, "generate_dtype", None)
    if original is None or comfy.model_management.should_use_bf16(torch.device("cuda")):
        return

    def generate_dtype(device):
        # Emulated bf16 is correct on these cards and needs half the memory.
        return torch.bfloat16 if torch.device(device).type == "cuda" else original(device)

    llama.generate_dtype = generate_dtype


def _patch_int8():
    a = torch.ones((32, 32), dtype=torch.int8, device="cuda")
    original = torch._int_mm
    try:
        if original(a, a).eq(32).all().item():
            return
    except RuntimeError:
        pass

    def int_mm(lhs, rhs):
        if not lhs.is_cuda:
            return original(lhs, rhs)
        lhs = lhs.float()
        # In blocks, so that a large output head is never held in fp32 as a whole.
        return torch.cat(
            [(lhs @ part.float()).round_().to(torch.int32) for part in rhs.split(8192, dim=1)],
            dim=1,
        )

    torch._int_mm = int_mm


if torch.version.hip and torch.cuda.is_available():
    if os.environ.get("PLM_GPU_PCI"):
        _patch_free_memory(os.environ["PLM_GPU_PCI"])
    _patch_generate_dtype()
    _patch_int8()
    logging.info("PrivateLM AMD fixes active, %.1f GB VRAM free", torch.cuda.mem_get_info()[0] / 1024**3)

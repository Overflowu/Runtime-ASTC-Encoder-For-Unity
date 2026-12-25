"""Encode and inspect the acceptance corpus with the pinned Arm astcenc 5.7.1 ABI."""

import ctypes as ct
from hashlib import sha256
from math import inf, log10
from pathlib import Path

import numpy as np


LIB = Path(__file__).resolve().parents[2] / "Assets/ASTC Encoder/Plugins/x64/astcenc-sse4.1-shared.dll"
LIB_SHA256 = "0cf8d5fc766c0babaa90977953912421c2af51cdf0db73c88a3a486711e6ab68"
PROFILES = {"Fast": 10.0, "Medium": 60.0, "Thorough": 98.0}
METRICS = {"RGB": slice(0, 3), "RGBA": slice(0, 4), "Alpha": slice(3, 4)}
MSE_FLOOR = 0.065
PSNR_CAP = 60.0


class Image(ct.Structure):
    _fields_ = [("x", ct.c_uint), ("y", ct.c_uint), ("z", ct.c_uint),
                ("type", ct.c_int), ("slices", ct.POINTER(ct.c_void_p))]


class Swizzle(ct.Structure):
    _fields_ = [(channel, ct.c_int) for channel in "rgba"]


class BlockInfo(ct.Structure):
    _fields_ = [
        ("profile", ct.c_int),
        *[(name, ct.c_uint) for name in ("x", "y", "z", "texels")],
        *[(name, ct.c_bool) for name in ("error", "constant", "hdr", "dual_plane")],
        *[(name, ct.c_uint) for name in ("partition_count", "partition_index", "dual_plane_component")],
        ("endpoint_modes", ct.c_uint * 4),
        *[(name, ct.c_uint) for name in ("color_level_count", "weight_level_count", "weight_x", "weight_y", "weight_z")],
        ("endpoints", ct.c_float * (4 * 2 * 4)),
        ("weights_plane1", ct.c_float * 216),
        ("weights_plane2", ct.c_float * 216),
        ("partitions", ct.c_uint8 * 216),
    ]


def block_bytes(size, footprint):
    return 16 * ((size + footprint - 1) // footprint) ** 2


def errors(source, decoded, channels):
    source = np.frombuffer(source, dtype=np.uint8).reshape(-1, 4)
    decoded = np.frombuffer(decoded, dtype=np.uint8).reshape(-1, 4)
    delta = np.abs(np.subtract(source, decoded, dtype=np.int16))
    squared = np.square(delta, dtype=np.int32)
    result = {}
    for metric in (("RGB",) if channels == "RGB" else METRICS):
        selection = METRICS[metric]
        sse = int(squared[:, selection].sum())
        samples = delta[:, selection].size
        result[metric] = {
            "psnr_db": 10 * log10(65025.0 * samples / sse) if sse else inf,
            "psnr_capped_db": min(PSNR_CAP, 10 * log10(65025.0 / max(MSE_FLOOR, sse / samples))),
            "sse": sse,
            "samples": samples,
            "max_byte_error": int(delta[:, selection].max()),
        }
    return result


class ArmCodec:
    def __init__(self):
        if sha256(LIB.read_bytes()).hexdigest() != LIB_SHA256:
            raise ValueError("Expected the pinned Windows x64 astcenc 5.7.1 SSE4.1 library.")
        self.lib = ct.CDLL(str(LIB))
        self.contexts = {}
        ptr, u = ct.c_void_p, ct.c_uint
        self.lib.astcenc_config_init.argtypes = [ct.c_int, u, u, u, ct.c_float, u, ptr]
        self.lib.astcenc_context_alloc.argtypes = [ptr, u, ct.POINTER(ptr), ptr]
        self.lib.astcenc_context_free.argtypes = [ptr]
        self.lib.astcenc_context_free.restype = None
        self.lib.astcenc_get_block_info.argtypes = [ptr, ptr, ct.POINTER(BlockInfo)]
        image, swizzle = ct.POINTER(Image), ct.POINTER(Swizzle)
        self.lib.astcenc_compress_image.argtypes = [ptr, image, swizzle, ptr, ct.c_size_t, u]
        self.lib.astcenc_decompress_image.argtypes = [ptr, ptr, ct.c_size_t, image, swizzle, u]
        self.lib.astcenc_compress_reset.argtypes = [ptr]
        self.lib.astcenc_decompress_reset.argtypes = [ptr]
        self.swizzle = Swizzle(0, 1, 2, 3)

    @staticmethod
    def check(code, operation):
        if code != 0:
            raise ValueError(f"astcenc {operation} returned {code}.")

    def context(self, footprint, tier=None):
        key = footprint, tier
        if key not in self.contexts:
            # Opaque storage for astcenc_config in the fingerprinted library.
            config = (ct.c_uint64 * 256)()
            ptr = ct.c_void_p()
            flags = 1 << 4 if tier is None else 0
            self.check(self.lib.astcenc_config_init(1, footprint, footprint, 1, PROFILES.get(tier, 0.0),
                                                   flags, config), "config")
            self.check(self.lib.astcenc_context_alloc(config, 1, ct.byref(ptr), None), "context allocation")
            self.contexts[key] = ptr
        return self.contexts[key]

    def encode(self, source, size, footprint, tier):
        if len(source) != size ** 2 * 4 or tier not in PROFILES:
            raise ValueError("Expected square RGBA8 input and an acceptance preset.")
        pixels = ct.create_string_buffer(source, len(source))
        slices = (ct.c_void_p * 1)(ct.addressof(pixels))
        image = Image(size, size, 1, 0, slices)
        raw = ct.create_string_buffer(block_bytes(size, footprint))
        context = self.context(footprint, tier)
        self.check(self.lib.astcenc_compress_image(context, ct.byref(image), ct.byref(self.swizzle),
                                                  raw, len(raw), 0), "compress")
        self.check(self.lib.astcenc_compress_reset(context), "compression reset")
        return raw.raw

    def decode(self, payload, size, footprint):
        if len(payload) != block_bytes(size, footprint):
            raise ValueError(f"Wrong {footprint}×{footprint} payload length for {size}².")
        raw = ct.create_string_buffer(payload, len(payload))
        context = self.context(footprint)
        block = BlockInfo()
        for offset in range(0, len(raw), 16):
            self.check(self.lib.astcenc_get_block_info(context, ct.byref(raw, offset), ct.byref(block)), "block info")
            if block.error or block.hdr:
                raise ValueError(f"Invalid LDR ASTC block at index {offset // 16}.")
        decoded = ct.create_string_buffer(size ** 2 * 4)
        slices = (ct.c_void_p * 1)(ct.addressof(decoded))
        image = Image(size, size, 1, 0, slices)
        self.check(self.lib.astcenc_decompress_image(context, raw, len(raw), ct.byref(image),
                                                    ct.byref(self.swizzle), 0), "decompress")
        self.check(self.lib.astcenc_decompress_reset(context), "decompression reset")
        return decoded.raw

    def __enter__(self):
        return self

    def __exit__(self, *_):
        for context in self.contexts.values():
            self.lib.astcenc_context_free(context)
        self.contexts.clear()

"""Verify and stage the fixed 1024×1024 ASTC standard corpus."""

import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
from uuid import uuid4

import numpy as np
from PIL import Image


ROOT = Path(__file__).resolve().parents[2]
MANIFEST = ROOT / "docs/benchmarks/astc-standard-corpus-v1.json"
ARM_IMAGES = ROOT / "ThirdParty/astc-encoder/Test/Images"
SIZE = 1024
FOOTPRINTS = {
    "4x4", "5x4", "5x5", "6x5", "6x6", "8x5", "8x6", "8x8",
    "10x5", "10x6", "10x8", "10x10", "12x10", "12x12",
}


def rgba8(red, green, blue, alpha, shape):
    channels = [np.broadcast_to(np.asarray(c), shape) for c in (red, green, blue, alpha)]
    return np.rint(np.clip(np.stack(channels, axis=-1), 0, 255)).astype(np.uint8)


def draw_ui(sample, x, y):
    # Repeated controls at several grid offsets put sharp edges both inside and across ASTC blocks.
    u, v = x % 127, y % 113
    if sample == "icons":
        dx, dy = abs(u - 63), abs(v - 57)
        icon = ((dx < 10) & (dy < 34)) | ((dx < 35) & (dy < 9))
        frame = (dx < 52) & (dy < 48) & ((dx > 48) | (dy > 44))
        return np.where(icon, 249, 30), np.where(frame, 233, 39), np.where(icon | frame, 138, 51), 255
    if sample == "glyphs":
        glyphs = {
            "A": (14, 17, 17, 31, 17, 17, 17), "S": (15, 16, 16, 14, 1, 1, 30),
            "T": (31, 4, 4, 4, 4, 4, 4), "C": (15, 16, 16, 16, 16, 16, 15),
        }
        scale = 2 + (y // 113) % 4
        grid_x, grid_y = u // scale, v // scale
        word = np.asarray(list(glyphs.values()))
        slots = grid_x // 6
        rows = np.minimum(grid_y, 6)
        bits = word[np.minimum(slots, 3), rows]
        ink = (grid_y < 7) & (slots < 4) & (((bits >> (5 - grid_x % 6)) & 1) != 0)
        ink = ink & (grid_x % 6 != 0)
        # Bit 4 is the leftmost pixel after the one-column side bearing.
        return np.where(ink, 252, 23), np.where(ink, 245, 20), np.where(ink, 234, 48), 255
    track = (v > 48) & (v < 67) & (u > 9) & (u < 118)
    fill = track & (u < 35 + (y // 113) * 8)
    check = (abs(v - u + 23) < 2) & (u > 24) & (u < 63)
    return np.where(check, 246, 27), np.where(fill | check, 220, 39), np.where(track, 209, 59), 255


def draw_gradient(sample, u, v):
    if sample == "sky":
        return 22 + 145 * v, 80 + 121 * v, 146 + 82 * v + 8 * u, 255
    if sample == "skin":
        radial = np.maximum(0, 1 - (5 * (u - 0.45) ** 2 + 3 * (v - 0.45) ** 2))
        return 137 + 101 * radial, 72 + 112 * radial, 57 + 98 * radial, 255
    return 23 + 193 * (u + v) / 2, 12 + 169 * (1 - (1 - u) * (1 - v)), 41 + 139 * u * v, 255


def draw_alpha(sample, x, y):
    dx = x % 137 - 68
    dy = y % 127 - 63
    radius = np.hypot(dx, dy)
    if sample == "rings":
        opacity = 255 * np.clip((4 - abs(radius - 36)) / 3, 0, 1)
        return 230, 174 - dy, 99 + dx, opacity
    if sample == "glass":
        edge = np.maximum(abs(dx), abs(dy))
        opacity = 173 * np.clip((52 - edge) / 14, 0, 1) + 60 * np.clip((18 - radius) / 18, 0, 1)
        return 63 - dx / 2, 184 - dy / 2, 235, opacity
    blade = (dx + 0.4 * dy) ** 2 / 800 + dy**2 / 2200
    opacity = 255 * np.clip((1 - blade) * 9, 0, 1)
    veins = abs(dx + 0.4 * dy) < 1.5
    return 60 + veins * 68, 144 + dy + veins * 28, 57 + dx / 2, opacity


def draw_normal(sample, x, y):
    if sample == "bevel":
        nx = np.clip((x % 151 - 75) / 35, -1, 1) * (abs(x % 151 - 75) > 42)
        ny = np.clip((y % 129 - 64) / 40, -1, 1) * (abs(y % 129 - 64) > 41)
    elif sample == "weave":
        nx = np.sin(x / 3 + y / 17) * (0.65 + 0.25 * np.cos(y / 9))
        ny = np.cos(y / 3 - x / 14) * (0.75 + 0.20 * np.sin(x / 8))
    else:
        nx = np.sin(x / 23 + np.sin(y / 41) * 2) + 0.3 * np.cos((x - y) / 9)
        ny = np.sin(y / 33 + np.cos(x / 19)) + 0.3 * np.sin((x + y) / 7)
    length = np.sqrt(1 + nx**2 + ny**2)
    return 127.5 * (1 + nx / length), 127.5 * (1 + ny / length), 127.5 * (1 + 1 / length), 255


def draw_orm(sample, x, y, u, v):
    if sample == "plates":
        return 150 + (1 - u) * 105, 61 + (y % 173) * 1.1, np.where((x + 2 * y) % 167 < 83, 247, 11), 255
    if sample == "weathered":
        # Three distinct spatial frequencies and orientations.
        return 183 + 63 * np.sin(x / 39 + y / 23), 119 + 99 * np.cos(x / 13 - y / 47), 120 + 119 * np.sin(x / 7 + y / 71), 255
    occlusion = 170 + 69 * np.cos(y / 54) * np.cos(x / 28)
    smoothness = 80 + 164 * (((x ^ y) & 64) != 0)
    return occlusion, 43 + 153 * v**2, np.where((x % 191 < 75) & (y % 151 > 41), 255, 0), smoothness


def read_rgbe(path):
    # Arm HDRIHaven sources use the Radiance RGBE per-row, per-channel RLE encoding.
    with path.open("rb") as stream:
        first_line = stream.readline()
        if first_line.rstrip() != b"#?RADIANCE":
            raise ValueError(f"Unsupported Radiance signature in {path}.")
        for line in stream:
            if not line.strip():
                break
        vertical, height, horizontal, width = stream.readline().split()
        height, width = int(height), int(width)
        if (vertical, horizontal) != (b"-Y", b"+X") or not 8 <= width <= 32767:
            raise ValueError(f"Unsupported Radiance dimensions in {path}.")
        rgbe = np.empty((height, width, 4), dtype=np.uint8)
        for row in rgbe:
            if stream.read(4) != b"\x02\x02" + width.to_bytes(2, "big"):
                raise ValueError(f"Unsupported Radiance scanline in {path}.")
            for channel in row.T:
                index = 0
                while index < width:
                    code = int.from_bytes(stream.read(1), "big")
                    count = code - 128 if code > 128 else code
                    if count == 0 or index + count > width:
                        raise ValueError(f"Invalid Radiance run in {path}.")
                    data = stream.read(1 if code > 128 else count)
                    if len(data) != (1 if code > 128 else count):
                        raise ValueError(f"Truncated Radiance run in {path}.")
                    channel[index:index + count] = np.frombuffer(data, dtype=np.uint8)
                    index += count
        exponent = rgbe[:, :, 3].astype(np.int32)
        scale = np.where(exponent == 0, 0, np.ldexp(1.0, exponent - 136))
        return rgbe[:, :, :3] * scale[:, :, None]


def file_pixels(asset):
    path = ARM_IMAGES / asset["path"]
    if sha256(path.read_bytes()).hexdigest() != asset["source_sha256"]:
        raise ValueError(f"Source hash mismatch for {path}.")
    if path.suffix == ".hdr":
        pixels = read_rgbe(path)
        height, width = pixels.shape[:2]
        coord = 2 * np.arange(SIZE) + 1
        x, y = coord * width // (2 * SIZE), coord * height // (2 * SIZE)
        result = np.ones((SIZE, SIZE, 4), dtype="<f2")
        result[:, :, :3] = np.clip(pixels[y[:, None], x], 0, 65504)
        return result
    with Image.open(path) as image:
        pixels = np.asarray(image.convert("RGBA"))
    height, width = pixels.shape[:2]
    # Mirror tiles to retain the original photograph's high-frequency detail at native texel scale.
    def mirror_index(length):
        coord = np.arange(SIZE) % (2 * length)
        return np.minimum(coord, 2 * length - 1 - coord)
    return pixels[mirror_index(height)[:, None], mirror_index(width)]


def make_pixels(asset):
    if "path" in asset:
        pixels = file_pixels(asset)
    else:
        y, x = np.ogrid[:SIZE, :SIZE]
        u, v = x / (SIZE - 1), y / (SIZE - 1)
        kind, sample = asset["id"].split("-", 1)
        if kind == "hdr":
            light = np.exp(-15 * ((u - 0.23) ** 2 + (v - 0.32) ** 2))
            shadow = 0.002 + 0.018 * u * v
            color = (shadow + light * 38, shadow + light * 13, shadow + light * 4)
            pixels = np.ones((SIZE, SIZE, 4), dtype="<f2")
            pixels[:, :, :3] = np.stack(color, axis=-1)
        else:
            generators = {
                "ui": (draw_ui, (x, y)), "gradient": (draw_gradient, (u, v)),
                "alpha": (draw_alpha, (x, y)), "normal": (draw_normal, (x, y)),
                "orm": (draw_orm, (x, y, u, v)),
            }
            draw, args = generators[kind]
            pixels = rgba8(*draw(sample, *args), shape=(SIZE, SIZE))
    return pixels[::-1].tobytes()


def load_manifest():
    manifest = json.loads(MANIFEST.read_bytes())
    expected = dict.fromkeys(("ui", "gradient", "alpha", "normal", "orm", "natural", "hdr"), 3)
    assets = manifest["assets"]
    if (manifest["version"] != 1 or manifest["size"] != SIZE
            or Counter(asset["category"] for asset in assets) != expected
            or len({asset["id"] for asset in assets}) != len(assets)):
        raise ValueError("Unexpected corpus version, asset size, category counts or duplicate ID.")
    return assets


def verify(asset):
    data = make_pixels(asset)
    digest = sha256(data).hexdigest()
    if digest != asset["input_sha256"]:
        raise ValueError(f"Fixed input hash mismatch for {asset['id']}.")
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("asset", nargs="?")
    parser.add_argument("output", nargs="?", type=Path)
    parser.add_argument("--verify", action="store_true", help="Check all frozen input hashes.")
    parser.add_argument("--block", choices=sorted(FOOTPRINTS), default="4x4")
    parser.add_argument("--api", choices=("Vulkan", "OpenGLES3"), default="Vulkan")
    parser.add_argument("--include-mips", action="store_true")
    args = parser.parse_args()
    try:
        assets = load_manifest()
        if args.verify:
            for asset in assets:
                verify(asset)
            print(f"Verified {len(assets)} fixed {SIZE}×{SIZE} inputs.")
            return
        if args.asset is None or args.output is None:
            parser.error("asset and output are required when staging a case.")
        asset = next((item for item in assets if item["id"] == args.asset), None)
        if asset is None:
            parser.error(f"Unknown case {args.asset}.")
        data = verify(asset)
        width, height = map(int, args.block.split("x"))
        case = {
            "Standard": True, "AssetId": asset["id"],
            "Fixture": f"standard-{asset['id']}-{asset['channels'].lower()}",
            "Category": asset["category"], "SourceProfile": asset["source_profile"],
            "InputSha256": asset["input_sha256"], "RunId": uuid4().hex, "Size": SIZE,
            "ExpectedApi": args.api, "BlockWidth": width, "BlockHeight": height,
            "IncludeMips": args.include_mips,
        }
        if asset["category"] == "normal":
            case["NormalChannels"] = "rg"
        args.output.mkdir(parents=True, exist_ok=False)
        (args.output / "input.rgba").write_bytes(data)
        (args.output / "case.json").write_text(json.dumps(case, indent=2) + "\n", encoding="utf-8")
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()

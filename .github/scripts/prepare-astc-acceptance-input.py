"""Stage frozen RGBA8 pixels and case.json for the Android direct benchmark."""

from argparse import ArgumentParser
from hashlib import sha256
import json
from pathlib import Path
from uuid import uuid4

import numpy as np
from PIL import Image


ROOT = Path(__file__).resolve().parents[2]
MANIFEST = ROOT / "docs/benchmarks/general-corpus-v1.json"

FREQUENCY_DIGESTS = {
    "high-checker-noise-rgb": "66aa5fa21b3d749e0e2ee5c87db32e64a22eaecc01078570a7cfa53af67e2901",
    "high-checker-noise-rgba": "cf85d9cc558505bcd83b7d43db39f0b7712ff76bc63795df4c51e747d29d4d23",
    "low-gradient-rgb": "3a3db287600573cd9c9f35262e26774ebc9499e82d217d0d8a647437de310700",
    "low-gradient-rgba": "6d70f2bbb6de3d46b52d47cb88f21e7205d174b75b4e941299ab0ff5f4f42201",
    "mid-wave-rgb": "21d069d701ac7b948da2cd1f67a38813f720cc9fa4c95466240a69db40d4dc83",
    "mid-wave-rgba": "6602158bfd9ba0b3ef8a0911c604d30de75d19d6b195017ddd5cd1c808c18922",
}


def frequency_pixels(fixture, size):
    # Mirrors AstcCorpusBenchmark.CreatePixels. The hashes catch fixture drift.
    kind, channels = fixture.rsplit("-", 1)
    pixels = bytearray()
    for y in range(size):
        v = y * 255 // (size - 1)
        for x in range(size):
            u = x * 255 // (size - 1)
            if kind == "low-gradient":
                red, green, blue = (3 * u + v + 32) // 5, (u + 3 * v + 64) // 5, (u + v + 128) // 3
                alpha = (u + v + 64) // 3
            else:
                if kind == "mid-wave":
                    detail = 255 - abs(((3 * x + 5 * y) & 511) - 255)
                else:
                    checker = ((x ^ y) & 1) * 255
                    noise = ((x + y * size + 1) * 747796405 + 2891336453) & 0xFFFFFFFF
                    noise = ((noise ^ (noise >> 16)) * 277803737) & 0xFFFFFFFF
                    noise ^= noise >> 22
                    detail = (checker + (noise & 255)) // 2
                # C# truncates negative integer division toward zero.
                red, green = int((u + detail) / 2), int((v + 255 - detail) / 2)
                blue, alpha = int((u + v + 2 * detail) / 4), int((3 * detail + 255 - v) / 4)
            pixels.extend((red & 255, green & 255, blue & 255, (alpha & 255) if channels == "rgba" else 255))
    return bytes(pixels)


def prepare(manifest, asset_id, size, split, reverse):
    case = dict(AssetId=asset_id, Size=size, ReverseOrder=reverse, RunId=uuid4().hex,
                PngSet="", PngSha256="", PngWidth=0, PngHeight=0, PngName="")
    if split == "development" and asset_id in FREQUENCY_DIGESTS and size == 512:
        pixels = frequency_pixels(asset_id, size)
        expected = FREQUENCY_DIGESTS[asset_id]
        case.update(Fixture=asset_id)
    else:
        asset = next((item for item in manifest["assets"] if item["id"] == asset_id), None)
        if asset is None or asset["split"] != split or size not in asset["sizes"]:
            raise ValueError(f"Unknown {split} case {asset_id} at {size}×{size}.")
        path = ROOT / asset["path"]
        png_sha = sha256(path.read_bytes()).hexdigest()
        if png_sha != asset["source_sha256"]:
            raise ValueError(f"Frozen PNG hash mismatch for {path}.")
        with Image.open(path) as image:
            width, height = image.size
            if [width, height] != asset["source_size"]:
                raise ValueError(f"Frozen dimensions mismatch for {path}.")
            centers = 2 * np.arange(size) + 1
            x, y = centers * width // (2 * size), centers * height // (2 * size)
            pixels = np.asarray(image.convert("RGBA"))[::-1][y[:, None], x].tobytes()
        expected = asset["rgba8_sha256_by_size"][str(size)]
        case.update(Fixture=f"png-{png_sha}-{asset['channel_mode'].lower()}", PngName=path.name,
                    PngSha256=png_sha, PngSet=split, PngWidth=width, PngHeight=height)
    actual = sha256(pixels).hexdigest()
    if actual != expected:
        raise ValueError(f"Frozen RGBA8 hash mismatch for {asset_id} at {size}×{size}.")
    if case["Fixture"].endswith("-rgb") and pixels[3::4] != b"\xff" * size ** 2:
        raise ValueError(f"RGB case {asset_id} contains nonopaque alpha.")
    case["InputSha256"] = actual
    return case, pixels


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("asset", nargs="?")
    parser.add_argument("size", nargs="?", type=int)
    parser.add_argument("out", nargs="?", type=Path)
    parser.add_argument("--split", choices=("development", "holdout"), default="development")
    parser.add_argument("--reverse", action="store_true")
    parser.add_argument("--verify", action="store_true", help="Verify all frozen bytes without encoding or staging.")
    args = parser.parse_args()
    manifest = json.loads(MANIFEST.read_bytes())
    try:
        if args.verify:
            cases = [(item["id"], size, item["split"])
                     for item in manifest["assets"] for size in item["sizes"]]
            cases.extend((asset, 512, "development") for asset in FREQUENCY_DIGESTS)
            for asset, size, split in cases:
                prepare(manifest, asset, size, split, False)
            print(f"Verified {len(cases)} frozen RGBA8 inputs.")
        else:
            if args.asset is None or args.size is None or args.out is None:
                parser.error("asset, size and out are required when staging a case.")
            case, pixels = prepare(manifest, args.asset, args.size, args.split, args.reverse)
            args.out.mkdir(parents=True, exist_ok=True)
            (args.out / "input.rgba").write_bytes(pixels)
            (args.out / "case.json").write_text(json.dumps(case, indent=2) + "\n", encoding="utf-8")
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()

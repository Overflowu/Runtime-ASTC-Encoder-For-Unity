"""Audit Xiaomi ASTC captures against ASTC_GPU_Quality_Performance_Standard.md."""

from argparse import ArgumentParser
from collections import defaultdict
import ctypes as ct
from hashlib import sha256
import json
import math
from pathlib import Path
import re

import numpy as np

from astc_acceptance_arm import ArmCodec, BlockInfo, Image, LIB_SHA256, Swizzle


CORPUS = Path(__file__).resolve().parents[2] / "docs/benchmarks/astc-standard-corpus-v1.json"
CATEGORIES = ("ui", "gradient", "alpha", "normal", "orm", "natural", "hdr")
TIERS = ("Fast", "Medium", "Thorough")
SQUARES = ((4, 4), (5, 5), (6, 6), (8, 8), (10, 10), (12, 12))
FOOTPRINTS = (*SQUARES, (5, 4), (6, 5), (8, 5), (8, 6), (10, 5), (10, 6), (10, 8), (12, 10))
SPARK_BLOCKS = SQUARES[:3]
SPARK_REVISION = "2631cc8b73b6b2566e78bcf2246a4135c6d22cca"
PROFILE_IDS = {"srgb": 0, "linear": 1, "hdr": 3}
TIMERS = {"Vulkan": "Vulkan GPU timestamps", "OpenGLES3": "GL_EXT_disjoint_timer_query"}
# RGB PSNR, min-channel PSNR, SSIM, normal mean, normal P99, mPSNR, block RMSE.
ARM_LIMITS = {
    "Fast": ((-1.8, -2.2, -0.015, 1.00, 3.50, -2.0, 1.60), (-2.5, -3.0, -0.025, 1.50, 5.00, -2.8, 1.75)),
    "Medium": ((-0.8, -1.0, -0.006, 0.40, 1.50, -1.0, 1.25), (-1.2, -1.5, -0.012, 0.70, 2.50, -1.5, 1.35)),
    "Thorough": ((-0.3, -0.4, -0.002, 0.20, 0.80, -0.4, 1.10), (-0.6, -0.8, -0.005, 0.35, 1.20, -0.8, 1.15)),
}
PERFORMANCE_LIMITS = {"Fast": (1.5, 1.3), "Medium": (5.0, 4.0), "Thorough": (20.0, 18.0)}
MINIMUM_MPIX_S = {"Fast": 700, "Medium": 210, "Thorough": 52}
STREAMING_P95_LIMIT_MS = 2.5
WARMUP_COUNT = 5
SAMPLE_COUNT = 21


def block_name(block):
    return f"{block[0]}x{block[1]}"


def dimensions(label):
    match = re.fullmatch(r"(?:ASTC_)?(\d+)x(\d+)", label)
    result = tuple(map(int, match.groups())) if match else ()
    if result not in FOOTPRINTS:
        raise ValueError(f"Unsupported footprint {label!r}.")
    return result


def payload_size(size, block):
    return 16 * math.ceil(size / block[0]) * math.ceil(size / block[1])


class StandardCodec(ArmCodec):
    def context_for(self, block, profile, encode, normal):
        key = block, profile, encode, normal
        if key not in self.contexts:
            config = (ct.c_uint64 * 256)()
            context = ct.c_void_p()
            flags = (1 if normal else 0) if encode else (1 << 4)
            self.check(self.lib.astcenc_config_init(PROFILE_IDS[profile], *block, 1, 60.0, flags, config), "config")
            self.check(self.lib.astcenc_context_alloc(config, 1, ct.byref(context), None), "context allocation")
            self.contexts[key] = context
        return self.contexts[key]

    @staticmethod
    def image(pixels, size, count, profile):
        buffer = ct.create_string_buffer(pixels, count)
        slices = (ct.c_void_p * 1)(ct.addressof(buffer))
        return buffer, Image(size, size, 1, int(profile == "hdr"), slices)

    def reference(self, source, size, block, profile, normal_channels):
        pixels, image = self.image(source, size, len(source), profile)
        raw = ct.create_string_buffer(payload_size(size, block))
        swizzle = self.swizzle
        if normal_channels:
            x, y = ("rgba".index(channel) for channel in normal_channels)
            swizzle = Swizzle(y, y, y, x)
        context = self.context_for(block, profile, True, bool(normal_channels))
        self.check(self.lib.astcenc_compress_image(context, ct.byref(image), ct.byref(swizzle),
                                                  raw, len(raw), 0), "compress")
        self.check(self.lib.astcenc_compress_reset(context), "compression reset")
        return raw.raw

    def inspect_and_decode(self, payload, size, block, profile):
        if len(payload) != payload_size(size, block):
            raise ValueError(f"Wrong payload length for {size}² {block_name(block)}.")
        raw = ct.create_string_buffer(payload, len(payload))
        context = self.context_for(block, profile, False, False)
        blockinfo = BlockInfo()
        invalid = 0
        for offset in range(0, len(raw), 16):
            self.check(self.lib.astcenc_get_block_info(context, ct.byref(raw, offset), ct.byref(blockinfo)), "block info")
            header = payload[offset] | payload[offset + 1] << 8
            fp16_void = (header & 0x3ff) == 0x3fc
            invalid += int(blockinfo.error or (profile != "hdr" and (blockinfo.hdr or fp16_void)))
        if invalid:
            return invalid, None
        byte_count = size * size * (8 if profile == "hdr" else 4)
        pixels, image = self.image(b"", size, byte_count, profile)
        self.check(self.lib.astcenc_decompress_image(context, raw, len(raw), ct.byref(image),
                                                    ct.byref(self.swizzle), 0), "decompress")
        self.check(self.lib.astcenc_decompress_reset(context), "decompression reset")
        return invalid, pixels.raw


def psnr(mse, peak=255.0):
    return 10.0 * math.log10(peak * peak / mse) if mse > 0.0 else math.inf


def percentile(values, fraction):
    return float(np.quantile(values, fraction))


def ssim(source, decoded):
    # Wang et al. SSIM, 11×11 Gaussian at sigma 1.5, valid window centers.
    radius = min(5, (min(source.shape[:2]) - 1) // 2)
    offsets = np.arange(-radius, radius + 1)
    weights = np.exp(-(offsets * offsets) / (2 * 1.5 ** 2))
    weights /= weights.sum()
    height, width = source.shape[:2]
    valid_height, valid_width = height - 2 * radius, width - 2 * radius

    def blur(plane):
        horizontal = sum(weight * plane[:, i:i + valid_width] for i, weight in enumerate(weights))
        return sum(weight * horizontal[i:i + valid_height] for i, weight in enumerate(weights))

    scores = []
    for a, b in zip(source.transpose(2, 0, 1), decoded.transpose(2, 0, 1)):
        mean_a, mean_b = blur(a), blur(b)
        var_a = np.maximum(0.0, blur(a * a) - mean_a * mean_a)
        var_b = np.maximum(0.0, blur(b * b) - mean_b * mean_b)
        cov = blur(a * b) - mean_a * mean_b
        c1, c2 = (0.01 * 255) ** 2, (0.03 * 255) ** 2
        scores.append(float(np.mean((2 * mean_a * mean_b + c1) * (2 * cov + c2) /
                                    ((mean_a * mean_a + mean_b * mean_b + c1) * (var_a + var_b + c2)))))
    return float(np.mean(scores))


def block_rmse_p99(squared, block):
    width, height = block
    x = np.arange(0, squared.shape[1], width)
    y = np.arange(0, squared.shape[0], height)
    sums = np.add.reduceat(np.add.reduceat(squared.sum(axis=2), y, axis=0), x, axis=1)
    counts = np.minimum(squared.shape[0] - y, height)[:, None] * np.minimum(squared.shape[1] - x, width)
    return percentile(np.sqrt(sums / (counts * squared.shape[2])), 0.99)


def normal_directions(components):
    xy = components * (2.0 / 255.0) - 1.0
    z = np.sqrt(np.maximum(0.0, 1.0 - np.sum(xy * xy, axis=2, keepdims=True)))
    vectors = np.concatenate((xy, z), axis=2)
    return vectors / np.linalg.norm(vectors, axis=2, keepdims=True)


def metrics(source, decoded, size, block, profile, channels, source_xy=None, decoded_xy=None):
    if profile == "hdr":
        shape = size, size, 4
        src = np.frombuffer(source, dtype="<f2").reshape(shape).astype(np.float64)[..., :3]
        dst = np.frombuffer(decoded, dtype="<f2").reshape(shape).astype(np.float64)[..., :3]
        finite = np.isfinite(src) & np.isfinite(dst)
        valid_count = int(finite.sum())
        if valid_count == 0:
            raise ValueError("HDR output has no finite RGB comparisons.")
        src, dst = (np.clip(np.where(finite, value, 0.0), 0.0, 65504.0) for value in (src, dst))
        sse = 0.0
        for stops in range(-4, 5):
            # Mirrors mpsnr_operator in astcenccli_error_metrics.cpp, in normalized code values.
            a, b = (np.minimum(1.0, np.power(value * 2.0 ** stops, 1.0 / 2.2)) for value in (src, dst))
            sse += float(np.square(a - b).sum())
        mpsnr = psnr(sse / (9 * valid_count), 1.0)
        return {"mpsnr_db": mpsnr, "quality_psnr_db": mpsnr,
                "block_rmse_p99": block_rmse_p99(np.square(src - dst), block),
                "nonfinite_rgb_values": int(finite.size - valid_count)}

    selection = ["rgba".index(channel) for channel in channels.lower()]
    src, dst = (np.frombuffer(data, dtype=np.uint8).reshape(size, size, 4).astype(np.float64)
                for data in (source, decoded))
    if source_xy:
        src = src[..., ["rgba".index(channel) for channel in source_xy]]
        dst = dst[..., ["rgba".index(channel) for channel in decoded_xy]]
    else:
        src, dst = src[..., selection], dst[..., selection]
    squared = np.square(src - dst)
    result = {"quality_psnr_db": psnr(float(np.mean(squared))), "ssim": ssim(src, dst),
              "block_rmse_p99": block_rmse_p99(squared, block)}
    if source_xy:
        dot = np.sum(normal_directions(src) * normal_directions(dst), axis=2)
        angle = np.degrees(np.arccos(np.clip(dot, -1.0, 1.0)))
        result.update(normal_mean_deg=float(angle.mean()), normal_p99_deg=percentile(angle, 0.99))
    else:
        result["psnr_rgb_db"] = psnr(float(np.mean(squared[..., :3])))
        result["min_channel_psnr_db"] = psnr(float(np.max(squared.mean(axis=(0, 1)))))
    return result


def read_json(path):
    return json.loads(path.read_bytes())


def validate_capture(folder, manifest, manifest_digest, category_override):
    config = read_json(folder / "case.json")
    report_path = folder / "report.json"
    report = read_json(report_path)
    metadata_path = folder / "direct-run.json"
    metadata = read_json(metadata_path) if metadata_path.exists() else {}
    if metadata and metadata["ReportSha256"].lower() != sha256(report_path.read_bytes()).hexdigest():
        raise ValueError(f"Report hash differs from the runner metadata in {folder}.")
    source = (folder / "input.rgba").read_bytes()
    digest = sha256(source).hexdigest()
    if config["AssetId"] != report["AssetId"] or config["Size"] != report["Size"] or config["RunId"] != report["RunId"]:
        raise ValueError(f"Case identity differs from the player report in {folder}.")
    if digest != config["InputSha256"]:
        raise ValueError(f"Source hash differs from the case in {folder}.")
    if config.get("ExpectedApi", report["Api"]) != report["Api"]:
        raise ValueError(f"Unexpected graphics API in {folder}.")
    asset = manifest.get(config["AssetId"])
    category = config.get("Category") or category_override
    if category not in CATEGORIES:
        raise ValueError(f"Missing or invalid Category in {folder}. Use --category for legacy diagnostics.")
    legacy_channels = "rgb" if config.get("Fixture", "").endswith("-rgb") else "rgba"
    channels = config.get("Channels", asset["channels"] if asset else legacy_channels).lower()
    profile = config.get("SourceProfile", "hdr" if category == "hdr" else "linear").lower()
    if profile not in PROFILE_IDS or (profile == "hdr") != (category == "hdr"):
        raise ValueError(f"Invalid source profile {profile} for {category} in {folder}.")
    if channels not in ("rgb", "rgba", "rg") or (channels == "rg" and category != "normal"):
        raise ValueError(f"Invalid channels {channels} for {category} in {folder}.")
    if len(source) != report["Size"] ** 2 * (8 if profile == "hdr" else 4):
        raise ValueError(f"Invalid pixel count for {profile} in {folder}.")
    frozen = bool(asset and asset["input_sha256"] == digest and config["Size"] == 1024 and
                  asset["category"] == category and asset["source_profile"] == profile and
                  asset["channels"].lower() == channels and config.get("Category") is not None)
    if frozen and metadata and metadata["ManifestSha256"].lower() != manifest_digest:
        raise ValueError(f"Corpus hash differs from the runner metadata in {folder}.")
    return config, report, metadata, source, digest, category, profile, channels, frozen


def sample_summary(values, failure=None):
    samples = len(values) if isinstance(values, list) else 0
    summary = {"samples": samples, "failure": failure or None}
    if not samples:
        return summary
    if not all(type(value) in (int, float) and math.isfinite(value) and value > 0 for value in values):
        summary["failure"] = failure or "Invalid timing sample."
        return summary
    summary.update(p50_ms=percentile(values, 0.5), p95_ms=percentile(values, 0.95))
    return summary


def complete_timing(summary, expected_samples=None):
    return ("p50_ms" in summary and not summary.get("failure") and
            (expected_samples is None or summary["samples"] == expected_samples))


def timing_summary(report, row, artifact):
    summary = sample_summary(row.get("DeviceMs"), row.get("Failure"))
    paired = sample_summary(row.get("PairedSparkMs"))
    summary["protocol_verified"] = False
    summary["spark_protocol_verified"] = False
    if "p50_ms" not in summary:
        return summary
    summary["mpix_s"] = report["Size"] ** 2 / (summary["p50_ms"] * 1000)
    if "p50_ms" in paired:
        summary["spark_p50_ms"] = paired["p50_ms"]
        summary["spark_p95_ms"] = paired["p95_ms"]
        summary["spark_ratio"] = summary["p50_ms"] / summary["spark_p50_ms"]
    sequence = report.get("SampleOrder")
    pairs = (isinstance(sequence, list) and complete_timing(paired, SAMPLE_COUNT) and
             sequence.count(artifact) == SAMPLE_COUNT and
             all(i > 0 and sequence[i - 1] == "Spark" for i, label in enumerate(sequence) if label == artifact))
    thermal_start, thermal_max = row.get("ThermalStart"), row.get("ThermalMax")
    summary["protocol_verified"] = (
        complete_timing(summary, report.get("Iterations")) and report.get("DeviceModel") == "Xiaomi 23127PN0CC" and
        report.get("Api") in TIMERS and
        report.get("TimerMethod") == TIMERS[report["Api"]] and
        report.get("TimingBoundary") == "public-direct-encode-and-texture-copy" and
        report.get("Warmup") == WARMUP_COUNT and isinstance(report.get("Iterations"), int) and
        isinstance(thermal_start, int) and isinstance(thermal_max, int) and 0 <= thermal_start <= thermal_max < 2)
    summary["spark_protocol_verified"] = (summary["protocol_verified"] and summary["samples"] == SAMPLE_COUNT and
                                          pairs and report.get("SparkRevision") == SPARK_REVISION)
    return summary


def audit_capture(folder, blocks, codec, references, decoded_metrics, manifest, manifest_digest, category_override):
    config, report, metadata, source, digest, category, profile, channels, frozen = validate_capture(
        folder, manifest, manifest_digest, category_override)
    size = report["Size"]
    source_xy = config.get("NormalChannels", "rg").lower() if category == "normal" else None
    if source_xy and not re.fullmatch(r"[rgba]{2}", source_xy):
        raise ValueError(f"Invalid normal swizzle in {folder}.")

    def measure_payload(payload, payload_digest, block, decoded_xy):
        key = digest, size, block, profile, channels, source_xy, decoded_xy, payload_digest
        if key not in decoded_metrics:
            invalid, decoded = codec.inspect_and_decode(payload, size, block, profile)
            measured = {} if invalid else metrics(source, decoded, size, block, profile, channels, source_xy, decoded_xy)
            decoded_metrics[key] = invalid, measured
        return decoded_metrics[key]

    rows = []
    for row in report["Cases"]:
        artifact = row["ArtifactId"]
        if not re.fullmatch(r"[a-zA-Z0-9_-]+", artifact):
            raise ValueError(f"Invalid artifact name {artifact!r} in {folder}.")
        block = dimensions(row["Block"])
        if config.get("Standard") and block != (config["BlockWidth"], config["BlockHeight"]):
            raise ValueError(f"Unexpected footprint {row['Block']} in {folder}.")
        if block not in blocks:
            continue
        is_spark = row.get("Mode") == "Spark" or artifact == "Spark"
        tier = "Spark" if is_spark else row["Quality"]
        if tier not in (*TIERS, "Spark"):
            continue
        row_output = {"asset": report["AssetId"], "category": category, "profile": profile, "channels": channels,
                      "api": report["Api"], "device": report["DeviceModel"], "block": block_name(block), "tier": tier,
                      "size": size, "frozen_input": frozen, "source_sha256": digest, "capture": str(folder),
                      "artifact": artifact, "apk_sha256": metadata.get("ApkSha256"),
                      "failure": row.get("Failure")}
        if row.get("InputSha256") != digest:
            raise ValueError(f"Input SHA-256 differs in {folder}/{artifact}.")
        timing = timing_summary(report, row, artifact)
        arm_timing = sample_summary(report.get("ArmMedium4ThreadMs"), report.get("ArmMediumFailure"))
        if complete_timing(arm_timing, SAMPLE_COUNT):
            row_output["arm_4_threads_ms"] = arm_timing["p50_ms"]
        for key, values, failure in (("full_mip", "FullMipDeviceMs", "FullMipFailure"),
                                     ("streaming", "StreamingFrameMs", "StreamingFailure"),
                                     ("delivery", "DeliveryMs", "DeliveryFailure")):
            timing[key] = sample_summary(row.get(values), row.get(failure))
        if (config.get("Standard") and timing["full_mip"]["samples"] and
                "FullMipOwnedSyncVerified" in row):
            timing["full_mip"]["owned_delivery_verified"] = (
                row["FullMipOwnedSyncVerified"] is True and row.get("FullMipOwnedAsyncVerified") is True and
                bool(row.get("FullMipTailPixels")))
        row_output["timing"] = timing
        rows.append(row_output)
        payload_path = folder / (artifact + ".astc.raw")
        if not payload_path.exists():
            row_output["failure"] = row_output["failure"] or "Missing raw ASTC artifact."
            continue
        payload = payload_path.read_bytes()
        payload_digest = sha256(payload).hexdigest()
        if row.get("RawSha256") != payload_digest:
            raise ValueError(f"Raw SHA-256 differs in {payload_path}.")
        for prefix, verified_category in (("Orm", "orm"), ("Alpha", "alpha")):
            verified_hashes = (row.get(f"{prefix}PublicRawSyncSha256"), row.get(f"{prefix}PublicRawAsyncSha256"))
            if any(verified_hashes):
                if (category != verified_category or verified_hashes != (payload_digest, payload_digest) or
                        (verified_category == "alpha" and tier not in ("Fast", "Thorough"))):
                    raise ValueError(f"Public {prefix} raw encodes differ from {payload_path}.")
                row_output[f"{verified_category}_public_raw_parity"] = True
        decoded_xy = row.get("NormalChannels", "rg" if is_spark else "ag").lower() if source_xy else None
        if decoded_xy and not re.fullmatch(r"[rgba]{2}", decoded_xy):
            raise ValueError(f"Invalid normal swizzle in {payload_path}.")
        key = digest, size, block, profile, channels, source_xy
        invalid, measured = measure_payload(payload, payload_digest, block, decoded_xy)
        row_output["illegal_blocks"] = invalid
        if invalid:
            continue
        row_output["metrics"] = measured
        if key not in references:
            reference = codec.reference(source, size, block, profile, source_xy)
            illegal_reference, decoded_reference = codec.inspect_and_decode(reference, size, block, profile)
            if illegal_reference:
                raise ValueError(f"Arm reference returned {illegal_reference} illegal blocks for {key}.")
            references[key] = metrics(source, decoded_reference, size, block, profile, channels,
                                      source_xy, "ag" if source_xy else None)
        row_output["arm_medium"] = references[key]
        row_output["versus_arm"] = {
            name: (ratio if name == "block_rmse_p99" else delta)(value, references[key][name])
            for name, value in row_output["metrics"].items() if name != "nonfinite_rgb_values"}
        if row.get("HdrOwnedRawSha256"):
            owned_path = folder / (artifact + ".owned.astc.raw")
            owned_payload = owned_path.read_bytes()
            owned_sha = sha256(owned_payload).hexdigest()
            if len(owned_payload) != len(payload) or owned_sha != row["HdrOwnedRawSha256"] or \
                    owned_sha != row["HdrOwnedRepeatRawSha256"]:
                raise ValueError(f"Owned HDR payload or repeated hash differs in {owned_path}.")
            owned_illegal, owned_metrics = measure_payload(owned_payload, owned_sha, block, None)
            owned_timing = sample_summary(row.get("HdrOwnedDeviceMs"))
            if complete_timing(owned_timing, SAMPLE_COUNT):
                owned_timing["mpix_s"] = size * size / (owned_timing["p50_ms"] * 1000)
            row_output["owned_hdr"] = {
                "route_used": row.get("HdrOwnedRouteUsed", False),
                "supports_graphics_fence": row.get("HdrOwnedGraphicsFence", False),
                "supports_indirect_arguments": row.get("HdrOwnedIndirectArguments", False),
                "sha256": owned_sha,
                "illegal_blocks": owned_illegal,
                "timing": owned_timing,
                "metrics": owned_metrics,
                "versus_arm": {
                    name: (ratio if name == "block_rmse_p99" else delta)(value, references[key][name])
                    for name, value in owned_metrics.items() if name != "nonfinite_rgb_values"}}
    return rows


def delta(value, reference):
    return 0.0 if value == reference else value - reference


def ratio(value, reference):
    if reference > 0:
        return value / reference
    return 1.0 if value == 0 else math.inf


def mean(values):
    if not values or (math.inf in values and -math.inf in values):
        return None
    return float(np.mean(values))


def check_metric(values, limit, minimum, expected, aggregate=mean):
    actual = aggregate(values) if values else None
    passed = (actual >= limit if minimum else actual <= limit) if actual is not None else None
    return {"value": actual, "limit": limit, "comparison": ">=" if minimum else "<=",
            "assets": len(values), "expected_assets": expected,
            "observed_pass": passed, "pass": passed if expected == len(values) else None}


def arm_checks(rows, tier, block, corpus):
    nearest = min(SQUARES, key=lambda square: abs(128 / (square[0] * square[1]) - 128 / (block[0] * block[1])))
    lower_rgb, lower_channel, lower_ssim, upper_angle, upper_p99_angle, lower_hdr, upper_block = ARM_LIMITS[tier][int(nearest[0] >= 8)]
    if block not in SQUARES:
        lower_rgb -= 0.3
        lower_channel -= 0.3
        upper_angle += 0.20
        upper_p99_angle += 0.20
    specs = {
        "psnr_rgb_db": (lower_rgb, True, lambda asset: asset["category"] not in ("normal", "hdr") and asset["channels"].lower() == "rgb"),
        "min_channel_psnr_db": (lower_channel, True, lambda asset: asset["category"] not in ("normal", "hdr") and asset["channels"].lower() == "rgba"),
        "ssim": (lower_ssim, True, lambda asset: asset["category"] not in ("hdr", "normal")),
        "normal_mean_deg": (upper_angle, False, lambda asset: asset["category"] == "normal"),
        "normal_p99_deg": (upper_p99_angle, False, lambda asset: asset["category"] == "normal"),
        "mpsnr_db": (lower_hdr, True, lambda asset: asset["category"] == "hdr"),
        "block_rmse_p99": (upper_block, False, lambda asset: True),
    }
    checks = {}
    for metric, (limit, minimum, eligible) in specs.items():
        compare = ratio if metric == "block_rmse_p99" else delta
        values = [compare(row["metrics"][metric], row["arm_medium"][metric])
                  for row in rows if "metrics" in row and eligible(row)]
        checks[metric] = check_metric(values, limit, minimum, sum(eligible(asset) for asset in corpus))
    return checks


def spark_checks(rows, spark, tier, block, corpus):
    if tier == "Thorough" or block not in SPARK_BLOCKS:
        return {}
    specs = {"quality_psnr_db": (-0.3, 0.7), "ssim": (-0.003, 0.004), "block_rmse_p99": (1.05, 0.70)}
    checks = {}
    for metric, limits in specs.items():
        is_rmse = metric == "block_rmse_p99"
        categories = ("ui", "orm") if is_rmse else CATEGORIES[:-1]
        compare = ratio if is_rmse else delta
        values = []
        for row in rows:
            other = spark.get(row["asset"], {})
            if row["category"] in categories and "metrics" in row and "metrics" in other:
                values.append(compare(row["metrics"][metric], other["metrics"][metric]))
        expected = sum(asset["category"] in categories for asset in corpus)
        checks[metric] = check_metric(values, limits[int(tier == "Medium")], not is_rmse, expected)
    return checks


def timing_checks(row, block):
    tier = row["tier"]
    timing = row["timing"]
    if tier not in TIERS or row["size"] != 1024:
        return {}
    absolute, relative = PERFORMANCE_LIMITS[tier]
    verified = timing.get("protocol_verified", False)
    expected_samples = timing.get("samples")
    full_mip = timing.get("full_mip", {})
    streaming = timing.get("streaming", {})
    checks = {"absolute": timing["p50_ms"] <= absolute if verified else None,
              "absolute_throughput": timing["mpix_s"] >= MINIMUM_MPIX_S[tier] if verified else None,
              "full_mips": full_mip["p50_ms"] <= absolute * 1.45
              if verified and complete_timing(full_mip, expected_samples) else None,
              "streaming_frame_p95": streaming["p95_ms"] <= STREAMING_P95_LIMIT_MS
              if verified and complete_timing(streaming, expected_samples) else None}
    if block in SPARK_BLOCKS:
        spark_ratio = timing.get("spark_ratio")
        checks["spark_ratio"] = spark_ratio <= relative if timing.get("spark_protocol_verified") else None
        if tier == "Thorough":
            arm_ms = row.get("arm_4_threads_ms", 0)
            checks["arm_cpu_ratio"] = timing["p50_ms"] <= 0.08 * arm_ms if verified and arm_ms > 0 else None
    return checks


def spark_timing_evidence(row, block):
    if row["tier"] == "Spark" or block not in SPARK_BLOCKS:
        return None
    if row["timing"].get("spark_protocol_verified"):
        return "verified"
    if block != (4, 4) or row["profile"] == "hdr":
        return "unsupported_in_pinned_spark"
    return "missing_verified_pairs"


def audit_summary(rows, selected_blocks, manifest):
    grouped = defaultdict(list)
    for row in rows:
        block = dimensions(row["block"])
        grouped[row["device"], row["api"], row["block"]].append(row)
        row["performance"] = timing_checks(row, block)
        row["spark_timing_evidence"] = spark_timing_evidence(row, block)
    results = []
    for (device, api, label), entries in sorted(grouped.items()):
        block = dimensions(label)
        candidates = [row for row in entries if row["frozen_input"]]
        single_mip = {}
        for row in candidates:
            key = row["asset"], row["tier"]
            if key in single_mip:
                raise ValueError(f"Duplicate frozen {api} {label} capture for {key}.")
            single_mip[key] = row
        spark = {asset: row for (asset, tier), row in single_mip.items() if tier == "Spark"}
        group = {"device": device, "api": api, "block": label, "tiers": {}}
        group["illegal_blocks"] = sum(row.get("illegal_blocks", 0) for row in entries)
        group["failed_captures"] = [{"asset": row["asset"], "tier": row["tier"], "error": row["failure"]}
                                    for row in entries if row["failure"]]
        tier_failures = []
        for asset in manifest:
            for lower, upper, allowed_loss in (("Fast", "Medium", 0.0), ("Medium", "Thorough", 0.05)):
                a, b = (single_mip.get((asset, tier), {}).get("metrics") for tier in (lower, upper))
                if a and b and b["quality_psnr_db"] < a["quality_psnr_db"] - allowed_loss:
                    tier_failures.append({"asset": asset, "lower": lower, "upper": upper,
                                          "delta_db": delta(b["quality_psnr_db"], a["quality_psnr_db"])})
        group["tier_order_failures"] = tier_failures
        owned_hdr = {}
        hdr_fixtures = [asset for asset in manifest.values() if asset["category"] == "hdr"]
        for tier in TIERS:
            route_rows = [row for row in candidates if row["tier"] == tier and row.get("owned_hdr", {}).get("route_used")]
            if not route_rows:
                continue
            absolute, _ = PERFORMANCE_LIMITS[tier]
            owned_hdr[tier] = {
                "arm_quality": {name: value for name, value in arm_checks(
                    [dict(row, metrics=row["owned_hdr"]["metrics"]) for row in route_rows if row["owned_hdr"]["metrics"]],
                    tier, block, hdr_fixtures
                ).items() if name in ("mpsnr_db", "block_rmse_p99")},
                "absolute_and_throughput": {
                    row["asset"]: row["owned_hdr"]["timing"]["p50_ms"] <= absolute and
                    row["owned_hdr"]["timing"]["mpix_s"] >= MINIMUM_MPIX_S[tier]
                    if "mpix_s" in row["owned_hdr"]["timing"] else None for row in route_rows},
                "illegal_blocks": sum(row["owned_hdr"]["illegal_blocks"] for row in route_rows),
            }
        if owned_hdr:
            group["owned_hdr"] = owned_hdr
            group["owned_hdr_tier_order_failures"] = []
            for asset in (fixture["id"] for fixture in hdr_fixtures):
                for lower, upper, allowed_loss in (("Fast", "Medium", 0.0), ("Medium", "Thorough", 0.05)):
                    a, b = (single_mip.get((asset, tier), {}).get("owned_hdr", {}).get("metrics")
                            for tier in (lower, upper))
                    if a and b and b["quality_psnr_db"] < a["quality_psnr_db"] - allowed_loss:
                        group["owned_hdr_tier_order_failures"].append(
                            {"asset": asset, "lower": lower, "upper": upper,
                             "delta_db": delta(b["quality_psnr_db"], a["quality_psnr_db"])})
            group["illegal_blocks"] += sum(checks["illegal_blocks"] for checks in owned_hdr.values())
        frame_candidates = [row for row in candidates if row["tier"] in TIERS]
        frame_values = [row["timing"]["streaming"]["p95_ms"] for row in frame_candidates
                        if row["performance"].get("streaming_frame_p95") is not None]
        frame_p95 = max(frame_values, default=None)
        group["streaming_frame_p95"] = {"value_ms": frame_p95, "limit_ms": STREAMING_P95_LIMIT_MS,
                                        "rows": len(frame_values), "expected_rows": len(manifest) * len(TIERS),
                                        "pass": None}
        if frame_p95 is not None and frame_p95 > STREAMING_P95_LIMIT_MS:
            group["streaming_frame_p95"]["pass"] = False
        elif frame_values and len(frame_values) == len(manifest) * len(TIERS):
            group["streaming_frame_p95"]["pass"] = True
        apk_hashes = {row["apk_sha256"] for row in entries if row["frozen_input"]}
        group["apk_sha256"] = sorted(digest for digest in apk_hashes if digest)
        if len(group["apk_sha256"]) > 1:
            raise ValueError(f"Mixed Android builds for {api} {label}.")
        all_checks = [group["streaming_frame_p95"]["pass"], True if len(apk_hashes) == 1 and None not in apk_hashes else None]
        for owned_checks in owned_hdr.values():
            all_checks.extend(check["pass"] for check in owned_checks["arm_quality"].values())
            all_checks.extend(owned_checks["absolute_and_throughput"].values())
        for tier in TIERS:
            tier_rows = [row for (_, quality), row in single_mip.items() if quality == tier]
            arm = arm_checks(tier_rows, tier, block, manifest.values())
            spark_quality = spark_checks(tier_rows, spark, tier, block, manifest.values())
            performance = {row["asset"]: row["performance"] for row in tier_rows}
            group["tiers"][tier] = {"missing_assets": sorted(set(manifest) - set(performance)), "arm_quality": arm,
                                    "spark_quality": spark_quality, "performance": performance}
            all_checks.extend(check["pass"] for check in (*arm.values(), *spark_quality.values()))
            all_checks.extend(value for checks in performance.values() for value in checks.values())
            if len(performance) != len(manifest):
                all_checks.append(None)
        failed = (group["illegal_blocks"] or group["failed_captures"] or tier_failures or
                  group.get("owned_hdr_tier_order_failures") or False in all_checks)
        group["status"] = "fail" if failed else "incomplete" if None in all_checks else "pass"
        results.append(group)

    by_input = defaultdict(dict)
    for row in rows:
        if row["frozen_input"] and row["tier"] in TIERS:
            by_input[row["device"], row["api"], row["tier"], row["asset"]][row["block"]] = row
    cross_block = []
    for device, api in sorted({(device, api) for device, api, _ in grouped}):
        for tier in TIERS:
            compare = {asset: by_input[device, api, tier, asset] for asset in manifest}
            qualities = []
            throughput = {}
            for block in SQUARES:
                label = block_name(block)
                items = [values[label] for values in compare.values() if label in values]
                psnrs = [item["metrics"]["quality_psnr_db"] for item in items if "metrics" in item]
                qualities.append(mean(psnrs) if len(psnrs) == len(manifest) else None)
                if block in SQUARES[3:]:
                    ratios = []
                    for values in compare.values():
                        time = values.get(label, {}).get("timing", {})
                        reference = values.get("6x6", {}).get("timing", {})
                        if time.get("protocol_verified") and reference.get("protocol_verified"):
                            ratios.append(time["mpix_s"] / reference["mpix_s"])
                    check = check_metric(ratios, 0.85, True, len(manifest), aggregate=min)
                    if check["observed_pass"] is False:
                        check["pass"] = False
                    check["mean_ratio"] = mean(ratios)
                    check["below_0_75_assets"] = sum(value < 0.75 for value in ratios)
                    throughput[label] = check
            pairs = zip(SQUARES, SQUARES[1:], qualities, qualities[1:])
            bitrate_violations = [[block_name(a), block_name(b)] for a, b, qa, qb in pairs
                                  if qa is not None and qb is not None and not qa > qb]
            ordering = False if bitrate_violations else True if None not in qualities else None
            cross_block.append({"device": device, "api": api, "tier": tier, "bitrate_order_psnr_db": qualities,
                                "bitrate_order_pass": ordering, "bitrate_order_violations": bitrate_violations,
                                "large_block_throughput": throughput})
    observed = {dimensions(row["block"]) for row in results}
    status = "incomplete"
    if any(group["status"] == "fail" for group in results):
        status = "fail"
    elif results and observed == set(selected_blocks) and all(group["status"] == "pass" for group in results):
        status = "pass"
    check_order_coverage = set(SQUARES).issubset(selected_blocks)
    requested_large_blocks = [block_name(block) for block in selected_blocks if block in SQUARES[3:]]
    for group in cross_block:
        ordering = group["bitrate_order_pass"]
        throughput_checks = [group["large_block_throughput"][block]["pass"] for block in requested_large_blocks]
        if ordering is False or False in throughput_checks:
            status = "fail"
        elif status == "pass" and ((check_order_coverage and ordering is None) or None in throughput_checks):
            status = "incomplete"
    return status, results, cross_block


def json_number_strings(value):
    if isinstance(value, dict):
        return {key: json_number_strings(entry) for key, entry in value.items()}
    if isinstance(value, (list, tuple)):
        return [json_number_strings(entry) for entry in value]
    if isinstance(value, float) and math.isinf(value):
        return "+inf" if value > 0 else "-inf"
    return value


def capture_dirs(paths):
    found = []
    for path in paths:
        bundle = path / "captures.json" if path.is_dir() else path
        if bundle.is_file():
            for entry in read_json(bundle):
                directory = Path(entry)
                if not directory.is_absolute() and not directory.exists():
                    directory = bundle.parent / directory
                found.append(directory.resolve())
        else:
            found.append(path.resolve())
    return tuple(dict.fromkeys(found))


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("captures", nargs="+", type=Path, help="Case directories or captures.json bundles.")
    parser.add_argument("--block", action="append", help="Footprint, e.g. --block 4x4. Repeat for more footprints.")
    parser.add_argument("--manifest", type=Path, default=CORPUS)
    parser.add_argument("--category", choices=CATEGORIES, help="Category for legacy reports lacking one.")
    parser.add_argument("--output", type=Path, required=True, help="Path for the detailed JSON report.")
    parser.add_argument("--require-pass", action="store_true", help="Exit with error if any requested batch is incomplete or fails.")
    args = parser.parse_args()
    try:
        blocks = tuple(dict.fromkeys(map(dimensions, args.block))) if args.block else FOOTPRINTS
        manifest = {}
        manifest_digest = None
        if args.manifest.exists():
            data = read_json(args.manifest)
            manifest_digest = sha256(args.manifest.read_bytes()).hexdigest()
            manifest = {asset["id"]: asset for asset in data["assets"]}
            if data["size"] != 1024 or set(asset["category"] for asset in manifest.values()) != set(CATEGORIES) or \
               any(sum(asset["category"] == category for asset in manifest.values()) != 3 for category in CATEGORIES):
                raise ValueError("The manifest must define three 1024² inputs per standard category.")
        elif not args.category:
            raise ValueError(f"Missing standard corpus {args.manifest}.")
        rows = []
        references = {}
        decoded_metrics = {}
        with StandardCodec() as codec:
            for folder in capture_dirs(args.captures):
                rows.extend(audit_capture(folder, blocks, codec, references, decoded_metrics, manifest, manifest_digest,
                                          args.category))
        if not rows:
            raise ValueError("No requested footprint was present in the captures.")
        status, summaries, cross_block = audit_summary(rows, blocks, manifest)
        report = {"status": status, "arm_version": "astcenc 5.7.1 -medium", "arm_library_sha256": LIB_SHA256,
                  "manifest": str(args.manifest), "requested_blocks": list(map(block_name, blocks)),
                  "metric_methods": {"ssim": "Per-channel mean, 11x11 Gaussian sigma 1.5, valid centers",
                                     "p99": "Linear percentile interpolation",
                                     "tier_order": "RGB(A) PSNR, RG PSNR for normals, mPSNR for HDR",
                                     "mpsnr": "Arm tone mapping, stops -4 through +4, finite RGB values only"},
                  "summaries": summaries, "cross_block": cross_block, "cases": rows}
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(json_number_strings(report), indent=2, allow_nan=False) + "\n", encoding="utf-8")
    except (KeyError, OSError, ValueError) as error:
        parser.error(str(error))
    print(f"{status}: {len(rows)} rows, {len(references)} Arm references. {args.output}")
    return int(args.require_pass and status != "pass")


if __name__ == "__main__":
    raise SystemExit(main())

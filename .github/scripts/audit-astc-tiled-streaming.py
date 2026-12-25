from argparse import ArgumentParser
from collections import Counter
from hashlib import sha256
import json
import math
from pathlib import Path
import re
from statistics import median, quantiles


HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
MANIFEST = REPO / "docs/benchmarks/astc-standard-corpus-v1.json"
LIMIT_MS = 2.5
TIMERS = {"Vulkan": "Vulkan GPU timestamps", "OpenGLES3": "GL_EXT_disjoint_timer_query"}
TIERS = ("Fast", "Medium", "Thorough")
BOUNDARY = "per-frame-strip-from-source-encode-and-direct-copy"
SYNC = "single-terminal-4x4-dummy-readback-per-job"


def read(path):
    return json.loads(path.read_bytes())


def digest(data):
    return sha256(data).hexdigest()


def positive_series(data):
    return isinstance(data, list) and bool(data) and all(type(x) in (float, int) and math.isfinite(x) and x > 0 for x in data)


def valid_hash(value):
    return isinstance(value, str) and bool(re.fullmatch(r"[0-9a-f]{64}", value))


def validate_row(folder, row, strip_height):
    tiled = row.get("TiledStreaming") or {}
    if tiled.get("Failure"):
        raise ValueError(tiled["Failure"])
    values = tiled["FrameMs"]
    jobs, strips, frames = [tiled[field] for field in ("SampledJob", "SampledStrip", "SampledFrame")]
    submitted, delivery, total_delivery = [tiled[field] for field in ("SubmittedFrames", "FramesToDelivery", "DeliveryMs")]
    tile_count = 1024 // strip_height
    if (tiled["StripHeight"] != strip_height or tiled["StripsPerJob"] != tile_count or tiled["WarmupJobs"] != 1 or
            tiled["MinimumSamplesPerStrip"] != 2 or tiled["Boundary"] != BOUNDARY or tiled["Synchronization"] != SYNC or
            tiled["CancellationVerified"] is not True or not 0 <= tiled["ThermalStart"] <= tiled["ThermalMax"] < 2 or
            not positive_series(values) or len(values) < tile_count * 2 or not len(values) == len(jobs) == len(strips) == len(frames) or
            not len(submitted) == len(delivery) * tile_count or not 2 <= len(delivery) <= 12 or
            not len(delivery) == len(total_delivery) or not positive_series(total_delivery) or
            any(type(frame) is not int or frame < tile_count for frame in delivery) or
            any(type(frame) is not int or frame < 0 for frame in submitted) or
            any(b <= a for a, b in zip(submitted, submitted[1:])) or
            not 0 <= tiled["RejectedSamples"] <= len(submitted) - len(values)):
        raise ValueError("Invalid tile count, sampling, delivery, cancellation or thermal metadata.")
    counts = Counter(strips)
    if (len(set(frames)) != len(frames) or set(counts) != set(range(tile_count)) or min(counts.values()) < 2 or
            any(type(job) is not int or type(strip) is not int or not 0 <= job < len(delivery) or
                not 0 <= strip < tile_count or submitted[job * tile_count + strip] != frame
                for job, strip, frame in zip(jobs, strips, frames))):
        raise ValueError("Each strip position must have samples from at least two distinct submitted GPU frames.")

    owned_hdr = strip_height == 32 and row["Quality"] == "Thorough" and row["SourceFormat"] == "R16G16B16A16_SFloat"
    raw_name = row["ArtifactId"] + (".owned.astc.raw" if owned_hdr else ".astc.raw")
    replay_name = row["ArtifactId"] + ".tiled-replay.astc.raw"
    if not re.fullmatch(r"[A-Za-z0-9_-]+", row["ArtifactId"]) or tiled["ReplayArtifact"] != replay_name:
        raise ValueError("Invalid ASTC verification artifact name.")
    raw, replay = ((folder / label).read_bytes() for label in (raw_name, replay_name))
    values_match = (len(raw) == len(replay) == 1024**2 and
                    digest(raw) == row["HdrOwnedRawSha256" if owned_hdr else "RawSha256"] == tiled["UntiledSha256"] and
                    digest(replay) == tiled["ReplaySha256"] and
                    tiled["UntiledSha256"] == tiled["ReplaySha256"])
    visual_match = valid_hash(tiled["QueuedVisualSha256"]) and tiled["QueuedVisualSha256"] == tiled["UntiledVisualSha256"]
    tail_match = valid_hash(tiled["QueuedTailSha256"]) and tiled["QueuedTailSha256"] == tiled["UntiledTailSha256"]
    if not (values_match and visual_match and tail_match):
        raise ValueError("Untiled bytes, strip replay, or actual queued full/tail samples failed comparison.")
    p95 = quantiles(values, n=20, method="inclusive")[18]
    return {"verified": True, "pass": p95 <= LIMIT_MS, "strip_height": strip_height, "strips_per_job": tile_count,
            "samples": len(values), "coverage_per_strip": dict(sorted(counts.items())), "p50_ms": median(values), "p95_ms": p95,
            "budget_ms": LIMIT_MS, "delivery_frames": delivery, "delivery_ms": total_delivery, "jobs": len(delivery),
            "queued_full_and_tail_samples_equal": True, "strip_replay_bytes_equal": True,
            "cache_release_verified": tiled.get("CacheReleaseVerified")}


def inspect(folder, corpus, manifest_sha256):
    path = folder / "report.json"
    report, case, metadata = (read(p) for p in (path, folder / "case.json", folder / "direct-run.json"))
    height = case.get("TiledStreamingStripHeight", 0)
    if not height:
        return []
    asset, api = report["AssetId"], report["Api"]
    if (api not in TIMERS or asset not in corpus or report["Suite"] != "standard" or report["DeviceModel"] != "Xiaomi 23127PN0CC" or
            report["Device"] != "Adreno (TM) 750" or report["TimerMethod"] != TIMERS[api] or report["Size"] != 1024 or
            report["RunId"] != case["RunId"] or case["ExpectedApi"] != api or case["AssetId"] != asset or not case["Standard"] or
            case["BlockWidth"] != 4 or case["BlockHeight"] != 4 or case.get("ProbeMipCopy", False) or height not in (8, 16, 32) or
            digest(path.read_bytes()) != metadata["ReportSha256"].lower() or not valid_hash(metadata["ApkSha256"].lower()) or
            metadata["ManifestSha256"].lower() != manifest_sha256 or
            digest((folder / "input.rgba").read_bytes()) != case["InputSha256"] or
            case["InputSha256"] != corpus[asset]["input_sha256"] or
            case["SourceProfile"] != corpus[asset]["source_profile"] or case["Category"] != corpus[asset]["category"]):
        raise ValueError(f"Unexpected standard or tiled benchmark identity in {folder}.")
    choice = case.get("TiledStreamingTier")
    if choice and choice not in TIERS:
        raise ValueError(f"Unknown tiled quality tier in {folder}.")
    requested = {choice} if choice else set(TIERS)
    data = []
    for row in report["Cases"]:
        if row["Mode"] == "Spark" or row["Quality"] not in requested:
            continue
        base = row.get("StreamingFrameMs", [])
        whole_p95 = (quantiles(base, n=20, method="inclusive")[18]
                     if positive_series(base) and len(base) == 21 and not row.get("StreamingFailure") else None)
        try:
            tiled = validate_row(folder, row, height)
        except (KeyError, TypeError, ValueError, OSError) as error:
            tiled = {"verified": False, "pass": None, "failure": str(error)}
        data.append({"api": api, "asset": asset, "tier": row["Quality"], "artifact": row["ArtifactId"], "capture": str(folder),
                     "apk_sha256": metadata["ApkSha256"].lower(), "serial": metadata["Serial"],
                     "default_queue_p95_ms": whole_p95, "default_queue_pass": None if whole_p95 is None else whole_p95 <= LIMIT_MS,
                     "tiled_streaming": tiled})
    if len(data) != len(requested) or {row["tier"] for row in data} != requested:
        raise ValueError(f"Missing requested tiled tiers in {folder}.")
    return data


def main():
    parser = ArgumentParser(description="Audit the opt-in tiled samples alongside standard full-job queue measurements.")
    parser.add_argument("captures", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--standard-audit", type=Path, help="Attach independent tiled evidence to an existing standard audit JSON.")
    args = parser.parse_args()
    captures = args.captures / "captures.json" if args.captures.is_dir() else args.captures
    rows = []
    try:
        manifest = MANIFEST.read_bytes()
        corpus = {asset["id"]: asset for asset in json.loads(manifest)["assets"]}
        manifest_sha256 = digest(manifest)
        for name in read(captures):
            path = Path(name)
            if not (path.is_absolute() or path.is_dir()):
                path = captures.parent / path
            rows.extend(inspect(path.resolve(), corpus, manifest_sha256))
        keys = {(row["api"], row["asset"], row["tier"]) for row in rows}
        if not rows or len(keys) != len(rows) or len({row["apk_sha256"] for row in rows}) != 1 or len({row["serial"] for row in rows}) != 1:
            raise ValueError("Expected distinct tiled observations from one APK and one Xiaomi.")
        groups = {}
        for api in sorted({row["api"] for row in rows}):
            current = [row["tiled_streaming"] for row in rows if row["api"] == api]
            verified = [row["p95_ms"] for row in current if row["verified"]]
            groups[api] = {"observed_rows": len(current), "verified_rows": len(verified), "corpus_rows": len(corpus) * len(TIERS),
                "max_verified_p95_ms": max(verified, default=None), "within_budget_for_observed_rows": (
                    all(row["pass"] for row in current) if len(verified) == len(current) else None)}
        evidence = {"apk_sha256": rows[0]["apk_sha256"], "groups": groups, "rows": rows}
        result = evidence
        if args.standard_audit:
            result = read(args.standard_audit)
            result["tiled_streaming"] = evidence
            by_capture = {(Path(row["capture"]), row["artifact"]): row for row in rows}
            for row in result["cases"]:
                key = Path(row["capture"]).resolve(), row["artifact"]
                evidence = by_capture.pop(key, None)
                if evidence:
                    if row["apk_sha256"].lower() != evidence["apk_sha256"]:
                        raise ValueError(f"The original standard audit has a different APK identity for {key}.")
                    row["timing"]["tiled_streaming"] = evidence["tiled_streaming"]
            if by_capture:
                raise ValueError("The original standard audit lacks one or more of the requested tiled rows.")
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    except (KeyError, TypeError, ValueError, OSError) as error:
        parser.error(str(error))
    return int(any(row["tiled_streaming"]["pass"] is not True for row in rows))


if __name__ == "__main__":
    raise SystemExit(main())

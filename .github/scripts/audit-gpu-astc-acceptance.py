"""Audit Xiaomi 14 GPU-direct measurements against the frozen acceptance manifest.

Each capture directory contains report.json, direct-run.json, input.rgba and
one .astc.raw and .sampled.rgba pair per successful row. ArtifactId names
the pair and entries in SampleOrder. Legacy two-row captures use Mode.
The capture sidecar binds reports to a device, APK, encoder and manifest.
"""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass
from datetime import datetime
from fractions import Fraction
from hashlib import sha256
from itertools import pairwise, product
import json
import math
from pathlib import Path
import re
from statistics import median

import numpy as np

from astc_acceptance_arm import ArmCodec, LIB_SHA256, errors


MANIFEST = Path(__file__).resolve().parents[2] / "docs/benchmarks/general-corpus-v1.json"
REVISION = "2631cc8b73b6b2566e78bcf2246a4135c6d22cca"
BOUNDARY = "public-direct-encode-and-texture-copy"
DEVICE = "Xiaomi 23127PN0CC"
TIMERS = {"Vulkan": "Vulkan GPU timestamps", "OpenGLES3": "GL_EXT_disjoint_timer_query"}
APIS = tuple(TIMERS)
ORDERS = ("AB", "BA")
BLOCKS = (4, 5, 6, 8, 10, 12)
TIERS = ("Fast", "Medium", "Thorough")
MATRIX = tuple(product(BLOCKS, TIERS))
CHANNELS = {"RGB": ("RGB",), "RGBA": ("RGB", "RGBA", "Alpha")}
SPARK = (4, "Spark")
BASE = (4, "Fast")
AA_LABELS = ("AA-A", "AA-B")
FREQUENCY_DIGESTS = {
    "high-checker-noise-rgb": "66aa5fa21b3d749e0e2ee5c87db32e64a22eaecc01078570a7cfa53af67e2901",
    "high-checker-noise-rgba": "cf85d9cc558505bcd83b7d43db39f0b7712ff76bc63795df4c51e747d29d4d23",
    "low-gradient-rgb": "3a3db287600573cd9c9f35262e26774ebc9499e82d217d0d8a647437de310700",
    "low-gradient-rgba": "6d70f2bbb6de3d46b52d47cb88f21e7205d174b75b4e941299ab0ff5f4f42201",
    "mid-wave-rgb": "21d069d701ac7b948da2cd1f67a38813f720cc9fa4c95466240a69db40d4dc83",
    "mid-wave-rgba": "6602158bfd9ba0b3ef8a0911c604d30de75d19d6b195017ddd5cd1c808c18922",
}


@dataclass(frozen=True)
class Input:
    asset: str
    size: int
    channels: str
    split: str
    digest: str
    weight: Fraction = Fraction(0)
    png_sha: str = ""
    png_size: tuple = (0, 0)
    stratum: str = ""

    @property
    def key(self):
        return self.asset, self.size


@dataclass
class Measurement:
    timing: dict
    scores: dict
    arm: dict | None
    sha: str
    sampling_max_byte_difference: int
    supplementary_timing: dict
    thermal_start: int | None
    thermal_max: int | None
    rejected_samples: int | None


def read(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def digest(data):
    return sha256(data).hexdigest()


def required(ok, message):
    if not ok:
        raise ValueError(message)


def frozen_inputs(manifest):
    inputs = {}
    for asset in manifest["assets"]:
        weight = asset.get("direct_time_weight_per_size", {"numerator": 0, "denominator": 1})
        for size in asset["sizes"]:
            entry = Input(asset["id"], size, asset["channel_mode"], asset["split"],
                          asset["rgba8_sha256_by_size"][str(size)].lower(),
                          Fraction(weight["numerator"], weight["denominator"]),
                          asset["source_sha256"].lower(), tuple(asset["source_size"]), asset["stratum"])
            required(entry.key not in inputs and entry.channels in CHANNELS, f"Duplicate/invalid {entry.key}.")
            inputs[entry.key] = entry
    holdout = [i for i in inputs.values() if i.split == "holdout"]
    counts = {c: len({i.asset for i in holdout if i.channels == c}) for c in CHANNELS}
    required(counts == {"RGB": 20, "RGBA": 6} and len(holdout) == 52 and all(
        i.weight == Fraction(1, 2 * counts[i.channels]) for i in holdout),
             "Invalid frozen holdout weights or channel/size counts.")
    for name, checksum in FREQUENCY_DIGESTS.items():
        entry = Input(name, 512, name.rsplit("-", 1)[1].upper(), "frequency", checksum)
        inputs[entry.key] = entry
    return inputs


def quantiles(samples, count=60, allow_zero=False):
    required(len(samples) == count and all(type(x) in (int, float) and math.isfinite(x)
             and (x >= 0 if allow_zero else x > 0) for x in samples), f"Expected {count} valid timing samples.")
    ordered = sorted(samples)
    return {"p50": median(ordered), "p95": ordered[math.ceil(0.95 * count) - 1]}


def normalize_row(row, calibration=False):
    if calibration:
        label = row.get("ArtifactId") or row["Mode"]
        required(label in AA_LABELS and row["Block"] == "ASTC_4x4" and row["Quality"] == "Fast",
                 "Expected project 4×4 Fast A/A rows.")
        return label
    if row["Mode"] == "Spark":
        required(row.get("Block", "ASTC_4x4") == "ASTC_4x4" and row.get("Quality", "Fast") == "Fast",
                 "Expected Spark 4x4 Fast.")
        return 4, "Spark"
    block = row.get("Block", "ASTC_4x4")
    tier = row.get("Quality", row["Mode"])
    match = re.fullmatch(r"ASTC_(\d+)x\1", block)
    required(match and (int(match[1]), tier) in MATRIX, f"Unexpected mode {block} {tier}.")
    return int(match[1]), tier


def load_capture(folder, inputs, codec, reference_cache, manifest_sha, serial, development, allow_holdout=False):
    report_bytes = (folder / "report.json").read_bytes()
    report = json.loads(report_bytes.decode("utf-8-sig"))
    meta, build = {}, None
    if not development:
        meta = read(folder / "direct-run.json")
        build = {k: meta[k] for k in ("ApkSha256", "EncoderSourceSha256", "TimerPluginSha256", "SparkPackageSha256")}
        required(all(re.fullmatch(r"[a-fA-F0-9]{64}", h) for h in build.values()), "Invalid build fingerprints.")
        required(meta["ReportSha256"].lower() == digest(report_bytes) and meta["Serial"] == serial
                 and meta["ManifestSha256"].lower() == manifest_sha and meta["SparkRevision"] == REVISION
                 and meta["TimingBoundary"] == BOUNDARY, "Capture does not match its provenance.")
    api = report["Api"]
    required(report["DeviceModel"] == DEVICE and api in APIS and type(report["ReverseOrder"]) is bool
             and report["SparkRevision"] == REVISION and report["TimingBoundary"] == BOUNDARY,
             "Unexpected direct timing target.")
    iterations = report["Iterations"]
    if not development:
        required(report["Warmup"] == 5 and iterations == 60 and report["TimerMethod"] == TIMERS[api],
                 "Expected revision 2 GPU timing with five warmups and sixty measured samples.")
        required(bool(report["OperatingSystem"]) and bool(report["GraphicsDeviceVersion"]),
                 "Expected OS and GPU driver versions.")
    config = read(folder / "case.json")
    size = config["Size"]
    entry = inputs[report["AssetId"], size]
    calibration = config.get("Calibration", report.get("Calibration", False))
    required(type(calibration) is bool and (not calibration or entry.split != "holdout"), "Invalid A/A calibration case.")
    required(entry.split != "holdout" or allow_holdout, "Holdout decoding requires the frozen run's exposure log.")
    required(report["AssetId"] == config["AssetId"] and report["Size"] == size
             and report["RunId"] == config["RunId"] and report["ReverseOrder"] is config["ReverseOrder"],
             "Report and case.json disagree.")
    expected_split = "" if entry.split == "frequency" else entry.split
    expected_format = "R8G8B8A8_UNorm"
    required(report["PngSet"] == expected_split and report["PngSha256"].lower() == entry.png_sha
             and (report["PngWidth"], report["PngHeight"]) == entry.png_size, "Frozen PNG metadata mismatch.")
    pixels = (folder / "input.rgba").read_bytes()
    required(len(pixels) == size ** 2 * 4 and digest(pixels) == entry.digest
             and config["InputSha256"].lower() == entry.digest, "Frozen RGBA8 pixels mismatch.")
    if entry.channels == "RGB":
        required(pixels[3::4] == b"\xff" * size ** 2, "RGB input contains non-opaque alpha.")
    observations, failed, artifacts = {}, {}, {}
    for row in report["Cases"]:
        key = normalize_row(row, calibration)
        block, tier = BASE if calibration else key
        required(key not in observations and key not in failed, f"Duplicate measurement {key}.")
        label = row.get("ArtifactId") or row["Mode"]
        required(re.fullmatch(r"[A-Za-z0-9_-]+", label) and label not in artifacts,
                 f"Invalid or duplicate artifact ID {label}.")
        artifacts[label] = key
        if row.get("Failure"):
            failed[key] = row["Failure"]
            continue
        required(row["Size"] == size and row["InputSha256"].lower() == entry.digest
                 and row["Alpha"] is (entry.channels == "RGBA") and row["SourceFormat"] == expected_format,
                 f"Input or format mismatch for {label}.")
        try:
            timing = quantiles(row["DeviceMs"], iterations)
            supplementary = {name: quantiles(row[name], iterations, allow_zero=True)
                             for name in ("EndToEndMs", "SubmitMs", "EncodeMs", "CopyMs", "WaitMs")
                             if row.get(name)}
            if "TakeMs" in row:
                take = row["TakeMs"]
                required(type(take) in (int, float) and math.isfinite(take) and take >= 0, "Invalid CPU retrieval time.")
                supplementary["TakeMs"] = take
            if not development:
                required(row["ThermalStart"] == 0 and 0 <= row["ThermalMax"] < 2,
                         f"Invalid thermal status for {label}.")
            raw = (folder / (label + ".astc.raw")).read_bytes()
            sampled = (folder / (label + ".sampled.rgba")).read_bytes()
            raw_sha = digest(raw)
            required(row["RawSha256"].lower() == raw_sha and row["SampledSha256"].lower() == digest(sampled),
                     "ASTC payload or sampled bytes hash mismatch.")
            if not development:
                required(row["RepeatRawSha256"].lower() == raw_sha, "Repeated ASTC bytes differ.")
            decoded = codec.decode(raw, size, block)
            required(len(sampled) == len(decoded), "Unexpected sampled byte count.")
            sampled = np.frombuffer(sampled, dtype=np.uint8)
            actual = np.frombuffer(decoded, dtype=np.uint8)
            max_byte_difference = int(np.abs(np.subtract(sampled, actual, dtype=np.int16)).max())
            required(max_byte_difference <= 1, f"Sampled ASTC differs from Arm decode by {max_byte_difference} bytes.")
            score = errors(pixels, decoded, entry.channels)
        except (OSError, ValueError, KeyError) as error:
            failed[key] = str(error)
            continue
        arm = None
        if not calibration and key != SPARK:
            reference_key = entry.key, block, tier
            if reference_key not in reference_cache:
                raw_arm = codec.encode(pixels, size, block, tier)
                reference_cache[reference_key] = errors(pixels, codec.decode(raw_arm, size, block), entry.channels)
            arm = reference_cache[reference_key]
        observations[key] = Measurement(timing, score, arm, raw_sha, max_byte_difference, supplementary,
                                        row.get("ThermalStart"), row.get("ThermalMax"), row.get("RejectedSamples"))
    order = "BA" if report["ReverseOrder"] else "AB"
    sample_order = report["SampleOrder"]
    try:
        execution = tuple(artifacts[label] for label in sample_order)
    except KeyError as error:
        raise ValueError("SampleOrder contains an unknown artifact ID.") from error
    case_order = tuple(artifacts.values())
    schedule_valid = not failed and (execution == case_order or development and execution == case_order * iterations)
    environment = {k: report.get(k) for k in ("OperatingSystem", "GraphicsDeviceVersion", "TimerMethod")}
    environment.update({k: meta.get(k, report.get(k)) for k in ("StartedUtc", "BatteryPercent", "Charging", "Brightness")})
    environment.update(ScheduleValid=schedule_valid, RunId=report["RunId"])
    return (api, order, entry.key, calibration), observations, failed, execution, build, environment


def delta(project, reference):
    return project["psnr_capped_db"] - reference["psnr_capped_db"]


def comparison(project, reference, limit):
    differences = {m: delta(score, reference[m]) for m, score in project.items()}
    equivalent = {m: max(score["max_byte_error"], reference[m]["max_byte_error"]) <= 1
                  for m, score in project.items()}
    return {"delta_db": differences, "equivalent": equivalent,
            "pass": all(equivalent[m] or d >= limit for m, d in differences.items())}


def timed_ratio(entries, rows, numerator, denominator, measure="p50", reference_measure=None):
    pairs = [(i, rows[i.key].get(numerator), rows[i.key].get(denominator)) for i in entries]
    missing = [i.key for i, project, reference in pairs if project is None or reference is None]
    expected = sum((i.weight for i in entries), Fraction(0))
    covered = sum((i.weight for i, project, reference in pairs if project and reference), Fraction(0))
    result = {"expected_weight": str(expected), "covered_weight": str(covered), "missing": missing,
              "ratio": None, "worst_case_ratio": None}
    if not missing and entries:
        reference_measure = reference_measure or measure
        ratios = [(i, project.timing[measure] / reference.timing[reference_measure])
                  for i, project, reference in pairs]
        result.update(ratio=math.exp(math.fsum(float(i.weight / expected) * math.log(r) for i, r in ratios)),
                      worst_case_ratio=max(r for _, r in ratios))
    return result


def ordered_checks(rows, entry):
    pairs = [("tier", (block, hi), (block, lo)) for block in BLOCKS for lo, hi in pairwise(TIERS)]
    pairs += [("footprint", (small, tier), (large, tier)) for tier in TIERS for small, large in pairwise(BLOCKS)]
    checks = []
    for kind, better, worse in pairs:
        a, b = rows.get(better), rows.get(worse)
        for metric in CHANNELS[entry.channels]:
            project = delta(a.scores[metric], b.scores[metric]) if a and b else None
            arm = delta(a.arm[metric], b.arm[metric]) if a and b else None
            checks.append({"kind": kind, "metric": metric, "better": better, "worse": worse,
                           "project_delta_db": project, "arm_delta_db": arm,
                           "pass": None if project is None else project >= 0 or project >= -0.1 and abs(arm) <= 0.1})
    return checks


def bd_psnr(rows, tier, metrics):
    keys = [(block, tier) for block in reversed(BLOCKS)]
    if any(key not in rows for key in keys):
        return None
    # Integrate piecewise-linear PSNR differences over the common log-rate interval.
    log_rates = [math.log(128.0 / block ** 2) for block in reversed(BLOCKS)]
    scores = {}
    for metric in metrics:
        values = [delta(rows[key].scores[metric], rows[key].arm[metric]) for key in keys]
        integral = math.fsum((right - left) * (a + b) * 0.5
                             for (left, right), (a, b) in zip(pairwise(log_rates), pairwise(values)))
        scores[metric] = integral / (log_rates[-1] - log_rates[0])
    return scores


def group_quality(entries, summaries, key, name, required_count, statistic=None, minimum_delta=0.0):
    def check(entry):
        return summaries[entry.key, key].get(name)

    assets = {asset: aggregate_status(check(i)["pass"] if check(i) else None for i in entries if i.asset == asset)
              for asset in sorted({entry.asset for entry in entries})}
    comparisons = [check(entry) for entry in entries]
    complete = all(comparisons)
    count = sum(v is True for v in assets.values())
    result = {"count": count, "required": required_count, "per_asset": assets,
              "pass": count >= required_count if complete else None}
    if statistic is not None:
        values = {}
        if complete:
            for metric in comparisons[0]["delta_db"]:
                deltas = [max(0, c["delta_db"][metric]) if c["equivalent"][metric] else c["delta_db"][metric]
                          for c in comparisons]
                values[metric] = statistic(deltas)
        result["group_delta_db"] = values
        result["minimum_group_delta_db"] = minimum_delta
        result["pass_delta"] = (all(d >= minimum_delta or all(c["equivalent"][metric] for c in comparisons)
                                    for metric, d in values.items()) if complete else None)
    return result


def average(values):
    return math.fsum(values) / len(values)


def time_efficiency(entries, summaries, key, time_ratio, minimum):
    comparisons = [summaries[entry.key, key].get("tier_gain") for entry in entries]
    ratio = time_ratio["ratio"]
    result = {"p50_ratio": time_ratio, "minimum_db_per_doubling": minimum,
              "mean_psnr_gain_db": None, "db_per_doubling": None, "pass": None}
    if not comparisons or not all(comparisons) or ratio is None:
        return result
    metrics = comparisons[0]["delta_db"]
    gains = {metric: average([c["delta_db"][metric] for c in comparisons]) for metric in metrics}
    result["mean_psnr_gain_db"] = gains
    if ratio <= 1.0:
        result["pass"] = False
        return result
    efficiency = {metric: gain / math.log2(ratio) for metric, gain in gains.items()}
    result["db_per_doubling"] = efficiency
    result["pass"] = all(value >= minimum or all(c["equivalent"][metric] for c in comparisons)
                         for metric, value in efficiency.items())
    return result


def audit(inputs, captures, failures, executions, environments, spec, baseline):
    quality, performance = spec["quality"], spec["performance"]
    arm = quality["arm_same_tier"]
    relative_to_spark = "relative_to_spark" in performance
    speed = performance["relative_to_spark" if relative_to_spark else "relative_encode_caps"]
    time_baseline = SPARK if relative_to_spark else BASE
    limits_by_case = {}
    if relative_to_spark:
        factor = speed["max_case_factor"]
        capped_tiers = TIERS
        if isinstance(factor, str):
            # Revision 4 documents the applicable tier in the manifest value.
            match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?), (Fast|Medium|Thorough) only", factor)
            required(match is not None, "Invalid per-case Spark limit.")
            factor = float(match[1])
            capped_tiers = (match[2],)
        limits_by_case = {(block, tier): speed["limits"][str(block)][tier] * factor
                          for block in BLOCKS for tier in capped_tiers}
    gain_specs = {gain["higher"]: gain for gain in quality.get("tier_gain", [])}
    efficiency_spec = quality.get("time_efficiency")
    anchors = {spec["project_tier"]: spec for spec in quality.get("cross_tier_anchor", [])}
    spark_quality = quality["spark_4x4_fast"]
    arm_main = arm["main_max_loss_db"]
    arm_single = arm["per_original_max_loss_db"]
    sections = []
    for api, order, channels in product(APIS, ORDERS, CHANNELS):
        entries = [i for i in inputs.values() if i.channels == channels]
        holdout = [i for i in entries if i.split == "holdout"]
        frequency = [i for i in entries if i.split == "frequency"]
        rows = {i.key: captures.get((api, order, i.key, False), {}) for i in entries}
        section = {"api": api, "order": order, "channels": channels, "inputs": [], "groups": []}
        summaries = {}
        for i in entries:
            observed = rows[i.key]
            spark = observed.get(SPARK)
            ab, ba = (executions.get((api, o, i.key, False)) for o in ORDERS)
            order_pass = None if ab is None or ba is None else ab == ba[::-1]
            a, b = (captures.get((api, o, i.key, False), {}) for o in ORDERS)
            deterministic = aggregate_status(a[key].sha == b[key].sha for key in a.keys() & b.keys())
            capture_key = api, order, i.key, False
            failures_here = failures.get(capture_key, {})
            info = {"asset": i.asset, "size": i.size, "split": i.split, "stratum": i.stratum, "input_sha256": i.digest,
                    "assigned_weight": str(i.weight), "reverse_sequence_pass": order_pass,
                    "deterministic_across_orders": deterministic, "quality_order": ordered_checks(observed, i),
                    "environment": environments.get(capture_key), "rows": [],
                    "bd_psnr_db": {tier: bd_psnr(observed, tier, CHANNELS[channels]) for tier in TIERS}}
            if spark:
                info["spark"] = vars(spark)
            for block, tier in MATRIX:
                key = block, tier
                row = {"block": block, "tier": tier, "status": "missing"}
                info["rows"].append(row)
                summaries[i.key, key] = row
                if key in failures_here:
                    row.update(status="fail", error=failures_here[key])
                if key not in observed:
                    continue
                m = observed[key]
                row.update(vars(m), status="measured")
                main_loss = arm_main[tier] if isinstance(arm_main, dict) else arm_main
                single_loss = arm_single[tier] if isinstance(arm_single, dict) else arm_single
                row["arm_main"] = comparison(m.scores, m.arm, -main_loss)
                row["arm_single"] = comparison(m.scores, m.arm, -single_loss)
                if tier in anchors:
                    anchor = anchors[tier]
                    reference = observed.get((block, anchor["arm_preset"].lstrip("-").capitalize()))
                    if reference:
                        row["anchor"] = comparison(m.scores, reference.arm, anchor["per_original_min_delta_db"])
                if tier in gain_specs:
                    gain = gain_specs[tier]
                    reference = observed.get((block, gain["lower"]))
                    if reference:
                        row["tier_gain"] = comparison(m.scores, reference.scores, gain["per_original_min_delta_db"])
                if key == BASE and spark:
                    row["spark"] = comparison(m.scores, spark.scores, spark_quality["per_original_min_delta_db"])
                if relative_to_spark and spark:
                    row["spark_p50_ratio"] = m.timing["p50"] / spark.timing["p50"]
                    if key in limits_by_case:
                        row["spark_p50_case_limit"] = limits_by_case[key]
                        row["spark_p50_case_pass"] = row["spark_p50_ratio"] <= limits_by_case[key]
                if i.split == "holdout" and i.size == 512:
                    limit = performance["absolute_budget_512_p95_ms"][api][tier]
                    row.update(p95_limit_ms=limit, p95_pass=m.timing["p95"] <= limit)
                    if key == BASE and spark:
                        row["spark_exceeds_p95_budget"] = spark.timing["p95"] > limit
                if i.split == "frequency":
                    regression = quality["frequency_regression"]
                    frequency_loss = regression["per_input_max_arm_loss_db"]
                    if frequency_loss == "per_original_max_loss_db of the tier":
                        frequency_loss = single_loss
                    row["frequency_arm"] = comparison(m.scores, m.arm, -frequency_loss)
                    if key == BASE and spark:
                        row["frequency_spark"] = comparison(m.scores, spark.scores, regression["spark_4x4_fast_min_delta_db"])
            if SPARK in failures_here:
                info["spark_failure"] = failures_here[SPARK]
            section["inputs"].append(info)
        for block, tier in MATRIX:
            key = block, tier
            ratio = timed_ratio(holdout, rows, key, time_baseline)
            limit = speed["limits"][str(block)][tier]
            ratio["limit"] = limit
            ratio["pass"] = None if ratio["ratio"] is None else ratio["ratio"] <= limit
            if key in limits_by_case:
                case_limit = limits_by_case[key]
                ratio["per_case_limit"] = case_limit
                ratio["pass_per_case"] = None if ratio["ratio"] is None else ratio["worst_case_ratio"] <= case_limit
            baseline_key = f"{api}/{order}/{channels}/{block}/{tier}"
            ratio["baseline_multiple"] = baseline.get(baseline_key)
            ratio["regression_pass"] = (None if ratio["ratio"] is None or baseline_key not in baseline
                                        else ratio["ratio"] <= 1.10 * baseline[baseline_key])
            group = {"block": block, "tier": tier, "holdout_relative": ratio,
                     "strata_relative": {name: timed_ratio([i for i in holdout if i.stratum == name], rows, key, time_baseline)
                                         for name in sorted({i.stratum for i in holdout})},
                     "holdout_arm": group_quality(holdout, summaries, key, "arm_main", arm["main_min_pass"][channels]),
                     "frequency_arm": aggregate_status(
                         summaries[i.key, key].get("frequency_arm", {}).get("pass") for i in frequency)}
            if tier in anchors:
                required_count = quality["groups"][channels]["holdout_originals"]
                group["anchor"] = group_quality(holdout, summaries, key, "anchor", required_count, median,
                                                anchors[tier]["group_median_min_delta_db"])
            if tier in gain_specs:
                required_count = quality["groups"][channels]["holdout_originals"]
                group["tier_gain"] = group_quality(holdout, summaries, key, "tier_gain", required_count,
                                                   average, gain_specs[tier]["group_mean_min_delta_db"])
                if efficiency_spec:
                    faster = (block, gain_specs[tier]["lower"])
                    time_ratio = timed_ratio(holdout, rows, key, faster)
                    group["time_efficiency"] = time_efficiency(holdout, summaries, key, time_ratio,
                                                               efficiency_spec["min_db_per_doubling"])
            if key == BASE:
                p50 = timed_ratio(holdout, rows, BASE, SPARK)
                # Revisions 3 and 4 define S as Spark P50 for relative measurements.
                p95_reference = "p50" if relative_to_spark else "p95"
                p95 = timed_ratio(holdout, rows, BASE, SPARK, "p95", p95_reference)
                if relative_to_spark:
                    parity = None if p95["ratio"] is None else p95["ratio"] <= speed["four_fast_p95_ratio_max"]
                else:
                    limits = performance["spark_parity_4x4_fast"]
                    parity = (None if p50["ratio"] is None or p95["ratio"] is None else
                              p50["ratio"] <= limits["max_weighted_p50_ratio"] and p95["ratio"] <= limits["max_weighted_p95_ratio"]
                              and p50["worst_case_ratio"] <= limits["max_case_p50_ratio"])
                group["spark_timing"] = {"p50": p50, "p95": p95, "p95_reference": p95_reference, "pass": parity}
                group["spark_timing"]["strata"] = {
                    name: {m: timed_ratio([i for i in holdout if i.stratum == name], rows, BASE, SPARK, m,
                                           p95_reference if m == "p95" else None)
                           for m in ("p50", "p95")} for name in group["strata_relative"]}
                required_count = quality["groups"][channels]["holdout_originals"]
                group["spark_quality"] = group_quality(holdout, summaries, BASE, "spark", required_count,
                                                       average, spark_quality["group_mean_min_delta_db"])
                group["frequency_spark"] = aggregate_status(
                    summaries[i.key, BASE].get("frequency_spark", {}).get("pass") for i in frequency)
            section["groups"].append(group)
        section.update(timing_order(holdout, rows))
        sections.append(section)
    return sections


def timing_order(entries, rows):
    reversals, ordering = [], []
    comparable = 0
    for block in BLOCKS:
        for fast, slow in pairwise(TIERS):
            ratio = timed_ratio(entries, rows, (block, slow), (block, fast))
            ordering.append(dict(ratio, block=block, faster=fast, slower=slow,
                                 **{"pass": None if ratio["ratio"] is None else ratio["ratio"] > 1}))
        for i in entries:
            values = [rows[i.key].get((block, tier)) for tier in TIERS]
            if all(values):
                comparable += 1
                times = [value.timing["p50"] for value in values]
                if any(left >= right for left, right in pairwise(times)):
                    reversals.append({"input": i.key, "block": block, "p50_ms": times})
    expected = len(BLOCKS) * len(entries)
    return {"timing_order": ordering, "timing_reversals": reversals,
            "timing_reversal_pass": None if comparable != expected else len(reversals) / expected <= 0.05}


def aggregate_status(values):
    values = list(values)
    if False in values:
        return False
    return True if values and all(v is True for v in values) else None


def machine_checks(sections, baseline):
    for section in sections:
        yield section["timing_reversal_pass"]
        yield from (entry["pass"] for entry in section["timing_order"])
        for group in section["groups"]:
            yield group["holdout_arm"]["pass"]
            yield group["frequency_arm"]
            yield group["holdout_relative"]["pass"]
            if "pass_per_case" in group["holdout_relative"]:
                yield group["holdout_relative"]["pass_per_case"]
            if baseline:
                yield group["holdout_relative"]["regression_pass"]
            for name in ("anchor", "tier_gain", "spark_quality"):
                if name in group:
                    yield group[name]["pass"]
                    yield group[name]["pass_delta"]
            if "time_efficiency" in group:
                yield group["time_efficiency"]["pass"]
            if "spark_timing" in group:
                yield group["spark_timing"]["pass"]
                yield group["frequency_spark"]
        for info in section["inputs"]:
            if info["split"] == "development":
                yield from (check["pass"] for check in info["quality_order"] if check["pass"] is not None)
                continue
            yield aggregate_status(check["pass"] for check in info["quality_order"])
            yield info["reverse_sequence_pass"]
            yield info["deterministic_across_orders"]
            yield info["environment"]["ScheduleValid"] if info["environment"] else None
            yield False if info.get("spark_failure") else True if "spark" in info else None
            for row in info["rows"]:
                yield {"measured": True, "fail": False, "missing": None}[row["status"]]
                if info["split"] == "holdout":
                    yield row.get("arm_single", {}).get("pass")
                    if info["size"] == 512:
                        yield row.get("p95_pass")


def utc(value):
    date = datetime.fromisoformat(value)
    required(date.utcoffset() is not None, "Expected a capture timestamp with a time zone.")
    return date


def environment_check(environments):
    brightness, statuses = set(), []
    for data in environments.values():
        battery, charging, level = (data[name] for name in ("BatteryPercent", "Charging", "Brightness"))
        if battery is None or charging is None or level is None:
            statuses.append(None)
        else:
            brightness.add(level)
            statuses.append(type(battery) is int and 50 <= battery <= 100 and charging is False)
    return aggregate_status(statuses + [len(brightness) == 1 if brightness else None])


def full_reverse(inputs, environments, api):
    expected = {i.key for i in inputs.values() if i.split == "holdout"}
    sequences, bounds = [], []
    for order in ORDERS:
        entries = {key: data for (a, o, key, calibration), data in environments.items()
                   if a == api and o == order and not calibration and key in expected}
        if entries.keys() != expected or any(not data["StartedUtc"] for data in entries.values()):
            return None
        dated = sorted((utc(data["StartedUtc"]), key) for key, data in entries.items())
        if len({time for time, _ in dated}) != len(dated):
            return False
        sequences.append([key for _, key in dated])
        bounds.append((dated[0][0], dated[-1][0]))
    return bounds[0][1] < bounds[1][0] and sequences[0] == sequences[1][::-1]


def calibration_checks(inputs, captures, environments):
    checks = []
    for api, order, channels in product(APIS, ORDERS, CHANNELS):
        entries = [i for i in inputs.values() if i.channels == channels and (api, order, i.key, True) in captures]
        ratios = {}
        holdout_starts = [data["StartedUtc"] for (a, _, key, calibration), data in environments.items()
                          if a == api and not calibration and inputs[key].split == "holdout" and data["StartedUtc"]]
        for entry in entries:
            key = api, order, entry.key, True
            rows, env = captures.get(key, {}), environments.get(key, {})
            if not all(label in rows for label in AA_LABELS) or not env.get("ScheduleValid") or not env["StartedUtc"]:
                continue
            if holdout_starts and utc(env["StartedUtc"]) >= min(map(utc, holdout_starts)):
                continue
            first, second = (rows[label] for label in AA_LABELS)
            if first.sha == second.sha:
                ratios[f"{entry.asset}/{entry.size}"] = first.timing["p50"] / second.timing["p50"]
        ratio = (math.exp(math.fsum(math.log(v) for v in ratios.values()) / len(ratios))
                 if entries and len(ratios) == len(entries) else None)
        checks.append({"api": api, "order": order, "channels": channels, "per_case": ratios,
                       "weighted_p50_ratio": ratio, "pass": None if ratio is None else 0.97 <= ratio <= 1.03})
    return checks


def m0_checks(inputs, captures, environments, calibration):
    frequency = tuple(i for i in inputs.values() if i.split == "frequency")
    matrix = set(MATRIX) | {SPARK}
    checks = {"aa_noise": aggregate_status(check["pass"] for check in calibration)}
    for api in APIS:
        coverage, order = [], []
        for entry in frequency:
            observed = [captures.get((api, direction, entry.key, False), {}) for direction in ORDERS]
            timed = [environments.get((api, direction, entry.key, False), {}) for direction in ORDERS]
            complete = any(matrix <= rows.keys() and env.get("ScheduleValid") and env["TimerMethod"] == TIMERS[api]
                           for rows, env in zip(observed, timed))
            coverage.append(True if complete else None)
        for (a, _, key, is_calibration), rows in captures.items():
            if a == api and not is_calibration and inputs[key].split in ("development", "frequency"):
                order.extend(check["pass"] for check in ordered_checks(rows, inputs[key]) if check["pass"] is not None)
        checks[api] = {"frequency_coverage": aggregate_status(coverage),
                       "known_quality_order": aggregate_status(order)}
    return checks


def json_safe(value):
    if value == math.inf:
        return "+infinity"
    if value == -math.inf:
        return "-infinity"
    if isinstance(value, dict):
        return {k: json_safe(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [json_safe(v) for v in value]
    return value


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("captures", nargs="*", type=Path)
    parser.add_argument("--capture-list", action="append", default=[], type=Path,
                        help="Matrix captures.json. Can be supplied for each suite.")
    parser.add_argument("--manifest", type=Path, default=MANIFEST, help="Frozen manifest used for these captures.")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--serial", required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--development", action="store_true", help="Inspect development captures, including legacy samples.")
    mode.add_argument("--preflight", action="store_true", help="Audit a revision 2 calibration and development suite for M0.")
    parser.add_argument("--baseline", type=Path, help="Compare with relative multiples from the first complete timing run.")
    parser.add_argument("--write-baseline", type=Path, help="Save relative multiples after the first complete timing run.")
    parser.add_argument("--exposure-log", type=Path,
                        help='Freeze JSON with build fingerprints, "FrozenUtc", and "Exposures" containing RunId entries.')
    parser.add_argument("--visual-review", type=Path,
                        help='Review JSON with "ApkSha256", "passed" and "evidence" for the same APK.')
    args = parser.parse_args()
    raw_manifest = args.manifest.read_bytes()
    spec = json.loads(raw_manifest)
    revision = spec["acceptance_revision"]
    required(spec["version"] == 1 and type(revision) is int and revision >= 2,
             "Expected the version 1 acceptance manifest with revision 2 or later.")
    quality = spec["quality"]
    required(tuple(quality["apis"]) == APIS and tuple(quality["tiers"]) == TIERS
             and tuple(quality["block_sizes"]) == BLOCKS, "Unsupported API, tier or footprint matrix.")
    if efficiency := quality.get("time_efficiency"):
        adjacent = {(higher, lower) for lower, higher in pairwise(TIERS)}
        comparisons = {(gain["higher"], gain["lower"]) for gain in quality.get("tier_gain", [])}
        minimum = efficiency["min_db_per_doubling"]
        required(comparisons == adjacent and type(minimum) in (int, float) and math.isfinite(minimum) and minimum > 0,
                 "Expected a positive time efficiency threshold with both adjacent tier gains.")
    inputs = frozen_inputs(spec)
    manifest_sha = digest(raw_manifest)
    captures, failures, executions, environments, ref_cache = {}, {}, {}, {}, {}
    build = None
    folders = args.captures + [Path(folder) for path in args.capture_list for folder in read(path)]
    if not folders:
        parser.error("Supply capture directories or at least one --capture-list.")
    with ArmCodec() as codec:
        for folder in folders:
            try:
                key, rows, outcomes, execution, identity, environment = load_capture(
                    folder, inputs, codec, ref_cache, manifest_sha, args.serial, args.development,
                    allow_holdout=bool(args.exposure_log) and not (args.development or args.preflight))
                required(key not in captures, f"Duplicate capture {key}.")
                required(build is None or build == identity, "Mixed APK, encoder, Spark or timer fingerprints.")
            except (OSError, ValueError, KeyError) as error:
                parser.error(f"{folder}: {error}")
            build = identity
            captures[key], failures[key], executions[key] = rows, outcomes, execution
            environments[key] = environment
    visual = read(args.visual_review) if args.visual_review else None
    if visual is not None:
        required(build and visual["ApkSha256"] == build["ApkSha256"] and type(visual["passed"]) is bool and visual["evidence"],
                 "Visual review must identify the measured APK and evidence.")
    exposure = read(args.exposure_log) if args.exposure_log else None
    exposure_pass = None
    if exposure is not None:
        exposure_pass = bool(build) and all(exposure[k] == v for k, v in build.items())
        frozen = utc(exposure["FrozenUtc"])
        logged = {entry["RunId"]: entry for entry in exposure["Exposures"]}
        exposure_pass &= len(logged) == len(exposure["Exposures"])
        for (api, order, key, calibration), env in environments.items():
            if inputs[key].split == "holdout" and not calibration:
                start = env["StartedUtc"]
                record = logged.get(env["RunId"], {})
                recorded_start = record.get("StartedUtc")
                exposure_pass &= (start is not None and recorded_start is not None
                                  and utc(start) == utc(recorded_start) and utc(start) > frozen
                                  and record.get("AssetId") == key[0] and record.get("Size") == key[1]
                                  and record.get("Api") == api and record.get("Order") == order)
    baseline = {}
    if args.baseline:
        previous = read(args.baseline)
        required(previous["manifest_sha256"] == manifest_sha, "Baseline manifest mismatch.")
        baseline = previous["relative_p50_multipliers"]
        required(len(baseline) == len(APIS) * len(ORDERS) * len(CHANNELS) * len(MATRIX)
                 and all(type(v) in (int, float) and math.isfinite(v) and v > 0 for v in baseline.values()),
                 "Expected a complete set of relative baseline multipliers.")
    sections = audit(inputs, captures, failures, executions, environments, spec, baseline)
    calibration = calibration_checks(inputs, captures, environments)
    run_order = {api: full_reverse(inputs, environments, api) for api in APIS}
    environment = environment_check(environments)
    m0 = m0_checks(inputs, captures, environments, calibration)
    preflight_values = [m0["aa_noise"], environment, *(value for api in APIS for value in m0[api].values())]
    m0_pass = not args.development and all(value is True for value in preflight_values)
    checks = [*machine_checks(sections, baseline), *run_order.values(), exposure_pass, environment,
              *preflight_values, None if visual is None else visual["passed"]]
    status = Counter("pass" if value is True else "fail" if value is False else "missing" for value in checks)
    passed = not (args.development or args.preflight) and status["fail"] == status["missing"] == 0
    report = {"formal_pass": passed, "machine_checks": status, "visual_review": visual,
              "acceptance_revision": revision, "exposure_log_pass": exposure_pass, "environment_pass": environment,
              "relative_p50_baseline": "Spark 4×4" if "relative_to_spark" in spec["performance"] else "project 4×4 Fast",
              "aa_calibration": calibration, "m0_pass": m0_pass, "m0_checks": m0, "full_reverse_order": run_order,
              "manifest_sha256": manifest_sha, "arm_version": spec["quality"]["arm_version"], "arm_library_sha256": LIB_SHA256,
              "device": DEVICE, "serial": args.serial, "build": build, "sections": sections}
    args.output.write_text(json.dumps(json_safe(report), ensure_ascii=False, indent=2, allow_nan=False) + "\n",
                           encoding="utf-8")
    if args.write_baseline and not args.development and environment is True and exposure_pass is True and all(run_order.values()):
        multiples = {f"{s['api']}/{s['order']}/{s['channels']}/{g['block']}/{g['tier']}": g["holdout_relative"]["ratio"]
                     for s in sections for g in s["groups"]}
        if all(value is not None for value in multiples.values()):
            payload = {"manifest_sha256": manifest_sha, "relative_p50_multipliers": multiples}
            with args.write_baseline.open("x", encoding="utf-8") as stream:
                json.dump(payload, stream, indent=2)
                stream.write("\n")
    print(f"Audited {len(captures)} captures. {dict(status)}. M0 pass: {m0_pass}. Formal pass: {passed}.")
    return 0 if passed or args.preflight and m0_pass else 2


if __name__ == "__main__":
    raise SystemExit(main())

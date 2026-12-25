#!/usr/bin/env python3
"""
Synchronizes the self-contained WebGL C++ ASTC CPU plugin (Assets/ASTC Encoder/Plugins/WebGL/AstcCpuWebGL.cpp)
and its WebGL-only Unity PluginImporter .meta file from ThirdParty/astc-encoder/Source.

Why source-level C++ plugin for WebGL:
  Unity 2022.3 ships Emscripten 3.1.8 while Unity 6 ships Emscripten 3.1.38+ / 4.x.
  Prebuilt .a / .bc archives suffer from LLVM bitcode / wasm-ld ABI mismatches across Unity versions.
  Shipping a self-contained C++ unity-build translation unit lets Unity's own built-in em++ compile
  ARM astc-encoder directly from source with automatic compile-time __wasm_simd128__ detection:
    - With -msimd128 (Unity WebAssembly 2023): ASTCENC_SSE=41, ASTCENC_POPCNT=1 (SSE4.1 -> Wasm SIMD128)
    - Without -msimd128: ASTCENC_SSE=0, ASTCENC_POPCNT=0 (4-wide scalar fallback)

Usage:
  python3 .github/scripts/sync-webgl-cpu-plugin.py           # Generate / update WebGL C++ plugin & .meta
  python3 .github/scripts/sync-webgl-cpu-plugin.py --check   # CI check that committed files are up-to-date
"""

from __future__ import annotations

import argparse
import difflib
import hashlib
import os
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

CORE_CPP_FILES = [
    "astcenc_averages_and_directions.cpp",
    "astcenc_block_sizes.cpp",
    "astcenc_color_quantize.cpp",
    "astcenc_color_unquantize.cpp",
    "astcenc_compress_symbolic.cpp",
    "astcenc_compute_variance.cpp",
    "astcenc_decompress_symbolic.cpp",
    "astcenc_diagnostic_trace.cpp",
    "astcenc_entry.cpp",
    "astcenc_find_best_partitioning.cpp",
    "astcenc_ideal_endpoints_and_weights.cpp",
    "astcenc_image.cpp",
    "astcenc_integer_sequence.cpp",
    "astcenc_mathlib.cpp",
    "astcenc_mathlib_softfloat.cpp",
    "astcenc_partition_tables.cpp",
    "astcenc_percentile_tables.cpp",
    "astcenc_pick_best_endpoint_format.cpp",
    "astcenc_quantization.cpp",
    "astcenc_symbolic_physical.cpp",
    "astcenc_weight_align.cpp",
    "astcenc_weight_quant_xfer_tables.cpp",
]

TOP_LEVEL_HEADERS = {
    "astcenc.h",
    "astcenc_mathlib.h",
    "astcenc_vecmathlib.h",
    "astcenc_internal.h",
    "astcenc_diagnostic_trace.h",
    "astcenc_internal_entry.h",
}

WASM_VECMATH_SUBHEADERS = {
    "astcenc_vecmathlib_sse_4.h",
    "astcenc_vecmathlib_none_4.h",
    "astcenc_vecmathlib_common_4.h",
}

UNUSED_ISA_SUBHEADERS = {
    "astcenc_vecmathlib_avx2_8.h",
    "astcenc_vecmathlib_neon_4.h",
    "astcenc_vecmathlib_sve_8.h",
    "astcenc_vecmathlib_rvv_n.h",
}

LOCAL_INCLUDE_RE = re.compile(r'^\s*#\s*include\s+"([^"]+)"\s*(?://.*)?$')
SYSTEM_INCLUDE_RE = re.compile(r'^\s*#\s*include\s*<([^>]+)>\s*(?://.*)?$')

# Standard library & SIMD headers hoisted to global scope before opening the internal C++ namespace.
HOISTED_SYSTEM_HEADERS = {
    "algorithm",
    "array",
    "assert.h",
    "atomic",
    "cassert",
    "cfenv",
    "cfloat",
    "cmath",
    "condition_variable",
    "cstdarg",
    "cstddef",
    "cstdint",
    "cstdio",
    "cstdlib",
    "cstring",
    "functional",
    "immintrin.h",
    "limits",
    "mutex",
    "new",
    "stdbool.h",
    "stddef.h",
    "stdint.h",
    "stdio.h",
    "type_traits",
    "utility",
}


def deterministic_guid(rel_asset_path: str) -> str:
    normalized = rel_asset_path.replace("\\", "/")
    return hashlib.md5(f"com.aperture.astcenc:{normalized}".encode("utf-8")).hexdigest()


def build_folder_meta(guid: str) -> str:
    return (
        "fileFormatVersion: 2\n"
        f"guid: {guid}\n"
        "folderAsset: yes\n"
        "DefaultImporter:\n"
        "  externalObjects: {}\n"
        "  userData: \n"
        "  assetBundleName: \n"
        "  assetBundleVariant: \n"
    )


def build_webgl_plugin_meta(guid: str) -> str:
    return (
        "fileFormatVersion: 2\n"
        f"guid: {guid}\n"
        "PluginImporter:\n"
        "  externalObjects: {}\n"
        "  serializedVersion: 2\n"
        "  iconMap: {}\n"
        "  executionOrder: {}\n"
        "  defineConstraints: []\n"
        "  isPreloaded: 0\n"
        "  isOverridable: 0\n"
        "  isExplicitlyReferenced: 0\n"
        "  validateReferences: 1\n"
        "  platformData:\n"
        "  - first:\n"
        "      : Any\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        Exclude Android: 1\n"
        "        Exclude Editor: 1\n"
        "        Exclude Linux64: 1\n"
        "        Exclude OSXUniversal: 1\n"
        "        Exclude WebGL: 0\n"
        "        Exclude Win: 1\n"
        "        Exclude Win64: 1\n"
        "        Exclude iOS: 1\n"
        "  - first:\n"
        "      Android: Android\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        CPU: ARMv7\n"
        "  - first:\n"
        "      Any: \n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings: {}\n"
        "  - first:\n"
        "      Editor: Editor\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        CPU: AnyCPU\n"
        "        DefaultValueInitialized: true\n"
        "        OS: AnyOS\n"
        "  - first:\n"
        "      Standalone: Linux64\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        CPU: None\n"
        "  - first:\n"
        "      Standalone: OSXUniversal\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        CPU: None\n"
        "  - first:\n"
        "      Standalone: Win\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        CPU: None\n"
        "  - first:\n"
        "      Standalone: Win64\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        CPU: None\n"
        "  - first:\n"
        "      WebGL: WebGL\n"
        "    second:\n"
        "      enabled: 1\n"
        "      settings: {}\n"
        "  - first:\n"
        "      iPhone: iOS\n"
        "    second:\n"
        "      enabled: 0\n"
        "      settings:\n"
        "        AddToEmbeddedBinaries: false\n"
        "        CPU: AnyCPU\n"
        "        CompileFlags: \n"
        "        FrameworkDependencies: \n"
        "  userData: \n"
        "  assetBundleName: \n"
        "  assetBundleVariant: \n"
    )


def read_lf(path: Path) -> str:
    return path.read_text(encoding="utf-8").replace("\r\n", "\n").replace("\r", "\n")


def ensure_submodule(repo_root: Path, submodule_dir: Path) -> None:
    if (submodule_dir / "Source" / "astcenc.h").is_file():
        return
    if (repo_root / ".git").exists():
        print("[sync-webgl-cpu-plugin] Initializing ThirdParty/astc-encoder submodule...", file=sys.stderr)
        subprocess.run(
            ["git", "-C", str(repo_root), "submodule", "update", "--init", "--depth", "1", "ThirdParty/astc-encoder"],
            check=True,
        )
    if not (submodule_dir / "Source" / "astcenc.h").is_file():
        raise FileNotFoundError(
            f"Missing {submodule_dir / 'Source' / 'astcenc.h'}. Run 'git submodule update --init ThirdParty/astc-encoder'."
        )


def parse_astcenc_version(submodule_dir: Path) -> str:
    cmake_txt = read_lf(submodule_dir / "CMakeLists.txt")
    m = re.search(r"project\s*\(\s*astcencoder\s+VERSION\s+([0-9]+\.[0-9]+\.[0-9]+)\s*\)", cmake_txt)
    if not m:
        raise RuntimeError("Could not parse astcencoder VERSION from ThirdParty/astc-encoder/CMakeLists.txt")
    return m.group(1)


def strip_comments(code: str) -> str:
    code = re.sub(r"/\*.*?\*/", "", code, flags=re.S)
    code = re.sub(r"//.*", "", code)
    return code


def detect_colliding_statics(source_dir: Path) -> dict[str, set[str]]:
    """
    Finds top-level static functions/variables/types declared in more than one .cpp translation unit
    so unity-build concatenation can isolate them cleanly via per-unit preprocessor renaming.
    """
    ignored = {"const", "inline", "constexpr", "unsigned", "signed", "int", "float", "double", "void", "bool"}
    symbol_to_files: dict[str, set[str]] = defaultdict(set)

    for cpp_name in CORE_CPP_FILES:
        clean = strip_comments(read_lf(source_dir / cpp_name))
        for m in re.finditer(
            r"(?m)^static\s+(?:inline\s+|constexpr\s+|const\s+|ASTCENC_SIMD_INLINE\s+|ASTCENC_NO_INLINE\s+)*"
            r"(?:unsigned\s+|signed\s+)*[\w:<>\*&\s]+?\b(\w+)\s*(?:\(|\[|=|\{|;)",
            clean,
        ):
            sym = m.group(1)
            if sym not in ignored:
                symbol_to_files[sym].add(cpp_name)

        for m in re.finditer(r"(?m)^template\s*<[^>]+>\s*static\s+[\s\S]*?\b(\w+)\s*\(", clean):
            sym = m.group(1)
            if sym not in ignored:
                symbol_to_files[sym].add(cpp_name)

    file_collisions: dict[str, set[str]] = defaultdict(set)
    for sym, files in symbol_to_files.items():
        if len(files) > 1:
            for f in files:
                file_collisions[f].add(sym)
    return file_collisions


def detect_unclosed_defines(cpp_text: str) -> list[str]:
    """Finds #define macros in a .cpp file that are not paired with #undef in the same .cpp file."""
    clean = strip_comments(cpp_text)
    defined_order: list[str] = []
    active: set[str] = set()
    for line in clean.split("\n"):
        m_def = re.match(r"^\s*#\s*define\s+([A-Za-z_]\w*)\b", line)
        if m_def:
            name = m_def.group(1)
            if name not in defined_order:
                defined_order.append(name)
            active.add(name)
            continue
        m_undef = re.match(r"^\s*#\s*undef\s+([A-Za-z_]\w*)\b", line)
        if m_undef:
            active.discard(m_undef.group(1))
    return [name for name in defined_order if name in active]


def filter_system_include(line: str) -> str:
    sm = SYSTEM_INCLUDE_RE.match(line)
    if sm and sm.group(1) in HOISTED_SYSTEM_HEADERS:
        return f"// [sync-webgl-cpu-plugin] <{sm.group(1)}> hoisted to global scope"
    return line


def expand_vecmathlib(source_dir: Path) -> str:
    vec_lines = read_lf(source_dir / "astcenc_vecmathlib.h").split("\n")
    out: list[str] = []
    for line in vec_lines:
        m = LOCAL_INCLUDE_RE.match(line)
        if not m:
            out.append(filter_system_include(line))
            continue
        inc_name = m.group(1)
        if inc_name in WASM_VECMATH_SUBHEADERS:
            out.append(f"// --- BEGIN INLINED {inc_name} ---")
            sub_text = read_lf(source_dir / inc_name)
            for sub_line in sub_text.split("\n"):
                sub_m = LOCAL_INCLUDE_RE.match(sub_line)
                if sub_m:
                    raise RuntimeError(f"Unexpected nested local include '{sub_m.group(1)}' inside {inc_name}")
                out.append(filter_system_include(sub_line))
            out.append(f"// --- END INLINED {inc_name} ---")
        elif inc_name in UNUSED_ISA_SUBHEADERS:
            out.append(f'#error "{inc_name} should not be included in WebAssembly target builds"')
        else:
            raise RuntimeError(f"Unexpected local include '{inc_name}' in astcenc_vecmathlib.h")
    return "\n".join(out)


def expand_top_header(source_dir: Path, header_name: str, emitted: set[str]) -> str:
    assert header_name not in emitted, f"Header {header_name} already emitted"
    emitted.add(header_name)

    if header_name == "astcenc_vecmathlib.h":
        return expand_vecmathlib(source_dir)

    lines = read_lf(source_dir / header_name).split("\n")
    out: list[str] = [f"// ============================================================================", f"// BEGIN HEADER: {header_name}", f"// ============================================================================"]
    for line in lines:
        m = LOCAL_INCLUDE_RE.match(line)
        if not m:
            out.append(filter_system_include(line))
            continue
        inc_name = m.group(1)
        if inc_name in emitted:
            out.append(f'// [sync-webgl-cpu-plugin] "{inc_name}" already inlined above')
        elif inc_name in TOP_LEVEL_HEADERS:
            out.append(expand_top_header(source_dir, inc_name, emitted))
        else:
            raise RuntimeError(f"Unexpected local include '{inc_name}' in {header_name}")
    out.append(f"// END HEADER: {header_name}")
    return "\n".join(out)


def generate_unity_build_cpp(submodule_dir: Path) -> str:
    source_dir = submodule_dir / "Source"
    version = parse_astcenc_version(submodule_dir)
    colliding_statics = detect_colliding_statics(source_dir)

    chunks: list[str] = []
    chunks.append(
        f"""// SPDX-License-Identifier: Apache-2.0
// ----------------------------------------------------------------------------
// Copyright 2011-2026 Arm Limited
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not
// use this file except in compliance with the License. You may obtain a copy
// of the License at:
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
// WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
// License for the specific language governing permissions and limitations
// under the License.
// ----------------------------------------------------------------------------
// AUTO-GENERATED BY .github/scripts/sync-webgl-cpu-plugin.py — DO NOT EDIT MANUALLY.
// Upstream: ARM astc-encoder v{version} (ThirdParty/astc-encoder/Source)
//
// Self-contained WebAssembly (Emscripten) source plugin for Unity WebGL (2022.3+ & Unity 6+).
// Compiled directly by Unity's built-in em++ to avoid .a / bitcode ABI incompatibilities across
// Emscripten versions while automatically leveraging WebAssembly SIMD128 when enabled (-msimd128).
// ----------------------------------------------------------------------------

// Ensure full compression + decompression support (ASTCENC_DECOMPRESS_ONLY = 0 / undefined).
// Note: astc-encoder tests `#if defined(ASTCENC_DECOMPRESS_ONLY)`, so keeping it undefined
// compiles both the full compressor and `astcenc_decompress_image` (LDR RGBA8/sRGB & HDR RGBA16F).
#ifdef ASTCENC_DECOMPRESS_ONLY
    #undef ASTCENC_DECOMPRESS_ONLY
#endif
#ifdef ASTCENC_DIAGNOSTICS
    #undef ASTCENC_DIAGNOSTICS
#endif
#ifdef ASTCENC_DYNAMIC_LIBRARY
    #undef ASTCENC_DYNAMIC_LIBRARY
#endif

// Reset ISA selection macros before configuring for Emscripten WebAssembly
#undef ASTCENC_SSE
#undef ASTCENC_AVX
#undef ASTCENC_F16C
#undef ASTCENC_NEON
#undef ASTCENC_SVE
#undef ASTCENC_POPCNT
#undef ASTCENC_X86_GATHERS

#if defined(__wasm_simd128__)
    // Emscripten maps x86 SSE..SSE4.1 intrinsics (<immintrin.h> / <smmintrin.h>) directly to
    // 128-bit Wasm SIMD instructions, gated on the __SSE*__ feature macros when only -msimd128 is passed.
    #ifndef __SSE__
        #define __SSE__ 1
    #endif
    #ifndef __SSE2__
        #define __SSE2__ 1
    #endif
    #ifndef __SSE3__
        #define __SSE3__ 1
    #endif
    #ifndef __SSSE3__
        #define __SSSE3__ 1
    #endif
    #ifndef __SSE4_1__
        #define __SSE4_1__ 1
    #endif
    #define ASTCENC_SSE 41
    #define ASTCENC_POPCNT 1
    #define ASTCENC_AVX 0
    #define ASTCENC_F16C 0
    #define ASTCENC_NEON 0
    #define ASTCENC_SVE 0
    #define ASTCENC_X86_GATHERS 0
#else
    // 4-wide portable scalar fallback (ASTCENC_ISA_NONE) when built without -msimd128
    #define ASTCENC_SSE 0
    #define ASTCENC_POPCNT 0
    #define ASTCENC_AVX 0
    #define ASTCENC_F16C 0
    #define ASTCENC_NEON 0
    #define ASTCENC_SVE 0
    #define ASTCENC_X86_GATHERS 0
#endif

// Hoist standard C/C++ and SIMD headers to global scope before opening the internal namespace.
#include <algorithm>
#include <array>
#include <assert.h>
#include <atomic>
#include <cassert>
#include <cfenv>
#include <cfloat>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <limits>
#include <mutex>
#include <new>
#include <stdio.h>
#include <type_traits>
#include <utility>
#if ASTCENC_SSE != 0 || ASTCENC_AVX != 0 || ASTCENC_POPCNT != 0
    #include <immintrin.h>
#endif

// Isolate all internal C++ symbols of ARM astc-encoder inside a dedicated namespace so wasm-ld
// does not collide with Unity's WebGLSupport_CoreModule_Dynamic.a built-in ASTC codec symbols
// (e.g. init_partition_tables, quant_mode_table, encode_ise, decode_ise, astc::rand, float_to_sf16).
// Public `extern "C"` astcenc_* API functions keep unmangled global C linkage for IL2CPP P/Invoke.
namespace aperture_astcenc_webgl {{
// Preserve standard math overloads (e.g. abs(int)) alongside astcenc's vfloat4/vint4 vector overloads.
using std::abs;
using std::ceil;
using std::fabs;
using std::floor;
using std::max;
using std::min;
using std::round;
using std::sqrt;
"""
    )

    emitted_headers: set[str] = set()
    for hdr in [
        "astcenc.h",
        "astcenc_mathlib.h",
        "astcenc_internal.h",
        "astcenc_diagnostic_trace.h",
        "astcenc_internal_entry.h",
    ]:
        if hdr not in emitted_headers:
            chunks.append(expand_top_header(source_dir, hdr, emitted_headers))

    for cpp_name in CORE_CPP_FILES:
        cpp_text = read_lf(source_dir / cpp_name)
        unit_stem = Path(cpp_name).stem
        renamed_syms = sorted(colliding_statics.get(cpp_name, set()))
        unclosed_defs = detect_unclosed_defines(cpp_text)

        unit_lines: list[str] = [
            "",
            "// ============================================================================",
            f"// BEGIN SOURCE: {cpp_name}",
            "// ============================================================================",
        ]
        for sym in renamed_syms:
            unit_lines.append(f"#define {sym} {unit_stem}__{sym}")

        for line in cpp_text.split("\n"):
            m = LOCAL_INCLUDE_RE.match(line)
            if m:
                inc_name = m.group(1)
                if inc_name not in emitted_headers:
                    raise RuntimeError(f"Unresolved local include '{inc_name}' in {cpp_name}")
                unit_lines.append(f'// [sync-webgl-cpu-plugin] "{inc_name}" inlined above')
            else:
                unit_lines.append(filter_system_include(line))

        for macro_name in unclosed_defs:
            unit_lines.append(f"#ifdef {macro_name}")
            unit_lines.append(f"    #undef {macro_name}")
            unit_lines.append("#endif")

        for sym in renamed_syms:
            unit_lines.append(f"#undef {sym}")

        unit_lines.append(f"// END SOURCE: {cpp_name}")
        chunks.append("\n".join(unit_lines))

    chunks.append(
        """
} // namespace aperture_astcenc_webgl

// Diagnostic helper queryable by WebAssembly test harnesses to verify active compile-time ISA path
// (returns 41 when compiled with -msimd128 -> SSE4.1-on-Wasm-SIMD128, or 0 for 4-wide scalar fallback).
extern "C" int astcenc_webgl_compiled_isa()
{
    return ASTCENC_SSE;
}
"""
    )

    return "\n".join(chunks).rstrip("\n") + "\n"


def check_or_write_file(target_path: Path, expected_content: str, check_only: bool) -> bool:
    if target_path.is_file():
        actual_content = read_lf(target_path)
        if actual_content == expected_content:
            return True
        if check_only:
            diff = list(
                difflib.unified_diff(
                    actual_content.splitlines(),
                    expected_content.splitlines(),
                    fromfile=f"{target_path} (actual)",
                    tofile=f"{target_path} (expected)",
                    lineterm="",
                    n=3,
                )
            )
            print(f"[sync-webgl-cpu-plugin] ERROR: {target_path} is out of date:", file=sys.stderr)
            for line in diff[:80]:
                print(f"  {line}", file=sys.stderr)
            return False
    else:
        if check_only:
            print(f"[sync-webgl-cpu-plugin] ERROR: Missing expected file {target_path}", file=sys.stderr)
            return False

    target_path.parent.mkdir(parents=True, exist_ok=True)
    with open(target_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(expected_content)
    return True


def verify_webgl_plugin_meta_policy(meta_path: Path) -> bool:
    if not meta_path.is_file():
        print(f"[sync-webgl-cpu-plugin] ERROR: Missing WebGL PluginImporter meta file: {meta_path}", file=sys.stderr)
        return False
    txt = read_lf(meta_path)
    if not re.search(r"^guid:\s*[0-9a-f]{32}\s*$", txt, re.M):
        print(f"[sync-webgl-cpu-plugin] ERROR: Invalid GUID in {meta_path}", file=sys.stderr)
        return False
    # Verify WebGL is enabled and Editor / Any are disabled
    if not re.search(r"WebGL:\s*WebGL\s*\n\s*second:\s*\n\s*enabled:\s*1\b", txt):
        print(f"[sync-webgl-cpu-plugin] ERROR: {meta_path} must enable WebGL platform", file=sys.stderr)
        return False
    if not re.search(r"Editor:\s*Editor\s*\n\s*second:\s*\n\s*enabled:\s*0\b", txt):
        print(f"[sync-webgl-cpu-plugin] ERROR: {meta_path} must disable Editor platform", file=sys.stderr)
        return False
    if not re.search(r":\s*Any\s*\n\s*second:\s*\n\s*enabled:\s*0\b", txt):
        print(f"[sync-webgl-cpu-plugin] ERROR: {meta_path} must disable AnyPlatform", file=sys.stderr)
        return False
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate or verify the WebGL ASTC CPU C++ source plugin.")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify that generated WebGL C++ plugin and .meta files are up-to-date without modifying files.",
    )
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[2]
    submodule_dir = repo_root / "ThirdParty" / "astc-encoder"
    ensure_submodule(repo_root, submodule_dir)

    webgl_dir = repo_root / "Assets" / "ASTC Encoder" / "Plugins" / "WebGL"
    webgl_dir_meta = repo_root / "Assets" / "ASTC Encoder" / "Plugins" / "WebGL.meta"
    cpp_path = webgl_dir / "AstcCpuWebGL.cpp"
    cpp_meta_path = webgl_dir / "AstcCpuWebGL.cpp.meta"
    fs_jslib_meta_path = webgl_dir / "AstcWebGLFsSync.jslib.meta"

    expected_cpp = generate_unity_build_cpp(submodule_dir)
    expected_cpp_meta = build_webgl_plugin_meta(deterministic_guid("Assets/ASTC Encoder/Plugins/WebGL/AstcCpuWebGL.cpp"))
    expected_folder_meta = build_folder_meta(deterministic_guid("Assets/ASTC Encoder/Plugins/WebGL"))

    ok = True
    if args.check:
        if not webgl_dir_meta.is_file():
            print(f"[sync-webgl-cpu-plugin] ERROR: Missing folder meta {webgl_dir_meta}", file=sys.stderr)
            ok = False
        else:
            folder_meta_txt = read_lf(webgl_dir_meta)
            if "folderAsset: yes" not in folder_meta_txt or not re.search(r"^guid:\s*[0-9a-f]{32}\s*$", folder_meta_txt, re.M):
                print(f"[sync-webgl-cpu-plugin] ERROR: Invalid folder meta {webgl_dir_meta}", file=sys.stderr)
                ok = False
    else:
        if not webgl_dir_meta.is_file():
            webgl_dir_meta.parent.mkdir(parents=True, exist_ok=True)
            with open(webgl_dir_meta, "w", encoding="utf-8", newline="\n") as f:
                f.write(expected_folder_meta)

    if not check_or_write_file(cpp_path, expected_cpp, args.check):
        ok = False
    if not check_or_write_file(cpp_meta_path, expected_cpp_meta, args.check):
        ok = False

    if not verify_webgl_plugin_meta_policy(cpp_meta_path):
        ok = False
    if fs_jslib_meta_path.is_file() and not verify_webgl_plugin_meta_policy(fs_jslib_meta_path):
        ok = False

    if not ok:
        print("[sync-webgl-cpu-plugin] Check FAILED. Run 'python3 .github/scripts/sync-webgl-cpu-plugin.py' to update.", file=sys.stderr)
        return 1

    version = parse_astcenc_version(submodule_dir)
    mode_str = "Verified" if args.check else "Generated"
    print(
        f"[sync-webgl-cpu-plugin] {mode_str} {cpp_path.relative_to(repo_root)} "
        f"({len(expected_cpp):,} bytes, astc-encoder v{version})."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())

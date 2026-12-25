#!/usr/bin/env python3
"""Transpile MIT pure-ALU ASTC HLSL kernels to WebGL 2.0 (#version 300 es) GLSL and C# registry.

Pipeline:
  HLSL (AstcGpuCore.hlsl / AstcGpuHdrFast4x4.hlsl / AstcGpuMipGenerator.compute)
    -> dxc -spirv -T ps_6_0 (non-inlining SPIRV-Tools optimization passes)
    -> spirv-cross --version 300 --es --glsl-emit-ubo-as-plain-uniforms
    -> WebGL 2.0 GLSL ES 3.00 normalization & static compliance checks
    -> glslangValidator compile & link verification (vertex + all 38 fragment shaders)
    -> Assets/ASTC Encoder/Runtime/Gpu/WebGL/AstcWebGL2Shaders.Generated.cs

Usage:
  python .github/scripts/generate-webgl2-shaders.py          # Regenerate & validate
  python .github/scripts/generate-webgl2-shaders.py --check  # Verify up-to-date & validate
"""

from __future__ import annotations

import argparse
import concurrent.futures
import difflib
import os
import platform
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile
from dataclasses import dataclass
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[2]
HLSL_SHADERS_DIR = REPO_ROOT / "Assets" / "ASTC Encoder" / "Runtime" / "Gpu" / "Shaders"
MIP_COMPUTE_PATH = REPO_ROOT / "Assets" / "ASTC Encoder" / "Runtime" / "Resources" / "AstcGpuMipGenerator.compute"
OUTPUT_CS_PATH = (
    REPO_ROOT
    / "Assets"
    / "ASTC Encoder"
    / "Runtime"
    / "Gpu"
    / "WebGL"
    / "AstcWebGL2Shaders.Generated.cs"
)

PINNED_DXC_VERSION = "v1.10.2611"
PINNED_DXC_WIN_URL = (
    "https://github.com/microsoft/DirectXShaderCompiler/releases/download/"
    "v1.10.2611/dxc_2026_11_26.zip"
)
PINNED_DXC_LINUX_URL = (
    "https://github.com/microsoft/DirectXShaderCompiler/releases/download/"
    "v1.10.2611/linux_dxc_2026_11_25.x86_x64.tar.gz"
)

PINNED_SPIRV_CROSS_TAG = "vulkan-sdk-1.4.370.0"
PINNED_SPIRV_CROSS_URL = (
    "https://github.com/KhronosGroup/SPIRV-Cross/archive/refs/tags/"
    f"{PINNED_SPIRV_CROSS_TAG}.tar.gz"
)

PINNED_GLSLANG_TAG = "16.7.0"
PINNED_GLSLANG_URLS = {
    ("Windows", "AMD64"): f"https://github.com/KhronosGroup/glslang/releases/download/{PINNED_GLSLANG_TAG}/glslang-{PINNED_GLSLANG_TAG}-windows-x86_64-release.zip",
    ("Windows", "x86_64"): f"https://github.com/KhronosGroup/glslang/releases/download/{PINNED_GLSLANG_TAG}/glslang-{PINNED_GLSLANG_TAG}-windows-x86_64-release.zip",
    ("Windows", "ARM64"): f"https://github.com/KhronosGroup/glslang/releases/download/{PINNED_GLSLANG_TAG}/glslang-{PINNED_GLSLANG_TAG}-windows-aarch64-release.zip",
    ("Linux", "x86_64"): f"https://github.com/KhronosGroup/glslang/releases/download/{PINNED_GLSLANG_TAG}/glslang-{PINNED_GLSLANG_TAG}-linux-x86_64-release.zip",
    ("Darwin", "x86_64"): f"https://github.com/KhronosGroup/glslang/releases/download/{PINNED_GLSLANG_TAG}/glslang-{PINNED_GLSLANG_TAG}-macos-universal-release.zip",
    ("Darwin", "arm64"): f"https://github.com/KhronosGroup/glslang/releases/download/{PINNED_GLSLANG_TAG}/glslang-{PINNED_GLSLANG_TAG}-macos-universal-release.zip",
}

# Non-inlining, non-SSA SPIRV-Tools optimization pipeline:
# 1. Preserves structured helper functions so browser WebGL 2.0 ANGLE/D3D11/Metal/GLES drivers
#    compile shaders ~10x faster and smaller than monolithic exhaustive-inlined -O3 output.
# 2. Deliberately omits local-to-SSA passes (--ssa-rewrite, --eliminate-local-*, --convert-local-access-chains)
#    because SPIR-V OpPhi chains lower via SPIRV-Cross to multi-assignment comma-operator `for` loops
#    that Qualcomm Adreno 750 GLSL ES 3.00 miscompiles (e.g. flipping CEM bit 15 on HDR shaders).
DXC_SPIRV_OCONFIG = (
    "-Oconfig="
    "--eliminate-dead-branches,"
    "--merge-return,"
    "--eliminate-dead-functions,"
    "--eliminate-dead-code-aggressive,"
    "--simplify-instructions,"
    "--eliminate-dead-branches,"
    "--cfg-cleanup,"
    "--eliminate-dead-functions,"
    "--compact-ids"
)

# Exhaustive-inlining, non-SSA pipeline for the compact 12x12 LDR Fast kernel only:
# works around a Qualcomm Adreno 750 GLSL ES 3.00 non-inlined `out bool` miscompile in
# AstcQuantizeEndpoints -> AstcPack36TritsQ3Weights that otherwise inverts all 36 trit weights.
DXC_SPIRV_OCONFIG_INLINE = (
    "-Oconfig="
    "--eliminate-dead-branches,"
    "--merge-return,"
    "--inline-entry-points-exhaustive,"
    "--eliminate-dead-branches,"
    "--eliminate-dead-functions,"
    "--eliminate-dead-code-aggressive,"
    "--simplify-instructions,"
    "--cfg-cleanup,"
    "--compact-ids"
)

BLOCK_SPECS = [
    (4, 4, "Block4x4", "ASTC_STRIP_4X4"),
    (5, 5, "Block5x5", "ASTC_STRIP_5X5"),
    (6, 6, "Block6x6", "ASTC_STRIP_6X6"),
    (8, 8, "Block8x8", "ASTC_STRIP_8X8"),
    (10, 10, "Block10x10", "ASTC_STRIP_10X10"),
    (12, 12, "Block12x12", "ASTC_STRIP_12X12"),
]

QUALITY_SPECS = [
    ("Fast", 0, "ASTC_STRIP_FAST"),
    ("Medium", 1, "ASTC_STRIP_MED"),
    ("Thorough", 2, "ASTC_STRIP_FULL"),
]

FULLSCREEN_VERTEX_GLSL = """#version 300 es
precision highp float;
precision highp int;
void main()
{
vec2 uv = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0);
}
"""

FORBIDDEN_WEBGL2_IDENTIFIERS = (
    "gl_GlobalInvocationID",
    "gl_LocalInvocationID",
    "gl_WorkGroupID",
    "gl_LocalInvocationIndex",
    "bitCount",
    "bitfieldReverse",
    "bitfieldExtract",
    "bitfieldInsert",
    "findLSB",
    "findMSB",
    "uaddCarry",
    "usubBorrow",
    "umulExtended",
    "imulExtended",
    "ldexp",
    "frexp",
    "imageLoad",
    "imageStore",
    "atomicAdd",
    "atomicOr",
    "atomicAnd",
    "atomicMin",
    "atomicMax",
    "atomicExchange",
    "atomicCompSwap",
    "memoryBarrier",
    "barrier",
)


@dataclass(frozen=True)
class ToolPaths:
    dxc: Path
    dxc_env: dict[str, str]
    spirv_cross: Path
    glslang: Path


@dataclass(frozen=True)
class FragmentJob:
    key: str
    hlsl_source: str
    tex_name: str
    out_type: str
    out_name: str
    cs_const_name: str
    cs_guard: str
    dxc_oconfig: str = DXC_SPIRV_OCONFIG


def _make_executable(path: Path) -> None:
    if os.name != "nt" and path.exists():
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _download_file(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "astcenc-webgl2-shader-gen/1.0"})
    with urllib.request.urlopen(req, timeout=120) as resp, open(tmp, "wb") as out:
        shutil.copyfileobj(resp, out)
    tmp.replace(dest)


def _find_system_dxc() -> Path | None:
    found = shutil.which("dxc")
    if found:
        return Path(found)
    vulkan_sdk = os.environ.get("VULKAN_SDK")
    if vulkan_sdk:
        cand = Path(vulkan_sdk) / "Bin" / ("dxc.exe" if os.name == "nt" else "dxc")
        if cand.exists():
            return cand
        cand_lower = Path(vulkan_sdk) / "bin" / ("dxc.exe" if os.name == "nt" else "dxc")
        if cand_lower.exists():
            return cand_lower
    if os.name == "nt":
        kits = Path(r"C:\Program Files (x86)\Windows Kits\10\bin")
        if kits.exists():
            arch = "arm64" if platform.machine().upper() == "ARM64" else "x64"
            candidates = sorted(kits.glob(f"10.*/{arch}/dxc.exe"), reverse=True)
            if candidates:
                return candidates[0]
    return None


def _resolve_dxc(override: str | None, tools_dir: Path) -> tuple[Path, dict[str, str]]:
    env = dict(os.environ)
    if override:
        p = Path(override).resolve()
        if not p.exists():
            raise FileNotFoundError(f"Specified --dxc binary does not exist: {p}")
        return p, env

    sys_name = platform.system()
    machine = platform.machine()
    dxc_root = tools_dir / f"dxc-{PINNED_DXC_VERSION}"

    if sys_name == "Windows":
        arch_dir = "arm64" if machine.upper() == "ARM64" else "x64"
        pinned = dxc_root / "bin" / arch_dir / "dxc.exe"
        if not pinned.exists():
            try:
                archive = tools_dir / f"dxc-{PINNED_DXC_VERSION}.zip"
                print(f"[tools] Downloading pinned DXC {PINNED_DXC_VERSION} for Windows...", file=sys.stderr)
                _download_file(PINNED_DXC_WIN_URL, archive)
                dxc_root.mkdir(parents=True, exist_ok=True)
                with zipfile.ZipFile(archive, "r") as zf:
                    zf.extractall(dxc_root)
                archive.unlink(missing_ok=True)
            except Exception as exc:
                fallback = _find_system_dxc()
                if fallback:
                    print(f"[tools] Warning: could not download pinned DXC ({exc}); using {fallback}", file=sys.stderr)
                    return fallback, env
                raise
        return pinned, env

    if sys_name == "Linux" and machine in ("x86_64", "AMD64"):
        pinned = dxc_root / "bin" / "dxc"
        if not pinned.exists():
            try:
                archive = tools_dir / f"dxc-{PINNED_DXC_VERSION}.tar.gz"
                print(f"[tools] Downloading pinned DXC {PINNED_DXC_VERSION} for Linux x86_64...", file=sys.stderr)
                _download_file(PINNED_DXC_LINUX_URL, archive)
                dxc_root.mkdir(parents=True, exist_ok=True)
                with tarfile.open(archive, "r:gz") as tf:
                    tf.extractall(dxc_root)
                archive.unlink(missing_ok=True)
                if not pinned.exists():
                    found_bins = list(dxc_root.rglob("bin/dxc"))
                    if found_bins:
                        pinned = found_bins[0]
                _make_executable(pinned)
            except Exception as exc:
                fallback = _find_system_dxc()
                if fallback:
                    print(f"[tools] Warning: could not download pinned DXC ({exc}); using {fallback}", file=sys.stderr)
                    return fallback, env
                raise
        lib_dirs = [str(p.parent) for p in dxc_root.rglob("libdxcompiler.so*")]
        if lib_dirs:
            existing_ld = env.get("LD_LIBRARY_PATH", "")
            env["LD_LIBRARY_PATH"] = ":".join(lib_dirs + ([existing_ld] if existing_ld else []))
        _make_executable(pinned)
        return pinned, env

    fallback = _find_system_dxc()
    if fallback:
        return fallback, env
    raise RuntimeError("Could not locate or bootstrap 'dxc'. Pass --dxc <path> or set ASTC_DXC.")


def _find_system_spirv_cross() -> Path | None:
    found = shutil.which("spirv-cross")
    if found:
        return Path(found)
    vulkan_sdk = os.environ.get("VULKAN_SDK")
    if vulkan_sdk:
        for sub in ("Bin", "bin"):
            cand = Path(vulkan_sdk) / sub / ("spirv-cross.exe" if os.name == "nt" else "spirv-cross")
            if cand.exists():
                return cand
    return None


def _build_pinned_spirv_cross(sc_root: Path, exe_path: Path, tools_dir: Path) -> Path:
    archive = tools_dir / f"spirv-cross-{PINNED_SPIRV_CROSS_TAG}.tar.gz"
    print(f"[tools] Downloading & building pinned SPIRV-Cross ({PINNED_SPIRV_CROSS_TAG})...", file=sys.stderr)
    _download_file(PINNED_SPIRV_CROSS_URL, archive)
    sc_root.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive, "r:gz") as tf:
        tf.extractall(sc_root)
    archive.unlink(missing_ok=True)

    src_dir = next(sc_root.glob("SPIRV-Cross-*"))
    cpp_names = [
        "main.cpp",
        "spirv_cross.cpp",
        "spirv_parser.cpp",
        "spirv_cross_parsed_ir.cpp",
        "spirv_cfg.cpp",
        "spirv_glsl.cpp",
        "spirv_cpp.cpp",
        "spirv_msl.cpp",
        "spirv_hlsl.cpp",
        "spirv_reflect.cpp",
        "spirv_cross_util.cpp",
    ]
    cpp_paths = [str(src_dir / name) for name in cpp_names]

    for cxx in ("g++", "clang++", "c++"):
        cxx_bin = shutil.which(cxx)
        if cxx_bin:
            cmd = [
                cxx_bin,
                "-std=c++14",
                "-O2",
                "-DSPIRV_CROSS_CLI",
                f"-I{src_dir}",
                *cpp_paths,
                "-o",
                str(exe_path),
            ]
            subprocess.run(cmd, check=True)
            _make_executable(exe_path)
            return exe_path

    cmake_bin = shutil.which("cmake")
    if cmake_bin:
        build_dir = sc_root / "build"
        subprocess.run(
            [
                cmake_bin,
                "-S",
                str(src_dir),
                "-B",
                str(build_dir),
                "-DCMAKE_BUILD_TYPE=Release",
                "-DSPIRV_CROSS_CLI=ON",
                "-DSPIRV_CROSS_ENABLE_TESTS=OFF",
                "-DSPIRV_CROSS_ENABLE_C_API=OFF",
            ],
            check=True,
        )
        subprocess.run([cmake_bin, "--build", str(build_dir), "--config", "Release"], check=True)
        built_candidates = [
            p for p in build_dir.rglob(exe_path.name) if p.is_file()
        ]
        if built_candidates:
            shutil.copy2(built_candidates[0], exe_path)
            _make_executable(exe_path)
            return exe_path

    raise RuntimeError("No C++14 compiler (g++/clang++/cmake) found to build SPIRV-Cross.")


def _resolve_spirv_cross(override: str | None, tools_dir: Path) -> Path:
    if override:
        p = Path(override).resolve()
        if not p.exists():
            raise FileNotFoundError(f"Specified --spirv-cross binary does not exist: {p}")
        return p

    sc_root = tools_dir / f"spirv-cross-{PINNED_SPIRV_CROSS_TAG.replace('vulkan-sdk-', '')}"
    exe_name = "spirv-cross.exe" if os.name == "nt" else "spirv-cross"
    pinned = sc_root / exe_name
    if pinned.exists():
        _make_executable(pinned)
        return pinned

    try:
        return _build_pinned_spirv_cross(sc_root, pinned, tools_dir)
    except Exception as exc:
        fallback = _find_system_spirv_cross()
        if fallback:
            print(f"[tools] Warning: could not build pinned SPIRV-Cross ({exc}); using {fallback}", file=sys.stderr)
            return fallback
        raise


def _resolve_glslang(override: str | None, tools_dir: Path) -> Path:
    if override:
        p = Path(override).resolve()
        if not p.exists():
            raise FileNotFoundError(f"Specified --glslang binary does not exist: {p}")
        return p

    for cmd_name in ("glslangValidator", "glslang"):
        found = shutil.which(cmd_name)
        if found:
            return Path(found)

    exe_name = "glslangValidator.exe" if os.name == "nt" else "glslangValidator"
    vulkan_sdk = os.environ.get("VULKAN_SDK")
    if vulkan_sdk:
        for sub in ("Bin", "bin"):
            cand = Path(vulkan_sdk) / sub / exe_name
            if cand.exists():
                return cand

    for env_key in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
        sdk = os.environ.get(env_key)
        if sdk:
            cand = Path(sdk) / "emulator" / "lib64" / "vulkan" / exe_name
            if cand.exists():
                return cand

    if os.name == "nt":
        local_app = os.environ.get("LOCALAPPDATA")
        if local_app:
            cand = Path(local_app) / "Android" / "Sdk" / "emulator" / "lib64" / "vulkan" / exe_name
            if cand.exists():
                return cand

    gl_root = tools_dir / f"glslang-{PINNED_GLSLANG_TAG}"
    pinned = gl_root / "bin" / exe_name
    if not pinned.exists():
        key = (platform.system(), platform.machine())
        url = PINNED_GLSLANG_URLS.get(key)
        if not url:
            raise RuntimeError(
                f"Could not find glslangValidator on PATH and no prebuilt URL configured for {key}."
            )
        archive = tools_dir / f"glslang-{PINNED_GLSLANG_TAG}.zip"
        print(f"[tools] Downloading glslangValidator {PINNED_GLSLANG_TAG}...", file=sys.stderr)
        _download_file(url, archive)
        gl_root.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(archive, "r") as zf:
            zf.extractall(gl_root)
        archive.unlink(missing_ok=True)
        if not pinned.exists():
            matches = list(gl_root.rglob(exe_name))
            if matches:
                pinned = matches[0]
        _make_executable(pinned)

    _make_executable(pinned)
    return pinned


def resolve_tools(args: argparse.Namespace) -> ToolPaths:
    tools_dir = (
        Path(args.tools_dir).resolve()
        if args.tools_dir
        else Path(tempfile.gettempdir()) / "astc-webgl2-shader-tools"
    )
    tools_dir.mkdir(parents=True, exist_ok=True)
    dxc, dxc_env = _resolve_dxc(args.dxc or os.environ.get("ASTC_DXC"), tools_dir)
    spirv_cross = _resolve_spirv_cross(
        args.spirv_cross or os.environ.get("ASTC_SPIRV_CROSS"), tools_dir
    )
    glslang = _resolve_glslang(args.glslang or os.environ.get("ASTC_GLSLANG"), tools_dir)
    return ToolPaths(dxc=dxc, dxc_env=dxc_env, spirv_cross=spirv_cross, glslang=glslang)


def build_encode_hlsl(bx: int, by: int, is_hdr: bool, quality_tier: int) -> str:
    defines = [
        "#define SHADER_API_GLES3 1",
        "#define ASTC_WEBGL2 1",
        f"#define BLOCK_X {bx}",
        f"#define BLOCK_Y {by}",
    ]
    if is_hdr:
        defines.append("#define ASTC_HDR_VARIANT 1")
    if quality_tier == 0:
        defines.append("#define ASTC_FAST_ONLY 1")
    elif quality_tier == 1:
        defines.append("#define ASTC_NO_2P 1")

    # Match per-block .compute feature macros cleanly.
    if not is_hdr and bx == 4 and by == 4 and quality_tier >= 1:
        defines.append("#define ASTC_EXACT_NARROW_RGB 1")
    if not is_hdr and bx == 5 and by == 5 and quality_tier == 1:
        defines.append("#define ASTC_DIRECT_ENDPOINT_RANK 1")

    use_hdr_fast4 = is_hdr and bx == 4 and by == 4 and quality_tier == 0
    extra_include = '#include "AstcGpuHdrFast4x4.hlsl"\n' if use_hdr_fast4 else ""
    encode_expr = (
        "AstcEncodeHdrFast4x4(bxy * 4u)"
        if use_hdr_fast4
        else "AstcEncodeBlock(bxy.x, bxy.y)"
    )

    # Pure-ALU SWAR polyfills ensure GLSL ES 3.10+ bitCount/bitfieldReverse are never emitted.
    defines_text = "\n".join(defines)
    return f"""{defines_text}

uint _AstcWebGL2PopCount32(uint v)
{{
    v = v - ((v >> 1u) & 0x55555555u);
    v = (v & 0x33333333u) + ((v >> 2u) & 0x33333333u);
    return (((v + (v >> 4u)) & 0x0F0F0F0Fu) * 0x01010101u) >> 24u;
}}
#define countbits(x) _AstcWebGL2PopCount32(x)
#define reversebits(x) AstcReverseBits32(x)

Texture2D<float4> _AstcSourceTex : register(t0);

uint _AstcSrcWidth;
uint _AstcSrcHeight;
uint _AstcMipLevel;
uint _AstcMode;
uint _AstcIsSRGB;
uint _AstcUseAlphaWeight;
uint _AstcBlockOffsetY;
static const uint _AstcQuality = {quality_tier}u;

#include "AstcGpuCore.hlsl"
{extra_include}
uint4 FragMain(float4 svPos : SV_Position) : SV_Target0
{{
    uint2 bxy = uint2(svPos.xy) + uint2(0u, _AstcBlockOffsetY);
    return {encode_expr};
}}
"""


def build_ldr_fast4x4_hlsl(mode_index: int) -> str:
    extra_uniform = "uint _AstcUseAlphaWeight;\n" if mode_index == 1 else ""
    return f"""#define SHADER_API_GLES3 1
#define ASTC_FAST4_WEBGL_MODE {mode_index}

Texture2D<float4> _AstcSourceTex : register(t0);

uint _AstcSrcWidth;
uint _AstcSrcHeight;
uint _AstcMipLevel;
uint _AstcIsSRGB;
{extra_uniform}uint _AstcBlockOffsetY;

#include "AstcGpuLdrFast4x4WebGL.hlsl"

uint4 FragMain(float4 svPos : SV_Position) : SV_Target0
{{
    uint2 bxy = uint2(svPos.xy) + uint2(0u, _AstcBlockOffsetY);
    return AstcEncodeLdrFast4x4WebGL(bxy);
}}
"""


def build_mip_hlsl(mip_compute_src: str, is_hdr: bool) -> str:
    body = mip_compute_src
    body = re.sub(r"^\s*#pragma\s+kernel\s+\w+\s*$", "", body, flags=re.M)
    body = re.sub(
        r"^\s*RWTexture2D<float4>\s+_MipDstTex\s*;\s*$",
        "static float4 g_AstcMipOut = 0.0;",
        body,
        flags=re.M,
    )
    body = re.sub(
        r"^\s*Texture2D<float4>\s+_MipSrcTex\s*;\s*$",
        "Texture2D<float4> _MipSrcTex : register(t0);",
        body,
        flags=re.M,
    )
    body = re.sub(r"^\s*\[numthreads\([^\)]*\)\]\s*$", "", body, flags=re.M)
    body = re.sub(r"\bprecise\s+", "", body)
    body = re.sub(r"_MipDstTex\[[^\]]+\]\s*=", "g_AstcMipOut =", body)

    if is_hdr:
        body = re.sub(
            r"^\s*uint\s+_MipIsHdr\s*;\s*$",
            "static const uint _MipIsHdr = 1u;",
            body,
            flags=re.M,
        )
        entry = """
float4 FragMain(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    DownsampleColor(uint3(px, 0u));
    return g_AstcMipOut;
}
"""
    else:
        body = re.sub(
            r"^\s*uint\s+_MipIsHdr\s*;\s*$",
            "static const uint _MipIsHdr = 0u;\nuint _MipIsNormal;",
            body,
            flags=re.M,
        )
        entry = """
float4 FragMain(float4 svPos : SV_Position) : SV_Target0
{
    uint2 px = uint2(svPos.xy);
    if (_MipIsNormal != 0u)
        DownsampleNormal(uint3(px, 0u));
    else
        DownsampleColor(uint3(px, 0u));
    return g_AstcMipOut;
}
"""
    return body + "\n" + entry


def _hoist_readonly_const_tables(glsl: str) -> str:
    """Promote read-only kAstc* LUT globals initialized once in main() to file-scope const arrays."""
    decl_re = re.compile(
        r"^[ \t]*(?P<type>(?:highp[ \t]+)?(?:uvec[234]|ivec[234]|vec[234]|uint|int|float))[ \t]+"
        r"(?P<name>kAstc[A-Za-z0-9_]+)\[(?P<len>\d+)\][ \t]*=[ \t]*[^;]+;[ \t]*$"
    )
    lines = glsl.splitlines()
    decl_indices: dict[str, tuple[int, str, str]] = {}
    for idx, line in enumerate(lines):
        m = decl_re.match(line)
        if m:
            decl_indices[m.group("name")] = (idx, m.group("type"), m.group("len"))

    for arr_name, (decl_idx, arr_type, arr_len) in decl_indices.items():
        assign_re = re.compile(rf"^[ \t]*{re.escape(arr_name)}[ \t]*=[ \t]*(?P<init>[^;]+);[ \t]*$")
        elem_write_re = re.compile(
            rf"\b{re.escape(arr_name)}[ \t]*\[[^\]]+\][ \t]*(?:\.[xyzwrgba]+)?[ \t]*(?:=(?!=)|\+=|-=|\*=|/=|\|=|&=|\^=)"
        )
        assign_hits: list[tuple[int, str]] = []
        mutated = False
        for idx, line in enumerate(lines):
            if idx == decl_idx:
                continue
            am = assign_re.match(line)
            if am:
                assign_hits.append((idx, am.group("init").strip()))
            elif elem_write_re.search(line):
                mutated = True
                break
        if not mutated and len(assign_hits) == 1:
            assign_idx, init_expr = assign_hits[0]
            lines[decl_idx] = f"const {arr_type} {arr_name}[{arr_len}] = {init_expr};"
            lines[assign_idx] = ""

    return "\n".join(lines)


GLSL_ES300_RESERVED = frozenset({
    # Keywords & qualifiers
    "attribute", "const", "uniform", "varying", "layout", "centroid", "flat", "smooth",
    "break", "continue", "do", "for", "while", "switch", "case", "default",
    "if", "else", "in", "out", "inout", "true", "false", "invariant", "discard", "return",
    "lowp", "mediump", "highp", "precision", "struct",
    # Future reserved keywords in GLSL ES 3.00 §3.6
    "common", "partition", "active", "asm", "class", "union", "enum", "typedef", "template",
    "this", "packed", "goto", "inline", "noinline", "volatile", "public", "static", "extern",
    "external", "interface", "long", "short", "double", "half", "fixed", "unsigned", "superp",
    "input", "output", "hvec2", "hvec3", "hvec4", "dvec2", "dvec3", "dvec4", "fvec2", "fvec3",
    "fvec4", "sampler3DRect", "filter", "sizeof", "cast", "namespace", "using", "resource",
    "patch", "sample", "subroutine", "coherent", "restrict", "readonly", "writeonly",
    # Types
    "void", "bool", "int", "uint", "float",
    "vec2", "vec3", "vec4", "bvec2", "bvec3", "bvec4",
    "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4",
    "mat2", "mat3", "mat4", "mat2x2", "mat2x3", "mat2x4",
    "mat3x2", "mat3x3", "mat3x4", "mat4x2", "mat4x3", "mat4x4",
    "sampler2D", "sampler3D", "samplerCube", "sampler2DShadow", "samplerCubeShadow",
    "sampler2DArray", "sampler2DArrayShadow", "isampler2D", "isampler3D", "isamplerCube",
    "isampler2DArray", "usampler2D", "usampler3D", "usamplerCube", "usampler2DArray",
    # Built-in functions
    "radians", "degrees", "sin", "cos", "tan", "asin", "acos", "atan", "sinh", "cosh", "tanh",
    "asinh", "acosh", "atanh", "pow", "exp", "log", "exp2", "log2", "sqrt", "inversesqrt",
    "abs", "sign", "floor", "trunc", "round", "roundEven", "ceil", "fract", "mod", "modf",
    "min", "max", "clamp", "mix", "step", "smoothstep", "isnan", "isinf",
    "floatBitsToInt", "floatBitsToUint", "intBitsToFloat", "uintBitsToFloat",
    "packSnorm2x16", "unpackSnorm2x16", "packUnorm2x16", "unpackUnorm2x16",
    "packHalf2x16", "unpackHalf2x16",
    "length", "distance", "dot", "cross", "normalize", "faceforward", "reflect", "refract",
    "matrixCompMult", "outerProduct", "transpose", "determinant", "inverse",
    "lessThan", "lessThanEqual", "greaterThan", "greaterThanEqual", "equal", "notEqual",
    "any", "all", "not",
    "textureSize", "texture", "textureProj", "textureLod", "textureOffset", "texelFetch",
    "texelFetchOffset", "textureProjOffset", "textureLodOffset", "textureProjLod",
    "textureProjLodOffset", "textureGrad", "textureGradOffset", "textureProjGrad",
    "textureProjGradOffset",
    "dFdx", "dFdy", "fwidth",
    # Entry point & layout qualifiers
    "main", "location", "std140", "shared", "row_major", "column_major",
    # Built-in variables
    "gl_Position", "gl_PointSize", "gl_VertexID", "gl_InstanceID",
    "gl_FragCoord", "gl_FrontFacing", "gl_FragDepth", "gl_PointCoord",
})

_GLSL_TOKEN_RE = re.compile(
    r"(?P<FLOAT>(?:\d+\.\d*(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?|\d+[eE][+-]?\d+)[fF]?)"
    r"|(?P<INT>(?:0[xX][0-9a-fA-F]+|\d+)[uU]?)"
    r"|(?P<IDENT>[A-Za-z_][A-Za-z0-9_]*)"
    r"|(?P<OP><<=|>>=|\+=|-=|\*=|/=|%=|&=|\|=|\^=|<<|>>|<=|>=|==|!=|&&|\|\||\^\^|\+\+|--|[+\-*/%&|^~!?:=<>.,;()\[\]{}])"
    r"|(?P<WS>\s+)"
)

_SWIZZLE_RE = re.compile(r"^(?:[xyzw]{1,4}|[rgba]{1,4}|[stpq]{1,4})$")
_HIGHP_FLOAT_TYPES = frozenset({"float", "vec2", "vec3", "vec4", "mat2", "mat3", "mat4"})
_MERGE_OP_PAIRS = frozenset({
    ("+", "+"), ("-", "-"), ("<", "<"), (">", ">"), ("&", "&"), ("|", "|"), ("^", "^"),
    ("=", "="), ("!", "="), ("<", "="), (">", "="), ("+", "="), ("-", "="), ("*", "="),
    ("/", "="), ("%", "="), ("&", "="), ("|", "="), ("^", "="), ("/", "/"), ("/", "*"),
    ("<<", "="), (">>", "="),
})


def _shorten_float32_literal(tok: str) -> str:
    raw = tok.rstrip("fF")
    val = float(raw)
    f32_bytes = struct.pack("<f", val)
    f32_val = struct.unpack("<f", f32_bytes)[0]
    if f32_val == 0.0:
        return "0.0"

    candidates = [raw]
    for digits in range(1, 10):
        s = f"{f32_val:.{digits}g}"
        s = re.sub(r"e([+-])0+(\d)", r"e\1\2", s)
        s = s.replace("e+", "e")
        if "." not in s and "e" not in s:
            s += ".0"
        candidates.append(s)
        if s.startswith("0.") and len(s) > 2:
            candidates.append(s[1:])

    best = raw
    for cand in candidates:
        if len(cand) >= len(best):
            continue
        try:
            if struct.pack("<f", float(cand)) == f32_bytes:
                best = cand
        except (ValueError, OverflowError):
            continue
    return best


def _gen_short_names(forbidden: set[str]):
    letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    alnum = letters + "0123456789"
    for a in letters:
        if a not in forbidden:
            yield a
    for a in letters:
        for b in alnum:
            name = a + b
            if name not in forbidden:
                yield name
    for a in letters:
        for b in alnum:
            for c in alnum:
                name = a + b + c
                if name not in forbidden:
                    yield name


def minify_webgl2_glsl(glsl: str) -> str:
    """Compiler-safe GLSL ES 3.00 minifier preserving exact interface, float32 bits, and AST semantics."""
    lines = glsl.splitlines()
    if not lines or lines[0].strip() != "#version 300 es":
        raise ValueError("Cannot minify shader without '#version 300 es' header.")

    # Extract directive, precision, uniform, and layout(location = 0) out interface lines verbatim.
    # SPIRV-Cross sometimes emits struct declarations before uniforms/outputs; hoisting plain
    # built-in-typed interface declarations preserves exact layout/uniform names and compliance.
    header_lines: list[str] = [lines[0].strip()]
    body_lines: list[str] = []
    for raw_line in lines[1:]:
        s = raw_line.strip()
        if (
            s.startswith("precision ")
            or s.startswith("uniform ")
            or s.startswith("layout(")
        ):
            header_lines.append(s)
        else:
            body_lines.append(s)

    # Collect interface uniform/out identifiers so they are never renamed.
    protected: set[str] = set(GLSL_ES300_RESERVED)
    for hl in header_lines[1:]:
        m = re.search(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*(?:\[[^\]]*\])?\s*;$", hl)
        if m:
            protected.add(m.group(1))

    body_src = "\n".join(body_lines)
    tokens: list[tuple[str, str]] = []
    pos = 0
    n = len(body_src)
    while pos < n:
        m = _GLSL_TOKEN_RE.match(body_src, pos)
        if not m:
            raise ValueError(f"Unexpected GLSL character near: {body_src[pos:pos+40]!r}")
        kind = m.lastgroup
        val = m.group()
        pos = m.end()
        if kind != "WS":
            tokens.append((kind, val))

    # Pass 1: Strip redundant 'highp' on float/vec/mat declarations (precision highp float is global).
    filtered: list[tuple[str, str]] = []
    tlen = len(tokens)
    for idx, (kind, val) in enumerate(tokens):
        if (
            kind == "IDENT"
            and val == "highp"
            and idx + 1 < tlen
            and tokens[idx + 1][0] == "IDENT"
            and tokens[idx + 1][1] in _HIGHP_FLOAT_TYPES
        ):
            continue
        if kind == "FLOAT":
            val = _shorten_float32_literal(val)
        filtered.append((kind, val))
    tokens = filtered

    # Pass 2: Identify struct field declaration positions and member access positions.
    struct_field_token_indices: set[int] = set()
    struct_field_names: set[str] = set()
    i = 0
    tlen = len(tokens)
    while i < tlen:
        if tokens[i] == ("IDENT", "struct") and i + 2 < tlen and tokens[i + 2] == ("OP", "{"):
            i += 3
            depth = 1
            while i < tlen and depth > 0:
                if tokens[i] == ("OP", "{"):
                    depth += 1
                elif tokens[i] == ("OP", "}"):
                    depth -= 1
                elif depth == 1 and tokens[i][0] == "IDENT":
                    # Member name immediately precedes ';' or ',' or '['
                    if i + 1 < tlen and tokens[i + 1][1] in (";", ",", "["):
                        struct_field_token_indices.add(i)
                        struct_field_names.add(tokens[i][1])
                i += 1
        else:
            i += 1

    # Pass 3: Count frequencies for deterministic 1-to-1 bijection renaming.
    ident_freq: dict[str, int] = {}
    field_freq: dict[str, int] = {}
    for idx, (kind, val) in enumerate(tokens):
        if kind != "IDENT":
            continue
        is_dot_member = idx > 0 and tokens[idx - 1] == ("OP", ".")
        if is_dot_member:
            if val in struct_field_names and not _SWIZZLE_RE.match(val) and val != "length":
                struct_field_token_indices.add(idx)
                field_freq[val] = field_freq.get(val, 0) + 1
            continue
        if idx in struct_field_token_indices:
            field_freq[val] = field_freq.get(val, 0) + 1
            continue
        if val in protected or val.startswith("gl_"):
            continue
        ident_freq[val] = ident_freq.get(val, 0) + 1

    ident_map: dict[str, str] = {}
    ident_gen = _gen_short_names(protected)
    for name, _ in sorted(ident_freq.items(), key=lambda kv: (-kv[1], kv[0])):
        ident_map[name] = next(ident_gen)

    field_forbidden = set(GLSL_ES300_RESERVED) | set("xyzwrgbastpq")
    field_map: dict[str, str] = {}
    field_gen = _gen_short_names(field_forbidden)
    for name, _ in sorted(field_freq.items(), key=lambda kv: (-kv[1], kv[0])):
        field_map[name] = next(field_gen)

    # Pass 4: Emit minimal-whitespace body with safe line wrapping (~1500 chars/line).
    out_parts: list[str] = []
    line_len = 0
    prev_tok: tuple[str, str] | None = None

    for idx, (kind, val) in enumerate(tokens):
        if kind == "IDENT":
            if idx in struct_field_token_indices:
                val = field_map.get(val, val)
            elif not (idx > 0 and tokens[idx - 1] == ("OP", ".")):
                val = ident_map.get(val, val)

        need_space = False
        if prev_tok is not None:
            pk, pv = prev_tok
            prev_word = pk in ("IDENT", "INT", "FLOAT")
            curr_word = kind in ("IDENT", "INT", "FLOAT")
            if prev_word and curr_word:
                need_space = True
            elif pv == "." and kind in ("INT", "FLOAT"):
                need_space = True
            elif pk in ("INT", "FLOAT") and val == ".":
                need_space = True
            elif pk == "OP" and kind == "OP" and (pv[-1], val[0]) in _MERGE_OP_PAIRS:
                need_space = True
            elif pv in ("+", "-") and kind in ("INT", "FLOAT") and val.startswith(("+", "-")):
                need_space = True

        if need_space:
            out_parts.append(" ")
            line_len += 1
        out_parts.append(val)
        line_len += len(val)
        prev_tok = (kind, val)

        if line_len >= 1500 and val in (";", "}"):
            out_parts.append("\n")
            line_len = 0
            prev_tok = None

    body_min = "".join(out_parts).strip()
    return "\n".join(header_lines) + "\n" + body_min + "\n"


def normalize_webgl2_glsl(glsl: str, tex_name: str, out_type: str, out_name: str) -> str:
    glsl = glsl.replace("\r\n", "\n")

    # 1. Enforce strict WebGL 2.0 highp precision header.
    glsl, count = re.subn(
        r"precision\s+(?:mediump|highp|lowp)\s+float;\s*precision\s+(?:mediump|highp|lowp)\s+int;",
        "precision highp float;\nprecision highp int;\nprecision highp sampler2D;",
        glsl,
        count=1,
    )
    if count != 1:
        raise ValueError("Expected SPIRV-Cross float/int precision header not found.")

    # 2. Flatten struct type_Globals { ... }; uniform type_Globals _Globals; into plain top-level uniforms.
    m = re.search(
        r"struct\s+type_Globals\s*\{([^}]*)\};\s*uniform\s+type_Globals\s+_Globals;",
        glsl,
        re.S,
    )
    if m:
        uniform_decls = []
        for raw_line in m.group(1).splitlines():
            stmt = raw_line.strip()
            if stmt:
                uniform_decls.append(f"uniform {stmt}")
        glsl = glsl[: m.start()] + "\n".join(uniform_decls) + glsl[m.end() :]
        glsl = re.sub(r"\b_Globals\.([A-Za-z0-9_]+)\b", r"\1", glsl)

    # 3. Rename SPIRV-Cross combined sampler to exact HLSL texture property name.
    glsl = re.sub(
        rf"\bSPIRV_Cross_Combined{re.escape(tex_name)}SPIRV_Cross_DummySampler\b",
        tex_name,
        glsl,
    )

    # 4. Enforce explicit highp qualifier on fragment output location 0.
    glsl, out_count = re.subn(
        rf"layout\(location\s*=\s*0\)\s*out\s+(?:highp\s+|mediump\s+|lowp\s+)?{re.escape(out_type)}\s+{re.escape(out_name)};",
        f"layout(location = 0) out highp {out_type} {out_name};",
        glsl,
        count=1,
    )
    if out_count != 1:
        raise ValueError(f"Expected fragment output '{out_type} {out_name}' at location 0 not found.")

    # 5. Hoist read-only kAstc* tables to file-scope const arrays.
    glsl = _hoist_readonly_const_tables(glsl)

    # 6. Strip redundant leading indentation and blank lines, then run compiler-safe minifier.
    compact_lines = [line.strip() for line in glsl.splitlines() if line.strip()]
    normalized = "\n".join(compact_lines) + "\n"
    return minify_webgl2_glsl(normalized)


def assert_webgl2_compliance(name: str, glsl: str, is_fragment: bool, expected_out: str | None = None) -> None:
    lines = glsl.splitlines()
    if not lines or lines[0].strip() != "#version 300 es":
        raise ValueError(f"[{name}] First line must be '#version 300 es'.")
    if "precision highp float;" not in glsl or "precision highp int;" not in glsl:
        raise ValueError(f"[{name}] Missing 'precision highp float;' or 'precision highp int;'.")
    if is_fragment and "precision highp sampler2D;" not in glsl:
        raise ValueError(f"[{name}] Missing 'precision highp sampler2D;'.")
    for line in lines:
        if line.lstrip().startswith("#extension"):
            raise ValueError(f"[{name}] Forbidden #extension in WebGL 2.0 shader: {line}")
    for ident in FORBIDDEN_WEBGL2_IDENTIFIERS:
        if re.search(rf"\b{re.escape(ident)}\b", glsl):
            raise ValueError(f"[{name}] Forbidden compute/ES3.10+ identifier '{ident}' in WebGL 2.0 shader.")
    if is_fragment:
        if "texelFetch(" not in glsl:
            raise ValueError(f"[{name}] Expected texelFetch() in fragment shader.")
        if expected_out and expected_out not in glsl:
            raise ValueError(f"[{name}] Missing expected fragment output declaration: {expected_out}")


def compile_and_validate_job(job: FragmentJob, tools: ToolPaths, vert_path: Path) -> tuple[str, str]:
    with tempfile.TemporaryDirectory() as td_str:
        td = Path(td_str)
        hlsl_path = td / f"{job.key}.hlsl"
        spv_path = td / f"{job.key}.spv"
        raw_glsl_path = td / f"{job.key}.raw.glsl"
        frag_path = td / f"{job.key}.frag"

        hlsl_path.write_text(job.hlsl_source, encoding="utf-8", newline="\n")

        dxc_cmd = [
            str(tools.dxc),
            "-spirv",
            "-T",
            "ps_6_0",
            "-E",
            "FragMain",
            job.dxc_oconfig,
            "-fspv-target-env=vulkan1.0",
            "-I",
            str(HLSL_SHADERS_DIR),
            "-Fo",
            str(spv_path),
            str(hlsl_path),
        ]
        r_dxc = subprocess.run(
            dxc_cmd, env=tools.dxc_env, capture_output=True, text=True
        )
        if r_dxc.returncode != 0:
            raise RuntimeError(f"[{job.key}] DXC failed:\n{r_dxc.stdout}\n{r_dxc.stderr}")

        sc_cmd = [
            str(tools.spirv_cross),
            str(spv_path),
            "--output",
            str(raw_glsl_path),
            "--version",
            "300",
            "--es",
            "--glsl-emit-ubo-as-plain-uniforms",
            "--force-zero-initialized-variables",
            "--relax-nan-checks",
            "--rename-interface-variable",
            "out",
            "0",
            job.out_name,
        ]
        r_sc = subprocess.run(sc_cmd, capture_output=True, text=True)
        if r_sc.returncode != 0:
            raise RuntimeError(f"[{job.key}] SPIRV-Cross failed:\n{r_sc.stdout}\n{r_sc.stderr}")

        raw_glsl = raw_glsl_path.read_text(encoding="utf-8")
        glsl = normalize_webgl2_glsl(raw_glsl, job.tex_name, job.out_type, job.out_name)
        expected_out = f"layout(location = 0) out highp {job.out_type} {job.out_name};"
        assert_webgl2_compliance(job.key, glsl, is_fragment=True, expected_out=expected_out)

        frag_path.write_text(glsl, encoding="utf-8", newline="\n")

        # Validate standalone fragment compilation AND full program link against fullscreen vertex shader.
        r_val = subprocess.run(
            [str(tools.glslang), "-l", str(vert_path), str(frag_path)],
            capture_output=True,
            text=True,
        )
        if r_val.returncode != 0:
            raise RuntimeError(
                f"[{job.key}] glslangValidator compile/link failed:\n{r_val.stdout}\n{r_val.stderr}"
            )

        return job.key, glsl


def escape_cs_verbatim(text: str) -> str:
    return text.replace('"', '""')


def render_csharp_file(jobs: list[FragmentJob], compiled: dict[str, str]) -> str:
    lines: list[str] = [
        "// <auto-generated>",
        "// Generated by .github/scripts/generate-webgl2-shaders.py from MIT HLSL ASTC kernels.",
        "// Do not edit by hand; re-run `python .github/scripts/generate-webgl2-shaders.py`.",
        "// </auto-generated>",
        "",
        "namespace Aperture.Astcenc.Runtime",
        "{",
        "    internal static class AstcWebGL2Shaders",
        "    {",
        "#if UNITY_WEBGL || UNITY_EDITOR",
        "#if (!ASTC_STRIP_4X4 || !ASTC_STRIP_5X5 || !ASTC_STRIP_6X6 || !ASTC_STRIP_8X8 || !ASTC_STRIP_10X10 || !ASTC_STRIP_12X12) && (!ASTC_STRIP_FAST || !ASTC_STRIP_MED || !ASTC_STRIP_FULL)",
        "        internal const bool HasAnyCompiledShader = true;",
        "#else",
        "        internal const bool HasAnyCompiledShader = false;",
        "#endif",
        "",
        "        internal static string GetFullscreenVertexShader()",
        "        {",
        "            return k_FullscreenVertex;",
        "        }",
        "",
        "        internal static string GetMipFragmentShader(bool isHdr)",
        "        {",
        "            if (isHdr)",
        "            {",
        "#if !ASTC_STRIP_HDR",
        "                return k_MipHdrFrag;",
        "#else",
        "                return null;",
        "#endif",
        "            }",
        "            return k_MipLdrFrag;",
        "        }",
        "",
        "        internal static string GetEncodeFragmentShader(BlockSize blockSize, bool isHdr, CompressQuality quality)",
        "        {",
        "#if (!ASTC_STRIP_4X4 || !ASTC_STRIP_5X5 || !ASTC_STRIP_6X6 || !ASTC_STRIP_8X8 || !ASTC_STRIP_10X10 || !ASTC_STRIP_12X12) && (!ASTC_STRIP_FAST || !ASTC_STRIP_MED || !ASTC_STRIP_FULL)",
        "            int tier;",
        "            switch (quality)",
        "            {",
        "                case AstcEnumValues.QualityFastest:",
        "                case AstcEnumValues.QualityFast:",
        "#if !ASTC_STRIP_FAST",
        "                    tier = 0;",
        "                    break;",
        "#else",
        "                    return null;",
        "#endif",
        "                case AstcEnumValues.QualityMedium:",
        "#if !ASTC_STRIP_MED",
        "                    tier = 1;",
        "                    break;",
        "#else",
        "                    return null;",
        "#endif",
        "                case AstcEnumValues.QualityThorough:",
        "                case AstcEnumValues.QualityVeryThorough:",
        "                case AstcEnumValues.QualityExhaustive:",
        "#if !ASTC_STRIP_FULL",
        "                    tier = 2;",
        "                    break;",
        "#else",
        "                    return null;",
        "#endif",
        "                default:",
        "                    return null;",
        "            }",
        "",
        "            if (isHdr)",
        "            {",
        "#if ASTC_STRIP_HDR",
        "                return null;",
        "#else",
        "                switch (blockSize)",
        "                {",
    ]

    for bx, by, enum_member, block_strip in BLOCK_SPECS:
        lines.append(f"#if !{block_strip}")
        lines.append(f"                    case AstcEnumValues.{enum_member}:")
        lines.append("                        switch (tier)")
        lines.append("                        {")
        for q_name, q_tier, q_strip in QUALITY_SPECS:
            const_name = f"k_Encode_{bx}x{by}_Hdr_{q_name}"
            lines.append(f"#if !{q_strip}")
            lines.append(f"                            case {q_tier}: return {const_name};")
            lines.append("#endif")
        lines.append("                            default: return null;")
        lines.append("                        }")
        lines.append("#endif")

    lines.extend(
        [
            "                    default:",
            "                        return null;",
            "                }",
            "#endif",
            "            }",
            "",
            "            switch (blockSize)",
            "            {",
        ]
    )

    for bx, by, enum_member, block_strip in BLOCK_SPECS:
        lines.append(f"#if !{block_strip}")
        lines.append(f"                case AstcEnumValues.{enum_member}:")
        lines.append("                    switch (tier)")
        lines.append("                    {")
        for q_name, q_tier, q_strip in QUALITY_SPECS:
            if bx == 4 and by == 4 and q_tier == 0:
                const_name = "k_Encode_4x4_Ldr_Fast_Rgba"
            else:
                const_name = f"k_Encode_{bx}x{by}_Ldr_{q_name}"
            lines.append(f"#if !{q_strip}")
            lines.append(f"                        case {q_tier}: return {const_name};")
            lines.append("#endif")
        lines.append("                        default: return null;")
        lines.append("                    }")
        lines.append("#endif")

    lines.extend(
        [
            "                default:",
            "                    return null;",
            "            }",
            "#else",
            "            return null;",
            "#endif",
            "        }",
            "",
            "        internal static string GetEncodeFragmentShaderForMode(BlockSize blockSize, bool isHdr, CompressQuality quality, int mode)",
            "        {",
            "#if !ASTC_STRIP_4X4 && !ASTC_STRIP_FAST",
            "            if (!isHdr && blockSize == AstcEnumValues.Block4x4 &&",
            "                (quality == AstcEnumValues.QualityFastest || quality == AstcEnumValues.QualityFast))",
            "            {",
            "                switch (mode)",
            "                {",
            "                    case 0: return k_Encode_4x4_Ldr_Fast_Rgb;",
            "                    case 2: return k_Encode_4x4_Ldr_Fast_Normal;",
            "                    default: return k_Encode_4x4_Ldr_Fast_Rgba;",
            "                }",
            "            }",
            "#endif",
            "            return GetEncodeFragmentShader(blockSize, isHdr, quality);",
            "        }",
            "",
            f'        private const string k_FullscreenVertex = @"{escape_cs_verbatim(FULLSCREEN_VERTEX_GLSL)}";',
            "",
        ]
    )

    for job in jobs:
        glsl = compiled[job.key]
        if job.cs_guard:
            lines.append(f"#if {job.cs_guard}")
        lines.append(f'        private const string {job.cs_const_name} = @"{escape_cs_verbatim(glsl)}";')
        if job.cs_guard:
            lines.append("#endif")
        lines.append("")

    lines.extend(
        [
            "#else",
            "        internal const bool HasAnyCompiledShader = false;",
            "        internal static string GetFullscreenVertexShader() => null;",
            "        internal static string GetMipFragmentShader(bool isHdr) => null;",
            "        internal static string GetEncodeFragmentShader(BlockSize blockSize, bool isHdr, CompressQuality quality) => null;",
            "        internal static string GetEncodeFragmentShaderForMode(BlockSize blockSize, bool isHdr, CompressQuality quality, int mode) => null;",
            "#endif",
            "    }",
            "}",
            "",
        ]
    )
    return "\n".join(lines)


def build_jobs() -> list[FragmentJob]:
    mip_src = MIP_COMPUTE_PATH.read_text(encoding="utf-8")
    jobs: list[FragmentJob] = [
        FragmentJob(
            key="Mip_LDR",
            hlsl_source=build_mip_hlsl(mip_src, is_hdr=False),
            tex_name="_MipSrcTex",
            out_type="vec4",
            out_name="_OutColor",
            cs_const_name="k_MipLdrFrag",
            cs_guard="",
        ),
        FragmentJob(
            key="Mip_HDR",
            hlsl_source=build_mip_hlsl(mip_src, is_hdr=True),
            tex_name="_MipSrcTex",
            out_type="vec4",
            out_name="_OutColor",
            cs_const_name="k_MipHdrFrag",
            cs_guard="!ASTC_STRIP_HDR",
        ),
    ]

    for bx, by, _, block_strip in BLOCK_SPECS:
        for is_hdr in (False, True):
            profile_tag = "Hdr" if is_hdr else "Ldr"
            for q_name, q_tier, q_strip in QUALITY_SPECS:
                guards = [f"!{block_strip}", f"!{q_strip}"]
                if is_hdr:
                    guards.insert(1, "!ASTC_STRIP_HDR")
                if (not is_hdr) and bx == 4 and by == 4 and q_tier == 0:
                    for mode_idx, mode_suffix in ((0, "Rgb"), (1, "Rgba"), (2, "Normal")):
                        jobs.append(
                            FragmentJob(
                                key=f"Encode_4x4_Ldr_Fast_{mode_suffix}",
                                hlsl_source=build_ldr_fast4x4_hlsl(mode_idx),
                                tex_name="_AstcSourceTex",
                                out_type="uvec4",
                                out_name="_AstcOutBlock",
                                cs_const_name=f"k_Encode_4x4_Ldr_Fast_{mode_suffix}",
                                cs_guard=" && ".join(guards),
                                dxc_oconfig=DXC_SPIRV_OCONFIG,
                            )
                        )
                    continue
                use_inline = (not is_hdr) and bx == 12 and by == 12 and q_tier == 0
                jobs.append(
                    FragmentJob(
                        key=f"Encode_{bx}x{by}_{profile_tag}_{q_name}",
                        hlsl_source=build_encode_hlsl(bx, by, is_hdr, q_tier),
                        tex_name="_AstcSourceTex",
                        out_type="uvec4",
                        out_name="_AstcOutBlock",
                        cs_const_name=f"k_Encode_{bx}x{by}_{profile_tag}_{q_name}",
                        cs_guard=" && ".join(guards),
                        dxc_oconfig=DXC_SPIRV_OCONFIG_INLINE if use_inline else DXC_SPIRV_OCONFIG,
                    )
                )
    return jobs


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify AstcWebGL2Shaders.Generated.cs is up-to-date and all shaders pass glslangValidator.",
    )
    parser.add_argument("--dxc", help="Optional path to dxc executable.")
    parser.add_argument("--spirv-cross", help="Optional path to spirv-cross executable.")
    parser.add_argument("--glslang", help="Optional path to glslangValidator executable.")
    parser.add_argument("--tools-dir", help="Optional directory outside repo for cached shader tools.")
    args = parser.parse_args()

    tools = resolve_tools(args)
    assert_webgl2_compliance("Fullscreen_Vert", FULLSCREEN_VERTEX_GLSL, is_fragment=False)

    jobs = build_jobs()
    compiled: dict[str, str] = {}

    with tempfile.TemporaryDirectory() as vert_td:
        vert_path = Path(vert_td) / "fullscreen.vert"
        vert_path.write_text(FULLSCREEN_VERTEX_GLSL, encoding="utf-8", newline="\n")
        r_vert = subprocess.run(
            [str(tools.glslang), "-S", "vert", str(vert_path)],
            capture_output=True,
            text=True,
        )
        if r_vert.returncode != 0:
            raise RuntimeError(
                f"[Fullscreen_Vert] glslangValidator failed:\n{r_vert.stdout}\n{r_vert.stderr}"
            )

        workers = min(len(jobs), max(1, os.cpu_count() or 4))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            futures = {
                pool.submit(compile_and_validate_job, job, tools, vert_path): job
                for job in jobs
            }
            for fut in concurrent.futures.as_completed(futures):
                key, glsl = fut.result()
                compiled[key] = glsl

    generated_cs = render_csharp_file(jobs, compiled)

    if args.check:
        if not OUTPUT_CS_PATH.exists():
            print(f"ERROR: Generated file does not exist: {OUTPUT_CS_PATH}", file=sys.stderr)
            return 1
        existing_cs = OUTPUT_CS_PATH.read_text(encoding="utf-8").replace("\r\n", "\n")
        if existing_cs != generated_cs:
            print(
                f"ERROR: {OUTPUT_CS_PATH.relative_to(REPO_ROOT)} is out of date. "
                "Re-run `python .github/scripts/generate-webgl2-shaders.py`.",
                file=sys.stderr,
            )
            diff = list(
                difflib.unified_diff(
                    existing_cs.splitlines(),
                    generated_cs.splitlines(),
                    fromfile="committed",
                    tofile="generated",
                    lineterm="",
                    n=3,
                )
            )
            for line in diff[:80]:
                print(line, file=sys.stderr)
            return 1
        print(
            f"OK: Verified {len(jobs) + 1} WebGL 2.0 (#version 300 es) shaders "
            f"(1 vertex + 2 mip + {len(jobs) - 2} encode) via glslangValidator and confirmed "
            f"{OUTPUT_CS_PATH.relative_to(REPO_ROOT)} is up to date."
        )
        return 0

    OUTPUT_CS_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT_CS_PATH.write_text(generated_cs, encoding="utf-8", newline="\n")
    total_glsl_bytes = len(FULLSCREEN_VERTEX_GLSL) + sum(len(v) for v in compiled.values())
    print(
        f"Generated {OUTPUT_CS_PATH.relative_to(REPO_ROOT)} "
        f"({len(jobs) + 1} WebGL 2.0 #version 300 es shaders validated & linked via glslangValidator, "
        f"{total_glsl_bytes:,} bytes total GLSL, {len(generated_cs):,} bytes C#)."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())

# Runtime ASTC Encoder for Unity

**English** | [简体中文](README_CN.md)

[![GitHub Release](https://img.shields.io/github/v/release/Overflowu/Runtime-ASTC-Encoder-For-Unity?label=Release)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/releases)
[![Verify Shaders & Metadata](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml)
[![Unity Multi-Platform E2E](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml)
[![Build Native Plugins](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml)
![Unity 2022.3+ / Unity 6](https://img.shields.io/badge/Unity-2022.3%2B%20%7C%20Unity%206-black?logo=unity)
![UPM v2.4.0](https://img.shields.io/badge/UPM-v2.4.0-blue)
![astc-encoder v5.7.1](https://img.shields.io/badge/astc--encoder-v5.7.1-informational)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](Assets/ASTC%20Encoder/LICENSE.md)

A production-ready **runtime ASTC texture compression package** for Unity (`com.aperture.astcenc`). It unifies a **real-time GPU encoder** (Compute Shaders on Mobile/Desktop/WebGPU and a **zero-readback Fragment + FBO + PBO pipeline** on WebGL 2.0) with a **native / WebAssembly SIMD128 CPU encoder** (ARM [astc-encoder](https://github.com/ARM-software/astc-encoder) `v5.7.1`) behind a single `Encoder` API.

| Metric | Real-Device Result / Capability |
| :--- | :--- |
| **VRAM Reduction** | **75.0%–97.2%** vs. RGBA8 · **87.5%–98.6%** vs. RGBA16F (`4×4`–`12×12`) |
| **Real-Time `1024×1024` GPU** | **`0.49–1.19 ms`** Vulkan (`883–2,130 MP/s`) · **`0.72–1.48 ms`** GLES3 (`709–1,458 MP/s`) at `Fast` |
| **Zero-Readback Delivery** | Native `CopyTexture`, Android/OpenHarmony GLES3 pure-GPU ASTC scratch (`0.08–0.20 ms`), and WebGL 2.0 dual-bound PBO |
| **Cross-Platform Coverage** | **iOS · Android · OpenHarmony · macOS · Windows x64 · Linux x64 · WebGL 2.0 · Unity 6 WebGPU** |

[Architecture](#architecture--backend-routing) · [Installation](#installation) · [Quick Start](#quick-start) · [Block Size Guide](#block-size--quality-guide) · [Platforms](#supported-platforms) · [Real-Device Benchmarks](#real-device-performance-benchmarks) · [Stripping](#build-size--shader-stripping) · [Documentation](#documentation)

---

## Key Capabilities

- **All 6 Square ASTC Block Sizes (`4×4`–`12×12`), LDR & HDR**: Supports sRGB, Linear, Tangent-Space Normal (`GGGR`), Alpha-Weighted, ORM/PBR, and HDR (`CEM 7/11/14/15`) across `Texture2D`, `RenderTexture`, `Cubemap`, `Texture2DArray`, and raw pixel buffers.
- **Zero-Readback GPU Pipelines Everywhere**:
  - **Mobile & Desktop (incl. Android & OpenHarmony Vulkan & GLES3)**: Single-`CommandBuffer` GPU mipmap generation + ASTC encoding + direct hardware texture delivery—including non-block-aligned resolutions, full 11-level mip chains on Android & OpenHarmony Vulkan/OpenGLES3 (`glCopyImageSubData` ASTC scratch copy), and automatic Maleoon Vulkan SPIR-V compatibility (`AstcOpenHarmonyShaderCompat`).
  - **WebGL 2.0 (100% MIT, No Compute Shaders Required)**: Transpiled `#version 300 es` fullscreen-triangle Fragment Shaders → `GL_RGBA32UI` FBO → dual-bound `PIXEL_PACK_BUFFER` / `PIXEL_UNPACK_BUFFER` → `compressedTexSubImage2D/3D`, plus non-blocking `fenceSync` async byte export.
  - **Unity 6 WebGPU & Emscripten WASM SIMD128**: WGSL-hardened async Compute + `AsyncGPUReadback` paired with a source-level Emscripten C++ CPU backend (`-msimd128` 128-bit SIMD + scalar fallback) and optional `FallbackToSoftwareDecompress` previewing on non-ASTC desktop browsers.
- **Production Runtime Tooling**: Frame-budgeted priority queue (`AstcCompressionQueue`) with tiled strip streaming (`GpuStripHeight`), standard KTX v1 container (`AstcKtxContainer`), atomic disk / IndexedDB cache (`AstcDiskCache`), zero-allocation raw encoding (`CompressRawPixelsInto`), unified build-time stripping (`ASTC_STRIP_*`), and an Editor Quality Inspector.

---

## Architecture & Backend Routing

`EncodeBackend.Auto` (the default) automatically selects the fastest supported path for the target device, texture format, and call mode:

```mermaid
flowchart LR
    Src["Texture2D / RenderTexture / Cubemap / Texture2DArray / Raw Pixels"] --> Entry["Encoder / AstcCompressionQueue"]

    Entry -->|"Native & Unity 6 WebGPU Compute"| Gpu["AstcGpuBackend (HLSL / WGSL)"]
    Gpu -->|"Native Hardware ASTC"| Direct["CommandBuffer.CopyTexture / GLES3 Scratch (Zero Readback)"]
    Gpu -->|"WebGPU / Bytes"| Raw["AstcRaw (Unmanaged)"]

    Entry -->|"WebGL 2.0 GPU"| WebGL["AstcWebGLGpuBackend (#version 300 es Fragment + RGBA32UI FBO)"]
    WebGL -->|"Dual-Bound PBO"| WebGLTex["compressedTexSubImage2D/3D (Zero Readback)"]
    WebGL -->|"PBO + fenceSync"| Raw

    Entry -->|"Native & WASM SIMD128 CPU"| Cpu["AstcCpuBackend + AstcContextPool (astc-encoder v5.7.1)"]
    Cpu --> Raw

    Raw --> Tex["ASTC Texture2D / KTX v1 / .astc / AstcDiskCache (Disk & IndexedDB)"]
    Raw -->|"FallbackToSoftwareDecompress"| Sw["CPU/WASM Software Decode -> RGBA8 / RGBA16F"]
```

### GPU vs. CPU Backend Comparison

| Dimension | GPU Backend (`EncodeBackend.Gpu`) | CPU Backend (`EncodeBackend.Cpu`) |
| :--- | :--- | :--- |
| **Primary Use Cases** | Real-time `RenderTexture`, virtual textures, dynamic atlases, non-readable textures | Offline-grade quality, background UGC compression, software ASTC decompression |
| **Input Requirements** | Any 2D `Texture2D` (`isReadable` not required) or non-MSAA `RenderTexture` | Readable `Texture2D` (`isReadable == true`) or `NativeArray<byte>` / `byte[]` |
| **Block Sizes & Formats** | All 6 (`4×4`–`12×12`), LDR / sRGB / Normal (`GGGR`) / HDR (`CEM 7/11/14/15`); dedicated micro-kernel pipelines & fused mip atlases on all 6 square footprints | All 6 (`4×4`–`12×12`), 24 `GraphicsFormat`s (8/16-bit LDR, 16/32-bit HDR, Normal) |
| **Quality Tiers** | `Fast` → `Medium` (Dual-Plane + refit) → `Thorough` (2-Partition); 0 illegal blocks, strict monotonicity | Full ARM `astc-encoder v5.7.1` range (`Fastest` ~ `Exhaustive`) |
| **Readback & Threading** | **Zero readback** on Native, Android/OpenHarmony GLES3 scratch, and WebGL 2.0 PBO; non-blocking `AsyncGPUReadback` / `fenceSync` on WebGPU or raw-byte export | Worker threads / Unity Job System on Native; cooperative `Task.Yield` single-threaded WASM on Web |

---

## Installation

> **Requirements**: Unity **2022.3+** (including **Unity 6**). Git URL installation requires **Git LFS** (prebuilt native binaries are tracked in LFS); GitHub Release archives require no Git LFS.

### Option 1: Unity Package Manager via Git URL (Recommended)

Open **Window → Package Manager → `+` → Add package from git URL...**:

```text
https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git?path=/Assets/ASTC%20Encoder#v2.4.0
```

*(Omit `#v2.4.0` to track the latest `master` branch.)*

### Option 2: UPM Tarball or Assets Archive (No Git LFS Required)

Download from [GitHub Releases](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/releases):
- **UPM Tarball**: Download `com.aperture.astcenc-2.4.0.tgz` → **Package Manager → `+` → Add package from tarball...**
- **Direct Assets Copy**: Download `Runtime-ASTC-Encoder-For-Unity-v2.4.0.zip` and extract `ASTC Encoder/` into your project's `Assets/` folder.

### Option 3: Local Clone

```bash
git lfs install
git clone --recurse-submodules https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git
```

Point UPM's **Add package from disk...** to `Assets/ASTC Encoder/package.json`. `Aperture.Astcenc.Runtime.asmdef` isolates `allowUnsafeCode` without affecting your host project.

---

## Quick Start

All public APIs live in the `Aperture.Astcenc.Runtime` namespace.

### 1. Non-Blocking Async Compression (Recommended Across Mobile & Web)

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> CompressAsync(Texture source)
{
    if (!Encoder.IsSupport(source))
        return null;

    // EncodeBackend.Auto prefers zero-readback GPU and falls back seamlessly to Native/WASM CPU.
    return await source.CompressToTextureAsync(
        textureType: TextureType.Default,
        blockSize: BlockSize.ASTC_6x6,
        quality: CompressQuality.Fast,
        includeMipmaps: true);
}
```

### 2. Zero-Readback GPU Mipmaps & `CommandBuffer` Atlas Updates

```csharp
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Rendering;

public Texture2D CompressRenderTextureWithMips(RenderTexture rt)
{
    // Generates and encodes the full mipmap chain in a single CommandBuffer with zero CPU readback
    // (including Android & OpenHarmony Vulkan, OpenGLES3 pure-GPU ASTC scratch, and WebGL 2.0 dual-bound PBO).
    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    options.Quality = CompressQuality.Fast;
    options.GenerateMipmaps = true;
    options.Backend = EncodeBackend.Gpu;

    return rt.CompressToTexture(options);
}

public void UpdateAtlasTile(CommandBuffer cmd, Texture tileSrc, Texture2D astcAtlas, int destX, int destY)
{
    Encoder.Encode(cmd, tileSrc, astcAtlas, TextureType.Default, BlockSize.ASTC_4x4, CompressQuality.Fast,
        sourceMip: 0, destMip: 0, destX: destX, destY: destY);
}
```

### 3. Frame-Budgeted Streaming Queue (`AstcCompressionQueue`)

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public sealed class TextureStreamingManager : MonoBehaviour
{
    private readonly AstcCompressionQueue _queue = new AstcCompressionQueue
    {
        MaxGpuTexelsPerFrame = 512 * 512, // Cap GPU work per frame
        GpuStripHeight = 32,              // Incremental tiled strip streaming (0.18-1.30 ms P95)
    };

    public Task<Texture2D> Enqueue(Texture src, AstcTaskPriority priority = AstcTaskPriority.Normal) =>
        _queue.EnqueueToTexture(src, AstcCompressOptions.Default, priority);

    private void Update() => _queue.ProcessFrame();
    private void OnDestroy() => _queue.Dispose();
}
```

### 4. Persistent KTX v1 Disk / IndexedDB Cache & Non-ASTC Desktop Preview

```csharp
using System.IO;
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> LoadOrCompressUgcAsync(string assetId, System.Func<Task<Texture>> downloadAsync)
{
    string cachePath = Path.Combine(Application.persistentDataPath, "astc-cache", $"{assetId}.ktx");

    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    options.GenerateMipmaps = true;
    options.FallbackToSoftwareDecompress = true; // Auto-decodes on desktop GPUs/browsers lacking hardware ASTC

    // Compresses once, writes atomic KTX v1 (and flushes IndexedDB on WebGL), and loads directly on repeat runs.
    return await AstcDiskCache.LoadOrCompressAsync(cachePath, downloadAsync, options, destroySourceAfterCompress: true);
}
```

---

## Block Size & Quality Guide

| Block Size | Bitrate | VRAM Saved (vs. RGBA8 / RGBA16F) | Recommended Use Cases |
| :--- | ---: | ---: | :--- |
| **`ASTC_4x4`** | 8.00 bpp | `-75.0%` / `-87.5%` | Crisp UI / glyphs, hero normal maps, high-contrast decals, precision HDR lightmaps |
| **`ASTC_5x5`** | 5.12 bpp | `-84.0%` / `-92.0%` | High-quality character albedo, detailed PBR/ORM maps, normal maps requiring `< 0.8°` error |
| **`ASTC_6x6`** | 3.56 bpp | `-88.8%` / `-94.4%` | **Default mobile sweet spot** — UGC, avatars, world albedo/ORM, general `RenderTexture` captures |
| **`ASTC_8x8`** | 2.00 bpp | `-93.8%` / `-96.9%` | Environment textures, foliage, terrain splats, large virtual texture pages, HDR skyboxes |
| **`ASTC_10x10`** | 1.28 bpp | `-96.0%` / `-98.0%` | Distant props, background panoramas, low-frequency lightmaps / reflection probes |
| **`ASTC_12x12`** | 0.89 bpp | `-97.2%` / `-98.6%` | Extreme memory-constrained backgrounds, masks, ambient gradients, mobile WebGL texture budgets |

- **GPU Quality Tiers**: `Fast` (sub-millisecond real-time capture) → `Medium` (anisotropic grids + dynamic-CCS Dual-Plane + endpoint refit) → `Thorough` (adds 2-Partition search, approaching `astcenc -medium`).

---

## Supported Platforms

| Platform | CPU Backend (`astc-encoder v5.7.1`) | GPU Backend | Platform Highlights |
| :--- | :--- | :--- | :--- |
| **iOS** (12.0+) | ARM64 NEON static (`__Internal`) | Metal Compute | Prebuilt `libastcenc-neon-static.a`; CI also builds Device+Simulator `astcenc.xcframework` |
| **Android** (API 21+) | `arm64-v8a` (NEON) & `armeabi-v7a` (NONE) | Vulkan / GLES 3.1+ Compute | `c++_static`, 16 KB page aligned, 32/64-bit auto-dispatch; zero-readback across `4×4`–`12×12` (incl. GLES3 pure-GPU ASTC scratch) |
| **OpenHarmony / HarmonyOS NEXT** (API 12+, Tuanjie 1.x) | `arm64-v8a` (NEON) & `x86_64` (SSE4.1) | Vulkan / GLES 3.2 Compute | Prebuilt musl `.so` binaries in `Plugins/OpenHarmony/{arm64-v8a,x86_64}/` (`c++_static`, 16 KB aligned, `ProcessArchitecture` dispatch); zero-readback GPU direct copy, pure-GPU GLES3 mip-tail (`libastc-gles-mip-tail.so`), GPU timestamps (`libastc-gpu-timestamp.so`), and automatic `AstcOpenHarmonyShaderCompat` Maleoon Vulkan SPIR-V build hook; verified on **HUAWEI Mate X5 (Kirin 9000S / Maleoon 910, HarmonyOS 6.1)**; commercial devices require UDID signing via DevEco Studio or custom keystore args |
| **macOS** (11.0+) | Universal (`arm64` NEON + `x86_64` SSE4.1 + `x86_64h` AVX2) | Metal Compute | Editor & Standalone |
| **Windows x64** | **AVX2** + **SSE4.1** (runtime auto-dispatch) | D3D11 / D3D12 Compute | Prebuilt static `/MT` DLLs in `Plugins/x64/` |
| **Linux x64** | SSE4.1 (CI artifact / local build script) | Vulkan / OpenGL Compute | Built via GitHub Actions or `.github/scripts/build-linux-astcenc.sh` |
| **WebGL 2.0** (Unity 2022.3+) | Source C++ → Emscripten **WASM SIMD128** / Scalar (`__Internal`) | **Fragment + `GL_RGBA32UI` FBO + Dual-Bound PBO** (`#version 300 es`) | Zero-readback `compressedTexSubImage2D/3D` down to `1×1` mip tails; `fenceSync` async bytes; IndexedDB `AstcDiskCache`; 100% Compute Shader bytecode stripped |
| **WebGPU** (Unity 6+) | Source C++ → Emscripten **WASM SIMD128** / Scalar (`__Internal`) | **WebGPU Compute** (WGSL + `AsyncGPUReadback`) | Non-blocking async Compute → `LoadRawTextureData` / `AstcRaw`; synchronous `Auto` routes cleanly to WASM CPU |

---

## Real-Device Performance Benchmarks

> **Physical Hardware Policy**: All published benchmarks are measured exclusively on **physical hardware devices** (virtualized CI runner measurements are never used as performance baselines).

Measured on **Xiaomi 14 (`Snapdragon 8 Gen 3` / `Adreno 750`, Android 15)** using hardware GPU Timestamps (Vulkan) and `GL_EXT_disjoint_timer_query` (OpenGLES3) across the frozen 21-asset `1024×1024` standard corpus (18 LDR + 3 HDR, 21 measured runs after warmup, audited with `astcenc v5.7.1`):

- **Verified Invariants**: **0 illegal blocks**, **0 non-finite HDR values**, **100% zero-readback delivery**, strict tier & cross-block monotonicity (`Fast ≤ Medium ≤ Thorough`, `4×4 > 5×5 > 6×6 > 8×8 > 10×10 > 12×12`), and **`max |Vulkan - OpenGLES3| < 0.005 dB`**.
- **Tiled Streaming (`4×4`, `GpuStripHeight = 32`)**: **`0.18–1.30 ms` (P95)** per frame across all quality tiers, byte-identical to untiled output.
- **GLES3 Pure-GPU Mip-Tail Transfer (`5×5`–`12×12`)**: **`0.08–0.20 ms`** for full 11-mip non-block-aligned delivery via two-step `glCopyImageSubData` ASTC scratch (**13–28× faster** than `2.24–2.62 ms` PBO upload).

### Real-Time `Fast` Tier Highlights (`1024×1024`, Xiaomi 14 / Adreno 750)

| Block Size | LDR Vulkan `Mip 0` / Full Mip | LDR GLES3 `Mip 0` / Full Mip | LDR Quality (Mean) | HDR Vulkan `Mip 0` / Full Mip | HDR GLES3 `Mip 0` / Full Mip | HDR mPSNR |
| :--- | ---: | ---: | :--- | ---: | ---: | ---: |
| **ASTC 4×4** | `0.65` / `1.08 ms` (`1,603 MP/s`) | `0.72` / `1.10 ms` (`1,458 MP/s`) | `54.6 dB` · `0.9966` SSIM · `0.25°` | `0.86` / `1.46 ms` (`1,223 MP/s`) | `1.48` / `2.00 ms` | `52.7 dB` |
| **ASTC 5×5** | `0.89` / `1.16 ms` (`1,172 MP/s`) | `0.94` / `1.49 ms` (`1,111 MP/s`) | `48.3 dB` · `0.9922` SSIM · `0.74°` | `0.69` / `0.96 ms` (`1,513 MP/s`) | `1.34` / `2.03 ms` | `49.3 dB` |
| **ASTC 6×6** | `0.90` / `1.19 ms` (`1,161 MP/s`) | `0.88` / `1.46 ms` (`1,186 MP/s`) | `45.9 dB` · `0.9806` SSIM · `0.91°` | `0.73` / `1.01 ms` (`1,439 MP/s`) | `1.40` / `2.00 ms` | `46.9 dB` |
| **ASTC 8×8** | `1.19` / `1.58 ms` (`883 MP/s`) | `1.38` / `1.71 ms` (`760 MP/s`) | `42.5 dB` · `0.9629` SSIM · `1.70°` | `0.65` / `0.85 ms` (`1,625 MP/s`) | `1.24` / `1.83 ms` | `43.9 dB` |
| **ASTC 10×10** | `1.00` / `1.34 ms` (`1,046 MP/s`) | `1.01` / `1.54 ms` (`1,043 MP/s`) | `36.0 dB` · `0.9430` SSIM · `2.04°` | `0.55` / `0.65 ms` (`1,917 MP/s`) | `1.22` / `1.58 ms` | `42.8 dB` |
| **ASTC 12×12** | `0.93` / `1.26 ms` (`1,122 MP/s`) | `0.84` / `1.37 ms` (`1,241 MP/s`) | `34.2 dB` · `0.9266` SSIM · `2.31°` | `0.49` / `0.61 ms` (`2,130 MP/s`) | `0.96` / `1.46 ms` | `41.3 dB` |

<details>
<summary><strong>Expand Full Real-Device Matrix (Fast / Medium / Thorough — LDR &amp; HDR)</strong></summary>

#### LDR Real-Device Benchmarks (`1024×1024` RGBA8, 18-Asset Corpus)

| Block Size | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured Quality (Corpus Mean) | VRAM Saved |
| :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** | `Fast` | `0.65` / `1.08 ms` | **`1,603 MP/s`** | `0.72` / `1.10 ms` | **`1,458 MP/s`** | `54.6 dB` PSNR · `0.9966` SSIM · `0.25°` Normal | -75.0% |
| **ASTC 4×4** | `Medium` | `1.63` / `5.18 ms` | `644 MP/s` | `1.60` / `2.81 ms` | `655 MP/s` | `56.3 dB` PSNR · `0.9971` SSIM · `0.22°` Normal | -75.0% |
| **ASTC 4×4** | `Thorough` | `4.35` / `16.75 ms` | `241 MP/s` | `3.74` / `15.79 ms` | `280 MP/s` | `56.6 dB` PSNR · `0.9974` SSIM · `0.20°` Normal | -75.0% |
| **ASTC 5×5** | `Fast` | `0.89` / `1.16 ms` | **`1,172 MP/s`** | `0.94` / `1.49 ms` | **`1,111 MP/s`** | `48.3 dB` PSNR · `0.9922` SSIM · `0.74°` Normal | -84.0% |
| **ASTC 5×5** | `Medium` | `2.63` / `2.90 ms` | `399 MP/s` | `2.69` / `3.24 ms` | `390 MP/s` | `51.5 dB` PSNR · `0.9937` SSIM · `0.55°` Normal | -84.0% |
| **ASTC 5×5** | `Thorough` | `7.55` / `7.84 ms` | `139 MP/s` | `8.20` / `8.76 ms` | `128 MP/s` | `52.0 dB` PSNR · `0.9947` SSIM · `0.52°` Normal | -84.0% |
| **ASTC 6×6** | `Fast` | `0.90` / `1.19 ms` | **`1,161 MP/s`** | `0.88` / `1.46 ms` | **`1,186 MP/s`** | `45.9 dB` PSNR · `0.9806` SSIM · `0.91°` Normal | -88.8% |
| **ASTC 6×6** | `Medium` | `2.81` / `3.12 ms` | `373 MP/s` | `2.81` / `3.38 ms` | `373 MP/s` | `48.0 dB` PSNR · `0.9868` SSIM · `0.64°` Normal | -88.8% |
| **ASTC 6×6** | `Thorough` | `5.82` / `6.11 ms` | `180 MP/s` | `5.55` / `6.10 ms` | `189 MP/s` | `48.7 dB` PSNR · `0.9896` SSIM · `0.62°` Normal | -88.8% |
| **ASTC 8×8** | `Fast` | `1.19` / `1.58 ms` | `883 MP/s` | `1.38` / `1.71 ms` | `760 MP/s` | `42.5 dB` PSNR · `0.9629` SSIM · `1.70°` Normal | -93.8% |
| **ASTC 8×8** | `Medium` | `4.87` / `5.21 ms` | `215 MP/s` | `4.81` / `5.15 ms` | `218 MP/s` | `44.0 dB` PSNR · `0.9696` SSIM · `1.26°` Normal | -93.8% |
| **ASTC 8×8** | `Thorough` | `12.48` / `11.70 ms` | `84 MP/s` | `13.62` / `13.98 ms` | `77 MP/s` | `44.7 dB` PSNR · `0.9737` SSIM · `1.19°` Normal | -93.8% |
| **ASTC 10×10** | `Fast` | `1.00` / `1.34 ms` | **`1,046 MP/s`** | `1.01` / `1.54 ms` | **`1,043 MP/s`** | `36.0 dB` PSNR · `0.9430` SSIM · `2.04°` Normal | -96.0% |
| **ASTC 10×10** | `Medium` | `3.31` / `3.64 ms` | `316 MP/s` | `3.20` / `3.74 ms` | `328 MP/s` | `37.9 dB` PSNR · `0.9538` SSIM · `1.68°` Normal | -96.0% |
| **ASTC 10×10** | `Thorough` | `9.30` / `9.64 ms` | `113 MP/s` | `10.85` / `11.52 ms` | `97 MP/s` | `38.5 dB` PSNR · `0.9590` SSIM · `1.65°` Normal | -96.0% |
| **ASTC 12×12** | `Fast` | `0.93` / `1.26 ms` | **`1,122 MP/s`** | `0.84` / `1.37 ms` | **`1,241 MP/s`** | `34.2 dB` PSNR · `0.9266` SSIM · `2.31°` Normal | -97.2% |
| **ASTC 12×12** | `Medium` | `3.21` / `3.53 ms` | `326 MP/s` | `3.28` / `3.79 ms` | `319 MP/s` | `36.1 dB` PSNR · `0.9378` SSIM · `2.07°` Normal | -97.2% |
| **ASTC 12×12** | `Thorough` | `9.56` / `9.92 ms` | `110 MP/s` | `10.65` / `11.14 ms` | `98 MP/s` | `36.7 dB` PSNR · `0.9440` SSIM · `2.03°` Normal | -97.2% |

#### HDR Real-Device Benchmarks (`1024×1024` RGBA16F, 3-Asset Corpus)

| Block Size | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured HDR mPSNR | VRAM Saved |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4×4** | `Fast` | `0.86` / `1.46 ms` | **`1,223 MP/s`** | `1.48` / `2.00 ms` | `709 MP/s` | `52.7 dB` | -87.5% |
| **ASTC 4×4** | `Medium` | `2.21` / `2.63 ms` | `474 MP/s` | `3.76` / `4.56 ms` | `279 MP/s` | `53.5 dB` | -87.5% |
| **ASTC 4×4** | `Thorough` | `15.32` / `21.49 ms` | `68 MP/s` | `16.43` / `24.31 ms` | `64 MP/s` | `54.1 dB` | -87.5% |
| **ASTC 5×5** | `Fast` | `0.69` / `0.96 ms` | **`1,513 MP/s`** | `1.34` / `2.03 ms` | `785 MP/s` | `49.3 dB` | -92.0% |
| **ASTC 5×5** | `Medium` | `3.66` / `3.73 ms` | `287 MP/s` | `4.13` / `4.83 ms` | `254 MP/s` | `50.3 dB` | -92.0% |
| **ASTC 5×5** | `Thorough` | `11.88` / `12.02 ms` | `88 MP/s` | `13.20` / `13.72 ms` | `79 MP/s` | `51.1 dB` | -92.0% |
| **ASTC 6×6** | `Fast` | `0.73` / `1.01 ms` | **`1,439 MP/s`** | `1.40` / `2.00 ms` | `751 MP/s` | `46.9 dB` | -94.4% |
| **ASTC 6×6** | `Medium` | `4.17` / `4.34 ms` | `252 MP/s` | `4.78` / `5.59 ms` | `219 MP/s` | `47.9 dB` | -94.4% |
| **ASTC 6×6** | `Thorough` | `15.14` / `15.44 ms` | `69 MP/s` | `14.93` / `15.65 ms` | `70 MP/s` | `48.5 dB` | -94.4% |
| **ASTC 8×8** | `Fast` | `0.65` / `0.85 ms` | **`1,625 MP/s`** | `1.24` / `1.83 ms` | `842 MP/s` | `43.9 dB` | -96.9% |
| **ASTC 8×8** | `Medium` | `2.93` / `3.03 ms` | `358 MP/s` | `3.57` / `3.74 ms` | `294 MP/s` | `44.9 dB` | -96.9% |
| **ASTC 8×8** | `Thorough` | `13.85` / `13.98 ms` | `76 MP/s` | `15.13` / `15.30 ms` | `69 MP/s` | `45.6 dB` | -96.9% |
| **ASTC 10×10** | `Fast` | `0.55` / `0.65 ms` | **`1,917 MP/s`** | `1.22` / `1.58 ms` | `857 MP/s` | `42.8 dB` | -98.0% |
| **ASTC 10×10** | `Medium` | `2.42` / `2.55 ms` | `433 MP/s` | `3.25` / `3.61 ms` | `322 MP/s` | `43.1 dB` | -98.0% |
| **ASTC 10×10** | `Thorough` | `12.78` / `12.84 ms` | `82 MP/s` | `14.71` / `15.04 ms` | `71 MP/s` | `43.8 dB` | -98.0% |
| **ASTC 12×12** | `Fast` | `0.49` / `0.61 ms` | **`2,130 MP/s`** | `0.96` / `1.46 ms` | **`1,089 MP/s`** | `41.3 dB` | -98.6% |
| **ASTC 12×12** | `Medium` | `3.02` / `3.03 ms` | `347 MP/s` | `3.54` / `4.00 ms` | `297 MP/s` | `42.4 dB` | -98.6% |
| **ASTC 12×12** | `Thorough` | `15.60` / `15.52 ms` | `67 MP/s` | `15.39` / `15.78 ms` | `68 MP/s` | `42.7 dB` | -98.6% |

</details>

> All latencies report the corpus mean of per-asset `P50` GPU timestamps across all 6 block sizes (`4×4`–`12×12`). `4×4`, `5×5`, and `6×6` LDR PSNR means are computed over the 16 finite-PSNR assets (2 UI assets achieve lossless `∞ dB` reconstruction). Full benchmark details and local device runner instructions are in [docs/Benchmarks.md](docs/Benchmarks.md).

### Real-Device OpenHarmony Benchmarks (HUAWEI Mate X5 — Kirin 9000S / Maleoon 910)

Measured directly on **HUAWEI Mate X5 (`ALT-AL10`, Kirin 9000S 12-core ARM64 NEON / Maleoon 910 GPU, HarmonyOS 6.1 / OpenHarmony API 24)** using **Tuanjie 1.6.3 (`2022.3.61t4`, Release IL2CPP `arm64-v8a`, commit `2bada2e`)**, combining hardware Vulkan GPU Timestamps (`libastc-gpu-timestamp.so`, `public-direct-encode-and-texture-copy`, 21 measured runs after warmup) and the full 80-case Standalone Player suite across **Vulkan 1.1** and **OpenGLES3**:

- **Sub-Millisecond to 3.6 ms Hardware GPU Timestamps (`1024×1024`, Zero Readback)**: HDR `Fast` runs in **`0.49–1.49 ms`** (`704–2,126 MP/s`) across `4×4`/`6×6`/`8×8`/`12×12` — **514×–577× faster** than on-device Kirin 9000S 4-thread CPU NEON (`astcenc -medium`), with **`+0.44 to +1.48 dB` higher mPSNR than ARM `-medium`**; `6×6` LDR `Fast` averages **`2.52 ms`** (`416 MP/s`, range `1.56–3.61 ms`) across all 6 LDR categories with **0 illegal blocks**, **0 non-finite HDR values**, and **`MaxArmByteDifference = 0`**.
- **Automatic Maleoon 910 Vulkan SPIR-V Compatibility (`AstcOpenHarmonyShaderCompat`)**: Strips unsupported `SPV_GOOGLE_user_type` extensions from `#pragma use_dxc` shaders during OpenHarmony Vulkan builds (and restores sources automatically), activating all 51 specialized compute shaders with **0 `SPV01` rejections / 0 GPU resets** and delivering **2.3×–15.0× HDR speedups** (`+4.6–10.2 dB` on `6×6` HDR) over legacy fallback.
- **80/80 Benchmarks & 78/78 Strict Mip Checks Passed (Vulkan & OpenGLES3)**: Both Vulkan and OpenGLES3 (`libastc-gles-mip-tail.so`) pass all 78 hardware-sampled mip validations (`maxDiff ≤ 1`) across `4×4`–`12×12`. End-to-end `1024×1024` GPU encoding with readback achieves **94×–231×** (`Fast`) and **44×–169×** (`Medium`) speedup vs. Kirin 9000S CPU NEON; zero-readback `CompressToTexture` main-thread submission takes **`0.30–0.83 ms`** (Mip 0) / **`0.56–0.92 ms`** (full 11-mip chain) with **`0 KB` GC alloc**.

#### Maleoon 910 Vulkan Hardware GPU Timestamps (`1024×1024`, `libastc-gpu-timestamp.so`)

| Block Size | Representative Asset | Format | `Fast` P50 (ms) | `Fast` Throughput | `Medium` P50 (ms) | `Thorough` P50 (ms) | Measured Quality (`Fast` / `Med` / `Tho`) | Speedup vs. Kirin CPU `-medium` (4T) |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** | `hdr-lightmap` | `RGBA16F` | **1.49** | `704 MP/s` | 9.95 | 39.19 | `68.58` / `69.00` / `69.21 dB` mPSNR | **514×** (`766 ms` CPU) |
| **ASTC 6×6** | `hdr-lightmap` | `RGBA16F` | **1.14** | **`923 MP/s`** | 6.73 | 19.76 | `67.30` / `68.60` / `69.04 dB` mPSNR | **577×** (`656 ms` CPU) |
| **ASTC 6×6** | `gradient-sky` | `RGBA8 sRGB` | **1.56** | `670 MP/s` | 4.23 | 4.46 | `60.74` / `60.42` / `60.42 dB` PSNR | **471×** (`736 ms` CPU) |
| **ASTC 6×6** | `orm-plates` | `RGBA8 UNorm` | **2.28** | `460 MP/s` | 6.50 | 8.10 | `50.60` / `51.45` / `52.92 dB` PSNR | **350×** (`798 ms` CPU) |
| **ASTC 6×6** | `ui-icons` | `RGBA8 sRGB` | **2.47** | `425 MP/s` | 3.35 | 4.59 | Lossless **`∞ dB`** (`SSIM 1.0000`) | **60×** (`147 ms` CPU) |
| **ASTC 6×6** | `normal-organic` | `RGBA8 UNorm` | **2.73** | `384 MP/s` | 7.36 | 8.15 | `0.46°` / `0.44°` / `0.42°` Normal | **631×** (`1,723 ms` CPU) |
| **ASTC 8×8** | `hdr-lightmap` | `RGBA16F` | **0.72** | **`1,455 MP/s`** | 4.48 | 18.29 | `65.42` / `67.44` / `67.96 dB` mPSNR | — |
| **ASTC 8×8** | `normal-organic` | `RGBA8 UNorm` | **4.78** | `220 MP/s` | 13.62 | 16.70 | `1.38°` / `1.04°` / `0.99°` Normal | — |
| **ASTC 12×12** | `hdr-lightmap` | `RGBA16F` | **0.49** | **`2,126 MP/s`** | 3.39 | 27.01 | `64.47` / `65.72` / `66.23 dB` mPSNR | — |
| **ASTC 12×12** | `normal-organic` | `RGBA8 UNorm` | **5.63** | `186 MP/s` | 12.16 | 15.24 | `1.60°` / `1.48°` / `1.41°` Normal | — |

> See [docs/Benchmarks.md](docs/Benchmarks.md#4-real-device-openharmony-benchmarks-huawei-mate-x5--kirin-9000s--maleoon-910) for the full Mate X5 matrix (all 6 `6×6` LDR categories, Maleoon 910 Vulkan before/after `SPV_GOOGLE_user_type` fix speedups, `1024×1024` & `512×512` Vulkan / OpenGLES3 / CPU NEON comparison, zero-readback submission, Normal/sRGB/HDR16F, CPU decompress, and KTX disk cache).

---

## Build Size & Shader Stripping

Shipping only the block sizes and quality tiers your project uses dramatically reduces shader compile time and player size. Open **Window → ASTC Encoder → Shader & Feature Stripping** or define `ASTC_STRIP_*` symbols in Player Settings:

| Dimension | Scripting Define Symbols | Effect |
| :--- | :--- | :--- |
| **Block Size** | `ASTC_STRIP_4X4`, `ASTC_STRIP_5X5`, `ASTC_STRIP_6X6`, `ASTC_STRIP_8X8`, `ASTC_STRIP_10X10`, `ASTC_STRIP_12X12` | Compile-time `CS0619` enum check + runtime `AstcStripConfig` guard + build-time Compute/WebGL2 shader stripping |
| **Dynamic Range** | `ASTC_STRIP_HDR` | Strips all HDR Compute/WebGL2 shaders and disables `ASTCENC_PRF_HDR` |
| **Quality Tier** | `ASTC_STRIP_FAST`, `ASTC_STRIP_MED`, `ASTC_STRIP_FULL` | Strips unused Fast / Medium / Thorough kernels while preserving shared seed passes |
| **Pure WebGL 2.0** | *(Automatic)* | `AstcComputeShaderStripper` strips **100% of `.compute` variants** whenever WebGPU is not enabled |

---

## Editor Tools & Samples

- **Benchmark & Quality Inspector** (**Window → ASTC Encoder → Benchmark & Inspector**): Side-by-side CPU vs. GPU decoded previews, amplified error heatmaps, PSNR / RMSE / Normal angular error, memory savings, and `.ktx` / `.astc` export.
- **Local Hardware Benchmark Runner** (**Window → ASTC Encoder → Run Performance Benchmark Suite**): Exports JSON / CSV / Markdown reports to `Logs/AstcBenchmarks/` from Editor, Test Runner (`AstcPerformanceBenchmarks`), or a built device Player (`-astc-benchmark -astc-bench-out report.json`).
- **EditMode Test Suite** (`Aperture.Astcenc.Tests`): Cross-decoding golden tests, KTX/disk cache tests, stripping validation, and WebGL/WebGPU fallback tests.
- **Sample Scene**: Open `Assets/Scenes/SampleScene.unity` (`Assets/Scripts/Sample.cs`) or import the UPM `Basic Usage` sample to switch `EncodeBackend` (`Auto` / `Gpu` / `Cpu`) in the Inspector.

---

## Production Best Practices

- **Unmanaged Lifetimes**: Wrap `AstcRaw` and manually created `AstcContext` objects in `using`. Static CPU entry points reuse pooled contexts automatically (call `Encoder.ReleaseCpuContextPool()` to reclaim pool memory immediately).
- **Shader Warmup**: Call `Encoder.PreloadGpu(blockSize)` during loading screens to pre-warm Compute pipelines (or `KHR_parallel_shader_compile` GLSL ES 3.00 programs on WebGL 2.0), and `Encoder.ReleaseGpuCache()` when idle.
- **Alpha Weighting**: Set `UseAlphaWeight = true` only for transparent UI / sprites / foliage; keep `false` for channel-packed data maps (ORM / MRAO / masks).
- **WebGL 2.0 & Unity 6 WebGPU**:
  - Prefer async APIs (`CompressToTextureAsync`, `CompressTextureAsync`, `EncodeToKTXAsync`, `AstcCompressionQueue`) on Web targets; synchronous `Auto` calls on Unity 6 WebGPU automatically fall back to WASM CPU because browsers forbid synchronous GPU readback.
  - Enable **WebAssembly 2023** (or `-msimd128`) in WebGL Player Settings to activate `__wasm_simd128__` (3–4× faster CPU/WASM encoding & software decoding).
  - Set `FallbackToSoftwareDecompress = true` when targeting desktop browsers or GPUs that lack hardware ASTC sampling (`WEBGL_compressed_texture_astc` / `texture-compression-astc`).
- **Texture Orientation**: Both backends encode in Unity's bottom-up `Texture2D` coordinate convention (`y = 0` at bottom) with no flip required for cameras or `Graphics.Blit`.

---

## Documentation

| Document | Contents |
| :--- | :--- |
| [API Reference](docs/API.md) | Complete `Encoder`, `AstcContext`, `AstcCompressionQueue`, `AstcKtxContainer`, `AstcDiskCache`, `AstcRaw`, 24-format table, and advanced examples |
| [Architecture & Implementation](docs/Architecture.md) | Dataflow, tableless HLSL/WGSL Compute internals, WebGL 2.0 Fragment+PBO pipeline, Emscripten WASM SIMD128, OpenHarmony musl/Maleoon support, and CI workflows |
| [Real-Device Performance Benchmarks](docs/Benchmarks.md) | Full hardware-verified Xiaomi 14 (Android) and HUAWEI Mate X5 (OpenHarmony) Vulkan & GLES3 LDR/HDR matrices across `4×4`–`12×12` |
| [GPU Quality & Performance Standard](docs/benchmarks/ASTC_GPU_Quality_Performance_Standard.md) | Acceptance gates, 21-asset frozen corpus specification, and hardware GPU timestamp protocol |
| [GPU Optimization Summary (CN)](docs/GPU-Compressed-Texture-Optimization-CN.md) | Stage-by-stage mobile GPU optimization log and verification results across all 6 square ASTC block sizes |
| [Optimization Retrospective (CN)](docs/Runtime-ASTC-Optimization-Retrospective-CN.md) | Engineering deep dive on register pressure, wave occupancy, and mobile GPU measurement methodology |
| [Multi-Platform CI & E2E Guide](docs/CI_E2E_GUIDE.md) | Setup and execution guide for GameCI EditMode tests, 6-platform (incl. WebGL 2.0) end-to-end builds, and OpenHarmony (`hdc`) E2E/acceptance runs |
| [OpenHarmony Platform Support Plan (CN)](docs/OpenHarmony-Support-Plan-CN.md) | Technical architecture, musl NDK cross-compilation, dual-engine macro isolation, and Kirin Maleoon GPU verification plan |
| [Changelog](Assets/ASTC%20Encoder/CHANGELOG.md) | Full release history for `com.aperture.astcenc` |

---

## License & Acknowledgments

- Licensed under the **MIT License** — see [LICENSE.md](Assets/ASTC%20Encoder/LICENSE.md).
- CPU backend powered by [ARM-software/astc-encoder](https://github.com/ARM-software/astc-encoder) under the **Apache License 2.0** — see [Third Party Notices.md](Assets/ASTC%20Encoder/Third%20Party%20Notices.md).

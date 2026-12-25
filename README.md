# Runtime ASTC Encoder for Unity

**English** | [简体中文](README_CN.md)

[![Verify Shaders & Metadata](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml)
[![Unity Multi-Platform E2E](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml)
[![Build Native Plugins](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml)
![Unity 2022.3+](https://img.shields.io/badge/Unity-2022.3%2B-black?logo=unity)
![UPM v2.4.0](https://img.shields.io/badge/UPM-v2.4.0-blue)
![astc-encoder v5.7.1](https://img.shields.io/badge/astc--encoder-v5.7.1-informational)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](Assets/ASTC%20Encoder/LICENSE.md)

A production-ready **runtime ASTC texture compression package** for Unity (`com.aperture.astcenc`), combining a **real-time GPU encoder** (Compute Shaders on Mobile/Desktop/WebGPU + a **zero-readback Fragment+PBO GPU pipeline** on WebGL 2.0) and a **native / WebAssembly SIMD128 CPU encoder** (ARM [astc-encoder](https://github.com/ARM-software/astc-encoder) `v5.7.1`) behind a single unified `Encoder` API.

---

## Why Runtime ASTC Encoder?

- **Cut Runtime VRAM by 75–97%**: Compress downloaded UGC, procedural textures, avatars, or `RenderTexture` captures directly into ASTC (`4x4`–`12x12`) on device instead of keeping uncompressed RGBA32 in memory.
- **Zero-Readback GPU Pipeline Across Mobile, Desktop & WebGL 2.0**:
  - **Mobile & Desktop (Metal / Vulkan / GLES 3.1+ / D3D11 / D3D12)**: Encode `Texture2D` (including non-readable) and `RenderTexture` directly into hardware ASTC textures via `CommandBuffer.CopyTexture` with zero CPU readback across **all 6 block sizes (`4x4`–`12x12`)**—including non-block-aligned resolutions and full 11-level mipmap chains on Android Vulkan and OpenGLES3 (pure-GPU two-step `glCopyImageSubData` ASTC scratch transfer).
  - **WebGL 2.0 (Zero-Readback Fragment + FBO + PBO Pipeline, 100% MIT)**: Even without Compute Shaders or SSBOs, encodes all 6 block sizes (`4x4`–`12x12`), LDR/sRGB/Normal (`GGGR`)/HDR, and GPU mipmaps via `#version 300 es` fullscreen-triangle Fragment Shaders → `GL_RGBA32UI` FBO → dual-bound `PIXEL_PACK_BUFFER` + `PIXEL_UNPACK_BUFFER` → `gl.compressedTexSubImage2D/3D` with **zero CPU/JS readback**, plus non-blocking `gl.fenceSync` async byte export.
  - **Unity 6 WebGPU & Emscripten WASM SIMD128**: Hardened WGSL Compute Shader + `AsyncGPUReadback` pipeline for Unity 6 WebGPU, paired with a source-level Emscripten C++ CPU backend (`__wasm_simd128__` 128-bit SIMD + scalar fallback), IndexedDB `AstcDiskCache` (`FS.syncfs`), and optional `FallbackToSoftwareDecompress` for desktop browsers without hardware ASTC.
- **Unified Dual-Backend (`Auto` / `Gpu` / `Cpu`)**: Defaults to `EncodeBackend.Auto`, preferring GPU when supported and falling back seamlessly to pooled native / WASM `astc-encoder` on CPU.
- **Built for Production**: Includes a frame-budgeted priority scheduler (`AstcCompressionQueue`) with tiled strip streaming (`GpuStripHeight`), unified CPU/GPU/WebGL2 shader & feature stripping (`ASTC_STRIP_*` + 100% Compute Shader stripping on pure WebGL 2.0 builds), standard KTX v1 container & persistent cache (`AstcKtxContainer` / `AstcDiskCache`), zero-allocation raw buffer encoding (`CompressRawPixelsInto`), and an Editor Quality Inspector.

---

## CPU vs. GPU Backend

| Dimension | GPU Backend (`EncodeBackend.Gpu`) | CPU Backend (`EncodeBackend.Cpu`) |
| :--- | :--- | :--- |
| **Best For** | Real-time `RenderTexture`, virtual textures, dynamic atlases, non-readable textures | Offline-grade quality, background UGC compression, software ASTC decompression |
| **Input Requirements** | Any 2D `Texture2D` (no `isReadable` needed) or non-MSAA `RenderTexture` | Readable `Texture2D` (`isReadable == true`) or raw `NativeArray<byte>` / `byte[]` |
| **Block Sizes & Formats** | All 6 (`4x4`–`12x12`), LDR / sRGB / Normal (`GGGR`) / HDR (`CEM 7/11/14/15`); dedicated micro-kernel pipelines + fused mip atlases across all 6 square blocks (`4x4`, `5x5`, `6x6`, `8x8`, `10x10`, `12x12`, LDR & HDR) | All 6 (`4x4`–`12x12`), 24 `GraphicsFormat`s (8/16-bit LDR, 16/32-bit HDR, Normal) |
| **Quality Range** | Real-time `Fast` → `Medium` (Dual-Plane + refit) → `Thorough` (2-Partition); 0 illegal blocks, strict tier monotonicity, Vulkan/GLES3 parity | Full ARM `astc-encoder v5.7.1` range (`Fastest` ~ `Exhaustive`) |
| **CPU Readback** | **Zero readback** via `CopyTexture` (Native), pure-GPU GLES3 ASTC scratch copy (Android), or dual-bound PBO `compressedTexSubImage2D/3D` (WebGL 2.0); non-blocking `AsyncGPUReadback` / `fenceSync` on WebGPU or when raw bytes are requested | Worker threads / Unity Job System on Native; single-threaded frame-yielding (`Task.Yield`) on WebGL/WebGPU with pooled `AstcContext` |
| **GPU Requirement** | Compute Shaders + `R32G32B32A32_UInt` UAV (Native / Unity 6 WebGPU), or WebGL 2.0 (`GL_RGBA32UI` FBO + PBO) | None (works on all Native platforms & WebAssembly SIMD128/Scalar) |

---

## Installation

> **Requirements**: Unity **2022.3+** and **Git LFS** (prebuilt native binaries are stored in LFS).

### Option 1: Unity Package Manager (Recommended)

In Unity, open **Window → Package Manager → `+` → Add package from git URL...**:

```text
https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git?path=/Assets/ASTC%20Encoder#v2.4.0
```

*(Omit `#v2.4.0` to track the latest `master` branch.)*

### Option 2: Local Clone / Direct Copy

```bash
git lfs install
git clone --recurse-submodules https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git
```

Point UPM's **Add package from disk...** to `Assets/ASTC Encoder/package.json`, or copy `Assets/ASTC Encoder/` into your project's `Assets/` folder. Its `Aperture.Astcenc.Runtime.asmdef` isolates `allowUnsafeCode` without affecting your host project.

---

## Quick Start

All public APIs live in `Aperture.Astcenc.Runtime`.

### 1. One-Shot Compression (Auto GPU → CPU Fallback)

```csharp
using Aperture.Astcenc.Runtime;
using UnityEngine;

public Texture2D CompressTexture(Texture source)
{
    if (!Encoder.IsSupport(source))
        return null;

    // Defaults to EncodeBackend.Auto (zero-readback GPU CopyTexture when supported)
    return source.CompressToTexture(
        textureType: TextureType.Default,
        blockSize: BlockSize.ASTC_6x6,
        quality: CompressQuality.Fast,
        includeMipmaps: true);
}
```

### 2. Non-Blocking Async Compression (Mobile Recommended)

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> CompressAsync(Texture source)
{
    return await source.CompressToTextureAsync(
        textureType: TextureType.Default,
        blockSize: BlockSize.ASTC_6x6,
        quality: CompressQuality.Fast,
        includeMipmaps: true);
}
```

> For high-volume runtime streaming, use `AstcCompressionQueue` to enforce `MaxGpuTexelsPerFrame`, `GpuStripHeight` (incremental tiled streaming), `MaxConcurrentCpuTasks`, priority scheduling, and single-`CommandBuffer` GPU batching.

### 3. Zero-Readback GPU Encoding + Mipmaps / `CommandBuffer` Atlas Updates

```csharp
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Rendering;

public Texture2D CompressRenderTextureWithMips(RenderTexture rt)
{
    // Generates and encodes the full mipmap chain in a single CommandBuffer
    // with zero CPU readback (including Android Vulkan & OpenGLES3).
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

---

## Supported Platforms

| Platform | CPU Native (`astc-encoder v5.7.1`) | GPU Compute Backend | Notes |
| :--- | :--- | :--- | :--- |
| **iOS** (12.0+) | ARM64 NEON static (`__Internal`) | Metal | `Plugins/iOS/libastcenc-neon-static.a` prebuilt; CI also builds Device+Simulator `astcenc.xcframework` |
| **Android** (API 21+) | `arm64-v8a` (NEON) & `armeabi-v7a` (NONE) | Vulkan / GLES 3.1+ | `c++_static`, 16 KB page aligned, auto 32/64-bit dispatch; zero-readback GPU direct copy across `4x4`–`12x12` (incl. GLES3 pure-GPU ASTC scratch for unaligned edges & mip tails) |
| **macOS** (11.0+) | Universal (`arm64` NEON + `x86_64` SSE4.1 + `x86_64h` AVX2) | Metal | Editor & Standalone |
| **Windows x64** | **AVX2** + **SSE4.1** (runtime auto-dispatch) | D3D11 / D3D12 | Both DLLs prebuilt in `Plugins/x64/`, static `/MT` |
| **Linux x64** | SSE4.1 (CI artifact / local build script) | Vulkan / OpenGL | Built by GitHub Actions or `.github/scripts/build-linux-astcenc.sh` |
| **WebGL 2.0** (Unity 2022.3+) | Source C++ → Emscripten **WASM SIMD128** / Scalar (`__Internal`) | **WebGL 2.0 Fragment+PBO GPU** (`#version 300 es` Fragment + `GL_RGBA32UI` FBO + dual-bound PBO) | Zero-readback `compressedTexSubImage2D/3D` across `4x4`–`12x12` + `1x1` mip tails; `fenceSync` async byte readback; IndexedDB `AstcDiskCache` (`FS.syncfs`); 100% Compute Shader bytecode stripped |
| **WebGPU** (Unity 6+) | Source C++ → Emscripten **WASM SIMD128** / Scalar (`__Internal`) | **WebGPU Compute** (WGSL + `AsyncGPUReadback`) | Non-blocking async Compute → `LoadRawTextureData` / `AstcRaw`; synchronous `EncodeBackend.Auto` auto-routes to WASM CPU; optional `FallbackToSoftwareDecompress` on desktop browsers |

---

## Performance Benchmarks

### Real-Device Mobile GPU Benchmarks (Android — Xiaomi 14 / Adreno 750)

Measured directly on **Xiaomi 14 (Snapdragon 8 Gen 3 / Adreno 750, Android 15)** using hardware GPU Timestamps (Vulkan) and `GL_EXT_disjoint_timer_query` (OpenGLES3) across a 21-asset `1024×1024` test corpus (18 LDR assets covering UI, gradients, alpha, normal maps, ORM/PBR, and natural photos + 3 HDR assets, 21 measured runs after warmup):

- **Sub-Millisecond `1024×1024` Real-Time Encoding (All 6 Square Blocks)**: `0.49–1.19 ms` (`883–2,130 MP/s`) on Vulkan and `0.84–1.49 ms` (`703–1,241 MP/s`) on OpenGLES3 at `Fast` quality across `4×4`–`12×12` LDR & HDR.
- **Full 11-Mip Chain in 0.6–2.0 ms (Zero CPU Readback)**: GPU mipmap generation + full 11-level ASTC encoding + direct hardware texture delivery completes in `0.61–1.60 ms` (Vulkan) / `0.86–2.03 ms` (OpenGLES3) at `Fast` quality.
- **Verified Correctness & Cross-API Parity**: **0 illegal blocks**, **0 non-finite HDR values**, strict tier & cross-block monotonicity (`Fast ≤ Medium ≤ Thorough`, `4×4 > 5×5 > 6×6 > 8×8 > 10×10 > 12×12`), **100% zero-readback texture delivery**, and **`max |Vulkan - OpenGLES3| < 0.005 dB`**.

#### LDR Real-Device Benchmarks (`1024×1024` RGBA8, 18-Asset Corpus)

| Block Size | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured Quality (Corpus Mean) | VRAM Saved (vs RGBA8) |
| :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** | `Fast` | Full Mip `0.88–1.60 ms` | — | Full Mip `0.86–2.01 ms` | — | Full 11-mip zero-readback | -75.0% |
| **ASTC 4×4** | `Medium` | Full Mip `2.92–6.14 ms` | — | Full Mip `0.99–4.86 ms` | — | Full 11-mip zero-readback | -75.0% |
| **ASTC 4×4** | `Thorough` | Full Mip `6.18–23.10 ms` | — | Full Mip `4.62–26.11 ms` | — | Full 11-mip zero-readback | -75.0% |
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

| Block Size | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured HDR mPSNR | VRAM Saved (vs RGBA16F) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4×4** | `Fast` | `0.49–0.99 ms` | **`1,059–2,119 MP/s`** | `1.47–1.49 ms` | `703–714 MP/s` | 0 non-finite / 0 illegal | -87.5% |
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

**Additional Real-Device Pipeline Measurements**:
- **Frame-Budgeted Tiled Streaming (`4×4`, `GpuStripHeight = 32`)**: Per-frame GPU cost stays within **`0.18–1.30 ms` (P95)** across Fast / Medium / Thorough on both Vulkan and OpenGLES3, producing byte-identical output to untiled encoding.
- **Pure-GPU GLES3 Mip-Tail Transfer (`5×5`–`12×12`)**: Non-block-aligned 11-mip edge and tail delivery completes in **`0.08–0.20 ms`** via two-step `glCopyImageSubData` ASTC scratch copy (down from `2.24–2.62 ms` with PBO upload, **13–28× faster**).

> `5×5`–`12×12` latencies report the corpus mean of per-asset `P50` GPU timestamps; `4×4` reports the full-corpus min–max `P50` range. `5×5` and `6×6` LDR PSNR means are computed over the 16 finite-PSNR assets (2 UI assets achieve lossless `∞ dB` reconstruction).

### Automated CI Benchmarks (macOS Metal & Cross-Platform CPU)

<!-- BENCHMARK_START -->

#### Cross-Platform Native CPU SIMD (`astc-encoder v5.7.1`, `512×512` RGBA8 `ASTC_6x6`)

| Platform / CPU | ISA | Threads | `Fast` (ms) | `Medium` (ms) | `Fast` MP/s | Decompress (ms) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `AVX2` | 4 | 40.03 | 173.31 | 6.55 | 1.28 |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `SSE4.1` | 4 | 43.81 | 184.24 | 5.98 | 1.86 |
| Darwin arm64 (`Apple M1 (Virtual)`) | `ARM64_NEON` | 3 | 40.33 | 171.45 | 6.50 | 2.05 |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `SSE4.1` | 4 | 41.06 | 162.31 | 6.38 | 1.80 |

> Provenance: Commit `af2a54f` · 2026-12-16 · [Full Benchmark Matrix & Regression Baseline (docs/Benchmarks.md)](docs/Benchmarks.md) · [Actions Run](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/runs/49782387398)
<!-- BENCHMARK_END -->

**Run Benchmarks Locally in Unity** (exports JSON / CSV / Markdown to `Logs/AstcBenchmarks/`):
- **Editor Menu**: **Window → ASTC Encoder → Run Performance Benchmark Suite** (or **Run Full Suite** in Benchmark & Inspector)
- **Test Runner**: EditMode `[Category("Performance")]` (`AstcPerformanceBenchmarks`)
- **CLI / Player**: `Unity -batchmode -projectPath . -executeMethod Aperture.Astcenc.Editor.AstcPerformanceBenchmarkRunner.RunAllFromCli -quit` or launch a built Player with `-astc-benchmark -astc-bench-out report.json`

---

## Editor Tools & Samples

- **Benchmark & Quality Inspector**: Open **Window → ASTC Encoder → Benchmark & Inspector** to compare CPU vs. GPU outputs side-by-side with decoded previews, amplified error heatmaps, PSNR / RMSE / Normal angular error, memory savings, and `.ktx` / `.astc` export.
- **Shader & Feature Stripping**: Open **Window → ASTC Encoder → Shader & Feature Stripping** to manage `ASTC_STRIP_*` Scripting Define Symbols across Block Sizes (`4x4`–`12x12`), HDR, and Quality Tiers (`Fast` / `Medium` / `Thorough`), enforcing compile-time enum checks, runtime validation (`AstcStripConfig`), and build-time `IPreprocessComputeShaders` stripping.
- **EditMode Tests**: Golden cross-decoding NUnit tests are included under `Aperture.Astcenc.Tests`.
- **Sample Scene**: Open `Assets/Scenes/SampleScene.unity` (`Assets/Scripts/Sample.cs`) to switch `EncodeBackend` (`Auto` / `Gpu` / `Cpu`) directly in the Inspector.

---

## Documentation

- **[API Reference](docs/API.md)** — Full `Encoder`, `AstcContext`, `AstcCompressionQueue`, `AstcKtxContainer`, `AstcDiskCache`, `AstcRaw`, 24-format mapping table, and advanced code samples (zero-alloc raw pixels, KTX caching, `.astc` export).
- **[Architecture & Implementation](docs/Architecture.md)** — Dataflow diagram, GPU Compute Shader internals, CPU context pooling & ISA dispatch, and GitHub Actions CI workflows.
- **[Performance Benchmarks](docs/Benchmarks.md)** — Full hardware-verified GPU/CPU matrix and CI benchmark history.
- **[GPU Quality & Performance Standard](docs/benchmarks/ASTC_GPU_Quality_Performance_Standard.md)** — Acceptance standard, 21-asset corpus definition, and GPU timestamp measurement protocol.
- **[GPU Compression Optimization Summary (CN)](docs/GPU-Compressed-Texture-Optimization-CN.md)** — Stage-by-stage real-device optimization techniques and Xiaomi 14 (Vulkan & GLES3) verification results across all 6 square ASTC block sizes (`4×4`–`12×12`).
- **[Optimization Retrospective (CN)](docs/Runtime-ASTC-Optimization-Retrospective-CN.md)** — Engineering deep dive into GPU ASTC compression, mobile register/occupancy tuning, and measurement methodology.
- **[Multi-Platform CI & E2E Guide](docs/CI_E2E_GUIDE.md)** — Setup and execution guide for GameCI EditMode tests and 5-platform end-to-end builds.
- **[Changelog](Assets/ASTC%20Encoder/CHANGELOG.md)** — Version release history for `com.aperture.astcenc`.

---

## Key Best Practices

- **Dispose Unmanaged Buffers**: Always wrap `AstcRaw` and manually created `AstcContext` instances in `using`. Static CPU entry points automatically pool native contexts (call `Encoder.ReleaseCpuContextPool()` if you need to reclaim pool memory immediately).
- **Warm Up GPU Shaders**: Call `Encoder.PreloadGpu(blockSize)` during loading screens to avoid first-frame shader hitching, and `Encoder.ReleaseGpuCache()` when idle.
- **Alpha Weighting**: Enable `useAlphaWeight: true` for transparent UI/sprites/foliage; keep it `false` (default) for channel-packed maps (ORM / MRAO / masks).
- **Desktop Non-ASTC GPUs & Browsers**: On Windows/Linux desktop GPUs or desktop WebGL 2.0 / WebGPU browsers without hardware ASTC sampling (`WEBGL_compressed_texture_astc` / `texture-compression-astc`), the GPU backend still hardware-accelerates raw byte / `.astc` / `.ktx` compression! Set `options.FallbackToSoftwareDecompress = true` on `CompressToTexture*`, `AstcCompressionQueue`, `CompressCubemap*`, or `CompressTexture2DArray*` to automatically decode compressed blocks via Native/WASM CPU into an `RGBA8`/`sRGB` or `RGBA16F` texture for cross-platform previewing.
- **WebGL 2.0 & Unity 6 WebGPU**:
  - Prefer async APIs (`CompressToTextureAsync`, `CompressTextureAsync`, `EncodeToKTXAsync`, `AstcCompressionQueue`) on Web targets; on Unity 6 WebGPU, synchronous GPU readback is forbidden by the browser event loop, so synchronous `EncodeBackend.Auto` calls seamlessly fall back to WASM CPU.
  - Enable **WebAssembly 2023** (or `-msimd128`) in Unity WebGL Player Settings so the source-level `Plugins/WebGL/` C++ encoder compiles with `__wasm_simd128__` (3–4× faster than scalar WASM).
  - Pure WebGL 2.0 builds automatically strip 100% of `.compute` shader variants via `AstcComputeShaderStripper`, while `ASTC_STRIP_*` defines compile out unused GLSL ES 3.00 shader strings in `AstcWebGL2Shaders` under IL2CPP.
- **Y-Axis Orientation**: Both backends encode in Unity's bottom-up `Texture2D` orientation (`y = 0` at bottom) with no extra flip needed for cameras or `Graphics.Blit`.

---

## License & Acknowledgments

- Licensed under the **MIT License** — see [LICENSE.md](Assets/ASTC%20Encoder/LICENSE.md).
- CPU backend powered by [ARM-software/astc-encoder](https://github.com/ARM-software/astc-encoder) under the **Apache License 2.0** — see [Third Party Notices.md](Assets/ASTC%20Encoder/Third%20Party%20Notices.md).

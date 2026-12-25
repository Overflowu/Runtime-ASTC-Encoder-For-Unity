# Runtime ASTC Encoder for Unity

**English** | [简体中文](README_CN.md)

[![Verify Shaders & Metadata](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml)
[![Unity Multi-Platform E2E](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml)
[![Build Native Plugins](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml)
![Unity 2022.3+](https://img.shields.io/badge/Unity-2022.3%2B-black?logo=unity)
![UPM v2.3.3](https://img.shields.io/badge/UPM-v2.3.3-blue)
![astc-encoder v5.7.1](https://img.shields.io/badge/astc--encoder-v5.7.1-informational)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](Assets/ASTC%20Encoder/LICENSE.md)

A production-ready **runtime ASTC texture compression package** for Unity (`com.aperture.astcenc`), combining a **real-time GPU Compute Shader encoder** and a **native CPU encoder** (ARM [astc-encoder](https://github.com/ARM-software/astc-encoder) `v5.7.1`) behind a single unified `Encoder` API.

---

## Why Runtime ASTC Encoder?

- **Cut Runtime VRAM by 75–97%**: Compress downloaded UGC, procedural textures, avatars, or `RenderTexture` captures directly into ASTC (`4x4`–`12x12`) on device instead of keeping uncompressed RGBA32 in memory.
- **Zero-Readback GPU Pipeline (incl. Android & OpenHarmony Vulkan & GLES3)**: Encode `Texture2D` (including non-readable) and `RenderTexture` directly into hardware ASTC textures via `CommandBuffer.CopyTexture` with zero CPU readback across **all 6 block sizes (`4x4`–`12x12`)**—including non-block-aligned resolutions (e.g., `1024×1024` for `5x5`/`6x6`) and full 11-level mipmap chains on Android & OpenHarmony Vulkan and OpenGLES3 (pure-GPU two-step `glCopyImageSubData` ASTC scratch transfer).
- **Unified Dual-Backend (`Auto` / `Gpu` / `Cpu`)**: Defaults to `EncodeBackend.Auto`, preferring GPU when supported and falling back seamlessly to pooled native `astc-encoder` on CPU.
- **Built for Production**: Includes a frame-budgeted priority scheduler (`AstcCompressionQueue`) with tiled strip streaming (`GpuStripHeight`), unified CPU/GPU shader & feature stripping (`ASTC_STRIP_*`), standard KTX v1 container & atomic disk cache (`AstcKtxContainer` / `AstcDiskCache`), zero-allocation raw buffer encoding (`CompressRawPixelsInto`), and an Editor Quality Inspector.

---

## CPU vs. GPU Backend

| Dimension | GPU Backend (`EncodeBackend.Gpu`) | CPU Backend (`EncodeBackend.Cpu`) |
| :--- | :--- | :--- |
| **Best For** | Real-time `RenderTexture`, virtual textures, dynamic atlases, non-readable textures | Offline-grade quality, background UGC compression, software ASTC decompression |
| **Input Requirements** | Any 2D `Texture2D` (no `isReadable` needed) or non-MSAA `RenderTexture` | Readable `Texture2D` (`isReadable == true`) or raw `NativeArray<byte>` / `byte[]` |
| **Block Sizes & Formats** | All 6 (`4x4`–`12x12`), LDR / sRGB / Normal (`GGGR`) / HDR (`CEM 7/11/14/15`); dedicated micro-kernel pipelines + fused mip atlases across all 6 square blocks (`4x4`, `5x5`, `6x6`, `8x8`, `10x10`, `12x12`, LDR & HDR) | All 6 (`4x4`–`12x12`), 24 `GraphicsFormat`s (8/16-bit LDR, 16/32-bit HDR, Normal) |
| **Quality Range** | Real-time `Fast` → `Medium` (Dual-Plane + refit) → `Thorough` (2-Partition); 0 illegal blocks, strict tier monotonicity, Vulkan/GLES3 parity | Full ARM `astc-encoder v5.7.1` range (`Fastest` ~ `Exhaustive`) |
| **CPU Readback** | **Zero readback** via `CopyTexture` & pure-GPU Android/OpenHarmony GLES3 ASTC scratch copy (non-blocking `AsyncGPUReadback` only when raw bytes are requested) | Runs on worker threads / Unity Job System with pooled `AstcContext` |
| **GPU Requirement** | Compute Shaders + `R32G32B32A32_UInt` UAV | None (works everywhere native binaries are present) |

---

## Installation

> **Requirements**: Unity **2022.3+** and **Git LFS** (prebuilt native binaries are stored in LFS).

### Option 1: Unity Package Manager (Recommended)

In Unity, open **Window → Package Manager → `+` → Add package from git URL...**:

```text
https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git?path=/Assets/ASTC%20Encoder#v2.3.3
```

*(Omit `#v2.3.3` to track the latest `master` branch.)*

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
    // with zero CPU readback (including Android & OpenHarmony Vulkan & OpenGLES3).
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
| **OpenHarmony / HarmonyOS NEXT** (API 12+, Tuanjie 1.x) | `arm64-v8a` (NEON) & `x86_64` (SSE4.1) | Vulkan / GLES 3.2 | Prebuilt musl `.so` binaries in `Plugins/OpenHarmony/{arm64-v8a,x86_64}/` (`c++_static`, 16 KB aligned, `ProcessArchitecture` dispatch); zero-readback GPU direct copy, pure-GPU GLES3 mip-tail (`libastc-gles-mip-tail.so`), GPU timestamps (`libastc-gpu-timestamp.so`), and automatic `AstcOpenHarmonyShaderCompat` Maleoon Vulkan SPIR-V build hook; verified on **HUAWEI Mate X5 (Kirin 9000S / Maleoon 910, HarmonyOS 6.1)**; commercial devices require UDID signing via DevEco Studio or custom keystore args |
| **macOS** (11.0+) | Universal (`arm64` NEON + `x86_64` SSE4.1 + `x86_64h` AVX2) | Metal | Editor & Standalone |
| **Windows x64** | **AVX2** + **SSE4.1** (runtime auto-dispatch) | D3D11 / D3D12 | Both DLLs prebuilt in `Plugins/x64/`, static `/MT` |
| **Linux x64** | SSE4.1 (CI artifact / local build script) | Vulkan / OpenGL | Built by GitHub Actions or `.github/scripts/build-linux-astcenc.sh` |
| **WebGL / Others** | Graceful fallback (`IsCpuSupported == false`) | If Compute supported | Compiles cleanly with no native plugin required |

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

> See [docs/Benchmarks.md](docs/Benchmarks.md#2-real-device-openharmony-benchmarks-huawei-mate-x5--kirin-9000s--maleoon-910) for the full Mate X5 matrix (all 6 `6×6` LDR categories, Maleoon 910 Vulkan before/after `SPV_GOOGLE_user_type` fix speedups, `1024×1024` & `512×512` Vulkan / OpenGLES3 / CPU NEON comparison, zero-readback submission, Normal/sRGB/HDR16F, CPU decompress, and KTX disk cache).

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
- **[Multi-Platform CI & E2E Guide](docs/CI_E2E_GUIDE.md)** — Setup and execution guide for GameCI EditMode tests, 5-platform end-to-end builds, and OpenHarmony (`hdc`) E2E/acceptance runs.
- **[OpenHarmony Platform Support Plan (CN)](docs/OpenHarmony-Support-Plan-CN.md)** — Technical architecture, musl NDK cross-compilation, dual-engine macro isolation, and Kirin Maleoon GPU verification plan.
- **[Changelog](Assets/ASTC%20Encoder/CHANGELOG.md)** — Version release history for `com.aperture.astcenc`.

---

## Key Best Practices

- **Dispose Unmanaged Buffers**: Always wrap `AstcRaw` and manually created `AstcContext` instances in `using`. Static CPU entry points automatically pool native contexts (call `Encoder.ReleaseCpuContextPool()` if you need to reclaim pool memory immediately).
- **Warm Up GPU Shaders**: Call `Encoder.PreloadGpu(blockSize)` during loading screens to avoid first-frame shader hitching, and `Encoder.ReleaseGpuCache()` when idle.
- **Alpha Weighting**: Enable `useAlphaWeight: true` for transparent UI/sprites/foliage; keep it `false` (default) for channel-packed maps (ORM / MRAO / masks).
- **Desktop Non-ASTC GPUs**: On Windows D3D11/D3D12 GPUs without hardware ASTC sampling, the GPU backend still exports raw bytes / `.astc` / `.ktx`; in the Unity Editor, `CompressToTexture` automatically uses software preview fallback.
- **Y-Axis Orientation**: Both backends encode in Unity's bottom-up `Texture2D` orientation (`y = 0` at bottom) with no extra flip needed for cameras or `Graphics.Blit`.

---

## License & Acknowledgments

- Licensed under the **MIT License** — see [LICENSE.md](Assets/ASTC%20Encoder/LICENSE.md).
- CPU backend powered by [ARM-software/astc-encoder](https://github.com/ARM-software/astc-encoder) under the **Apache License 2.0** — see [Third Party Notices.md](Assets/ASTC%20Encoder/Third%20Party%20Notices.md).

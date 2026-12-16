# Runtime ASTC Encoder for Unity

**English** | [简体中文](README_CN.md)

[![Verify Shaders & Metadata](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml)
[![Unity Multi-Platform E2E](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml)
[![Build Native Plugins](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml)
![Unity 2021.3+](https://img.shields.io/badge/Unity-2021.3%2B-black?logo=unity)
![UPM v2.3.2](https://img.shields.io/badge/UPM-v2.3.2-blue)
![astc-encoder v5.7.1](https://img.shields.io/badge/astc--encoder-v5.7.1-informational)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](Assets/ASTC%20Encoder/LICENSE.md)

A production-ready **runtime ASTC texture compression package** for Unity (`com.aperture.astcenc`), combining a **real-time GPU Compute Shader encoder** and a **native CPU encoder** (ARM [astc-encoder](https://github.com/ARM-software/astc-encoder) `v5.7.1`) behind a single unified `Encoder` API.

---

## Why Runtime ASTC Encoder?

- **Cut Runtime VRAM by 75–97%**: Compress downloaded UGC, procedural textures, avatars, or `RenderTexture` captures directly into ASTC (`4x4`–`12x12`) on device instead of keeping uncompressed RGBA32 in memory.
- **Zero-Readback GPU Pipeline (incl. Android Vulkan & GLES3)**: Encode `Texture2D` (including non-readable) and `RenderTexture` directly into hardware ASTC textures via `CommandBuffer.CopyTexture` with zero CPU readback across **all 6 block sizes (`4x4`–`12x12`)**—including non-block-aligned resolutions (e.g., `1024×1024` for `5x5`/`6x6`) and full 11-level mipmap chains on Android Vulkan and OpenGLES3 (pure-GPU two-step `glCopyImageSubData` ASTC scratch transfer).
- **Unified Dual-Backend (`Auto` / `Gpu` / `Cpu`)**: Defaults to `EncodeBackend.Auto`, preferring GPU when supported and falling back seamlessly to pooled native `astc-encoder` on CPU.
- **Built for Production**: Includes a frame-budgeted priority scheduler (`AstcCompressionQueue`) with tiled strip streaming (`GpuStripHeight`), unified CPU/GPU shader & feature stripping (`ASTC_STRIP_*`), standard KTX v1 container & atomic disk cache (`AstcKtxContainer` / `AstcDiskCache`), zero-allocation raw buffer encoding (`CompressRawPixelsInto`), and an Editor Quality Inspector.

---

## CPU vs. GPU Backend

| Dimension | GPU Backend (`EncodeBackend.Gpu`) | CPU Backend (`EncodeBackend.Cpu`) |
| :--- | :--- | :--- |
| **Best For** | Real-time `RenderTexture`, virtual textures, dynamic atlases, non-readable textures | Offline-grade quality, background UGC compression, software ASTC decompression |
| **Input Requirements** | Any 2D `Texture2D` (no `isReadable` needed) or non-MSAA `RenderTexture` | Readable `Texture2D` (`isReadable == true`) or raw `NativeArray<byte>` / `byte[]` |
| **Block Sizes & Formats** | All 6 (`4x4`–`12x12`), LDR / sRGB / Normal (`GGGR`) / HDR (`CEM 7/11/14/15`); dedicated micro-kernel pipelines + fused mip atlases for `4x4`, `6x6`, `8x8` (LDR & HDR) | All 6 (`4x4`–`12x12`), 24 `GraphicsFormat`s (8/16-bit LDR, 16/32-bit HDR, Normal) |
| **Quality Range** | Real-time `Fast` → `Medium` (Dual-Plane + refit) → `Thorough` (2-Partition); 0 illegal blocks, strict tier monotonicity, Vulkan/GLES3 parity | Full ARM `astc-encoder v5.7.1` range (`Fastest` ~ `Exhaustive`) |
| **CPU Readback** | **Zero readback** via `CopyTexture` & pure-GPU Android GLES3 ASTC scratch copy (non-blocking `AsyncGPUReadback` only when raw bytes are requested) | Runs on worker threads / Unity Job System with pooled `AstcContext` |
| **GPU Requirement** | Compute Shaders + `R32G32B32A32_UInt` UAV | None (works everywhere native binaries are present) |

---

## Installation

> **Requirements**: Unity **2021.3+** and **Git LFS** (prebuilt native binaries are stored in LFS).

### Option 1: Unity Package Manager (Recommended)

In Unity, open **Window → Package Manager → `+` → Add package from git URL...**:

```text
https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git?path=/Assets/ASTC%20Encoder#v2.3.2
```

*(Omit `#v2.3.2` to track the latest `master` branch.)*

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
| **WebGL / Others** | Graceful fallback (`IsCpuSupported == false`) | If Compute supported | Compiles cleanly with no native plugin required |

---

## Performance Benchmarks

### Real-Device Mobile GPU Benchmarks (Android — Xiaomi 14 / Adreno 750)

Measured directly on **Xiaomi 14 (Snapdragon 8 Gen 3 / Adreno 750, Android 15)** using hardware GPU Timestamps (Vulkan) and `GL_EXT_disjoint_timer_query` (OpenGLES3) across a 21-asset `1024×1024` test corpus (18 LDR assets covering UI, gradients, alpha, normal maps, ORM/PBR, and natural photos + 3 HDR assets, 21 measured runs after warmup):

- **Sub-Millisecond `1024×1024` Real-Time Encoding**: `0.65–1.19 ms` (`883–1,625 MP/s`) on Vulkan and `0.88–1.49 ms` (`703–1,186 MP/s`) on OpenGLES3 at `Fast` quality.
- **Full 11-Mip Chain in 1–2 ms (Zero CPU Readback)**: GPU mipmap generation + full 11-level ASTC encoding + direct hardware texture delivery completes in `0.85–1.60 ms` (Vulkan) / `0.86–2.01 ms` (OpenGLES3) at `Fast` quality.
- **Verified Correctness & Cross-API Parity**: **0 illegal blocks**, strict tier monotonicity (`Fast ≤ Medium ≤ Thorough`), **100% zero-readback texture delivery**, and **`max |Vulkan - OpenGLES3| ≤ 0.0001 dB`**.

| Block & Format (`1024×1024`) | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured Quality (Corpus Mean) | VRAM Saved |
| :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** LDR (18 assets) | `Fast` | Full Mip `0.88–1.60 ms` | — | Full Mip `0.86–2.01 ms` | — | Full 11-mip zero-readback | -75.0% |
| **ASTC 4×4** LDR (18 assets) | `Medium` / `Thorough` | Full Mip `2.92–6.14` / `6.18–23.10 ms` | — | Full Mip `0.99–4.86` / `4.62–26.11 ms` | — | Full 11-mip zero-readback | -75.0% |
| **ASTC 4×4** HDR (3 assets) | `Fast` | `0.49–0.99 ms` | `1,059–2,119 MP/s` | `1.47–1.49 ms` | `703–714 MP/s` | 0 non-finite pixels, 0 illegal blocks | -75.0% |
| **ASTC 6×6** LDR (18 assets) | `Fast` | `0.90` / `1.19 ms` | **`1,161 MP/s`** | `0.88` / `1.46 ms` | **`1,186 MP/s`** | `45.9 dB` PSNR · `0.9806` SSIM · `0.91°` Normal | -88.8% |
| **ASTC 6×6** LDR (18 assets) | `Medium` | `2.81` / `3.12 ms` | `373 MP/s` | `2.81` / `3.38 ms` | `373 MP/s` | `48.0 dB` PSNR · `0.9868` SSIM · `0.64°` Normal | -88.8% |
| **ASTC 6×6** LDR (18 assets) | `Thorough` | `5.82` / `6.11 ms` | `180 MP/s` | `5.55` / `6.10 ms` | `189 MP/s` | `48.7 dB` PSNR · `0.9896` SSIM · `0.62°` Normal | -88.8% |
| **ASTC 6×6** HDR (3 assets) | `Fast` | `0.73` / `1.01 ms` | **`1,439 MP/s`** | `1.40` / `2.00 ms` | `751 MP/s` | `46.9 dB` mPSNR | -88.8% |
| **ASTC 6×6** HDR (3 assets) | `Medium` | `4.17` / `4.34 ms` | `252 MP/s` | `4.78` / `5.59 ms` | `219 MP/s` | `47.9 dB` mPSNR | -88.8% |
| **ASTC 6×6** HDR (3 assets) | `Thorough` | `15.14` / `15.44 ms` | `69 MP/s` | `14.93` / `15.65 ms` | `70 MP/s` | `48.5 dB` mPSNR | -88.8% |
| **ASTC 8×8** LDR (18 assets) | `Fast` | `1.19` / `1.58 ms` | `883 MP/s` | `1.38` / `1.71 ms` | `760 MP/s` | `42.5 dB` PSNR · `0.9629` SSIM · `1.70°` Normal | -93.8% |
| **ASTC 8×8** LDR (18 assets) | `Medium` | `4.87` / `5.21 ms` | `215 MP/s` | `4.81` / `5.15 ms` | `218 MP/s` | `44.0 dB` PSNR · `0.9696` SSIM · `1.26°` Normal | -93.8% |
| **ASTC 8×8** LDR (18 assets) | `Thorough` | `12.48` / `11.70 ms` | `84 MP/s` | `13.62` / `13.98 ms` | `77 MP/s` | `44.7 dB` PSNR · `0.9737` SSIM · `1.19°` Normal | -93.8% |
| **ASTC 8×8** HDR (3 assets) | `Fast` | `0.65` / `0.85 ms` | **`1,625 MP/s`** | `1.24` / `1.83 ms` | `842 MP/s` | `43.9 dB` mPSNR | -93.8% |
| **ASTC 8×8** HDR (3 assets) | `Medium` | `2.93` / `3.03 ms` | `358 MP/s` | `3.57` / `3.74 ms` | `294 MP/s` | `44.9 dB` mPSNR | -93.8% |
| **ASTC 8×8** HDR (3 assets) | `Thorough` | `13.85` / `13.98 ms` | `76 MP/s` | `15.13` / `15.30 ms` | `69 MP/s` | `45.6 dB` mPSNR | -93.8% |

**Additional Real-Device Pipeline Measurements**:
- **Frame-Budgeted Tiled Streaming (`4×4`, `GpuStripHeight = 32`)**: Per-frame GPU cost stays within **`0.18–1.30 ms` (P95)** across Fast / Medium / Thorough on both Vulkan and OpenGLES3, producing byte-identical output to untiled encoding.
- **Pure-GPU GLES3 Mip-Tail Transfer (`5×5`–`12×12`)**: Non-block-aligned 11-mip edge and tail delivery completes in **`0.08–0.20 ms`** via two-step `glCopyImageSubData` ASTC scratch copy (down from `2.24–2.62 ms` with PBO upload, **13–28× faster**).

> `6×6` and `8×8` latencies report the corpus mean of per-asset `P50` GPU timestamps; `4×4` reports the full-corpus min–max `P50` range. `6×6` LDR PSNR mean is computed over the 16 finite-PSNR assets (2 UI assets achieve lossless `∞ dB` reconstruction).

### Automated CI Benchmarks (macOS Metal & Cross-Platform CPU)

<!-- BENCHMARK_START -->
Measured automatically via GitHub Actions on **`Apple Paravirtual device` (Metal) + `Apple M1 (Virtual)` (3 cores) / Unity `2021.3.6f1`** (Release Standalone Player, warmup + multi-iteration median):

#### GPU Compute vs. CPU Encoding (`1024×1024` RGBA8)

| Block Size | Quality | GPU Median (ms) | CPU Median (ms) | GPU Speedup | GPU / CPU PSNR | VRAM Saved |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4x4** | `Fast` | 6.38 | 430.25 | **67.5×** | 48.9 / 49.0 dB | -75.0% |
| **ASTC 4x4** | `Medium` | 20.71 | 920.31 | **44.4×** | 48.7 / 50.2 dB | -75.0% |
| **ASTC 6x6** | `Fast` | 10.74 | 399.55 | **37.2×** | 34.7 / 41.7 dB | -88.8% |
| **ASTC 6x6** | `Medium` | 33.44 | 987.35 | **29.5×** | 39.4 / 43.2 dB | -88.8% |
| **ASTC 8x8** | `Fast` | 12.37 | 882.08 | **71.3×** | 43.4 / 46.0 dB | -93.8% |
| **ASTC 8x8** | `Medium` | 35.11 | 1705.45 | **48.6×** | 44.3 / 47.9 dB | -93.8% |
| **ASTC 12x12** | `Fast` | 10.86 | 677.65 | **62.4×** | 24.7 / 27.8 dB | -97.2% |
| **ASTC 12x12** | `Medium` | 20.88 | 1003.46 | **48.0×** | 25.5 / 30.1 dB | -97.2% |

#### Key Runtime Highlights

| Scenario | Median / Throughput | GC Alloc | Notes |
| :--- | :--- | ---: | :--- |
| GPU Zero-Readback `CompressToTexture` (`1024×1024 6x6 Fast`) | **2.98 ms** (352.2 MP/s) | 0.0 KB | Direct `CopyTexture`, zero CPU readback |
| Single-`CommandBuffer` GPU MipGen + Encode (`1024×1024+Mips`) | **3.84 ms** (363.6 MP/s) | 0.0 KB | Full 11-mip chain generated & encoded on GPU |
| Normal Map GGGR Encoding (`512×512 6x6 Medium`) | GPU **11.46 ms** vs CPU 568.57 ms | 0.0 KB | Mean angular error: GPU 0.27° vs CPU 0.15° |
| Zero-Alloc `CompressRawPixelsInto` (`512×512 6x6 Fast`) | **260.94 ms** (1.0 MP/s) | **5734 B** | Caller-owned `NativeArray` + `AstcContextPool` |
| KTX Disk Cache `AstcDiskCache.TryLoad` (`512×512+Mips`) | **0.87 ms** | 156.8 KB | Compress once, instant load on subsequent launches |

#### Cross-Platform Native CPU SIMD (`astc-encoder v5.7.1`, `512×512` RGBA8 `ASTC_6x6`)

| Platform / CPU | ISA | Threads | `Fast` (ms) | `Medium` (ms) | `Fast` MP/s | Decompress (ms) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| Windows AMD64 (`AMD EPYC 7763 64-Core Processor`) | `AVX2` | 4 | 52.70 | 233.61 | 4.97 | 3.16 |
| Windows AMD64 (`AMD EPYC 7763 64-Core Processor`) | `SSE4.1` | 4 | 71.97 | 241.71 | 3.64 | 2.51 |
| Darwin arm64 (`Apple M1 (Virtual)`) | `ARM64_NEON` | 3 | 67.29 | 211.06 | 3.90 | 2.99 |
| Linux x86_64 (`AMD EPYC 7763 64-Core Processor`) | `SSE4.1` | 4 | 50.51 | 197.62 | 5.19 | 2.17 |

> Provenance: Commit `44492de` · 2026-12-01 · [Full Benchmark Matrix & Regression Baseline (docs/Benchmarks.md)](docs/Benchmarks.md) · [Actions Run](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/runs/46594790776)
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
- **[Optimization Retrospective (CN)](docs/Runtime-ASTC-Optimization-Retrospective-CN.md)** — Engineering deep dive into GPU ASTC compression, mobile register/occupancy tuning, and measurement methodology.
- **[Multi-Platform CI & E2E Guide](docs/CI_E2E_GUIDE.md)** — Setup and execution guide for GameCI EditMode tests and 5-platform end-to-end builds.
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

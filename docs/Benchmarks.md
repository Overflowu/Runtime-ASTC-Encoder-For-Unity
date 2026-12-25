# Runtime ASTC Encoder — Real-Device Performance Benchmarks

> **Benchmark Policy**: All published performance and quality benchmarks are measured exclusively on **physical hardware devices**. Virtualized CI runner measurements have been removed and are no longer used as performance baselines.

- **Test Device**: Xiaomi 14 (`Xiaomi 23127PN0CC`, Snapdragon 8 Gen 3 / Adreno 750, Android 15)
- **Graphics APIs**: Vulkan & OpenGLES 3.2
- **Measurement Protocol**: Hardware GPU Timestamps (Vulkan) and `GL_EXT_disjoint_timer_query` (OpenGLES3) across the frozen 21-asset `1024×1024` standard corpus (18 LDR + 3 HDR), 21 measured runs per case after warmup, audited via `astcenc v5.7.1` software decode — see [ASTC_GPU_Quality_Performance_Standard.md](benchmarks/ASTC_GPU_Quality_Performance_Standard.md).
- **Verified Invariants (All 6 Square Block Sizes `4×4`–`12×12`)**:
  - **0 illegal blocks** and **0 non-finite HDR RGB values** across all cases and APIs
  - **100% zero-readback texture delivery** (`owned_delivery_verified = true`, including full 11-level mip chains and non-block-aligned resolutions)
  - **Strict quality tier monotonicity** (`Fast ≤ Medium ≤ Thorough`) and **strict cross-block bitrate monotonicity** (`4×4 > 5×5 > 6×6 > 8×8 > 10×10 > 12×12`)
  - **Cross-API parity**: `max |Vulkan - OpenGLES3| < 0.005 dB` (`≤ 0.0002 dB` on `4×4`, `6×6`, `8×8`, `12×12`; `0.0004 dB` on `5×5`; `0.0044 dB` on `10×10`)

---

## 1. Real-Device Mobile GPU — LDR (`1024×1024` RGBA8, 18-Asset Corpus)

| Block Size | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured Quality (Corpus Mean) | VRAM Saved (vs RGBA8) |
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

> All latencies report the corpus mean of per-asset `P50` GPU timestamps across all 6 block sizes (`4×4`–`12×12`). `4×4`, `5×5`, and `6×6` LDR PSNR means are computed over the 16 finite-PSNR assets (2 UI assets achieve lossless `∞ dB` reconstruction).

---

## 2. Real-Device Mobile GPU — HDR (`1024×1024` RGBA16F, 3-Asset Corpus)

| Block Size | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured HDR mPSNR | VRAM Saved (vs RGBA16F) |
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

---

## 3. Additional Real-Device Pipeline Measurements

- **Frame-Budgeted Tiled Streaming (`4×4`, `GpuStripHeight = 32`)**: Per-frame GPU cost stays within **`0.18–1.30 ms` (P95)** across `Fast` / `Medium` / `Thorough` on both Vulkan and OpenGLES3, producing byte-identical output to untiled encoding.
- **Pure-GPU GLES3 Mip-Tail & Edge Transfer (`5×5`–`12×12`)**: Two-step `glCopyImageSubData` ASTC scratch copy reduces 11-mip non-block-aligned transfer latency from `2.24–2.62 ms` (PBO upload) down to **`0.08–0.20 ms`** (**13–28× faster**).

---

## 4. Running Benchmarks on Your Own Hardware

- **Unity Editor**: **Window → ASTC Encoder → Run Performance Benchmark Suite** (exports JSON / CSV / Markdown to `Logs/AstcBenchmarks/`).
- **Unity Test Runner**: EditMode `[Category("Performance")]` (`AstcPerformanceBenchmarks`).
- **Standalone / Mobile Device Player**: Launch a built Player with `-astc-benchmark -astc-bench-out report.json`.
- **Stage-by-Stage Engineering Summary**: See [docs/GPU-Compressed-Texture-Optimization-CN.md](GPU-Compressed-Texture-Optimization-CN.md).

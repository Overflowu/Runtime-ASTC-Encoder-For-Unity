# Runtime ASTC Encoder — Real-Device Performance Benchmarks

> **Benchmark Policy**: All published performance and quality benchmarks are measured exclusively on **physical hardware devices**. Virtualized CI runner measurements have been removed and are no longer used as performance baselines.

- **Android Test Device**: Xiaomi 14 (`Xiaomi 23127PN0CC`, Snapdragon 8 Gen 3 / Adreno 750, Android 15 — Vulkan & OpenGLES 3.2)
- **OpenHarmony Test Device**: HUAWEI Mate X5 (`ALT-AL10`, Kirin 9000S / Maleoon 910, HarmonyOS 6.1 / OpenHarmony API 24 — Vulkan 1.1 & OpenGLES 3.2)
- **Measurement Protocol**: Hardware GPU Timestamps (Vulkan `VkQueryPool`) and `GL_EXT_disjoint_timer_query` (OpenGLES3) across the frozen 21-asset `1024×1024` standard corpus (18 LDR + 3 HDR), 21 measured runs per case after warmup, audited via `astcenc v5.7.1` software decode — see [ASTC_GPU_Quality_Performance_Standard.md](benchmarks/ASTC_GPU_Quality_Performance_Standard.md).
- **Verified Invariants (All 6 Square Block Sizes `4×4`–`12×12`)**:
  - **0 illegal blocks** and **0 non-finite HDR RGB values** across all cases and APIs
  - **100% zero-readback texture delivery** (`owned_delivery_verified = true`, including full 11-level mip chains and non-block-aligned resolutions)
  - **Strict quality tier monotonicity** (`Fast ≤ Medium ≤ Thorough`) and **strict cross-block bitrate monotonicity** (`4×4 > 5×5 > 6×6 > 8×8 > 10×10 > 12×12`)
  - **Cross-API parity (Xiaomi 14)**: `max |Vulkan - OpenGLES3| < 0.005 dB` (`≤ 0.0002 dB` on `4×4`, `6×6`, `8×8`, `12×12`; `0.0004 dB` on `5×5`; `0.0044 dB` on `10×10`)

---

## 1. Real-Device Android Mobile GPU — LDR (Xiaomi 14, `1024×1024` RGBA8, 18-Asset Corpus)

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

## 2. Real-Device Android Mobile GPU — HDR (Xiaomi 14, `1024×1024` RGBA16F, 3-Asset Corpus)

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

## 3. Additional Real-Device Android Pipeline Measurements

- **Frame-Budgeted Tiled Streaming (`4×4`, `GpuStripHeight = 32`)**: Per-frame GPU cost stays within **`0.18–1.30 ms` (P95)** across `Fast` / `Medium` / `Thorough` on both Vulkan and OpenGLES3, producing byte-identical output to untiled encoding.
- **Pure-GPU GLES3 Mip-Tail & Edge Transfer (`5×5`–`12×12`)**: Two-step `glCopyImageSubData` ASTC scratch copy reduces 11-mip non-block-aligned transfer latency from `2.24–2.62 ms` (PBO upload) down to **`0.08–0.20 ms`** (**13–28× faster**).

---

## 4. Real-Device OpenHarmony Benchmarks (HUAWEI Mate X5 — Kirin 9000S / Maleoon 910)

### Test Environment & Provenance

- **Device**: HUAWEI Mate X5 (`ALT-AL10`)
- **SoC / CPU**: Kirin 9000S (12-core ARM64 NEON, musl `libastcenc-neon-shared.so`)
- **GPU & APIs**: HUAWEI Maleoon 910 — `Vulkan 1.1.0 [0xfb44e92f]` & `OpenGLES3` (`libastc-gles-mip-tail.so`, `libastc-gpu-timestamp.so`)
- **OS**: HarmonyOS `6.1.0.135` (`OpenHarmony-6.1.1.120 / API-24`)
- **Engine & Build**: Tuanjie `1.6.3` (`2022.3.61t4`), Release IL2CPP `arm64-v8a`, commit `2bada2e` (`2026-12-25`)
- **Verification Status**: `80/80` standalone benchmark cases + `78/78` strict hardware-sampled mip validations (`maxDiff ≤ 1`) **PASSED** on both Vulkan and OpenGLES3 (`0 SPV01` errors, `0` GPU resets, `0` illegal blocks, `0` non-finite HDR values, `MaxArmByteDifference = 0`, `RejectedSamples = 0`).

### 4.1 Vulkan Hardware GPU Timestamps (`1024×1024`, `libastc-gpu-timestamp.so`, Zero Readback)

Measured using `VkQueryPool` hardware GPU timestamps (`TimingBoundary = public-direct-encode-and-texture-copy`, 5 warmups + 21 measured runs) on real corpus textures, audited offline via ARM `astcenc v5.7.1` (`-medium` reference):

| Block Size | Asset | Format | `Fast` P50 (ms) | `Fast` MP/s | `Medium` P50 (ms) | `Thorough` P50 (ms) | Measured Quality (`Fast` / `Med` / `Tho`) | `Δ vs ARM -medium` (`Fast` / `Med` / `Tho`) | CPU `-medium` 4T (ms) | `Fast` GPU Speedup |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- | :--- | ---: | ---: |
| **ASTC 4×4** | `hdr-lightmap` | `RGBA16F` | **1.49** | `704.2` | 9.95 | 39.19 | `68.58` / `69.00` / `69.21 dB` mPSNR | `+1.39` / `+1.81` / `+2.02 dB` | 765.9 | **514.4×** |
| **ASTC 6×6** | `hdr-lightmap` | `RGBA16F` | **1.14** | **`922.7`** | 6.73 | 19.76 | `67.30` / `68.60` / `69.04 dB` mPSNR | `+0.44` / `+1.74` / `+2.19 dB` | 655.8 | **577.1×** |
| **ASTC 6×6** | `gradient-sky` | `RGBA8 sRGB` | **1.56** | `670.2` | 4.23 | 4.46 | `60.74` / `60.42` / `60.42 dB` · `0.9993` SSIM | `+7.02` / `+6.71` / `+6.71 dB` | 736.1 | **470.5×** |
| **ASTC 6×6** | `orm-plates` | `RGBA8 UNorm` | **2.28** | `459.5` | 6.50 | 8.10 | `50.60` / `51.45` / `52.92 dB` · `0.9979` SSIM | `+0.55` / `+1.40` / `+2.86 dB` | 798.2 | **349.8×** |
| **ASTC 6×6** | `natural-wood` | `RGBA8 sRGB` | **2.46** | `426.9` | 9.31 | 19.65 | `27.49` / `29.39` / `31.48 dB` · `0.9653` SSIM | `-6.20` / `-4.30` / `-2.21 dB` | 950.9 | **387.1×** |
| **ASTC 6×6** | `ui-icons` | `RGBA8 sRGB` | **2.47** | `425.0` | 3.35 | 4.59 | **`∞`** / **`∞`** / **`∞ dB`** (`SSIM 1.0000`) | Lossless (`+∞ dB`) | 146.9 | **59.5×** |
| **ASTC 6×6** | `normal-organic` | `RGBA8 UNorm` | **2.73** | `383.8` | 7.36 | 8.15 | `0.46°` / `0.44°` / `0.42°` (`48.9–50.7 dB`) | `+2.19` / `+2.92` / `+3.96 dB` | 1,723.4 | **630.9×** |
| **ASTC 6×6** | `alpha-leaves` | `RGBA8 sRGB` | **3.61** | `290.7` | 8.58 | 17.78 | `42.00` / `44.44` / `45.05 dB` · `0.9932` SSIM | `-4.07` / `-1.62` / `-1.01 dB` | 742.7 | **205.9×** |
| **ASTC 8×8** | `hdr-lightmap` | `RGBA16F` | **0.72** | **`1,454.7`** | 4.48 | 18.29 | `65.42` / `67.44` / `67.96 dB` mPSNR | `+0.55` / `+2.57` / `+3.09 dB` | — | — |
| **ASTC 8×8** | `natural-wood` | `RGBA8 sRGB` | **3.17** | `330.4` | 20.64 | 64.40 | `24.07` / `25.23` / `26.76 dB` · `0.9121` SSIM | `-4.95` / `-3.79` / `-2.26 dB` | — | — |
| **ASTC 8×8** | `normal-organic` | `RGBA8 UNorm` | **4.78** | `219.5` | 13.62 | 16.70 | `1.38°` / `1.04°` / `0.99°` (`40.4–43.7 dB`) | `-1.62` / `+0.93` / `+1.65 dB` | — | — |
| **ASTC 12×12** | `hdr-lightmap` | `RGBA16F` | **0.49** | **`2,126.0`** | 3.39 | 27.01 | `64.47` / `65.72` / `66.23 dB` mPSNR | `+1.48` / `+2.73` / `+3.24 dB` | — | — |
| **ASTC 12×12** | `natural-wood` | `RGBA8 sRGB` | **3.09** | `339.7` | 15.28 | 42.41 | `20.86` / `21.82` / `22.87 dB` · `0.8197` SSIM | `-3.26` / `-2.30` / `-1.24 dB` | — | — |
| **ASTC 12×12** | `normal-organic` | `RGBA8 UNorm` | **5.63** | `186.3` | 12.16 | 15.24 | `1.60°` / `1.48°` / `1.41°` (`39.4–40.8 dB`) | `+3.49` / `+4.21` / `+4.81 dB` | — | — |

> All 42 measured GPU outputs above passed ARM `astcenc` decode verification with **0 illegal blocks**, **0 non-finite HDR values**, and **`MaxArmByteDifference = 0`** across repeated runs. Across the 6 `6×6` LDR categories, `Fast` averages **`2.52 ms` (`416 MP/s`)**, `Medium` averages `6.55 ms`, and `Thorough` averages `10.45 ms`.

### 4.2 Maleoon 910 Vulkan `SPV_GOOGLE_user_type` Fix Impact (`AstcOpenHarmonyShaderCompat`)

Maleoon 910's Vulkan compiler (`Vulkan 1.1.0 [0xfb44e92f]`) rejects SPIR-V modules declaring `SPV_GOOGLE_user_type` emitted by DXC (`#pragma use_dxc`), previously forcing specialized HDR/block shaders to fall back to generic legacy kernels. `AstcOpenHarmonyShaderCompat` automatically disables `#pragma use_dxc` during OpenHarmony Vulkan builds and restores files on completion, activating all 51 specialized compute shaders (`0 SPV01` errors / `0` GPU resets):

| Block / Asset (`1024×1024` HDR) | Quality | Pre-Fix Fallback P50 (ms) | Post-Fix `2bada2e` P50 (ms) | Latency Speedup | Pre-Fix mPSNR (dB) | Post-Fix mPSNR (dB) | Quality Gain |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4×4** (`hdr-lightmap`) | `Fast` | 7.834 | **1.489** | **5.26×** | — | **68.58** (`+1.39` vs ARM) | Specialized HDR4 |
| **ASTC 4×4** (`hdr-lightmap`) | `Medium` | 46.726 | **9.953** | **4.69×** | — | **69.00** (`+1.81` vs ARM) | Specialized HDR4 |
| **ASTC 4×4** (`hdr-lightmap`) | `Thorough` | 91.214 | **39.192** | **2.33×** | — | **69.21** (`+2.02` vs ARM) | Specialized HDR4 |
| **ASTC 6×6** (`hdr-lightmap`) | `Fast` | 12.763 | **1.136** | **11.23×** | 57.09 | **67.30** (`+0.44` vs ARM) | **`+10.21 dB`** |
| **ASTC 6×6** (`hdr-lightmap`) | `Medium` | 100.761 | **6.730** | **14.97×** | 63.99 | **68.60** (`+1.74` vs ARM) | **`+4.61 dB`** |
| **ASTC 6×6** (`hdr-lightmap`) | `Thorough` | 238.699 | **19.757** | **12.08×** | 63.98 | **69.04** (`+2.19` vs ARM) | **`+5.07 dB`** |

### 4.3 Standalone Player End-to-End Matrix (Vulkan vs. OpenGLES3 vs. Kirin 9000S CPU NEON)

Measured via `AstcPlayerBenchmarkRunner` (synchronous `Compress` returning raw ASTC bytes, including GPU readback on GPU rows, on the procedural RGBA8 benchmark texture):

#### `1024×1024` RGBA8 (`Compress` End-to-End, Including Readback)

| Block Size | Quality | Vulkan Median (ms) | Vulkan MP/s | GLES3 Median (ms) | CPU NEON Median (ms) | Vulkan vs. CPU | RGB PSNR (VK / CPU) | VRAM Saved |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4×4** | `Fast` | **5.63** | 186.3 | 7.60 | 549.8 | **97.7×** | 47.02 / 48.95 dB | -75.0% |
| **ASTC 4×4** | `Medium` | **20.38** | 51.5 | 31.46 | 1,028.5 | **50.5×** | 47.46 / 50.24 dB | -75.0% |
| **ASTC 5×5** | `Fast` | **7.28** | 144.1 | 15.44 | 683.6 | **93.9×** | 40.83 / 43.25 dB | -84.0% |
| **ASTC 5×5** | `Medium` | **29.91** | 35.1 | 33.44 | 1,321.5 | **44.2×** | 42.93 / 44.47 dB | -84.0% |
| **ASTC 6×6** | `Fast` | **4.96** | 211.5 | 6.12 | 650.6 | **131.3×** | 29.10 / 41.75 dB | -88.8% |
| **ASTC 6×6** | `Medium` | **17.71** | 59.2 | 27.42 | 1,511.1 | **85.3×** | 40.68 / 43.23 dB | -88.8% |
| **ASTC 8×8** | `Fast` | **5.64** | 186.1 | 1.57\* | 1,299.4 | **230.6×** | 39.78 / 45.99 dB | -93.8% |
| **ASTC 8×8** | `Medium` | **15.59** | 67.3 | 22.48\* | 2,640.1 | **169.3×** | 36.83 / 47.93 dB | -93.8% |
| **ASTC 10×10** | `Fast` | **6.53** | 160.5 | 5.60 | 939.6 | **143.8×** | 25.44 / 29.33 dB | -96.0% |
| **ASTC 10×10** | `Medium` | **18.04** | 58.1 | 18.20 | 1,424.1 | **78.9×** | 24.71 / 30.51 dB | -96.0% |
| **ASTC 12×12** | `Fast` | **4.52** | 231.9 | 4.22 | 971.6 | **214.9×** | 24.13 / 27.78 dB | -97.2% |
| **ASTC 12×12** | `Medium` | **15.37** | 68.2 | 21.24 | 1,436.5 | **93.5×** | 23.32 / 30.08 dB | -97.2% |

#### `512×512` RGBA8 (`Fast` / `Medium` / `Thorough`)

| Block Size | Vulkan `Fast` / `Med` / `Tho` (ms) | GLES3 `Fast` / `Med` / `Tho` (ms) | CPU NEON `Fast` / `Med` / `Tho` (ms) | Vulkan Speedup (`Fast` / `Med` / `Tho`) |
| :--- | ---: | ---: | ---: | ---: |
| **ASTC 4×4** | **1.43** / **5.69** / **13.65** | 2.44 / 7.84 / 23.91 | 187.2 / 369.1 / 765.8 | **131.0×** / **64.9×** / **56.1×** |
| **ASTC 5×5** | **4.32** / **21.44** / **51.98** | 6.57 / 26.20 / 68.21 | 214.2 / 420.2 / 904.0 | **49.6×** / **19.6×** / **17.4×** |
| **ASTC 6×6** | **1.76** / **11.68** / **19.74** | 1.96 / 9.55 / 19.20 | 209.0 / 508.3 / 999.1 | **119.0×** / **43.5×** / **50.6×** |
| **ASTC 8×8** | **3.26** / **7.58** / **16.67** | 0.64\* / 7.19\* / 39.22\* | 353.4 / 740.4 / 1,432.0 | **108.3×** / **97.6×** / **85.9×** |
| **ASTC 10×10** | **4.14** / **10.39** / **25.65** | 3.48 / 6.44 / 24.93 | 319.9 / 559.7 / 1,115.2 | **77.2×** / **53.9×** / **43.5×** |
| **ASTC 12×12** | **2.94** / **9.88** / **24.88** | 2.65 / 8.10 / 28.04 | 342.0 / 549.3 / 1,177.6 | **116.2×** / **55.6×** / **47.3×** |

> \* `matex5-gles3-bench.json` was captured immediately before `TryDispatchEightLdr` / `TryDispatchSixHdr` parity was added to `AstcGpuBackend.cs`, so the `8×8` and `HDR16F 6×6` GLES3 cells reflect the pre-dispatch-parity path; `4×4`, `5×5`, `6×6` LDR, `10×10`, and `12×12` match Vulkan RGB PSNR to `0.00 dB`.

### 4.4 Zero-Readback DirectCopy, MipGen & Feature Benchmarks (Mate X5)

| Scenario | Vulkan Median (ms) | GLES3 Median (ms) | Vulkan GC Alloc | Notes |
| :--- | ---: | ---: | ---: | :--- |
| `GPU_ZeroReadback_1024_4x4_Fast` | **0.83** (`1,262 MP/s`) | 1.42 (`740 MP/s`) | **0.0 KB** | Direct `CopyTexture` (main-thread GPU submission) |
| `GPU_ZeroReadback_MipGen_1024_4x4_Fast` | **0.92** (`1,524 MP/s`) | 4.12 (`340 MP/s`) | **0.0 KB** | Full 11-mip GPU MipGen + direct copy (submission) |
| `GPU_ZeroReadback_1024_5x5_Fast` | **0.60** (`1,737 MP/s`) | 0.70 (`1,496 MP/s`) | **0.0 KB** | Direct `CopyTexture` (submission) |
| `GPU_ZeroReadback_MipGen_1024_5x5_Fast` | **0.73** (`1,926 MP/s`) | 6.32 (`221 MP/s`) | **0.0 KB** | Full 11-mip GPU MipGen + GLES3 `libastc-gles-mip-tail.so` |
| `GPU_ZeroReadback_1024_6x6_Fast` | **0.53** (`1,993 MP/s`) | 2.04 (`513 MP/s`) | **0.0 KB** | Direct `CopyTexture` (submission) |
| `GPU_ZeroReadback_MipGen_1024_6x6_Fast` | **0.56** (`2,479 MP/s`) | 7.61 (`184 MP/s`) | **0.0 KB** | Full 11-mip GPU MipGen + GLES3 `libastc-gles-mip-tail.so` |
| `GPU_ZeroReadback_1024_8x8_Fast` | **0.30** (`3,520 MP/s`) | 0.83 (`1,257 MP/s`) | **0.0 KB** | Direct `CopyTexture` (submission) |
| `GPU_ZeroReadback_MipGen_1024_8x8_Fast` | **0.56** (`2,511 MP/s`) | 3.25 (`431 MP/s`) | **0.0 KB** | Full 11-mip GPU MipGen + direct copy (submission) |
| `GPU_ZeroReadback_1024_10x10_Fast` | **0.43** (`2,461 MP/s`) | 1.14 (`923 MP/s`) | **0.0 KB** | Direct `CopyTexture` (submission) |
| `GPU_ZeroReadback_MipGen_1024_10x10_Fast` | **0.57** (`2,443 MP/s`) | 2.63 (`532 MP/s`) | **0.0 KB** | Full 11-mip GPU MipGen + GLES3 `libastc-gles-mip-tail.so` |
| `GPU_ZeroReadback_1024_12x12_Fast` | **0.39** (`2,703 MP/s`) | 0.94 (`1,112 MP/s`) | **0.0 KB** | Direct `CopyTexture` (submission) |
| `GPU_ZeroReadback_MipGen_1024_12x12_Fast` | **0.58** (`2,394 MP/s`) | 2.41 (`579 MP/s`) | **0.0 KB** | Full 11-mip GPU MipGen + GLES3 `libastc-gles-mip-tail.so` |
| `GPU_Normal_512_6x6_Medium` vs. CPU | **5.84** (CPU `687.39`) | **4.55** (CPU `688.13`) | **0.0 KB** | **117.7×** VK / **151.2×** GLES3; mean angular err `0.24°` (CPU `0.15°`) |
| `GPU_sRGB_512_6x6_Fast` | **2.79** (`93.8 MP/s`) | 3.11 (`84.3 MP/s`) | **0.0 KB** | sRGB RGBA8 end-to-end |
| `GPU_HDR16F_512_6x6_Fast` | **1.56** (`167.5 MP/s`) | 6.72\* (`39.0 MP/s`) | **0.0 KB** | `RGBA16F` HDR end-to-end (**4.96×** faster on VK post-fix vs. `7.77 ms`) |
| `CPU_CompressRawPixelsInto_512_6x6_Fast` | 417.16 | 417.62 | 4.8 KB | Kirin 9000S NEON pooled `AstcContextPool` + caller `NativeArray` |
| `CPU_Decompress_512_6x6_4T` | **3.66** (`71.7 MP/s`) | 3.88 (`67.6 MP/s`) | 208.8 KB | Kirin 9000S NEON software ASTC decode (4 threads) |
| `DiskCache_TryLoad_512_6x6_FullMips` | **1.66** (`210.2 MP/s`) | **1.37** (`255.2 MP/s`) | 187.2 KB | Instant KTX v1 disk cache load + GPU texture upload |

---

## 5. Running Benchmarks on Your Own Hardware

- **Unity Editor**: **Window → ASTC Encoder → Run Performance Benchmark Suite** (exports JSON / CSV / Markdown to `Logs/AstcBenchmarks/`).
- **Unity Test Runner**: EditMode `[Category("Performance")]` (`AstcPerformanceBenchmarks`).
- **Standalone / Mobile Device Player**: Launch a built Player with `-astc-benchmark -astc-bench-out report.json` (or run `.github/scripts/run-openharmony-e2e.ps1` / `.github/scripts/run-openharmony-standard.ps1` on OpenHarmony devices via `hdc`).
- **Stage-by-Stage Engineering Summary**: See [docs/GPU-Compressed-Texture-Optimization-CN.md](GPU-Compressed-Texture-Optimization-CN.md).

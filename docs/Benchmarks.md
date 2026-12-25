# Runtime ASTC Encoder — Performance Benchmarks & Regression Baseline

This document aggregates hardware-verified real-device mobile benchmarks (**Android** and **OpenHarmony / HarmonyOS NEXT**) alongside the automated CI regression baseline.

---

## 1. Real-Device Android Benchmarks (Xiaomi 14 — Snapdragon 8 Gen 3 / Adreno 750)

Measured directly on **Xiaomi 14 (Snapdragon 8 Gen 3 / Adreno 750, Android 15)** using hardware GPU Timestamps (Vulkan) and `GL_EXT_disjoint_timer_query` (OpenGLES3) across the full 21-asset `1024×1024` standard corpus (18 LDR + 3 HDR, 21 measured runs after warmup; see [ASTC_GPU_Quality_Performance_Standard.md](benchmarks/ASTC_GPU_Quality_Performance_Standard.md) and [GPU-Compressed-Texture-Optimization-CN.md](GPU-Compressed-Texture-Optimization-CN.md)):

- **0 illegal blocks**, **0 non-finite HDR values**, strict tier & bitrate monotonicity (`Fast ≤ Medium ≤ Thorough`, `4×4 > 5×5 > 6×6 > 8×8 > 10×10 > 12×12`), **100% zero-readback delivery**, and **`max |Vulkan - OpenGLES3| < 0.005 dB`**.
- **Tiled Streaming (`4×4`, `GpuStripHeight = 32`)**: `0.18–1.30 ms` (P95) per frame on both Vulkan & OpenGLES3, byte-identical to untiled encoding.
- **Pure-GPU GLES3 Mip-Tail Transfer (`libastc-gles-mip-tail.so`, `5×5`–`12×12`)**: `0.08–0.20 ms` across all 11 mip levels (**13–28× faster** than PBO upload `2.24–2.62 ms`).

| Block Size | Mode | Quality | Vulkan `Mip 0` / Full Mip | Vulkan Throughput | GLES3 `Mip 0` / Full Mip | GLES3 Throughput | Measured Quality (Corpus Mean) | VRAM Saved |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** | LDR | `Fast` / `Med` / `Tho` | Full Mip `0.88–1.60` / `2.92–6.14` / `6.18–23.10 ms` | — | Full Mip `0.86–2.01` / `0.99–4.86` / `4.62–26.11 ms` | — | Full 11-mip zero-readback | -75.0% |
| **ASTC 4×4** | HDR | `Fast` | `0.49–0.99 ms` | **`1,059–2,119 MP/s`** | `1.47–1.49 ms` | `703–714 MP/s` | 0 non-finite / 0 illegal | -87.5% |
| **ASTC 5×5** | LDR | `Fast` / `Med` / `Tho` | `0.89` / `2.63` / `7.55 ms` (Full `1.16` / `2.90` / `7.84 ms`) | **`1,172`** / `399` / `139 MP/s` | `0.94` / `2.69` / `8.20 ms` (Full `1.49` / `3.24` / `8.76 ms`) | **`1,111`** / `390` / `128 MP/s` | `48.3` / `51.5` / `52.0 dB` PSNR · `0.74°` / `0.55°` / `0.52°` Normal | -84.0% |
| **ASTC 5×5** | HDR | `Fast` / `Med` / `Tho` | `0.69` / `3.66` / `11.88 ms` (Full `0.96` / `3.73` / `12.02 ms`) | **`1,513`** / `287` / `88 MP/s` | `1.34` / `4.13` / `13.20 ms` (Full `2.03` / `4.83` / `13.72 ms`) | `785` / `254` / `79 MP/s` | `49.3` / `50.3` / `51.1 dB` mPSNR | -92.0% |
| **ASTC 6×6** | LDR | `Fast` / `Med` / `Tho` | `0.90` / `2.81` / `5.82 ms` (Full `1.19` / `3.12` / `6.11 ms`) | **`1,161`** / `373` / `180 MP/s` | `0.88` / `2.81` / `5.55 ms` (Full `1.46` / `3.38` / `6.10 ms`) | **`1,186`** / `373` / `189 MP/s` | `45.9` / `48.0` / `48.7 dB` PSNR · `0.91°` / `0.64°` / `0.62°` Normal | -88.8% |
| **ASTC 6×6** | HDR | `Fast` / `Med` / `Tho` | `0.73` / `4.17` / `15.14 ms` (Full `1.01` / `4.34` / `15.44 ms`) | **`1,439`** / `252` / `69 MP/s` | `1.40` / `4.78` / `14.93 ms` (Full `2.00` / `5.59` / `15.65 ms`) | `751` / `219` / `70 MP/s` | `46.9` / `47.9` / `48.5 dB` mPSNR | -94.4% |
| **ASTC 8×8** | LDR | `Fast` / `Med` / `Tho` | `1.19` / `4.87` / `12.48 ms` (Full `1.58` / `5.21` / `11.70 ms`) | `883` / `215` / `84 MP/s` | `1.38` / `4.81` / `13.62 ms` (Full `1.71` / `5.15` / `13.98 ms`) | `760` / `218` / `77 MP/s` | `42.5` / `44.0` / `44.7 dB` PSNR · `1.70°` / `1.26°` / `1.19°` Normal | -93.8% |
| **ASTC 8×8** | HDR | `Fast` / `Med` / `Tho` | `0.65` / `2.93` / `13.85 ms` (Full `0.85` / `3.03` / `13.98 ms`) | **`1,625`** / `358` / `76 MP/s` | `1.24` / `3.57` / `15.13 ms` (Full `1.83` / `3.74` / `15.30 ms`) | `842` / `294` / `69 MP/s` | `43.9` / `44.9` / `45.6 dB` mPSNR | -96.9% |
| **ASTC 10×10** | LDR | `Fast` / `Med` / `Tho` | `1.00` / `3.31` / `9.30 ms` (Full `1.34` / `3.64` / `9.64 ms`) | **`1,046`** / `316` / `113 MP/s` | `1.01` / `3.20` / `10.85 ms` (Full `1.54` / `3.74` / `11.52 ms`) | **`1,043`** / `328` / `97 MP/s` | `36.0` / `37.9` / `38.5 dB` PSNR · `2.04°` / `1.68°` / `1.65°` Normal | -96.0% |
| **ASTC 10×10** | HDR | `Fast` / `Med` / `Tho` | `0.55` / `2.42` / `12.78 ms` (Full `0.65` / `2.55` / `12.84 ms`) | **`1,917`** / `433` / `82 MP/s` | `1.22` / `3.25` / `14.71 ms` (Full `1.58` / `3.61` / `15.04 ms`) | `857` / `322` / `71 MP/s` | `42.8` / `43.1` / `43.8 dB` mPSNR | -98.0% |
| **ASTC 12×12** | LDR | `Fast` / `Med` / `Tho` | `0.93` / `3.21` / `9.56 ms` (Full `1.26` / `3.53` / `9.92 ms`) | **`1,122`** / `326` / `110 MP/s` | `0.84` / `3.28` / `10.65 ms` (Full `1.37` / `3.79` / `11.14 ms`) | **`1,241`** / `319` / `98 MP/s` | `34.2` / `36.1` / `36.7 dB` PSNR · `2.31°` / `2.07°` / `2.03°` Normal | -97.2% |
| **ASTC 12×12** | HDR | `Fast` / `Med` / `Tho` | `0.49` / `3.02` / `15.60 ms` (Full `0.61` / `3.03` / `15.52 ms`) | **`2,130`** / `347` / `67 MP/s` | `0.96` / `3.54` / `15.39 ms` (Full `1.46` / `4.00` / `15.78 ms`) | **`1,089`** / `297` / `68 MP/s` | `41.3` / `42.4` / `42.7 dB` mPSNR | -98.6% |

---

## 2. Real-Device OpenHarmony Benchmarks (HUAWEI Mate X5 — Kirin 9000S / Maleoon 910)

### Test Environment & Provenance

- **Device**: HUAWEI Mate X5 (`ALT-AL10`)
- **SoC / CPU**: Kirin 9000S (12-core ARM64 NEON, musl `libastcenc-neon-shared.so`)
- **GPU & APIs**: HUAWEI Maleoon 910 — `Vulkan 1.1.0 [0xfb44e92f]` & `OpenGLES3` (`libastc-gles-mip-tail.so`, `libastc-gpu-timestamp.so`)
- **OS**: HarmonyOS `6.1.0.135` (`OpenHarmony-6.1.1.120 / API-24`)
- **Engine & Build**: Tuanjie `1.6.3` (`2022.3.61t4`), Release IL2CPP `arm64-v8a`, commit `2bada2e` (`2026-12-25`)
- **Verification Status**: `80/80` standalone benchmark cases + `78/78` strict hardware-sampled mip validations (`maxDiff ≤ 1`) **PASSED** on both Vulkan and OpenGLES3 (`0 SPV01` errors, `0` GPU resets, `0` illegal blocks, `0` non-finite HDR values, `MaxArmByteDifference = 0`, `RejectedSamples = 0`).

### 2.1 Vulkan Hardware GPU Timestamps (`1024×1024`, `libastc-gpu-timestamp.so`, Zero Readback)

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

### 2.2 Maleoon 910 Vulkan `SPV_GOOGLE_user_type` Fix Impact (`AstcOpenHarmonyShaderCompat`)

Maleoon 910's Vulkan compiler (`Vulkan 1.1.0 [0xfb44e92f]`) rejects SPIR-V modules declaring `SPV_GOOGLE_user_type` emitted by DXC (`#pragma use_dxc`), previously forcing specialized HDR/block shaders to fall back to generic legacy kernels. `AstcOpenHarmonyShaderCompat` automatically disables `#pragma use_dxc` during OpenHarmony Vulkan builds and restores files on completion, activating all 51 specialized compute shaders (`0 SPV01` errors / `0` GPU resets):

| Block / Asset (`1024×1024` HDR) | Quality | Pre-Fix Fallback P50 (ms) | Post-Fix `2bada2e` P50 (ms) | Latency Speedup | Pre-Fix mPSNR (dB) | Post-Fix mPSNR (dB) | Quality Gain |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4×4** (`hdr-lightmap`) | `Fast` | 7.834 | **1.489** | **5.26×** | — | **68.58** (`+1.39` vs ARM) | Specialized HDR4 |
| **ASTC 4×4** (`hdr-lightmap`) | `Medium` | 46.726 | **9.953** | **4.69×** | — | **69.00** (`+1.81` vs ARM) | Specialized HDR4 |
| **ASTC 4×4** (`hdr-lightmap`) | `Thorough` | 91.214 | **39.192** | **2.33×** | — | **69.21** (`+2.02` vs ARM) | Specialized HDR4 |
| **ASTC 6×6** (`hdr-lightmap`) | `Fast` | 12.763 | **1.136** | **11.23×** | 57.09 | **67.30** (`+0.44` vs ARM) | **`+10.21 dB`** |
| **ASTC 6×6** (`hdr-lightmap`) | `Medium` | 100.761 | **6.730** | **14.97×** | 63.99 | **68.60** (`+1.74` vs ARM) | **`+4.61 dB`** |
| **ASTC 6×6** (`hdr-lightmap`) | `Thorough` | 238.699 | **19.757** | **12.08×** | 63.98 | **69.04** (`+2.19` vs ARM) | **`+5.07 dB`** |

### 2.3 Standalone Player End-to-End Matrix (Vulkan vs. OpenGLES3 vs. Kirin 9000S CPU NEON)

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

### 2.4 Zero-Readback DirectCopy, MipGen & Feature Benchmarks (Mate X5)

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

## 3. Automated CI Benchmarks & Regression Baseline

<!-- BENCHMARK_START -->
- **Updated**: `2026-12-16 11:11 UTC` | **Commit**: `af2a54f` | [GitHub Actions Run](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/runs/49782387398)
- **Baseline Comparison**: Deltas (`Δ vs Baseline`) compare each benchmark's median latency against the previous saved snapshot in `docs/benchmarks/baseline.json` (`🚀` ≥ 5% faster, `⚠️` ≥ 15% slower).

### Cross-Platform Native CPU (`astc-encoder v5.7.1`)

| Platform / CPU | Benchmark | ISA | Threads | Min (ms) | Median (ms) | P95 (ms) | MP/s | Δ vs Baseline |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_4x4_Fast_4T` | `AVX2` | 4 | 58.80 | **58.98** | 69.75 | 4.45 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_4x4_Medium_4T` | `AVX2` | 4 | 179.39 | **190.60** | 194.82 | 1.38 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_6x6_Fast_4T` | `AVX2` | 4 | 39.94 | **40.03** | 40.10 | 6.55 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_6x6_Medium_4T` | `AVX2` | 4 | 172.75 | **173.31** | 183.90 | 1.51 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_8x8_Fast_4T` | `AVX2` | 4 | 31.51 | **33.98** | 39.06 | 7.71 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_8x8_Medium_4T` | `AVX2` | 4 | 87.28 | **87.49** | 98.31 | 3.00 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_12x12_Fast_4T` | `AVX2` | 4 | 69.69 | **69.86** | 80.37 | 3.75 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_512_ASTC_12x12_Medium_4T` | `AVX2` | 4 | 298.41 | **309.08** | 309.27 | 0.85 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_AVX2_Decompress_512_ASTC_6x6_4T` | `AVX2` | 4 | 1.26 | **1.28** | 1.34 | 204.99 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_4x4_Fast_4T` | `SSE4.1` | 4 | 64.33 | **64.46** | 74.78 | 4.07 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_4x4_Medium_4T` | `SSE4.1` | 4 | 193.31 | **193.78** | 204.32 | 1.35 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_6x6_Fast_4T` | `SSE4.1` | 4 | 43.73 | **43.81** | 48.44 | 5.98 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_6x6_Medium_4T` | `SSE4.1` | 4 | 180.13 | **184.24** | 188.22 | 1.42 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_8x8_Fast_4T` | `SSE4.1` | 4 | 34.01 | **34.02** | 34.10 | 7.71 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_8x8_Medium_4T` | `SSE4.1` | 4 | 91.99 | **92.61** | 103.67 | 2.83 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_12x12_Fast_4T` | `SSE4.1` | 4 | 69.60 | **69.67** | 83.07 | 3.76 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_512_ASTC_12x12_Medium_4T` | `SSE4.1` | 4 | 283.04 | **294.04** | 298.15 | 0.89 | new |
| Windows AMD64 (`AMD EPYC 9V74 80-Core Processor`) | `Native_SSE4.1_Decompress_512_ASTC_6x6_4T` | `SSE4.1` | 4 | 1.83 | **1.86** | 1.91 | 141.16 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_4x4_Fast_3T` | `ARM64_NEON` | 3 | 57.77 | **68.24** | 71.14 | 3.84 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_4x4_Medium_3T` | `ARM64_NEON` | 3 | 162.03 | **179.13** | 195.73 | 1.46 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_6x6_Fast_3T` | `ARM64_NEON` | 3 | 39.19 | **40.33** | 48.51 | 6.50 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_6x6_Medium_3T` | `ARM64_NEON` | 3 | 157.62 | **171.45** | 176.46 | 1.53 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_8x8_Fast_3T` | `ARM64_NEON` | 3 | 28.21 | **33.39** | 40.22 | 7.85 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_8x8_Medium_3T` | `ARM64_NEON` | 3 | 74.89 | **79.20** | 82.77 | 3.31 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_12x12_Fast_3T` | `ARM64_NEON` | 3 | 58.36 | **64.52** | 69.04 | 4.06 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_512_ASTC_12x12_Medium_3T` | `ARM64_NEON` | 3 | 226.99 | **261.18** | 284.12 | 1.00 | new |
| Darwin arm64 (`Apple M1 (Virtual)`) | `Native_ARM64_NEON_Decompress_512_ASTC_6x6_3T` | `ARM64_NEON` | 3 | 1.81 | **2.05** | 2.79 | 128.03 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_4x4_Fast_4T` | `SSE4.1` | 4 | 55.94 | **56.12** | 56.20 | 4.67 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_4x4_Medium_4T` | `SSE4.1` | 4 | 175.16 | **175.42** | 175.88 | 1.49 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_6x6_Fast_4T` | `SSE4.1` | 4 | 40.89 | **41.06** | 41.13 | 6.38 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_6x6_Medium_4T` | `SSE4.1` | 4 | 161.87 | **162.31** | 162.55 | 1.61 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_8x8_Fast_4T` | `SSE4.1` | 4 | 30.65 | **30.69** | 34.12 | 8.54 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_8x8_Medium_4T` | `SSE4.1` | 4 | 78.95 | **79.03** | 79.73 | 3.32 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_12x12_Fast_4T` | `SSE4.1` | 4 | 57.71 | **57.83** | 58.42 | 4.53 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_512_ASTC_12x12_Medium_4T` | `SSE4.1` | 4 | 230.80 | **232.32** | 232.82 | 1.13 | new |
| Linux x86_64 (`Intel(R) Xeon(R) 6975P-C`) | `Native_SSE4.1_Decompress_512_ASTC_6x6_4T` | `SSE4.1` | 4 | 1.78 | **1.80** | 1.82 | 145.50 | new |
<!-- BENCHMARK_END -->

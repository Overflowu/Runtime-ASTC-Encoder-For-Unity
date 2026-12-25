# Changelog

All notable changes to `com.aperture.astcenc` (Runtime ASTC Encoder for Unity) are documented in this file.

## [2.4.0] - 2026-12-25

### Added
- **OpenHarmony / HarmonyOS NEXT Platform Support (Tuanjie 1.x / API 12+)**:
  - **Native CPU & GPU Helper Cross-Compilation Pipeline**: Added `Native/OpenHarmony/CMakeLists.txt`, `Native/OpenHarmony/Build-OpenHarmonyPlugins.ps1`, `.github/scripts/build-openharmony-plugins.sh`, and a `build-openharmony` matrix job (`arm64-v8a` NEON + `x86_64` SSE4.1) in `build-native-plugins.yml` using OpenHarmony NDK (`ohos.toolchain.cmake`, musl libc, `OHOS_STL=c++_static`, 16 KB page alignment) to build `libastcenc-neon-shared.so`, `libastcenc-sse4.1-shared.so`, `libastc-gles-mip-tail.so`, and `libastc-gpu-timestamp.so`, along with deterministic `PluginImporter` `.meta` generation and `verify-native-plugins.sh` ELF/musl checks.
  - **Architecture-Aware CPU P/Invoke Dispatch**: Added `#elif UNITY_OPENHARMONY && !UNITY_EDITOR` branch in `astcenc_api.cs` dispatching via `RuntimeInformation.ProcessArchitecture` (`Arm64` → `libastcenc-neon-shared`, `X64` → `libastcenc-sse4.1-shared`, fallback → `libastcenc-none-shared`).
  - **Cross-Engine Platform Gating (`AstcPlatform`) & Maleoon 910 Vulkan Compatibility (`AstcOpenHarmonyShaderCompat`)**: Unified mobile Vulkan/OpenGLES3 runtime checks across Android and OpenHarmony behind `UNITY_OPENHARMONY || TUANJIE_1_0_OR_NEWER` guards (zero compile regression on international Unity `2022.3.61f1`), added automatic OpenHarmony Vulkan DXC-to-FXC/HLSLcc compatibility eliminating Maleoon 910 `SPV_GOOGLE_user_type` rejections, added `TryDispatchSixHdr`/`TryDispatchEightLdr`/`TryDispatchEightHdr` parity, `IgnoreMipmapLimit`, and Maleoon `Trial12packed` fallback, verified on **HUAWEI Mate X5 (Kirin 9000S / Maleoon 910, HarmonyOS 6.1)**.
  - **Editor Build, Stripping & `hdc` Verification Tooling**: Extended `AstcComputeShaderStripper`, `CIBuildScript` (`.hap` build, DevEco project export, `-ohosArch`, custom signing parameters), `AstcPlayerBenchmarkRunner`, and GPU acceptance players (abstracted thermal monitoring + `hdc rport` loopback HTTP data bridge for unrooted commercial HarmonyOS NEXT devices), plus added `run-openharmony-e2e.ps1`, `build-openharmony-acceptance.ps1`, and `run-openharmony-standard.ps1`.
- **WebGL 2.0 Zero-Readback GPU Backend (`AstcWebGLGpuBackend`, `AstcWebGL2Gpu.jslib`)**:
  - Added automated HLSL-to-GLSL ES 3.00 transpilation (`.github/scripts/generate-webgl2-shaders.py` → `AstcWebGL2Shaders.Generated.cs`, 41 `#version 300 es` shaders: 1 vertex + 2 mip + 38 encode variants covering all 6 square ASTC block sizes `4x4`–`12x12`, LDR/sRGB/Normal/HDR, `Fast`/`Medium`/`Thorough`, plus dedicated mode-specialized `4x4` LDR Fast `Rgb`/`Rgba`/`Normal` kernels).
  - Encodes 128-bit ASTC blocks into `GL_RGBA32UI` FBOs and transfers directly via dual-bound `PIXEL_PACK_BUFFER` / `PIXEL_UNPACK_BUFFER` PBOs into `compressedTexSubImage2D/3D` (`Texture2D`, `Cubemap`, `Texture2DArray`, full mip chains down to `1x1`, and ES 3.0.6 sub-regions) with zero CPU readback.
  - Added non-blocking `fenceSync` + `getBufferSubData` async byte readback, `KHR_parallel_shader_compile` warmup, complete `GLctx` state restoration, re-entrant `BeginBatch`/`EndBatch` state sharing, dual-PBO ping-pong ring, and frame-budgeted Y-strip async tiling (`GpuStripHeight` in `AstcCompressionQueue`).
- **Emscripten WebAssembly SIMD128 / Scalar CPU Backend (`Plugins/WebGL/AstcCpuWebGL.cpp`) & Prebuilt Linux x64 Plugin**:
  - Integrated source-level ARM `astc-encoder v5.7.1` C++ plugin for Unity WebGL (`__Internal` P/Invoke) with automatic compile-time `-msimd128` (`ASTCENC_SSE=41`) vs scalar dispatch, synced and verified via `.github/scripts/sync-webgl-cpu-plugin.py` (auto-updated alongside all prebuilt native plugins including `Plugins/Linux/x86_64/libastcenc-sse4.1-shared.so` in `build-native-plugins.yml`).
  - Added single-threaded cooperative `Task.Yield()` async scheduling (`ThreadCount = 1`), `parentContext` lookup-table sharing, full LDR/sRGB/HDR software ASTC decompression, and debounced IndexedDB persistence (`AstcWebGLFsSync.jslib` `FS.syncfs` in `AstcDiskCache`).
- **Unity 6+ WebGPU Async Compute Support**:
  - Hardened `GraphicsDeviceType.WebGPU` compute encoding via `RWStructuredBuffer<uint4>` + non-blocking `AsyncGPUReadback` (disabling unsupported synchronous GPU readback and direct ASTC `CopyTexture` on WebGPU, with seamless `EncodeBackend.Auto` WASM CPU fallback for synchronous calls).
  - Isolated WGSL translation to the 21 active WebGPU-compatible compute shaders (`<= 4` storage textures, 0 storage-texture reads/atomics, 0 unguarded `precise`).
- **Opt-In Software Decompression Preview Fallback (`AstcCompressOptions.FallbackToSoftwareDecompress`)**:
  - Unified 3-backend runtime routing (Compute GPU → WebGL 2.0 Fragment+PBO GPU → Native/WASM CPU) across `Encoder`, `AstcCompressionQueue`, and `AstcKtxContainer`, with opt-in `FallbackToSoftwareDecompress` for desktop GPUs and desktop browsers lacking hardware `WEBGL_compressed_texture_astc` / `texture-compression-astc`.
- **Web Testing & CI Automation**:
  - Added `AstcWebAndFallbackTests.cs` EditMode unit tests, `test-webgl2-gpu-jslib.mjs` (Node Mock + real Headless Chromium WebGL 2.0 GPU tests), `test-webgl-wasm-cpu.py` (Emscripten SIMD128 + Scalar roundtrip), and Headless Chromium WebGL 2.0 E2E (`e2e-webgl`) in `unity-multiplatform-e2e.yml`.

### Changed & Optimized
- **WebGL 2.0 Mobile GPU Performance, Compatibility & Footprint**:
  - Resolved Adreno 750 GLSL ES 3.00 shader miscompiles, `FullMip` feedback loop, and `GLctx` IPC state stalls; eliminated Adreno 750 occupancy cliff in `AstcGpuCore.hlsl` (`8x8` LDR Medium and `6x6` HDR Thorough ~4.6–4.8× faster, bit-exact).
  - Added compiler-safe GLSL ES 3.00 minifier to `generate-webgl2-shaders.py`, reducing `AstcWebGL2Shaders.Generated.cs` by 56% (`3.45 MB → 1.45 MB`).
  - Added dedicated `4x4` LDR Fast `Rgb` / `Rgba` / `Normal` WebGL 2.0 shaders (`AstcGpuLdrFast4x4WebGL.hlsl`) and zero-`getTexParameter` Mip 0 fast path.
- **Pure WebGL 2.0 Compute Shader Stripping**: Extended `AstcComputeShaderStripper` to strip 100% of ASTC `.compute` shader variants on pure WebGL 2.0 builds while `ASTC_STRIP_*` defines trim unused GLSL ES 3.00 shader strings at IL2CPP compile time.
- **Expanded CI Shader Verification & Real-Device Benchmarks**: Extended `verify-shaders-and-code.yml` to audit WGSL/WebGPU compatibility, validate all 41 generated `#version 300 es` shaders via `glslangValidator`, check `AstcCpuWebGL.cpp` synchronization, run `test-webgl2-gpu-jslib.mjs`, and verify `Plugins/WebGL/*.meta` `PluginImporter` bindings; upgraded GitHub Actions workflows to Node 24 actions and standardized `README` / `docs/Benchmarks.md` on physical device data (Xiaomi 14 & HUAWEI Mate X5).

## [2.3.3] - 2026-12-25

### Added
- **Dedicated Real-Time GPU Micro-Kernel Pipelines & Fused Mip Atlases for All 6 Square ASTC Block Sizes (`4x4`, `5x5`, `6x6`, `8x8`, `10x10`, `12x12` — LDR & HDR)**:
  - Completed specialized zero-LDS micro-kernel pipelines (`Fast` / `Medium` / `Thorough`), queue compaction, and fused 11-level GPU mipmap atlases for every square block size across LDR (sRGB / Linear / Alpha / Normal) and HDR (`CEM 7/11/14/15`).
  - Verified on real Android hardware (**Xiaomi 14 / Adreno 750 / Android 15**) across the full 21-asset `1024×1024` corpus (18 LDR + 3 HDR) on both **Vulkan** and **OpenGLES3**: sub-millisecond to ~1.5 ms `Fast` encoding (`0.49–1.19 ms` Vulkan / `0.84–1.49 ms` GLES3), `0.61–2.03 ms` full 11-mip chains, **0 illegal blocks**, **0 non-finite HDR outputs**, strict per-tier and cross-block bitrate monotonicity (`4x4 > 5x5 > 6x6 > 8x8 > 10x10 > 12x12`), and `< 0.005 dB` Vulkan/GLES3 cross-API parity.
- **Zero-Readback Android OpenGLES3 Pure-GPU Mip-Tail & Edge Transfer (`libastc-gles-mip-tail.so`)**:
  - Added native ARM64 Android plugin (`Native/Android/AstcGlesMipTail.cpp` + `AstcGlesMipTailTransfer`) using a two-step pure-GPU `glCopyImageSubData` ASTC scratch transfer to eliminate GLES3 PBO pipeline stalls (`2.24–2.62 ms → 0.08–0.20 ms`, 13–28× faster) for non-block-aligned dimensions (`5x5`–`12x12`) and full 11-level mip chains.
- **Hardware GPU Timestamp Instrumentation (`libastc-gpu-timestamp.so`) & Frame-Budgeted Tiled Streaming**:
  - Added Android ARM64 Vulkan / GLES3 GPU timestamp plugin (`AstcGpuTimestamp`) and incremental tiled strip streaming (`GpuStripHeight` in `AstcCompressionQueue`) keeping per-frame GPU latency within `0.18–1.30 ms` (P95) with byte-identical output.

### Changed & Optimized
- **Complete `AstcComputeShaderStripper` Coverage**: Extended build-time `IPreprocessComputeShaders` stripping to cover all dedicated `5x5`–`12x12` LDR/HDR compute shaders (`AstcLdr{5,6,8,10,12}*`, `AstcHdr{5,6,8,10,12}*`), `AstcGpuHdrMipPair`, 4x4 specialized helpers, and automatic exclusion of acceptance-only `AstcStandardChainEvidence` from production builds.
- **Unity 2022.3.61f1 CI Compatibility**: Upgraded project baseline to Unity `2022.3.61f1`, sanitized Tuanjie-only modules and registry URLs for GameCI builds, and expanded `verify-shaders-and-code.yml` to preprocess all 150 compute shaders under `Runtime/Resources/`.

### Fixed
- Restored all 22 missing Unity `.meta` files under `Assets/ASTC Encoder/` to guarantee deterministic UPM GUIDs and pass CI metadata verification.
- Released remaining `4x4` static compute shader cache references (`AstcGpuHdrFastQueue4x4`, `AstcGpuNaturalMedium4x4`, `AstcGpuNaturalThorough4x4`, `AstcGpuUiPaletteThorough`, `AstcGpuNormal4x4.Suffix`) in `AstcGpuBackend.ReleaseCache()`.

## [2.3.2] - 2026-12-01

### Added
- **Unified CPU + GPU Feature & Shader Variant Stripping (`ASTC_STRIP_*`)**:
  - Added Scripting Define Symbols across all three dimensions — Block Size (`ASTC_STRIP_4X4`..`ASTC_STRIP_12X12`), HDR (`ASTC_STRIP_HDR`), and Quality Tier (`ASTC_STRIP_FAST`, `ASTC_STRIP_MED`, `ASTC_STRIP_FULL`) — defaulting to all enabled when undefined.
  - **C# Compile-Time Enforcement**: Stripped `BlockSize` and `CompressQuality` enum members are marked `[Obsolete(..., error: true)]` with stable explicit integer values so invalid calls fail at compile time (`CS0619`).
  - **Unified Runtime Validation (`AstcStripConfig`)**: Both CPU (`AstcContext.Create`) and GPU (`AstcGpuBackend`) enforce identical stripping rules, with public runtime query helpers (`IsBlockSizeEnabled`, `IsQualityEnabled`, `IsHdrEnabled`).
  - **Build-Time Compute Shader Stripper (`AstcComputeShaderStripper`)**: Implements `IPreprocessComputeShaders` to strip unused `AstcGpuEncoder_*` shaders and `EncodeFast` / `EncodeMed` / `EncodeFull` kernels during builds.
  - **Editor Settings Window (`Window → ASTC Encoder → Shader & Feature Stripping`)**: Interactive UI with live variant count (`X / 36`), quick presets, and one-click Scripting Define Symbol management.

### Changed & Optimized
- **5x–6.5x Faster GPU Compute Shader Compilation with Zero Warnings**:
  - Split the monolithic GPU compute encoder into 12 per-block LDR/HDR shaders (`AstcGpuEncoder_{4x4..12x12}{,_Hdr}.compute`) with unified texture output + `AstcGpuBufferCopy.compute`, removing `#pragma editor_sync_compilation`.
  - Eliminated duplicate HLSL inlining, packed indexable temporary arrays, absorbed BISE scratch into `g_AstcGrid.w`, paired HDR pixel cache into `uint4` slots, unified HDR color quantization, and paired dual-plane infill tap evaluation.
  - Reduced full multi-platform build shader compile times dramatically (Win64 `24m59s → 5m01s`, iOS `37m18s → 5m42s`, macOS `32m28s → 7m02s`, Linux64 `56m56s → 8m29s`, Android `55m50s → 8m57s`) with **0 shader warnings** (including 0 `X4714`) across all 5 platforms and zero runtime performance regression.

### Fixed
- Checked `SystemInfo.IsFormatSupported` in `Encoder.CanCreateAstcTexture` in the Unity Editor as well, preventing invalid ASTC texture creation on Editor GPUs lacking hardware ASTC support.
- Initialized `unquantOut` in `AstcQuantizeWeight` to eliminate D3D11 FXC uninitialized-output warning.

## [2.3.1] - 2026-11-29

### Changed & Optimized
- **GPU Compute Encoder Throughput (P0 / P1 / Medium)**:
  - **Single-Pass Pixel Cache & LDR/HDR Shader Split**: Replaced multi-pass texture loads with a single-pass compact `uint` RGBA8 LDR pixel cache and split `ASTC_HDR_VARIANT` via `LocalKeyword` to reduce register pressure on LDR paths.
  - **O(1) BISE Quantization & Direct Weight Packing**: Added division-free `AstcLinearToCode`, 56-entry O(1) `kAstcWeightLut`, Gather tent-kernel weight decimation, direct MSB-descending power-of-2 weight packing (skipping 128-bit reversal), and `6x6` exact-grid Fast mode (`0x108`).
  - **ComputeBuffer Pooling**: Pooled intermediate GPU block buffers (`AcquireBlockBuffer` / `ReturnBlockBuffer`) with exact-byte async readbacks in `AstcGpuBackend`.
  - **Dedicated Medium Kernels (`ASTC_NO_2P`)**: Added 12 `EncodeTex*Med` / `EncodeBuf*Med` kernels stripping 2-Partition code and registers at compile time, paired with pruned Stage 0/1 candidates, 1-pass endpoint refinement, and a conservative ~50 dB PSNR early-out (cutting 1024px Medium GPU latency by 28%–35% on Apple Silicon Metal with negligible quality impact).

## [2.3.0] - 2026-11-28

### Added
- **Zero-Readback GPU Mipmap Generation + ASTC Encoding**: New `AstcGpuMipGenerator.compute` (`DownsampleColor` with linear/sRGB-aware premultiplied-alpha box filtering, odd-NPOT edge handling, and HDR NaN/Inf sanitization; `DownsampleNormal` with unit-vector renormalization) integrated via `AstcCompressOptions.GenerateMipmaps` into a single `CommandBuffer` with zero-readback `CommandBuffer.CopyTexture` across aligned and non-multiple block dimensions and full mip chains.
- **Standard KTX v1 Container & Persistent Disk Cache**:
  - `AstcKtxContainer` (`Encode`, `TryDecode`, `LoadTexture`) + `Encoder.EncodeToKTX` / `EncodeToKTXAsync` / `LoadFromKTX` supporting full mipmap chains, exact UNorm/sRGB/HDR metadata, and automatic CPU decompression fallback on non-ASTC devices.
  - `AstcDiskCache` (`TryLoad`, `TryLoadAsync`, `CompressAndSaveAsync`, `LoadOrCompressAsync`) with atomic `File.Replace` persistence.
- **Windows x64 Runtime AVX2 Auto-Dispatch**: Ships both `astcenc-avx2-shared.dll` and `astcenc-sse4.1-shared.dll` in `Plugins/x64/`, automatically selecting AVX2 via `IsProcessorFeaturePresent(40)` with seamless SSE4.1 fallback.
- **Frame-Budgeted Compression Queue & Global CPU Context Pool**:
  - `AstcCompressionQueue` with `High`/`Normal`/`Low` priorities, configurable `MaxGpuTexelsPerFrame` & `MaxConcurrentCpuTasks`, single-`CommandBuffer` GPU batching per frame, and `CancellationToken` support.
  - Thread-safe `AstcContextPool` shared across all static CPU entry points with `parentContext` lookup-table sharing and `Encoder.ReleaseCpuContextPool()`.
- **Extended Texture Dimensions & Zero-Alloc Raw Pixel APIs**:
  - `sourceSlice` / `destSlice` parameters on `Encoder.Encode` for `Texture2DArray` and `Cubemap`, plus `Encoder.CompressCubemap` and `Encoder.CompressTexture2DArray`.
  - `Encoder.CompressRawPixels` / `CompressRawPixelsAsync` (`NativeArray<byte>` & `byte[]`) and zero-allocation `Encoder.CompressRawPixelsInto`.
- **Unity Job System Scheduling**: Optional `AstcCompressOptions.UseUnityJobSystem` / `AstcContext.UseUnityJobSystem` dispatching synchronous CPU compression slices on Unity's native `IJobParallelFor` Worker Thread Pool.
- **Editor Quality Inspector & Automated Benchmark Suite**:
  - `Window/ASTC Encoder/Benchmark & Inspector` (`Aperture.Astcenc.Editor`) comparing CPU vs GPU side-by-side with decoded previews, amplified error heatmaps, PSNR/RMSE, Normal Map mean/max angular error, timing, memory savings, and `.ktx`/`.astc` export.
  - `AstcPerformanceBenchmarkRunner` (`Window/ASTC Encoder/Run Performance Benchmark Suite`), EditMode `[Category("Performance")]` tests (`AstcPerformanceBenchmarks`), and standalone player benchmark pipeline.
- **Golden EditMode Test Suite & Multi-Platform CI**:
  - `Aperture.Astcenc.Tests` verifying `AstcHeader`, `AstcKtxContainer` round-trips, `CompressRawPixels`, `AstcContext` parent table sharing, `AstcCompressionQueue` cancellation, and CPU/GPU cross-decode PSNR & normal angular error.
  - Linux x64 P/Invoke (`UNITY_EDITOR_LINUX` / `UNITY_STANDALONE_LINUX`), GitHub Actions native plugin builds (Windows AVX2/SSE4.1, macOS Universal, iOS `astcenc.xcframework`, Android, Linux x64), HLSL & `.meta` GUID integrity verification, multi-platform GameCI E2E tests, and hardware performance benchmarks.

### Changed & Optimized
- **GPU Shader Throughput & Register Footprint**:
  - Per-thread packed `RGBA8` pixel cache for `<= 6x6` LDR blocks and per-block `ASTC_MAX_GRID` sizing to cut VGPR usage.
  - `[numthreads(8, 4, 1)]` occupancy tuning for `>= 8x8` blocks and zero-`pow()` fast `sqrt` sRGB approximation.
  - Row-level early-exit candidate pruning, same-grid weight projection reuse, combined 1P error + worst-channel accumulation, merged 3-pass 2-Partition endpoint fitting, and loop-hoisted `AstcHash52`.
- **UPM Package Hygiene**: Moved repository-only `CIBuildScript` out of the UPM package to `Assets/Editor/` so host projects do not receive extra `Build/CI/*` menu items.

### Fixed
- Canonicalized endpoints and flipped weights on endpoint swap during GPU candidate error evaluation, resolving PSNR degradation on `Medium`/`Thorough` and `6x6` blocks.
- Recognized 16-bit half-float (`R16G16B16A16_SFloat`) and UFloat HDR formats in the GPU backend and KTX software-decode fallback.
- Fixed Unity 2021.3 Metal shader compilation failure involving `reversebits`.
- Fixed NPOT odd-dimension mip filtering, guarded HDR mip generation on FP16 `LoadStore` support, and fixed HDR readable copy & GGGR normal-map unpacking in `AstcBenchmarkWindow`.
- Fixed `Cubemap` constructor argument order, `parentContext` use-after-free, post-await texture access, and `AstcRaw` leak in `AstcCompressionQueue`.
- Hardened `AstcKtxContainer.TryDecode`, `CompressRawPixelsAsync`, `CompressRawPixelsInto`, and decompression bitness/bounds/slice validation against integer overflows, malformed headers, and redundant allocations.

## [2.0.0] - 2026-11-26

### Added
- **Unified Dual-Backend (`Cpu` / `Gpu` / `Auto`)**: Custom tableless HLSL Compute Shader ASTC encoder supporting `4x4`..`12x12`, LDR/sRGB/Normal/HDR (`CEM 11/14/15`), `ASTC_FAST_ONLY` kernels, dynamic-CCS Dual-Plane, anisotropic grids, angular-error normal encoding, post-quantization endpoint refit, and zero-readback `CommandBuffer.CopyTexture`.
- **CPU `astc-encoder v5.7.1`**: Software decompression (`Encoder.Decompress*`), `parentContext` lookup-table sharing, `UsePerceptual`, `AlphaScaleRadius`, compact async snapshots, and `AstcCompressOptions`.

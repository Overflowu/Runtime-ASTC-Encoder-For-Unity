# Architecture & Implementation Details

## High-Level Dataflow

```mermaid
flowchart TD
    A["Unity Texture2D / RenderTexture / Cubemap / Texture2DArray / Raw Pixels"] --> B["Unified Entry (Encoder.cs / AstcCompressionQueue.cs)"]
    B -->|"Native & Unity 6 WebGPU Compute"| G1["AstcGpuBackend.cs"]
    G1 -->|"Optional"| G0["AstcGpuMipGenerator.compute (Odd-NPOT + Normal Renorm)"]
    G0 --> G2["AstcGpuEncoder_*.compute (Tableless HLSL / WGSL)"]
    G1 --> G2
    G2 -->|"Hardware ASTC CopyTexture (Native)"| G3["Zero-Readback -> ASTC Texture"]
    G2 -->|"RWStructuredBuffer + AsyncGPUReadback (WebGPU / Bytes)"| G4["AstcRaw (Unmanaged Buffer)"]

    B -->|"WebGL 2.0 GPU (Fragment + FBO + Dual-Bound PBO)"| W1["AstcWebGLGpuBackend.cs + AstcWebGL2Gpu.jslib"]
    W1 --> W2["#version 300 es Fullscreen Triangle -> GL_RGBA32UI FBO"]
    W2 -->|"Dual-Bound PBO (PACK + UNPACK)"| W3["compressedTexSubImage2D/3D -> GL.textures[dstId] (Zero-Readback)"]
    W2 -->|"PBO + fenceSync + clientWaitSync + getBufferSubData"| G4

    B -->|"Native & Emscripten WASM CPU"| C1["AstcCpuBackend.cs + AstcContextPool.cs"]
    C1 --> C2["NativeAPI P/Invoke (astc-encoder v5.7.1: AVX2 / SSE4.1 / NEON / WASM SIMD128 / Scalar)"]
    C2 --> G4

    G4 --> H1["Texture2D.LoadRawTextureData + Apply"]
    G4 -->|"FallbackToSoftwareDecompress (Non-ASTC Desktop/Web)"| H3["CPU/WASM Software Decompress -> RGBA8/sRGB or RGBA16F"]
    G4 --> H2["AstcKtxContainer (.ktx) / AstcDiskCache (File + IndexedDB FS.syncfs) / AstcHeader (.astc)"]
```

---

## GPU Compute Shader Backend (Mobile, Desktop & Unity 6 WebGPU)

Located under `Assets/ASTC Encoder/Runtime/Gpu/` and `Runtime/Resources/`:

- **Tableless Pure-ALU Encoding (`AstcGpuBise.hlsl`)**: Performs BISE quantization, unquantization, and 128-bit block packing using integer ALU instructions with no large lookup tables, keeping constant-buffer and L1 cache footprints minimal across mobile tile-based GPUs (Metal / Vulkan / GLES 3.1+), desktop GPUs (D3D11 / D3D12), and WebGPU (WGSL).
- **Per-Block Kernel Specialization (`AstcGpuEncoder_*.compute` / `AstcGpuCore.hlsl`)**:
  - Separate `ASTC_FAST_ONLY` kernels (`Fastest` / `Fast`), `ASTC_NO_2P` Medium kernels, and Full kernels (`Thorough`–`Exhaustive`) to avoid register bloat in real-time modes.
  - Per-block `ASTC_MAX_GRID` sizing (`4x4` → 16, `5x5` → 25, `>=6x6` → 36) to cut VGPR usage.
  - `[numthreads(8, 4, 1)]` occupancy tuning for `>=8x8` blocks and on-chip packed `RGBA8` pixel cache for `<=6x6` LDR blocks.
- **High-Quality Compression Without Redundant Scans (`AstcGpuCore.hlsl` / `AstcGpuColor.hlsl`)**:
  - Lossless Void-Extent fast path for constant blocks and zero-`pow()` `sqrt` sRGB approximation (`0/256` 8-bit round-trip error).
  - Row-level early-exit candidate pruning, same-grid continuous weight projection reuse across quantization candidates, combined 1P error + worst-channel accumulation, merged 3-pass 2-Partition dual-subset endpoint fitting, and loop-hoisted `AstcHash52` (`AstcPreparePartition2`).
  - Isotropic and anisotropic weight grids (`6x4`/`4x6`/`8x4`/`4x8`), dynamic-CCS Dual-Plane for both RGB (ORM/MRAO) and RGBA, post-quantization ideal endpoint refit, dedicated `CEM 4` + tangent-space angular-error Dual-Plane for Normal maps, and HDR `CEM 11/14/15` high-precision delta modes.
- **Zero-Readback Mipmap + CopyTexture Pipeline (`AstcGpuMipGenerator.compute` / `AstcGpuBackend.cs`)**:
  - Generates the full mipmap chain (handling odd-NPOT edge texels and tangent-space normal renormalization) and encodes every mip into ASTC inside a single `CommandBuffer`.
  - Uses `CommandBuffer.CopyTexture` on block coordinates (`ceil(mipW / bx) × ceil(mipH / by)`) on Metal, D3D11/12, and Vulkan, plus pure-GPU two-step `glCopyImageSubData` ASTC scratch transfer (`AstcGlesMipTailTransfer` / `libastc-gles-mip-tail.so`) for non-block-aligned Android & OpenHarmony OpenGLES3 mip tails (unified via `AstcPlatform.IsMobileVulkanOrGlesPlatform`).
  - **OpenHarmony / Kirin Maleoon Vulkan Compatibility (`AstcOpenHarmonyShaderCompat`)**: Automatically compiles managed `#pragma use_dxc` ASTC compute shaders via FXC/HLSLcc during OpenHarmony Vulkan builds (restoring source files cleanly afterward) to eliminate `SPV_GOOGLE_user_type` rejections on Maleoon 910's Vulkan driver, guards `AstcGpuEncoder_Trial12packed` on Maleoon Vulkan, and keeps Xiaomi 14 (`Adreno 750` driver fingerprint) FP16 specializations strictly isolated to Android.
- **Unity 6 WebGPU Safe Routing & WGSL Hardening**:
  - Encapsulates `GraphicsDeviceType.WebGPU` behind `#if UNITY_6000_0_OR_NEWER` (`AstcGpuBackend.IsWebGpuDevice`) so `Unity 2022.3` compiles with zero warnings.
  - Disables cross-format `CopyTexture` (`rgba32uint` → `astc-*` violates W3C WebGPU `copyTextureToTexture` validation) and forbids blocking `AsyncGPUReadbackRequest.WaitForCompletion()` / `ComputeBuffer.GetData()` (which deadlock browser single-threaded event loops).
  - Routes all async WebGPU calls (`CompressToTextureAsync`, `CompressTextureAsync`, `AstcCompressionQueue`) through `RWStructuredBuffer<uint4>` + non-blocking `AsyncGPUReadback.Request` → `LoadRawTextureData` + `Apply` (or `AstcRaw`), while synchronous `EncodeBackend.Auto` calls seamlessly fall back to the WASM CPU backend.
  - Isolates all mobile-only specialized micro-kernels (`#pragma only_renderers vulkan gles3` + C# `AstcPlatform.IsMobileVulkanOrGlesPlatform` guards) so WebGPU only compiles WGSL-clean shaders (≤ 4 storage textures, zero storage-texture atomics, zero `RWTexture2D` reads).

---

## WebGL 2.0 Zero-Readback Fragment + FBO + PBO GPU Backend

Located under `Assets/ASTC Encoder/Runtime/Gpu/WebGL/` and `Assets/ASTC Encoder/Plugins/WebGL/AstcWebGL2Gpu.jslib`:

- **100% MIT Single-Source HLSL → GLSL ES 3.00 Transpilation (`.github/scripts/generate-webgl2-shaders.py`)**:
  - Compiles our MIT pure-ALU HLSL kernels (`AstcGpuEntry.hlsl`, `AstcGpuCore.hlsl`, `AstcGpuColor.hlsl`, `AstcGpuBise.hlsl`, `AstcGpuMipGenerator.compute`) via `dxc -spirv` + `spirv-cross --version 300 --es` into `#version 300 es` shaders across all 6 block sizes (`4x4`–`12x12`) × LDR (RGB/RGBA/Normal `GGGR`) & HDR × 3 quality tiers (`Fast`/`Medium`/`Thorough`), validated by `glslangValidator`.
  - Gated in `AstcWebGL2Shaders.Generated.cs` by `ASTC_STRIP_4X4..12X12`, `ASTC_STRIP_HDR`, and `ASTC_STRIP_FAST/MED/FULL` so stripped variants compile out completely under IL2CPP.
  - Paired with `AstcComputeShaderStripper`, which strips **100% of `.compute` shader bytecode** from pure WebGL 2.0 builds (when `WebGPU` is not in `PlayerSettings.GetGraphicsAPIs(BuildTarget.WebGL)`).
- **Four-Stage Pure-GPU Zero-Readback Pipeline (`AstcWebGL2Gpu.jslib`)**:
  1. **Zero-VBO Fullscreen Triangle**: Vertex shader computes clip-space coordinates purely from `gl_VertexID` (`gl.drawArrays(gl.TRIANGLES, 0, 3)` with an empty VAO).
  2. **GPU Mipmap Generation & `GL_RGBA32UI` Block Rendering**: Optional FBO `TEXTURE_BASE_LEVEL` linear/normal mip downsampling, followed by fragment encoding where each pixel `uvec2(gl_FragCoord.xy)` outputs one 128-bit `uvec4` ASTC block into a reusable `GL_RGBA32UI` (`0x8D70`) color attachment.
  3. **Dual-Bound PBO DMA Upload**: Binds a `STREAM_COPY` `WebGLBuffer` to `GL_PIXEL_PACK_BUFFER` for `gl.readPixels(..., gl.RGBA_INTEGER, gl.UNSIGNED_INT, 0)`, then binds the **same buffer** to `GL_PIXEL_UNPACK_BUFFER` for `gl.compressedTexSubImage2D` / `gl.compressedTexSubImage3D` directly into Unity's native `GL.textures[dstTexId]` (natively handling `TEXTURE_IMMUTABLE_FORMAT`, non-divisible resolutions down to `1×1` mip tails, `Cubemap` faces, `Texture2DArray` slices, and block-aligned sub-regions with zero JS/WASM copy).
  4. **Non-Blocking Async Byte Readback**: Even though Unity's `SystemInfo.supportsAsyncGPUReadback` is `false` on WebGL 2.0, `AstcWebGL2Gpu.jslib` implements non-blocking GPU byte readback via per-job `PIXEL_PACK_BUFFER` + `gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0)` + frame-polled `gl.clientWaitSync(sync, 0, 0)` + `gl.getBufferSubData`, enabling hardware-accelerated `.ktx` / `.astc` / `AstcRaw` export even on desktop WebGL 2.0 browsers without `WEBGL_compressed_texture_astc`!
- **Zero-Desync `GLctx` State Protection & `KHR_parallel_shader_compile`**:
  - Saves and restores every modified `WebGL2RenderingContext` enable flag (via zero-stall `gl.isEnabled`), program, VAO, buffer, FBO, viewport, color mask, texture unit binding, `TEXTURE_BASE_LEVEL`/`MAX_LEVEL`, `PIXEL_PACK_BUFFER`/`PIXEL_UNPACK_BUFFER`, and `PACK_*`/`UNPACK_*` pixel-store parameter so Unity's C++ `GfxDeviceGLES` state cache remains bit-exact.
  - Supports non-blocking `KHR_parallel_shader_compile` warmup via `Encoder.PreloadGpu(blockSize)` and explicit VRAM cleanup via `Encoder.ReleaseGpuCache()`.

---

## Native & WebAssembly CPU Backend

Located under `Assets/ASTC Encoder/Runtime/Cpu/`, `Runtime/NativeAPI/`, and `Plugins/WebGL/`:

- **Runtime & Compile-Time ISA Dispatch (`astcenc_api.cs` / `Plugins/WebGL/`)**:
  - **Windows x64**: Probes AVX2 via `IsProcessorFeaturePresent(40)` at startup and binds `astcenc-avx2-shared.dll`, falling back seamlessly to `astcenc-sse4.1-shared.dll`.
  - **Android**: Dispatches `libastcenc-neon-shared.so` (`arm64-v8a`) vs `libastcenc-none-shared.so` (`armeabi-v7a`) based on `IntPtr.Size == 8`.
  - **OpenHarmony / HarmonyOS NEXT**: Built against musl libc (`ohos.toolchain.cmake`, `OHOS_STL=c++_static`, 16 KB page aligned) and dispatched via `RuntimeInformation.ProcessArchitecture` (`Architecture.Arm64` → `libastcenc-neon-shared.so`, `Architecture.X64` → `libastcenc-sse4.1-shared.so`, fallback → `libastcenc-none-shared.so`). All Tuanjie-specific OpenHarmony symbols are guarded behind `UNITY_OPENHARMONY || TUANJIE_1_0_OR_NEWER` so international Unity compiles cleanly.
  - **macOS**: Universal dylib (`x86_64` SSE4.1 + `x86_64h` AVX2 + `arm64` NEON).
  - **iOS**: Static NEON library (`__Internal`).
  - **WebGL / WebGPU (Emscripten WASM)**: `.github/scripts/sync-webgl-cpu-plugin.py` generates a self-contained source-level C++ plugin under `Plugins/WebGL/` (`__Internal`, `PluginImporter` enabled only for `WebGL`). Compiled on-site by Unity's built-in `em++` to prevent Emscripten `.a` ABI mismatches across Unity 2022.3 (`3.1.8`) and Unity 6 (`3.1.38+` / `4.x`). Automatically detects `__wasm_simd128__` (`ASTCENC_SSE=41, ASTCENC_POPCNT=1` → 128-bit Wasm SIMD, 3–4× speedup) with seamless `ASTCENC_ISA_NONE` 4-wide scalar fallback.
- **Context Pooling, Single-Threaded Web Async & `AstcDiskCache` IndexedDB Persistence**:
  - Thread-safe static `AstcContextPool` shares read-only `astcenc 5.x` lookup tables via `parentContext` per `BlockSize`.
  - Under `UNITY_WEBGL && !UNITY_EDITOR`, clamps worker threads to `1` and replaces `Task.Run` / `Parallel.For` with single-threaded mip-by-mip execution yielding across frames (`await Task.Yield()`).
  - `AstcDiskCache` replaces `File.Replace` on WebGL with safe atomic temp-write + move semantics and invokes `FS.syncfs(false, ...)` via `AstcWebGLFsSync.jslib` to persist cached `.ktx` files into browser IndexedDB (`/idbfs`).
  - Supports full multi-mip CPU/WASM software decompression (`FallbackToSoftwareDecompress`) into `RGBA8`/`sRGB` or `RGBA16F` textures on desktop GPUs and desktop browsers without hardware ASTC sampling.

---

## Automated Builds, Verification & Releases (GitHub Actions)

The repository includes four CI workflows under `.github/workflows/`:

1. **`verify-shaders-and-code.yml`**: Validates HLSL/Compute preprocessing across all variants, checks WebGL 2.0 `#version 300 es` transpilation freshness (`generate-webgl2-shaders.py --check`) and `glslangValidator` compilation, verifies WGSL `.compute` compatibility rules for Unity 6 WebGPU, checks `Plugins/WebGL/` C++ source sync (`sync-webgl-cpu-plugin.py --check`), and verifies Unity `.meta` completeness, GUID uniqueness, and WebGL `PluginImporter` platform flags.
2. **`build-native-plugins.yml`**: Builds all native `astc-encoder` binaries from `ThirdParty/astc-encoder` (Windows x64 AVX2 + SSE4.1, macOS Universal, iOS ARM64 + `astcenc.xcframework`, Android `arm64-v8a` / `armeabi-v7a`, OpenHarmony `arm64-v8a` / `x86_64` via `openharmony-rs/setup-ohos-sdk` including `libastc-gles-mip-tail.so` and `libastc-gpu-timestamp.so`, and Linux x64 SSE4.1) and runs an Emscripten (`emsdk`) + Node.js WebAssembly **SIMD128 & Scalar** round-trip compression/decompression PSNR verification job.
3. **`unity-multiplatform-e2e.yml`**: Runs Unity EditMode tests (`Aperture.Astcenc.Tests`) and builds/executes end-to-end smoke tests (`AstcE2ESmokeRunner.cs`) across Linux x64, Windows x64, macOS Universal, Android ARM64, iOS ARM64, and WebGL 2.0 (via Playwright headless Chromium in `.github/scripts/run-web-e2e.mjs`).
4. **`release-package.yml`**: Packages UPM tarballs (`com.aperture.astcenc-<version>.tgz`) and Assets `.zip` archives with SHA-256 checksums on `develop` → `master` merges.

# API Reference

All public types reside in the `Aperture.Astcenc.Runtime` namespace.

---

## `Encoder` — Unified Entry Point

All compression methods accept `EncodeBackend` (default `EncodeBackend.Auto`: prefers GPU when supported, falls back to CPU automatically) and also provide `AstcCompressOptions` struct overloads.

### Capability & Lifecycle

| Method / Property | Description |
| :--- | :--- |
| `Encoder.IsCpuSupported` | Returns `true` if a native or WebAssembly (`Plugins/WebGL/`) `astc-encoder` binary is available on the current platform |
| `Encoder.IsGpuSupported` | Returns `true` if GPU ASTC encoding is supported — either via Compute Shaders + `R32G32B32A32_UInt` UAV (Mobile, Desktop, Unity 6 WebGPU) or the WebGL 2.0 `#version 300 es` Fragment + `GL_RGBA32UI` FBO + PBO pipeline |
| `Encoder.SupportsGpuDirectCopy(blockSize, srgb, isHdr)` | Checks whether the active GPU backend and device support zero-readback hardware ASTC texture delivery (via `CopyTexture` on Native or dual-bound PBO `compressedTexSubImage2D/3D` on WebGL 2.0 with `WEBGL_compressed_texture_astc`; `false` on WebGPU) |
| `Encoder.SupportsGpuDirectCopy(source, options)` | Checks whether a GPU 2D encode can deliver a GPU-resident ASTC texture without CPU readback for this source, format, and effective mip chain |
| `Encoder.IsSupport(Texture texture, EncodeBackend backend = EncodeBackend.Auto)` | Validates texture compatibility for the given backend (GPU accepts non-readable `Texture2D` and non-MSAA `RenderTexture` on Native, WebGL 2.0, and WebGPU) |
| `Encoder.GetTargetAstcFormat(sourceFormat, blockSize, textureType)` | Resolves the target ASTC `GraphicsFormat` (`TextureType.Normal` always resolves to linear `_UNorm`) |
| `Encoder.PreloadGpu(blockSize)` | Warms up the LDR and HDR Fast, Medium, and Full GPU kernels (or `KHR_parallel_shader_compile` GLSL ES 3.00 programs on WebGL 2.0), plus the GPU mipmap generator |
| `Encoder.ReleaseGpuCache()` | On the Unity main thread, releases cached Compute/WebGL2 shader programs, FBO/PBO scratch resources, and idle block buffers |
| `Encoder.ReleaseCpuContextPool()` | Releases all cached native/WASM `AstcContext` instances held by the static CPU pool |

### Compression & Encoding

| Method | Description |
| :--- | :--- |
| `Texture.CompressToTexture(..., backend = EncodeBackend.Auto)` | Compresses a 2D `Texture` / `RenderTexture` into a newly allocated ASTC `Texture2D` (zero-readback on Native & WebGL 2.0 when supported; falls back to WASM CPU on synchronous WebGPU `Auto`; supports `options.FallbackToSoftwareDecompress`) |
| `Texture.CompressToTextureAsync(..., backend = EncodeBackend.Auto)` | Non-blocking async compression across all platforms (zero-readback or `fenceSync` on WebGL 2.0, `AsyncGPUReadback` on Native & Unity 6 WebGPU, worker threads on Native CPU, or frame-yielding WASM on Web CPU; supports `FallbackToSoftwareDecompress` and `CancellationToken`) |
| `Texture2D.Compress(..., backend = EncodeBackend.Auto)` | In-place compression via `Reinitialize` (requires `isReadable == true`; uses GPU zero-readback when `makeNoLongerReadable == true`) |
| `Encoder.Encode(CommandBuffer cmd, source, destination, ...)` | Records GPU ASTC encoding + direct upload (`CopyTexture` on Native, immediate/deferred PBO `compressedTexSubImage2D/3D` on WebGL 2.0) into a `CommandBuffer` (`sourceSlice` / `destSlice`, `sourceMip` / `destMip`, block-aligned `destX` / `destY`) |
| `Texture.CompressTexture(...)` / `CompressTextureAsync(...)` | Compresses all mip levels into unmanaged memory and returns `AstcRaw` (caller must `Dispose()`; hardware-accelerated on WebGL 2.0 & WebGPU even on desktop browsers without hardware ASTC sampling) |
| `Encoder.CompressCubemap(...)` / `CompressCubemapAsync(...)` | Compresses all 6 `Cubemap` faces (and optional mipmaps) via zero-readback GPU (Native / WebGL 2.0), async WebGPU readback, or software-decompress fallback when `options.FallbackToSoftwareDecompress` is `true` |
| `Encoder.CompressTexture2DArray(...)` / `CompressTexture2DArrayAsync(...)` | Compresses all `Texture2DArray` slices (and optional mipmaps) via zero-readback GPU (Native / WebGL 2.0), async WebGPU readback, or software-decompress fallback when `options.FallbackToSoftwareDecompress` is `true` |
| `Encoder.CompressRawPixels(...)` / `CompressRawPixelsAsync(...)` | Compresses raw `NativeArray<byte>` or `byte[]` pixel buffers directly on CPU |
| `Encoder.CompressRawPixelsInto(..., NativeArray<byte> destination)` | Zero-allocation CPU compression directly into a caller-owned `NativeArray<byte>` (uses pooled `AstcContext`) |
| `Texture.EncodeToASTC(...)` / `EncodeToASTCAsync(...)` | Encodes mip 0 only and prepends the standard 16-byte `.astc` file header, returning `byte[]` |
| `Texture.EncodeToKTX(...)` / `EncodeToKTXAsync(...)` | Encodes all mip levels into a standard KTX v1 container (`byte[]`) preserving UNorm/sRGB/HDR metadata |

### Decoding & Loading

| Method | Description |
| :--- | :--- |
| `Texture2D.LoadRawTextureData(AstcRaw raw)` | Uploads unmanaged `AstcRaw` directly into a `Texture2D` without managed copies |
| `Encoder.LoadFromKTX(byte[] ktxData, ...)` / `LoadFromKTXAsync(...)` | Parses a KTX v1 container and creates an ASTC `Texture2D` with full mipmaps (automatically falls back to full-mip CPU/WASM software decompression on non-ASTC devices when `fallbackToSoftwareDecompress` is `true`) |
| `Encoder.Decompress(...)` / `DecompressToTexture(...)` / `DecompressAstcFile(...)` | CPU software decompression of raw ASTC blocks or `.astc` file bytes via native `astc-encoder` |

---

## High-Level Production Utilities

### `AstcCompressionQueue`
Frame-budgeted scheduler for runtime streaming and UGC pipelines:
- Priority queues (`High`, `Normal`, `Low`)
- `MaxGpuTexelsPerFrame` GPU budget and `MaxConcurrentCpuTasks` concurrency cap
- Single-`CommandBuffer` per-frame GPU batching
- Pooled native `AstcContext` with safe `parentContext` table sharing

### `AstcKtxContainer` & `AstcDiskCache`
- **`AstcKtxContainer`**: Reads and writes standard KTX v1 files (`Encode`, `TryDecode`, `LoadTexture`, `LoadTextureAsync`) with full mipmap chains, UNorm/sRGB/HDR metadata, and full-mip CPU/WASM software decompression fallback.
- **`AstcDiskCache`** (`static class`): Persistent on-disk / IndexedDB KTX v1 cache (`TryLoad`, `TryLoadAsync`, `CompressAndSaveAsync`, `LoadOrCompressAsync`) using atomic writes (`File.Replace` on Native, safe temp-write + move + `FS.syncfs` IndexedDB flush on WebGL/WebGPU) and zero-copy `AstcRaw` uploads.

---

## `AstcContext` (Explicit Reusable CPU Context)

All static CPU `Encoder` APIs already reuse pooled native contexts automatically via `AstcContextPool`. Use `AstcContext` directly when you want explicit lifetime ownership or custom `parentContext` sharing across workers:

| Member | Description |
| :--- | :--- |
| `AstcContext.Create(format, textureType, blockSize, quality, threadCount, useAlphaWeight, usePerceptual, alphaScaleRadius, parentContext)` | Allocates a reusable compression context (`threadCount <= 0` auto-selects worker threads) |
| `AstcContext.CreateDecompressor(blockSize, srgb, isHdr, threadCount)` | Allocates a lightweight `DecompressOnly` context for CPU software decoding |
| `context.CompressTexture(texture, textureType)` | Synchronously compresses using this context |
| `context.CompressTextureAsync(texture, textureType, cancellationToken)` | Asynchronously compresses using this context (keep `context` alive until the `Task` completes) |
| `context.Dispose()` | Thread-safely frees the native `astcenc_context` |

---

## `AstcRaw` (Unmanaged Compressed Buffer)

- `Length`: Total compressed byte count
- `IsDisposed`: Whether the buffer has been freed
- `CopyTo(byte[] destination, int destinationOffset = 0)` / `ToArray()`: Copies bytes into a managed array
- `Dispose()`: Thread-safely frees unmanaged memory (always use `using`)

---

## Configuration & Enums

- **`AstcCompressOptions`**: Unified struct with `Default`, `NormalMap`, and `Transparent` presets; exposes `GenerateMipmaps`, `UseAlphaWeight`, `UsePerceptual`, `AlphaScaleRadius`, `UseUnityJobSystem`, `ThreadCount`, and `FallbackToSoftwareDecompress` (default `false`; when `true` on desktop browsers/GPUs without hardware ASTC sampling, encodes via GPU/CPU and software-decompresses all mip levels via CPU/WASM into `RGBA8`/`sRGB` or `RGBA16F`).
- **`EncodeBackend`**: `Auto` (default), `Gpu`, `Cpu`.
- **`TextureType`**: `Default` (color / ORM), `Normal` (`GGGR` swizzle, always linear `_UNorm` output).
- **`BlockSize`** (16 bytes per block, all 6 supported on both CPU and GPU):
  - `ASTC_4x4` (8.00 bpp) · `ASTC_5x5` (5.12 bpp) · `ASTC_6x6` (3.56 bpp) · `ASTC_8x8` (2.00 bpp) · `ASTC_10x10` (1.28 bpp) · `ASTC_12x12` (0.89 bpp)
- **`CompressQuality`**:
  - **CPU**: `Fastest` (`0`), `Fast` (`10`), `Medium` (`60`), `Thorough` (`98`), `VeryThorough` (`99`), `Exhaustive` (`100`)
  - **GPU**: `Fastest`/`Fast` → lightweight `ASTC_FAST_ONLY` kernel; `Medium` → multi-BlockMode + anisotropic grids + dynamic-CCS Dual-Plane + post-quantization endpoint refit + HDR CEM 11 delta modes; `Thorough`–`Exhaustive` → adds 16-seed 2-Partition search
- **`CodecFlags`**: Maps to `astcenc 5.7.1` (`MapNormal`, `UseDecodeUnorm8`, `UseAlphaWeight`, `UsePerceptual`, `DecompressOnly`, `SelfDecompressOnly`, `MapRGBM`).

---

## Supported Input Formats & Target ASTC Mapping

| Input `GraphicsFormat` Category | Supported Formats | `astcenc` Profile | Internal Transfer | Target ASTC `GraphicsFormat` |
| :--- | :--- | :--- | :--- | :--- |
| **LDR 8-bit sRGB** | `R8` / `R8G8` / `R8G8B8` / `R8G8B8A8` / `B8G8R8` / `B8G8R8A8` (`_SRGB`) | `LDR_SRGB` (`LDR` for Normal) | `U8` (4-ch zero-copy) | `RGBA_ASTC{N}X{N}_SRGB` (`_UNorm` for Normal) |
| **LDR 8-bit Linear** | `R8` / `R8G8` / `R8G8B8` / `R8G8B8A8` / `B8G8R8` / `B8G8R8A8` (`_UNorm`) | `LDR` | `U8` (4-ch zero-copy) | `RGBA_ASTC{N}X{N}_UNorm` |
| **LDR 16-bit Linear** | `R16` / `R16G16` / `R16G16B16` / `R16G16B16A16` (`_UNorm`) | `LDR` | `F32` (preserves 16-bit precision) | `RGBA_ASTC{N}X{N}_UNorm` |
| **HDR 16-bit Float** | `R16` / `R16G16` / `R16G16B16` / `R16G16B16A16` (`_SFloat`) | `HDR` | `F16` (4-ch zero-copy) | `RGBA_ASTC{N}X{N}_UFloat` |
| **HDR 32-bit Float** | `R32` / `R32G32` / `R32G32B32` / `R32G32B32A32` (`_SFloat`) | `HDR` | `F32` (4-ch zero-copy) | `RGBA_ASTC{N}X{N}_UFloat` |

> The GPU backend also supports additional 2D `RenderTexture` HDR formats such as `B10G11R11_UFloatPack32` and `E5B9G9R9_UFloatPack32`.

---

## Advanced Examples

### Zero-Allocation Raw Pixel Compression (CPU)

```csharp
using Aperture.Astcenc.Runtime;
using Unity.Collections;
using UnityEngine.Experimental.Rendering;

public bool CompressBufferZeroAlloc(
    NativeArray<byte> rgbaPixels,
    NativeArray<byte> astcOutput,
    int width,
    int height,
    out int bytesWritten)
{
    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    options.Quality = CompressQuality.Fast;

    return Encoder.CompressRawPixelsInto(
        rgbaPixels,
        astcOutput,
        width,
        height,
        GraphicsFormat.R8G8B8A8_SRGB,
        options,
        out bytesWritten);
}
```

### KTX v1 Export & Persistent Disk Cache

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> EncodeAndCacheAsync(Texture2D src, string cachePath)
{
    Texture2D cached = await AstcDiskCache.TryLoadAsync(cachePath);
    if (cached != null)
        return cached;

    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    options.Quality = CompressQuality.Fast;

    // Compresses, writes KTX v1 atomically to cachePath, and returns the GPU-ready ASTC Texture2D
    return await AstcDiskCache.CompressAndSaveAsync(src, cachePath, options);
}

// Or use one-liner load-or-compress with lazy source creation:
public Task<Texture2D> LoadOrCompressAsync(string cachePath, System.Func<Task<Texture>> loadSource)
{
    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    return AstcDiskCache.LoadOrCompressAsync(cachePath, loadSource, options, destroySourceAfterCompress: true);
}
```

### Standard `.astc` File Export (Mip 0)

```csharp
using System.IO;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public void SaveAstcFile(Texture2D src, string path)
{
    byte[] bytes = src.EncodeToASTC(TextureType.Default, BlockSize.ASTC_6x6, CompressQuality.Medium);
    if (bytes != null)
        File.WriteAllBytes(path, bytes);
}
```

### Cross-Browser WebGL 2.0 & Unity 6 WebGPU Streaming (with Desktop Software Fallback)

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> CompressForWebAsync(Texture downloadedOrRendered)
{
    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    options.Quality = CompressQuality.Fast;
    options.GenerateMipmaps = true;
    // Mobile/Apple Silicon browsers receive zero-readback hardware ASTC;
    // desktop Windows/Linux browsers without ASTC hardware automatically GPU-encode
    // and WASM-decompress into RGBA8/sRGB or RGBA16F so one codebase runs everywhere.
    options.FallbackToSoftwareDecompress = true;

    return await downloadedOrRendered.CompressToTextureAsync(options);
}
```

using System;
using System.IO;
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

/// <summary>
/// Built-player end-to-end smoke test runner for Standalone, Mobile (Android/iOS), WebGL 2.0, and Unity 6 WebGPU.
/// Activates in player builds when launched with <c>-astc-e2e</c>, URL query <c>?astc_e2e=1</c>,
/// or when built with the <c>ASTC_CI_E2E</c> scripting define symbol.
/// </summary>
public static class AstcE2ESmokeRunner
{
    private const string LogPrefix = "[ASTC_E2E]";

#if !UNITY_EDITOR
    [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.AfterSceneLoad)]
    private static async void RunIfRequested()
    {
        if (!ShouldRun())
        {
            return;
        }

        string arch = "unknown";
        try
        {
            arch = System.Runtime.InteropServices.RuntimeInformation.ProcessArchitecture.ToString();
        }
        catch
        {
            // RuntimeInformation.ProcessArchitecture may not be populated on older WebGL runtimes.
        }

        Debug.Log($"{LogPrefix} Starting runtime end-to-end verification on platform={Application.platform}, arch={arch}, gfx={SystemInfo.graphicsDeviceType}, gpuSupported={Encoder.IsGpuSupported}, cpuSupported={Encoder.IsCpuSupported}");

        try
        {
            await RunSuiteAsync();
            Debug.Log($"{LogPrefix} ASTC_E2E_PASSED");
            QuitPlayer(0);
        }
        catch (Exception ex)
        {
            Debug.LogError($"{LogPrefix} ASTC_E2E_FAILED: {ex}");
            QuitPlayer(1);
        }
    }

    private static bool ShouldRun()
    {
#if ASTC_CI_E2E
        return true;
#else
        string url = Application.absoluteURL;
        if (!string.IsNullOrEmpty(url) && url.IndexOf("astc_e2e", StringComparison.OrdinalIgnoreCase) >= 0)
        {
            return true;
        }

        try
        {
            string[] args = Environment.GetCommandLineArgs();
            for (int i = 0; i < args.Length; i++)
            {
                if (string.Equals(args[i], "-astc-e2e", StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
        }
        catch
        {
            // Ignore on sandboxed Web runtimes that do not expose process command-line arguments.
        }
        return false;
#endif
    }

    private static void QuitPlayer(int exitCode)
    {
#if !UNITY_WEBGL || UNITY_EDITOR
        Application.Quit(exitCode);
#endif
    }
#endif

    public static async Task RunSuiteAsync()
    {
        VerifyIsSupport();
        await VerifyAllBlockSizesAsync();
        await VerifyEncodeToAstcAndKtxRoundTripAsync();
        await VerifyNonSquareMipmapsAsync();
        await VerifyNormalAndMultiFormatsAsync();
        await VerifyCompressToTextureAndFallbackAsync();
        await VerifyCompressionQueueAsync();
        VerifyInPlaceCompressIfSupported();
    }

    private static void AssertTrue(bool condition, string message)
    {
        if (!condition)
        {
            throw new InvalidOperationException($"Assertion failed: {message}");
        }
    }

    private static Texture2D CreateProceduralTexture(int width, int height, TextureFormat format, bool mipChain, bool linear = false)
    {
        Texture2D tex = new Texture2D(width, height, format, mipChain, linear);
        Color[] pixels = new Color[width * height];
        for (int y = 0; y < height; y++)
        {
            for (int x = 0; x < width; x++)
            {
                pixels[y * width + x] = new Color(
                    (float)x / Math.Max(1, width - 1),
                    (float)y / Math.Max(1, height - 1),
                    ((x ^ y) & 0xFF) / 255.0f,
                    0.75f);
            }
        }
        tex.SetPixels(pixels);
        tex.Apply(mipChain, false);
        return tex;
    }

    private static int ExpectedCompressedBytes(int width, int height, int mipCount, int blockDim)
    {
        int total = 0;
        for (int i = 0; i < mipCount; i++)
        {
            int mw = Math.Max(1, width >> i);
            int mh = Math.Max(1, height >> i);
            int bx = (mw + blockDim - 1) / blockDim;
            int by = (mh + blockDim - 1) / blockDim;
            total += bx * by * 16;
        }
        return total;
    }

    private static bool SupportsHardwareAstc6x6()
    {
#if UNITY_2023_2_OR_NEWER
        return SystemInfo.IsFormatSupported(GraphicsFormat.RGBA_ASTC6X6_UNorm, GraphicsFormatUsage.Sample);
#else
        return SystemInfo.IsFormatSupported(GraphicsFormat.RGBA_ASTC6X6_UNorm, FormatUsage.Sample);
#endif
    }

    private static void VerifyIsSupport()
    {
        AssertTrue(!Encoder.IsSupport(null), "Null texture must not be supported.");
        AssertTrue(Encoder.IsCpuSupported, "CPU/WASM backend must be supported on all active target platforms.");

        Texture2D readable = CreateProceduralTexture(16, 16, TextureFormat.RGBA32, false);
        try
        {
            AssertTrue(Encoder.IsSupport(readable, EncodeBackend.Cpu), "Readable RGBA32 texture must be supported on CPU backend.");
            if (Encoder.IsGpuSupported)
            {
                AssertTrue(Encoder.IsSupport(readable, EncodeBackend.Gpu), "RGBA32 texture must be supported on GPU backend.");
            }
            readable.Apply(false, true);
            AssertTrue(!Encoder.IsSupport(readable, EncodeBackend.Cpu), "Non-readable texture must not be supported on CPU backend.");
            if (Encoder.IsGpuSupported)
            {
                AssertTrue(Encoder.IsSupport(readable, EncodeBackend.Gpu), "Non-readable Texture2D must remain supported on GPU backend.");
            }
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(readable);
        }
    }

    private static async Task VerifyAllBlockSizesAsync()
    {
        (BlockSize size, int dim)[] cases =
        {
            (BlockSize.ASTC_4x4, 4),
            (BlockSize.ASTC_5x5, 5),
            (BlockSize.ASTC_6x6, 6),
            (BlockSize.ASTC_8x8, 8),
            (BlockSize.ASTC_10x10, 10),
            (BlockSize.ASTC_12x12, 12),
        };

        Texture2D tex = CreateProceduralTexture(32, 32, TextureFormat.RGBA32, false, linear: true);
        try
        {
            foreach (var (blockSize, dim) in cases)
            {
                int expected = ExpectedCompressedBytes(32, 32, 1, dim);

                using (AstcRaw cpuRaw = await tex.CompressTextureAsync(TextureType.Default, blockSize, CompressQuality.Fastest, backend: EncodeBackend.Cpu))
                {
                    AssertTrue(cpuRaw != null, $"CPU CompressTextureAsync returned null for {blockSize}.");
                    AssertTrue(cpuRaw.Length == expected, $"CPU {blockSize}: expected {expected} bytes, got {cpuRaw.Length}.");

                    byte[] decoded = Encoder.Decompress(cpuRaw, 32, 32, blockSize, srgb: false, isHdr: false, outputBitness: 8);
                    AssertTrue(decoded != null && decoded.Length == 32 * 32 * 4, $"CPU Decompress failed for {blockSize}.");
                }

                if (Encoder.IsGpuSupported)
                {
                    var gpuOpts = AstcCompressOptions.Default;
                    gpuOpts.Backend = EncodeBackend.Gpu;
                    gpuOpts.BlockSize = blockSize;
                    gpuOpts.Quality = CompressQuality.Fast;
                    gpuOpts.IncludeMipmaps = false;

                    using (AstcRaw gpuRaw = await tex.CompressTextureAsync(gpuOpts))
                    {
                        AssertTrue(gpuRaw != null, $"GPU CompressTextureAsync returned null for {blockSize}.");
                        AssertTrue(gpuRaw.Length == expected, $"GPU {blockSize}: expected {expected} bytes, got {gpuRaw.Length}.");

                        byte[] gpuDecoded = Encoder.Decompress(gpuRaw, 32, 32, blockSize, srgb: false, isHdr: false, outputBitness: 8);
                        AssertTrue(gpuDecoded != null && gpuDecoded.Length == 32 * 32 * 4, $"GPU cross-decompress failed for {blockSize}.");
                    }
                }
            }

            // Verify synchronous EncodeBackend.Auto works across all platforms (including WebGPU sync Auto -> CPU fallback).
            var autoOpts = AstcCompressOptions.Default;
            autoOpts.Backend = EncodeBackend.Auto;
            autoOpts.BlockSize = BlockSize.ASTC_6x6;
            autoOpts.Quality = CompressQuality.Fast;
            autoOpts.IncludeMipmaps = false;
            using (AstcRaw autoRaw = tex.CompressTexture(autoOpts))
            {
                int expected6x6 = ExpectedCompressedBytes(32, 32, 1, 6);
                AssertTrue(autoRaw != null && autoRaw.Length == expected6x6, "Synchronous EncodeBackend.Auto CompressTexture failed.");
            }
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(tex);
        }
    }

    private static async Task VerifyEncodeToAstcAndKtxRoundTripAsync()
    {
        const int width = 37;
        const int height = 23;
        Texture2D tex = CreateProceduralTexture(width, height, TextureFormat.RGBA32, true, linear: true);
        try
        {
            byte[] encoded = await tex.EncodeToASTCAsync(TextureType.Default, BlockSize.ASTC_6x6, CompressQuality.Fast, backend: EncodeBackend.Auto);
            int expectedPayload = ExpectedCompressedBytes(width, height, 1, 6);
            AssertTrue(encoded != null, "EncodeToASTCAsync returned null.");
            AssertTrue(encoded.Length == AstcHeader.HeaderSize + expectedPayload, $"Expected {AstcHeader.HeaderSize + expectedPayload} bytes, got {encoded.Length}.");

            AssertTrue(AstcHeader.TryParse(encoded, 0, out uint bx, out uint by, out uint bz, out int w, out int h, out int d), "AstcHeader.TryParse failed.");
            AssertTrue(bx == 6 && by == 6 && bz == 1, $"Invalid header block dims: {bx}x{by}x{bz}.");
            AssertTrue(w == width && h == height && d == 1, $"Invalid header image dims: {w}x{h}x{d}.");

            var ktxOptions = AstcCompressOptions.Default;
            ktxOptions.BlockSize = BlockSize.ASTC_6x6;
            ktxOptions.Quality = CompressQuality.Fast;
            ktxOptions.IncludeMipmaps = true;
            ktxOptions.Backend = EncodeBackend.Auto;

            byte[] ktx = await tex.EncodeToKTXAsync(ktxOptions);
            AssertTrue(ktx != null, "EncodeToKTXAsync returned null.");
            AssertTrue(AstcKtxContainer.TryDecode(ktx, out KtxAstcData decoded), "KTX container decode failed.");
            AssertTrue(decoded.Width == width && decoded.Height == height && decoded.MipCount == tex.mipmapCount, "KTX decoded metadata mismatch.");
            AssertTrue(decoded.RawAstcPayload.Length == ExpectedCompressedBytes(width, height, tex.mipmapCount, 6), "KTX decoded payload length mismatch.");

            Texture2D loadedKtxTex = await AstcKtxContainer.LoadTextureAsync(ktx, makeNoLongerReadable: false, textureName: "E2E_KTX");
            try
            {
                AssertTrue(loadedKtxTex != null, "AstcKtxContainer.LoadTextureAsync returned null.");
                AssertTrue(loadedKtxTex.width == width && loadedKtxTex.height == height, "Loaded KTX texture dimensions mismatch.");
                AssertTrue(loadedKtxTex.mipmapCount == tex.mipmapCount, $"Expected loaded KTX mipmapCount={tex.mipmapCount}, got {loadedKtxTex.mipmapCount}.");
            }
            finally
            {
                if (loadedKtxTex != null)
                    UnityEngine.Object.DestroyImmediate(loadedKtxTex);
            }

            if (!string.IsNullOrEmpty(Application.persistentDataPath))
            {
                string cachePath = Path.Combine(Application.persistentDataPath, "astc_e2e_cache_test.ktx");
                try
                {
                    if (File.Exists(cachePath))
                        File.Delete(cachePath);

                    var cacheOpts = ktxOptions;
                    cacheOpts.MakeNoLongerReadable = false;
                    cacheOpts.FallbackToSoftwareDecompress = true;
                    Texture2D saved = await AstcDiskCache.CompressAndSaveAsync(tex, cachePath, cacheOpts);
                    try
                    {
                        AssertTrue(saved != null, "AstcDiskCache.CompressAndSaveAsync returned null.");
                        AssertTrue(File.Exists(cachePath), "AstcDiskCache file was not written.");
                    }
                    finally
                    {
                        if (saved != null)
                            UnityEngine.Object.DestroyImmediate(saved);
                    }

                    Texture2D reloaded = await AstcDiskCache.TryLoadAsync(cachePath, makeNoLongerReadable: false);
                    try
                    {
                        AssertTrue(reloaded != null, "AstcDiskCache.TryLoadAsync returned null.");
                        AssertTrue(reloaded.width == width && reloaded.height == height, "Reloaded cached KTX dimensions mismatch.");
                    }
                    finally
                    {
                        if (reloaded != null)
                            UnityEngine.Object.DestroyImmediate(reloaded);
                    }
                }
                finally
                {
                    if (File.Exists(cachePath))
                        File.Delete(cachePath);
                }
            }
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(tex);
        }
    }

    private static async Task VerifyNonSquareMipmapsAsync()
    {
        Texture2D tex = CreateProceduralTexture(64, 32, TextureFormat.RGBA32, true);
        try
        {
            AssertTrue(tex.mipmapCount > 1, "Expected mipmapCount > 1 for mipmapped texture.");
            int expected = ExpectedCompressedBytes(64, 32, tex.mipmapCount, 6);
            var opts = AstcCompressOptions.Default;
            opts.BlockSize = BlockSize.ASTC_6x6;
            opts.Quality = CompressQuality.Fast;
            opts.IncludeMipmaps = true;
            opts.Backend = EncodeBackend.Auto;

            using (AstcRaw raw = await tex.CompressTextureAsync(opts))
            {
                AssertTrue(raw != null, "Mipmapped non-square CompressTextureAsync returned null.");
                AssertTrue(raw.Length == expected, $"Mipmapped non-square expected {expected} bytes, got {raw.Length}.");
            }
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(tex);
        }
    }

    private static async Task VerifyNormalAndMultiFormatsAsync()
    {
        (TextureFormat fmt, TextureType type, bool linear)[] cases =
        {
            (TextureFormat.RGBA32, TextureType.Normal, true),
            (TextureFormat.RGB24, TextureType.Default, false),
            (TextureFormat.R8, TextureType.Default, true),
            (TextureFormat.RGBAHalf, TextureType.Default, true),
            (TextureFormat.RGBAFloat, TextureType.Default, true),
        };

        foreach (var (fmt, type, linear) in cases)
        {
            Texture2D tex = CreateProceduralTexture(16, 16, fmt, false, linear);
            try
            {
                AssertTrue(Encoder.IsSupport(tex, EncodeBackend.Cpu), $"Expected format {fmt} ({tex.graphicsFormat}) to be supported.");
                using (AstcRaw raw = await tex.CompressTextureAsync(type, BlockSize.ASTC_4x4, CompressQuality.Fastest, backend: EncodeBackend.Cpu))
                {
                    int expected = ExpectedCompressedBytes(16, 16, 1, 4);
                    AssertTrue(raw != null && raw.Length == expected, $"Format {fmt} ({type}) failed async CPU compression.");
                }
            }
            finally
            {
                UnityEngine.Object.DestroyImmediate(tex);
            }
        }
    }

    private static async Task VerifyCompressToTextureAndFallbackAsync()
    {
        Texture2D tex = CreateProceduralTexture(32, 32, TextureFormat.RGBA32, true, linear: true);
        try
        {
            var opts = AstcCompressOptions.Default;
            opts.BlockSize = BlockSize.ASTC_6x6;
            opts.Quality = CompressQuality.Fast;
            opts.IncludeMipmaps = true;
            opts.MakeNoLongerReadable = false;
            opts.FallbackToSoftwareDecompress = true;
            opts.Backend = EncodeBackend.Auto;

            Texture2D compressedOrFallback = await tex.CompressToTextureAsync(opts);
            try
            {
                AssertTrue(compressedOrFallback != null, "CompressToTextureAsync with FallbackToSoftwareDecompress=true returned null.");
                AssertTrue(compressedOrFallback.width == 32 && compressedOrFallback.height == 32, "CompressToTextureAsync dimensions mismatch.");
                AssertTrue(compressedOrFallback.mipmapCount == tex.mipmapCount, $"Expected mipmapCount={tex.mipmapCount}, got {compressedOrFallback.mipmapCount}.");
                if (SupportsHardwareAstc6x6())
                {
                    AssertTrue(compressedOrFallback.graphicsFormat == GraphicsFormat.RGBA_ASTC6X6_UNorm,
                        $"Expected hardware ASTC format RGBA_ASTC6X6_UNorm, got {compressedOrFallback.graphicsFormat}.");
                }
                else
                {
                    AssertTrue(compressedOrFallback.graphicsFormat == GraphicsFormat.R8G8B8A8_UNorm,
                        $"Expected software-decompressed RGBA8 format R8G8B8A8_UNorm, got {compressedOrFallback.graphicsFormat}.");
                }
            }
            finally
            {
                if (compressedOrFallback != null)
                    UnityEngine.Object.DestroyImmediate(compressedOrFallback);
            }
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(tex);
        }

        if (Encoder.IsGpuSupported)
        {
            RenderTexture rt = new RenderTexture(32, 32, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
            rt.Create();
            try
            {
                var rtOpts = AstcCompressOptions.Default;
                rtOpts.Backend = EncodeBackend.Gpu;
                rtOpts.BlockSize = BlockSize.ASTC_4x4;
                rtOpts.Quality = CompressQuality.Fast;
                rtOpts.GenerateMipmaps = true;
                rtOpts.FallbackToSoftwareDecompress = true;
                rtOpts.MakeNoLongerReadable = false;

                Texture2D rtOut = await rt.CompressToTextureAsync(rtOpts);
                try
                {
                    AssertTrue(rtOut != null, "RenderTexture CompressToTextureAsync (GenerateMipmaps + Fallback) returned null.");
                    AssertTrue(rtOut.width == 32 && rtOut.height == 32 && rtOut.mipmapCount == 6,
                        $"Expected 32x32 6-mip texture from RenderTexture, got {rtOut.width}x{rtOut.height} mips={rtOut.mipmapCount}.");
                }
                finally
                {
                    if (rtOut != null)
                        UnityEngine.Object.DestroyImmediate(rtOut);
                }
            }
            finally
            {
                rt.Release();
                UnityEngine.Object.DestroyImmediate(rt);
            }
        }
    }

    private static async Task VerifyCompressionQueueAsync()
    {
        Texture2D texA = CreateProceduralTexture(24, 24, TextureFormat.RGBA32, false, linear: true);
        Texture2D texB = CreateProceduralTexture(24, 24, TextureFormat.RGBA32, true, linear: true);
        using var queue = new AstcCompressionQueue();
        try
        {
            var rawOpts = AstcCompressOptions.Default;
            rawOpts.BlockSize = BlockSize.ASTC_6x6;
            rawOpts.Quality = CompressQuality.Fast;
            rawOpts.IncludeMipmaps = false;

            var texOpts = AstcCompressOptions.Default;
            texOpts.BlockSize = BlockSize.ASTC_6x6;
            texOpts.Quality = CompressQuality.Fast;
            texOpts.IncludeMipmaps = true;
            texOpts.FallbackToSoftwareDecompress = true;
            texOpts.MakeNoLongerReadable = false;

            Task<AstcRaw> rawTask = queue.EnqueueToRaw(texA, rawOpts, AstcTaskPriority.Normal);
            Task<Texture2D> texTask = queue.EnqueueToTexture(texB, texOpts, AstcTaskPriority.High);

            int maxFrames = 600;
            while ((!rawTask.IsCompleted || !texTask.IsCompleted) && maxFrames-- > 0)
            {
                queue.ProcessFrame();
                await Task.Yield();
            }

            AssertTrue(rawTask.IsCompleted && texTask.IsCompleted, "AstcCompressionQueue tasks timed out.");
            using (AstcRaw raw = await rawTask)
            {
                AssertTrue(raw != null && raw.Length == ExpectedCompressedBytes(24, 24, 1, 6), "Queue EnqueueToRaw returned unexpected byte length.");
            }

            Texture2D queuedTex = await texTask;
            try
            {
                AssertTrue(queuedTex != null && queuedTex.width == 24 && queuedTex.height == 24, "Queue EnqueueToTexture returned invalid texture.");
            }
            finally
            {
                if (queuedTex != null)
                    UnityEngine.Object.DestroyImmediate(queuedTex);
            }
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(texA);
            UnityEngine.Object.DestroyImmediate(texB);
        }
    }

    private static void VerifyInPlaceCompressIfSupported()
    {
        if (!SupportsHardwareAstc6x6())
        {
            Debug.Log($"{LogPrefix} Skipping hardware ASTC in-place Compress check (ASTC GPU sampling unsupported in current graphics mode: {SystemInfo.graphicsDeviceType}).");
            return;
        }

        Texture2D tex = CreateProceduralTexture(32, 32, TextureFormat.RGBA32, false, linear: true);
        try
        {
            bool ok = tex.Compress(TextureType.Default, BlockSize.ASTC_6x6, CompressQuality.Fastest, makeNoLongerReadable: true, backend: EncodeBackend.Auto);
            AssertTrue(ok, "In-place Texture2D.Compress returned false.");
            AssertTrue(tex.graphicsFormat == GraphicsFormat.RGBA_ASTC6X6_UNorm, $"Expected RGBA_ASTC6X6_UNorm, got {tex.graphicsFormat}.");
            AssertTrue(!tex.isReadable, "Expected texture to be non-readable after makeNoLongerReadable=true.");
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(tex);
        }
    }
}

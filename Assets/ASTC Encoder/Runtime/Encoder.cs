using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    public static class Encoder
    {
        internal static bool GetBlockSize(BlockSize size, out uint x, out uint y, out uint z)
        {
            switch (size)
            {
                case AstcEnumValues.Block4x4:
                    x = y = 4;
                    z = 1;
                    return true;
                case AstcEnumValues.Block5x5:
                    x = y = 5;
                    z = 1;
                    return true;
                case AstcEnumValues.Block6x6:
                    x = y = 6;
                    z = 1;
                    return true;
                case AstcEnumValues.Block8x8:
                    x = y = 8;
                    z = 1;
                    return true;
                case AstcEnumValues.Block10x10:
                    x = y = 10;
                    z = 1;
                    return true;
                case AstcEnumValues.Block12x12:
                    x = y = 12;
                    z = 1;
                    return true;
            }
            x = y = z = 0;
            return false;
        }

        internal static GraphicsFormat FitAstcGraphicsFormat(GraphicsFormat graphicsFormat, BlockSize blockSize, TextureType textureType = TextureType.Default)
        {
            switch (graphicsFormat)
            {
                case GraphicsFormat.R8_SRGB:
                case GraphicsFormat.R8G8_SRGB:
                case GraphicsFormat.R8G8B8_SRGB:
                case GraphicsFormat.R8G8B8A8_SRGB:

                case GraphicsFormat.B8G8R8_SRGB:
                case GraphicsFormat.B8G8R8A8_SRGB:
                    if (textureType == TextureType.Normal)
                    {
                        goto case GraphicsFormat.R8G8B8A8_UNorm;
                    }
                    {
                        switch (blockSize)
                        {
                            case AstcEnumValues.Block4x4:
                                return GraphicsFormat.RGBA_ASTC4X4_SRGB;
                            case AstcEnumValues.Block5x5:
                                return GraphicsFormat.RGBA_ASTC5X5_SRGB;
                            case AstcEnumValues.Block6x6:
                                return GraphicsFormat.RGBA_ASTC6X6_SRGB;
                            case AstcEnumValues.Block8x8:
                                return GraphicsFormat.RGBA_ASTC8X8_SRGB;
                            case AstcEnumValues.Block10x10:
                                return GraphicsFormat.RGBA_ASTC10X10_SRGB;
                            case AstcEnumValues.Block12x12:
                                return GraphicsFormat.RGBA_ASTC12X12_SRGB;
                        }
                    }
                    break;
                case GraphicsFormat.R8_UNorm:
                case GraphicsFormat.R8G8_UNorm:
                case GraphicsFormat.R8G8B8_UNorm:
                case GraphicsFormat.R8G8B8A8_UNorm:
                case GraphicsFormat.B8G8R8_UNorm:
                case GraphicsFormat.B8G8R8A8_UNorm:

                case GraphicsFormat.R16_UNorm:
                case GraphicsFormat.R16G16_UNorm:
                case GraphicsFormat.R16G16B16_UNorm:
                case GraphicsFormat.R16G16B16A16_UNorm:
                    switch (blockSize)
                    {
                        case AstcEnumValues.Block4x4:
                            return GraphicsFormat.RGBA_ASTC4X4_UNorm;
                        case AstcEnumValues.Block5x5:
                            return GraphicsFormat.RGBA_ASTC5X5_UNorm;
                        case AstcEnumValues.Block6x6:
                            return GraphicsFormat.RGBA_ASTC6X6_UNorm;
                        case AstcEnumValues.Block8x8:
                            return GraphicsFormat.RGBA_ASTC8X8_UNorm;
                        case AstcEnumValues.Block10x10:
                            return GraphicsFormat.RGBA_ASTC10X10_UNorm;
                        case AstcEnumValues.Block12x12:
                            return GraphicsFormat.RGBA_ASTC12X12_UNorm;
                    }
                    break;
                case GraphicsFormat.R16_SFloat:
                case GraphicsFormat.R16G16_SFloat:
                case GraphicsFormat.R16G16B16_SFloat:
                case GraphicsFormat.R16G16B16A16_SFloat:

                case GraphicsFormat.R32_SFloat:
                case GraphicsFormat.R32G32_SFloat:
                case GraphicsFormat.R32G32B32_SFloat:
                case GraphicsFormat.R32G32B32A32_SFloat:
                    if (textureType == TextureType.Normal)
                    {
                        goto case GraphicsFormat.R8G8B8A8_UNorm;
                    }
                    switch (blockSize)
                    {
                        case AstcEnumValues.Block4x4:
                            return GraphicsFormat.RGBA_ASTC4X4_UFloat;
                        case AstcEnumValues.Block5x5:
                            return GraphicsFormat.RGBA_ASTC5X5_UFloat;
                        case AstcEnumValues.Block6x6:
                            return GraphicsFormat.RGBA_ASTC6X6_UFloat;
                        case AstcEnumValues.Block8x8:
                            return GraphicsFormat.RGBA_ASTC8X8_UFloat;
                        case AstcEnumValues.Block10x10:
                            return GraphicsFormat.RGBA_ASTC10X10_UFloat;
                        case AstcEnumValues.Block12x12:
                            return GraphicsFormat.RGBA_ASTC12X12_UFloat;
                    }
                    break;
            }
            throw new ArgumentException($"Unsupported ASTC format mapping: GraphicsFormat={graphicsFormat}, BlockSize={blockSize}");
        }

        /// <summary>
        /// Resolves the target ASTC <see cref="GraphicsFormat"/> for a given source format, block size, and texture type.
        /// Normal maps always resolve to linear UNorm ASTC regardless of sRGB or float source format.
        /// </summary>
        public static GraphicsFormat GetTargetAstcFormat(GraphicsFormat sourceFormat, BlockSize blockSize, TextureType textureType = TextureType.Default)
        {
            return AstcGpuBackend.ResolveTargetAstcFormat(sourceFormat, textureType, blockSize, out _, out _);
        }

        internal static bool CanCreateAstcTexture(GraphicsFormat format)
        {
#if UNITY_2023_2_OR_NEWER
            return SystemInfo.IsFormatSupported(format, GraphicsFormatUsage.Sample);
#else
            return SystemInfo.IsFormatSupported(format, FormatUsage.Sample);
#endif
        }

        internal static bool IsFullMipChain(int width, int height, int mipCount)
        {
            if (mipCount <= 1)
                return true;

            int maxDim = Math.Max(width, height);
            int expectedMips = 1;
            while (maxDim > 1)
            {
                maxDim >>= 1;
                expectedMips++;
            }
            return mipCount == expectedMips;
        }

        private static bool UseWebGLGpu => AstcWebGLGpuBackend.IsActivePlatform;

        private static bool IsSyncGpuSupported =>
            UseWebGLGpu ? AstcWebGLGpuBackend.IsSupported : AstcGpuBackend.SupportsSyncEncode;

        private static bool IsGpuInputSupported(Texture texture) =>
            UseWebGLGpu ? AstcWebGLGpuBackend.IsInputSupported(texture) : AstcGpuBackend.IsInputSupported(texture);

        public static bool IsGpuSupported =>
            UseWebGLGpu ? AstcWebGLGpuBackend.IsSupported : AstcGpuBackend.IsSupported;

        public static bool IsCpuSupported => AstcCpuBackend.IsSupported;

        /// <summary>Checks device and format support, without checking a texture's mip dimensions.</summary>
        public static bool SupportsGpuDirectCopy(BlockSize blockSize, bool srgb = false, bool isHdr = false)
        {
            return UseWebGLGpu
                ? AstcWebGLGpuBackend.SupportsDirectCopy(blockSize, srgb, isHdr)
                : AstcGpuBackend.SupportsDirectCopy(blockSize, srgb, isHdr);
        }

        /// <summary>Checks whether texture compression with these dimensions and mip options can deliver a GPU-resident texture without readback.</summary>
        public static bool SupportsGpuDirectCopy(Texture source, AstcCompressOptions options)
        {
            return UseWebGLGpu
                ? AstcWebGLGpuBackend.CanUseDirectCompress(source, options.TextureType, options.BlockSize,
                    options.IncludeMipmaps, options.GenerateMipmaps, out _, out _, out _)
                : AstcGpuBackend.CanUseDirectCompress(source, options.TextureType, options.BlockSize,
                    options.IncludeMipmaps, options.GenerateMipmaps, out _, out _, out _, allowGlesTail: true);
        }

        public static void PreloadGpu(BlockSize blockSize = AstcEnumValues.DefaultBlockSize)
        {
            if (UseWebGLGpu)
                AstcWebGLGpuBackend.Preload(blockSize);
            else
                AstcGpuBackend.Preload(blockSize);
        }

        public static void ReleaseGpuCache()
        {
            if (UseWebGLGpu)
                AstcWebGLGpuBackend.ReleaseCache();
            else
                AstcGpuBackend.ReleaseCache();
        }

        /// <summary>
        /// Releases all cached native CPU <see cref="AstcContext"/> instances held by the internal static pool.
        /// Safe to call even while background CPU compressions are in flight (in-flight parent tables are retired lazily).
        /// </summary>
        public static void ReleaseCpuContextPool()
        {
            AstcContextPool.ReleaseAll();
        }

        public static bool IsSupport(Texture texture, EncodeBackend backend = EncodeBackend.Auto)
        {
            bool gpuOk = IsGpuSupported && IsGpuInputSupported(texture);
            bool cpuOk = AstcCpuBackend.IsSupported && AstcCpuBackend.IsInputSupported(texture);
            return backend switch
            {
                EncodeBackend.Cpu => cpuOk,
                EncodeBackend.Gpu => gpuOk,
                EncodeBackend.Auto => gpuOk || cpuOk,
                _ => false,
            };
        }

        private static bool ShouldUseGpuSync(Texture texture, EncodeBackend backend)
        {
            return backend switch
            {
                EncodeBackend.Gpu => true,
                EncodeBackend.Auto => IsSyncGpuSupported && IsGpuInputSupported(texture),
                _ => false,
            };
        }

        private static bool ShouldUseGpuAsync(Texture texture, EncodeBackend backend)
        {
            return backend switch
            {
                EncodeBackend.Gpu => true,
                EncodeBackend.Auto => IsGpuSupported && IsGpuInputSupported(texture),
                _ => false,
            };
        }

        private static AstcRaw CompressTextureGpuSync(
            Texture inputTexture,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
            return UseWebGLGpu
                ? AstcWebGLGpuBackend.CompressTextureSync(inputTexture, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps)
                : AstcGpuBackend.CompressTextureSync(inputTexture, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps);
        }

        private static Task<AstcRaw> CompressTextureGpuAsync(
            Texture inputTexture,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken,
            bool generateMipmaps = false)
        {
            return UseWebGLGpu
                ? AstcWebGLGpuBackend.CompressTextureAsync(inputTexture, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps)
                : AstcGpuBackend.CompressTextureAsync(inputTexture, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps);
        }

        private static Texture2D CompressToTextureGpuSync(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
            return UseWebGLGpu
                ? AstcWebGLGpuBackend.CompressToTexture(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps)
                : AstcGpuBackend.CompressToTexture(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps);
        }

        private static Task<Texture2D> CompressToTextureGpuAsync(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken,
            bool generateMipmaps = false,
            bool makeNoLongerReadable = true)
        {
            return UseWebGLGpu
                ? AstcWebGLGpuBackend.CompressToTextureAsync(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps)
                : AstcGpuBackend.CompressToTextureAsync(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps, makeNoLongerReadable);
        }

        private static bool CompressInPlaceGpu(
            Texture2D inputTexture,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool makeNoLongerReadable,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
            return UseWebGLGpu
                ? AstcWebGLGpuBackend.CompressInPlace(inputTexture, textureType, blockSize, quality, makeNoLongerReadable, useAlphaWeight, generateMipmaps)
                : AstcGpuBackend.CompressInPlace(inputTexture, textureType, blockSize, quality, makeNoLongerReadable, useAlphaWeight, generateMipmaps);
        }

        private static void LogUnsupportedNonReadableFallbackError(string caller)
        {
            if (AstcGpuBackend.IsWebGpuDevice)
            {
                Debug.LogError($"Synchronous {caller} on WebGPU cannot read back non-readable textures or RenderTextures on the browser single-threaded event loop. Use the *Async APIs or AstcCompressionQueue instead.");
            }
            else
            {
                Debug.LogError("CPU backend only supports readable Texture2D. Use EncodeBackend.Gpu or EncodeBackend.Auto for RenderTexture inputs.");
            }
        }

        private static bool CanFallbackToCpu(Texture texture, EncodeBackend backend)
        {
            return backend == EncodeBackend.Auto
                && AstcCpuBackend.IsSupported
                && AstcCpuBackend.IsInputSupported(texture);
        }

        /// <summary>
        /// Compress the inputTexture and return the compressed data by AstcRaw, you should call Dispose() for the AstcRaw after use.
        /// </summary>
        public static AstcRaw CompressTexture(this Texture2D inputTexture, TextureType textureType, BlockSize blockSize, CompressQuality quality, int threadCount = 1, bool useAlphaWeight = false, EncodeBackend backend = EncodeBackend.Auto)
        {
            if (ShouldUseGpuSync(inputTexture, backend))
            {
                AstcRaw gpuRaw = CompressTextureGpuSync(inputTexture, textureType, blockSize, quality, includeMipmaps: true, useAlphaWeight: useAlphaWeight);
                if (gpuRaw != null || !CanFallbackToCpu(inputTexture, backend))
                    return gpuRaw;
            }

            return AstcCpuBackend.CompressTextureSync(inputTexture, textureType, blockSize, quality, threadCount: threadCount, includeMipmaps: true, useAlphaWeight: useAlphaWeight);
        }

        /// <summary>
        /// Compresses a Texture2D or RenderTexture using an <see cref="AstcCompressOptions"/> configuration struct.
        /// Call Dispose() on the returned AstcRaw after use.
        /// </summary>
        public static AstcRaw CompressTexture(this Texture inputTexture, AstcCompressOptions options)
        {
            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            if (ShouldUseGpuSync(inputTexture, options.Backend))
            {
                AstcRaw gpuRaw = CompressTextureGpuSync(inputTexture, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, options.GenerateMipmaps);
                if (gpuRaw != null || !CanFallbackToCpu(inputTexture, options.Backend))
                    return gpuRaw;
            }

            if (inputTexture is Texture2D tex2d && tex2d.isReadable)
            {
                return AstcCpuBackend.CompressTextureSync(tex2d, options.TextureType, options.BlockSize, options.Quality, options.ThreadCount, options.IncludeMipmaps, options.UseAlphaWeight, options.UsePerceptual, options.AlphaScaleRadius, options.UseUnityJobSystem);
            }

            if (inputTexture is Texture2D nonReadableTex)
            {
                return AstcCpuBackend.CompressTextureSync(nonReadableTex, options.TextureType, options.BlockSize, options.Quality, options.ThreadCount, options.IncludeMipmaps, options.UseAlphaWeight, options.UsePerceptual, options.AlphaScaleRadius, options.UseUnityJobSystem);
            }

            LogUnsupportedNonReadableFallbackError(nameof(CompressTexture));
            return null;
        }

        /// <summary>
        /// Compresses a RenderTexture on the GPU and returns raw ASTC bytes. Call Dispose() on the returned AstcRaw after use.
        /// </summary>
        public static AstcRaw CompressTexture(this RenderTexture inputTexture, TextureType textureType = TextureType.Default, BlockSize blockSize = AstcEnumValues.DefaultBlockSize, CompressQuality quality = AstcEnumValues.DefaultFastQuality, bool includeMipmaps = true, bool useAlphaWeight = false)
        {
            return CompressTextureGpuSync(inputTexture, textureType, blockSize, quality, includeMipmaps, useAlphaWeight);
        }

        /// <summary>
        /// Compresses a Texture2D asynchronously on GPU AsyncGPUReadback/fenceSync or CPU worker/frame-yielding slices depending on backend.
        /// You should call Dispose() on the returned AstcRaw after use.
        /// </summary>
        public static async Task<AstcRaw> CompressTextureAsync(this Texture2D inputTexture, TextureType textureType = TextureType.Default, BlockSize blockSize = AstcEnumValues.DefaultBlockSize, CompressQuality quality = AstcEnumValues.DefaultFastQuality, int threadCount = 0, bool useAlphaWeight = false, CancellationToken cancellationToken = default, EncodeBackend backend = EncodeBackend.Auto)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException(cancellationToken);
            }

            if (ShouldUseGpuAsync(inputTexture, backend))
            {
                AstcRaw gpuRaw = await CompressTextureGpuAsync(inputTexture, textureType, blockSize, quality, includeMipmaps: true, useAlphaWeight: useAlphaWeight, cancellationToken: cancellationToken);
                if (gpuRaw != null || !CanFallbackToCpu(inputTexture, backend))
                    return gpuRaw;
            }

            return await AstcCpuBackend.CompressTextureAsync(inputTexture, textureType, blockSize, quality, threadCount: threadCount, includeMipmaps: true, useAlphaWeight: useAlphaWeight, cancellationToken: cancellationToken);
        }

        /// <summary>
        /// Compresses a Texture2D or RenderTexture asynchronously using an <see cref="AstcCompressOptions"/> configuration struct.
        /// Call Dispose() on the returned AstcRaw after use.
        /// </summary>
        public static async Task<AstcRaw> CompressTextureAsync(this Texture inputTexture, AstcCompressOptions options, CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException(cancellationToken);
            }

            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            if (ShouldUseGpuAsync(inputTexture, options.Backend))
            {
                AstcRaw gpuRaw = await CompressTextureGpuAsync(inputTexture, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, cancellationToken, options.GenerateMipmaps);
                if (gpuRaw != null || !CanFallbackToCpu(inputTexture, options.Backend))
                    return gpuRaw;
            }

            if (inputTexture is Texture2D tex2d)
            {
                return await AstcCpuBackend.CompressTextureAsync(tex2d, options.TextureType, options.BlockSize, options.Quality, options.ThreadCount, options.IncludeMipmaps, options.UseAlphaWeight, cancellationToken, options.UsePerceptual, options.AlphaScaleRadius);
            }

            Debug.LogError("CPU backend only supports readable Texture2D. Use EncodeBackend.Gpu or EncodeBackend.Auto for RenderTexture inputs.");
            return null;
        }

        /// <summary>
        /// Compresses a RenderTexture asynchronously on the GPU using AsyncGPUReadback or WebGL2 fenceSync without stalling the main thread.
        /// Call Dispose() on the returned AstcRaw after use.
        /// </summary>
        public static Task<AstcRaw> CompressTextureAsync(this RenderTexture inputTexture, TextureType textureType = TextureType.Default, BlockSize blockSize = AstcEnumValues.DefaultBlockSize, CompressQuality quality = AstcEnumValues.DefaultFastQuality, bool includeMipmaps = true, bool useAlphaWeight = false, CancellationToken cancellationToken = default)
        {
            return CompressTextureGpuAsync(inputTexture, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken);
        }

        /// <summary>
        /// Fills texture pixels with astc raw preformatted data.
        /// </summary>
        /// <param name="inputTexture">Destination Texture2D initialized with matching ASTC format</param>
        /// <param name="raw">Astc raw data</param>
        public static void LoadRawTextureData(this Texture2D inputTexture, AstcRaw raw)
        {
            if (inputTexture == null)
            {
                throw new ArgumentNullException(nameof(inputTexture));
            }

            if (raw != null)
            {
                raw.ThrowIfDisposed();

                inputTexture.LoadRawTextureData(raw.Data, raw.Length);
            }
        }

        /// <summary>
        /// Compress texture in-place at runtime to ASTC format.
        /// </summary>
        public static bool Compress(this Texture2D inputTexture, TextureType textureType = TextureType.Default, BlockSize blockSize = AstcEnumValues.DefaultBlockSize, CompressQuality quality = AstcEnumValues.DefaultFastQuality, bool makeNoLongerReadable = true, int threadCount = 1, bool useAlphaWeight = false, EncodeBackend backend = EncodeBackend.Auto)
        {
            if (ShouldUseGpuSync(inputTexture, backend))
            {
                bool ok = CompressInPlaceGpu(inputTexture, textureType, blockSize, quality, makeNoLongerReadable, useAlphaWeight);
                if (ok || !CanFallbackToCpu(inputTexture, backend))
                    return ok;
            }

            return AstcCpuBackend.CompressInPlace(inputTexture, textureType, blockSize, quality, makeNoLongerReadable, threadCount, useAlphaWeight);
        }

        /// <summary>
        /// Compresses a Texture2D in-place using an <see cref="AstcCompressOptions"/> configuration struct.
        /// When <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/> is true and hardware ASTC sampling is unavailable,
        /// encodes to ASTC blocks and reinitializes <paramref name="inputTexture"/> in-place to software-decompressed RGBA8/sRGB or RGBA16F.
        /// </summary>
        public static bool Compress(this Texture2D inputTexture, AstcCompressOptions options)
        {
            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return false;
            }

            if (options.FallbackToSoftwareDecompress && TryResolveFallbackTargetFormat(inputTexture.graphicsFormat, options, out GraphicsFormat targetAstcFmt) && !CanCreateAstcTexture(targetAstcFmt))
            {
                if (!inputTexture.isReadable)
                {
                    Debug.LogError("In-place Compress requires Texture2D.isReadable == true.");
                    return false;
                }

                var rawOpts = options;
                rawOpts.IncludeMipmaps = inputTexture.mipmapCount > 1;
                using AstcRaw raw = inputTexture.CompressTexture(rawOpts);
                if (raw == null)
                    return false;

                AstcKtxContainer.GetSoftwareDecompressFormat(targetAstcFmt, out bool srgb, out bool isHdr);
                return AstcCpuBackend.DecompressRawInPlace(
                    inputTexture,
                    raw,
                    options.BlockSize,
                    srgb,
                    isHdr,
                    options.MakeNoLongerReadable,
                    options.ThreadCount <= 0 ? 1 : options.ThreadCount);
            }

            if (ShouldUseGpuSync(inputTexture, options.Backend))
            {
                bool ok = CompressInPlaceGpu(inputTexture, options.TextureType, options.BlockSize, options.Quality, options.MakeNoLongerReadable, options.UseAlphaWeight, options.GenerateMipmaps);
                if (ok || !CanFallbackToCpu(inputTexture, options.Backend))
                    return ok;
            }

            return AstcCpuBackend.CompressInPlace(inputTexture, options.TextureType, options.BlockSize, options.Quality, options.MakeNoLongerReadable, options.ThreadCount, options.UseAlphaWeight, options.UsePerceptual, options.AlphaScaleRadius, options.UseUnityJobSystem);
        }

        /// <summary>
        /// Compresses any 2D Texture (Texture2D or RenderTexture, without requiring Read/Write on GPU)
        /// into a newly allocated ASTC-compressed Texture2D. Uses zero-readback GPU CopyTexture when supported.
        /// </summary>
        /// <remarks>
        /// Row 0 in the encoded ASTC output corresponds to texel y = 0 (bottom-up), matching Unity's Texture2D,
        /// Graphics.CopyTexture, and standard .astc conventions. RenderTextures rendered by Unity cameras or Blit
        /// already match this layout; RenderTextures populated by custom compute shaders with top-down coordinates
        /// should be flipped vertically before encoding.
        /// </remarks>
        public static Texture2D CompressToTexture(
            this Texture source,
            TextureType textureType = TextureType.Default,
            BlockSize blockSize = AstcEnumValues.DefaultBlockSize,
            CompressQuality quality = AstcEnumValues.DefaultFastQuality,
            bool includeMipmaps = true,
            bool useAlphaWeight = false,
            EncodeBackend backend = EncodeBackend.Auto)
        {
            if (source == null)
            {
                Debug.LogError("Source texture is null.");
                return null;
            }

            if (ShouldUseGpuSync(source, backend))
            {
                Texture2D gpuTex = CompressToTextureGpuSync(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight);
                if (gpuTex != null || !CanFallbackToCpu(source, backend))
                    return gpuTex;
            }

            if (source is Texture2D tex2d)
            {
                return AstcCpuBackend.CompressToTexture(tex2d, textureType, blockSize, quality, includeMipmaps, useAlphaWeight);
            }

            LogUnsupportedNonReadableFallbackError(nameof(CompressToTexture));
            return null;
        }

        /// <summary>
        /// Compresses any 2D Texture into a newly allocated ASTC-compressed Texture2D using an <see cref="AstcCompressOptions"/> struct.
        /// When <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/> is true and hardware ASTC sampling is unavailable,
        /// encodes via GPU or CPU and software-decompresses all mip levels into an uncompressed RGBA8/sRGB or RGBA16F Texture2D.
        /// </summary>
        public static Texture2D CompressToTexture(this Texture source, AstcCompressOptions options)
        {
            if (source == null)
            {
                Debug.LogError("Source texture is null.");
                return null;
            }

            if (options.FallbackToSoftwareDecompress && TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt) && !CanCreateAstcTexture(targetAstcFmt))
            {
                using AstcRaw raw = source.CompressTexture(options);
                if (raw == null)
                    return null;

                int mipCount = AstcKtxContainer.InferMipCount(raw.Length, source.width, source.height, options.BlockSize);
                return AstcKtxContainer.SoftwareDecompressRawToTexture(
                    raw,
                    source.width,
                    source.height,
                    mipCount,
                    options.BlockSize,
                    targetAstcFmt,
                    options.MakeNoLongerReadable,
                    source.name,
                    options.ThreadCount <= 0 ? 1 : options.ThreadCount);
            }

            if (ShouldUseGpuSync(source, options.Backend))
            {
                Texture2D gpuTex = CompressToTextureGpuSync(source, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, options.GenerateMipmaps);
                if (gpuTex != null || !CanFallbackToCpu(source, options.Backend))
                    return gpuTex;
            }

            if (source is Texture2D tex2d)
            {
                return AstcCpuBackend.CompressToTexture(tex2d, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, options.ThreadCount, options.UsePerceptual, options.AlphaScaleRadius, options.UseUnityJobSystem);
            }

            LogUnsupportedNonReadableFallbackError(nameof(CompressToTexture));
            return null;
        }

        /// <summary>
        /// Asynchronously compresses any 2D Texture (Texture2D or RenderTexture) into a newly allocated ASTC-compressed Texture2D
        /// without blocking the main thread (uses zero-readback CopyTexture when aligned, AsyncGPUReadback on GPU, or background threads on CPU).
        /// Must be called from the Unity main thread.
        /// </summary>
        public static async Task<Texture2D> CompressToTextureAsync(
            this Texture source,
            TextureType textureType = TextureType.Default,
            BlockSize blockSize = AstcEnumValues.DefaultBlockSize,
            CompressQuality quality = AstcEnumValues.DefaultFastQuality,
            bool includeMipmaps = true,
            bool useAlphaWeight = false,
            int threadCount = 0,
            CancellationToken cancellationToken = default,
            EncodeBackend backend = EncodeBackend.Auto)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException(cancellationToken);
            }

            if (source == null)
            {
                Debug.LogError("Source texture is null.");
                return null;
            }

            if (ShouldUseGpuAsync(source, backend))
            {
                Texture2D gpuTex = await CompressToTextureGpuAsync(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken);
                if (gpuTex != null || !CanFallbackToCpu(source, backend))
                    return gpuTex;
            }

            if (source is Texture2D tex2d)
            {
                return await AstcCpuBackend.CompressToTextureAsync(tex2d, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, threadCount, cancellationToken: cancellationToken);
            }

            Debug.LogError("CPU backend only supports readable Texture2D. Use EncodeBackend.Gpu or EncodeBackend.Auto for RenderTexture inputs.");
            return null;
        }

        /// <summary>
        /// Asynchronously compresses any 2D Texture into a newly allocated ASTC-compressed Texture2D using an <see cref="AstcCompressOptions"/> struct.
        /// When <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/> is true and hardware ASTC sampling is unavailable,
        /// encodes asynchronously via GPU or CPU and software-decompresses all mip levels into an uncompressed RGBA8/sRGB or RGBA16F Texture2D.
        /// </summary>
        public static async Task<Texture2D> CompressToTextureAsync(this Texture source, AstcCompressOptions options, CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException(cancellationToken);
            }

            if (source == null)
            {
                Debug.LogError("Source texture is null.");
                return null;
            }

            if (options.FallbackToSoftwareDecompress && TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt) && !CanCreateAstcTexture(targetAstcFmt))
            {
                int width = source.width;
                int height = source.height;
                string texName = source.name;

                using AstcRaw raw = await source.CompressTextureAsync(options, cancellationToken);
                if (raw == null)
                    return null;

                int mipCount = AstcKtxContainer.InferMipCount(raw.Length, width, height, options.BlockSize);
                return await AstcKtxContainer.SoftwareDecompressRawToTextureAsync(
                    raw,
                    width,
                    height,
                    mipCount,
                    options.BlockSize,
                    targetAstcFmt,
                    options.MakeNoLongerReadable,
                    texName,
                    options.ThreadCount <= 0 ? 1 : options.ThreadCount,
                    cancellationToken);
            }

            if (ShouldUseGpuAsync(source, options.Backend))
            {
                Texture2D gpuTex = await CompressToTextureGpuAsync(source, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, cancellationToken, options.GenerateMipmaps, options.MakeNoLongerReadable);
                if (gpuTex != null || !CanFallbackToCpu(source, options.Backend))
                    return gpuTex;
            }

            if (source is Texture2D tex2d)
            {
                return await AstcCpuBackend.CompressToTextureAsync(tex2d, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, options.ThreadCount, options.UsePerceptual, options.AlphaScaleRadius, cancellationToken);
            }

            Debug.LogError("CPU backend only supports readable Texture2D. Use EncodeBackend.Gpu or EncodeBackend.Auto for RenderTexture inputs.");
            return null;
        }

        /// <summary>
        /// Records a GPU ASTC compression dispatch and zero-readback CopyTexture into a CommandBuffer.
        /// Ideal for batching, Async Compute queues, procedural textures, and virtual texture atlas tile updates.
        /// </summary>
        /// <param name="destX">Destination X offset in texels (must be a non-negative multiple of the ASTC block width).</param>
        /// <param name="destY">Destination Y offset in texels (must be a non-negative multiple of the ASTC block height).</param>
        /// <remarks>
        /// Row 0 is encoded at texel y = 0 without vertical flipping, matching Unity Texture2D and CopyTexture layout.
        /// If <paramref name="source"/> is a RenderTexture written by a custom compute shader using top-down y,
        /// flip it prior to encoding.
        /// On Android and OpenHarmony, the rounded ASTC region must fit inside the logical destination mip dimensions.
        /// </remarks>
        public static void Encode(
            CommandBuffer cmd,
            Texture source,
            Texture destination,
            TextureType textureType = TextureType.Default,
            BlockSize blockSize = AstcEnumValues.DefaultBlockSize,
            CompressQuality quality = AstcEnumValues.DefaultFastQuality,
            int sourceMip = 0,
            int destMip = 0,
            int destX = 0,
            int destY = 0,
            bool useAlphaWeight = false,
            int sourceSlice = 0,
            int destSlice = 0)
        {
            if (UseWebGLGpu)
            {
                AstcWebGLGpuBackend.Encode(cmd, source, destination, textureType, blockSize, quality,
                    sourceMip, destMip, destX, destY, useAlphaWeight, sourceSlice, destSlice);
                return;
            }

            AstcGpuBackend.Encode(cmd, source, destination, textureType, blockSize, quality,
                sourceMip, destMip, destX, destY, useAlphaWeight, sourceSlice, destSlice, callerOwnsCommand: true);
        }

        /// <summary>
        /// Compresses all 6 faces (and optional mipmaps) into a new ASTC Cubemap with zero CPU readback when supported.
        /// When <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/> is true and hardware ASTC sampling is unavailable,
        /// encodes each face via GPU or CPU and software-decompresses into an uncompressed RGBA8/sRGB or RGBA16F Cubemap.
        /// </summary>
        public static Cubemap CompressCubemap(this Cubemap source, AstcCompressOptions options)
        {
            if (source == null)
            {
                Debug.LogError("Source Cubemap is null.");
                return null;
            }

            if (options.FallbackToSoftwareDecompress && TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt) && !CanCreateAstcTexture(targetAstcFmt))
            {
                return CompressCubemapSoftwareFallback(source, options, targetAstcFmt);
            }

            if (options.Backend == EncodeBackend.Cpu || (options.Backend == EncodeBackend.Auto && !IsSyncGpuSupported))
            {
                return CompressCubemapCpu(source, options);
            }

            if (UseWebGLGpu)
            {
                return AstcWebGLGpuBackend.CompressCubemap(source, options);
            }

            return AstcGpuBackend.CompressCubemap(source, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight);
        }

        /// <summary>
        /// Asynchronously compresses all 6 faces (and optional mipmaps) into a new ASTC Cubemap.
        /// Supports WebGL 2.0, Unity 6 WebGPU, CPU fallback, and <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/>.
        /// </summary>
        public static async Task<Cubemap> CompressCubemapAsync(this Cubemap source, AstcCompressOptions options, CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (source == null)
            {
                Debug.LogError("Source Cubemap is null.");
                return null;
            }

            if (options.FallbackToSoftwareDecompress && TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt) && !CanCreateAstcTexture(targetAstcFmt))
            {
                return await CompressCubemapSoftwareFallbackAsync(source, options, targetAstcFmt, cancellationToken);
            }

            if (options.Backend == EncodeBackend.Cpu || (options.Backend == EncodeBackend.Auto && !IsGpuSupported))
            {
                return await CompressCubemapCpuAsync(source, options, cancellationToken);
            }

            if (UseWebGLGpu)
            {
                return await AstcWebGLGpuBackend.CompressCubemapAsync(source, options, cancellationToken);
            }

            return await AstcGpuBackend.CompressCubemapAsync(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                cancellationToken,
                options.GenerateMipmaps,
                options.MakeNoLongerReadable);
        }

        /// <summary>
        /// Compresses all slices (and optional mipmaps) into a new ASTC Texture2DArray with zero CPU readback when supported.
        /// When <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/> is true and hardware ASTC sampling is unavailable,
        /// encodes each slice via GPU or CPU and software-decompresses into an uncompressed RGBA8/sRGB or RGBA16F Texture2DArray.
        /// </summary>
        public static Texture2DArray CompressTexture2DArray(this Texture2DArray source, AstcCompressOptions options)
        {
            if (source == null)
            {
                Debug.LogError("Source Texture2DArray is null.");
                return null;
            }

            if (options.FallbackToSoftwareDecompress && TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt) && !CanCreateAstcTexture(targetAstcFmt))
            {
                return CompressTexture2DArraySoftwareFallback(source, options, targetAstcFmt);
            }

            if (options.Backend == EncodeBackend.Cpu || (options.Backend == EncodeBackend.Auto && !IsSyncGpuSupported))
            {
                return CompressTexture2DArrayCpu(source, options);
            }

            if (UseWebGLGpu)
            {
                return AstcWebGLGpuBackend.CompressTexture2DArray(source, options);
            }

            return AstcGpuBackend.CompressTexture2DArray(source, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight);
        }

        /// <summary>
        /// Asynchronously compresses all slices (and optional mipmaps) into a new ASTC Texture2DArray.
        /// Supports WebGL 2.0, Unity 6 WebGPU, CPU fallback, and <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/>.
        /// </summary>
        public static async Task<Texture2DArray> CompressTexture2DArrayAsync(this Texture2DArray source, AstcCompressOptions options, CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (source == null)
            {
                Debug.LogError("Source Texture2DArray is null.");
                return null;
            }

            if (options.FallbackToSoftwareDecompress && TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt) && !CanCreateAstcTexture(targetAstcFmt))
            {
                return await CompressTexture2DArraySoftwareFallbackAsync(source, options, targetAstcFmt, cancellationToken);
            }

            if (options.Backend == EncodeBackend.Cpu || (options.Backend == EncodeBackend.Auto && !IsGpuSupported))
            {
                return await CompressTexture2DArrayCpuAsync(source, options, cancellationToken);
            }

            if (UseWebGLGpu)
            {
                return await AstcWebGLGpuBackend.CompressTexture2DArrayAsync(source, options, cancellationToken);
            }

            return await AstcGpuBackend.CompressTexture2DArrayAsync(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                cancellationToken,
                options.GenerateMipmaps,
                options.MakeNoLongerReadable);
        }

        /// <summary>
        /// Compresses raw pixel bytes directly on the CPU without creating a Unity <see cref="Texture2D"/>.
        /// Ideal for webcam feeds, procedural generators, and background-thread pipelines.
        /// Call Dispose() on the returned <see cref="AstcRaw"/> after use.
        /// </summary>
        public static unsafe AstcRaw CompressRawPixels(
            Unity.Collections.NativeArray<byte> rawPixels,
            int width,
            int height,
            GraphicsFormat sourceFormat,
            AstcCompressOptions options)
        {
            void* ptr = Unity.Collections.LowLevel.Unsafe.NativeArrayUnsafeUtility.GetUnsafeReadOnlyPtr(rawPixels);
            return AstcCpuBackend.CompressRawPixels(
                (IntPtr)ptr,
                rawPixels.Length,
                width,
                height,
                sourceFormat,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.ThreadCount,
                options.UseAlphaWeight,
                options.UsePerceptual,
                options.AlphaScaleRadius,
                options.UseUnityJobSystem);
        }

        /// <summary>
        /// Compresses raw pixel bytes directly into a caller-owned <see cref="Unity.Collections.NativeArray{T}"/>
        /// with zero unmanaged heap allocations for 4-channel formats (RGBA8/BGRA8/RGBA16F/RGBA32F).
        /// Ideal for high-frequency webcam/streaming loops reusing a persistent destination buffer.
        /// </summary>
        public static unsafe bool CompressRawPixelsInto(
            Unity.Collections.NativeArray<byte> rawPixels,
            Unity.Collections.NativeArray<byte> destination,
            int width,
            int height,
            GraphicsFormat sourceFormat,
            AstcCompressOptions options,
            out int bytesWritten)
        {
            void* srcPtr = Unity.Collections.LowLevel.Unsafe.NativeArrayUnsafeUtility.GetUnsafeReadOnlyPtr(rawPixels);
            void* dstPtr = Unity.Collections.LowLevel.Unsafe.NativeArrayUnsafeUtility.GetUnsafePtr(destination);
            return AstcCpuBackend.CompressRawPixelsInto(
                (IntPtr)srcPtr,
                rawPixels.Length,
                (IntPtr)dstPtr,
                destination.Length,
                width,
                height,
                sourceFormat,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.ThreadCount,
                options.UseAlphaWeight,
                options.UsePerceptual,
                options.AlphaScaleRadius,
                options.UseUnityJobSystem,
                out bytesWritten);
        }

        /// <summary>
        /// Compresses a managed raw pixel byte array directly on the CPU without creating a Unity <see cref="Texture2D"/>.
        /// Call Dispose() on the returned <see cref="AstcRaw"/> after use.
        /// </summary>
        public static unsafe AstcRaw CompressRawPixels(
            byte[] rawPixels,
            int width,
            int height,
            GraphicsFormat sourceFormat,
            AstcCompressOptions options)
        {
            if (rawPixels == null || rawPixels.Length == 0)
            {
                Debug.LogError("Raw pixel array is null or empty.");
                return null;
            }

            fixed (byte* ptr = rawPixels)
            {
                return AstcCpuBackend.CompressRawPixels(
                    (IntPtr)ptr,
                    rawPixels.Length,
                    width,
                    height,
                    sourceFormat,
                    options.TextureType,
                    options.BlockSize,
                    options.Quality,
                    options.ThreadCount,
                    options.UseAlphaWeight,
                    options.UsePerceptual,
                    options.AlphaScaleRadius,
                    options.UseUnityJobSystem);
            }
        }

        /// <summary>
        /// Asynchronously compresses raw pixel bytes on a background thread without creating a Unity <see cref="Texture2D"/>.
        /// The input buffer is snapshotted before returning, so the caller may safely reuse or dispose it immediately.
        /// </summary>
        public static unsafe Task<AstcRaw> CompressRawPixelsAsync(
            Unity.Collections.NativeArray<byte> rawPixels,
            int width,
            int height,
            GraphicsFormat sourceFormat,
            AstcCompressOptions options,
            CancellationToken cancellationToken = default)
        {
            void* ptr = Unity.Collections.LowLevel.Unsafe.NativeArrayUnsafeUtility.GetUnsafeReadOnlyPtr(rawPixels);
            return AstcCpuBackend.CompressRawPixelsAsync(
                (IntPtr)ptr,
                rawPixels.Length,
                width,
                height,
                sourceFormat,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.ThreadCount,
                options.UseAlphaWeight,
                options.UsePerceptual,
                options.AlphaScaleRadius,
                cancellationToken);
        }

        /// <summary>
        /// Asynchronously compresses a managed raw pixel byte array on a background thread without creating a Unity <see cref="Texture2D"/>.
        /// </summary>
        public static unsafe Task<AstcRaw> CompressRawPixelsAsync(
            byte[] rawPixels,
            int width,
            int height,
            GraphicsFormat sourceFormat,
            AstcCompressOptions options,
            CancellationToken cancellationToken = default)
        {
            if (rawPixels == null || rawPixels.Length == 0)
            {
                Debug.LogError("Raw pixel array is null or empty.");
                return Task.FromResult<AstcRaw>(null);
            }

            fixed (byte* ptr = rawPixels)
            {
                return AstcCpuBackend.CompressRawPixelsAsync(
                    (IntPtr)ptr,
                    rawPixels.Length,
                    width,
                    height,
                    sourceFormat,
                    options.TextureType,
                    options.BlockSize,
                    options.Quality,
                    options.ThreadCount,
                    options.UseAlphaWeight,
                    options.UsePerceptual,
                    options.AlphaScaleRadius,
                    cancellationToken);
            }
        }

        /// <summary>
        /// Encode any 2D Texture (Texture2D or RenderTexture) to ASTC file bytes with a 16-byte .astc header (mip 0 only).
        /// </summary>
        public static byte[] EncodeToASTC(this Texture inputTexture, TextureType textureType = TextureType.Default, BlockSize blockSize = AstcEnumValues.DefaultBlockSize, CompressQuality quality = AstcEnumValues.DefaultMediumQuality, int threadCount = 1, bool useAlphaWeight = false, EncodeBackend backend = EncodeBackend.Auto)
        {
            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            // Standard .astc file header describes a single image level (mip 0 only)
            AstcRaw raw = null;
            if (ShouldUseGpuSync(inputTexture, backend))
            {
                raw = CompressTextureGpuSync(inputTexture, textureType, blockSize, quality, includeMipmaps: false, useAlphaWeight: useAlphaWeight);
                if (raw == null && CanFallbackToCpu(inputTexture, backend))
                {
                    raw = AstcCpuBackend.CompressTextureSync((Texture2D)inputTexture, textureType, blockSize, quality, threadCount: threadCount, includeMipmaps: false, useAlphaWeight: useAlphaWeight);
                }
            }
            else if (inputTexture is Texture2D tex2d)
            {
                raw = AstcCpuBackend.CompressTextureSync(tex2d, textureType, blockSize, quality, threadCount: threadCount, includeMipmaps: false, useAlphaWeight: useAlphaWeight);
            }
            else
            {
                LogUnsupportedNonReadableFallbackError(nameof(EncodeToASTC));
                return null;
            }

            using (raw)
            {
                return BuildAstcFileBytes(raw, blockSize, inputTexture.width, inputTexture.height);
            }
        }

        /// <summary>
        /// Encodes any 2D Texture to .astc file bytes (mip 0 only) using an <see cref="AstcCompressOptions"/> struct.
        /// </summary>
        public static byte[] EncodeToASTC(this Texture inputTexture, AstcCompressOptions options)
        {
            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            AstcRaw raw = null;
            if (ShouldUseGpuSync(inputTexture, options.Backend))
            {
                raw = CompressTextureGpuSync(inputTexture, options.TextureType, options.BlockSize, options.Quality, includeMipmaps: false, useAlphaWeight: options.UseAlphaWeight);
                if (raw == null && CanFallbackToCpu(inputTexture, options.Backend))
                {
                    raw = AstcCpuBackend.CompressTextureSync((Texture2D)inputTexture, options.TextureType, options.BlockSize, options.Quality, options.ThreadCount, includeMipmaps: false, options.UseAlphaWeight, options.UsePerceptual, options.AlphaScaleRadius);
                }
            }
            else if (inputTexture is Texture2D tex2d)
            {
                raw = AstcCpuBackend.CompressTextureSync(tex2d, options.TextureType, options.BlockSize, options.Quality, options.ThreadCount, includeMipmaps: false, options.UseAlphaWeight, options.UsePerceptual, options.AlphaScaleRadius);
            }
            else
            {
                LogUnsupportedNonReadableFallbackError(nameof(EncodeToASTC));
                return null;
            }

            using (raw)
            {
                return BuildAstcFileBytes(raw, options.BlockSize, inputTexture.width, inputTexture.height);
            }
        }

        /// <summary>
        /// Asynchronously encodes any 2D Texture (Texture2D or RenderTexture) to .astc file bytes (mip 0 only).
        /// Uses AsyncGPUReadback on GPU backend or background thread(s) on CPU backend.
        /// </summary>
        public static async Task<byte[]> EncodeToASTCAsync(
            this Texture inputTexture,
            TextureType textureType = TextureType.Default,
            BlockSize blockSize = AstcEnumValues.DefaultBlockSize,
            CompressQuality quality = AstcEnumValues.DefaultMediumQuality,
            int threadCount = 0,
            bool useAlphaWeight = false,
            CancellationToken cancellationToken = default,
            EncodeBackend backend = EncodeBackend.Auto)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException(cancellationToken);
            }

            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            int width = inputTexture.width;
            int height = inputTexture.height;

            AstcRaw raw;
            if (ShouldUseGpuAsync(inputTexture, backend))
            {
                raw = await CompressTextureGpuAsync(inputTexture, textureType, blockSize, quality, includeMipmaps: false, useAlphaWeight: useAlphaWeight, cancellationToken: cancellationToken);
                if (raw == null && CanFallbackToCpu(inputTexture, backend))
                {
                    raw = await AstcCpuBackend.CompressTextureAsync((Texture2D)inputTexture, textureType, blockSize, quality, threadCount: threadCount, includeMipmaps: false, useAlphaWeight: useAlphaWeight, cancellationToken: cancellationToken);
                }
            }
            else if (inputTexture is Texture2D tex2d)
            {
                raw = await AstcCpuBackend.CompressTextureAsync(tex2d, textureType, blockSize, quality, threadCount: threadCount, includeMipmaps: false, useAlphaWeight: useAlphaWeight, cancellationToken: cancellationToken);
            }
            else
            {
                Debug.LogError("CPU backend only supports readable Texture2D. Use EncodeBackend.Gpu or EncodeBackend.Auto for RenderTexture inputs.");
                return null;
            }

            using (raw)
            {
                return BuildAstcFileBytes(raw, blockSize, width, height);
            }
        }

        /// <summary>
        /// Asynchronously encodes any 2D Texture to .astc file bytes (mip 0 only) using an <see cref="AstcCompressOptions"/> struct.
        /// </summary>
        public static async Task<byte[]> EncodeToASTCAsync(this Texture inputTexture, AstcCompressOptions options, CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException(cancellationToken);
            }

            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            int width = inputTexture.width;
            int height = inputTexture.height;

            AstcRaw raw;
            if (ShouldUseGpuAsync(inputTexture, options.Backend))
            {
                raw = await CompressTextureGpuAsync(inputTexture, options.TextureType, options.BlockSize, options.Quality, includeMipmaps: false, useAlphaWeight: options.UseAlphaWeight, cancellationToken: cancellationToken);
                if (raw == null && CanFallbackToCpu(inputTexture, options.Backend))
                {
                    raw = await AstcCpuBackend.CompressTextureAsync((Texture2D)inputTexture, options.TextureType, options.BlockSize, options.Quality, options.ThreadCount, includeMipmaps: false, options.UseAlphaWeight, cancellationToken, options.UsePerceptual, options.AlphaScaleRadius);
                }
            }
            else if (inputTexture is Texture2D tex2d)
            {
                raw = await AstcCpuBackend.CompressTextureAsync(tex2d, options.TextureType, options.BlockSize, options.Quality, options.ThreadCount, includeMipmaps: false, options.UseAlphaWeight, cancellationToken, options.UsePerceptual, options.AlphaScaleRadius);
            }
            else
            {
                Debug.LogError("CPU backend only supports readable Texture2D. Use EncodeBackend.Gpu or EncodeBackend.Auto for RenderTexture inputs.");
                return null;
            }

            using (raw)
            {
                return BuildAstcFileBytes(raw, options.BlockSize, width, height);
            }
        }

        /// <summary>
        /// Software-decompresses raw ASTC block data (mip 0) into 4-channel RGBA bytes using the native CPU astc-encoder library.
        /// Set <paramref name="outputBitness"/> to 8 (RGBA8), 16 (RGBA16F), or 32 (RGBA32F).
        /// </summary>
        public static byte[] Decompress(
            AstcRaw raw,
            int width,
            int height,
            BlockSize blockSize,
            bool srgb = false,
            bool isHdr = false,
            int outputBitness = 8,
            int threadCount = 1)
        {
            if (raw == null)
                return null;

            raw.ThrowIfDisposed();
            return AstcCpuBackend.DecompressToBytes(raw.Data, raw.Length, width, height, blockSize, srgb, isHdr, outputBitness, threadCount);
        }

        /// <summary>
        /// Software-decompresses raw ASTC block bytes (mip 0) into 4-channel RGBA bytes using the native CPU astc-encoder library.
        /// Set <paramref name="outputBitness"/> to 8 (RGBA8), 16 (RGBA16F), or 32 (RGBA32F).
        /// </summary>
        public static byte[] Decompress(
            byte[] compressedBytes,
            int width,
            int height,
            BlockSize blockSize,
            bool srgb = false,
            bool isHdr = false,
            int outputBitness = 8,
            int threadCount = 1)
        {
            if (compressedBytes == null)
                return null;

            return AstcCpuBackend.DecompressToBytes(compressedBytes, 0, compressedBytes.Length, width, height, blockSize, srgb, isHdr, outputBitness, threadCount);
        }

        /// <summary>
        /// Software-decompresses raw ASTC block data (mip 0) into an uncompressed RGBA <see cref="Texture2D"/> (RGBA8 for LDR, RGBA16F for HDR).
        /// Useful as a fallback on platforms without hardware ASTC support or for verification.
        /// </summary>
        public static Texture2D DecompressToTexture(
            AstcRaw raw,
            int width,
            int height,
            BlockSize blockSize,
            bool srgb = false,
            bool isHdr = false,
            int threadCount = 1,
            bool makeNoLongerReadable = false)
        {
            if (raw == null)
                return null;

            raw.ThrowIfDisposed();
            return AstcCpuBackend.DecompressToTexture(raw.Data, raw.Length, width, height, blockSize, srgb, isHdr, threadCount, makeNoLongerReadable);
        }

        /// <summary>
        /// Parses a standard .astc file (16-byte header + ASTC blocks) and software-decompresses it into an uncompressed RGBA <see cref="Texture2D"/>.
        /// </summary>
        public static Texture2D DecompressAstcFile(
            byte[] astcFileBytes,
            bool srgb = false,
            bool isHdr = false,
            int threadCount = 1,
            bool makeNoLongerReadable = false)
        {
            return AstcCpuBackend.DecompressAstcFileToTexture(astcFileBytes, srgb, isHdr, threadCount, makeNoLongerReadable);
        }

        /// <summary>
        /// Encodes any 2D Texture (including optional mipmaps) into a standard Khronos KTX v1 container byte array.
        /// Unlike <see cref="EncodeToASTC(Texture, AstcCompressOptions)"/>, KTX v1 preserves full mipmap chains and exact sRGB/HDR metadata.
        /// </summary>
        public static byte[] EncodeToKTX(this Texture inputTexture, AstcCompressOptions options)
        {
            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            int width = inputTexture.width;
            int height = inputTexture.height;
            GraphicsFormat targetFormat = GetTargetAstcFormat(inputTexture.graphicsFormat, options.BlockSize, options.TextureType);

            using AstcRaw raw = inputTexture.CompressTexture(options);
            if (raw == null)
                return null;

            int mipCount = AstcKtxContainer.InferMipCount(raw.Length, width, height, options.BlockSize);
            if (mipCount <= 0)
                return null;

            return AstcKtxContainer.Encode(raw, width, height, mipCount, targetFormat);
        }

        /// <summary>
        /// Asynchronously encodes any 2D Texture (including optional mipmaps) into a standard Khronos KTX v1 container byte array.
        /// </summary>
        public static async Task<byte[]> EncodeToKTXAsync(this Texture inputTexture, AstcCompressOptions options, CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
                throw new OperationCanceledException(cancellationToken);

            if (inputTexture == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }

            int width = inputTexture.width;
            int height = inputTexture.height;
            GraphicsFormat targetFormat = GetTargetAstcFormat(inputTexture.graphicsFormat, options.BlockSize, options.TextureType);

            using AstcRaw raw = await inputTexture.CompressTextureAsync(options, cancellationToken);
            if (raw == null)
                return null;

            cancellationToken.ThrowIfCancellationRequested();
            int mipCount = AstcKtxContainer.InferMipCount(raw.Length, width, height, options.BlockSize);
            if (mipCount <= 0)
                return null;

            return AstcKtxContainer.Encode(raw, width, height, mipCount, targetFormat);
        }

        /// <summary>
        /// Loads a standard Khronos KTX v1 ASTC container into a GPU-ready <see cref="Texture2D"/> (with full mipmap chain).
        /// Automatically falls back to CPU/WASM software decompression on devices without hardware ASTC support.
        /// </summary>
        public static Texture2D LoadFromKTX(byte[] ktxBytes, bool makeNoLongerReadable = true, string textureName = null)
        {
            return AstcKtxContainer.LoadTexture(ktxBytes, makeNoLongerReadable, textureName, fallbackToSoftwareDecompress: true);
        }

        /// <summary>
        /// Loads a standard Khronos KTX v1 ASTC container into a GPU-ready <see cref="Texture2D"/> (with full mipmap chain),
        /// with explicit control over CPU/WASM software decompression fallback when hardware ASTC is unavailable.
        /// </summary>
        public static Texture2D LoadFromKTX(byte[] ktxBytes, bool makeNoLongerReadable, string textureName, bool fallbackToSoftwareDecompress)
        {
            return AstcKtxContainer.LoadTexture(ktxBytes, makeNoLongerReadable, textureName, fallbackToSoftwareDecompress);
        }

        /// <summary>
        /// Asynchronously loads a standard Khronos KTX v1 ASTC container into a GPU-ready <see cref="Texture2D"/>,
        /// yielding between mip levels when software-decompressing on single-threaded WebGL/WebGPU platforms.
        /// </summary>
        public static Task<Texture2D> LoadFromKTXAsync(
            byte[] ktxBytes,
            bool makeNoLongerReadable = true,
            string textureName = null,
            bool fallbackToSoftwareDecompress = true,
            CancellationToken cancellationToken = default)
        {
            return AstcKtxContainer.LoadTextureAsync(ktxBytes, makeNoLongerReadable, textureName, fallbackToSoftwareDecompress, cancellationToken);
        }

        private static bool TryResolveFallbackTargetFormat(GraphicsFormat sourceFormat, AstcCompressOptions options, out GraphicsFormat targetAstcFormat)
        {
            targetAstcFormat = GraphicsFormat.None;
            if (sourceFormat == GraphicsFormat.None || !GetBlockSize(options.BlockSize, out _, out _, out _))
                return false;

            targetAstcFormat = AstcGpuBackend.ResolveTargetAstcFormat(sourceFormat, options.TextureType, options.BlockSize, out _, out bool isHdr);
            return AstcStripConfig.ValidateEncodingArgsWithLog(options.BlockSize, options.Quality, isHdr);
        }

        private static Texture ExtractSliceForFallback(Texture source, int slice, int srcMipCount, out bool ownsTexture, bool generateCpuMipmaps = false)
        {
            ownsTexture = false;
            int width = source.width;
            int height = source.height;
            GraphicsFormat srcFmt = source.graphicsFormat;

            if (source is Cubemap cube && cube.isReadable)
            {
                bool genMips = generateCpuMipmaps && srcMipCount <= 1;
                TextureCreationFlags flags = (srcMipCount > 1 || genMips) ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
                var tex = genMips
                    ? new Texture2D(width, height, srcFmt, flags)
                    : new Texture2D(width, height, srcFmt, srcMipCount, flags);
                for (int m = 0; m < srcMipCount; m++)
                {
                    var mipData = cube.GetPixelData<byte>(m, (CubemapFace)slice);
                    tex.SetPixelData(mipData, m);
                }
                tex.Apply(genMips, false);
                ownsTexture = true;
                return tex;
            }

            if (source is Texture2DArray arr && arr.isReadable)
            {
                bool genMips = generateCpuMipmaps && srcMipCount <= 1;
                TextureCreationFlags flags = (srcMipCount > 1 || genMips) ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
                var tex = genMips
                    ? new Texture2D(width, height, srcFmt, flags)
                    : new Texture2D(width, height, srcFmt, srcMipCount, flags);
                for (int m = 0; m < srcMipCount; m++)
                {
                    var mipData = arr.GetPixelData<byte>(m, slice);
                    tex.SetPixelData(mipData, m);
                }
                tex.Apply(genMips, false);
                ownsTexture = true;
                return tex;
            }

            if ((SystemInfo.copyTextureSupport & CopyTextureSupport.TextureToRT) != 0)
            {
                var desc = new RenderTextureDescriptor(width, height, srcFmt, 0)
                {
                    useMipMap = srcMipCount > 1,
                    autoGenerateMips = false,
                };
                var rt = new RenderTexture(desc);
                if (rt.Create())
                {
                    for (int m = 0; m < srcMipCount; m++)
                    {
                        Graphics.CopyTexture(source, slice, m, rt, 0, m);
                    }
                    ownsTexture = true;
                    return rt;
                }
                UnityEngine.Object.DestroyImmediate(rt);
            }

            Debug.LogError($"Software decompression fallback for non-readable {source.GetType().Name} requires TextureToRT CopyTexture support or isReadable == true.");
            return null;
        }

        private static bool DecompressRawIntoSlicedDestination(
            AstcRaw raw,
            int width,
            int height,
            int mipCount,
            BlockSize blockSize,
            bool srgb,
            bool isHdr,
            int threadCount,
            Action<byte[], int> setMipData)
        {
            if (raw == null || !GetBlockSize(blockSize, out uint bx, out uint by, out _))
                return false;

            int outputBitness = isHdr ? 16 : 8;
            int srcOffset = 0;
            for (int mip = 0; mip < mipCount; mip++)
            {
                int mipW = Math.Max(1, width >> mip);
                int mipH = Math.Max(1, height >> mip);
                int mipBytes = ((mipW + (int)bx - 1) / (int)bx) * ((mipH + (int)by - 1) / (int)by) * 16;
                if (srcOffset + mipBytes > raw.Length)
                    return false;

                byte[] rgba = AstcCpuBackend.DecompressToBytes(
                    raw.Data + srcOffset,
                    mipBytes,
                    mipW,
                    mipH,
                    blockSize,
                    srgb,
                    isHdr,
                    outputBitness,
                    threadCount);
                if (rgba == null)
                    return false;

                setMipData(rgba, mip);
                srcOffset += mipBytes;
            }
            return true;
        }

        private static bool DecompressContiguousSlicesIntoDestination(
            AstcRaw raw,
            int width,
            int height,
            int mipCount,
            int sliceCount,
            BlockSize blockSize,
            bool srgb,
            bool isHdr,
            int threadCount,
            Action<byte[], int, int> setSliceMipData)
        {
            if (raw == null || !GetBlockSize(blockSize, out uint bx, out uint by, out _))
                return false;

            int outputBitness = isHdr ? 16 : 8;
            int srcOffset = 0;
            for (int slice = 0; slice < sliceCount; slice++)
            {
                for (int mip = 0; mip < mipCount; mip++)
                {
                    int mipW = Math.Max(1, width >> mip);
                    int mipH = Math.Max(1, height >> mip);
                    int mipBytes = ((mipW + (int)bx - 1) / (int)bx) * ((mipH + (int)by - 1) / (int)by) * 16;
                    if (srcOffset + mipBytes > raw.Length)
                        return false;

                    byte[] rgba = AstcCpuBackend.DecompressToBytes(
                        raw.Data + srcOffset,
                        mipBytes,
                        mipW,
                        mipH,
                        blockSize,
                        srgb,
                        isHdr,
                        outputBitness,
                        threadCount);
                    if (rgba == null)
                        return false;

                    setSliceMipData(rgba, slice, mip);
                    srcOffset += mipBytes;
                }
            }
            return true;
        }

        private static Cubemap CompressCubemapCpu(Cubemap source, AstcCompressOptions options)
        {
            if (!TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt))
                return null;

            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError("CPU ASTC Cubemap compression requires native/WASM astc-encoder support.");
                return null;
            }

            if (!source.isReadable)
            {
                Debug.LogError("CPU ASTC Cubemap compression requires a readable Cubemap (isReadable == true).");
                return null;
            }

            if (!CanCreateAstcTexture(targetAstcFmt))
            {
                Debug.LogError($"ASTC Cubemap format '{targetAstcFmt}' is not supported on this device. Enable FallbackToSoftwareDecompress to software-decode.");
                return null;
            }

            int width = source.width;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            bool genCpuMips = options.GenerateMipmaps && source.mipmapCount <= 1;
            int outMipCount = genCpuMips ? AstcGpuBackend.CalculateFullMipCount(width, width) : srcMipCount;

            AstcCompressOptions cpuOpts = options;
            cpuOpts.Backend = EncodeBackend.Cpu;
            cpuOpts.IncludeMipmaps = outMipCount > 1;
            cpuOpts.GenerateMipmaps = false;

            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Cubemap(width, targetAstcFmt, flags, outMipCount);
            try
            {
                dst.name = source.name;
                for (int face = 0; face < 6; face++)
                {
                    Texture sliceTex = ExtractSliceForFallback(source, face, srcMipCount, out bool ownsTex, genCpuMips);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = sliceTex.CompressTexture(cpuOpts);
                        if (raw == null)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                        int capturedFace = face;
                        AstcGpuBackend.UploadSliceMipsFromRaw(raw, width, width, outMipCount, sliceCount: 1, options.BlockSize,
                            (view, _, mip) => dst.SetPixelData(view, mip, (CubemapFace)capturedFace));
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static async Task<Cubemap> CompressCubemapCpuAsync(
            Cubemap source,
            AstcCompressOptions options,
            CancellationToken cancellationToken)
        {
            if (!TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt))
                return null;

            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError("CPU ASTC Cubemap compression requires native/WASM astc-encoder support.");
                return null;
            }

            if (!source.isReadable)
            {
                Debug.LogError("CPU ASTC Cubemap compression requires a readable Cubemap (isReadable == true).");
                return null;
            }

            if (!CanCreateAstcTexture(targetAstcFmt))
            {
                Debug.LogError($"ASTC Cubemap format '{targetAstcFmt}' is not supported on this device. Enable FallbackToSoftwareDecompress to software-decode.");
                return null;
            }

            int width = source.width;
            string texName = source.name;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            bool genCpuMips = options.GenerateMipmaps && source.mipmapCount <= 1;
            int outMipCount = genCpuMips ? AstcGpuBackend.CalculateFullMipCount(width, width) : srcMipCount;

            AstcCompressOptions cpuOpts = options;
            cpuOpts.Backend = EncodeBackend.Cpu;
            cpuOpts.IncludeMipmaps = outMipCount > 1;
            cpuOpts.GenerateMipmaps = false;

            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Cubemap(width, targetAstcFmt, flags, outMipCount);
            try
            {
                dst.name = texName;
                for (int face = 0; face < 6; face++)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    Texture sliceTex = ExtractSliceForFallback(source, face, srcMipCount, out bool ownsTex, genCpuMips);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = await sliceTex.CompressTextureAsync(cpuOpts, cancellationToken);
                        if (raw == null)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                        int capturedFace = face;
                        AstcGpuBackend.UploadSliceMipsFromRaw(raw, width, width, outMipCount, sliceCount: 1, options.BlockSize,
                            (view, _, mip) => dst.SetPixelData(view, mip, (CubemapFace)capturedFace));
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static Texture2DArray CompressTexture2DArrayCpu(Texture2DArray source, AstcCompressOptions options)
        {
            if (!TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt))
                return null;

            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError("CPU ASTC Texture2DArray compression requires native/WASM astc-encoder support.");
                return null;
            }

            if (!source.isReadable)
            {
                Debug.LogError("CPU ASTC Texture2DArray compression requires a readable Texture2DArray (isReadable == true).");
                return null;
            }

            if (!CanCreateAstcTexture(targetAstcFmt))
            {
                Debug.LogError($"ASTC Texture2DArray format '{targetAstcFmt}' is not supported on this device. Enable FallbackToSoftwareDecompress to software-decode.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            int depth = source.depth;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            bool genCpuMips = options.GenerateMipmaps && source.mipmapCount <= 1;
            int outMipCount = genCpuMips ? AstcGpuBackend.CalculateFullMipCount(width, height) : srcMipCount;

            AstcCompressOptions cpuOpts = options;
            cpuOpts.Backend = EncodeBackend.Cpu;
            cpuOpts.IncludeMipmaps = outMipCount > 1;
            cpuOpts.GenerateMipmaps = false;

            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Texture2DArray(width, height, depth, targetAstcFmt, flags, outMipCount);
            try
            {
                dst.name = source.name;
                for (int slice = 0; slice < depth; slice++)
                {
                    Texture sliceTex = ExtractSliceForFallback(source, slice, srcMipCount, out bool ownsTex, genCpuMips);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = sliceTex.CompressTexture(cpuOpts);
                        if (raw == null)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                        int capturedSlice = slice;
                        AstcGpuBackend.UploadSliceMipsFromRaw(raw, width, height, outMipCount, sliceCount: 1, options.BlockSize,
                            (view, _, mip) => dst.SetPixelData(view, mip, capturedSlice));
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static async Task<Texture2DArray> CompressTexture2DArrayCpuAsync(
            Texture2DArray source,
            AstcCompressOptions options,
            CancellationToken cancellationToken)
        {
            if (!TryResolveFallbackTargetFormat(source.graphicsFormat, options, out GraphicsFormat targetAstcFmt))
                return null;

            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError("CPU ASTC Texture2DArray compression requires native/WASM astc-encoder support.");
                return null;
            }

            if (!source.isReadable)
            {
                Debug.LogError("CPU ASTC Texture2DArray compression requires a readable Texture2DArray (isReadable == true).");
                return null;
            }

            if (!CanCreateAstcTexture(targetAstcFmt))
            {
                Debug.LogError($"ASTC Texture2DArray format '{targetAstcFmt}' is not supported on this device. Enable FallbackToSoftwareDecompress to software-decode.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            int depth = source.depth;
            string texName = source.name;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            bool genCpuMips = options.GenerateMipmaps && source.mipmapCount <= 1;
            int outMipCount = genCpuMips ? AstcGpuBackend.CalculateFullMipCount(width, height) : srcMipCount;

            AstcCompressOptions cpuOpts = options;
            cpuOpts.Backend = EncodeBackend.Cpu;
            cpuOpts.IncludeMipmaps = outMipCount > 1;
            cpuOpts.GenerateMipmaps = false;

            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Texture2DArray(width, height, depth, targetAstcFmt, flags, outMipCount);
            try
            {
                dst.name = texName;
                for (int slice = 0; slice < depth; slice++)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    Texture sliceTex = ExtractSliceForFallback(source, slice, srcMipCount, out bool ownsTex, genCpuMips);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = await sliceTex.CompressTextureAsync(cpuOpts, cancellationToken);
                        if (raw == null)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                        int capturedSlice = slice;
                        AstcGpuBackend.UploadSliceMipsFromRaw(raw, width, height, outMipCount, sliceCount: 1, options.BlockSize,
                            (view, _, mip) => dst.SetPixelData(view, mip, capturedSlice));
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static Cubemap CompressCubemapSoftwareFallback(Cubemap source, AstcCompressOptions options, GraphicsFormat targetAstcFmt)
        {
            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError($"Hardware ASTC format '{targetAstcFmt}' is not supported on this device and CPU/WASM software decompression library is unavailable.");
                return null;
            }

            int width = source.width;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            int outMipCount = (options.GenerateMipmaps && source.mipmapCount <= 1)
                ? AstcGpuBackend.CalculateFullMipCount(width, width)
                : srcMipCount;

            GraphicsFormat dstFmt = AstcKtxContainer.GetSoftwareDecompressFormat(targetAstcFmt, out bool srgb, out bool isHdr);
            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Cubemap(width, dstFmt, flags, outMipCount);
            try
            {
                dst.name = source.name;
                int threads = options.ThreadCount <= 0 ? 1 : options.ThreadCount;
                for (int face = 0; face < 6; face++)
                {
                    if (UseWebGLGpu && options.Backend != EncodeBackend.Cpu && AstcWebGLGpuBackend.IsSupported)
                    {
                        using AstcRaw webRaw = AstcWebGLGpuBackend.CompressSliceToRaw(
                            source, face, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, options.GenerateMipmaps);
                        if (webRaw != null)
                        {
                            if (!DecompressRawIntoSlicedDestination(
                                    webRaw, width, width, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                    (rgba, mip) => dst.SetPixelData(rgba, mip, (CubemapFace)face)))
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                return null;
                            }
                            continue;
                        }
                        if (options.Backend == EncodeBackend.Gpu)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }

                    Texture sliceTex = ExtractSliceForFallback(source, face, srcMipCount, out bool ownsTex);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = sliceTex.CompressTexture(options);
                        if (raw == null || !DecompressRawIntoSlicedDestination(
                                raw, width, width, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                (rgba, mip) => dst.SetPixelData(rgba, mip, (CubemapFace)face)))
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static async Task<Cubemap> CompressCubemapSoftwareFallbackAsync(
            Cubemap source,
            AstcCompressOptions options,
            GraphicsFormat targetAstcFmt,
            CancellationToken cancellationToken)
        {
            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError($"Hardware ASTC format '{targetAstcFmt}' is not supported on this device and CPU/WASM software decompression library is unavailable.");
                return null;
            }

            int width = source.width;
            string texName = source.name;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            int outMipCount = (options.GenerateMipmaps && source.mipmapCount <= 1)
                ? AstcGpuBackend.CalculateFullMipCount(width, width)
                : srcMipCount;

            GraphicsFormat dstFmt = AstcKtxContainer.GetSoftwareDecompressFormat(targetAstcFmt, out bool srgb, out bool isHdr);
            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Cubemap(width, dstFmt, flags, outMipCount);
            try
            {
                dst.name = texName;
                int threads = options.ThreadCount <= 0 ? 1 : options.ThreadCount;
                if (!UseWebGLGpu && options.Backend != EncodeBackend.Cpu && AstcGpuBackend.IsSupported && SystemInfo.supportsAsyncGPUReadback)
                {
                    using AstcRaw allFacesRaw = await AstcGpuBackend.CompressCubemapRawAsync(
                        source, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, cancellationToken, options.GenerateMipmaps);
                    if (allFacesRaw != null)
                    {
                        if (!DecompressContiguousSlicesIntoDestination(
                                allFacesRaw, width, width, outMipCount, 6, options.BlockSize, srgb, isHdr, threads,
                                (rgba, face, mip) => dst.SetPixelData(rgba, mip, (CubemapFace)face)))
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                        dst.Apply(false, options.MakeNoLongerReadable);
                        return dst;
                    }
                    if (options.Backend == EncodeBackend.Gpu)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }
                }

                for (int face = 0; face < 6; face++)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    if (UseWebGLGpu && options.Backend != EncodeBackend.Cpu && AstcWebGLGpuBackend.IsSupported)
                    {
                        using AstcRaw webRaw = await AstcWebGLGpuBackend.CompressSliceToRawAsync(
                            source, face, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, cancellationToken, options.GenerateMipmaps);
                        if (webRaw != null)
                        {
                            int capturedWebFace = face;
                            if (!DecompressRawIntoSlicedDestination(
                                    webRaw, width, width, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                    (rgba, mip) => dst.SetPixelData(rgba, mip, (CubemapFace)capturedWebFace)))
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                return null;
                            }
                            continue;
                        }
                        if (options.Backend == EncodeBackend.Gpu)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }

                    Texture sliceTex = ExtractSliceForFallback(source, face, srcMipCount, out bool ownsTex);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = await sliceTex.CompressTextureAsync(options, cancellationToken);
#if UNITY_WEBGL && !UNITY_EDITOR
                        await Task.Yield();
                        cancellationToken.ThrowIfCancellationRequested();
#endif
                        int capturedFace = face;
                        if (raw == null || !DecompressRawIntoSlicedDestination(
                                raw, width, width, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                (rgba, mip) => dst.SetPixelData(rgba, mip, (CubemapFace)capturedFace)))
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static Texture2DArray CompressTexture2DArraySoftwareFallback(Texture2DArray source, AstcCompressOptions options, GraphicsFormat targetAstcFmt)
        {
            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError($"Hardware ASTC format '{targetAstcFmt}' is not supported on this device and CPU/WASM software decompression library is unavailable.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            int depth = source.depth;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            int outMipCount = (options.GenerateMipmaps && source.mipmapCount <= 1)
                ? AstcGpuBackend.CalculateFullMipCount(width, height)
                : srcMipCount;

            GraphicsFormat dstFmt = AstcKtxContainer.GetSoftwareDecompressFormat(targetAstcFmt, out bool srgb, out bool isHdr);
            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Texture2DArray(width, height, depth, dstFmt, flags, outMipCount);
            try
            {
                dst.name = source.name;
                int threads = options.ThreadCount <= 0 ? 1 : options.ThreadCount;
                for (int slice = 0; slice < depth; slice++)
                {
                    if (UseWebGLGpu && options.Backend != EncodeBackend.Cpu && AstcWebGLGpuBackend.IsSupported)
                    {
                        using AstcRaw webRaw = AstcWebGLGpuBackend.CompressSliceToRaw(
                            source, slice, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, options.GenerateMipmaps);
                        if (webRaw != null)
                        {
                            int capturedWebSlice = slice;
                            if (!DecompressRawIntoSlicedDestination(
                                    webRaw, width, height, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                    (rgba, mip) => dst.SetPixelData(rgba, mip, capturedWebSlice)))
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                return null;
                            }
                            continue;
                        }
                        if (options.Backend == EncodeBackend.Gpu)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }

                    Texture sliceTex = ExtractSliceForFallback(source, slice, srcMipCount, out bool ownsTex);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = sliceTex.CompressTexture(options);
                        if (raw == null || !DecompressRawIntoSlicedDestination(
                                raw, width, height, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                (rgba, mip) => dst.SetPixelData(rgba, mip, slice)))
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static async Task<Texture2DArray> CompressTexture2DArraySoftwareFallbackAsync(
            Texture2DArray source,
            AstcCompressOptions options,
            GraphicsFormat targetAstcFmt,
            CancellationToken cancellationToken)
        {
            if (!AstcCpuBackend.IsSupported)
            {
                Debug.LogError($"Hardware ASTC format '{targetAstcFmt}' is not supported on this device and CPU/WASM software decompression library is unavailable.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            int depth = source.depth;
            string texName = source.name;
            int srcMipCount = options.IncludeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            int outMipCount = (options.GenerateMipmaps && source.mipmapCount <= 1)
                ? AstcGpuBackend.CalculateFullMipCount(width, height)
                : srcMipCount;

            GraphicsFormat dstFmt = AstcKtxContainer.GetSoftwareDecompressFormat(targetAstcFmt, out bool srgb, out bool isHdr);
            TextureCreationFlags flags = outMipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Texture2DArray(width, height, depth, dstFmt, flags, outMipCount);
            try
            {
                dst.name = texName;
                int threads = options.ThreadCount <= 0 ? 1 : options.ThreadCount;
                if (!UseWebGLGpu && options.Backend != EncodeBackend.Cpu && AstcGpuBackend.IsSupported && SystemInfo.supportsAsyncGPUReadback)
                {
                    using AstcRaw allSlicesRaw = await AstcGpuBackend.CompressTexture2DArrayRawAsync(
                        source, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, cancellationToken, options.GenerateMipmaps);
                    if (allSlicesRaw != null)
                    {
                        if (!DecompressContiguousSlicesIntoDestination(
                                allSlicesRaw, width, height, outMipCount, depth, options.BlockSize, srgb, isHdr, threads,
                                (rgba, slice, mip) => dst.SetPixelData(rgba, mip, slice)))
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                        dst.Apply(false, options.MakeNoLongerReadable);
                        return dst;
                    }
                    if (options.Backend == EncodeBackend.Gpu)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }
                }

                for (int slice = 0; slice < depth; slice++)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    if (UseWebGLGpu && options.Backend != EncodeBackend.Cpu && AstcWebGLGpuBackend.IsSupported)
                    {
                        using AstcRaw webRaw = await AstcWebGLGpuBackend.CompressSliceToRawAsync(
                            source, slice, options.TextureType, options.BlockSize, options.Quality, options.IncludeMipmaps, options.UseAlphaWeight, cancellationToken, options.GenerateMipmaps);
                        if (webRaw != null)
                        {
                            int capturedWebSlice = slice;
                            if (!DecompressRawIntoSlicedDestination(
                                    webRaw, width, height, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                    (rgba, mip) => dst.SetPixelData(rgba, mip, capturedWebSlice)))
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                return null;
                            }
                            continue;
                        }
                        if (options.Backend == EncodeBackend.Gpu)
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }

                    Texture sliceTex = ExtractSliceForFallback(source, slice, srcMipCount, out bool ownsTex);
                    if (sliceTex == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    try
                    {
                        using AstcRaw raw = await sliceTex.CompressTextureAsync(options, cancellationToken);
#if UNITY_WEBGL && !UNITY_EDITOR
                        await Task.Yield();
                        cancellationToken.ThrowIfCancellationRequested();
#endif
                        int capturedSlice = slice;
                        if (raw == null || !DecompressRawIntoSlicedDestination(
                                raw, width, height, outMipCount, options.BlockSize, srgb, isHdr, threads,
                                (rgba, mip) => dst.SetPixelData(rgba, mip, capturedSlice)))
                        {
                            UnityEngine.Object.DestroyImmediate(dst);
                            return null;
                        }
                    }
                    finally
                    {
                        if (ownsTex && sliceTex != null)
                        {
                            if (sliceTex is RenderTexture rt) rt.Release();
                            UnityEngine.Object.DestroyImmediate(sliceTex);
                        }
                    }
                }

                dst.Apply(false, options.MakeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static byte[] BuildAstcFileBytes(AstcRaw raw, BlockSize blockSize, int width, int height)
        {
            if (raw == null)
            {
                return null;
            }

            raw.ThrowIfDisposed();

            byte[] output = new byte[AstcHeader.HeaderSize + raw.Length];
            GetBlockSize(blockSize, out uint dimX, out uint dimY, out uint dimZ);
            AstcHeader.WriteTo(output, 0, dimX, dimY, dimZ, width, height, 1);
            Marshal.Copy(raw.Data, output, AstcHeader.HeaderSize, raw.Length);
            return output;
        }
    }
}

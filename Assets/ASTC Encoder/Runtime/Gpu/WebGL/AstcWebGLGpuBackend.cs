// SPDX-License-Identifier: MIT
using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    /// <summary>
    /// Zero-readback WebGL 2.0 GPU ASTC encoding backend (#version 300 es fullscreen-triangle
    /// Fragment Shader -> GL_RGBA32UI FBO -> dual-bound PIXEL_PACK_BUFFER / PIXEL_UNPACK_BUFFER ->
    /// compressedTexSubImage2D/3D, plus non-blocking fenceSync + clientWaitSync + getBufferSubData
    /// async raw byte readback).
    /// </summary>
    internal static class AstcWebGLGpuBackend
    {
        private const int k_BytesPerBlock = 16;

        private const int k_TexKind2D = 0;
        private const int k_TexKindCube = 1;
        private const int k_TexKind2DArray = 2;

        private const int k_ModeLdrRgb = 0;
        private const int k_ModeLdrRgba = 1;
        private const int k_ModeLdrNormal = 2;
        private const int k_ModeHdrRgb = 3;
        private const int k_ModeHdrRgba = 4;

        private const int k_MipProgramKeyLdr = 100;
        private const int k_MipProgramKeyHdr = 101;
        private const int k_Fast4x4RgbaProgramKey = 110;
        private const int k_Fast4x4NormalProgramKey = 111;

#if UNITY_WEBGL && !UNITY_EDITOR
        [DllImport("__Internal")]
        private static extern int AstcWebGL2_IsSupported();

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_SupportsHardwareAstc(int isHdr);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_SupportsFloatColorBuffer();

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_HasProgram(int programKey);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_RegisterProgram(int programKey, string vsSource, string fsSource, int asyncCompile);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_PollProgramReady(int programKey);

        [DllImport("__Internal")]
        private static extern void AstcWebGL2_ReleaseCache();

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_BeginBatch();

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_EndBatch();

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_EncodeToTexture(
            int encodeProgKey,
            int mipProgKey,
            int srcTexId,
            int srcKind,
            int srcSlice,
            int dstTexId,
            int dstKind,
            int dstSlice,
            int width,
            int height,
            int mipCount,
            int generateMipmaps,
            int blockSlot,
            int mode,
            int isSrgb,
            int isHdr,
            int useAlphaWeight);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_EncodeMipTailToTexture(
            int encodeProgKey,
            int mipProgKey,
            int srcTexId,
            int srcKind,
            int srcSlice,
            int dstTexId,
            int dstKind,
            int dstSlice,
            int width,
            int height,
            int startMip,
            int mipCount,
            int generateMipmaps,
            int blockSlot,
            int mode,
            int isSrgb,
            int isHdr,
            int useAlphaWeight);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_EncodeStripToTexture(
            int encodeProgKey,
            int srcTexId,
            int srcKind,
            int srcSlice,
            int srcMip,
            int dstTexId,
            int dstKind,
            int dstSlice,
            int dstMip,
            int mipW,
            int mipH,
            int stripY,
            int stripH,
            int blockSlot,
            int mode,
            int isSrgb,
            int isHdr,
            int useAlphaWeight);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_EncodeRegionToTexture(
            int encodeProgKey,
            int srcTexId,
            int srcKind,
            int srcSlice,
            int srcMip,
            int srcMipW,
            int srcMipH,
            int dstTexId,
            int dstKind,
            int dstSlice,
            int dstMip,
            int dstMipW,
            int dstMipH,
            int destX,
            int destY,
            int blockSlot,
            int mode,
            int isSrgb,
            int isHdr,
            int useAlphaWeight);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_EncodeToBytesSync(
            int encodeProgKey,
            int mipProgKey,
            int srcTexId,
            int srcKind,
            int srcSlice,
            int width,
            int height,
            int mipCount,
            int generateMipmaps,
            int blockSlot,
            int mode,
            int isSrgb,
            int isHdr,
            int useAlphaWeight,
            IntPtr dstPtr,
            int totalBytes);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_BeginEncodeToBytesAsync(
            int encodeProgKey,
            int mipProgKey,
            int srcTexId,
            int srcKind,
            int srcSlice,
            int width,
            int height,
            int mipCount,
            int generateMipmaps,
            int blockSlot,
            int mode,
            int isSrgb,
            int isHdr,
            int useAlphaWeight,
            int totalBytes);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_PollAsyncReadback(int jobId);

        [DllImport("__Internal")]
        private static extern int AstcWebGL2_CopyAsyncReadback(int jobId, IntPtr dstPtr, int maxBytes);

        [DllImport("__Internal")]
        private static extern void AstcWebGL2_FreeAsyncReadback(int jobId);
#endif

        /// <summary>
        /// True when running in a browser WebGL 2.0 player (OpenGL ES 3.0 backend under UNITY_WEBGL,
        /// excluding Unity Editor and Unity 6 WebGPU where Compute Shaders are used instead).
        /// </summary>
        internal static bool IsActivePlatform
        {
            get
            {
#if UNITY_WEBGL && !UNITY_EDITOR
                return SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
#else
                return false;
#endif
            }
        }

        /// <summary>
        /// True when WebGL 2.0 GPU ASTC encoding is active and at least one non-stripped shader variant exists.
        /// Raw byte compression (CompressTexture / CompressTextureAsync / EncodeToKTX) is supported on
        /// all WebGL 2.0 browsers even without WEBGL_compressed_texture_astc.
        /// </summary>
        internal static bool IsSupported
        {
            get
            {
#if UNITY_WEBGL && !UNITY_EDITOR
                bool hasShaders = AstcWebGL2Shaders.HasAnyCompiledShader;
                return IsActivePlatform && hasShaders && AstcWebGL2_IsSupported() != 0;
#else
                return false;
#endif
            }
        }

        internal static bool SupportsHardwareAstc(bool isHdr = false)
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported)
                return false;
            bool hdrEnabled = AstcStripConfig.IsHdrEnabled;
            if (isHdr && !hdrEnabled)
                return false;
            return AstcWebGL2_SupportsHardwareAstc(isHdr ? 1 : 0) != 0;
#else
            return false;
#endif
        }

        internal static bool SupportsFloatColorBuffer()
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            return IsSupported && AstcWebGL2_SupportsFloatColorBuffer() != 0;
#else
            return false;
#endif
        }

        internal static bool SupportsDirectCopy(BlockSize blockSize, bool srgb = false, bool isHdr = false)
        {
            if (!IsSupported)
                return false;
            if (!AstcStripConfig.IsBlockSizeEnabled(blockSize))
                return false;
            bool hdrEnabled = AstcStripConfig.IsHdrEnabled;
            if (isHdr && !hdrEnabled)
                return false;
            if (!SupportsHardwareAstc(isHdr))
                return false;

            GraphicsFormat astcFormat = AstcGpuBackend.GetAstcGraphicsFormat(blockSize, srgb, isHdr);
            return Encoder.CanCreateAstcTexture(astcFormat);
        }

        internal static bool CanUseDirectCopy(int width, int height, int mipCount, BlockSize blockSize, GraphicsFormat astcFormat)
        {
            if (width <= 0 || height <= 0 || mipCount <= 0)
                return false;
            if (!IsSupported || !AstcStripConfig.IsBlockSizeEnabled(blockSize))
                return false;
            if (!Encoder.GetBlockSize(blockSize, out _, out _, out _))
                return false;

            bool isHdr = AstcGpuBackend.IsFloatingPointFormat(astcFormat);
            bool hdrEnabled = AstcStripConfig.IsHdrEnabled;
            if (isHdr && !hdrEnabled)
                return false;

            // WebGL 2.0 dual-bound PBO + compressedTexSubImage2D natively supports arbitrary non-divisible
            // dimensions and 1x1 mip tails across all ASTC block sizes (4x4..12x12).
            return SupportsHardwareAstc(isHdr) && Encoder.CanCreateAstcTexture(astcFormat);
        }

        internal static bool CanUseDirectCompress(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            bool includeMipmaps,
            bool generateMipmaps,
            out GraphicsFormat astcFormat,
            out int mipCount,
            out bool willGenMips)
        {
            astcFormat = GraphicsFormat.None;
            mipCount = 1;
            willGenMips = false;

            if (!IsSupported || !IsInputSupported(source))
                return false;
            if (!AstcStripConfig.IsBlockSizeEnabled(blockSize))
                return false;

            astcFormat = AstcGpuBackend.ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            bool hdrEnabled = AstcStripConfig.IsHdrEnabled;
            if (isHdr && !hdrEnabled)
                return false;
            if (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(astcFormat))
                return false;

            mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out willGenMips);
            return CanUseDirectCopy(source.width, source.height, mipCount, blockSize, astcFormat);
        }

        internal static bool IsInputSupported(Texture texture)
        {
            return IsInputSupportedCore(texture, allowSliced: false);
        }

        internal static bool IsSliceableInputSupported(Texture texture)
        {
            return IsInputSupportedCore(texture, allowSliced: true);
        }

        private static bool IsInputSupportedCore(Texture texture, bool allowSliced)
        {
            if (texture == null || texture.width <= 0 || texture.height <= 0)
                return false;

            if (texture.dimension != TextureDimension.Tex2D)
            {
                if (!allowSliced || (texture.dimension != TextureDimension.Tex2DArray && texture.dimension != TextureDimension.Cube))
                    return false;
            }

            if (texture is RenderTexture rt && rt.antiAliasing > 1)
                return false;

            GraphicsFormat format = texture.graphicsFormat;
            if (format == GraphicsFormat.None)
                return false;

            if (GraphicsFormatUtility.IsDepthFormat(format)
                || GraphicsFormatUtility.IsStencilFormat(format)
                || GraphicsFormatUtility.IsIntegerFormat(format)
                || (!AstcGpuBackend.IsFloatingPointFormat(format) && GraphicsFormatUtility.IsSignedFormat(format)))
            {
                return false;
            }

            return true;
        }

        [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.SubsystemRegistration)]
        private static void ResetStatics()
        {
            ReleaseCache();
            Application.quitting -= ReleaseCache;
            Application.quitting += ReleaseCache;
        }

        /// <summary>
        /// Pre-compiles WebGL 2.0 encode &amp; mipmap GLSL ES 3.00 programs for <paramref name="blockSize"/>.
        /// Uses KHR_parallel_shader_compile asynchronously when supported by the browser so main-thread frame time is not stalled.
        /// </summary>
        internal static void Preload(BlockSize blockSize = AstcEnumValues.DefaultBlockSize)
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported)
                return;

            if (!AstcStripConfig.IsBlockSizeEnabled(blockSize))
            {
                string def = AstcStripConfig.GetStripDefineForBlockSize(blockSize);
                if (def != null)
                    Debug.LogError($"ASTC block size '{blockSize}' is disabled by Scripting Define Symbol '{def}'.");
                return;
            }

            int slot = BlockSizeToSlot(blockSize);
            if (slot < 0)
                return;

            CompressQuality[] tierQualities =
            {
                AstcEnumValues.QualityFast,
                AstcEnumValues.QualityMedium,
                AstcEnumValues.QualityThorough
            };

            bool hdrEnabled = AstcStripConfig.IsHdrEnabled;
            for (int hdrIdx = 0; hdrIdx < 2; hdrIdx++)
            {
                bool isHdr = hdrIdx == 1;
                if (isHdr && !hdrEnabled)
                    continue;

                for (uint tier = 0u; tier <= 2u; tier++)
                {
                    if (!AstcStripConfig.IsQualityTierEnabled(tier))
                        continue;

                    if (!isHdr && slot == 0 && tier == 0u)
                    {
                        EnsureEncodeProgramRegistered(slot, blockSize, false, tierQualities[tier], tier, k_ModeLdrRgb, asyncCompile: true);
                        EnsureEncodeProgramRegistered(slot, blockSize, false, tierQualities[tier], tier, k_ModeLdrRgba, asyncCompile: true);
                        EnsureEncodeProgramRegistered(slot, blockSize, false, tierQualities[tier], tier, k_ModeLdrNormal, asyncCompile: true);
                    }
                    else
                    {
                        EnsureEncodeProgramRegistered(slot, blockSize, isHdr, tierQualities[tier], tier, isHdr ? k_ModeHdrRgba : k_ModeLdrRgba, asyncCompile: true);
                    }
                }
            }

            EnsureMipProgramRegistered(isHdr: false, asyncCompile: true);
            if (hdrEnabled)
            {
                EnsureMipProgramRegistered(isHdr: true, asyncCompile: true);
            }
#endif
        }

        /// <summary>
        /// Releases all cached WebGL 2.0 programs, FBOs, GL_RGBA32UI intermediate textures, mip textures, and PBOs.
        /// </summary>
        internal static void ReleaseCache()
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (IsActivePlatform)
            {
                AstcWebGL2_ReleaseCache();
            }
#endif
        }

        internal readonly struct BatchScope : IDisposable
        {
            private readonly bool m_Active;

            internal BatchScope(bool active)
            {
                m_Active = active;
            }

            public void Dispose()
            {
                if (m_Active)
                {
                    EndBatch();
                }
            }
        }

        internal static bool BeginBatch()
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            return IsSupported && AstcWebGL2_BeginBatch() > 0;
#else
            return false;
#endif
        }

        internal static void EndBatch()
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (IsActivePlatform)
            {
                AstcWebGL2_EndBatch();
            }
#endif
        }

        internal static BatchScope BeginBatchScope()
        {
            return new BatchScope(BeginBatch());
        }

        internal static Texture2D CompressToTexture(Texture source, AstcCompressOptions options)
        {
            if (source == null)
            {
                Debug.LogError("Source texture is null.");
                return null;
            }
            return CompressToTexture(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                options.GenerateMipmaps);
        }

        internal static Texture2D CompressToTexture(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (!Validate2DTextureCompressArgs(source, textureType, blockSize, quality, requireHardwareAstc: true,
                    out GraphicsFormat astcFormat, out int slot, out int mode, out bool isSrgb, out bool isHdr, out uint qualityTier))
            {
                return null;
            }

            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);
            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: false);
            if (encodeProgKey < 0)
            {
                Debug.LogError($"Failed to compile WebGL2 ASTC encoder shader for {blockSize} (HDR={isHdr}, tier={qualityTier}).");
                return null;
            }

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: false);
                if (mipProgKey < 0)
                {
                    Debug.LogError("Failed to compile WebGL2 ASTC mipmap generator shader.");
                    return null;
                }
            }

            int srcTexId = EnsureNativeTextureId(source);
            if (srcTexId <= 0)
            {
                Debug.LogError("Source texture does not have a valid native WebGL2 texture handle.");
                return null;
            }

            Texture2D dst = CreateInitializedDestinationTexture2D(source.width, source.height, astcFormat, mipCount, source.name, out int dstTexId);
            if (dst == null)
                return null;

            int ok = AstcWebGL2_EncodeToTexture(
                encodeProgKey,
                mipProgKey,
                srcTexId,
                k_TexKind2D,
                0,
                dstTexId,
                k_TexKind2D,
                0,
                source.width,
                source.height,
                mipCount,
                willGenMips ? 1 : 0,
                slot,
                mode,
                isSrgb ? 1 : 0,
                isHdr ? 1 : 0,
                useAlphaWeight ? 1 : 0);

            if (ok == 0)
            {
                UnityEngine.Object.DestroyImmediate(dst);
                Debug.LogError("WebGL2 zero-readback ASTC texture compression failed.");
                return null;
            }

            return dst;
#else
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        internal static Task<Texture2D> CompressToTextureAsync(
            Texture source,
            AstcCompressOptions options,
            CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
                return Task.FromCanceled<Texture2D>(cancellationToken);
            if (source == null)
            {
                Debug.LogError("Source texture is null.");
                return Task.FromResult<Texture2D>(null);
            }
            return CompressToTextureAsync(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                cancellationToken,
                options.GenerateMipmaps);
        }

        internal static async Task<Texture2D> CompressToTextureAsync(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken = default,
            bool generateMipmaps = false)
        {
            if (cancellationToken.IsCancellationRequested)
                throw new OperationCanceledException(cancellationToken);

#if UNITY_WEBGL && !UNITY_EDITOR
            if (!Validate2DTextureCompressArgs(source, textureType, blockSize, quality, requireHardwareAstc: true,
                    out GraphicsFormat astcFormat, out int slot, out int mode, out bool isSrgb, out bool isHdr, out uint qualityTier))
            {
                return null;
            }

            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);

            // If KHR_parallel_shader_compile is available, compile asynchronously across frames before drawing.
            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: true);
            if (encodeProgKey < 0)
            {
                Debug.LogError($"Failed to compile WebGL2 ASTC encoder shader for {blockSize} (HDR={isHdr}, tier={qualityTier}).");
                return null;
            }
            if (!await WaitProgramReadyAsync(encodeProgKey, cancellationToken))
                return null;

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: true);
                if (mipProgKey < 0 || !await WaitProgramReadyAsync(mipProgKey, cancellationToken))
                    return null;
            }

            cancellationToken.ThrowIfCancellationRequested();
            if (source == null)
                return null;

            int srcTexId = EnsureNativeTextureId(source);
            if (srcTexId <= 0)
            {
                Debug.LogError("Source texture does not have a valid native WebGL2 texture handle.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            Texture2D dst = CreateInitializedDestinationTexture2D(width, height, astcFormat, mipCount, source.name, out int dstTexId);
            if (dst == null)
                return null;

            long mip0Texels = (long)width * height;
            bool shouldTileMip0 = (qualityTier >= 1u && mip0Texels >= 512L * 512L)
                               || (qualityTier == 0u && mip0Texels >= 2048L * 2048L);
            if (shouldTileMip0 && Encoder.GetBlockSize(blockSize, out _, out uint blockY, out _))
            {
                int bDim = (int)blockY;
                long stripTexelBudget = qualityTier >= 2u ? 65536L : (qualityTier == 1u ? 262144L : 1048576L);
                int targetRows = Math.Max(bDim, (int)(stripTexelBudget / Math.Max(1, width)));
                int stripH = Math.Max(bDim, (targetRows / bDim) * bDim);

                if (stripH < height)
                {
                    try
                    {
                        for (int stripY = 0; stripY < height; stripY += stripH)
                        {
                            if (stripY > 0)
                            {
                                await Task.Yield();
                                cancellationToken.ThrowIfCancellationRequested();
                                if (source == null)
                                {
                                    UnityEngine.Object.DestroyImmediate(dst);
                                    return null;
                                }
                                srcTexId = EnsureNativeTextureId(source);
                                if (srcTexId <= 0)
                                {
                                    UnityEngine.Object.DestroyImmediate(dst);
                                    return null;
                                }
                            }

                            int curStripH = Math.Min(stripH, height - stripY);
                            int okStrip = AstcWebGL2_EncodeStripToTexture(
                                encodeProgKey,
                                srcTexId,
                                k_TexKind2D,
                                0,
                                0,
                                dstTexId,
                                k_TexKind2D,
                                0,
                                0,
                                width,
                                height,
                                stripY,
                                curStripH,
                                slot,
                                mode,
                                isSrgb ? 1 : 0,
                                isHdr ? 1 : 0,
                                useAlphaWeight ? 1 : 0);

                            if (okStrip == 0)
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                Debug.LogError($"WebGL2 strip-tiled async ASTC compression failed at stripY={stripY}.");
                                return null;
                            }
                        }

                        if (mipCount > 1)
                        {
                            await Task.Yield();
                            cancellationToken.ThrowIfCancellationRequested();
                            if (source == null)
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                return null;
                            }
                            srcTexId = EnsureNativeTextureId(source);
                            if (srcTexId <= 0)
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                return null;
                            }

                            int okTail = AstcWebGL2_EncodeMipTailToTexture(
                                encodeProgKey,
                                mipProgKey,
                                srcTexId,
                                k_TexKind2D,
                                0,
                                dstTexId,
                                k_TexKind2D,
                                0,
                                width,
                                height,
                                1,
                                mipCount,
                                willGenMips ? 1 : 0,
                                slot,
                                mode,
                                isSrgb ? 1 : 0,
                                isHdr ? 1 : 0,
                                useAlphaWeight ? 1 : 0);

                            if (okTail == 0)
                            {
                                UnityEngine.Object.DestroyImmediate(dst);
                                Debug.LogError("WebGL2 strip-tiled async ASTC mip tail compression failed.");
                                return null;
                            }
                        }

                        return dst;
                    }
                    catch
                    {
                        if (dst != null)
                            UnityEngine.Object.DestroyImmediate(dst);
                        throw;
                    }
                }
            }

            int ok = AstcWebGL2_EncodeToTexture(
                encodeProgKey,
                mipProgKey,
                srcTexId,
                k_TexKind2D,
                0,
                dstTexId,
                k_TexKind2D,
                0,
                width,
                height,
                mipCount,
                willGenMips ? 1 : 0,
                slot,
                mode,
                isSrgb ? 1 : 0,
                isHdr ? 1 : 0,
                useAlphaWeight ? 1 : 0);

            if (ok == 0)
            {
                UnityEngine.Object.DestroyImmediate(dst);
                Debug.LogError("WebGL2 zero-readback async ASTC texture compression failed.");
                return null;
            }

            return dst;
#else
            await Task.CompletedTask;
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        /// <summary>
        /// Encodes a single source mip/slice into a destination ASTC texture mip/slice or block-aligned (destX, destY) atlas sub-region
        /// with zero CPU readback. Supports Texture2D, Cubemap faces (0..5), and Texture2DArray slices (0..depth-1).
        /// Throws validation exceptions matching <see cref="AstcGpuBackend.Encode"/>.
        /// </summary>
        internal static void Encode(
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
            if (cmd == null)
                throw new ArgumentNullException(nameof(cmd));

            ValidateRegionEncodeOrThrow(
                source,
                destination,
                textureType,
                blockSize,
                quality,
                sourceMip,
                destMip,
                destX,
                destY,
                sourceSlice,
                destSlice,
                out int slot,
                out int mode,
                out bool isSrgb,
                out bool isHdr,
                out uint qualityTier,
                out int srcMipW,
                out int srcMipH,
                out int dstMipW,
                out int dstMipH);

#if UNITY_WEBGL && !UNITY_EDITOR
            // Flush any pending rendering commands in cmd (e.g. Blit into a source RenderTexture) to GLctx first,
            // then clear cmd so a subsequent Graphics.ExecuteCommandBuffer(cmd) by the caller does not replay them twice.
            if (cmd.sizeInBytes > 0)
            {
                Graphics.ExecuteCommandBuffer(cmd);
                cmd.Clear();
            }

            if (!ExecuteRegionEncodeInternal(
                    source, destination, slot, blockSize, quality, qualityTier,
                    mode, isSrgb, isHdr, useAlphaWeight,
                    sourceMip, srcMipW, srcMipH, destMip, dstMipW, dstMipH, destX, destY, sourceSlice, destSlice))
            {
                throw new InvalidOperationException($"WebGL2 GPU ASTC region encode failed for block size {blockSize} (HDR={isHdr}).");
            }
#else
            throw new NotSupportedException("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
#endif
        }

        internal static bool CompressToTextureRegion(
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
            try
            {
                ValidateRegionEncodeOrThrow(
                    source,
                    destination,
                    textureType,
                    blockSize,
                    quality,
                    sourceMip,
                    destMip,
                    destX,
                    destY,
                    sourceSlice,
                    destSlice,
                    out int slot,
                    out int mode,
                    out bool isSrgb,
                    out bool isHdr,
                    out uint qualityTier,
                    out int srcMipW,
                    out int srcMipH,
                    out int dstMipW,
                    out int dstMipH);

#if UNITY_WEBGL && !UNITY_EDITOR
                return ExecuteRegionEncodeInternal(
                    source, destination, slot, blockSize, quality, qualityTier,
                    mode, isSrgb, isHdr, useAlphaWeight,
                    sourceMip, srcMipW, srcMipH, destMip, dstMipW, dstMipH, destX, destY, sourceSlice, destSlice);
#else
                return false;
#endif
            }
            catch (Exception ex)
            {
                Debug.LogError($"WebGL2 GPU ASTC region compression failed: {ex.Message}");
                return false;
            }
        }

        internal static bool CompressInPlace(
            Texture2D inputTexture,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool makeNoLongerReadable,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
            if (!IsSupported)
            {
                Debug.LogError("WebGL2 GPU ASTC compression is not supported on this device.");
                return false;
            }

            if (!IsInputSupported(inputTexture))
            {
                Debug.LogError("Input Texture2D is null or invalid for WebGL2 GPU ASTC compression.");
                return false;
            }

            if (!inputTexture.isReadable)
            {
                Debug.LogError("In-place Compress requires Texture2D.isReadable == true (Unity Texture2D.Reinitialize/LoadRawTextureData requirement). Use CompressToTexture for non-readable textures.");
                return false;
            }

            GraphicsFormat astcFormat = AstcGpuBackend.ResolveTargetAstcFormat(inputTexture.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return false;

            if (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"ASTC texture format '{astcFormat}' is not supported on this browser/GPU. Use CompressTexture or EncodeToASTC for raw ASTC data.");
                return false;
            }

            int width = inputTexture.width;
            int height = inputTexture.height;
            int mipCount = ResolveEffectiveMipCount(inputTexture, textureType, includeMipmaps: true, generateMipmaps, out _);
            if (!Encoder.IsFullMipChain(width, height, mipCount))
            {
                Debug.LogError($"In-place Compress does not support partial mipmap chains (mipmapCount={mipCount} for {width}x{height}) because Texture2D.Reinitialize allocates a full mipmap chain. Use CompressToTexture instead.");
                return false;
            }

            using AstcRaw raw = CompressTexture(inputTexture, textureType, blockSize, quality, mipCount > 1, useAlphaWeight, generateMipmaps);
            if (raw == null)
                return false;

            if (inputTexture.Reinitialize(width, height, astcFormat, mipCount > 1))
            {
                inputTexture.LoadRawTextureData(raw);
                inputTexture.Apply(false, makeNoLongerReadable);
                return true;
            }

            return false;
        }

        internal static Cubemap CompressCubemap(Cubemap source, AstcCompressOptions options)
        {
            if (source == null)
            {
                Debug.LogError("Source Cubemap is null.");
                return null;
            }
            return CompressCubemap(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                options.GenerateMipmaps);
        }

        internal static Cubemap CompressCubemap(
            Cubemap source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Cube)
            {
                Debug.LogError("WebGL2 GPU ASTC Cubemap compression requires a valid Cubemap and WebGL 2.0 GPU support.");
                return null;
            }

            int mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSrgb, out bool isHdr);
            GraphicsFormat astcFormat = AstcGpuBackend.GetAstcGraphicsFormat(blockSize, isSrgb && textureType != TextureType.Normal, isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"WebGL2 GPU direct ASTC Cubemap compression requires hardware ASTC support for '{astcFormat}'.");
                return null;
            }

            int slot = BlockSizeToSlot(blockSize);
            uint qualityTier = MapQualityTier(quality);
            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);

            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: false);
            if (encodeProgKey < 0)
                return null;

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: false);
                if (mipProgKey < 0)
                    return null;
            }

            int srcTexId = EnsureNativeTextureId(source);
            if (srcTexId <= 0)
                return null;

            Cubemap dst = CreateInitializedDestinationCubemap(source.width, astcFormat, mipCount, source.name, out int dstTexId);
            if (dst == null)
                return null;

            // srcSlice = -1 encodes all 6 Cubemap faces in a single GLctx state save/restore pass.
            int ok = AstcWebGL2_EncodeToTexture(
                encodeProgKey,
                mipProgKey,
                srcTexId,
                k_TexKindCube,
                -1,
                dstTexId,
                k_TexKindCube,
                0,
                source.width,
                source.height,
                mipCount,
                willGenMips ? 1 : 0,
                slot,
                mode,
                isSrgb ? 1 : 0,
                isHdr ? 1 : 0,
                useAlphaWeight ? 1 : 0);

            if (ok == 0)
            {
                UnityEngine.Object.DestroyImmediate(dst);
                Debug.LogError("WebGL2 GPU ASTC Cubemap compression failed.");
                return null;
            }

            return dst;
#else
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        internal static Task<Cubemap> CompressCubemapAsync(
            Cubemap source,
            AstcCompressOptions options,
            CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
                return Task.FromCanceled<Cubemap>(cancellationToken);
            if (source == null)
            {
                Debug.LogError("Source Cubemap is null.");
                return Task.FromResult<Cubemap>(null);
            }
            return CompressCubemapAsync(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                cancellationToken,
                options.GenerateMipmaps);
        }

        internal static async Task<Cubemap> CompressCubemapAsync(
            Cubemap source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken = default,
            bool generateMipmaps = false)
        {
            if (cancellationToken.IsCancellationRequested)
                throw new OperationCanceledException(cancellationToken);

#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Cube)
            {
                Debug.LogError("WebGL2 GPU ASTC Cubemap compression requires a valid Cubemap and WebGL 2.0 GPU support.");
                return null;
            }

            int mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSrgb, out bool isHdr);
            GraphicsFormat astcFormat = AstcGpuBackend.GetAstcGraphicsFormat(blockSize, isSrgb && textureType != TextureType.Normal, isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"WebGL2 GPU direct ASTC Cubemap compression requires hardware ASTC support for '{astcFormat}'.");
                return null;
            }

            int slot = BlockSizeToSlot(blockSize);
            uint qualityTier = MapQualityTier(quality);
            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);

            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: true);
            if (encodeProgKey < 0 || !await WaitProgramReadyAsync(encodeProgKey, cancellationToken))
                return null;

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: true);
                if (mipProgKey < 0 || !await WaitProgramReadyAsync(mipProgKey, cancellationToken))
                    return null;
            }

            int width = source.width;
            int height = source.height;
            Cubemap dst = CreateInitializedDestinationCubemap(width, astcFormat, mipCount, source.name, out int dstTexId);
            if (dst == null)
                return null;

            try
            {
                for (int face = 0; face < 6; face++)
                {
                    if (face > 0)
                        await Task.Yield();

                    cancellationToken.ThrowIfCancellationRequested();
                    if (source == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    int srcTexId = EnsureNativeTextureId(source);
                    if (srcTexId <= 0)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    int ok = AstcWebGL2_EncodeToTexture(
                        encodeProgKey,
                        mipProgKey,
                        srcTexId,
                        k_TexKindCube,
                        face,
                        dstTexId,
                        k_TexKindCube,
                        face,
                        width,
                        height,
                        mipCount,
                        willGenMips ? 1 : 0,
                        slot,
                        mode,
                        isSrgb ? 1 : 0,
                        isHdr ? 1 : 0,
                        useAlphaWeight ? 1 : 0);

                    if (ok == 0)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        Debug.LogError($"WebGL2 GPU ASTC Cubemap async compression failed on face {face}.");
                        return null;
                    }
                }

                return dst;
            }
            catch
            {
                if (dst != null)
                    UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
#else
            await Task.CompletedTask;
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        internal static Texture2DArray CompressTexture2DArray(Texture2DArray source, AstcCompressOptions options)
        {
            if (source == null)
            {
                Debug.LogError("Source Texture2DArray is null.");
                return null;
            }
            return CompressTexture2DArray(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                options.GenerateMipmaps);
        }

        internal static Texture2DArray CompressTexture2DArray(
            Texture2DArray source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Tex2DArray || source.depth <= 0)
            {
                Debug.LogError("WebGL2 GPU ASTC Texture2DArray compression requires a valid Texture2DArray and WebGL 2.0 GPU support.");
                return null;
            }

            int mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSrgb, out bool isHdr);
            GraphicsFormat astcFormat = AstcGpuBackend.GetAstcGraphicsFormat(blockSize, isSrgb && textureType != TextureType.Normal, isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"WebGL2 GPU direct ASTC Texture2DArray compression requires hardware ASTC support for '{astcFormat}'.");
                return null;
            }

            int slot = BlockSizeToSlot(blockSize);
            uint qualityTier = MapQualityTier(quality);
            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);

            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: false);
            if (encodeProgKey < 0)
                return null;

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: false);
                if (mipProgKey < 0)
                    return null;
            }

            int srcTexId = EnsureNativeTextureId(source);
            if (srcTexId <= 0)
                return null;

            int depth = source.depth;
            Texture2DArray dst = CreateInitializedDestinationTexture2DArray(source.width, source.height, depth, astcFormat, mipCount, source.name, out int dstTexId);
            if (dst == null)
                return null;

            // srcSlice = -depth encodes all slices 0..depth-1 in a single GLctx state save/restore pass.
            int ok = AstcWebGL2_EncodeToTexture(
                encodeProgKey,
                mipProgKey,
                srcTexId,
                k_TexKind2DArray,
                -depth,
                dstTexId,
                k_TexKind2DArray,
                0,
                source.width,
                source.height,
                mipCount,
                willGenMips ? 1 : 0,
                slot,
                mode,
                isSrgb ? 1 : 0,
                isHdr ? 1 : 0,
                useAlphaWeight ? 1 : 0);

            if (ok == 0)
            {
                UnityEngine.Object.DestroyImmediate(dst);
                Debug.LogError("WebGL2 GPU ASTC Texture2DArray compression failed.");
                return null;
            }

            return dst;
#else
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        internal static Task<Texture2DArray> CompressTexture2DArrayAsync(
            Texture2DArray source,
            AstcCompressOptions options,
            CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
                return Task.FromCanceled<Texture2DArray>(cancellationToken);
            if (source == null)
            {
                Debug.LogError("Source Texture2DArray is null.");
                return Task.FromResult<Texture2DArray>(null);
            }
            return CompressTexture2DArrayAsync(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                cancellationToken,
                options.GenerateMipmaps);
        }

        internal static async Task<Texture2DArray> CompressTexture2DArrayAsync(
            Texture2DArray source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken = default,
            bool generateMipmaps = false)
        {
            if (cancellationToken.IsCancellationRequested)
                throw new OperationCanceledException(cancellationToken);

#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Tex2DArray || source.depth <= 0)
            {
                Debug.LogError("WebGL2 GPU ASTC Texture2DArray compression requires a valid Texture2DArray and WebGL 2.0 GPU support.");
                return null;
            }

            int mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSrgb, out bool isHdr);
            GraphicsFormat astcFormat = AstcGpuBackend.GetAstcGraphicsFormat(blockSize, isSrgb && textureType != TextureType.Normal, isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"WebGL2 GPU direct ASTC Texture2DArray compression requires hardware ASTC support for '{astcFormat}'.");
                return null;
            }

            int slot = BlockSizeToSlot(blockSize);
            uint qualityTier = MapQualityTier(quality);
            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);

            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: true);
            if (encodeProgKey < 0 || !await WaitProgramReadyAsync(encodeProgKey, cancellationToken))
                return null;

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: true);
                if (mipProgKey < 0 || !await WaitProgramReadyAsync(mipProgKey, cancellationToken))
                    return null;
            }

            int width = source.width;
            int height = source.height;
            int depth = source.depth;
            Texture2DArray dst = CreateInitializedDestinationTexture2DArray(width, height, depth, astcFormat, mipCount, source.name, out int dstTexId);
            if (dst == null)
                return null;

            try
            {
                for (int slice = 0; slice < depth; slice++)
                {
                    if (slice > 0)
                        await Task.Yield();

                    cancellationToken.ThrowIfCancellationRequested();
                    if (source == null)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    int srcTexId = EnsureNativeTextureId(source);
                    if (srcTexId <= 0)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        return null;
                    }

                    int ok = AstcWebGL2_EncodeToTexture(
                        encodeProgKey,
                        mipProgKey,
                        srcTexId,
                        k_TexKind2DArray,
                        slice,
                        dstTexId,
                        k_TexKind2DArray,
                        slice,
                        width,
                        height,
                        mipCount,
                        willGenMips ? 1 : 0,
                        slot,
                        mode,
                        isSrgb ? 1 : 0,
                        isHdr ? 1 : 0,
                        useAlphaWeight ? 1 : 0);

                    if (ok == 0)
                    {
                        UnityEngine.Object.DestroyImmediate(dst);
                        Debug.LogError($"WebGL2 GPU ASTC Texture2DArray async compression failed on slice {slice}.");
                        return null;
                    }
                }

                return dst;
            }
            catch
            {
                if (dst != null)
                    UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
#else
            await Task.CompletedTask;
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        internal static AstcRaw CompressTexture(Texture source, AstcCompressOptions options)
        {
            if (source == null)
            {
                Debug.LogError("Input texture is null.");
                return null;
            }
            return CompressTexture(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                options.GenerateMipmaps);
        }

        internal static AstcRaw CompressTextureSync(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
            return CompressTexture(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps);
        }

        /// <summary>
        /// Synchronously compresses a 2D Texture on the WebGL 2.0 GPU into raw ASTC block bytes (<see cref="AstcRaw"/>)
        /// via PIXEL_PACK_BUFFER + gl.getBufferSubData. Works on all WebGL 2.0 browsers even without hardware ASTC sampling.
        /// </summary>
        internal static AstcRaw CompressTexture(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
            if (!IsInputSupported(source))
            {
                Debug.LogError("Input texture is null or not a valid 2D texture for WebGL2 GPU ASTC compression.");
                return null;
            }
            return CompressSliceToRaw(source, 0, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps);
        }

        internal static AstcRaw CompressSliceToRaw(
            Texture source,
            int sourceSlice,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps = false)
        {
#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported)
            {
                Debug.LogError("WebGL2 GPU ASTC compression is not supported on this device.");
                return null;
            }

            if (!IsSliceableInputSupported(source))
            {
                Debug.LogError("Input texture is null or unsupported for WebGL2 GPU ASTC compression.");
                return null;
            }

            ValidateSliceIndex(source, sourceSlice, nameof(sourceSlice));

            int slot = BlockSizeToSlot(blockSize);
            if (slot < 0 || !Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                return null;

            int mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSrgb, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            uint qualityTier = MapQualityTier(quality);
            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);
            int totalBlocks = CalculateTotalBlocks(source.width, source.height, mipCount, bx, by);
            if (totalBlocks <= 0 || totalBlocks > int.MaxValue / k_BytesPerBlock)
                return null;
            int totalBytes = totalBlocks * k_BytesPerBlock;

            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: false);
            if (encodeProgKey < 0)
            {
                Debug.LogError($"Failed to compile WebGL2 ASTC encoder shader for {blockSize} (HDR={isHdr}, tier={qualityTier}).");
                return null;
            }

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: false);
                if (mipProgKey < 0)
                    return null;
            }

            int srcTexId = EnsureNativeTextureId(source);
            if (srcTexId <= 0)
                return null;

            int srcKind = GetTextureKind(source);
            IntPtr unmanaged = Marshal.AllocHGlobal(totalBytes);
            try
            {
                int ok = AstcWebGL2_EncodeToBytesSync(
                    encodeProgKey,
                    mipProgKey,
                    srcTexId,
                    srcKind,
                    sourceSlice,
                    source.width,
                    source.height,
                    mipCount,
                    willGenMips ? 1 : 0,
                    slot,
                    mode,
                    isSrgb ? 1 : 0,
                    isHdr ? 1 : 0,
                    useAlphaWeight ? 1 : 0,
                    unmanaged,
                    totalBytes);

                if (ok == 0)
                {
                    Marshal.FreeHGlobal(unmanaged);
                    Debug.LogError("WebGL2 GPU ASTC synchronous PBO readback failed.");
                    return null;
                }

                return new AstcRaw(unmanaged, totalBytes);
            }
            catch
            {
                Marshal.FreeHGlobal(unmanaged);
                throw;
            }
#else
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        internal static Task<AstcRaw> CompressTextureAsync(
            Texture source,
            AstcCompressOptions options,
            CancellationToken cancellationToken = default)
        {
            if (cancellationToken.IsCancellationRequested)
                return Task.FromCanceled<AstcRaw>(cancellationToken);
            if (source == null)
            {
                Debug.LogError("Input texture is null.");
                return Task.FromResult<AstcRaw>(null);
            }
            return CompressTextureAsync(
                source,
                options.TextureType,
                options.BlockSize,
                options.Quality,
                options.IncludeMipmaps,
                options.UseAlphaWeight,
                cancellationToken,
                options.GenerateMipmaps);
        }

        /// <summary>
        /// Asynchronously compresses a 2D Texture on the WebGL 2.0 GPU into raw ASTC block bytes (<see cref="AstcRaw"/>)
        /// using a per-job PIXEL_PACK_BUFFER + gl.fenceSync + frame-polled gl.clientWaitSync(sync, 0, 0) + gl.getBufferSubData
        /// with zero main-thread GPU stall. Works on all WebGL 2.0 browsers even without hardware ASTC sampling.
        /// </summary>
        internal static Task<AstcRaw> CompressTextureAsync(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken = default,
            bool generateMipmaps = false)
        {
            if (cancellationToken.IsCancellationRequested)
                return Task.FromCanceled<AstcRaw>(cancellationToken);

            if (!IsInputSupported(source))
            {
                Debug.LogError("Input texture is null or not a valid 2D texture for WebGL2 GPU ASTC compression.");
                return Task.FromResult<AstcRaw>(null);
            }

            return CompressSliceToRawAsync(source, 0, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps);
        }

        internal static async Task<AstcRaw> CompressSliceToRawAsync(
            Texture source,
            int sourceSlice,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken = default,
            bool generateMipmaps = false)
        {
            if (cancellationToken.IsCancellationRequested)
                throw new OperationCanceledException(cancellationToken);

#if UNITY_WEBGL && !UNITY_EDITOR
            if (!IsSupported)
            {
                Debug.LogError("WebGL2 GPU ASTC compression is not supported on this device.");
                return null;
            }

            if (!IsSliceableInputSupported(source))
            {
                Debug.LogError("Input texture is null or unsupported for WebGL2 GPU ASTC compression.");
                return null;
            }

            ValidateSliceIndex(source, sourceSlice, nameof(sourceSlice));

            int slot = BlockSizeToSlot(blockSize);
            if (slot < 0 || !Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                return null;

            int mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSrgb, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            uint qualityTier = MapQualityTier(quality);
            int mipCount = ResolveEffectiveMipCount(source, textureType, includeMipmaps, generateMipmaps, out bool willGenMips);
            int totalBlocks = CalculateTotalBlocks(source.width, source.height, mipCount, bx, by);
            if (totalBlocks <= 0 || totalBlocks > int.MaxValue / k_BytesPerBlock)
                return null;
            int totalBytes = totalBlocks * k_BytesPerBlock;

            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: true);
            if (encodeProgKey < 0 || !await WaitProgramReadyAsync(encodeProgKey, cancellationToken))
                return null;

            int mipProgKey = -1;
            if (willGenMips && mipCount > 1)
            {
                mipProgKey = EnsureMipProgramRegistered(isHdr, asyncCompile: true);
                if (mipProgKey < 0 || !await WaitProgramReadyAsync(mipProgKey, cancellationToken))
                    return null;
            }

            cancellationToken.ThrowIfCancellationRequested();
            if (source == null)
                return null;

            int srcTexId = EnsureNativeTextureId(source);
            if (srcTexId <= 0)
                return null;

            int srcKind = GetTextureKind(source);
            int jobId = AstcWebGL2_BeginEncodeToBytesAsync(
                encodeProgKey,
                mipProgKey,
                srcTexId,
                srcKind,
                sourceSlice,
                source.width,
                source.height,
                mipCount,
                willGenMips ? 1 : 0,
                slot,
                mode,
                isSrgb ? 1 : 0,
                isHdr ? 1 : 0,
                useAlphaWeight ? 1 : 0,
                totalBytes);

            if (jobId <= 0)
            {
                Debug.LogError("Failed to start WebGL2 GPU ASTC async PBO readback.");
                return null;
            }

            bool copied = false;
            try
            {
                while (true)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    int status = AstcWebGL2_PollAsyncReadback(jobId);
                    if (status == 1)
                        break;
                    if (status < 0)
                    {
                        Debug.LogError("WebGL2 GPU ASTC async fence wait failed.");
                        return null;
                    }

                    await Task.Yield();
                }

                cancellationToken.ThrowIfCancellationRequested();
                IntPtr unmanaged = Marshal.AllocHGlobal(totalBytes);
                try
                {
                    int copyOk = AstcWebGL2_CopyAsyncReadback(jobId, unmanaged, totalBytes);
                    copied = true;
                    if (copyOk == 0)
                    {
                        Marshal.FreeHGlobal(unmanaged);
                        Debug.LogError("WebGL2 GPU ASTC async PBO buffer copy failed.");
                        return null;
                    }

                    return new AstcRaw(unmanaged, totalBytes);
                }
                catch
                {
                    Marshal.FreeHGlobal(unmanaged);
                    throw;
                }
            }
            finally
            {
                if (!copied)
                {
                    AstcWebGL2_FreeAsyncReadback(jobId);
                }
            }
#else
            await Task.CompletedTask;
            Debug.LogError("AstcWebGLGpuBackend is only active in WebGL 2.0 runtime builds.");
            return null;
#endif
        }

        // ------------------------------------------------------------------------
        // Helpers mirroring AstcGpuBackend semantics
        // ------------------------------------------------------------------------

        private static int BlockSizeToSlot(BlockSize blockSize)
        {
            return blockSize switch
            {
                AstcEnumValues.Block4x4 => 0,
                AstcEnumValues.Block5x5 => 1,
                AstcEnumValues.Block6x6 => 2,
                AstcEnumValues.Block8x8 => 3,
                AstcEnumValues.Block10x10 => 4,
                AstcEnumValues.Block12x12 => 5,
                _ => -1,
            };
        }

        private static uint MapQualityTier(CompressQuality quality)
        {
            return quality switch
            {
                AstcEnumValues.QualityFastest => 0u,
                AstcEnumValues.QualityFast => 0u,
                AstcEnumValues.QualityMedium => 1u,
                AstcEnumValues.QualityThorough => 2u,
                AstcEnumValues.QualityVeryThorough => 2u,
                AstcEnumValues.QualityExhaustive => 2u,
                _ => 0u,
            };
        }

        private static int ResolveShaderMode(GraphicsFormat sourceFormat, TextureType textureType, out bool isSrgb, out bool isHdr)
        {
            isSrgb = GraphicsFormatUtility.IsSRGBFormat(sourceFormat);

            if (textureType == TextureType.Normal)
            {
                isHdr = false;
                return k_ModeLdrNormal;
            }

            isHdr = !isSrgb && AstcGpuBackend.IsFloatingPointFormat(sourceFormat);
            bool hasAlpha = GraphicsFormatUtility.HasAlphaChannel(sourceFormat);
            if (isHdr)
            {
                return hasAlpha ? k_ModeHdrRgba : k_ModeHdrRgb;
            }

            return hasAlpha ? k_ModeLdrRgba : k_ModeLdrRgb;
        }

        private static int ResolveEffectiveMipCount(Texture source, TextureType textureType, bool includeMipmaps, bool generateMipmaps, out bool willGenMips)
        {
            willGenMips = false;
            int srcMips = Math.Max(1, source.mipmapCount);
            if (generateMipmaps && srcMips <= 1 && (source.width > 1 || source.height > 1))
            {
                bool isHdrSrc = textureType != TextureType.Normal &&
                    !GraphicsFormatUtility.IsSRGBFormat(source.graphicsFormat) &&
                    AstcGpuBackend.IsFloatingPointFormat(source.graphicsFormat);
                if (!isHdrSrc || SupportsFloatColorBuffer())
                {
                    willGenMips = true;
                    return AstcGpuBackend.CalculateFullMipCount(source.width, source.height);
                }
            }

            return includeMipmaps ? srcMips : 1;
        }

        private static int CalculateTotalBlocks(int width, int height, int mipCount, uint blockX, uint blockY)
        {
            int total = 0;
            for (int i = 0; i < mipCount; i++)
            {
                int mipW = Math.Max(1, width >> i);
                int mipH = Math.Max(1, height >> i);
                int bx = (mipW + (int)blockX - 1) / (int)blockX;
                int by = (mipH + (int)blockY - 1) / (int)blockY;
                total += bx * by;
            }
            return total;
        }

        private static int GetTextureKind(Texture tex)
        {
            return tex.dimension switch
            {
                TextureDimension.Cube => k_TexKindCube,
                TextureDimension.Tex2DArray => k_TexKind2DArray,
                _ => k_TexKind2D,
            };
        }

        private static void ValidateSliceIndex(Texture texture, int slice, string paramName)
        {
            if (slice < 0)
                throw new ArgumentOutOfRangeException(paramName, slice, $"{paramName} must be non-negative.");

            if (texture.dimension == TextureDimension.Tex2D && slice != 0)
                throw new ArgumentOutOfRangeException(paramName, slice, $"{paramName} must be 0 for a 2D texture.");

            if (texture.dimension == TextureDimension.Cube && slice >= 6)
                throw new ArgumentOutOfRangeException(paramName, slice, $"{paramName} must be in [0, 5] for a Cubemap.");

            if (texture is Texture2DArray texArray && slice >= texArray.depth)
                throw new ArgumentOutOfRangeException(paramName, slice, $"{paramName} must be in [0, {texArray.depth - 1}] for Texture2DArray.");
        }

        private static void ValidateRegionEncodeOrThrow(
            Texture source,
            Texture destination,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            int sourceMip,
            int destMip,
            int destX,
            int destY,
            int sourceSlice,
            int destSlice,
            out int slot,
            out int mode,
            out bool isSrgb,
            out bool isHdr,
            out uint qualityTier,
            out int srcMipW,
            out int srcMipH,
            out int dstMipW,
            out int dstMipH)
        {
            if (source == null)
                throw new ArgumentNullException(nameof(source));
            if (destination == null)
                throw new ArgumentNullException(nameof(destination));

            ValidateSliceIndex(source, sourceSlice, nameof(sourceSlice));
            ValidateSliceIndex(destination, destSlice, nameof(destSlice));

            if (!IsSupported)
                throw new NotSupportedException("WebGL2 GPU ASTC compression is not supported on this device.");

            if (!IsSliceableInputSupported(source))
                throw new ArgumentException("Source texture is not a supported 2D, Texture2DArray, or Cubemap texture for WebGL2 GPU ASTC encoding.", nameof(source));

            slot = BlockSizeToSlot(blockSize);
            if (slot < 0 || !Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize));

            mode = ResolveShaderMode(source.graphicsFormat, textureType, out isSrgb, out isHdr);
            GraphicsFormat expectedFormat = AstcGpuBackend.ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out _);
            GraphicsFormat dstFormat = destination.graphicsFormat;
            if (dstFormat != expectedFormat)
            {
                throw new ArgumentException($"Destination texture format '{dstFormat}' does not match expected ASTC format '{expectedFormat}' for source format '{source.graphicsFormat}', textureType '{textureType}', and blockSize '{blockSize}'.", nameof(destination));
            }

            if (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(dstFormat))
                throw new NotSupportedException($"Destination ASTC format '{dstFormat}' is not natively supported by this browser/GPU.");

            int srcMipCount = Math.Max(1, source.mipmapCount);
            if (sourceMip < 0 || sourceMip >= srcMipCount)
                throw new ArgumentOutOfRangeException(nameof(sourceMip), sourceMip, $"sourceMip must be in [0, {srcMipCount - 1}].");

            int dstMipCount = Math.Max(1, destination.mipmapCount);
            if (destMip < 0 || destMip >= dstMipCount)
                throw new ArgumentOutOfRangeException(nameof(destMip), destMip, $"destMip must be in [0, {dstMipCount - 1}].");

            srcMipW = Math.Max(1, source.width >> sourceMip);
            srcMipH = Math.Max(1, source.height >> sourceMip);
            int blockCountX = (srcMipW + (int)bx - 1) / (int)bx;
            int blockCountY = (srcMipH + (int)by - 1) / (int)by;

            dstMipW = Math.Max(1, destination.width >> destMip);
            dstMipH = Math.Max(1, destination.height >> destMip);
            int alignedDstW = ((dstMipW + (int)bx - 1) / (int)bx) * (int)bx;
            int alignedDstH = ((dstMipH + (int)by - 1) / (int)by) * (int)by;

            if (destX < 0 || (destX % (int)bx) != 0 || destX + blockCountX * (int)bx > alignedDstW)
                throw new ArgumentOutOfRangeException(nameof(destX), destX, $"destX must be a non-negative multiple of {bx} and fit within destination mip width {dstMipW}.");

            if (destY < 0 || (destY % (int)by) != 0 || destY + blockCountY * (int)by > alignedDstH)
                throw new ArgumentOutOfRangeException(nameof(destY), destY, $"destY must be a non-negative multiple of {by} and fit within destination mip height {dstMipH}.");

            if (!AstcStripConfig.ValidateEncodingArgs(blockSize, quality, isHdr, out string stripError))
                throw new NotSupportedException(stripError);

            qualityTier = MapQualityTier(quality);
        }

#if UNITY_WEBGL && !UNITY_EDITOR
        private static bool Validate2DTextureCompressArgs(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool requireHardwareAstc,
            out GraphicsFormat astcFormat,
            out int slot,
            out int mode,
            out bool isSrgb,
            out bool isHdr,
            out uint qualityTier)
        {
            astcFormat = GraphicsFormat.None;
            slot = -1;
            mode = 0;
            isSrgb = false;
            isHdr = false;
            qualityTier = 0u;

            if (!IsSupported)
            {
                Debug.LogError("WebGL2 GPU ASTC compression is not supported on this device.");
                return false;
            }

            if (!IsInputSupported(source))
            {
                Debug.LogError("Input texture is null or not a valid 2D texture for WebGL2 GPU ASTC compression.");
                return false;
            }

            slot = BlockSizeToSlot(blockSize);
            if (slot < 0)
            {
                Debug.LogError($"Unsupported ASTC block size: {blockSize}");
                return false;
            }

            mode = ResolveShaderMode(source.graphicsFormat, textureType, out isSrgb, out isHdr);
            astcFormat = AstcGpuBackend.GetAstcGraphicsFormat(blockSize, isSrgb && textureType != TextureType.Normal, isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return false;

            if (requireHardwareAstc && (!SupportsHardwareAstc(isHdr) || !Encoder.CanCreateAstcTexture(astcFormat)))
            {
                Debug.LogError($"ASTC texture format '{astcFormat}' is not supported on this browser/GPU. Use CompressTexture or EncodeToASTC for raw ASTC data.");
                return false;
            }

            qualityTier = MapQualityTier(quality);
            return true;
        }

        private static bool ExecuteRegionEncodeInternal(
            Texture source,
            Texture destination,
            int slot,
            BlockSize blockSize,
            CompressQuality quality,
            uint qualityTier,
            int mode,
            bool isSrgb,
            bool isHdr,
            bool useAlphaWeight,
            int sourceMip,
            int srcMipW,
            int srcMipH,
            int destMip,
            int dstMipW,
            int dstMipH,
            int destX,
            int destY,
            int sourceSlice,
            int destSlice)
        {
            int encodeProgKey = EnsureEncodeProgramRegistered(slot, blockSize, isHdr, quality, qualityTier, mode, asyncCompile: false);
            if (encodeProgKey < 0)
                return false;

            int srcTexId = EnsureNativeTextureId(source);
            int dstTexId = EnsureNativeTextureId(destination);
            if (srcTexId <= 0 || dstTexId <= 0 || srcTexId == dstTexId)
                return false;

            return AstcWebGL2_EncodeRegionToTexture(
                encodeProgKey,
                srcTexId,
                GetTextureKind(source),
                sourceSlice,
                sourceMip,
                srcMipW,
                srcMipH,
                dstTexId,
                GetTextureKind(destination),
                destSlice,
                destMip,
                dstMipW,
                dstMipH,
                destX,
                destY,
                slot,
                mode,
                isSrgb ? 1 : 0,
                isHdr ? 1 : 0,
                useAlphaWeight ? 1 : 0) != 0;
        }

        private static int EnsureNativeTextureId(Texture texture)
        {
            if (texture == null)
                return 0;

            if (texture is RenderTexture rt && !rt.IsCreated())
            {
                rt.Create();
            }

            IntPtr ptr = texture.GetNativeTexturePtr();
            return ptr == IntPtr.Zero ? 0 : (int)ptr;
        }

        private static Texture2D CreateInitializedDestinationTexture2D(
            int width,
            int height,
            GraphicsFormat astcFormat,
            int mipCount,
            string name,
            out int dstTexId)
        {
            dstTexId = 0;
            TextureCreationFlags flags = TextureCreationFlags.DontInitializePixels | TextureCreationFlags.DontUploadUponCreate;
            if (mipCount > 1)
                flags |= TextureCreationFlags.MipChain;

            var dst = new Texture2D(width, height, astcFormat, mipCount, flags);
            try
            {
                dst.name = name;
                dst.Apply(false, true);
                dstTexId = (int)dst.GetNativeTexturePtr();
                if (dstTexId <= 0)
                {
                    UnityEngine.Object.DestroyImmediate(dst);
                    return null;
                }
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static Cubemap CreateInitializedDestinationCubemap(
            int width,
            GraphicsFormat astcFormat,
            int mipCount,
            string name,
            out int dstTexId)
        {
            dstTexId = 0;
            TextureCreationFlags flags = TextureCreationFlags.DontInitializePixels | TextureCreationFlags.DontUploadUponCreate;
            if (mipCount > 1)
                flags |= TextureCreationFlags.MipChain;

            var dst = new Cubemap(width, astcFormat, flags, mipCount);
            try
            {
                dst.name = name;
                dst.Apply(false, true);
                dstTexId = (int)dst.GetNativeTexturePtr();
                if (dstTexId <= 0)
                {
                    UnityEngine.Object.DestroyImmediate(dst);
                    return null;
                }
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static Texture2DArray CreateInitializedDestinationTexture2DArray(
            int width,
            int height,
            int depth,
            GraphicsFormat astcFormat,
            int mipCount,
            string name,
            out int dstTexId)
        {
            dstTexId = 0;
            TextureCreationFlags flags = TextureCreationFlags.DontInitializePixels | TextureCreationFlags.DontUploadUponCreate;
            if (mipCount > 1)
                flags |= TextureCreationFlags.MipChain;

            var dst = new Texture2DArray(width, height, depth, astcFormat, flags, mipCount);
            try
            {
                dst.name = name;
                dst.Apply(false, true);
                dstTexId = (int)dst.GetNativeTexturePtr();
                if (dstTexId <= 0)
                {
                    UnityEngine.Object.DestroyImmediate(dst);
                    return null;
                }
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        private static int EnsureEncodeProgramRegistered(
            int slot,
            BlockSize blockSize,
            bool isHdr,
            CompressQuality quality,
            uint qualityTier,
            int mode,
            bool asyncCompile)
        {
            int key;
            if (!isHdr && slot == 0 && qualityTier == 0u)
            {
                key = mode == k_ModeLdrRgb ? 0 : (mode == k_ModeLdrNormal ? k_Fast4x4NormalProgramKey : k_Fast4x4RgbaProgramKey);
            }
            else
            {
                key = slot * 6 + (isHdr ? 3 : 0) + (int)qualityTier;
            }
            if (AstcWebGL2_HasProgram(key) != 0)
                return key;

            string vs = AstcWebGL2Shaders.GetFullscreenVertexShader();
            string fs = AstcWebGL2Shaders.GetEncodeFragmentShaderForMode(blockSize, isHdr, quality, mode);
            if (string.IsNullOrEmpty(vs) || string.IsNullOrEmpty(fs))
                return -1;

            return AstcWebGL2_RegisterProgram(key, vs, fs, asyncCompile ? 1 : 0) != 0 ? key : -1;
        }

        private static int EnsureMipProgramRegistered(bool isHdr, bool asyncCompile)
        {
            int key = isHdr ? k_MipProgramKeyHdr : k_MipProgramKeyLdr;
            if (AstcWebGL2_HasProgram(key) != 0)
                return key;

            string vs = AstcWebGL2Shaders.GetFullscreenVertexShader();
            string fs = AstcWebGL2Shaders.GetMipFragmentShader(isHdr);
            if (string.IsNullOrEmpty(vs) || string.IsNullOrEmpty(fs))
                return -1;

            return AstcWebGL2_RegisterProgram(key, vs, fs, asyncCompile ? 1 : 0) != 0 ? key : -1;
        }

        private static async Task<bool> WaitProgramReadyAsync(int programKey, CancellationToken cancellationToken)
        {
            while (true)
            {
                cancellationToken.ThrowIfCancellationRequested();
                int ready = AstcWebGL2_PollProgramReady(programKey);
                if (ready == 1)
                    return true;
                if (ready < 0)
                    return false;

                await Task.Yield();
            }
        }
#endif
    }
}

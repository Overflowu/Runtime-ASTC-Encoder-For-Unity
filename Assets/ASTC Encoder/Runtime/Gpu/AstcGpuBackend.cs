using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Unity.Collections;
using Unity.Collections.LowLevel.Unsafe;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const string k_CopyShaderResourcePath = "AstcGpuBufferCopy";
        private const string k_MipShaderResourcePath = "AstcGpuMipGenerator";
        private const int k_BytesPerBlock = 16;

        private static readonly string[] s_LdrShaderNames =
        {
#if ASTC_STRIP_4X4
            null,
#else
            "AstcGpuEncoder_4x4",
#endif
#if ASTC_STRIP_5X5
            null,
#else
            "AstcGpuEncoder_5x5",
#endif
#if ASTC_STRIP_6X6
            null,
#else
            "AstcGpuEncoder_6x6",
#endif
#if ASTC_STRIP_8X8
            null,
#else
            "AstcGpuEncoder_8x8",
#endif
#if ASTC_STRIP_10X10
            null,
#else
            "AstcGpuEncoder_10x10",
#endif
#if ASTC_STRIP_12X12
            null,
#else
            "AstcGpuEncoder_12x12",
#endif
        };

        private static readonly string[] s_HdrShaderNames =
        {
#if ASTC_STRIP_HDR || ASTC_STRIP_4X4
            null,
#else
            "AstcGpuEncoder_4x4_Hdr",
#endif
#if ASTC_STRIP_HDR || ASTC_STRIP_5X5
            null,
#else
            "AstcGpuEncoder_5x5_Hdr",
#endif
#if ASTC_STRIP_HDR || ASTC_STRIP_6X6
            null,
#else
            "AstcGpuEncoder_6x6_Hdr",
#endif
#if ASTC_STRIP_HDR || ASTC_STRIP_8X8
            null,
#else
            "AstcGpuEncoder_8x8_Hdr",
#endif
#if ASTC_STRIP_HDR || ASTC_STRIP_10X10
            null,
#else
            "AstcGpuEncoder_10x10_Hdr",
#endif
#if ASTC_STRIP_HDR || ASTC_STRIP_12X12
            null,
#else
            "AstcGpuEncoder_12x12_Hdr",
#endif
        };

        private const uint k_ModeLdrRgb = 0u;
        private const uint k_ModeLdrRgba = 1u;
        private const uint k_ModeLdrNormal = 2u;
        private const uint k_ModeHdrRgb = 3u;
        private const uint k_ModeHdrRgba = 4u;

        private static readonly int s_PropSourceTex = Shader.PropertyToID("_AstcSourceTex");
        private static readonly int s_PropDestTex = Shader.PropertyToID("_AstcDestTex");
        private static readonly int s_PropSrcBlockTex = Shader.PropertyToID("_AstcSrcBlockTex");
        private static readonly int s_PropDestBuffer = Shader.PropertyToID("_AstcDestBuffer");
        private static readonly int s_PropSrcWidth = Shader.PropertyToID("_AstcSrcWidth");
        private static readonly int s_PropSrcYOffset = Shader.PropertyToID("_AstcSrcYOffset");
        private static readonly int s_PropSrcHeight = Shader.PropertyToID("_AstcSrcHeight");
        private static readonly int s_PropMipLevel = Shader.PropertyToID("_AstcMipLevel");
        private static readonly int s_PropBlockCountX = Shader.PropertyToID("_AstcBlockCountX");
        private static readonly int s_PropBlockCountY = Shader.PropertyToID("_AstcBlockCountY");
        private static readonly int s_PropBufferBlockOffset = Shader.PropertyToID("_AstcBufferBlockOffset");
        private static readonly int s_PropFullCols = Shader.PropertyToID("_AstcFullCols");
        private static readonly int s_PropFullRows = Shader.PropertyToID("_AstcFullRows");
        private static readonly int s_PropHasRight = Shader.PropertyToID("_AstcHasRight");
        private static readonly int s_PropHasBottom = Shader.PropertyToID("_AstcHasBottom");
        private static readonly int s_PropHasCorner = Shader.PropertyToID("_AstcHasCorner");
        private static readonly int s_PropMode = Shader.PropertyToID("_AstcMode");
        private static readonly int s_PropIsSRGB = Shader.PropertyToID("_AstcIsSRGB");
        private static readonly int s_PropUseAlphaWeight = Shader.PropertyToID("_AstcUseAlphaWeight");
        private static readonly int s_PropQuality = Shader.PropertyToID("_AstcQuality");

        private static readonly int s_PropMipSrcTex = Shader.PropertyToID("_MipSrcTex");
        private static readonly int s_PropMipDstTex = Shader.PropertyToID("_MipDstTex");
        private static readonly int s_PropMipSrcWidth = Shader.PropertyToID("_MipSrcWidth");
        private static readonly int s_PropMipSrcHeight = Shader.PropertyToID("_MipSrcHeight");
        private static readonly int s_PropMipDstWidth = Shader.PropertyToID("_MipDstWidth");
        private static readonly int s_PropMipDstHeight = Shader.PropertyToID("_MipDstHeight");
        private static readonly int s_PropMipSrcLevel = Shader.PropertyToID("_MipSrcLevel");
        private static readonly int s_PropMipIsSRGBSrc = Shader.PropertyToID("_MipIsSRGBSrc");
        private static readonly int s_PropMipIsAlphaWeighted = Shader.PropertyToID("_MipIsAlphaWeighted");
        private static readonly int s_PropMipIsHdr = Shader.PropertyToID("_MipIsHdr");

        private static readonly ComputeShader[] s_SpecializedFourShaders = new ComputeShader[2];
        private static readonly int[,] s_SpecializedFourKernels = new int[2, 3];
        private static int s_VulkanSrgbFastFourKernel = -1;
        private static int s_MobileLinearFastFourKernel = -1;
        private static int s_VulkanNormalGatherKernel = -1;
        private static int s_VulkanNormalFastGatherKernel = -1;
        private static readonly int s_NormalGatherInvSize = Shader.PropertyToID("_NormalGatherInvSize");
        private static int s_NormalMipZeroThoroughAlignedKernel = -1;
        private static readonly int[] s_MobileNormalAlignedKernels = { -1, -1, -1 };
        private static int s_NormalGeneratedThoroughKernel = -1;
        private static int s_NormalGeneratedThoroughAlignedKernel = -1;

        private static readonly ComputeShader[] s_LdrShaders = new ComputeShader[6];
        private static readonly bool[] s_LdrLoadAttempted = new bool[6];
        private static readonly int[,] s_LdrKernels = new int[6, 3];

        private static readonly ComputeShader[] s_HdrShaders = new ComputeShader[6];
        private static readonly bool[] s_HdrLoadAttempted = new bool[6];
        private static readonly int[,] s_HdrKernels = new int[6, 3];

        private static ComputeShader s_CopyShader;
        private static bool s_CopyShaderLoadAttempted;
        private static int s_CopyKernel;
        private static int s_CopyEdgeKernel = -1;
        private static ComputeShader s_FullGridWeights;
        private static int s_RefineFiveKernel;
        private static int s_RefineSixKernel;
        private static readonly int s_PropTempRefinedBlocks = Shader.PropertyToID("_AstcTempRefinedBlocks");

        private static ComputeShader s_MipShader;
        private static bool s_MipShaderLoadAttempted;
        private static ComputeShader s_HdrMipPairShader;
        private static int s_HdrMipPairKernel = -1;
        private static bool s_HdrMipPairLoadAttempted;
        private static readonly int s_PropMipSecondDstTex = Shader.PropertyToID("_MipSecondDstTex");
        private static int s_MipKernelColor;
        private static int s_MipKernelNormal;
        private static int s_MipKernelNormal2x2 = -1;

        private static readonly int s_PropTempBlocksRT = Shader.PropertyToID("_AstcTempBlocksRT");
        private static readonly int s_PropTempSliceRT = Shader.PropertyToID("_AstcTempSliceRT");
        private static readonly int s_PropTempMipA = Shader.PropertyToID("_AstcTempMipA");
        private static readonly int s_PropTempMipB = Shader.PropertyToID("_AstcTempMipB");

        /// <summary>
        /// True when the active Unity graphics device is WebGPU (Unity 6000.0+).
        /// Always returns <c>false</c> on Unity 2022.3 where <c>GraphicsDeviceType.WebGPU</c> does not exist.
        /// </summary>
        internal static bool IsWebGpuDevice
        {
            get
            {
#if UNITY_6000_0_OR_NEWER
                return SystemInfo.graphicsDeviceType == GraphicsDeviceType.WebGPU;
#else
                return false;
#endif
            }
        }

        /// <summary>
        /// True when synchronous blocking GPU ASTC compression is supported on the active graphics device.
        /// WebGPU runs inside the browser's single-threaded event loop where blocking GPU readbacks
        /// (<c>WaitForCompletion</c> / <c>ComputeBuffer.GetData</c>) deadlock or throw, so synchronous GPU calls
        /// are unsupported on WebGPU (<c>EncodeBackend.Auto</c> routes synchronous calls to WASM CPU instead).
        /// </summary>
        internal static bool SupportsSyncEncode => IsSupported && !IsWebGpuDevice;

        internal static bool IsVulkanOrGles3Device
        {
            get
            {
                if (IsWebGpuDevice)
                    return false;
                GraphicsDeviceType api = SystemInfo.graphicsDeviceType;
                return api == GraphicsDeviceType.Vulkan || api == GraphicsDeviceType.OpenGLES3;
            }
        }

        internal static bool IsAndroidMobileGpu =>
            Application.platform == RuntimePlatform.Android && IsVulkanOrGles3Device;

        private static bool IsLoadStoreSupported(GraphicsFormat format)
        {
#if UNITY_2023_2_OR_NEWER
            return SystemInfo.IsFormatSupported(format, GraphicsFormatUsage.LoadStore);
#else
            return SystemInfo.IsFormatSupported(format, FormatUsage.LoadStore);
#endif
        }

        private static bool IsWriteOnlyStorageSupported(GraphicsFormat format)
        {
            if (IsLoadStoreSupported(format))
                return true;

            // W3C WebGPU core mandates write-only storage texture binding support for
            // rgba8unorm, rgba16float, and rgba32uint even when Unity's read-write LoadStore query reports false.
            if (IsWebGpuDevice)
            {
                return format == GraphicsFormat.R32G32B32A32_UInt
                    || format == GraphicsFormat.R16G16B16A16_SFloat
                    || format == GraphicsFormat.R8G8B8A8_UNorm;
            }

            return false;
        }

        private static bool IsRenderSupported(GraphicsFormat format)
        {
#if UNITY_2023_2_OR_NEWER
            return SystemInfo.IsFormatSupported(format, GraphicsFormatUsage.Render);
#else
            return SystemInfo.IsFormatSupported(format, FormatUsage.Render);
#endif
        }

        internal static bool IsSampleSupported(GraphicsFormat format)
        {
#if UNITY_2023_2_OR_NEWER
            return SystemInfo.IsFormatSupported(format, GraphicsFormatUsage.Sample);
#else
            return SystemInfo.IsFormatSupported(format, FormatUsage.Sample);
#endif
        }

        private static void EnsureSourceCreated(Texture source)
        {
            if (source is RenderTexture rt && !rt.IsCreated())
                rt.Create();
        }

        private static InvalidOperationException CreateWebGpuSyncNotSupportedException(string apiName)
        {
            return new InvalidOperationException(
                $"Synchronous GPU ASTC compression ({apiName}) is not supported on WebGPU because blocking GPU readbacks " +
                "(WaitForCompletion / ComputeBuffer.GetData) deadlock or throw on the browser single-threaded event loop. " +
                "Use the *Async APIs (e.g. CompressToTextureAsync / CompressTextureAsync / EncodeToASTCAsync), AstcCompressionQueue, " +
                "or EncodeBackend.Auto (which falls back to WASM CPU for synchronous calls).");
        }

        internal static bool IsSupported
        {
            get
            {
                if (!SystemInfo.supportsComputeShaders)
                    return false;

                if (!IsWriteOnlyStorageSupported(GraphicsFormat.R32G32B32A32_UInt))
                    return false;

                return EnsureCopyShaderLoaded();
            }
        }

        internal static bool IsInputSupported(Texture texture)
        {
            return IsInputSupportedCore(texture, allowSliced: false);
        }

        internal static bool IsSliceableInputSupported(Texture texture)
        {
            return IsInputSupportedCore(texture, allowSliced: true);
        }

        /// <summary>
        /// Returns true for any floating-point / HDR <see cref="GraphicsFormat"/> (32-bit float, 16-bit half float,
        /// packed unsigned float, or compressed HDR formats such as ASTC UFloat / BC6H).
        /// Unity's <see cref="GraphicsFormatUtility.IsFloatFormat"/> only matches 32-bit float formats and returns
        /// false for 16-bit half-float (<c>R16*_SFloat</c>) and packed/compressed UFloat formats.
        /// </summary>
        internal static bool IsFloatingPointFormat(GraphicsFormat format)
        {
            if (GraphicsFormatUtility.IsFloatFormat(format) || GraphicsFormatUtility.IsHalfFormat(format))
                return true;

            switch (format)
            {
                case GraphicsFormat.B10G11R11_UFloatPack32:
                case GraphicsFormat.E5B9G9R9_UFloatPack32:
                case GraphicsFormat.RGB_BC6H_UFloat:
                case GraphicsFormat.RGB_BC6H_SFloat:
                case GraphicsFormat.RGBA_ASTC4X4_UFloat:
                case GraphicsFormat.RGBA_ASTC5X5_UFloat:
                case GraphicsFormat.RGBA_ASTC6X6_UFloat:
                case GraphicsFormat.RGBA_ASTC8X8_UFloat:
                case GraphicsFormat.RGBA_ASTC10X10_UFloat:
                case GraphicsFormat.RGBA_ASTC12X12_UFloat:
                    return true;
                default:
                    return false;
            }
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

            // _AstcSourceTex is bound as Texture2D<float4>; depth/stencil/integer formats cannot be loaded as float4,
            // and signed normalized (SNorm) formats would have negative values silently clamped to 0 by UNorm ASTC.
            if (GraphicsFormatUtility.IsDepthFormat(format)
                || GraphicsFormatUtility.IsStencilFormat(format)
                || GraphicsFormatUtility.IsIntegerFormat(format)
                || (!IsFloatingPointFormat(format) && GraphicsFormatUtility.IsSignedFormat(format)))
            {
                return false;
            }

            return true;
        }

        internal static bool SupportsDirectCopy(BlockSize blockSize, bool srgb, bool isHdr)
        {
            // W3C WebGPU copyTextureToTexture forbids cross-format rgba32uint -> astc-* copies.
            if (!IsSupported || IsWebGpuDevice)
                return false;

            if ((SystemInfo.copyTextureSupport & CopyTextureSupport.RTToTexture) == 0)
                return false;

            GraphicsFormat astcFormat = GetAstcGraphicsFormat(blockSize, srgb, isHdr);
            return IsSampleSupported(astcFormat);
        }

        internal static bool CanUseDirectCopy(int width, int height, int mipCount, BlockSize blockSize, GraphicsFormat astcFormat)
        {
            if (IsWebGpuDevice || width <= 0 || height <= 0 || mipCount <= 0)
                return false;

            if ((SystemInfo.copyTextureSupport & CopyTextureSupport.RTToTexture) == 0)
                return false;

            if (!IsSampleSupported(astcFormat))
                return false;

            if (!Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                return false;

            if (RequiresAlignedDirectCopy)
            {
                for (int mip = 0; mip < mipCount; mip++)
                {
                    int mipWidth = Math.Max(1, width >> mip);
                    int mipHeight = Math.Max(1, height >> mip);
                    if ((mipWidth % (int)bx != 0 || mipHeight % (int)by != 0) &&
                        !CanCopyAndroidMipTail(mipWidth, mipHeight, blockSize))
                        return false;
                }
            }

            return true;
        }

        // Mobile Vulkan/GLES region copies check the rounded ASTC block extent against the logical mip size.
        private static bool RequiresAlignedDirectCopy => AstcPlatform.IsMobileVulkanOrGlesPlatform;

        // Vulkan's whole-subresource copy accepts non-block-aligned extents for all ASTC mip dimensions.
        private static bool CanCopyAndroidMipTail(int width, int height, BlockSize blockSize) =>
            SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan;

        private static bool CanUseGlesEdgeTransfer(int width, int height, int mipCount, BlockSize blockSize, GraphicsFormat format)
        {
            if (IsWebGpuDevice)
                return false;

            return width > 0 && height > 0 && mipCount > 0 &&
                (SystemInfo.copyTextureSupport & CopyTextureSupport.RTToTexture) != 0 &&
                IsSampleSupported(format) &&
                AstcGlesMipTailTransfer.NeedsTransfer(width, height, mipCount, blockSize, format) &&
                EnsureCopyShaderLoaded() && s_CopyEdgeKernel >= 0;
        }

        internal static AstcGlesMipTailTransfer CreateGlesTailTransfer(Texture2D destination, BlockSize blockSize) =>
            CanUseGlesEdgeTransfer(destination.width, destination.height, destination.mipmapCount,
                blockSize, destination.graphicsFormat)
                ? new AstcGlesMipTailTransfer(destination, blockSize)
                : null;

        internal static GraphicsFormat ResolveTargetAstcFormat(GraphicsFormat sourceFormat, TextureType textureType, BlockSize blockSize, out bool isSRGB, out bool isHdr)
        {
            if (textureType == TextureType.Normal)
            {
                // Tangent-space normal maps always emit linear UNorm ASTC regardless of sRGB or float source format.
                isSRGB = false;
                isHdr = false;
                return GetAstcGraphicsFormat(blockSize, false, false);
            }

            bool sourceIsSRGB = GraphicsFormatUtility.IsSRGBFormat(sourceFormat);
            isHdr = !sourceIsSRGB && IsFloatingPointFormat(sourceFormat);
            isSRGB = sourceIsSRGB;
            return GetAstcGraphicsFormat(blockSize, isSRGB, isHdr);
        }

        internal static GraphicsFormat GetAstcGraphicsFormat(BlockSize blockSize, bool srgb, bool isHdr)
        {
            if (isHdr)
            {
                return blockSize switch
                {
                    AstcEnumValues.Block4x4 => GraphicsFormat.RGBA_ASTC4X4_UFloat,
                    AstcEnumValues.Block5x5 => GraphicsFormat.RGBA_ASTC5X5_UFloat,
                    AstcEnumValues.Block6x6 => GraphicsFormat.RGBA_ASTC6X6_UFloat,
                    AstcEnumValues.Block8x8 => GraphicsFormat.RGBA_ASTC8X8_UFloat,
                    AstcEnumValues.Block10x10 => GraphicsFormat.RGBA_ASTC10X10_UFloat,
                    AstcEnumValues.Block12x12 => GraphicsFormat.RGBA_ASTC12X12_UFloat,
                    _ => throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize)),
                };
            }

            if (srgb)
            {
                return blockSize switch
                {
                    AstcEnumValues.Block4x4 => GraphicsFormat.RGBA_ASTC4X4_SRGB,
                    AstcEnumValues.Block5x5 => GraphicsFormat.RGBA_ASTC5X5_SRGB,
                    AstcEnumValues.Block6x6 => GraphicsFormat.RGBA_ASTC6X6_SRGB,
                    AstcEnumValues.Block8x8 => GraphicsFormat.RGBA_ASTC8X8_SRGB,
                    AstcEnumValues.Block10x10 => GraphicsFormat.RGBA_ASTC10X10_SRGB,
                    AstcEnumValues.Block12x12 => GraphicsFormat.RGBA_ASTC12X12_SRGB,
                    _ => throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize)),
                };
            }

            return blockSize switch
            {
                AstcEnumValues.Block4x4 => GraphicsFormat.RGBA_ASTC4X4_UNorm,
                AstcEnumValues.Block5x5 => GraphicsFormat.RGBA_ASTC5X5_UNorm,
                AstcEnumValues.Block6x6 => GraphicsFormat.RGBA_ASTC6X6_UNorm,
                AstcEnumValues.Block8x8 => GraphicsFormat.RGBA_ASTC8X8_UNorm,
                AstcEnumValues.Block10x10 => GraphicsFormat.RGBA_ASTC10X10_UNorm,
                AstcEnumValues.Block12x12 => GraphicsFormat.RGBA_ASTC12X12_UNorm,
                _ => throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize)),
            };
        }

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

        private static BlockSize SlotToBlockSize(int slot)
        {
            return slot switch
            {
                0 => AstcEnumValues.Block4x4,
                1 => AstcEnumValues.Block5x5,
                2 => AstcEnumValues.Block6x6,
                3 => AstcEnumValues.Block8x8,
                4 => AstcEnumValues.Block10x10,
                5 => AstcEnumValues.Block12x12,
                _ => BlockSize.ASTC_None,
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

        private static int GetDispatchGroupsY(int blockCountY, BlockSize blockSize)
        {
            return (blockSize == AstcEnumValues.Block6x6
                || blockSize == AstcEnumValues.Block8x8
                || blockSize == AstcEnumValues.Block10x10
                || blockSize == AstcEnumValues.Block12x12)
                ? (blockCountY + 3) >> 2
                : (blockCountY + 7) >> 3;
        }

        private static Vector3Int GetEncoderDispatchSize(int columns, int rows, BlockSize blockSize, bool isHdr, uint qualityTier)
        {
            if (blockSize == AstcEnumValues.Block8x8 && !isHdr && qualityTier == 2u &&
                SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
            {
                // Keep the linear group coordinates in sync with EncodeFull.
                const int groupsPerRow = 32768;
                int groups = (columns * rows + 31) / 32;
                return new Vector3Int(Math.Min(groups, groupsPerRow), (groups + groupsPerRow - 1) / groupsPerRow, 1);
            }
            return new Vector3Int((columns + 7) / 8, GetDispatchGroupsY(rows, blockSize), 1);
        }

        private static bool EnsureCopyShaderLoaded()
        {
            if (s_CopyShader != null)
                return true;

            if (s_CopyShaderLoadAttempted)
                return false;

            s_CopyShaderLoadAttempted = true;
            s_CopyShader = Resources.Load<ComputeShader>(k_CopyShaderResourcePath);
            if (s_CopyShader == null)
            {
                Debug.LogError($"Failed to load ComputeShader from Resources/{k_CopyShaderResourcePath}.compute.");
                return false;
            }

            s_CopyKernel = s_CopyShader.FindKernel("CopyTexToBuf");
            s_CopyEdgeKernel = s_CopyShader.HasKernel("CopyEdgeBlocks") ? s_CopyShader.FindKernel("CopyEdgeBlocks") : -1;
            return true;
        }

        private static bool TryGetEncoderShader(int slot, bool isHdr, uint qualityTier, out ComputeShader shader, out int kernel,
            bool useLdrFour = false, bool useNormalFour = false, bool isSrgb = false)
        {
            shader = null;
            kernel = -1;
            if (slot < 0 || slot >= 6)
                return false;

            BlockSize blockSize = SlotToBlockSize(slot);
            if (!AstcStripConfig.IsBlockSizeEnabled(blockSize))
            {
                string def = AstcStripConfig.GetStripDefineForBlockSize(blockSize);
                Debug.LogError($"ASTC block size '{blockSize}' is disabled by Scripting Define Symbol '{def}'.");
                return false;
            }

            if (isHdr && !AstcStripConfig.IsHdrEnabled)
            {
                Debug.LogError($"ASTC HDR encoding is disabled by Scripting Define Symbol '{AstcStripConfig.DefineStripHdr}'.");
                return false;
            }

            if (!AstcStripConfig.IsQualityTierEnabled(qualityTier))
            {
                string def = qualityTier == 0u ? AstcStripConfig.DefineStripFast
                           : qualityTier == 1u ? AstcStripConfig.DefineStripMed
                           : AstcStripConfig.DefineStripFull;
                Debug.LogError($"ASTC quality tier {qualityTier} is disabled by Scripting Define Symbol '{def}'.");
                return false;
            }

            // LDR Fast for 8x8..12x12: one thread per block with fixed sampled grids.
            // These kernels only read _AstcMode, so they are limited to linear default-type RGBA8 input.
            // 5x5/6x6 keep the generic Fast search, which measured 1.6-1.9 dB better on Xiaomi 14.
            if (useLdrFour && !isHdr && qualityTier == 0u && slot >= 3)
            {
                if (TryGetLdrFastLarge(slot, out shader, out kernel))
                    return true;
            }

            if ((useLdrFour || useNormalFour) && blockSize == AstcEnumValues.Block4x4)
            {
                int variant = useNormalFour ? 1 : 0;
                shader = s_SpecializedFourShaders[variant];
                if (shader == null)
                {
                    string resource = useNormalFour ? "AstcGpuEncoder_4x4Normal" : "AstcGpuEncoder_4x4Ldr";
                    shader = Resources.Load<ComputeShader>(resource);
                    if (shader == null)
                    {
                        Debug.LogError($"Failed to load {resource}.");
                        return false;
                    }

                    s_SpecializedFourShaders[variant] = shader;
                    s_SpecializedFourKernels[variant, 0] = AstcStripConfig.IsFastQualityEnabled ? FindSupportedHdrKernel(shader, "EncodeFast") : -1;
                    s_SpecializedFourKernels[variant, 1] = AstcStripConfig.IsMediumQualityEnabled ? FindSupportedHdrKernel(shader, "EncodeMed") : -1;
                    s_SpecializedFourKernels[variant, 2] = AstcStripConfig.IsFullQualityEnabled ? FindSupportedHdrKernel(shader, "EncodeFull") : -1;
                    if (useNormalFour && AstcPlatform.IsMobileVulkanOrGlesPlatform &&
                        (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan ||
                         SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3))
                    {
                        if (AstcStripConfig.IsFastQualityEnabled)
                        {
                            s_MobileNormalAlignedKernels[0] = FindSupportedHdrKernel(shader, "EncodeFastQ5");
                            if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan)
                                s_VulkanNormalFastGatherKernel = FindSupportedHdrKernel(shader, "EncodeFastQ5Gather");
                        }
                        if (s_MobileNormalAlignedKernels[0] >= 0)
                        {
                            if (AstcStripConfig.IsMediumQualityEnabled)
                            {
                                s_MobileNormalAlignedKernels[1] = FindSupportedHdrKernel(shader, "EncodeMedAligned");
                                if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan)
                                    s_VulkanNormalGatherKernel = FindSupportedHdrKernel(shader, "EncodeMedGather");
                            }
                            if (AstcStripConfig.IsFullQualityEnabled)
                                s_MobileNormalAlignedKernels[2] = FindSupportedHdrKernel(shader, "EncodeFullAligned");
                            // Fast adds a candidate that the higher enabled tiers must also consider.
                            if ((AstcStripConfig.IsMediumQualityEnabled && s_MobileNormalAlignedKernels[1] < 0) ||
                                (AstcStripConfig.IsFullQualityEnabled && s_MobileNormalAlignedKernels[2] < 0))
                                ResetMobileNormalAlignedKernels();
                        }
                        if (AstcStripConfig.IsFullQualityEnabled &&
                            SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
                        {
                            if (SupportsGuardedMediumEnvironment())
                                s_NormalMipZeroThoroughAlignedKernel = FindSupportedHdrKernel(shader, "EncodeFullAlignedMoments");
                            s_NormalGeneratedThoroughKernel = FindSupportedHdrKernel(shader, "EncodeFullGenerated");
                            s_NormalGeneratedThoroughAlignedKernel = FindSupportedHdrKernel(shader, "EncodeFullGeneratedAligned");
                        }
                    }
                    if (!useNormalFour && AstcStripConfig.IsFastQualityEnabled &&
                        SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan)
                    {
                        s_VulkanSrgbFastFourKernel = FindSupportedHdrKernel(shader, "EncodeFastSrgb");
                    }
                    if (!useNormalFour && AstcStripConfig.IsFastQualityEnabled &&
                        AstcPlatform.IsMobileVulkanOrGlesPlatform &&
                        (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan ||
                         SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3))
                    {
                        s_MobileLinearFastFourKernel = FindSupportedHdrKernel(shader, "EncodeFastLinear");
                    }
                }

                kernel = s_SpecializedFourKernels[variant, qualityTier];
                if (!useNormalFour && qualityTier == 0u)
                {
                    int specializedFast = isSrgb ? s_VulkanSrgbFastFourKernel : s_MobileLinearFastFourKernel;
                    if (specializedFast >= 0)
                        kernel = specializedFast;
                }
                if (kernel >= 0)
                    return true;
                shader = null;
            }

            ComputeShader[] shaders = isHdr ? s_HdrShaders : s_LdrShaders;
            bool[] attempted = isHdr ? s_HdrLoadAttempted : s_LdrLoadAttempted;
            int[,] kernels = isHdr ? s_HdrKernels : s_LdrKernels;

            if (shaders[slot] == null)
            {
                if (attempted[slot])
                    return false;

                attempted[slot] = true;
                string resourcePath = isHdr ? s_HdrShaderNames[slot] : s_LdrShaderNames[slot];
                if (string.IsNullOrEmpty(resourcePath))
                    return false;

                ComputeShader loaded = Resources.Load<ComputeShader>(resourcePath);
                if (loaded == null)
                {
                    Debug.LogError($"Failed to load ComputeShader from Resources/{resourcePath}.compute.");
                    return false;
                }

                shaders[slot] = loaded;
                kernels[slot, 0] = AstcStripConfig.IsFastQualityEnabled ? loaded.FindKernel("EncodeFast") : -1;
                kernels[slot, 1] = AstcStripConfig.IsMediumQualityEnabled ? loaded.FindKernel("EncodeMed") : -1;
                kernels[slot, 2] = AstcStripConfig.IsFullQualityEnabled ? loaded.FindKernel("EncodeFull") : -1;
            }

            shader = shaders[slot];
            int tierIdx = qualityTier == 0u ? 0 : (qualityTier == 1u ? 1 : 2);
            kernel = kernels[slot, tierIdx];
            return kernel >= 0;
        }

        private static readonly ComputeShader[] s_LdrFastLarge = new ComputeShader[6];
        private static readonly int[] s_LdrFastLargeKernels = { -1, -1, -1, -1, -1, -1 };
        private static readonly bool[] s_LdrFastLargeAttempted = new bool[6];

        private static bool IsMaleoonVulkan =>
            SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan &&
            SystemInfo.graphicsDeviceName != null &&
            SystemInfo.graphicsDeviceName.IndexOf("Maleoon", StringComparison.OrdinalIgnoreCase) >= 0;

        private static bool TryGetLdrFastLarge(int slot, out ComputeShader shader, out int kernel)
        {
            shader = null;
            kernel = -1;
            // Huawei Maleoon Vulkan driver triggers a GPU queue reset (device lost) when executing
            // AstcGpuEncoder_Trial12packed; fall back to the universal AstcGpuEncoder_12x12 Fast kernel.
            if (slot == 5 && IsMaleoonVulkan)
                return false;
            if (!s_LdrFastLargeAttempted[slot])
            {
                s_LdrFastLargeAttempted[slot] = true;
                string resource, entry;
                switch (slot)
                {
                    case 1: resource = "AstcGpuEncoder_ShortFullGrid"; entry = "EncodeFixedRefit5"; break;
                    case 2: resource = "AstcGpuEncoder_ShortFullGrid"; entry = "EncodeFixedRefit6"; break;
                    case 3: resource = "AstcGpuEncoder_SampledEight"; entry = "EncodeFast"; break;
                    case 4: resource = "AstcGpuEncoder_Trial10packed"; entry = "EncodeLargeGrid"; break;
                    case 5: resource = "AstcGpuEncoder_Trial12packed"; entry = "EncodeLargeGrid"; break;
                    default: return false;
                }
                var loaded = Resources.Load<ComputeShader>(resource);
                int found = FindSupportedHdrKernel(loaded, entry);
                if (found >= 0)
                {
                    s_LdrFastLarge[slot] = loaded;
                    s_LdrFastLargeKernels[slot] = found;
                }
            }
            shader = s_LdrFastLarge[slot];
            kernel = s_LdrFastLargeKernels[slot];
            return shader != null && kernel >= 0;
        }

        internal static bool TryGetLdrFourStrip(Texture2D source, AstcCompressOptions options,
            out ComputeShader shader, out int kernel)
        {
            shader = null;
            kernel = -1;
            if (SystemInfo.graphicsDeviceType != GraphicsDeviceType.Vulkan ||
                MapQualityTier(options.Quality) != 2u || options.BlockSize != AstcEnumValues.Block4x4 ||
                !UseLdrFour(source.graphicsFormat, options.TextureType, options.UseAlphaWeight, options.BlockSize) ||
                !TryGetEncoderShader(0, false, 2u, out shader, out _, useLdrFour: true) ||
                !shader.HasKernel("EncodeFullStrip") ||
                SupportsOrmFour(source.graphicsFormat, options.TextureType, options.UseAlphaWeight,
                    options.BlockSize, 2u, source.width, source.height))
                return false;
            kernel = shader.FindKernel("EncodeFullStrip");
            return shader.IsSupported(kernel);
        }

        internal static void RecordLdrFourStrip(CommandBuffer cmd, Texture2D source, Texture2D destination,
            AstcCompressOptions options, ComputeShader shader, int kernel, int y, int height,
            ComputeBuffer capture = null)
        {
            const int blockSize = 4;
            int columns = source.width / blockSize;
            int rows = height / blockSize;
            uint mode = ResolveShaderMode(source.graphicsFormat, options.TextureType, out bool isSrgb, out _);
            var blocks = new RenderTargetIdentifier(s_PropTempBlocksRT);
            cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            SetCommonUniforms(cmd, shader, source.width, height, 0, columns, rows, mode, isSrgb, false, 2u);
            cmd.SetComputeIntParam(shader, s_PropSrcYOffset, y);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, blocks);
            cmd.DispatchCompute(shader, kernel, (columns + 7) / 8, (rows + 3) / 4, 1);
            if (capture != null && !EnsureCopyShaderLoaded())
                throw new InvalidOperationException("Could not load the ASTC strip capture shader.");
            CopyEncodedMip(cmd, -1, source, blocks, source.width, height, 0, columns, rows, mode,
                destination, 0, 0, 0, y, captureBlocks: capture,
                refineEndpoint: SupportsAlphaEndpointFour(source.graphicsFormat, options.TextureType,
                    options.UseAlphaWeight, options.BlockSize, 2u, mode, source.width, height), sourceYOffset: y);
            cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
        }

        private static bool UseLdrFour(GraphicsFormat format, TextureType textureType, bool useAlphaWeight, BlockSize blockSize)
        {
            if (textureType != TextureType.Default || useAlphaWeight)
                return false;

            switch (format)
            {
                case GraphicsFormat.R8G8B8_SRGB:
                case GraphicsFormat.B8G8R8_SRGB:
                case GraphicsFormat.R8G8B8A8_SRGB:
                case GraphicsFormat.B8G8R8A8_SRGB:
                    return blockSize == AstcEnumValues.Block4x4;
                case GraphicsFormat.R8_UNorm:
                case GraphicsFormat.R8G8_UNorm:
                case GraphicsFormat.R8G8B8_UNorm:
                case GraphicsFormat.B8G8R8_UNorm:
                case GraphicsFormat.R8G8B8A8_UNorm:
                case GraphicsFormat.B8G8R8A8_UNorm:
                    return true;
                default:
                    return false;
            }
        }

        private static bool UseNormalFour(GraphicsFormat format, TextureType textureType, BlockSize blockSize)
        {
            if (textureType != TextureType.Normal || blockSize != AstcEnumValues.Block4x4)
                return false;

            return format == GraphicsFormat.R8G8_UNorm ||
                format == GraphicsFormat.R8G8B8_UNorm ||
                format == GraphicsFormat.R8G8B8A8_UNorm ||
                format == GraphicsFormat.B8G8R8_UNorm ||
                format == GraphicsFormat.B8G8R8A8_UNorm;
        }

        private static int GetNormalAlignedKernel(ComputeShader shader, int kernel, uint qualityTier, int width, int height)
        {
            if (s_MobileNormalAlignedKernels[qualityTier] >= 0 &&
                shader == s_SpecializedFourShaders[1] && ((width | height) & 3) == 0)
                return s_MobileNormalAlignedKernels[qualityTier];
            return kernel;
        }

        private static void ResetMobileNormalAlignedKernels()
        {
            s_VulkanNormalGatherKernel = -1;
            s_VulkanNormalFastGatherKernel = -1;
            s_NormalMipZeroThoroughAlignedKernel = -1;
            s_NormalGeneratedThoroughKernel = -1;
            s_NormalGeneratedThoroughAlignedKernel = -1;
            for (int tier = 0; tier < s_MobileNormalAlignedKernels.Length; tier++)
                s_MobileNormalAlignedKernels[tier] = -1;
        }

        private static bool CanGatherNormalFour(ComputeShader shader, Texture source, int kernel, int sourceMip, out int gatherKernel)
        {
            gatherKernel = -1;
            if (shader != s_SpecializedFourShaders[1] || sourceMip != 0 ||
                source is not Texture2D || source.graphicsFormat != GraphicsFormat.R8G8B8A8_UNorm)
                return false;
            if (kernel == s_MobileNormalAlignedKernels[0] && s_VulkanNormalFastGatherKernel >= 0)
            {
                gatherKernel = s_VulkanNormalFastGatherKernel;
                return true;
            }
            if (kernel == s_MobileNormalAlignedKernels[1] && s_VulkanNormalGatherKernel >= 0)
            {
                gatherKernel = s_VulkanNormalGatherKernel;
                return true;
            }
            return false;
        }

        private static uint ResolveShaderMode(GraphicsFormat sourceFormat, TextureType textureType, out bool isSRGB, out bool isHdr)
        {
            isSRGB = GraphicsFormatUtility.IsSRGBFormat(sourceFormat);

            if (textureType == TextureType.Normal)
            {
                isHdr = false;
                return k_ModeLdrNormal;
            }

            isHdr = !isSRGB && IsFloatingPointFormat(sourceFormat);
            bool hasAlpha = GraphicsFormatUtility.HasAlphaChannel(sourceFormat);
            if (isHdr)
            {
                return hasAlpha ? k_ModeHdrRgba : k_ModeHdrRgb;
            }

            return hasAlpha ? k_ModeLdrRgba : k_ModeLdrRgb;
        }

        private static RenderTextureDescriptor CreateBlockRTDescriptor(int blockW, int blockH)
        {
            return new RenderTextureDescriptor(blockW, blockH, GraphicsFormat.R32G32B32A32_UInt, 0)
            {
                enableRandomWrite = true,
                useMipMap = false,
                autoGenerateMips = false,
                msaaSamples = 1,
            };
        }

        internal static void Preload(BlockSize blockSize)
        {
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

            var dummySrc = new Texture2D(4, 4, GraphicsFormat.R8G8B8A8_UNorm, TextureCreationFlags.None);
            RenderTexture rt = null;
            ComputeBuffer buf = null;
            try
            {
                rt = RenderTexture.GetTemporary(CreateBlockRTDescriptor(1, 1));
                rt.Create();
                buf = new ComputeBuffer(1, k_BytesPerBlock, ComputeBufferType.Structured);

                for (int variant = 0; variant < 2; variant++)
                {
                    bool isHdr = variant == 0;
                    if (isHdr && !AstcStripConfig.IsHdrEnabled)
                        continue;

                    uint mode = isHdr ? k_ModeHdrRgb : k_ModeLdrRgb;
                    for (uint tier = 0u; tier <= 2u; tier++)
                    {
                        if (!AstcStripConfig.IsQualityTierEnabled(tier))
                            continue;

                        if (TryDispatchHdrFourTiers(dummySrc, rt, 4, 4, 0, 1, 1, blockSize, tier, mode))
                            continue;
                        if (!TryGetEncoderShader(slot, isHdr, tier, out ComputeShader shader, out int kernel))
                            continue;

                        SetCommonUniforms(shader, 4, 4, 0, 1, 1, mode, false, false, tier);
                        shader.SetTexture(kernel, s_PropSourceTex, dummySrc);
                        shader.SetTexture(kernel, s_PropDestTex, rt);
                        shader.Dispatch(kernel, 1, 1, 1);
                        if (!isHdr && blockSize == AstcEnumValues.Block4x4 && TryGetEncoderShader(slot, false, tier,
                                out var ldrFour, out int ldrKernel, useLdrFour: true) && ldrFour != shader)
                        {
                            SetCommonUniforms(ldrFour, 4, 4, 0, 1, 1, mode, false, false, tier);
                            ldrFour.SetTexture(ldrKernel, s_PropSourceTex, dummySrc);
                            ldrFour.SetTexture(ldrKernel, s_PropDestTex, rt);
                            ldrFour.Dispatch(ldrKernel, 1, 1, 1);
                        }
                        if (!isHdr && blockSize == AstcEnumValues.Block4x4 && TryGetEncoderShader(slot, false, tier,
                                out var normalFour, out int normalKernel, useNormalFour: true) && normalFour != shader)
                        {
                            SetCommonUniforms(normalFour, 4, 4, 0, 1, 1, k_ModeLdrNormal, false, false, tier);
                            normalFour.SetTexture(normalKernel, s_PropSourceTex, dummySrc);
                            normalFour.SetTexture(normalKernel, s_PropDestTex, rt);
                            normalFour.Dispatch(normalKernel, 1, 1, 1);
                            int alignedKernel = GetNormalAlignedKernel(normalFour, normalKernel, tier, 4, 4);
                            if (alignedKernel != normalKernel)
                            {
                                normalFour.SetTexture(alignedKernel, s_PropSourceTex, dummySrc);
                                normalFour.SetTexture(alignedKernel, s_PropDestTex, rt);
                                normalFour.Dispatch(alignedKernel, 1, 1, 1);
                            }
                        }
                        int refinementKernel = GetRefinementKernel(blockSize, tier, mode, false, false);
                        if (refinementKernel >= 0)
                            rt = RefineBlocks(refinementKernel, dummySrc, rt, 4, 4, 0, mode);
                    }
                }

                s_CopyShader.SetTexture(s_CopyKernel, s_PropSrcBlockTex, rt);
                s_CopyShader.SetBuffer(s_CopyKernel, s_PropDestBuffer, buf);
                s_CopyShader.SetInt(s_PropBlockCountX, 1);
                s_CopyShader.SetInt(s_PropBlockCountY, 1);
                s_CopyShader.SetInt(s_PropBufferBlockOffset, 0);
                s_CopyShader.Dispatch(s_CopyKernel, 1, 1, 1);

                if (EnsureMipShaderLoaded())
                {
                    RenderTexture mipRt = RenderTexture.GetTemporary(CreateMipRTDescriptor(2, 2, useFloat16: false));
                    try
                    {
                        mipRt.Create();
                        s_MipShader.SetInt(s_PropMipSrcWidth, 4);
                        s_MipShader.SetInt(s_PropMipSrcHeight, 4);
                        s_MipShader.SetInt(s_PropMipDstWidth, 2);
                        s_MipShader.SetInt(s_PropMipDstHeight, 2);
                        s_MipShader.SetInt(s_PropMipSrcLevel, 0);
                        s_MipShader.SetInt(s_PropMipIsSRGBSrc, 0);
                        s_MipShader.SetInt(s_PropMipIsAlphaWeighted, 0);
                        s_MipShader.SetInt(s_PropMipIsHdr, 0);

                        s_MipShader.SetTexture(s_MipKernelColor, s_PropMipSrcTex, dummySrc);
                        s_MipShader.SetTexture(s_MipKernelColor, s_PropMipDstTex, mipRt);
                        s_MipShader.Dispatch(s_MipKernelColor, 1, 1, 1);

                        s_MipShader.SetTexture(s_MipKernelNormal, s_PropMipSrcTex, dummySrc);
                        s_MipShader.SetTexture(s_MipKernelNormal, s_PropMipDstTex, mipRt);
                        s_MipShader.Dispatch(s_MipKernelNormal, 1, 1, 1);
                    }
                    finally
                    {
                        RenderTexture.ReleaseTemporary(mipRt);
                    }
                }
            }
            finally
            {
                if (buf != null)
                    buf.Release();
                if (rt != null)
                    RenderTexture.ReleaseTemporary(rt);
                UnityEngine.Object.DestroyImmediate(dummySrc);
            }
        }

        [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.SubsystemRegistration)]
        private static void ResetStatics()
        {
            ReleaseCache();
            Application.quitting -= ReleaseCache;
            Application.quitting += ReleaseCache;
        }

        /// <summary>
        /// Drops the cached ComputeShader / kernel references so they are reloaded on next use.
        /// Temporary block render targets are pooled per call (RenderTexture.GetTemporary / CommandBuffer.GetTemporaryRT),
        /// so there is no long-lived GPU memory held by this backend.
        /// </summary>
        private static bool EnsureMipShaderLoaded()
        {
            if (s_MipShader != null)
                return true;

            if (s_MipShaderLoadAttempted)
                return false;

            s_MipShaderLoadAttempted = true;
            s_MipShader = Resources.Load<ComputeShader>(k_MipShaderResourcePath);
            if (s_MipShader == null)
            {
                Debug.LogError($"Failed to load ComputeShader from Resources/{k_MipShaderResourcePath}.compute.");
                return false;
            }

            s_MipKernelColor = s_MipShader.FindKernel("DownsampleColor");
            s_MipKernelNormal = s_MipShader.FindKernel("DownsampleNormal");
            if (AstcPlatform.IsMobileVulkanOrGlesPlatform &&
                (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan ||
                 SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3))
                s_MipKernelNormal2x2 = FindSupportedHdrKernel(s_MipShader, "DownsampleNormal2x2");
            return true;
        }

        private static bool CanBatchHdrMipPair(Texture source, TextureType textureType, BlockSize blockSize,
            uint qualityTier, int mipCount, bool useAlphaWeight, bool selectiveMedium)
        {
            if (Application.platform != RuntimePlatform.Android || blockSize != AstcEnumValues.Block4x4 ||
                textureType != TextureType.Default || (qualityTier != 0u && !selectiveMedium) || mipCount < 3 || useAlphaWeight ||
                source.dimension != TextureDimension.Tex2D ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat ||
                source.width < 16 || source.height < 16 || (source.width & 15) != 0 || (source.height & 15) != 0)
                return false;

            if (!s_HdrMipPairLoadAttempted)
            {
                s_HdrMipPairLoadAttempted = true;
                // The second level must use the same FP16 rounding as the first UAV store.
                // This driver has verified round-toward-zero stores on both APIs.
                string version = SystemInfo.graphicsDeviceVersion;
                bool verified = SystemInfo.deviceModel == "Xiaomi 23127PN0CC" &&
                    (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan
                        ? version == "Vulkan 1.1.0 [512.762.30]"
                        : SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3 &&
                          version == "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)");
                if (verified && IsLoadStoreSupported(GraphicsFormat.R16G16B16A16_SFloat))
                {
                    s_HdrMipPairShader = Resources.Load<ComputeShader>("AstcGpuHdrMipPair");
                    s_HdrMipPairKernel = FindSupportedHdrKernel(s_HdrMipPairShader, "DownsampleHdrMipPair");
                }
            }

            return s_HdrMipPairKernel >= 0;
        }

        internal static int CalculateFullMipCount(int width, int height)
        {
            int maxDim = Math.Max(1, Math.Max(width, height));
            int count = 1;
            while (maxDim > 1)
            {
                maxDim >>= 1;
                count++;
            }
            return count;
        }

        private static int ResolveEffectiveMipCount(Texture source, bool includeMipmaps, bool generateMipmaps, out bool willGenerateMips)
        {
            willGenerateMips = false;
            int srcMips = Math.Max(1, source.mipmapCount);
            if (generateMipmaps && srcMips <= 1 && (source.width > 1 || source.height > 1) && EnsureMipShaderLoaded())
            {
                bool isHdrSrc = IsFloatingPointFormat(source.graphicsFormat);
                if (!isHdrSrc || IsWriteOnlyStorageSupported(GraphicsFormat.R16G16B16A16_SFloat))
                {
                    willGenerateMips = true;
                    return CalculateFullMipCount(source.width, source.height);
                }
            }

            return includeMipmaps ? srcMips : 1;
        }

        private static RenderTextureDescriptor CreateMipRTDescriptor(int width, int height, bool useFloat16)
        {
            GraphicsFormat fmt = useFloat16 && IsWriteOnlyStorageSupported(GraphicsFormat.R16G16B16A16_SFloat)
                ? GraphicsFormat.R16G16B16A16_SFloat
                : GraphicsFormat.R8G8B8A8_UNorm;

            return new RenderTextureDescriptor(width, height, fmt, 0)
            {
                enableRandomWrite = true,
                useMipMap = false,
                autoGenerateMips = false,
                msaaSamples = 1,
            };
        }

        private const int k_MaxPooledBuffers = 4;
        private const int k_MinPooledBufferBlocks = 1024;
        private const int k_MaxPooledBufferBlocks = (8 * 1024 * 1024) / k_BytesPerBlock;
        private const int k_PooledBlockBudget = (16 * 1024 * 1024) / k_BytesPerBlock;
        private static readonly List<ComputeBuffer> s_BufferPool = new List<ComputeBuffer>(k_MaxPooledBuffers);
        private static uint s_BufferPoolGeneration;

        private static void PruneInvalidBlockBuffers()
        {
            for (int i = s_BufferPool.Count - 1; i >= 0; i--)
            {
                ComputeBuffer buffer = s_BufferPool[i];
                if (buffer != null && buffer.IsValid())
                    continue;

                buffer?.Release();
                s_BufferPool.RemoveAt(i);
            }
        }

        private static ComputeBuffer AcquireBlockBuffer(int requiredBlocks)
        {
            if (requiredBlocks > k_MaxPooledBufferBlocks)
                return new ComputeBuffer(requiredBlocks, k_BytesPerBlock, ComputeBufferType.Structured);

            PruneInvalidBlockBuffers();
            int bestIdx = -1;
            int bestCount = int.MaxValue;
            for (int i = s_BufferPool.Count - 1; i >= 0; i--)
            {
                ComputeBuffer candidate = s_BufferPool[i];
                if (candidate.count >= requiredBlocks && candidate.count < bestCount)
                {
                    bestCount = candidate.count;
                    bestIdx = i;
                }
            }

            if (bestIdx >= 0)
            {
                ComputeBuffer reused = s_BufferPool[bestIdx];
                s_BufferPool.RemoveAt(bestIdx);
                return reused;
            }

            int allocBlocks = k_MinPooledBufferBlocks;
            while (allocBlocks < requiredBlocks)
                allocBlocks <<= 1;
            return new ComputeBuffer(allocBlocks, k_BytesPerBlock, ComputeBufferType.Structured);
        }

        private static void ReturnBlockBuffer(ComputeBuffer buffer, uint generation)
        {
            if (buffer == null)
                return;

            if (generation != s_BufferPoolGeneration || !buffer.IsValid() || buffer.count > k_MaxPooledBufferBlocks)
            {
                buffer.Release();
                return;
            }

            PruneInvalidBlockBuffers();
            int totalBlocks = buffer.count;
            int smallestIdx = -1;
            int smallestCount = int.MaxValue;
            for (int i = 0; i < s_BufferPool.Count; i++)
            {
                int count = s_BufferPool[i].count;
                totalBlocks += count;
                if (count < smallestCount)
                {
                    smallestIdx = i;
                    smallestCount = count;
                }
            }

            if (s_BufferPool.Count < k_MaxPooledBuffers && totalBlocks <= k_PooledBlockBudget)
            {
                s_BufferPool.Add(buffer);
            }
            else if (smallestIdx >= 0 && buffer.count > smallestCount && totalBlocks - smallestCount <= k_PooledBlockBudget)
            {
                s_BufferPool[smallestIdx].Release();
                s_BufferPool[smallestIdx] = buffer;
            }
            else
            {
                buffer.Release();
            }
        }

        internal static void ReleaseCache()
        {
            ReleaseBlockSelection();
            ReleaseFiveLdr();
            ReleaseFiveHdr();
            ReleaseSixLdr();
            ReleaseSixHdr();
            ReleaseEightLdr();
            ReleaseEightHdr();
            ReleaseTenLdr();
            ReleaseTenHdr();
            ReleaseTwelveLdr();
            ReleaseTwelveHdr();
            ReleaseHdrFourTiers();
            ReleaseHdrFastQueue();
            ReleaseCommandLocalHdr();
            ReleaseHdrMediumStrip();
            ReleaseHdrArguments();
            ReleaseOrmFour();
            ReleaseAlphaFour();
            ReleaseNaturalMedium();
            ReleaseNaturalThorough();
            ReleaseUiPaletteThorough();
            ReleaseNaturalGenerated();
            ReleaseGradientFour();
            ResetNormalTerminal();
            ResetNormalSuffix();
            ResetNormalFusedLoads();
            ResetHdrTerminal();
            ReleaseFastMipAtlas();
            ReleaseHdrFastSuffix();
            ReleaseLdrMipAtlas();
            ReleaseLdrMediumSuffix();
            ReleaseLinearFastMipAtlas();
            ReleaseGeneratedFourTrials();
            unchecked { s_BufferPoolGeneration++; }
            for (int i = 0; i < s_BufferPool.Count; i++)
            {
                if (s_BufferPool[i] != null)
                    s_BufferPool[i].Release();
            }
            s_BufferPool.Clear();

            s_FullGridWeights = null;
            Array.Clear(s_SpecializedFourShaders, 0, s_SpecializedFourShaders.Length);
            s_VulkanSrgbFastFourKernel = -1;
            s_MobileLinearFastFourKernel = -1;
            ResetMobileNormalAlignedKernels();
            Array.Clear(s_LdrShaders, 0, s_LdrShaders.Length);
            Array.Clear(s_LdrLoadAttempted, 0, s_LdrLoadAttempted.Length);
            Array.Clear(s_HdrShaders, 0, s_HdrShaders.Length);
            Array.Clear(s_HdrLoadAttempted, 0, s_HdrLoadAttempted.Length);
            s_CopyShader = null;
            s_CopyEdgeKernel = -1;
            s_CopyShaderLoadAttempted = false;
            s_MipShader = null;
            s_MipKernelNormal2x2 = -1;
            s_MipShaderLoadAttempted = false;
            s_HdrMipPairShader = null;
            s_HdrMipPairKernel = -1;
            s_HdrMipPairLoadAttempted = false;
        }

        private static void SetCommonUniforms(
            ComputeShader shader,
            int srcWidth, int srcHeight, int mipLevel,
            int blockCountX, int blockCountY,
            uint mode, bool isSRGB, bool useAlphaWeight, uint qualityTier)
        {
            shader.SetInt(s_PropSrcWidth, srcWidth);
            shader.SetInt(s_PropSrcHeight, srcHeight);
            shader.SetInt(s_PropMipLevel, mipLevel);
            shader.SetInt(s_PropBlockCountX, blockCountX);
            shader.SetInt(s_PropBlockCountY, blockCountY);
            shader.SetInt(s_PropMode, (int)mode);
            shader.SetInt(s_PropIsSRGB, isSRGB ? 1 : 0);
            shader.SetInt(s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            shader.SetInt(s_PropQuality, (int)qualityTier);
        }

        private static void SetCommonUniforms(
            CommandBuffer cmd,
            ComputeShader shader,
            int srcWidth, int srcHeight, int mipLevel,
            int blockCountX, int blockCountY,
            uint mode, bool isSRGB, bool useAlphaWeight, uint qualityTier)
        {
            cmd.SetComputeIntParam(shader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(shader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(shader, s_PropMipLevel, mipLevel);
            cmd.SetComputeIntParam(shader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(shader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(shader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(shader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(shader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(shader, s_PropQuality, (int)qualityTier);
        }

        private static int GetRefinementKernel(BlockSize size, uint tier, uint mode, bool srgb, bool alphaWeight)
        {
            if (tier != 2u || mode > k_ModeLdrRgba || srgb || alphaWeight ||
                (size != AstcEnumValues.Block5x5 && size != AstcEnumValues.Block6x6))
                return -1;
            if (s_FullGridWeights == null)
            {
                s_FullGridWeights = Resources.Load<ComputeShader>("AstcGpuEncoder_FullGridWeights");
                if (s_FullGridWeights == null)
                    throw new InvalidOperationException("Missing ASTC full-grid weight refinement shader.");
                s_RefineFiveKernel = AstcStripConfig.IsBlockSizeEnabled(AstcEnumValues.Block5x5)
                    ? s_FullGridWeights.FindKernel("RefineFive") : -1;
                s_RefineSixKernel = AstcStripConfig.IsBlockSizeEnabled(AstcEnumValues.Block6x6)
                    ? s_FullGridWeights.FindKernel("RefineSix") : -1;
            }
            return size == AstcEnumValues.Block5x5 ? s_RefineFiveKernel : s_RefineSixKernel;
        }

        private static void RecordRefineBlocks(CommandBuffer cmd, int kernel, RenderTargetIdentifier source,
            RenderTargetIdentifier blocks, RenderTargetIdentifier result, int width, int height, int mip,
            int columns, int rows, uint mode)
        {
            var shader = s_FullGridWeights;
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSrcBlockTex, blocks);
            cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, result);
            cmd.SetComputeIntParam(shader, s_PropSrcWidth, width);
            cmd.SetComputeIntParam(shader, s_PropSrcHeight, height);
            cmd.SetComputeIntParam(shader, s_PropMipLevel, mip);
            cmd.SetComputeIntParam(shader, s_PropBlockCountX, columns);
            cmd.SetComputeIntParam(shader, s_PropBlockCountY, rows);
            cmd.SetComputeIntParam(shader, s_PropMode, (int)mode);
            cmd.DispatchCompute(shader, kernel, (columns + 7) / 8, (rows + 7) / 8, 1);
        }

        // Transfer ownership of the refined RT only after its dispatch succeeds.
        private static RenderTexture RefineBlocks(int kernel, Texture source, RenderTexture blocks,
            int width, int height, int mip, uint mode)
        {
            var result = RenderTexture.GetTemporary(blocks.descriptor);
            try
            {
                if (!result.Create())
                    throw new InvalidOperationException("Could not create the ASTC refinement target.");
                using var cmd = new CommandBuffer { name = "ASTC full-grid weight refinement" };
                RecordRefineBlocks(cmd, kernel, source, blocks, result, width, height, mip,
                    blocks.width, blocks.height, mode);
                Graphics.ExecuteCommandBuffer(cmd);
            }
            catch
            {
                RenderTexture.ReleaseTemporary(result);
                throw;
            }

            RenderTexture.ReleaseTemporary(blocks);
            return result;
        }

        private static void CopyEncodedBlocks(CommandBuffer cmd, RenderTargetIdentifier blocks, int columns, int rows,
            Texture dst, int slice, int mip, int x, int y)
        {
            int w = Math.Max(1, dst.width >> mip), h = Math.Max(1, dst.height >> mip);
            uint bx = GraphicsFormatUtility.GetBlockWidth(dst.graphicsFormat);
            uint by = GraphicsFormatUtility.GetBlockHeight(dst.graphicsFormat);
            if (x == 0 && y == 0 && columns == (w + bx - 1) / bx && rows == (h + by - 1) / by &&
                (w % bx != 0 || h % by != 0))
                cmd.CopyTexture(blocks, 0, 0, dst, slice, mip);
            else
                cmd.CopyTexture(blocks, 0, 0, 0, 0, columns, rows, dst, slice, mip, x, y);
        }

        private static void CopyEncodedMip(CommandBuffer cmd, int refinementKernel, RenderTargetIdentifier source,
            RenderTargetIdentifier blocks, int width, int height, int sourceMip, int columns, int rows, uint mode,
            Texture destination, int destinationSlice, int destinationMip, int x, int y,
            AstcGpuTimestamp timestamp = null, ComputeBuffer captureBlocks = null,
            AstcGlesMipTailTransfer glesTail = null, bool refineEndpoint = false, int sourceYOffset = 0)
        {
            if (refinementKernel >= 0 || refineEndpoint)
            {
                cmd.GetTemporaryRT(s_PropTempRefinedBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
                var result = new RenderTargetIdentifier(s_PropTempRefinedBlocks);
                if (refineEndpoint)
                    RecordAlphaEndpointFour(cmd, source, blocks, result, width, height, sourceMip, columns, rows, sourceYOffset);
                else
                    RecordRefineBlocks(cmd, refinementKernel, source, blocks, result, width, height, sourceMip, columns, rows, mode);
                blocks = result;
            }
            if (timestamp != null && timestamp.MeasureCopyPhase)
                timestamp.RecordBeforeCopy(cmd);
            bool copyToTailBuffer = glesTail != null && glesTail.IncludesMip(destinationMip);
            if (!copyToTailBuffer)
            {
                CopyEncodedBlocks(cmd, blocks, columns, rows, destination, destinationSlice, destinationMip, x, y);
            }
            else
            {
                int fullCols = glesTail.FullCols(destinationMip);
                int fullRows = glesTail.FullRows(destinationMip);
                int edgeCount = glesTail.EdgeCount(destinationMip);
                cmd.SetComputeTextureParam(s_CopyShader, s_CopyEdgeKernel, s_PropSrcBlockTex, blocks);
                cmd.SetComputeBufferParam(s_CopyShader, s_CopyEdgeKernel, s_PropDestBuffer, glesTail.Buffer);
                cmd.SetComputeIntParam(s_CopyShader, s_PropBufferBlockOffset, glesTail.BlockOffset(destinationMip));
                cmd.SetComputeIntParam(s_CopyShader, s_PropFullCols, fullCols);
                cmd.SetComputeIntParam(s_CopyShader, s_PropFullRows, fullRows);
                cmd.SetComputeIntParam(s_CopyShader, s_PropHasRight, glesTail.HasRight(destinationMip) ? 1 : 0);
                cmd.SetComputeIntParam(s_CopyShader, s_PropHasBottom, glesTail.HasBottom(destinationMip) ? 1 : 0);
                cmd.SetComputeIntParam(s_CopyShader, s_PropHasCorner, glesTail.HasCorner(destinationMip) ? 1 : 0);
                cmd.DispatchCompute(s_CopyShader, s_CopyEdgeKernel, (edgeCount + 63) / 64, 1, 1);
                if (fullCols > 0 && fullRows > 0)
                    cmd.CopyTexture(blocks, 0, 0, 0, 0, fullCols, fullRows, destination, destinationSlice, destinationMip, x, y);
            }
            timestamp?.RecordEnd(cmd);
            if (captureBlocks != null)
            {
                cmd.SetComputeTextureParam(s_CopyShader, s_CopyKernel, s_PropSrcBlockTex, blocks);
                cmd.SetComputeBufferParam(s_CopyShader, s_CopyKernel, s_PropDestBuffer, captureBlocks);
                cmd.SetComputeIntParam(s_CopyShader, s_PropBlockCountX, columns);
                cmd.SetComputeIntParam(s_CopyShader, s_PropBlockCountY, rows);
                cmd.SetComputeIntParam(s_CopyShader, s_PropBufferBlockOffset, 0);
                cmd.DispatchCompute(s_CopyShader, s_CopyKernel, (columns + 7) / 8, (rows + 7) / 8, 1);
            }
            if (refinementKernel >= 0 || refineEndpoint)
                cmd.ReleaseTemporaryRT(s_PropTempRefinedBlocks);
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

        private static ComputeBuffer DispatchAllMipsToBuffer(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            int mipCount,
            bool useAlphaWeight,
            bool generateMipmaps,
            out int totalBytes,
            out uint bufferGeneration)
        {
            return DispatchSlicesToBuffer(
                source,
                sliceCount: 1,
                textureType,
                blockSize,
                quality,
                mipCount,
                useAlphaWeight,
                generateMipmaps,
                out totalBytes,
                out bufferGeneration);
        }

        private static ComputeBuffer DispatchSlicesToBuffer(
            Texture source,
            int sliceCount,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            int mipCount,
            bool useAlphaWeight,
            bool generateMipmaps,
            out int totalBytes,
            out uint bufferGeneration)
        {
            totalBytes = 0;
            bufferGeneration = s_BufferPoolGeneration;
            bool allowSliced = sliceCount > 1;
            if (!IsSupported || sliceCount <= 0 || !(allowSliced ? IsSliceableInputSupported(source) : IsInputSupported(source)))
                return null;

            EnsureSourceCreated(source);

            int slot = BlockSizeToSlot(blockSize);
            if (slot < 0 || !Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                return null;

            int blocksPerSlice = CalculateTotalBlocks(source.width, source.height, mipCount, bx, by);
            long totalBlocksLong = (long)blocksPerSlice * sliceCount;
            if (blocksPerSlice <= 0 || totalBlocksLong <= 0 || totalBlocksLong > int.MaxValue / k_BytesPerBlock)
                return null;
            int totalBlocks = (int)totalBlocksLong;

            uint mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSRGB, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            bool canGpuExtractSlice = !allowSliced ||
                (((SystemInfo.copyTextureSupport & CopyTextureSupport.TextureToRT) != 0) &&
                 IsRenderSupported(source.graphicsFormat));
            bool canCpuExtractSlice = allowSliced &&
                ((source is Cubemap cube && cube.isReadable) || (source is Texture2DArray arr && arr.isReadable));
            if (allowSliced && !canGpuExtractSlice && !canCpuExtractSlice)
            {
                Debug.LogError($"GPU ASTC sliced buffer compression for '{source.graphicsFormat}' requires CopyTextureSupport.TextureToRT with a renderable format or isReadable == true.");
                return null;
            }

            uint qualityTier = MapQualityTier(quality);
            if (!TryGetEncoderShader(slot, isHdr, qualityTier, out ComputeShader shader, out int kernel,
                    useLdrFour: UseLdrFour(source.graphicsFormat, textureType, useAlphaWeight, blockSize),
                    useNormalFour: UseNormalFour(source.graphicsFormat, textureType, blockSize), isSrgb: isSRGB))
                return null;

            bool useFloat16Mip = (isHdr || isSRGB) && textureType != TextureType.Normal;
            int mipKernel = textureType == TextureType.Normal ? s_MipKernelNormal : s_MipKernelColor;

            int refinementKernel = GetRefinementKernel(blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            ComputeBuffer buffer = AcquireBlockBuffer(totalBlocks);
            RenderTexture prevMipRT = null;
            RenderTexture currMipRT = null;
            RenderTexture blockRT = null;
            RenderTexture sliceRT = null;
            Texture2D sliceCpuTex = null;
            try
            {
                int blockOffset = 0;
                for (int slice = 0; slice < sliceCount; slice++)
                {
                    for (int mip = 0; mip < mipCount; mip++)
                    {
                        int mipW = Math.Max(1, source.width >> mip);
                        int mipH = Math.Max(1, source.height >> mip);
                        int blockCountX = (mipW + (int)bx - 1) / (int)bx;
                        int blockCountY = (mipH + (int)by - 1) / (int)by;

                        Texture encodeSrc = source;
                        int encodeSrcMip = mip;
                        bool encodeIsSRGB = isSRGB;

                        if (allowSliced && (!generateMipmaps || mip == 0))
                        {
                            if (sliceRT != null)
                            {
                                RenderTexture.ReleaseTemporary(sliceRT);
                                sliceRT = null;
                            }
                            if (sliceCpuTex != null)
                            {
                                UnityEngine.Object.DestroyImmediate(sliceCpuTex);
                                sliceCpuTex = null;
                            }

                            if (canGpuExtractSlice)
                            {
                                var sliceDesc = new RenderTextureDescriptor(mipW, mipH, source.graphicsFormat, 0)
                                {
                                    enableRandomWrite = false,
                                    useMipMap = false,
                                    autoGenerateMips = false,
                                    msaaSamples = 1,
                                };
                                sliceRT = RenderTexture.GetTemporary(sliceDesc);
                                sliceRT.Create();
                                Graphics.CopyTexture(source, slice, mip, 0, 0, mipW, mipH, sliceRT, 0, 0, 0, 0);
                                encodeSrc = sliceRT;
                            }
                            else
                            {
                                GraphicsFormat stagingFormat = isHdr
                                    ? GraphicsFormat.R32G32B32A32_SFloat
                                    : (isSRGB ? GraphicsFormat.R8G8B8A8_SRGB : GraphicsFormat.R8G8B8A8_UNorm);
                                sliceCpuTex = new Texture2D(mipW, mipH, stagingFormat, TextureCreationFlags.None);
                                Color[] pixels = source is Cubemap readableCube
                                    ? readableCube.GetPixels((CubemapFace)slice, mip)
                                    : ((Texture2DArray)source).GetPixels(slice, mip);
                                sliceCpuTex.SetPixels(pixels);
                                sliceCpuTex.Apply(false, false);
                                encodeSrc = sliceCpuTex;
                            }
                            encodeSrcMip = 0;
                        }
                        else if (generateMipmaps && mip > 0)
                        {
                            int prevW = Math.Max(1, source.width >> (mip - 1));
                            int prevH = Math.Max(1, source.height >> (mip - 1));
                            Texture mip0Source = allowSliced ? ((Texture)sliceRT ?? sliceCpuTex) : source;
                            Texture downSrc = (mip == 1) ? mip0Source : (Texture)prevMipRT;
                            bool downSrcIsSRGB = (mip == 1) && isSRGB;

                            currMipRT = RenderTexture.GetTemporary(CreateMipRTDescriptor(mipW, mipH, useFloat16Mip));
                            currMipRT.Create();

                            s_MipShader.SetTexture(mipKernel, s_PropMipSrcTex, downSrc);
                            s_MipShader.SetTexture(mipKernel, s_PropMipDstTex, currMipRT);
                            s_MipShader.SetInt(s_PropMipSrcWidth, prevW);
                            s_MipShader.SetInt(s_PropMipSrcHeight, prevH);
                            s_MipShader.SetInt(s_PropMipDstWidth, mipW);
                            s_MipShader.SetInt(s_PropMipDstHeight, mipH);
                            s_MipShader.SetInt(s_PropMipSrcLevel, 0);
                            s_MipShader.SetInt(s_PropMipIsSRGBSrc, downSrcIsSRGB ? 1 : 0);
                            s_MipShader.SetInt(s_PropMipIsAlphaWeighted, useAlphaWeight ? 1 : 0);
                            s_MipShader.SetInt(s_PropMipIsHdr, isHdr ? 1 : 0);
                            s_MipShader.Dispatch(mipKernel, (mipW + 7) >> 3, (mipH + 7) >> 3, 1);

                            if (prevMipRT != null)
                            {
                                RenderTexture.ReleaseTemporary(prevMipRT);
                            }
                            prevMipRT = currMipRT;
                            currMipRT = null;

                            if (mip == 1)
                            {
                                if (sliceRT != null)
                                {
                                    RenderTexture.ReleaseTemporary(sliceRT);
                                    sliceRT = null;
                                }
                                if (sliceCpuTex != null)
                                {
                                    UnityEngine.Object.DestroyImmediate(sliceCpuTex);
                                    sliceCpuTex = null;
                                }
                            }

                            encodeSrc = prevMipRT;
                            encodeSrcMip = 0;
                            // Normal downsampler outputs linear UNorm [0,1]; sRGB color downsampler keeps linear FP16 so encoder still converts to sRGB.
                            encodeIsSRGB = isSRGB && textureType != TextureType.Normal;
                        }

                        blockRT = RenderTexture.GetTemporary(CreateBlockRTDescriptor(blockCountX, blockCountY));
                        blockRT.Create();

                        bool sixLdr = false;
                        bool alphaFour = false;
                        bool weathered = !allowSliced && mip == 0 && TryDispatchOwnedWeatheredFour(source, blockRT, textureType, blockSize,
                            qualityTier, mode, useAlphaWeight);
                        if (!weathered && !(sixLdr = TryDispatchFiveLdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                            TryDispatchFiveHdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchSixLdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                            TryDispatchSixHdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchEightLdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                            TryDispatchEightHdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchTenLdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                            TryDispatchTenHdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchTwelveLdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                            TryDispatchTwelveHdr(encodeSrc, encodeSrcMip, blockRT, mipW, mipH,
                            blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight)) &&
                            CanSelectBlocks(source.graphicsFormat, textureType, useAlphaWeight, blockSize, qualityTier, mipW, mipH))
                            SelectBlocksImmediate(encodeSrc, encodeSrcMip, blockRT, mipW, mipH, blockSize, qualityTier, mode, refinementKernel);
                        else if (!weathered && !sixLdr && !(alphaFour = TryDispatchAlphaFour(encodeSrc, blockRT, mipW, mipH, encodeSrcMip,
                            blockCountX, blockCountY, textureType, useAlphaWeight, blockSize, qualityTier, mode)) &&
                            !TryDispatchGradientFour(shader, encodeSrc, blockRT, mipW, mipH, encodeSrcMip,
                            blockCountX, blockCountY, mode, qualityTier) &&
                            !TryDispatchHdrFourTiers(encodeSrc, blockRT, mipW, mipH, encodeSrcMip,
                            blockCountX, blockCountY, blockSize, qualityTier, mode))
                        {
                            int mipEncodeKernel = GetNormalAlignedKernel(shader, kernel, qualityTier, mipW, mipH);
                            if (CanGatherNormalFour(shader, encodeSrc, mipEncodeKernel, encodeSrcMip, out int gatherKernel))
                            {
                                mipEncodeKernel = gatherKernel;
                                shader.SetVector(s_NormalGatherInvSize, new Vector4(1f / mipW, 1f / mipH, 0f, 0f));
                            }
                            shader.SetTexture(mipEncodeKernel, s_PropSourceTex, encodeSrc);
                            shader.SetTexture(mipEncodeKernel, s_PropDestTex, blockRT);
                            SetCommonUniforms(shader, mipW, mipH, encodeSrcMip, blockCountX, blockCountY, mode, encodeIsSRGB, useAlphaWeight, qualityTier);

                            var groups = GetEncoderDispatchSize(blockCountX, blockCountY, blockSize, isHdr, qualityTier);
                            shader.Dispatch(mipEncodeKernel, groups.x, groups.y, groups.z);

                        }
                        if (!sixLdr && refinementKernel >= 0)
                            blockRT = RefineBlocks(refinementKernel, encodeSrc, blockRT, mipW, mipH, encodeSrcMip, mode);
                        if (!weathered && !alphaFour && SupportsAlphaEndpointFour(source.graphicsFormat, textureType,
                                useAlphaWeight, blockSize, qualityTier, mode, mipW, mipH))
                            blockRT = RefineAlphaEndpointFour(encodeSrc, blockRT, mipW, mipH, encodeSrcMip);
                        s_CopyShader.SetTexture(s_CopyKernel, s_PropSrcBlockTex, blockRT);
                        s_CopyShader.SetBuffer(s_CopyKernel, s_PropDestBuffer, buffer);
                        s_CopyShader.SetInt(s_PropBlockCountX, blockCountX);
                        s_CopyShader.SetInt(s_PropBlockCountY, blockCountY);
                        s_CopyShader.SetInt(s_PropBufferBlockOffset, blockOffset);
                        s_CopyShader.Dispatch(s_CopyKernel, (blockCountX + 7) >> 3, (blockCountY + 7) >> 3, 1);

                        RenderTexture.ReleaseTemporary(blockRT);
                        blockRT = null;

                        if (!generateMipmaps)
                        {
                            if (sliceRT != null)
                            {
                                RenderTexture.ReleaseTemporary(sliceRT);
                                sliceRT = null;
                            }
                            if (sliceCpuTex != null)
                            {
                                UnityEngine.Object.DestroyImmediate(sliceCpuTex);
                                sliceCpuTex = null;
                            }
                        }

                        blockOffset += blockCountX * blockCountY;
                    }

                    if (prevMipRT != null)
                    {
                        RenderTexture.ReleaseTemporary(prevMipRT);
                        prevMipRT = null;
                    }
                    if (sliceRT != null)
                    {
                        RenderTexture.ReleaseTemporary(sliceRT);
                        sliceRT = null;
                    }
                    if (sliceCpuTex != null)
                    {
                        UnityEngine.Object.DestroyImmediate(sliceCpuTex);
                        sliceCpuTex = null;
                    }
                }

                totalBytes = totalBlocks * k_BytesPerBlock;
                return buffer;
            }
            catch
            {
                ReturnBlockBuffer(buffer, bufferGeneration);
                throw;
            }
            finally
            {
                if (blockRT != null)
                    RenderTexture.ReleaseTemporary(blockRT);
                if (currMipRT != null)
                    RenderTexture.ReleaseTemporary(currMipRT);
                if (prevMipRT != null)
                    RenderTexture.ReleaseTemporary(prevMipRT);
                if (sliceRT != null)
                    RenderTexture.ReleaseTemporary(sliceRT);
                if (sliceCpuTex != null)
                    UnityEngine.Object.DestroyImmediate(sliceCpuTex);
            }
        }

        internal static ComputeBuffer DispatchToBuffer(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            bool generateMipmaps,
            out int mipCount,
            out int totalBytes,
            out uint bufferGeneration)
        {
            mipCount = 1;
            totalBytes = 0;
            bufferGeneration = s_BufferPoolGeneration;
            if (!IsSupported || !IsInputSupported(source))
                return null;

            EnsureSourceCreated(source);
            mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out bool willGenMips);
            return DispatchAllMipsToBuffer(source, textureType, blockSize, quality, mipCount, useAlphaWeight, willGenMips, out totalBytes, out bufferGeneration);
        }

        internal static Task<AstcRaw> ReadbackBufferToRawAsync(
            ComputeBuffer buffer,
            int totalBytes,
            uint bufferGeneration,
            CancellationToken cancellationToken)
        {
            if (buffer == null)
                return Task.FromResult<AstcRaw>(null);

            if (cancellationToken.IsCancellationRequested)
            {
                ReturnBlockBuffer(buffer, bufferGeneration);
                return Task.FromCanceled<AstcRaw>(cancellationToken);
            }

            var tcs = new TaskCompletionSource<AstcRaw>(TaskCreationOptions.RunContinuationsAsynchronously);
            CancellationTokenRegistration cancelReg = default;
            if (cancellationToken.CanBeCanceled)
            {
                cancelReg = cancellationToken.Register(() => tcs.TrySetCanceled(cancellationToken));
            }

            try
            {
                AsyncGPUReadback.Request(buffer, totalBytes, 0, request =>
                {
                    cancelReg.Dispose();
                    try
                    {
                        if (cancellationToken.IsCancellationRequested || tcs.Task.IsCanceled)
                        {
                            tcs.TrySetCanceled(cancellationToken);
                            return;
                        }

                        if (request.hasError)
                        {
                            Debug.LogError("GPU ASTC async readback failed.");
                            tcs.TrySetResult(null);
                            return;
                        }

                        NativeArray<byte> data = request.GetData<byte>();
                        int byteLen = data.Length;
                        IntPtr unmanaged = Marshal.AllocHGlobal(byteLen);
                        AstcRaw raw = null;
                        try
                        {
                            unsafe
                            {
                                UnsafeUtility.MemCpy((void*)unmanaged, NativeArrayUnsafeUtility.GetUnsafeReadOnlyPtr(data), byteLen);
                            }

                            // Ownership of the unmanaged block moves to AstcRaw from here on; never free it directly again.
                            raw = new AstcRaw(unmanaged, byteLen);
                            if (!tcs.TrySetResult(raw))
                            {
                                raw.Dispose();
                            }
                        }
                        catch (Exception ex)
                        {
                            if (raw != null)
                                raw.Dispose();
                            else
                                Marshal.FreeHGlobal(unmanaged);
                            tcs.TrySetException(ex);
                        }
                    }
                    finally
                    {
                        ReturnBlockBuffer(buffer, bufferGeneration);
                    }
                });
            }
            catch
            {
                cancelReg.Dispose();
                ReturnBlockBuffer(buffer, bufferGeneration);
                throw;
            }

            return tcs.Task;
        }

        internal static async Task<Texture2D> ReadbackBufferToTexture2DAsync(
            ComputeBuffer buffer,
            int totalBytes,
            uint bufferGeneration,
            int width,
            int height,
            int mipCount,
            GraphicsFormat astcFormat,
            string texName,
            bool makeNoLongerReadable,
            CancellationToken cancellationToken)
        {
            using AstcRaw raw = await ReadbackBufferToRawAsync(buffer, totalBytes, bufferGeneration, cancellationToken);
            if (raw == null)
                return null;

            cancellationToken.ThrowIfCancellationRequested();

            TextureCreationFlags flags = mipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var result = new Texture2D(width, height, astcFormat, mipCount, flags);
            try
            {
                result.name = texName;
                result.LoadRawTextureData(raw);
                result.Apply(false, makeNoLongerReadable);
                return result;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(result);
                throw;
            }
        }

        [StructLayout(LayoutKind.Sequential, Size = k_BytesPerBlock)]
        private struct AstcBlock128
        {
            public uint W0;
            public uint W1;
            public uint W2;
            public uint W3;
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
            if (IsWebGpuDevice)
                throw CreateWebGpuSyncNotSupportedException(nameof(CompressTextureSync));

            if (!IsSupported)
            {
                Debug.LogError("GPU ASTC compression is not supported on this device.");
                return null;
            }

            if (!IsInputSupported(source))
            {
                Debug.LogError("Input texture is null or not a valid 2D texture for GPU ASTC compression.");
                return null;
            }

            int mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out bool willGenMips);
            ComputeBuffer buffer = DispatchAllMipsToBuffer(source, textureType, blockSize, quality, mipCount, useAlphaWeight, willGenMips, out int totalBytes, out uint bufferGeneration);
            if (buffer == null)
                return null;

            try
            {
                // Avoid LOH managed array allocation when AsyncGPUReadback is available.
                if (SystemInfo.supportsAsyncGPUReadback)
                {
                    AsyncGPUReadbackRequest req = AsyncGPUReadback.Request(buffer, totalBytes, 0);
                    req.WaitForCompletion();
                    if (req.hasError)
                    {
                        Debug.LogError("GPU ASTC readback failed.");
                        return null;
                    }

                    NativeArray<byte> data = req.GetData<byte>();
                    int byteLen = data.Length;
                    IntPtr unmanaged = Marshal.AllocHGlobal(byteLen);
                    try
                    {
                        unsafe
                        {
                            UnsafeUtility.MemCpy((void*)unmanaged, NativeArrayUnsafeUtility.GetUnsafeReadOnlyPtr(data), byteLen);
                        }
                        return new AstcRaw(unmanaged, byteLen);
                    }
                    catch
                    {
                        Marshal.FreeHGlobal(unmanaged);
                        throw;
                    }
                }

                int totalBlocks = totalBytes / k_BytesPerBlock;
                var blocks = new AstcBlock128[totalBlocks];
                buffer.GetData(blocks, 0, 0, totalBlocks);

                IntPtr fallbackUnmanaged = Marshal.AllocHGlobal(totalBytes);
                try
                {
                    unsafe
                    {
                        fixed (AstcBlock128* srcPtr = blocks)
                        {
                            UnsafeUtility.MemCpy((void*)fallbackUnmanaged, srcPtr, totalBytes);
                        }
                    }
                    return new AstcRaw(fallbackUnmanaged, totalBytes);
                }
                catch
                {
                    Marshal.FreeHGlobal(fallbackUnmanaged);
                    throw;
                }
            }
            finally
            {
                ReturnBlockBuffer(buffer, bufferGeneration);
            }
        }

        internal static Task<AstcRaw> CompressTextureAsync(
            Texture source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken,
            bool generateMipmaps = false)
        {
            if (cancellationToken.IsCancellationRequested)
                return Task.FromCanceled<AstcRaw>(cancellationToken);

            if (!IsSupported)
            {
                Debug.LogError("GPU ASTC compression is not supported on this device.");
                return Task.FromResult<AstcRaw>(null);
            }

            if (!IsInputSupported(source))
            {
                Debug.LogError("Input texture is null or not a valid 2D texture for GPU ASTC compression.");
                return Task.FromResult<AstcRaw>(null);
            }

            if (!SystemInfo.supportsAsyncGPUReadback)
            {
                if (IsWebGpuDevice)
                {
                    Debug.LogError("WebGPU ASTC compression requires non-blocking AsyncGPUReadback support.");
                    return Task.FromResult<AstcRaw>(null);
                }

                return Task.FromResult(CompressTextureSync(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps));
            }

            ComputeBuffer buffer = DispatchToBuffer(
                source,
                textureType,
                blockSize,
                quality,
                includeMipmaps,
                useAlphaWeight,
                generateMipmaps,
                out _,
                out int totalBytes,
                out uint bufferGeneration);
            return ReadbackBufferToRawAsync(buffer, totalBytes, bufferGeneration, cancellationToken);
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

        internal static void Encode(
            CommandBuffer cmd,
            Texture source,
            Texture destination,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            int sourceMip,
            int destMip,
            int destX,
            int destY,
            bool useAlphaWeight,
            int sourceSlice = 0,
            int destSlice = 0,
            AstcGpuTimestamp timestamp = null,
            ComputeBuffer captureBlocks = null,
            AstcGlesMipTailTransfer glesTail = null,
            HdrArguments hdrArguments = null,
            bool callerOwnsCommand = false,
            bool generatedFourTrials = false,
            bool naturalGenerated = false,
            bool fuseHdrMip1 = false)
        {
            if (cmd == null)
                throw new ArgumentNullException(nameof(cmd));
            if (source == null)
                throw new ArgumentNullException(nameof(source));
            if (destination == null)
                throw new ArgumentNullException(nameof(destination));

            ValidateSliceIndex(source, sourceSlice, nameof(sourceSlice));
            ValidateSliceIndex(destination, destSlice, nameof(destSlice));

            if (!IsSupported)
                throw new NotSupportedException("GPU ASTC compression is not supported on this device.");

            if (IsWebGpuDevice)
                throw new NotSupportedException(
                    "Direct GPU CopyTexture from R32G32B32A32_UInt RenderTexture to compressed ASTC texture is forbidden by the W3C WebGPU specification. Use CompressToTextureAsync, CompressTextureAsync, or AstcCompressionQueue instead.");

            if ((SystemInfo.copyTextureSupport & CopyTextureSupport.RTToTexture) == 0)
                throw new NotSupportedException("GPU direct CopyTexture from RenderTexture to Texture is not supported on this device.");

            if (!IsSliceableInputSupported(source))
                throw new ArgumentException("Source texture is not a supported 2D, Texture2DArray, or Cubemap texture for GPU ASTC encoding.", nameof(source));

            EnsureSourceCreated(source);

            int slot = BlockSizeToSlot(blockSize);
            if (slot < 0 || !Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize));

            GraphicsFormat expectedFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out _);
            GraphicsFormat dstFormat = destination.graphicsFormat;
            if (dstFormat != expectedFormat)
            {
                throw new ArgumentException($"Destination texture format '{dstFormat}' does not match expected ASTC format '{expectedFormat}' for source format '{source.graphicsFormat}', textureType '{textureType}', and blockSize '{blockSize}'.", nameof(destination));
            }

            if (!IsSampleSupported(dstFormat))
                throw new NotSupportedException($"Destination ASTC format '{dstFormat}' is not natively supported by this GPU.");

            int srcMipCount = Math.Max(1, source.mipmapCount);
            if (sourceMip < 0 || sourceMip >= srcMipCount)
                throw new ArgumentOutOfRangeException(nameof(sourceMip), sourceMip, $"sourceMip must be in [0, {srcMipCount - 1}].");

            int dstMipCount = Math.Max(1, destination.mipmapCount);
            if (destMip < 0 || destMip >= dstMipCount)
                throw new ArgumentOutOfRangeException(nameof(destMip), destMip, $"destMip must be in [0, {dstMipCount - 1}].");

            int mipW = Math.Max(1, source.width >> sourceMip);
            int mipH = Math.Max(1, source.height >> sourceMip);
            int blockCountX = (mipW + (int)bx - 1) / (int)bx;
            int blockCountY = (mipH + (int)by - 1) / (int)by;
            if (captureBlocks != null)
            {
                if (captureBlocks.stride != 16 || captureBlocks.count < blockCountX * blockCountY)
                    throw new ArgumentException("Capture buffer must hold one 16-byte element per encoded block.", nameof(captureBlocks));
                if (!EnsureCopyShaderLoaded())
                    throw new InvalidOperationException("Could not load the ASTC capture copy shader.");
            }

            int dstMipW = Math.Max(1, destination.width >> destMip);
            int dstMipH = Math.Max(1, destination.height >> destMip);
            bool canCopyTail = destX == 0 && destY == 0 && mipW == dstMipW && mipH == dstMipH &&
                (CanCopyAndroidMipTail(dstMipW, dstMipH, blockSize) || (glesTail != null && glesTail.IncludesMip(destMip)));
            bool allowPartialExtent = !RequiresAlignedDirectCopy || canCopyTail;
            int alignedDstW = allowPartialExtent ? ((dstMipW + (int)bx - 1) / (int)bx) * (int)bx : dstMipW;
            int alignedDstH = allowPartialExtent ? ((dstMipH + (int)by - 1) / (int)by) * (int)by : dstMipH;

            if (destX < 0 || (destX % (int)bx) != 0 || destX + blockCountX * (int)bx > alignedDstW)
                throw new ArgumentOutOfRangeException(nameof(destX), destX, $"destX must be a non-negative multiple of {bx} and fit within destination mip width {dstMipW}.");

            if (destY < 0 || (destY % (int)by) != 0 || destY + blockCountY * (int)by > alignedDstH)
                throw new ArgumentOutOfRangeException(nameof(destY), destY, $"destY must be a non-negative multiple of {by} and fit within destination mip height {dstMipH}.");

            uint mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSRGB, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgs(blockSize, quality, isHdr, out string stripError))
                throw new NotSupportedException(stripError);

            uint qualityTier = MapQualityTier(quality);
            if (!TryGetEncoderShader(slot, isHdr, qualityTier, out ComputeShader shader, out int kernel,
                    useLdrFour: UseLdrFour(source.graphicsFormat, textureType, useAlphaWeight, blockSize),
                    useNormalFour: UseNormalFour(source.graphicsFormat, textureType, blockSize), isSrgb: isSRGB))
                throw new InvalidOperationException($"Failed to load GPU ASTC encoder shader for block size {blockSize} (HDR={isHdr}).");

            int refinementKernel = GetRefinementKernel(blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            // Temp RT lifetime is owned by the CommandBuffer, so it stays valid however late the buffer executes.
            kernel = GetNormalAlignedKernel(shader, kernel, qualityTier, mipW, mipH);
            if (s_NormalMipZeroThoroughAlignedKernel >= 0 && qualityTier == 2u &&
                sourceMip == 0 && mipW == 1024 && mipH == 1024 && shader == s_SpecializedFourShaders[1] &&
                kernel == s_MobileNormalAlignedKernels[2])
                kernel = s_NormalMipZeroThoroughAlignedKernel;
            if (CanGatherNormalFour(shader, source, kernel, sourceMip, out int gatherKernel))
            {
                kernel = gatherKernel;
                cmd.SetComputeVectorParam(shader, s_NormalGatherInvSize, new Vector4(1f / mipW, 1f / mipH, 0f, 0f));
            }
            var tempRT = new RenderTargetIdentifier(s_PropTempBlocksRT);
            cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(blockCountX, blockCountY), FilterMode.Point);

            bool needsSliceExtract = source.dimension != TextureDimension.Tex2D;
            bool legacyBound = needsSliceExtract;
            if (needsSliceExtract)
            {
                var sliceDesc = new RenderTextureDescriptor(mipW, mipH, source.graphicsFormat, 0)
                {
                    enableRandomWrite = false,
                    useMipMap = false,
                    autoGenerateMips = false,
                    msaaSamples = 1,
                };
                var tempSliceRT = new RenderTargetIdentifier(s_PropTempSliceRT);
                cmd.GetTemporaryRT(s_PropTempSliceRT, sliceDesc, FilterMode.Point);
                cmd.CopyTexture(source, sourceSlice, sourceMip, 0, 0, mipW, mipH, tempSliceRT, 0, 0, 0, 0);
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, tempSliceRT);
                SetCommonUniforms(cmd, shader, mipW, mipH, 0, blockCountX, blockCountY, mode, isSRGB, useAlphaWeight, qualityTier);
            }

            void BindLegacyShaderIfNeeded()
            {
                if (legacyBound)
                    return;
                legacyBound = true;
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
                SetCommonUniforms(cmd, shader, mipW, mipH, sourceMip, blockCountX, blockCountY, mode, isSRGB, useAlphaWeight, qualityTier);
            }

            RenderTargetIdentifier refineSource = needsSliceExtract ? new RenderTargetIdentifier(s_PropTempSliceRT) : new RenderTargetIdentifier(source);
            bool fullMip = destX == 0 && destY == 0 && mipW == dstMipW && mipH == dstMipH;
            bool sixLdr = false;
            bool alphaFour = false;
            if (hdrArguments?.Weathered == true && fullMip && sourceMip == 0)
                RecordOrmWeatheredFour(cmd, refineSource, tempRT, mipW, mipH, blockCountX, blockCountY,
                    qualityTier, timestamp, hdrArguments);
            else if (TryRecordFiveLdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, isSRGB, useAlphaWeight, timestamp) ||
                TryRecordFiveHdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight, timestamp) ||
                TryRecordSixLdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, isSRGB, useAlphaWeight, timestamp) ||
                TryRecordSixHdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight, timestamp) ||
                TryRecordEightLdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, isSRGB, useAlphaWeight, timestamp) ||
                TryRecordEightHdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight, timestamp) ||
                TryRecordTenLdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, isSRGB, useAlphaWeight, timestamp) ||
                TryRecordTenHdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight, timestamp) ||
                TryRecordTwelveLdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, isSRGB, useAlphaWeight, timestamp) ||
                TryRecordTwelveHdr(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, mipW, mipH,
                blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight, timestamp))
            {
                sixLdr = true;
            }
            else if (destination is Texture2D && CanSelectBlocks(source.graphicsFormat, textureType, useAlphaWeight, blockSize, qualityTier, mipW, mipH))
            {
                BindLegacyShaderIfNeeded();
                bool useScratchDecode = glesTail != null && glesTail.IncludesMip(destMip);
                Texture selectTarget = useScratchDecode ? GetSelectionScratch(blockSize, blockCountX, blockCountY) : destination;
                int selectMip = useScratchDecode ? 0 : destMip;
                int selectX = useScratchDecode ? 0 : destX;
                int selectY = useScratchDecode ? 0 : destY;
                RecordBlockSelection(cmd, refineSource, needsSliceExtract ? 0 : sourceMip, tempRT, selectTarget, selectMip, selectX, selectY,
                    mipW, mipH, blockCountX, blockCountY, blockSize, qualityTier, mode, refinementKernel, timestamp);
            }
            else
            {
                BindLegacyShaderIfNeeded();
                if (!TryRecordOrmFour(cmd, refineSource, source.graphicsFormat, tempRT, mipW, mipH,
                    needsSliceExtract ? 0 : sourceMip, blockCountX, blockCountY, textureType, useAlphaWeight,
                    blockSize, qualityTier, mode, timestamp) &&
                    !(alphaFour = TryRecordAlphaFour(cmd, refineSource, source.graphicsFormat, tempRT, mipW, mipH,
                    needsSliceExtract ? 0 : sourceMip, blockCountX, blockCountY, textureType, useAlphaWeight,
                    blockSize, qualityTier, mode, fullMip && sourceMip == 0, timestamp, hdrArguments, generatedFourTrials, naturalGenerated,
                        callerOwnsCommand && source is Texture2D && destination is Texture2D)) &&
                    !(fullMip && TryRecordGradientFour(cmd, shader, kernel, refineSource, source.graphicsFormat, tempRT, mipW, mipH,
                    sourceMip, blockCountX, blockCountY, mode, qualityTier, timestamp, hdrArguments)) &&
                    !(callerOwnsCommand && hdrArguments == null && fullMip && !needsSliceExtract &&
                        destination is Texture2D && textureType == TextureType.Default && !useAlphaWeight &&
                        TryRecordCommandLocalHdr(cmd, refineSource, source.graphicsFormat, tempRT,
                            mipW, mipH, sourceMip, blockCountX, blockCountY, blockSize, qualityTier, mode, timestamp)) &&
                    !TryRecordHdrFourTiers(cmd, refineSource, source.graphicsFormat, tempRT, mipW, mipH,
                    needsSliceExtract ? 0 : sourceMip, blockCountX, blockCountY, blockSize, qualityTier, mode, timestamp, hdrArguments,
                    fuseMip1: fuseHdrMip1))
                {
                    cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, tempRT);

                    var groups = GetEncoderDispatchSize(blockCountX, blockCountY, blockSize, isHdr, qualityTier);
                    timestamp?.RecordStart(cmd);
                    cmd.DispatchCompute(shader, kernel, groups.x, groups.y, groups.z);
                }
            }
            bool refineEndpoint = !alphaFour && hdrArguments?.Weathered != true &&
                SupportsAlphaEndpointFour(source.graphicsFormat, textureType, useAlphaWeight, blockSize,
                    qualityTier, mode, mipW, mipH);
            CopyEncodedMip(cmd, sixLdr ? -1 : refinementKernel, refineSource, tempRT, mipW, mipH, needsSliceExtract ? 0 : sourceMip,
                blockCountX, blockCountY, mode, destination, destSlice, destMip, destX, destY, timestamp, captureBlocks,
                glesTail, refineEndpoint: refineEndpoint);
            cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
            if (needsSliceExtract)
            {
                cmd.ReleaseTemporaryRT(s_PropTempSliceRT);
            }
        }

        internal static Cubemap CompressCubemap(
            Cubemap source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight)
        {
            if (IsWebGpuDevice)
                throw CreateWebGpuSyncNotSupportedException(nameof(CompressCubemap));

            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Cube)
            {
                Debug.LogError("GPU ASTC Cubemap compression requires a valid Cubemap and GPU compute support.");
                return null;
            }

            GraphicsFormat astcFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            int mipCount = includeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            if (!CanUseDirectCopy(source.width, source.height, mipCount, blockSize, astcFormat))
            {
                Debug.LogError($"GPU direct ASTC Cubemap compression requires hardware ASTC support and block-aligned dimensions for '{astcFormat}'.");
                return null;
            }

#if UNITY_2022_1_OR_NEWER
            TextureCreationFlags flags = TextureCreationFlags.DontInitializePixels | TextureCreationFlags.DontUploadUponCreate;
#else
            TextureCreationFlags flags = TextureCreationFlags.None;
#endif
            if (mipCount > 1)
                flags |= TextureCreationFlags.MipChain;

            var dst = new Cubemap(source.width, astcFormat, flags, mipCount);
            var cmd = new CommandBuffer { name = "AstcGpuCompressCubemap" };
            try
            {
                dst.name = source.name;
                for (int face = 0; face < 6; face++)
                {
                    for (int mip = 0; mip < mipCount; mip++)
                    {
                        Encode(cmd, source, dst, textureType, blockSize, quality, mip, mip, 0, 0, useAlphaWeight, face, face);
                    }
                }
                Graphics.ExecuteCommandBuffer(cmd);
                return dst;
            }
            catch (Exception ex)
            {
                Debug.LogError($"GPU ASTC Cubemap compression failed: {ex.Message}");
                UnityEngine.Object.DestroyImmediate(dst);
                return null;
            }
            finally
            {
                cmd.Release();
            }
        }

        internal static Texture2DArray CompressTexture2DArray(
            Texture2DArray source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight)
        {
            if (IsWebGpuDevice)
                throw CreateWebGpuSyncNotSupportedException(nameof(CompressTexture2DArray));

            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Tex2DArray)
            {
                Debug.LogError("GPU ASTC Texture2DArray compression requires a valid Texture2DArray and GPU compute support.");
                return null;
            }

            GraphicsFormat astcFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;
            int mipCount = includeMipmaps ? Math.Max(1, source.mipmapCount) : 1;
            if (!CanUseDirectCopy(source.width, source.height, mipCount, blockSize, astcFormat))
            {
                Debug.LogError($"GPU direct ASTC Texture2DArray compression requires hardware ASTC support and block-aligned dimensions for '{astcFormat}'.");
                return null;
            }

#if UNITY_2022_1_OR_NEWER
            TextureCreationFlags flags = TextureCreationFlags.DontInitializePixels | TextureCreationFlags.DontUploadUponCreate;
#else
            TextureCreationFlags flags = TextureCreationFlags.None;
#endif
            if (mipCount > 1)
            {
                flags |= TextureCreationFlags.MipChain;
#if UNITY_2022_2_OR_NEWER
                flags |= TextureCreationFlags.IgnoreMipmapLimit;
#endif
            }

            int depth = source.depth;
            var dst = new Texture2DArray(source.width, source.height, depth, astcFormat, flags, mipCount);
            var cmd = new CommandBuffer { name = "AstcGpuCompressTexture2DArray" };
            try
            {
                dst.name = source.name;
                for (int slice = 0; slice < depth; slice++)
                {
                    for (int mip = 0; mip < mipCount; mip++)
                    {
                        Encode(cmd, source, dst, textureType, blockSize, quality, mip, mip, 0, 0, useAlphaWeight, slice, slice);
                    }
                }
                Graphics.ExecuteCommandBuffer(cmd);
                return dst;
            }
            catch (Exception ex)
            {
                Debug.LogError($"GPU ASTC Texture2DArray compression failed: {ex.Message}");
                UnityEngine.Object.DestroyImmediate(dst);
                return null;
            }
            finally
            {
                cmd.Release();
            }
        }

        internal static unsafe void UploadSliceMipsFromRaw(
            AstcRaw raw,
            int width,
            int height,
            int mipCount,
            int sliceCount,
            BlockSize blockSize,
            Action<NativeArray<byte>, int, int> setMipData)
        {
            raw.ThrowIfDisposed();
            if (!Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize));

            byte* basePtr = (byte*)raw.Data;
            int byteOffset = 0;
            for (int slice = 0; slice < sliceCount; slice++)
            {
                for (int mip = 0; mip < mipCount; mip++)
                {
                    int mipW = Math.Max(1, width >> mip);
                    int mipH = Math.Max(1, height >> mip);
                    int mipBlocks = ((mipW + (int)bx - 1) / (int)bx) * ((mipH + (int)by - 1) / (int)by);
                    int mipBytes = mipBlocks * k_BytesPerBlock;
                    if (byteOffset + mipBytes > raw.Length)
                        throw new InvalidOperationException("Encoded ASTC payload is smaller than expected for slice/mip chain.");

                    NativeArray<byte> view = NativeArrayUnsafeUtility.ConvertExistingDataToNativeArray<byte>(
                        basePtr + byteOffset, mipBytes, Allocator.None);
#if ENABLE_UNITY_COLLECTIONS_CHECKS
                    AtomicSafetyHandle safety = AtomicSafetyHandle.Create();
                    NativeArrayUnsafeUtility.SetAtomicSafetyHandle(ref view, safety);
                    try
                    {
                        setMipData(view, slice, mip);
                    }
                    finally
                    {
                        AtomicSafetyHandle.Release(safety);
                    }
#else
                    setMipData(view, slice, mip);
#endif
                    byteOffset += mipBytes;
                }
            }
        }

        internal static Task<AstcRaw> CompressCubemapRawAsync(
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
                return Task.FromCanceled<AstcRaw>(cancellationToken);

            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Cube)
            {
                Debug.LogError("GPU ASTC Cubemap compression requires a valid Cubemap and GPU compute support.");
                return Task.FromResult<AstcRaw>(null);
            }

            if (!SystemInfo.supportsAsyncGPUReadback)
            {
                Debug.LogError("GPU async ASTC Cubemap buffer compression requires AsyncGPUReadback support.");
                return Task.FromResult<AstcRaw>(null);
            }

            int mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out bool willGenMips);
            ComputeBuffer buffer = DispatchSlicesToBuffer(
                source,
                sliceCount: 6,
                textureType,
                blockSize,
                quality,
                mipCount,
                useAlphaWeight,
                willGenMips,
                out int totalBytes,
                out uint bufferGeneration);
            return ReadbackBufferToRawAsync(buffer, totalBytes, bufferGeneration, cancellationToken);
        }

        internal static async Task<Cubemap> CompressCubemapAsync(
            Cubemap source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken = default,
            bool generateMipmaps = false,
            bool makeNoLongerReadable = true)
        {
            if (cancellationToken.IsCancellationRequested)
                throw new OperationCanceledException(cancellationToken);

            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Cube)
            {
                Debug.LogError("GPU ASTC Cubemap compression requires a valid Cubemap and GPU compute support.");
                return null;
            }

            GraphicsFormat astcFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"ASTC Cubemap format '{astcFormat}' is not supported on this device.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            int mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out bool willGenMips);
            string texName = source.name;

            if (!IsWebGpuDevice && !willGenMips && makeNoLongerReadable &&
                CanUseDirectCopy(width, height, mipCount, blockSize, astcFormat))
            {
                return CompressCubemap(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight);
            }

            using AstcRaw raw = await CompressCubemapRawAsync(
                source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps);
            if (raw == null)
                return null;

            cancellationToken.ThrowIfCancellationRequested();

            TextureCreationFlags flags = mipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Cubemap(width, astcFormat, flags, mipCount);
            try
            {
                dst.name = texName;
                UploadSliceMipsFromRaw(raw, width, height, mipCount, sliceCount: 6, blockSize,
                    (view, face, mip) => dst.SetPixelData(view, mip, (CubemapFace)face));
                dst.Apply(false, makeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        internal static Task<AstcRaw> CompressTexture2DArrayRawAsync(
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
                return Task.FromCanceled<AstcRaw>(cancellationToken);

            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Tex2DArray || source.depth <= 0)
            {
                Debug.LogError("GPU ASTC Texture2DArray compression requires a valid Texture2DArray and GPU compute support.");
                return Task.FromResult<AstcRaw>(null);
            }

            if (!SystemInfo.supportsAsyncGPUReadback)
            {
                Debug.LogError("GPU async ASTC Texture2DArray buffer compression requires AsyncGPUReadback support.");
                return Task.FromResult<AstcRaw>(null);
            }

            int mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out bool willGenMips);
            ComputeBuffer buffer = DispatchSlicesToBuffer(
                source,
                sliceCount: source.depth,
                textureType,
                blockSize,
                quality,
                mipCount,
                useAlphaWeight,
                willGenMips,
                out int totalBytes,
                out uint bufferGeneration);
            return ReadbackBufferToRawAsync(buffer, totalBytes, bufferGeneration, cancellationToken);
        }

        internal static async Task<Texture2DArray> CompressTexture2DArrayAsync(
            Texture2DArray source,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            bool includeMipmaps,
            bool useAlphaWeight,
            CancellationToken cancellationToken = default,
            bool generateMipmaps = false,
            bool makeNoLongerReadable = true)
        {
            if (cancellationToken.IsCancellationRequested)
                throw new OperationCanceledException(cancellationToken);

            if (!IsSupported || !IsSliceableInputSupported(source) || source.dimension != TextureDimension.Tex2DArray || source.depth <= 0)
            {
                Debug.LogError("GPU ASTC Texture2DArray compression requires a valid Texture2DArray and GPU compute support.");
                return null;
            }

            GraphicsFormat astcFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"ASTC Texture2DArray format '{astcFormat}' is not supported on this device.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            int depth = source.depth;
            int mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out bool willGenMips);
            string texName = source.name;

            if (!IsWebGpuDevice && !willGenMips && makeNoLongerReadable &&
                CanUseDirectCopy(width, height, mipCount, blockSize, astcFormat))
            {
                return CompressTexture2DArray(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight);
            }

            using AstcRaw raw = await CompressTexture2DArrayRawAsync(
                source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps);
            if (raw == null)
                return null;

            cancellationToken.ThrowIfCancellationRequested();

            TextureCreationFlags flags = mipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            var dst = new Texture2DArray(width, height, depth, astcFormat, flags, mipCount);
            try
            {
                dst.name = texName;
                UploadSliceMipsFromRaw(raw, width, height, mipCount, sliceCount: depth, blockSize,
                    (view, slice, mip) => dst.SetPixelData(view, mip, slice));
                dst.Apply(false, makeNoLongerReadable);
                return dst;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(dst);
                throw;
            }
        }

        internal static void RecordDirectCompressToTexture(
            CommandBuffer cmd,
            Texture source,
            Texture2D dst,
            TextureType textureType,
            BlockSize blockSize,
            CompressQuality quality,
            int mipCount,
            bool useAlphaWeight,
            bool willGenMips,
            AstcGlesMipTailTransfer glesTail = null,
            HdrArguments hdrArguments = null,
            HdrArguments mediumAtlas = null)
        {
            EnsureSourceCreated(source);
            if (!willGenMips)
            {
                bool reuseHdrQueue = hdrArguments != null && textureType != TextureType.Normal &&
                    IsFloatingPointFormat(source.graphicsFormat) && MapQualityTier(quality) <= 1u;
                for (int mip = 0; mip < mipCount; mip++)
                {
                    Encode(cmd, source, dst, textureType, blockSize, quality, mip, mip, 0, 0, useAlphaWeight,
                        glesTail: glesTail, hdrArguments: mip == 0 || reuseHdrQueue ? hdrArguments : null);
                }
                glesTail?.RecordUpload(cmd);
                return;
            }

            int slot = BlockSizeToSlot(blockSize);
            if (slot < 0 || !Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize));

            uint mode = ResolveShaderMode(source.graphicsFormat, textureType, out bool isSRGB, out bool isHdr);
            uint qualityTier = MapQualityTier(quality);
            if (!TryGetEncoderShader(slot, isHdr, qualityTier, out ComputeShader shader, out int kernel,
                    useLdrFour: UseLdrFour(source.graphicsFormat, textureType, useAlphaWeight, blockSize),
                    useNormalFour: UseNormalFour(source.graphicsFormat, textureType, blockSize), isSrgb: isSRGB))
                throw new InvalidOperationException($"Failed to load GPU ASTC encoder shader for block size {blockSize} (HDR={isHdr}).");
            bool useFloat16Mip = (isHdr || isSRGB) && textureType != TextureType.Normal;
            int mipKernel = textureType == TextureType.Normal ? s_MipKernelNormal : s_MipKernelColor;

            int terminalStart = GetNormalTerminalStart(source, textureType, blockSize, qualityTier,
                mipCount, glesTail, shader);
            if (terminalStart < mipCount && !useAlphaWeight && source.width == 1024 && mipCount == 11 &&
                s_MipKernelNormal2x2 >= 0 &&
                TryRecordNormalFusedLoads(cmd, source, dst, terminalStart, glesTail, shader, kernel, mode, qualityTier))
                return;

            if (TryRecordFiveHdrFullMipGles(cmd, source, dst, blockSize, qualityTier, mode, useAlphaWeight, mipCount, glesTail) ||
                TryRecordSixHdrFullMipGles(cmd, source, dst, blockSize, qualityTier, mode, useAlphaWeight, mipCount, glesTail) ||
                TryRecordTenHdrFullMipGles(cmd, source, dst, blockSize, qualityTier, mode, useAlphaWeight, mipCount, glesTail) ||
                TryRecordTwelveHdrFullMipGles(cmd, source, dst, blockSize, qualityTier, mode, useAlphaWeight, mipCount, glesTail))
                return;

            // Mip 0: encode directly from source
            int refinementKernel = GetRefinementKernel(blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            bool generatedFourTrials = CanUseGeneratedFourTrials(source, mipCount, glesTail, hdrArguments,
                qualityTier, mode, textureType, blockSize, useAlphaWeight);
            bool naturalGenerated = !useAlphaWeight && glesTail != null && mipCount == 11 &&
                HasGeneratedMediumBuffers(hdrArguments) && blockSize == AstcEnumValues.Block4x4 &&
                CanRecordNaturalGenerated(source, textureType, qualityTier);
            bool fuseHdrMip1 = qualityTier == 0u && hdrArguments != null &&
                CanRecordUnifiedHdrMipAtlas(source, textureType, blockSize, qualityTier, mode, useAlphaWeight, mipCount, glesTail) &&
                CanFuseHdrFastMip1();
            if (fuseHdrMip1)
            {
                cmd.GetTemporaryRT(s_HdrJoinedMip2, CreateMipRTDescriptor(256, 256, true), FilterMode.Point);
                cmd.GetTemporaryRT(s_HdrJoinedBlocks, CreateBlockRTDescriptor(128, 255), FilterMode.Point);
            }
            s_HdrJoinedFusedMip1 = false;
            Encode(cmd, source, dst, textureType, blockSize, quality, 0, 0, 0, 0, useAlphaWeight,
                glesTail: glesTail, hdrArguments: hdrArguments, generatedFourTrials: generatedFourTrials, naturalGenerated: naturalGenerated,
                fuseHdrMip1: fuseHdrMip1);
            bool fusedHdrMip1Recorded = s_HdrJoinedFusedMip1;
            if (fuseHdrMip1 && !fusedHdrMip1Recorded)
            {
                cmd.ReleaseTemporaryRT(s_HdrJoinedBlocks);
                cmd.ReleaseTemporaryRT(s_HdrJoinedMip2);
            }
            if (generatedFourTrials)
            {
                var counter = new RenderTargetIdentifier(s_AlphaFourCounter);
                RecordGeneratedRoutePreparation(cmd, hdrArguments.AlphaThoroughRoutes, counter);
                cmd.ReleaseTemporaryRT(s_AlphaFourCounter);
            }

            if (TryRecordUnifiedLdrMipAtlas(cmd, source, dst, textureType, blockSize, qualityTier, mode,
                useAlphaWeight, mipCount, glesTail))
                return;

            if (TryRecordUnifiedHdrMipAtlas(cmd, source, dst, textureType, blockSize, qualityTier, mode,
                useAlphaWeight, mipCount, glesTail, skipMip1: fusedHdrMip1Recorded))
                return;

            if (CanRecordLdrMipAtlas(source, textureType, blockSize, qualityTier, mode, useAlphaWeight, mipCount, glesTail))
            {
                RecordLdrMipAtlas(cmd, source, dst, glesTail);
                return;
            }

            if (TryRecordLinearFastMipAtlas(cmd, source, dst, blockSize, qualityTier, mode, textureType,
                useAlphaWeight, mipCount, glesTail))
                return;

            bool selectiveMedium = isHdr && qualityTier == 1u && hdrArguments?.SelectiveWork != null;
            bool batchMipPair = CanBatchHdrMipPair(source, textureType, blockSize, qualityTier, mipCount, useAlphaWeight, selectiveMedium);
            bool useFixedNormalMip = s_MipKernelNormal2x2 >= 0 && !isSRGB && !isHdr &&
                qualityTier == 0u && mipCount >= 3 &&
                UseNormalFour(source.graphicsFormat, textureType, blockSize);
            int prevMipId = 0;
            var tempBlocksRT = new RenderTargetIdentifier(s_PropTempBlocksRT);

            bool hdrTerminal = hdrArguments != null && CanRecordHdrTerminal(source, textureType, blockSize,
                qualityTier, mode, mipCount, useAlphaWeight, batchMipPair, glesTail);
            if (hdrTerminal)
                terminalStart = k_HdrTerminalFirstMip;
            int firstGeneratedMip = 1;
            if (CanRecordFastMipAtlas(source, mipCount, qualityTier, mode, batchMipPair, hdrArguments))
            {
                prevMipId = RecordFastMipAtlas(cmd, source, dst, hdrArguments, mode);
                if (TryRecordHdrFastSuffix(cmd, prevMipId, dst, glesTail, mode))
                {
                    cmd.ReleaseTemporaryRT(prevMipId);
                    return;
                }
                firstGeneratedMip = 5;
            }
            else if (mediumAtlas != null)
            {
                prevMipId = RecordMediumAtlas(cmd, source, dst, mediumAtlas, mode);
                if (TryRecordHdrMediumSuffix(cmd, prevMipId, dst, glesTail, mode))
                {
                    cmd.ReleaseTemporaryRT(prevMipId);
                    return;
                }
                firstGeneratedMip = 5;
            }
            if (TryRecordFiveLdrMipAtlas(cmd, source, dst, textureType, blockSize, mode,
                isSRGB && textureType != TextureType.Normal, useAlphaWeight, mipCount, glesTail) ||
                TryRecordFiveHdrMipAtlas(cmd, source, dst, blockSize, mode, useAlphaWeight, mipCount, glesTail) ||
                TryRecordSixLdrMipAtlas(cmd, source, dst, textureType, blockSize, mode,
                isSRGB && textureType != TextureType.Normal, useAlphaWeight, mipCount, glesTail) ||
                TryRecordSixHdrMipAtlas(cmd, source, dst, blockSize, mode, useAlphaWeight, mipCount, glesTail) ||
                TryRecordEightLdrMipAtlas(cmd, source, dst, textureType, blockSize, mode,
                isSRGB && textureType != TextureType.Normal, useAlphaWeight, mipCount, glesTail) ||
                TryRecordEightHdrMipAtlas(cmd, source, dst, blockSize, mode, useAlphaWeight, mipCount, glesTail) ||
                TryRecordTenLdrMipAtlas(cmd, source, dst, textureType, blockSize, mode,
                isSRGB && textureType != TextureType.Normal, useAlphaWeight, mipCount, glesTail) ||
                TryRecordTenHdrMipAtlas(cmd, source, dst, blockSize, mode, useAlphaWeight, mipCount, glesTail) ||
                TryRecordTwelveLdrMipAtlas(cmd, source, dst, textureType, blockSize, mode,
                isSRGB && textureType != TextureType.Normal, useAlphaWeight, mipCount, glesTail) ||
                TryRecordTwelveHdrMipAtlas(cmd, source, dst, blockSize, mode, useAlphaWeight, mipCount, glesTail))
            {
                glesTail?.RecordUpload(cmd);
                return;
            }
            for (int mip = firstGeneratedMip; mip < terminalStart; mip++)
            {
                int prevW = Math.Max(1, source.width >> (mip - 1));
                int prevH = Math.Max(1, source.height >> (mip - 1));
                int mipW = Math.Max(1, source.width >> mip);
                int mipH = Math.Max(1, source.height >> mip);
                int blockCountX = (mipW + (int)bx - 1) / (int)bx;
                int blockCountY = (mipH + (int)by - 1) / (int)by;

                int currMipId = (mip & 1) == 1 ? s_PropTempMipA : s_PropTempMipB;
                var currMipRT = new RenderTargetIdentifier(currMipId);
                var currMipDescriptor = CreateMipRTDescriptor(mipW, mipH, useFloat16Mip);
                if (!batchMipPair || mip != 2)
                    cmd.GetTemporaryRT(currMipId, currMipDescriptor, FilterMode.Point);
                if (batchMipPair && mip == 1)
                {
                    cmd.GetTemporaryRT(s_PropTempMipB, CreateMipRTDescriptor(mipW / 2, mipH / 2, true), FilterMode.Point);
                    cmd.SetComputeTextureParam(s_HdrMipPairShader, s_HdrMipPairKernel, s_PropMipSrcTex, source);
                    cmd.SetComputeTextureParam(s_HdrMipPairShader, s_HdrMipPairKernel, s_PropMipDstTex, currMipRT);
                    cmd.SetComputeTextureParam(s_HdrMipPairShader, s_HdrMipPairKernel, s_PropMipSecondDstTex,
                        new RenderTargetIdentifier(s_PropTempMipB));
                    cmd.DispatchCompute(s_HdrMipPairShader, s_HdrMipPairKernel, mipW / 8, mipH / 8, 1);
                }
                else if (!batchMipPair || mip != 2)
                {
                    int downsampleKernel = useFixedNormalMip && mip <= 2 && ((prevW | prevH) & 1) == 0 &&
                        prevW >= 2 && prevH >= 2 ? s_MipKernelNormal2x2 : mipKernel;
                    if (mip == 1)
                        cmd.SetComputeTextureParam(s_MipShader, downsampleKernel, s_PropMipSrcTex, source);
                    else
                        cmd.SetComputeTextureParam(s_MipShader, downsampleKernel, s_PropMipSrcTex, new RenderTargetIdentifier(prevMipId));

                    cmd.SetComputeTextureParam(s_MipShader, downsampleKernel, s_PropMipDstTex, currMipRT);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipSrcWidth, prevW);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipSrcHeight, prevH);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipDstWidth, mipW);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipDstHeight, mipH);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipSrcLevel, 0);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipIsSRGBSrc, (mip == 1 && isSRGB) ? 1 : 0);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipIsAlphaWeighted, useAlphaWeight ? 1 : 0);
                    cmd.SetComputeIntParam(s_MipShader, s_PropMipIsHdr, isHdr ? 1 : 0);
                    cmd.DispatchCompute(s_MipShader, downsampleKernel, (mipW + 7) >> 3, (mipH + 7) >> 3, 1);
                }

                if (prevMipId != 0)
                {
                    cmd.ReleaseTemporaryRT(prevMipId);
                }

                bool encodeIsSRGB = isSRGB && textureType != TextureType.Normal;
                cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(blockCountX, blockCountY), FilterMode.Point);
                bool mipSixLdr = TryRecordFiveLdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                    TryRecordFiveHdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                    TryRecordSixLdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                    TryRecordSixHdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                    TryRecordEightLdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                    TryRecordEightHdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                    TryRecordTenLdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                    TryRecordTenHdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight) ||
                    TryRecordTwelveLdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, encodeIsSRGB, useAlphaWeight) ||
                    TryRecordTwelveHdr(cmd, currMipRT, 0, tempBlocksRT, mipW, mipH,
                    blockCountX, blockCountY, blockSize, qualityTier, mode, useAlphaWeight);
                if (!mipSixLdr && CanSelectBlocks(source.graphicsFormat, textureType, useAlphaWeight, blockSize, qualityTier, mipW, mipH))
                {
                    bool useScratchDecode = glesTail != null && glesTail.IncludesMip(mip);
                    Texture selectTarget = useScratchDecode ? GetSelectionScratch(blockSize, blockCountX, blockCountY) : dst;
                    int selectMip = useScratchDecode ? 0 : mip;
                    RecordBlockSelection(cmd, currMipRT, 0, tempBlocksRT, selectTarget, selectMip, 0, 0, mipW, mipH,
                        blockCountX, blockCountY, blockSize, qualityTier, mode, refinementKernel);
                }
                else if (!mipSixLdr && !TryRecordOrmFour(cmd, currMipRT, source.graphicsFormat, tempBlocksRT, mipW, mipH,
                    0, blockCountX, blockCountY, textureType, useAlphaWeight, blockSize, qualityTier, mode) &&
                    !TryRecordHdrFourTiers(cmd, currMipRT, currMipDescriptor.graphicsFormat, tempBlocksRT, mipW, mipH, 0,
                        blockCountX, blockCountY, blockSize, qualityTier, mode,
                        hdrArguments: isHdr && (qualityTier == 0u || selectiveMedium) ? hdrArguments : null))
                {
                    if (generatedFourTrials && mip <= 3)
                    {
                        RecordGeneratedFourTrials(cmd, shader, kernel, currMipRT, tempBlocksRT,
                            hdrArguments.AlphaThoroughRoutes, mip, mipW, mipH, blockCountX, blockCountY, mode);
                    }
                    else
                    {
                        int mipEncodeKernel = GetNormalAlignedKernel(shader, kernel, qualityTier, mipW, mipH);
                        if (qualityTier == 2u && shader == s_SpecializedFourShaders[1])
                        {
                            int generatedKernel = mipEncodeKernel == s_MobileNormalAlignedKernels[2]
                                ? s_NormalGeneratedThoroughAlignedKernel : s_NormalGeneratedThoroughKernel;
                            if (generatedKernel >= 0)
                                mipEncodeKernel = generatedKernel;
                        }
                        cmd.SetComputeTextureParam(shader, mipEncodeKernel, s_PropSourceTex, currMipRT);
                        cmd.SetComputeTextureParam(shader, mipEncodeKernel, s_PropDestTex, tempBlocksRT);
                        SetCommonUniforms(cmd, shader, mipW, mipH, 0, blockCountX, blockCountY, mode, encodeIsSRGB, useAlphaWeight, qualityTier);
                        var groups = GetEncoderDispatchSize(blockCountX, blockCountY, blockSize, isHdr, qualityTier);
                        if (naturalGenerated && mip <= 3)
                            RecordNaturalGeneratedMip(cmd, hdrArguments, shader, mipEncodeKernel, currMipRT,
                                tempBlocksRT, mip, mipW, blockCountX, mode, qualityTier);
                        else
                            cmd.DispatchCompute(shader, mipEncodeKernel, groups.x, groups.y, groups.z);
                    }
                }
                CopyEncodedMip(cmd, mipSixLdr ? -1 : refinementKernel, currMipRT, tempBlocksRT, mipW, mipH, 0,
                    blockCountX, blockCountY, mode, dst, 0, mip, 0, 0, glesTail: glesTail,
                    refineEndpoint: SupportsAlphaEndpointFour(source.graphicsFormat, textureType, useAlphaWeight,
                        blockSize, qualityTier, mode, mipW, mipH));
                cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);

                prevMipId = currMipId;
                if (mip == 4 && CanRecordLdrMediumSuffix(source, dst, textureType, blockSize, qualityTier, mode,
                        useAlphaWeight, mipCount, refinementKernel, glesTail))
                {
                    RecordLdrMediumSuffix(cmd, currMipRT, dst, glesTail);
                    break;
                }
            }

            if (hdrTerminal)
                RecordHdrTerminal(cmd, new RenderTargetIdentifier(prevMipId), dst, glesTail, qualityTier, mode);
            else if (terminalStart < mipCount)
                RecordNormalTerminal(cmd, new RenderTargetIdentifier(prevMipId), dst, glesTail, terminalStart);
            if (prevMipId != 0)
            {
                cmd.ReleaseTemporaryRT(prevMipId);
            }
            glesTail?.RecordUpload(cmd);
        }

        internal static bool CanUseDirectCompress(Texture source, TextureType textureType, BlockSize blockSize, bool includeMipmaps, bool generateMipmaps, out GraphicsFormat astcFormat, out int mipCount, out bool willGenMips, bool allowGlesTail = false)
        {
            astcFormat = GraphicsFormat.None;
            mipCount = 1;
            willGenMips = false;
            if (!IsSupported || IsWebGpuDevice || !IsInputSupported(source))
                return false;

            astcFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out _);
            if (!Encoder.CanCreateAstcTexture(astcFormat))
                return false;

            mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out willGenMips);
            return CanUseDirectCopy(source.width, source.height, mipCount, blockSize, astcFormat) ||
                (allowGlesTail && CanUseGlesEdgeTransfer(source.width, source.height, mipCount, blockSize, astcFormat));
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
            if (IsWebGpuDevice)
                throw CreateWebGpuSyncNotSupportedException(nameof(CompressToTexture));

            if (!IsSupported)
            {
                Debug.LogError("GPU ASTC compression is not supported on this device.");
                return null;
            }

            if (!IsInputSupported(source))
            {
                Debug.LogError("Input texture is null or not a valid 2D texture for GPU ASTC compression.");
                return null;
            }

            GraphicsFormat astcFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"ASTC texture format '{astcFormat}' is not supported on this device. Use CompressTexture or EncodeToASTC for raw ASTC data.");
                return null;
            }
            int mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out bool willGenMips);

            // Fast zero-readback path (including GPU-generated mipmaps) when all mip dimensions align cleanly and GPU natively samples ASTC
            bool needsGlesEdgeTransfer = CanUseGlesEdgeTransfer(source.width, source.height, mipCount, blockSize, astcFormat);
            if (CanUseDirectCopy(source.width, source.height, mipCount, blockSize, astcFormat) || needsGlesEdgeTransfer)
            {
#if UNITY_2022_1_OR_NEWER
                TextureCreationFlags flags = TextureCreationFlags.DontInitializePixels | TextureCreationFlags.DontUploadUponCreate;
#else
                TextureCreationFlags flags = TextureCreationFlags.None;
#endif
                if (mipCount > 1)
                {
                    flags |= TextureCreationFlags.MipChain;
#if UNITY_2022_2_OR_NEWER
                    flags |= TextureCreationFlags.IgnoreMipmapLimit;
#endif
                }

                var dst = new Texture2D(source.width, source.height, astcFormat, mipCount, flags);
                var cmd = new CommandBuffer { name = "AstcGpuCompressToTexture" };
                AstcGlesMipTailTransfer glesTail = null;
                HdrArguments hdrArguments = null;
                HdrArguments mediumAtlas = null;
                bool submitted = false;
                try
                {
                    dst.name = source.name;
                    dst.Apply(false, true);

                    if (needsGlesEdgeTransfer)
                        glesTail = new AstcGlesMipTailTransfer(dst, blockSize);
                    uint tier = MapQualityTier(quality);
                    hdrArguments = isHdr
                        ? (textureType == TextureType.Default && !useAlphaWeight ? RentOwnedHdrArguments(source, blockSize, tier) : null)
                        : RentOwnedWeatheredArguments(source, textureType, blockSize, tier, useAlphaWeight) ?? (tier == 0u
                            ? RentOwnedFastGradientArguments(source, textureType, blockSize, tier, useAlphaWeight)
                            : RentOwnedAlphaMediumArguments(source, textureType, blockSize, tier, useAlphaWeight) ??
                                RentOwnedUiPaletteArguments(source, textureType, blockSize, tier, useAlphaWeight) ??
                                RentOwnedAlphaThoroughArguments(source, textureType, blockSize, tier, useAlphaWeight) ??
                                RentOwnedNaturalThoroughArguments(source, textureType, blockSize, tier, useAlphaWeight));
                    PrepareOwnedGeneratedMedium(source, textureType, blockSize, tier, useAlphaWeight,
                        mipCount, willGenMips, glesTail, hdrArguments);
                    mediumAtlas = RentMediumAtlas(source, textureType, blockSize, tier,
                        useAlphaWeight, mipCount, willGenMips, glesTail, hdrArguments);
                    RecordDirectCompressToTexture(cmd, source, dst, textureType, blockSize, quality, mipCount,
                        useAlphaWeight, willGenMips, glesTail, hdrArguments, mediumAtlas);
                    ExecuteOwnedCompression(cmd, hdrArguments, mediumAtlas);
                    submitted = true;
                    return dst;
                }
                catch
                {
                    UnityEngine.Object.DestroyImmediate(dst);
                    throw;
                }
                finally
                {
                    cmd.Release();
                    ReleaseUnsubmittedHdrArguments(hdrArguments);
                    ReleaseUnsubmittedHdrArguments(mediumAtlas);
                    if (submitted)
                        glesTail?.Dispose();
                    else
                        glesTail?.CancelUnsubmitted();
                }
            }

            // Universal GPU path for non-aligned dimensions, full 1x1 mip tails, or non-ASTC desktop Editors
            using AstcRaw raw = CompressTextureSync(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps);
            if (raw == null)
                return null;

            TextureCreationFlags fallbackFlags = mipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
#if UNITY_2022_2_OR_NEWER
            if (mipCount > 1)
                fallbackFlags |= TextureCreationFlags.IgnoreMipmapLimit;
#endif
            var fallbackTex = new Texture2D(source.width, source.height, astcFormat, mipCount, fallbackFlags);
            try
            {
                fallbackTex.name = source.name;
                fallbackTex.LoadRawTextureData(raw);
                fallbackTex.Apply(false, true);
                return fallbackTex;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(fallbackTex);
                throw;
            }
        }

        internal static async Task<Texture2D> CompressToTextureAsync(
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
            if (cancellationToken.IsCancellationRequested)
            {
                throw new OperationCanceledException(cancellationToken);
            }

            if (!IsSupported)
            {
                Debug.LogError("GPU ASTC compression is not supported on this device.");
                return null;
            }

            if (!IsInputSupported(source))
            {
                Debug.LogError("Input texture is null or not a valid 2D texture for GPU ASTC compression.");
                return null;
            }

            GraphicsFormat astcFormat = ResolveTargetAstcFormat(source.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return null;

            if (!Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"ASTC texture format '{astcFormat}' is not supported on this device. Use CompressTextureAsync or EncodeToASTCAsync for raw ASTC data.");
                return null;
            }

            int width = source.width;
            int height = source.height;
            int mipCount = ResolveEffectiveMipCount(source, includeMipmaps, generateMipmaps, out _);
            string texName = source.name;

            // Zero-readback GPU-only path (including generated mipmaps) is already non-blocking on the CPU.
            if (!IsWebGpuDevice && makeNoLongerReadable &&
                (CanUseDirectCopy(width, height, mipCount, blockSize, astcFormat) ||
                 CanUseGlesEdgeTransfer(width, height, mipCount, blockSize, astcFormat)))
            {
                return CompressToTexture(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, generateMipmaps);
            }

            // Non-blocking AsyncGPUReadback path for WebGPU, generated mipmaps, mipmapped, or non-block-aligned textures.
            using AstcRaw raw = await CompressTextureAsync(source, textureType, blockSize, quality, includeMipmaps, useAlphaWeight, cancellationToken, generateMipmaps);
            if (raw == null)
                return null;

            cancellationToken.ThrowIfCancellationRequested();

            TextureCreationFlags flags = mipCount > 1 ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
#if UNITY_2022_2_OR_NEWER
            if (mipCount > 1)
                flags |= TextureCreationFlags.IgnoreMipmapLimit;
#endif
            var result = new Texture2D(width, height, astcFormat, mipCount, flags);
            try
            {
                result.name = texName;
                result.LoadRawTextureData(raw);
                result.Apply(false, makeNoLongerReadable);
                return result;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(result);
                throw;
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
            if (IsWebGpuDevice)
                throw CreateWebGpuSyncNotSupportedException(nameof(CompressInPlace));

            if (!IsSupported)
            {
                Debug.LogError("GPU ASTC compression is not supported on this device.");
                return false;
            }

            if (!IsInputSupported(inputTexture))
            {
                Debug.LogError("Input Texture2D is null or invalid for GPU ASTC compression.");
                return false;
            }

            if (!inputTexture.isReadable)
            {
                Debug.LogError("In-place Compress requires Texture2D.isReadable == true (Unity Texture2D.Reinitialize/LoadRawTextureData requirement). Use CompressToTexture for non-readable textures.");
                return false;
            }

            GraphicsFormat astcFormat = ResolveTargetAstcFormat(inputTexture.graphicsFormat, textureType, blockSize, out _, out bool isHdr);
            if (!AstcStripConfig.ValidateEncodingArgsWithLog(blockSize, quality, isHdr))
                return false;

            if (!Encoder.CanCreateAstcTexture(astcFormat))
            {
                Debug.LogError($"ASTC texture format '{astcFormat}' is not supported on this device. Use CompressTexture or EncodeToASTC for raw ASTC data.");
                return false;
            }
            int width = inputTexture.width;
            int height = inputTexture.height;
            int mipCount = ResolveEffectiveMipCount(inputTexture, includeMipmaps: true, generateMipmaps, out bool willGenMips);
            if (!Encoder.IsFullMipChain(width, height, mipCount))
            {
                Debug.LogError($"In-place Compress does not support partial mipmap chains (mipmapCount={mipCount} for {width}x{height}) because Texture2D.Reinitialize allocates a full mipmap chain. Use CompressToTexture instead.");
                return false;
            }

            // Fast zero-readback path: encode into temporary per-mip RTs BEFORE Reinitialize wipes source pixels.
            // Only valid when makeNoLongerReadable is true, because Graphics.CopyTexture writes GPU memory only
            // and would otherwise leave a readable Texture2D with an uninitialized CPU pixel buffer.
            if (!willGenMips
                && makeNoLongerReadable
                && CanUseDirectCopy(width, height, mipCount, blockSize, astcFormat)
                && Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
            {
                int slot = BlockSizeToSlot(blockSize);
                uint mode = ResolveShaderMode(inputTexture.graphicsFormat, textureType, out bool isSRGB, out isHdr);
                uint qualityTier = MapQualityTier(quality);
                if (!TryGetEncoderShader(slot, isHdr, qualityTier, out ComputeShader shader, out int kernel,
                        useLdrFour: UseLdrFour(inputTexture.graphicsFormat, textureType, useAlphaWeight, blockSize),
                        useNormalFour: UseNormalFour(inputTexture.graphicsFormat, textureType, blockSize), isSrgb: isSRGB))
                    return false;

                int refinementKernel = GetRefinementKernel(blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
                var mipRTs = new RenderTexture[mipCount];
                try
                {
                    for (int mip = 0; mip < mipCount; mip++)
                    {
                        int mipW = Math.Max(1, width >> mip);
                        int mipH = Math.Max(1, height >> mip);
                        int blockW = (mipW + (int)bx - 1) / (int)bx;
                        int blockH = (mipH + (int)by - 1) / (int)by;

                        RenderTexture rt = RenderTexture.GetTemporary(CreateBlockRTDescriptor(blockW, blockH));
                        mipRTs[mip] = rt;
                        if (!rt.Create())
                            throw new InvalidOperationException("Could not create the ASTC in-place block target.");

                        bool alphaFour = false;
                        bool dedicatedFive = TryDispatchFiveLdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, isSRGB, useAlphaWeight) ||
                            TryDispatchFiveHdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchSixLdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, isSRGB, useAlphaWeight) ||
                            TryDispatchSixHdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchEightLdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, isSRGB, useAlphaWeight) ||
                            TryDispatchEightHdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchTenLdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, isSRGB, useAlphaWeight) ||
                            TryDispatchTenHdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, useAlphaWeight) ||
                            TryDispatchTwelveLdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, isSRGB, useAlphaWeight) ||
                            TryDispatchTwelveHdr(inputTexture, mip, rt, mipW, mipH,
                            blockW, blockH, blockSize, qualityTier, mode, useAlphaWeight);
                        if (!dedicatedFive && CanSelectBlocks(inputTexture.graphicsFormat, textureType, useAlphaWeight, blockSize, qualityTier, mipW, mipH))
                            SelectBlocksImmediate(inputTexture, mip, rt, mipW, mipH, blockSize, qualityTier, mode, refinementKernel);
                        else if (!dedicatedFive && !(alphaFour = TryDispatchAlphaFour(inputTexture, rt, mipW, mipH, mip,
                            blockW, blockH, textureType, useAlphaWeight, blockSize, qualityTier, mode)) &&
                            !TryDispatchGradientFour(shader, inputTexture, rt, mipW, mipH, mip,
                            blockW, blockH, mode, qualityTier) &&
                            !TryDispatchHdrFourTiers(inputTexture, rt, mipW, mipH, mip,
                            blockW, blockH, blockSize, qualityTier, mode))
                        {
                            int mipEncodeKernel = GetNormalAlignedKernel(shader, kernel, qualityTier, mipW, mipH);
                            if (CanGatherNormalFour(shader, inputTexture, mipEncodeKernel, mip, out int gatherKernel))
                            {
                                mipEncodeKernel = gatherKernel;
                                shader.SetVector(s_NormalGatherInvSize, new Vector4(1f / mipW, 1f / mipH, 0f, 0f));
                            }
                            shader.SetTexture(mipEncodeKernel, s_PropSourceTex, inputTexture);
                            shader.SetTexture(mipEncodeKernel, s_PropDestTex, rt);
                            SetCommonUniforms(shader, mipW, mipH, mip, blockW, blockH, mode, isSRGB, useAlphaWeight, qualityTier);
                            var groups = GetEncoderDispatchSize(blockW, blockH, blockSize, isHdr, qualityTier);
                            shader.Dispatch(mipEncodeKernel, groups.x, groups.y, groups.z);
                        }
                        if (refinementKernel >= 0)
                            mipRTs[mip] = RefineBlocks(refinementKernel, inputTexture, rt, mipW, mipH, mip, mode);
                        else if (!alphaFour && SupportsAlphaEndpointFour(inputTexture.graphicsFormat, textureType,
                                useAlphaWeight, blockSize, qualityTier, mode, mipW, mipH))
                            mipRTs[mip] = RefineAlphaEndpointFour(inputTexture, rt, mipW, mipH, mip);
                    }

                    if (!inputTexture.Reinitialize(width, height, astcFormat, mipCount > 1))
                        return false;

                    inputTexture.Apply(false, makeNoLongerReadable);

                    for (int mip = 0; mip < mipCount; mip++)
                    {
                        RenderTexture rt = mipRTs[mip];
                        int mipWidth = Math.Max(1, width >> mip);
                        int mipHeight = Math.Max(1, height >> mip);
                        if (mipWidth % bx != 0 || mipHeight % by != 0)
                            Graphics.CopyTexture(rt, 0, 0, inputTexture, 0, mip);
                        else
                            Graphics.CopyTexture(rt, 0, 0, 0, 0, rt.width, rt.height, inputTexture, 0, mip, 0, 0);
                    }

                    return true;
                }
                finally
                {
                    for (int mip = 0; mip < mipCount; mip++)
                    {
                        if (mipRTs[mip] != null)
                            RenderTexture.ReleaseTemporary(mipRTs[mip]);
                    }
                }
            }

            // Universal GPU fallback via ComputeBuffer + LoadRawTextureData
            using AstcRaw raw = CompressTextureSync(inputTexture, textureType, blockSize, quality, mipCount > 1, useAlphaWeight, generateMipmaps);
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
    }
}

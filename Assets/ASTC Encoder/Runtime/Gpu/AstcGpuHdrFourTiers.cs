using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_HdrFourPrimaryBlocks = Shader.PropertyToID("_AstcHdrFourPrimaryBlocks");
        private static readonly int s_HdrFourPrimaryInput = Shader.PropertyToID("_AstcPrimaryBlocks");
        private static readonly int s_HdrThoroughBeforeRefit = Shader.PropertyToID("_AstcHdrThoroughBeforeRefit");
        private const int k_HdrBrightTailMaximumBlocks = (8 * 1024 * 1024 - sizeof(uint)) / 32;
        private static readonly int s_HdrBrightTailCounter = Shader.PropertyToID("_BrightTailCounter");
        private static readonly int s_HdrBrightTailCounterInput = Shader.PropertyToID("_BrightTailCounterInput");
        private static readonly int s_HdrBrightTailWork = Shader.PropertyToID("_BrightTailWorkTexture");
        private static readonly int s_HdrBrightTailWorkInput = Shader.PropertyToID("_BrightTailTextureInput");
        private static ComputeShader s_HdrFourPrimary, s_HdrFourFallback, s_HdrFourFast;
        private static int s_HdrFourPrimaryKernel, s_HdrFourMediumFallbackKernel, s_HdrFourThoroughFallbackKernel;
        private static int s_HdrFourFixedMediumKernel = -1;
        private static int s_HdrFourFastPrimaryKernel, s_HdrFourFastFallbackKernel;
        private static int s_HdrBrightTailReset = -1, s_HdrBrightTailPrimary = -1, s_HdrBrightTailApply = -1;
        private static int s_HdrBrightTailApplyDirect = -1;
        private static bool s_HdrFourLoadAttempted, s_HdrFourFastLoadAttempted;
        private static ComputeShader s_HdrThoroughFixedTrials;
        private static int s_HdrThoroughFixedTrialsKernel = -1;
        private static bool s_HdrThoroughFixedTrialsLoadAttempted;

        private static bool CanUseHdrThoroughFixedTrials(GraphicsFormat format, int width, int height, int sourceMip)
        {
            return Application.platform == RuntimePlatform.Android &&
                SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3 &&
                format == GraphicsFormat.R16G16B16A16_SFloat && sourceMip == 0 &&
                width == height && width >= 64 && width <= 1024 && Mathf.IsPowerOfTwo(width);
        }

        private static bool EnsureHdrThoroughFixedTrialsLoaded()
        {
            if (!s_HdrThoroughFixedTrialsLoadAttempted)
            {
                s_HdrThoroughFixedTrialsLoadAttempted = true;
                s_HdrThoroughFixedTrials = Resources.Load<ComputeShader>("AstcHdr4FixedThoroughTrials");
                s_HdrThoroughFixedTrialsKernel = FindSupportedHdrKernel(s_HdrThoroughFixedTrials, "EncodeTextureBrightTail");
            }
            return s_HdrThoroughFixedTrialsKernel >= 0;
        }

        private static bool CanUseHdrFourFast(BlockSize blockSize, uint mode)
        {
            if (blockSize != AstcEnumValues.Block4x4 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                Application.platform != RuntimePlatform.Android || SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3)
                return false;

            if (!s_HdrFourFastLoadAttempted)
            {
                s_HdrFourFastLoadAttempted = true;
                s_HdrFourFast = Resources.Load<ComputeShader>("AstcHdr4TextureFast");
                s_HdrFourFastPrimaryKernel = FindSupportedHdrKernel(s_HdrFourFast, "EncodeOpaqueFast");
                s_HdrFourFastFallbackKernel = FindSupportedHdrKernel(s_HdrFourFast, "ResolveAlphaFast");
            }

            return s_HdrFourFastPrimaryKernel >= 0 && s_HdrFourFastFallbackKernel >= 0;
        }

        private static bool CanUseHdrFourTiers(BlockSize blockSize, uint qualityTier, uint mode)
        {
            if (blockSize != AstcEnumValues.Block4x4 || qualityTier == 0u ||
                (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || Application.platform != RuntimePlatform.Android)
                return false;
            var api = SystemInfo.graphicsDeviceType;
            if (api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3)
                return false;

            if (!s_HdrFourLoadAttempted)
            {
                s_HdrFourLoadAttempted = true;
                s_HdrFourPrimary = Resources.Load<ComputeShader>("AstcHdr4TexturePrimary");
                s_HdrFourFallback = Resources.Load<ComputeShader>("AstcHdr4TextureFallback");
                s_HdrFourPrimaryKernel = FindSupportedHdrKernel(s_HdrFourPrimary, "EncodeBoundedMedium");
                s_HdrFourMediumFallbackKernel = FindSupportedHdrKernel(s_HdrFourFallback, "EncodeAlphaMedium");
                s_HdrFourThoroughFallbackKernel = FindSupportedHdrKernel(s_HdrFourFallback, "EncodeAlphaThorough");
                if (api == GraphicsDeviceType.Vulkan && AstcStripConfig.IsMediumQualityEnabled)
                    s_HdrFourFixedMediumKernel = FindSupportedHdrKernel(s_HdrFourPrimary, "EncodeFixedWeightMedium");
                if ((AstcStripConfig.IsFullQualityEnabled || AstcStripConfig.IsMediumQualityEnabled) &&
                    IsLoadStoreSupported(GraphicsFormat.R32_UInt))
                {
                    s_HdrBrightTailReset = FindSupportedHdrKernel(s_HdrFourPrimary, "ResetTextureBrightTail");
                    s_HdrBrightTailPrimary = FindSupportedHdrKernel(s_HdrFourPrimary, "EncodeTextureBrightTail");
                    s_HdrBrightTailApplyDirect = FindSupportedHdrKernel(s_HdrFourPrimary, "ApplyDirectBrightTail");
                    if (api == GraphicsDeviceType.Vulkan)
                        s_HdrBrightTailApply = FindSupportedHdrKernel(s_HdrFourPrimary, "ApplyTextureBrightTail");
                }
            }

            return s_HdrFourPrimaryKernel >= 0 &&
                (qualityTier == 1u ? s_HdrFourMediumFallbackKernel >= 0 : s_HdrFourThoroughFallbackKernel >= 0);
        }

        private static int FindSupportedHdrKernel(ComputeShader shader, string name)
        {
            if (shader == null || !shader.HasKernel(name))
                return -1;
            int kernel = shader.FindKernel(name);
            return shader.IsSupported(kernel) ? kernel : -1;
        }

        private static bool TryRecordHdrFourTiers(CommandBuffer cmd, RenderTargetIdentifier source, GraphicsFormat sourceFormat,
            RenderTargetIdentifier finalBlocks, int width, int height, int sourceMip, int columns, int rows,
            BlockSize blockSize, uint qualityTier, uint mode, AstcGpuTimestamp timestamp = null,
            HdrArguments hdrArguments = null, bool fuseMip1 = false)
        {
            if (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba)
                return false;

            long blockCount = (long)columns * rows;
            if (qualityTier == 1u && hdrArguments?.SelectiveWork != null &&
                sourceFormat == GraphicsFormat.R16G16B16A16_SFloat &&
                ((width | height) & 3) == 0 && blockCount >= k_HdrFastQueueMinimumBlocks)
            {
                RecordHdrSelectiveMedium(cmd, source, finalBlocks, width, height, sourceMip, columns, rows, mode, timestamp, hdrArguments);
                return true;
            }

            // The owned direct path can keep this queue alive through execution.
            if (qualityTier == 0u && hdrArguments != null && blockCount >= k_HdrFastQueueMinimumBlocks)
            {
                if (TryRecordHdrFastPhases(cmd, source, sourceFormat, finalBlocks, width, height, sourceMip,
                    columns, rows, blockSize, mode, timestamp, hdrArguments, fuseMip1: fuseMip1))
                    return true;
                if (!TryRecordHdrFastLightmap(cmd, source, sourceFormat, finalBlocks, width, height, sourceMip,
                    columns, rows, mode, timestamp, hdrArguments))
                    RecordHdrFastQueue(cmd, source, finalBlocks, width, height, sourceMip,
                        columns, rows, mode, timestamp, hdrArguments.Buffer);
                return true;
            }

            bool available = qualityTier == 0u
                ? CanUseHdrFourFast(blockSize, mode)
                : CanUseHdrFourTiers(blockSize, qualityTier, mode);
            if (!available)
                return false;

            RecordHdrFourTiers(cmd, source, sourceFormat, finalBlocks, width, height, sourceMip,
                columns, rows, qualityTier, mode, timestamp, hdrArguments?.Buffer);
            return true;
        }

        private static void RecordHdrFourTiers(CommandBuffer cmd, RenderTargetIdentifier source, GraphicsFormat sourceFormat,
            RenderTargetIdentifier finalBlocks, int width, int height, int sourceMip, int columns, int rows,
            uint qualityTier, uint mode, AstcGpuTimestamp timestamp = null, ComputeBuffer lightmapArguments = null,
            bool routeAlreadyRecorded = false)
        {
            bool fast = qualityTier == 0u;
            var primary = fast ? s_HdrFourFast : s_HdrFourPrimary;
            var fallback = fast ? s_HdrFourFast : s_HdrFourFallback;
            int primaryKernel = fast ? s_HdrFourFastPrimaryKernel : s_HdrFourPrimaryKernel;
            if (qualityTier == 1u && s_HdrFourFixedMediumKernel >= 0 &&
                sourceFormat == GraphicsFormat.R16G16B16A16_SFloat)
                primaryKernel = s_HdrFourFixedMediumKernel;
            int fallbackKernel = fast ? s_HdrFourFastFallbackKernel :
                qualityTier == 1u ? s_HdrFourMediumFallbackKernel : s_HdrFourThoroughFallbackKernel;
            long blockCount = (long)columns * rows;
            // The direct refit caches raw pixels in binary16, which preserves a binary16 source exactly.
            int tailKernel = sourceFormat == GraphicsFormat.R16G16B16A16_SFloat && s_HdrBrightTailApplyDirect >= 0
                ? s_HdrBrightTailApplyDirect
                : s_HdrBrightTailApply;
            bool refineBrightTail = qualityTier == 2u && s_HdrBrightTailReset >= 0 &&
                s_HdrBrightTailPrimary >= 0 && tailKernel >= 0 &&
                width >= 4 && height >= 4 && ((width | height) & 3) == 0 &&
                blockCount >= 256 && blockCount <= k_HdrBrightTailMaximumBlocks &&
                columns <= SystemInfo.maxTextureSize / 2;
            bool routed = refineBrightTail && lightmapArguments != null && sourceMip == 0;
            bool optimize = routed && sourceFormat == GraphicsFormat.R16G16B16A16_SFloat &&
                lightmapArguments.count >= k_ThoroughRouteWords && HasOptimizedHdrThorough;
            var primaryBlocks = new RenderTargetIdentifier(s_HdrFourPrimaryBlocks);
            var beforeRefit = optimize ? new RenderTargetIdentifier(s_HdrThoroughBeforeRefit) : finalBlocks;
            var tailCounter = new RenderTargetIdentifier(s_HdrBrightTailCounter);
            var tailWork = new RenderTargetIdentifier(s_HdrBrightTailWork);
            cmd.GetTemporaryRT(s_HdrFourPrimaryBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            if (optimize)
                cmd.GetTemporaryRT(s_HdrThoroughBeforeRefit, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            var fittingShader = primary;
            if (refineBrightTail)
            {
                primaryKernel = s_HdrBrightTailPrimary;
                if (!routeAlreadyRecorded && CanUseHdrThoroughFixedTrials(sourceFormat, width, height, sourceMip) &&
                    EnsureHdrThoroughFixedTrialsLoaded())
                {
                    fittingShader = s_HdrThoroughFixedTrials;
                    primaryKernel = s_HdrThoroughFixedTrialsKernel;
                }
                var counter = new RenderTextureDescriptor(1, 1, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
                cmd.GetTemporaryRT(s_HdrBrightTailCounter, counter, FilterMode.Point);
                cmd.GetTemporaryRT(s_HdrBrightTailWork, CreateBlockRTDescriptor(columns * 2, rows), FilterMode.Point);
                cmd.SetComputeTextureParam(primary, s_HdrBrightTailReset, s_HdrBrightTailCounter, tailCounter);
                cmd.SetComputeTextureParam(fittingShader, primaryKernel, s_HdrBrightTailCounter, tailCounter);
                cmd.SetComputeTextureParam(fittingShader, primaryKernel, s_HdrBrightTailWork, tailWork);
            }
            BindHdrFourPass(cmd, fittingShader, primaryKernel, source, primaryBlocks,
                width, height, sourceMip, columns, rows, qualityTier, mode);
            int groupsX = (columns + 7) / 8;
            int groupsY = (rows + 7) / 8;
            timestamp?.RecordStart(cmd);
            if (refineBrightTail)
                cmd.DispatchCompute(primary, s_HdrBrightTailReset, 1, 1, 1);
            if (routed)
            {
                if (!routeAlreadyRecorded)
                    RecordHdrLightmapRoute(cmd, source, width, height, columns, rows, mode, lightmapArguments, optimize);
                cmd.DispatchCompute(fittingShader, primaryKernel, lightmapArguments, 0);
                RecordHdrLightmapRefinement(cmd, source, primaryBlocks, width, height, columns, rows, mode,
                    lightmapArguments, optimize);
            }
            else
                cmd.DispatchCompute(fittingShader, primaryKernel, groupsX, groupsY, 1);
            BindHdrFourPass(cmd, fallback, fallbackKernel, source, beforeRefit,
                width, height, sourceMip, columns, rows, qualityTier, mode);
            cmd.SetComputeTextureParam(fallback, fallbackKernel, s_HdrFourPrimaryInput, primaryBlocks);
            cmd.DispatchCompute(fallback, fallbackKernel, groupsX, groupsY, 1);
            cmd.ReleaseTemporaryRT(s_HdrFourPrimaryBlocks);
            if (refineBrightTail)
            {
                BindHdrFourPass(cmd, primary, tailKernel, source, beforeRefit,
                    width, height, sourceMip, columns, rows, qualityTier, mode);
                cmd.SetComputeTextureParam(primary, tailKernel, s_HdrBrightTailCounterInput, tailCounter);
                cmd.SetComputeTextureParam(primary, tailKernel, s_HdrBrightTailWorkInput, tailWork);
                if (routed)
                    cmd.DispatchCompute(primary, tailKernel, lightmapArguments, k_BrightTailDispatchOffset);
                else
                    cmd.DispatchCompute(primary, tailKernel, ((int)blockCount + 63) / 64, 1, 1);
                cmd.ReleaseTemporaryRT(s_HdrBrightTailWork);
                cmd.ReleaseTemporaryRT(s_HdrBrightTailCounter);
            }
            if (optimize)
            {
                RecordHdrThoroughRefit(cmd, source, beforeRefit, finalBlocks, width, height, columns, rows,
                    mode, lightmapArguments);
                cmd.ReleaseTemporaryRT(s_HdrThoroughBeforeRefit);
            }
            else if (routed)
                RecordHdrLightmapEndpointRefit(cmd, source, finalBlocks, width, height, sourceMip,
                    columns, rows, qualityTier, mode, lightmapArguments);
        }

        private static void BindHdrFourPass(CommandBuffer cmd, ComputeShader shader, int kernel,
            RenderTargetIdentifier source, RenderTargetIdentifier blocks, int width, int height,
            int sourceMip, int columns, int rows, uint qualityTier, uint mode)
        {
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, blocks);
            SetCommonUniforms(cmd, shader, width, height, sourceMip, columns, rows, mode, false, false, qualityTier);
        }

        private static bool TryDispatchHdrFourTiers(Texture source, RenderTexture finalBlocks, int width,
            int height, int sourceMip, int columns, int rows, BlockSize blockSize, uint qualityTier, uint mode)
        {
            if (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba)
                return false;
            var arguments = qualityTier != 1u && sourceMip == 0 && width == source.width && height == source.height
                ? RentOwnedHdrArguments(source, blockSize, qualityTier) : null;
            try
            {
                using var cmd = new CommandBuffer { name = "ASTC HDR 4x4 encode" };
                if (!TryRecordHdrFourTiers(cmd, source, source.graphicsFormat, finalBlocks, width, height, sourceMip,
                    columns, rows, blockSize, qualityTier, mode, hdrArguments: arguments))
                    return false;
                ExecuteOwnedCompression(cmd, arguments);
                return true;
            }
            finally
            {
                ReleaseUnsubmittedHdrArguments(arguments);
            }
        }

        private static void ReleaseHdrFourTiers()
        {
            s_HdrFourPrimary = null;
            s_HdrThoroughFixedTrials = null;
            s_HdrThoroughFixedTrialsKernel = -1;
            s_HdrThoroughFixedTrialsLoadAttempted = false;
            s_HdrFourFallback = null;
            s_HdrFourFast = null;
            s_HdrBrightTailReset = s_HdrBrightTailPrimary = s_HdrBrightTailApply = s_HdrBrightTailApplyDirect = -1;
            s_HdrFourFixedMediumKernel = -1;
            s_HdrFourLoadAttempted = false;
            s_HdrFourFastLoadAttempted = false;
        }
    }
}

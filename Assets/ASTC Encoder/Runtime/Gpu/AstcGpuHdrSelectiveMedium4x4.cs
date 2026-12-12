using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_SelectiveMediumHeaderWords = 5;
        private const int k_GlesSelectiveMediumHeaderWords = 11;
        private const uint k_GlesSelectiveLightmapOffset = 20;
        private const uint k_GlesSelectiveEnvironmentOffset = 32;
        private static readonly int s_SelectiveMediumWork = Shader.PropertyToID("_SelectiveWork");
        private static readonly int s_SelectiveMediumSeed = Shader.PropertyToID("_AstcHdrSelectiveMediumSeed");
        private static readonly int s_SelectiveMediumSeedInput = Shader.PropertyToID("_AstcSpanBlocks");
        private static readonly int s_SelectiveMediumAlphaQueue = Shader.PropertyToID("_HdrSelectiveAlphaQueue");
        private static ComputeShader s_SelectiveMediumShader;
        private static int s_SelectiveMediumClassify, s_SelectiveMediumEnvironment, s_SelectiveMediumLightmap;
        private static int s_SelectiveMediumOpaque, s_SelectiveMediumAlpha;
        private static bool s_SelectiveMediumLoadAttempted;

        private static HdrArguments RentHdrSelectiveMedium(Texture source, BlockSize block)
        {
            var api = SystemInfo.graphicsDeviceType;
            bool gles = api == GraphicsDeviceType.OpenGLES3;
            if ((!gles && api != GraphicsDeviceType.Vulkan) ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat ||
                block != AstcEnumValues.Block4x4 || ((source.width | source.height) & 3) != 0 ||
                source.width / 4 > SystemInfo.maxTextureSize / 2)
                return null;

            long blocks = (long)(source.width / 4) * (source.height / 4);
            if (blocks < k_HdrFastQueueMinimumBlocks || blocks > k_HdrBrightTailMaximumBlocks ||
                !CanUseHdrFourTiers(block, 1u, k_ModeHdrRgba) || !EnsureHdrFastQueueLoaded() ||
                !IsLoadStoreSupported(GraphicsFormat.R32_UInt))
                return null;

            if (!EnsureHdrSelectiveMediumLoaded())
                return null;

            int queueWords = k_HdrFastQueueHeaderWords + (int)blocks;
            int selectiveWords = (gles ? k_GlesSelectiveMediumHeaderWords : k_SelectiveMediumHeaderWords) + (int)blocks;
            bool useFastPhases = IsHdrFastPhasesExtent(source.width, source.height) &&
                EnsureHdrFastPhasesLoaded() && EnsureHdrFastLightmapLoaded();
            int fastRouteWords = Mathf.Max(gles ? queueWords : 0, useFastPhases ? k_HdrFastPhasesRouteWords : 0);
            return RentHdrArguments(queueWords, Mathf.Max(selectiveWords, queueWords),
                fastRouteWords, useFastPhases ? queueWords : 0);
        }

        private static bool EnsureHdrSelectiveMediumLoaded()
        {
            if (!s_SelectiveMediumLoadAttempted)
            {
                s_SelectiveMediumLoadAttempted = true;
                s_SelectiveMediumShader = Resources.Load<ComputeShader>("AstcHdr4SelectiveMedium");
                s_SelectiveMediumClassify = FindSupportedHdrKernel(s_SelectiveMediumShader, "SelectHdrRoute");
                s_SelectiveMediumEnvironment = FindSupportedHdrKernel(s_SelectiveMediumShader, "SelectHdrEnvironment");
                s_SelectiveMediumLightmap = FindSupportedHdrKernel(s_SelectiveMediumShader, "RefitHdrLightmap");
                s_SelectiveMediumOpaque = FindSupportedHdrKernel(s_HdrFourPrimary, "EncodeSelectiveRefinement");
                s_SelectiveMediumAlpha = FindSupportedHdrKernel(s_HdrFourFallback, "RefineSelectiveAlphaMedium");
            }
            return s_SelectiveMediumClassify >= 0 && s_SelectiveMediumEnvironment >= 0 && s_SelectiveMediumLightmap >= 0 &&
                s_SelectiveMediumOpaque >= 0 && s_SelectiveMediumAlpha >= 0 &&
                s_HdrBrightTailReset >= 0 && s_HdrBrightTailApplyDirect >= 0;
        }

        private static void RecordHdrSelectiveMedium(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows,
            uint mode, AstcGpuTimestamp timestamp, HdrArguments arguments, RenderTexture stripProfile = null)
        {
            var counter = new RenderTargetIdentifier(s_HdrBrightTailCounter);
            var work = new RenderTargetIdentifier(s_HdrBrightTailWork);
            bool gles = SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
            var counterDescriptor = new RenderTextureDescriptor(1, 1, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
            cmd.GetTemporaryRT(s_HdrBrightTailCounter, counterDescriptor, FilterMode.Point);
            cmd.GetTemporaryRT(s_HdrBrightTailWork, CreateBlockRTDescriptor(columns * 2, rows), FilterMode.Point);
            var selector = s_SelectiveMediumShader;
            var selected = arguments.SelectiveWork;
            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            cmd.SetComputeTextureParam(selector, s_SelectiveMediumClassify, s_PropSourceTex, source);
            cmd.SetComputeBufferParam(selector, s_SelectiveMediumClassify, s_SelectiveMediumWork, selected);
            BindHdrFourPass(cmd, selector, s_SelectiveMediumEnvironment, source, output, width, height, sourceMip, columns, rows, 1u, mode);
            BindHdrFourPass(cmd, selector, s_SelectiveMediumLightmap, source, output, width, height, sourceMip, columns, rows, 1u, mode);
            cmd.SetComputeBufferParam(selector, s_SelectiveMediumEnvironment, s_SelectiveMediumWork, selected);
            cmd.SetComputeBufferParam(selector, s_SelectiveMediumLightmap, s_SelectiveMediumWork, selected);
            var primary = s_HdrFourPrimary;
            bool useFastPhases = stripProfile == null && arguments.HdrFastAlpha != null &&
                IsHdrFastPhasesExtent(width, height) && sourceMip == 0 && mode == k_ModeHdrRgba &&
                EnsureHdrFastPhasesLoaded() && EnsureHdrFastLightmapLoaded();
            if (gles)
            {
                var seed = new RenderTargetIdentifier(s_SelectiveMediumSeed);
                cmd.GetTemporaryRT(s_SelectiveMediumSeed, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
                cmd.SetComputeBufferParam(selector, s_SelectiveMediumClassify, s_HdrFastQueueOutput, arguments.Buffer);
                cmd.SetComputeBufferParam(selector, s_SelectiveMediumClassify, s_SelectiveMediumAlphaQueue, arguments.FastRoute);
                cmd.SetComputeTextureParam(selector, s_SelectiveMediumClassify, s_HdrBrightTailCounter, counter);
                cmd.SetComputeBufferParam(selector, s_SelectiveMediumEnvironment, s_SelectiveMediumAlphaQueue, arguments.FastRoute);
                cmd.SetComputeBufferParam(selector, s_SelectiveMediumLightmap, s_SelectiveMediumAlphaQueue, arguments.FastRoute);
                cmd.SetComputeTextureParam(selector, s_SelectiveMediumEnvironment, s_SelectiveMediumSeedInput, seed);
                cmd.SetComputeTextureParam(selector, s_SelectiveMediumLightmap, s_SelectiveMediumSeedInput, seed);
                if (useFastPhases)
                {
                    TryRecordHdrFastPhases(cmd, source, GraphicsFormat.R16G16B16A16_SFloat, seed, width, height,
                        sourceMip, columns, rows, AstcEnumValues.Block4x4, mode, timestamp, arguments, fastOnly: false);
                    cmd.DispatchCompute(selector, s_SelectiveMediumClassify, 1, 1, 1);
                }
                else
                {
                    timestamp?.RecordStart(cmd);
                    if (stripProfile != null)
                        ResetHdrMediumStrip(cmd, stripProfile, columns, rows, counter, arguments, gles);
                    else
                        cmd.DispatchCompute(selector, s_SelectiveMediumClassify, 1, 1, 1);
                    RecordHdrFastQueuePasses(cmd, source, seed, width, height, sourceMip, columns, rows, mode, arguments.Buffer);
                }
                cmd.DispatchCompute(selector, s_SelectiveMediumEnvironment, selected, k_GlesSelectiveEnvironmentOffset);
                cmd.DispatchCompute(selector, s_SelectiveMediumLightmap, selected, k_GlesSelectiveLightmapOffset);
                cmd.ReleaseTemporaryRT(s_SelectiveMediumSeed);
            }
            else
            {
                if (useFastPhases)
                    TryRecordHdrFastPhases(cmd, source, GraphicsFormat.R16G16B16A16_SFloat, output, width, height,
                        sourceMip, columns, rows, AstcEnumValues.Block4x4, mode, timestamp, arguments, fastOnly: false);
                else
                    RecordHdrFastQueue(cmd, source, output, width, height, sourceMip, columns, rows, mode, timestamp, arguments.Buffer);
                if (stripProfile != null)
                    ResetHdrMediumStrip(cmd, stripProfile, columns, rows, counter, arguments, gles);
                else
                    cmd.DispatchCompute(selector, s_SelectiveMediumClassify, 1, 1, 1);
                cmd.DispatchCompute(selector, s_SelectiveMediumEnvironment, groupsX, groupsY, 1);
                cmd.DispatchCompute(selector, s_SelectiveMediumLightmap, groupsX, groupsY, 1);
                cmd.SetComputeTextureParam(primary, s_HdrBrightTailReset, s_HdrBrightTailCounter, counter);
                cmd.DispatchCompute(primary, s_HdrBrightTailReset, 1, 1, 1);
            }
            BindHdrFourPass(cmd, primary, s_SelectiveMediumOpaque, source, output, width, height, sourceMip, columns, rows, 1u, mode);
            cmd.SetComputeBufferParam(primary, s_SelectiveMediumOpaque, s_SelectiveMediumWork, selected);
            cmd.SetComputeTextureParam(primary, s_SelectiveMediumOpaque, s_HdrBrightTailCounter, counter);
            cmd.SetComputeTextureParam(primary, s_SelectiveMediumOpaque, s_HdrBrightTailWork, work);
            cmd.DispatchCompute(primary, s_SelectiveMediumOpaque, selected, 0);

            BindHdrFourPass(cmd, primary, s_HdrBrightTailApplyDirect, source, output, width, height, sourceMip, columns, rows, 1u, mode);
            cmd.SetComputeTextureParam(primary, s_HdrBrightTailApplyDirect, s_HdrBrightTailCounterInput, counter);
            cmd.SetComputeTextureParam(primary, s_HdrBrightTailApplyDirect, s_HdrBrightTailWorkInput, work);
            cmd.DispatchCompute(primary, s_HdrBrightTailApplyDirect, selected, 0);
            cmd.ReleaseTemporaryRT(s_HdrBrightTailWork);
            cmd.ReleaseTemporaryRT(s_HdrBrightTailCounter);

            BindHdrFourPass(cmd, s_HdrFourFallback, s_SelectiveMediumAlpha, source, output,
                width, height, sourceMip, columns, rows, 1u, mode);
            if (gles)
            {
                cmd.SetComputeBufferParam(s_HdrFourFallback, s_SelectiveMediumAlpha,
                    s_SelectiveMediumAlphaQueue, arguments.FastRoute);
                cmd.DispatchCompute(s_HdrFourFallback, s_SelectiveMediumAlpha, arguments.FastRoute, 0);
            }
            else
                cmd.DispatchCompute(s_HdrFourFallback, s_SelectiveMediumAlpha, groupsX, groupsY, 1);
        }
    }
}

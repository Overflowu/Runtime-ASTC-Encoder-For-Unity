using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_MediumAtlasBlocks = 21760;
        private const int k_MediumAtlasWords = 16 + 3 * k_MediumAtlasBlocks;
        private static readonly int s_MediumAtlasPixels = Shader.PropertyToID("_HdrMediumAtlasPixels");
        private static readonly int s_MediumAtlasBlocks = Shader.PropertyToID("_HdrMediumAtlasBlocks");
        private static readonly int s_MediumAtlasBright = Shader.PropertyToID("_HdrMediumAtlasBright");
        private static readonly int s_MediumAtlasMip4 = Shader.PropertyToID("_HdrMediumAtlasMip4");
        private static readonly string[] s_MediumAtlasPasses = { "Classify", "Seed", "Dual", "Opaque", "Bright", "Alpha", "GenerateAtlas" };
        private static readonly ComputeShader[] s_MediumAtlasShaders = new ComputeShader[s_MediumAtlasPasses.Length];
        private static readonly int[] s_MediumAtlasKernels = new int[s_MediumAtlasPasses.Length];

        private static bool s_MediumAtlasLoadAttempted;
        private static bool s_MediumAtlasSupported;

        private static HdrArguments RentMediumAtlas(Texture source, TextureType type, BlockSize block, uint tier,
            bool alphaWeight, int mipCount, bool generated, AstcGlesMipTailTransfer tail, HdrArguments primary)
        {
            var api = SystemInfo.graphicsDeviceType;
            if (CanRecordUnifiedHdrMipAtlas(source, type, block, tier, k_ModeHdrRgba, alphaWeight, mipCount, tail))
                return null;
            if (!generated || tier != 1u || primary?.SelectiveWork == null || mipCount != 11 ||
                source is not Texture2D || source.width != 1024 || source.height != 1024 ||
                Application.platform != RuntimePlatform.Android ||
                (api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3) ||
                (api == GraphicsDeviceType.OpenGLES3 && (tail == null || !tail.IncludesMip(9) || tail.BlockOffset(9) != 0)) ||
                !SystemInfo.supportsIndirectArgumentsBuffer || SystemInfo.maxTextureSize < 1024 ||
                !AstcStripConfig.IsHdrEnabled || !AstcStripConfig.IsMediumQualityEnabled ||
                // The atlas shares the hardware FP16 round-toward-zero requirement of the existing mip pair.
                !CanBatchHdrMipPair(source, type, block, tier, mipCount, alphaWeight, selectiveMedium: true) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt) || !EnsureMediumAtlasLoaded())
                return null;
            return RentHdrArguments(k_MediumAtlasWords);
        }

        private static bool EnsureMediumAtlasLoaded()
        {
            if (s_MediumAtlasLoadAttempted)
                return s_MediumAtlasSupported;
            s_MediumAtlasLoadAttempted = true;
            for (int i = 0; i < s_MediumAtlasPasses.Length; ++i)
            {
                if (s_MediumAtlasShaders[i] != null && s_MediumAtlasKernels[i] >= 0)
                    continue;
                string pass = s_MediumAtlasPasses[i];
                s_MediumAtlasShaders[i] = Resources.Load<ComputeShader>("AstcHdrMediumAtlas" + pass);
                s_MediumAtlasKernels[i] = FindSupportedHdrKernel(s_MediumAtlasShaders[i], pass);
                if (s_MediumAtlasKernels[i] < 0)
                    return false;
            }
            if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan && SupportsGuardedMediumEnvironment())
            {
                const int alphaPass = 5;
                var alpha = Resources.Load<ComputeShader>("AstcHdrMediumAtlasAlphaConstant");
                int alphaKernel = FindSupportedHdrKernel(alpha, "Alpha");
                if (alphaKernel >= 0)
                {
                    s_MediumAtlasShaders[alphaPass] = alpha;
                    s_MediumAtlasKernels[alphaPass] = alphaKernel;
                }
            }
            s_MediumAtlasSupported = true;
            return true;
        }

        // Leaves a 64x64 stock-format Mip 4 source for the ordinary Mip 5–10 loop.
        private static int RecordMediumAtlas(CommandBuffer cmd, Texture source, Texture2D destination,
            HdrArguments lease, uint mode)
        {
            var pixels = new RenderTargetIdentifier(s_MediumAtlasPixels);
            var blocks = new RenderTargetIdentifier(s_MediumAtlasBlocks);
            var bright = new RenderTargetIdentifier(s_MediumAtlasBright);
            var mip4 = new RenderTargetIdentifier(s_MediumAtlasMip4);
            cmd.GetTemporaryRT(s_MediumAtlasPixels, CreateMipRTDescriptor(512, 960, true), FilterMode.Point);
            cmd.GetTemporaryRT(s_MediumAtlasBlocks, CreateBlockRTDescriptor(128, 240), FilterMode.Point);
            cmd.GetTemporaryRT(s_MediumAtlasBright, CreateBlockRTDescriptor(256, 170), FilterMode.Point);
            cmd.GetTemporaryRT(s_MediumAtlasMip4, CreateMipRTDescriptor(64, 64, true), FilterMode.Point);

            var generate = s_MediumAtlasShaders[6];
            int kernel = s_MediumAtlasKernels[6];
            cmd.SetComputeTextureParam(generate, kernel, "_Source", source);
            cmd.SetComputeTextureParam(generate, kernel, "_Atlas", pixels);
            cmd.DispatchCompute(generate, kernel, 32, 32, 1);

            var schedule = lease.Buffer;
            for (int pass = 0; pass < 6; ++pass)
            {
                var shader = s_MediumAtlasShaders[pass];
                kernel = s_MediumAtlasKernels[pass];
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, pixels);
                cmd.SetComputeIntParam(shader, "_QueueStride", k_MediumAtlasBlocks);
                if (pass == 0 || pass == 1)
                {
                    cmd.SetComputeIntParam(shader, "_MipFirst", 0);
                    cmd.SetComputeIntParam(shader, "_MipCount", 4);
                }
                if (pass != 0)
                    cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, blocks);
                if (pass == 1 || pass == 5)
                    SetCommonUniforms(cmd, shader, 512, 512, 0, 128, 128, mode, false, false, 1u);
                cmd.SetComputeBufferParam(shader, kernel, pass <= 1 ? "_Schedule" : "_ScheduleRead", schedule);
                if (pass == 3 || pass == 4)
                    cmd.SetComputeTextureParam(shader, kernel, pass == 3 ? "_Bright" : "_BrightRead", bright);
                if (pass <= 1)
                    cmd.DispatchCompute(shader, kernel, pass == 0 ? 4 : k_MediumAtlasBlocks / 64, 1, 1);
                else if (pass == 4)
                    cmd.DispatchCompute(shader, kernel, schedule, 16);
                else
                    cmd.DispatchCompute(shader, kernel, schedule, pass == 5 ? 32u : (uint)(pass - 2) * 16u);
            }
            cmd.ReleaseTemporaryRT(s_MediumAtlasBright);

            int y = 0;
            for (int level = 1; level <= 4; ++level)
            {
                int columns = 256 >> level;
                cmd.CopyTexture(blocks, 0, 0, 0, y, columns, columns, destination, 0, level, 0, 0);
                y += columns;
            }
            cmd.CopyTexture(pixels, 0, 0, 0, 896, 64, 64, mip4, 0, 0, 0, 0);
            cmd.ReleaseTemporaryRT(s_MediumAtlasPixels);
            cmd.ReleaseTemporaryRT(s_MediumAtlasBlocks);
            return s_MediumAtlasMip4;
        }

    }
}

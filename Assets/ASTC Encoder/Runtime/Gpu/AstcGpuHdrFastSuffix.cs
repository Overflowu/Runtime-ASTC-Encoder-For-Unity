using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_HdrFastSuffixBlocks = Shader.PropertyToID("_SuffixBlocks");
        private static readonly int s_HdrFastSuffixTiny = Shader.PropertyToID("_SuffixTiny");
        private static readonly int[] s_HdrFastSuffixRows = { 0, 8, 12, 14 };
        private static ComputeShader s_HdrFastSuffixShader;
        private static int s_HdrFastSuffixKernel = -1;
        private static bool s_HdrFastSuffixLoadAttempted;

#if ASTC_GPU_ACCEPTANCE
        internal static bool DisableHdrFastSuffixForProbe;
        internal static int HdrFastSuffixRecorded;
#endif

        private static readonly int s_HdrSuffixSeeds = Shader.PropertyToID("_SuffixSeeds");
        private static readonly int s_HdrSuffixSeedInput = Shader.PropertyToID("_SuffixSeedsRead");
        private static readonly int s_HdrSuffixPixels = Shader.PropertyToID("_SuffixPixels");
        private static readonly int s_HdrSuffixPixelInput = Shader.PropertyToID("_SuffixPixelsRead");
        private static ComputeShader s_HdrMediumSuffixSeed, s_HdrMediumSuffixResolve;
        private static int s_HdrMediumSuffixSeedKernel, s_HdrMediumSuffixResolveKernel;
        private static bool s_HdrMediumSuffixLoadAttempted;

        private static bool TryRecordHdrMediumSuffix(CommandBuffer cmd, int mip4,
            Texture2D destination, AstcGlesMipTailTransfer tail, uint mode)
        {
            if (SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 || !SupportsGuardedMediumEnvironment() ||
                mode != k_ModeHdrRgba || tail == null || !tail.IncludesMip(9) || tail.BlockOffset(9) != 0 ||
                tail.Buffer.count != 2 || SystemInfo.maxComputeWorkGroupSize < 128)
                return false;

            if (!s_HdrMediumSuffixLoadAttempted)
            {
                s_HdrMediumSuffixLoadAttempted = true;
                s_HdrMediumSuffixSeed = Resources.Load<ComputeShader>("AstcHdrMediumAtlasSuffixSeed");
                s_HdrMediumSuffixResolve = Resources.Load<ComputeShader>("AstcHdrMediumAtlasSuffixResolve");
                s_HdrMediumSuffixSeedKernel = FindSupportedHdrKernel(s_HdrMediumSuffixSeed, "EncodeSuffixSeed");
                s_HdrMediumSuffixResolveKernel = FindSupportedHdrKernel(s_HdrMediumSuffixResolve, "ResolveSuffixAlpha");
            }
            if (s_HdrMediumSuffixSeedKernel < 0 || s_HdrMediumSuffixResolveKernel < 0)
                return false;

            var pixels = new RenderTargetIdentifier(s_HdrSuffixPixels);
            var seeds = new RenderTargetIdentifier(s_HdrSuffixSeeds);
            var blocks = new RenderTargetIdentifier(s_HdrFastSuffixBlocks);
            cmd.GetTemporaryRT(s_HdrSuffixPixels, CreateBlockRTDescriptor(64, 11), FilterMode.Point);
            cmd.GetTemporaryRT(s_HdrSuffixSeeds, CreateBlockRTDescriptor(87, 1), FilterMode.Point);
            cmd.GetTemporaryRT(s_HdrFastSuffixBlocks, CreateBlockRTDescriptor(8, 15), FilterMode.Point);
            var seed = s_HdrMediumSuffixSeed;
            int seedKernel = s_HdrMediumSuffixSeedKernel;
            cmd.SetComputeTextureParam(seed, seedKernel, s_PropSourceTex, new RenderTargetIdentifier(mip4));
            cmd.SetComputeTextureParam(seed, seedKernel, s_HdrSuffixPixels, pixels);
            cmd.SetComputeTextureParam(seed, seedKernel, s_HdrSuffixSeeds, seeds);
            cmd.DispatchCompute(seed, seedKernel, 1, 1, 1);

            var resolve = s_HdrMediumSuffixResolve;
            int resolveKernel = s_HdrMediumSuffixResolveKernel;
            cmd.SetComputeIntParam(resolve, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(resolve, s_PropQuality, 1);
            cmd.SetComputeIntParam(resolve, s_PropIsSRGB, 0);
            cmd.SetComputeIntParam(resolve, s_PropUseAlphaWeight, 0);
            cmd.SetComputeTextureParam(resolve, resolveKernel, s_HdrSuffixPixelInput, pixels);
            cmd.SetComputeTextureParam(resolve, resolveKernel, s_HdrSuffixSeedInput, seeds);
            cmd.SetComputeTextureParam(resolve, resolveKernel, s_HdrFastSuffixBlocks, blocks);
            cmd.SetComputeBufferParam(resolve, resolveKernel, s_HdrFastSuffixTiny, tail.Buffer);
            cmd.DispatchCompute(resolve, resolveKernel, 1, 1, 1);
            cmd.ReleaseTemporaryRT(s_HdrSuffixSeeds);
            cmd.ReleaseTemporaryRT(s_HdrSuffixPixels);
            RecordHdrSuffixDelivery(cmd, destination, tail, blocks);
            return true;
        }

        private static void ReleaseHdrFastSuffix()
        {
            s_HdrFastSuffixShader = null;
            s_HdrFastSuffixKernel = -1;
            s_HdrFastSuffixLoadAttempted = false;
            s_HdrMediumSuffixSeed = s_HdrMediumSuffixResolve = null;
            s_HdrMediumSuffixLoadAttempted = false;
        }

        private static bool TryRecordHdrFastSuffix(CommandBuffer cmd, int mip4, Texture2D destination,
            AstcGlesMipTailTransfer tail, uint mode)
        {
            // The caller has selected the existing 1024-square FP16 atlas with calibrated rounding.
#if ASTC_GPU_ACCEPTANCE
            if (DisableHdrFastSuffixForProbe)
                return false;
#endif
            if (SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                tail == null || !tail.IncludesMip(9) || tail.BlockOffset(9) != 0 || tail.Buffer.count != 2 ||
                SystemInfo.maxComputeWorkGroupSize < 128)
                return false;
            if (!s_HdrFastSuffixLoadAttempted)
            {
                s_HdrFastSuffixLoadAttempted = true;
                s_HdrFastSuffixShader = Resources.Load<ComputeShader>("AstcHdrFastAtlasSuffix");
                s_HdrFastSuffixKernel = FindSupportedHdrKernel(s_HdrFastSuffixShader, "EncodeSuffix");
            }
            if (s_HdrFastSuffixKernel < 0)
                return false;

            var shader = s_HdrFastSuffixShader;
            int kernel = s_HdrFastSuffixKernel;
            var blocks = new RenderTargetIdentifier(s_HdrFastSuffixBlocks);
            cmd.GetTemporaryRT(s_HdrFastSuffixBlocks, CreateBlockRTDescriptor(8, 15), FilterMode.Point);
            cmd.SetComputeIntParam(shader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(shader, s_PropQuality, 0);
            cmd.SetComputeIntParam(shader, s_PropIsSRGB, 0);
            cmd.SetComputeIntParam(shader, s_PropUseAlphaWeight, 0);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, new RenderTargetIdentifier(mip4));
            cmd.SetComputeTextureParam(shader, kernel, s_HdrFastSuffixBlocks, blocks);
            cmd.SetComputeBufferParam(shader, kernel, s_HdrFastSuffixTiny, tail.Buffer);
            cmd.DispatchCompute(shader, kernel, 1, 1, 1);
            RecordHdrSuffixDelivery(cmd, destination, tail, blocks);
#if ASTC_GPU_ACCEPTANCE
            ++HdrFastSuffixRecorded;
#endif
            return true;
        }

        private static void RecordHdrSuffixDelivery(CommandBuffer cmd, Texture2D destination,
            AstcGlesMipTailTransfer tail, RenderTargetIdentifier blocks)
        {
            for (int level = 0; level < s_HdrFastSuffixRows.Length; ++level)
            {
                int columns = 8 >> level;
                int row = s_HdrFastSuffixRows[level];
                cmd.CopyTexture(blocks, 0, 0, 0, row, columns, columns, destination, 0, 5 + level, 0, 0);
#if ASTC_GPU_ACCEPTANCE
                RecordStandardChainTexture(cmd, blocks, 5 + level, columns, columns, row);
#endif
            }
#if ASTC_GPU_ACCEPTANCE
            RecordStandardChainTail(cmd, tail.Buffer, 9);
#endif
            tail.RecordUpload(cmd);
            cmd.ReleaseTemporaryRT(s_HdrFastSuffixBlocks);
        }
    }
}

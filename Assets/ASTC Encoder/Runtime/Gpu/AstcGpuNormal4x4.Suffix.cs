using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
#if ASTC_GPU_ACCEPTANCE
        internal static bool DisableNormalSuffixForProbe;
        internal static int NormalSuffixRecordedCount;
#endif
        private static bool s_NormalSuffixAttempted;
        private static ComputeShader s_NormalSuffixShader;
        private static int s_NormalSuffixKernel = -1;
        private static readonly int s_NormalSuffixBlocks = Shader.PropertyToID("_NormalSuffixBlocks");
        private static readonly int[] s_NormalSuffixRows = { 0, 8, 12, 14 };

        private static void ResetNormalSuffix()
        {
            s_NormalSuffixShader = null;
            s_NormalSuffixKernel = -1;
            s_NormalSuffixAttempted = false;
        }

        private static bool CanRecordNormalSuffix()
        {
#if ASTC_GPU_ACCEPTANCE
            if (DisableNormalSuffixForProbe)
                return false;
#endif
            if (!s_NormalSuffixAttempted)
            {
                s_NormalSuffixAttempted = true;
                if (SystemInfo.deviceModel != "Xiaomi 23127PN0CC" ||
                    SystemInfo.graphicsDeviceVersion != "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)")
                    return false;
                s_NormalSuffixShader = Resources.Load<ComputeShader>("AstcNormalFastMipSuffix");
                s_NormalSuffixKernel = FindSupportedHdrKernel(s_NormalSuffixShader, "EncodeNormalSuffix");
            }
            return s_NormalSuffixKernel >= 0;
        }

        private static void RecordNormalSuffix(CommandBuffer cmd, RenderTargetIdentifier source,
            Texture2D destination, AstcGlesMipTailTransfer tail)
        {
#if ASTC_GPU_ACCEPTANCE
            ++NormalSuffixRecordedCount;
#endif
            var atlas = new RenderTargetIdentifier(s_NormalSuffixBlocks);
            cmd.GetTemporaryRT(s_NormalSuffixBlocks, CreateBlockRTDescriptor(8, 15), FilterMode.Point);
            cmd.SetComputeTextureParam(s_NormalSuffixShader, s_NormalSuffixKernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_NormalSuffixShader, s_NormalSuffixKernel, s_NormalSuffixBlocks, atlas);
            cmd.SetComputeBufferParam(s_NormalSuffixShader, s_NormalSuffixKernel, s_TerminalNormalTail, tail.Buffer);
            cmd.DispatchCompute(s_NormalSuffixShader, s_NormalSuffixKernel, 1, 1, 1);
            for (int mip = 0; mip < 4; ++mip)
            {
                int columns = 8 >> mip;
                int row = s_NormalSuffixRows[mip];
                cmd.CopyTexture(atlas, 0, 0, 0, row, columns, columns, destination, 0, mip + 5, 0, 0);
#if ASTC_GPU_ACCEPTANCE
                RecordStandardChainTexture(cmd, atlas, mip + 5, columns, columns, row);
#endif
            }
#if ASTC_GPU_ACCEPTANCE
            RecordStandardChainTail(cmd, tail.Buffer, 9);
#endif
            cmd.ReleaseTemporaryRT(s_NormalSuffixBlocks);
        }

    }
}

using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const string k_LdrMediumSuffixShader = "AstcGpuEncoder_LdrMediumSuffix4x4";
        private static readonly int s_LdrMediumSuffixBlocks = Shader.PropertyToID("_SuffixBlocks");
        private static readonly int s_LdrMediumSuffixTiny = Shader.PropertyToID("_SuffixTiny");
        private static readonly int[] s_LdrMediumSuffixRows = { 0, 8, 12, 14 };
        private static ComputeShader s_LdrMediumSuffix;
        private static int s_LdrMediumSuffixKernel = -1;
        private static bool s_LdrMediumSuffixAttempted;

        private static void ReleaseLdrMediumSuffix()
        {
            s_LdrMediumSuffix = null;
            s_LdrMediumSuffixKernel = -1;
            s_LdrMediumSuffixAttempted = false;
        }

        private static bool CanRecordLdrMediumSuffix(Texture source, Texture2D destination, TextureType textureType,
            BlockSize block, uint qualityTier, uint mode, bool alphaWeight, int mipCount, int refinementKernel,
            AstcGlesMipTailTransfer tail)
        {
            if (SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 || !SupportsGuardedMediumEnvironment() ||
                !AstcStripConfig.IsMediumQualityEnabled || source is not Texture2D ||
                source.graphicsFormat != GraphicsFormat.R8G8B8A8_SRGB || source.width != 1024 || source.height != 1024 ||
                destination.graphicsFormat != GraphicsFormat.RGBA_ASTC4X4_SRGB ||
                textureType != TextureType.Default || block != AstcEnumValues.Block4x4 ||
                qualityTier != 1u || mode != k_ModeLdrRgba || alphaWeight || mipCount != 11 || refinementKernel >= 0 ||
                tail == null || !tail.IncludesMip(9) || !tail.IncludesMip(10) || tail.BlockOffset(9) != 0 ||
                tail.BlockOffset(10) != 1 || tail.Buffer.count != 2 || SystemInfo.maxComputeWorkGroupSize < 128 ||
                !IsLoadStoreSupported(GraphicsFormat.R16G16B16A16_SFloat) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            if (!s_LdrMediumSuffixAttempted)
            {
                s_LdrMediumSuffixAttempted = true;
                s_LdrMediumSuffix = Resources.Load<ComputeShader>(k_LdrMediumSuffixShader);
                s_LdrMediumSuffixKernel = FindSupportedHdrKernel(s_LdrMediumSuffix, "EncodeMed");
            }
            return s_LdrMediumSuffixKernel >= 0;
        }

        private static void RecordLdrMediumSuffix(CommandBuffer cmd, RenderTargetIdentifier mip4,
            Texture2D destination, AstcGlesMipTailTransfer tail)
        {
            var atlas = new RenderTargetIdentifier(s_LdrMediumSuffixBlocks);
            var shader = s_LdrMediumSuffix;
            int kernel = s_LdrMediumSuffixKernel;
            cmd.GetTemporaryRT(s_LdrMediumSuffixBlocks, CreateBlockRTDescriptor(8, 15), FilterMode.Point);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, mip4);
            cmd.SetComputeTextureParam(shader, kernel, s_LdrMediumSuffixBlocks, atlas);
            cmd.SetComputeBufferParam(shader, kernel, s_LdrMediumSuffixTiny, tail.Buffer);
            cmd.DispatchCompute(shader, kernel, 1, 1, 1);
            for (int level = 0; level < s_LdrMediumSuffixRows.Length; ++level)
            {
                int columns = 8 >> level;
                int inputY = s_LdrMediumSuffixRows[level];
                cmd.CopyTexture(atlas, 0, 0, 0, inputY, columns, columns, destination, 0, level + 5, 0, 0);
#if ASTC_GPU_ACCEPTANCE
                RecordStandardChainTexture(cmd, atlas, level + 5, columns, columns, inputY);
#endif
            }
#if ASTC_GPU_ACCEPTANCE
            RecordStandardChainTail(cmd, tail.Buffer, 9);
#endif
            cmd.ReleaseTemporaryRT(s_LdrMediumSuffixBlocks);
        }
    }
}

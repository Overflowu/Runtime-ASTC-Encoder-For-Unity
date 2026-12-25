using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr8MipAtlasShader;
        private static int s_M8Enc1To4RgbaSrgb = -1, s_M8Enc1To4RgbaLin = -1;
        private static int s_M8Enc1To4RgbaSrgbTail = -1, s_M8Enc1To4RgbaLinTail = -1;
        private static int s_M8Enc1To4Norm = -1, s_M8Enc1To4NormTail = -1;
        private static int s_M8Enc5To10Rgba = -1, s_M8Enc5To10RgbaTail = -1;
        private static int s_M8Enc5To10Norm = -1, s_M8Enc5To10NormTail = -1;
        private static bool s_Ldr8MipAtlasAttempted;

        private static readonly int s_PropEightMipBlockAtlas = Shader.PropertyToID("_EightMipBlockAtlas");
        private static readonly int s_PropEightMipTailBlocks = Shader.PropertyToID("_EightMipTailBlocks");
        private static readonly int[] s_PropEightMipBlks =
        {
            Shader.PropertyToID("_EightMipBlk1"),
            Shader.PropertyToID("_EightMipBlk2"),
            Shader.PropertyToID("_EightMipBlk3"),
            Shader.PropertyToID("_EightMipBlk4"),
            Shader.PropertyToID("_EightMipBlk5"),
            Shader.PropertyToID("_EightMipBlk6"),
            Shader.PropertyToID("_EightMipBlk7"),
            Shader.PropertyToID("_EightMipBlk8"),
            Shader.PropertyToID("_EightMipBlk9"),
            Shader.PropertyToID("_EightMipBlk10"),
        };

        private static readonly (int mip, int x, int y, int cols)[] s_EightMipAtlasRects =
        {
            (1,  0,  0, 64),
            (2,  0, 64, 32),
            (3, 32, 64, 16),
            (4, 48, 64,  8),
            (5, 56, 64,  4),
            (6, 56, 68,  2),
            (7, 58, 68,  1),
            (8, 59, 68,  1),
            (9, 58, 69,  1),
            (10,59, 69,  1),
        };

        private static bool EnsureEightLdrMipAtlasLoaded(uint mode, bool isSRGB, bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr8MipAtlasAttempted)
            {
                s_Ldr8MipAtlasAttempted = true;
                s_Ldr8MipAtlasShader = Resources.Load<ComputeShader>("AstcLdr8MipAtlas");
                if (s_Ldr8MipAtlasShader != null)
                {
                    s_M8Enc1To4RgbaSrgb = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode1To4_Rgba_Srgb");
                    s_M8Enc1To4RgbaLin = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode1To4_Rgba_Lin");
                    s_M8Enc1To4RgbaSrgbTail = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode1To4_Rgba_Srgb_Tail");
                    s_M8Enc1To4RgbaLinTail = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode1To4_Rgba_Lin_Tail");
                    s_M8Enc1To4Norm = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode1To4_Norm");
                    s_M8Enc1To4NormTail = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode1To4_Norm_Tail");
                    s_M8Enc5To10Rgba = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode5To10_Rgba");
                    s_M8Enc5To10RgbaTail = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode5To10_Rgba_Tail");
                    s_M8Enc5To10Norm = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode5To10_Norm");
                    s_M8Enc5To10NormTail = FindSupportedHdrKernel(s_Ldr8MipAtlasShader, "EightMipEncode5To10_Norm_Tail");
                }
            }

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M8Enc1To4NormTail : s_M8Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M8Enc1To4RgbaSrgbTail : s_M8Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M8Enc1To4RgbaLinTail : s_M8Enc1To4RgbaLin));
            int kSmall = isNorm ? (hasTail ? s_M8Enc5To10NormTail : s_M8Enc5To10Norm)
                                : (hasTail ? s_M8Enc5To10RgbaTail : s_M8Enc5To10Rgba);
            return kBig >= 0 && kSmall >= 0;
        }

        private static bool TryRecordEightLdrMipAtlas(
            CommandBuffer cmd,
            Texture source,
            Texture2D dst,
            TextureType textureType,
            BlockSize blockSize,
            uint mode,
            bool isSRGB,
            bool useAlphaWeight,
            int mipCount,
            AstcGlesMipTailTransfer glesTail)
        {
            if (blockSize != AstcEnumValues.Block8x8 || mode > k_ModeLdrNormal ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            bool hasTail = (glesTail != null);
            if (hasTail)
            {
                if (!glesTail.IncludesMip(8) || glesTail.BlockOffset(8) != 0 ||
                    !glesTail.IncludesMip(9) || glesTail.BlockOffset(9) != 1 ||
                    !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 2)
                    return false;
            }
            if (!EnsureEightLdrMipAtlasLoaded(mode, isSRGB, hasTail))
                return false;

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M8Enc1To4NormTail : s_M8Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M8Enc1To4RgbaSrgbTail : s_M8Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M8Enc1To4RgbaLinTail : s_M8Enc1To4RgbaLin));
            int kSmall = isNorm ? (hasTail ? s_M8Enc5To10NormTail : s_M8Enc5To10Norm)
                                : (hasTail ? s_M8Enc5To10RgbaTail : s_M8Enc5To10Rgba);

            cmd.SetComputeIntParam(s_Ldr8MipAtlasShader, s_PropMode, (int)mode);

            if (hasTail)
            {
                cmd.GetTemporaryRT(s_PropEightMipBlockAtlas, CreateBlockRTDescriptor(64, 96), FilterMode.Point);
                var blkAtlas = new RenderTargetIdentifier(s_PropEightMipBlockAtlas);

                cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kBig, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kBig, s_PropEightMipBlockAtlas, blkAtlas);
                cmd.DispatchCompute(s_Ldr8MipAtlasShader, kBig, 8, 12, 1);

                cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kSmall, s_PropSourceTex, source);
                cmd.SetComputeIntParam(s_Ldr8MipAtlasShader, s_PropSixPassParam, isSRGB ? 1 : 0);
                cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kSmall, s_PropEightMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Ldr8MipAtlasShader, kSmall, s_PropEightMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Ldr8MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < 7; ++i)
                {
                    var r = s_EightMipAtlasRects[i];
                    cmd.CopyTexture(blkAtlas, 0, 0, r.x, r.y, r.cols, r.cols, dst, 0, r.mip, 0, 0);
                }

                cmd.ReleaseTemporaryRT(s_PropEightMipBlockAtlas);
            }
            else
            {
                for (int i = 0; i < s_EightMipAtlasRects.Length; ++i)
                {
                    int cols = s_EightMipAtlasRects[i].cols;
                    cmd.GetTemporaryRT(s_PropEightMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
                }

                cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kBig, s_PropSourceTex, source);
                for (int i = 0; i < 4; ++i)
                    cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kBig, s_PropEightMipBlks[i], new RenderTargetIdentifier(s_PropEightMipBlks[i]));
                cmd.DispatchCompute(s_Ldr8MipAtlasShader, kBig, 8, 12, 1);

                cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kSmall, s_PropSourceTex, source);
                cmd.SetComputeIntParam(s_Ldr8MipAtlasShader, s_PropSixPassParam, isSRGB ? 1 : 0);
                for (int i = 4; i < s_EightMipAtlasRects.Length; ++i)
                    cmd.SetComputeTextureParam(s_Ldr8MipAtlasShader, kSmall, s_PropEightMipBlks[i], new RenderTargetIdentifier(s_PropEightMipBlks[i]));
                cmd.DispatchCompute(s_Ldr8MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < s_EightMipAtlasRects.Length; ++i)
                    cmd.CopyTexture(new RenderTargetIdentifier(s_PropEightMipBlks[i]), 0, 0, dst, 0, s_EightMipAtlasRects[i].mip);

                for (int i = s_EightMipAtlasRects.Length - 1; i >= 0; --i)
                    cmd.ReleaseTemporaryRT(s_PropEightMipBlks[i]);
            }

            return true;
        }

        private static void ReleaseEightLdrMipAtlas()
        {
            s_Ldr8MipAtlasShader = null;
            s_M8Enc1To4RgbaSrgb = s_M8Enc1To4RgbaLin = -1;
            s_M8Enc1To4RgbaSrgbTail = s_M8Enc1To4RgbaLinTail = -1;
            s_M8Enc1To4Norm = s_M8Enc1To4NormTail = -1;
            s_M8Enc5To10Rgba = s_M8Enc5To10RgbaTail = -1;
            s_M8Enc5To10Norm = s_M8Enc5To10NormTail = -1;
            s_Ldr8MipAtlasAttempted = false;
        }
    }
}

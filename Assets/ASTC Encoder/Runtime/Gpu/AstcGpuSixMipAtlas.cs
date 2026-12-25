using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr6MipAtlasShader;
        private static int s_M6Enc1To4RgbaSrgb = -1, s_M6Enc1To4RgbaLin = -1;
        private static int s_M6Enc1To4RgbaSrgbTail = -1, s_M6Enc1To4RgbaLinTail = -1;
        private static int s_M6Enc1To4Norm = -1, s_M6Enc1To4NormTail = -1;
        private static int s_M6Enc5To10Rgba = -1, s_M6Enc5To10RgbaTail = -1;
        private static int s_M6Enc5To10Norm = -1, s_M6Enc5To10NormTail = -1;
        private static bool s_Ldr6MipAtlasAttempted;

        private static readonly int s_PropSixMipBlockAtlas = Shader.PropertyToID("_SixMipBlockAtlas");
        private static readonly int s_PropSixMipTailBlocks = Shader.PropertyToID("_SixMipTailBlocks");
        private static readonly int[] s_PropSixMipBlks =
        {
            Shader.PropertyToID("_SixMipBlk1"),
            Shader.PropertyToID("_SixMipBlk2"),
            Shader.PropertyToID("_SixMipBlk3"),
            Shader.PropertyToID("_SixMipBlk4"),
            Shader.PropertyToID("_SixMipBlk5"),
            Shader.PropertyToID("_SixMipBlk6"),
            Shader.PropertyToID("_SixMipBlk7"),
            Shader.PropertyToID("_SixMipBlk8"),
            Shader.PropertyToID("_SixMipBlk9"),
            Shader.PropertyToID("_SixMipBlk10"),
        };

        private static readonly (int mip, int x, int y, int cols, int fullCols)[] s_SixMipAtlasRects =
        {
            (1,  0,   0, 86, 85),
            (2,  0,  86, 43, 42),
            (3, 43,  86, 22, 21),
            (4, 65,  86, 11, 10),
            (5, 65,  97,  6,  5),
            (6, 65, 103,  3,  2),
            (7, 65, 106,  2,  1),
            (8, 65, 108,  1,  0),
            (9, 65, 109,  1,  0),
            (10,65, 110,  1,  0),
        };

        private static bool EnsureSixLdrMipAtlasLoaded(uint mode, bool isSRGB, bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr6MipAtlasAttempted)
            {
                s_Ldr6MipAtlasAttempted = true;
                s_Ldr6MipAtlasShader = Resources.Load<ComputeShader>("AstcLdr6MipAtlas");
                if (s_Ldr6MipAtlasShader != null)
                {
                    s_M6Enc1To4RgbaSrgb = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode1To4_Rgba_Srgb");
                    s_M6Enc1To4RgbaLin = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode1To4_Rgba_Lin");
                    s_M6Enc1To4RgbaSrgbTail = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode1To4_Rgba_Srgb_Tail");
                    s_M6Enc1To4RgbaLinTail = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode1To4_Rgba_Lin_Tail");
                    s_M6Enc1To4Norm = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode1To4_Norm");
                    s_M6Enc1To4NormTail = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode1To4_Norm_Tail");
                    s_M6Enc5To10Rgba = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode5To10_Rgba");
                    s_M6Enc5To10RgbaTail = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode5To10_Rgba_Tail");
                    s_M6Enc5To10Norm = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode5To10_Norm");
                    s_M6Enc5To10NormTail = FindSupportedHdrKernel(s_Ldr6MipAtlasShader, "SixMipEncode5To10_Norm_Tail");
                }
            }

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M6Enc1To4NormTail : s_M6Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M6Enc1To4RgbaSrgbTail : s_M6Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M6Enc1To4RgbaLinTail : s_M6Enc1To4RgbaLin));
            int kSmall = isNorm ? (hasTail ? s_M6Enc5To10NormTail : s_M6Enc5To10Norm)
                                : (hasTail ? s_M6Enc5To10RgbaTail : s_M6Enc5To10Rgba);
            return kBig >= 0 && kSmall >= 0;
        }

        private static bool TryRecordSixLdrMipAtlas(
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
            if (blockSize != AstcEnumValues.Block6x6 || mode > k_ModeLdrNormal ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            bool hasTail = (glesTail != null);
            if (hasTail)
            {
                if (!glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 341 ||
                    !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 682)
                    return false;
            }
            if (!EnsureSixLdrMipAtlasLoaded(mode, isSRGB, hasTail))
                return false;

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M6Enc1To4NormTail : s_M6Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M6Enc1To4RgbaSrgbTail : s_M6Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M6Enc1To4RgbaLinTail : s_M6Enc1To4RgbaLin));
            int kSmall = isNorm ? (hasTail ? s_M6Enc5To10NormTail : s_M6Enc5To10Norm)
                                : (hasTail ? s_M6Enc5To10RgbaTail : s_M6Enc5To10Rgba);

            if (hasTail)
            {
                cmd.GetTemporaryRT(s_PropSixMipBlockAtlas, CreateBlockRTDescriptor(86, 129), FilterMode.Point);
                var blkAtlas = new RenderTargetIdentifier(s_PropSixMipBlockAtlas);

                cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kBig, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kBig, s_PropSixMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Ldr6MipAtlasShader, kBig, s_PropSixMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Ldr6MipAtlasShader, kBig, 11, 17, 1);

                cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kSmall, s_PropSourceTex, source);
                cmd.SetComputeIntParam(s_Ldr6MipAtlasShader, s_PropSixPassParam, isSRGB ? 1 : 0);
                cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kSmall, s_PropSixMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Ldr6MipAtlasShader, kSmall, s_PropSixMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Ldr6MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < s_SixMipAtlasRects.Length; ++i)
                {
                    var r = s_SixMipAtlasRects[i];
                    if (r.fullCols > 0)
                        cmd.CopyTexture(blkAtlas, 0, 0, r.x, r.y, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
                }

                cmd.ReleaseTemporaryRT(s_PropSixMipBlockAtlas);
            }
            else
            {
                for (int i = 0; i < s_SixMipAtlasRects.Length; ++i)
                {
                    int cols = s_SixMipAtlasRects[i].cols;
                    cmd.GetTemporaryRT(s_PropSixMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
                }

                cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kBig, s_PropSourceTex, source);
                for (int i = 0; i < 4; ++i)
                    cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kBig, s_PropSixMipBlks[i], new RenderTargetIdentifier(s_PropSixMipBlks[i]));
                cmd.DispatchCompute(s_Ldr6MipAtlasShader, kBig, 11, 17, 1);

                cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kSmall, s_PropSourceTex, source);
                cmd.SetComputeIntParam(s_Ldr6MipAtlasShader, s_PropSixPassParam, isSRGB ? 1 : 0);
                for (int i = 4; i < s_SixMipAtlasRects.Length; ++i)
                    cmd.SetComputeTextureParam(s_Ldr6MipAtlasShader, kSmall, s_PropSixMipBlks[i], new RenderTargetIdentifier(s_PropSixMipBlks[i]));
                cmd.DispatchCompute(s_Ldr6MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < s_SixMipAtlasRects.Length; ++i)
                    cmd.CopyTexture(new RenderTargetIdentifier(s_PropSixMipBlks[i]), 0, 0, dst, 0, s_SixMipAtlasRects[i].mip);

                for (int i = s_SixMipAtlasRects.Length - 1; i >= 0; --i)
                    cmd.ReleaseTemporaryRT(s_PropSixMipBlks[i]);
            }

            return true;
        }

        private static void ReleaseSixLdrMipAtlas()
        {
            s_Ldr6MipAtlasShader = null;
            s_M6Enc1To4RgbaSrgb = s_M6Enc1To4RgbaLin = -1;
            s_M6Enc1To4RgbaSrgbTail = s_M6Enc1To4RgbaLinTail = -1;
            s_M6Enc1To4Norm = s_M6Enc1To4NormTail = -1;
            s_M6Enc5To10Rgba = s_M6Enc5To10RgbaTail = -1;
            s_M6Enc5To10Norm = s_M6Enc5To10NormTail = -1;
            s_Ldr6MipAtlasAttempted = false;
        }
    }
}

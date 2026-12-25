using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr5MipAtlasShader;
        private static int s_M5Enc1To4RgbaSrgb = -1, s_M5Enc1To4RgbaLin = -1;
        private static int s_M5Enc1To4RgbaSrgbTail = -1, s_M5Enc1To4RgbaLinTail = -1;
        private static int s_M5Enc1To4Norm = -1, s_M5Enc1To4NormTail = -1;
        private static int s_M5Enc5To10Rgba = -1, s_M5Enc5To10Norm = -1;
        private static bool s_Ldr5MipAtlasAttempted;

        private static readonly int s_PropFiveMipBlockAtlas = Shader.PropertyToID("_FiveMipBlockAtlas");
        private static readonly int s_PropFiveMipTailBlocks = Shader.PropertyToID("_FiveMipTailBlocks");
        private static readonly int[] s_PropFiveMipBlks =
        {
            Shader.PropertyToID("_FiveMipBlk1"),
            Shader.PropertyToID("_FiveMipBlk2"),
            Shader.PropertyToID("_FiveMipBlk3"),
            Shader.PropertyToID("_FiveMipBlk4"),
            Shader.PropertyToID("_FiveMipBlk5"),
            Shader.PropertyToID("_FiveMipBlk6"),
            Shader.PropertyToID("_FiveMipBlk7"),
            Shader.PropertyToID("_FiveMipBlk8"),
            Shader.PropertyToID("_FiveMipBlk9"),
            Shader.PropertyToID("_FiveMipBlk10"),
        };

        private static readonly (int mip, int cols, int fullCols, int ax, int ay)[] s_FiveMipAtlasRects =
        {
            (1, 103, 102,  0,   0),
            (2,  52,  51,  0, 102),
            (3,  26,  25, 51, 102),
            (4,  13,  12, 76, 102),
            (5,   7,   6, 88, 102),
            (6,   4,   3, 94, 102),
            (7,   2,   1, 97, 102),
            (8,   1,   0,  0,   0),
            (9,   1,   0,  0,   0),
            (10,  1,   0,  0,   0),
        };

        private static bool EnsureFiveLdrMipAtlasLoaded(uint mode, bool isSRGB, bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr5MipAtlasAttempted)
            {
                s_Ldr5MipAtlasAttempted = true;
                s_Ldr5MipAtlasShader = Resources.Load<ComputeShader>("AstcLdr5MipAtlas");
                if (s_Ldr5MipAtlasShader != null)
                {
                    s_M5Enc1To4RgbaSrgb = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode1To4_Rgba_Srgb");
                    s_M5Enc1To4RgbaLin = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode1To4_Rgba_Lin");
                    s_M5Enc1To4RgbaSrgbTail = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode1To4_Rgba_Srgb_Tail");
                    s_M5Enc1To4RgbaLinTail = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode1To4_Rgba_Lin_Tail");
                    s_M5Enc1To4Norm = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode1To4_Norm");
                    s_M5Enc1To4NormTail = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode1To4_Norm_Tail");
                    s_M5Enc5To10Rgba = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode5To10_Rgba");
                    s_M5Enc5To10Norm = FindSupportedHdrKernel(s_Ldr5MipAtlasShader, "FiveMipEncode5To10_Norm");
                }
            }

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M5Enc1To4NormTail : s_M5Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M5Enc1To4RgbaSrgbTail : s_M5Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M5Enc1To4RgbaLinTail : s_M5Enc1To4RgbaLin));
            if (hasTail)
                return kBig >= 0;
            int kSmall = isNorm ? s_M5Enc5To10Norm : s_M5Enc5To10Rgba;
            return kBig >= 0 && kSmall >= 0;
        }

        private static bool TryRecordFiveLdrMipAtlas(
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
            if (blockSize != AstcEnumValues.Block5x5 || mode > k_ModeLdrNormal ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            bool hasTail = (glesTail != null);
            if (hasTail)
            {
                if (!glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 409 ||
                    !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 818)
                    return false;
            }
            if (!EnsureFiveLdrMipAtlasLoaded(mode, isSRGB, hasTail))
                return false;

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M5Enc1To4NormTail : s_M5Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M5Enc1To4RgbaSrgbTail : s_M5Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M5Enc1To4RgbaLinTail : s_M5Enc1To4RgbaLin));

            cmd.SetComputeIntParam(s_Ldr5MipAtlasShader, s_PropMode, (int)mode);

            if (hasTail)
            {
                // Single fused dispatch for all mips 1..10 on OpenGLES3!
                cmd.GetTemporaryRT(s_PropFiveMipBlockAtlas, CreateBlockRTDescriptor(102, 153), FilterMode.Point);
                var blkAtlas = new RenderTargetIdentifier(s_PropFiveMipBlockAtlas);

                cmd.SetComputeTextureParam(s_Ldr5MipAtlasShader, kBig, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr5MipAtlasShader, kBig, s_PropFiveMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Ldr5MipAtlasShader, kBig, s_PropFiveMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Ldr5MipAtlasShader, kBig, 13, 20, 1);

                for (int i = 0; i < 7; ++i)
                {
                    var r = s_FiveMipAtlasRects[i];
                    cmd.CopyTexture(blkAtlas, 0, 0, r.ax, r.ay, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
                }

                cmd.ReleaseTemporaryRT(s_PropFiveMipBlockAtlas);
            }
            else
            {
                int kSmall = isNorm ? s_M5Enc5To10Norm : s_M5Enc5To10Rgba;
                for (int i = 0; i < s_FiveMipAtlasRects.Length; ++i)
                {
                    int cols = s_FiveMipAtlasRects[i].cols;
                    cmd.GetTemporaryRT(s_PropFiveMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
                }

                cmd.SetComputeTextureParam(s_Ldr5MipAtlasShader, kBig, s_PropSourceTex, source);
                for (int i = 0; i < 4; ++i)
                    cmd.SetComputeTextureParam(s_Ldr5MipAtlasShader, kBig, s_PropFiveMipBlks[i], new RenderTargetIdentifier(s_PropFiveMipBlks[i]));
                cmd.DispatchCompute(s_Ldr5MipAtlasShader, kBig, 13, 20, 1);

                cmd.SetComputeTextureParam(s_Ldr5MipAtlasShader, kSmall, s_PropSourceTex, source);
                cmd.SetComputeIntParam(s_Ldr5MipAtlasShader, s_PropSixPassParam, isSRGB ? 1 : 0);
                for (int i = 4; i < s_FiveMipAtlasRects.Length; ++i)
                    cmd.SetComputeTextureParam(s_Ldr5MipAtlasShader, kSmall, s_PropFiveMipBlks[i], new RenderTargetIdentifier(s_PropFiveMipBlks[i]));
                cmd.DispatchCompute(s_Ldr5MipAtlasShader, kSmall, 2, 1, 1);

                for (int i = 0; i < s_FiveMipAtlasRects.Length; ++i)
                    cmd.CopyTexture(new RenderTargetIdentifier(s_PropFiveMipBlks[i]), 0, 0, dst, 0, s_FiveMipAtlasRects[i].mip);

                for (int i = s_FiveMipAtlasRects.Length - 1; i >= 0; --i)
                    cmd.ReleaseTemporaryRT(s_PropFiveMipBlks[i]);
            }

            return true;
        }

        private static void ReleaseFiveLdrMipAtlas()
        {
            s_Ldr5MipAtlasShader = null;
            s_M5Enc1To4RgbaSrgb = s_M5Enc1To4RgbaLin = -1;
            s_M5Enc1To4RgbaSrgbTail = s_M5Enc1To4RgbaLinTail = -1;
            s_M5Enc1To4Norm = s_M5Enc1To4NormTail = -1;
            s_M5Enc5To10Rgba = s_M5Enc5To10Norm = -1;
            s_Ldr5MipAtlasAttempted = false;
        }
    }
}

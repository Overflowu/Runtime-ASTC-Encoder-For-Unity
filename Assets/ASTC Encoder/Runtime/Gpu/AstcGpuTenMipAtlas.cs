using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr10MipAtlasShader;
        private static int s_M10Enc1To4RgbaSrgb = -1, s_M10Enc1To4RgbaLin = -1;
        private static int s_M10Enc1To4RgbaSrgbTail = -1, s_M10Enc1To4RgbaLinTail = -1;
        private static int s_M10Enc1To4Norm = -1, s_M10Enc1To4NormTail = -1;
        private static int s_M10Enc5To10Rgba = -1, s_M10Enc5To10Norm = -1;
        private static bool s_Ldr10MipAtlasAttempted;
        private static RenderTexture s_TenLdrGlesAtlasRT;

        private static readonly int s_PropTenMipBlockAtlas = Shader.PropertyToID("_TenMipBlockAtlas");
        private static readonly int s_PropTenMipTailBlocks = Shader.PropertyToID("_TenMipTailBlocks");
        private static readonly int[] s_PropTenMipBlks =
        {
            Shader.PropertyToID("_TenMipBlk1"),
            Shader.PropertyToID("_TenMipBlk2"),
            Shader.PropertyToID("_TenMipBlk3"),
            Shader.PropertyToID("_TenMipBlk4"),
            Shader.PropertyToID("_TenMipBlk5"),
            Shader.PropertyToID("_TenMipBlk6"),
            Shader.PropertyToID("_TenMipBlk7"),
            Shader.PropertyToID("_TenMipBlk8"),
            Shader.PropertyToID("_TenMipBlk9"),
            Shader.PropertyToID("_TenMipBlk10"),
        };

        private static readonly (int mip, int cols, int fullCols, int ax, int ay)[] s_TenMipAtlasRects =
        {
            (1, 52, 51,  0,  0),
            (2, 26, 25,  0, 51),
            (3, 13, 12, 25, 51),
            (4,  7,  6, 37, 51),
            (5,  4,  3, 43, 51),
            (6,  2,  1, 46, 51),
            (7,  1,  0,  0,  0),
            (8,  1,  0,  0,  0),
            (9,  1,  0,  0,  0),
            (10, 1,  0,  0,  0),
        };

        private static bool EnsureTenLdrMipAtlasLoaded(uint mode, bool isSRGB, bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr10MipAtlasAttempted)
            {
                s_Ldr10MipAtlasAttempted = true;
                s_Ldr10MipAtlasShader = Resources.Load<ComputeShader>("AstcLdr10MipAtlas");
                if (s_Ldr10MipAtlasShader != null)
                {
                    s_M10Enc1To4RgbaSrgb = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode1To4_Rgba_Srgb");
                    s_M10Enc1To4RgbaLin = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode1To4_Rgba_Lin");
                    s_M10Enc1To4RgbaSrgbTail = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode1To4_Rgba_Srgb_Tail");
                    s_M10Enc1To4RgbaLinTail = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode1To4_Rgba_Lin_Tail");
                    s_M10Enc1To4Norm = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode1To4_Norm");
                    s_M10Enc1To4NormTail = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode1To4_Norm_Tail");
                    s_M10Enc5To10Rgba = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode5To10_Rgba");
                    s_M10Enc5To10Norm = FindSupportedHdrKernel(s_Ldr10MipAtlasShader, "TenMipEncode5To10_Norm");
                }
            }

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M10Enc1To4NormTail : s_M10Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M10Enc1To4RgbaSrgbTail : s_M10Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M10Enc1To4RgbaLinTail : s_M10Enc1To4RgbaLin));
            if (hasTail)
                return kBig >= 0;
            int kSmall = isNorm ? s_M10Enc5To10Norm : s_M10Enc5To10Rgba;
            return kBig >= 0 && kSmall >= 0;
        }

        private static bool EnsureTenLdrGlesAtlasRT()
        {
            if (s_TenLdrGlesAtlasRT != null && s_TenLdrGlesAtlasRT.IsCreated())
                return true;
            if (s_TenLdrGlesAtlasRT != null)
            {
                s_TenLdrGlesAtlasRT.Release();
                Object.Destroy(s_TenLdrGlesAtlasRT);
                s_TenLdrGlesAtlasRT = null;
            }
            var rt = new RenderTexture(CreateBlockRTDescriptor(51, 76))
            {
                filterMode = FilterMode.Point,
                hideFlags = HideFlags.HideAndDontSave,
            };
            if (!rt.Create())
            {
                Object.Destroy(rt);
                return false;
            }
            s_TenLdrGlesAtlasRT = rt;
            return true;
        }

        private static bool TryRecordTenLdrMipAtlas(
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
            if (blockSize != AstcEnumValues.Block10x10 || mode > k_ModeLdrNormal ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            bool hasTail = (glesTail != null);
            if (hasTail)
            {
                if (!glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 205 ||
                    !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 410)
                    return false;
                if (!EnsureTenLdrGlesAtlasRT())
                    return false;
            }
            if (!EnsureTenLdrMipAtlasLoaded(mode, isSRGB, hasTail))
                return false;

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M10Enc1To4NormTail : s_M10Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M10Enc1To4RgbaSrgbTail : s_M10Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M10Enc1To4RgbaLinTail : s_M10Enc1To4RgbaLin));

            cmd.SetComputeIntParam(s_Ldr10MipAtlasShader, s_PropMode, (int)mode);

            if (hasTail)
            {
                // Single fused dispatch for all mips 1..10 on OpenGLES3!
                var blkAtlas = new RenderTargetIdentifier(s_TenLdrGlesAtlasRT);
                cmd.SetComputeTextureParam(s_Ldr10MipAtlasShader, kBig, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr10MipAtlasShader, kBig, s_PropTenMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Ldr10MipAtlasShader, kBig, s_PropTenMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Ldr10MipAtlasShader, kBig, 7, 10, 1);

                for (int i = 0; i < 6; ++i)
                {
                    var r = s_TenMipAtlasRects[i];
                    cmd.CopyTexture(blkAtlas, 0, 0, r.ax, r.ay, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
                }
            }
            else
            {
                int kSmall = isNorm ? s_M10Enc5To10Norm : s_M10Enc5To10Rgba;
                for (int i = 0; i < s_TenMipAtlasRects.Length; ++i)
                {
                    int cols = s_TenMipAtlasRects[i].cols;
                    cmd.GetTemporaryRT(s_PropTenMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
                }

                cmd.SetComputeTextureParam(s_Ldr10MipAtlasShader, kBig, s_PropSourceTex, source);
                for (int i = 0; i < 4; ++i)
                    cmd.SetComputeTextureParam(s_Ldr10MipAtlasShader, kBig, s_PropTenMipBlks[i], new RenderTargetIdentifier(s_PropTenMipBlks[i]));
                cmd.DispatchCompute(s_Ldr10MipAtlasShader, kBig, 7, 10, 1);

                cmd.SetComputeTextureParam(s_Ldr10MipAtlasShader, kSmall, s_PropSourceTex, source);
                cmd.SetComputeIntParam(s_Ldr10MipAtlasShader, s_PropSixPassParam, isSRGB ? 1 : 0);
                for (int i = 4; i < s_TenMipAtlasRects.Length; ++i)
                    cmd.SetComputeTextureParam(s_Ldr10MipAtlasShader, kSmall, s_PropTenMipBlks[i], new RenderTargetIdentifier(s_PropTenMipBlks[i]));
                cmd.DispatchCompute(s_Ldr10MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < s_TenMipAtlasRects.Length; ++i)
                    cmd.CopyTexture(new RenderTargetIdentifier(s_PropTenMipBlks[i]), 0, 0, dst, 0, s_TenMipAtlasRects[i].mip);

                for (int i = s_TenMipAtlasRects.Length - 1; i >= 0; --i)
                    cmd.ReleaseTemporaryRT(s_PropTenMipBlks[i]);
            }

            return true;
        }

        private static void ReleaseTenLdrMipAtlas()
        {
            s_Ldr10MipAtlasShader = null;
            s_M10Enc1To4RgbaSrgb = s_M10Enc1To4RgbaLin = -1;
            s_M10Enc1To4RgbaSrgbTail = s_M10Enc1To4RgbaLinTail = -1;
            s_M10Enc1To4Norm = s_M10Enc1To4NormTail = -1;
            s_M10Enc5To10Rgba = s_M10Enc5To10Norm = -1;
            s_Ldr10MipAtlasAttempted = false;
            if (s_TenLdrGlesAtlasRT != null)
            {
                s_TenLdrGlesAtlasRT.Release();
                Object.Destroy(s_TenLdrGlesAtlasRT);
                s_TenLdrGlesAtlasRT = null;
            }
        }
    }
}

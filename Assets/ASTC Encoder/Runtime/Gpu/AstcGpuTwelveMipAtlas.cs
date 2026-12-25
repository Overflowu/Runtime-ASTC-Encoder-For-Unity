using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr12MipAtlasShader;
        private static int s_M12Enc1To4RgbaSrgb = -1, s_M12Enc1To4RgbaLin = -1;
        private static int s_M12Enc1To4RgbaSrgbTail = -1, s_M12Enc1To4RgbaLinTail = -1;
        private static int s_M12Enc1To4Norm = -1, s_M12Enc1To4NormTail = -1;
        private static int s_M12Enc5To10Rgba = -1, s_M12Enc5To10Norm = -1;
        private static bool s_Ldr12MipAtlasAttempted;
        private static RenderTexture s_TwelveLdrGlesAtlasRT;

        private static readonly int s_PropTwelveMipBlockAtlas = Shader.PropertyToID("_TwelveMipBlockAtlas");
        private static readonly int s_PropTwelveMipTailBlocks = Shader.PropertyToID("_TwelveMipTailBlocks");
        private static readonly int[] s_PropTwelveMipBlks =
        {
            Shader.PropertyToID("_TwelveMipBlk1"),
            Shader.PropertyToID("_TwelveMipBlk2"),
            Shader.PropertyToID("_TwelveMipBlk3"),
            Shader.PropertyToID("_TwelveMipBlk4"),
            Shader.PropertyToID("_TwelveMipBlk5"),
            Shader.PropertyToID("_TwelveMipBlk6"),
            Shader.PropertyToID("_TwelveMipBlk7"),
            Shader.PropertyToID("_TwelveMipBlk8"),
            Shader.PropertyToID("_TwelveMipBlk9"),
            Shader.PropertyToID("_TwelveMipBlk10"),
        };

        private static readonly (int mip, int cols, int fullCols, int ax, int ay)[] s_TwelveMipAtlasRects =
        {
            (1, 43, 42,  0,  0),
            (2, 22, 21,  0, 42),
            (3, 11, 10, 21, 42),
            (4,  6,  5, 31, 42),
            (5,  3,  2, 36, 42),
            (6,  2,  1, 38, 42),
            (7,  1,  0,  0,  0),
            (8,  1,  0,  0,  0),
            (9,  1,  0,  0,  0),
            (10, 1,  0,  0,  0),
        };

        private static bool EnsureTwelveLdrMipAtlasLoaded(uint mode, bool isSRGB, bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr12MipAtlasAttempted)
            {
                s_Ldr12MipAtlasAttempted = true;
                s_Ldr12MipAtlasShader = Resources.Load<ComputeShader>("AstcLdr12MipAtlas");
                if (s_Ldr12MipAtlasShader != null)
                {
                    s_M12Enc1To4RgbaSrgb = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode1To4_Rgba_Srgb");
                    s_M12Enc1To4RgbaLin = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode1To4_Rgba_Lin");
                    s_M12Enc1To4RgbaSrgbTail = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode1To4_Rgba_Srgb_Tail");
                    s_M12Enc1To4RgbaLinTail = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode1To4_Rgba_Lin_Tail");
                    s_M12Enc1To4Norm = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode1To4_Norm");
                    s_M12Enc1To4NormTail = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode1To4_Norm_Tail");
                    s_M12Enc5To10Rgba = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode5To10_Rgba");
                    s_M12Enc5To10Norm = FindSupportedHdrKernel(s_Ldr12MipAtlasShader, "TwelveMipEncode5To10_Norm");
                }
            }

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M12Enc1To4NormTail : s_M12Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M12Enc1To4RgbaSrgbTail : s_M12Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M12Enc1To4RgbaLinTail : s_M12Enc1To4RgbaLin));
            if (hasTail)
                return kBig >= 0;
            int kSmall = isNorm ? s_M12Enc5To10Norm : s_M12Enc5To10Rgba;
            return kBig >= 0 && kSmall >= 0;
        }

        private static bool EnsureTwelveLdrGlesAtlasRT()
        {
            if (s_TwelveLdrGlesAtlasRT != null && s_TwelveLdrGlesAtlasRT.IsCreated())
                return true;
            if (s_TwelveLdrGlesAtlasRT != null)
            {
                s_TwelveLdrGlesAtlasRT.Release();
                Object.Destroy(s_TwelveLdrGlesAtlasRT);
                s_TwelveLdrGlesAtlasRT = null;
            }
            var rt = new RenderTexture(CreateBlockRTDescriptor(42, 63))
            {
                filterMode = FilterMode.Point,
                hideFlags = HideFlags.HideAndDontSave,
            };
            if (!rt.Create())
            {
                Object.Destroy(rt);
                return false;
            }
            s_TwelveLdrGlesAtlasRT = rt;
            return true;
        }

        private static bool TryRecordTwelveLdrMipAtlas(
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
            if (blockSize != AstcEnumValues.Block12x12 || mode > k_ModeLdrNormal ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            bool hasTail = (glesTail != null);
            if (hasTail)
            {
                if (!glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 171 ||
                    !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 342)
                    return false;
                if (!EnsureTwelveLdrGlesAtlasRT())
                    return false;
            }
            if (!EnsureTwelveLdrMipAtlasLoaded(mode, isSRGB, hasTail))
                return false;

            bool isNorm = (mode == k_ModeLdrNormal);
            int kBig = isNorm ? (hasTail ? s_M12Enc1To4NormTail : s_M12Enc1To4Norm)
                              : (isSRGB ? (hasTail ? s_M12Enc1To4RgbaSrgbTail : s_M12Enc1To4RgbaSrgb)
                                        : (hasTail ? s_M12Enc1To4RgbaLinTail : s_M12Enc1To4RgbaLin));

            cmd.SetComputeIntParam(s_Ldr12MipAtlasShader, s_PropMode, (int)mode);

            if (hasTail)
            {
                // Single fused dispatch for all mips 1..10 on OpenGLES3!
                var blkAtlas = new RenderTargetIdentifier(s_TwelveLdrGlesAtlasRT);
                cmd.SetComputeTextureParam(s_Ldr12MipAtlasShader, kBig, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr12MipAtlasShader, kBig, s_PropTwelveMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Ldr12MipAtlasShader, kBig, s_PropTwelveMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Ldr12MipAtlasShader, kBig, 6, 9, 1);

                for (int i = 0; i < 6; ++i)
                {
                    var r = s_TwelveMipAtlasRects[i];
                    cmd.CopyTexture(blkAtlas, 0, 0, r.ax, r.ay, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
                }
            }
            else
            {
                int kSmall = isNorm ? s_M12Enc5To10Norm : s_M12Enc5To10Rgba;
                for (int i = 0; i < s_TwelveMipAtlasRects.Length; ++i)
                {
                    int cols = s_TwelveMipAtlasRects[i].cols;
                    cmd.GetTemporaryRT(s_PropTwelveMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
                }

                cmd.SetComputeTextureParam(s_Ldr12MipAtlasShader, kBig, s_PropSourceTex, source);
                for (int i = 0; i < 4; ++i)
                    cmd.SetComputeTextureParam(s_Ldr12MipAtlasShader, kBig, s_PropTwelveMipBlks[i], new RenderTargetIdentifier(s_PropTwelveMipBlks[i]));
                cmd.DispatchCompute(s_Ldr12MipAtlasShader, kBig, 6, 9, 1);

                cmd.SetComputeTextureParam(s_Ldr12MipAtlasShader, kSmall, s_PropSourceTex, source);
                cmd.SetComputeIntParam(s_Ldr12MipAtlasShader, s_PropSixPassParam, isSRGB ? 1 : 0);
                for (int i = 4; i < s_TwelveMipAtlasRects.Length; ++i)
                    cmd.SetComputeTextureParam(s_Ldr12MipAtlasShader, kSmall, s_PropTwelveMipBlks[i], new RenderTargetIdentifier(s_PropTwelveMipBlks[i]));
                cmd.DispatchCompute(s_Ldr12MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < s_TwelveMipAtlasRects.Length; ++i)
                    cmd.CopyTexture(new RenderTargetIdentifier(s_PropTwelveMipBlks[i]), 0, 0, dst, 0, s_TwelveMipAtlasRects[i].mip);

                for (int i = s_TwelveMipAtlasRects.Length - 1; i >= 0; --i)
                    cmd.ReleaseTemporaryRT(s_PropTwelveMipBlks[i]);
            }

            return true;
        }

        private static void ReleaseTwelveLdrMipAtlas()
        {
            s_Ldr12MipAtlasShader = null;
            s_M12Enc1To4RgbaSrgb = s_M12Enc1To4RgbaLin = -1;
            s_M12Enc1To4RgbaSrgbTail = s_M12Enc1To4RgbaLinTail = -1;
            s_M12Enc1To4Norm = s_M12Enc1To4NormTail = -1;
            s_M12Enc5To10Rgba = s_M12Enc5To10Norm = -1;
            s_Ldr12MipAtlasAttempted = false;
            if (s_TwelveLdrGlesAtlasRT != null)
            {
                s_TwelveLdrGlesAtlasRT.Release();
                Object.Destroy(s_TwelveLdrGlesAtlasRT);
                s_TwelveLdrGlesAtlasRT = null;
            }
        }
    }
}

using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr8MipAtlasShader;
        private static int s_M8HdrEnc1To4 = -1, s_M8HdrEnc1To4Tail = -1;
        private static int s_M8HdrEnc5To10 = -1, s_M8HdrEnc5To10Tail = -1;
        private static bool s_Hdr8MipAtlasAttempted;

        private static bool EnsureEightHdrMipAtlasLoaded(bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr8MipAtlasAttempted)
            {
                s_Hdr8MipAtlasAttempted = true;
                s_Hdr8MipAtlasShader = Resources.Load<ComputeShader>("AstcHdr8MipAtlas");
                if (s_Hdr8MipAtlasShader != null)
                {
                    s_M8HdrEnc1To4 = FindSupportedHdrKernel(s_Hdr8MipAtlasShader, "EightHdrMipEncode1To4");
                    s_M8HdrEnc1To4Tail = FindSupportedHdrKernel(s_Hdr8MipAtlasShader, "EightHdrMipEncode1To4_Tail");
                    s_M8HdrEnc5To10 = FindSupportedHdrKernel(s_Hdr8MipAtlasShader, "EightHdrMipEncode5To10");
                    s_M8HdrEnc5To10Tail = FindSupportedHdrKernel(s_Hdr8MipAtlasShader, "EightHdrMipEncode5To10_Tail");
                }
            }

            int kBig = hasTail ? s_M8HdrEnc1To4Tail : s_M8HdrEnc1To4;
            int kSmall = hasTail ? s_M8HdrEnc5To10Tail : s_M8HdrEnc5To10;
            return kBig >= 0 && kSmall >= 0;
        }

        private static bool TryRecordEightHdrMipAtlas(
            CommandBuffer cmd,
            Texture source,
            Texture2D dst,
            BlockSize blockSize,
            uint mode,
            bool useAlphaWeight,
            int mipCount,
            AstcGlesMipTailTransfer glesTail)
        {
            if (blockSize != AstcEnumValues.Block8x8 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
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
            if (!EnsureEightHdrMipAtlasLoaded(hasTail))
                return false;

            int kBig = hasTail ? s_M8HdrEnc1To4Tail : s_M8HdrEnc1To4;
            int kSmall = hasTail ? s_M8HdrEnc5To10Tail : s_M8HdrEnc5To10;

            if (hasTail)
            {
                cmd.GetTemporaryRT(s_PropEightMipBlockAtlas, CreateBlockRTDescriptor(64, 96), FilterMode.Point);
                var blkAtlas = new RenderTargetIdentifier(s_PropEightMipBlockAtlas);

                cmd.SetComputeTextureParam(s_Hdr8MipAtlasShader, kBig, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr8MipAtlasShader, kBig, s_PropEightMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Hdr8MipAtlasShader, kBig, s_PropEightMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Hdr8MipAtlasShader, kBig, 8, 12, 1);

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

                cmd.SetComputeTextureParam(s_Hdr8MipAtlasShader, kBig, s_PropSourceTex, source);
                for (int i = 0; i < 4; ++i)
                    cmd.SetComputeTextureParam(s_Hdr8MipAtlasShader, kBig, s_PropEightMipBlks[i], new RenderTargetIdentifier(s_PropEightMipBlks[i]));
                cmd.DispatchCompute(s_Hdr8MipAtlasShader, kBig, 8, 12, 1);

                cmd.SetComputeTextureParam(s_Hdr8MipAtlasShader, kSmall, s_PropSourceTex, source);
                for (int i = 4; i < s_EightMipAtlasRects.Length; ++i)
                    cmd.SetComputeTextureParam(s_Hdr8MipAtlasShader, kSmall, s_PropEightMipBlks[i], new RenderTargetIdentifier(s_PropEightMipBlks[i]));
                cmd.DispatchCompute(s_Hdr8MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < s_EightMipAtlasRects.Length; ++i)
                    cmd.CopyTexture(new RenderTargetIdentifier(s_PropEightMipBlks[i]), 0, 0, dst, 0, s_EightMipAtlasRects[i].mip);

                for (int i = s_EightMipAtlasRects.Length - 1; i >= 0; --i)
                    cmd.ReleaseTemporaryRT(s_PropEightMipBlks[i]);
            }

            return true;
        }

        private static void ReleaseEightHdrMipAtlas()
        {
            s_Hdr8MipAtlasShader = null;
            s_M8HdrEnc1To4 = s_M8HdrEnc1To4Tail = -1;
            s_M8HdrEnc5To10 = s_M8HdrEnc5To10Tail = -1;
            s_Hdr8MipAtlasAttempted = false;
        }
    }
}

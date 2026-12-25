using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr6MipAtlasShader;
        private static int s_M6HdrEnc1To4 = -1, s_M6HdrEnc1To4Tail = -1;
        private static int s_M6HdrEnc5To10 = -1, s_M6HdrEnc5To10Tail = -1;
        private static bool s_Hdr6MipAtlasAttempted;
        private static readonly int s_PropSixMipSrcBlocks = Shader.PropertyToID("_SixMipSrcBlocks");

        private static bool EnsureSixHdrMipAtlasLoaded(bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr6MipAtlasAttempted)
            {
                s_Hdr6MipAtlasAttempted = true;
                s_Hdr6MipAtlasShader = Resources.Load<ComputeShader>("AstcHdr6MipAtlas");
                if (s_Hdr6MipAtlasShader != null)
                {
                    s_M6HdrEnc1To4 = FindSupportedHdrKernel(s_Hdr6MipAtlasShader, "SixHdrMipEncode1To4");
                    s_M6HdrEnc1To4Tail = FindSupportedHdrKernel(s_Hdr6MipAtlasShader, "SixHdrMipEncode1To4_Tail");
                    s_M6HdrEnc5To10 = FindSupportedHdrKernel(s_Hdr6MipAtlasShader, "SixHdrMipEncode5To10");
                    s_M6HdrEnc5To10Tail = FindSupportedHdrKernel(s_Hdr6MipAtlasShader, "SixHdrMipEncode5To10_Tail");
                }
            }

            int kBig = hasTail ? s_M6HdrEnc1To4Tail : s_M6HdrEnc1To4;
            int kSmall = hasTail ? s_M6HdrEnc5To10Tail : s_M6HdrEnc5To10;
            return hasTail ? (kBig >= 0) : (kBig >= 0 && kSmall >= 0);
        }

        private static bool TryRecordSixHdrFullMipGles(
            CommandBuffer cmd,
            Texture source,
            Texture2D dst,
            BlockSize blockSize,
            uint qualityTier,
            uint mode,
            bool useAlphaWeight,
            int mipCount,
            AstcGlesMipTailTransfer glesTail)
        {
            if (glesTail == null || blockSize != AstcEnumValues.Block6x6 ||
                (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                source.dimension != TextureDimension.Tex2D ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!glesTail.IncludesMip(0) || glesTail.BlockOffset(0) != 0 || glesTail.EdgeCount(0) != 341 ||
                glesTail.FullCols(0) != 170 || glesTail.FullRows(0) != 170 ||
                !glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 341 ||
                !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 682)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureSixHdrMipAtlasLoaded(true))
                return false;

            cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(171, 171), FilterMode.Point);
            var tempRT = new RenderTargetIdentifier(s_PropTempBlocksRT);
            if (!TryRecordSixHdr(cmd, source, 0, tempRT, 1024, 1024, 171, 171, blockSize, qualityTier, mode, false, null))
            {
                cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
                return false;
            }

            cmd.GetTemporaryRT(s_PropSixMipBlockAtlas, CreateBlockRTDescriptor(86, 129), FilterMode.Point);
            var blkAtlas = new RenderTargetIdentifier(s_PropSixMipBlockAtlas);

            cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, s_M6HdrEnc1To4Tail, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, s_M6HdrEnc1To4Tail, s_PropSixMipSrcBlocks, tempRT);
            cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, s_M6HdrEnc1To4Tail, s_PropSixMipBlockAtlas, blkAtlas);
            cmd.SetComputeBufferParam(s_Hdr6MipAtlasShader, s_M6HdrEnc1To4Tail, s_PropSixMipTailBlocks, glesTail.Buffer);
            cmd.DispatchCompute(s_Hdr6MipAtlasShader, s_M6HdrEnc1To4Tail, 11, 17, 1);

            cmd.CopyTexture(tempRT, 0, 0, 0, 0, 170, 170, dst, 0, 0, 0, 0);
            for (int i = 0; i < s_SixMipAtlasRects.Length; ++i)
            {
                var r = s_SixMipAtlasRects[i];
                if (r.fullCols > 0)
                    cmd.CopyTexture(blkAtlas, 0, 0, r.x, r.y, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
            }

            cmd.ReleaseTemporaryRT(s_PropSixMipBlockAtlas);
            cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
            glesTail.RecordUpload(cmd);
            return true;
        }

        private static bool TryRecordSixHdrMipAtlas(
            CommandBuffer cmd,
            Texture source,
            Texture2D dst,
            BlockSize blockSize,
            uint mode,
            bool useAlphaWeight,
            int mipCount,
            AstcGlesMipTailTransfer glesTail)
        {
            if (glesTail != null)
                return false;
            if (blockSize != AstcEnumValues.Block6x6 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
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
            if (!EnsureSixHdrMipAtlasLoaded(hasTail))
                return false;

            int kBig = hasTail ? s_M6HdrEnc1To4Tail : s_M6HdrEnc1To4;
            int kSmall = hasTail ? s_M6HdrEnc5To10Tail : s_M6HdrEnc5To10;

            if (hasTail)
            {
                cmd.GetTemporaryRT(s_PropSixMipBlockAtlas, CreateBlockRTDescriptor(86, 129), FilterMode.Point);
                var blkAtlas = new RenderTargetIdentifier(s_PropSixMipBlockAtlas);

                cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, kBig, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, kBig, s_PropSixMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Hdr6MipAtlasShader, kBig, s_PropSixMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Hdr6MipAtlasShader, kBig, 11, 17, 1);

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

                cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, kBig, s_PropSourceTex, source);
                for (int i = 0; i < 4; ++i)
                    cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, kBig, s_PropSixMipBlks[i], new RenderTargetIdentifier(s_PropSixMipBlks[i]));
                cmd.DispatchCompute(s_Hdr6MipAtlasShader, kBig, 11, 17, 1);

                cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, kSmall, s_PropSourceTex, source);
                for (int i = 4; i < s_SixMipAtlasRects.Length; ++i)
                    cmd.SetComputeTextureParam(s_Hdr6MipAtlasShader, kSmall, s_PropSixMipBlks[i], new RenderTargetIdentifier(s_PropSixMipBlks[i]));
                cmd.DispatchCompute(s_Hdr6MipAtlasShader, kSmall, 1, 1, 1);

                for (int i = 0; i < s_SixMipAtlasRects.Length; ++i)
                    cmd.CopyTexture(new RenderTargetIdentifier(s_PropSixMipBlks[i]), 0, 0, dst, 0, s_SixMipAtlasRects[i].mip);

                for (int i = s_SixMipAtlasRects.Length - 1; i >= 0; --i)
                    cmd.ReleaseTemporaryRT(s_PropSixMipBlks[i]);
            }

            return true;
        }

        private static void ReleaseSixHdrMipAtlas()
        {
            s_Hdr6MipAtlasShader = null;
            s_M6HdrEnc1To4 = s_M6HdrEnc1To4Tail = -1;
            s_M6HdrEnc5To10 = s_M6HdrEnc5To10Tail = -1;
            s_Hdr6MipAtlasAttempted = false;
        }
    }
}

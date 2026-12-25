using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr5MipAtlasShader;
        private static int s_M5HdrEnc1To4 = -1, s_M5HdrEnc1To4Tail = -1, s_M5HdrEnc1To4TailFast = -1;
        private static int s_M5HdrEnc5To10 = -1;
        private static bool s_Hdr5MipAtlasAttempted;
        private static readonly int s_PropFiveMipSrcBlocks = Shader.PropertyToID("_FiveMipSrcBlocks");

        private static RenderTexture s_FiveHdrGlesMip0FastRT;
        private static RenderTexture s_FiveHdrGlesMip0FullRT;
        private static RenderTexture s_FiveHdrGlesAtlasRT;

        private static bool EnsureFiveHdrGlesRT(ref RenderTexture rt, int width, int height)
        {
            if (rt != null && rt.IsCreated() && rt.width == width && rt.height == height)
                return true;
            ReleaseFiveHdrGlesRT(ref rt);
            var created = new RenderTexture(CreateBlockRTDescriptor(width, height))
            {
                filterMode = FilterMode.Point,
                hideFlags = HideFlags.HideAndDontSave,
            };
            if (!created.Create())
            {
                Object.DestroyImmediate(created);
                return false;
            }
            rt = created;
            return true;
        }

        private static void ReleaseFiveHdrGlesRT(ref RenderTexture rt)
        {
            if (rt != null)
            {
                rt.Release();
                Object.DestroyImmediate(rt);
                rt = null;
            }
        }

        private static bool EnsureFiveHdrMipAtlasLoaded(bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr5MipAtlasAttempted)
            {
                s_Hdr5MipAtlasAttempted = true;
                s_Hdr5MipAtlasShader = Resources.Load<ComputeShader>("AstcHdr5MipAtlas");
                if (s_Hdr5MipAtlasShader != null)
                {
                    s_M5HdrEnc1To4 = FindSupportedHdrKernel(s_Hdr5MipAtlasShader, "FiveHdrMipEncode1To4");
                    s_M5HdrEnc1To4Tail = FindSupportedHdrKernel(s_Hdr5MipAtlasShader, "FiveHdrMipEncode1To4_Tail");
                    s_M5HdrEnc1To4TailFast = FindSupportedHdrKernel(s_Hdr5MipAtlasShader, "FiveHdrMipEncode1To4_TailFast");
                    s_M5HdrEnc5To10 = FindSupportedHdrKernel(s_Hdr5MipAtlasShader, "FiveHdrMipEncode5To10");
                }
            }

            return hasTail ? (s_M5HdrEnc1To4Tail >= 0) : (s_M5HdrEnc1To4 >= 0 && s_M5HdrEnc5To10 >= 0);
        }

        private static bool TryRecordFiveHdrFullMipGles(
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
            if (glesTail == null || blockSize != AstcEnumValues.Block5x5 ||
                (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                source.dimension != TextureDimension.Tex2D ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!glesTail.IncludesMip(0) || glesTail.BlockOffset(0) != 0 || glesTail.EdgeCount(0) != 409 ||
                glesTail.FullCols(0) != 204 || glesTail.FullRows(0) != 204 ||
                !glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 409 ||
                !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 818)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureFiveHdrMipAtlasLoaded(true))
                return false;
            if (!EnsureFiveHdrGlesRT(ref s_FiveHdrGlesAtlasRT, 102, 153))
                return false;

            bool isRgba = (mode == k_ModeHdrRgba);
            bool useFastDirectTail = qualityTier == 0u && s_M5HdrEnc1To4TailFast >= 0 && EnsureFiveHdrLoaded(0u, mode)
                && (isRgba ? s_F5HdrOnlyRgbaTail >= 0 : s_F5HdrOnlyRgbTail >= 0);

            if (useFastDirectTail)
            {
                if (!EnsureFiveHdrGlesRT(ref s_FiveHdrGlesMip0FastRT, 204, 204))
                    return false;
                var mip0RT = new RenderTargetIdentifier(s_FiveHdrGlesMip0FastRT);
                var blkAtlas = new RenderTargetIdentifier(s_FiveHdrGlesAtlasRT);

                if (!TryRecordFiveHdr(cmd, source, 0, mip0RT, 1024, 1024, 205, 205, blockSize, 0u, mode, false, null, glesTail.Buffer))
                    return false;

                cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4TailFast, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4TailFast, s_PropFiveMipBlockAtlas, blkAtlas);
                cmd.SetComputeBufferParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4TailFast, s_PropFiveMipTailBlocks, glesTail.Buffer);
                cmd.DispatchCompute(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4TailFast, 13, 20, 1);

                cmd.CopyTexture(mip0RT, 0, 0, 0, 0, 204, 204, dst, 0, 0, 0, 0);
                for (int i = 0; i < 7; ++i)
                {
                    var r = s_FiveMipAtlasRects[i];
                    cmd.CopyTexture(blkAtlas, 0, 0, r.ax, r.ay, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
                }

                glesTail.RecordUpload(cmd);
                return true;
            }

            if (!EnsureFiveHdrGlesRT(ref s_FiveHdrGlesMip0FullRT, 205, 205))
                return false;
            var tempRT = new RenderTargetIdentifier(s_FiveHdrGlesMip0FullRT);
            if (!TryRecordFiveHdr(cmd, source, 0, tempRT, 1024, 1024, 205, 205, blockSize, qualityTier, mode, false, null))
                return false;

            var blkAtlasFull = new RenderTargetIdentifier(s_FiveHdrGlesAtlasRT);
            cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4Tail, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4Tail, s_PropFiveMipSrcBlocks, tempRT);
            cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4Tail, s_PropFiveMipBlockAtlas, blkAtlasFull);
            cmd.SetComputeBufferParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4Tail, s_PropFiveMipTailBlocks, glesTail.Buffer);
            cmd.DispatchCompute(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4Tail, 13, 20, 1);

            cmd.CopyTexture(tempRT, 0, 0, 0, 0, 204, 204, dst, 0, 0, 0, 0);
            for (int i = 0; i < 7; ++i)
            {
                var r = s_FiveMipAtlasRects[i];
                cmd.CopyTexture(blkAtlasFull, 0, 0, r.ax, r.ay, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
            }

            glesTail.RecordUpload(cmd);
            return true;
        }

        private static bool TryRecordFiveHdrMipAtlas(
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
            if (blockSize != AstcEnumValues.Block5x5 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureFiveHdrMipAtlasLoaded(false))
                return false;

            for (int i = 0; i < s_FiveMipAtlasRects.Length; ++i)
            {
                int cols = s_FiveMipAtlasRects[i].cols;
                cmd.GetTemporaryRT(s_PropFiveMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
            }

            cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4, s_PropSourceTex, source);
            for (int i = 0; i < 4; ++i)
                cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4, s_PropFiveMipBlks[i], new RenderTargetIdentifier(s_PropFiveMipBlks[i]));
            cmd.DispatchCompute(s_Hdr5MipAtlasShader, s_M5HdrEnc1To4, 13, 20, 1);

            cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc5To10, s_PropSourceTex, source);
            for (int i = 4; i < s_FiveMipAtlasRects.Length; ++i)
                cmd.SetComputeTextureParam(s_Hdr5MipAtlasShader, s_M5HdrEnc5To10, s_PropFiveMipBlks[i], new RenderTargetIdentifier(s_PropFiveMipBlks[i]));
            cmd.DispatchCompute(s_Hdr5MipAtlasShader, s_M5HdrEnc5To10, 2, 1, 1);

            for (int i = 0; i < s_FiveMipAtlasRects.Length; ++i)
                cmd.CopyTexture(new RenderTargetIdentifier(s_PropFiveMipBlks[i]), 0, 0, dst, 0, s_FiveMipAtlasRects[i].mip);

            for (int i = s_FiveMipAtlasRects.Length - 1; i >= 0; --i)
                cmd.ReleaseTemporaryRT(s_PropFiveMipBlks[i]);

            return true;
        }

        private static void ReleaseFiveHdrMipAtlas()
        {
            s_Hdr5MipAtlasShader = null;
            s_M5HdrEnc1To4 = s_M5HdrEnc1To4Tail = s_M5HdrEnc1To4TailFast = -1;
            s_M5HdrEnc5To10 = -1;
            s_Hdr5MipAtlasAttempted = false;
            ReleaseFiveHdrGlesRT(ref s_FiveHdrGlesMip0FastRT);
            ReleaseFiveHdrGlesRT(ref s_FiveHdrGlesMip0FullRT);
            ReleaseFiveHdrGlesRT(ref s_FiveHdrGlesAtlasRT);
        }
    }
}

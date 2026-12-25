using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr12MipAtlasShader;
        private static int s_M12HdrEnc1To4 = -1, s_M12HdrEnc1To4Tail = -1;
        private static int s_M12HdrEnc5To10 = -1;
        private static bool s_Hdr12MipAtlasAttempted;
        private static readonly int s_PropTwelveMipSrcBlocks = Shader.PropertyToID("_TwelveMipSrcBlocks");

        private static RenderTexture s_TwelveHdrGlesMip0FullRT;
        private static RenderTexture s_TwelveHdrGlesAtlasRT;

        private static bool EnsureTwelveHdrGlesRT(ref RenderTexture rt, int width, int height)
        {
            if (rt != null && rt.IsCreated() && rt.width == width && rt.height == height)
                return true;
            ReleaseTwelveHdrGlesRT(ref rt);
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

        private static void ReleaseTwelveHdrGlesRT(ref RenderTexture rt)
        {
            if (rt != null)
            {
                rt.Release();
                Object.DestroyImmediate(rt);
                rt = null;
            }
        }

        private static bool EnsureTwelveHdrMipAtlasLoaded(bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr12MipAtlasAttempted)
            {
                s_Hdr12MipAtlasAttempted = true;
                s_Hdr12MipAtlasShader = Resources.Load<ComputeShader>("AstcHdr12MipAtlas");
                if (s_Hdr12MipAtlasShader != null)
                {
                    s_M12HdrEnc1To4 = FindSupportedHdrKernel(s_Hdr12MipAtlasShader, "TwelveHdrMipEncode1To4");
                    s_M12HdrEnc1To4Tail = FindSupportedHdrKernel(s_Hdr12MipAtlasShader, "TwelveHdrMipEncode1To4_Tail");
                    s_M12HdrEnc5To10 = FindSupportedHdrKernel(s_Hdr12MipAtlasShader, "TwelveHdrMipEncode5To10");
                }
            }

            return hasTail ? (s_M12HdrEnc1To4Tail >= 0) : (s_M12HdrEnc1To4 >= 0 && s_M12HdrEnc5To10 >= 0);
        }

        private static bool TryRecordTwelveHdrFullMipGles(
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
            if (glesTail == null || blockSize != AstcEnumValues.Block12x12 ||
                (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                source.dimension != TextureDimension.Tex2D ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!glesTail.IncludesMip(0) || glesTail.BlockOffset(0) != 0 || glesTail.EdgeCount(0) != 171 ||
                glesTail.FullCols(0) != 85 || glesTail.FullRows(0) != 85 ||
                !glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 171 ||
                !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 342)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureTwelveHdrMipAtlasLoaded(true))
                return false;
            if (!EnsureTwelveHdrGlesRT(ref s_TwelveHdrGlesMip0FullRT, 86, 86))
                return false;
            if (!EnsureTwelveHdrGlesRT(ref s_TwelveHdrGlesAtlasRT, 42, 63))
                return false;

            var tempRT = new RenderTargetIdentifier(s_TwelveHdrGlesMip0FullRT);
            if (!TryRecordTwelveHdr(cmd, source, 0, tempRT, 1024, 1024, 86, 86, blockSize, qualityTier, mode, false, null))
                return false;

            var blkAtlas = new RenderTargetIdentifier(s_TwelveHdrGlesAtlasRT);
            cmd.SetComputeTextureParam(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4Tail, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4Tail, s_PropTwelveMipSrcBlocks, tempRT);
            cmd.SetComputeTextureParam(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4Tail, s_PropTwelveMipBlockAtlas, blkAtlas);
            cmd.SetComputeBufferParam(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4Tail, s_PropTwelveMipTailBlocks, glesTail.Buffer);
            cmd.DispatchCompute(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4Tail, 6, 9, 1);

            cmd.CopyTexture(tempRT, 0, 0, 0, 0, 85, 85, dst, 0, 0, 0, 0);
            for (int i = 0; i < 6; ++i)
            {
                var r = s_TwelveMipAtlasRects[i];
                cmd.CopyTexture(blkAtlas, 0, 0, r.ax, r.ay, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
            }

            glesTail.RecordUpload(cmd);
            return true;
        }

        private static bool TryRecordTwelveHdrMipAtlas(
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
            if (blockSize != AstcEnumValues.Block12x12 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureTwelveHdrMipAtlasLoaded(false))
                return false;

            for (int i = 0; i < s_TwelveMipAtlasRects.Length; ++i)
            {
                int cols = s_TwelveMipAtlasRects[i].cols;
                cmd.GetTemporaryRT(s_PropTwelveMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
            }

            cmd.SetComputeTextureParam(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4, s_PropSourceTex, source);
            for (int i = 0; i < 4; ++i)
                cmd.SetComputeTextureParam(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4, s_PropTwelveMipBlks[i], new RenderTargetIdentifier(s_PropTwelveMipBlks[i]));
            cmd.DispatchCompute(s_Hdr12MipAtlasShader, s_M12HdrEnc1To4, 6, 9, 1);

            cmd.SetComputeTextureParam(s_Hdr12MipAtlasShader, s_M12HdrEnc5To10, s_PropSourceTex, source);
            for (int i = 4; i < s_TwelveMipAtlasRects.Length; ++i)
                cmd.SetComputeTextureParam(s_Hdr12MipAtlasShader, s_M12HdrEnc5To10, s_PropTwelveMipBlks[i], new RenderTargetIdentifier(s_PropTwelveMipBlks[i]));
            cmd.DispatchCompute(s_Hdr12MipAtlasShader, s_M12HdrEnc5To10, 1, 1, 1);

            for (int i = 0; i < s_TwelveMipAtlasRects.Length; ++i)
                cmd.CopyTexture(new RenderTargetIdentifier(s_PropTwelveMipBlks[i]), 0, 0, dst, 0, s_TwelveMipAtlasRects[i].mip);

            for (int i = s_TwelveMipAtlasRects.Length - 1; i >= 0; --i)
                cmd.ReleaseTemporaryRT(s_PropTwelveMipBlks[i]);

            return true;
        }

        private static void ReleaseTwelveHdrMipAtlas()
        {
            s_Hdr12MipAtlasShader = null;
            s_M12HdrEnc1To4 = s_M12HdrEnc1To4Tail = -1;
            s_M12HdrEnc5To10 = -1;
            s_Hdr12MipAtlasAttempted = false;
            ReleaseTwelveHdrGlesRT(ref s_TwelveHdrGlesMip0FullRT);
            ReleaseTwelveHdrGlesRT(ref s_TwelveHdrGlesAtlasRT);
        }
    }
}

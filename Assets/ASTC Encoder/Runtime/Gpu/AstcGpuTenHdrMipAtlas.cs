using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr10MipAtlasShader;
        private static int s_M10HdrEnc1To4 = -1, s_M10HdrEnc1To4Tail = -1;
        private static int s_M10HdrEnc5To10 = -1;
        private static bool s_Hdr10MipAtlasAttempted;
        private static readonly int s_PropTenMipSrcBlocks = Shader.PropertyToID("_TenMipSrcBlocks");

        private static RenderTexture s_TenHdrGlesMip0FullRT;
        private static RenderTexture s_TenHdrGlesAtlasRT;

        private static bool EnsureTenHdrGlesRT(ref RenderTexture rt, int width, int height)
        {
            if (rt != null && rt.IsCreated() && rt.width == width && rt.height == height)
                return true;
            ReleaseTenHdrGlesRT(ref rt);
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

        private static void ReleaseTenHdrGlesRT(ref RenderTexture rt)
        {
            if (rt != null)
            {
                rt.Release();
                Object.DestroyImmediate(rt);
                rt = null;
            }
        }

        private static bool EnsureTenHdrMipAtlasLoaded(bool hasTail)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr10MipAtlasAttempted)
            {
                s_Hdr10MipAtlasAttempted = true;
                s_Hdr10MipAtlasShader = Resources.Load<ComputeShader>("AstcHdr10MipAtlas");
                if (s_Hdr10MipAtlasShader != null)
                {
                    s_M10HdrEnc1To4 = FindSupportedHdrKernel(s_Hdr10MipAtlasShader, "TenHdrMipEncode1To4");
                    s_M10HdrEnc1To4Tail = FindSupportedHdrKernel(s_Hdr10MipAtlasShader, "TenHdrMipEncode1To4_Tail");
                    s_M10HdrEnc5To10 = FindSupportedHdrKernel(s_Hdr10MipAtlasShader, "TenHdrMipEncode5To10");
                }
            }

            return hasTail ? (s_M10HdrEnc1To4Tail >= 0) : (s_M10HdrEnc1To4 >= 0 && s_M10HdrEnc5To10 >= 0);
        }

        private static bool TryRecordTenHdrFullMipGles(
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
            if (glesTail == null || blockSize != AstcEnumValues.Block10x10 ||
                (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                source.dimension != TextureDimension.Tex2D ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!glesTail.IncludesMip(0) || glesTail.BlockOffset(0) != 0 || glesTail.EdgeCount(0) != 205 ||
                glesTail.FullCols(0) != 102 || glesTail.FullRows(0) != 102 ||
                !glesTail.IncludesMip(1) || glesTail.BlockOffset(1) != 205 ||
                !glesTail.IncludesMip(10) || glesTail.BlockOffset(10) != 410)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureTenHdrMipAtlasLoaded(true))
                return false;
            if (!EnsureTenHdrGlesRT(ref s_TenHdrGlesMip0FullRT, 103, 103))
                return false;
            if (!EnsureTenHdrGlesRT(ref s_TenHdrGlesAtlasRT, 51, 76))
                return false;

            var tempRT = new RenderTargetIdentifier(s_TenHdrGlesMip0FullRT);
            if (!TryRecordTenHdr(cmd, source, 0, tempRT, 1024, 1024, 103, 103, blockSize, qualityTier, mode, false, null))
                return false;

            var blkAtlas = new RenderTargetIdentifier(s_TenHdrGlesAtlasRT);
            cmd.SetComputeTextureParam(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4Tail, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4Tail, s_PropTenMipSrcBlocks, tempRT);
            cmd.SetComputeTextureParam(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4Tail, s_PropTenMipBlockAtlas, blkAtlas);
            cmd.SetComputeBufferParam(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4Tail, s_PropTenMipTailBlocks, glesTail.Buffer);
            cmd.DispatchCompute(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4Tail, 7, 10, 1);

            cmd.CopyTexture(tempRT, 0, 0, 0, 0, 102, 102, dst, 0, 0, 0, 0);
            for (int i = 0; i < 6; ++i)
            {
                var r = s_TenMipAtlasRects[i];
                cmd.CopyTexture(blkAtlas, 0, 0, r.ax, r.ay, r.fullCols, r.fullCols, dst, 0, r.mip, 0, 0);
            }

            glesTail.RecordUpload(cmd);
            return true;
        }

        private static bool TryRecordTenHdrMipAtlas(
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
            if (blockSize != AstcEnumValues.Block10x10 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 || useAlphaWeight)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureTenHdrMipAtlasLoaded(false))
                return false;

            for (int i = 0; i < s_TenMipAtlasRects.Length; ++i)
            {
                int cols = s_TenMipAtlasRects[i].cols;
                cmd.GetTemporaryRT(s_PropTenMipBlks[i], CreateBlockRTDescriptor(cols, cols), FilterMode.Point);
            }

            cmd.SetComputeTextureParam(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4, s_PropSourceTex, source);
            for (int i = 0; i < 4; ++i)
                cmd.SetComputeTextureParam(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4, s_PropTenMipBlks[i], new RenderTargetIdentifier(s_PropTenMipBlks[i]));
            cmd.DispatchCompute(s_Hdr10MipAtlasShader, s_M10HdrEnc1To4, 7, 10, 1);

            cmd.SetComputeTextureParam(s_Hdr10MipAtlasShader, s_M10HdrEnc5To10, s_PropSourceTex, source);
            for (int i = 4; i < s_TenMipAtlasRects.Length; ++i)
                cmd.SetComputeTextureParam(s_Hdr10MipAtlasShader, s_M10HdrEnc5To10, s_PropTenMipBlks[i], new RenderTargetIdentifier(s_PropTenMipBlks[i]));
            cmd.DispatchCompute(s_Hdr10MipAtlasShader, s_M10HdrEnc5To10, 1, 1, 1);

            for (int i = 0; i < s_TenMipAtlasRects.Length; ++i)
                cmd.CopyTexture(new RenderTargetIdentifier(s_PropTenMipBlks[i]), 0, 0, dst, 0, s_TenMipAtlasRects[i].mip);

            for (int i = s_TenMipAtlasRects.Length - 1; i >= 0; --i)
                cmd.ReleaseTemporaryRT(s_PropTenMipBlks[i]);

            return true;
        }

        private static void ReleaseTenHdrMipAtlas()
        {
            s_Hdr10MipAtlasShader = null;
            s_M10HdrEnc1To4 = s_M10HdrEnc1To4Tail = -1;
            s_M10HdrEnc5To10 = -1;
            s_Hdr10MipAtlasAttempted = false;
            ReleaseTenHdrGlesRT(ref s_TenHdrGlesMip0FullRT);
            ReleaseTenHdrGlesRT(ref s_TenHdrGlesAtlasRT);
        }
    }
}

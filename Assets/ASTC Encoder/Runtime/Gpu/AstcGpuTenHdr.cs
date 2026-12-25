using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr10FastOnlyShader;
        private static int s_F10HdrOnlyReset = -1;
        private static int s_F10HdrOnlyMainRgb = -1;
        private static int s_F10HdrOnlyMainRgba = -1;
        private static int s_F10HdrOnlyCem11Rgb = -1;
        private static int s_F10HdrOnlyCem11Rgba = -1;

        private static ComputeShader s_Hdr10FastShader;
        private static int s_Ten10HdrResetQueues = -1;
        private static int s_Ten10HdrCompactQueue = -1;
        private static int s_F10HdrRgb = -1;
        private static int s_F10HdrRgba = -1;
        private static int s_F10HdrMedRgb = -1;
        private static int s_F10HdrMedRgba = -1;

        private static ComputeShader s_Hdr10MediumShader;
        private static int s_M10HdrSmooth1pMed = -1;
        private static int s_M10HdrSmooth1pTho = -1;
        private static int s_M10HdrTexC7Med = -1;
        private static int s_M10HdrTexC11Med = -1;
        private static int s_M10HdrTexC7 = -1;
        private static int s_M10HdrTexC11 = -1;
        private static int s_M10HdrDp = -1;
        private static int s_M10HdrP2 = -1;

        private static bool s_Hdr10LoadAttempted;

        private static ComputeBuffer s_TenHdrQueueA, s_TenHdrQueueB;
        private static int s_TenHdrQueueCap;

        private static readonly int s_PropTenHdrErrorRT = Shader.PropertyToID("_AstcTenHdrErrorRT");
        private static readonly int s_PropTenHdrMetaRT = Shader.PropertyToID("_AstcTenHdrMetaRT");

        private static bool EnsureTenHdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_TenHdrQueueCap && s_TenHdrQueueA != null && s_TenHdrQueueB != null)
                return true;
            s_TenHdrQueueA?.Dispose();
            s_TenHdrQueueB?.Dispose();
            s_TenHdrQueueA = s_TenHdrQueueB = null;
            s_TenHdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 11000);
            int words = 8 + cap * 4;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_TenHdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TenHdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TenHdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_TenHdrQueueA?.Dispose();
                s_TenHdrQueueB?.Dispose();
                s_TenHdrQueueA = s_TenHdrQueueB = null;
                s_TenHdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureTenHdrLoaded(uint qualityTier, uint mode)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr10LoadAttempted)
            {
                s_Hdr10LoadAttempted = true;
                s_Hdr10FastOnlyShader = Resources.Load<ComputeShader>("AstcHdr10FastOnly");
                if (s_Hdr10FastOnlyShader != null)
                {
                    s_F10HdrOnlyReset = FindSupportedHdrKernel(s_Hdr10FastOnlyShader, "Fast10Hdr_ResetQueues");
                    s_F10HdrOnlyMainRgb = FindSupportedHdrKernel(s_Hdr10FastOnlyShader, "Fast10Hdr_Only_Main_Rgb");
                    s_F10HdrOnlyMainRgba = FindSupportedHdrKernel(s_Hdr10FastOnlyShader, "Fast10Hdr_Only_Main_Rgba");
                    s_F10HdrOnlyCem11Rgb = FindSupportedHdrKernel(s_Hdr10FastOnlyShader, "Fast10Hdr_Only_Cem11_Rgb");
                    s_F10HdrOnlyCem11Rgba = FindSupportedHdrKernel(s_Hdr10FastOnlyShader, "Fast10Hdr_Only_Cem11_Rgba");
                }
                s_Hdr10FastShader = Resources.Load<ComputeShader>("AstcHdr10Fast");
                if (s_Hdr10FastShader != null)
                {
                    s_Ten10HdrResetQueues = FindSupportedHdrKernel(s_Hdr10FastShader, "Ten10HdrResetQueues");
                    s_Ten10HdrCompactQueue = FindSupportedHdrKernel(s_Hdr10FastShader, "Ten10HdrCompactQueue");
                    s_F10HdrRgb = FindSupportedHdrKernel(s_Hdr10FastShader, "Fast10Hdr_Rgb");
                    s_F10HdrRgba = FindSupportedHdrKernel(s_Hdr10FastShader, "Fast10Hdr_Rgba");
                    s_F10HdrMedRgb = FindSupportedHdrKernel(s_Hdr10FastShader, "Fast10Hdr_Med_Rgb");
                    s_F10HdrMedRgba = FindSupportedHdrKernel(s_Hdr10FastShader, "Fast10Hdr_Med_Rgba");
                }
                s_Hdr10MediumShader = Resources.Load<ComputeShader>("AstcHdr10Medium");
                if (s_Hdr10MediumShader != null)
                {
                    s_M10HdrSmooth1pMed = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_Smooth1P_Med");
                    s_M10HdrSmooth1pTho = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_Smooth1P_Tho");
                    s_M10HdrTexC7Med = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_TexCem7_Med");
                    s_M10HdrTexC11Med = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_TexCem11_Med");
                    s_M10HdrTexC7 = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_TexCem7");
                    s_M10HdrTexC11 = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_TexCem11");
                    s_M10HdrDp = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_DP");
                    s_M10HdrP2 = FindSupportedHdrKernel(s_Hdr10MediumShader, "Med10Hdr_P2");
                }
            }

            bool isRgba = (mode == k_ModeHdrRgba);
            if (qualityTier == 0u)
                return s_Hdr10FastOnlyShader != null && s_F10HdrOnlyReset >= 0
                    && (isRgba
                        ? (s_F10HdrOnlyMainRgba >= 0 && s_F10HdrOnlyCem11Rgba >= 0)
                        : (s_F10HdrOnlyMainRgb >= 0 && s_F10HdrOnlyCem11Rgb >= 0));

            int kFast = qualityTier >= 2u ? (isRgba ? s_F10HdrRgba : s_F10HdrRgb) : (isRgba ? s_F10HdrMedRgba : s_F10HdrMedRgb);
            int kSmooth = qualityTier >= 2u ? s_M10HdrSmooth1pTho : s_M10HdrSmooth1pMed;
            int kTexC7 = qualityTier >= 2u ? s_M10HdrTexC7 : s_M10HdrTexC7Med;
            int kTexC11 = qualityTier >= 2u ? s_M10HdrTexC11 : s_M10HdrTexC11Med;
            bool baseOk = s_Ten10HdrResetQueues >= 0 && kFast >= 0
                && kSmooth >= 0 && kTexC7 >= 0 && kTexC11 >= 0;
            if (qualityTier < 2u)
                return baseOk;
            return baseOk && s_Ten10HdrCompactQueue >= 0 && s_M10HdrDp >= 0 && s_M10HdrP2 >= 0;
        }

        private static bool TryRecordTenHdr(
            CommandBuffer cmd,
            RenderTargetIdentifier source,
            int sourceMip,
            RenderTargetIdentifier destBlocks,
            int width,
            int height,
            int columns,
            int rows,
            BlockSize blockSize,
            uint qualityTier,
            uint mode,
            bool useAlphaWeight,
            AstcGpuTimestamp timestamp = null)
        {
            if (blockSize != AstcEnumValues.Block10x10 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureTenHdrQueues(columns * rows))
                return false;
            if (!EnsureTenHdrLoaded(qualityTier, mode))
                return false;

            int groupsX = (columns + 7) >> 3;
            int groupsY = (rows + 7) >> 3;
            bool isRgba = (mode == k_ModeHdrRgba);

            if (qualityTier == 0u)
            {
                int kMain = isRgba ? s_F10HdrOnlyMainRgba : s_F10HdrOnlyMainRgb;
                int kCem11 = isRgba ? s_F10HdrOnlyCem11Rgba : s_F10HdrOnlyCem11Rgb;
                timestamp?.RecordStart(cmd);

                SetCommonUniforms(cmd, s_Hdr10FastOnlyShader, width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeIntParam(s_Hdr10FastOnlyShader, s_PropSixPassParam, 0);

                cmd.SetComputeTextureParam(s_Hdr10FastOnlyShader, s_F10HdrOnlyReset, s_PropSourceTex, source);
                cmd.SetComputeBufferParam(s_Hdr10FastOnlyShader, s_F10HdrOnlyReset, s_PropSixQueueA, s_TenHdrQueueA);
                cmd.DispatchCompute(s_Hdr10FastOnlyShader, s_F10HdrOnlyReset, 1, 1, 1);

                cmd.SetComputeTextureParam(s_Hdr10FastOnlyShader, kMain, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr10FastOnlyShader, kMain, s_PropDestTex, destBlocks);
                cmd.SetComputeBufferParam(s_Hdr10FastOnlyShader, kMain, s_PropSixQueueA, s_TenHdrQueueA);
                cmd.DispatchCompute(s_Hdr10FastOnlyShader, kMain, groupsX, groupsY, 1);

                cmd.SetComputeTextureParam(s_Hdr10FastOnlyShader, kCem11, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr10FastOnlyShader, kCem11, s_PropDestTex, destBlocks);
                cmd.SetComputeBufferParam(s_Hdr10FastOnlyShader, kCem11, s_PropSixQueueRead, s_TenHdrQueueA);
                cmd.DispatchCompute(s_Hdr10FastOnlyShader, kCem11, s_TenHdrQueueA, 0);
                return true;
            }

            var errDesc = new RenderTextureDescriptor(columns, rows, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true,
                useMipMap = false,
                autoGenerateMips = false,
                msaaSamples = 1,
            };
            var metaDesc = new RenderTextureDescriptor(columns, rows, GraphicsFormat.R32G32B32A32_UInt, 0)
            {
                enableRandomWrite = true,
                useMipMap = false,
                autoGenerateMips = false,
                msaaSamples = 1,
            };
            cmd.GetTemporaryRT(s_PropTenHdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropTenHdrMetaRT, metaDesc, FilterMode.Point);
            var errRT = new RenderTargetIdentifier(s_PropTenHdrErrorRT);
            var metaRT = new RenderTargetIdentifier(s_PropTenHdrMetaRT);

            void ResetHdrQueues(int which)
            {
                if (which == 0)
                {
                    BindSixRgbaCommon(cmd, s_Hdr10FastShader, s_Ten10HdrResetQueues, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                }
                cmd.SetComputeBufferParam(s_Hdr10FastShader, s_Ten10HdrResetQueues, s_PropSixQueueA, s_TenHdrQueueA);
                cmd.SetComputeBufferParam(s_Hdr10FastShader, s_Ten10HdrResetQueues, s_PropSixQueueB, s_TenHdrQueueB);
                cmd.SetComputeIntParam(s_Hdr10FastShader, s_PropSixPassParam, which);
                cmd.DispatchCompute(s_Hdr10FastShader, s_Ten10HdrResetQueues, 1, 1, 1);
            }

            void CompactHdrQueue(uint errThreshold)
            {
                ResetHdrQueues(1);
                cmd.SetComputeTextureParam(s_Hdr10FastShader, s_Ten10HdrCompactQueue, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr10FastShader, s_Ten10HdrCompactQueue, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr10FastShader, s_Ten10HdrCompactQueue, s_PropSixQueueRead, s_TenHdrQueueB);
                cmd.SetComputeBufferParam(s_Hdr10FastShader, s_Ten10HdrCompactQueue, s_PropSixQueueA, s_TenHdrQueueA);
                cmd.SetComputeIntParam(s_Hdr10FastShader, s_PropSixPassParam, unchecked((int)errThreshold));
                cmd.DispatchCompute(s_Hdr10FastShader, s_Ten10HdrCompactQueue, s_TenHdrQueueB, 0);
            }

            void DispatchHdrIndirect(int kernel, ComputeBuffer queue)
            {
                cmd.SetComputeTextureParam(s_Hdr10MediumShader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr10MediumShader, kernel, s_PropDestTex, destBlocks);
                cmd.SetComputeTextureParam(s_Hdr10MediumShader, kernel, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr10MediumShader, kernel, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr10MediumShader, kernel, s_PropSixQueueRead, queue);
                cmd.DispatchCompute(s_Hdr10MediumShader, kernel, queue, 0);
            }

            timestamp?.RecordStart(cmd);
            ResetHdrQueues(0);

            int kFastBase = qualityTier >= 2u ? (isRgba ? s_F10HdrRgba : s_F10HdrRgb) : (isRgba ? s_F10HdrMedRgba : s_F10HdrMedRgb);
            BindSixRgbaCommon(cmd, s_Hdr10FastShader, kFastBase, source, destBlocks,
                width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeTextureParam(s_Hdr10FastShader, kFastBase, s_PropSixLdrErrorTex, errRT);
            cmd.SetComputeTextureParam(s_Hdr10FastShader, kFastBase, s_PropSixLdrMetaTex, metaRT);
            cmd.SetComputeBufferParam(s_Hdr10FastShader, kFastBase, s_PropSixQueueB, s_TenHdrQueueB);
            cmd.DispatchCompute(s_Hdr10FastShader, kFastBase, groupsX, groupsY, 1);

            // Pass 2: Split 1P refinement kernels
            SetCommonUniforms(cmd, s_Hdr10MediumShader, width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeIntParam(s_Hdr10MediumShader, s_PropSixPassParam, 0);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M10HdrSmooth1pTho : s_M10HdrSmooth1pMed, s_TenHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M10HdrTexC7 : s_M10HdrTexC7Med, s_TenHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M10HdrTexC11 : s_M10HdrTexC11Med, s_TenHdrQueueB);

            // Pass 3 (Dual-Plane + 2-Partition): Thorough only
            if (qualityTier >= 2u)
            {
                DispatchHdrIndirect(s_M10HdrDp, s_TenHdrQueueB);
                uint p2Threshold = 150000u;
                CompactHdrQueue(p2Threshold);
                DispatchHdrIndirect(s_M10HdrP2, s_TenHdrQueueA);
            }

            cmd.ReleaseTemporaryRT(s_PropTenHdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropTenHdrErrorRT);
            return true;
        }

        private static bool TryDispatchTenHdr(
            Texture source,
            int sourceMip,
            RenderTexture destBlocks,
            int width,
            int height,
            int columns,
            int rows,
            BlockSize blockSize,
            uint qualityTier,
            uint mode,
            bool useAlphaWeight)
        {
            if (blockSize != AstcEnumValues.Block10x10 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureTenHdrQueues(columns * rows))
                return false;
            if (!EnsureTenHdrLoaded(qualityTier, mode))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 10x10 HDR" };
            TryRecordTenHdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseTenHdr()
        {
            s_Hdr10FastOnlyShader = null;
            s_Hdr10FastShader = null;
            s_Ten10HdrResetQueues = -1;
            s_Ten10HdrCompactQueue = -1;
            s_F10HdrOnlyReset = -1;
            s_F10HdrOnlyMainRgb = -1;
            s_F10HdrOnlyMainRgba = -1;
            s_F10HdrOnlyCem11Rgb = -1;
            s_F10HdrOnlyCem11Rgba = -1;
            s_F10HdrRgb = -1;
            s_F10HdrRgba = -1;
            s_F10HdrMedRgb = -1;
            s_F10HdrMedRgba = -1;

            s_Hdr10MediumShader = null;
            s_M10HdrSmooth1pMed = -1;
            s_M10HdrSmooth1pTho = -1;
            s_M10HdrTexC7Med = -1;
            s_M10HdrTexC11Med = -1;
            s_M10HdrTexC7 = -1;
            s_M10HdrTexC11 = -1;
            s_M10HdrDp = -1;
            s_M10HdrP2 = -1;
            s_Hdr10LoadAttempted = false;

            ReleaseTenHdrMipAtlas();

            s_TenHdrQueueA?.Dispose();
            s_TenHdrQueueB?.Dispose();
            s_TenHdrQueueA = s_TenHdrQueueB = null;
            s_TenHdrQueueCap = 0;
        }
    }
}

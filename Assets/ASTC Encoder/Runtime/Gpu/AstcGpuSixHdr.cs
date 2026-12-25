using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr6FastOnlyShader;
        private static int s_F6HdrOnlyReset = -1;
        private static int s_F6HdrOnlyMainRgb = -1;
        private static int s_F6HdrOnlyMainRgba = -1;
        private static int s_F6HdrOnlySmoothRgb = -1;
        private static int s_F6HdrOnlySmoothRgba = -1;
        private static int s_F6HdrOnly4x4Rgb = -1;
        private static int s_F6HdrOnly4x4Rgba = -1;

        private static ComputeShader s_Hdr6FastShader;
        private static int s_Six6HdrResetQueues = -1;
        private static int s_Six6HdrCompactQueue = -1;
        private static int s_F6HdrRgb = -1;
        private static int s_F6HdrRgba = -1;
        private static int s_F6HdrMedRgb = -1;
        private static int s_F6HdrMedRgba = -1;

        private static ComputeShader s_Hdr6MediumShader;
        private static int s_M6HdrSmooth1pMed = -1;
        private static int s_M6HdrSmooth1pTho = -1;
        private static int s_M6HdrTexC7Med = -1;
        private static int s_M6HdrTexC11Med = -1;
        private static int s_M6HdrTexC7 = -1;
        private static int s_M6HdrTexC11 = -1;
        private static int s_M6HdrDp = -1;
        private static int s_M6HdrP2 = -1;

        private static bool s_Hdr6LoadAttempted;

        private static ComputeBuffer s_SixHdrQueueA, s_SixHdrQueueB;
        private static int s_SixHdrQueueCap;

        private static readonly int s_PropSixHdrErrorRT = Shader.PropertyToID("_AstcSixHdrErrorRT");
        private static readonly int s_PropSixHdrMetaRT = Shader.PropertyToID("_AstcSixHdrMetaRT");

        private static bool EnsureSixHdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_SixHdrQueueCap && s_SixHdrQueueA != null && s_SixHdrQueueB != null)
                return true;
            s_SixHdrQueueA?.Dispose();
            s_SixHdrQueueB?.Dispose();
            s_SixHdrQueueA = s_SixHdrQueueB = null;
            s_SixHdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 30000);
            int words = 8 + cap * 4;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_SixHdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_SixHdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_SixHdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_SixHdrQueueA?.Dispose();
                s_SixHdrQueueB?.Dispose();
                s_SixHdrQueueA = s_SixHdrQueueB = null;
                s_SixHdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureSixHdrLoaded(uint qualityTier, uint mode)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr6LoadAttempted)
            {
                s_Hdr6LoadAttempted = true;
                s_Hdr6FastOnlyShader = Resources.Load<ComputeShader>("AstcHdr6FastOnly");
                if (s_Hdr6FastOnlyShader != null)
                {
                    s_F6HdrOnlyReset = FindSupportedHdrKernel(s_Hdr6FastOnlyShader, "Fast6Hdr_ResetQueues");
                    s_F6HdrOnlyMainRgb = FindSupportedHdrKernel(s_Hdr6FastOnlyShader, "Fast6Hdr_Only_Main_Rgb");
                    s_F6HdrOnlyMainRgba = FindSupportedHdrKernel(s_Hdr6FastOnlyShader, "Fast6Hdr_Only_Main_Rgba");
                    s_F6HdrOnlySmoothRgb = FindSupportedHdrKernel(s_Hdr6FastOnlyShader, "Fast6Hdr_Only_Smooth_Rgb");
                    s_F6HdrOnlySmoothRgba = FindSupportedHdrKernel(s_Hdr6FastOnlyShader, "Fast6Hdr_Only_Smooth_Rgba");
                    s_F6HdrOnly4x4Rgb = FindSupportedHdrKernel(s_Hdr6FastOnlyShader, "Fast6Hdr_Only_4x4_Rgb");
                    s_F6HdrOnly4x4Rgba = FindSupportedHdrKernel(s_Hdr6FastOnlyShader, "Fast6Hdr_Only_4x4_Rgba");
                }
                s_Hdr6FastShader = Resources.Load<ComputeShader>("AstcHdr6Fast");
                if (s_Hdr6FastShader != null)
                {
                    s_Six6HdrResetQueues = FindSupportedHdrKernel(s_Hdr6FastShader, "Six6HdrResetQueues");
                    s_Six6HdrCompactQueue = FindSupportedHdrKernel(s_Hdr6FastShader, "Six6HdrCompactQueue");
                    s_F6HdrRgb = FindSupportedHdrKernel(s_Hdr6FastShader, "Fast6Hdr_Rgb");
                    s_F6HdrRgba = FindSupportedHdrKernel(s_Hdr6FastShader, "Fast6Hdr_Rgba");
                    s_F6HdrMedRgb = FindSupportedHdrKernel(s_Hdr6FastShader, "Fast6Hdr_Med_Rgb");
                    s_F6HdrMedRgba = FindSupportedHdrKernel(s_Hdr6FastShader, "Fast6Hdr_Med_Rgba");
                }
                s_Hdr6MediumShader = Resources.Load<ComputeShader>("AstcHdr6Medium");
                if (s_Hdr6MediumShader != null)
                {
                    s_M6HdrSmooth1pMed = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_Smooth1P_Med");
                    s_M6HdrSmooth1pTho = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_Smooth1P_Tho");
                    s_M6HdrTexC7Med = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_TexCem7_Med");
                    s_M6HdrTexC11Med = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_TexCem11_Med");
                    s_M6HdrTexC7 = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_TexCem7");
                    s_M6HdrTexC11 = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_TexCem11");
                    s_M6HdrDp = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_DP");
                    s_M6HdrP2 = FindSupportedHdrKernel(s_Hdr6MediumShader, "Med6Hdr_P2");
                }
            }

            bool isRgba = (mode == k_ModeHdrRgba);
            if (qualityTier == 0u)
                return s_Hdr6FastOnlyShader != null && s_F6HdrOnlyReset >= 0
                    && (isRgba
                        ? (s_F6HdrOnlyMainRgba >= 0 && s_F6HdrOnlySmoothRgba >= 0 && s_F6HdrOnly4x4Rgba >= 0)
                        : (s_F6HdrOnlyMainRgb >= 0 && s_F6HdrOnlySmoothRgb >= 0 && s_F6HdrOnly4x4Rgb >= 0));

            int kFast = qualityTier >= 2u ? (isRgba ? s_F6HdrRgba : s_F6HdrRgb) : (isRgba ? s_F6HdrMedRgba : s_F6HdrMedRgb);
            int kSmooth = qualityTier >= 2u ? s_M6HdrSmooth1pTho : s_M6HdrSmooth1pMed;
            int kTexC7 = qualityTier >= 2u ? s_M6HdrTexC7 : s_M6HdrTexC7Med;
            int kTexC11 = qualityTier >= 2u ? s_M6HdrTexC11 : s_M6HdrTexC11Med;
            bool baseOk = s_Six6HdrResetQueues >= 0 && kFast >= 0
                && kSmooth >= 0 && kTexC7 >= 0 && kTexC11 >= 0;
            if (qualityTier < 2u)
                return baseOk;
            return baseOk && s_Six6HdrCompactQueue >= 0 && s_M6HdrDp >= 0 && s_M6HdrP2 >= 0;
        }

        private static bool TryRecordSixHdr(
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
            if (blockSize != AstcEnumValues.Block6x6 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureSixHdrQueues(columns * rows))
                return false;
            if (!EnsureSixHdrLoaded(qualityTier, mode))
                return false;

            int groupsX = (columns + 7) >> 3;
            int groupsY = (rows + 7) >> 3;
            bool isRgba = (mode == k_ModeHdrRgba);

            if (qualityTier == 0u)
            {
                int kMain = isRgba ? s_F6HdrOnlyMainRgba : s_F6HdrOnlyMainRgb;
                int kSmooth = isRgba ? s_F6HdrOnlySmoothRgba : s_F6HdrOnlySmoothRgb;
                int k4x4 = isRgba ? s_F6HdrOnly4x4Rgba : s_F6HdrOnly4x4Rgb;
                timestamp?.RecordStart(cmd);

                BindSixRgbaCommon(cmd, s_Hdr6FastOnlyShader, s_F6HdrOnlyReset, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeBufferParam(s_Hdr6FastOnlyShader, s_F6HdrOnlyReset, s_PropSixQueueA, s_SixHdrQueueA);
                cmd.SetComputeBufferParam(s_Hdr6FastOnlyShader, s_F6HdrOnlyReset, s_PropSixQueueB, s_SixHdrQueueB);
                cmd.DispatchCompute(s_Hdr6FastOnlyShader, s_F6HdrOnlyReset, 1, 1, 1);

                BindSixRgbaCommon(cmd, s_Hdr6FastOnlyShader, kMain, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeBufferParam(s_Hdr6FastOnlyShader, kMain, s_PropSixQueueA, s_SixHdrQueueA);
                cmd.SetComputeBufferParam(s_Hdr6FastOnlyShader, kMain, s_PropSixQueueB, s_SixHdrQueueB);
                cmd.DispatchCompute(s_Hdr6FastOnlyShader, kMain, groupsX, groupsY, 1);

                BindSixRgbaCommon(cmd, s_Hdr6FastOnlyShader, kSmooth, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeBufferParam(s_Hdr6FastOnlyShader, kSmooth, s_PropSixQueueRead, s_SixHdrQueueA);
                cmd.DispatchCompute(s_Hdr6FastOnlyShader, kSmooth, s_SixHdrQueueA, 0);

                BindSixRgbaCommon(cmd, s_Hdr6FastOnlyShader, k4x4, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeBufferParam(s_Hdr6FastOnlyShader, k4x4, s_PropSixQueueRead, s_SixHdrQueueB);
                cmd.DispatchCompute(s_Hdr6FastOnlyShader, k4x4, s_SixHdrQueueB, 0);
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
            cmd.GetTemporaryRT(s_PropSixHdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropSixHdrMetaRT, metaDesc, FilterMode.Point);
            var errRT = new RenderTargetIdentifier(s_PropSixHdrErrorRT);
            var metaRT = new RenderTargetIdentifier(s_PropSixHdrMetaRT);

            void ResetHdrQueues(int which)
            {
                if (which == 0)
                {
                    BindSixRgbaCommon(cmd, s_Hdr6FastShader, s_Six6HdrResetQueues, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                }
                cmd.SetComputeBufferParam(s_Hdr6FastShader, s_Six6HdrResetQueues, s_PropSixQueueA, s_SixHdrQueueA);
                cmd.SetComputeBufferParam(s_Hdr6FastShader, s_Six6HdrResetQueues, s_PropSixQueueB, s_SixHdrQueueB);
                cmd.SetComputeIntParam(s_Hdr6FastShader, s_PropSixPassParam, which);
                cmd.DispatchCompute(s_Hdr6FastShader, s_Six6HdrResetQueues, 1, 1, 1);
            }

            void CompactHdrQueue(uint errThreshold)
            {
                ResetHdrQueues(1);
                cmd.SetComputeTextureParam(s_Hdr6FastShader, s_Six6HdrCompactQueue, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr6FastShader, s_Six6HdrCompactQueue, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr6FastShader, s_Six6HdrCompactQueue, s_PropSixQueueRead, s_SixHdrQueueB);
                cmd.SetComputeBufferParam(s_Hdr6FastShader, s_Six6HdrCompactQueue, s_PropSixQueueA, s_SixHdrQueueA);
                cmd.SetComputeIntParam(s_Hdr6FastShader, s_PropSixPassParam, unchecked((int)errThreshold));
                cmd.DispatchCompute(s_Hdr6FastShader, s_Six6HdrCompactQueue, s_SixHdrQueueB, 0);
            }

            void DispatchHdrIndirect(int kernel, ComputeBuffer queue)
            {
                BindSixRgbaCommon(cmd, s_Hdr6MediumShader, kernel, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeTextureParam(s_Hdr6MediumShader, kernel, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr6MediumShader, kernel, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr6MediumShader, kernel, s_PropSixQueueRead, queue);
                cmd.DispatchCompute(s_Hdr6MediumShader, kernel, queue, 0);
            }

            timestamp?.RecordStart(cmd);
            ResetHdrQueues(0);

            int kFastBase = qualityTier >= 2u ? (isRgba ? s_F6HdrRgba : s_F6HdrRgb) : (isRgba ? s_F6HdrMedRgba : s_F6HdrMedRgb);
            BindSixRgbaCommon(cmd, s_Hdr6FastShader, kFastBase, source, destBlocks,
                width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeTextureParam(s_Hdr6FastShader, kFastBase, s_PropSixLdrErrorTex, errRT);
            cmd.SetComputeTextureParam(s_Hdr6FastShader, kFastBase, s_PropSixLdrMetaTex, metaRT);
            cmd.SetComputeBufferParam(s_Hdr6FastShader, kFastBase, s_PropSixQueueB, s_SixHdrQueueB);
            cmd.DispatchCompute(s_Hdr6FastShader, kFastBase, groupsX, groupsY, 1);

            // Pass 2: Split 1P refinement kernels (all reading QueueB — strictly 4 RW UAVs in Fast6Hdr_Impl!)
            DispatchHdrIndirect(qualityTier >= 2u ? s_M6HdrSmooth1pTho : s_M6HdrSmooth1pMed, s_SixHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M6HdrTexC7 : s_M6HdrTexC7Med, s_SixHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M6HdrTexC11 : s_M6HdrTexC11Med, s_SixHdrQueueB);

            // Pass 3 (Dual-Plane + 2-Partition): Thorough only
            if (qualityTier >= 2u)
            {
                DispatchHdrIndirect(s_M6HdrDp, s_SixHdrQueueB);
                uint p2Threshold = 34000u;
                CompactHdrQueue(p2Threshold);
                DispatchHdrIndirect(s_M6HdrP2, s_SixHdrQueueA);
            }

            cmd.ReleaseTemporaryRT(s_PropSixHdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropSixHdrErrorRT);
            return true;
        }

        private static bool TryDispatchSixHdr(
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
            if (blockSize != AstcEnumValues.Block6x6 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureSixHdrQueues(columns * rows))
                return false;
            if (!EnsureSixHdrLoaded(qualityTier, mode))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 6x6 HDR" };
            TryRecordSixHdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseSixHdr()
        {
            s_Hdr6FastOnlyShader = null;
            s_Hdr6FastShader = null;
            s_Six6HdrResetQueues = -1;
            s_Six6HdrCompactQueue = -1;
            s_F6HdrOnlyReset = -1;
            s_F6HdrOnlyMainRgb = -1;
            s_F6HdrOnlyMainRgba = -1;
            s_F6HdrOnlySmoothRgb = -1;
            s_F6HdrOnlySmoothRgba = -1;
            s_F6HdrOnly4x4Rgb = -1;
            s_F6HdrOnly4x4Rgba = -1;
            s_F6HdrRgb = -1;
            s_F6HdrRgba = -1;
            s_F6HdrMedRgb = -1;
            s_F6HdrMedRgba = -1;

            s_Hdr6MediumShader = null;
            s_M6HdrSmooth1pMed = -1;
            s_M6HdrSmooth1pTho = -1;
            s_M6HdrTexC7Med = -1;
            s_M6HdrTexC11Med = -1;
            s_M6HdrTexC7 = -1;
            s_M6HdrTexC11 = -1;
            s_M6HdrDp = -1;
            s_M6HdrP2 = -1;
            s_Hdr6LoadAttempted = false;

            ReleaseSixHdrMipAtlas();

            s_SixHdrQueueA?.Dispose();
            s_SixHdrQueueB?.Dispose();
            s_SixHdrQueueA = s_SixHdrQueueB = null;
            s_SixHdrQueueCap = 0;
        }
    }
}

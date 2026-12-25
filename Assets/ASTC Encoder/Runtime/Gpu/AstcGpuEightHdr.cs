using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr8FastOnlyShader;
        private static int s_F8HdrOnlyReset = -1;
        private static int s_F8HdrOnlyMainRgb = -1;
        private static int s_F8HdrOnlyMainRgba = -1;
        private static int s_F8HdrOnlyCem11Rgb = -1;
        private static int s_F8HdrOnlyCem11Rgba = -1;

        private static ComputeShader s_Hdr8FastShader;
        private static int s_Eight8HdrResetQueues = -1;
        private static int s_Eight8HdrCompactQueue = -1;
        private static int s_F8HdrRgb = -1;
        private static int s_F8HdrRgba = -1;
        private static int s_F8HdrMedRgb = -1;
        private static int s_F8HdrMedRgba = -1;

        private static ComputeShader s_Hdr8MediumShader;
        private static int s_M8HdrSmooth1pMed = -1;
        private static int s_M8HdrSmooth1pTho = -1;
        private static int s_M8HdrTexC7Med = -1;
        private static int s_M8HdrTexC11Med = -1;
        private static int s_M8HdrTexC7 = -1;
        private static int s_M8HdrTexC11 = -1;
        private static int s_M8HdrDp = -1;
        private static int s_M8HdrP2 = -1;

        private static bool s_Hdr8LoadAttempted;

        private static ComputeBuffer s_EightHdrQueueA, s_EightHdrQueueB;
        private static int s_EightHdrQueueCap;

        private static readonly int s_PropEightHdrErrorRT = Shader.PropertyToID("_AstcEightHdrErrorRT");
        private static readonly int s_PropEightHdrMetaRT = Shader.PropertyToID("_AstcEightHdrMetaRT");

        private static bool EnsureEightHdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_EightHdrQueueCap && s_EightHdrQueueA != null && s_EightHdrQueueB != null)
                return true;
            s_EightHdrQueueA?.Dispose();
            s_EightHdrQueueB?.Dispose();
            s_EightHdrQueueA = s_EightHdrQueueB = null;
            s_EightHdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 17000);
            int words = 8 + cap * 4;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_EightHdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_EightHdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_EightHdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_EightHdrQueueA?.Dispose();
                s_EightHdrQueueB?.Dispose();
                s_EightHdrQueueA = s_EightHdrQueueB = null;
                s_EightHdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureEightHdrLoaded(uint qualityTier, uint mode)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr8LoadAttempted)
            {
                s_Hdr8LoadAttempted = true;
                s_Hdr8FastOnlyShader = Resources.Load<ComputeShader>("AstcHdr8FastOnly");
                if (s_Hdr8FastOnlyShader != null)
                {
                    s_F8HdrOnlyReset = FindSupportedHdrKernel(s_Hdr8FastOnlyShader, "Fast8Hdr_ResetQueues");
                    s_F8HdrOnlyMainRgb = FindSupportedHdrKernel(s_Hdr8FastOnlyShader, "Fast8Hdr_Only_Main_Rgb");
                    s_F8HdrOnlyMainRgba = FindSupportedHdrKernel(s_Hdr8FastOnlyShader, "Fast8Hdr_Only_Main_Rgba");
                    s_F8HdrOnlyCem11Rgb = FindSupportedHdrKernel(s_Hdr8FastOnlyShader, "Fast8Hdr_Only_Cem11_Rgb");
                    s_F8HdrOnlyCem11Rgba = FindSupportedHdrKernel(s_Hdr8FastOnlyShader, "Fast8Hdr_Only_Cem11_Rgba");
                }
                s_Hdr8FastShader = Resources.Load<ComputeShader>("AstcHdr8Fast");
                if (s_Hdr8FastShader != null)
                {
                    s_Eight8HdrResetQueues = FindSupportedHdrKernel(s_Hdr8FastShader, "Eight8HdrResetQueues");
                    s_Eight8HdrCompactQueue = FindSupportedHdrKernel(s_Hdr8FastShader, "Eight8HdrCompactQueue");
                    s_F8HdrRgb = FindSupportedHdrKernel(s_Hdr8FastShader, "Fast8Hdr_Rgb");
                    s_F8HdrRgba = FindSupportedHdrKernel(s_Hdr8FastShader, "Fast8Hdr_Rgba");
                    s_F8HdrMedRgb = FindSupportedHdrKernel(s_Hdr8FastShader, "Fast8Hdr_Med_Rgb");
                    s_F8HdrMedRgba = FindSupportedHdrKernel(s_Hdr8FastShader, "Fast8Hdr_Med_Rgba");
                }
                s_Hdr8MediumShader = Resources.Load<ComputeShader>("AstcHdr8Medium");
                if (s_Hdr8MediumShader != null)
                {
                    s_M8HdrSmooth1pMed = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_Smooth1P_Med");
                    s_M8HdrSmooth1pTho = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_Smooth1P_Tho");
                    s_M8HdrTexC7Med = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_TexCem7_Med");
                    s_M8HdrTexC11Med = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_TexCem11_Med");
                    s_M8HdrTexC7 = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_TexCem7");
                    s_M8HdrTexC11 = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_TexCem11");
                    s_M8HdrDp = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_DP");
                    s_M8HdrP2 = FindSupportedHdrKernel(s_Hdr8MediumShader, "Med8Hdr_P2");
                }
            }

            bool isRgba = (mode == k_ModeHdrRgba);
            if (qualityTier == 0u)
                return s_Hdr8FastOnlyShader != null && s_F8HdrOnlyReset >= 0
                    && (isRgba
                        ? (s_F8HdrOnlyMainRgba >= 0 && s_F8HdrOnlyCem11Rgba >= 0)
                        : (s_F8HdrOnlyMainRgb >= 0 && s_F8HdrOnlyCem11Rgb >= 0));

            int kFast = qualityTier >= 2u ? (isRgba ? s_F8HdrRgba : s_F8HdrRgb) : (isRgba ? s_F8HdrMedRgba : s_F8HdrMedRgb);
            int kSmooth = qualityTier >= 2u ? s_M8HdrSmooth1pTho : s_M8HdrSmooth1pMed;
            int kTexC7 = qualityTier >= 2u ? s_M8HdrTexC7 : s_M8HdrTexC7Med;
            int kTexC11 = qualityTier >= 2u ? s_M8HdrTexC11 : s_M8HdrTexC11Med;
            bool baseOk = s_Eight8HdrResetQueues >= 0 && kFast >= 0
                && kSmooth >= 0 && kTexC7 >= 0 && kTexC11 >= 0;
            if (qualityTier < 2u)
                return baseOk;
            return baseOk && s_Eight8HdrCompactQueue >= 0 && s_M8HdrDp >= 0 && s_M8HdrP2 >= 0;
        }

        private static bool TryRecordEightHdr(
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
            if (blockSize != AstcEnumValues.Block8x8 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureEightHdrQueues(columns * rows))
                return false;
            if (!EnsureEightHdrLoaded(qualityTier, mode))
                return false;

            int groupsX = (columns + 7) >> 3;
            int groupsY = (rows + 7) >> 3;
            bool isRgba = (mode == k_ModeHdrRgba);

            if (qualityTier == 0u)
            {
                int kMain = isRgba ? s_F8HdrOnlyMainRgba : s_F8HdrOnlyMainRgb;
                int kCem11 = isRgba ? s_F8HdrOnlyCem11Rgba : s_F8HdrOnlyCem11Rgb;
                timestamp?.RecordStart(cmd);

                SetCommonUniforms(cmd, s_Hdr8FastOnlyShader, width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeIntParam(s_Hdr8FastOnlyShader, s_PropSixPassParam, 0);

                cmd.SetComputeTextureParam(s_Hdr8FastOnlyShader, s_F8HdrOnlyReset, s_PropSourceTex, source);
                cmd.SetComputeBufferParam(s_Hdr8FastOnlyShader, s_F8HdrOnlyReset, s_PropSixQueueA, s_EightHdrQueueA);
                cmd.DispatchCompute(s_Hdr8FastOnlyShader, s_F8HdrOnlyReset, 1, 1, 1);

                cmd.SetComputeTextureParam(s_Hdr8FastOnlyShader, kMain, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr8FastOnlyShader, kMain, s_PropDestTex, destBlocks);
                cmd.SetComputeBufferParam(s_Hdr8FastOnlyShader, kMain, s_PropSixQueueA, s_EightHdrQueueA);
                cmd.DispatchCompute(s_Hdr8FastOnlyShader, kMain, groupsX, groupsY, 1);

                cmd.SetComputeTextureParam(s_Hdr8FastOnlyShader, kCem11, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr8FastOnlyShader, kCem11, s_PropDestTex, destBlocks);
                cmd.SetComputeBufferParam(s_Hdr8FastOnlyShader, kCem11, s_PropSixQueueRead, s_EightHdrQueueA);
                cmd.DispatchCompute(s_Hdr8FastOnlyShader, kCem11, s_EightHdrQueueA, 0);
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
            cmd.GetTemporaryRT(s_PropEightHdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropEightHdrMetaRT, metaDesc, FilterMode.Point);
            var errRT = new RenderTargetIdentifier(s_PropEightHdrErrorRT);
            var metaRT = new RenderTargetIdentifier(s_PropEightHdrMetaRT);

            void ResetHdrQueues(int which)
            {
                if (which == 0)
                {
                    BindSixRgbaCommon(cmd, s_Hdr8FastShader, s_Eight8HdrResetQueues, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                }
                cmd.SetComputeBufferParam(s_Hdr8FastShader, s_Eight8HdrResetQueues, s_PropSixQueueA, s_EightHdrQueueA);
                cmd.SetComputeBufferParam(s_Hdr8FastShader, s_Eight8HdrResetQueues, s_PropSixQueueB, s_EightHdrQueueB);
                cmd.SetComputeIntParam(s_Hdr8FastShader, s_PropSixPassParam, which);
                cmd.DispatchCompute(s_Hdr8FastShader, s_Eight8HdrResetQueues, 1, 1, 1);
            }

            void CompactHdrQueue(uint errThreshold)
            {
                ResetHdrQueues(1);
                cmd.SetComputeTextureParam(s_Hdr8FastShader, s_Eight8HdrCompactQueue, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr8FastShader, s_Eight8HdrCompactQueue, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr8FastShader, s_Eight8HdrCompactQueue, s_PropSixQueueRead, s_EightHdrQueueB);
                cmd.SetComputeBufferParam(s_Hdr8FastShader, s_Eight8HdrCompactQueue, s_PropSixQueueA, s_EightHdrQueueA);
                cmd.SetComputeIntParam(s_Hdr8FastShader, s_PropSixPassParam, unchecked((int)errThreshold));
                cmd.DispatchCompute(s_Hdr8FastShader, s_Eight8HdrCompactQueue, s_EightHdrQueueB, 0);
            }

            void DispatchHdrIndirect(int kernel, ComputeBuffer queue)
            {
                cmd.SetComputeTextureParam(s_Hdr8MediumShader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr8MediumShader, kernel, s_PropDestTex, destBlocks);
                cmd.SetComputeTextureParam(s_Hdr8MediumShader, kernel, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr8MediumShader, kernel, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr8MediumShader, kernel, s_PropSixQueueRead, queue);
                cmd.DispatchCompute(s_Hdr8MediumShader, kernel, queue, 0);
            }

            timestamp?.RecordStart(cmd);
            ResetHdrQueues(0);

            int kFastBase = qualityTier >= 2u ? (isRgba ? s_F8HdrRgba : s_F8HdrRgb) : (isRgba ? s_F8HdrMedRgba : s_F8HdrMedRgb);
            BindSixRgbaCommon(cmd, s_Hdr8FastShader, kFastBase, source, destBlocks,
                width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeTextureParam(s_Hdr8FastShader, kFastBase, s_PropSixLdrErrorTex, errRT);
            cmd.SetComputeTextureParam(s_Hdr8FastShader, kFastBase, s_PropSixLdrMetaTex, metaRT);
            cmd.SetComputeBufferParam(s_Hdr8FastShader, kFastBase, s_PropSixQueueB, s_EightHdrQueueB);
            cmd.DispatchCompute(s_Hdr8FastShader, kFastBase, groupsX, groupsY, 1);

            // Pass 2: Split 1P refinement kernels (all reading QueueB — strictly 4 RW UAVs in Fast8Hdr_Impl)
            SetCommonUniforms(cmd, s_Hdr8MediumShader, width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeIntParam(s_Hdr8MediumShader, s_PropSixPassParam, 0);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M8HdrSmooth1pTho : s_M8HdrSmooth1pMed, s_EightHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M8HdrTexC7 : s_M8HdrTexC7Med, s_EightHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M8HdrTexC11 : s_M8HdrTexC11Med, s_EightHdrQueueB);

            // Pass 3 (Dual-Plane + 2-Partition): Thorough only
            if (qualityTier >= 2u)
            {
                DispatchHdrIndirect(s_M8HdrDp, s_EightHdrQueueB);
                uint p2Threshold = 95000u;
                CompactHdrQueue(p2Threshold);
                DispatchHdrIndirect(s_M8HdrP2, s_EightHdrQueueA);
            }

            cmd.ReleaseTemporaryRT(s_PropEightHdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropEightHdrErrorRT);
            return true;
        }

        private static bool TryDispatchEightHdr(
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
            if (blockSize != AstcEnumValues.Block8x8 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureEightHdrQueues(columns * rows))
                return false;
            if (!EnsureEightHdrLoaded(qualityTier, mode))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 8x8 HDR" };
            TryRecordEightHdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseEightHdr()
        {
            s_Hdr8FastOnlyShader = null;
            s_Hdr8FastShader = null;
            s_Eight8HdrResetQueues = -1;
            s_Eight8HdrCompactQueue = -1;
            s_F8HdrOnlyReset = -1;
            s_F8HdrOnlyMainRgb = -1;
            s_F8HdrOnlyMainRgba = -1;
            s_F8HdrOnlyCem11Rgb = -1;
            s_F8HdrOnlyCem11Rgba = -1;
            s_F8HdrRgb = -1;
            s_F8HdrRgba = -1;
            s_F8HdrMedRgb = -1;
            s_F8HdrMedRgba = -1;

            s_Hdr8MediumShader = null;
            s_M8HdrSmooth1pMed = -1;
            s_M8HdrSmooth1pTho = -1;
            s_M8HdrTexC7Med = -1;
            s_M8HdrTexC11Med = -1;
            s_M8HdrTexC7 = -1;
            s_M8HdrTexC11 = -1;
            s_M8HdrDp = -1;
            s_M8HdrP2 = -1;
            s_Hdr8LoadAttempted = false;

            ReleaseEightHdrMipAtlas();

            s_EightHdrQueueA?.Dispose();
            s_EightHdrQueueB?.Dispose();
            s_EightHdrQueueA = s_EightHdrQueueB = null;
            s_EightHdrQueueCap = 0;
        }
    }
}

using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr5FastOnlyShader;
        private static int s_F5HdrOnlyRgb = -1;
        private static int s_F5HdrOnlyRgba = -1;
        private static int s_F5HdrOnlyRgbTail = -1;
        private static int s_F5HdrOnlyRgbaTail = -1;

        private static ComputeShader s_Hdr5FastShader;
        private static int s_Five5HdrResetQueues = -1;
        private static int s_Five5HdrCompactQueue = -1;
        private static int s_F5HdrRgb = -1;
        private static int s_F5HdrRgba = -1;

        private static ComputeShader s_Hdr5MediumShader;
        private static int s_M5HdrSmooth1pMed = -1;
        private static int s_M5HdrSmooth1pTho = -1;
        private static int s_M5HdrTexC7Med = -1;
        private static int s_M5HdrTexC11Med = -1;
        private static int s_M5HdrTexC7 = -1;
        private static int s_M5HdrTexC11 = -1;
        private static int s_M5HdrDp = -1;
        private static int s_M5HdrP2 = -1;

        private static bool s_Hdr5LoadAttempted;

        private static ComputeBuffer s_FiveHdrQueueA, s_FiveHdrQueueB;
        private static int s_FiveHdrQueueCap;

        private static readonly int s_PropFiveHdrErrorRT = Shader.PropertyToID("_AstcFiveHdrErrorRT");
        private static readonly int s_PropFiveHdrMetaRT = Shader.PropertyToID("_AstcFiveHdrMetaRT");

        private static bool EnsureFiveHdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_FiveHdrQueueCap && s_FiveHdrQueueA != null && s_FiveHdrQueueB != null)
                return true;
            s_FiveHdrQueueA?.Dispose();
            s_FiveHdrQueueB?.Dispose();
            s_FiveHdrQueueA = s_FiveHdrQueueB = null;
            s_FiveHdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 42500);
            int words = 8 + cap * 3;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_FiveHdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_FiveHdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_FiveHdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_FiveHdrQueueA?.Dispose();
                s_FiveHdrQueueB?.Dispose();
                s_FiveHdrQueueA = s_FiveHdrQueueB = null;
                s_FiveHdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureFiveHdrLoaded(uint qualityTier, uint mode)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr5LoadAttempted)
            {
                s_Hdr5LoadAttempted = true;
                s_Hdr5FastOnlyShader = Resources.Load<ComputeShader>("AstcHdr5FastOnly");
                if (s_Hdr5FastOnlyShader != null)
                {
                    s_F5HdrOnlyRgb = FindSupportedHdrKernel(s_Hdr5FastOnlyShader, "Fast5Hdr_Only_Rgb");
                    s_F5HdrOnlyRgba = FindSupportedHdrKernel(s_Hdr5FastOnlyShader, "Fast5Hdr_Only_Rgba");
                    s_F5HdrOnlyRgbTail = FindSupportedHdrKernel(s_Hdr5FastOnlyShader, "Fast5Hdr_Only_Rgb_Tail");
                    s_F5HdrOnlyRgbaTail = FindSupportedHdrKernel(s_Hdr5FastOnlyShader, "Fast5Hdr_Only_Rgba_Tail");
                }
                s_Hdr5FastShader = Resources.Load<ComputeShader>("AstcHdr5Fast");
                if (s_Hdr5FastShader != null)
                {
                    s_Five5HdrResetQueues = FindSupportedHdrKernel(s_Hdr5FastShader, "Five5HdrResetQueues");
                    s_Five5HdrCompactQueue = FindSupportedHdrKernel(s_Hdr5FastShader, "Five5HdrCompactQueue");
                    s_F5HdrRgb = FindSupportedHdrKernel(s_Hdr5FastShader, "Fast5Hdr_Rgb");
                    s_F5HdrRgba = FindSupportedHdrKernel(s_Hdr5FastShader, "Fast5Hdr_Rgba");
                }
                s_Hdr5MediumShader = Resources.Load<ComputeShader>("AstcHdr5Medium");
                if (s_Hdr5MediumShader != null)
                {
                    s_M5HdrSmooth1pMed = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_Smooth1P_Med");
                    s_M5HdrSmooth1pTho = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_Smooth1P_Tho");
                    s_M5HdrTexC7Med = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_TexCem7_Med");
                    s_M5HdrTexC11Med = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_TexCem11_Med");
                    s_M5HdrTexC7 = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_TexCem7");
                    s_M5HdrTexC11 = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_TexCem11");
                    s_M5HdrDp = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_DP");
                    s_M5HdrP2 = FindSupportedHdrKernel(s_Hdr5MediumShader, "Med5Hdr_P2");
                }
            }

            bool isRgba = (mode == k_ModeHdrRgba);
            if (qualityTier == 0u)
            {
                return s_Hdr5FastOnlyShader != null && (isRgba ? s_F5HdrOnlyRgba >= 0 : s_F5HdrOnlyRgb >= 0);
            }

            int kFast = isRgba ? s_F5HdrRgba : s_F5HdrRgb;
            int kSmoothMed = qualityTier >= 2u ? s_M5HdrSmooth1pTho : s_M5HdrSmooth1pMed;
            int kTexC7 = qualityTier >= 2u ? s_M5HdrTexC7 : s_M5HdrTexC7Med;
            int kTexC11 = qualityTier >= 2u ? s_M5HdrTexC11 : s_M5HdrTexC11Med;
            bool baseOk = s_Five5HdrResetQueues >= 0 && kFast >= 0
                && kSmoothMed >= 0 && kTexC7 >= 0 && kTexC11 >= 0;
            if (qualityTier < 2u)
                return baseOk;
            return baseOk && s_Five5HdrCompactQueue >= 0 && s_M5HdrDp >= 0 && s_M5HdrP2 >= 0;
        }

        private static bool TryRecordFiveHdr(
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
            AstcGpuTimestamp timestamp = null,
            ComputeBuffer glesMip0TailBuffer = null)
        {
            if (blockSize != AstcEnumValues.Block5x5 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (qualityTier > 0u && (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureFiveHdrQueues(columns * rows)))
                return false;
            if (!EnsureFiveHdrLoaded(qualityTier, mode))
                return false;

            int groupsX = (columns + 7) >> 3;
            int groupsY = (rows + 7) >> 3;
            bool isRgba = (mode == k_ModeHdrRgba);

            if (qualityTier == 0u)
            {
                bool useDirectTail = glesMip0TailBuffer != null && columns == 205 && rows == 205
                    && (isRgba ? s_F5HdrOnlyRgbaTail >= 0 : s_F5HdrOnlyRgbTail >= 0);
                int kOnly = useDirectTail
                    ? (isRgba ? s_F5HdrOnlyRgbaTail : s_F5HdrOnlyRgbTail)
                    : (isRgba ? s_F5HdrOnlyRgba : s_F5HdrOnlyRgb);
                cmd.SetComputeIntParam(s_Hdr5FastOnlyShader, s_PropSrcWidth, width);
                cmd.SetComputeIntParam(s_Hdr5FastOnlyShader, s_PropSrcHeight, height);
                cmd.SetComputeIntParam(s_Hdr5FastOnlyShader, s_PropMipLevel, sourceMip);
                cmd.SetComputeIntParam(s_Hdr5FastOnlyShader, s_PropBlockCountX, columns);
                cmd.SetComputeIntParam(s_Hdr5FastOnlyShader, s_PropBlockCountY, rows);
                cmd.SetComputeTextureParam(s_Hdr5FastOnlyShader, kOnly, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr5FastOnlyShader, kOnly, s_PropDestTex, destBlocks);
                if (useDirectTail)
                    cmd.SetComputeBufferParam(s_Hdr5FastOnlyShader, kOnly, s_PropFiveMipTailBlocks, glesMip0TailBuffer);
                timestamp?.RecordStart(cmd);
                cmd.DispatchCompute(s_Hdr5FastOnlyShader, kOnly, groupsX, groupsY, 1);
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
            cmd.GetTemporaryRT(s_PropFiveHdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropFiveHdrMetaRT, metaDesc, FilterMode.Point);
            var errRT = new RenderTargetIdentifier(s_PropFiveHdrErrorRT);
            var metaRT = new RenderTargetIdentifier(s_PropFiveHdrMetaRT);

            void ResetHdrQueues(int which)
            {
                if (which == 0)
                {
                    BindSixRgbaCommon(cmd, s_Hdr5FastShader, s_Five5HdrResetQueues, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                }
                cmd.SetComputeBufferParam(s_Hdr5FastShader, s_Five5HdrResetQueues, s_PropSixQueueA, s_FiveHdrQueueA);
                cmd.SetComputeBufferParam(s_Hdr5FastShader, s_Five5HdrResetQueues, s_PropSixQueueB, s_FiveHdrQueueB);
                cmd.SetComputeIntParam(s_Hdr5FastShader, s_PropSixPassParam, which);
                cmd.DispatchCompute(s_Hdr5FastShader, s_Five5HdrResetQueues, 1, 1, 1);
            }

            void CompactHdrQueue(uint passParam)
            {
                ResetHdrQueues(1);
                cmd.SetComputeTextureParam(s_Hdr5FastShader, s_Five5HdrCompactQueue, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr5FastShader, s_Five5HdrCompactQueue, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr5FastShader, s_Five5HdrCompactQueue, s_PropSixQueueRead, s_FiveHdrQueueB);
                cmd.SetComputeBufferParam(s_Hdr5FastShader, s_Five5HdrCompactQueue, s_PropSixQueueA, s_FiveHdrQueueA);
                cmd.SetComputeIntParam(s_Hdr5FastShader, s_PropSixPassParam, unchecked((int)passParam));
                cmd.DispatchCompute(s_Hdr5FastShader, s_Five5HdrCompactQueue, s_FiveHdrQueueB, 0);
            }

            void DispatchHdrIndirect(int kernel, ComputeBuffer queue)
            {
                cmd.SetComputeTextureParam(s_Hdr5MediumShader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr5MediumShader, kernel, s_PropDestTex, destBlocks);
                cmd.SetComputeTextureParam(s_Hdr5MediumShader, kernel, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr5MediumShader, kernel, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr5MediumShader, kernel, s_PropSixQueueRead, queue);
                cmd.DispatchCompute(s_Hdr5MediumShader, kernel, queue, 0);
            }

            timestamp?.RecordStart(cmd);
            ResetHdrQueues(0);

            int kFastBase = isRgba ? s_F5HdrRgba : s_F5HdrRgb;
            BindSixRgbaCommon(cmd, s_Hdr5FastShader, kFastBase, source, destBlocks,
                width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeTextureParam(s_Hdr5FastShader, kFastBase, s_PropSixLdrErrorTex, errRT);
            cmd.SetComputeTextureParam(s_Hdr5FastShader, kFastBase, s_PropSixLdrMetaTex, metaRT);
            cmd.SetComputeBufferParam(s_Hdr5FastShader, kFastBase, s_PropSixQueueB, s_FiveHdrQueueB);
            cmd.DispatchCompute(s_Hdr5FastShader, kFastBase, groupsX, groupsY, 1);

            // Pass 2: Split 1P refinement kernels
            SetCommonUniforms(cmd, s_Hdr5MediumShader, width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeIntParam(s_Hdr5MediumShader, s_PropSixPassParam, 0);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M5HdrSmooth1pTho : s_M5HdrSmooth1pMed, s_FiveHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M5HdrTexC7 : s_M5HdrTexC7Med, s_FiveHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M5HdrTexC11 : s_M5HdrTexC11Med, s_FiveHdrQueueB);

            // Pass 3 (Dual-Plane + 2-Partition): Thorough only
            if (qualityTier >= 2u)
            {
                CompactHdrQueue(0x80000000u | 1800u);
                DispatchHdrIndirect(s_M5HdrDp, s_FiveHdrQueueA);
                CompactHdrQueue(7500u);
                DispatchHdrIndirect(s_M5HdrP2, s_FiveHdrQueueA);
            }

            cmd.ReleaseTemporaryRT(s_PropFiveHdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropFiveHdrErrorRT);
            return true;
        }

        private static bool TryDispatchFiveHdr(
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
            if (blockSize != AstcEnumValues.Block5x5 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (qualityTier > 0u && (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureFiveHdrQueues(columns * rows)))
                return false;
            if (!EnsureFiveHdrLoaded(qualityTier, mode))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 5x5 HDR" };
            TryRecordFiveHdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseFiveHdr()
        {
            s_Hdr5FastOnlyShader = null;
            s_F5HdrOnlyRgb = -1;
            s_F5HdrOnlyRgba = -1;
            s_F5HdrOnlyRgbTail = -1;
            s_F5HdrOnlyRgbaTail = -1;

            s_Hdr5FastShader = null;
            s_Five5HdrResetQueues = -1;
            s_Five5HdrCompactQueue = -1;
            s_F5HdrRgb = -1;
            s_F5HdrRgba = -1;

            s_Hdr5MediumShader = null;
            s_M5HdrSmooth1pMed = -1;
            s_M5HdrSmooth1pTho = -1;
            s_M5HdrTexC7Med = -1;
            s_M5HdrTexC11Med = -1;
            s_M5HdrTexC7 = -1;
            s_M5HdrTexC11 = -1;
            s_M5HdrDp = -1;
            s_M5HdrP2 = -1;
            s_Hdr5LoadAttempted = false;

            ReleaseFiveHdrMipAtlas();

            s_FiveHdrQueueA?.Dispose();
            s_FiveHdrQueueB?.Dispose();
            s_FiveHdrQueueA = s_FiveHdrQueueB = null;
            s_FiveHdrQueueCap = 0;
        }
    }
}

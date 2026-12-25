using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Hdr12FastOnlyShader;
        private static int s_F12HdrOnlyReset = -1;
        private static int s_F12HdrOnlyMainRgb = -1;
        private static int s_F12HdrOnlyMainRgba = -1;
        private static int s_F12HdrOnlyCem11Rgb = -1;
        private static int s_F12HdrOnlyCem11Rgba = -1;

        private static ComputeShader s_Hdr12FastShader;
        private static int s_Twelve12HdrResetQueues = -1;
        private static int s_Twelve12HdrCompactQueue = -1;
        private static int s_F12HdrRgb = -1;
        private static int s_F12HdrRgba = -1;
        private static int s_F12HdrMedRgb = -1;
        private static int s_F12HdrMedRgba = -1;

        private static ComputeShader s_Hdr12MediumShader;
        private static int s_M12HdrSmooth1pMed = -1;
        private static int s_M12HdrSmooth1pTho = -1;
        private static int s_M12HdrTexC7Med = -1;
        private static int s_M12HdrTexC11Med = -1;
        private static int s_M12HdrTexC7 = -1;
        private static int s_M12HdrTexC11 = -1;
        private static int s_M12HdrDp = -1;
        private static int s_M12HdrP2 = -1;

        private static bool s_Hdr12LoadAttempted;

        private static ComputeBuffer s_TwelveHdrQueueA, s_TwelveHdrQueueB;
        private static int s_TwelveHdrQueueCap;

        private static readonly int s_PropTwelveHdrErrorRT = Shader.PropertyToID("_AstcTwelveHdrErrorRT");
        private static readonly int s_PropTwelveHdrMetaRT = Shader.PropertyToID("_AstcTwelveHdrMetaRT");

        private static bool EnsureTwelveHdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_TwelveHdrQueueCap && s_TwelveHdrQueueA != null && s_TwelveHdrQueueB != null)
                return true;
            s_TwelveHdrQueueA?.Dispose();
            s_TwelveHdrQueueB?.Dispose();
            s_TwelveHdrQueueA = s_TwelveHdrQueueB = null;
            s_TwelveHdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 8000);
            int words = 8 + cap * 4;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_TwelveHdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TwelveHdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TwelveHdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_TwelveHdrQueueA?.Dispose();
                s_TwelveHdrQueueB?.Dispose();
                s_TwelveHdrQueueA = s_TwelveHdrQueueB = null;
                s_TwelveHdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureTwelveHdrLoaded(uint qualityTier, uint mode)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Hdr12LoadAttempted)
            {
                s_Hdr12LoadAttempted = true;
                s_Hdr12FastOnlyShader = Resources.Load<ComputeShader>("AstcHdr12FastOnly");
                if (s_Hdr12FastOnlyShader != null)
                {
                    s_F12HdrOnlyReset = FindSupportedHdrKernel(s_Hdr12FastOnlyShader, "Fast12Hdr_ResetQueues");
                    s_F12HdrOnlyMainRgb = FindSupportedHdrKernel(s_Hdr12FastOnlyShader, "Fast12Hdr_Only_Main_Rgb");
                    s_F12HdrOnlyMainRgba = FindSupportedHdrKernel(s_Hdr12FastOnlyShader, "Fast12Hdr_Only_Main_Rgba");
                    s_F12HdrOnlyCem11Rgb = FindSupportedHdrKernel(s_Hdr12FastOnlyShader, "Fast12Hdr_Only_Cem11_Rgb");
                    s_F12HdrOnlyCem11Rgba = FindSupportedHdrKernel(s_Hdr12FastOnlyShader, "Fast12Hdr_Only_Cem11_Rgba");
                }
                s_Hdr12FastShader = Resources.Load<ComputeShader>("AstcHdr12Fast");
                if (s_Hdr12FastShader != null)
                {
                    s_Twelve12HdrResetQueues = FindSupportedHdrKernel(s_Hdr12FastShader, "Twelve12HdrResetQueues");
                    s_Twelve12HdrCompactQueue = FindSupportedHdrKernel(s_Hdr12FastShader, "Twelve12HdrCompactQueue");
                    s_F12HdrRgb = FindSupportedHdrKernel(s_Hdr12FastShader, "Fast12Hdr_Rgb");
                    s_F12HdrRgba = FindSupportedHdrKernel(s_Hdr12FastShader, "Fast12Hdr_Rgba");
                    s_F12HdrMedRgb = FindSupportedHdrKernel(s_Hdr12FastShader, "Fast12Hdr_Med_Rgb");
                    s_F12HdrMedRgba = FindSupportedHdrKernel(s_Hdr12FastShader, "Fast12Hdr_Med_Rgba");
                }
                s_Hdr12MediumShader = Resources.Load<ComputeShader>("AstcHdr12Medium");
                if (s_Hdr12MediumShader != null)
                {
                    s_M12HdrSmooth1pMed = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_Smooth1P_Med");
                    s_M12HdrSmooth1pTho = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_Smooth1P_Tho");
                    s_M12HdrTexC7Med = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_TexCem7_Med");
                    s_M12HdrTexC11Med = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_TexCem11_Med");
                    s_M12HdrTexC7 = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_TexCem7");
                    s_M12HdrTexC11 = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_TexCem11");
                    s_M12HdrDp = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_DP");
                    s_M12HdrP2 = FindSupportedHdrKernel(s_Hdr12MediumShader, "Med12Hdr_P2");
                }
            }

            bool isRgba = (mode == k_ModeHdrRgba);
            if (qualityTier == 0u)
                return s_Hdr12FastOnlyShader != null && s_F12HdrOnlyReset >= 0
                    && (isRgba
                        ? (s_F12HdrOnlyMainRgba >= 0 && s_F12HdrOnlyCem11Rgba >= 0)
                        : (s_F12HdrOnlyMainRgb >= 0 && s_F12HdrOnlyCem11Rgb >= 0));

            int kFast = qualityTier >= 2u ? (isRgba ? s_F12HdrRgba : s_F12HdrRgb) : (isRgba ? s_F12HdrMedRgba : s_F12HdrMedRgb);
            int kSmooth = qualityTier >= 2u ? s_M12HdrSmooth1pTho : s_M12HdrSmooth1pMed;
            int kTexC7 = qualityTier >= 2u ? s_M12HdrTexC7 : s_M12HdrTexC7Med;
            int kTexC11 = qualityTier >= 2u ? s_M12HdrTexC11 : s_M12HdrTexC11Med;
            bool baseOk = s_Twelve12HdrResetQueues >= 0 && kFast >= 0
                && kSmooth >= 0 && kTexC7 >= 0 && kTexC11 >= 0;
            if (qualityTier < 2u)
                return baseOk;
            return baseOk && s_Twelve12HdrCompactQueue >= 0 && s_M12HdrDp >= 0 && s_M12HdrP2 >= 0;
        }

        private static bool TryRecordTwelveHdr(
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
            if (blockSize != AstcEnumValues.Block12x12 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureTwelveHdrQueues(columns * rows))
                return false;
            if (!EnsureTwelveHdrLoaded(qualityTier, mode))
                return false;

            int groupsX = (columns + 7) >> 3;
            int groupsY = (rows + 7) >> 3;
            bool isRgba = (mode == k_ModeHdrRgba);

            if (qualityTier == 0u)
            {
                int kMain = isRgba ? s_F12HdrOnlyMainRgba : s_F12HdrOnlyMainRgb;
                int kCem11 = isRgba ? s_F12HdrOnlyCem11Rgba : s_F12HdrOnlyCem11Rgb;
                timestamp?.RecordStart(cmd);

                SetCommonUniforms(cmd, s_Hdr12FastOnlyShader, width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeIntParam(s_Hdr12FastOnlyShader, s_PropSixPassParam, 0);

                cmd.SetComputeTextureParam(s_Hdr12FastOnlyShader, s_F12HdrOnlyReset, s_PropSourceTex, source);
                cmd.SetComputeBufferParam(s_Hdr12FastOnlyShader, s_F12HdrOnlyReset, s_PropSixQueueA, s_TwelveHdrQueueA);
                cmd.DispatchCompute(s_Hdr12FastOnlyShader, s_F12HdrOnlyReset, 1, 1, 1);

                cmd.SetComputeTextureParam(s_Hdr12FastOnlyShader, kMain, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr12FastOnlyShader, kMain, s_PropDestTex, destBlocks);
                cmd.SetComputeBufferParam(s_Hdr12FastOnlyShader, kMain, s_PropSixQueueA, s_TwelveHdrQueueA);
                cmd.DispatchCompute(s_Hdr12FastOnlyShader, kMain, groupsX, groupsY, 1);

                cmd.SetComputeTextureParam(s_Hdr12FastOnlyShader, kCem11, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr12FastOnlyShader, kCem11, s_PropDestTex, destBlocks);
                cmd.SetComputeBufferParam(s_Hdr12FastOnlyShader, kCem11, s_PropSixQueueRead, s_TwelveHdrQueueA);
                cmd.DispatchCompute(s_Hdr12FastOnlyShader, kCem11, s_TwelveHdrQueueA, 0);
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
            cmd.GetTemporaryRT(s_PropTwelveHdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropTwelveHdrMetaRT, metaDesc, FilterMode.Point);
            var errRT = new RenderTargetIdentifier(s_PropTwelveHdrErrorRT);
            var metaRT = new RenderTargetIdentifier(s_PropTwelveHdrMetaRT);

            void ResetHdrQueues(int which)
            {
                if (which == 0)
                {
                    BindSixRgbaCommon(cmd, s_Hdr12FastShader, s_Twelve12HdrResetQueues, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                }
                cmd.SetComputeBufferParam(s_Hdr12FastShader, s_Twelve12HdrResetQueues, s_PropSixQueueA, s_TwelveHdrQueueA);
                cmd.SetComputeBufferParam(s_Hdr12FastShader, s_Twelve12HdrResetQueues, s_PropSixQueueB, s_TwelveHdrQueueB);
                cmd.SetComputeIntParam(s_Hdr12FastShader, s_PropSixPassParam, which);
                cmd.DispatchCompute(s_Hdr12FastShader, s_Twelve12HdrResetQueues, 1, 1, 1);
            }

            void CompactHdrQueue(uint errThreshold)
            {
                ResetHdrQueues(1);
                cmd.SetComputeTextureParam(s_Hdr12FastShader, s_Twelve12HdrCompactQueue, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr12FastShader, s_Twelve12HdrCompactQueue, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr12FastShader, s_Twelve12HdrCompactQueue, s_PropSixQueueRead, s_TwelveHdrQueueB);
                cmd.SetComputeBufferParam(s_Hdr12FastShader, s_Twelve12HdrCompactQueue, s_PropSixQueueA, s_TwelveHdrQueueA);
                cmd.SetComputeIntParam(s_Hdr12FastShader, s_PropSixPassParam, unchecked((int)errThreshold));
                cmd.DispatchCompute(s_Hdr12FastShader, s_Twelve12HdrCompactQueue, s_TwelveHdrQueueB, 0);
            }

            void DispatchHdrIndirect(int kernel, ComputeBuffer queue)
            {
                cmd.SetComputeTextureParam(s_Hdr12MediumShader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Hdr12MediumShader, kernel, s_PropDestTex, destBlocks);
                cmd.SetComputeTextureParam(s_Hdr12MediumShader, kernel, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Hdr12MediumShader, kernel, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Hdr12MediumShader, kernel, s_PropSixQueueRead, queue);
                cmd.DispatchCompute(s_Hdr12MediumShader, kernel, queue, 0);
            }

            timestamp?.RecordStart(cmd);
            ResetHdrQueues(0);

            int kFastBase = qualityTier >= 2u ? (isRgba ? s_F12HdrRgba : s_F12HdrRgb) : (isRgba ? s_F12HdrMedRgba : s_F12HdrMedRgb);
            BindSixRgbaCommon(cmd, s_Hdr12FastShader, kFastBase, source, destBlocks,
                width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeTextureParam(s_Hdr12FastShader, kFastBase, s_PropSixLdrErrorTex, errRT);
            cmd.SetComputeTextureParam(s_Hdr12FastShader, kFastBase, s_PropSixLdrMetaTex, metaRT);
            cmd.SetComputeBufferParam(s_Hdr12FastShader, kFastBase, s_PropSixQueueB, s_TwelveHdrQueueB);
            cmd.DispatchCompute(s_Hdr12FastShader, kFastBase, groupsX, groupsY, 1);

            // Pass 2: Split 1P refinement kernels
            SetCommonUniforms(cmd, s_Hdr12MediumShader, width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
            cmd.SetComputeIntParam(s_Hdr12MediumShader, s_PropSixPassParam, 0);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M12HdrSmooth1pTho : s_M12HdrSmooth1pMed, s_TwelveHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M12HdrTexC7 : s_M12HdrTexC7Med, s_TwelveHdrQueueB);
            DispatchHdrIndirect(qualityTier >= 2u ? s_M12HdrTexC11 : s_M12HdrTexC11Med, s_TwelveHdrQueueB);

            // Pass 3 (Dual-Plane + 2-Partition): Thorough only
            if (qualityTier >= 2u)
            {
                DispatchHdrIndirect(s_M12HdrDp, s_TwelveHdrQueueB);
                uint p2Threshold = 216000u;
                CompactHdrQueue(p2Threshold);
                DispatchHdrIndirect(s_M12HdrP2, s_TwelveHdrQueueA);
            }

            cmd.ReleaseTemporaryRT(s_PropTwelveHdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropTwelveHdrErrorRT);
            return true;
        }

        private static bool TryDispatchTwelveHdr(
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
            if (blockSize != AstcEnumValues.Block12x12 || (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureTwelveHdrQueues(columns * rows))
                return false;
            if (!EnsureTwelveHdrLoaded(qualityTier, mode))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 12x12 HDR" };
            TryRecordTwelveHdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseTwelveHdr()
        {
            s_Hdr12FastOnlyShader = null;
            s_Hdr12FastShader = null;
            s_Twelve12HdrResetQueues = -1;
            s_Twelve12HdrCompactQueue = -1;
            s_F12HdrOnlyReset = -1;
            s_F12HdrOnlyMainRgb = -1;
            s_F12HdrOnlyMainRgba = -1;
            s_F12HdrOnlyCem11Rgb = -1;
            s_F12HdrOnlyCem11Rgba = -1;
            s_F12HdrRgb = -1;
            s_F12HdrRgba = -1;
            s_F12HdrMedRgb = -1;
            s_F12HdrMedRgba = -1;

            s_Hdr12MediumShader = null;
            s_M12HdrSmooth1pMed = -1;
            s_M12HdrSmooth1pTho = -1;
            s_M12HdrTexC7Med = -1;
            s_M12HdrTexC11Med = -1;
            s_M12HdrTexC7 = -1;
            s_M12HdrTexC11 = -1;
            s_M12HdrDp = -1;
            s_M12HdrP2 = -1;
            s_Hdr12LoadAttempted = false;

            ReleaseTwelveHdrMipAtlas();

            s_TwelveHdrQueueA?.Dispose();
            s_TwelveHdrQueueB?.Dispose();
            s_TwelveHdrQueueA = s_TwelveHdrQueueB = null;
            s_TwelveHdrQueueCap = 0;
        }
    }
}

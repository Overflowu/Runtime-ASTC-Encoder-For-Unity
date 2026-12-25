using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr5FastShader;
        private static int s_Five5ResetQueues = -1;
        private static int s_Five5CompactQueue = -1;
        private static int s_F5RgbOnlySrgb = -1, s_F5RgbOnlyLin = -1;
        private static int s_F5OpaqueOnlySrgb = -1, s_F5OpaqueOnlyLin = -1;
        private static int s_F5OpaqueFbOnlySrgb = -1, s_F5OpaqueFbOnlyLin = -1;
        private static int s_F5AlphaOnlySrgb = -1, s_F5AlphaOnlyLin = -1;
        private static int s_F5AlphaSharpOnlySrgb = -1, s_F5AlphaSharpOnlyLin = -1;
        private static int s_F5AlphaHardOnlySrgb = -1, s_F5AlphaHardOnlyLin = -1;
        private static int s_F5NormOnly = -1;
        private static int s_F5RgbSrgb = -1, s_F5RgbLin = -1;
        private static int s_F5OpaqueSrgb = -1, s_F5OpaqueLin = -1;
        private static int s_F5AlphaSrgb = -1, s_F5AlphaLin = -1;
        private static int s_F5AlphaHardSrgb = -1, s_F5AlphaHardLin = -1;
        private static int s_F5Norm = -1;

        private static ComputeShader s_Ldr5MediumShader;
        private static int s_M5Opaque1pDirSrgb = -1, s_M5Opaque1pDirLin = -1;
        private static int s_M5Opaque1pGridSrgb = -1, s_M5Opaque1pGridLin = -1;
        private static int s_M5Alpha1pSrgb = -1, s_M5Alpha1pLin = -1;
        private static int s_M5RgbDpSrgb = -1, s_M5RgbDpLin = -1;
        private static int s_M5AlphaDpSrgb = -1, s_M5AlphaDpLin = -1;
        private static int s_M5RgbP2Srgb = -1, s_M5RgbP2Lin = -1;
        private static int s_M5AlphaP2Srgb = -1, s_M5AlphaP2Lin = -1;
        private static int s_M5NormGridDp = -1, s_M5NormP2 = -1;

        private static bool s_Ldr5LoadAttempted;

        private static ComputeBuffer s_FiveLdrQueueA, s_FiveLdrQueueB, s_FiveLdrQueueC, s_FiveLdrQueueD;
        private static int s_FiveLdrQueueCap;

        private static readonly int s_PropFiveLdrErrorRT = Shader.PropertyToID("_AstcFiveLdrErrorRT");
        private static readonly int s_PropFiveLdrMetaRT = Shader.PropertyToID("_AstcFiveLdrMetaRT");

        private static bool EnsureFiveLdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_FiveLdrQueueCap && s_FiveLdrQueueA != null && s_FiveLdrQueueB != null && s_FiveLdrQueueC != null && s_FiveLdrQueueD != null)
                return true;
            s_FiveLdrQueueA?.Dispose();
            s_FiveLdrQueueB?.Dispose();
            s_FiveLdrQueueC?.Dispose();
            s_FiveLdrQueueD?.Dispose();
            s_FiveLdrQueueA = s_FiveLdrQueueB = s_FiveLdrQueueC = s_FiveLdrQueueD = null;
            s_FiveLdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 42500);
            int words = 4 + cap;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_FiveLdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_FiveLdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_FiveLdrQueueC = new ComputeBuffer(words, sizeof(uint), queueType);
                s_FiveLdrQueueD = new ComputeBuffer(words, sizeof(uint), queueType);
                s_FiveLdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_FiveLdrQueueA?.Dispose();
                s_FiveLdrQueueB?.Dispose();
                s_FiveLdrQueueC?.Dispose();
                s_FiveLdrQueueD?.Dispose();
                s_FiveLdrQueueA = s_FiveLdrQueueB = s_FiveLdrQueueC = s_FiveLdrQueueD = null;
                s_FiveLdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureFiveLdrLoaded(uint qualityTier, uint mode, bool isSRGB)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr5LoadAttempted)
            {
                s_Ldr5LoadAttempted = true;
                s_Ldr5FastShader = Resources.Load<ComputeShader>("AstcLdr5Fast");
                if (s_Ldr5FastShader != null)
                {
                    s_Five5ResetQueues = FindSupportedHdrKernel(s_Ldr5FastShader, "Five5ResetQueues");
                    s_Five5CompactQueue = FindSupportedHdrKernel(s_Ldr5FastShader, "Five5CompactQueue");
                    s_F5RgbOnlySrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Rgb_Only_Srgb");
                    s_F5RgbOnlyLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Rgb_Only_Lin");
                    s_F5OpaqueOnlySrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Opaque_Only_Srgb");
                    s_F5OpaqueOnlyLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Opaque_Only_Lin");
                    s_F5OpaqueFbOnlySrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Opaque_Fallback_Only_Srgb");
                    s_F5OpaqueFbOnlyLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Opaque_Fallback_Only_Lin");
                    s_F5AlphaOnlySrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Only_Srgb");
                    s_F5AlphaOnlyLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Only_Lin");
                    s_F5AlphaSharpOnlySrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Sharp_Only_Srgb");
                    s_F5AlphaSharpOnlyLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Sharp_Only_Lin");
                    s_F5AlphaHardOnlySrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Hard_Only_Srgb");
                    s_F5AlphaHardOnlyLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Hard_Only_Lin");
                    s_F5NormOnly = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Norm_Only");
                    s_F5RgbSrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Rgb_Srgb");
                    s_F5RgbLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Rgb_Lin");
                    s_F5OpaqueSrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Opaque_Srgb");
                    s_F5OpaqueLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Opaque_Lin");
                    s_F5AlphaSrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Srgb");
                    s_F5AlphaLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Lin");
                    s_F5AlphaHardSrgb = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Hard_Srgb");
                    s_F5AlphaHardLin = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Alpha_Hard_Lin");
                    s_F5Norm = FindSupportedHdrKernel(s_Ldr5FastShader, "Fast5Norm");
                }
                s_Ldr5MediumShader = Resources.Load<ComputeShader>("AstcLdr5Medium");
                if (s_Ldr5MediumShader != null)
                {
                    s_M5Opaque1pDirSrgb = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Opaque_1P_Direct_Srgb");
                    s_M5Opaque1pDirLin = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Opaque_1P_Direct_Lin");
                    s_M5Opaque1pGridSrgb = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Opaque_1P_Grid_Srgb");
                    s_M5Opaque1pGridLin = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Opaque_1P_Grid_Lin");
                    s_M5Alpha1pSrgb = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Alpha_1P_Srgb");
                    s_M5Alpha1pLin = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Alpha_1P_Lin");
                    s_M5RgbDpSrgb = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Rgb_DP_Srgb");
                    s_M5RgbDpLin = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Rgb_DP_Lin");
                    s_M5AlphaDpSrgb = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Alpha_DP_Srgb");
                    s_M5AlphaDpLin = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Alpha_DP_Lin");
                    s_M5RgbP2Srgb = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Rgb_P2_Srgb");
                    s_M5RgbP2Lin = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Rgb_P2_Lin");
                    s_M5AlphaP2Srgb = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Alpha_P2_Srgb");
                    s_M5AlphaP2Lin = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Alpha_P2_Lin");
                    s_M5NormGridDp = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Norm_GridDP");
                    s_M5NormP2 = FindSupportedHdrKernel(s_Ldr5MediumShader, "Med5Norm_P2");
                }
            }

            bool fastOk;
            if (mode == k_ModeLdrNormal)
                fastOk = s_Five5ResetQueues >= 0 && (qualityTier == 0u ? (s_F5NormOnly >= 0) : (s_F5Norm >= 0));
            else if (mode == k_ModeLdrRgb)
            {
                if (qualityTier == 0u)
                    fastOk = isSRGB ? (s_F5RgbOnlySrgb >= 0) : (s_F5RgbOnlyLin >= 0);
                else
                    fastOk = s_Five5ResetQueues >= 0 && s_Five5CompactQueue >= 0 && (isSRGB ? (s_F5RgbSrgb >= 0) : (s_F5RgbLin >= 0));
            }
            else if (qualityTier == 0u)
                fastOk = s_Five5ResetQueues >= 0 && (isSRGB
                    ? (s_F5OpaqueOnlySrgb >= 0 && s_F5OpaqueFbOnlySrgb >= 0 && s_F5AlphaOnlySrgb >= 0 && s_F5AlphaSharpOnlySrgb >= 0 && s_F5AlphaHardOnlySrgb >= 0)
                    : (s_F5OpaqueOnlyLin >= 0 && s_F5OpaqueFbOnlyLin >= 0 && s_F5AlphaOnlyLin >= 0 && s_F5AlphaSharpOnlyLin >= 0 && s_F5AlphaHardOnlyLin >= 0));
            else
                fastOk = s_Five5ResetQueues >= 0 && s_Five5CompactQueue >= 0 && (isSRGB
                    ? (s_F5OpaqueSrgb >= 0 && s_F5AlphaSrgb >= 0 && s_F5AlphaHardSrgb >= 0)
                    : (s_F5OpaqueLin >= 0 && s_F5AlphaLin >= 0 && s_F5AlphaHardLin >= 0));

            if (!fastOk || qualityTier == 0u)
                return fastOk;

            if (mode == k_ModeLdrNormal)
                return s_M5NormGridDp >= 0 && s_M5NormP2 >= 0;

            return isSRGB
                ? (s_M5Opaque1pDirSrgb >= 0 && s_M5Opaque1pGridSrgb >= 0 && s_M5Alpha1pSrgb >= 0 && s_M5RgbDpSrgb >= 0 && s_M5AlphaDpSrgb >= 0 && s_M5RgbP2Srgb >= 0 && s_M5AlphaP2Srgb >= 0)
                : (s_M5Opaque1pDirLin >= 0 && s_M5Opaque1pGridLin >= 0 && s_M5Alpha1pLin >= 0 && s_M5RgbDpLin >= 0 && s_M5AlphaDpLin >= 0 && s_M5RgbP2Lin >= 0 && s_M5AlphaP2Lin >= 0);
        }

        private static bool TryRecordFiveLdr(
            CommandBuffer cmd,
            RenderTargetIdentifier source,
            int sourceMip,
            RenderTargetIdentifier dest,
            int srcWidth,
            int srcHeight,
            int blockCountX,
            int blockCountY,
            BlockSize blockSize,
            uint qualityTier,
            uint mode,
            bool isSRGB,
            bool useAlphaWeight,
            AstcGpuTimestamp timestamp = null)
        {
            if (blockSize != AstcEnumValues.Block5x5 || mode > k_ModeLdrNormal)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureFiveLdrLoaded(qualityTier, mode, isSRGB))
                return false;
            int totalBlocks = blockCountX * blockCountY;
            if (!EnsureFiveLdrQueues(totalBlocks))
                return false;

            int gx = (blockCountX + 7) >> 3;
            int gy = (blockCountY + 7) >> 3;
            bool isNorm = (mode == k_ModeLdrNormal);

            timestamp?.RecordStart(cmd);

            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropQuality, (int)qualityTier);

            if (qualityTier == 0u)
            {
                if (isNorm)
                {
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, s_F5NormOnly, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, s_F5NormOnly, s_PropDestTex, dest);
                    cmd.DispatchCompute(s_Ldr5FastShader, s_F5NormOnly, gx, gy, 1);
                }
                else if (mode == k_ModeLdrRgb)
                {
                    int kRgb = isSRGB ? s_F5RgbOnlySrgb : s_F5RgbOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kRgb, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kRgb, s_PropDestTex, dest);
                    cmd.DispatchCompute(s_Ldr5FastShader, kRgb, gx, gy, 1);
                }
                else
                {
                    cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropSixPassParam, 0);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueA, s_FiveLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueB, s_FiveLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueC, s_FiveLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropEightQueueD, s_FiveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr5FastShader, s_Five5ResetQueues, 1, 1, 1);

                    int kOp = isSRGB ? s_F5OpaqueOnlySrgb : s_F5OpaqueOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOp, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOp, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOp, s_PropSixQueueA, s_FiveLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOp, s_PropSixQueueB, s_FiveLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOp, s_PropSixQueueC, s_FiveLdrQueueC);
                    cmd.DispatchCompute(s_Ldr5FastShader, kOp, gx, gy, 1);

                    int kOpFb = isSRGB ? s_F5OpaqueFbOnlySrgb : s_F5OpaqueFbOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOpFb, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOpFb, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOpFb, s_PropSixQueueRead, s_FiveLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOpFb, s_PropEightQueueD, s_FiveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr5FastShader, kOpFb, s_FiveLdrQueueA, 0u);

                    int kAl = isSRGB ? s_F5AlphaOnlySrgb : s_F5AlphaOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAl, s_PropSixQueueRead, s_FiveLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAl, s_PropSixQueueC, s_FiveLdrQueueC);
                    cmd.DispatchCompute(s_Ldr5FastShader, kAl, s_FiveLdrQueueB, 0u);

                    int kAlSharp = isSRGB ? s_F5AlphaSharpOnlySrgb : s_F5AlphaSharpOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAlSharp, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAlSharp, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAlSharp, s_PropSixQueueRead, s_FiveLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAlSharp, s_PropEightQueueD, s_FiveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr5FastShader, kAlSharp, s_FiveLdrQueueC, 0u);

                    int kAlHard = isSRGB ? s_F5AlphaHardOnlySrgb : s_F5AlphaHardOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAlHard, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAlHard, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAlHard, s_PropSixQueueRead, s_FiveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr5FastShader, kAlHard, s_FiveLdrQueueD, 0u);
                }
                return true;
            }

            var errDesc = new RenderTextureDescriptor(blockCountX, blockCountY, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true,
                msaaSamples = 1,
                useMipMap = false,
                autoGenerateMips = false,
                sRGB = false,
            };
            var metaDesc = new RenderTextureDescriptor(blockCountX, blockCountY, GraphicsFormat.R32G32B32A32_UInt, 0)
            {
                enableRandomWrite = true,
                msaaSamples = 1,
                useMipMap = false,
                autoGenerateMips = false,
                sRGB = false,
            };
            cmd.GetTemporaryRT(s_PropFiveLdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropFiveLdrMetaRT, metaDesc, FilterMode.Point);
            var errId = new RenderTargetIdentifier(s_PropFiveLdrErrorRT);
            var metaId = new RenderTargetIdentifier(s_PropFiveLdrMetaRT);

            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropSixPassParam, 0);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueA, s_FiveLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueB, s_FiveLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueC, s_FiveLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropEightQueueD, s_FiveLdrQueueD);
            cmd.DispatchCompute(s_Ldr5FastShader, s_Five5ResetQueues, 1, 1, 1);

            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr5MediumShader, s_PropQuality, (int)qualityTier);

            if (isNorm)
            {
                cmd.SetComputeTextureParam(s_Ldr5FastShader, s_F5Norm, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr5FastShader, s_F5Norm, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr5FastShader, s_F5Norm, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr5FastShader, s_F5Norm, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr5FastShader, s_F5Norm, s_PropSixQueueA, s_FiveLdrQueueA);
                cmd.DispatchCompute(s_Ldr5FastShader, s_F5Norm, gx, gy, 1);

                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormGridDp, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormGridDp, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormGridDp, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormGridDp, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr5MediumShader, s_M5NormGridDp, s_PropSixQueueRead, s_FiveLdrQueueA);
                cmd.DispatchCompute(s_Ldr5MediumShader, s_M5NormGridDp, s_FiveLdrQueueA, 0u);

                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormP2, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormP2, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormP2, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr5MediumShader, s_M5NormP2, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr5MediumShader, s_M5NormP2, s_PropSixQueueRead, s_FiveLdrQueueA);
                cmd.DispatchCompute(s_Ldr5MediumShader, s_M5NormP2, s_FiveLdrQueueA, 0u);
            }
            else
            {
                if (mode == k_ModeLdrRgb)
                {
                    int kRgb = isSRGB ? s_F5RgbSrgb : s_F5RgbLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kRgb, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kRgb, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kRgb, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kRgb, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kRgb, s_PropSixQueueA, s_FiveLdrQueueC);
                    cmd.DispatchCompute(s_Ldr5FastShader, kRgb, gx, gy, 1);
                }
                else
                {
                    int kOp = isSRGB ? s_F5OpaqueSrgb : s_F5OpaqueLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOp, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOp, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOp, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kOp, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOp, s_PropSixQueueA, s_FiveLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOp, s_PropSixQueueB, s_FiveLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kOp, s_PropEightQueueD, s_FiveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr5FastShader, kOp, gx, gy, 1);

                    int kAl = isSRGB ? s_F5AlphaSrgb : s_F5AlphaLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAl, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAl, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAl, s_PropSixQueueRead, s_FiveLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAl, s_PropSixQueueA, s_FiveLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAl, s_PropEightQueueD, s_FiveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr5FastShader, kAl, s_FiveLdrQueueB, 0u);

                    int kAlHard = isSRGB ? s_F5AlphaHardSrgb : s_F5AlphaHardLin;
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAlHard, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAlHard, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr5FastShader, kAlHard, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeBufferParam(s_Ldr5FastShader, kAlHard, s_PropSixQueueRead, s_FiveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr5FastShader, kAlHard, s_FiveLdrQueueD, 0u);
                }

                // Batch 1 (1P passes): Reset(2) + Compact(10 -> A=1P_Direct, B=1P_Grid, D=Alpha_1P)
                ResetBatchQueuesFive(cmd);
                CompactBatchFive(cmd, errId, metaId, 10);
                RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5Opaque1pDirSrgb : s_M5Opaque1pDirLin, s_FiveLdrQueueA);
                RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5Opaque1pGridSrgb : s_M5Opaque1pGridLin, s_FiveLdrQueueB);
                if (mode != k_ModeLdrRgb)
                {
                    RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5Alpha1pSrgb : s_M5Alpha1pLin, s_FiveLdrQueueD);
                }

                if (mode == k_ModeLdrRgb)
                {
                    // Batch 2 (RGB-only DP + 2P): Reset(2) + Compact(13 -> A=Rgb_DP, B=Rgb_P2)
                    ResetBatchQueuesFive(cmd);
                    CompactBatchFive(cmd, errId, metaId, 13);
                    RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5RgbDpSrgb : s_M5RgbDpLin, s_FiveLdrQueueA);
                    RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5RgbP2Srgb : s_M5RgbP2Lin, s_FiveLdrQueueB);
                }
                else
                {
                    // Batch 2 (RGBA DP): Reset(2) + Compact(11 -> A=Rgb_DP, B=Alpha_DP)
                    ResetBatchQueuesFive(cmd);
                    CompactBatchFive(cmd, errId, metaId, 11);
                    RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5RgbDpSrgb : s_M5RgbDpLin, s_FiveLdrQueueA);
                    RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5AlphaDpSrgb : s_M5AlphaDpLin, s_FiveLdrQueueB);

                    // Batch 3 (RGBA 2P): Reset(2) + Compact(12 -> A=Rgb_P2, B=Alpha_P2)
                    ResetBatchQueuesFive(cmd);
                    CompactBatchFive(cmd, errId, metaId, 12);
                    RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5RgbP2Srgb : s_M5RgbP2Lin, s_FiveLdrQueueA);
                    RunMedPassFive(cmd, source, dest, errId, metaId, isSRGB ? s_M5AlphaP2Srgb : s_M5AlphaP2Lin, s_FiveLdrQueueB);
                }
            }

            cmd.ReleaseTemporaryRT(s_PropFiveLdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropFiveLdrErrorRT);
            return true;
        }

        private static void ResetBatchQueuesFive(CommandBuffer cmd)
        {
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropSixPassParam, 2);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueA, s_FiveLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueB, s_FiveLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropSixQueueC, s_FiveLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5ResetQueues, s_PropEightQueueD, s_FiveLdrQueueD);
            cmd.DispatchCompute(s_Ldr5FastShader, s_Five5ResetQueues, 1, 1, 1);
        }

        private static void CompactBatchFive(
            CommandBuffer cmd,
            RenderTargetIdentifier errId,
            RenderTargetIdentifier metaId,
            int batchParam)
        {
            cmd.SetComputeIntParam(s_Ldr5FastShader, s_PropSixPassParam, batchParam);
            cmd.SetComputeTextureParam(s_Ldr5FastShader, s_Five5CompactQueue, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr5FastShader, s_Five5CompactQueue, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5CompactQueue, s_PropSixQueueRead, s_FiveLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5CompactQueue, s_PropSixQueueA, s_FiveLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5CompactQueue, s_PropSixQueueB, s_FiveLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr5FastShader, s_Five5CompactQueue, s_PropEightQueueD, s_FiveLdrQueueD);
            cmd.DispatchCompute(s_Ldr5FastShader, s_Five5CompactQueue, s_FiveLdrQueueC, 0u);
        }

        private static void RunMedPassFive(
            CommandBuffer cmd,
            RenderTargetIdentifier source,
            RenderTargetIdentifier dest,
            RenderTargetIdentifier errId,
            RenderTargetIdentifier metaId,
            int medKernel,
            ComputeBuffer queue)
        {
            cmd.SetComputeTextureParam(s_Ldr5MediumShader, medKernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Ldr5MediumShader, medKernel, s_PropDestTex, dest);
            cmd.SetComputeTextureParam(s_Ldr5MediumShader, medKernel, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr5MediumShader, medKernel, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr5MediumShader, medKernel, s_PropSixQueueRead, queue);
            cmd.DispatchCompute(s_Ldr5MediumShader, medKernel, queue, 0u);
        }

        private static bool TryDispatchFiveLdr(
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
            bool isSRGB,
            bool useAlphaWeight)
        {
            if (blockSize != AstcEnumValues.Block5x5 || mode > k_ModeLdrNormal || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (mode != k_ModeLdrNormal && (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureFiveLdrQueues(columns * rows)))
                return false;
            if (!EnsureFiveLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 5x5 LDR" };
            TryRecordFiveLdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseFiveLdr()
        {
            s_Ldr5FastShader = null;
            s_Ldr5MediumShader = null;
            s_Five5ResetQueues = s_Five5CompactQueue = -1;
            s_F5RgbOnlySrgb = s_F5RgbOnlyLin = -1;
            s_F5OpaqueOnlySrgb = s_F5OpaqueOnlyLin = s_F5AlphaOnlySrgb = s_F5AlphaOnlyLin = s_F5AlphaHardOnlySrgb = s_F5AlphaHardOnlyLin = s_F5NormOnly = -1;
            s_F5RgbSrgb = s_F5RgbLin = s_F5OpaqueSrgb = s_F5OpaqueLin = s_F5AlphaSrgb = s_F5AlphaLin = s_F5AlphaHardSrgb = s_F5AlphaHardLin = s_F5Norm = -1;
            s_M5Opaque1pDirSrgb = s_M5Opaque1pDirLin = s_M5Opaque1pGridSrgb = s_M5Opaque1pGridLin = -1;
            s_M5Alpha1pSrgb = s_M5Alpha1pLin = -1;
            s_M5RgbDpSrgb = s_M5RgbDpLin = s_M5AlphaDpSrgb = s_M5AlphaDpLin = s_M5RgbP2Srgb = s_M5RgbP2Lin = s_M5AlphaP2Srgb = s_M5AlphaP2Lin = -1;
            s_M5NormGridDp = s_M5NormP2 = -1;
            s_Ldr5LoadAttempted = false;
            s_FiveLdrQueueA?.Dispose(); s_FiveLdrQueueA = null;
            s_FiveLdrQueueB?.Dispose(); s_FiveLdrQueueB = null;
            s_FiveLdrQueueC?.Dispose(); s_FiveLdrQueueC = null;
            s_FiveLdrQueueD?.Dispose(); s_FiveLdrQueueD = null;
            s_FiveLdrQueueCap = 0;
            ReleaseFiveLdrMipAtlas();
        }
    }
}

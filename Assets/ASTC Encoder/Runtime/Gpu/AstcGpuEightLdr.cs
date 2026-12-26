using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr8FastShader;
        private static int s_Eight8ResetQueues = -1;
        private static int s_Eight8CompactQueue = -1;
        private static int s_F8OpaqueOnlySrgb = -1, s_F8OpaqueOnlyLin = -1;
        private static int s_F8SpecialOnlySrgb = -1, s_F8SpecialDp2pSrgb = -1, s_F8SpecialOnlyLin = -1;
        private static int s_F8SmoothOnlySrgb = -1;
        private static int s_F8OpaqueSrgb = -1, s_F8OpaqueLin = -1;
        private static int s_F8OpaqueRefitSrgb = -1, s_F8OpaqueRefitLin = -1;
        private static int s_F8AlphaOnlySrgb = -1, s_F8AlphaOnlyLin = -1;
        private static int s_F8AlphaSrgb = -1, s_F8AlphaLin = -1;
        private static int s_F8NormOnly = -1, s_F8NormCornerOnly = -1, s_F8Norm = -1;

        private static ComputeShader s_Ldr8MediumShader;
        private static int s_M8Opaque1pSrgb = -1, s_M8Opaque1pLin = -1;
        private static int s_M8Alpha1pSrgb = -1, s_M8Alpha1pLin = -1;
        private static int s_M8Alpha7x7Srgb = -1, s_M8Alpha7x7Lin = -1;
        private static int s_M8RgbaDpSrgb = -1, s_M8RgbaDpLin = -1;
        private static int s_M8RgbaP2Srgb = -1, s_M8RgbaP2Lin = -1;
        private static int s_M8NormGridDp = -1, s_M8NormP2 = -1;

        private static bool s_Ldr8LoadAttempted;

        private static ComputeBuffer s_EightLdrQueueA, s_EightLdrQueueB, s_EightLdrQueueC, s_EightLdrQueueD;
        private static int s_EightLdrQueueCap;

        private static readonly int s_PropEightQueueD = Shader.PropertyToID("_AstcQueueD");
        private static readonly int s_PropEightLdrErrorRT = Shader.PropertyToID("_AstcEightLdrErrorRT");
        private static readonly int s_PropEightLdrMetaRT = Shader.PropertyToID("_AstcEightLdrMetaRT");

        private static bool EnsureEightLdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_EightLdrQueueCap && s_EightLdrQueueA != null && s_EightLdrQueueB != null && s_EightLdrQueueC != null && s_EightLdrQueueD != null)
                return true;
            s_EightLdrQueueA?.Dispose();
            s_EightLdrQueueB?.Dispose();
            s_EightLdrQueueC?.Dispose();
            s_EightLdrQueueD?.Dispose();
            s_EightLdrQueueA = s_EightLdrQueueB = s_EightLdrQueueC = s_EightLdrQueueD = null;
            s_EightLdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 17000);
            int words = 4 + cap;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_EightLdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_EightLdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_EightLdrQueueC = new ComputeBuffer(words, sizeof(uint), queueType);
                s_EightLdrQueueD = new ComputeBuffer(words, sizeof(uint), queueType);
                s_EightLdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_EightLdrQueueA?.Dispose();
                s_EightLdrQueueB?.Dispose();
                s_EightLdrQueueC?.Dispose();
                s_EightLdrQueueD?.Dispose();
                s_EightLdrQueueA = s_EightLdrQueueB = s_EightLdrQueueC = s_EightLdrQueueD = null;
                s_EightLdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureEightLdrLoaded(uint qualityTier, uint mode, bool isSRGB)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr8LoadAttempted)
            {
                s_Ldr8LoadAttempted = true;
                s_Ldr8FastShader = Resources.Load<ComputeShader>("AstcLdr8Fast");
                if (s_Ldr8FastShader != null)
                {
                    s_Eight8ResetQueues = FindSupportedHdrKernel(s_Ldr8FastShader, "Eight8ResetQueues");
                    s_Eight8CompactQueue = FindSupportedHdrKernel(s_Ldr8FastShader, "Eight8CompactQueue");
                    s_F8OpaqueOnlySrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Opaque_Only_Srgb");
                    s_F8OpaqueOnlyLin = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Opaque_Only_Lin");
                    s_F8SpecialOnlySrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Special_Only_Srgb");
                    s_F8SpecialDp2pSrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Special_Dp2P_Srgb");
                    s_F8SpecialOnlyLin = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Special_Only_Lin");
                    s_F8SmoothOnlySrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Smooth_Only_Srgb");
                    s_F8OpaqueSrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Opaque_Srgb");
                    s_F8OpaqueLin = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Opaque_Lin");
                    s_F8OpaqueRefitSrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Opaque_Refit_Srgb");
                    s_F8OpaqueRefitLin = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Opaque_Refit_Lin");
                    s_F8AlphaOnlySrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Alpha_Only_Srgb");
                    s_F8AlphaOnlyLin = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Alpha_Only_Lin");
                    s_F8AlphaSrgb = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Alpha_Srgb");
                    s_F8AlphaLin = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Alpha_Lin");
                    s_F8NormOnly = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Norm_Only");
                    s_F8NormCornerOnly = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Norm_Corner_Only");
                    s_F8Norm = FindSupportedHdrKernel(s_Ldr8FastShader, "Fast8Norm");
                }
                s_Ldr8MediumShader = Resources.Load<ComputeShader>("AstcLdr8Medium");
                if (s_Ldr8MediumShader != null)
                {
                    s_M8Opaque1pSrgb = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Opaque_1P_Srgb");
                    s_M8Opaque1pLin = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Opaque_1P_Lin");
                    s_M8Alpha1pSrgb = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Alpha_1P_Srgb");
                    s_M8Alpha1pLin = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Alpha_1P_Lin");
                    s_M8Alpha7x7Srgb = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Alpha_7x7_Srgb");
                    s_M8Alpha7x7Lin = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Alpha_7x7_Lin");
                    s_M8RgbaDpSrgb = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Rgba_DP_Srgb");
                    s_M8RgbaDpLin = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Rgba_DP_Lin");
                    s_M8RgbaP2Srgb = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Rgba_P2_Srgb");
                    s_M8RgbaP2Lin = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Rgba_P2_Lin");
                    s_M8NormGridDp = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Norm_GridDP");
                    s_M8NormP2 = FindSupportedHdrKernel(s_Ldr8MediumShader, "Med8Norm_P2");
                }
            }

            bool fastOk;
            if (mode == k_ModeLdrNormal)
                fastOk = s_Eight8ResetQueues >= 0 && (qualityTier == 0u ? (s_F8NormOnly >= 0 && s_F8NormCornerOnly >= 0) : (s_F8Norm >= 0));
            else if (qualityTier == 0u)
                fastOk = s_Eight8ResetQueues >= 0 && (isSRGB
                    ? (s_F8OpaqueOnlySrgb >= 0 && s_F8SpecialOnlySrgb >= 0 && s_F8SpecialDp2pSrgb >= 0 && s_F8SmoothOnlySrgb >= 0 && s_F8AlphaOnlySrgb >= 0)
                    : (s_F8OpaqueOnlyLin >= 0 && s_F8SpecialOnlyLin >= 0 && s_F8AlphaOnlyLin >= 0));
            else
                fastOk = s_Eight8ResetQueues >= 0 && s_Eight8CompactQueue >= 0 && (isSRGB
                    ? (s_F8OpaqueSrgb >= 0 && s_F8OpaqueRefitSrgb >= 0 && s_F8AlphaSrgb >= 0)
                    : (s_F8OpaqueLin >= 0 && s_F8OpaqueRefitLin >= 0 && s_F8AlphaLin >= 0));

            if (!fastOk || qualityTier == 0u)
                return fastOk;

            if (mode == k_ModeLdrNormal)
                return s_M8NormGridDp >= 0 && s_M8NormP2 >= 0;

            return isSRGB
                ? (s_M8Opaque1pSrgb >= 0 && s_M8Alpha1pSrgb >= 0 && s_M8Alpha7x7Srgb >= 0 && s_M8RgbaDpSrgb >= 0 && s_M8RgbaP2Srgb >= 0)
                : (s_M8Opaque1pLin >= 0 && s_M8Alpha1pLin >= 0 && s_M8Alpha7x7Lin >= 0 && s_M8RgbaDpLin >= 0 && s_M8RgbaP2Lin >= 0);
        }

        private static bool TryRecordEightLdr(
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
            if (blockSize != AstcEnumValues.Block8x8 || mode > k_ModeLdrNormal)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureEightLdrLoaded(qualityTier, mode, isSRGB))
                return false;
            int totalBlocks = blockCountX * blockCountY;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureEightLdrQueues(totalBlocks))
                return false;

            int gx = (blockCountX + 7) >> 3;
            int gy = (blockCountY + 7) >> 3;
            bool isNorm = (mode == k_ModeLdrNormal);

            timestamp?.RecordStart(cmd);

            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropQuality, (int)qualityTier);

            if (qualityTier == 0u)
            {
                if (isNorm)
                {
                    cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropSixPassParam, 1);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueA, s_EightLdrQueueA);
                    cmd.DispatchCompute(s_Ldr8FastShader, s_Eight8ResetQueues, 1, 1, 1);

                    cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8NormOnly, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8NormOnly, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, s_F8NormOnly, s_PropSixQueueA, s_EightLdrQueueA);
                    cmd.DispatchCompute(s_Ldr8FastShader, s_F8NormOnly, gx, gy, 1);

                    cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8NormCornerOnly, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8NormCornerOnly, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, s_F8NormCornerOnly, s_PropSixQueueRead, s_EightLdrQueueA);
                    cmd.DispatchCompute(s_Ldr8FastShader, s_F8NormCornerOnly, s_EightLdrQueueA, 0u);
                }
                else
                {
                    // Lean unified constant-alpha 2D pass (opaque + zeroA) + indirect mixed-alpha (QueueB) + Special (QueueC) + Smooth/ZeroA (QueueD)
                    cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropSixPassParam, 0);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueA, s_EightLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueB, s_EightLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueC, s_EightLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropEightQueueD, s_EightLdrQueueD);
                    cmd.DispatchCompute(s_Ldr8FastShader, s_Eight8ResetQueues, 1, 1, 1);

                    int kOp = isSRGB ? s_F8OpaqueOnlySrgb : s_F8OpaqueOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kOp, s_PropSixQueueB, s_EightLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kOp, s_PropSixQueueC, s_EightLdrQueueC);
                    if (isSRGB)
                        cmd.SetComputeBufferParam(s_Ldr8FastShader, kOp, s_PropEightQueueD, s_EightLdrQueueD);
                    cmd.DispatchCompute(s_Ldr8FastShader, kOp, gx, gy, 1);

                    if (mode != k_ModeLdrRgb)
                    {
                        int kAl = isSRGB ? s_F8AlphaOnlySrgb : s_F8AlphaOnlyLin;
                        cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr8FastShader, kAl, s_PropSixQueueRead, s_EightLdrQueueB);
                        cmd.DispatchCompute(s_Ldr8FastShader, kAl, s_EightLdrQueueB, 0u);
                    }

                    int kSp = isSRGB ? s_F8SpecialOnlySrgb : s_F8SpecialOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kSp, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kSp, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kSp, s_PropSixQueueRead, s_EightLdrQueueC);
                    if (isSRGB)
                        cmd.SetComputeBufferParam(s_Ldr8FastShader, kSp, s_PropSixQueueA, s_EightLdrQueueA);
                    cmd.DispatchCompute(s_Ldr8FastShader, kSp, s_EightLdrQueueC, 0u);

                    if (isSRGB)
                    {
                        cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8SpecialDp2pSrgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8SpecialDp2pSrgb, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr8FastShader, s_F8SpecialDp2pSrgb, s_PropSixQueueRead, s_EightLdrQueueA);
                        cmd.DispatchCompute(s_Ldr8FastShader, s_F8SpecialDp2pSrgb, s_EightLdrQueueA, 0u);

                        cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8SmoothOnlySrgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8SmoothOnlySrgb, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr8FastShader, s_F8SmoothOnlySrgb, s_PropSixQueueRead, s_EightLdrQueueD);
                        cmd.DispatchCompute(s_Ldr8FastShader, s_F8SmoothOnlySrgb, s_EightLdrQueueD, 0u);
                    }
                }
                return true;
            }

            // Medium / Thorough: allocate error & meta RTs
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
            cmd.GetTemporaryRT(s_PropEightLdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropEightLdrMetaRT, metaDesc, FilterMode.Point);
            var errId = new RenderTargetIdentifier(s_PropEightLdrErrorRT);
            var metaId = new RenderTargetIdentifier(s_PropEightLdrMetaRT);

            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropSixPassParam, 0);
            cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueA, s_EightLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueB, s_EightLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueC, s_EightLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropEightQueueD, s_EightLdrQueueD);
            cmd.DispatchCompute(s_Ldr8FastShader, s_Eight8ResetQueues, 1, 1, 1);

            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr8MediumShader, s_PropQuality, (int)qualityTier);

            if (isNorm)
            {
                cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8Norm, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8Norm, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8Norm, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, s_F8Norm, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8FastShader, s_F8Norm, s_PropSixQueueA, s_EightLdrQueueA);
                cmd.DispatchCompute(s_Ldr8FastShader, s_F8Norm, gx, gy, 1);

                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormGridDp, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormGridDp, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormGridDp, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormGridDp, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8MediumShader, s_M8NormGridDp, s_PropSixQueueRead, s_EightLdrQueueA);
                cmd.DispatchCompute(s_Ldr8MediumShader, s_M8NormGridDp, s_EightLdrQueueA, 0u);

                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormP2, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormP2, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormP2, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, s_M8NormP2, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8MediumShader, s_M8NormP2, s_PropSixQueueRead, s_EightLdrQueueA);
                cmd.DispatchCompute(s_Ldr8MediumShader, s_M8NormP2, s_EightLdrQueueA, 0u);
            }
            else if (qualityTier == 1u)
            {
                // Medium single-queue direct dispatch (+ compacted Fast8Opaque_Refit for RGBA to eliminate Wave64 divergence!)
                int kOp = isSRGB ? s_F8OpaqueSrgb : s_F8OpaqueLin;
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8FastShader, kOp, s_PropSixQueueA, s_EightLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr8FastShader, kOp, s_PropSixQueueB, s_EightLdrQueueB);
                cmd.DispatchCompute(s_Ldr8FastShader, kOp, gx, gy, 1);

                ComputeBuffer opaqueMedQ;
                if (mode != k_ModeLdrRgb)
                {
                    int kRefit = isSRGB ? s_F8OpaqueRefitSrgb : s_F8OpaqueRefitLin;
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kRefit, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kRefit, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kRefit, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kRefit, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kRefit, s_PropSixQueueRead, s_EightLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kRefit, s_PropSixQueueA, s_EightLdrQueueC);
                    cmd.DispatchCompute(s_Ldr8FastShader, kRefit, s_EightLdrQueueA, 0u);

                    int kAl = isSRGB ? s_F8AlphaSrgb : s_F8AlphaLin;
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kAl, s_PropSixQueueRead, s_EightLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kAl, s_PropSixQueueA, s_EightLdrQueueD);
                    cmd.DispatchCompute(s_Ldr8FastShader, kAl, s_EightLdrQueueB, 0u);

                    opaqueMedQ = s_EightLdrQueueC;
                }
                else
                {
                    opaqueMedQ = s_EightLdrQueueA;
                }

                int kMed1p = isSRGB ? s_M8Opaque1pSrgb : s_M8Opaque1pLin;
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMed1p, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMed1p, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMed1p, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMed1p, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8MediumShader, kMed1p, s_PropSixQueueRead, opaqueMedQ);
                cmd.DispatchCompute(s_Ldr8MediumShader, kMed1p, opaqueMedQ, 0u);

                if (mode != k_ModeLdrRgb)
                {
                    int kMedAl = isSRGB ? s_M8Alpha1pSrgb : s_M8Alpha1pLin;
                    cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedAl, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedAl, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedAl, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr8MediumShader, kMedAl, s_PropSixQueueRead, s_EightLdrQueueD);
                    cmd.DispatchCompute(s_Ldr8MediumShader, kMedAl, s_EightLdrQueueD, 0u);
                }

                int kMedDp = isSRGB ? s_M8RgbaDpSrgb : s_M8RgbaDpLin;
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedDp, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedDp, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedDp, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedDp, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8MediumShader, kMedDp, s_PropSixQueueRead, opaqueMedQ);
                cmd.DispatchCompute(s_Ldr8MediumShader, kMedDp, opaqueMedQ, 0u);

                int kMedP2 = isSRGB ? s_M8RgbaP2Srgb : s_M8RgbaP2Lin;
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedP2, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedP2, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedP2, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8MediumShader, kMedP2, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8MediumShader, kMedP2, s_PropSixQueueRead, opaqueMedQ);
                cmd.DispatchCompute(s_Ldr8MediumShader, kMedP2, opaqueMedQ, 0u);
            }
            else
            {
                // Thorough: Seed into QueueC as master list, then compact per refinement pass
                int kOp = isSRGB ? s_F8OpaqueSrgb : s_F8OpaqueLin;
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr8FastShader, kOp, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr8FastShader, kOp, s_PropSixQueueA, s_EightLdrQueueC);
                cmd.SetComputeBufferParam(s_Ldr8FastShader, kOp, s_PropSixQueueB, s_EightLdrQueueB);
                cmd.DispatchCompute(s_Ldr8FastShader, kOp, gx, gy, 1);

                if (mode != k_ModeLdrRgb)
                {
                    int kAl = isSRGB ? s_F8AlphaSrgb : s_F8AlphaLin;
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr8FastShader, kAl, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kAl, s_PropSixQueueRead, s_EightLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr8FastShader, kAl, s_PropSixQueueA, s_EightLdrQueueC);
                    cmd.DispatchCompute(s_Ldr8FastShader, kAl, s_EightLdrQueueB, 0u);
                }

                // Pass 0: Compact QueueC -> QueueA (passParam=0, opaque ONLY) -> Med8Opaque_1P
                CompactAndRunEight(cmd, source, dest, errId, metaId, 0, isSRGB ? s_M8Opaque1pSrgb : s_M8Opaque1pLin);
                if (mode != k_ModeLdrRgb)
                {
                    // Pass 3: Compact QueueC -> QueueA (passParam=3, alpha ONLY) -> Med8Alpha_1P
                    CompactAndRunEight(cmd, source, dest, errId, metaId, 3, isSRGB ? s_M8Alpha1pSrgb : s_M8Alpha1pLin);
                }
                // Pass 1: Compact QueueC -> QueueA (passParam=1) -> DP
                CompactAndRunEight(cmd, source, dest, errId, metaId, 1, isSRGB ? s_M8RgbaDpSrgb : s_M8RgbaDpLin);
                // Pass 2: Compact QueueC -> QueueA (passParam=2) -> 2P (Thorough only!)
                CompactAndRunEight(cmd, source, dest, errId, metaId, 2, isSRGB ? s_M8RgbaP2Srgb : s_M8RgbaP2Lin);
            }

            cmd.ReleaseTemporaryRT(s_PropEightLdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropEightLdrErrorRT);
            return true;
        }

        private static void CompactAndRunEight(
            CommandBuffer cmd,
            RenderTargetIdentifier source,
            RenderTargetIdentifier dest,
            RenderTargetIdentifier errId,
            RenderTargetIdentifier metaId,
            int passParam,
            int medKernel)
        {
            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropSixPassParam, 1);
            cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8ResetQueues, s_PropSixQueueA, s_EightLdrQueueA);
            cmd.DispatchCompute(s_Ldr8FastShader, s_Eight8ResetQueues, 1, 1, 1);

            cmd.SetComputeIntParam(s_Ldr8FastShader, s_PropSixPassParam, passParam);
            cmd.SetComputeTextureParam(s_Ldr8FastShader, s_Eight8CompactQueue, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr8FastShader, s_Eight8CompactQueue, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8CompactQueue, s_PropSixQueueRead, s_EightLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr8FastShader, s_Eight8CompactQueue, s_PropSixQueueA, s_EightLdrQueueA);
            cmd.DispatchCompute(s_Ldr8FastShader, s_Eight8CompactQueue, s_EightLdrQueueC, 0u);

            cmd.SetComputeTextureParam(s_Ldr8MediumShader, medKernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Ldr8MediumShader, medKernel, s_PropDestTex, dest);
            cmd.SetComputeTextureParam(s_Ldr8MediumShader, medKernel, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr8MediumShader, medKernel, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr8MediumShader, medKernel, s_PropSixQueueRead, s_EightLdrQueueA);
            cmd.DispatchCompute(s_Ldr8MediumShader, medKernel, s_EightLdrQueueA, 0u);
        }

        private static bool TryDispatchEightLdr(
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
            if (blockSize != AstcEnumValues.Block8x8 || mode > k_ModeLdrNormal || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            bool needsQueues = (qualityTier != 0u) || (mode != k_ModeLdrNormal);
            if (needsQueues && (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureEightLdrQueues(columns * rows)))
                return false;
            if (!EnsureEightLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 8x8 LDR" };
            TryRecordEightLdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseEightLdr()
        {
            s_Ldr8FastShader = null;
            s_Ldr8MediumShader = null;
            s_Eight8ResetQueues = s_Eight8CompactQueue = -1;
            s_F8OpaqueOnlySrgb = s_F8OpaqueOnlyLin = s_F8SpecialOnlySrgb = s_F8SpecialOnlyLin = s_F8OpaqueSrgb = s_F8OpaqueLin = s_F8OpaqueRefitSrgb = s_F8OpaqueRefitLin = -1;
            s_F8AlphaOnlySrgb = s_F8AlphaOnlyLin = s_F8AlphaSrgb = s_F8AlphaLin = -1;
            s_F8NormOnly = s_F8Norm = -1;
            s_M8Opaque1pSrgb = s_M8Opaque1pLin = s_M8Alpha1pSrgb = s_M8Alpha1pLin = s_M8Alpha7x7Srgb = s_M8Alpha7x7Lin = -1;
            s_M8RgbaDpSrgb = s_M8RgbaDpLin = -1;
            s_M8RgbaP2Srgb = s_M8RgbaP2Lin = s_M8NormGridDp = s_M8NormP2 = -1;
            s_Ldr8LoadAttempted = false;
            s_EightLdrQueueA?.Dispose(); s_EightLdrQueueA = null;
            s_EightLdrQueueB?.Dispose(); s_EightLdrQueueB = null;
            s_EightLdrQueueC?.Dispose(); s_EightLdrQueueC = null;
            s_EightLdrQueueD?.Dispose(); s_EightLdrQueueD = null;
            s_EightLdrQueueCap = 0;
            ReleaseEightLdrMipAtlas();
        }
    }
}

using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr10FastShader;
        private static int s_Ten10ResetQueues = -1;
        private static int s_Ten10CompactQueue = -1;
        private static int s_F10RgbOnlySrgb = -1, s_F10RgbOnlyLin = -1;
        private static int s_F10OpaqueOnlySrgb = -1, s_F10OpaqueOnlyLin = -1;
        private static int s_F10Ex2OnlySrgb = -1, s_F10Ex2OnlyLin = -1;
        private static int s_F10Ex2_2DSrgb = -1, s_F10Ex2_2DLin = -1;
        private static int s_F10Ex2MedSrgb = -1, s_F10Ex2MedLin = -1;
        private static int s_F10LinDpOnly = -1;
        private static int s_F10AnisoOnlySrgb = -1;
        private static int s_F10AlphaOnlySrgb = -1, s_F10AlphaOnlyLin = -1, s_F10AlphaDpLin = -1;
        private static int s_F10OpaqueSrgb = -1, s_F10OpaqueLin = -1;
        private static int s_F10OpaqueRefitSrgb = -1, s_F10OpaqueRefitMedSrgb = -1, s_F10OpaqueRefitLin = -1;
        private static int s_F10AlphaSrgb = -1, s_F10AlphaMedSrgb = -1, s_F10AlphaLin = -1;
        private static int s_F10NormOnly = -1, s_F10Norm = -1;

        private static ComputeShader s_Ldr10MediumShader;
        private static int s_M10Opaque1pSrgb = -1, s_M10Opaque1pLin = -1, s_M10Opaque86Srgb = -1, s_M10Opaque86MedSrgb = -1;
        private static int s_M10Alpha1pSrgb = -1, s_M10Alpha1pLin = -1;
        private static int s_M10RgbaDpSrgb = -1, s_M10RgbaDpLin = -1;
        private static int s_M10RgbaP2Srgb = -1, s_M10RgbaP2Lin = -1;
        private static int s_M10NormGridDp = -1, s_M10NormP2 = -1;

        private static bool s_Ldr10LoadAttempted;

        private static ComputeBuffer s_TenLdrQueueA, s_TenLdrQueueB, s_TenLdrQueueC, s_TenLdrQueueD;
        private static int s_TenLdrQueueCap;

        private static readonly int s_PropTenLdrErrorRT = Shader.PropertyToID("_AstcTenLdrErrorRT");
        private static readonly int s_PropTenLdrMetaRT = Shader.PropertyToID("_AstcTenLdrMetaRT");

        private static bool EnsureTenLdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_TenLdrQueueCap && s_TenLdrQueueA != null && s_TenLdrQueueB != null && s_TenLdrQueueC != null && s_TenLdrQueueD != null)
                return true;
            s_TenLdrQueueA?.Dispose();
            s_TenLdrQueueB?.Dispose();
            s_TenLdrQueueC?.Dispose();
            s_TenLdrQueueD?.Dispose();
            s_TenLdrQueueA = s_TenLdrQueueB = s_TenLdrQueueC = s_TenLdrQueueD = null;
            s_TenLdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 11000);
            int words = 4 + cap;
            int wordsA = 4 + cap * 7;
            int wordsD = 4 + cap * 3;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_TenLdrQueueA = new ComputeBuffer(wordsA, sizeof(uint), queueType);
                s_TenLdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TenLdrQueueC = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TenLdrQueueD = new ComputeBuffer(wordsD, sizeof(uint), queueType);
                s_TenLdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_TenLdrQueueA?.Dispose();
                s_TenLdrQueueB?.Dispose();
                s_TenLdrQueueC?.Dispose();
                s_TenLdrQueueD?.Dispose();
                s_TenLdrQueueA = s_TenLdrQueueB = s_TenLdrQueueC = s_TenLdrQueueD = null;
                s_TenLdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureTenLdrLoaded(uint qualityTier, uint mode, bool isSRGB)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr10LoadAttempted)
            {
                s_Ldr10LoadAttempted = true;
                s_Ldr10FastShader = Resources.Load<ComputeShader>("AstcLdr10Fast");
                if (s_Ldr10FastShader != null)
                {
                    s_Ten10ResetQueues = FindSupportedHdrKernel(s_Ldr10FastShader, "Ten10ResetQueues");
                    s_Ten10CompactQueue = FindSupportedHdrKernel(s_Ldr10FastShader, "Ten10CompactQueue");
                    s_F10RgbOnlySrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Rgb_Only_Srgb");
                    s_F10RgbOnlyLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Rgb_Only_Lin");
                    s_F10OpaqueOnlySrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Opaque_Only_Srgb");
                    s_F10OpaqueOnlyLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Opaque_Only_Lin");
                    s_F10Ex2OnlySrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Ex2_Only_Srgb");
                    s_F10Ex2OnlyLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Ex2_Only_Lin");
                    s_F10Ex2_2DSrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Ex2_2D_Srgb");
                    s_F10Ex2_2DLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Ex2_2D_Lin");
                    s_F10Ex2MedSrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Ex2_Med_Srgb");
                    s_F10Ex2MedLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Ex2_Med_Lin");
                    s_F10LinDpOnly = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10LinDp_Only");
                    s_F10AnisoOnlySrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Aniso_Only_Srgb");
                    s_F10AlphaOnlySrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Alpha_Only_Srgb");
                    s_F10AlphaOnlyLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Alpha_Only_Lin");
                    s_F10AlphaDpLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Alpha_Dp_Lin");
                    s_F10OpaqueSrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Opaque_Srgb");
                    s_F10OpaqueLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Opaque_Lin");
                    s_F10OpaqueRefitSrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Opaque_Refit_Srgb");
                    s_F10OpaqueRefitMedSrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Opaque_Refit_Med_Srgb");
                    s_F10OpaqueRefitLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Opaque_Refit_Lin");
                    s_F10AlphaSrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Alpha_Srgb");
                    s_F10AlphaMedSrgb = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Alpha_Med_Srgb");
                    s_F10AlphaLin = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Alpha_Lin");
                    s_F10NormOnly = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Norm_Only");
                    s_F10Norm = FindSupportedHdrKernel(s_Ldr10FastShader, "Fast10Norm");
                }
                s_Ldr10MediumShader = Resources.Load<ComputeShader>("AstcLdr10Medium");
                if (s_Ldr10MediumShader != null)
                {
                    s_M10Opaque1pSrgb = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Opaque_1P_Srgb");
                    s_M10Opaque1pLin = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Opaque_1P_Lin");
                    s_M10Opaque86Srgb = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Opaque_86_Srgb");
                    s_M10Opaque86MedSrgb = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Opaque_86_Med_Srgb");
                    s_M10Alpha1pSrgb = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Alpha_1P_Srgb");
                    s_M10Alpha1pLin = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Alpha_1P_Lin");
                    s_M10RgbaDpSrgb = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Rgba_DP_Srgb");
                    s_M10RgbaDpLin = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Rgba_DP_Lin");
                    s_M10RgbaP2Srgb = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Rgba_P2_Srgb");
                    s_M10RgbaP2Lin = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Rgba_P2_Lin");
                    s_M10NormGridDp = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Norm_GridDP");
                    s_M10NormP2 = FindSupportedHdrKernel(s_Ldr10MediumShader, "Med10Norm_P2");
                }
            }

            bool fastOk;
            if (mode == k_ModeLdrNormal)
                fastOk = qualityTier == 0u ? (s_F10NormOnly >= 0) : (s_Ten10ResetQueues >= 0 && s_F10Norm >= 0);
            else if (mode == k_ModeLdrRgb)
            {
                if (qualityTier == 0u)
                    fastOk = s_Ten10ResetQueues >= 0 && (isSRGB
                        ? (s_F10RgbOnlySrgb >= 0 && s_F10Ex2OnlySrgb >= 0 && s_F10Ex2_2DSrgb >= 0 && s_F10AnisoOnlySrgb >= 0)
                        : (s_F10RgbOnlyLin >= 0 && s_F10Ex2OnlyLin >= 0 && s_F10Ex2_2DLin >= 0 && s_F10LinDpOnly >= 0));
                else
                    fastOk = s_Ten10ResetQueues >= 0 && s_Ten10CompactQueue >= 0 && (isSRGB
                        ? (s_F10OpaqueSrgb >= 0 && s_F10Ex2MedSrgb >= 0 && s_F10OpaqueRefitSrgb >= 0)
                        : (s_F10OpaqueLin >= 0 && s_F10Ex2MedLin >= 0 && s_F10OpaqueRefitLin >= 0));
            }
            else if (qualityTier == 0u)
                fastOk = s_Ten10ResetQueues >= 0 && s_F10LinDpOnly >= 0 && (isSRGB
                    ? (s_F10OpaqueOnlySrgb >= 0 && s_F10AlphaOnlySrgb >= 0 && s_F10AnisoOnlySrgb >= 0)
                    : (s_F10OpaqueOnlyLin >= 0 && s_F10AlphaOnlyLin >= 0 && s_F10AlphaDpLin >= 0));
            else
                fastOk = s_Ten10ResetQueues >= 0 && s_Ten10CompactQueue >= 0 && (isSRGB
                    ? (s_F10OpaqueSrgb >= 0 && s_F10OpaqueRefitSrgb >= 0 && s_F10AlphaSrgb >= 0)
                    : (s_F10OpaqueLin >= 0 && s_F10OpaqueRefitLin >= 0 && s_F10AlphaLin >= 0));

            if (!fastOk || qualityTier == 0u)
                return fastOk;

            if (mode == k_ModeLdrNormal)
                return s_M10NormGridDp >= 0 && s_M10NormP2 >= 0;

            return isSRGB
                ? (s_M10Opaque1pSrgb >= 0 && s_M10Alpha1pSrgb >= 0 && s_M10RgbaDpSrgb >= 0 && s_M10RgbaP2Srgb >= 0)
                : (s_M10Opaque1pLin >= 0 && s_M10Alpha1pLin >= 0 && s_M10RgbaDpLin >= 0 && s_M10RgbaP2Lin >= 0);
        }

        private static bool TryRecordTenLdr(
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
            if (blockSize != AstcEnumValues.Block10x10 || mode > k_ModeLdrNormal)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureTenLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            bool isNorm = (mode == k_ModeLdrNormal);
            bool needsQueues = (qualityTier != 0u) || (mode != k_ModeLdrNormal);
            if (needsQueues)
            {
                if (!SystemInfo.supportsIndirectArgumentsBuffer)
                    return false;
                if (!EnsureTenLdrQueues(blockCountX * blockCountY))
                    return false;
            }

            int gx = (blockCountX + 7) >> 3;
            int gy = (blockCountY + 7) >> 3;

            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropQuality, (int)qualityTier);

            if (qualityTier == 0u)
            {
                timestamp?.RecordStart(cmd);
                if (isNorm)
                {
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10NormOnly, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10NormOnly, s_PropDestTex, dest);
                    cmd.DispatchCompute(s_Ldr10FastShader, s_F10NormOnly, gx, gy, 1);
                }
                else if (mode == k_ModeLdrRgb)
                {
                    ResetTenQueues(cmd, 0);

                    int kRgb = isSRGB ? s_F10RgbOnlySrgb : s_F10RgbOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kRgb, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kRgb, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kRgb, s_PropSixQueueC, s_TenLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kRgb, s_PropEightQueueD, s_TenLdrQueueD);
                    cmd.DispatchCompute(s_Ldr10FastShader, kRgb, gx, gy, 1);

                    int kEx2 = isSRGB ? s_F10Ex2OnlySrgb : s_F10Ex2OnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kEx2, s_PropSixQueueRead, s_TenLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kEx2, s_PropSixQueueA, s_TenLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kEx2, s_PropEightQueueD, s_TenLdrQueueD);
                    cmd.DispatchCompute(s_Ldr10FastShader, kEx2, s_TenLdrQueueC, 0u);

                    int kEx2_2D = isSRGB ? s_F10Ex2_2DSrgb : s_F10Ex2_2DLin;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2_2D, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2_2D, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kEx2_2D, s_PropSixQueueRead, s_TenLdrQueueA);
                    cmd.DispatchCompute(s_Ldr10FastShader, kEx2_2D, s_TenLdrQueueA, 0u);

                    int kQueueD = isSRGB ? s_F10AnisoOnlySrgb : s_F10LinDpOnly;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kQueueD, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kQueueD, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kQueueD, s_PropSixQueueRead, s_TenLdrQueueD);
                    cmd.DispatchCompute(s_Ldr10FastShader, kQueueD, s_TenLdrQueueD, 0u);
                }
                else
                {
                    ResetTenQueues(cmd, 0);

                    int kOp = isSRGB ? s_F10OpaqueOnlySrgb : s_F10OpaqueOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kOp, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kOp, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kOp, s_PropSixQueueB, s_TenLdrQueueB);
                    if (isSRGB)
                        cmd.SetComputeBufferParam(s_Ldr10FastShader, kOp, s_PropSixQueueC, s_TenLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kOp, s_PropEightQueueD, s_TenLdrQueueD);
                    cmd.DispatchCompute(s_Ldr10FastShader, kOp, gx, gy, 1);

                    if (isSRGB)
                    {
                        cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Ex2OnlySrgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Ex2OnlySrgb, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr10FastShader, s_F10Ex2OnlySrgb, s_PropSixQueueRead, s_TenLdrQueueC);
                        cmd.SetComputeBufferParam(s_Ldr10FastShader, s_F10Ex2OnlySrgb, s_PropSixQueueA, s_TenLdrQueueA);
                        cmd.SetComputeBufferParam(s_Ldr10FastShader, s_F10Ex2OnlySrgb, s_PropEightQueueD, s_TenLdrQueueD);
                        cmd.DispatchCompute(s_Ldr10FastShader, s_F10Ex2OnlySrgb, s_TenLdrQueueC, 0u);

                        cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Ex2_2DSrgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Ex2_2DSrgb, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr10FastShader, s_F10Ex2_2DSrgb, s_PropSixQueueRead, s_TenLdrQueueA);
                        cmd.DispatchCompute(s_Ldr10FastShader, s_F10Ex2_2DSrgb, s_TenLdrQueueA, 0u);
                    }

                    int kAl = isSRGB ? s_F10AlphaOnlySrgb : s_F10AlphaOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kAl, s_PropSixQueueRead, s_TenLdrQueueB);
                    if (!isSRGB)
                        cmd.SetComputeBufferParam(s_Ldr10FastShader, kAl, s_PropSixQueueA, s_TenLdrQueueA);
                    cmd.DispatchCompute(s_Ldr10FastShader, kAl, s_TenLdrQueueB, 0u);

                    if (!isSRGB)
                    {
                        cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10AlphaDpLin, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10AlphaDpLin, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr10FastShader, s_F10AlphaDpLin, s_PropSixQueueRead, s_TenLdrQueueA);
                        cmd.DispatchCompute(s_Ldr10FastShader, s_F10AlphaDpLin, s_TenLdrQueueA, 0u);
                    }

                    int kQueueD = isSRGB ? s_F10AnisoOnlySrgb : s_F10LinDpOnly;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kQueueD, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kQueueD, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kQueueD, s_PropSixQueueRead, s_TenLdrQueueD);
                    cmd.DispatchCompute(s_Ldr10FastShader, kQueueD, s_TenLdrQueueD, 0u);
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
            cmd.GetTemporaryRT(s_PropTenLdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropTenLdrMetaRT, metaDesc, FilterMode.Point);
            var errId = new RenderTargetIdentifier(s_PropTenLdrErrorRT);
            var metaId = new RenderTargetIdentifier(s_PropTenLdrMetaRT);

            timestamp?.RecordStart(cmd);
            ResetTenQueues(cmd, 0);

            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr10MediumShader, s_PropQuality, (int)qualityTier);

            if (isNorm)
            {
                cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Norm, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Norm, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Norm, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, s_F10Norm, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, s_F10Norm, s_PropSixQueueA, s_TenLdrQueueA);
                cmd.DispatchCompute(s_Ldr10FastShader, s_F10Norm, gx, gy, 1);

                RunMedPassTen(cmd, source, dest, errId, metaId, s_M10NormGridDp, s_TenLdrQueueA);
                RunMedPassTen(cmd, source, dest, errId, metaId, s_M10NormP2, s_TenLdrQueueA);
            }
            else
            {
                int kOp = isSRGB ? s_F10OpaqueSrgb : s_F10OpaqueLin;
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kOp, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kOp, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kOp, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kOp, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kOp, s_PropSixQueueA, s_TenLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kOp, s_PropSixQueueB, s_TenLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kOp, s_PropSixQueueC, s_TenLdrQueueC);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kOp, s_PropEightQueueD, s_TenLdrQueueD);
                cmd.DispatchCompute(s_Ldr10FastShader, kOp, gx, gy, 1);

                int kEx2 = isSRGB ? s_F10Ex2MedSrgb : s_F10Ex2MedLin;
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kEx2, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kEx2, s_PropSixQueueRead, s_TenLdrQueueD);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kEx2, s_PropSixQueueC, s_TenLdrQueueC);
                cmd.DispatchCompute(s_Ldr10FastShader, kEx2, s_TenLdrQueueD, 0u);

                bool srgbMed = (qualityTier == 1u) && isSRGB;
                bool linMed = (qualityTier == 1u) && !isSRGB;

                int kRefit = isSRGB ? ((srgbMed && s_F10OpaqueRefitMedSrgb >= 0) ? s_F10OpaqueRefitMedSrgb : s_F10OpaqueRefitSrgb) : s_F10OpaqueRefitLin;
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kRefit, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kRefit, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kRefit, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr10FastShader, kRefit, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kRefit, s_PropSixQueueRead, s_TenLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr10FastShader, kRefit, s_PropSixQueueC, s_TenLdrQueueC);
                cmd.DispatchCompute(s_Ldr10FastShader, kRefit, s_TenLdrQueueA, 0u);

                if (mode != k_ModeLdrRgb)
                {
                    int kAl = isSRGB ? ((srgbMed && s_F10AlphaMedSrgb >= 0) ? s_F10AlphaMedSrgb : s_F10AlphaSrgb) : s_F10AlphaLin;
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kAl, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr10FastShader, kAl, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kAl, s_PropSixQueueRead, s_TenLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr10FastShader, kAl, s_PropSixQueueC, s_TenLdrQueueC);
                    cmd.DispatchCompute(s_Ldr10FastShader, kAl, s_TenLdrQueueB, 0u);
                }

                if (srgbMed)
                {
                    ResetTenQueues(cmd, 2);
                    CompactBatchTen(cmd, errId, metaId, 10);
                    if (s_M10Opaque86MedSrgb >= 0)
                    {
                        RunMedPassTen(cmd, source, dest, errId, metaId, s_M10Opaque86MedSrgb, s_TenLdrQueueA);
                    }
                    if (mode != k_ModeLdrRgb)
                    {
                        RunMedPassTen(cmd, source, dest, errId, metaId, s_M10Alpha1pSrgb, s_TenLdrQueueD);
                    }
                    else
                    {
                        ResetTenQueues(cmd, 1);
                        CompactBatchTen(cmd, errId, metaId, 2);
                        RunMedPassTen(cmd, source, dest, errId, metaId, s_M10RgbaP2Srgb, s_TenLdrQueueA);
                    }
                }
                else if (linMed)
                {
                    ResetTenQueues(cmd, 1);
                    CompactBatchTen(cmd, errId, metaId, 1);
                    RunMedPassTen(cmd, source, dest, errId, metaId, s_M10RgbaDpLin, s_TenLdrQueueA);

                    ResetTenQueues(cmd, 1);
                    CompactBatchTen(cmd, errId, metaId, 2);
                    RunMedPassTen(cmd, source, dest, errId, metaId, s_M10RgbaP2Lin, s_TenLdrQueueA);
                }
                else
                {
                    if (isSRGB && s_M10Opaque86Srgb >= 0)
                    {
                        cmd.SetComputeTextureParam(s_Ldr10MediumShader, s_M10Opaque86Srgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr10MediumShader, s_M10Opaque86Srgb, s_PropDestTex, dest);
                        cmd.SetComputeTextureParam(s_Ldr10MediumShader, s_M10Opaque86Srgb, s_PropSixLdrErrorTex, errId);
                        cmd.SetComputeTextureParam(s_Ldr10MediumShader, s_M10Opaque86Srgb, s_PropSixLdrMetaTex, metaId);
                        cmd.DispatchCompute(s_Ldr10MediumShader, s_M10Opaque86Srgb, (blockCountX + 7) / 8, (blockCountY + 7) / 8, 1);
                    }
                    // Batch 1 (1P): Reset(2 -> A,D) + Compact(10 -> A=Opaque/ZeroA, D=MixedAlpha)
                    ResetTenQueues(cmd, 2);
                    CompactBatchTen(cmd, errId, metaId, 10);
                    RunMedPassTen(cmd, source, dest, errId, metaId, isSRGB ? s_M10Opaque1pSrgb : s_M10Opaque1pLin, s_TenLdrQueueA);
                    if (mode != k_ModeLdrRgb)
                    {
                        RunMedPassTen(cmd, source, dest, errId, metaId, isSRGB ? s_M10Alpha1pSrgb : s_M10Alpha1pLin, s_TenLdrQueueD);
                    }

                    // Batch 2 (DP): Reset(1 -> A) + Compact(1 -> A)
                    ResetTenQueues(cmd, 1);
                    CompactBatchTen(cmd, errId, metaId, 1);
                    RunMedPassTen(cmd, source, dest, errId, metaId, isSRGB ? s_M10RgbaDpSrgb : s_M10RgbaDpLin, s_TenLdrQueueA);

                    // Batch 3 (2P): Reset(1 -> A) + Compact(2 -> A)
                    ResetTenQueues(cmd, 1);
                    CompactBatchTen(cmd, errId, metaId, 2);
                    RunMedPassTen(cmd, source, dest, errId, metaId, isSRGB ? s_M10RgbaP2Srgb : s_M10RgbaP2Lin, s_TenLdrQueueA);
                }
            }

            cmd.ReleaseTemporaryRT(s_PropTenLdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropTenLdrErrorRT);
            return true;
        }

        private static void ResetTenQueues(CommandBuffer cmd, int resetParam)
        {
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropSixPassParam, resetParam);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10ResetQueues, s_PropSixQueueA, s_TenLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10ResetQueues, s_PropSixQueueB, s_TenLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10ResetQueues, s_PropSixQueueC, s_TenLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10ResetQueues, s_PropEightQueueD, s_TenLdrQueueD);
            cmd.DispatchCompute(s_Ldr10FastShader, s_Ten10ResetQueues, 1, 1, 1);
        }

        private static void CompactBatchTen(
            CommandBuffer cmd,
            RenderTargetIdentifier errId,
            RenderTargetIdentifier metaId,
            int batchParam)
        {
            cmd.SetComputeIntParam(s_Ldr10FastShader, s_PropSixPassParam, batchParam);
            cmd.SetComputeTextureParam(s_Ldr10FastShader, s_Ten10CompactQueue, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr10FastShader, s_Ten10CompactQueue, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10CompactQueue, s_PropSixQueueRead, s_TenLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10CompactQueue, s_PropSixQueueA, s_TenLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10CompactQueue, s_PropSixQueueB, s_TenLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr10FastShader, s_Ten10CompactQueue, s_PropEightQueueD, s_TenLdrQueueD);
            cmd.DispatchCompute(s_Ldr10FastShader, s_Ten10CompactQueue, s_TenLdrQueueC, 0u);
        }

        private static void RunMedPassTen(
            CommandBuffer cmd,
            RenderTargetIdentifier source,
            RenderTargetIdentifier dest,
            RenderTargetIdentifier errId,
            RenderTargetIdentifier metaId,
            int medKernel,
            ComputeBuffer queue)
        {
            cmd.SetComputeTextureParam(s_Ldr10MediumShader, medKernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Ldr10MediumShader, medKernel, s_PropDestTex, dest);
            cmd.SetComputeTextureParam(s_Ldr10MediumShader, medKernel, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr10MediumShader, medKernel, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr10MediumShader, medKernel, s_PropSixQueueRead, queue);
            cmd.DispatchCompute(s_Ldr10MediumShader, medKernel, queue, 0u);
        }

        private static bool TryDispatchTenLdr(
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
            if (blockSize != AstcEnumValues.Block10x10 || mode > k_ModeLdrNormal || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            bool needsQueues = (qualityTier != 0u) || (mode != k_ModeLdrNormal);
            if (needsQueues && (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureTenLdrQueues(columns * rows)))
                return false;
            if (!EnsureTenLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 10x10 LDR" };
            TryRecordTenLdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseTenLdr()
        {
            s_Ldr10FastShader = null;
            s_Ldr10MediumShader = null;
            s_Ten10ResetQueues = s_Ten10CompactQueue = -1;
            s_F10RgbOnlySrgb = s_F10RgbOnlyLin = -1;
            s_F10OpaqueOnlySrgb = s_F10OpaqueOnlyLin = s_F10Ex2OnlySrgb = s_F10Ex2OnlyLin = s_F10Ex2MedSrgb = s_F10Ex2MedLin = s_F10LinDpOnly = s_F10AlphaOnlySrgb = s_F10AlphaOnlyLin = -1;
            s_F10OpaqueSrgb = s_F10OpaqueLin = s_F10OpaqueRefitSrgb = s_F10OpaqueRefitMedSrgb = s_F10OpaqueRefitLin = s_F10AlphaSrgb = s_F10AlphaMedSrgb = s_F10AlphaLin = -1;
            s_F10NormOnly = s_F10Norm = -1;
            s_M10Opaque1pSrgb = s_M10Opaque1pLin = s_M10Opaque86Srgb = s_M10Opaque86MedSrgb = s_M10Alpha1pSrgb = s_M10Alpha1pLin = -1;
            s_M10RgbaDpSrgb = s_M10RgbaDpLin = s_M10RgbaP2Srgb = s_M10RgbaP2Lin = -1;
            s_M10NormGridDp = s_M10NormP2 = -1;
            s_Ldr10LoadAttempted = false;
            s_TenLdrQueueA?.Dispose(); s_TenLdrQueueA = null;
            s_TenLdrQueueB?.Dispose(); s_TenLdrQueueB = null;
            s_TenLdrQueueC?.Dispose(); s_TenLdrQueueC = null;
            s_TenLdrQueueD?.Dispose(); s_TenLdrQueueD = null;
            s_TenLdrQueueCap = 0;
            ReleaseTenLdrMipAtlas();
        }
    }
}

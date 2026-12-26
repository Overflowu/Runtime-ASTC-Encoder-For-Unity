using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr12FastShader;
        private static int s_Twelve12ResetQueues = -1;
        private static int s_Twelve12CompactQueue = -1;
        private static int s_F12RgbOnlySrgb = -1, s_F12RgbOnlyLin = -1;
        private static int s_F12OpaqueOnlySrgb = -1, s_F12OpaqueOnlyLin = -1;
        private static int s_F12Ex2OnlySrgb = -1, s_F12Ex2OnlyLin = -1;
        private static int s_F12Ex2_2DSrgb = -1, s_F12Ex2_2DLin = -1;
        private static int s_F12Ex2Med1DSrgb = -1, s_F12Ex2Med1DLin = -1;
        private static int s_F12Ex2Med2DSrgb = -1, s_F12Ex2Med2DLin = -1;
        private static int s_F12LinDpOnly = -1;
        private static int s_F12DetailOnlySrgb = -1;
        private static int s_F12AlphaOnlySrgb = -1, s_F12AlphaOnlyLin = -1, s_F12AlphaDpLin = -1;
        private static int s_F12OpaqueSrgb = -1, s_F12OpaqueLin = -1;
        private static int s_F12OpaqueRefitSrgb = -1, s_F12OpaqueRefitMedSrgb = -1, s_F12OpaqueRefitLin = -1;
        private static int s_F12AlphaSrgb = -1, s_F12AlphaMedSrgb = -1, s_F12AlphaLin = -1, s_F12AlphaMedLin = -1;
        private static int s_F12NormOnly = -1, s_F12Norm = -1;

        private static ComputeShader s_Ldr12MediumShader;
        private static int s_M12Opaque1pSrgb = -1, s_M12Opaque1pLin = -1, s_M12Opaque86Srgb = -1, s_M12Opaque86MedSrgb = -1, s_M12Opaque87Srgb = -1;
        private static int s_M12Alpha1pSrgb = -1, s_M12Alpha1pLin = -1;
        private static int s_M12RgbaDpSrgb = -1, s_M12RgbaDpLin = -1;
        private static int s_M12RgbaP2Srgb = -1, s_M12RgbaP2Lin = -1;
        private static int s_M12NormGridDp = -1, s_M12NormP2 = -1;

        private static bool s_Ldr12LoadAttempted;

        private static ComputeBuffer s_TwelveLdrQueueA, s_TwelveLdrQueueB, s_TwelveLdrQueueC, s_TwelveLdrQueueD;
        private static int s_TwelveLdrQueueCap;

        private static readonly int s_PropTwelveLdrErrorRT = Shader.PropertyToID("_AstcTwelveLdrErrorRT");
        private static readonly int s_PropTwelveLdrMetaRT = Shader.PropertyToID("_AstcTwelveLdrMetaRT");

        private static bool EnsureTwelveLdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_TwelveLdrQueueCap && s_TwelveLdrQueueA != null && s_TwelveLdrQueueB != null && s_TwelveLdrQueueC != null && s_TwelveLdrQueueD != null)
                return true;
            s_TwelveLdrQueueA?.Dispose();
            s_TwelveLdrQueueB?.Dispose();
            s_TwelveLdrQueueC?.Dispose();
            s_TwelveLdrQueueD?.Dispose();
            s_TwelveLdrQueueA = s_TwelveLdrQueueB = s_TwelveLdrQueueC = s_TwelveLdrQueueD = null;
            s_TwelveLdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 7600);
            int words = 4 + cap;
            int wordsA = 4 + cap * 9;
            int wordsD = 4 + cap * 3;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_TwelveLdrQueueA = new ComputeBuffer(wordsA, sizeof(uint), queueType);
                s_TwelveLdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TwelveLdrQueueC = new ComputeBuffer(words, sizeof(uint), queueType);
                s_TwelveLdrQueueD = new ComputeBuffer(wordsD, sizeof(uint), queueType);
                s_TwelveLdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_TwelveLdrQueueA?.Dispose();
                s_TwelveLdrQueueB?.Dispose();
                s_TwelveLdrQueueC?.Dispose();
                s_TwelveLdrQueueD?.Dispose();
                s_TwelveLdrQueueA = s_TwelveLdrQueueB = s_TwelveLdrQueueC = s_TwelveLdrQueueD = null;
                s_TwelveLdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureTwelveLdrLoaded(uint qualityTier, uint mode, bool isSRGB)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr12LoadAttempted)
            {
                s_Ldr12LoadAttempted = true;
                s_Ldr12FastShader = Resources.Load<ComputeShader>("AstcLdr12Fast");
                if (s_Ldr12FastShader != null)
                {
                    s_Twelve12ResetQueues = FindSupportedHdrKernel(s_Ldr12FastShader, "Twelve12ResetQueues");
                    s_Twelve12CompactQueue = FindSupportedHdrKernel(s_Ldr12FastShader, "Twelve12CompactQueue");
                    s_F12RgbOnlySrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Rgb_Only_Srgb");
                    s_F12RgbOnlyLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Rgb_Only_Lin");
                    s_F12OpaqueOnlySrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Opaque_Only_Srgb");
                    s_F12OpaqueOnlyLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Opaque_Only_Lin");
                    s_F12Ex2OnlySrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_Only_Srgb");
                    s_F12Ex2OnlyLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_Only_Lin");
                    s_F12Ex2_2DSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_2D_Srgb");
                    s_F12Ex2_2DLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_2D_Lin");
                    s_F12Ex2Med1DSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_Med1D_Srgb");
                    s_F12Ex2Med1DLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_Med1D_Lin");
                    s_F12Ex2Med2DSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_Med2D_Srgb");
                    s_F12Ex2Med2DLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Ex2_Med2D_Lin");
                    s_F12LinDpOnly = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12LinDp_Only");
                    s_F12DetailOnlySrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Detail_Only_Srgb");
                    s_F12AlphaOnlySrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Alpha_Only_Srgb");
                    s_F12AlphaOnlyLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Alpha_Only_Lin");
                    s_F12AlphaDpLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Alpha_Dp_Lin");
                    s_F12OpaqueSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Opaque_Srgb");
                    s_F12OpaqueLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Opaque_Lin");
                    s_F12OpaqueRefitSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Opaque_Refit_Srgb");
                    s_F12OpaqueRefitMedSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Opaque_Refit_Med_Srgb");
                    s_F12OpaqueRefitLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Opaque_Refit_Lin");
                    s_F12AlphaSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Alpha_Srgb");
                    s_F12AlphaMedSrgb = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Alpha_Med_Srgb");
                    s_F12AlphaLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Alpha_Lin");
                    s_F12AlphaMedLin = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Alpha_Med_Lin");
                    s_F12NormOnly = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Norm_Only");
                    s_F12Norm = FindSupportedHdrKernel(s_Ldr12FastShader, "Fast12Norm");
                }
                s_Ldr12MediumShader = Resources.Load<ComputeShader>("AstcLdr12Medium");
                if (s_Ldr12MediumShader != null)
                {
                    s_M12Opaque1pSrgb = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Opaque_1P_Srgb");
                    s_M12Opaque1pLin = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Opaque_1P_Lin");
                    s_M12Opaque86Srgb = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Opaque_86_Srgb");
                    s_M12Opaque86MedSrgb = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Opaque_86_Med_Srgb");
                    s_M12Opaque87Srgb = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Opaque_87_Srgb");
                    s_M12Alpha1pSrgb = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Alpha_1P_Srgb");
                    s_M12Alpha1pLin = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Alpha_1P_Lin");
                    s_M12RgbaDpSrgb = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Rgba_DP_Srgb");
                    s_M12RgbaDpLin = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Rgba_DP_Lin");
                    s_M12RgbaP2Srgb = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Rgba_P2_Srgb");
                    s_M12RgbaP2Lin = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Rgba_P2_Lin");
                    s_M12NormGridDp = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Norm_GridDP");
                    s_M12NormP2 = FindSupportedHdrKernel(s_Ldr12MediumShader, "Med12Norm_P2");
                }
            }

            bool fastOk;
            if (mode == k_ModeLdrNormal)
                fastOk = qualityTier == 0u ? (s_F12NormOnly >= 0) : (s_Twelve12ResetQueues >= 0 && s_F12Norm >= 0);
            else if (mode == k_ModeLdrRgb)
            {
                if (qualityTier == 0u)
                    fastOk = s_Twelve12ResetQueues >= 0 && (isSRGB
                        ? (s_F12RgbOnlySrgb >= 0 && s_F12Ex2OnlySrgb >= 0 && s_F12Ex2_2DSrgb >= 0 && s_F12DetailOnlySrgb >= 0)
                        : (s_F12RgbOnlyLin >= 0 && s_F12Ex2OnlyLin >= 0 && s_F12Ex2_2DLin >= 0 && s_F12LinDpOnly >= 0));
                else
                    fastOk = s_Twelve12ResetQueues >= 0 && s_Twelve12CompactQueue >= 0 && (isSRGB
                        ? (s_F12OpaqueSrgb >= 0 && s_F12Ex2Med1DSrgb >= 0 && s_F12Ex2Med2DSrgb >= 0 && s_F12OpaqueRefitSrgb >= 0)
                        : (s_F12OpaqueLin >= 0 && s_F12Ex2Med1DLin >= 0 && s_F12Ex2Med2DLin >= 0 && s_F12OpaqueRefitLin >= 0));
            }
            else if (qualityTier == 0u)
                fastOk = s_Twelve12ResetQueues >= 0 && s_F12LinDpOnly >= 0 && (isSRGB
                    ? (s_F12OpaqueOnlySrgb >= 0 && s_F12AlphaOnlySrgb >= 0 && s_F12DetailOnlySrgb >= 0)
                    : (s_F12OpaqueOnlyLin >= 0 && s_F12AlphaOnlyLin >= 0 && s_F12AlphaDpLin >= 0));
            else
                fastOk = s_Twelve12ResetQueues >= 0 && s_Twelve12CompactQueue >= 0 && (isSRGB
                    ? (s_F12OpaqueSrgb >= 0 && s_F12Ex2Med1DSrgb >= 0 && s_F12Ex2Med2DSrgb >= 0 && s_F12OpaqueRefitSrgb >= 0 && s_F12AlphaSrgb >= 0)
                    : (s_F12OpaqueLin >= 0 && s_F12Ex2Med1DLin >= 0 && s_F12Ex2Med2DLin >= 0 && s_F12OpaqueRefitLin >= 0 && s_F12AlphaLin >= 0));

            if (!fastOk || qualityTier == 0u)
                return fastOk;

            if (mode == k_ModeLdrNormal)
                return s_M12NormGridDp >= 0 && s_M12NormP2 >= 0;

            return isSRGB
                ? (s_M12Opaque1pSrgb >= 0 && s_M12Alpha1pSrgb >= 0 && s_M12RgbaDpSrgb >= 0 && s_M12RgbaP2Srgb >= 0)
                : (s_M12Opaque1pLin >= 0 && s_M12Alpha1pLin >= 0 && s_M12RgbaDpLin >= 0 && s_M12RgbaP2Lin >= 0);
        }

        private static bool TryRecordTwelveLdr(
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
            if (blockSize != AstcEnumValues.Block12x12 || mode > k_ModeLdrNormal)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!EnsureTwelveLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            bool isNorm = (mode == k_ModeLdrNormal);
            bool needsQueues = (qualityTier != 0u) || (mode != k_ModeLdrNormal);
            if (needsQueues)
            {
                if (!SystemInfo.supportsIndirectArgumentsBuffer)
                    return false;
                if (!EnsureTwelveLdrQueues(blockCountX * blockCountY))
                    return false;
            }

            int gx = (blockCountX + 7) >> 3;
            int gy = (blockCountY + 7) >> 3;

            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropQuality, (int)qualityTier);

            if (qualityTier == 0u)
            {
                timestamp?.RecordStart(cmd);
                if (isNorm)
                {
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12NormOnly, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12NormOnly, s_PropDestTex, dest);
                    cmd.DispatchCompute(s_Ldr12FastShader, s_F12NormOnly, gx, gy, 1);
                }
                else if (mode == k_ModeLdrRgb)
                {
                    ResetTwelveQueues(cmd, 0);

                    int kRgb = isSRGB ? s_F12RgbOnlySrgb : s_F12RgbOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kRgb, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kRgb, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kRgb, s_PropSixQueueC, s_TwelveLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kRgb, s_PropEightQueueD, s_TwelveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr12FastShader, kRgb, gx, gy, 1);

                    int kEx2 = isSRGB ? s_F12Ex2OnlySrgb : s_F12Ex2OnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2, s_PropSixQueueRead, s_TwelveLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2, s_PropSixQueueA, s_TwelveLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2, s_PropEightQueueD, s_TwelveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr12FastShader, kEx2, s_TwelveLdrQueueC, 0u);

                    int kEx2_2D = isSRGB ? s_F12Ex2_2DSrgb : s_F12Ex2_2DLin;
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_2D, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_2D, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2_2D, s_PropSixQueueRead, s_TwelveLdrQueueA);
                    cmd.DispatchCompute(s_Ldr12FastShader, kEx2_2D, s_TwelveLdrQueueA, 0u);

                    int kQueueD = isSRGB ? s_F12DetailOnlySrgb : s_F12LinDpOnly;
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kQueueD, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kQueueD, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kQueueD, s_PropSixQueueRead, s_TwelveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr12FastShader, kQueueD, s_TwelveLdrQueueD, 0u);
                }
                else
                {
                    ResetTwelveQueues(cmd, 0);

                    int kOp = isSRGB ? s_F12OpaqueOnlySrgb : s_F12OpaqueOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kOp, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kOp, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kOp, s_PropSixQueueB, s_TwelveLdrQueueB);
                    if (isSRGB)
                        cmd.SetComputeBufferParam(s_Ldr12FastShader, kOp, s_PropSixQueueC, s_TwelveLdrQueueC);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kOp, s_PropEightQueueD, s_TwelveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr12FastShader, kOp, gx, gy, 1);

                    if (isSRGB)
                    {
                        cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Ex2OnlySrgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Ex2OnlySrgb, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr12FastShader, s_F12Ex2OnlySrgb, s_PropSixQueueRead, s_TwelveLdrQueueC);
                        cmd.SetComputeBufferParam(s_Ldr12FastShader, s_F12Ex2OnlySrgb, s_PropSixQueueA, s_TwelveLdrQueueA);
                        cmd.SetComputeBufferParam(s_Ldr12FastShader, s_F12Ex2OnlySrgb, s_PropEightQueueD, s_TwelveLdrQueueD);
                        cmd.DispatchCompute(s_Ldr12FastShader, s_F12Ex2OnlySrgb, s_TwelveLdrQueueC, 0u);

                        cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Ex2_2DSrgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Ex2_2DSrgb, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr12FastShader, s_F12Ex2_2DSrgb, s_PropSixQueueRead, s_TwelveLdrQueueA);
                        cmd.DispatchCompute(s_Ldr12FastShader, s_F12Ex2_2DSrgb, s_TwelveLdrQueueA, 0u);
                    }

                    int kAl = isSRGB ? s_F12AlphaOnlySrgb : s_F12AlphaOnlyLin;
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kAl, s_PropSixQueueRead, s_TwelveLdrQueueB);
                    if (!isSRGB)
                        cmd.SetComputeBufferParam(s_Ldr12FastShader, kAl, s_PropSixQueueA, s_TwelveLdrQueueA);
                    cmd.DispatchCompute(s_Ldr12FastShader, kAl, s_TwelveLdrQueueB, 0u);

                    if (!isSRGB)
                    {
                        cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12AlphaDpLin, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12AlphaDpLin, s_PropDestTex, dest);
                        cmd.SetComputeBufferParam(s_Ldr12FastShader, s_F12AlphaDpLin, s_PropSixQueueRead, s_TwelveLdrQueueA);
                        cmd.DispatchCompute(s_Ldr12FastShader, s_F12AlphaDpLin, s_TwelveLdrQueueA, 0u);
                    }

                    int kQueueD = isSRGB ? s_F12DetailOnlySrgb : s_F12LinDpOnly;
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kQueueD, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kQueueD, s_PropDestTex, dest);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kQueueD, s_PropSixQueueRead, s_TwelveLdrQueueD);
                    cmd.DispatchCompute(s_Ldr12FastShader, kQueueD, s_TwelveLdrQueueD, 0u);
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
            cmd.GetTemporaryRT(s_PropTwelveLdrErrorRT, errDesc, FilterMode.Point);
            cmd.GetTemporaryRT(s_PropTwelveLdrMetaRT, metaDesc, FilterMode.Point);
            var errId = new RenderTargetIdentifier(s_PropTwelveLdrErrorRT);
            var metaId = new RenderTargetIdentifier(s_PropTwelveLdrMetaRT);

            timestamp?.RecordStart(cmd);
            ResetTwelveQueues(cmd, 0);

            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropSrcWidth, srcWidth);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropSrcHeight, srcHeight);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropMipLevel, sourceMip);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropBlockCountX, blockCountX);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropBlockCountY, blockCountY);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropIsSRGB, isSRGB ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropUseAlphaWeight, useAlphaWeight ? 1 : 0);
            cmd.SetComputeIntParam(s_Ldr12MediumShader, s_PropQuality, (int)qualityTier);

            if (isNorm)
            {
                cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Norm, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Norm, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Norm, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, s_F12Norm, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, s_F12Norm, s_PropSixQueueA, s_TwelveLdrQueueA);
                cmd.DispatchCompute(s_Ldr12FastShader, s_F12Norm, gx, gy, 1);

                RunMedPassTwelve(cmd, source, dest, errId, metaId, s_M12NormGridDp, s_TwelveLdrQueueA);
                RunMedPassTwelve(cmd, source, dest, errId, metaId, s_M12NormP2, s_TwelveLdrQueueA);
            }
            else
            {
                int kOp = isSRGB ? s_F12OpaqueSrgb : s_F12OpaqueLin;
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kOp, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kOp, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kOp, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kOp, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kOp, s_PropSixQueueA, s_TwelveLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kOp, s_PropSixQueueB, s_TwelveLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kOp, s_PropSixQueueC, s_TwelveLdrQueueC);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kOp, s_PropEightQueueD, s_TwelveLdrQueueD);
                cmd.DispatchCompute(s_Ldr12FastShader, kOp, gx, gy, 1);

                bool srgbMed = (qualityTier == 1u) && isSRGB;
                bool linMed = (qualityTier == 1u) && !isSRGB;

                int kRefit = isSRGB ? ((srgbMed && s_F12OpaqueRefitMedSrgb >= 0) ? s_F12OpaqueRefitMedSrgb : s_F12OpaqueRefitSrgb) : s_F12OpaqueRefitLin;
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kRefit, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kRefit, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kRefit, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kRefit, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kRefit, s_PropSixQueueRead, s_TwelveLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kRefit, s_PropSixQueueC, s_TwelveLdrQueueC);
                if (srgbMed && s_F12OpaqueRefitMedSrgb >= 0)
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kRefit, s_PropSixQueueB, s_TwelveLdrQueueB);
                cmd.DispatchCompute(s_Ldr12FastShader, kRefit, s_TwelveLdrQueueA, 0u);

                ResetTwelveQueues(cmd, 1);

                int kEx2_1D = isSRGB ? s_F12Ex2Med1DSrgb : s_F12Ex2Med1DLin;
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_1D, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_1D, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_1D, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2_1D, s_PropSixQueueRead, s_TwelveLdrQueueD);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2_1D, s_PropSixQueueA, s_TwelveLdrQueueA);
                cmd.DispatchCompute(s_Ldr12FastShader, kEx2_1D, s_TwelveLdrQueueD, 0u);

                int kEx2_2D = isSRGB ? s_F12Ex2Med2DSrgb : s_F12Ex2Med2DLin;
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_2D, s_PropDestTex, dest);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_2D, s_PropSixLdrErrorTex, errId);
                cmd.SetComputeTextureParam(s_Ldr12FastShader, kEx2_2D, s_PropSixLdrMetaTex, metaId);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2_2D, s_PropSixQueueRead, s_TwelveLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr12FastShader, kEx2_2D, s_PropSixQueueC, s_TwelveLdrQueueC);
                cmd.DispatchCompute(s_Ldr12FastShader, kEx2_2D, s_TwelveLdrQueueA, 0u);

                if (mode != k_ModeLdrRgb)
                {
                    int kAl = isSRGB
                        ? ((srgbMed && s_F12AlphaMedSrgb >= 0) ? s_F12AlphaMedSrgb : s_F12AlphaSrgb)
                        : ((linMed && s_F12AlphaMedLin >= 0) ? s_F12AlphaMedLin : s_F12AlphaLin);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kAl, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kAl, s_PropDestTex, dest);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kAl, s_PropSixLdrErrorTex, errId);
                    cmd.SetComputeTextureParam(s_Ldr12FastShader, kAl, s_PropSixLdrMetaTex, metaId);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kAl, s_PropSixQueueRead, s_TwelveLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr12FastShader, kAl, s_PropSixQueueC, s_TwelveLdrQueueC);
                    cmd.DispatchCompute(s_Ldr12FastShader, kAl, s_TwelveLdrQueueB, 0u);
                }

                if (srgbMed)
                {
                    ResetTwelveQueues(cmd, 2);
                    CompactBatchTwelve(cmd, errId, metaId, 10);
                    if (s_M12Opaque86MedSrgb >= 0)
                    {
                        RunMedPassTwelve(cmd, source, dest, errId, metaId, s_M12Opaque86MedSrgb, s_TwelveLdrQueueA);
                    }
                    if (mode != k_ModeLdrRgb)
                    {
                        RunMedPassTwelve(cmd, source, dest, errId, metaId, s_M12Alpha1pSrgb, s_TwelveLdrQueueD);
                    }
                    else
                    {
                        ResetTwelveQueues(cmd, 1);
                        CompactBatchTwelve(cmd, errId, metaId, 2);
                        RunMedPassTwelve(cmd, source, dest, errId, metaId, s_M12RgbaP2Srgb, s_TwelveLdrQueueA);
                    }
                }
                else if (linMed)
                {
                    ResetTwelveQueues(cmd, 1);
                    CompactBatchTwelve(cmd, errId, metaId, 1);
                    RunMedPassTwelve(cmd, source, dest, errId, metaId, s_M12RgbaDpLin, s_TwelveLdrQueueA);

                    ResetTwelveQueues(cmd, 1);
                    CompactBatchTwelve(cmd, errId, metaId, 2);
                    RunMedPassTwelve(cmd, source, dest, errId, metaId, s_M12RgbaP2Lin, s_TwelveLdrQueueA);
                }
                else
                {
                    if (isSRGB && s_M12Opaque86Srgb >= 0)
                    {
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque86Srgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque86Srgb, s_PropDestTex, dest);
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque86Srgb, s_PropSixLdrErrorTex, errId);
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque86Srgb, s_PropSixLdrMetaTex, metaId);
                        cmd.DispatchCompute(s_Ldr12MediumShader, s_M12Opaque86Srgb, gx, gy, 1);
                    }
                    if (isSRGB && s_M12Opaque87Srgb >= 0)
                    {
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque87Srgb, s_PropSourceTex, source);
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque87Srgb, s_PropDestTex, dest);
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque87Srgb, s_PropSixLdrErrorTex, errId);
                        cmd.SetComputeTextureParam(s_Ldr12MediumShader, s_M12Opaque87Srgb, s_PropSixLdrMetaTex, metaId);
                        cmd.DispatchCompute(s_Ldr12MediumShader, s_M12Opaque87Srgb, gx, gy, 1);
                    }
                    ResetTwelveQueues(cmd, 2);
                    CompactBatchTwelve(cmd, errId, metaId, 10);
                    RunMedPassTwelve(cmd, source, dest, errId, metaId, isSRGB ? s_M12Opaque1pSrgb : s_M12Opaque1pLin, s_TwelveLdrQueueA);
                    if (mode != k_ModeLdrRgb)
                    {
                        RunMedPassTwelve(cmd, source, dest, errId, metaId, isSRGB ? s_M12Alpha1pSrgb : s_M12Alpha1pLin, s_TwelveLdrQueueD);
                    }

                    ResetTwelveQueues(cmd, 1);
                    CompactBatchTwelve(cmd, errId, metaId, 1);
                    RunMedPassTwelve(cmd, source, dest, errId, metaId, isSRGB ? s_M12RgbaDpSrgb : s_M12RgbaDpLin, s_TwelveLdrQueueA);

                    ResetTwelveQueues(cmd, 1);
                    CompactBatchTwelve(cmd, errId, metaId, 2);
                    RunMedPassTwelve(cmd, source, dest, errId, metaId, isSRGB ? s_M12RgbaP2Srgb : s_M12RgbaP2Lin, s_TwelveLdrQueueA);
                }
            }

            cmd.ReleaseTemporaryRT(s_PropTwelveLdrMetaRT);
            cmd.ReleaseTemporaryRT(s_PropTwelveLdrErrorRT);
            return true;
        }

        private static void ResetTwelveQueues(CommandBuffer cmd, int resetParam)
        {
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropSixPassParam, resetParam);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12ResetQueues, s_PropSixQueueA, s_TwelveLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12ResetQueues, s_PropSixQueueB, s_TwelveLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12ResetQueues, s_PropSixQueueC, s_TwelveLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12ResetQueues, s_PropEightQueueD, s_TwelveLdrQueueD);
            cmd.DispatchCompute(s_Ldr12FastShader, s_Twelve12ResetQueues, 1, 1, 1);
        }

        private static void CompactBatchTwelve(
            CommandBuffer cmd,
            RenderTargetIdentifier errId,
            RenderTargetIdentifier metaId,
            int batchParam)
        {
            cmd.SetComputeIntParam(s_Ldr12FastShader, s_PropSixPassParam, batchParam);
            cmd.SetComputeTextureParam(s_Ldr12FastShader, s_Twelve12CompactQueue, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr12FastShader, s_Twelve12CompactQueue, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12CompactQueue, s_PropSixQueueRead, s_TwelveLdrQueueC);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12CompactQueue, s_PropSixQueueA, s_TwelveLdrQueueA);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12CompactQueue, s_PropSixQueueB, s_TwelveLdrQueueB);
            cmd.SetComputeBufferParam(s_Ldr12FastShader, s_Twelve12CompactQueue, s_PropEightQueueD, s_TwelveLdrQueueD);
            cmd.DispatchCompute(s_Ldr12FastShader, s_Twelve12CompactQueue, s_TwelveLdrQueueC, 0u);
        }

        private static void RunMedPassTwelve(
            CommandBuffer cmd,
            RenderTargetIdentifier source,
            RenderTargetIdentifier dest,
            RenderTargetIdentifier errId,
            RenderTargetIdentifier metaId,
            int medKernel,
            ComputeBuffer queue)
        {
            cmd.SetComputeTextureParam(s_Ldr12MediumShader, medKernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(s_Ldr12MediumShader, medKernel, s_PropDestTex, dest);
            cmd.SetComputeTextureParam(s_Ldr12MediumShader, medKernel, s_PropSixLdrErrorTex, errId);
            cmd.SetComputeTextureParam(s_Ldr12MediumShader, medKernel, s_PropSixLdrMetaTex, metaId);
            cmd.SetComputeBufferParam(s_Ldr12MediumShader, medKernel, s_PropSixQueueRead, queue);
            cmd.DispatchCompute(s_Ldr12MediumShader, medKernel, queue, 0u);
        }

        private static bool TryDispatchTwelveLdr(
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
            if (blockSize != AstcEnumValues.Block12x12 || mode > k_ModeLdrNormal || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            bool needsQueues = (qualityTier != 0u) || (mode != k_ModeLdrNormal);
            if (needsQueues && (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureTwelveLdrQueues(columns * rows)))
                return false;
            if (!EnsureTwelveLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 12x12 LDR" };
            TryRecordTwelveLdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseTwelveLdr()
        {
            s_Ldr12FastShader = null;
            s_Ldr12MediumShader = null;
            s_Twelve12ResetQueues = s_Twelve12CompactQueue = -1;
            s_F12RgbOnlySrgb = s_F12RgbOnlyLin = -1;
            s_F12OpaqueOnlySrgb = s_F12OpaqueOnlyLin = s_F12Ex2OnlySrgb = s_F12Ex2OnlyLin = s_F12Ex2_2DSrgb = s_F12Ex2_2DLin = s_F12Ex2Med1DSrgb = s_F12Ex2Med1DLin = s_F12Ex2Med2DSrgb = s_F12Ex2Med2DLin = s_F12LinDpOnly = s_F12AlphaOnlySrgb = s_F12AlphaOnlyLin = -1;
            s_F12OpaqueSrgb = s_F12OpaqueLin = s_F12OpaqueRefitSrgb = s_F12OpaqueRefitMedSrgb = s_F12OpaqueRefitLin = s_F12AlphaSrgb = s_F12AlphaMedSrgb = s_F12AlphaLin = s_F12AlphaMedLin = -1;
            s_F12NormOnly = s_F12Norm = -1;
            s_M12Opaque1pSrgb = s_M12Opaque1pLin = s_M12Opaque86Srgb = s_M12Opaque86MedSrgb = s_M12Opaque87Srgb = s_M12Alpha1pSrgb = s_M12Alpha1pLin = -1;
            s_M12RgbaDpSrgb = s_M12RgbaDpLin = s_M12RgbaP2Srgb = s_M12RgbaP2Lin = -1;
            s_M12NormGridDp = s_M12NormP2 = -1;
            s_Ldr12LoadAttempted = false;
            s_TwelveLdrQueueA?.Dispose(); s_TwelveLdrQueueA = null;
            s_TwelveLdrQueueB?.Dispose(); s_TwelveLdrQueueB = null;
            s_TwelveLdrQueueC?.Dispose(); s_TwelveLdrQueueC = null;
            s_TwelveLdrQueueD?.Dispose(); s_TwelveLdrQueueD = null;
            s_TwelveLdrQueueCap = 0;
            ReleaseTwelveLdrMipAtlas();
        }
    }
}

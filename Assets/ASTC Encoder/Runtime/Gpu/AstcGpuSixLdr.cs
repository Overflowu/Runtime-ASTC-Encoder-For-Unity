using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_Ldr6FastShader;
        private static int s_Six6ResetQueues = -1;
        private static int s_Six6CompactQueue = -1;
        private static int s_F6OpaqueOnlySrgb = -1, s_F6OpaqueOnlyLin = -1;
        private static int s_F6OpaqueSrgb = -1, s_F6OpaqueLin = -1;
        private static int s_F6OpaqueHv2pOnlySrgb = -1, s_F6OpaqueHv2pOnlyLin = -1;
        private static int s_F6OpaqueHv2pSrgb = -1, s_F6OpaqueHv2pLin = -1;
        private static int s_F6AlphaOnlySrgb = -1, s_F6AlphaOnlyLin = -1;
        private static int s_F6AlphaSrgb = -1, s_F6AlphaLin = -1;
        private static int s_F6AlphaHv2pOnlySrgb = -1, s_F6AlphaHv2pOnlyLin = -1;
        private static int s_F6AlphaHv2pSrgb = -1, s_F6AlphaHv2pLin = -1;
        private static int s_F6AlphaUse65OnlySrgb = -1, s_F6AlphaUse65OnlyLin = -1;
        private static int s_F6NormOnly = -1, s_F6Norm = -1, s_F6NormHv2pOnly = -1, s_F6NormHv2p = -1;

        private static ComputeShader s_Ldr6MediumShader;
        private static int s_M6Rgba1pDirSrgb = -1, s_M6Rgba1pDirLin = -1;
        private static int s_M6Rgba1pOppSrgb = -1, s_M6Rgba1pOppLin = -1;
        private static int s_M6RgbaDpSrgb = -1, s_M6RgbaDpLin = -1;
        private static int s_M6RgbaP2Srgb = -1, s_M6RgbaP2Lin = -1;
        private static int s_M6RgbaP2SharpSrgb = -1, s_M6RgbaP2SharpLin = -1;
        private static int s_M6NormDirDp = -1, s_M6NormP2_66 = -1, s_M6NormP2_HV = -1;

        private static ComputeShader s_Ldr6ThoroughShader;
        private static int s_T6RgbaDirAltSrgb = -1, s_T6RgbaDirAltLin = -1;
        private static int s_T6RgbaDpSrgb = -1, s_T6RgbaDpLin = -1;
        private static int s_T6RgbaOpaque1pSrgb = -1, s_T6RgbaOpaque1pLin = -1;

        private static bool s_Ldr6LoadAttempted;

        private static ComputeBuffer s_SixLdrQueueA, s_SixLdrQueueB, s_SixLdrQueueC;
        private static int s_SixLdrQueueCap;

        private static readonly int s_PropSixLdrErrorTex = Shader.PropertyToID("_AstcErrorTex");
        private static readonly int s_PropSixLdrErrorRT = Shader.PropertyToID("_AstcSixLdrErrorRT");
        private static readonly int s_PropSixLdrMetaTex = Shader.PropertyToID("_AstcBlockMeta");
        private static readonly int s_PropSixLdrMetaRT = Shader.PropertyToID("_AstcSixLdrMetaRT");
        private static readonly int s_PropSixPassParam = Shader.PropertyToID("_AstcPassParam");
        private static readonly int s_PropSixQueueA = Shader.PropertyToID("_AstcQueueA");
        private static readonly int s_PropSixQueueB = Shader.PropertyToID("_AstcQueueB");
        private static readonly int s_PropSixQueueC = Shader.PropertyToID("_AstcQueueC");
        private static readonly int s_PropSixQueueRead = Shader.PropertyToID("_AstcQueueRead");

        private static bool EnsureSixLdrQueues(int blocks)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (blocks <= s_SixLdrQueueCap && s_SixLdrQueueA != null && s_SixLdrQueueB != null && s_SixLdrQueueC != null)
                return true;
            s_SixLdrQueueA?.Dispose();
            s_SixLdrQueueB?.Dispose();
            s_SixLdrQueueC?.Dispose();
            s_SixLdrQueueA = s_SixLdrQueueB = s_SixLdrQueueC = null;
            s_SixLdrQueueCap = 0;

            int cap = Mathf.Max(blocks, 30000);
            int words = 4 + cap;
            const ComputeBufferType queueType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            try
            {
                s_SixLdrQueueA = new ComputeBuffer(words, sizeof(uint), queueType);
                s_SixLdrQueueB = new ComputeBuffer(words, sizeof(uint), queueType);
                s_SixLdrQueueC = new ComputeBuffer(words, sizeof(uint), queueType);
                s_SixLdrQueueCap = cap;
                return true;
            }
            catch
            {
                s_SixLdrQueueA?.Dispose();
                s_SixLdrQueueB?.Dispose();
                s_SixLdrQueueC?.Dispose();
                s_SixLdrQueueA = s_SixLdrQueueB = s_SixLdrQueueC = null;
                s_SixLdrQueueCap = 0;
                return false;
            }
        }

        private static bool EnsureSixLdrLoaded(uint qualityTier, uint mode, bool isSRGB)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_Ldr6LoadAttempted)
            {
                s_Ldr6LoadAttempted = true;
                s_Ldr6FastShader = Resources.Load<ComputeShader>("AstcLdr6Fast");
                if (s_Ldr6FastShader != null)
                {
                    s_Six6ResetQueues = FindSupportedHdrKernel(s_Ldr6FastShader, "Six6ResetQueues");
                    s_Six6CompactQueue = FindSupportedHdrKernel(s_Ldr6FastShader, "Six6CompactQueue");
                    s_F6OpaqueOnlySrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_Only_Srgb");
                    s_F6OpaqueOnlyLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_Only_Lin");
                    s_F6OpaqueSrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_Srgb");
                    s_F6OpaqueLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_Lin");
                    s_F6OpaqueHv2pOnlySrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_HV2P_Only_Srgb");
                    s_F6OpaqueHv2pOnlyLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_HV2P_Only_Lin");
                    s_F6OpaqueHv2pSrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_HV2P_Srgb");
                    s_F6OpaqueHv2pLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Opaque_HV2P_Lin");
                    s_F6AlphaOnlySrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_Only_Srgb");
                    s_F6AlphaOnlyLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_Only_Lin");
                    s_F6AlphaSrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_Srgb");
                    s_F6AlphaLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_Lin");
                    s_F6AlphaHv2pOnlySrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_HV2P_Only_Srgb");
                    s_F6AlphaHv2pOnlyLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_HV2P_Only_Lin");
                    s_F6AlphaHv2pSrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_HV2P_Srgb");
                    s_F6AlphaHv2pLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_HV2P_Lin");
                    s_F6AlphaUse65OnlySrgb = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_Use65_Only_Srgb");
                    s_F6AlphaUse65OnlyLin = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Alpha_Use65_Only_Lin");
                    s_F6NormOnly = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Norm_Only");
                    s_F6Norm = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Norm");
                    s_F6NormHv2pOnly = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Norm_HV2P_Only");
                    s_F6NormHv2p = FindSupportedHdrKernel(s_Ldr6FastShader, "Fast6Norm_HV2P");
                }
                s_Ldr6MediumShader = Resources.Load<ComputeShader>("AstcLdr6Medium");
                if (s_Ldr6MediumShader != null)
                {
                    s_M6Rgba1pDirSrgb = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_1P_Dir_Srgb");
                    s_M6Rgba1pDirLin = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_1P_Dir_Lin");
                    s_M6Rgba1pOppSrgb = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_1P_Opp_Srgb");
                    s_M6Rgba1pOppLin = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_1P_Opp_Lin");
                    s_M6RgbaDpSrgb = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_DP_Srgb");
                    s_M6RgbaDpLin = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_DP_Lin");
                    s_M6RgbaP2Srgb = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_P2_Srgb");
                    s_M6RgbaP2Lin = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_P2_Lin");
                    s_M6RgbaP2SharpSrgb = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_P2_Sharp_Srgb");
                    s_M6RgbaP2SharpLin = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Rgba_P2_Sharp_Lin");
                    s_M6NormDirDp = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Norm_DirDP");
                    s_M6NormP2_66 = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Norm_P2_6x6");
                    s_M6NormP2_HV = FindSupportedHdrKernel(s_Ldr6MediumShader, "Med6Norm_P2_HV");
                }
                s_Ldr6ThoroughShader = Resources.Load<ComputeShader>("AstcLdr6Thorough");
                if (s_Ldr6ThoroughShader != null)
                {
                    s_T6RgbaDirAltSrgb = FindSupportedHdrKernel(s_Ldr6ThoroughShader, "Tho6Rgba_DirAlt_Srgb");
                    s_T6RgbaDirAltLin = FindSupportedHdrKernel(s_Ldr6ThoroughShader, "Tho6Rgba_DirAlt_Lin");
                    s_T6RgbaDpSrgb = FindSupportedHdrKernel(s_Ldr6ThoroughShader, "Tho6Rgba_DP_Srgb");
                    s_T6RgbaDpLin = FindSupportedHdrKernel(s_Ldr6ThoroughShader, "Tho6Rgba_DP_Lin");
                    s_T6RgbaOpaque1pSrgb = FindSupportedHdrKernel(s_Ldr6ThoroughShader, "Tho6Rgba_Opaque1P_Srgb");
                    s_T6RgbaOpaque1pLin = FindSupportedHdrKernel(s_Ldr6ThoroughShader, "Tho6Rgba_Opaque1P_Lin");
                }
            }

            bool fastOk;
            if (mode == k_ModeLdrNormal)
                fastOk = s_Six6ResetQueues >= 0 && (qualityTier == 0u ? (s_F6NormOnly >= 0 && s_F6NormHv2pOnly >= 0) : (s_F6Norm >= 0 && s_F6NormHv2p >= 0));
            else if (qualityTier == 0u)
                fastOk = s_Six6ResetQueues >= 0 && (isSRGB
                    ? (s_F6OpaqueOnlySrgb >= 0 && s_F6OpaqueHv2pOnlySrgb >= 0 && s_F6AlphaOnlySrgb >= 0 && s_F6AlphaHv2pOnlySrgb >= 0 && s_F6AlphaUse65OnlySrgb >= 0)
                    : (s_F6OpaqueOnlyLin >= 0 && s_F6OpaqueHv2pOnlyLin >= 0 && s_F6AlphaOnlyLin >= 0 && s_F6AlphaHv2pOnlyLin >= 0 && s_F6AlphaUse65OnlyLin >= 0));
            else
                fastOk = s_Six6ResetQueues >= 0 && s_Six6CompactQueue >= 0 && (isSRGB
                    ? (s_F6OpaqueSrgb >= 0 && s_F6OpaqueHv2pSrgb >= 0 && s_F6AlphaSrgb >= 0 && s_F6AlphaHv2pSrgb >= 0)
                    : (s_F6OpaqueLin >= 0 && s_F6OpaqueHv2pLin >= 0 && s_F6AlphaLin >= 0 && s_F6AlphaHv2pLin >= 0));

            if (!fastOk || qualityTier == 0u)
                return fastOk;

            bool medOk;
            if (mode == k_ModeLdrNormal)
                medOk = s_M6NormDirDp >= 0 && s_M6NormP2_66 >= 0 && s_M6NormP2_HV >= 0;
            else
                medOk = isSRGB
                    ? (s_M6Rgba1pDirSrgb >= 0 && s_M6Rgba1pOppSrgb >= 0 && s_M6RgbaDpSrgb >= 0 && s_M6RgbaP2Srgb >= 0 && s_M6RgbaP2SharpSrgb >= 0)
                    : (s_M6Rgba1pDirLin >= 0 && s_M6Rgba1pOppLin >= 0 && s_M6RgbaDpLin >= 0 && s_M6RgbaP2Lin >= 0 && s_M6RgbaP2SharpLin >= 0);

            if (!medOk || qualityTier == 1u)
                return medOk;

            if (mode == k_ModeLdrNormal)
                return true;

            return isSRGB
                ? (s_T6RgbaDirAltSrgb >= 0 && s_T6RgbaDpSrgb >= 0 && s_T6RgbaOpaque1pSrgb >= 0)
                : (s_T6RgbaDirAltLin >= 0 && s_T6RgbaDpLin >= 0 && s_T6RgbaOpaque1pLin >= 0);
        }

        private static void DispatchSixPass(
            CommandBuffer cmd, ComputeShader shader, int kernel,
            RenderTargetIdentifier source, RenderTargetIdentifier destBlocks, RenderTargetIdentifier errRT, RenderTargetIdentifier metaRT,
            int width, int height, int sourceMip, int columns, int rows, uint mode, bool isSRGB, bool useAlphaWeight,
            uint qualityTier, int groupsX, int groupsY, uint passParam = 0u)
        {
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, destBlocks);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSixLdrErrorTex, errRT);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSixLdrMetaTex, metaRT);
            SetCommonUniforms(cmd, shader, width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
            cmd.SetComputeIntParam(shader, s_PropSixPassParam, (int)passParam);
            cmd.DispatchCompute(shader, kernel, groupsX, groupsY, 1);
        }

        private static void BindSixRgbaCommon(
            CommandBuffer cmd, ComputeShader shader, int kernel,
            RenderTargetIdentifier source, RenderTargetIdentifier destBlocks,
            int width, int height, int sourceMip, int columns, int rows, uint mode, bool isSRGB, bool useAlphaWeight,
            uint qualityTier, uint passParam = 0u)
        {
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, destBlocks);
            SetCommonUniforms(cmd, shader, width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
            cmd.SetComputeIntParam(shader, s_PropSixPassParam, (int)passParam);
        }

        private static bool TryRecordSixLdr(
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
            bool isSRGB,
            bool useAlphaWeight,
            AstcGpuTimestamp timestamp = null)
        {
            if (blockSize != AstcEnumValues.Block6x6 || mode > k_ModeLdrNormal || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureSixLdrQueues(columns * rows))
                return false;
            if (!EnsureSixLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            int groupsX = (columns + 7) >> 3;
            int groupsY = (rows + 7) >> 3;

            if (mode == k_ModeLdrNormal)
            {
                if (qualityTier == 0u)
                {
                    timestamp?.RecordStart(cmd);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueA, s_SixLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueB, s_SixLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueC, s_SixLdrQueueC);
                    cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, 0);
                    cmd.DispatchCompute(s_Ldr6FastShader, s_Six6ResetQueues, 1, 1, 1);

                    BindSixRgbaCommon(cmd, s_Ldr6FastShader, s_F6NormOnly, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_F6NormOnly, s_PropSixQueueA, s_SixLdrQueueA);
                    cmd.DispatchCompute(s_Ldr6FastShader, s_F6NormOnly, groupsX, groupsY, 1);

                    BindSixRgbaCommon(cmd, s_Ldr6FastShader, s_F6NormHv2pOnly, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_F6NormHv2pOnly, s_PropSixQueueRead, s_SixLdrQueueA);
                    cmd.DispatchCompute(s_Ldr6FastShader, s_F6NormHv2pOnly, s_SixLdrQueueA, 0);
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
                cmd.GetTemporaryRT(s_PropSixLdrErrorRT, errDesc, FilterMode.Point);
                cmd.GetTemporaryRT(s_PropSixLdrMetaRT, metaDesc, FilterMode.Point);
                var errRT = new RenderTargetIdentifier(s_PropSixLdrErrorRT);
                var metaRT = new RenderTargetIdentifier(s_PropSixLdrMetaRT);

                timestamp?.RecordStart(cmd);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueA, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueB, s_SixLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueC, s_SixLdrQueueC);
                cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, 0);
                cmd.DispatchCompute(s_Ldr6FastShader, s_Six6ResetQueues, 1, 1, 1);

                BindSixRgbaCommon(cmd, s_Ldr6FastShader, s_F6Norm, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, s_F6Norm, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, s_F6Norm, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_F6Norm, s_PropSixQueueA, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_F6Norm, s_PropSixQueueB, s_SixLdrQueueB);
                cmd.DispatchCompute(s_Ldr6FastShader, s_F6Norm, groupsX, groupsY, 1);

                void DispatchNormIndirect(ComputeShader shader, int kernel, ComputeBuffer queue, uint passParam = 0u)
                {
                    BindSixRgbaCommon(cmd, shader, kernel, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, false, useAlphaWeight, qualityTier, passParam);
                    cmd.SetComputeTextureParam(shader, kernel, s_PropSixLdrErrorTex, errRT);
                    cmd.SetComputeTextureParam(shader, kernel, s_PropSixLdrMetaTex, metaRT);
                    cmd.SetComputeBufferParam(shader, kernel, s_PropSixQueueRead, queue);
                    cmd.DispatchCompute(shader, kernel, queue, 0);
                }

                DispatchNormIndirect(s_Ldr6FastShader, s_F6NormHv2p, s_SixLdrQueueA);
                DispatchNormIndirect(s_Ldr6MediumShader, s_M6NormDirDp, s_SixLdrQueueB);
                DispatchNormIndirect(s_Ldr6MediumShader, s_M6NormP2_66, s_SixLdrQueueB, 0u);
                DispatchNormIndirect(s_Ldr6MediumShader, s_M6NormP2_HV, s_SixLdrQueueB, 0u);

                if (qualityTier >= 2u)
                {
                    DispatchNormIndirect(s_Ldr6MediumShader, s_M6NormP2_66, s_SixLdrQueueB, 4u);
                    DispatchNormIndirect(s_Ldr6MediumShader, s_M6NormP2_HV, s_SixLdrQueueB, 12u);
                }

                cmd.ReleaseTemporaryRT(s_PropSixLdrMetaRT);
                cmd.ReleaseTemporaryRT(s_PropSixLdrErrorRT);
                return true;
            }

            if (qualityTier == 0u)
            {
                timestamp?.RecordStart(cmd);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueA, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueB, s_SixLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueC, s_SixLdrQueueC);
                cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, 0);
                cmd.DispatchCompute(s_Ldr6FastShader, s_Six6ResetQueues, 1, 1, 1);

                int kOpaque = isSRGB ? s_F6OpaqueOnlySrgb : s_F6OpaqueOnlyLin;
                BindSixRgbaCommon(cmd, s_Ldr6FastShader, kOpaque, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kOpaque, s_PropSixQueueA, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kOpaque, s_PropSixQueueC, s_SixLdrQueueC);
                cmd.DispatchCompute(s_Ldr6FastShader, kOpaque, groupsX, groupsY, 1);

                int kOpaqueHv = isSRGB ? s_F6OpaqueHv2pOnlySrgb : s_F6OpaqueHv2pOnlyLin;
                BindSixRgbaCommon(cmd, s_Ldr6FastShader, kOpaqueHv, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kOpaqueHv, s_PropSixQueueRead, s_SixLdrQueueC);
                cmd.DispatchCompute(s_Ldr6FastShader, kOpaqueHv, s_SixLdrQueueC, 0);

                if (mode == k_ModeLdrRgba)
                {
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueA, s_SixLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueB, s_SixLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueC, s_SixLdrQueueC);
                    cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, 1);
                    cmd.DispatchCompute(s_Ldr6FastShader, s_Six6ResetQueues, 1, 1, 1);

                    int kAlpha = isSRGB ? s_F6AlphaOnlySrgb : s_F6AlphaOnlyLin;
                    BindSixRgbaCommon(cmd, s_Ldr6FastShader, kAlpha, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, kAlpha, s_PropSixQueueRead, s_SixLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, kAlpha, s_PropSixQueueB, s_SixLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, kAlpha, s_PropSixQueueC, s_SixLdrQueueC);
                    cmd.DispatchCompute(s_Ldr6FastShader, kAlpha, s_SixLdrQueueA, 0);

                    int kHv2p = isSRGB ? s_F6AlphaHv2pOnlySrgb : s_F6AlphaHv2pOnlyLin;
                    BindSixRgbaCommon(cmd, s_Ldr6FastShader, kHv2p, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, kHv2p, s_PropSixQueueRead, s_SixLdrQueueB);
                    cmd.DispatchCompute(s_Ldr6FastShader, kHv2p, s_SixLdrQueueB, 0);

                    int kUse65 = isSRGB ? s_F6AlphaUse65OnlySrgb : s_F6AlphaUse65OnlyLin;
                    BindSixRgbaCommon(cmd, s_Ldr6FastShader, kUse65, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, kUse65, s_PropSixQueueRead, s_SixLdrQueueC);
                    cmd.DispatchCompute(s_Ldr6FastShader, kUse65, s_SixLdrQueueC, 0);
                }
                return true;
            }

            {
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
                cmd.GetTemporaryRT(s_PropSixLdrErrorRT, errDesc, FilterMode.Point);
                cmd.GetTemporaryRT(s_PropSixLdrMetaRT, metaDesc, FilterMode.Point);
                var errRT = new RenderTargetIdentifier(s_PropSixLdrErrorRT);
                var metaRT = new RenderTargetIdentifier(s_PropSixLdrMetaRT);

                timestamp?.RecordStart(cmd);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueA, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueB, s_SixLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueC, s_SixLdrQueueC);
                cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, 0);
                cmd.DispatchCompute(s_Ldr6FastShader, s_Six6ResetQueues, 1, 1, 1);

                int kOpaque = isSRGB ? s_F6OpaqueSrgb : s_F6OpaqueLin;
                BindSixRgbaCommon(cmd, s_Ldr6FastShader, kOpaque, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, kOpaque, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, kOpaque, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kOpaque, s_PropSixQueueA, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kOpaque, s_PropSixQueueB, s_SixLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kOpaque, s_PropSixQueueC, s_SixLdrQueueC);
                cmd.DispatchCompute(s_Ldr6FastShader, kOpaque, groupsX, groupsY, 1);

                int kOpaqueHv = isSRGB ? s_F6OpaqueHv2pSrgb : s_F6OpaqueHv2pLin;
                BindSixRgbaCommon(cmd, s_Ldr6FastShader, kOpaqueHv, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, kOpaqueHv, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kOpaqueHv, s_PropSixQueueRead, s_SixLdrQueueC);
                cmd.DispatchCompute(s_Ldr6FastShader, kOpaqueHv, s_SixLdrQueueC, 0);

                // Reset QueueC before Fast6Alpha reuses it
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueA, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueB, s_SixLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueC, s_SixLdrQueueC);
                cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, 1);
                cmd.DispatchCompute(s_Ldr6FastShader, s_Six6ResetQueues, 1, 1, 1);

                int kAlpha = isSRGB ? s_F6AlphaSrgb : s_F6AlphaLin;
                BindSixRgbaCommon(cmd, s_Ldr6FastShader, kAlpha, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, kAlpha, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, kAlpha, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kAlpha, s_PropSixQueueRead, s_SixLdrQueueA);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kAlpha, s_PropSixQueueB, s_SixLdrQueueB);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kAlpha, s_PropSixQueueC, s_SixLdrQueueC);
                cmd.DispatchCompute(s_Ldr6FastShader, kAlpha, s_SixLdrQueueA, 0);

                int kHv2p = isSRGB ? s_F6AlphaHv2pSrgb : s_F6AlphaHv2pLin;
                BindSixRgbaCommon(cmd, s_Ldr6FastShader, kHv2p, source, destBlocks,
                    width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, kHv2p, s_PropSixLdrErrorTex, errRT);
                cmd.SetComputeTextureParam(s_Ldr6FastShader, kHv2p, s_PropSixLdrMetaTex, metaRT);
                cmd.SetComputeBufferParam(s_Ldr6FastShader, kHv2p, s_PropSixQueueRead, s_SixLdrQueueC);
                cmd.DispatchCompute(s_Ldr6FastShader, kHv2p, s_SixLdrQueueC, 0);

                void ResetQueue(int passParam)
                {
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueA, s_SixLdrQueueA);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueB, s_SixLdrQueueB);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6ResetQueues, s_PropSixQueueC, s_SixLdrQueueC);
                    cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, passParam);
                    cmd.DispatchCompute(s_Ldr6FastShader, s_Six6ResetQueues, 1, 1, 1);
                }

                void CompactQueue(ComputeBuffer srcQueue, ComputeBuffer dstQueue, uint passParam)
                {
                    cmd.SetComputeTextureParam(s_Ldr6FastShader, s_Six6CompactQueue, s_PropSixLdrErrorTex, errRT);
                    cmd.SetComputeTextureParam(s_Ldr6FastShader, s_Six6CompactQueue, s_PropSixLdrMetaTex, metaRT);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6CompactQueue, s_PropSixQueueRead, srcQueue);
                    cmd.SetComputeBufferParam(s_Ldr6FastShader, s_Six6CompactQueue, s_PropSixQueueA, dstQueue);
                    cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropQuality, (int)qualityTier);
                    cmd.SetComputeIntParam(s_Ldr6FastShader, s_PropSixPassParam, (int)passParam);
                    cmd.DispatchCompute(s_Ldr6FastShader, s_Six6CompactQueue, srcQueue, 0);
                }

                void DispatchIndirectQueue(ComputeShader shader, int kernel, ComputeBuffer queue, uint passParam = 0u)
                {
                    BindSixRgbaCommon(cmd, shader, kernel, source, destBlocks,
                        width, height, sourceMip, columns, rows, mode, isSRGB, useAlphaWeight, qualityTier, passParam);
                    cmd.SetComputeTextureParam(shader, kernel, s_PropSixLdrErrorTex, errRT);
                    cmd.SetComputeTextureParam(shader, kernel, s_PropSixLdrMetaTex, metaRT);
                    cmd.SetComputeBufferParam(shader, kernel, s_PropSixQueueRead, queue);
                    cmd.DispatchCompute(shader, kernel, queue, 0);
                }

                if (qualityTier == 1u)
                {
                    DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6Rgba1pDirSrgb : s_M6Rgba1pDirLin, s_SixLdrQueueB);
                }
                else
                {
                    DispatchIndirectQueue(s_Ldr6ThoroughShader, isSRGB ? s_T6RgbaOpaque1pSrgb : s_T6RgbaOpaque1pLin, s_SixLdrQueueB);
                    if (mode == k_ModeLdrRgba)
                        DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6Rgba1pDirSrgb : s_M6Rgba1pDirLin, s_SixLdrQueueB);

                    ResetQueue(2);
                    CompactQueue(s_SixLdrQueueB, s_SixLdrQueueA, 0u);
                    DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6Rgba1pOppSrgb : s_M6Rgba1pOppLin, s_SixLdrQueueA);
                }

                ResetQueue(2);
                CompactQueue(s_SixLdrQueueB, s_SixLdrQueueA, 1u);
                DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6RgbaDpSrgb : s_M6RgbaDpLin, s_SixLdrQueueA, 0u);

                ResetQueue(1);
                CompactQueue(s_SixLdrQueueB, s_SixLdrQueueC, 2u);
                DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6RgbaP2Srgb : s_M6RgbaP2Lin, s_SixLdrQueueC, 0u);
                DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6RgbaP2SharpSrgb : s_M6RgbaP2SharpLin, s_SixLdrQueueC, 0u);

                if (qualityTier >= 2u)
                {
                    ResetQueue(2);
                    CompactQueue(s_SixLdrQueueB, s_SixLdrQueueA, 3u);
                    DispatchIndirectQueue(s_Ldr6ThoroughShader, isSRGB ? s_T6RgbaDirAltSrgb : s_T6RgbaDirAltLin, s_SixLdrQueueA);

                    ResetQueue(2);
                    CompactQueue(s_SixLdrQueueB, s_SixLdrQueueA, 1u);
                    DispatchIndirectQueue(s_Ldr6ThoroughShader, isSRGB ? s_T6RgbaDpSrgb : s_T6RgbaDpLin, s_SixLdrQueueA, 0u);

                    DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6RgbaP2Srgb : s_M6RgbaP2Lin, s_SixLdrQueueC, 1u);
                    DispatchIndirectQueue(s_Ldr6MediumShader, isSRGB ? s_M6RgbaP2SharpSrgb : s_M6RgbaP2SharpLin, s_SixLdrQueueC, 1u);
                }

                cmd.ReleaseTemporaryRT(s_PropSixLdrMetaRT);
                cmd.ReleaseTemporaryRT(s_PropSixLdrErrorRT);
                return true;
            }
        }

        private static bool TryDispatchSixLdr(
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
            if (blockSize != AstcEnumValues.Block6x6 || mode > k_ModeLdrNormal || width <= 0 || height <= 0)
                return false;
            if (!IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (mode != k_ModeLdrNormal && (!SystemInfo.supportsIndirectArgumentsBuffer || !EnsureSixLdrQueues(columns * rows)))
                return false;
            if (!EnsureSixLdrLoaded(qualityTier, mode, isSRGB))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 6x6 LDR" };
            TryRecordSixLdr(cmd, source, sourceMip, destBlocks, width, height, columns, rows,
                blockSize, qualityTier, mode, isSRGB, useAlphaWeight);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void ReleaseSixLdr()
        {
            s_Ldr6FastShader = null;
            s_Six6ResetQueues = -1;
            s_Six6CompactQueue = -1;
            s_F6OpaqueOnlySrgb = -1; s_F6OpaqueOnlyLin = -1;
            s_F6OpaqueSrgb = -1; s_F6OpaqueLin = -1;
            s_F6OpaqueHv2pOnlySrgb = -1; s_F6OpaqueHv2pOnlyLin = -1;
            s_F6OpaqueHv2pSrgb = -1; s_F6OpaqueHv2pLin = -1;
            s_F6AlphaOnlySrgb = -1; s_F6AlphaOnlyLin = -1;
            s_F6AlphaSrgb = -1; s_F6AlphaLin = -1;
            s_F6AlphaHv2pOnlySrgb = -1; s_F6AlphaHv2pOnlyLin = -1;
            s_F6AlphaHv2pSrgb = -1; s_F6AlphaHv2pLin = -1;
            s_F6AlphaUse65OnlySrgb = -1; s_F6AlphaUse65OnlyLin = -1;
            s_F6NormOnly = -1; s_F6Norm = -1; s_F6NormHv2pOnly = -1; s_F6NormHv2p = -1;
            ReleaseSixLdrMipAtlas();

            s_Ldr6MediumShader = null;
            s_M6Rgba1pDirSrgb = -1; s_M6Rgba1pDirLin = -1;
            s_M6Rgba1pOppSrgb = -1; s_M6Rgba1pOppLin = -1;
            s_M6RgbaDpSrgb = -1; s_M6RgbaDpLin = -1;
            s_M6RgbaP2Srgb = -1; s_M6RgbaP2Lin = -1;
            s_M6RgbaP2SharpSrgb = -1; s_M6RgbaP2SharpLin = -1;
            s_M6NormDirDp = -1; s_M6NormP2_66 = -1; s_M6NormP2_HV = -1;

            s_Ldr6ThoroughShader = null;
            s_T6RgbaDirAltSrgb = -1; s_T6RgbaDirAltLin = -1;
            s_T6RgbaDpSrgb = -1; s_T6RgbaDpLin = -1;
            s_T6RgbaOpaque1pSrgb = -1; s_T6RgbaOpaque1pLin = -1;
            s_Ldr6LoadAttempted = false;

            s_SixLdrQueueA?.Dispose();
            s_SixLdrQueueB?.Dispose();
            s_SixLdrQueueC?.Dispose();
            s_SixLdrQueueA = s_SixLdrQueueB = s_SixLdrQueueC = null;
            s_SixLdrQueueCap = 0;
        }
    }
}

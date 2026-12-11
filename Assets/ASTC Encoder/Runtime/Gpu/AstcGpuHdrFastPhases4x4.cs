using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_HdrFastPhasesSize = 1024;
        private const int k_HdrFastPhasesRouteWords = 12;
        private const uint k_HdrFastPhasesOneFormatOffset = 24u;
        private const uint k_HdrFastPhasesMixedFormatOffset = 36u;
        private static readonly int s_HdrFastPhasesDualQueue = Shader.PropertyToID("_DualWorkQueue");
        private static readonly int s_HdrFastPhasesAlphaQueue = Shader.PropertyToID("_AlphaWorkQueue");
        private static readonly int s_HdrFastPhasesRejectedQueue = Shader.PropertyToID("_HdrLightmapRejected");
        private static readonly int s_HdrFastPhasesAlphaWork = Shader.PropertyToID("_AlphaWorkItems");
        private static ComputeShader s_HdrFastPhasesClassifier, s_HdrFastPhasesPrimary, s_HdrFastPhasesDual, s_HdrFastPhasesAlpha;
        private static int s_HdrFastPhasesClassify, s_HdrFastPhasesOneFormat, s_HdrFastPhasesMixedFormat;
        private static int s_HdrFastPhasesApplyDual, s_HdrFastPhasesApplyAlpha;
        private static bool s_HdrFastPhasesLoadAttempted, s_HdrFastPhasesSupported;

        private static bool IsHdrFastPhasesExtent(int width, int height) =>
            width == k_HdrFastPhasesSize && height == k_HdrFastPhasesSize;

        private static bool EnsureHdrFastPhasesLoaded()
        {
            if (!s_HdrFastPhasesLoadAttempted)
            {
                s_HdrFastPhasesLoadAttempted = true;
                // The classifier resets four independent storage buffers in one dispatch.
                if (SystemInfo.maxComputeBufferInputsCompute < 4)
                    return false;
                s_HdrFastPhasesClassifier = Resources.Load<ComputeShader>("AstcHdrFastLightmapClassify");
                s_HdrFastPhasesPrimary = Resources.Load<ComputeShader>("AstcHdrFastPhaseSplit");
                s_HdrFastPhasesDual = Resources.Load<ComputeShader>("AstcHdrFastPhaseDual");
                s_HdrFastPhasesAlpha = Resources.Load<ComputeShader>("AstcHdrFastPhaseAlpha");
                s_HdrFastPhasesClassify = FindSupportedHdrKernel(s_HdrFastPhasesClassifier, "ClassifyAnalyticHdrFastRoute");
                s_HdrFastPhasesOneFormat = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeOneFormat");
                s_HdrFastPhasesMixedFormat = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeMixedFormat");
                s_HdrFastPhasesApplyDual = FindSupportedHdrKernel(s_HdrFastPhasesDual, "ApplyHdrFastDual");
                s_HdrFastPhasesApplyAlpha = FindSupportedHdrKernel(s_HdrFastPhasesAlpha, "ApplyAlpha");
                s_HdrFastPhasesSupported = s_HdrFastPhasesClassify >= 0 && s_HdrFastPhasesOneFormat >= 0 &&
                    s_HdrFastPhasesMixedFormat >= 0 && s_HdrFastPhasesApplyDual >= 0 && s_HdrFastPhasesApplyAlpha >= 0;
            }
            return s_HdrFastPhasesSupported;
        }

        private static void ReleaseHdrFastPhases()
        {
            s_HdrFastPhasesLoadAttempted = s_HdrFastPhasesSupported = false;
            s_HdrFastPhasesClassifier = s_HdrFastPhasesPrimary = s_HdrFastPhasesDual = s_HdrFastPhasesAlpha = null;
        }

        private static bool TryRecordHdrFastPhases(CommandBuffer cmd, RenderTargetIdentifier source, GraphicsFormat sourceFormat,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows,
            BlockSize blockSize, uint mode, AstcGpuTimestamp timestamp, HdrArguments arguments)
        {
            // The measured route is for mip zero in a full FP16 image. Generated and supplied lower mips use their regular path.
            int queueWords = k_HdrFastQueueHeaderWords + columns * rows;
            if (arguments?.HdrFastAlpha == null || sourceMip != 0 || blockSize != AstcEnumValues.Block4x4 ||
                sourceFormat != GraphicsFormat.R16G16B16A16_SFloat || mode != k_ModeHdrRgba ||
                !IsHdrFastPhasesExtent(width, height) || columns != width / 4 || rows != height / 4 ||
                !HasCapacity(arguments.FastRoute, k_HdrFastPhasesRouteWords) ||
                !HasCapacity(arguments.Buffer, queueWords) || !HasCapacity(arguments.SelectiveWork, queueWords) ||
                !HasCapacity(arguments.HdrFastAlpha, queueWords) || !EnsureHdrFastPhasesLoaded() || !EnsureHdrFastLightmapLoaded())
                return false;

            var classifier = s_HdrFastPhasesClassifier;
            var primary = s_HdrFastPhasesPrimary;
            var lightmap = s_HdrFastLightmapEncoder;
            var dualQueue = arguments.Buffer;
            var alphaQueue = arguments.HdrFastAlpha;
            var rejected = arguments.SelectiveWork;
            var route = arguments.FastRoute;

            timestamp?.RecordStart(cmd);
            SetCommonUniforms(cmd, classifier, width, height, sourceMip, columns, rows, mode, false, false, 0u);
            cmd.SetComputeTextureParam(classifier, s_HdrFastPhasesClassify, s_PropSourceTex, source);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrFastPhasesAlphaQueue, alphaQueue);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrFastPhasesDualQueue, dualQueue);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrFastPhasesRejectedQueue, rejected);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrRouteArguments, route);
            cmd.DispatchCompute(classifier, s_HdrFastPhasesClassify, 1, 1, 1);

            BindHdrFourPass(cmd, primary, s_HdrFastPhasesOneFormat, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            BindHdrFourPass(cmd, primary, s_HdrFastPhasesMixedFormat, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(primary, s_HdrFastPhasesOneFormat, s_HdrFastPhasesDualQueue, dualQueue);
            cmd.SetComputeBufferParam(primary, s_HdrFastPhasesMixedFormat, s_HdrFastPhasesDualQueue, dualQueue);
            cmd.SetComputeBufferParam(primary, s_HdrFastPhasesOneFormat, s_HdrFastPhasesAlphaQueue, alphaQueue);
            cmd.SetComputeBufferParam(primary, s_HdrFastPhasesMixedFormat, s_HdrFastPhasesAlphaQueue, alphaQueue);
            cmd.DispatchCompute(primary, s_HdrFastPhasesOneFormat, route, k_HdrFastPhasesOneFormatOffset);
            cmd.DispatchCompute(primary, s_HdrFastPhasesMixedFormat, route, k_HdrFastPhasesMixedFormatOffset);

            BindHdrFourPass(cmd, lightmap, s_HdrFastLightmapEncode, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(lightmap, s_HdrFastLightmapEncode, s_HdrFastLightmapRejected, rejected);
            cmd.DispatchCompute(lightmap, s_HdrFastLightmapEncode, route, k_LightmapDispatchOffset);
            BindHdrFourPass(cmd, lightmap, s_HdrFastLightmapResolve, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(lightmap, s_HdrFastLightmapResolve, s_HdrFastLightmapRejected, rejected);
            cmd.SetComputeBufferParam(lightmap, s_HdrFastLightmapResolve, s_HdrFastQueueOutput, dualQueue);
            cmd.DispatchCompute(lightmap, s_HdrFastLightmapResolve, rejected, 0);

            BindHdrFourPass(cmd, s_HdrFastPhasesDual, s_HdrFastPhasesApplyDual, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(s_HdrFastPhasesDual, s_HdrFastPhasesApplyDual, s_HdrFastQueueInput, dualQueue);
            cmd.DispatchCompute(s_HdrFastPhasesDual, s_HdrFastPhasesApplyDual, dualQueue, 0);
            BindHdrFourPass(cmd, s_HdrFastPhasesAlpha, s_HdrFastPhasesApplyAlpha, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(s_HdrFastPhasesAlpha, s_HdrFastPhasesApplyAlpha, s_HdrFastPhasesAlphaWork, alphaQueue);
            cmd.DispatchCompute(s_HdrFastPhasesAlpha, s_HdrFastPhasesApplyAlpha, alphaQueue, 0);
            return true;
        }
    }
}

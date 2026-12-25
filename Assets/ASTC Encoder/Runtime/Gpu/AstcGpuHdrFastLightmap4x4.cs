using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_HdrFastLightmapRejected = Shader.PropertyToID("_HdrFastLightmapRejected");
        private static ComputeShader s_HdrFastLightmapEncoder, s_HdrFastLightmapRoute;
        private static int s_HdrFastLightmapClassify, s_HdrFastLightmapEncode, s_HdrFastLightmapEncodeMip0, s_HdrFastLightmapEncodeFast, s_HdrFastLightmapEncodeFastMip, s_HdrFastLightmapResolve, s_HdrFastLightmapResolveFast;
        private static bool s_HdrFastLightmapLoadAttempted;

        private static bool EnsureHdrFastLightmapLoaded()
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_HdrFastLightmapLoadAttempted)
            {
                s_HdrFastLightmapLoadAttempted = true;
                s_HdrFastLightmapEncoder = Resources.Load<ComputeShader>("AstcHdr4FastLightmap");
                bool gles = SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
                s_HdrFastLightmapRoute = gles ? s_HdrFastLightmapEncoder : Resources.Load<ComputeShader>("AstcHdr4LightmapRoute");
                s_HdrFastLightmapClassify = FindSupportedHdrKernel(s_HdrFastLightmapRoute,
                    gles ? "ClassifyFastLightmap" : "ClassifyHdrRoute");
                s_HdrFastLightmapEncode = FindSupportedHdrKernel(s_HdrFastLightmapEncoder, "EncodeFastLightmap");
                s_HdrFastLightmapEncodeMip0 = FindSupportedHdrKernel(s_HdrFastLightmapEncoder, "EncodeFastLightmapMip0");
                s_HdrFastLightmapEncodeFast = FindSupportedHdrKernel(s_HdrFastLightmapEncoder, "EncodeFastLightmapFast");
                s_HdrFastLightmapEncodeFastMip = FindSupportedHdrKernel(s_HdrFastLightmapEncoder, "EncodeFastLightmapFastMip");
                s_HdrFastLightmapResolve = FindSupportedHdrKernel(s_HdrFastLightmapEncoder, "ResolveFastLightmap");
                s_HdrFastLightmapResolveFast = FindSupportedHdrKernel(s_HdrFastLightmapEncoder, "ResolveFastLightmapFast");
            }

            return s_HdrFastLightmapClassify >= 0 && s_HdrFastLightmapEncode >= 0 && s_HdrFastLightmapResolve >= 0;
        }

        private static void ReleaseHdrFastLightmap()
        {
            s_HdrFastLightmapLoadAttempted = false;
            s_HdrFastLightmapEncoder = s_HdrFastLightmapRoute = null;
            s_HdrFastLightmapEncodeFastMip = -1;
        }

        private static bool TryRecordHdrFastLightmap(CommandBuffer cmd, RenderTargetIdentifier source,
            GraphicsFormat sourceFormat, RenderTargetIdentifier output, int width, int height, int sourceMip,
            int columns, int rows, uint mode, AstcGpuTimestamp timestamp, HdrArguments arguments)
        {
            long blocks = (long)columns * rows;
            if (sourceFormat != GraphicsFormat.R16G16B16A16_SFloat ||
                (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) || ((width | height) & 3) != 0 ||
                columns != width / 4 || rows != height / 4 ||
                blocks < k_HdrFastQueueMinimumBlocks || blocks > k_HdrBrightTailMaximumBlocks ||
                arguments?.FastRoute == null || arguments.FastRoute.count < k_LightmapArgumentsWords ||
                arguments.SelectiveWork == null || arguments.SelectiveWork.count < k_HdrFastQueueHeaderWords + blocks ||
                arguments.Buffer.count < k_HdrFastQueueHeaderWords + blocks || !EnsureHdrFastLightmapLoaded())
                return false;

            var stock = s_HdrFastQueueShader;
            var routed = s_HdrFastLightmapEncoder;
            var classifier = s_HdrFastLightmapRoute;
            var dualQueue = arguments.Buffer;
            var rejected = arguments.SelectiveWork;
            var route = arguments.FastRoute;

            timestamp?.RecordStart(cmd);
            if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
            {
                cmd.SetComputeBufferParam(classifier, s_HdrFastLightmapClassify, s_HdrFastQueueOutput, dualQueue);
                cmd.SetComputeBufferParam(classifier, s_HdrFastLightmapClassify, s_HdrFastLightmapRejected, rejected);
            }
            else
            {
                cmd.SetComputeBufferParam(stock, s_HdrFastQueueReset, s_HdrFastQueueOutput, dualQueue);
                cmd.DispatchCompute(stock, s_HdrFastQueueReset, 1, 1, 1);
                cmd.SetComputeBufferParam(stock, s_HdrFastQueueReset, s_HdrFastQueueOutput, rejected);
                cmd.DispatchCompute(stock, s_HdrFastQueueReset, 1, 1, 1);
                cmd.SetComputeIntParam(classifier, s_HdrRouteStripRows, 0);
            }
            SetCommonUniforms(cmd, classifier, width, height, sourceMip, columns, rows, mode, false, false, 0u);
            cmd.SetComputeTextureParam(classifier, s_HdrFastLightmapClassify, s_PropSourceTex, source);
            cmd.SetComputeBufferParam(classifier, s_HdrFastLightmapClassify, s_HdrRouteArguments, route);
            cmd.DispatchCompute(classifier, s_HdrFastLightmapClassify, 1, 1, 1);

            BindHdrFourPass(cmd, stock, s_HdrFastQueuePrimary, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(stock, s_HdrFastQueuePrimary, s_HdrFastQueueOutput, dualQueue);
            cmd.DispatchCompute(stock, s_HdrFastQueuePrimary, route, 0);

            BindHdrFourPass(cmd, routed, s_HdrFastLightmapEncode, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(routed, s_HdrFastLightmapEncode, s_HdrFastLightmapRejected, rejected);
            cmd.DispatchCompute(routed, s_HdrFastLightmapEncode, route, k_LightmapDispatchOffset);

            BindHdrFourPass(cmd, routed, s_HdrFastLightmapResolve, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(routed, s_HdrFastLightmapResolve, s_HdrFastLightmapRejected, rejected);
            cmd.SetComputeBufferParam(routed, s_HdrFastLightmapResolve, s_HdrFastQueueOutput, dualQueue);
            cmd.DispatchCompute(routed, s_HdrFastLightmapResolve, rejected, 0);

            BindHdrFourPass(cmd, stock, s_HdrFastQueueApply, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(stock, s_HdrFastQueueApply, s_HdrFastQueueInput, dualQueue);
            cmd.DispatchCompute(stock, s_HdrFastQueueApply, dualQueue, 0);
            return true;
        }
    }
}

using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_NaturalRouteWrite = Shader.PropertyToID("_NaturalGeneratedRouteWrite");
        private static readonly int s_GeneratedFallbackWrite = Shader.PropertyToID("_NaturalFallback");
        private static readonly int s_GeneratedFallbackRead = Shader.PropertyToID("_NaturalFallbackRead");
        private static ComputeShader s_NaturalGeneratedSelector, s_NaturalGeneratedEncoder;
        private static int s_NaturalOpaque, s_NaturalTranslucent;
#if ASTC_GPU_ACCEPTANCE
        private static int s_NaturalCapture;
#endif
        private static bool s_NaturalGeneratedAttempted;
#if ASTC_GPU_ACCEPTANCE
        internal static bool DisableNaturalGeneratedForProbe;
        internal static ComputeBuffer NaturalGeneratedProofBuffer;
        internal static int NaturalGeneratedRecordedMips;
#endif

        private static bool HasGeneratedMediumBuffers(HdrArguments arguments) =>
            arguments?.NaturalGeneratedRoute != null && arguments.NaturalGeneratedFallback != null;

        private static void PrepareOwnedGeneratedMedium(Texture source, TextureType type, BlockSize block, uint tier,
            bool alphaWeight, int mipCount, bool generate, AstcGlesMipTailTransfer tail, HdrArguments arguments)
        {
            if (arguments == null || alphaWeight || !generate || mipCount != 11 || tail == null ||
                block != AstcEnumValues.Block4x4 || arguments.Weathered || !CanRecordNaturalGenerated(source, type, tier))
                return;
            if (HasGeneratedMediumBuffers(arguments))
                return;

            const ComputeBufferType flags = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            ComputeBuffer route = null;
            var fallback = new ComputeBuffer[3];
            try
            {
                route = new ComputeBuffer(18, sizeof(uint), flags);
                for (int index = 0; index < fallback.Length; ++index)
                {
                    int columns = 128 >> index;
                    fallback[index] = new ComputeBuffer(4 + columns * columns, sizeof(uint), flags);
                }
                arguments.NaturalGeneratedRoute = route;
                arguments.NaturalGeneratedFallback = fallback;
            }
            catch (System.Exception error) when (error is System.ArgumentException ||
                error is System.InvalidOperationException || error is System.NotSupportedException || error is UnityException)
            {
                route?.Dispose();
                foreach (ComputeBuffer queue in fallback)
                    queue?.Dispose();
            }
        }

        private static void ReleaseNaturalGenerated()
        {
            s_NaturalGeneratedSelector = s_NaturalGeneratedEncoder = null;
            s_NaturalGeneratedAttempted = false;
        }

        private static bool CanRecordNaturalGenerated(Texture source, TextureType type, uint tier)
        {
#if ASTC_GPU_ACCEPTANCE
            if (DisableNaturalGeneratedForProbe)
                return false;
#endif
            if (tier != 1u || type != TextureType.Default || source is not Texture2D || !AstcStripConfig.IsMediumQualityEnabled ||
                source.graphicsFormat != GraphicsFormat.R8G8B8A8_SRGB ||
                source.width != 1024 || source.height != 1024 || !SystemInfo.supportsIndirectArgumentsBuffer ||
                Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                SystemInfo.deviceModel != "Xiaomi 23127PN0CC" ||
                SystemInfo.graphicsDeviceVersion != "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)")
                return false;

            if (!s_NaturalGeneratedAttempted)
            {
                s_NaturalGeneratedAttempted = true;
                var selector = Resources.Load<ComputeShader>("AstcGpuEncoder_NaturalGeneratedRoute4x4");
                var encoder = Resources.Load<ComputeShader>("AstcGpuEncoder_NaturalGeneratedFit4x4");

#if ASTC_GPU_ACCEPTANCE
                s_NaturalCapture = FindSupportedHdrKernel(selector, "CaptureNaturalGenerated");
#endif
                s_NaturalOpaque = FindSupportedHdrKernel(encoder, "EncodeOpaqueMip");
                s_NaturalTranslucent = FindSupportedHdrKernel(encoder, "CompleteTranslucentMip");
                if (s_NaturalOpaque >= 0 && s_NaturalTranslucent >= 0)
                {
                    s_NaturalGeneratedSelector = selector;
                    s_NaturalGeneratedEncoder = encoder;
                }
            }
            return s_NaturalGeneratedEncoder != null && CanUseNaturalMedium(tier) &&
                GetAlphaMediumIndirectKernels(tier)?.SelectAndPrepareGenerated >= 0;
        }

        private static void BindNaturalGeneratedSelector(CommandBuffer cmd, ComputeShader shader, int kernel,
            HdrArguments arguments)
        {
            cmd.SetComputeBufferParam(shader, kernel, s_NaturalRouteWrite, arguments.NaturalGeneratedRoute);
            var queues = arguments.NaturalGeneratedFallback;
            cmd.SetComputeBufferParam(shader, kernel, "_NaturalFallback1", queues[0]);
            cmd.SetComputeBufferParam(shader, kernel, "_NaturalFallback2", queues[1]);
            cmd.SetComputeBufferParam(shader, kernel, "_NaturalFallback3", queues[2]);
        }

        private static void RecordNaturalGeneratedMip(CommandBuffer cmd, HdrArguments arguments, ComputeShader stock,
            int stockKernel, RenderTargetIdentifier source, RenderTargetIdentifier output, int mip, int side, int columns,
            uint mode, uint tier)
        {
            var encoder = s_NaturalGeneratedEncoder;
            var route = arguments.NaturalGeneratedRoute;
            var workQueues = arguments.NaturalGeneratedFallback;
            uint offset = ((uint)mip - 1u) * 24u;
            var fallback = workQueues[mip - 1];
            cmd.DispatchCompute(stock, stockKernel, route, offset);

            SetCommonUniforms(cmd, encoder, side, side, 0, columns, columns, mode, true, false, tier);
            cmd.SetComputeTextureParam(encoder, s_NaturalOpaque, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(encoder, s_NaturalOpaque, s_PropDestTex, output);
            cmd.SetComputeBufferParam(encoder, s_NaturalOpaque, s_GeneratedFallbackWrite, fallback);
            cmd.DispatchCompute(encoder, s_NaturalOpaque, route, offset + 12);
            cmd.SetComputeTextureParam(encoder, s_NaturalTranslucent, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(encoder, s_NaturalTranslucent, s_PropDestTex, output);
            cmd.SetComputeBufferParam(encoder, s_NaturalTranslucent, s_GeneratedFallbackRead, fallback);
            cmd.DispatchCompute(encoder, s_NaturalTranslucent, fallback, 0);

#if ASTC_GPU_ACCEPTANCE
            ++NaturalGeneratedRecordedMips;
            if (mip == 3 && NaturalGeneratedProofBuffer != null)
            {
                var selector = s_NaturalGeneratedSelector;
                if (s_NaturalCapture < 0)
                    throw new System.InvalidOperationException("Missing generated Medium route probe.");
                cmd.SetComputeBufferParam(selector, s_NaturalCapture, "_NaturalGeneratedRoute", route);
                cmd.SetComputeBufferParam(selector, s_NaturalCapture, "_NaturalFallbackRead1", workQueues[0]);
                cmd.SetComputeBufferParam(selector, s_NaturalCapture, "_NaturalFallbackRead2", workQueues[1]);
                cmd.SetComputeBufferParam(selector, s_NaturalCapture, "_NaturalFallbackRead3", workQueues[2]);
                cmd.SetComputeBufferParam(selector, s_NaturalCapture, "_NaturalGeneratedProof", NaturalGeneratedProofBuffer);
                cmd.DispatchCompute(selector, s_NaturalCapture, 1, 1, 1);
            }
#endif
        }
    }
}

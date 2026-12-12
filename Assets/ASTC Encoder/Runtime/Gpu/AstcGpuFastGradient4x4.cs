using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_FastGradientCounter = Shader.PropertyToID("_AstcFastGradientCounter");
        private static readonly int s_FastGradientWork = Shader.PropertyToID("_AstcFastGradientWork");
        private const int k_FastGradientFallbackWords = 4;
        private const int k_FastGradientRouteWords = 6;
        private const int k_FastAdaptiveRouteWords = 12;
        private const int k_FastNaturalRouteWords = 15;
        private const int k_FastUiRouteWords = 18;
        private const uint k_FastGradientDispatchOffset = 12;
        private const uint k_FastAlphaAxisOffset = 24;
        private const uint k_FastAlphaQ6Offset = 36;
        private const uint k_FastNaturalOffset = 48;
        private const uint k_FastUiBinaryOffset = 60;
        private static readonly int s_FastGradientRoutes = Shader.PropertyToID("_FastGradientRoutes");
        private static readonly int s_FastGradientRoutesRead = Shader.PropertyToID("_FastGradientRoutesRead");
        private static readonly int s_FastGradientFallback = Shader.PropertyToID("_FastGradientFallback");
        private static readonly int s_FastGradientFallbackRead = Shader.PropertyToID("_FastGradientFallbackRead");
        private static readonly int s_FastAlphaAxisArgs = Shader.PropertyToID("_FastAlphaAxisArgs");
        private static readonly int s_FastAlphaAxisArgsRead = Shader.PropertyToID("_FastAlphaAxisArgsRead");
        private static readonly int s_EnableNaturalFast = Shader.PropertyToID("_AstcEnableNaturalFast");
        private static ComputeShader s_FastGradientShader;
        private static bool s_FastGradientLoadAttempted;
        private static int s_FastGradientSelect, s_FastGradientReset;
        private static int s_FastGradientEncode, s_FastGradientResolve;
        private static int s_FastGradientStripEncode, s_FastGradientStripResolve;
        private static int s_FastGradientIndirectSelect, s_FastGradientIndirectEncode, s_FastGradientIndirectResolve;
        private static int s_FastAdaptiveSelect, s_FastAlphaAxis, s_FastAlphaAxisResolve, s_FastAlphaQ6;
        private static int s_FastAlphaTextureSelect, s_FastAlphaTextureEncode, s_FastAlphaTextureStripEncode;
        private static int s_FastNaturalEncode, s_FastNaturalTextureEncode, s_FastNaturalStripEncode;
        private static int s_FastUiBinaryEncode = -1;

        private static bool CanUseFastGradient(ComputeShader shader, GraphicsFormat format,
            int width, int height, int sourceMip, uint mode)
        {
            var api = SystemInfo.graphicsDeviceType;
            if (Application.platform != RuntimePlatform.Android ||
                (api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3) ||
                shader == null || shader != s_SpecializedFourShaders[0] || mode != k_ModeLdrRgba ||
                format != GraphicsFormat.R8G8B8A8_SRGB || sourceMip != 0 ||
                width < 64 || height < 64 || ((width | height) & 3) != 0 ||
                (long)(width / 4) * (height / 4) > k_AlphaFourMaximumWorkBlocks)
                return false;

            if (!s_FastGradientLoadAttempted)
            {
                s_FastGradientLoadAttempted = true;
                if (IsLoadStoreSupported(GraphicsFormat.R32_UInt))
                    s_FastGradientShader = Resources.Load<ComputeShader>("AstcGpuEncoder_FastGradient4x4");
                var gradient = s_FastGradientShader;
                s_FastGradientSelect = FindSupportedHdrKernel(gradient, "ClassifyFastGradient");
                s_FastGradientReset = FindSupportedHdrKernel(gradient, "ResetFastGradientWork");
                s_FastGradientEncode = FindSupportedHdrKernel(gradient, "EncodeFastGradient");
                s_FastGradientStripEncode = FindSupportedHdrKernel(gradient, "EncodeFastGradientStrip");
                string suffix = api == GraphicsDeviceType.Vulkan ? "Srgb" : "";
                s_FastGradientResolve = FindSupportedHdrKernel(gradient, "ResolveFastGradient" + suffix);
                s_FastGradientStripResolve = FindSupportedHdrKernel(gradient, "ResolveFastGradientStrip" + suffix);
                s_FastGradientIndirectSelect = FindSupportedHdrKernel(gradient, "ClassifyFastGradientIndirect");
                s_FastGradientIndirectEncode = FindSupportedHdrKernel(gradient, "EncodeFastGradientIndirect");
                s_FastGradientIndirectResolve = FindSupportedHdrKernel(gradient, "ResolveFastGradientIndirectSrgb");
                if (s_FastGradientIndirectResolve < 0)
                    s_FastGradientIndirectResolve = FindSupportedHdrKernel(gradient, "ResolveFastGradientIndirect" + suffix);
                s_FastAdaptiveSelect = FindSupportedHdrKernel(gradient, "ClassifyFastGradientAdaptive");
                s_FastAlphaAxis = FindSupportedHdrKernel(gradient, "EncodeFastAlphaAxis");
                s_FastAlphaAxisResolve = FindSupportedHdrKernel(gradient, "ResolveFastAlphaAxis" + suffix);
                s_FastAlphaQ6 = FindSupportedHdrKernel(gradient, "EncodeFastAlphaQ6");
                s_FastAlphaTextureSelect = FindSupportedHdrKernel(gradient, "ClassifyFastAlphaTexture");
                s_FastAlphaTextureEncode = FindSupportedHdrKernel(gradient, "EncodeFastAlphaTexture" + suffix);
                s_FastAlphaTextureStripEncode = FindSupportedHdrKernel(gradient, "EncodeFastAlphaTextureStrip" + suffix);
                s_FastNaturalEncode = FindSupportedHdrKernel(gradient, "EncodeFastNatural");
                s_FastNaturalTextureEncode = FindSupportedHdrKernel(gradient, "EncodeFastNaturalTexture");
                s_FastNaturalStripEncode = FindSupportedHdrKernel(gradient, "EncodeFastNaturalStrip");
                s_FastUiBinaryEncode = FindSupportedHdrKernel(gradient, "EncodeFastUiBinary");
            }
            return s_FastGradientSelect >= 0 && s_FastGradientEncode >= 0 && s_FastGradientResolve >= 0;
        }

        private static HdrArguments RentOwnedFastGradientArguments(Texture source, TextureType type,
            BlockSize block, uint tier, bool alphaWeight)
        {
#if UNITY_2022_3_OR_NEWER
            if (tier == 0u && source is Texture2D && block == AstcEnumValues.Block4x4 &&
                type == TextureType.Default && !alphaWeight && source.graphicsFormat == GraphicsFormat.R8G8B8A8_SRGB &&
                SystemInfo.supportsIndirectArgumentsBuffer &&
                (SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3 || SystemInfo.supportsGraphicsFence) &&
                TryGetEncoderShader(0, false, 0u, out var shader, out _, useLdrFour: true, isSrgb: true) &&
                CanUseFastGradient(shader, source.graphicsFormat, source.width, source.height, 0, k_ModeLdrRgba) &&
                s_FastGradientIndirectSelect >= 0 && s_FastGradientIndirectEncode >= 0 && s_FastGradientIndirectResolve >= 0)
            {
                if (HasFastAlphaTextureRoute && s_FastAdaptiveSelect >= 0 &&
                    s_FastAlphaAxis >= 0 && s_FastAlphaQ6 >= 0)
                    return RentHdrArguments(k_FastGradientFallbackWords,
                        HasFastUiBinaryRoute ? k_FastUiRouteWords :
                        HasFastNaturalRoute ? k_FastNaturalRouteWords : k_FastAdaptiveRouteWords);
                return RentHdrArguments(k_FastGradientFallbackWords, k_FastGradientRouteWords);
            }
#endif
            return null;
        }

        private static bool HasFastAlphaTextureRoute =>
            s_FastAlphaTextureSelect >= 0 && s_FastAlphaTextureEncode >= 0 && s_FastAlphaTextureStripEncode >= 0;

        private static bool HasFastNaturalRoute =>
            s_FastNaturalEncode >= 0 && s_FastNaturalTextureEncode >= 0 && s_FastNaturalStripEncode >= 0;

        private static bool HasFastUiBinaryRoute =>
            HasFastNaturalRoute && s_FastUiBinaryEncode >= 0;

        private static RenderTextureDescriptor FastGradientIndirectWorkDescriptor(int columns, int rows)
        {
            return new RenderTextureDescriptor(columns, rows, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
        }

        private static void RecordFastGradientIndirect(CommandBuffer cmd, ComputeShader stock, int stockKernel,
            RenderTargetIdentifier source, RenderTargetIdentifier output, int width, int height, int columns, int rows,
            uint mode, AstcGpuTimestamp timestamp, HdrArguments arguments)
        {
            var shader = s_FastGradientShader;
            bool adaptive = arguments.SelectiveWork.count >= k_FastAdaptiveRouteWords && HasFastAlphaTextureRoute &&
                s_FastAdaptiveSelect >= 0 && s_FastAlphaAxis >= 0 && s_FastAlphaQ6 >= 0;
            bool natural = adaptive && arguments.SelectiveWork.count >= k_FastNaturalRouteWords && HasFastNaturalRoute;
            bool uiBinary = natural && arguments.SelectiveWork.count >= k_FastUiRouteWords && HasFastUiBinaryRoute;
            int select = adaptive ? s_FastAdaptiveSelect : s_FastGradientIndirectSelect;
            int encode = s_FastGradientIndirectEncode;
            int resolve = s_FastGradientIndirectResolve;
            var work = new RenderTargetIdentifier(s_FastGradientWork);
            cmd.GetTemporaryRT(s_FastGradientWork, FastGradientIndirectWorkDescriptor(columns, rows), FilterMode.Point);
            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, 0u);
            cmd.SetComputeIntParam(shader, s_PropSrcYOffset, 0);
            cmd.SetComputeTextureParam(shader, select, s_PropSourceTex, source);
            cmd.SetComputeBufferParam(shader, select, s_FastGradientRoutes, arguments.SelectiveWork);
            cmd.SetComputeBufferParam(shader, select, s_FastGradientFallback, arguments.Buffer);
            if (adaptive)
                cmd.SetComputeIntParam(shader, s_EnableNaturalFast, natural ? 1 : 0);
            timestamp?.RecordStart(cmd);
            cmd.DispatchCompute(shader, select, 1, 1, 1);

            bool mergeAxis = true;
            cmd.SetComputeTextureParam(shader, encode, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, encode, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, encode, s_FastGradientWork, work);
            if (mergeAxis)
                cmd.SetComputeBufferParam(shader, encode, s_FastGradientRoutesRead, arguments.SelectiveWork);
            cmd.SetComputeBufferParam(shader, encode, s_FastGradientFallback, arguments.Buffer);
            cmd.DispatchCompute(shader, encode, arguments.SelectiveWork, k_FastGradientDispatchOffset);

            if (adaptive)
            {
                if (!mergeAxis)
                {
                    int axis = s_FastAlphaAxis;
                    cmd.SetComputeTextureParam(shader, axis, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(shader, axis, s_PropDestTex, output);
                    cmd.SetComputeTextureParam(shader, axis, s_FastGradientWork, work);
                    cmd.SetComputeBufferParam(shader, axis, s_FastGradientFallback, arguments.Buffer);
                    cmd.DispatchCompute(shader, axis, arguments.SelectiveWork, k_FastAlphaAxisOffset);
                }

                int q6 = s_FastAlphaQ6;
                cmd.SetComputeTextureParam(shader, q6, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, q6, s_PropDestTex, output);
                cmd.SetComputeTextureParam(shader, q6, s_FastGradientWork, work);
                cmd.SetComputeBufferParam(shader, q6, s_FastGradientFallback, arguments.Buffer);
                cmd.DispatchCompute(shader, q6, arguments.SelectiveWork, k_FastAlphaQ6Offset);
            }
            if (natural)
            {
                cmd.SetComputeTextureParam(shader, s_FastNaturalEncode, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, s_FastNaturalEncode, s_PropDestTex, output);
                cmd.SetComputeTextureParam(shader, s_FastNaturalEncode, s_FastGradientWork, work);
                cmd.SetComputeBufferParam(shader, s_FastNaturalEncode, s_FastGradientFallback, arguments.Buffer);
                cmd.DispatchCompute(shader, s_FastNaturalEncode, arguments.SelectiveWork, k_FastNaturalOffset);
            }
            if (uiBinary)
            {
                cmd.SetComputeTextureParam(shader, s_FastUiBinaryEncode, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, s_FastUiBinaryEncode, s_PropDestTex, output);
                cmd.SetComputeTextureParam(shader, s_FastUiBinaryEncode, s_FastGradientWork, work);
                cmd.SetComputeBufferParam(shader, s_FastUiBinaryEncode, s_FastGradientFallback, arguments.Buffer);
                cmd.DispatchCompute(shader, s_FastUiBinaryEncode, arguments.SelectiveWork, k_FastUiBinaryOffset);
            }

            cmd.SetComputeTextureParam(shader, resolve, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, resolve, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, resolve, s_FastGradientWork, work);
            cmd.SetComputeBufferParam(shader, resolve, s_FastGradientFallbackRead, arguments.Buffer);
            cmd.DispatchCompute(shader, resolve, arguments.Buffer, 0);
            cmd.ReleaseTemporaryRT(s_FastGradientWork);
        }

        private static RenderTextureDescriptor FastGradientCounterDescriptor()
        {
            return new RenderTextureDescriptor(2, 1, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
        }

        private static void RecordFastGradientWhole(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int columns, int rows, uint mode,
            AstcGpuTimestamp timestamp)
        {
            var counter = new RenderTargetIdentifier(s_FastGradientCounter);
            cmd.GetTemporaryRT(s_FastGradientCounter, FastGradientCounterDescriptor(), FilterMode.Point);
            timestamp?.RecordStart(cmd);
            bool adaptive = HasFastAlphaTextureRoute;
            RecordFastGradient(cmd, s_FastGradientShader, adaptive ? s_FastAlphaTextureSelect : s_FastGradientSelect,
                s_FastGradientReset, s_FastGradientEncode, s_FastGradientResolve, source, output, counter, width,
                height, height, columns, rows, mode, 0, adaptive ? s_FastAlphaTextureEncode : -1);
            cmd.ReleaseTemporaryRT(s_FastGradientCounter);
        }

        private static void RecordFastGradient(CommandBuffer cmd, ComputeShader shader, int select, int reset,
            int encode, int resolve, RenderTargetIdentifier source, RenderTargetIdentifier output,
            RenderTargetIdentifier counter, int width, int height, int fullHeight, int columns, int rows, uint mode, int y,
            int alphaEncode)
        {
            bool natural = alphaEncode >= 0 && HasFastNaturalRoute;
            if (y == 0)
            {
                SetCommonUniforms(cmd, shader, width, fullHeight, 0, columns, fullHeight / 4, mode, true, false, 0u);
                if (alphaEncode >= 0)
                    cmd.SetComputeIntParam(shader, s_EnableNaturalFast, natural ? 1 : 0);
                cmd.SetComputeTextureParam(shader, select, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, select, s_GradientGateWrite, counter);
                cmd.DispatchCompute(shader, select, 1, 1, 1);
            }
            else
            {
                cmd.SetComputeTextureParam(shader, reset, s_GradientGateWrite, counter);
                cmd.DispatchCompute(shader, reset, 1, 1, 1);
            }

            var work = new RenderTargetIdentifier(s_FastGradientWork);
            cmd.GetTemporaryRT(s_FastGradientWork, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, 0u);
            cmd.SetComputeIntParam(shader, s_PropSrcYOffset, y);
            cmd.SetComputeTextureParam(shader, encode, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, encode, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, encode, s_GradientGateWrite, counter);
            cmd.SetComputeTextureParam(shader, encode, s_FastGradientWork, work);
            int groupsX = (columns + 7) / 8;
            int groupsY = (rows + 7) / 8;
            cmd.DispatchCompute(shader, encode, groupsX, groupsY, 1);

            cmd.SetComputeTextureParam(shader, resolve, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, resolve, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, resolve, s_GradientGateRead, counter);
            cmd.SetComputeTextureParam(shader, resolve, s_FastGradientWork, work);
            cmd.DispatchCompute(shader, resolve, groupsX, groupsY, 1);
            if (alphaEncode >= 0)
            {
                cmd.SetComputeTextureParam(shader, alphaEncode, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, alphaEncode, s_PropDestTex, output);
                cmd.SetComputeTextureParam(shader, alphaEncode, s_GradientGateRead, counter);
                cmd.DispatchCompute(shader, alphaEncode, groupsX, groupsY, 1);
            }
            if (natural)
            {
                int naturalEncode = height == fullHeight ? s_FastNaturalTextureEncode : s_FastNaturalStripEncode;
                cmd.SetComputeTextureParam(shader, naturalEncode, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, naturalEncode, s_PropDestTex, output);
                cmd.SetComputeTextureParam(shader, naturalEncode, s_GradientGateRead, counter);
                cmd.DispatchCompute(shader, naturalEncode, groupsX, groupsY, 1);
            }
            cmd.ReleaseTemporaryRT(s_FastGradientWork);
        }
    }
}

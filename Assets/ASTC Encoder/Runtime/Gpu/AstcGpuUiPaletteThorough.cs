using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_UiPaletteQueueHeader = 5;
        private const int k_UiPaletteIndirectWords = 3;
        private const int k_AlphaThoroughUiRouteWords = k_AlphaRouteWords + k_UiPaletteIndirectWords;
        private const uint k_AlphaThoroughUiDispatchOffset = k_AlphaRouteWords * sizeof(uint);
        private static readonly int s_UiPaletteQueue = Shader.PropertyToID("_UiQueue");
        private static readonly int s_UiPaletteQueueRead = Shader.PropertyToID("_UiQueueRead");
        private static readonly int s_UiPaletteDispatch = Shader.PropertyToID("_UiDispatch");
        private static readonly int s_UiPaletteProducerDispatch = Shader.PropertyToID("_UiProducerDispatch");
        private static ComputeShader s_UiPaletteShader;
        private static int s_UiPaletteSelect, s_UiPaletteSelectIndirect, s_UiPaletteResolve, s_UiPaletteEncode, s_UiPaletteFinish;
        private static bool s_UiPaletteLoadAttempted;

        private static bool CanUseUiPaletteThorough(Texture source, TextureType type, BlockSize block, uint tier, bool alphaWeight)
        {
#if UNITY_2022_3_OR_NEWER
            if (!IsVulkanOrGles3Device)
                return false;
            var api = SystemInfo.graphicsDeviceType;
            if (!(source is Texture2D) || source.width != 1024 || source.height != 1024 ||
                source.graphicsFormat != GraphicsFormat.R8G8B8A8_SRGB || tier != 2u ||
                (api == GraphicsDeviceType.Vulkan && !SystemInfo.supportsGraphicsFence) ||
                !SystemInfo.supportsIndirectArgumentsBuffer ||
                !CanUseAlphaFour(source.graphicsFormat, source.width, source.height, 0, type, alphaWeight,
                    block, tier, k_ModeLdrRgba, true, out bool joint) || !joint ||
                !SupportsAlphaEndpointFour(source.graphicsFormat, type, alphaWeight, block, tier,
                    k_ModeLdrRgba, source.width, source.height))
                return false;

            if (!s_UiPaletteLoadAttempted)
            {
                s_UiPaletteLoadAttempted = true;
                var shader = Resources.Load<ComputeShader>("AstcGpuUiPaletteThorough");
                s_UiPaletteSelect = FindSupportedHdrKernel(s_AlphaFourShader, "SelectAlphaUiPalette");
                s_UiPaletteSelectIndirect = api == GraphicsDeviceType.OpenGLES3
                    ? FindSupportedHdrKernel(s_AlphaFourShader, "SelectAlphaUiPaletteIndirect") : -1;
                s_UiPaletteResolve = FindSupportedHdrKernel(s_AlphaFourShader, "ResolveAlphaUiPaletteFull");
                s_UiPaletteEncode = FindSupportedHdrKernel(shader, "EncodePaletteProducer");
                s_UiPaletteFinish = FindSupportedHdrKernel(shader, "FinishRectangle");
                if (s_UiPaletteSelect >= 0 && s_UiPaletteResolve >= 0 &&
                    s_UiPaletteEncode >= 0 && s_UiPaletteFinish >= 0)
                    s_UiPaletteShader = shader;
            }
            return s_UiPaletteShader != null;
#else
            return false;
#endif
        }

        private static bool EnsureUiPaletteThoroughIndirectLoaded(GraphicsFormat format, int width, int height,
            uint tier, bool joint, bool refineEndpoint)
        {
#if UNITY_2022_3_OR_NEWER
            var api = SystemInfo.graphicsDeviceType;
            if (api != GraphicsDeviceType.OpenGLES3 || !SystemInfo.supportsIndirectArgumentsBuffer ||
                width != 1024 || height != 1024 || format != GraphicsFormat.R8G8B8A8_SRGB ||
                tier != 2u || !joint || !refineEndpoint)
                return false;

            if (!s_UiPaletteLoadAttempted)
            {
                s_UiPaletteLoadAttempted = true;
                var shader = Resources.Load<ComputeShader>("AstcGpuUiPaletteThorough");
                s_UiPaletteSelect = FindSupportedHdrKernel(s_AlphaFourShader, "SelectAlphaUiPalette");
                s_UiPaletteSelectIndirect = FindSupportedHdrKernel(s_AlphaFourShader, "SelectAlphaUiPaletteIndirect");
                s_UiPaletteResolve = FindSupportedHdrKernel(s_AlphaFourShader, "ResolveAlphaUiPaletteFull");
                s_UiPaletteEncode = FindSupportedHdrKernel(shader, "EncodePaletteProducer");
                s_UiPaletteFinish = FindSupportedHdrKernel(shader, "FinishRectangle");
                if (s_UiPaletteSelect >= 0 && s_UiPaletteResolve >= 0 &&
                    s_UiPaletteEncode >= 0 && s_UiPaletteFinish >= 0)
                    s_UiPaletteShader = shader;
            }
            return s_UiPaletteShader != null && s_UiPaletteSelectIndirect >= 0;
#else
            return false;
#endif
        }

        private static HdrArguments RentOwnedUiPaletteArguments(Texture source, TextureType type, BlockSize block,
            uint tier, bool alphaWeight, HdrArguments reserved = null, bool allowAlphaIndirect = true)
        {
            if (!CanUseUiPaletteThorough(source, type, block, tier, alphaWeight))
                return null;
            int blocks = (source.width / 4) * (source.height / 4);
            int queueWords = k_UiPaletteQueueHeader + blocks;
            bool natural = CanUseNaturalThorough(source.width, source.height, tier);
            int dualWords = natural ? k_NaturalQueueHeaderWords + 2 * blocks : 0;
            int fallbackWords = natural ? k_NaturalQueueHeaderWords + blocks : 0;
            bool indirect = allowAlphaIndirect && SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3 &&
                GetAlphaThoroughIndirectKernels() != null;
            if (indirect && s_UiPaletteSelectIndirect < 0)
                return null;
            if (reserved != null)
            {
                return !reserved.Weathered && reserved.UiPalette &&
                    reserved.AlphaThoroughIndirect == indirect && HasCapacity(reserved.UiPaletteQueue, queueWords) &&
                    HasCapacity(reserved.SelectiveWork, dualWords) && HasCapacity(reserved.FastRoute, fallbackWords)
                    ? reserved : null;
            }
            return RentHdrArguments(natural ? k_NaturalProfileWords : 1, dualWords, fallbackWords,
                alphaThoroughWords: indirect ? k_AlphaCompactHeaderWords + blocks : 0, uiPaletteWords: queueWords);
        }

        private static void BindUiPaletteSelector(CommandBuffer cmd, ComputeShader shader, int kernel, HdrArguments arguments)
        {
            cmd.SetComputeBufferParam(shader, kernel, s_UiPaletteQueue, arguments.UiPaletteQueue);
            cmd.SetComputeBufferParam(shader, kernel, s_UiPaletteDispatch, arguments.UiPaletteDispatch);
            if (!arguments.AlphaThoroughIndirect)
                cmd.SetComputeBufferParam(shader, kernel, s_UiPaletteProducerDispatch, arguments.UiPaletteProducerDispatch);
        }

        private static void RecordUiPaletteThorough(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, RenderTargetIdentifier counter, int width, int height,
            int columns, int rows, uint mode, HdrArguments arguments)
        {
            var shader = s_UiPaletteShader;
            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, 2u);
            cmd.SetComputeTextureParam(shader, s_UiPaletteEncode, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, s_UiPaletteEncode, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, s_UiPaletteEncode, s_AlphaFourCounterInput, counter);
            cmd.SetComputeBufferParam(shader, s_UiPaletteEncode, s_UiPaletteQueue, arguments.UiPaletteQueue);
            cmd.SetComputeBufferParam(shader, s_UiPaletteEncode, s_UiPaletteDispatch, arguments.UiPaletteDispatch);
            var grid = arguments.AlphaThoroughIndirect ? arguments.AlphaThoroughRoutes : arguments.UiPaletteProducerDispatch;
            cmd.DispatchCompute(shader, s_UiPaletteEncode, grid,
                arguments.AlphaThoroughIndirect ? k_AlphaThoroughUiDispatchOffset : 0u);
            cmd.SetComputeTextureParam(shader, s_UiPaletteFinish, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, s_UiPaletteFinish, s_PropDestTex, output);
            cmd.SetComputeBufferParam(shader, s_UiPaletteFinish, s_UiPaletteQueueRead, arguments.UiPaletteQueue);
            cmd.DispatchCompute(shader, s_UiPaletteFinish, arguments.UiPaletteDispatch, 0);
        }

        private static void ReleaseUiPaletteThorough()
        {
            s_UiPaletteShader = null;
            s_UiPaletteSelect = -1;
            s_UiPaletteSelectIndirect = -1;
            s_UiPaletteResolve = -1;
            s_UiPaletteEncode = -1;
            s_UiPaletteFinish = -1;
            s_UiPaletteLoadAttempted = false;
        }
    }
}

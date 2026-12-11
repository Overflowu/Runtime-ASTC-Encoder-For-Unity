using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_GeneratedBaseRoute = Shader.PropertyToID("_GeneratedBaseRoute");
        private static readonly int s_GeneratedDispatch = Shader.PropertyToID("_GeneratedDispatch");
        private static ComputeShader s_GeneratedRouteShader, s_GeneratedFourTrialsShader;
        private static int s_PrepareGeneratedTrialRoutes, s_EncodeGeneratedFourTrials;
        private static bool s_GeneratedFourTrialsLoadAttempted, s_GeneratedFourTrialsSupported;

        private static void ReleaseGeneratedFourTrials()
        {
            s_GeneratedFourTrialsLoadAttempted = s_GeneratedFourTrialsSupported = false;
            s_GeneratedRouteShader = s_GeneratedFourTrialsShader = null;
        }

        private static bool CanUseGeneratedFourTrials(Texture source, int mipCount, AstcGlesMipTailTransfer tail,
            HdrArguments arguments, uint tier, uint mode, TextureType type, BlockSize block, bool alphaWeight)
        {
            if (Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                SystemInfo.deviceModel != "Xiaomi 23127PN0CC" ||
                SystemInfo.graphicsDeviceVersion != "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)" ||
                source is not Texture2D || source.width != 1024 || source.height != 1024 ||
                source.graphicsFormat != GraphicsFormat.R8G8B8A8_SRGB ||
                type != TextureType.Default || alphaWeight || tier != 2u || mode != k_ModeLdrRgba ||
                block != AstcEnumValues.Block4x4 || mipCount != 11 || tail == null ||
                arguments?.AlphaThoroughIndirect != true || !HasCapacity(arguments.AlphaThoroughRoutes, k_AlphaRouteWords) ||
                GetAlphaThoroughIndirectKernels() == null ||
                !IsLoadStoreSupported(GraphicsFormat.R16G16B16A16_SFloat))
                return false;

            if (!s_GeneratedFourTrialsLoadAttempted)
            {
                s_GeneratedFourTrialsLoadAttempted = true;
                s_GeneratedRouteShader = Resources.Load<ComputeShader>("AstcLdr4GeneratedTrialRoutes");
                s_GeneratedFourTrialsShader = Resources.Load<ComputeShader>("AstcLdr4GeneratedFourTrials");
                s_PrepareGeneratedTrialRoutes = FindSupportedHdrKernel(s_GeneratedRouteShader, "PrepareGeneratedTrialRoutes");
                s_EncodeGeneratedFourTrials = FindSupportedHdrKernel(s_GeneratedFourTrialsShader, "EncodeFourGenerated");
                s_GeneratedFourTrialsSupported = s_PrepareGeneratedTrialRoutes >= 0 && s_EncodeGeneratedFourTrials >= 0;
            }
            return s_GeneratedFourTrialsSupported;
        }

        private static void RecordGeneratedRoutePreparation(CommandBuffer cmd, ComputeBuffer arguments,
            RenderTargetIdentifier counter)
        {
            // Base indirect dispatches and endpoint correction have already consumed the route buffer.
            cmd.SetComputeTextureParam(s_GeneratedRouteShader, s_PrepareGeneratedTrialRoutes, s_GeneratedBaseRoute, counter);
            cmd.SetComputeBufferParam(s_GeneratedRouteShader, s_PrepareGeneratedTrialRoutes, s_GeneratedDispatch, arguments);
            cmd.DispatchCompute(s_GeneratedRouteShader, s_PrepareGeneratedTrialRoutes, 1, 1, 1);
        }

        private static void RecordGeneratedFourTrials(CommandBuffer cmd, ComputeShader stock, int stockKernel,
            RenderTargetIdentifier source, RenderTargetIdentifier output, ComputeBuffer route, int mip,
            int width, int height, int columns, int rows, uint mode)
        {
            uint offset = 24u * (uint)(mip - 1);
            BindGeneratedTrialInput(stock, stockKernel);
            cmd.DispatchCompute(stock, stockKernel, route, offset);
            BindGeneratedTrialInput(s_GeneratedFourTrialsShader, s_EncodeGeneratedFourTrials);
            cmd.DispatchCompute(s_GeneratedFourTrialsShader, s_EncodeGeneratedFourTrials, route, offset + 12u);

            void BindGeneratedTrialInput(ComputeShader shader, int kernel)
            {
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, output);
                SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, 2u);
            }
        }
    }
}

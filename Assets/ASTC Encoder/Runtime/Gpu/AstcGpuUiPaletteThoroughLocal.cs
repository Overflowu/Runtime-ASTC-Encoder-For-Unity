using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_UiPaletteLocalSelector, s_UiPaletteLocalFit;
        private static int s_UiPaletteLocalSelect, s_UiPaletteLocalResolve, s_UiPaletteLocalProduce, s_UiPaletteLocalFinish;
        private static int s_UiPaletteLocalMedResolve, s_UiPaletteLocalMedFinish;
        private static bool s_UiPaletteLocalMediumSupported;
        private static bool s_UiPaletteLocalAttempted, s_UiPaletteLocalSupported;
        private static readonly int s_UiPaletteDispatchColumns = Shader.PropertyToID("_UiPaletteDispatchColumns");

        private static void ReleaseUiPaletteLocal()
        {
            s_UiPaletteLocalSelector = s_UiPaletteLocalFit = null;
            s_UiPaletteLocalAttempted = s_UiPaletteLocalSupported = false;
            s_UiPaletteLocalMediumSupported = false;
        }

        private static bool EnsureUiPaletteLocalLoaded(uint tier)
        {
            if (!s_UiPaletteLocalAttempted)
            {
                s_UiPaletteLocalAttempted = true;
                var api = SystemInfo.graphicsDeviceType;
                string driver = SystemInfo.graphicsDeviceVersion;
                bool verifiedDriver = api == GraphicsDeviceType.Vulkan
                    ? driver == "Vulkan 1.1.0 [512.762.30]"
                    : api == GraphicsDeviceType.OpenGLES3 && driver == "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)";
                if (SystemInfo.deviceModel != "Xiaomi 23127PN0CC" || !verifiedDriver)
                    return false;
                s_UiPaletteLocalSelector = Resources.Load<ComputeShader>("AstcGpuUiPaletteSelectLocal");
                s_UiPaletteLocalFit = Resources.Load<ComputeShader>("AstcGpuUiPaletteThoroughLocal");
                s_UiPaletteLocalSelect = FindSupportedHdrKernel(s_UiPaletteLocalSelector, "SelectAlphaUiPaletteLocal");
                s_UiPaletteLocalResolve = FindSupportedHdrKernel(s_AlphaFourShader, "ResolveAlphaUiPaletteFull");
                s_UiPaletteLocalProduce = FindSupportedHdrKernel(s_UiPaletteLocalFit, "EncodePaletteLocal");
                s_UiPaletteLocalFinish = FindSupportedHdrKernel(s_UiPaletteLocalFit, "FinishPaletteLocal");
                bool sharedReady = s_UiPaletteLocalSelect >= 0 && s_UiPaletteLocalProduce >= 0;
                s_UiPaletteLocalSupported = sharedReady && s_UiPaletteLocalResolve >= 0 && s_UiPaletteLocalFinish >= 0;
                if (api == GraphicsDeviceType.Vulkan)
                {
                    s_UiPaletteLocalMedResolve = FindSupportedHdrKernel(s_AlphaFourShader, "ResolveAlphaUiPaletteMed");
                    s_UiPaletteLocalMedFinish = FindSupportedHdrKernel(s_UiPaletteLocalFit, "FinishPaletteLocalMed");
                    s_UiPaletteLocalMediumSupported = sharedReady && s_UiPaletteLocalMedResolve >= 0 &&
                        s_UiPaletteLocalMedFinish >= 0;
                }
            }
            return tier == 1u ? s_UiPaletteLocalMediumSupported : s_UiPaletteLocalSupported;
        }

        private static void RecordUiPaletteLocal(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, RenderTargetIdentifier counter, RenderTargetIdentifier work,
            int width, int height, int columns, int rows, uint mode, uint tier)
        {
            var shader = s_UiPaletteLocalFit;
            int producer = s_UiPaletteLocalProduce;
            int finish = tier == 1u ? s_UiPaletteLocalMedFinish : s_UiPaletteLocalFinish;
            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, tier);
            cmd.SetComputeTextureParam(shader, producer, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, producer, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, producer, s_AlphaFourCounter, counter);
            cmd.SetComputeTextureParam(shader, producer, s_AlphaFourWork, work);
            cmd.DispatchCompute(shader, producer, groupsX, groupsY, 1);

            cmd.SetComputeIntParam(shader, s_UiPaletteDispatchColumns, groupsX);
            cmd.SetComputeTextureParam(shader, finish, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, finish, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, finish, s_AlphaFourCounterInput, counter);
            cmd.SetComputeTextureParam(shader, finish, s_AlphaFourWorkInput, work);
            cmd.DispatchCompute(shader, finish, groupsX, groupsY, 1);
        }

    }
}

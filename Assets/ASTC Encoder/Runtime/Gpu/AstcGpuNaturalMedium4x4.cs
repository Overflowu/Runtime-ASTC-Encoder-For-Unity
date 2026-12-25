using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_EnableNaturalMedium = Shader.PropertyToID("_AstcEnableNaturalMedium");
        private static ComputeShader s_NaturalMediumShader;
        private static bool s_NaturalMediumLoadAttempted;
        private static int s_NaturalMediumEncode, s_NaturalMediumResolve;
        private static int s_NaturalMediumStripEncode, s_NaturalMediumStripResolve;

        private static bool CanUseNaturalMedium(uint tier)
        {
            if (tier != 1u || !IsVulkanOrGles3Device)
                return false;
            if (!s_NaturalMediumLoadAttempted)
            {
                s_NaturalMediumLoadAttempted = true;
                var shader = Resources.Load<ComputeShader>("AstcGpuEncoder_Natural4x4");
                s_NaturalMediumShader = shader;
                s_NaturalMediumEncode = FindSupportedHdrKernel(shader, "EncodeNaturalMedium");
                s_NaturalMediumResolve = FindSupportedHdrKernel(shader, "ResolveNaturalMedium");
                s_NaturalMediumStripEncode = FindSupportedHdrKernel(shader, "EncodeNaturalMediumStrip");
                s_NaturalMediumStripResolve = FindSupportedHdrKernel(shader, "ResolveNaturalMediumStrip");
            }
            return s_NaturalMediumEncode >= 0 && s_NaturalMediumResolve >= 0;
        }

        private static void RecordNaturalMedium(CommandBuffer cmd, ComputeShader shader, int encode, int resolve,
            RenderTargetIdentifier source,
            RenderTargetIdentifier output, RenderTargetIdentifier counter, RenderTargetIdentifier work,
            int width, int height, int columns, int rows, uint mode, int stripY = -1, ComputeBuffer indirectRoutes = null)
        {
            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, 1u);
            if (stripY >= 0)
                cmd.SetComputeIntParam(shader, s_PropSrcYOffset, stripY);

            cmd.SetComputeTextureParam(shader, encode, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, encode, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, encode, s_AlphaFourCounter, counter);
            cmd.SetComputeTextureParam(shader, encode, s_AlphaFourWork, work);
            if (indirectRoutes == null)
                cmd.DispatchCompute(shader, encode, (columns + 7) / 8, (rows + 7) / 8, 1);
            else
                cmd.DispatchCompute(shader, encode, indirectRoutes, k_AlphaNaturalEncodeDispatch);
            cmd.SetComputeTextureParam(shader, resolve, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, resolve, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, resolve, s_AlphaFourCounterInput, counter);
            cmd.SetComputeTextureParam(shader, resolve, s_AlphaFourWorkInput, work);
            if (indirectRoutes == null)
                cmd.DispatchCompute(shader, resolve, (columns * rows + 63) / 64, 1, 1);
            else
                cmd.DispatchCompute(shader, resolve, indirectRoutes, k_AlphaNaturalResolveDispatch);
        }

        private static void ReleaseNaturalMedium()
        {
            s_NaturalMediumShader = null;
            s_NaturalMediumEncode = -1;
            s_NaturalMediumResolve = -1;
            s_NaturalMediumStripEncode = -1;
            s_NaturalMediumStripResolve = -1;
            s_NaturalMediumLoadAttempted = false;
        }
    }
}

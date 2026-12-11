using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_AlphaEndpointBlocks = Shader.PropertyToID("_AstcAlphaEndpointBlocks");
        private static ComputeShader s_AlphaEndpointShader;
        private static bool s_AlphaEndpointLoadAttempted;
        private static int s_AlphaEndpointFull, s_AlphaEndpointRouted;

        private static bool SupportsAlphaEndpointFour(GraphicsFormat format, TextureType type, bool alphaWeight,
            BlockSize block, uint tier, uint mode, int width, int height)
        {
            if (block != AstcEnumValues.Block4x4 || tier != 2u || mode != k_ModeLdrRgba ||
                type != TextureType.Default || alphaWeight || width < 4 || height < 4 ||
                format != GraphicsFormat.R8G8B8A8_SRGB || Application.platform != RuntimePlatform.Android)
                return false;

            var api = SystemInfo.graphicsDeviceType;
            if (api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3)
                return false;
            if (!s_AlphaEndpointLoadAttempted)
            {
                s_AlphaEndpointLoadAttempted = true;
                var shader = Resources.Load<ComputeShader>("AstcGpuEncoder_AlphaEndpoint4x4");
                s_AlphaEndpointFull = FindSupportedHdrKernel(shader, "RelabelAlphaRanks");
                s_AlphaEndpointRouted = FindSupportedHdrKernel(shader, "RelabelAlphaRanksRouted");
                if (s_AlphaEndpointFull >= 0 && s_AlphaEndpointRouted >= 0)
                    s_AlphaEndpointShader = shader;
            }
            return s_AlphaEndpointShader != null;
        }

        private static void RecordAlphaEndpointFour(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier incumbent, RenderTargetIdentifier output, int width, int height, int mip,
            int columns, int rows, int sourceY = 0, RenderTargetIdentifier? counter = null)
        {
            int kernel = counter.HasValue ? s_AlphaEndpointRouted : s_AlphaEndpointFull;
            RecordAlphaEndpointFour(cmd, s_AlphaEndpointShader, kernel, source, incumbent, output, width,
                height, mip, columns, rows, sourceY, counter);
        }

        private static void RecordAlphaEndpointFour(CommandBuffer cmd, ComputeShader shader, int kernel,
            RenderTargetIdentifier source, RenderTargetIdentifier incumbent, RenderTargetIdentifier output,
            int width, int height, int mip, int columns, int rows, int sourceY, RenderTargetIdentifier? counter)
        {
            cmd.SetComputeIntParam(shader, s_PropSrcWidth, width);
            cmd.SetComputeIntParam(shader, s_PropSrcHeight, height);
            cmd.SetComputeIntParam(shader, s_PropMipLevel, mip);
            cmd.SetComputeIntParam(shader, s_PropSrcYOffset, sourceY);
            cmd.SetComputeIntParam(shader, s_PropBlockCountX, columns);
            cmd.SetComputeIntParam(shader, s_PropBlockCountY, rows);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, kernel, s_PropSrcBlockTex, incumbent);
            cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, output);
            if (counter.HasValue)
                cmd.SetComputeTextureParam(shader, kernel, s_AlphaFourCounterInput, counter.Value);
            cmd.DispatchCompute(shader, kernel, (columns + 7) / 8, (rows + 7) / 8, 1);
        }

        private static RenderTexture RefineAlphaEndpointFour(Texture source, RenderTexture incumbent,
            int width, int height, int sourceMip)
        {
            var output = RenderTexture.GetTemporary(incumbent.descriptor);
            try
            {
                if (!output.Create())
                    throw new InvalidOperationException("Could not create the ASTC alpha endpoint target.");

                using var cmd = new CommandBuffer { name = "ASTC 4x4 alpha endpoint refinement" };
                RecordAlphaEndpointFour(cmd, source, incumbent, output, width, height, sourceMip,
                    incumbent.width, incumbent.height);
                Graphics.ExecuteCommandBuffer(cmd);
            }
            catch
            {
                RenderTexture.ReleaseTemporary(output);
                throw;
            }

            RenderTexture.ReleaseTemporary(incumbent);
            return output;
        }
    }
}

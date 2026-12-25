using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_HdrFastQueueHeaderWords = 4;
        private const int k_HdrFastQueueMinimumBlocks = 256;
        private static readonly int s_HdrFastQueueOutput = Shader.PropertyToID("_HdrFastQueue");
        private static readonly int s_HdrFastQueueInput = Shader.PropertyToID("_HdrFastWorkItems");
        private static ComputeShader s_HdrFastQueueShader;
        private static int s_HdrFastQueueReset, s_HdrFastQueuePrimary, s_HdrFastQueueApply;
        private static bool s_HdrFastQueueLoadAttempted;

        private static HdrArguments RentHdrFastQueue(Texture source, BlockSize block)
        {
            var api = SystemInfo.graphicsDeviceType;
            if ((api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3) ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat ||
                block != AstcEnumValues.Block4x4 || ((source.width | source.height) & 3) != 0)
                return null;

            long blocks = (long)(source.width / 4) * (source.height / 4);
            if (blocks < k_HdrFastQueueMinimumBlocks || blocks > k_HdrBrightTailMaximumBlocks)
                return null;

            if (!EnsureHdrFastQueueLoaded())
                return null;

            int words = k_HdrFastQueueHeaderWords + (int)blocks;
            if (EnsureHdrFastLightmapLoaded())
            {
                if (IsHdrFastPhasesExtent(source.width, source.height) && EnsureHdrFastPhasesLoaded())
                {
                    var phases = RentHdrArguments(words, words, k_HdrFastPhasesRouteWords, words);
                    if (phases != null)
                        return phases;
                }
                var routed = RentHdrArguments(words, words, k_LightmapArgumentsWords);
                if (routed != null)
                    return routed;
            }

            // GLES keeps the two-pass texture fallback if classified indirect dispatch is unavailable.
            return api == GraphicsDeviceType.Vulkan ? RentHdrArguments(words) : null;
        }

        private static bool EnsureHdrFastQueueLoaded()
        {
            if (!s_HdrFastQueueLoadAttempted)
            {
                s_HdrFastQueueLoadAttempted = true;
                s_HdrFastQueueShader = Resources.Load<ComputeShader>("AstcHdr4FastQueue");
                s_HdrFastQueueReset = FindSupportedHdrKernel(s_HdrFastQueueShader, "ResetHdrFastQueue");
                s_HdrFastQueuePrimary = FindSupportedHdrKernel(s_HdrFastQueueShader, "EncodeHdrFastQueue");
                s_HdrFastQueueApply = FindSupportedHdrKernel(s_HdrFastQueueShader, "ApplyHdrFastDual");
            }

            return s_HdrFastQueueReset >= 0 && s_HdrFastQueuePrimary >= 0 && s_HdrFastQueueApply >= 0;
        }

        private static void RecordHdrFastQueue(CommandBuffer cmd, RenderTargetIdentifier source, RenderTargetIdentifier output,
            int width, int height, int sourceMip, int columns, int rows, uint mode, AstcGpuTimestamp timestamp, ComputeBuffer arguments)
        {
            var shader = s_HdrFastQueueShader;
            cmd.SetComputeBufferParam(shader, s_HdrFastQueueReset, s_HdrFastQueueOutput, arguments);
            timestamp?.RecordStart(cmd);
            cmd.DispatchCompute(shader, s_HdrFastQueueReset, 1, 1, 1);
            RecordHdrFastQueuePasses(cmd, source, output, width, height, sourceMip, columns, rows, mode, arguments);
        }

        private static void RecordHdrFastQueuePasses(CommandBuffer cmd, RenderTargetIdentifier source, RenderTargetIdentifier output,
            int width, int height, int sourceMip, int columns, int rows, uint mode, ComputeBuffer arguments)
        {
            var shader = s_HdrFastQueueShader;
            BindHdrFourPass(cmd, shader, s_HdrFastQueuePrimary, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(shader, s_HdrFastQueuePrimary, s_HdrFastQueueOutput, arguments);
            cmd.DispatchCompute(shader, s_HdrFastQueuePrimary, (columns + 7) / 8, (rows + 7) / 8, 1);
            BindHdrFourPass(cmd, shader, s_HdrFastQueueApply, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(shader, s_HdrFastQueueApply, s_HdrFastQueueInput, arguments);
            cmd.DispatchCompute(shader, s_HdrFastQueueApply, arguments, 0);
        }

        private static void ReleaseHdrFastQueue()
        {
            s_HdrFastQueueShader = null;
            s_HdrFastQueueReset = -1;
            s_HdrFastQueuePrimary = -1;
            s_HdrFastQueueApply = -1;
            s_HdrFastQueueLoadAttempted = false;
        }
    }
}

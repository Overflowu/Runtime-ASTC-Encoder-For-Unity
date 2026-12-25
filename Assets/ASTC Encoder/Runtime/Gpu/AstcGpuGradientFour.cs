using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_GradientGate = Shader.PropertyToID("_AstcGradientGate");
        private static readonly int s_GradientGateWrite = Shader.PropertyToID("_GradientGateWrite");
        private static readonly int s_GradientGateRead = Shader.PropertyToID("_GradientGateRead");
        private static readonly int s_GradientBlocks = Shader.PropertyToID("_GradientLeanBlocks");
        private static ComputeShader s_GradientGateShader, s_GradientLeanShader;
        private static bool s_GradientLoadAttempted;
        private static int s_GradientReset = -1, s_GradientClassify = -1, s_GradientEncode = -1;
        private static int s_GradientMedium = -1, s_GradientThorough = -1;

        private static bool CanUseGradientFour(ComputeShader shader, GraphicsFormat format, int width,
            int height, int sourceMip, uint tier)
        {
            if (Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                shader == null || shader != s_SpecializedFourShaders[0] ||
                (tier != 1u && tier != 2u) || sourceMip != 0 ||
                width < 64 || height < 64 || ((width | height) & 3) != 0 ||
                (long)(width / 4) * (height / 4) > 262144 ||
                format != GraphicsFormat.R8G8B8A8_SRGB)
                return false;

            if (!s_GradientLoadAttempted)
            {
                s_GradientLoadAttempted = true;
                if (IsLoadStoreSupported(GraphicsFormat.R32_UInt))
                {
                    s_GradientGateShader = Resources.Load<ComputeShader>("AstcLdr4GradientGate");
                    s_GradientLeanShader = Resources.Load<ComputeShader>("AstcLdr4GradientLean");
                    s_GradientReset = FindSupportedHdrKernel(s_GradientGateShader, "ResetGradientGate");
                    s_GradientClassify = FindSupportedHdrKernel(s_GradientGateShader, "ClassifyGradientGate");
                    s_GradientEncode = FindSupportedHdrKernel(s_GradientLeanShader, "EncodeLeanGradient");
                    s_GradientMedium = FindSupportedHdrKernel(shader, "EncodeMedGradient");
                    s_GradientThorough = FindSupportedHdrKernel(shader, "EncodeFullGradient");
                }
            }

            return s_GradientReset >= 0 && s_GradientClassify >= 0 && s_GradientEncode >= 0 &&
                (tier == 1u ? s_GradientMedium >= 0 : s_GradientThorough >= 0);
        }

        private static bool TryRecordGradientFour(CommandBuffer cmd, ComputeShader shader, int stockKernel,
            RenderTargetIdentifier source, GraphicsFormat format, RenderTargetIdentifier output,
            int width, int height, int sourceMip, int columns, int rows, uint mode, uint tier,
            AstcGpuTimestamp timestamp = null, HdrArguments arguments = null)
        {
            if (tier == 0u && CanUseFastGradient(shader, format, width, height, sourceMip, mode))
            {
                if (arguments?.SelectiveWork != null && arguments.SelectiveWork.count >= k_FastGradientRouteWords &&
                    arguments.Buffer != null && arguments.Buffer.count >= k_FastGradientFallbackWords &&
                    s_FastGradientIndirectSelect >= 0 && s_FastGradientIndirectEncode >= 0 && s_FastGradientIndirectResolve >= 0)
                    RecordFastGradientIndirect(cmd, shader, stockKernel, source, output, width, height,
                        columns, rows, mode, timestamp, arguments);
                else
                    RecordFastGradientWhole(cmd, source, output, width, height, columns, rows, mode, timestamp);
                return true;
            }
            if (!CanUseGradientFour(shader, format, width, height, sourceMip, tier))
                return false;
            RecordGradientFour(cmd, shader, source, output, width, height, columns, rows, mode, tier, timestamp);
            return true;
        }

        private static bool TryDispatchGradientFour(ComputeShader shader, Texture source, RenderTexture output,
            int width, int height, int sourceMip, int columns, int rows, uint mode, uint tier)
        {
            if (tier == 0u && CanUseFastGradient(shader, source.graphicsFormat, width, height, sourceMip, mode))
            {
                using var gradient = new CommandBuffer { name = "ASTC 4x4 Fast gradient" };
                RecordFastGradientWhole(gradient, source, output, width, height, columns, rows, mode, null);
                Graphics.ExecuteCommandBuffer(gradient);
                return true;
            }
            if (!CanUseGradientFour(shader, source.graphicsFormat, width, height, sourceMip, tier))
                return false;
            using var cmd = new CommandBuffer { name = "ASTC 4x4 gradient" };
            RecordGradientFour(cmd, shader, source, output, width, height, columns, rows, mode, tier);
            Graphics.ExecuteCommandBuffer(cmd);
            return true;
        }

        private static void RecordGradientFour(CommandBuffer cmd, ComputeShader shader,
            RenderTargetIdentifier source, RenderTargetIdentifier output, int width, int height,
            int columns, int rows, uint mode, uint tier, AstcGpuTimestamp timestamp = null)
        {
            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            var gate = new RenderTargetIdentifier(s_GradientGate);
            var blocks = new RenderTargetIdentifier(s_GradientBlocks);
            var descriptor = new RenderTextureDescriptor(1, 1, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
            cmd.GetTemporaryRT(s_GradientGate, descriptor, FilterMode.Point);
            cmd.GetTemporaryRT(s_GradientBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);

            var gateShader = s_GradientGateShader;
            cmd.SetComputeTextureParam(gateShader, s_GradientReset, s_GradientGateWrite, gate);
            timestamp?.RecordStart(cmd);
            cmd.DispatchCompute(gateShader, s_GradientReset, 1, 1, 1);
            cmd.SetComputeIntParam(gateShader, s_PropBlockCountX, columns);
            cmd.SetComputeIntParam(gateShader, s_PropBlockCountY, rows);
            cmd.SetComputeIntParam(gateShader, s_PropMipLevel, 0);
            cmd.SetComputeTextureParam(gateShader, s_GradientClassify, s_GradientGateWrite, gate);
            cmd.SetComputeTextureParam(gateShader, s_GradientClassify, s_PropSourceTex, source);
            cmd.DispatchCompute(gateShader, s_GradientClassify, 1, 1, 1);

            var lean = s_GradientLeanShader;
            SetCommonUniforms(cmd, lean, width, height, 0, columns, rows, mode, true, false, tier);
            cmd.SetComputeTextureParam(lean, s_GradientEncode, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(lean, s_GradientEncode, s_PropDestTex, blocks);
            cmd.SetComputeTextureParam(lean, s_GradientEncode, s_GradientGateRead, gate);
            cmd.DispatchCompute(lean, s_GradientEncode, groupsX, groupsY, 1);

            int resolve = tier == 1u ? s_GradientMedium : s_GradientThorough;
            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, tier);
            cmd.SetComputeTextureParam(shader, resolve, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, resolve, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, resolve, s_GradientGateRead, gate);
            cmd.SetComputeTextureParam(shader, resolve, s_GradientBlocks, blocks);
            cmd.DispatchCompute(shader, resolve, groupsX, groupsY, 1);
            cmd.ReleaseTemporaryRT(s_GradientBlocks);
            cmd.ReleaseTemporaryRT(s_GradientGate);
        }

        private static void ReleaseGradientFour()
        {
            s_GradientGateShader = null;
            s_GradientLeanShader = null;
            s_GradientLoadAttempted = s_FastGradientLoadAttempted = false;
            s_FastGradientShader = null;
        }
    }
}

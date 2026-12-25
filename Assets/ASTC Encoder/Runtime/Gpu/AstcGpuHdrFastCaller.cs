using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_FastCommandRoute = Shader.PropertyToID("_FastCommandRoute");
        private static readonly int s_FastCommandRouteWrite = Shader.PropertyToID("_FastCommandRouteWrite");
        private static readonly int s_FastCommandRepair = Shader.PropertyToID("_FastCommandRepair");
        private static readonly int s_FastCommandRepairWrite = Shader.PropertyToID("_FastCommandRepairWrite");
        private static readonly int s_FastCommandDual = Shader.PropertyToID("_FastCommandDual");
        private static readonly int s_FastCommandDualWrite = Shader.PropertyToID("_FastCommandDualWrite");
        private static CommandHdrKernel[] s_FastCommandPasses, s_FastCommandUltraPasses;

        private static bool TryRecordCommandLocalHdrFast(CommandBuffer cmd, RenderTargetIdentifier source,
            GraphicsFormat format, RenderTargetIdentifier output, int width, int height, int sourceMip,
            int columns, int rows, BlockSize block, uint mode, AstcGpuTimestamp timer)
        {
            if (!CanUseFastCaller(format, width, height, sourceMip, columns, rows, block, mode))
                return false;
            if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
            {
                var glesArguments = GetGlesCallerHdrFastIndirectArguments(columns, rows);
                if (glesArguments != null &&
                    TryRecordHdrFastPhases(cmd, source, format, output, width, height, sourceMip,
                        columns, rows, block, mode, timer, glesArguments))
                {
#if ASTC_GPU_ACCEPTANCE
                    if (timer != null)
                        timer.CommandLocalHdrProbeRecorded = true;
#endif
                    return true;
                }
            }
            var passes = GetFastCallerUltraPasses();
            if (passes == null)
                return false;

            var route = Allocate(s_FastCommandRoute, 1, 1);
            var repair = Allocate(s_FastCommandRepair, columns, rows + 1);
            var dual = Allocate(s_FastCommandDual, columns, rows + 1);
#if ASTC_GPU_ACCEPTANCE
            if (timer != null)
                timer.CommandLocalHdrProbeRecorded = true;
#endif
            timer?.RecordStart(cmd);
            RecordFastCallerProfile(cmd, passes[0], source, width, height, sourceMip, columns, rows, mode, route, repair, dual);
            RecordFastCallerPasses(cmd, passes, source, output, width, height, sourceMip, columns, rows, mode, route, repair, dual);
            cmd.ReleaseTemporaryRT(s_FastCommandDual);
            cmd.ReleaseTemporaryRT(s_FastCommandRepair);
            cmd.ReleaseTemporaryRT(s_FastCommandRoute);
            return true;

            RenderTargetIdentifier Allocate(int id, int w, int h)
            {
                var descriptor = new RenderTextureDescriptor(w, h, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
                cmd.GetTemporaryRT(id, descriptor, FilterMode.Point);
                return new RenderTargetIdentifier(id);
            }
        }

        private static bool CanUseFastCaller(GraphicsFormat format, int width, int height, int sourceMip,
            int columns, int rows, BlockSize block, uint mode)
        {
            var api = SystemInfo.graphicsDeviceType;
            return Application.platform == RuntimePlatform.Android &&
                (api == GraphicsDeviceType.Vulkan || api == GraphicsDeviceType.OpenGLES3) &&
                sourceMip == 0 && block == AstcEnumValues.Block4x4 && mode == k_ModeHdrRgba &&
                format == GraphicsFormat.R16G16B16A16_SFloat && IsHdrFastPhasesExtent(width, height) &&
                columns == width / 4 && rows == height / 4 && IsLoadStoreSupported(GraphicsFormat.R32_UInt);
        }

        private static CommandHdrKernel[] GetFastCallerPasses()
        {
            var passes = s_FastCommandPasses ??= LoadCommandHdrKernels(
                ("AstcHdrFastCallerRoute", "Classify"), ("AstcHdrFastCallerOne", "Encode"),
                ("AstcHdrFastCallerMixed", "Encode"), ("AstcHdrFastCallerLightmap", "Encode"),
                ("AstcHdrFastCallerRepair", "Repair"), ("AstcHdrFastCallerDual", "Dual"));
            foreach (var pass in passes)
                if (pass.Index < 0)
                    return null;
            return passes;
        }

        private static CommandHdrKernel[] GetFastCallerUltraPasses()
        {
            var passes = s_FastCommandUltraPasses ??= LoadCommandHdrKernels(
                ("AstcHdrFastCallerRoute", "Classify"), ("AstcHdrFastCallerOne", "EncodeFast"),
                ("AstcHdrFastCallerMixed", "EncodeFast"), ("AstcHdrFastCallerLightmap", "EncodeFast"),
                ("AstcHdrFastCallerRepair", "Repair"), ("AstcHdrFastCallerDual", "Dual"));
            foreach (var pass in passes)
                if (pass.Index < 0)
                    return null;
            return passes;
        }

        private static void RecordFastCallerProfile(CommandBuffer cmd, CommandHdrKernel classifier, RenderTargetIdentifier source,
            int width, int height, int sourceMip, int columns, int rows, uint mode,
            RenderTargetIdentifier route, RenderTargetIdentifier repair, RenderTargetIdentifier dual)
        {
            SetCommonUniforms(cmd, classifier.Shader, width, height, sourceMip, columns, rows, mode, false, false, 0u);
            cmd.SetComputeTextureParam(classifier.Shader, classifier.Index, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(classifier.Shader, classifier.Index, s_FastCommandRouteWrite, route);
            cmd.SetComputeTextureParam(classifier.Shader, classifier.Index, s_FastCommandRepairWrite, repair);
            cmd.SetComputeTextureParam(classifier.Shader, classifier.Index, s_FastCommandDualWrite, dual);
            cmd.DispatchCompute(classifier.Shader, classifier.Index, 1, 1, 1);
        }

        private static void RecordFastCallerPasses(CommandBuffer cmd, CommandHdrKernel[] passes, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows, uint mode,
            RenderTargetIdentifier route, RenderTargetIdentifier repair, RenderTargetIdentifier dual)
        {
            for (int i = 1; i < passes.Length; ++i)
            {
                var pass = passes[i];
                BindHdrFourPass(cmd, pass.Shader, pass.Index, source, output,
                    width, height, sourceMip, columns, rows, 0u, mode);
                if (i <= 3)
                {
                    cmd.SetComputeTextureParam(pass.Shader, pass.Index, s_FastCommandRoute, route);
                    cmd.SetComputeTextureParam(pass.Shader, pass.Index, s_FastCommandRepairWrite, repair);
                }
                if (i == 4)
                    cmd.SetComputeTextureParam(pass.Shader, pass.Index, s_FastCommandRepair, repair);
                if (i != 3)
                    cmd.SetComputeTextureParam(pass.Shader, pass.Index, i < 5 ? s_FastCommandDualWrite : s_FastCommandDual, dual);
                if (i == 4)
                    cmd.DispatchCompute(pass.Shader, pass.Index, 1, 1, 1);
                else if (i > 4)
                    cmd.DispatchCompute(pass.Shader, pass.Index, 8, 1, 1);
                else
                    cmd.DispatchCompute(pass.Shader, pass.Index, (columns + 15) / 16, (rows + 7) / 8, 1);
            }
        }
    }
}

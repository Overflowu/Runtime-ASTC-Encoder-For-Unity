using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
#if ASTC_GPU_ACCEPTANCE
        internal static bool DisableCommandLocalHdrForProbe;
#endif
        private static readonly int s_CommandHdrRoute = Shader.PropertyToID("_CommandHdrRoute");
        private static readonly int s_CommandHdrRouteWrite = Shader.PropertyToID("_CommandHdrRouteWrite");
        private static readonly int s_CommandHdrInitial = Shader.PropertyToID("_AstcCommandHdrInitial");
        private static readonly int s_CommandHdrFast = Shader.PropertyToID("_AstcCommandHdrFast");
        private static readonly int s_CommandHdrCount = Shader.PropertyToID("_HdrFastLocalCount");
        private static readonly int s_CommandHdrQueue = Shader.PropertyToID("_HdrFastLocalQueue");
        private static readonly int s_CommandSelectiveWork = Shader.PropertyToID("_CommandSelectiveWork");
        private static readonly int s_CommandSelectiveWorkWrite = Shader.PropertyToID("_CommandSelectiveWorkWrite");

        private sealed class CommandHdrKernel
        {
            internal readonly ComputeShader Shader;
            internal readonly int Index;

            internal CommandHdrKernel(ComputeShader shader, string name)
            {
                Shader = shader;
                Index = FindSupportedHdrKernel(shader, name);
            }
        }

        private static CommandHdrKernel[] s_CommandHdrCommon, s_CommandHdrThorough, s_CommandHdrMedium;
        private static CommandHdrKernel[] s_CommandSelectiveMediumPasses;
        private static CommandHdrKernel s_CommandHdrThoroughFixedTrials;
        private static CommandHdrKernel[] s_CommandHdrMediumConditional;
        private static CommandHdrKernel s_GuardedMediumEnvironment, s_GuardedMediumFixedQ4;

        private static bool SupportsGuardedMediumEnvironment()
        {
            if (Application.platform != RuntimePlatform.Android || SystemInfo.deviceModel != "Xiaomi 23127PN0CC")
                return false;
            string version = SystemInfo.graphicsDeviceVersion;
            return SystemInfo.graphicsDeviceType switch
            {
                GraphicsDeviceType.Vulkan => version == "Vulkan 1.1.0 [512.762.30]",
                GraphicsDeviceType.OpenGLES3 => version == "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)",
                _ => false
            };
        }

        private static void ReleaseCommandLocalHdr()
        {
            s_CommandHdrCommon = s_CommandHdrThorough = s_CommandHdrMedium = s_FastCommandPasses = s_FastCommandUltraPasses = null;
            s_CommandSelectiveMediumPasses = null;
            s_CommandHdrThoroughFixedTrials = null;
            s_CommandHdrMediumConditional = null;
            s_GuardedMediumEnvironment = s_GuardedMediumFixedQ4 = null;
        }

        private static CommandHdrKernel[] GetSelectiveCommandMediumPasses()
        {
            var passes = s_CommandSelectiveMediumPasses ??= LoadCommandHdrKernels(
                ("AstcHdrCommandMedium", "ResetCommandSelective"),
                ("AstcHdrCommandMedium", "ResolveCommandLightmap"),
                ("AstcHdrCommandMedium", "SelectCommandEnvironment"),
                ("AstcHdr4TexturePrimary", "EncodeSelectiveCommandMedium"),
                ("AstcHdrCommandMediumDeliver", "RefineAlphaCommandMedium"));
            foreach (var pass in passes)
                if (pass.Index < 0)
                    return null;
            return passes;
        }

        private static bool TryRecordCommandLocalHdrSelectiveMedium(CommandBuffer cmd, RenderTargetIdentifier source,
            GraphicsFormat format, RenderTargetIdentifier output, int width, int height, int sourceMip,
            int columns, int rows, BlockSize block, uint mode, AstcGpuTimestamp timer)
        {
            if (sourceMip != 0 || !CanUseFastCaller(format, width, height, 0, columns, rows, block, mode) ||
                !CanUseHdrFourTiers(block, 1u, mode) || s_HdrBrightTailApplyDirect < 0)
                return false;
            var fastPasses = GetFastCallerPasses();
            var mediumPasses = GetSelectiveCommandMediumPasses();
            if (fastPasses == null || mediumPasses == null)
                return false;

            var route = AllocateInt(s_FastCommandRoute, 1, 1);
            var repair = AllocateInt(s_FastCommandRepair, columns, rows + 1);
            var dual = AllocateInt(s_FastCommandDual, columns, rows + 1);

#if ASTC_GPU_ACCEPTANCE
            if (timer != null)
                timer.CommandLocalHdrProbeRecorded = true;
#endif
            timer?.RecordStart(cmd);
            RecordFastCallerProfile(cmd, fastPasses[0], source, width, height, 0, columns, rows, mode, route, repair, dual);
            RecordCommandLocalHdrSelectiveMediumPasses(cmd, fastPasses, mediumPasses, source, output,
                width, height, columns, rows, mode, route, repair, dual);
            cmd.ReleaseTemporaryRT(s_FastCommandDual);
            cmd.ReleaseTemporaryRT(s_FastCommandRepair);
            cmd.ReleaseTemporaryRT(s_FastCommandRoute);
            return true;

            RenderTargetIdentifier AllocateInt(int id, int w, int h)
            {
                var descriptor = new RenderTextureDescriptor(w, h, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
                cmd.GetTemporaryRT(id, descriptor, FilterMode.Point);
                return new RenderTargetIdentifier(id);
            }
        }

        private static void RecordCommandLocalHdrSelectiveMediumPasses(CommandBuffer cmd,
            CommandHdrKernel[] fastPasses, CommandHdrKernel[] mediumPasses,
            RenderTargetIdentifier source, RenderTargetIdentifier output,
            int width, int height, int columns, int rows, uint mode,
            RenderTargetIdentifier route, RenderTargetIdentifier repair, RenderTargetIdentifier dual)
        {
            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            int groups1D = (columns * rows + 63) / 64;
            var initialDescriptor = CreateBlockRTDescriptor(columns, rows);
            cmd.GetTemporaryRT(s_CommandHdrInitial, initialDescriptor, FilterMode.Point);
            var initial = new RenderTargetIdentifier(s_CommandHdrInitial);
            var selWork = AllocateInt(s_CommandSelectiveWork, columns, rows + 1);
            var tailCount = AllocateInt(s_HdrBrightTailCounter, 1, 1);
            cmd.GetTemporaryRT(s_HdrBrightTailWork, CreateBlockRTDescriptor(columns * 2, rows), FilterMode.Point);
            var tailWork = new RenderTargetIdentifier(s_HdrBrightTailWork);

            RecordFastCallerPasses(cmd, fastPasses, source, initial, width, height, 0, columns, rows, mode, route, repair, dual);

            cmd.SetComputeTextureParam(mediumPasses[0].Shader, mediumPasses[0].Index, s_CommandSelectiveWorkWrite, selWork);
            cmd.SetComputeTextureParam(mediumPasses[0].Shader, mediumPasses[0].Index, s_HdrBrightTailCounter, tailCount);
            cmd.DispatchCompute(mediumPasses[0].Shader, mediumPasses[0].Index, 1, 1, 1);

            BindHdrFourPass(cmd, mediumPasses[1].Shader, mediumPasses[1].Index, source, output, width, height, 0, columns, rows, 1u, mode);
            cmd.SetComputeTextureParam(mediumPasses[1].Shader, mediumPasses[1].Index, s_FastCommandRoute, route);
            cmd.SetComputeTextureParam(mediumPasses[1].Shader, mediumPasses[1].Index, s_LightmapEndpointInput, initial);
            cmd.DispatchCompute(mediumPasses[1].Shader, mediumPasses[1].Index, groupsX, groupsY, 1);

            BindHdrFourPass(cmd, mediumPasses[2].Shader, mediumPasses[2].Index, source, output, width, height, 0, columns, rows, 1u, mode);
            cmd.SetComputeTextureParam(mediumPasses[2].Shader, mediumPasses[2].Index, s_FastCommandRoute, route);
            cmd.SetComputeTextureParam(mediumPasses[2].Shader, mediumPasses[2].Index, s_LightmapEndpointInput, initial);
            cmd.SetComputeTextureParam(mediumPasses[2].Shader, mediumPasses[2].Index, s_CommandSelectiveWorkWrite, selWork);
            cmd.DispatchCompute(mediumPasses[2].Shader, mediumPasses[2].Index, groupsX, groupsY, 1);

            BindHdrFourPass(cmd, mediumPasses[3].Shader, mediumPasses[3].Index, source, output, width, height, 0, columns, rows, 1u, mode);
            cmd.SetComputeTextureParam(mediumPasses[3].Shader, mediumPasses[3].Index, s_CommandSelectiveWork, selWork);
            cmd.SetComputeTextureParam(mediumPasses[3].Shader, mediumPasses[3].Index, s_HdrBrightTailCounter, tailCount);
            cmd.SetComputeTextureParam(mediumPasses[3].Shader, mediumPasses[3].Index, s_HdrBrightTailWork, tailWork);
            cmd.DispatchCompute(mediumPasses[3].Shader, mediumPasses[3].Index, groups1D, 1, 1);

            BindHdrFourPass(cmd, s_HdrFourPrimary, s_HdrBrightTailApplyDirect, source, output, width, height, 0, columns, rows, 1u, mode);
            cmd.SetComputeTextureParam(s_HdrFourPrimary, s_HdrBrightTailApplyDirect, s_HdrBrightTailCounterInput, tailCount);
            cmd.SetComputeTextureParam(s_HdrFourPrimary, s_HdrBrightTailApplyDirect, s_HdrBrightTailWorkInput, tailWork);
            cmd.DispatchCompute(s_HdrFourPrimary, s_HdrBrightTailApplyDirect, groups1D, 1, 1);

            BindHdrFourPass(cmd, mediumPasses[4].Shader, mediumPasses[4].Index, source, output, width, height, 0, columns, rows, 1u, mode);
            cmd.SetComputeTextureParam(mediumPasses[4].Shader, mediumPasses[4].Index, s_FastCommandRepair, repair);
            cmd.SetComputeTextureParam(mediumPasses[4].Shader, mediumPasses[4].Index, s_LightmapEndpointInput, initial);
            cmd.DispatchCompute(mediumPasses[4].Shader, mediumPasses[4].Index, groups1D, 1, 1);

            cmd.ReleaseTemporaryRT(s_HdrBrightTailWork);
            cmd.ReleaseTemporaryRT(s_HdrBrightTailCounter);
            cmd.ReleaseTemporaryRT(s_CommandSelectiveWork);
            cmd.ReleaseTemporaryRT(s_CommandHdrInitial);

            RenderTargetIdentifier AllocateInt(int id, int w, int h)
            {
                var descriptor = new RenderTextureDescriptor(w, h, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
                cmd.GetTemporaryRT(id, descriptor, FilterMode.Point);
                return new RenderTargetIdentifier(id);
            }
        }

        private static CommandHdrKernel[] LoadCommandHdrKernels(params (string resource, string kernel)[] entries)
        {
            var result = new CommandHdrKernel[entries.Length];
            for (int i = 0; i < entries.Length; ++i)
            {
                var entry = entries[i];
                result[i] = new CommandHdrKernel(Resources.Load<ComputeShader>(entry.resource), entry.kernel);
            }
            return result;
        }

        private static bool TryRecordCommandLocalHdr(CommandBuffer cmd, RenderTargetIdentifier source,
            GraphicsFormat format, RenderTargetIdentifier output, int width, int height, int sourceMip,
            int columns, int rows, BlockSize block, uint tier, uint mode, AstcGpuTimestamp timer)
        {
#if ASTC_GPU_ACCEPTANCE
            if (DisableCommandLocalHdrForProbe)
                return false;
#endif
            if (tier == 0u)
                return TryRecordCommandLocalHdrFast(cmd, source, format, output, width, height, sourceMip,
                    columns, rows, block, mode, timer);
            if (tier == 1u && TryRecordCommandLocalHdrSelectiveMedium(cmd, source, format, output, width, height,
                sourceMip, columns, rows, block, mode, timer))
                return true;

            long count = (long)columns * rows;
            if (block != AstcEnumValues.Block4x4 || (tier != 1u && tier != 2u) ||
                format != GraphicsFormat.R16G16B16A16_SFloat || sourceMip != 0 || ((width | height) & 3) != 0 ||
                count < 256 || count > k_HdrBrightTailMaximumBlocks || columns > SystemInfo.maxTextureSize / 2 ||
                !IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !CanUseHdrFourTiers(block, tier, mode))
                return false;

            s_CommandHdrCommon ??= LoadCommandHdrKernels(("AstcHdrCommandRoute", "ClassifyHdrRoute"));
            CommandHdrKernel[] branch;
            if (tier == 2u)
                branch = s_CommandHdrThorough ??= LoadCommandHdrKernels(
                    ("AstcHdrCommandRoute", "ClassifyHdrEnvironment"), ("AstcHdrCommandPrimary", "EncodeTextureBrightTail"),
                    ("AstcHdrCommandSparse", "EncodeSparseMetadataQ12"), ("AstcHdrCommandSparse", "RefineSparseQ32"),
                    ("AstcHdrCommandTail", "RefineLightmapBlockDecode"),
                    ("AstcHdrCommandRefit", "RefitThoroughEnvironmentFast"), ("AstcHdrCommandRefit", "RefitThoroughLightmapStable"));
            else
                branch = s_CommandHdrMedium ??= LoadCommandHdrKernels(("AstcHdrCommandFast", "ResetHdrFastQueue"),
                    ("AstcHdrCommandFast", "EncodeHdrFastQueue"), ("AstcHdrCommandFast", "ApplyHdrFastDual"),
                    ("AstcHdrCommandMedium", "ResolveMedium"));
            if (s_CommandHdrCommon[0].Index < 0)
                return false;
            foreach (var pass in branch)
                if (pass.Index < 0)
                    return false;
            if (tier == 2u && (s_HdrBrightTailReset < 0 || s_HdrBrightTailApplyDirect < 0))
                return false;

            CommandHdrKernel[] conditional = null;
            if (tier == 1u && IsHdrFastPhasesExtent(width, height))
            {
                var kernels = s_CommandHdrMediumConditional ??= LoadCommandHdrKernels(
                    ("AstcHdrCommandMediumBounded", s_HdrFourFixedMediumKernel >= 0 ? "EncodeFixedWeightMedium" : "EncodeBoundedMedium"),
                    ("AstcHdrCommandMediumDeliver", "EncodeAlphaMedium"));
                if (kernels[0].Index >= 0 && kernels[1].Index >= 0)
                    conditional = kernels;
            }
            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            int groups1D = ((int)count + 63) / 64;
            var route = IntegerTexture(s_CommandHdrRoute, 2, 1);
            var initial = BlockTexture(s_CommandHdrInitial, columns);
#if ASTC_GPU_ACCEPTANCE
            if (timer != null)
                timer.CommandLocalHdrProbeRecorded = true;
#endif
            timer?.RecordStart(cmd);
            Classify(s_CommandHdrCommon[0]);
            if (tier == 2u)
                RecordThorough();
            else
                RecordMedium();
            cmd.ReleaseTemporaryRT(s_CommandHdrInitial);
            cmd.ReleaseTemporaryRT(s_CommandHdrRoute);
            return true;

            RenderTargetIdentifier IntegerTexture(int id, int w, int h)
            {
                var descriptor = new RenderTextureDescriptor(w, h, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
                cmd.GetTemporaryRT(id, descriptor, FilterMode.Point);
                return new RenderTargetIdentifier(id);
            }

            RenderTargetIdentifier BlockTexture(int id, int w)
            {
                cmd.GetTemporaryRT(id, CreateBlockRTDescriptor(w, rows), FilterMode.Point);
                return new RenderTargetIdentifier(id);
            }

            void Classify(CommandHdrKernel pass)
            {
                SetCommonUniforms(cmd, pass.Shader, width, height, sourceMip, columns, rows, mode, false, false, tier);
                cmd.SetComputeTextureParam(pass.Shader, pass.Index, s_PropSourceTex, source);
                Bind(pass, s_CommandHdrRouteWrite, route);
                cmd.DispatchCompute(pass.Shader, pass.Index, 1, 1, 1);
            }

            void Bind(CommandHdrKernel pass, int property, RenderTargetIdentifier value) =>
                cmd.SetComputeTextureParam(pass.Shader, pass.Index, property, value);

            void Prepare(CommandHdrKernel pass, RenderTargetIdentifier destination, bool readsRoute = true)
            {
                BindHdrFourPass(cmd, pass.Shader, pass.Index, source, destination, width, height, sourceMip, columns, rows, tier, mode);
                if (readsRoute)
                    Bind(pass, s_CommandHdrRoute, route);
            }

            void Dispatch(CommandHdrKernel pass) => cmd.DispatchCompute(pass.Shader, pass.Index, groupsX, groupsY, 1);

            void RecordThorough()
            {
                Classify(branch[0]);
                var tailCount = IntegerTexture(s_HdrBrightTailCounter, 1, 1);
                var tailWork = BlockTexture(s_HdrBrightTailWork, columns * 2);
                var sparse = BlockTexture(s_LightmapSeed, columns);
                var metadata = BlockTexture(s_LightmapMetadata, columns * 2);
                var refined = BlockTexture(s_LightmapRefined, columns);
                var beforeRefit = BlockTexture(s_HdrThoroughBeforeRefit, columns);

                var reset = s_HdrFourPrimary;
                cmd.SetComputeTextureParam(reset, s_HdrBrightTailReset, s_HdrBrightTailCounter, tailCount);
                cmd.DispatchCompute(reset, s_HdrBrightTailReset, 1, 1, 1);
                var fitter = branch[1];
                if (CanUseHdrThoroughFixedTrials(format, width, height, sourceMip))
                {
                    var fixedTrials = s_CommandHdrThoroughFixedTrials ??= new CommandHdrKernel(
                        Resources.Load<ComputeShader>("AstcHdrCommandThoroughTrials"), "EncodeTextureBrightTail");
                    if (fixedTrials.Index >= 0)
                        fitter = fixedTrials;
                }
                Prepare(fitter, initial);
                Bind(fitter, s_HdrBrightTailCounter, tailCount);
                Bind(fitter, s_HdrBrightTailWork, tailWork);
                Dispatch(fitter);

                Prepare(branch[2], sparse);
                Bind(branch[2], s_LightmapMetadata, metadata);
                Dispatch(branch[2]);
                Prepare(branch[3], refined);
                Bind(branch[3], s_HdrFourPrimaryInput, sparse);
                Bind(branch[3], s_LightmapMetadataInput, metadata);
                Dispatch(branch[3]);
                cmd.ReleaseTemporaryRT(s_LightmapSeed);
                Prepare(branch[4], initial);
                Bind(branch[4], s_LightmapRefined, refined);
                Bind(branch[4], s_LightmapMetadataInput, metadata);
                Dispatch(branch[4]);
                cmd.ReleaseTemporaryRT(s_LightmapRefined);
                cmd.ReleaseTemporaryRT(s_LightmapMetadata);

                RecordAlphaFallback(s_HdrFourThoroughFallbackKernel, beforeRefit);
                BindHdrFourPass(cmd, reset, s_HdrBrightTailApplyDirect, source, beforeRefit, width, height, 0, columns, rows, tier, mode);
                cmd.SetComputeTextureParam(reset, s_HdrBrightTailApplyDirect, s_HdrBrightTailCounterInput, tailCount);
                cmd.SetComputeTextureParam(reset, s_HdrBrightTailApplyDirect, s_HdrBrightTailWorkInput, tailWork);
                cmd.DispatchCompute(reset, s_HdrBrightTailApplyDirect, groups1D, 1, 1);
                cmd.ReleaseTemporaryRT(s_HdrBrightTailWork);
                cmd.ReleaseTemporaryRT(s_HdrBrightTailCounter);
                for (int i = 5; i < branch.Length; ++i)
                {
                    Prepare(branch[i], output);
                    Bind(branch[i], s_LightmapEndpointInput, beforeRefit);
                    Dispatch(branch[i]);
                }
                cmd.ReleaseTemporaryRT(s_HdrThoroughBeforeRefit);
            }

            void RecordMedium()
            {
                int bounded = s_HdrFourFixedMediumKernel >= 0 ? s_HdrFourFixedMediumKernel : s_HdrFourPrimaryKernel;
                if (conditional != null)
                {
                    var fitter = conditional[0];
                    if (SupportsGuardedMediumEnvironment())
                    {
                        var guarded = s_GuardedMediumEnvironment ??= new CommandHdrKernel(
                            Resources.Load<ComputeShader>("AstcHdrCommandMediumGuardedQ16"), "EncodeFixedWeightMedium");
                        if (guarded.Index >= 0)
                            fitter = guarded;
                        if (columns == 256 && rows == 256 && sourceMip == 0 &&
                            width == 1024 && height == 1024 && format == GraphicsFormat.R16G16B16A16_SFloat)
                        {
                            var fixedQ4 = s_GuardedMediumFixedQ4 ??= new CommandHdrKernel(
                                Resources.Load<ComputeShader>("AstcHdrCommandMediumFixedQ4"), "EncodeFixedWeightMedium");
                            if (fixedQ4.Index >= 0)
                                fitter = fixedQ4;
                        }
                    }
                    Prepare(fitter, initial);
                    Dispatch(fitter);
                }
                else
                {
                    BindHdrFourPass(cmd, s_HdrFourPrimary, bounded, source, initial, width, height, 0, columns, rows, tier, mode);
                    cmd.DispatchCompute(s_HdrFourPrimary, bounded, groupsX, groupsY, 1);
                    RecordAlphaFallback(s_HdrFourMediumFallbackKernel, output);
                }
                var countTexture = IntegerTexture(s_CommandHdrCount, 1, 1);
                var queueTexture = IntegerTexture(s_CommandHdrQueue, columns, rows);
                var fast = BlockTexture(s_CommandHdrFast, columns);
                Bind(branch[0], s_CommandHdrCount, countTexture);
                cmd.DispatchCompute(branch[0].Shader, branch[0].Index, 1, 1, 1);
                Prepare(branch[1], fast);
                Bind(branch[1], s_CommandHdrCount, countTexture);
                Bind(branch[1], s_CommandHdrQueue, queueTexture);
                Dispatch(branch[1]);
                Prepare(branch[2], fast, false);
                Bind(branch[2], Shader.PropertyToID("_HdrFastLocalCountInput"), countTexture);
                Bind(branch[2], Shader.PropertyToID("_HdrFastLocalQueueInput"), queueTexture);
                cmd.DispatchCompute(branch[2].Shader, branch[2].Index, groups1D, 1, 1);
                if (conditional != null)
                {
                    Prepare(conditional[1], output);
                    Bind(conditional[1], s_HdrFourPrimaryInput, initial);
                    Bind(conditional[1], s_LightmapEndpointInput, fast);
                    Dispatch(conditional[1]);
                }
                Prepare(branch[3], output);
                Bind(branch[3], s_LightmapEndpointInput, fast);
                Dispatch(branch[3]);
                cmd.ReleaseTemporaryRT(s_CommandHdrFast);
                cmd.ReleaseTemporaryRT(s_CommandHdrQueue);
                cmd.ReleaseTemporaryRT(s_CommandHdrCount);
            }

            void RecordAlphaFallback(int kernel, RenderTargetIdentifier destination)
            {
                BindHdrFourPass(cmd, s_HdrFourFallback, kernel, source, destination, width, height, 0, columns, rows, tier, mode);
                cmd.SetComputeTextureParam(s_HdrFourFallback, kernel, s_HdrFourPrimaryInput, initial);
                cmd.DispatchCompute(s_HdrFourFallback, kernel, groupsX, groupsY, 1);
            }
        }
    }
}

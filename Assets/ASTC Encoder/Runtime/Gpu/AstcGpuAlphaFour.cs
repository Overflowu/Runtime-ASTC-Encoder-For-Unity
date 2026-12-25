using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_AlphaFourMaximumWorkBlocks = (4 * 1024 * 1024) / 16;
        private static readonly int s_AlphaFourCounter = Shader.PropertyToID("_ScalarCounter");
        private static readonly int s_AlphaFourCounterInput = Shader.PropertyToID("_ScalarCounterInput");
        private static readonly int s_AlphaFourWork = Shader.PropertyToID("_ScalarWork");
        private static readonly int s_AlphaFourWorkInput = Shader.PropertyToID("_ScalarWorkInput");
        private static readonly int s_EnableSeparableAlpha = Shader.PropertyToID("_AstcEnableSeparableAlpha");
        private static ComputeShader s_AlphaFourShader;
        private static bool s_AlphaFourLoadAttempted;
        private static int s_AlphaFourSelect, s_AlphaFourRoute, s_AlphaFourMed, s_AlphaFourFull;
        private static int s_AlphaGradientSelect, s_AlphaGradientEncode, s_AlphaGradientMed, s_AlphaGradientFull;
        private static int s_AlphaCompactMed, s_AlphaCompactFull;
        private static int s_AlphaSeparable, s_AlphaSeparableStrip;

        private static bool CanUseAlphaFour(GraphicsFormat format, int width, int height, int sourceMip, TextureType type,
            bool alphaWeight, BlockSize block, uint tier, uint mode, bool fullMip, out bool joint)
        {
            joint = false;
            var api = SystemInfo.graphicsDeviceType;
            bool vulkan = api == GraphicsDeviceType.Vulkan;
            bool jointSource = fullMip && sourceMip == 0 && format == GraphicsFormat.R8G8B8A8_SRGB;
            if (Application.platform != RuntimePlatform.Android ||
                (!vulkan && (api != GraphicsDeviceType.OpenGLES3 || !jointSource)) ||
                block != AstcEnumValues.Block4x4 || (tier != 1u && tier != 2u) ||
                type != TextureType.Default || alphaWeight || mode != k_ModeLdrRgba ||
                width < 64 || height < 64 || ((width | height) & 3) != 0 ||
                (long)(width / 4) * (height / 4) > k_AlphaFourMaximumWorkBlocks ||
                (format != GraphicsFormat.R8G8B8A8_SRGB && format != GraphicsFormat.B8G8R8A8_SRGB))
                return false;

            if (!s_AlphaFourLoadAttempted)
            {
                s_AlphaFourLoadAttempted = true;
                if (IsLoadStoreSupported(GraphicsFormat.R32_UInt))
                {
                    s_AlphaFourShader = Resources.Load<ComputeShader>("AstcGpuEncoder_Alpha4x4");
                    s_AlphaFourRoute = FindSupportedHdrKernel(s_AlphaFourShader, "RouteScalarBlocks");
                    s_AlphaSeparable = FindSupportedHdrKernel(s_AlphaFourShader, "RouteSeparableBlocks");
                    s_AlphaSeparableStrip = FindSupportedHdrKernel(s_AlphaFourShader, "RouteSeparableBlocksStrip");
                    s_AlphaGradientSelect = FindSupportedHdrKernel(s_AlphaFourShader, "SelectAlphaGradientPipeline");
                    if (s_GradientLeanShader == null)
                        s_GradientLeanShader = Resources.Load<ComputeShader>("AstcLdr4GradientLean");
                    s_AlphaGradientEncode = FindSupportedHdrKernel(s_GradientLeanShader, "EncodeLeanGradientJoint");
                    s_AlphaGradientMed = FindSupportedHdrKernel(s_AlphaFourShader, "ResolveAlphaGradientMed");
                    s_AlphaGradientFull = FindSupportedHdrKernel(s_AlphaFourShader, "ResolveAlphaGradientFull");
                    if (vulkan)
                    {
                        s_AlphaFourSelect = FindSupportedHdrKernel(s_AlphaFourShader, "SelectScalarPipeline");
                        s_AlphaFourMed = FindSupportedHdrKernel(s_AlphaFourShader, "CompleteScalarMed");
                        s_AlphaFourFull = FindSupportedHdrKernel(s_AlphaFourShader, "CompleteScalarFull");
                    }
                    else
                    {
                        s_AlphaCompactMed = FindSupportedHdrKernel(s_AlphaFourShader, "CompleteAlphaCompactMed");
                        s_AlphaCompactFull = FindSupportedHdrKernel(s_AlphaFourShader, "CompleteAlphaCompactFull");
                    }
                }
            }

            if (s_AlphaFourShader == null || s_AlphaFourRoute < 0)
                return false;
            joint = jointSource && s_AlphaGradientSelect >= 0 && s_AlphaGradientEncode >= 0 &&
                (tier == 1u ? s_AlphaGradientMed >= 0 : s_AlphaGradientFull >= 0) &&
                (vulkan || (tier == 1u ? s_AlphaCompactMed >= 0 : s_AlphaCompactFull >= 0));
            return joint || (vulkan && s_AlphaFourSelect >= 0 &&
                (tier == 1u ? s_AlphaFourMed >= 0 : s_AlphaFourFull >= 0));
        }

        private static bool CanUseSeparableAlpha(uint tier)
        {
            var api = SystemInfo.graphicsDeviceType;
            return s_AlphaSeparable >= 0 && (api == GraphicsDeviceType.Vulkan ||
                (api == GraphicsDeviceType.OpenGLES3 &&
                    (tier == 2u || GetAlphaMediumIndirectKernels(tier) != null)));
        }

        private static bool TryRecordAlphaFour(CommandBuffer cmd, RenderTargetIdentifier source, GraphicsFormat format,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows,
            TextureType type, bool alphaWeight, BlockSize block, uint tier, uint mode, bool fullMip,
            AstcGpuTimestamp timestamp = null, HdrArguments alphaArguments = null, bool generatedFourTrials = false, bool naturalGenerated = false, bool callerOwnsCommand = false)
        {
            if (!CanUseAlphaFour(format, width, height, sourceMip, type, alphaWeight, block, tier, mode, fullMip, out bool joint))
                return false;

            bool refineEndpoint = SupportsAlphaEndpointFour(format, type, alphaWeight, block,
                tier, mode, width, height);
            if (alphaArguments == null && joint && SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
                alphaArguments = GetGlesCallerAlphaIndirectArguments(format, width, height, tier, joint, refineEndpoint);
            if (joint && refineEndpoint && tier == 2u && alphaArguments?.AlphaThoroughIndirect == true &&
                GetAlphaThoroughIndirectKernels() != null)
                RecordAlphaThoroughIndirect(cmd, source, output, width, height, columns, rows, mode, timestamp, alphaArguments,
                    generatedFourTrials);
            else if (joint && alphaArguments?.SelectiveWork != null && GetAlphaMediumIndirectKernels(tier) != null)
            {
                var counter = new RenderTargetIdentifier(s_AlphaFourCounter);
                var descriptor = new RenderTextureDescriptor(2, 1, GraphicsFormat.R32_UInt, 0)
                {
                    enableRandomWrite = true
                };
                cmd.GetTemporaryRT(s_AlphaFourCounter, descriptor, FilterMode.Point);
                RecordAlphaMediumIndirect(cmd, source, output, counter, alphaArguments.Buffer,
                    alphaArguments.SelectiveWork, width, height, columns, rows, mode, timestamp,
                    generatedArguments: naturalGenerated ? alphaArguments : null);
                cmd.ReleaseTemporaryRT(s_AlphaFourCounter);
            }
            else
                RecordAlphaFour(cmd, source, output, width, height, sourceMip, columns, rows, tier, mode, joint,
                    refineEndpoint, timestamp, alphaArguments, callerOwnsCommand);
            return true;
        }

        private static void RecordAlphaFour(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows,
            uint tier, uint mode, bool joint, bool refineEndpoint, AstcGpuTimestamp timestamp = null,
            HdrArguments naturalArguments = null, bool callerOwnsCommand = false)
        {
            var shader = s_AlphaFourShader;
            int select = joint ? s_AlphaGradientSelect : s_AlphaFourSelect;
            int complete = joint
                ? (tier == 1u ? s_AlphaGradientMed : s_AlphaGradientFull)
                : (tier == 1u ? s_AlphaFourMed : s_AlphaFourFull);
            bool palette = joint && refineEndpoint && tier == 2u && naturalArguments?.UiPalette == true;
            if (palette)
            {
                select = s_UiPaletteSelect;
                complete = s_UiPaletteResolve;
                BindUiPaletteSelector(cmd, shader, select, naturalArguments);
            }
            bool localPalette = callerOwnsCommand && joint && naturalArguments == null &&
                width == 1024 && height == 1024 &&
                ((refineEndpoint && tier == 2u) ||
                 (tier == 1u && SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan)) &&
                EnsureUiPaletteLocalLoaded(tier);
            if (localPalette)
                complete = tier == 1u ? s_UiPaletteLocalMedResolve : s_UiPaletteLocalResolve;
            bool useSeparable = joint && CanUseSeparableAlpha(tier);
            bool useNatural = joint && CanUseNaturalMedium(tier);
            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            var counter = new RenderTargetIdentifier(s_AlphaFourCounter);
            var work = new RenderTargetIdentifier(s_AlphaFourWork);
            var counterDescriptor = new RenderTextureDescriptor(2, 1, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
            cmd.GetTemporaryRT(s_AlphaFourCounter, counterDescriptor, FilterMode.Point);
            cmd.GetTemporaryRT(s_AlphaFourWork, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            var finalBlocks = output;
            if (refineEndpoint)
            {
                cmd.GetTemporaryRT(s_AlphaEndpointBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
                output = new RenderTargetIdentifier(s_AlphaEndpointBlocks);
            }
            if (joint)
                cmd.GetTemporaryRT(s_GradientBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            SetCommonUniforms(cmd, shader, width, height, sourceMip, columns, rows, mode, true, false, tier);
            cmd.SetComputeIntParam(shader, s_EnableSeparableAlpha, useSeparable ? 1 : 0);
            cmd.SetComputeIntParam(shader, s_EnableNaturalMedium, useNatural ? 1 : 0);
            var selector = localPalette ? s_UiPaletteLocalSelector : shader;
            if (localPalette)
            {
                select = s_UiPaletteLocalSelect;
                SetCommonUniforms(cmd, selector, width, height, sourceMip, columns, rows, mode, true, false, tier);
                cmd.SetComputeIntParam(selector, s_EnableSeparableAlpha, useSeparable ? 1 : 0);
                cmd.SetComputeIntParam(selector, s_EnableNaturalMedium, useNatural ? 1 : 0);
            }
            cmd.SetComputeTextureParam(selector, select, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(selector, select, s_AlphaFourCounter, counter);
            timestamp?.RecordStart(cmd);
            cmd.DispatchCompute(selector, select, 1, 1, 1);
            if (joint && naturalArguments?.SelectiveWork != null && naturalArguments.FastRoute != null &&
                CanUseNaturalThorough(width, height, tier))
                RecordNaturalThorough(cmd, source, output, counter, width, height, columns, rows,
                    naturalArguments.Buffer, naturalArguments.SelectiveWork, naturalArguments.FastRoute);

            RecordAlphaBlockRoute(cmd, shader, s_AlphaFourRoute, source, output, counter, work, groupsX, groupsY);
            if (useSeparable)
                RecordAlphaBlockRoute(cmd, shader, s_AlphaSeparable, source, output, counter, work, groupsX, groupsY);
            if (useNatural)
                RecordNaturalMedium(cmd, s_NaturalMediumShader, s_NaturalMediumEncode, s_NaturalMediumResolve,
                    source, output, counter, work, width, height, columns, rows, mode);

            bool compact = joint && SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
            if (joint)
            {
                var lean = s_GradientLeanShader;
                var gradientBlocks = new RenderTargetIdentifier(s_GradientBlocks);
                SetCommonUniforms(cmd, lean, width, height, sourceMip, columns, rows, mode, true, false, tier);
                cmd.SetComputeTextureParam(lean, s_AlphaGradientEncode, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(lean, s_AlphaGradientEncode, s_PropDestTex, gradientBlocks);
                cmd.SetComputeTextureParam(lean, s_AlphaGradientEncode, s_GradientGateRead, counter);
                cmd.DispatchCompute(lean, s_AlphaGradientEncode, groupsX, groupsY, 1);
                cmd.SetComputeTextureParam(shader, complete, s_GradientBlocks, gradientBlocks);
            }
            BindCompletion(complete, !compact);
            cmd.DispatchCompute(shader, complete, groupsX, groupsY, 1);
            if (joint)
                cmd.ReleaseTemporaryRT(s_GradientBlocks);
            if (compact)
            {
                int kernel = tier == 1u ? s_AlphaCompactMed : s_AlphaCompactFull;
                BindCompletion(kernel, true);
                cmd.DispatchCompute(shader, kernel, (columns * rows + 63) / 64, 1, 1);
            }
            if (palette)
                RecordUiPaletteThorough(cmd, source, output, counter, width, height, columns, rows, mode, naturalArguments);
            if (localPalette)
                RecordUiPaletteLocal(cmd, source, output, counter, work, width, height, columns, rows, mode, tier);
            if (refineEndpoint)
            {
                RecordAlphaEndpointFour(cmd, source, output, finalBlocks, width, height, sourceMip, columns, rows,
                    counter: counter);
                cmd.ReleaseTemporaryRT(s_AlphaEndpointBlocks);
            }
            cmd.ReleaseTemporaryRT(s_AlphaFourWork);
            cmd.ReleaseTemporaryRT(s_AlphaFourCounter);

            void BindCompletion(int kernel, bool needsWork)
            {
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, output);
                cmd.SetComputeTextureParam(shader, kernel, s_AlphaFourCounterInput, counter);
                if (needsWork)
                    cmd.SetComputeTextureParam(shader, kernel, s_AlphaFourWorkInput, work);
            }
        }

        private static void RecordAlphaBlockRoute(CommandBuffer cmd, ComputeShader shader, int kernel,
            RenderTargetIdentifier source, RenderTargetIdentifier output, RenderTargetIdentifier counter,
            RenderTargetIdentifier work, int groupsX, int groupsY)
        {
            cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, kernel, s_AlphaFourCounter, counter);
            cmd.SetComputeTextureParam(shader, kernel, s_AlphaFourWork, work);
            cmd.DispatchCompute(shader, kernel, groupsX, groupsY, 1);
        }

        private static bool TryDispatchAlphaFour(Texture source, RenderTexture output, int width, int height,
            int sourceMip, int columns, int rows, TextureType type, bool alphaWeight, BlockSize block, uint tier, uint mode)
        {
            if (!CanUseAlphaFour(source.graphicsFormat, width, height, sourceMip, type, alphaWeight, block, tier, mode,
                true, out bool joint))
                return false;

            using var cmd = new CommandBuffer { name = "ASTC 4x4 alpha and gradient" };
            var arguments = joint ? RentOwnedUiPaletteArguments(source, type, block, tier, alphaWeight, allowAlphaIndirect: false) ??
                RentOwnedNaturalThoroughArguments(source, type, block, tier, alphaWeight) : null;
            try
            {
                bool refineEndpoint = SupportsAlphaEndpointFour(source.graphicsFormat, type, alphaWeight, block,
                    tier, mode, width, height);
                RecordAlphaFour(cmd, source, output, width, height, sourceMip, columns, rows, tier, mode, joint,
                    refineEndpoint, naturalArguments: arguments);
                ExecuteOwnedCompression(cmd, arguments);
            }
            finally
            {
                ReleaseUnsubmittedHdrArguments(arguments);
            }
            return true;
        }

        private static void ReleaseAlphaFour()
        {
            s_AlphaFourShader = null;
            s_AlphaFourLoadAttempted = false;
            ReleaseUiPaletteLocal();
            s_UiPaletteShader = null;
            s_UiPaletteLoadAttempted = false;
            s_AlphaEndpointShader = null;
            s_AlphaEndpointLoadAttempted = false;
            s_NaturalThoroughShader = null;
            s_NaturalThoroughLoadAttempted = false;
            s_NaturalMediumShader = null;
            s_NaturalMediumLoadAttempted = false;
            s_AlphaMediumIndirectKernels = null;
            s_AlphaIndirectLoadAttempted = false;
            s_AlphaThoroughIndirectKernels = null;
            s_AlphaThoroughIndirectLoadAttempted = false;
            ReleaseGlesCallerAlphaIndirect();
        }
    }
}

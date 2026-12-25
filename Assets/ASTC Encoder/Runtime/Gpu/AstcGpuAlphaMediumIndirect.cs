using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_AlphaCompactHeaderWords = 4;
        private const int k_AlphaRouteWords = 18;
        private const uint k_AlphaDenseDispatch = 0;
        private const uint k_AlphaGradientDispatch = 12;
        private const uint k_AlphaScalarDispatch = 24;
        private const uint k_AlphaSeparableDispatch = 36;
        private const uint k_AlphaNaturalEncodeDispatch = 48;
        private const uint k_AlphaNaturalResolveDispatch = 60;
        private static readonly int s_AlphaIndirectWork = Shader.PropertyToID("_AlphaWork");
        private static readonly int s_AlphaIndirectWorkInput = Shader.PropertyToID("_AlphaWorkInput");
        private static readonly int s_AlphaIndirectRouteWork = Shader.PropertyToID("_AlphaRouteWork");
        private static AlphaMediumIndirectKernels s_AlphaMediumIndirectKernels;
        private static bool s_AlphaIndirectLoadAttempted;
        private static AlphaMediumIndirectKernels s_AlphaThoroughIndirectKernels;
        private static bool s_AlphaThoroughIndirectLoadAttempted;
        private static HdrArguments s_GlesCallerAlphaMediumIndirect;
        private static HdrArguments s_GlesCallerAlphaThoroughIndirect;

        private static HdrArguments GetGlesCallerAlphaIndirectArguments(GraphicsFormat format, int width, int height,
            uint tier, bool joint, bool refineEndpoint)
        {
#if UNITY_2022_3_OR_NEWER
            if (SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                !SystemInfo.supportsIndirectArgumentsBuffer || !joint)
                return null;

            const ComputeBufferType indirectType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            int blocks = (width / 4) * (height / 4);
            if (tier == 2u)
            {
                if (width != 1024 || height != 1024 || !refineEndpoint ||
                    GetAlphaThoroughIndirectKernels() == null ||
                    !EnsureUiPaletteThoroughIndirectLoaded(format, width, height, tier, joint, refineEndpoint))
                    return null;

                if (s_GlesCallerAlphaThoroughIndirect != null)
                    return s_GlesCallerAlphaThoroughIndirect;

                var thorough = new HdrArguments
                {
                    AlphaThoroughIndirect = true,
                    UiPalette = true
                };
                try
                {
                    thorough.AlphaThoroughWork = new ComputeBuffer(k_AlphaCompactHeaderWords + blocks, sizeof(uint), indirectType);
                    thorough.AlphaThoroughRoutes = new ComputeBuffer(k_AlphaThoroughUiRouteWords, sizeof(uint), indirectType);
                    thorough.UiPaletteQueue = new ComputeBuffer(k_UiPaletteQueueHeader + blocks, sizeof(uint), ComputeBufferType.Raw);
                    thorough.UiPaletteDispatch = new ComputeBuffer(k_UiPaletteIndirectWords, sizeof(uint), indirectType);
                    if (CanUseNaturalThorough(width, height, tier))
                    {
                        thorough.Buffer = new ComputeBuffer(k_NaturalProfileWords, sizeof(uint), indirectType);
                        thorough.SelectiveWork = new ComputeBuffer(k_NaturalQueueHeaderWords + 2 * blocks, sizeof(uint), indirectType);
                        thorough.FastRoute = new ComputeBuffer(k_NaturalQueueHeaderWords + blocks, sizeof(uint), indirectType);
                    }
                    s_GlesCallerAlphaThoroughIndirect = thorough;
                    return thorough;
                }
                catch
                {
                    thorough.AlphaThoroughWork?.Dispose();
                    thorough.AlphaThoroughRoutes?.Dispose();
                    thorough.UiPaletteQueue?.Dispose();
                    thorough.UiPaletteDispatch?.Dispose();
                    thorough.Buffer?.Dispose();
                    thorough.SelectiveWork?.Dispose();
                    thorough.FastRoute?.Dispose();
                    return null;
                }
            }

            if (tier != 1u || GetAlphaMediumIndirectKernels(tier) == null)
                return null;

            int workWords = k_AlphaCompactHeaderWords + blocks;
            if (s_GlesCallerAlphaMediumIndirect != null && HasCapacity(s_GlesCallerAlphaMediumIndirect.Buffer, workWords))
                return s_GlesCallerAlphaMediumIndirect;

            var medium = s_GlesCallerAlphaMediumIndirect ?? new HdrArguments();
            try
            {
                if (!HasCapacity(medium.Buffer, workWords))
                {
                    var work = new ComputeBuffer(workWords, sizeof(uint), indirectType);
                    medium.Buffer?.Dispose();
                    medium.Buffer = work;
                }
                if (medium.SelectiveWork == null)
                    medium.SelectiveWork = new ComputeBuffer(k_AlphaRouteWords, sizeof(uint), indirectType);
                s_GlesCallerAlphaMediumIndirect = medium;
                return medium;
            }
            catch
            {
                if (s_GlesCallerAlphaMediumIndirect == null)
                {
                    medium.Buffer?.Dispose();
                    medium.SelectiveWork?.Dispose();
                }
                return null;
            }
#else
            return null;
#endif
        }

        private static void ReleaseGlesCallerAlphaIndirect()
        {
            if (s_GlesCallerAlphaMediumIndirect != null)
            {
                s_GlesCallerAlphaMediumIndirect.Buffer?.Dispose();
                s_GlesCallerAlphaMediumIndirect.SelectiveWork?.Dispose();
                s_GlesCallerAlphaMediumIndirect = null;
            }
            if (s_GlesCallerAlphaThoroughIndirect != null)
            {
                s_GlesCallerAlphaThoroughIndirect.AlphaThoroughWork?.Dispose();
                s_GlesCallerAlphaThoroughIndirect.AlphaThoroughRoutes?.Dispose();
                s_GlesCallerAlphaThoroughIndirect.UiPaletteQueue?.Dispose();
                s_GlesCallerAlphaThoroughIndirect.UiPaletteDispatch?.Dispose();
                s_GlesCallerAlphaThoroughIndirect.Buffer?.Dispose();
                s_GlesCallerAlphaThoroughIndirect.SelectiveWork?.Dispose();
                s_GlesCallerAlphaThoroughIndirect.FastRoute?.Dispose();
                s_GlesCallerAlphaThoroughIndirect = null;
            }
        }

        internal sealed class AlphaMediumIndirectKernels
        {
            internal ComputeShader Shader;
            internal int Select, SelectAndPrepareGenerated, Scalar, Separable, Complete;
            internal int StripReset, StripScalar, StripSeparable, StripComplete;
            internal bool SupportsStrips => StripReset >= 0 && StripScalar >= 0 && StripSeparable >= 0 && StripComplete >= 0;
        }

        internal sealed class AlphaIndirectBuffers : IDisposable
        {
            internal readonly ComputeBuffer Work;
            internal readonly ComputeBuffer Routes;

            internal AlphaIndirectBuffers(int blocks)
            {
                Work = new ComputeBuffer(k_AlphaCompactHeaderWords + blocks, sizeof(uint),
                    ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                try
                {
                    Routes = new ComputeBuffer(k_AlphaRouteWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                }
                catch
                {
                    Work.Dispose();
                    throw;
                }
            }

            public void Dispose()
            {
                Work.Dispose();
                Routes.Dispose();
            }
        }

        private static AlphaMediumIndirectKernels GetAlphaMediumIndirectKernels(uint tier)
        {
#if UNITY_2022_3_OR_NEWER
            if (tier != 1u || Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                !SystemInfo.supportsIndirectArgumentsBuffer)
                return null;

            if (!s_AlphaIndirectLoadAttempted)
            {
                s_AlphaIndirectLoadAttempted = true;
                var shader = s_AlphaFourShader;
                var kernels = new AlphaMediumIndirectKernels
                {
                    Shader = shader,
                    Select = FindSupportedHdrKernel(shader, "SelectAlphaMediumIndirect"),
                    SelectAndPrepareGenerated = FindSupportedHdrKernel(shader, "SelectAlphaMediumAndGenerated"),
                    Scalar = FindSupportedHdrKernel(shader, "RouteScalarIndirect"),
                    Separable = FindSupportedHdrKernel(shader, "RouteSeparableIndirect"),
                    Complete = FindSupportedHdrKernel(shader, "CompleteAlphaMediumIndirect"),
                    StripReset = FindSupportedHdrKernel(shader, "ResetAlphaMediumIndirectStrip"),
                    StripScalar = FindSupportedHdrKernel(shader, "RouteScalarIndirectStrip"),
                    StripSeparable = FindSupportedHdrKernel(shader, "RouteSeparableIndirectStrip"),
                    StripComplete = FindSupportedHdrKernel(shader, "CompleteAlphaMediumIndirectStrip"),
                };
                if (kernels.Select >= 0 && kernels.Scalar >= 0 && kernels.Separable >= 0 && kernels.Complete >= 0)
                    s_AlphaMediumIndirectKernels = kernels;
            }
            return s_AlphaMediumIndirectKernels;
#else
            return null;
#endif
        }

        private static HdrArguments RentOwnedAlphaMediumArguments(Texture source, TextureType type, BlockSize block,
            uint tier, bool alphaWeight)
        {
            if (!(source is Texture2D) || SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                tier != 1u || !CanUseAlphaFour(source.graphicsFormat, source.width, source.height, 0, type,
                    alphaWeight, block, tier, k_ModeLdrRgba, true, out bool joint) || !joint ||
                GetAlphaMediumIndirectKernels(tier) == null)
                return null;

            return RentHdrArguments(k_AlphaCompactHeaderWords + (source.width / 4) * (source.height / 4), k_AlphaRouteWords);
        }

        private static AlphaMediumIndirectKernels GetAlphaThoroughIndirectKernels()
        {
#if UNITY_2022_3_OR_NEWER
            if (Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                !SystemInfo.supportsIndirectArgumentsBuffer)
                return null;

            if (!s_AlphaThoroughIndirectLoadAttempted)
            {
                s_AlphaThoroughIndirectLoadAttempted = true;
                var shader = s_AlphaFourShader;
                var kernels = new AlphaMediumIndirectKernels
                {
                    Shader = shader,
                    Select = FindSupportedHdrKernel(shader, "SelectAlphaMediumIndirect"),
                    Scalar = FindSupportedHdrKernel(shader, "RouteScalarIndirect"),
                    Separable = FindSupportedHdrKernel(shader, "RouteSeparableIndirect"),
                    Complete = FindSupportedHdrKernel(shader, "CompleteAlphaThoroughIndirect"),
                };
                if (kernels.Select >= 0 && kernels.Scalar >= 0 && kernels.Separable >= 0 && kernels.Complete >= 0)
                    s_AlphaThoroughIndirectKernels = kernels;
            }
            return s_AlphaThoroughIndirectKernels;
#else
            return null;
#endif
        }

        private static HdrArguments RentOwnedAlphaThoroughArguments(Texture source, TextureType type, BlockSize block,
            uint tier, bool alphaWeight)
        {
            if (!(source is Texture2D) || source.width != 1024 || source.height != 1024 || tier != 2u ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                !CanUseAlphaFour(source.graphicsFormat, source.width, source.height, 0, type,
                    alphaWeight, block, tier, k_ModeLdrRgba, true, out bool joint) || !joint ||
                !SupportsAlphaEndpointFour(source.graphicsFormat, type, alphaWeight, block,
                    tier, k_ModeLdrRgba, source.width, source.height) || GetAlphaThoroughIndirectKernels() == null)
                return null;

            int blocks = (source.width / 4) * (source.height / 4);
            int workWords = k_AlphaCompactHeaderWords + blocks;
            if (!CanUseNaturalThorough(source.width, source.height, tier))
                return RentHdrArguments(1, alphaThoroughWords: workWords);
            return RentHdrArguments(k_NaturalProfileWords, k_NaturalQueueHeaderWords + 2 * blocks,
                k_NaturalQueueHeaderWords + blocks, alphaThoroughWords: workWords);
        }

        private static void RecordAlphaThoroughIndirect(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int columns, int rows, uint mode,
            AstcGpuTimestamp timestamp, HdrArguments arguments, bool generatedFourTrials)
        {
            var counter = new RenderTargetIdentifier(s_AlphaFourCounter);
            var incumbent = new RenderTargetIdentifier(s_AlphaEndpointBlocks);
            var counterDescriptor = new RenderTextureDescriptor(2, 1, GraphicsFormat.R32_UInt, 0)
                { enableRandomWrite = true };
            cmd.GetTemporaryRT(s_AlphaFourCounter, counterDescriptor, FilterMode.Point);
            cmd.GetTemporaryRT(s_AlphaEndpointBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            RecordAlphaMediumIndirect(cmd, source, incumbent, counter, arguments.AlphaThoroughWork,
                arguments.AlphaThoroughRoutes, width, height, columns, rows, mode, timestamp,
                thoroughArguments: arguments);
            RecordAlphaEndpointFour(cmd, source, incumbent, output, width, height, 0, columns, rows, counter: counter);
            cmd.ReleaseTemporaryRT(s_AlphaEndpointBlocks);
            if (!generatedFourTrials)
                cmd.ReleaseTemporaryRT(s_AlphaFourCounter);
        }

        private static void RecordAlphaMediumIndirect(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, RenderTargetIdentifier counter, ComputeBuffer work, ComputeBuffer routes,
            int width, int height, int columns, int rows, uint mode, AstcGpuTimestamp timestamp,
            int stripY = -1, int fullHeight = 0, AlphaFourStripRoute stripRoute = null,
            HdrArguments thoroughArguments = null, HdrArguments generatedArguments = null)
        {
            bool strip = stripRoute != null;
            bool thorough = thoroughArguments != null;
            uint tier = thorough ? 2u : 1u;
            var kernels = thorough ? s_AlphaThoroughIndirectKernels :
                strip ? stripRoute.IndirectKernels : s_AlphaMediumIndirectKernels;
            var shader = kernels.Shader;
            var gradient = strip ? stripRoute.Gradient : s_GradientLeanShader;
            int gradientKernel = strip ? stripRoute.Lean : s_AlphaGradientEncode;
            int dense = thorough ? s_AlphaGradientFull : strip ? stripRoute.Resolve : s_AlphaGradientMed;
            int scalar = strip ? kernels.StripScalar : kernels.Scalar;
            int separable = strip ? kernels.StripSeparable : kernels.Separable;
            int complete = strip ? kernels.StripComplete : kernels.Complete;
            bool useNatural = strip ? stripRoute.Natural != null : CanUseNaturalMedium(tier);
            var gradientBlocks = new RenderTargetIdentifier(s_GradientBlocks);
            var descriptor = CreateBlockRTDescriptor(columns, rows);
            cmd.GetTemporaryRT(s_GradientBlocks, descriptor, FilterMode.Point);
            if (useNatural)
                cmd.GetTemporaryRT(s_AlphaFourWork, descriptor, FilterMode.Point);

            bool palette = thorough && thoroughArguments.UiPalette;
            int select = palette ? s_UiPaletteSelectIndirect :
                generatedArguments != null ? kernels.SelectAndPrepareGenerated : kernels.Select;
            int initializer = strip && stripY != 0 ? kernels.StripReset : select;
            if (initializer == select)
            {
                int classifyHeight = strip ? fullHeight : height;
                SetCommonUniforms(cmd, shader, width, classifyHeight, 0, columns, classifyHeight / 4, mode, true, false, tier);
                // The variant classifies the entire immutable source. Its indirect
                // branch grids still use the number of rows in this submission.
                if (strip)
                    cmd.SetComputeIntParam(shader, s_AlphaIndirectDispatchRows, rows);
                else
                    cmd.SetComputeIntParam(shader, s_AlphaIndirectDispatchRows, 0);
                cmd.SetComputeIntParam(shader, s_EnableSeparableAlpha, CanUseSeparableAlpha(tier) ? 1 : 0);
                cmd.SetComputeIntParam(shader, s_EnableNaturalMedium, useNatural ? 1 : 0);
                cmd.SetComputeTextureParam(shader, initializer, s_PropSourceTex, source);
            }
            else
            {
                SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, tier);
                cmd.SetComputeIntParam(shader, s_AlphaIndirectDispatchRows, 0);
            }
            cmd.SetComputeTextureParam(shader, initializer, s_AlphaFourCounter, counter);
            cmd.SetComputeBufferParam(shader, initializer, s_AlphaIndirectRouteWork, routes);
            cmd.SetComputeBufferParam(shader, initializer, s_AlphaIndirectWork, work);
            if (palette)
                BindUiPaletteSelector(cmd, shader, initializer, thoroughArguments);
            if (generatedArguments != null)
                BindNaturalGeneratedSelector(cmd, shader, initializer, generatedArguments);
            timestamp?.RecordStart(cmd);
            cmd.DispatchCompute(shader, initializer, 1, 1, 1);
            if (thorough && CanUseNaturalThorough(width, height, tier))
                RecordNaturalThorough(cmd, source, output, counter, width, height, columns, rows,
                    thoroughArguments.Buffer, thoroughArguments.SelectiveWork, thoroughArguments.FastRoute);

            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, mode, true, false, tier);
            if (strip)
                cmd.SetComputeIntParam(shader, s_PropSrcYOffset, stripY);
            RecordProducer(scalar, k_AlphaScalarDispatch);
            RecordProducer(separable, k_AlphaSeparableDispatch);

            if (useNatural)
            {
                var natural = strip ? stripRoute.Natural : s_NaturalMediumShader;
                int naturalEncode = strip ? stripRoute.NaturalEncode : s_NaturalMediumEncode;
                int naturalResolve = strip ? stripRoute.NaturalResolve : s_NaturalMediumResolve;
                var naturalWork = new RenderTargetIdentifier(s_AlphaFourWork);
                RecordNaturalMedium(cmd, natural, naturalEncode, naturalResolve, source, output,
                    counter, naturalWork, width, height, columns, rows, mode, stripY, routes);
                // Retain the ordinary final handling for entries that Natural did not fit.
                int naturalFallback = strip ? stripRoute.Compact : s_AlphaCompactMed;
                BindCompletion(naturalFallback);
                cmd.SetComputeTextureParam(shader, naturalFallback, s_AlphaFourWorkInput, naturalWork);
                cmd.DispatchCompute(shader, naturalFallback, routes, k_AlphaNaturalResolveDispatch);
                cmd.ReleaseTemporaryRT(s_AlphaFourWork);
            }

            SetCommonUniforms(cmd, gradient, width, height, 0, columns, rows, mode, true, false, tier);
            if (strip)
                cmd.SetComputeIntParam(gradient, s_PropSrcYOffset, stripY);
            cmd.SetComputeTextureParam(gradient, gradientKernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(gradient, gradientKernel, s_PropDestTex, gradientBlocks);
            cmd.SetComputeTextureParam(gradient, gradientKernel, s_GradientGateRead, counter);
            cmd.DispatchCompute(gradient, gradientKernel, routes, k_AlphaGradientDispatch);

            BindCompletion(dense);
            cmd.SetComputeTextureParam(shader, dense, s_GradientBlocks, gradientBlocks);
            cmd.DispatchCompute(shader, dense, routes, k_AlphaDenseDispatch);
            cmd.ReleaseTemporaryRT(s_GradientBlocks);

            BindCompletion(complete);
            cmd.SetComputeBufferParam(shader, complete, s_AlphaIndirectWorkInput, work);
            cmd.DispatchCompute(shader, complete, work, 0);
            if (palette)
                RecordUiPaletteThorough(cmd, source, output, counter, width, height, columns, rows, mode, thoroughArguments);

            void RecordProducer(int kernel, uint offset)
            {
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, output);
                cmd.SetComputeTextureParam(shader, kernel, s_AlphaFourCounter, counter);
                cmd.SetComputeBufferParam(shader, kernel, s_AlphaIndirectWork, work);
                cmd.DispatchCompute(shader, kernel, routes, offset);
            }

            void BindCompletion(int kernel)
            {
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, output);
                if (kernel != complete)
                    cmd.SetComputeTextureParam(shader, kernel, s_AlphaFourCounterInput, counter);
            }
        }

        private static readonly int s_AlphaIndirectDispatchRows = Shader.PropertyToID("_AlphaDispatchRows");
    }
}

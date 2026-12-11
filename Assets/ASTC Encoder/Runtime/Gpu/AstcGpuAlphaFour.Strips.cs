using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        // The selector writes both words. Later strips reset only the compact work count.
        internal sealed class AlphaFourStripRoute : System.IDisposable
        {
            internal readonly ComputeShader Alpha;
            internal readonly ComputeShader Gradient;
            internal readonly int Select, Reset, Route, Separable, Lean, Resolve, Compact;
            internal readonly int ResolveWidth, ResolveHeight;
            internal readonly uint Tier, Mode;
            internal readonly ComputeShader Endpoint;
            internal readonly int EndpointKernel;
            internal readonly ComputeShader Natural;
            internal readonly int NaturalEncode, NaturalResolve;
            internal readonly RenderTexture Counter;
            internal readonly AlphaMediumIndirectKernels IndirectKernels;
            internal readonly AlphaIndirectBuffers IndirectBuffers;
            private readonly NaturalThoroughStripBuffers m_NaturalThorough;

            internal void RecordNaturalThoroughStrip(CommandBuffer cmd, Texture2D source,
                RenderTargetIdentifier output, int height, int columns, int rows, int y)
            {
                if (m_NaturalThorough != null)
                    RecordNaturalThorough(cmd, source, output, Counter, source.width, height, columns, rows,
                        m_NaturalThorough.Profile, m_NaturalThorough.Dual, m_NaturalThorough.Fallback, y, source.height,
                        m_NaturalThorough);
            }

            internal AlphaFourStripRoute(ComputeShader alpha, ComputeShader gradient, int select, int reset,
                int route, int separable, int lean, int resolve, int compact, uint tier, uint mode,
                ComputeShader natural, int naturalEncode, int naturalResolve, RenderTexture counter,
                AlphaMediumIndirectKernels indirectKernels, AlphaIndirectBuffers indirectBuffers,
                int naturalThoroughStripBlocks, bool refineEndpoint)
            {
                Alpha = alpha;
                Gradient = gradient;
                Select = select;
                Reset = reset;
                Route = route;
                Separable = separable;
                Lean = lean;
                Resolve = resolve;
                Compact = compact;
                alpha.GetKernelThreadGroupSizes(resolve, out uint resolveWidth, out uint resolveHeight, out _);
                ResolveWidth = (int)resolveWidth;
                ResolveHeight = (int)resolveHeight;
                Tier = tier;
                Mode = mode;
                Endpoint = refineEndpoint ? s_AlphaEndpointShader : null;
                EndpointKernel = refineEndpoint ? s_AlphaEndpointRouted : -1;
                Natural = natural;
                NaturalEncode = naturalEncode;
                NaturalResolve = naturalResolve;
                Counter = counter;
                IndirectKernels = indirectKernels;
                IndirectBuffers = indirectBuffers;
                if (naturalThoroughStripBlocks > 0)
                {
                    try
                    {
                        m_NaturalThorough = new NaturalThoroughStripBuffers(naturalThoroughStripBlocks);
                    }
                    catch (System.Exception error) when (error is System.ArgumentException ||
                        error is System.InvalidOperationException || error is System.NotSupportedException || error is UnityException)
                    {
                        m_NaturalThorough = null;
                    }
                }
            }

            internal readonly bool IsFastGradient;
            internal readonly int FastAlphaEncode;

            internal AlphaFourStripRoute(ComputeShader shader, int select, int reset, int encode, int resolve,
                uint mode, RenderTexture counter, int alphaEncode)
            {
                IsFastGradient = true;
                Alpha = shader;
                Select = select;
                Reset = reset;
                Lean = encode;
                Resolve = resolve;
                Mode = mode;
                Counter = counter;
                FastAlphaEncode = alphaEncode;
            }

            public void Dispose()
            {
                IndirectBuffers?.Dispose();
                m_NaturalThorough?.Dispose();
                Object.Destroy(Counter);
            }
        }

        internal static bool TryCreateAlphaFourStripRoute(Texture2D source, AstcCompressOptions options, int stripHeight,
            out AlphaFourStripRoute route)
        {
            route = null;
            uint tier = MapQualityTier(options.Quality);
            uint mode = ResolveShaderMode(source.graphicsFormat, options.TextureType, out bool isSrgb, out _);
            if (tier == 0u && options.BlockSize == AstcEnumValues.Block4x4 && isSrgb &&
                UseLdrFour(source.graphicsFormat, options.TextureType, options.UseAlphaWeight, options.BlockSize) &&
                TryGetEncoderShader(0, false, tier, out var fastShader, out _, useLdrFour: true, isSrgb: true) &&
                CanUseFastGradient(fastShader, source.graphicsFormat, source.width, source.height, 0, mode))
            {
                if (s_FastGradientReset < 0 || s_FastGradientStripEncode < 0 || s_FastGradientStripResolve < 0)
                    return false;
                var scratch = new RenderTexture(FastGradientCounterDescriptor());
                if (!scratch.Create() || scratch.graphicsFormat != GraphicsFormat.R32_UInt)
                {
                    Object.Destroy(scratch);
                    return false;
                }
                bool adaptive = HasFastAlphaTextureRoute;
                route = new AlphaFourStripRoute(s_FastGradientShader,
                    adaptive ? s_FastAlphaTextureSelect : s_FastGradientSelect, s_FastGradientReset,
                    s_FastGradientStripEncode, s_FastGradientStripResolve, mode, scratch,
                    adaptive ? s_FastAlphaTextureStripEncode : -1);
                return true;
            }
            if (options.BlockSize != AstcEnumValues.Block4x4 || !isSrgb || (tier != 1u && tier != 2u) ||
                !UseLdrFour(source.graphicsFormat, options.TextureType, options.UseAlphaWeight, options.BlockSize))
                return true;

            if (!CanUseAlphaFour(source.graphicsFormat, source.width, source.height, 0, options.TextureType,
                    options.UseAlphaWeight, options.BlockSize, tier, mode, true, out bool joint))
            {
                // Devices with only the standalone gradient selector still use the whole-image job.
                return !TryGetEncoderShader(0, false, tier, out var shader, out _, useLdrFour: true) ||
                    !CanUseGradientFour(shader, source.graphicsFormat, source.width, source.height, 0, tier);
            }
            if (!joint)
                return false;

            var alpha = s_AlphaFourShader;
            var gradient = s_GradientLeanShader;
            int reset = FindSupportedHdrKernel(alpha, "ResetScalarStripCount");
            int routeKernel = FindSupportedHdrKernel(alpha, "RouteScalarBlocksStrip");
            int lean = FindSupportedHdrKernel(gradient, "EncodeLeanGradientJointStrip");
            int resolve = FindSupportedHdrKernel(alpha,
                tier == 1u ? "ResolveAlphaGradientMedStrip" : "ResolveAlphaGradientFullStrip");
            bool gles = SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
            int compact = gles ? FindSupportedHdrKernel(alpha,
                tier == 1u ? "CompleteAlphaCompactMedStrip" : "CompleteAlphaCompactFullStrip") : -1;
            bool useSeparable = CanUseSeparableAlpha(tier);
            bool useNatural = CanUseNaturalMedium(tier);
            int separable = useSeparable ? s_AlphaSeparableStrip : -1;
            if (reset < 0 || routeKernel < 0 || lean < 0 || resolve < 0 || (gles && compact < 0) ||
                (useSeparable && separable < 0) ||
                (useNatural && (s_NaturalMediumStripEncode < 0 || s_NaturalMediumStripResolve < 0)))
                return false;

            var descriptor = new RenderTextureDescriptor(2, 1, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
            var counter = new RenderTexture(descriptor);
            AlphaIndirectBuffers indirectBuffers = null;
            try
            {
                if (!counter.Create() || counter.graphicsFormat != GraphicsFormat.R32_UInt)
                    return false;

                var indirect = GetAlphaMediumIndirectKernels(tier);
                if (stripHeight > 0 && indirect?.SupportsStrips == true)
                {
                    try
                    {
                        indirectBuffers = new AlphaIndirectBuffers((source.width / 4) * (stripHeight / 4));
                    }
                    catch (System.Exception error) when (error is System.ArgumentException ||
                        error is System.InvalidOperationException || error is System.NotSupportedException || error is UnityException)
                    {
                        indirect = null;
                    }
                }
                route = new AlphaFourStripRoute(alpha, gradient, s_AlphaGradientSelect, reset, routeKernel,
                    separable, lean, resolve, compact, tier, mode,
                    useNatural ? s_NaturalMediumShader : null, s_NaturalMediumStripEncode, s_NaturalMediumStripResolve,
                    counter, indirect, indirectBuffers,
                    stripHeight > 0 && CanUseNaturalThorough(source.width, source.height, tier)
                        ? (source.width / 4) * (stripHeight / 4) : 0,
                    SupportsAlphaEndpointFour(source.graphicsFormat, options.TextureType, options.UseAlphaWeight,
                        options.BlockSize, tier, mode, source.width, stripHeight));
                return true;
            }
            finally
            {
                if (route == null)
                {
                    indirectBuffers?.Dispose();
                    Object.Destroy(counter);
                }
            }
        }

        internal static void RecordAlphaFourStrip(CommandBuffer cmd, Texture2D source, Texture2D destination,
            AlphaFourStripRoute route, int y, int height, ComputeBuffer capture = null)
        {
            var alpha = route.Alpha;
            var gradient = route.Gradient;
            int columns = source.width / 4, rows = height / 4;
            if (route.IsFastGradient)
            {
                var output = new RenderTargetIdentifier(s_PropTempBlocksRT);
                cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
                RecordFastGradient(cmd, alpha, route.Select, route.Reset, route.Lean, route.Resolve, source, output,
                    route.Counter, source.width, height, source.height, columns, rows, route.Mode, y, route.FastAlphaEncode);
                if (capture != null && !EnsureCopyShaderLoaded())
                    throw new System.InvalidOperationException("Could not load the ASTC strip capture shader.");
                CopyEncodedMip(cmd, -1, default, output, source.width, height, 0, columns, rows, route.Mode,
                    destination, 0, 0, 0, y, captureBlocks: capture);
                cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
                return;
            }
            if (route.IndirectBuffers != null)
            {
                var output = new RenderTargetIdentifier(s_PropTempBlocksRT);
                cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
                RecordAlphaMediumIndirect(cmd, source, output, route.Counter, route.IndirectBuffers.Work,
                    route.IndirectBuffers.Routes, source.width, height, columns, rows, route.Mode, null,
                    y, source.height, route);
                if (capture != null && !EnsureCopyShaderLoaded())
                    throw new System.InvalidOperationException("Could not load the ASTC strip capture shader.");
                CopyEncodedMip(cmd, -1, default, output, source.width, height, 0, columns, rows, route.Mode,
                    destination, 0, 0, 0, y, captureBlocks: capture);
                cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
                return;
            }
            if (y == 0)
            {
                SetCommonUniforms(cmd, alpha, source.width, source.height, 0, columns, source.height / 4,
                    route.Mode, true, false, route.Tier);
                cmd.SetComputeIntParam(alpha, s_EnableSeparableAlpha, route.Separable >= 0 ? 1 : 0);
                cmd.SetComputeIntParam(alpha, s_EnableNaturalMedium, route.Natural != null ? 1 : 0);
                cmd.SetComputeTextureParam(alpha, route.Select, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(alpha, route.Select, s_AlphaFourCounter, route.Counter);
                cmd.DispatchCompute(alpha, route.Select, 1, 1, 1);
            }
            else
            {
                cmd.SetComputeTextureParam(alpha, route.Reset, s_AlphaFourCounter, route.Counter);
                cmd.DispatchCompute(alpha, route.Reset, 1, 1, 1);
            }

            var blocks = new RenderTargetIdentifier(s_PropTempBlocksRT);
            var work = new RenderTargetIdentifier(s_AlphaFourWork);
            var lean = new RenderTargetIdentifier(s_GradientBlocks);
            var descriptor = CreateBlockRTDescriptor(columns, rows);
            cmd.GetTemporaryRT(s_PropTempBlocksRT, descriptor, FilterMode.Point);
            var finalBlocks = blocks;
            if (route.Endpoint != null)
            {
                cmd.GetTemporaryRT(s_AlphaEndpointBlocks, descriptor, FilterMode.Point);
                blocks = new RenderTargetIdentifier(s_AlphaEndpointBlocks);
            }
            cmd.GetTemporaryRT(s_AlphaFourWork, descriptor, FilterMode.Point);
            cmd.GetTemporaryRT(s_GradientBlocks, descriptor, FilterMode.Point);

            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            route.RecordNaturalThoroughStrip(cmd, source, blocks, height, columns, rows, y);
            SetStripUniforms(alpha);
            RecordAlphaBlockRoute(cmd, alpha, route.Route, source, blocks, route.Counter, work, groupsX, groupsY);
            if (route.Separable >= 0)
                RecordAlphaBlockRoute(cmd, alpha, route.Separable, source, blocks, route.Counter, work, groupsX, groupsY);
            if (route.Natural != null)
                RecordNaturalMedium(cmd, route.Natural, route.NaturalEncode, route.NaturalResolve, source, blocks,
                    route.Counter, work, source.width, height, columns, rows, route.Mode, y);

            SetStripUniforms(gradient);
            cmd.SetComputeTextureParam(gradient, route.Lean, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(gradient, route.Lean, s_PropDestTex, lean);
            cmd.SetComputeTextureParam(gradient, route.Lean, s_GradientGateRead, route.Counter);
            cmd.DispatchCompute(gradient, route.Lean, groupsX, groupsY, 1);

            bool compact = route.Compact >= 0;
            BindResolve(route.Resolve, !compact);
            cmd.SetComputeTextureParam(alpha, route.Resolve, s_GradientBlocks, lean);
            cmd.DispatchCompute(alpha, route.Resolve, (columns + route.ResolveWidth - 1) / route.ResolveWidth,
                (rows + route.ResolveHeight - 1) / route.ResolveHeight, 1);
            cmd.ReleaseTemporaryRT(s_GradientBlocks);
            if (compact)
            {
                BindResolve(route.Compact, true);
                cmd.DispatchCompute(alpha, route.Compact, (columns * rows + 63) / 64, 1, 1);
            }
            cmd.ReleaseTemporaryRT(s_AlphaFourWork);
            if (route.Endpoint != null)
            {
                RecordAlphaEndpointFour(cmd, route.Endpoint, route.EndpointKernel, source, blocks, finalBlocks,
                    source.width, height, 0, columns, rows, y, route.Counter);
                cmd.ReleaseTemporaryRT(s_AlphaEndpointBlocks);
            }

            if (capture != null && !EnsureCopyShaderLoaded())
                throw new System.InvalidOperationException("Could not load the ASTC strip capture shader.");
            CopyEncodedMip(cmd, -1, default, finalBlocks, source.width, height, 0, columns, rows, route.Mode,
                destination, 0, 0, 0, y, captureBlocks: capture);
            cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);

            void SetStripUniforms(ComputeShader shader)
            {
                SetCommonUniforms(cmd, shader, source.width, height, 0, columns, rows, route.Mode, true, false, route.Tier);
                cmd.SetComputeIntParam(shader, s_PropSrcYOffset, y);
            }

            void BindResolve(int kernel, bool useWork)
            {
                cmd.SetComputeTextureParam(alpha, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(alpha, kernel, s_PropDestTex, blocks);
                cmd.SetComputeTextureParam(alpha, kernel, s_AlphaFourCounterInput, route.Counter);
                if (useWork)
                    cmd.SetComputeTextureParam(alpha, kernel, s_AlphaFourWorkInput, work);
            }
        }
    }
}

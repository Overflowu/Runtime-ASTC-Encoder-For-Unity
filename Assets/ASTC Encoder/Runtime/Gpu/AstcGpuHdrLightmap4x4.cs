using System;
using System.Collections.Generic;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_HdrArgumentsLimit = 4;
        private const int k_LightmapArgumentsWords = 9;
        private const int k_ThoroughRouteWords = 10;
        private const uint k_LightmapDispatchOffset = 12;
        private const uint k_BrightTailDispatchOffset = 24;
        private static readonly int s_HdrRouteArguments = Shader.PropertyToID("_HdrRouteArgs");
        private static readonly int s_HdrRouteStripRows = Shader.PropertyToID("_HdrRouteStripRows");
        private static readonly int s_HdrThoroughStripBlocks = Shader.PropertyToID("_AstcHdrThoroughStripBlocks");
        private static readonly int s_LightmapSeed = Shader.PropertyToID("_AstcHdrLightmapSeed");
        private static readonly int s_LightmapMetadata = Shader.PropertyToID("_AstcSparseMetadata");
        private static readonly int s_LightmapMetadataInput = Shader.PropertyToID("_AstcSparseMetadataInput");
        private static readonly int s_LightmapRefined = Shader.PropertyToID("_AstcSpanBlocks");
        private static readonly int s_LightmapEndpointBlocks = Shader.PropertyToID("_AstcHdrLightmapEndpointBlocks");
        private static readonly int s_LightmapEndpointInput = Shader.PropertyToID("_AstcRefitInput");
        private static ComputeShader s_LightmapRoute, s_LightmapSparse, s_LightmapTail;
        private static int s_LightmapClassify, s_LightmapFit, s_LightmapRefine, s_LightmapApply;
        private static int s_LightmapQ12Fit, s_HdrEnvironmentClassify, s_HdrEnvironmentRefit, s_HdrLightmapRefit;
        private static ComputeShader s_HdrThoroughRefit;
        private static ComputeShader s_LightmapEndpointShader;
        private static int s_LightmapEndpointRefit = -1;
        private static int s_LightmapEndpointCopy = -1;
        private static bool s_LightmapLoadAttempted, s_LightmapSupported;

        internal sealed class HdrArguments
        {
            internal ComputeBuffer Buffer;
            internal ComputeBuffer SelectiveWork;
            internal ComputeBuffer FastRoute;
            internal ComputeBuffer HdrFastAlpha;
            internal ComputeBuffer AlphaThoroughWork;
            internal ComputeBuffer AlphaThoroughRoutes;
            internal ComputeBuffer NaturalGeneratedRoute;
            internal ComputeBuffer[] NaturalGeneratedFallback;
            internal bool AlphaThoroughIndirect;
            internal ComputeBuffer UiPaletteQueue, UiPaletteDispatch, UiPaletteProducerDispatch;
            internal bool UiPalette;
            internal GraphicsFence Fence;
            internal AstcGlesFenceTicket GlesFence;
            internal bool Reserved;
            internal bool Pending;
            internal bool Retire;
            internal bool Recover;
            internal bool Weathered;
        }

        private static readonly List<HdrArguments> s_HdrArguments = new List<HdrArguments>(k_HdrArgumentsLimit);

        internal static bool RequiresWholeHdrThorough(Texture source, TextureType type, BlockSize block,
            CompressQuality quality, bool alphaWeight)
        {
            return type == TextureType.Default && !alphaWeight && MapQualityTier(quality) == 2u &&
                Application.platform == RuntimePlatform.Android &&
                (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan ||
                 SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3) &&
                block == AstcEnumValues.Block4x4 && source.graphicsFormat == GraphicsFormat.R16G16B16A16_SFloat;
        }

        internal static HdrArguments RentQueuedHdrThoroughArguments(Texture source, BlockSize block)
        {
            return RentOwnedHdrArguments(source, block, 2u);
        }

        internal static bool CanUseOwnedHdrFastQueue(Texture source, AstcCompressOptions options) =>
            source is Texture2D && options.TextureType == TextureType.Default && !options.UseAlphaWeight &&
            options.BlockSize == AstcEnumValues.Block4x4 && MapQualityTier(options.Quality) == 0u &&
            source.graphicsFormat == GraphicsFormat.R16G16B16A16_SFloat &&
            IsHdrFastPhasesExtent(source.width, source.height) && SupportsGuardedMediumEnvironment();

        internal static HdrArguments RentQueuedHdrFastArguments(Texture source, BlockSize block)
        {
            if (!EnsureHdrFastLightmapLoaded() || !EnsureHdrFastPhasesLoaded())
                return null;
            var arguments = RentOwnedHdrArguments(source, block, 0u);
            int words = k_HdrFastQueueHeaderWords + (source.width / 4) * (source.height / 4);
            if (arguments != null && HasCapacity(arguments.Buffer, words) && HasCapacity(arguments.SelectiveWork, words) &&
                HasCapacity(arguments.HdrFastAlpha, words) && HasCapacity(arguments.FastRoute, k_HdrFastPhasesRouteWords))
                return arguments;
            ReleaseUnsubmittedHdrArguments(arguments);
            return null;
        }

        private static HdrArguments RentOwnedHdrArguments(Texture source, BlockSize block, uint tier)
        {
#if UNITY_2022_3_OR_NEWER
            if (Application.platform != RuntimePlatform.Android || !(source is Texture2D) ||
                (SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 && !SystemInfo.supportsGraphicsFence) ||
                !SystemInfo.supportsIndirectArgumentsBuffer)
                return null;
            if (tier == 0u)
                return RentHdrFastQueue(source, block);
            if (tier == 1u)
                return RentHdrSelectiveMedium(source, block);
            if (tier != 2u || block != AstcEnumValues.Block4x4 ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat ||
                ((source.width | source.height) & 3) != 0 || source.width / 4 > SystemInfo.maxTextureSize / 2)
                return null;
            long blocks = (long)(source.width / 4) * (source.height / 4);
            if (blocks < 256 || blocks > k_HdrBrightTailMaximumBlocks ||
                !CanUseHdrFourTiers(block, tier, k_ModeHdrRgba) ||
                s_HdrBrightTailReset < 0 || s_HdrBrightTailPrimary < 0 || s_HdrBrightTailApplyDirect < 0)
                return null;

            return EnsureHdrLightmapLoaded()
                ? RentHdrArguments(HasOptimizedHdrThorough ? k_ThoroughRouteWords : k_LightmapArgumentsWords)
                : null;
#else
            return null;
#endif
        }

        private static bool EnsureHdrLightmapLoaded()
        {
            if (!s_LightmapLoadAttempted)
            {
                s_LightmapLoadAttempted = true;
                s_LightmapRoute = Resources.Load<ComputeShader>("AstcHdr4LightmapRoute");
                s_LightmapSparse = Resources.Load<ComputeShader>("AstcHdr4LightmapSparse");
                s_LightmapTail = Resources.Load<ComputeShader>("AstcHdr4LightmapTail");
                s_LightmapClassify = FindSupportedHdrKernel(s_LightmapRoute, "ClassifyHdrRoute");
                s_LightmapFit = FindSupportedHdrKernel(s_LightmapSparse, "EncodeSparseMetadataTail");
                s_LightmapQ12Fit = FindSupportedHdrKernel(s_LightmapSparse, "EncodeSparseMetadataQ12");
                s_HdrEnvironmentClassify = FindSupportedHdrKernel(s_LightmapRoute, "ClassifyHdrEnvironment");
                s_HdrThoroughRefit = Resources.Load<ComputeShader>("AstcHdr4ThoroughRefit");
                s_HdrEnvironmentRefit = FindSupportedHdrKernel(s_HdrThoroughRefit, "RefitThoroughEnvironmentFast");
                s_HdrLightmapRefit = FindSupportedHdrKernel(s_HdrThoroughRefit, "RefitThoroughLightmapStable");
                s_LightmapRefine = FindSupportedHdrKernel(s_LightmapSparse, "RefineSparseQ32");
                s_LightmapApply = FindSupportedHdrKernel(s_LightmapTail, "RefineLightmapBlockDecode");
                s_LightmapEndpointShader = Resources.Load<ComputeShader>("AstcHdr4SelectiveMedium");
                s_LightmapEndpointRefit = FindSupportedHdrKernel(s_LightmapEndpointShader, "RefitHdrLightmapThorough");
                if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
                    s_LightmapEndpointCopy = FindSupportedHdrKernel(s_LightmapEndpointShader, "CopyRefinedHdrLightmap");
                s_LightmapSupported = s_LightmapClassify >= 0 && s_LightmapFit >= 0 &&
                    s_LightmapRefine >= 0 && s_LightmapApply >= 0;
            }
            return s_LightmapSupported;
        }

        internal static ComputeBuffer TryCreateHdrThoroughStripRoute(Texture2D source, int stripHeight)
        {
#if UNITY_2022_3_OR_NEWER
            int columns = source.width / 4;
            long stripBlocks = (long)columns * (stripHeight / 4);
            long imageBlocks = (long)columns * (source.height / 4);
            if ((stripHeight & 31) != 0 || stripBlocks < 256 || imageBlocks > k_HdrBrightTailMaximumBlocks ||
                columns > SystemInfo.maxTextureSize / 2 || !SystemInfo.supportsIndirectArgumentsBuffer ||
                !CanUseHdrFourTiers(AstcEnumValues.Block4x4, 2u, k_ModeHdrRgba) ||
                s_HdrBrightTailReset < 0 || s_HdrBrightTailPrimary < 0 || s_HdrBrightTailApplyDirect < 0 ||
                !EnsureHdrLightmapLoaded() || !HasOptimizedHdrThorough)
                return null;

            return new ComputeBuffer(k_ThoroughRouteWords, sizeof(uint),
                ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
#else
            return null;
#endif
        }

        internal static void RecordHdrThoroughStrip(CommandBuffer cmd, Texture2D source, RenderTexture strip,
            Texture2D destination, ComputeBuffer route, int y, ComputeBuffer capture = null)
        {
            if (!CanUseHdrFourTiers(AstcEnumValues.Block4x4, 2u, k_ModeHdrRgba) ||
                !EnsureHdrLightmapLoaded() || !HasOptimizedHdrThorough)
                throw new NotSupportedException("The HDR Thorough strip shaders are unavailable.");
            if (capture != null && !EnsureCopyShaderLoaded())
                throw new InvalidOperationException("Could not load the HDR strip capture shader.");

            int columns = strip.width / 4, rows = strip.height / 4;
            uint mode = ResolveShaderMode(source.graphicsFormat, TextureType.Default, out _, out _);
            if (y == 0)
                RecordHdrLightmapRoute(cmd, source, source.width, source.height, columns, source.height / 4,
                    mode, route, optimize: true, stripRows: rows);
            cmd.CopyTexture(source, 0, 0, 0, y, strip.width, strip.height, strip, 0, 0, 0, 0);
            var blocks = new RenderTargetIdentifier(s_HdrThoroughStripBlocks);
            cmd.GetTemporaryRT(s_HdrThoroughStripBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            RecordHdrFourTiers(cmd, strip, strip.graphicsFormat, blocks, strip.width, strip.height, 0, columns, rows,
                2u, mode, lightmapArguments: route, routeAlreadyRecorded: true);
            CopyEncodedMip(cmd, -1, strip, blocks, strip.width, strip.height, 0, columns, rows, mode,
                destination, 0, 0, 0, y, captureBlocks: capture);
            cmd.ReleaseTemporaryRT(s_HdrThoroughStripBlocks);
        }

        private static bool HasOptimizedHdrThorough => s_LightmapQ12Fit >= 0 &&
            s_HdrEnvironmentClassify >= 0 && s_HdrEnvironmentRefit >= 0 && s_HdrLightmapRefit >= 0;

        private static HdrArguments RentHdrArguments(int requiredWords, int selectiveWords = 0,
            int fastRouteWords = 0, int hdrFastAlphaWords = 0, int alphaThoroughWords = 0, int uiPaletteWords = 0)
        {
            PollHdrArguments();
            int alphaRouteWords = alphaThoroughWords == 0 ? 0 :
                uiPaletteWords == 0 ? k_AlphaRouteWords : k_AlphaThoroughUiRouteWords;
            bool uiSeparateGrid = uiPaletteWords != 0 && alphaThoroughWords == 0;
            bool gles = SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
            HdrArguments available = null;
            foreach (var entry in s_HdrArguments)
            {
                if (entry.Reserved || entry.Pending || entry.Retire || entry.Recover)
                    continue;
                available = entry;
                if (entry.Buffer.count >= requiredWords && HasCapacity(entry.SelectiveWork, selectiveWords) &&
                    HasCapacity(entry.FastRoute, fastRouteWords) && HasCapacity(entry.HdrFastAlpha, hdrFastAlphaWords) &&
                    HasCapacity(entry.AlphaThoroughWork, alphaThoroughWords) &&
                    HasCapacity(entry.AlphaThoroughRoutes, alphaRouteWords) &&
                    HasCapacity(entry.UiPaletteQueue, uiPaletteWords) &&
                    (uiPaletteWords == 0 || (entry.UiPaletteDispatch != null &&
                        (!uiSeparateGrid || entry.UiPaletteProducerDispatch != null))))
                    break;
            }
            if (available == null && s_HdrArguments.Count >= k_HdrArgumentsLimit)
                return null;

            var ticket = gles ? AstcGlesFenceTicket.TryCreate() : null;
            if (gles && ticket == null)
                return null;
            try
            {
                if (available == null || available.Buffer.count < requiredWords)
                {
                    var buffer = new ComputeBuffer(requiredWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                    if (available == null)
                    {
                        available = new HdrArguments();
                        s_HdrArguments.Add(available);
                    }
                    else
                        available.Buffer.Dispose();
                    available.Buffer = buffer;
                }
                if (!HasCapacity(available.SelectiveWork, selectiveWords))
                {
                    var work = new ComputeBuffer(selectiveWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                    available.SelectiveWork?.Dispose();
                    available.SelectiveWork = work;
                }
                if (!HasCapacity(available.FastRoute, fastRouteWords))
                {
                    var route = new ComputeBuffer(fastRouteWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                    available.FastRoute?.Dispose();
                    available.FastRoute = route;
                }
                if (!HasCapacity(available.HdrFastAlpha, hdrFastAlphaWords))
                {
                    var alpha = new ComputeBuffer(hdrFastAlphaWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                    available.HdrFastAlpha?.Dispose();
                    available.HdrFastAlpha = alpha;
                }
                if (!HasCapacity(available.AlphaThoroughWork, alphaThoroughWords))
                {
                    var work = new ComputeBuffer(alphaThoroughWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                    available.AlphaThoroughWork?.Dispose();
                    available.AlphaThoroughWork = work;
                }
                if (!HasCapacity(available.AlphaThoroughRoutes, alphaRouteWords))
                {
                    var routes = new ComputeBuffer(alphaRouteWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                    available.AlphaThoroughRoutes?.Dispose();
                    available.AlphaThoroughRoutes = routes;
                }
                if (!HasCapacity(available.UiPaletteQueue, uiPaletteWords))
                {
                    var queue = new ComputeBuffer(uiPaletteWords, sizeof(uint), ComputeBufferType.Raw);
                    available.UiPaletteQueue?.Dispose();
                    available.UiPaletteQueue = queue;
                }
                if (uiPaletteWords != 0 && available.UiPaletteDispatch == null)
                    available.UiPaletteDispatch = new ComputeBuffer(k_UiPaletteIndirectWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                if (uiSeparateGrid && available.UiPaletteProducerDispatch == null)
                    available.UiPaletteProducerDispatch = new ComputeBuffer(k_UiPaletteIndirectWords, sizeof(uint),
                        ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                available.UiPalette = uiPaletteWords != 0;
                available.AlphaThoroughIndirect = alphaThoroughWords != 0;
                available.GlesFence = ticket;
                available.Reserved = true;
                available.Weathered = false;
                return available;
            }
            catch (Exception error) when (error is ArgumentException || error is InvalidOperationException ||
                error is NotSupportedException || error is UnityException)
            {
                ticket?.Dispose();
                return null;
            }
        }

        private static bool HasCapacity(ComputeBuffer buffer, int words) =>
            words == 0 || (buffer != null && buffer.count >= words);

        private static void MarkHdrSubmitted(HdrArguments arguments)
        {
            arguments.Reserved = false;
            arguments.Pending = true;
            Application.onBeforeRender -= PollHdrArguments;
            Application.onBeforeRender += PollHdrArguments;
        }

        private static void RetireUncertainHdrSubmission(HdrArguments arguments)
        {
            // A submit exception may follow partial submission. A new fence on the
            // same graphics queue can retire the buffer even if its first fence was skipped.
            arguments.Reserved = false;
            arguments.Pending = false;
            arguments.Retire = arguments.Recover = true;
            Application.onBeforeRender -= PollHdrArguments;
            Application.onBeforeRender += PollHdrArguments;
        }

        private static void PollHdrArguments()
        {
            bool waiting = false;
            for (int i = s_HdrArguments.Count - 1; i >= 0; --i)
            {
                var entry = s_HdrArguments[i];
                if (entry.Reserved)
                {
                    waiting |= entry.Retire;
                    continue;
                }
                if (entry.Recover)
                {
                    try
                    {
                        using var fenceCommand = new CommandBuffer { name = "ASTC HDR argument retirement" };
                        RecordHdrFence(fenceCommand, entry);
                        Graphics.ExecuteCommandBuffer(fenceCommand);
                        entry.Pending = true;
                        entry.Recover = false;
                    }
                    catch (Exception error) when (error is InvalidOperationException ||
                        error is NotSupportedException || error is UnityException)
                    {
                        waiting = true;
                        continue;
                    }
                }
                try
                {
                    if (entry.Pending)
                    {
                        if (entry.GlesFence == null)
                            entry.Pending = !entry.Fence.passed;
                        else if (entry.GlesFence.Passed)
                        {
                            entry.GlesFence.Dispose();
                            entry.GlesFence = null;
                            entry.Pending = false;
                        }
                        else if (entry.GlesFence.Failed)
                        {
                            entry.GlesFence.Dispose();
                            entry.GlesFence = null;
                            entry.Pending = false;
                            entry.Retire = entry.Recover = true;
                        }
                    }
                }
                catch (InvalidOperationException)
                {
                    entry.Pending = false;
                    entry.Retire = entry.Recover = true;
                }
                if (entry.Pending || entry.Recover)
                {
                    waiting = true;
                    continue;
                }
                if (entry.Retire)
                {
                    entry.Buffer.Dispose();
                    entry.SelectiveWork?.Dispose();
                    entry.FastRoute?.Dispose();
                    entry.HdrFastAlpha?.Dispose();
                    entry.AlphaThoroughWork?.Dispose();
                    entry.AlphaThoroughRoutes?.Dispose();
                    entry.NaturalGeneratedRoute?.Dispose();
                    if (entry.NaturalGeneratedFallback != null)
                        foreach (ComputeBuffer queue in entry.NaturalGeneratedFallback)
                            queue.Dispose();
                    entry.UiPaletteQueue?.Dispose();
                    entry.UiPaletteDispatch?.Dispose();
                    entry.UiPaletteProducerDispatch?.Dispose();
                    s_HdrArguments.RemoveAt(i);
                }
            }
            if (waiting && SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
                AstcGlesFenceTicket.Pump();
            else if (!waiting)
                Application.onBeforeRender -= PollHdrArguments;
        }

        private static void ReleaseHdrArguments()
        {
            s_LightmapLoadAttempted = s_LightmapSupported = false;
            s_LightmapRoute = s_LightmapSparse = s_LightmapTail = null;
            s_HdrThoroughRefit = null;
            s_LightmapQ12Fit = s_HdrEnvironmentClassify = s_HdrEnvironmentRefit = s_HdrLightmapRefit = -1;
            s_LightmapEndpointShader = null;
            s_LightmapEndpointRefit = s_LightmapEndpointCopy = -1;
            s_HdrFastQueueLoadAttempted = false;
            s_HdrFastQueueShader = null;
            ReleaseHdrFastLightmap();
            ReleaseHdrFastPhases();
            s_SelectiveMediumLoadAttempted = false;
            s_SelectiveMediumShader = null;
            ReleaseHdrMediumStrip();
            s_MediumAtlasLoadAttempted = s_MediumAtlasSupported = false;
            Array.Clear(s_MediumAtlasShaders, 0, s_MediumAtlasShaders.Length);
            foreach (var entry in s_HdrArguments)
                entry.Retire = true;
            PollHdrArguments();
        }

        internal static void ExecuteOwnedCompression(CommandBuffer cmd, HdrArguments arguments,
            HdrArguments additional = null, HdrArguments queuedFast = null)
        {
            if (queuedFast != null)
                RecordHdrFence(cmd, queuedFast);
            if (arguments != null)
                RecordHdrFence(cmd, arguments);
            if (additional != null)
                RecordHdrFence(cmd, additional);
            try
            {
                Graphics.ExecuteCommandBuffer(cmd);
            }
            catch
            {
                if (arguments != null)
                    RetireUncertainHdrSubmission(arguments);
                if (additional != null)
                    RetireUncertainHdrSubmission(additional);
                if (queuedFast != null)
                    RetireUncertainHdrSubmission(queuedFast);
                throw;
            }
            if (arguments != null)
                MarkHdrSubmitted(arguments);
            if (additional != null)
                MarkHdrSubmitted(additional);
            if (queuedFast != null)
                MarkHdrSubmitted(queuedFast);
        }

        private static void RecordHdrFence(CommandBuffer cmd, HdrArguments arguments)
        {
            if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3)
            {
                arguments.GlesFence ??= AstcGlesFenceTicket.TryCreate() ??
                    throw new InvalidOperationException("The GLES HDR completion fence is unavailable.");
                arguments.GlesFence.Record(cmd);
            }
            else
                arguments.Fence = cmd.CreateGraphicsFence(GraphicsFenceType.CPUSynchronisation,
                    SynchronisationStageFlags.AllGPUOperations);
        }

#if ASTC_GPU_ACCEPTANCE
        private static HdrArguments RentOwnedLdrBenchmarkArguments(Texture2D source, BlockSize block, uint tier)
        {
            return RentOwnedWeatheredArguments(source, TextureType.Default, block, tier, false) ??
                (tier == 0u
                    ? RentOwnedFastGradientArguments(source, TextureType.Default, block, tier, false)
                    : RentOwnedAlphaMediumArguments(source, TextureType.Default, block, tier, false) ??
                        RentOwnedUiPaletteArguments(source, TextureType.Default, block, tier, false) ??
                        RentOwnedAlphaThoroughArguments(source, TextureType.Default, block, tier, false) ??
                        RentOwnedNaturalThoroughArguments(source, TextureType.Default, block, tier, false));
        }

        internal static bool SubmitOwnedLdrFourBenchmark(CommandBuffer cmd, Texture2D source,
            Texture2D destination, BlockSize block, CompressQuality quality, AstcGpuTimestamp timer, ComputeBuffer capture,
            RenderTexture sampleTarget)
        {
            uint tier = MapQualityTier(quality);
            var arguments = RentOwnedLdrBenchmarkArguments(source, block, tier);
            if (arguments == null)
                return false;

            try
            {
                Encode(cmd, source, destination, TextureType.Default, block, quality,
                    0, 0, 0, 0, false, timestamp: timer, captureBlocks: capture, hdrArguments: arguments);
                if (sampleTarget != null)
                    cmd.Blit(destination, sampleTarget);
                ExecuteOwnedCompression(cmd, arguments);
                return true;
            }
            finally
            {
                ReleaseUnsubmittedHdrArguments(arguments);
            }
        }

        internal static bool SubmitOwnedHdrMipBenchmark(CommandBuffer cmd, Texture2D source, Texture2D destination,
            BlockSize block, CompressQuality quality, AstcGpuTimestamp timer, CommandBuffer completion)
        {
            uint tier = MapQualityTier(quality);
            return SubmitOwnedMipBenchmark(cmd, source, destination, block, quality, timer, completion,
                () => RentOwnedHdrArguments(source, block, tier));
        }

        internal static bool SubmitOwnedLdrFourMipBenchmark(CommandBuffer cmd, Texture2D source,
            Texture2D destination, BlockSize block, CompressQuality quality, AstcGpuTimestamp timer, CommandBuffer completion)
        {
            uint tier = MapQualityTier(quality);
            return SubmitOwnedMipBenchmark(cmd, source, destination, block, quality, timer, completion,
                () => RentOwnedLdrBenchmarkArguments(source, block, tier));
        }

        private static bool SubmitOwnedMipBenchmark(CommandBuffer cmd, Texture2D source, Texture2D destination,
            BlockSize block, CompressQuality quality, AstcGpuTimestamp timer, CommandBuffer completion,
            Func<HdrArguments> rentArguments)
        {
            if (!CanUseDirectCompress(source, TextureType.Default, block, true, true,
                    out var format, out int mipCount, out bool generateMips, allowGlesTail: true) || !generateMips)
                throw new NotSupportedException("The source cannot generate a direct-copy ASTC mip chain.");
            if (destination.graphicsFormat != format || destination.mipmapCount != mipCount ||
                destination.width != source.width || destination.height != source.height)
                throw new ArgumentException("The destination does not match the generated ASTC mip chain.", nameof(destination));

            var arguments = rentArguments();
            HdrArguments mediumAtlas = null;
            AstcGlesMipTailTransfer tail = null;
            bool submitted = false;
            try
            {
                tail = CreateGlesTailTransfer(destination, block);
                mediumAtlas = RentMediumAtlas(source, TextureType.Default, block, MapQualityTier(quality),
                    false, mipCount, true, tail, arguments);
                PrepareOwnedGeneratedMedium(source, TextureType.Default, block, MapQualityTier(quality),
                    false, mipCount, true, tail, arguments);
                timer.RecordStart(cmd);
                RecordDirectCompressToTexture(cmd, source, destination, TextureType.Default, block, quality,
                    mipCount, false, true, tail, arguments, mediumAtlas);
                timer.RecordEnd(cmd);
                ExecuteOwnedCompression(cmd, arguments, mediumAtlas);
                submitted = true;
                timer.SetOwnedMipTail(tail);
                Graphics.ExecuteCommandBuffer(completion);
                return arguments != null;
            }
            finally
            {
                ReleaseUnsubmittedHdrArguments(arguments);
                ReleaseUnsubmittedHdrArguments(mediumAtlas);
                if (submitted)
                    tail?.Dispose();
                else
                    tail?.CancelUnsubmitted();
            }
        }

        internal static bool SubmitOwnedHdrBenchmark(CommandBuffer cmd, Texture2D source, Texture2D destination,
            BlockSize block, CompressQuality quality, AstcGpuTimestamp timer, ComputeBuffer capture)
        {
            var arguments = RentOwnedHdrArguments(source, block, MapQualityTier(quality));
            try
            {
                Encode(cmd, source, destination, TextureType.Default, block, quality, 0, 0, 0, 0, false,
                    timestamp: timer, captureBlocks: capture, hdrArguments: arguments);
                ExecuteOwnedCompression(cmd, arguments);
                return arguments != null;
            }
            finally
            {
                ReleaseUnsubmittedHdrArguments(arguments);
            }
        }
#endif

        internal static void ReleaseUnsubmittedHdrArguments(HdrArguments arguments)
        {
            if (arguments == null || arguments.Pending || arguments.Recover)
                return;
            arguments.Reserved = false;
            arguments.GlesFence?.Dispose();
            arguments.GlesFence = null;
        }

        private static void RecordHdrLightmapRoute(CommandBuffer cmd, RenderTargetIdentifier source, int width,
            int height, int columns, int rows, uint mode, ComputeBuffer arguments, bool optimize, int stripRows = 0)
        {
            SetCommonUniforms(cmd, s_LightmapRoute, width, height, 0, columns, rows, mode, false, false, 2u);
            cmd.SetComputeIntParam(s_LightmapRoute, s_HdrRouteStripRows, stripRows);
            cmd.SetComputeTextureParam(s_LightmapRoute, s_LightmapClassify, s_PropSourceTex, source);
            cmd.SetComputeBufferParam(s_LightmapRoute, s_LightmapClassify, s_HdrRouteArguments, arguments);
            cmd.DispatchCompute(s_LightmapRoute, s_LightmapClassify, 1, 1, 1);
            if (optimize)
            {
                cmd.SetComputeTextureParam(s_LightmapRoute, s_HdrEnvironmentClassify, s_PropSourceTex, source);
                cmd.SetComputeBufferParam(s_LightmapRoute, s_HdrEnvironmentClassify, s_HdrRouteArguments, arguments);
                cmd.DispatchCompute(s_LightmapRoute, s_HdrEnvironmentClassify, 1, 1, 1);
            }
        }

        private static void RecordHdrLightmapRefinement(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int columns, int rows, uint mode, ComputeBuffer arguments,
            bool optimize)
        {
            var seed = new RenderTargetIdentifier(s_LightmapSeed);
            var metadata = new RenderTargetIdentifier(s_LightmapMetadata);
            var refined = new RenderTargetIdentifier(s_LightmapRefined);
            cmd.GetTemporaryRT(s_LightmapSeed, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            cmd.GetTemporaryRT(s_LightmapMetadata, CreateBlockRTDescriptor(columns * 2, rows), FilterMode.Point);
            cmd.GetTemporaryRT(s_LightmapRefined, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);

            var sparse = s_LightmapSparse;
            int fit = optimize ? s_LightmapQ12Fit : s_LightmapFit;
            BindHdrFourPass(cmd, sparse, fit, source, seed, width, height, 0, columns, rows, 2u, mode);
            cmd.SetComputeTextureParam(sparse, fit, s_LightmapMetadata, metadata);
            cmd.DispatchCompute(sparse, fit, arguments, k_LightmapDispatchOffset);

            BindHdrFourPass(cmd, sparse, s_LightmapRefine, source, refined, width, height, 0, columns, rows, 2u, mode);
            cmd.SetComputeTextureParam(sparse, s_LightmapRefine, s_HdrFourPrimaryInput, seed);
            cmd.SetComputeTextureParam(sparse, s_LightmapRefine, s_LightmapMetadataInput, metadata);
            cmd.DispatchCompute(sparse, s_LightmapRefine, arguments, k_LightmapDispatchOffset);
            cmd.ReleaseTemporaryRT(s_LightmapSeed);

            var tail = s_LightmapTail;
            BindHdrFourPass(cmd, tail, s_LightmapApply, source, output, width, height, 0, columns, rows, 2u, mode);
            cmd.SetComputeTextureParam(tail, s_LightmapApply, s_LightmapRefined, refined);
            cmd.SetComputeTextureParam(tail, s_LightmapApply, s_LightmapMetadataInput, metadata);
            cmd.DispatchCompute(tail, s_LightmapApply, arguments, k_LightmapDispatchOffset);
            cmd.ReleaseTemporaryRT(s_LightmapRefined);
            cmd.ReleaseTemporaryRT(s_LightmapMetadata);
        }

        private static readonly int s_HdrThoroughRouteInput = Shader.PropertyToID("_HdrThoroughRouteArgs");

        private static void RecordHdrThoroughRefit(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier input, RenderTargetIdentifier output, int width, int height, int columns, int rows,
            uint mode, ComputeBuffer route)
        {
            var shader = s_HdrThoroughRefit;
            BindHdrFourPass(cmd, shader, s_HdrEnvironmentRefit, source, output, width, height, 0, columns, rows, 2u, mode);
            cmd.SetComputeTextureParam(shader, s_HdrEnvironmentRefit, s_LightmapEndpointInput, input);
            cmd.SetComputeBufferParam(shader, s_HdrEnvironmentRefit, s_HdrThoroughRouteInput, route);
            cmd.DispatchCompute(shader, s_HdrEnvironmentRefit, route, 0);

            BindHdrFourPass(cmd, shader, s_HdrLightmapRefit, source, output, width, height, 0, columns, rows, 2u, mode);
            cmd.SetComputeTextureParam(shader, s_HdrLightmapRefit, s_LightmapEndpointInput, input);
            cmd.DispatchCompute(shader, s_HdrLightmapRefit, route, k_LightmapDispatchOffset);
        }

        private static void RecordHdrLightmapEndpointRefit(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows,
            uint tier, uint mode, ComputeBuffer arguments)
        {
            if (s_LightmapEndpointRefit < 0)
                return;

            var shader = s_LightmapEndpointShader;
            if (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan)
            {
                BindHdrFourPass(cmd, shader, s_LightmapEndpointRefit, source, output,
                    width, height, sourceMip, columns, rows, tier, mode);
                cmd.DispatchCompute(shader, s_LightmapEndpointRefit, arguments, k_LightmapDispatchOffset);
            }
            else if (s_LightmapEndpointCopy >= 0)
            {
                // GLES cannot bind an RGBA32UI texture for image reads and writes in one kernel.
                var scratch = new RenderTargetIdentifier(s_LightmapEndpointBlocks);
                cmd.GetTemporaryRT(s_LightmapEndpointBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
                BindHdrFourPass(cmd, shader, s_LightmapEndpointRefit, source, scratch,
                    width, height, sourceMip, columns, rows, tier, mode);
                cmd.SetComputeTextureParam(shader, s_LightmapEndpointRefit, s_LightmapEndpointInput, output);
                cmd.DispatchCompute(shader, s_LightmapEndpointRefit, arguments, k_LightmapDispatchOffset);

                cmd.SetComputeTextureParam(shader, s_LightmapEndpointCopy, s_LightmapEndpointInput, scratch);
                cmd.SetComputeTextureParam(shader, s_LightmapEndpointCopy, s_PropDestTex, output);
                cmd.DispatchCompute(shader, s_LightmapEndpointCopy, arguments, k_LightmapDispatchOffset);
                cmd.ReleaseTemporaryRT(s_LightmapEndpointBlocks);
            }
        }
    }
}

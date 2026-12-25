using System;
using System.Collections.Generic;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Object = UnityEngine.Object;

namespace Aperture.Astcenc.Runtime
{
    public sealed partial class AstcCompressionQueue
    {
        private sealed class TiledJob
        {
            public PendingJob Job;
            public RenderTexture Strip;
            public RenderTexture Marker;
            public Texture2D Destination;
            public AstcGpuBackend.AlphaFourStripRoute AlphaRoute;
            public AstcGpuBackend.WeatheredStripRoute WeatheredRoute;
            public ComputeBuffer HdrThoroughRoute;
            public AstcGpuBackend.HdrMediumStripRoute HdrMediumRoute;
            public AstcGpuBackend.HdrFastCallerStripRoute HdrFastRoute;
            public ComputeShader StripShader;
            public int StripKernel;
            public int Height;
            public int NextY;
        }

        private TiledJob m_TiledJob;
        private readonly HashSet<TiledJob> m_RetiringTiledJobs = new HashSet<TiledJob>();
        private int m_LastStripFrame = -1;

        /// <summary>Optional, block-aligned strip height for immutable 2D 4x4 Mip 0 inputs.</summary>
        public int GpuStripHeight { get; set; }
        public int GpuStripsSubmitted { get; private set; }

        private bool TryScheduleStrip(AstcGpuTimestamp timestamp, out bool submitted)
        {
            submitted = false;
            if (m_TiledJob == null)
            {
                if (GpuStripHeight <= 0 || !TryPeekHighestPriority(m_GpuQueues, out PendingJob next) ||
                    next.CancellationToken.IsCancellationRequested)
                    return false;
                try
                {
                    if (!TryCreateTiledJob(next, out m_TiledJob))
                        return false;
                    DequeueHighestPriority(m_GpuQueues);
                }
                catch (Exception error)
                {
                    DequeueHighestPriority(m_GpuQueues);
                    next.SetException(error);
                    return true;
                }
            }
            if (m_LastStripFrame == Time.frameCount)
                return true;

            var active = m_TiledJob;
            if (active.Job.CancellationToken.IsCancellationRequested || active.Job.Source == null)
            {
                m_TiledJob = null;
                if (active.Job.CancellationToken.IsCancellationRequested)
                    active.Job.Cancel();
                else
                    active.Job.SetException(new InvalidOperationException("Tiled ASTC source was destroyed before delivery."));
                RetireAborted(active);
                return true;
            }

            using var cmd = new CommandBuffer { name = "ASTC queued source strip" };
            bool last = active.NextY + active.Height == active.Destination.height;
            try
            {
                Texture source = active.Job.Source;
                AstcCompressOptions options = active.Job.Options;
                timestamp?.RecordStart(cmd);
                if (active.HdrFastRoute != null)
                {
                    AstcGpuBackend.RecordHdrFastCallerStrip(cmd, (Texture2D)source, active.Strip, active.Destination,
                        active.HdrFastRoute, active.NextY);
                }
                else if (active.HdrMediumRoute != null)
                {
                    AstcGpuBackend.RecordHdrMediumStrip(cmd, (Texture2D)source, active.Strip, active.Destination,
                        active.HdrMediumRoute, active.NextY);
                }
                else if (active.HdrThoroughRoute != null)
                {
                    AstcGpuBackend.RecordHdrThoroughStrip(cmd, (Texture2D)source, active.Strip, active.Destination,
                        active.HdrThoroughRoute, active.NextY);
                }
                else if (active.WeatheredRoute != null)
                {
                    AstcGpuBackend.RecordWeatheredStrip(cmd, (Texture2D)source, active.Destination,
                        active.WeatheredRoute, active.NextY);
                }
                else if (active.AlphaRoute != null)
                {
                    AstcGpuBackend.RecordAlphaFourStrip(cmd, (Texture2D)source, active.Destination,
                        active.AlphaRoute, active.NextY, active.Height);
                }
                else if (active.StripShader != null)
                {
                    AstcGpuBackend.RecordLdrFourStrip(cmd, (Texture2D)source, active.Destination, options,
                        active.StripShader, active.StripKernel, active.NextY, active.Height);
                }
                else
                {
                    cmd.CopyTexture(source, 0, 0, 0, active.NextY, active.Strip.width, active.Height,
                        active.Strip, 0, 0, 0, 0);
                    Encoder.Encode(cmd, active.Strip, active.Destination, options.TextureType, options.BlockSize,
                        options.Quality, destY: active.NextY, useAlphaWeight: options.UseAlphaWeight);
                }
                timestamp?.RecordEnd(cmd);
                if (last)
                    RecordRetirement(cmd, active);
                Graphics.ExecuteCommandBuffer(cmd);
                active.NextY += active.Height;
                m_LastStripFrame = Time.frameCount;
                GpuStripsSubmitted++;
                submitted = true;
                if (last)
                    m_TiledJob = null;
            }
            catch (Exception error)
            {
                m_TiledJob = null;
                m_RetiringTiledJobs.Remove(active);
                active.Job.SetException(error);
                RetireAborted(active);
            }
            return true;
        }

        private bool TryCreateTiledJob(PendingJob job, out TiledJob active)
        {
            active = null;
            if (!job.OutputTexture || !(job.Source is Texture2D source) || source == null ||
                job.Options.BlockSize != AstcEnumValues.Block4x4 || job.Options.IncludeMipmaps || job.Options.GenerateMipmaps ||
                GpuStripHeight % 4 != 0 || source.width % 4 != 0 || source.height % GpuStripHeight != 0 ||
                GpuStripHeight >= source.height || !SystemInfo.supportsAsyncGPUReadback ||
                (SystemInfo.copyTextureSupport & CopyTextureSupport.TextureToRT) == 0 ||
#if UNITY_2023_2_OR_NEWER
                !SystemInfo.IsFormatSupported(source.graphicsFormat, GraphicsFormatUsage.Render) ||
#else
                !SystemInfo.IsFormatSupported(source.graphicsFormat, FormatUsage.Render) ||
#endif
                !AstcGpuBackend.CanUseDirectCompress(source, job.Options.TextureType, job.Options.BlockSize,
                    false, false, out GraphicsFormat targetFormat, out _, out _))
                return false;

            RenderTexture strip = null;
            Texture2D destination = null;
            RenderTexture marker = null;
            AstcGpuBackend.AlphaFourStripRoute alphaRoute = null;
            AstcGpuBackend.WeatheredStripRoute weatheredRoute = null;
            ComputeBuffer hdrRoute = null;
            AstcGpuBackend.HdrMediumStripRoute mediumRoute = null;
            AstcGpuBackend.HdrFastCallerStripRoute fastRoute = null;
            try
            {
                if (AstcGpuBackend.RequiresWholeHdrThorough(source, job.Options.TextureType, job.Options.BlockSize,
                    job.Options.Quality, job.Options.UseAlphaWeight))
                {
                    hdrRoute = AstcGpuBackend.TryCreateHdrThoroughStripRoute(source, GpuStripHeight);
                    if (hdrRoute == null)
                        return false;
                }
                if (AstcGpuBackend.RequiresHdrMediumStrips(source, job.Options, GpuStripHeight))
                {
                    mediumRoute = AstcGpuBackend.TryCreateHdrMediumStripRoute(source, GpuStripHeight);
                    if (mediumRoute == null)
                        return false;
                }
                if (AstcGpuBackend.RequiresHdrFastCallerStrips(source, job.Options, GpuStripHeight))
                {
                    fastRoute = AstcGpuBackend.TryCreateHdrFastCallerStripRoute(source);
                    if (fastRoute == null)
                        return false;
                }
                weatheredRoute = AstcGpuBackend.TryCreateWeatheredStripRoute(source, job.Options, GpuStripHeight);
                if (hdrRoute == null && mediumRoute == null && fastRoute == null && weatheredRoute == null &&
                    !AstcGpuBackend.TryCreateAlphaFourStripRoute(source, job.Options, GpuStripHeight, out alphaRoute))
                    return false;
                ComputeShader shader = null;
                int kernel = -1;
                bool direct = weatheredRoute != null || alphaRoute != null ||
                    AstcGpuBackend.TryGetLdrFourStrip(source, job.Options, out shader, out kernel);
                if (!direct || fastRoute != null)
                {
                    strip = new RenderTexture(new RenderTextureDescriptor(source.width, GpuStripHeight, source.graphicsFormat, 0));
                    if (!strip.Create() || strip.graphicsFormat != source.graphicsFormat)
                    {
                        Object.Destroy(strip);
                        hdrRoute?.Dispose();
                        mediumRoute?.Dispose();
                        fastRoute?.Dispose();
                        return false;
                    }
                }
                marker = new RenderTexture(4, 4, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
                if (!marker.Create())
                    throw new InvalidOperationException("Could not allocate a tiled ASTC completion marker.");
                destination = new Texture2D(source.width, source.height, targetFormat, TextureCreationFlags.None);
                destination.name = source.name;
                destination.Apply(false, true);
                active = new TiledJob
                {
                    Job = job, Strip = strip, Marker = marker, Destination = destination, Height = GpuStripHeight,
                    AlphaRoute = alphaRoute, WeatheredRoute = weatheredRoute, HdrThoroughRoute = hdrRoute,
                    HdrMediumRoute = mediumRoute, HdrFastRoute = fastRoute, StripShader = direct ? shader : null, StripKernel = kernel
                };
                return true;
            }
            catch
            {
                Object.Destroy(destination);
                Object.Destroy(marker);
                Object.Destroy(strip);
                alphaRoute?.Dispose();
                weatheredRoute?.Dispose();
                hdrRoute?.Dispose();
                mediumRoute?.Dispose();
                fastRoute?.Dispose();
                throw;
            }
        }

        private void RecordRetirement(CommandBuffer cmd, TiledJob active)
        {
            m_RetiringTiledJobs.Add(active);
            // The small readback fences resource lifetime. The ASTC texture stays on the GPU.
            cmd.Blit(active.Strip != null ? (Texture)active.Strip : active.Destination, active.Marker);
            cmd.RequestAsyncReadback(active.Marker, request => CompleteTiledJob(active, request.hasError));
        }

        private void RetireAborted(TiledJob active)
        {
            try
            {
                using var cmd = new CommandBuffer { name = "ASTC queued strip retirement" };
                RecordRetirement(cmd, active);
                Graphics.ExecuteCommandBuffer(cmd);
            }
            catch (Exception error)
            {
                active.Job.SetException(error);
                // Prior strips can still be using their buffers if submitting the marker fails.
                AsyncGPUReadback.Request(active.Marker, 0, request => CompleteTiledJob(active, true));
            }
        }

        private void CompleteTiledJob(TiledJob active, bool failed)
        {
            if (!m_RetiringTiledJobs.Remove(active))
                return;
            Object.Destroy(active.Strip);
            Object.Destroy(active.Marker);
            active.AlphaRoute?.Dispose();
            active.WeatheredRoute?.Dispose();
            active.HdrThoroughRoute?.Dispose();
            active.HdrMediumRoute?.Dispose();
            active.HdrFastRoute?.Dispose();
            if (m_Disposed || active.Job.CancellationToken.IsCancellationRequested)
                active.Job.Cancel();
            else if (failed)
                active.Job.SetException(new InvalidOperationException("The final ASTC strip did not complete."));
            if (!active.Job.TextureTcs.TrySetResult(active.Destination))
                Object.Destroy(active.Destination);
        }

#if ASTC_GPU_ACCEPTANCE
        public static ComputeBuffer CreateHdrThoroughStripReplay(Texture2D source, AstcCompressOptions options, int stripHeight)
        {
            return AstcGpuBackend.RequiresWholeHdrThorough(source, options.TextureType, options.BlockSize,
                options.Quality, options.UseAlphaWeight)
                ? AstcGpuBackend.TryCreateHdrThoroughStripRoute(source, stripHeight)
                : null;
        }

        public static void RecordHdrThoroughStripReplay(CommandBuffer cmd, Texture2D source, RenderTexture strip,
            Texture2D destination, ComputeBuffer route, int y, ComputeBuffer capture)
        {
            AstcGpuBackend.RecordHdrThoroughStrip(cmd, source, strip, destination, route, y, capture);
        }

        public static WeatheredStripReplay CreateWeatheredStripReplay(Texture2D source,
            AstcCompressOptions options, int stripHeight)
        {
            var route = AstcGpuBackend.TryCreateWeatheredStripRoute(source, options, stripHeight);
            return route != null ? new WeatheredStripReplay(source, route) : null;
        }

        public sealed class WeatheredStripReplay : IDisposable
        {
            private readonly Texture2D m_Source;
            private readonly AstcGpuBackend.WeatheredStripRoute m_Route;

            internal WeatheredStripReplay(Texture2D source, AstcGpuBackend.WeatheredStripRoute route)
            {
                m_Source = source;
                m_Route = route;
            }

            public void Record(CommandBuffer cmd, Texture2D destination, int y, ComputeBuffer capture) =>
                AstcGpuBackend.RecordWeatheredStrip(cmd, m_Source, destination, m_Route, y, capture);

            public void Dispose() => m_Route.Dispose();
        }

        public static AlphaStripReplay CreateAlphaStripReplay(Texture2D source, AstcCompressOptions options, int stripHeight = 0)
        {
            if (!AstcGpuBackend.TryCreateAlphaFourStripRoute(source, options, stripHeight, out var route))
                throw new NotSupportedException("The whole-image alpha and gradient route cannot be replayed as strips.");
            return route != null ? new AlphaStripReplay(source, route) : null;
        }

        public sealed class AlphaStripReplay : IDisposable
        {
            private readonly Texture2D m_Source;
            private readonly AstcGpuBackend.AlphaFourStripRoute m_Route;

            internal AlphaStripReplay(Texture2D source, AstcGpuBackend.AlphaFourStripRoute route)
            {
                m_Source = source;
                m_Route = route;
            }

            public void Record(CommandBuffer cmd, Texture2D destination, int y, int height, ComputeBuffer capture) =>
                AstcGpuBackend.RecordAlphaFourStrip(cmd, m_Source, destination, m_Route, y, height, capture);

            public void Dispose() => m_Route.Dispose();
        }
#endif

        private void CancelTiledJobs()
        {
            foreach (var active in m_RetiringTiledJobs)
                active.Job.Cancel();
            if (m_TiledJob == null)
                return;
            var staged = m_TiledJob;
            m_TiledJob = null;
            staged.Job.Cancel();
            RetireAborted(staged);
        }
    }
}

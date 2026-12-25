#if (UNITY_ANDROID || UNITY_OPENHARMONY) && !UNITY_EDITOR && ASTC_GPU_ACCEPTANCE
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Encoder = Aperture.Astcenc.Runtime.Encoder;
using Object = UnityEngine.Object;

internal static partial class AstcAcceptancePlayer
{
    [Serializable]
    private sealed class TiledStreamingResult
    {
        public string Boundary = "per-frame-strip-from-source-encode-and-direct-copy";
        public string Synchronization = "single-terminal-4x4-dummy-readback-per-job";
        public int StripHeight, StripsPerJob, MinimumSamplesPerStrip = 2, WarmupJobs = 1;
        public int ThermalStart, ThermalMax, RejectedSamples;
        public bool CancellationVerified, CacheReleaseVerified;
        public string Failure, ReplayArtifact, ReplaySha256, UntiledSha256;
        public string QueuedVisualSha256, UntiledVisualSha256, QueuedTailSha256, UntiledTailSha256;
        public List<double> FrameMs = new List<double>();
        public List<int> SampledJob = new List<int>(), SampledStrip = new List<int>(), SampledFrame = new List<int>();
        public List<int> SubmittedFrames = new List<int>(), FramesToDelivery = new List<int>();
        public List<double> DeliveryMs = new List<double>();
    }

    private static bool WantsTiledStreaming(Config config, Row row)
    {
        return config.TiledStreamingStripHeight != 0 &&
               (string.IsNullOrEmpty(config.TiledStreamingTier) || config.TiledStreamingTier == row.Quality);
    }

    private static async Task MeasureTiledStreaming(Config config, Row row, Texture2D source, AstcCompressOptions options,
        string output, AcceptanceThermalMonitor power)
    {
        const int jobLimit = 12;
        int stripHeight = config.TiledStreamingStripHeight;
        var result = new TiledStreamingResult { StripHeight = stripHeight };
        row.TiledStreaming = result;
        if ((stripHeight != 8 && stripHeight != 16 && stripHeight != 32) || config.BlockWidth != 4 || config.BlockHeight != 4 ||
            source.width != 1024 || source.height != 1024 ||
            (SystemInfo.copyTextureSupport & CopyTextureSupport.TextureToRT) == 0 || !Encoder.SupportsGpuDirectCopy(source, options))
        {
            result.Failure = "The streaming measurement requires a supported strip height and a direct-copy 1024x1024 ASTC 4x4 fixture.";
            return;
        }

        int tileCount = source.height / stripHeight;
        result.StripsPerJob = tileCount;
        result.ThermalStart = result.ThermalMax = power.GetCurrentThermalStatus();
        var coverage = new int[tileCount];
        int expectedBytes = (source.width / 4) * (source.height / 4) * 16;
        using var queue = new AstcCompressionQueue { GpuStripHeight = stripHeight };
        using var cmd = new CommandBuffer { name = "ASTC standard tiled verification" };
        bool srgbThorough = source.graphicsFormat == GraphicsFormat.R8G8B8A8_SRGB &&
            config.IncludeMips && options.Quality == CompressQuality.Thorough;
        bool verifyCacheRelease = options.TextureType == TextureType.Default && !options.UseAlphaWeight &&
            (source.graphicsFormat == GraphicsFormat.R8G8B8A8_UNorm || srgbThorough);
        Texture2D warmup = null, measured = null, direct = null, replay = null;
        RenderTexture strip = null;
        AstcCompressionQueue.AlphaStripReplay alphaReplay = null;
        AstcCompressionQueue.WeatheredStripReplay weatheredReplay = null;
        ComputeBuffer hdrReplay = null;
        try
        {
            CheckThermal();
            using (var cancellation = new CancellationTokenSource())
            {
                var cancelled = queue.EnqueueToTexture(source, options, cancellationToken: cancellation.Token);
                await WaitTiledFrame();
                int before = queue.GpuStripsSubmitted;
                queue.ProcessFrame();
                if (queue.GpuStripsSubmitted != before + 1 || cancelled.IsCompleted)
                    throw new InvalidOperationException("Cancellation probe did not submit a partial strip job.");
                cancellation.Cancel();
                await WaitTiledFrame();
                queue.ProcessFrame();
                result.CancellationVerified = cancelled.IsCanceled;
                if (!result.CancellationVerified)
                    throw new InvalidOperationException("Cancelled tiled job published its destination.");
            }

            warmup = await RunJob(-1);
            if (!verifyCacheRelease)
            {
                Object.Destroy(warmup);
                warmup = null;
            }
            for (int job = 0; job < jobLimit && coverage.Any(count => count < result.MinimumSamplesPerStrip); job++)
            {
                Object.Destroy(measured);
                measured = await RunJob(job);
            }
            if (coverage.Any(count => count != result.MinimumSamplesPerStrip))
                throw new InvalidOperationException("GPU timestamps did not cover every strip position twice.");

            direct = Destination();
            replay = Destination();
            hdrReplay = AstcCompressionQueue.CreateHdrThoroughStripReplay(source, options, stripHeight);
            if (hdrReplay == null)
            {
                weatheredReplay = AstcCompressionQueue.CreateWeatheredStripReplay(source, options, stripHeight);
                if (weatheredReplay == null)
                    alphaReplay = AstcCompressionQueue.CreateAlphaStripReplay(source, options, stripHeight);
            }
            using var fullCapture = new ComputeBuffer(expectedBytes / 16, 16);
            using var stripCapture = new ComputeBuffer((source.width / 4) * (stripHeight / 4), 16);
            byte[] untiled = Capture(direct, 0, fullCapture, false);
            result.UntiledSha256 = Hash(untiled);
            if (result.UntiledSha256 != (hdrReplay != null ? row.HdrOwnedRawSha256 : row.RawSha256))
                throw new InvalidDataException("The untiled verification encode differs from the standard reference bytes.");
            result.QueuedVisualSha256 = Hash(Sample(measured, source.height));
            result.UntiledVisualSha256 = Hash(Sample(direct, source.height));
            result.QueuedTailSha256 = Hash(Sample(measured, stripHeight));
            result.UntiledTailSha256 = Hash(Sample(direct, stripHeight));
            if (warmup != null)
            {
                result.CacheReleaseVerified = Hash(Sample(warmup, source.height)) == result.UntiledVisualSha256;
                if (!result.CacheReleaseVerified)
                    throw new InvalidDataException("Releasing encoder caches during a tiled job changed the delivered texture.");
            }

            byte[] replayBytes = new byte[expectedBytes];
            for (int y = 0; y < source.height; y += stripHeight)
            {
                byte[] blocks = Capture(replay, y, stripCapture, true);
                if (blocks.Length != stripCapture.count * 16)
                    throw new InvalidDataException("The strip replay returned an unexpected number of bytes.");
                Buffer.BlockCopy(blocks, 0, replayBytes, y / 4 * (source.width / 4) * 16, blocks.Length);
            }
            result.ReplayArtifact = row.ArtifactId + ".tiled-replay.astc.raw";
            result.ReplaySha256 = Hash(replayBytes);
            File.WriteAllBytes(Path.Combine(output, result.ReplayArtifact), replayBytes);
            if (result.ReplaySha256 != result.UntiledSha256 || result.QueuedVisualSha256 != result.UntiledVisualSha256 ||
                result.QueuedTailSha256 != result.UntiledTailSha256)
                throw new InvalidDataException("Tiled output samples or strip replay bytes differ from the full encode.");
        }
        catch (Exception error)
        {
            result.Failure = error.Message;
        }
        finally
        {
            Object.Destroy(warmup);
            Object.Destroy(measured);
            Object.Destroy(direct);
            Object.Destroy(replay);
            Object.Destroy(strip);
            alphaReplay?.Dispose();
            weatheredReplay?.Dispose();
            hdrReplay?.Dispose();
        }

        void CheckThermal()
        {
            result.ThermalMax = Math.Max(result.ThermalMax, power.GetCurrentThermalStatus());
            if (result.ThermalMax >= ModerateThermalStatus)
                throw new InvalidOperationException($"Tiled streaming reached thermal status {result.ThermalMax}.");
        }

        async Task<Texture2D> RunJob(int job)
        {
            int queuedFrame = Time.frameCount;
            long started = Stopwatch.GetTimestamp();
            int firstStrip = queue.GpuStripsSubmitted;
            var delivery = queue.EnqueueToTexture(source, options);
            AstcGpuTimestamp pending = null;
            int pendingIndex = -1, pendingFrame = -1;
            int observedFrame = -1;
            long observedTime = 0;
            try
            {
                while (!delivery.IsCompleted || pending != null)
                {
                    await WaitTiledFrame();
                    if (delivery.IsCompleted && observedFrame < 0)
                    {
                        observedFrame = Time.frameCount;
                        observedTime = Stopwatch.GetTimestamp();
                    }
                    CheckThermal();
                    if (Time.frameCount - queuedFrame > tileCount + 120)
                        throw new InvalidOperationException("Tiled queue job exceeded the configured frame watchdog.");
                    if (pending != null && pending.TryPoll(out var sample, out bool disjoint))
                    {
                        if (disjoint)
                            result.RejectedSamples++;
                        else
                        {
                            coverage[pendingIndex]++;
                            result.SampledJob.Add(job);
                            result.SampledStrip.Add(pendingIndex);
                            result.SampledFrame.Add(pendingFrame);
                            result.FrameMs.Add(sample.TotalMs);
                        }
                        pending = null;
                    }
                    int index = queue.GpuStripsSubmitted - firstStrip;
                    if (index == tileCount)
                        continue;
                    if (delivery.IsCompleted)
                        throw new InvalidOperationException("Tiled queue completed before all strips were submitted.");
                    if (job >= 0 && pending == null && coverage[index] < result.MinimumSamplesPerStrip)
                    {
                        pending = new AstcGpuTimestamp(measureCopyPhase: false);
                        if (!pending.RecordQueueFrame(queue))
                            throw new InvalidOperationException("Queue failed to submit its timed strip.");
                        pendingIndex = index;
                        pendingFrame = Time.frameCount;
                    }
                    else
                        queue.ProcessFrame();
                    if (queue.GpuStripsSubmitted - firstStrip != index + 1)
                        throw new InvalidOperationException("Queue did not submit one strip in this frame.");
                    if (verifyCacheRelease && job == -1 && index == 0)
                        Encoder.ReleaseGpuCache();
                    if (job >= 0)
                        result.SubmittedFrames.Add(Time.frameCount);
                }
                var texture = await delivery;
                if (texture == null)
                    throw new InvalidOperationException("Tiled queue returned no texture.");
                if (job >= 0)
                {
                    result.FramesToDelivery.Add((observedFrame >= 0 ? observedFrame : Time.frameCount) - queuedFrame);
                    result.DeliveryMs.Add(Milliseconds(started, observedFrame >= 0 ? observedTime : Stopwatch.GetTimestamp()));
                }
                return texture;
            }
            catch
            {
                if (delivery.IsCompletedSuccessfully)
                    Object.Destroy(delivery.Result);
                throw;
            }
        }

        Texture2D Destination()
        {
            var format = Encoder.GetTargetAstcFormat(source.graphicsFormat, options.BlockSize, options.TextureType);
            var texture = new Texture2D(source.width, source.height, format, TextureCreationFlags.None);
            texture.Apply(false, true);
            return texture;
        }

        byte[] Capture(Texture2D target, int y, ComputeBuffer capture, bool region)
        {
            cmd.Clear();
            AstcGpuTimestamp timer = null;
            bool submitted = false;
            if (!region)
            {
                timer = new AstcGpuTimestamp(measureCopyPhase: false);
                if (hdrReplay != null)
                {
                    if (!AstcGpuTimestamp.SubmitOwnedHdrBenchmark(cmd, source, target, options.BlockSize,
                            options.Quality, timer, capture))
                        throw new InvalidOperationException("The untiled HDR reference did not use the full-image route.");
                    submitted = true;
                }
                else if (options.TextureType == TextureType.Default && !options.UseAlphaWeight &&
                    (source.graphicsFormat == GraphicsFormat.R8G8B8A8_UNorm || srgbThorough))
                    submitted = timer.SubmitOwnedLdrFourBenchmark(cmd, source, target, options.BlockSize,
                        options.Quality, capture, null);
                if (!submitted)
                    timer.RecordEncode(cmd, source, target, options.TextureType, options.BlockSize, options.Quality, capture);
            }
            else if (hdrReplay != null)
            {
                EnsureReplayStrip();
                AstcCompressionQueue.RecordHdrThoroughStripReplay(cmd, source, strip, target, hdrReplay, y, capture);
            }
            else if (weatheredReplay != null)
            {
                weatheredReplay.Record(cmd, target, y, capture);
            }
            else if (alphaReplay != null)
            {
                alphaReplay.Record(cmd, target, y, stripHeight, capture);
            }
            else if (!AstcGpuTimestamp.TryRecordLdrStripForProbe(cmd, source, target, options, y, stripHeight, capture))
            {
                EnsureReplayStrip();
                cmd.CopyTexture(source, 0, 0, 0, y, source.width, stripHeight, strip, 0, 0, 0, 0);
                timer = new AstcGpuTimestamp(measureCopyPhase: false);
                timer.RecordEncodeRegion(cmd, strip, target, options.TextureType, options.BlockSize, options.Quality, y, capture);
            }
            if (!submitted)
                Graphics.ExecuteCommandBuffer(cmd);
            var read = AsyncGPUReadback.Request(capture);
            read.WaitForCompletion();
            if (read.hasError)
                throw new InvalidDataException("ASTC verification readback failed.");
            timer?.TryRead(out _);
            return read.GetData<byte>().ToArray();
        }

        void EnsureReplayStrip()
        {
            if (strip != null)
                return;
            strip = new RenderTexture(new RenderTextureDescriptor(source.width, stripHeight, source.graphicsFormat, 0));
            if (!strip.Create() || strip.graphicsFormat != source.graphicsFormat)
                throw new InvalidOperationException("Could not create a source-format replay strip.");
        }

        byte[] Sample(Texture2D texture, int height)
        {
            var format = config.SourceProfile == "hdr" ? RenderTextureFormat.ARGBHalf : RenderTextureFormat.ARGB32;
            var target = RenderTexture.GetTemporary(source.width, height, 0, format, RenderTextureReadWrite.Linear);
            try
            {
                cmd.Clear();
                float fraction = (float)height / source.height;
                cmd.Blit(texture, target, new Vector2(1f, fraction), new Vector2(0f, 1f - fraction));
                Graphics.ExecuteCommandBuffer(cmd);
                var read = AsyncGPUReadback.Request(target);
                read.WaitForCompletion();
                if (read.hasError)
                    throw new InvalidDataException("Queued texture sample readback failed.");
                return read.GetData<byte>().ToArray();
            }
            finally
            {
                cmd.Clear();
                RenderTexture.ReleaseTemporary(target);
            }
        }
    }

    private static async Task WaitTiledFrame()
    {
        int frame = Time.frameCount;
        do
            await Task.Yield();
        while (frame == Time.frameCount);
    }
}
#endif

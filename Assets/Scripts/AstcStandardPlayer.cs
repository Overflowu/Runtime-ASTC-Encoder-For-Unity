#if UNITY_ANDROID && !UNITY_EDITOR && ASTC_GPU_ACCEPTANCE
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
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
    private const int StandardSamples = 21;
    private const int ArmThreadCount = 4;

    private static async Task<Report> RunStandard(Config config, byte[] input, string output)
    {
        int blockIndex = Array.FindIndex(Formats,
            format => GraphicsFormatUtility.GetBlockWidth(format) == config.BlockWidth);
        string api = SystemInfo.graphicsDeviceType.ToString();
        if (config.Size != 1024 || blockIndex < 0 || config.BlockHeight != config.BlockWidth ||
            config.ExpectedApi != api || !SystemInfo.supportsAsyncGPUReadback)
            throw new InvalidDataException("Invalid standard benchmark size, block, API or readback support.");

        if ((config.TiledStreamingStripHeight != 0 &&
             ((config.TiledStreamingStripHeight != 8 && config.TiledStreamingStripHeight != 16 &&
               config.TiledStreamingStripHeight != 32) ||
              config.BlockWidth != 4 || config.BlockHeight != 4 || config.ProbeMipCopy)) ||
            (!string.IsNullOrEmpty(config.TiledStreamingTier) &&
             (config.TiledStreamingStripHeight == 0 || !Array.Exists(Tiers, tier => tier.ToString() == config.TiledStreamingTier))))
            throw new InvalidDataException("Invalid opt-in 16-row streaming configuration.");

        bool hdr = config.SourceProfile == "hdr";
        bool srgb = config.SourceProfile == "srgb";
        bool ownedNaturalThorough = srgb && blockIndex == 0 && config.Category == "natural";
        if (string.IsNullOrEmpty(config.Fixture))
            throw new InvalidDataException("Missing standard benchmark fixture.");
        bool alpha = config.Fixture.EndsWith("-rgba", StringComparison.Ordinal);
        bool sparkAvailable = blockIndex == 0 && !hdr;
        var block = Blocks[blockIndex];
        var textureType = config.Category == "normal" ? TextureType.Normal : TextureType.Default;
        var sourceFormat = config.SourceProfile switch
        {
            "hdr" => GraphicsFormat.R16G16B16A16_SFloat,
            "srgb" => GraphicsFormat.R8G8B8A8_SRGB,
            "linear" => GraphicsFormat.R8G8B8A8_UNorm,
            _ => throw new InvalidDataException("Invalid standard benchmark color profile.")
        };
        var destinationFormat = hdr
            ? GraphicsFormatUtility.GetGraphicsFormat(HdrFormat(blockIndex), false)
            : srgb ? GraphicsFormatUtility.GetSRGBFormat(Formats[blockIndex]) : Formats[blockIndex];
        var sparkFormat = alpha ? SparkFormat.ASTC_4x4_RGBA : SparkFormat.ASTC_4x4_RGB;
        int columns = (config.Size + config.BlockWidth - 1) / config.BlockWidth;
        int destinationSize = columns * config.BlockWidth;
        var report = new Report
        {
            Suite = "standard",
            Api = api,
            Device = SystemInfo.graphicsDeviceName,
            DeviceModel = SystemInfo.deviceModel,
            GraphicsDeviceVersion = SystemInfo.graphicsDeviceVersion,
            OperatingSystem = SystemInfo.operatingSystem,
            UnityVersion = Application.unityVersion,
            TimerMethod = api == "Vulkan" ? "Vulkan GPU timestamps" : "GL_EXT_disjoint_timer_query",
            AssetId = config.AssetId,
            RunId = config.RunId,
            Size = config.Size,
            Iterations = StandardSamples
        };
        if (config.ProbeMipCopy)
        {
            report.MipCopyProbe = AstcStandardMipCopyProbe.Run();
            return report;
        }

        Texture2D source = null, sparkSource = null, destination = null, sparkDestination = null;
        RenderTexture sparkScratch = null;
        using var cmd = new CommandBuffer { name = "ASTC standard acceptance" };
        using var capture = new ComputeBuffer(columns * columns, 16);
        using var player = new AndroidJavaClass("com.unity3d.player.UnityPlayer");
        using var activity = player.GetStatic<AndroidJavaObject>("currentActivity");
        using var power = activity.Call<AndroidJavaObject>("getSystemService", "power");
        var sync = RenderTexture.GetTemporary(4, 4, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
        int engineErrors = 0;
        Application.logMessageReceivedThreaded += CountEngineError;
        try
        {
            source = Upload(sourceFormat);
            destination = Destination();
            Encoder.PreloadGpu(block);
            Row sparkRow = null;
            if (sparkAvailable)
            {
                // Spark fits the values returned by its sampler. Preserve the original sRGB code values.
                sparkSource = srgb ? Upload(GraphicsFormat.R8G8B8A8_UNorm) : source;
                sparkDestination = Destination();
                Spark.Preload(sparkFormat);
                sparkScratch = new RenderTexture(new RenderTextureDescriptor(columns, columns,
                    Spark.GetTemporaryOutputFormat(sparkFormat), 0) { enableRandomWrite = true });
                if (!sparkScratch.Create())
                    throw new InvalidOperationException("Spark block surface allocation failed.");
                sparkRow = NewRow("Spark", CompressQuality.Fast, sparkSource.graphicsFormat);
            }

            foreach (var tier in Tiers)
            {
                var row = NewRow($"{block}-{tier}", tier, source.graphicsFormat);
                bool usedOwnedLdr = false;
                report.Cases.Add(row);
                row.ThermalStart = power.Call<int>("getCurrentThermalStatus");
                row.ThermalMax = row.ThermalStart;
                if (row.ThermalStart >= ModerateThermalStatus)
                    throw new InvalidOperationException($"Invalid starting thermal status ({row.ThermalStart}).");

                for (int i = -WarmupCount; i < StandardSamples;)
                {
                    double sparkMs = 0, gpuMs = 0;
                    bool sampleUsedOwnedLdr = false;
                    bool valid = (!sparkAvailable || Measure(tier, true, out sparkMs, out _))
                        && Measure(tier, false, out gpuMs, out sampleUsedOwnedLdr);
                    row.ThermalMax = Math.Max(row.ThermalMax, power.Call<int>("getCurrentThermalStatus"));
                    if (row.ThermalMax >= ModerateThermalStatus)
                        throw new InvalidOperationException($"Thermal status reached {row.ThermalMax}.");
                    if (!valid)
                    {
                        if (++row.RejectedSamples > StandardSamples)
                            throw new InvalidOperationException("Too many disjoint GPU samples.");
                        continue;
                    }
                    if (i++ < 0)
                        continue;
                    if (row.DeviceMs.Count == 0)
                        usedOwnedLdr = sampleUsedOwnedLdr;
                    else if (usedOwnedLdr != sampleUsedOwnedLdr)
                        throw new InvalidOperationException("LDR timing used different submission routes.");
                    if (sparkAvailable)
                    {
                        row.PairedSparkMs.Add(sparkMs);
                        report.SampleOrder.Add("Spark");
                    }
                    row.DeviceMs.Add(gpuMs);
                    report.SampleOrder.Add(row.ArtifactId);
                }

                if (NeedsNaturalThoroughWorkspace(tier) && !usedOwnedLdr)
                    throw new InvalidOperationException("The Natural Thorough Mip 0 benchmark lacked its GPU workspace.");
                Capture(row, tier, false, usedOwnedLdr);
                if (hdr && blockIndex == 0)
                    MeasureOwnedHdr(row, tier);
                if (sparkRow != null && tier == CompressQuality.Fast)
                {
                    sparkRow.DeviceMs.AddRange(row.PairedSparkMs);
                    sparkRow.ThermalStart = row.ThermalStart;
                    sparkRow.ThermalMax = row.ThermalMax;
                    Capture(sparkRow, tier, true);
                    report.Cases.Add(sparkRow);
                }
            }

            foreach (var row in report.Cases)
            {
                if (row.Mode == "Spark")
                    continue;
                var tier = (CompressQuality)Enum.Parse(typeof(CompressQuality), row.Quality);
                bool verifyOrm = config.Category == "orm" && sourceFormat == GraphicsFormat.R8G8B8A8_UNorm;
                bool verifyAlpha = config.Category == "alpha" && sourceFormat == GraphicsFormat.R8G8B8A8_SRGB &&
                                   (tier == CompressQuality.Fast || tier == CompressQuality.Thorough);
                if (blockIndex == 0 && (verifyOrm || verifyAlpha))
                    await VerifyPublicRaw(row, tier, verifyOrm);
                MeasureDelivery(row, tier);
                await MeasureStreaming(row, tier);
                if (config.IncludeMips)
                    await MeasureFullMips(row, tier);
            }

            if (config.BlockWidth <= 6)
            {
                var options = new AstcCompressOptions
                {
                    BlockSize = block,
                    TextureType = textureType,
                    Quality = CompressQuality.Medium,
                    ThreadCount = ArmThreadCount
                };
                for (int i = -WarmupCount; i < StandardSamples; ++i)
                {
                    long started = Stopwatch.GetTimestamp();
                    using var encoded = Encoder.CompressRawPixels(input, config.Size, config.Size, sourceFormat, options);
                    long ended = Stopwatch.GetTimestamp();
                    if (encoded == null || encoded.Length != columns * columns * 16)
                        throw new InvalidDataException("Arm Medium produced an unexpected payload size.");
                    if (i >= 0)
                        report.ArmMedium4ThreadMs.Add(Milliseconds(started, ended));
                }
            }
            if (config.TiledStreamingStripHeight != 0)
            {
                foreach (var row in report.Cases)
                {
                    if (row.Mode == "Spark" || !WantsTiledStreaming(config, row))
                        continue;
                    var options = new AstcCompressOptions
                    {
                        Backend = EncodeBackend.Gpu,
                        BlockSize = block,
                        TextureType = textureType,
                        Quality = (CompressQuality)Enum.Parse(typeof(CompressQuality), row.Quality)
                    };
                    await MeasureTiledStreaming(config, row, source, options, output, power);
                }
            }
            if (Volatile.Read(ref engineErrors) != 0)
                throw new InvalidOperationException("The engine reported an error during the benchmark. See the device log.");
        }
        finally
        {
            Application.logMessageReceivedThreaded -= CountEngineError;
            RenderTexture.ReleaseTemporary(sync);
            if (sparkSource != source)
                Object.Destroy(sparkSource);
            Object.Destroy(source);
            Object.Destroy(destination);
            Object.Destroy(sparkDestination);
            Object.Destroy(sparkScratch);
            Spark.ReleaseCache();
        }
        return report;

        void CountEngineError(string message, string stack, LogType type)
        {
            if (type == LogType.Error || type == LogType.Exception || type == LogType.Assert)
                Interlocked.Increment(ref engineErrors);
        }

        Texture2D Upload(GraphicsFormat format)
        {
            var texture = new Texture2D(config.Size, config.Size, format, TextureCreationFlags.None);
            texture.LoadRawTextureData(input);
            texture.Apply(false, true);
            return texture;
        }

        Texture2D Destination()
        {
            var texture = new Texture2D(destinationSize, destinationSize, destinationFormat, TextureCreationFlags.None);
            texture.Apply(false, true);
            return texture;
        }

        Row NewRow(string mode, CompressQuality tier, GraphicsFormat format) => new Row
        {
            Mode = mode,
            ArtifactId = mode,
            Block = block.ToString(),
            Quality = tier.ToString(),
            SourceFormat = format.ToString(),
            InputSha256 = config.InputSha256,
            Size = config.Size,
            DestinationSize = destinationSize,
            Alpha = alpha
        };

        bool Measure(CompressQuality tier, bool spark, out double ms, out bool usedOwnedLdr)
        {
            var timer = Record(tier, spark, null, out bool submitted, sync);
            usedOwnedLdr = submitted;
            if (!submitted)
            {
                cmd.Blit(spark ? sparkDestination : destination, sync);
                Graphics.ExecuteCommandBuffer(cmd);
            }
            var completion = AsyncGPUReadback.Request(sync);
            completion.WaitForCompletion();
            if (completion.hasError)
                throw new InvalidOperationException("GPU timestamp synchronization failed.");
            bool valid = timer.TryRead(out var sample);
            ms = sample.TotalMs;
            return valid;
        }

        void Capture(Row row, CompressQuality tier, bool spark, bool usedOwnedLdr = false)
        {
            byte[] Extract()
            {
                var timer = Record(tier, spark, capture, out bool submitted);
                if (!spark && submitted != usedOwnedLdr)
                    throw new InvalidOperationException("LDR timing and extraction used different submission routes.");
                if (!submitted)
                    Graphics.ExecuteCommandBuffer(cmd);
                var completion = AsyncGPUReadback.Request(capture);
                completion.WaitForCompletion();
                if (completion.hasError)
                    throw new InvalidOperationException("GPU ASTC block readback failed.");
                timer.TryRead(out _);
                return completion.GetData<byte>().ToArray();
            }

            byte[] bytes = Extract();
            byte[] repeated = Extract();
            row.RawSha256 = Hash(bytes);
            row.RepeatRawSha256 = Hash(repeated);
            string artifactPath = Path.Combine(output, row.ArtifactId + ".astc.raw");
            File.WriteAllBytes(artifactPath, bytes);
            if (row.RawSha256 != row.RepeatRawSha256)
            {
                File.WriteAllBytes(Path.Combine(output, row.ArtifactId + ".repeat.astc.raw"), repeated);
                int firstDifference = 0;
                while (firstDifference < bytes.Length && bytes[firstDifference] == repeated[firstDifference])
                    firstDifference++;
                throw new InvalidDataException($"Repeated direct encode changed {row.ArtifactId} at block {firstDifference / 16}.");
            }
            for (int offset = 0; offset < bytes.Length; offset += 16)
            {
                int blockBits = 0;
                for (int i = 0; i < 16; i++)
                    blockBits |= bytes[offset + i];
                if (blockBits == 0)
                    throw new InvalidDataException($"The encoder returned an empty ASTC block in {row.ArtifactId} at block {offset / 16}.");
            }
        }

        async Task VerifyPublicRaw(Row row, CompressQuality tier, bool orm)
        {
            var options = new AstcCompressOptions
            {
                Backend = EncodeBackend.Gpu,
                BlockSize = block,
                TextureType = textureType,
                Quality = tier,
                IncludeMipmaps = false,
                GenerateMipmaps = false
            };
            string syncHash, asyncHash;
            using (var raw = Encoder.CompressTexture(source, options))
                syncHash = Verify(raw, "synchronous");
            using (var raw = await Encoder.CompressTextureAsync(source, options))
                asyncHash = Verify(raw, "asynchronous");
            if (orm)
            {
                row.OrmPublicRawSyncSha256 = syncHash;
                row.OrmPublicRawAsyncSha256 = asyncHash;
            }
            else
            {
                row.AlphaPublicRawSyncSha256 = syncHash;
                row.AlphaPublicRawAsyncSha256 = asyncHash;
            }

            string Verify(AstcRaw raw, string method)
            {
                if (raw == null || raw.Length != columns * columns * 16)
                    throw new InvalidDataException($"The {method} {config.Category} raw encode returned an invalid payload for {row.ArtifactId}.");
                string sha = Hash(raw.ToArray());
                if (sha != row.RawSha256)
                    throw new InvalidDataException($"The {method} {config.Category} raw encode differs from direct mip 0 for {row.ArtifactId}.");
                return sha;
            }
        }

        void MeasureDelivery(Row row, CompressQuality tier)
        {
            for (int i = -WarmupCount; i < StandardSamples; i++)
            {
                var timer = Record(tier, false, capture, out _, allowOwned: false);
                long started = Stopwatch.GetTimestamp();
                Graphics.ExecuteCommandBuffer(cmd);
                var completion = AsyncGPUReadback.Request(capture);
                completion.WaitForCompletion();
                long ended = Stopwatch.GetTimestamp();
                if (completion.hasError || completion.GetData<byte>().Length != columns * columns * 16)
                    throw new InvalidOperationException("GPU ASTC delivery readback failed.");
                timer.TryRead(out _);
                if (i >= 0)
                    row.DeliveryMs.Add(Milliseconds(started, ended));
            }
        }

        void MeasureOwnedHdr(Row row, CompressQuality tier)
        {
            row.HdrOwnedGraphicsFence = SystemInfo.supportsGraphicsFence;
#if UNITY_2022_3_OR_NEWER
            row.HdrOwnedIndirectArguments = SystemInfo.supportsIndirectArgumentsBuffer;
#endif
            using var first = new ComputeBuffer(columns * columns, 16);
            using var second = new ComputeBuffer(columns * columns, 16);
            bool firstUsed = Submit(null, first);
            Encoder.ReleaseGpuCache();
            bool secondUsed = Submit(null, second);
            row.HdrOwnedRouteUsed = firstUsed && secondUsed;
            var firstRequest = AsyncGPUReadback.Request(first);
            var secondRequest = AsyncGPUReadback.Request(second);
            firstRequest.WaitForCompletion();
            secondRequest.WaitForCompletion();
            if (firstRequest.hasError || secondRequest.hasError)
                throw new InvalidOperationException("Could not read the owned HDR block streams.");
            byte[] bytes = firstRequest.GetData<byte>().ToArray();
            row.HdrOwnedRawSha256 = Hash(bytes);
            row.HdrOwnedRepeatRawSha256 = Hash(secondRequest.GetData<byte>().ToArray());
            if (row.HdrOwnedRawSha256 != row.HdrOwnedRepeatRawSha256 || firstUsed != secondUsed)
                throw new InvalidDataException("The owned HDR encode changed when the cache was released in flight.");
            File.WriteAllBytes(Path.Combine(output, row.ArtifactId + ".owned.astc.raw"), bytes);
            for (int i = -WarmupCount, rejected = 0; i < StandardSamples;)
            {
                var timer = new AstcGpuTimestamp(measureCopyPhase: false);
                bool used = Submit(timer, null);
                cmd.Clear();
                cmd.Blit(destination, sync);
                Graphics.ExecuteCommandBuffer(cmd);
                var finished = AsyncGPUReadback.Request(sync);
                finished.WaitForCompletion();
                if (finished.hasError || used != row.HdrOwnedRouteUsed)
                    throw new InvalidOperationException("Owned HDR timing or route consistency failed.");
                if (!timer.TryRead(out var sample))
                {
                    if (++rejected > StandardSamples)
                        throw new InvalidOperationException("Too many disjoint owned HDR samples.");
                    continue;
                }
                if (i++ >= 0)
                    row.HdrOwnedDeviceMs.Add(sample.TotalMs);
            }

            bool Submit(AstcGpuTimestamp timer, ComputeBuffer buffer)
            {
                cmd.Clear();
                return AstcGpuTimestamp.SubmitOwnedHdrBenchmark(cmd, source, destination, block, tier, timer, buffer);
            }
        }

        async Task MeasureStreaming(Row row, CompressQuality tier)
        {
            var options = new AstcCompressOptions
            {
                Backend = EncodeBackend.Gpu,
                BlockSize = block,
                TextureType = textureType,
                Quality = tier
            };
            if (!Encoder.SupportsGpuDirectCopy(source, options))
            {
                row.StreamingFailure = "Queue could not use the direct-copy path for this input.";
                return;
            }

            using var queue = new AstcCompressionQueue();
            const int totalSamples = WarmupCount + StandardSamples;
            var jobs = new Task<Texture2D>[totalSamples];
            for (int i = 0; i < jobs.Length; ++i)
                jobs[i] = queue.EnqueueToTexture(source, options);

            for (int i = 0; i < jobs.Length; ++i)
            {
                int previousFrame = Time.frameCount;
                do
                    await Task.Yield();
                while (previousFrame == Time.frameCount);
                if (power.Call<int>("getCurrentThermalStatus") >= ModerateThermalStatus)
                {
                    row.StreamingFailure = "Thermal status reached the invalid range during streaming.";
                    return;
                }
                var timer = new AstcGpuTimestamp(measureCopyPhase: false);
                if (!timer.RecordQueueFrame(queue) || !jobs[i].IsCompletedSuccessfully)
                {
                    row.StreamingFailure = "Queue did not deliver its direct-copy texture for this frame.";
                    return;
                }
                var texture = jobs[i].Result;
                try
                {
                    if (texture == null)
                    {
                        row.StreamingFailure = "Queue returned no compressed destination.";
                        return;
                    }
                    cmd.Clear();
                    cmd.Blit(texture, sync);
                    Graphics.ExecuteCommandBuffer(cmd);
                    var completion = AsyncGPUReadback.Request(sync);
                    completion.WaitForCompletion();
                    if (completion.hasError || !timer.TryRead(out var sample))
                    {
                        row.StreamingFailure = "Queue GPU timestamp synchronization failed.";
                        return;
                    }
                    if (i >= WarmupCount)
                        row.StreamingFrameMs.Add(sample.TotalMs);
                }
                finally
                {
                    Object.Destroy(texture);
                }
            }
        }

        async Task MeasureFullMips(Row row, CompressQuality tier)
        {
            var chain = new Texture2D(config.Size, config.Size, destinationFormat, TextureCreationFlags.MipChain);
            try
            {
                chain.Apply(false, true);
                chain.filterMode = FilterMode.Point;
                bool measureOwnedHdrMips = hdr && blockIndex == 0;
                bool measureOwnedLdrMips = UsesOwnedLdrFour(tier);
                using var mipCompletion = measureOwnedHdrMips || measureOwnedLdrMips
                    ? new CommandBuffer { name = "ASTC mip sampling" } : null;
                mipCompletion?.Blit(chain, sync);
                for (int i = -WarmupCount, rejected = 0; i < StandardSamples;)
                {
                    cmd.Clear();
                    var timer = new AstcGpuTimestamp(measureCopyPhase: false);
                    IDisposable lifetime = null;
                    if (measureOwnedLdrMips)
                    {
                        bool reserved = timer.SubmitOwnedLdrFourMipBenchmark(cmd, source, chain, block, tier, mipCompletion);
                        if (NeedsNaturalThoroughWorkspace(tier))
                        {
                            if (!reserved)
                                throw new InvalidOperationException("The Natural Thorough mip chain benchmark lacked its GPU workspace.");
                            if (api == "OpenGLES3")
                                AstcGpuTimestamp.PumpNaturalProbeFences();
                        }
                    }
                    else if (measureOwnedHdrMips)
                    {
                        bool used = AstcGpuTimestamp.SubmitOwnedHdrMipBenchmark(cmd, source, chain, block, tier, timer, mipCompletion);
                        if (used != row.HdrOwnedRouteUsed)
                            throw new InvalidOperationException("HDR mip measurement and owned Mip 0 used different routes.");
                    }
                    else
                    {
                        timer.RecordGeneratedMipChain(cmd, source, chain, textureType, block, tier, out lifetime);
                        cmd.Blit(chain, sync);
                        Graphics.ExecuteCommandBuffer(cmd);
                    }
                    using (lifetime)
                    {
                        var completion = AsyncGPUReadback.Request(sync);
                        completion.WaitForCompletion();
                        if (completion.hasError)
                        {
                            row.FullMipFailure = "GPU mip chain timestamp synchronization failed.";
                            return;
                        }
                        if (!timer.TryRead(out var sample))
                        {
                            if (++rejected > StandardSamples)
                            {
                                row.FullMipFailure = "Too many disjoint GPU mip chain samples.";
                                return;
                            }
                            continue;
                        }
                        if (i++ >= 0)
                            row.FullMipDeviceMs.Add(sample.TotalMs);
                    }
                }
                CaptureMipTail(chain, row.FullMipTailPixels);
                var options = new AstcCompressOptions
                {
                    Backend = EncodeBackend.Gpu,
                    BlockSize = block,
                    TextureType = textureType,
                    Quality = tier,
                    IncludeMipmaps = true,
                    GenerateMipmaps = true
                };
                if (!Encoder.SupportsGpuDirectCopy(source, options))
                    throw new InvalidOperationException("The public API did not report direct mip chain support.");
                VerifyOwnedChain(source.CompressToTexture(options));
                row.FullMipOwnedSyncVerified = true;
                VerifyOwnedChain(await source.CompressToTextureAsync(options));
                row.FullMipOwnedAsyncVerified = true;
            }
            catch (NotSupportedException error)
            {
                row.FullMipFailure = error.Message;
            }
            finally
            {
                cmd.Clear();
                Object.Destroy(chain);
            }

            void VerifyOwnedChain(Texture2D texture)
            {
                try
                {
                    if (texture == null || texture.graphicsFormat != chain.graphicsFormat ||
                        texture.mipmapCount != chain.mipmapCount)
                        throw new InvalidOperationException("The public encoder did not return the expected mip chain.");
                    var pixels = new List<Vector4>();
                    CaptureMipTail(texture, pixels);
                    if (pixels.Count != row.FullMipTailPixels.Count)
                        throw new InvalidOperationException("The public encoder returned a different mip tail size.");
                    for (int i = 0; i < row.FullMipTailPixels.Count; i++)
                    {
                        if (pixels[i] != row.FullMipTailPixels[i])
                            throw new InvalidOperationException("The public encoder returned different mip tail pixels.");
                    }
                }
                finally
                {
                    Object.Destroy(texture);
                }
            }
        }

        void CaptureMipTail(Texture2D chain, List<Vector4> tailPixels)
        {
            var shader = Resources.Load<Shader>("AstcBenchmarkSampleMip");
            if (shader == null || !shader.isSupported)
                throw new InvalidOperationException("The ASTC mip sampling shader is unavailable.");
            var material = new Material(shader);
            try
            {
                for (int mip = chain.mipmapCount - 2; mip < chain.mipmapCount; mip++)
                {
                    int size = Math.Max(1, chain.width >> mip);
                    var sampled = RenderTexture.GetTemporary(size, size, 0,
                        RenderTextureFormat.ARGBHalf, RenderTextureReadWrite.Linear);
                    try
                    {
                        material.SetFloat("_AstcBenchMip", mip);
                        cmd.Clear();
                        cmd.Blit(chain, sampled, material);
                        Graphics.ExecuteCommandBuffer(cmd);
                        var pixels = AsyncGPUReadback.Request(sampled);
                        pixels.WaitForCompletion();
                        if (pixels.hasError)
                            throw new InvalidOperationException("ASTC mip tail sampling failed.");
                        var values = pixels.GetData<ushort>();
                        if (values.Length != size * size * 4)
                            throw new InvalidOperationException("Unexpected ASTC mip tail pixel count.");
                        for (int i = 0; i < values.Length; i += 4)
                            tailPixels.Add(new Vector4(Mathf.HalfToFloat(values[i]),
                                Mathf.HalfToFloat(values[i + 1]), Mathf.HalfToFloat(values[i + 2]),
                                Mathf.HalfToFloat(values[i + 3])));
                    }
                    finally
                    {
                        cmd.Clear();
                        RenderTexture.ReleaseTemporary(sampled);
                    }
                }
            }
            finally
            {
                Object.Destroy(material);
            }
        }

        bool UsesOwnedLdrFour(CompressQuality tier) => !hdr &&
            textureType == TextureType.Default && blockIndex == 0 &&
            (!srgb || tier == CompressQuality.Fast || (tier == CompressQuality.Medium && api == "OpenGLES3") ||
                NeedsNaturalThoroughWorkspace(tier));

        bool NeedsNaturalThoroughWorkspace(CompressQuality tier) =>
            ownedNaturalThorough && tier == CompressQuality.Thorough;

        AstcGpuTimestamp Record(CompressQuality tier, bool spark, ComputeBuffer captureBlocks,
            out bool submitted, RenderTexture sampleTarget = null, bool allowOwned = true)
        {
            cmd.Clear();
            submitted = false;
            var timer = new AstcGpuTimestamp(measureCopyPhase: false);
            if (spark)
            {
                timer.RecordStart(cmd);
                Spark.EncodeTexture(cmd, sparkSource, sparkScratch, sparkFormat);
                cmd.CopyTexture(sparkScratch, 0, 0, 0, 0, columns, columns, sparkDestination, 0, 0, 0, 0);
                timer.RecordEnd(cmd);
                if (captureBlocks != null)
                    RecordSparkCapture(cmd, sparkScratch, captureBlocks, columns);
            }
            else if (allowOwned && UsesOwnedLdrFour(tier) &&
                timer.SubmitOwnedLdrFourBenchmark(cmd, source, destination, block, tier, captureBlocks, sampleTarget))
            {
                submitted = true;
                if (NeedsNaturalThoroughWorkspace(tier) && api == "OpenGLES3")
                    AstcGpuTimestamp.PumpNaturalProbeFences();
            }
            else
            {
                timer.RecordEncode(cmd, source, destination, textureType, block, tier, captureBlocks);
            }
            return timer;
        }
    }

    private static TextureFormat HdrFormat(int blockIndex) => blockIndex switch
    {
        0 => TextureFormat.ASTC_HDR_4x4,
        1 => TextureFormat.ASTC_HDR_5x5,
        2 => TextureFormat.ASTC_HDR_6x6,
        3 => TextureFormat.ASTC_HDR_8x8,
        4 => TextureFormat.ASTC_HDR_10x10,
        5 => TextureFormat.ASTC_HDR_12x12,
        _ => throw new ArgumentOutOfRangeException(nameof(blockIndex))
    };
}
#endif

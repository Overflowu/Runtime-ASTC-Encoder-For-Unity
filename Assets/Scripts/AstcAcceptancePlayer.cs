#if UNITY_ANDROID && !UNITY_EDITOR && ASTC_GPU_ACCEPTANCE
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Threading;
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Debug = UnityEngine.Debug;
using Encoder = Aperture.Astcenc.Runtime.Encoder;

internal static partial class AstcAcceptancePlayer
{
    private const int WarmupCount = 5;
    private const int SampleCount = 60;
    private const int ModerateThermalStatus = 2;

    [Serializable]
    private sealed class Config
    {
        public string AssetId, Fixture, InputSha256, PngSet, PngSha256, RunId, ExpectedApi, DirectTier;
        public int Size, PngWidth, PngHeight;
        public bool ReverseOrder, Calibration, ProbeGpuTimer;
        public bool Standard;
        public bool ProbeMipCopy;
        public int TiledStreamingStripHeight;
        public string TiledStreamingTier;
        public bool IncludeMips;
        public string SourceProfile, Category;
        public int BlockWidth, BlockHeight;
    }

    [Serializable]
    private sealed class Report
    {
        public string Suite = "direct";
        public string TimingBoundary = "public-direct-encode-and-texture-copy";
        public string TimingMarkers = "start,end";
        public string SparkRevision = "2631cc8b73b6b2566e78bcf2246a4135c6d22cca";
        public string Api, Device, DeviceModel, GraphicsDeviceVersion, OperatingSystem, UnityVersion, TimerMethod;
        public string AssetId, RunId, PngSet, PngSha256;
        public int Size, PngWidth, PngHeight, Warmup = WarmupCount, Iterations = SampleCount;
        public bool ReverseOrder, Calibration;
        public List<double> ProbeOneEncodeMs = new List<double>();
        public List<double> ProbeEightEncodesMs = new List<double>();
        public List<double> ArmMedium4ThreadMs = new List<double>();
        public AstcStandardMipCopyProbe.Result[] MipCopyProbe;
        public List<string> SampleOrder = new List<string>();
        public List<Row> Cases = new List<Row>();
    }

    [Serializable]
    private sealed class Row
    {
        public string Mode, ArtifactId, Block, Quality, SourceFormat, InputSha256, RawSha256, RepeatRawSha256, SampledSha256;
        public string Failure = "";
        public int Size, DestinationSize, MaxArmByteDifference, RejectedSamples, ThermalStart, ThermalMax;
        public string PhaseFailure = "";
        public int PhaseRejectedSamples, PhaseThermalStart, PhaseThermalMax;
        public bool Alpha;
        public List<double> DeviceMs = new List<double>(SampleCount);
        public List<double> PairedSparkMs = new List<double>();
        public List<double> DeliveryMs = new List<double>();
        public List<double> StreamingFrameMs = new List<double>();
        public string StreamingFailure;
        public TiledStreamingResult TiledStreaming;
        public List<double> FullMipDeviceMs = new List<double>();
        public List<Vector4> FullMipTailPixels = new List<Vector4>();
        public bool FullMipOwnedSyncVerified, FullMipOwnedAsyncVerified;
        public string FullMipFailure;
        public bool HdrOwnedGraphicsFence, HdrOwnedIndirectArguments, HdrOwnedRouteUsed;
        public string HdrOwnedRawSha256, HdrOwnedRepeatRawSha256;
        public string OrmPublicRawSyncSha256, OrmPublicRawAsyncSha256;
        public string AlphaPublicRawSyncSha256, AlphaPublicRawAsyncSha256;
        public List<double> HdrOwnedDeviceMs = new List<double>();
        public List<double> PhaseTotalMs = new List<double>(SampleCount);
        public List<double> EncodeMs = new List<double>(SampleCount);
        public List<double> CopyMs = new List<double>(SampleCount);
        public List<double> SubmitMs = new List<double>(SampleCount);
        public List<double> EndToEndMs = new List<double>(SampleCount);
        public List<double> WaitMs = new List<double>(SampleCount);
        public double TakeMs;
    }

    private static readonly BlockSize[] Blocks =
    {
        BlockSize.ASTC_4x4, BlockSize.ASTC_5x5, BlockSize.ASTC_6x6,
        BlockSize.ASTC_8x8, BlockSize.ASTC_10x10, BlockSize.ASTC_12x12
    };

    private static readonly GraphicsFormat[] Formats =
    {
        GraphicsFormat.RGBA_ASTC4X4_UNorm, GraphicsFormat.RGBA_ASTC5X5_UNorm, GraphicsFormat.RGBA_ASTC6X6_UNorm,
        GraphicsFormat.RGBA_ASTC8X8_UNorm, GraphicsFormat.RGBA_ASTC10X10_UNorm, GraphicsFormat.RGBA_ASTC12X12_UNorm
    };

    private static readonly CompressQuality[] Tiers =
    {
        CompressQuality.Fast, CompressQuality.Medium, CompressQuality.Thorough
    };

    [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.AfterSceneLoad)]
    private static async void RunIfRequested()
    {
        string root = Application.persistentDataPath;
        string configPath = Path.Combine(root, "astc-acceptance-case.json");
        if (!File.Exists(configPath))
            return;

        try
        {
            var config = JsonUtility.FromJson<Config>(File.ReadAllText(configPath));
            File.Delete(configPath);
            if (!Guid.TryParseExact(config.RunId, "N", out _) || config.Size < 32 || config.Size > 1024 ||
                (config.Size & 3) != 0)
                throw new InvalidDataException("Invalid acceptance run ID or input size.");

            var input = File.ReadAllBytes(Path.Combine(root, "input.rgba"));
            int bytesPerPixel = config.Standard && config.SourceProfile == "hdr" ? 8 : 4;
            if (input.Length != bytesPerPixel * config.Size * config.Size || Hash(input) != config.InputSha256)
                throw new InvalidDataException("Input bytes do not match the prepared case.");

            string output = Path.Combine(root, config.RunId);
            Directory.CreateDirectory(output);
            var report = config.Standard ? await RunStandard(config, input, output) : Run(config, input, output);
            File.WriteAllText(Path.Combine(output, "report.json"), JsonUtility.ToJson(report, true));
            Debug.Log("[ASTC_ACCEPTANCE_DONE] " + config.RunId);
        }
        catch (Exception error)
        {
            Debug.LogError("[ASTC_ACCEPTANCE_FAILED] " + error);
        }
    }

    private static Report Run(Config config, byte[] input, string output)
    {
        string api = SystemInfo.graphicsDeviceType.ToString();
        if (!SystemInfo.supportsAsyncGPUReadback || (api != "Vulkan" && api != "OpenGLES3") ||
            (!string.IsNullOrEmpty(config.ExpectedApi) && config.ExpectedApi != api))
            throw new NotSupportedException($"Unexpected graphics API or readback unavailable ({api}).");

        var report = new Report
        {
            Api = api,
            Device = SystemInfo.graphicsDeviceName,
            DeviceModel = SystemInfo.deviceModel,
            GraphicsDeviceVersion = SystemInfo.graphicsDeviceVersion,
            OperatingSystem = SystemInfo.operatingSystem,
            UnityVersion = Application.unityVersion,
            TimerMethod = api == "Vulkan" ? "Vulkan GPU timestamps" : "GL_EXT_disjoint_timer_query",
            AssetId = config.AssetId,
            RunId = config.RunId,
            PngSet = config.PngSet,
            PngSha256 = config.PngSha256,
            PngWidth = config.PngWidth,
            PngHeight = config.PngHeight,
            Size = config.Size,
            ReverseOrder = config.ReverseOrder,
            Calibration = config.Calibration
        };
        bool alpha = config.Fixture.EndsWith("-rgba", StringComparison.Ordinal);
        if (!alpha && !config.Fixture.EndsWith("-rgb", StringComparison.Ordinal))
            throw new InvalidDataException("Unexpected input channel mode.");

        var cases = new List<(int blockIndex, CompressQuality quality, string artifact, bool spark)>();
        if (config.Calibration)
        {
            cases.Add((0, CompressQuality.Fast, "AA-A", false));
            cases.Add((0, CompressQuality.Fast, "AA-B", false));
        }
        else
        {
            cases.Add((0, CompressQuality.Fast, "Spark", true));
            for (int i = 0; i < Blocks.Length; i++)
            foreach (var quality in Tiers)
            {
                if (string.IsNullOrEmpty(config.DirectTier) || config.DirectTier == quality.ToString())
                    cases.Add((i, quality, $"{Blocks[i]}-{quality}", false));
            }
        }
        if (config.ReverseOrder)
            cases.Reverse();

        var source = new Texture2D(config.Size, config.Size, GraphicsFormat.R8G8B8A8_UNorm, TextureCreationFlags.None);
        var sync = RenderTexture.GetTemporary(4, 4, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
        using var player = new AndroidJavaClass("com.unity3d.player.UnityPlayer");
        using var activity = player.GetStatic<AndroidJavaObject>("currentActivity");
        using var power = activity.Call<AndroidJavaObject>("getSystemService", "power");
        try
        {
            source.LoadRawTextureData(input);
            source.Apply(false, false);
            if (Hash(source.GetRawTextureData()) != config.InputSha256)
                throw new InvalidDataException("Unity upload bytes changed.");

            foreach (var entry in cases)
            {
                var block = Blocks[entry.blockIndex];
                var row = new Row
                {
                    Mode = entry.spark ? "Spark" : $"{block}-{entry.quality}",
                    ArtifactId = entry.artifact,
                    Block = block.ToString(),
                    Quality = entry.quality.ToString(),
                    InputSha256 = config.InputSha256,
                    SourceFormat = source.graphicsFormat.ToString(),
                    Size = source.width,
                    Alpha = alpha
                };
                report.Cases.Add(row);
                report.SampleOrder.Add(entry.artifact);
                MeasureCase(row, block, entry.quality, Formats[entry.blockIndex], entry.spark, measureCopyPhase: false);
            }

            // A copy-phase timestamp can flush work on GLES and insert a pipeline dependency on Vulkan.
            // Run the split measurements after all primary totals have been recorded.
            for (int i = 0; i < cases.Count; i++)
            {
                var row = report.Cases[i];
                if (row.Failure.Length != 0)
                    continue;
                var entry = cases[i];
                MeasureCase(row, Blocks[entry.blockIndex], entry.quality, Formats[entry.blockIndex], entry.spark,
                    measureCopyPhase: true);
            }

            if (config.ProbeGpuTimer)
                ProbeGpuTimer(source, sync, report);

            void MeasureCase(Row row, BlockSize block, CompressQuality quality, GraphicsFormat format, bool spark,
                bool measureCopyPhase)
            {
                int engineErrors = 0;
                string failure = "";
                try
                {
                    Application.logMessageReceivedThreaded += CountEngineError;
                    Measure(source, sync, power, row, block, quality, format, spark, output, measureCopyPhase);
                    if (Volatile.Read(ref engineErrors) != 0)
                        failure = "The engine reported an error while executing this case. See the device log.";
                }
                catch (Exception error)
                {
                    failure = error.Message;
                }
                finally
                {
                    Application.logMessageReceivedThreaded -= CountEngineError;
                }
                if (measureCopyPhase)
                    row.PhaseFailure = failure;
                else
                    row.Failure = failure;
                File.WriteAllText(Path.Combine(output, "report.json"), JsonUtility.ToJson(report, true));

                void CountEngineError(string message, string stack, LogType type)
                {
                    if (type == LogType.Error || type == LogType.Exception || type == LogType.Assert)
                        Interlocked.Increment(ref engineErrors);
                }
            }
        }
        finally
        {
            RenderTexture.ReleaseTemporary(sync);
            UnityEngine.Object.Destroy(source);
            Spark.ReleaseCache();
        }
        return report;
    }

    private static void ProbeGpuTimer(Texture2D source, RenderTexture sync, Report report)
    {
        Encoder.PreloadGpu(BlockSize.ASTC_4x4);
        var targets = new List<Texture2D>();
        using var cmd = new CommandBuffer { name = "ASTC timestamp scaling probe" };
        try
        {
            for (int i = 0; i < 8; i++)
            {
                var target = new Texture2D(source.width, source.height, Formats[0], TextureCreationFlags.None);
                targets.Add(target);
                target.Apply(false, true);
            }
            Measure(1, report.ProbeOneEncodeMs);
            Measure(8, report.ProbeEightEncodesMs);
        }
        finally
        {
            foreach (var target in targets)
                UnityEngine.Object.Destroy(target);
        }

        void Measure(int encodes, List<double> results)
        {
            int disjoints = 0;
            for (int i = -WarmupCount; i < 20;)
            {
                cmd.Clear();
                var timer = new AstcGpuTimestamp(measureCopyPhase: false);
                timer.RecordStart(cmd);
                for (int j = 0; j < encodes; j++)
                    Encoder.Encode(cmd, source, targets[j], blockSize: BlockSize.ASTC_4x4, quality: CompressQuality.Fast);
                timer.RecordEnd(cmd);
                cmd.Blit(targets[encodes - 1], sync);
                Graphics.ExecuteCommandBuffer(cmd);
                var completion = AsyncGPUReadback.Request(sync);
                completion.WaitForCompletion();
                if (completion.hasError)
                    throw new InvalidOperationException("Timestamp probe synchronization failed.");
                if (timer.TryRead(out var sample))
                {
                    if (i++ >= 0)
                        results.Add(sample.TotalMs);
                }
                else if (++disjoints > 20)
                {
                    throw new InvalidOperationException("Too many disjoint timestamp probe samples.");
                }
            }
        }
    }

    private static void Measure(Texture2D source, RenderTexture sync, AndroidJavaObject power,
        Row row, BlockSize block, CompressQuality tier, GraphicsFormat format, bool spark, string output,
        bool measureCopyPhase)
    {
        int footprint = (int)GraphicsFormatUtility.GetBlockWidth(format);
        int columns = (source.width + footprint - 1) / footprint;
        row.DestinationSize = columns * footprint;
        // Android direct copy writes whole blocks. Sample only the original image rectangle below.
        var destination = new Texture2D(row.DestinationSize, row.DestinationSize, format, TextureCreationFlags.None);
        var sparkFormat = row.Alpha ? SparkFormat.ASTC_4x4_RGBA : SparkFormat.ASTC_4x4_RGB;
        RenderTexture sparkScratch = null;
        using var cmd = new CommandBuffer { name = "ASTC acceptance" };
        try
        {
            destination.Apply(false, true);
            destination.filterMode = FilterMode.Point;
            if (spark)
            {
                Spark.Preload(sparkFormat);
                var descriptor = new RenderTextureDescriptor(columns, columns, Spark.GetTemporaryOutputFormat(sparkFormat), 0)
                {
                    enableRandomWrite = true
                };
                sparkScratch = new RenderTexture(descriptor);
                if (!sparkScratch.Create())
                    throw new InvalidOperationException("Spark block surface allocation failed.");
            }
            else
            {
                Encoder.PreloadGpu(block);
            }

            int thermalStart = power.Call<int>("getCurrentThermalStatus");
            if (measureCopyPhase)
                row.PhaseThermalStart = thermalStart;
            else
                row.ThermalStart = thermalStart;
            if (thermalStart != 0)
                throw new InvalidOperationException($"Case started at thermal status {thermalStart}.");
            for (int i = -WarmupCount; i < SampleCount;)
            {
                var timer = new AstcGpuTimestamp(measureCopyPhase);
                Record(timer, null);
                long start = Stopwatch.GetTimestamp();
                Graphics.ExecuteCommandBuffer(cmd);
                long submitted = Stopwatch.GetTimestamp();
                var completion = AsyncGPUReadback.Request(sync);
                completion.WaitForCompletion();
                long completed = Stopwatch.GetTimestamp();
                if (completion.hasError)
                    throw new InvalidOperationException("Destination synchronization failed.");

                int thermal = power.Call<int>("getCurrentThermalStatus");
                if (measureCopyPhase)
                    row.PhaseThermalMax = Math.Max(row.PhaseThermalMax, thermal);
                else
                    row.ThermalMax = Math.Max(row.ThermalMax, thermal);
                if (thermal >= ModerateThermalStatus)
                    throw new InvalidOperationException($"Thermal status reached {thermal}.");
                if (!timer.TryRead(out var sample))
                {
                    int rejected = measureCopyPhase ? ++row.PhaseRejectedSamples : ++row.RejectedSamples;
                    if (rejected > SampleCount)
                        throw new InvalidOperationException("Too many disjoint GPU samples.");
                    continue;
                }
                if (i++ < 0)
                    continue;
                if (measureCopyPhase)
                {
                    row.PhaseTotalMs.Add(sample.TotalMs);
                    row.EncodeMs.Add(sample.EncodeMs);
                    row.CopyMs.Add(sample.CopyMs);
                    continue;
                }
                row.DeviceMs.Add(sample.TotalMs);
                row.SubmitMs.Add(Milliseconds(start, submitted));
                row.WaitMs.Add(Milliseconds(submitted, completed));
                row.EndToEndMs.Add(Milliseconds(start, completed));
            }

            if (measureCopyPhase)
                return;

            using var capture = new ComputeBuffer(columns * columns, 16);
            byte[] TakeBlocks()
            {
                var timer = new AstcGpuTimestamp(measureCopyPhase: false);
                Record(timer, capture);
                Graphics.ExecuteCommandBuffer(cmd);
                var readback = AsyncGPUReadback.Request(capture);
                readback.WaitForCompletion();
                if (readback.hasError)
                    throw new InvalidOperationException("Compressed block readback failed.");
                timer.TryRead(out _);
                long take = Stopwatch.GetTimestamp();
                byte[] blocks = readback.GetData<byte>().ToArray();
                row.TakeMs = Milliseconds(take, Stopwatch.GetTimestamp());
                return blocks;
            }

            byte[] raw = TakeBlocks();
            row.RawSha256 = Hash(raw);
            row.RepeatRawSha256 = Hash(TakeBlocks());
            if (row.RawSha256 != row.RepeatRawSha256)
                throw new InvalidDataException("Repeated direct encode changed ASTC blocks.");

            byte[] sampled = Sample(destination, source.width);
            byte[] decoded = Encoder.Decompress(raw, source.width, source.height, block);
            if (decoded == null || decoded.Length != sampled.Length)
                throw new InvalidDataException("Arm decoder produced an unexpected output size.");
            for (int i = 0; i < decoded.Length; i++)
                row.MaxArmByteDifference = Math.Max(row.MaxArmByteDifference, Math.Abs(sampled[i] - decoded[i]));
            row.SampledSha256 = Hash(sampled);
            File.WriteAllBytes(Path.Combine(output, row.ArtifactId + ".astc.raw"), raw);
            File.WriteAllBytes(Path.Combine(output, row.ArtifactId + ".sampled.rgba"), sampled);
            if (row.MaxArmByteDifference > 1)
                throw new InvalidDataException($"Device sampling differs from Arm decode by {row.MaxArmByteDifference}.");
        }
        finally
        {
            if (sparkScratch != null)
            {
                sparkScratch.Release();
                UnityEngine.Object.Destroy(sparkScratch);
            }
            UnityEngine.Object.Destroy(destination);
        }

        void Record(AstcGpuTimestamp timer, ComputeBuffer captureBlocks)
        {
            cmd.Clear();
            if (sparkScratch == null)
            {
                timer.RecordEncode(cmd, source, destination, block, tier, captureBlocks);
            }
            else
            {
                timer.RecordStart(cmd);
                Spark.EncodeTexture(cmd, source, sparkScratch, sparkFormat);
                if (measureCopyPhase)
                    timer.RecordBeforeCopy(cmd);
                cmd.CopyTexture(sparkScratch, 0, 0, 0, 0, columns, columns, destination, 0, 0, 0, 0);
                timer.RecordEnd(cmd);
                if (captureBlocks != null)
                    RecordSparkCapture(cmd, sparkScratch, captureBlocks, columns);
            }
            cmd.Blit(destination, sync);
        }
    }

    private static void RecordSparkCapture(CommandBuffer cmd, RenderTexture source, ComputeBuffer capture, int side)
    {
        var shader = Resources.Load<ComputeShader>("AstcGpuBufferCopy");
        int kernel = shader.FindKernel("CopyTexToBuf");
        cmd.SetComputeTextureParam(shader, kernel, "_AstcSrcBlockTex", source);
        cmd.SetComputeBufferParam(shader, kernel, "_AstcDestBuffer", capture);
        cmd.SetComputeIntParam(shader, "_AstcBlockCountX", side);
        cmd.SetComputeIntParam(shader, "_AstcBlockCountY", side);
        cmd.SetComputeIntParam(shader, "_AstcBufferBlockOffset", 0);
        cmd.DispatchCompute(shader, kernel, (side + 7) / 8, (side + 7) / 8, 1);
    }

    private static byte[] Sample(Texture2D texture, int size)
    {
        var previous = RenderTexture.active;
        var target = RenderTexture.GetTemporary(size, size, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
        var readable = new Texture2D(size, size, TextureFormat.RGBA32, false, true);
        try
        {
            float scale = (float)size / texture.width;
            Graphics.Blit(texture, target, new Vector2(scale, scale), Vector2.zero);
            RenderTexture.active = target;
            readable.ReadPixels(new Rect(0, 0, size, size), 0, 0, false);
            return readable.GetRawTextureData();
        }
        finally
        {
            RenderTexture.active = previous;
            RenderTexture.ReleaseTemporary(target);
            UnityEngine.Object.Destroy(readable);
        }
    }

    private static double Milliseconds(long start, long end) => (end - start) * 1000.0 / Stopwatch.Frequency;

    private static string Hash(byte[] input)
    {
        using var digest = SHA256.Create();
        return BitConverter.ToString(digest.ComputeHash(input)).Replace("-", "").ToLowerInvariant();
    }
}
#endif

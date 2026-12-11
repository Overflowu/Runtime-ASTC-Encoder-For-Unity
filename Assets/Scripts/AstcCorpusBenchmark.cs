using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using Debug = UnityEngine.Debug;
using Encoder = Aperture.Astcenc.Runtime.Encoder;

public static class AstcCorpusBenchmark
{
    private static readonly BlockSize[] BlockSizes =
    {
        BlockSize.ASTC_4x4, BlockSize.ASTC_5x5, BlockSize.ASTC_6x6,
        BlockSize.ASTC_8x8, BlockSize.ASTC_10x10, BlockSize.ASTC_12x12
    };

    private static readonly CompressQuality[] Tiers =
    {
        CompressQuality.Fast, CompressQuality.Medium, CompressQuality.Thorough
    };

    [Serializable]
    private sealed class Report
    {
        public string Backend;
        public string Api;
        public string Device;
        public string UnityVersion;
        public int Size;
        public int Warmups;
        public int Samples;
        public bool RgbOnly;
        public bool RgbaOnly;
        public string AssetFixture;
        public List<Result> Cases = new List<Result>();
    }

    [Serializable]
    private sealed class Result
    {
        public string Fixture;
        public string InputSha256;
        public string Block;
        public string Quality;
        public int OutputBytes;
        public double RgbPsnr;
        public double RgbaPsnr;
        public double AlphaPsnr;
        public double P50Ms;
        public double P95Ms;
        public string Failure;
    }

    [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.AfterSceneLoad)]
    private static void RunIfRequested()
    {
        string[] args = Environment.GetCommandLineArgs();
        string output = GetArg(args, "-astc-corpus-out", null);
        if (string.IsNullOrEmpty(output))
            return;

        try
        {
            string backendArg = GetArg(args, "-astc-corpus-backend", "cpu");
            if (backendArg != "cpu" && backendArg != "gpu")
                throw new ArgumentException("Corpus backend must be cpu or gpu.");
            var backend = backendArg == "cpu" ? EncodeBackend.Cpu : EncodeBackend.Gpu;
            if (!Encoder.IsCpuSupported || (backend == EncodeBackend.Gpu && !Encoder.IsGpuSupported))
                throw new InvalidOperationException("The requested encoder and ARM ASTC decoder must be available.");

            var report = new Report
            {
                Backend = backendArg,
                Api = SystemInfo.graphicsDeviceType.ToString(),
                Device = SystemInfo.deviceModel,
                UnityVersion = Application.unityVersion,
                Size = Mathf.Clamp(GetInt(args, "-astc-corpus-size", 512), 32, 2048),
                Warmups = Mathf.Clamp(GetInt(args, "-astc-corpus-warmups", backend == EncodeBackend.Cpu ? 0 : 2), 0, 20),
                Samples = Mathf.Clamp(GetInt(args, "-astc-corpus-iters", backend == EncodeBackend.Cpu ? 1 : 10), 1, 100),
                RgbOnly = Array.IndexOf(args, "-astc-corpus-rgb-only") >= 0,
                RgbaOnly = Array.IndexOf(args, "-astc-corpus-rgba-only") >= 0,
                AssetFixture = GetArg(args, "-astc-corpus-asset", "")
            };
            string fullOutput = Path.GetFullPath(output);
            string directory = Path.GetDirectoryName(fullOutput);
            Directory.CreateDirectory(directory);
            bool saveBlocks = Array.IndexOf(args, "-astc-corpus-save-blocks") >= 0;
            if (!string.IsNullOrEmpty(report.AssetFixture) &&
                (report.AssetFixture != "Color" && report.AssetFixture != "Normal"))
                throw new ArgumentException($"Unknown corpus asset {report.AssetFixture}.");
            if (!string.IsNullOrEmpty(report.AssetFixture) && !report.RgbOnly)
                throw new ArgumentException("Asset fixtures require RGB-only encoding.");
            BlockSize[] selectedBlocks = BlockSizes;
            string blockArg = GetArg(args, "-astc-corpus-block", null);
            if (blockArg != null)
            {
                if (!Enum.TryParse(blockArg, out BlockSize block) || Array.IndexOf(BlockSizes, block) < 0)
                    throw new ArgumentException($"Unsupported block size {blockArg}.");
                selectedBlocks = new[] { block };
            }
            RunMatrix(report, backend, fullOutput, saveBlocks, selectedBlocks);
            int failures = report.Cases.FindAll(c => !string.IsNullOrEmpty(c.Failure)).Count;
            Debug.Log($"[ASTC_CORPUS_DONE] backend={report.Backend} api={report.Api} cases={report.Cases.Count} failures={failures} output={fullOutput}");
            Application.Quit(failures == 0 ? 0 : 2);
        }
        catch (Exception ex)
        {
            Debug.LogError($"[ASTC_CORPUS_FAILED] {ex}");
            Application.Quit(1);
        }
    }

    private static void RunMatrix(Report report, EncodeBackend backend, string output, bool saveBlocks, BlockSize[] selectedBlocks)
    {
        bool useAsset = !string.IsNullOrEmpty(report.AssetFixture);
        string[] frequencies = useAsset
            ? new[] { "asset-" + report.AssetFixture.ToLowerInvariant() }
            : new[] { "low-gradient", "mid-wave", "high-checker-noise" };
        Color32[] assetPixels = useAsset ? LoadAssetPixels(report.AssetFixture, report.Size) : null;
        string blockDirectory = Path.Combine(Path.GetDirectoryName(output), Path.GetFileNameWithoutExtension(output) + "-blocks");
        if (saveBlocks)
            Directory.CreateDirectory(blockDirectory);
        for (int frequency = 0; frequency < frequencies.Length; frequency++)
        for (int alpha = report.RgbaOnly ? 1 : 0; alpha < (report.RgbOnly ? 1 : 2); alpha++)
        {
            string fixture = frequencies[frequency] + (alpha == 0 ? "-rgb" : "-rgba");
            var pixels = assetPixels ?? CreatePixels(report.Size, frequency, alpha != 0);
            var texture = new Texture2D(report.Size, report.Size, GraphicsFormat.R8G8B8A8_UNorm, TextureCreationFlags.None);
            try
            {
                texture.SetPixels32(pixels);
                texture.Apply(false, false);
                string hash;
                using (var digest = SHA256.Create())
                    hash = BitConverter.ToString(digest.ComputeHash(texture.GetRawTextureData<byte>().ToArray())).Replace("-", "");
                foreach (BlockSize blockSize in selectedBlocks)
                {
                    if (backend == EncodeBackend.Gpu)
                        Encoder.PreloadGpu(blockSize);
                    foreach (CompressQuality quality in Tiers)
                    {
                        var options = AstcCompressOptions.Default;
                        options.Backend = backend;
                        options.BlockSize = blockSize;
                        options.Quality = quality;
                        options.IncludeMipmaps = false;
                        var result = new Result { Fixture = fixture, InputSha256 = hash, Block = blockSize.ToString(), Quality = quality.ToString() };
                        try
                        {
                            string path = saveBlocks ? Path.Combine(blockDirectory, $"{fixture}-{blockSize}-{quality}.raw") : null;
                            Measure(texture, pixels, options, report.Warmups, report.Samples, path, result);
                        }
                        catch (Exception ex)
                        {
                            result.Failure = ex.Message;
                            Debug.LogWarning($"[ASTC_CORPUS_ROW_FAILED] {fixture} {blockSize} {quality} {ex.Message}");
                        }
                        report.Cases.Add(result);
                    }
                }
            }
            finally
            {
                UnityEngine.Object.DestroyImmediate(texture);
            }
            File.WriteAllText(output, JsonUtility.ToJson(report, true));
            Debug.Log($"[ASTC_CORPUS_FIXTURE] {fixture} cases={report.Cases.Count}");
        }
    }

    private static Color32[] LoadAssetPixels(string name, int size)
    {
        var png = Resources.Load<TextAsset>("AstcCorpusSource_" + name);
        if (png == null)
            throw new InvalidOperationException($"Missing PNG bytes for {name}.");
        var original = new Texture2D(2, 2, TextureFormat.RGBA32, false, true);
        try
        {
            if (!ImageConversion.LoadImage(original, png.bytes))
                throw new InvalidOperationException($"Cannot decode {name} PNG.");
            Color32[] source = original.GetPixels32();
            var resized = new Color32[size * size];
            for (int y = 0; y < size; y++)
            for (int x = 0; x < size; x++)
            {
                int sourceY = (2 * y + 1) * original.height / (2 * size);
                int sourceX = (2 * x + 1) * original.width / (2 * size);
                Color32 pixel = source[sourceY * original.width + sourceX];
                pixel.a = 255;
                resized[y * size + x] = pixel;
            }
            return resized;
        }
        finally
        {
            UnityEngine.Object.DestroyImmediate(original);
        }
    }

    private static void Measure(Texture2D texture, Color32[] source, AstcCompressOptions options,
        int warmups, int sampleCount, string blockPath, Result result)
    {
        for (int i = 0; i < warmups; i++)
        {
            using var warmup = texture.CompressTexture(options);
            if (warmup == null) throw new InvalidOperationException("Encoder warmup failed.");
        }

        var times = new double[sampleCount];
        for (int i = 0; i < sampleCount; i++)
        {
            long start = Stopwatch.GetTimestamp();
            using var raw = texture.CompressTexture(options);
            times[i] = (Stopwatch.GetTimestamp() - start) * 1000.0 / Stopwatch.Frequency;
            if (raw == null) throw new InvalidOperationException("Encoder did not produce an ASTC image.");
            if (i != sampleCount - 1) continue;
            result.OutputBytes = raw.Length;
            byte[] decoded = Encoder.Decompress(raw, texture.width, texture.height, options.BlockSize, false, false, 8, 0);
            if (decoded == null || decoded.Length != source.Length * 4)
                throw new InvalidOperationException("ARM ASTC decoder returned an unexpected image size.");
            double rgbError = 0;
            double alphaError = 0;
            for (int j = 0; j < source.Length; j++)
            {
                Color32 original = source[j];
                int offset = j * 4;
                int r = original.r - decoded[offset];
                int g = original.g - decoded[offset + 1];
                int b = original.b - decoded[offset + 2];
                int a = original.a - decoded[offset + 3];
                rgbError += r * r + g * g + b * b;
                alphaError += a * a;
            }
            result.RgbPsnr = Psnr(rgbError / (3 * source.Length));
            result.RgbaPsnr = Psnr((rgbError + alphaError) / (4 * source.Length));
            result.AlphaPsnr = Psnr(alphaError / source.Length);
            if (blockPath != null)
                File.WriteAllBytes(blockPath, raw.ToArray());
        }
        Array.Sort(times);
        result.P50Ms = (times[(times.Length - 1) / 2] + times[times.Length / 2]) * 0.5;
        result.P95Ms = times[(int)Math.Ceiling(times.Length * 0.95) - 1];
    }

    private static Color32[] CreatePixels(int size, int frequency, bool alpha)
    {
        var pixels = new Color32[size * size];
        for (int y = 0; y < size; y++)
        for (int x = 0; x < size; x++)
        {
            int u = x * 255 / (size - 1);
            int v = y * 255 / (size - 1);
            int wave = 255 - Math.Abs(((x * 3 + y * 5) & 511) - 255);
            int checker = ((x ^ y) & 1) * 255;
            uint noise = unchecked((uint)(x + y * size + 1) * 747796405u + 2891336453u);
            noise = unchecked((noise ^ (noise >> 16)) * 277803737u);
            noise ^= noise >> 22;
            int high = (checker + (int)(noise & 255u)) / 2;
            int detail = frequency == 0 ? 0 : frequency == 1 ? wave : high;
            int red = frequency == 0 ? (3 * u + v + 32) / 5 : (u + detail) / 2;
            int green = frequency == 0 ? (u + 3 * v + 64) / 5 : (v + 255 - detail) / 2;
            int blue = frequency == 0 ? (u + v + 128) / 3 : (u + v + 2 * detail) / 4;
            int opacity = !alpha ? 255 : frequency == 0 ? (u + v + 64) / 3 : (3 * detail + 255 - v) / 4;
            pixels[y * size + x] = new Color32((byte)red, (byte)green, (byte)blue, (byte)opacity);
        }
        return pixels;
    }

    private static double Psnr(double mse)
    {
        return mse == 0 ? 99.99 : 10.0 * Math.Log10(65025.0 / mse);
    }

    private static string GetArg(string[] args, string name, string fallback)
    {
        int index = Array.IndexOf(args, name);
        return index >= 0 && index + 1 < args.Length ? args[index + 1] : fallback;
    }

    private static int GetInt(string[] args, string name, int fallback)
    {
        return int.TryParse(GetArg(args, name, null), NumberStyles.Integer, CultureInfo.InvariantCulture, out int value)
            ? value : fallback;
    }
}

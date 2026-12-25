#if (UNITY_ANDROID || UNITY_OPENHARMONY) && !UNITY_EDITOR && ASTC_GPU_ACCEPTANCE
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Object = UnityEngine.Object;

internal static class AstcStandardMipCopyProbe
{
    [Serializable]
    internal sealed class Result
    {
        public string Format;
        public int Mip, Size;
        public bool Supported, Passed;
        public Vector4 Expected, Actual;
        public string[] Errors;
    }

    private static readonly Color32[] LdrColors =
    {
        new Color32(37, 171, 219, 203),
        new Color32(211, 62, 117, 151),
        new Color32(83, 198, 31, 101)
    };

    private static readonly Vector4[] HdrColors =
    {
        new Vector4(2f, 0.25f, 4f, 0.5f),
        new Vector4(8f, 0.5f, 0.125f, 0.75f),
        new Vector4(0.25f, 3f, 1.5f, 1f)
    };

    internal static Result[] Run()
    {
        var results = new List<Result>();
        var shader = Resources.Load<Shader>("AstcBenchmarkSampleMip");
        var seedShader = Resources.Load<ComputeShader>("AstcStandardMipCopySeed");
        ProbeFormat(GraphicsFormat.RGBA_ASTC4X4_UNorm, false, false, shader, seedShader, results);
        ProbeFormat(GraphicsFormat.RGBA_ASTC4X4_SRGB, false, true, shader, seedShader, results);
        ProbeFormat(GraphicsFormatUtility.GetGraphicsFormat(TextureFormat.ASTC_HDR_4x4, false),
            true, false, shader, seedShader, results);
        return results.ToArray();
    }

    private static void ProbeFormat(GraphicsFormat format, bool hdr, bool srgb, Shader shader,
        ComputeShader seedShader, List<Result> results)
    {
#if UNITY_2023_2_OR_NEWER
        bool supported = SystemInfo.IsFormatSupported(format, GraphicsFormatUsage.Sample);
#else
        bool supported = SystemInfo.IsFormatSupported(format, FormatUsage.Sample);
#endif
        var active = new Result[3];
        for (int mip = 0; mip < active.Length; ++mip)
        {
            active[mip] = new Result
            {
                Format = format.ToString(), Mip = mip, Size = 4 >> mip,
                Supported = supported, Expected = ExpectedColor(mip, hdr, srgb),
                Errors = Array.Empty<string>()
            };
        }
        results.AddRange(active);
        if (!supported || shader == null || !shader.isSupported || seedShader == null)
        {
            string message = supported ? "Mip probe shaders are unavailable." : "ASTC sampling format is unavailable.";
            foreach (var result in active)
                result.Errors = new[] { message };
            return;
        }

        const GraphicsFormat blockFormat = GraphicsFormat.R32G32B32A32_UInt;
        Texture2D destination = null;
        RenderTexture blocks = null, pixels = null;
        Material material = null;
        string step = "Allocate ASTC destination";
        try
        {
            destination = new Texture2D(4, 4, format, TextureCreationFlags.MipChain);
            destination.Apply(false, true);
            if (destination.graphicsFormat != format || destination.mipmapCount != active.Length)
                throw new InvalidOperationException("ASTC destination did not retain the requested format and mip chain.");
            step = "Allocate integer and sample surfaces";
            blocks = new RenderTexture(new RenderTextureDescriptor(1, 1, blockFormat, 0)
            {
                enableRandomWrite = true
            });
            var sampleFormat = hdr ? GraphicsFormat.R16G16B16A16_SFloat : GraphicsFormat.R8G8B8A8_UNorm;
            pixels = new RenderTexture(new RenderTextureDescriptor(4, 4, sampleFormat, 0));
            if (!blocks.Create() || !pixels.Create() || blocks.graphicsFormat != blockFormat ||
                pixels.graphicsFormat != sampleFormat)
                throw new InvalidOperationException("Probe could not allocate the required integer and sample surfaces.");

            material = new Material(shader);
            step = "Find seed kernel";
            int seedKernel = seedShader.FindKernel("WriteBlock");
            using var command = new CommandBuffer { name = "ASTC whole-mip copy probe" };
            foreach (var result in active)
                ProbeMip(result, hdr, seedShader, seedKernel, blocks, destination, pixels, material, command);
        }
        catch (Exception exception)
        {
            foreach (var result in active)
                result.Errors = new[] { step + " - " + exception };
        }
        finally
        {
            Object.Destroy(material);
            Object.Destroy(pixels);
            Object.Destroy(blocks);
            Object.Destroy(destination);
        }
    }

    private static void ProbeMip(Result result, bool hdr, ComputeShader seedShader, int seedKernel,
        RenderTexture blocks, Texture2D destination, RenderTexture pixels, Material material, CommandBuffer command)
    {
        var errors = new ConcurrentQueue<string>();
        string step = "Record seed dispatch";
        Application.logMessageReceivedThreaded += RecordError;
        try
        {
            command.Clear();
            uint[] seed = KnownBlock(result.Mip, hdr);
            command.SetComputeIntParams(seedShader, "_AstcMipProbeData", unchecked((int)seed[0]),
                unchecked((int)seed[1]), unchecked((int)seed[2]), unchecked((int)seed[3]));
            command.SetComputeTextureParam(seedShader, seedKernel, "_AstcMipProbeTarget", blocks);
            command.DispatchCompute(seedShader, seedKernel, 1, 1, 1);
            step = "Record whole-mip copy";
            command.CopyTexture(blocks, 0, 0, destination, 0, result.Mip);
            material.SetFloat("_AstcBenchMip", result.Mip);
            command.Blit(destination, pixels, material);
            step = "Submit copy and sample";
            Graphics.ExecuteCommandBuffer(command);
            step = "Read sampled pixels";
            var request = AsyncGPUReadback.Request(pixels);
            request.WaitForCompletion();
            if (request.hasError)
                throw new InvalidOperationException("Probe pixel readback failed.");

            if (hdr)
            {
                var data = request.GetData<ushort>();
                if (data.Length != 4 * 4 * 4)
                    throw new InvalidOperationException("Unexpected HDR pixel data length.");
                for (int i = 0; i < data.Length; i += 4)
                {
                    var actual = new Vector4(Mathf.HalfToFloat(data[i]), Mathf.HalfToFloat(data[i + 1]),
                        Mathf.HalfToFloat(data[i + 2]), Mathf.HalfToFloat(data[i + 3]));
                    if (!CheckPixel(result, actual, 1f / 1024f))
                        break;
                }
            }
            else
            {
                var data = request.GetData<Color32>();
                if (data.Length != 4 * 4)
                    throw new InvalidOperationException("Unexpected LDR pixel data length.");
                foreach (var pixel in data)
                {
                    if (!CheckPixel(result, ToVector(pixel), 2f / 255f))
                        break;
                }
            }
        }
        catch (Exception exception)
        {
            errors.Enqueue(step + " - " + exception);
        }
        finally
        {
            Application.logMessageReceivedThreaded -= RecordError;
        }
        result.Errors = errors.ToArray();
        result.Passed = errors.IsEmpty;

        void RecordError(string message, string stackTrace, LogType type)
        {
            if (type == LogType.Error || type == LogType.Exception || type == LogType.Assert)
                errors.Enqueue(message + "\n" + stackTrace);
        }

        bool CheckPixel(Result sample, Vector4 actual, float tolerance)
        {
            sample.Actual = actual;
            for (int channel = 0; channel < 4; ++channel)
            {
                if (!(Mathf.Abs(actual[channel] - sample.Expected[channel]) <= tolerance))
                {
                    errors.Enqueue("Sampled color disagrees with the known ASTC constant block.");
                    return false;
                }
            }
            return true;
        }
    }

    private static Vector4 ToVector(Color32 color) => (Vector4)(Color)color;

    private static Vector4 ExpectedColor(int mip, bool hdr, bool srgb)
    {
        if (hdr)
            return HdrColors[mip];
        Color color = LdrColors[mip];
        return srgb && QualitySettings.activeColorSpace == ColorSpace.Linear ? color.linear : color;
    }

    private static uint[] KnownBlock(int mip, bool hdr)
    {
        // ASTC void-extent marker and all-ones extents, followed by four 16-bit constants.
        if (hdr)
        {
            Vector4 color = HdrColors[mip];
            return new[]
            {
                0xFFFFFFFCu, 0xFFFFFFFFu, Pack(Mathf.FloatToHalf(color.x), Mathf.FloatToHalf(color.y)),
                Pack(Mathf.FloatToHalf(color.z), Mathf.FloatToHalf(color.w))
            };
        }
        Color32 ldr = LdrColors[mip];
        return new[]
        {
            0xFFFFFDFCu, 0xFFFFFFFFu, Pack(ldr.r * 257u, ldr.g * 257u), Pack(ldr.b * 257u, ldr.a * 257u)
        };
    }

    private static uint Pack(uint low, uint high) => low | (high << 16);
}
#endif

using System;
using System.Collections.Generic;
using System.Security.Cryptography;
using Aperture.Astcenc.Runtime;
using NUnit.Framework;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Object = UnityEngine.Object;

namespace Aperture.Astcenc.Tests
{
#if !ASTC_STRIP_4X4
    public sealed class AstcLdr4x4ApiTests
    {
        private const BlockSize Four = BlockSize.ASTC_4x4;
        private static readonly GraphicsFormat AstcFormat = GraphicsFormat.RGBA_ASTC4X4_UNorm;

        private static IEnumerable<CompressQuality> AvailableTiers()
        {
#if !ASTC_STRIP_FAST
            yield return CompressQuality.Fast;
#endif
#if !ASTC_STRIP_MED
            yield return CompressQuality.Medium;
#endif
#if !ASTC_STRIP_FULL
            yield return CompressQuality.Thorough;
#endif
            yield break;
        }

        private static void RequireCompute()
        {
            TestContext.WriteLine($"{SystemInfo.graphicsDeviceType} / {SystemInfo.graphicsDeviceName}");
            if (!Encoder.IsGpuSupported || !Encoder.IsCpuSupported)
                Assert.Ignore("The GPU encoder and native Arm decoder are required.");
        }

        private static Color32[] Pattern(int width, int height, int mip)
        {
            var pixels = new Color32[width * height];
            for (int y = 0; y < height; y++)
            for (int x = 0; x < width; x++)
            {
                pixels[y * width + x] = new Color32((byte)(17*x + 2*y + 43*mip),
                    (byte)(255 - 3*x - 6*y - 29*mip), (byte)(9*x + 10*y + 19*mip),
                    (byte)(9*x + 7*y + 24*mip));
            }
            return pixels;
        }

        private static Texture2D Source(int width, int height, bool mips)
        {
            var tex = new Texture2D(width, height, TextureFormat.RGBA32, mips, true);
            for (int m = 0; m < tex.mipmapCount; m++)
            {
                int w = Math.Max(1, width >> m);
                int h = Math.Max(1, height >> m);
                tex.SetPixels32(Pattern(w, h, m), m);
            }
            tex.Apply(false, false);
            return tex;
        }

        private static AstcCompressOptions Options(CompressQuality tier, bool mips)
        {
            var o = AstcCompressOptions.Default;
            o.Backend = EncodeBackend.Gpu;
            o.BlockSize = Four;
            o.Quality = tier;
            o.IncludeMipmaps = mips;
            o.GenerateMipmaps = false;
            o.UseAlphaWeight = false;
            return o;
        }

        [TestCaseSource(nameof(AvailableTiers))]
        public void SynchronousMipChainMatchesSeparateMipEncodes(CompressQuality tier)
        {
            RequireCompute();
            var source = Source(19, 13, true);
            try
            {
                using var all = source.CompressTexture(Options(tier, true));
                Assert.IsNotNull(all);
                byte[] chain = all.ToArray();
                int offset = 0;
                for (int m = 0; m < source.mipmapCount; m++)
                {
                    int w = Math.Max(1, source.width >> m);
                    int h = Math.Max(1, source.height >> m);
                    var single = new Texture2D(w, h, TextureFormat.RGBA32, false, true);
                    try
                    {
                        var input = source.GetPixels32(m);
                        single.SetPixels32(input);
                        single.Apply(false, false);
                        using var raw = single.CompressTexture(Options(tier, false));
                        Assert.IsNotNull(raw);
                        byte[] bytes = raw.ToArray();
                        int length = ((w + 3) / 4) * ((h + 3) / 4) * 16;
                        Assert.AreEqual(length, bytes.Length);
                        CollectionAssert.AreEqual(bytes, new ArraySegment<byte>(chain, offset, length), $"mip {m}");
                        byte[] rgba = Encoder.Decompress(raw, w, h, Four, false, false, 8);
                        Assert.AreEqual(w * h * 4, rgba.Length);
                        long totalError = 0;
                        for (int i = 0; i < input.Length; i++)
                        {
                            int dr = input[i].r - rgba[4*i], dg = input[i].g - rgba[4*i+1];
                            int db = input[i].b - rgba[4*i+2], da = input[i].a - rgba[4*i+3];
                            totalError += dr*dr + dg*dg + db*db + da*da;
                        }
                        Assert.Less(totalError, 4L * w * h * 40 * 40, $"mip {m} decoded error");
                        offset += length;
                    }
                    finally { Object.DestroyImmediate(single); }
                }
                Assert.AreEqual(chain.Length, offset);
                using var sha = SHA256.Create();
                TestContext.WriteLine($"{tier} {source.mipmapCount} mips {offset} bytes SHA256={BitConverter.ToString(sha.ComputeHash(chain)).Replace("-", "")}");
            }
            finally { Object.DestroyImmediate(source); }
        }

        [TestCaseSource(nameof(AvailableTiers))]
        public void CommandBufferWritesOnlyRequestedMipAndRegion(CompressQuality tier)
        {
            RequireCompute();
            if (!SystemInfo.IsFormatSupported(AstcFormat, FormatUsage.Sample) ||
                (SystemInfo.copyTextureSupport & CopyTextureSupport.RTToTexture) == 0)
                Assert.Ignore($"Native ASTC texture sampling and RT-to-texture copy are required on {SystemInfo.graphicsDeviceType}.");
            var source = Source(16, 16, true);
            var mipSource = new Texture2D(8, 8, TextureFormat.RGBA32, false, true);
            var destination = new Texture2D(32, 32, AstcFormat, TextureCreationFlags.MipChain);
            try
            {
                // Valid opaque black void-extent block repeated in all untouched regions.
                byte[] black = { 0xFC, 0xFD, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
                                 0, 0, 0, 0, 0, 0, 0xFF, 0xFF };
                for (int mip = 0; mip < destination.mipmapCount; mip++)
                {
                    int side = Math.Max(1, 32 >> mip);
                    int blocks = ((side + 3) / 4) * ((side + 3) / 4);
                    var data = new byte[blocks * 16];
                    for (int i = 0; i < blocks; i++) Buffer.BlockCopy(black, 0, data, i * 16, 16);
                    destination.SetPixelData(data, mip);
                }
                destination.Apply(false, true);
                mipSource.SetPixels32(source.GetPixels32(1));
                mipSource.Apply(false, false);
                using var raw = mipSource.CompressTexture(Options(tier, false));
                Assert.IsNotNull(raw);
                byte[] expected = Encoder.Decompress(raw, 8, 8, Four, false, false, 8);
                using var commands = new CommandBuffer();
                Encoder.Encode(commands, source, destination, blockSize: Four, quality: tier,
                    sourceMip: 1, destMip: 1, destX: 4, destY: 8);
                Graphics.ExecuteCommandBuffer(commands);
                for (int m = 0; m <= 2; m++)
                {
                    int side = 32 >> m;
                    var copied = new Texture2D(side, side, AstcFormat, TextureCreationFlags.None);
                    var rt = RenderTexture.GetTemporary(side, side, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
                    try
                    {
                        copied.filterMode = FilterMode.Point;
                        Graphics.CopyTexture(destination, 0, m, copied, 0, 0);
                        Graphics.Blit(copied, rt);
                        var request = AsyncGPUReadback.Request(rt, 0, TextureFormat.RGBA32);
                        request.WaitForCompletion();
                        Assert.IsFalse(request.hasError);
                        var decoded = request.GetData<Color32>();
                        for (int y = 0; y < side; y++)
                        for (int x = 0; x < side; x++)
                        {
                            var got = decoded[y * side + x];
                            var wanted = new Color32(0, 0, 0, 255);
                            if (m == 1 && x >= 4 && x < 12 && y >= 8)
                            {
                                int i = 4 * ((y - 8) * 8 + x - 4);
                                wanted = new Color32(expected[i], expected[i+1], expected[i+2], expected[i+3]);
                            }
                            int max = Math.Max(Math.Max(Math.Abs(got.r-wanted.r),Math.Abs(got.g-wanted.g)),
                                Math.Max(Math.Abs(got.b-wanted.b),Math.Abs(got.a-wanted.a)));
                            Assert.LessOrEqual(max, 1, $"mip {m}, ({x},{y})");
                        }
                    }
                    finally { RenderTexture.ReleaseTemporary(rt); Object.DestroyImmediate(copied); }
                }
            }
            finally
            {
                Object.DestroyImmediate(destination);
                Object.DestroyImmediate(mipSource);
                Object.DestroyImmediate(source);
            }
        }
    }
#endif
}

using System;
using System.Collections.Generic;
using Aperture.Astcenc.Runtime;
using NUnit.Framework;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Tests
{
#if !ASTC_STRIP_FAST && !ASTC_STRIP_MED && !ASTC_STRIP_FULL
    public sealed class AstcLargeBlockSelectionTests
    {
        private static IEnumerable<TestCaseData> Footprints()
        {
#if !ASTC_STRIP_4X4
            yield return new TestCaseData(BlockSize.ASTC_4x4, 4, GraphicsFormat.RGBA_ASTC4X4_UNorm);
#endif
#if !ASTC_STRIP_5X5
            yield return new TestCaseData(BlockSize.ASTC_5x5, 5, GraphicsFormat.RGBA_ASTC5X5_UNorm);
#endif
#if !ASTC_STRIP_6X6
            yield return new TestCaseData(BlockSize.ASTC_6x6, 6, GraphicsFormat.RGBA_ASTC6X6_UNorm);
#endif
#if !ASTC_STRIP_8X8
            yield return new TestCaseData(BlockSize.ASTC_8x8, 8, GraphicsFormat.RGBA_ASTC8X8_UNorm);
#endif
#if !ASTC_STRIP_10X10
            yield return new TestCaseData(BlockSize.ASTC_10x10, 10, GraphicsFormat.RGBA_ASTC10X10_UNorm);
#endif
#if !ASTC_STRIP_12X12
            yield return new TestCaseData(BlockSize.ASTC_12x12, 12, GraphicsFormat.RGBA_ASTC12X12_UNorm);
#endif
            yield break;
        }

        [TestCaseSource(nameof(Footprints))]
        public void HigherTiersRetainOrImproveDecodedBlocks(BlockSize footprint, int blockSide, GraphicsFormat format)
        {
            if (!Encoder.IsGpuSupported || !Encoder.IsCpuSupported)
                Assert.Ignore("This check requires GPU encoding and the Arm decoder.");
            if (blockSide > 4 && (
                !SystemInfo.IsFormatSupported(format, FormatUsage.Sample) ||
                (SystemInfo.copyTextureSupport & CopyTextureSupport.RTToTexture) == 0))
                Assert.Ignore("This footprint requires an ASTC sampling device with RT-to-texture copies.");

            const int width = 37, height = 23;
            var pixels = new Color32[width * height];
            for (int y = 0; y < height; ++y)
            for (int x = 0; x < width; ++x)
            {
                int detail = ((x ^ y) & 1) * 110 + (17 * x + 31 * y) % 121;
                pixels[y * width + x] = new Color32((byte)detail, (byte)(250-detail),
                    (byte)((detail+3*x)/2), x < 12 ? (byte)255 : (byte)((detail+5*y)/2));
            }

            var source = new Texture2D(width, height, TextureFormat.RGBA32, false, true);
            try
            {
                source.SetPixels32(pixels);
                source.Apply(false, false);
                var options = AstcCompressOptions.Default;
                options.BlockSize = footprint;
                options.Backend = EncodeBackend.Gpu;
                options.IncludeMipmaps = false;
                options.UseAlphaWeight = false;
                var tiers = new[] { CompressQuality.Fast, CompressQuality.Medium, CompressQuality.Thorough };
                int columns = (width + blockSide - 1) / blockSide;
                int count = columns * ((height + blockSide - 1) / blockSide);
                long[] previousRgb = null, previousRgba = null, previousAlpha = null;
                foreach (var tier in tiers)
                {
                    options.Quality = tier;
                    using var raw = source.CompressTexture(options);
                    Assert.IsNotNull(raw);
                    Assert.AreEqual(count * 16, raw.Length);
                    byte[] rgba = Encoder.Decompress(raw, width, height, footprint, false, false, 8);
                    var rgbError = new long[count];
                    var rgbaError = new long[count];
                    var alphaError = new long[count];
                    for (int y = 0; y < height; ++y)
                    for (int x = 0; x < width; ++x)
                    {
                        int index = y * width + x;
                        int block = (y / blockSide) * columns + x / blockSide;
                        int r = pixels[index].r - rgba[index*4];
                        int g = pixels[index].g - rgba[index*4+1];
                        int b = pixels[index].b - rgba[index*4+2];
                        int a = pixels[index].a - rgba[index*4+3];
                        int rgb = r*r + g*g + b*b;
                        rgbError[block] += rgb;
                        rgbaError[block] += rgb + a*a;
                        alphaError[block] += a*a;
                    }
                    if (previousRgb != null)
                    {
                        for (int block = 0; block < count; ++block)
                        {
                            Assert.LessOrEqual(rgbError[block], previousRgb[block], $"{tier} RGB block {block}");
                            Assert.LessOrEqual(rgbaError[block], previousRgba[block], $"{tier} RGBA block {block}");
                            Assert.LessOrEqual(alphaError[block], previousAlpha[block], $"{tier} Alpha block {block}");
                        }
                    }
                    previousRgb = rgbError;
                    previousRgba = rgbaError;
                    previousAlpha = alphaError;
                }
            }
            finally
            {
                UnityEngine.Object.DestroyImmediate(source);
            }
        }
#if !ASTC_STRIP_6X6
        [Test]
        public void DirectSelectionSamplesTheRequestedMipAndDestinationRegion()
        {
            const int side = 12, destSide = 24;
            const BlockSize footprint = BlockSize.ASTC_6x6;
            const GraphicsFormat format = GraphicsFormat.RGBA_ASTC6X6_UNorm;
            if (!Encoder.IsGpuSupported || !Encoder.IsCpuSupported ||
                !SystemInfo.supportsAsyncGPUReadback || !SystemInfo.IsFormatSupported(format, FormatUsage.Sample) ||
                (SystemInfo.copyTextureSupport & CopyTextureSupport.RTToTexture) == 0)
                Assert.Ignore("This case requires GPU readback and native ASTC 6x6 sampling.");

            var src = new Texture2D(side * 2, side * 2, TextureFormat.RGBA32, true, true);
            var singleMip = new Texture2D(side, side, TextureFormat.RGBA32, false, true);
            var dst = new Texture2D(destSide * 2, destSide * 2, format, TextureCreationFlags.MipChain);
            var decodedMip = new Texture2D(destSide, destSide, format, TextureCreationFlags.None);
            var rt = RenderTexture.GetTemporary(destSide, destSide, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
            try
            {
                var pixels = new Color32[side * side];
                for (int i = 0; i < pixels.Length; i++)
                    pixels[i] = new Color32((byte)(13*i), (byte)(11*(i/side)), (byte)(255-3*i), (byte)(5*i));
                singleMip.SetPixels32(pixels);
                singleMip.Apply(false, false);
                src.SetPixels32(pixels, 1);
                src.Apply(false, false);

                // A valid black opaque void-extent block for every untouched texel.
                byte[] black = { 0xfc,0xfd,0xff,0xff,0xff,0xff,0xff,0xff,0,0,0,0,0,0,0xff,0xff };
                for (int m = 0; m < dst.mipmapCount; m++)
                {
                    int blocks = (Math.Max(1, dst.width >> m) + 5) / 6;
                    var bytes = new byte[blocks * blocks * 16];
                    for (int i = 0; i < bytes.Length; i += 16)
                        Buffer.BlockCopy(black, 0, bytes, i, 16);
                    dst.SetPixelData(bytes, m);
                }
                dst.Apply(false, true);
                var options = AstcCompressOptions.Default;
                options.Backend = EncodeBackend.Gpu;
                options.BlockSize = footprint;
                options.Quality = CompressQuality.Thorough;
                options.IncludeMipmaps = false;
                using var raw = singleMip.CompressTexture(options);
                Assert.IsNotNull(raw);
                var expected = Encoder.Decompress(raw, side, side, footprint, false, false, 8);
                using var commands = new CommandBuffer();
                Encoder.Encode(commands, src, dst, blockSize: footprint, quality: options.Quality,
                    sourceMip: 1, destMip: 1, destX: 6, destY: 12);
                Graphics.ExecuteCommandBuffer(commands);
                Graphics.CopyTexture(dst, 0, 1, decodedMip, 0, 0);
                decodedMip.filterMode = FilterMode.Point;
                Graphics.Blit(decodedMip, rt);
                var request = AsyncGPUReadback.Request(rt, 0, TextureFormat.RGBA32);
                request.WaitForCompletion();
                Assert.IsFalse(request.hasError);
                var actual = request.GetData<byte>();
                for (int y = 0; y < destSide; y++)
                for (int x = 0; x < destSide; x++)
                for (int c = 0; c < 4; c++)
                {
                    int want = x >= 6 && x < 6 + side && y >= 12
                        ? expected[((y - 12) * side + x - 6) * 4 + c]
                        : c == 3 ? 255 : 0;
                    Assert.LessOrEqual(Math.Abs(actual[(y * destSide + x) * 4 + c] - want), 1,
                        $"destination ({x},{y}) channel {c}");
                }
            }
            finally
            {
                RenderTexture.ReleaseTemporary(rt);
                UnityEngine.Object.DestroyImmediate(decodedMip);
                UnityEngine.Object.DestroyImmediate(dst);
                UnityEngine.Object.DestroyImmediate(singleMip);
                UnityEngine.Object.DestroyImmediate(src);
            }
        }
#endif
    }
#endif
}

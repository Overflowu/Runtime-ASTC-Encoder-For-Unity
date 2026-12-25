using System;
using System.Collections;
using System.Collections.Generic;
using System.Reflection;
using System.Threading.Tasks;
using Aperture.Astcenc.Editor;
using Aperture.Astcenc.Runtime;
using NUnit.Framework;
using UnityEditor;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using UnityEngine.TestTools;

namespace Aperture.Astcenc.Tests
{
    /// <summary>
    /// Comprehensive EditMode verification suite covering WebGL 2.0 GLSL ES 3.00 shader generation &amp; stripping,
    /// WebGL2 GPU backend stubs, Unity 6 WebGPU safe routing &amp; compute shader stripping, and
    /// <see cref="AstcCompressOptions.FallbackToSoftwareDecompress"/> across Texture2D, RenderTexture,
    /// Cubemap, Texture2DArray, AstcKtxContainer, and AstcCompressionQueue.
    /// </summary>
    public class AstcWebAndFallbackTests
    {
        private static readonly BlockSize[] s_AllBlockSizes =
        {
            BlockSize.ASTC_4x4,
            BlockSize.ASTC_5x5,
            BlockSize.ASTC_6x6,
            BlockSize.ASTC_8x8,
            BlockSize.ASTC_10x10,
            BlockSize.ASTC_12x12,
        };

        [Test]
        public void CompressOptions_Presets_DefaultFallbackToSoftwareDecompressIsFalse()
        {
            Assert.IsFalse(default(AstcCompressOptions).FallbackToSoftwareDecompress);
            Assert.IsFalse(AstcCompressOptions.Default.FallbackToSoftwareDecompress);
            Assert.IsFalse(AstcCompressOptions.NormalMap.FallbackToSoftwareDecompress);
            Assert.IsFalse(AstcCompressOptions.Transparent.FallbackToSoftwareDecompress);
        }

        [Test]
        public void KtxContainer_LoadTexture_SoftwareFallback_DecodesFullMipChain_LdrSrgbAndHdr()
        {
            if (!Encoder.IsCpuSupported)
                Assert.Ignore("Native CPU astcenc library is not available on this host.");

            // 1. LDR Linear 32x16 with full mip chain (6 mips: 32x16 -> 16x8 -> 8x4 -> 4x2 -> 2x1 -> 1x1)
            Texture2D srcLdr = CreatePatternTexture(32, 16, srgb: false, mipChain: true);
            try
            {
                var opts = AstcCompressOptions.Default;
                opts.Backend = EncodeBackend.Cpu;
                opts.BlockSize = BlockSize.ASTC_6x6;
                opts.Quality = CompressQuality.Fast;
                opts.IncludeMipmaps = true;

                byte[] ktx = srcLdr.EncodeToKTX(opts);
                Assert.IsNotNull(ktx);
                Assert.IsTrue(AstcKtxContainer.TryDecode(ktx, out KtxAstcData decoded));
                Assert.AreEqual(srcLdr.mipmapCount, decoded.MipCount);

                // Exercise explicit multi-mip software decompression directly regardless of host ASTC hardware support.
                Texture2D softLdr = InvokeSoftwareDecompressToTexture(
                    decoded.RawAstcPayload,
                    decoded.Width,
                    decoded.Height,
                    decoded.MipCount,
                    decoded.BlockSize,
                    decoded.GraphicsFormat,
                    makeNoLongerReadable: false,
                    textureName: "SoftLdrMips");
                try
                {
                    Assert.IsNotNull(softLdr);
                    Assert.AreEqual(32, softLdr.width);
                    Assert.AreEqual(16, softLdr.height);
                    Assert.AreEqual(srcLdr.mipmapCount, softLdr.mipmapCount);
                    Assert.AreEqual(GraphicsFormat.R8G8B8A8_UNorm, softLdr.graphicsFormat);

                    double mip0Psnr = ComputeColorPsnr(srcLdr.GetPixels(0), softLdr.GetPixels(0));
                    Assert.Greater(mip0Psnr, 28.0, $"Expected LDR mip 0 PSNR > 28 dB, got {mip0Psnr:F2} dB");

                    Color tailRef = srcLdr.GetPixels(srcLdr.mipmapCount - 1)[0];
                    Color tailGot = softLdr.GetPixels(softLdr.mipmapCount - 1)[0];
                    Assert.Less(Mathf.Abs(tailRef.r - tailGot.r), 0.15f, "1x1 mip tail red channel drifted excessively.");
                }
                finally
                {
                    if (softLdr != null) UnityEngine.Object.DestroyImmediate(softLdr);
                }

                if (!SystemInfo.IsFormatSupported(GraphicsFormat.RGBA_ASTC6X6_UNorm, FormatUsage.Sample))
                {
                    LogAssert.Expect(LogType.Error, new System.Text.RegularExpressions.Regex("software decompression fallback is disabled"));
                    Texture2D disabledFallback = AstcKtxContainer.LoadTexture(ktx, makeNoLongerReadable: false, textureName: "NoFallback", fallbackToSoftwareDecompress: false);
                    Assert.IsNull(disabledFallback);
                }
            }
            finally
            {
                UnityEngine.Object.DestroyImmediate(srcLdr);
            }

            // 2. LDR sRGB preserves R8G8B8A8_SRGB format on software decompression
            Texture2D srcSrgb = CreatePatternTexture(16, 16, srgb: true, mipChain: true);
            try
            {
                var opts = AstcCompressOptions.Default;
                opts.Backend = EncodeBackend.Cpu;
                opts.BlockSize = BlockSize.ASTC_4x4;
                opts.Quality = CompressQuality.Fast;
                opts.IncludeMipmaps = true;

                byte[] ktx = srcSrgb.EncodeToKTX(opts);
                Assert.IsTrue(AstcKtxContainer.TryDecode(ktx, out KtxAstcData decoded));
                Assert.AreEqual(GraphicsFormat.RGBA_ASTC4X4_SRGB, decoded.GraphicsFormat);

                Texture2D softSrgb = InvokeSoftwareDecompressToTexture(
                    decoded.RawAstcPayload,
                    decoded.Width,
                    decoded.Height,
                    decoded.MipCount,
                    decoded.BlockSize,
                    decoded.GraphicsFormat,
                    makeNoLongerReadable: false);
                try
                {
                    Assert.IsNotNull(softSrgb);
                    Assert.AreEqual(GraphicsFormat.R8G8B8A8_SRGB, softSrgb.graphicsFormat);
                    Assert.AreEqual(srcSrgb.mipmapCount, softSrgb.mipmapCount);
                }
                finally
                {
                    if (softSrgb != null) UnityEngine.Object.DestroyImmediate(softSrgb);
                }
            }
            finally
            {
                UnityEngine.Object.DestroyImmediate(srcSrgb);
            }

            // 3. HDR RGBAHalf preserves R16G16B16A16_SFloat format on software decompression
            var srcHdr = new Texture2D(16, 16, GraphicsFormat.R16G16B16A16_SFloat, TextureCreationFlags.MipChain);
            try
            {
                var hdrColors = new Color[16 * 16];
                for (int i = 0; i < hdrColors.Length; i++)
                    hdrColors[i] = new Color(1.5f + (i % 16) * 0.25f, 0.5f, 2.25f, 1.0f);
                srcHdr.SetPixels(hdrColors);
                srcHdr.Apply(true, false);

                var opts = AstcCompressOptions.Default;
                opts.Backend = EncodeBackend.Cpu;
                opts.BlockSize = BlockSize.ASTC_6x6;
                opts.Quality = CompressQuality.Fast;
                opts.IncludeMipmaps = true;

                byte[] ktx = srcHdr.EncodeToKTX(opts);
                Assert.IsTrue(AstcKtxContainer.TryDecode(ktx, out KtxAstcData decoded));
                Assert.AreEqual(GraphicsFormat.RGBA_ASTC6X6_UFloat, decoded.GraphicsFormat);

                Texture2D softHdr = InvokeSoftwareDecompressToTexture(
                    decoded.RawAstcPayload,
                    decoded.Width,
                    decoded.Height,
                    decoded.MipCount,
                    decoded.BlockSize,
                    decoded.GraphicsFormat,
                    makeNoLongerReadable: false);
                try
                {
                    Assert.IsNotNull(softHdr);
                    Assert.AreEqual(GraphicsFormat.R16G16B16A16_SFloat, softHdr.graphicsFormat);
                    Assert.AreEqual(srcHdr.mipmapCount, softHdr.mipmapCount);
                    Color c0 = softHdr.GetPixel(8, 8);
                    Assert.Greater(c0.r, 1.2f, "HDR values > 1.0 must survive ASTC HDR round-trip software decompression.");
                    Assert.Greater(c0.b, 1.8f);
                }
                finally
                {
                    if (softHdr != null) UnityEngine.Object.DestroyImmediate(softHdr);
                }
            }
            finally
            {
                UnityEngine.Object.DestroyImmediate(srcHdr);
            }
        }

        [UnityTest]
        public IEnumerator CompressToTexture_SyncAndAsync_FallbackToSoftwareDecompress_WorksForCpuGpuAndRenderTexture()
        {
            if (!Encoder.IsCpuSupported)
                Assert.Ignore("Native CPU astcenc library is not available on this host.");

            bool hardwareAstc = SystemInfo.IsFormatSupported(GraphicsFormat.RGBA_ASTC6X6_UNorm, FormatUsage.Sample);

            Texture2D src = CreatePatternTexture(32, 32, srgb: false, mipChain: true);
            Texture2D syncCpuOut = null;
            Texture2D asyncAutoOut = null;
            try
            {
                var cpuOpts = AstcCompressOptions.Default;
                cpuOpts.Backend = EncodeBackend.Cpu;
                cpuOpts.BlockSize = BlockSize.ASTC_6x6;
                cpuOpts.Quality = CompressQuality.Fast;
                cpuOpts.IncludeMipmaps = true;
                cpuOpts.MakeNoLongerReadable = false;
                cpuOpts.FallbackToSoftwareDecompress = true;

                syncCpuOut = src.CompressToTexture(cpuOpts);
                Assert.IsNotNull(syncCpuOut);
                Assert.AreEqual(32, syncCpuOut.width);
                Assert.AreEqual(src.mipmapCount, syncCpuOut.mipmapCount);
                Assert.AreEqual(
                    hardwareAstc ? GraphicsFormat.RGBA_ASTC6X6_UNorm : GraphicsFormat.R8G8B8A8_UNorm,
                    syncCpuOut.graphicsFormat);

                var autoOpts = cpuOpts;
                autoOpts.Backend = EncodeBackend.Auto;
                Task<Texture2D> asyncTask = src.CompressToTextureAsync(autoOpts);
                while (!asyncTask.IsCompleted)
                    yield return null;

                Assert.IsFalse(asyncTask.IsFaulted, asyncTask.Exception?.ToString());
                asyncAutoOut = asyncTask.Result;
                Assert.IsNotNull(asyncAutoOut);
                Assert.AreEqual(32, asyncAutoOut.width);
                Assert.AreEqual(src.mipmapCount, asyncAutoOut.mipmapCount);
            }
            finally
            {
                if (syncCpuOut != null) UnityEngine.Object.DestroyImmediate(syncCpuOut);
                if (asyncAutoOut != null) UnityEngine.Object.DestroyImmediate(asyncAutoOut);
                UnityEngine.Object.DestroyImmediate(src);
            }

            if (Encoder.IsGpuSupported)
            {
                var rt = new RenderTexture(32, 32, 0, RenderTextureFormat.ARGB32, RenderTextureReadWrite.Linear);
                rt.Create();
                Texture2D rtOut = null;
                try
                {
                    var rtOpts = AstcCompressOptions.Default;
                    rtOpts.Backend = EncodeBackend.Gpu;
                    rtOpts.BlockSize = BlockSize.ASTC_4x4;
                    rtOpts.Quality = CompressQuality.Fast;
                    rtOpts.GenerateMipmaps = true;
                    rtOpts.MakeNoLongerReadable = false;
                    rtOpts.FallbackToSoftwareDecompress = true;

                    Task<Texture2D> rtTask = rt.CompressToTextureAsync(rtOpts);
                    while (!rtTask.IsCompleted)
                        yield return null;

                    Assert.IsFalse(rtTask.IsFaulted, rtTask.Exception?.ToString());
                    rtOut = rtTask.Result;
                    Assert.IsNotNull(rtOut);
                    Assert.AreEqual(32, rtOut.width);
                    Assert.AreEqual(6, rtOut.mipmapCount);
                }
                finally
                {
                    if (rtOut != null) UnityEngine.Object.DestroyImmediate(rtOut);
                    rt.Release();
                    UnityEngine.Object.DestroyImmediate(rt);
                }
            }
        }

        [UnityTest]
        public IEnumerator CompressionQueue_EnqueueToTexture_FallbackToSoftwareDecompress_CompletesCpuAndGpu()
        {
            if (!Encoder.IsCpuSupported)
                Assert.Ignore("Native CPU astcenc library is not available on this host.");

            Texture2D srcA = CreatePatternTexture(24, 24, srgb: false, mipChain: true);
            Texture2D srcB = CreatePatternTexture(24, 24, srgb: false, mipChain: false);
            Texture2D outA = null;
            Texture2D outB = null;
            using var queue = new AstcCompressionQueue();
            try
            {
                var cpuOpts = AstcCompressOptions.Default;
                cpuOpts.Backend = EncodeBackend.Cpu;
                cpuOpts.BlockSize = BlockSize.ASTC_6x6;
                cpuOpts.Quality = CompressQuality.Fast;
                cpuOpts.IncludeMipmaps = true;
                cpuOpts.MakeNoLongerReadable = false;
                cpuOpts.FallbackToSoftwareDecompress = true;

                var autoOpts = cpuOpts;
                autoOpts.Backend = EncodeBackend.Auto;
                autoOpts.IncludeMipmaps = false;

                Task<Texture2D> taskA = queue.EnqueueToTexture(srcA, cpuOpts, AstcTaskPriority.Normal);
                Task<Texture2D> taskB = queue.EnqueueToTexture(srcB, autoOpts, AstcTaskPriority.High);

                int safetyFrames = 600;
                while ((!taskA.IsCompleted || !taskB.IsCompleted) && safetyFrames-- > 0)
                {
                    queue.ProcessFrame();
                    yield return null;
                }

                Assert.IsTrue(taskA.IsCompleted && taskB.IsCompleted, "Queue fallback tasks did not complete in time.");
                Assert.IsFalse(taskA.IsFaulted, taskA.Exception?.ToString());
                Assert.IsFalse(taskB.IsFaulted, taskB.Exception?.ToString());

                outA = taskA.Result;
                outB = taskB.Result;
                Assert.IsNotNull(outA);
                Assert.IsNotNull(outB);
                Assert.AreEqual(srcA.mipmapCount, outA.mipmapCount);
                Assert.AreEqual(1, outB.mipmapCount);
            }
            finally
            {
                if (outA != null) UnityEngine.Object.DestroyImmediate(outA);
                if (outB != null) UnityEngine.Object.DestroyImmediate(outB);
                UnityEngine.Object.DestroyImmediate(srcA);
                UnityEngine.Object.DestroyImmediate(srcB);
            }
        }

        [UnityTest]
        public IEnumerator CompressCubemap_And_Texture2DArray_FallbackToSoftwareDecompress_PreservesFacesAndSlices()
        {
            if (!Encoder.IsCpuSupported)
                Assert.Ignore("Native CPU astcenc library is not available on this host.");

            var srcCube = new Cubemap(16, GraphicsFormat.R8G8B8A8_UNorm, TextureCreationFlags.MipChain, 5);
            Cubemap dstCube = null;
            try
            {
                Color[] facePalette =
                {
                    new Color(0.9f, 0.1f, 0.1f, 1f),
                    new Color(0.1f, 0.9f, 0.1f, 1f),
                    new Color(0.1f, 0.2f, 0.9f, 1f),
                    new Color(0.9f, 0.8f, 0.1f, 1f),
                    new Color(0.8f, 0.1f, 0.9f, 1f),
                    new Color(0.1f, 0.9f, 0.9f, 1f),
                };
                for (int face = 0; face < 6; face++)
                {
                    var cols = new Color[16 * 16];
                    for (int i = 0; i < cols.Length; i++) cols[i] = facePalette[face];
                    srcCube.SetPixels(cols, (CubemapFace)face, 0);
                }
                srcCube.Apply(true, false);

                var opts = AstcCompressOptions.Default;
                opts.Backend = EncodeBackend.Cpu;
                opts.BlockSize = BlockSize.ASTC_4x4;
                opts.Quality = CompressQuality.Fast;
                opts.IncludeMipmaps = true;
                opts.MakeNoLongerReadable = false;
                opts.FallbackToSoftwareDecompress = true;

                Task<Cubemap> cubeTask = srcCube.CompressCubemapAsync(opts);
                while (!cubeTask.IsCompleted)
                    yield return null;

                Assert.IsFalse(cubeTask.IsFaulted, cubeTask.Exception?.ToString());
                dstCube = cubeTask.Result;
                Assert.IsNotNull(dstCube);
                Assert.AreEqual(16, dstCube.width);
                Assert.AreEqual(5, dstCube.mipmapCount);

                if (!SystemInfo.IsFormatSupported(GraphicsFormat.RGBA_ASTC4X4_UNorm, FormatUsage.Sample))
                {
                    for (int face = 0; face < 6; face++)
                    {
                        Color got = dstCube.GetPixel((CubemapFace)face, 8, 8);
                        Assert.Less(Mathf.Abs(got.r - facePalette[face].r), 0.08f, $"Cubemap face {face} R mismatch");
                        Assert.Less(Mathf.Abs(got.g - facePalette[face].g), 0.08f, $"Cubemap face {face} G mismatch");
                        Assert.Less(Mathf.Abs(got.b - facePalette[face].b), 0.08f, $"Cubemap face {face} B mismatch");
                    }
                }
            }
            finally
            {
                if (dstCube != null) UnityEngine.Object.DestroyImmediate(dstCube);
                UnityEngine.Object.DestroyImmediate(srcCube);
            }

            var srcArr = new Texture2DArray(16, 16, 3, GraphicsFormat.R8G8B8A8_UNorm, TextureCreationFlags.MipChain, 5);
            Texture2DArray dstArr = null;
            try
            {
                Color[] slicePalette =
                {
                    new Color(0.85f, 0.2f, 0.15f, 1f),
                    new Color(0.15f, 0.85f, 0.25f, 1f),
                    new Color(0.2f, 0.3f, 0.9f, 1f),
                };
                for (int s = 0; s < 3; s++)
                {
                    var cols = new Color[16 * 16];
                    for (int i = 0; i < cols.Length; i++) cols[i] = slicePalette[s];
                    srcArr.SetPixels(cols, s, 0);
                }
                srcArr.Apply(true, false);

                var opts = AstcCompressOptions.Default;
                opts.Backend = EncodeBackend.Cpu;
                opts.BlockSize = BlockSize.ASTC_4x4;
                opts.Quality = CompressQuality.Fast;
                opts.IncludeMipmaps = true;
                opts.MakeNoLongerReadable = false;
                opts.FallbackToSoftwareDecompress = true;

                dstArr = srcArr.CompressTexture2DArray(opts);
                Assert.IsNotNull(dstArr);
                Assert.AreEqual(16, dstArr.width);
                Assert.AreEqual(3, dstArr.depth);
                Assert.AreEqual(5, dstArr.mipmapCount);

                if (!SystemInfo.IsFormatSupported(GraphicsFormat.RGBA_ASTC4X4_UNorm, FormatUsage.Sample))
                {
                    for (int s = 0; s < 3; s++)
                    {
                        Color got = dstArr.GetPixels(s, 0)[0];
                        Assert.Less(Mathf.Abs(got.r - slicePalette[s].r), 0.08f, $"Texture2DArray slice {s} R mismatch");
                        Assert.Less(Mathf.Abs(got.g - slicePalette[s].g), 0.08f, $"Texture2DArray slice {s} G mismatch");
                        Assert.Less(Mathf.Abs(got.b - slicePalette[s].b), 0.08f, $"Texture2DArray slice {s} B mismatch");
                    }
                }
            }
            finally
            {
                if (dstArr != null) UnityEngine.Object.DestroyImmediate(dstArr);
                UnityEngine.Object.DestroyImmediate(srcArr);
            }
        }

        [Test]
        public void WebGL2Shaders_Registry_ContainsAllEnabledVariants_AndRespectsStripConfig()
        {
            Type shadersType = typeof(Encoder).Assembly.GetType("Aperture.Astcenc.Runtime.AstcWebGL2Shaders", throwOnError: false);
            Assert.IsNotNull(shadersType, "Expected internal class Aperture.Astcenc.Runtime.AstcWebGL2Shaders to be compiled.");

            MethodInfo getVert = shadersType.GetMethod("GetFullscreenVertexShader", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
            MethodInfo getMip = shadersType.GetMethod("GetMipFragmentShader", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
            MethodInfo getEncode = shadersType.GetMethod("GetEncodeFragmentShader", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);

            Assert.IsNotNull(getVert, "Missing GetFullscreenVertexShader()");
            Assert.IsNotNull(getMip, "Missing GetMipFragmentShader(bool)");
            Assert.IsNotNull(getEncode, "Missing GetEncodeFragmentShader(BlockSize, bool, CompressQuality)");

            string vert = (string)getVert.Invoke(null, Array.Empty<object>());
            Assert.IsFalse(string.IsNullOrWhiteSpace(vert));
            StringAssert.Contains("#version 300 es", vert);
            StringAssert.Contains("gl_VertexID", vert);

            string mipLdr = (string)getMip.Invoke(null, new object[] { false });
            Assert.IsFalse(string.IsNullOrWhiteSpace(mipLdr));
            StringAssert.Contains("#version 300 es", mipLdr);

            string mipHdr = (string)getMip.Invoke(null, new object[] { true });
            if (AstcStripConfig.IsHdrEnabled)
            {
                Assert.IsFalse(string.IsNullOrWhiteSpace(mipHdr));
                StringAssert.Contains("#version 300 es", mipHdr);
            }
            else
            {
                Assert.IsNull(mipHdr);
            }

            CompressQuality[] tiers = { CompressQuality.Fast, CompressQuality.Medium, CompressQuality.Thorough };
            foreach (BlockSize bs in s_AllBlockSizes)
            {
                foreach (bool isHdr in new[] { false, true })
                {
                    foreach (CompressQuality q in tiers)
                    {
                        bool expectedEnabled = AstcStripConfig.IsBlockSizeEnabled(bs)
                                            && AstcStripConfig.IsQualityEnabled(q)
                                            && (!isHdr || AstcStripConfig.IsHdrEnabled);

                        string frag = (string)getEncode.Invoke(null, new object[] { bs, isHdr, q });
                        if (expectedEnabled)
                        {
                            Assert.IsFalse(string.IsNullOrWhiteSpace(frag), $"Expected GLSL ES 3.00 shader for {bs} HDR={isHdr} {q}");
                            StringAssert.Contains("#version 300 es", frag);
                            StringAssert.Contains("uvec4", frag);
                            StringAssert.Contains("texelFetch", frag);
                        }
                        else
                        {
                            Assert.IsNull(frag, $"Expected stripped shader to be null for {bs} HDR={isHdr} {q}");
                        }
                    }
                }
            }
        }

        [Test]
        public void WebGLAndWebGpu_EditorGuards_AndPureWebGL2ComputeStripping_AreConsistent()
        {
            Type webglBackend = typeof(Encoder).Assembly.GetType("Aperture.Astcenc.Runtime.AstcWebGLGpuBackend", throwOnError: false);
            Assert.IsNotNull(webglBackend, "Expected internal class Aperture.Astcenc.Runtime.AstcWebGLGpuBackend to be compiled.");

            PropertyInfo isActiveProp = webglBackend.GetProperty("IsActivePlatform", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
            PropertyInfo isSupportedProp = webglBackend.GetProperty("IsSupported", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
            Assert.IsNotNull(isActiveProp, "Missing AstcWebGLGpuBackend.IsActivePlatform");
            Assert.IsNotNull(isSupportedProp, "Missing AstcWebGLGpuBackend.IsSupported");
            Assert.IsFalse((bool)isActiveProp.GetValue(null), "AstcWebGLGpuBackend.IsActivePlatform must be false in the Unity Editor.");
            Assert.IsFalse((bool)isSupportedProp.GetValue(null), "AstcWebGLGpuBackend.IsSupported must be false in the Unity Editor.");

            Type gpuBackend = typeof(Encoder).Assembly.GetType("Aperture.Astcenc.Runtime.AstcGpuBackend", throwOnError: true);
            PropertyInfo isWebGpuProp = gpuBackend.GetProperty("IsWebGpuDevice", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
            PropertyInfo supportsSyncProp = gpuBackend.GetProperty("SupportsSyncEncode", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
            Assert.IsNotNull(isWebGpuProp, "Missing AstcGpuBackend.IsWebGpuDevice");
            Assert.IsNotNull(supportsSyncProp, "Missing AstcGpuBackend.SupportsSyncEncode");
            Assert.IsFalse((bool)isWebGpuProp.GetValue(null), "AstcGpuBackend.IsWebGpuDevice must be false in desktop Editor graphics mode.");

            // Verify pure WebGL 2.0 compute shader stripping across all ASTC encoder, utility, and dedicated shaders
            MethodInfo isPureWebGL2 = typeof(AstcComputeShaderStripper).GetMethod(
                "IsPureWebGL2Build",
                BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public,
                null,
                new[] { typeof(BuildTarget), typeof(GraphicsDeviceType[]) },
                null);
            Assert.IsNotNull(isPureWebGL2, "Missing AstcComputeShaderStripper.IsPureWebGL2Build(BuildTarget, GraphicsDeviceType[])");

            bool pureWebGL2 = (bool)isPureWebGL2.Invoke(null, new object[] { BuildTarget.WebGL, new[] { GraphicsDeviceType.OpenGLES3 } });
            Assert.IsTrue(pureWebGL2, "Pure WebGL 2.0 (OpenGLES3 only) must be detected as a pure WebGL 2.0 build.");

            bool standalone = (bool)isPureWebGL2.Invoke(null, new object[] { BuildTarget.StandaloneWindows64, new[] { GraphicsDeviceType.Direct3D11 } });
            Assert.IsFalse(standalone, "Desktop Standalone builds must not trigger pure-WebGL2 compute stripping.");

#if UNITY_6000_0_OR_NEWER
            bool webGpuOnly = (bool)isPureWebGL2.Invoke(null, new object[] { BuildTarget.WebGL, new[] { GraphicsDeviceType.WebGPU } });
            Assert.IsFalse(webGpuOnly, "Unity 6 WebGPU builds must retain WGSL-compatible ASTC compute shaders.");
#endif

            var noDefines = new HashSet<string>();
            Assert.IsTrue(AstcComputeShaderStripper.ShouldStrip("AstcGpuBufferCopy", "CopyTexToBuf", noDefines, isPureWebGL2Build: true));
            Assert.IsTrue(AstcComputeShaderStripper.ShouldStrip("AstcGpuMipGenerator", "DownsampleColor", noDefines, isPureWebGL2Build: true));
            Assert.IsTrue(AstcComputeShaderStripper.ShouldStrip("AstcGpuEncoder_6x6", "EncodeFast", noDefines, isPureWebGL2Build: true));
            Assert.IsTrue(AstcComputeShaderStripper.ShouldStrip("AstcLdr6Fast", "CSMain", noDefines, isPureWebGL2Build: true));
            Assert.IsFalse(AstcComputeShaderStripper.ShouldStrip("UnrelatedHostProjectCompute", "CSMain", noDefines, isPureWebGL2Build: true));
            Assert.IsFalse(AstcComputeShaderStripper.ShouldStrip("AstcGpuBufferCopy", "CopyTexToBuf", noDefines, isPureWebGL2Build: false));
        }

        [UnityTest]
        public IEnumerator E2ESmokeRunner_RunSuiteAsync_PassesInEditor()
        {
            if (!Encoder.IsCpuSupported)
                Assert.Ignore("Native CPU astcenc library is not available on this host.");

            Type runnerType = Type.GetType("AstcE2ESmokeRunner, Assembly-CSharp", throwOnError: false);
            if (runnerType == null)
                Assert.Ignore("AstcE2ESmokeRunner (host project Assembly-CSharp) is not present.");

            MethodInfo runMethod = runnerType.GetMethod("RunSuiteAsync", BindingFlags.Static | BindingFlags.Public);
            Assert.IsNotNull(runMethod, "Missing AstcE2ESmokeRunner.RunSuiteAsync()");

            var task = (Task)runMethod.Invoke(null, Array.Empty<object>());
            while (!task.IsCompleted)
                yield return null;

            if (task.IsFaulted)
                Assert.Fail($"AstcE2ESmokeRunner.RunSuiteAsync faulted: {task.Exception}");
            Assert.IsTrue(task.IsCompletedSuccessfully);
        }

        private static Texture2D InvokeSoftwareDecompressToTexture(
            byte[] rawAstcPayload,
            int width,
            int height,
            int mipCount,
            BlockSize blockSize,
            GraphicsFormat targetAstcFormat,
            bool makeNoLongerReadable,
            string textureName = null,
            int threadCount = 1)
        {
            MethodInfo method = typeof(AstcKtxContainer).GetMethod(
                "SoftwareDecompressToTexture",
                BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public);
            Assert.IsNotNull(method, "Missing AstcKtxContainer.SoftwareDecompressToTexture");
            return (Texture2D)method.Invoke(
                null,
                new object[]
                {
                    rawAstcPayload,
                    width,
                    height,
                    mipCount,
                    blockSize,
                    targetAstcFormat,
                    makeNoLongerReadable,
                    textureName,
                    threadCount,
                });
        }

        private static Texture2D CreatePatternTexture(int width, int height, bool srgb, bool mipChain)
        {
            GraphicsFormat fmt = srgb ? GraphicsFormat.R8G8B8A8_SRGB : GraphicsFormat.R8G8B8A8_UNorm;
            TextureCreationFlags flags = mipChain ? TextureCreationFlags.MipChain : TextureCreationFlags.None;
            int mipCount = mipChain ? (int)Mathf.Floor(Mathf.Log(Mathf.Max(width, height), 2f)) + 1 : 1;
            var tex = new Texture2D(width, height, fmt, mipCount, flags);
            var cols = new Color[width * height];
            for (int y = 0; y < height; y++)
            {
                for (int x = 0; x < width; x++)
                {
                    float u = width > 1 ? (float)x / (width - 1) : 0f;
                    float v = height > 1 ? (float)y / (height - 1) : 0f;
                    cols[y * width + x] = new Color(u, v, (u + v) * 0.5f, 1f);
                }
            }
            tex.SetPixels(cols, 0);
            tex.Apply(mipChain, false);
            return tex;
        }

        private static double ComputeColorPsnr(Color[] a, Color[] b)
        {
            double sq = 0.0;
            int n = Math.Min(a.Length, b.Length);
            for (int i = 0; i < n; i++)
            {
                double dr = (a[i].r - b[i].r) * 255.0;
                double dg = (a[i].g - b[i].g) * 255.0;
                double db = (a[i].b - b[i].b) * 255.0;
                double da = (a[i].a - b[i].a) * 255.0;
                sq += dr * dr + dg * dg + db * db + da * da;
            }
            double mse = n > 0 ? sq / (n * 4.0) : 0.0;
            return mse > 1e-12 ? 10.0 * Math.Log10((255.0 * 255.0) / mse) : 99.99;
        }
    }
}

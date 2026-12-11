using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Object = UnityEngine.Object;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_MediumStripRoute = Shader.PropertyToID("_HdrMediumStripRoute");
        private static readonly int s_MediumStripRouteWrite = Shader.PropertyToID("_CommandHdrRouteWrite");
        private static readonly int s_MediumStripBlocks = Shader.PropertyToID("_AstcHdrMediumStripBlocks");
        private static ComputeShader s_MediumStripClassifier, s_MediumStripReset;
        private static int s_MediumStripClassifyKernel, s_MediumStripResetKernel;

        internal sealed class HdrMediumStripRoute : IDisposable
        {
            internal readonly HdrArguments Arguments = new HdrArguments();
            internal RenderTexture Profile;

            public void Dispose()
            {
                Arguments.Buffer?.Dispose();
                Arguments.SelectiveWork?.Dispose();
                Arguments.FastRoute?.Dispose();
                Arguments.Buffer = Arguments.SelectiveWork = Arguments.FastRoute = null;
                Object.Destroy(Profile);
                Profile = null;
            }
        }

        internal static bool RequiresHdrMediumStrips(Texture source, AstcCompressOptions options, int stripHeight)
        {
            var api = SystemInfo.graphicsDeviceType;
            return stripHeight == 32 && source.width == 1024 && source.height == 1024 &&
                Application.platform == RuntimePlatform.Android &&
                (api == GraphicsDeviceType.Vulkan || api == GraphicsDeviceType.OpenGLES3) &&
                source.graphicsFormat == GraphicsFormat.R16G16B16A16_SFloat &&
                options.BlockSize == AstcEnumValues.Block4x4 && MapQualityTier(options.Quality) == 1u &&
                options.TextureType == TextureType.Default && !options.UseAlphaWeight;
        }

        internal static HdrMediumStripRoute TryCreateHdrMediumStripRoute(Texture2D source, int height)
        {
#if UNITY_2022_3_OR_NEWER
            int columns = source.width / 4, rows = height / 4;
            int count = columns * rows;
            if (height != 32 || source.width != 1024 || source.height != 1024 ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat ||
                !SystemInfo.supportsIndirectArgumentsBuffer || !EnsureHdrMediumStripLoaded())
                return null;
            bool gles = SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
            var route = new HdrMediumStripRoute();
            try
            {
                var descriptor = new RenderTextureDescriptor(1, 1, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
                route.Profile = new RenderTexture(descriptor);
                if (!route.Profile.Create() || route.Profile.graphicsFormat != GraphicsFormat.R32_UInt)
                {
                    route.Dispose();
                    return null;
                }
                route.Arguments.Buffer = NewArguments(k_HdrFastQueueHeaderWords + count);
                route.Arguments.SelectiveWork = NewArguments((gles ? k_GlesSelectiveMediumHeaderWords : k_SelectiveMediumHeaderWords) + count);
                if (gles)
                    route.Arguments.FastRoute = NewArguments(k_HdrFastQueueHeaderWords + count);
                return route;
            }
            catch
            {
                route.Dispose();
                throw;
            }

            static ComputeBuffer NewArguments(int words) => new ComputeBuffer(words, sizeof(uint),
                ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
#else
            return null;
#endif
        }

        private static bool EnsureHdrMediumStripLoaded()
        {
            if (!CanUseHdrFourTiers(AstcEnumValues.Block4x4, 1u, k_ModeHdrRgba) || !EnsureHdrFastQueueLoaded() ||
                !IsLoadStoreSupported(GraphicsFormat.R32_UInt) || !EnsureHdrSelectiveMediumLoaded())
                return false;
            if (s_MediumStripClassifier == null)
            {
                s_MediumStripClassifier = Resources.Load<ComputeShader>("AstcHdrCommandRoute");
                s_MediumStripClassifyKernel = FindSupportedHdrKernel(s_MediumStripClassifier, "ClassifyHdrRoute");
            }
            if (s_MediumStripReset == null)
            {
                s_MediumStripReset = Resources.Load<ComputeShader>("AstcHdrMediumStripReset");
                s_MediumStripResetKernel = FindSupportedHdrKernel(s_MediumStripReset, "ResetStrip");
            }
            return s_MediumStripClassifyKernel >= 0 && s_MediumStripResetKernel >= 0;
        }

        private static void ReleaseHdrMediumStrip()
        {
            s_MediumStripClassifier = s_MediumStripReset = null;
            s_MediumStripClassifyKernel = s_MediumStripResetKernel = -1;
        }

        internal static void RecordHdrMediumStrip(CommandBuffer cmd, Texture2D source, RenderTexture strip,
            Texture2D destination, HdrMediumStripRoute route, int y, ComputeBuffer capture = null)
        {
            if (!EnsureHdrMediumStripLoaded())
                throw new NotSupportedException("The HDR Medium strip shaders are unavailable.");
            if (capture != null && !EnsureCopyShaderLoaded())
                throw new InvalidOperationException("Could not load the HDR strip capture shader.");

            int columns = strip.width / 4, rows = strip.height / 4;
            uint mode = ResolveShaderMode(source.graphicsFormat, TextureType.Default, out _, out _);
            if (y == 0)
            {
                var classifier = s_MediumStripClassifier;
                int kernel = s_MediumStripClassifyKernel;
                SetCommonUniforms(cmd, classifier, source.width, source.height, 0, columns, source.height / 4,
                    mode, false, false, 1u);
                cmd.SetComputeTextureParam(classifier, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(classifier, kernel, s_MediumStripRouteWrite, route.Profile);
                cmd.DispatchCompute(classifier, kernel, 1, 1, 1);
            }

            cmd.CopyTexture(source, 0, 0, 0, y, strip.width, strip.height, strip, 0, 0, 0, 0);
            var blocks = new RenderTargetIdentifier(s_MediumStripBlocks);
            cmd.GetTemporaryRT(s_MediumStripBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            RecordHdrSelectiveMedium(cmd, strip, blocks, strip.width, strip.height, 0, columns, rows,
                mode, null, route.Arguments, route.Profile);
            CopyEncodedMip(cmd, -1, strip, blocks, strip.width, strip.height, 0, columns, rows, mode,
                destination, 0, 0, 0, y, captureBlocks: capture);
            cmd.ReleaseTemporaryRT(s_MediumStripBlocks);
        }

        private static void ResetHdrMediumStrip(CommandBuffer cmd, RenderTexture route, int columns, int rows,
            RenderTargetIdentifier counter, HdrArguments arguments, bool gles)
        {
            var shader = s_MediumStripReset;
            int kernel = s_MediumStripResetKernel;
            cmd.SetComputeTextureParam(shader, kernel, s_MediumStripRoute, route);
            cmd.SetComputeBufferParam(shader, kernel, s_SelectiveMediumWork, arguments.SelectiveWork);
            cmd.SetComputeIntParam(shader, s_PropBlockCountX, columns);
            cmd.SetComputeIntParam(shader, s_PropBlockCountY, rows);
            if (gles)
            {
                cmd.SetComputeBufferParam(shader, kernel, s_HdrFastQueueOutput, arguments.Buffer);
                cmd.SetComputeBufferParam(shader, kernel, s_SelectiveMediumAlphaQueue, arguments.FastRoute);
                cmd.SetComputeTextureParam(shader, kernel, s_HdrBrightTailCounter, counter);
            }
            cmd.DispatchCompute(shader, kernel, 1, 1, 1);
        }
    }
}

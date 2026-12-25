using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Object = UnityEngine.Object;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_HdrMediumStripHeight = 32;
        private static readonly int s_MediumStripBlocks = Shader.PropertyToID("_AstcHdrMediumStripBlocks");
        private static ComputeShader s_MediumStripReset;
        private static int s_MediumStripResetKernel = -1;
        private static RenderTexture s_ProbeHdrStripRT;
        private static int s_ProbeHdrStripHeight;
        private static HdrMediumStripRoute s_ProbeHdrMediumRoute;
        private static HdrFastCallerStripRoute s_ProbeHdrFastRoute;

        internal sealed class HdrMediumStripRoute : IDisposable
        {
            internal RenderTexture Profile;
            internal RenderTexture Repair;
            internal RenderTexture Dual;
            internal ComputeShader ResetShader;
            internal int ResetKernel;

            public void Dispose()
            {
                Object.Destroy(Profile);
                Object.Destroy(Repair);
                Object.Destroy(Dual);
                Profile = Repair = Dual = null;
            }
        }

        internal static bool RequiresHdrMediumStrips(Texture source, AstcCompressOptions options, int stripHeight) =>
            stripHeight == k_HdrMediumStripHeight && source.width == 1024 && source.height == 1024 &&
            Application.platform == RuntimePlatform.Android &&
            (SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan ||
             SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3) &&
            source.graphicsFormat == GraphicsFormat.R16G16B16A16_SFloat &&
            options.BlockSize == AstcEnumValues.Block4x4 && MapQualityTier(options.Quality) == 1u &&
            options.TextureType == TextureType.Default && !options.UseAlphaWeight &&
            CanUseFastCaller(source.graphicsFormat, source.width, source.height, 0, source.width / 4, source.height / 4,
                options.BlockSize, k_ModeHdrRgba);

        internal static HdrMediumStripRoute TryCreateHdrMediumStripRoute(Texture2D source, int height)
        {
#if UNITY_2022_3_OR_NEWER
            int columns = source.width / 4, rows = height / 4;
            if (height != k_HdrMediumStripHeight || source.width != 1024 || source.height != 1024 ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat || !EnsureHdrMediumStripLoaded())
                return null;
            var route = new HdrMediumStripRoute
            {
                ResetShader = s_MediumStripReset,
                ResetKernel = s_MediumStripResetKernel
            };
            try
            {
                route.Profile = Allocate(1, 1);
                route.Repair = Allocate(columns, rows + 1);
                route.Dual = Allocate(columns, rows + 1);
                if (!IsCreated(route.Profile) || !IsCreated(route.Repair) || !IsCreated(route.Dual))
                {
                    route.Dispose();
                    return null;
                }
                return route;
            }
            catch
            {
                route.Dispose();
                throw;
            }

            static bool IsCreated(RenderTexture texture) =>
                texture != null && texture.IsCreated() && texture.graphicsFormat == GraphicsFormat.R32_UInt;

            static RenderTexture Allocate(int width, int texHeight)
            {
                var descriptor = new RenderTextureDescriptor(width, texHeight, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
                var texture = new RenderTexture(descriptor);
                try
                {
                    texture.Create();
                    return texture;
                }
                catch
                {
                    Object.Destroy(texture);
                    throw;
                }
            }
#else
            return null;
#endif
        }

        private static bool EnsureHdrMediumStripLoaded()
        {
            if (!CanUseHdrFourTiers(AstcEnumValues.Block4x4, 1u, k_ModeHdrRgba) || s_HdrBrightTailApplyDirect < 0 ||
                !IsLoadStoreSupported(GraphicsFormat.R32_UInt) || GetFastCallerPasses() == null ||
                GetSelectiveCommandMediumPasses() == null)
                return false;
            if (s_MediumStripReset == null)
            {
                s_MediumStripReset = Resources.Load<ComputeShader>("AstcHdrFastCallerStripReset");
                s_MediumStripResetKernel = FindSupportedHdrKernel(s_MediumStripReset, "Reset");
            }
            return s_MediumStripResetKernel >= 0;
        }

        private static void ReleaseHdrMediumStrip()
        {
            s_MediumStripReset = null;
            s_MediumStripResetKernel = -1;
            if (s_ProbeHdrStripRT != null)
            {
                Object.Destroy(s_ProbeHdrStripRT);
                s_ProbeHdrStripRT = null;
                s_ProbeHdrStripHeight = 0;
            }
            s_ProbeHdrMediumRoute?.Dispose();
            s_ProbeHdrMediumRoute = null;
            s_ProbeHdrFastRoute?.Dispose();
            s_ProbeHdrFastRoute = null;
        }

        internal static void RecordHdrMediumStrip(CommandBuffer cmd, Texture2D source, RenderTexture strip,
            Texture2D destination, HdrMediumStripRoute route, int y, ComputeBuffer capture = null)
        {
            if (!EnsureHdrMediumStripLoaded() || (capture != null && !EnsureCopyShaderLoaded()))
                throw new NotSupportedException("The HDR Medium strip shaders are unavailable.");

            var fastPasses = GetFastCallerPasses();
            var mediumPasses = GetSelectiveCommandMediumPasses();
            int columns = strip.width / 4, rows = strip.height / 4;
            const uint mode = k_ModeHdrRgba;
            if (y == 0)
            {
                RecordFastCallerProfile(cmd, fastPasses[0], source, source.width, source.height, 0,
                    columns, source.height / 4, mode, route.Profile, route.Repair, route.Dual);
            }
            else
            {
                cmd.SetComputeTextureParam(route.ResetShader, route.ResetKernel, s_FastCommandRepairWrite, route.Repair);
                cmd.SetComputeTextureParam(route.ResetShader, route.ResetKernel, s_FastCommandDualWrite, route.Dual);
                cmd.DispatchCompute(route.ResetShader, route.ResetKernel, 1, 1, 1);
            }

            cmd.CopyTexture(source, 0, 0, 0, y, strip.width, strip.height, strip, 0, 0, 0, 0);
            var blocks = new RenderTargetIdentifier(s_MediumStripBlocks);
            cmd.GetTemporaryRT(s_MediumStripBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            RecordCommandLocalHdrSelectiveMediumPasses(cmd, fastPasses, mediumPasses, strip, blocks,
                strip.width, strip.height, columns, rows, mode, route.Profile, route.Repair, route.Dual);
            CopyEncodedMip(cmd, -1, strip, blocks, strip.width, strip.height, 0, columns, rows, mode,
                destination, 0, 0, 0, y, captureBlocks: capture);
            cmd.ReleaseTemporaryRT(s_MediumStripBlocks);
        }

        internal static bool TryRecordHdrStripForProbe(CommandBuffer cmd, Texture2D source,
            Texture2D destination, AstcCompressOptions options, int y, int height, ComputeBuffer capture)
        {
            bool medium = RequiresHdrMediumStrips(source, options, height);
            bool fast = !medium && RequiresHdrFastCallerStrips(source, options, height);
            if (!medium && !fast)
                return false;

            if (s_ProbeHdrStripRT == null || !s_ProbeHdrStripRT.IsCreated() ||
                s_ProbeHdrStripRT.width != source.width || s_ProbeHdrStripHeight != height ||
                s_ProbeHdrStripRT.graphicsFormat != source.graphicsFormat)
            {
                if (s_ProbeHdrStripRT != null)
                    Object.Destroy(s_ProbeHdrStripRT);
                s_ProbeHdrStripRT = new RenderTexture(new RenderTextureDescriptor(source.width, height, source.graphicsFormat, 0));
                if (!s_ProbeHdrStripRT.Create() || s_ProbeHdrStripRT.graphicsFormat != source.graphicsFormat)
                {
                    Object.Destroy(s_ProbeHdrStripRT);
                    s_ProbeHdrStripRT = null;
                    s_ProbeHdrStripHeight = 0;
                    return false;
                }
                s_ProbeHdrStripHeight = height;
            }

            if (medium)
            {
                if (y == 0 || s_ProbeHdrMediumRoute == null)
                {
                    s_ProbeHdrMediumRoute?.Dispose();
                    s_ProbeHdrMediumRoute = TryCreateHdrMediumStripRoute(source, height);
                    if (s_ProbeHdrMediumRoute == null)
                        return false;
                }
                RecordHdrMediumStrip(cmd, source, s_ProbeHdrStripRT, destination, s_ProbeHdrMediumRoute, y, capture);
                return true;
            }

            if (y == 0 || s_ProbeHdrFastRoute == null)
            {
                s_ProbeHdrFastRoute?.Dispose();
                s_ProbeHdrFastRoute = TryCreateHdrFastCallerStripRoute(source);
                if (s_ProbeHdrFastRoute == null)
                    return false;
            }
            RecordHdrFastCallerStrip(cmd, source, s_ProbeHdrStripRT, destination, s_ProbeHdrFastRoute, y, capture);
            return true;
        }
    }
}

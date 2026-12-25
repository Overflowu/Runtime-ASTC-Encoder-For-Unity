using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;
using Object = UnityEngine.Object;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_HdrFastCallerStripHeight = 32;
        private static readonly int s_FastCallerStripBlocks = Shader.PropertyToID("_AstcHdrFastCallerStripBlocks");

        internal sealed class HdrFastCallerStripRoute : IDisposable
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

        internal static bool RequiresHdrFastCallerStrips(Texture source, AstcCompressOptions options, int height) =>
            height == k_HdrFastCallerStripHeight && MapQualityTier(options.Quality) == 0u &&
            options.TextureType == TextureType.Default && !options.UseAlphaWeight &&
            CanUseFastCaller(source.graphicsFormat, source.width, source.height, 0, source.width / 4, source.height / 4,
                options.BlockSize, k_ModeHdrRgba) && GetFastCallerUltraPasses() != null;

        internal static HdrFastCallerStripRoute TryCreateHdrFastCallerStripRoute(Texture2D source)
        {
            if (!IsVulkanOrGles3Device)
                return null;
            var shader = Resources.Load<ComputeShader>("AstcHdrFastCallerStripReset");
            int kernel = FindSupportedHdrKernel(shader, "Reset");
            if (kernel < 0)
                return null;

            int columns = source.width / 4;
            int queueHeight = k_HdrFastCallerStripHeight / 4 + 1;
            var route = new HdrFastCallerStripRoute { ResetShader = shader, ResetKernel = kernel };
            try
            {
                route.Profile = Allocate(1, 1);
                route.Repair = Allocate(columns, queueHeight);
                route.Dual = Allocate(columns, queueHeight);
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

            static RenderTexture Allocate(int width, int height)
            {
                var descriptor = new RenderTextureDescriptor(width, height, GraphicsFormat.R32_UInt, 0) { enableRandomWrite = true };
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
        }

        internal static void RecordHdrFastCallerStrip(CommandBuffer cmd, Texture2D source, RenderTexture strip,
            Texture2D destination, HdrFastCallerStripRoute route, int y, ComputeBuffer capture = null)
        {
            var passes = GetFastCallerUltraPasses();
            if (passes == null || (capture != null && !EnsureCopyShaderLoaded()))
                throw new NotSupportedException("The HDR Fast caller strip shaders are unavailable.");
            int columns = strip.width / 4, rows = strip.height / 4;
            const uint mode = k_ModeHdrRgba;
            if (y == 0)
            {
                RecordFastCallerProfile(cmd, passes[0], source, source.width, source.height, 0,
                    columns, source.height / 4, mode, route.Profile, route.Repair, route.Dual);
            }
            else
            {
                cmd.SetComputeTextureParam(route.ResetShader, route.ResetKernel, s_FastCommandRepairWrite, route.Repair);
                cmd.SetComputeTextureParam(route.ResetShader, route.ResetKernel, s_FastCommandDualWrite, route.Dual);
                cmd.DispatchCompute(route.ResetShader, route.ResetKernel, 1, 1, 1);
            }

            cmd.CopyTexture(source, 0, 0, 0, y, strip.width, strip.height, strip, 0, 0, 0, 0);
            var blocks = new RenderTargetIdentifier(s_FastCallerStripBlocks);
            cmd.GetTemporaryRT(s_FastCallerStripBlocks, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            RecordFastCallerPasses(cmd, passes, strip, blocks, strip.width, strip.height, 0, columns, rows, mode,
                route.Profile, route.Repair, route.Dual);
            CopyEncodedMip(cmd, -1, strip, blocks, strip.width, strip.height, 0, columns, rows, mode,
                destination, 0, 0, 0, y, captureBlocks: capture);
            cmd.ReleaseTemporaryRT(s_FastCallerStripBlocks);
        }
    }
}

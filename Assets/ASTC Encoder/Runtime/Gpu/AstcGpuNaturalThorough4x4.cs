using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_NaturalProfileWords = 7;
        private const int k_NaturalQueueHeaderWords = 4;
        private static readonly int s_NaturalProfileWrite = Shader.PropertyToID("_ProfileWrite");
        private static readonly int s_NaturalProfileRead = Shader.PropertyToID("_ProfileRead");
        private static readonly int s_NaturalDualWrite = Shader.PropertyToID("_SparseWrite");
        private static readonly int s_NaturalDualRead = Shader.PropertyToID("_SparseRead");
        private static readonly int s_NaturalFallbackWrite = Shader.PropertyToID("_FallbackWrite");
        private static readonly int s_NaturalFallbackRead = Shader.PropertyToID("_FallbackRead");
        private static ComputeShader s_NaturalThoroughShader;
        private static bool s_NaturalThoroughLoadAttempted;
        private static int s_NaturalSelect, s_NaturalReset, s_NaturalSeed, s_NaturalDual, s_NaturalFallback;
#if ASTC_GPU_ACCEPTANCE
        internal static bool DisableNaturalThoroughForProbe;
#endif

        private static bool CanUseNaturalThorough(int width, int height, uint tier)
        {
#if UNITY_2022_3_OR_NEWER
#if ASTC_GPU_ACCEPTANCE
            if (DisableNaturalThoroughForProbe)
                return false;
#endif
            if (tier != 2u || width != 1024 || height != 1024 ||
                Application.platform != RuntimePlatform.Android ||
                (SystemInfo.graphicsDeviceType != GraphicsDeviceType.Vulkan &&
                 SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3) ||
                !SystemInfo.supportsIndirectArgumentsBuffer)
                return false;
            if (!s_NaturalThoroughLoadAttempted)
            {
                s_NaturalThoroughLoadAttempted = true;
                var shader = Resources.Load<ComputeShader>("AstcGpuEncoder_NaturalThorough4x4");
                s_NaturalSelect = FindSupportedHdrKernel(shader, "SelectNaturalProfile");
                s_NaturalReset = FindSupportedHdrKernel(shader, "ResetNaturalStrip");
                s_NaturalSeed = FindSupportedHdrKernel(shader, "SeedNatural");
                s_NaturalDual = FindSupportedHdrKernel(shader, "ResolveNaturalDual");
                s_NaturalFallback = FindSupportedHdrKernel(shader, "ResolveNaturalFallback");
                if (s_NaturalSelect >= 0 && s_NaturalReset >= 0 && s_NaturalSeed >= 0 &&
                    s_NaturalDual >= 0 && s_NaturalFallback >= 0)
                    s_NaturalThoroughShader = shader;
            }
            return s_NaturalThoroughShader != null;
#else
            return false;
#endif
        }

        private static HdrArguments RentOwnedNaturalThoroughArguments(Texture source, TextureType type,
            BlockSize block, uint tier, bool alphaWeight, HdrArguments reserved = null)
        {
            if (!(source is Texture2D) || !CanUseNaturalThorough(source.width, source.height, tier) ||
                !CanUseAlphaFour(source.graphicsFormat, source.width, source.height, 0, type,
                    alphaWeight, block, tier, k_ModeLdrRgba, true, out bool joint) || !joint)
                return null;
            int blocks = (source.width / 4) * (source.height / 4);
            int dualWords = k_NaturalQueueHeaderWords + 2 * blocks;
            int fallbackWords = k_NaturalQueueHeaderWords + blocks;
            if (reserved != null)
                return !reserved.Weathered && HasCapacity(reserved.Buffer, k_NaturalProfileWords) &&
                    HasCapacity(reserved.SelectiveWork, dualWords) && HasCapacity(reserved.FastRoute, fallbackWords)
                    ? reserved : null;
            return RentHdrArguments(k_NaturalProfileWords, dualWords, fallbackWords);
        }

        private sealed class NaturalThoroughStripBuffers : IDisposable
        {
            internal readonly ComputeBuffer Profile, Dual, Fallback;
            internal readonly ComputeShader Shader;
            internal readonly int Select, Reset, Seed, ResolveDual, ResolveFallback;

            internal NaturalThoroughStripBuffers(int blocks)
            {
                Shader = s_NaturalThoroughShader;
                Select = s_NaturalSelect;
                Reset = s_NaturalReset;
                Seed = s_NaturalSeed;
                ResolveDual = s_NaturalDual;
                ResolveFallback = s_NaturalFallback;
                const ComputeBufferType type = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
                Profile = new ComputeBuffer(k_NaturalProfileWords, sizeof(uint), type);
                try
                {
                    Dual = new ComputeBuffer(k_NaturalQueueHeaderWords + 2 * blocks, sizeof(uint), type);
                    Fallback = new ComputeBuffer(k_NaturalQueueHeaderWords + blocks, sizeof(uint), type);
                }
                catch
                {
                    Profile.Dispose();
                    Dual?.Dispose();
                    throw;
                }
            }

            public void Dispose()
            {
                Fallback.Dispose();
                Dual.Dispose();
                Profile.Dispose();
            }
        }

        private static void RecordNaturalThorough(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, RenderTargetIdentifier counter, int width, int height,
            int columns, int rows, ComputeBuffer profile, ComputeBuffer dual, ComputeBuffer fallback,
            int stripY = 0, int fullHeight = 0, NaturalThoroughStripBuffers strips = null)
        {
            var shader = strips?.Shader ?? s_NaturalThoroughShader;
            bool classify = stripY == 0;
            int setup = classify ? strips?.Select ?? s_NaturalSelect : strips?.Reset ?? s_NaturalReset;
            SetCommonUniforms(cmd, shader, width, height, 0, columns, rows, k_ModeLdrRgba, true, false, 2u);
            cmd.SetComputeIntParam(shader, s_PropSrcYOffset, stripY);
            cmd.SetComputeBufferParam(shader, setup, s_NaturalProfileWrite, profile);
            cmd.SetComputeBufferParam(shader, setup, s_NaturalDualWrite, dual);
            cmd.SetComputeBufferParam(shader, setup, s_NaturalFallbackWrite, fallback);
            if (classify)
            {
                cmd.SetComputeIntParam(shader, "_NaturalFullHeight", fullHeight == 0 ? height : fullHeight);
                cmd.SetComputeTextureParam(shader, setup, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, setup, s_AlphaFourCounter, counter);
            }
            cmd.DispatchCompute(shader, setup, 1, 1, 1);

            int seed = strips?.Seed ?? s_NaturalSeed;
            int resolveDual = strips?.ResolveDual ?? s_NaturalDual;
            int resolveFallback = strips?.ResolveFallback ?? s_NaturalFallback;
            Bind(seed);
            cmd.SetComputeBufferParam(shader, seed, s_NaturalProfileRead, profile);
            cmd.SetComputeBufferParam(shader, seed, s_NaturalDualWrite, dual);
            cmd.SetComputeBufferParam(shader, seed, s_NaturalFallbackWrite, fallback);
            cmd.DispatchCompute(shader, seed, profile, 12);
            Bind(resolveDual);
            cmd.SetComputeBufferParam(shader, resolveDual, s_NaturalDualRead, dual);
            cmd.DispatchCompute(shader, resolveDual, dual, 0);
            Bind(resolveFallback);
            cmd.SetComputeBufferParam(shader, resolveFallback, s_NaturalFallbackRead, fallback);
            cmd.DispatchCompute(shader, resolveFallback, fallback, 0);

            void Bind(int kernel)
            {
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, output);
            }
        }

        private static void ReleaseNaturalThorough()
        {
            s_NaturalThoroughShader = null;
            s_NaturalSelect = -1;
            s_NaturalReset = -1;
            s_NaturalSeed = -1;
            s_NaturalDual = -1;
            s_NaturalFallback = -1;
            s_NaturalThoroughLoadAttempted = false;
        }
    }
}

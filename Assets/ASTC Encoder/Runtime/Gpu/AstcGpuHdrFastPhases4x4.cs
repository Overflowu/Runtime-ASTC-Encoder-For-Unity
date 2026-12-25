using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_HdrFastPhasesSize = 1024;
        private const int k_HdrFastPhasesRouteWords = 12;
        private const uint k_HdrFastPhasesOneFormatOffset = 24u;
        private const uint k_HdrFastPhasesMixedFormatOffset = 36u;
        private static readonly int s_HdrFastPhasesDualQueue = Shader.PropertyToID("_DualWorkQueue");
        private static readonly int s_HdrFastPhasesAlphaQueue = Shader.PropertyToID("_AlphaWorkQueue");
        private static readonly int s_HdrFastPhasesRejectedQueue = Shader.PropertyToID("_HdrLightmapRejected");
        private static readonly int s_HdrFastPhasesAlphaWork = Shader.PropertyToID("_AlphaWorkItems");
        private static ComputeShader s_HdrFastPhasesClassifier, s_HdrFastPhasesPrimary, s_HdrFastPhasesDual, s_HdrFastPhasesAlpha;
        private static int s_HdrFastPhasesClassify, s_HdrFastPhasesOneFormat, s_HdrFastPhasesMixedFormat, s_HdrFastPhasesOneFast, s_HdrFastPhasesMixedFast, s_HdrFastPhasesOneFastMip = -1, s_HdrFastPhasesMixedFastMip = -1;
        private static int s_HdrFastPhasesApplyDual, s_HdrFastPhasesApplyAlpha;
        private static bool s_HdrFastPhasesLoadAttempted, s_HdrFastPhasesSupported;
        private static readonly HdrArguments[] s_GlesCallerHdrFastIndirectRing = new HdrArguments[3];
        private static int s_GlesCallerHdrFastIndirectCursor;

        private static bool IsHdrFastPhasesExtent(int width, int height) =>
            width == k_HdrFastPhasesSize && height == k_HdrFastPhasesSize;

        private static bool EnsureHdrFastPhasesLoaded()
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_HdrFastPhasesLoadAttempted)
            {
                s_HdrFastPhasesLoadAttempted = true;
                // The classifier resets four independent storage buffers in one dispatch.
                if (SystemInfo.maxComputeBufferInputsCompute < 4)
                    return false;
                s_HdrFastPhasesClassifier = Resources.Load<ComputeShader>("AstcHdrFastLightmapClassify");
                s_HdrFastPhasesPrimary = Resources.Load<ComputeShader>("AstcHdrFastPhaseSplit");
                s_HdrFastPhasesDual = Resources.Load<ComputeShader>("AstcHdrFastPhaseDual");
                s_HdrFastPhasesAlpha = Resources.Load<ComputeShader>("AstcHdrFastPhaseAlpha");
                s_HdrFastPhasesClassify = FindSupportedHdrKernel(s_HdrFastPhasesClassifier, "ClassifyAnalyticHdrFastRoute");
                s_HdrFastPhasesOneFormat = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeOneFormat");
                s_HdrFastPhasesMixedFormat = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeMixedFormat");
                s_HdrFastPhasesOneFast = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeOneFast");
                s_HdrFastPhasesMixedFast = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeMixedFast");
                s_HdrFastPhasesOneFastMip = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeOneFastMip");
                s_HdrFastPhasesMixedFastMip = FindSupportedHdrKernel(s_HdrFastPhasesPrimary, "EncodeMixedFastMip");
                s_HdrFastPhasesApplyDual = FindSupportedHdrKernel(s_HdrFastPhasesDual, "ApplyHdrFastDual");
                s_HdrFastPhasesApplyAlpha = FindSupportedHdrKernel(s_HdrFastPhasesAlpha, "ApplyAlpha");
                s_HdrFastPhasesSupported = s_HdrFastPhasesClassify >= 0 && s_HdrFastPhasesOneFormat >= 0 &&
                    s_HdrFastPhasesMixedFormat >= 0 && s_HdrFastPhasesOneFast >= 0 && s_HdrFastPhasesMixedFast >= 0 &&
                    s_HdrFastPhasesApplyDual >= 0 && s_HdrFastPhasesApplyAlpha >= 0;
            }
            return s_HdrFastPhasesSupported;
        }

        private static HdrArguments GetGlesCallerHdrFastIndirectArguments(int columns, int rows)
        {
#if UNITY_2022_3_OR_NEWER
            if (SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                !SystemInfo.supportsIndirectArgumentsBuffer)
                return null;

            const ComputeBufferType indirectType = ComputeBufferType.Raw | ComputeBufferType.IndirectArguments;
            int queueWords = k_HdrFastQueueHeaderWords + columns * rows;
            int slot = s_GlesCallerHdrFastIndirectCursor;
            s_GlesCallerHdrFastIndirectCursor = (slot + 1) % s_GlesCallerHdrFastIndirectRing.Length;
            var existing = s_GlesCallerHdrFastIndirectRing[slot];
            if (existing != null &&
                HasCapacity(existing.FastRoute, k_HdrFastPhasesRouteWords) &&
                HasCapacity(existing.Buffer, queueWords) &&
                HasCapacity(existing.SelectiveWork, queueWords) &&
                HasCapacity(existing.HdrFastAlpha, queueWords))
                return existing;

            var cached = existing ?? new HdrArguments();
            try
            {
                if (!HasCapacity(cached.FastRoute, k_HdrFastPhasesRouteWords))
                {
                    var route = new ComputeBuffer(k_HdrFastPhasesRouteWords, sizeof(uint), indirectType);
                    cached.FastRoute?.Dispose();
                    cached.FastRoute = route;
                }
                if (!HasCapacity(cached.Buffer, queueWords))
                {
                    var buffer = new ComputeBuffer(queueWords, sizeof(uint), indirectType);
                    cached.Buffer?.Dispose();
                    cached.Buffer = buffer;
                }
                if (!HasCapacity(cached.SelectiveWork, queueWords))
                {
                    var selective = new ComputeBuffer(queueWords, sizeof(uint), indirectType);
                    cached.SelectiveWork?.Dispose();
                    cached.SelectiveWork = selective;
                }
                if (!HasCapacity(cached.HdrFastAlpha, queueWords))
                {
                    var alpha = new ComputeBuffer(queueWords, sizeof(uint), indirectType);
                    cached.HdrFastAlpha?.Dispose();
                    cached.HdrFastAlpha = alpha;
                }
                s_GlesCallerHdrFastIndirectRing[slot] = cached;
                return cached;
            }
            catch
            {
                if (existing == null)
                {
                    cached.FastRoute?.Dispose();
                    cached.Buffer?.Dispose();
                    cached.SelectiveWork?.Dispose();
                    cached.HdrFastAlpha?.Dispose();
                }
                return null;
            }
#else
            return null;
#endif
        }

        private static bool CanFuseHdrFastMip1() =>
            EnsureHdrFastPhasesLoaded() && EnsureHdrFastLightmapLoaded() &&
            s_HdrFastPhasesOneFastMip >= 0 && s_HdrFastPhasesMixedFastMip >= 0 && s_HdrFastLightmapEncodeFastMip >= 0;

        private static void ReleaseHdrFastPhases()
        {
            s_HdrFastPhasesLoadAttempted = s_HdrFastPhasesSupported = false;
            s_HdrFastPhasesClassifier = s_HdrFastPhasesPrimary = s_HdrFastPhasesDual = s_HdrFastPhasesAlpha = null;
            s_HdrFastPhasesOneFastMip = s_HdrFastPhasesMixedFastMip = -1;
            for (int i = 0; i < s_GlesCallerHdrFastIndirectRing.Length; ++i)
            {
                var entry = s_GlesCallerHdrFastIndirectRing[i];
                if (entry == null)
                    continue;
                entry.FastRoute?.Dispose();
                entry.Buffer?.Dispose();
                entry.SelectiveWork?.Dispose();
                entry.HdrFastAlpha?.Dispose();
                s_GlesCallerHdrFastIndirectRing[i] = null;
            }
            s_GlesCallerHdrFastIndirectCursor = 0;
        }

        private static bool TryRecordHdrFastPhases(CommandBuffer cmd, RenderTargetIdentifier source, GraphicsFormat sourceFormat,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows,
            BlockSize blockSize, uint mode, AstcGpuTimestamp timestamp, HdrArguments arguments, bool fastOnly = true,
            bool fuseMip1 = false)
        {
            // The measured route is for mip zero in a full FP16 image. Generated and supplied lower mips use their regular path.
            int queueWords = k_HdrFastQueueHeaderWords + columns * rows;
            if (arguments?.HdrFastAlpha == null || sourceMip != 0 || blockSize != AstcEnumValues.Block4x4 ||
                sourceFormat != GraphicsFormat.R16G16B16A16_SFloat || mode != k_ModeHdrRgba ||
                !IsHdrFastPhasesExtent(width, height) || columns != width / 4 || rows != height / 4 ||
                !HasCapacity(arguments.FastRoute, k_HdrFastPhasesRouteWords) ||
                !HasCapacity(arguments.Buffer, queueWords) || !HasCapacity(arguments.SelectiveWork, queueWords) ||
                !HasCapacity(arguments.HdrFastAlpha, queueWords) || !EnsureHdrFastPhasesLoaded() ||
                !EnsureHdrFastLightmapLoaded() || s_HdrFastLightmapEncodeMip0 < 0 || s_HdrFastLightmapEncodeFast < 0 || s_HdrFastLightmapResolveFast < 0)
                return false;

            bool fusedMip = fuseMip1 && fastOnly && CanFuseHdrFastMip1();
            var classifier = s_HdrFastPhasesClassifier;
            var primary = s_HdrFastPhasesPrimary;
            var lightmap = s_HdrFastLightmapEncoder;
            var dualQueue = arguments.Buffer;
            var alphaQueue = arguments.HdrFastAlpha;
            var rejected = arguments.SelectiveWork;
            var route = arguments.FastRoute;

            timestamp?.RecordStart(cmd);
            SetCommonUniforms(cmd, classifier, width, height, sourceMip, columns, rows, mode, false, false, 0u);
            cmd.SetComputeTextureParam(classifier, s_HdrFastPhasesClassify, s_PropSourceTex, source);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrFastPhasesAlphaQueue, alphaQueue);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrFastPhasesDualQueue, dualQueue);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrFastPhasesRejectedQueue, rejected);
            cmd.SetComputeBufferParam(classifier, s_HdrFastPhasesClassify, s_HdrRouteArguments, route);
            cmd.DispatchCompute(classifier, s_HdrFastPhasesClassify, 1, 1, 1);

            int oneKernel = fusedMip ? s_HdrFastPhasesOneFastMip : (fastOnly ? s_HdrFastPhasesOneFast : s_HdrFastPhasesOneFormat);
            int mixedKernel = fusedMip ? s_HdrFastPhasesMixedFastMip : (fastOnly ? s_HdrFastPhasesMixedFast : s_HdrFastPhasesMixedFormat);
            int lightmapKernel = fusedMip ? s_HdrFastLightmapEncodeFastMip : (fastOnly ? s_HdrFastLightmapEncodeFast : s_HdrFastLightmapEncodeMip0);
            BindHdrFourPass(cmd, primary, oneKernel, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            BindHdrFourPass(cmd, primary, mixedKernel, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(primary, oneKernel, s_HdrFastPhasesAlphaQueue, rejected);
            cmd.SetComputeBufferParam(primary, mixedKernel, s_HdrFastPhasesAlphaQueue, rejected);
            if (!fastOnly)
            {
                cmd.SetComputeBufferParam(primary, oneKernel, s_HdrFastPhasesDualQueue, dualQueue);
                cmd.SetComputeBufferParam(primary, mixedKernel, s_HdrFastPhasesDualQueue, dualQueue);
            }
            if (fusedMip)
            {
                var mip2 = new RenderTargetIdentifier(s_HdrJoinedMip2);
                var blocks = new RenderTargetIdentifier(s_HdrJoinedBlocks);
                cmd.SetComputeTextureParam(primary, oneKernel, "_Mip2Output", mip2);
                cmd.SetComputeTextureParam(primary, oneKernel, "_BlockAtlas", blocks);
                cmd.SetComputeTextureParam(primary, mixedKernel, "_Mip2Output", mip2);
                cmd.SetComputeTextureParam(primary, mixedKernel, "_BlockAtlas", blocks);
                cmd.SetComputeTextureParam(lightmap, lightmapKernel, "_Mip2Output", mip2);
                cmd.SetComputeTextureParam(lightmap, lightmapKernel, "_BlockAtlas", blocks);
                s_HdrJoinedFusedMip1 = true;
            }
            cmd.DispatchCompute(primary, oneKernel, route, k_HdrFastPhasesOneFormatOffset);
            cmd.DispatchCompute(primary, mixedKernel, route, k_HdrFastPhasesMixedFormatOffset);

            BindHdrFourPass(cmd, lightmap, lightmapKernel, source, output, width, height, sourceMip, columns, rows, 0u, mode);
            cmd.SetComputeBufferParam(lightmap, lightmapKernel, s_HdrFastLightmapRejected, rejected);
            cmd.DispatchCompute(lightmap, lightmapKernel, route, k_LightmapDispatchOffset);

            if (fastOnly)
            {
                BindHdrFourPass(cmd, lightmap, s_HdrFastLightmapResolveFast, source, output, width, height, sourceMip, columns, rows, 0u, mode);
                cmd.SetComputeBufferParam(lightmap, s_HdrFastLightmapResolveFast, s_HdrFastLightmapRejected, rejected);
                cmd.DispatchCompute(lightmap, s_HdrFastLightmapResolveFast, rejected, 0);
            }
            else
            {
                BindHdrFourPass(cmd, lightmap, s_HdrFastLightmapResolve, source, output, width, height, sourceMip, columns, rows, 0u, mode);
                cmd.SetComputeBufferParam(lightmap, s_HdrFastLightmapResolve, s_HdrFastLightmapRejected, rejected);
                cmd.SetComputeBufferParam(lightmap, s_HdrFastLightmapResolve, s_HdrFastQueueOutput, dualQueue);
                cmd.DispatchCompute(lightmap, s_HdrFastLightmapResolve, rejected, 0);

                BindHdrFourPass(cmd, s_HdrFastPhasesDual, s_HdrFastPhasesApplyDual, source, output, width, height, sourceMip, columns, rows, 0u, mode);
                cmd.SetComputeBufferParam(s_HdrFastPhasesDual, s_HdrFastPhasesApplyDual, s_HdrFastQueueInput, dualQueue);
                cmd.DispatchCompute(s_HdrFastPhasesDual, s_HdrFastPhasesApplyDual, dualQueue, 0);
            }
            return true;
        }
    }
}

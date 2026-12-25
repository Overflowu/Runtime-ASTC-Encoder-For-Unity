using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const uint k_WeatheredFallbackFastOffset = 12u;
        private const uint k_WeatheredFallbackMediumOffset = 24u;
        private const uint k_WeatheredRefitOffset = 36u;
        private const uint k_WeatheredFallbackThoroughOffset = 48u;
        private const uint k_WeatheredFallbackCompleteOffset = 60u;
        private const uint k_NarrowOrmDispatchOffset = 72u;
        private const int k_WeatheredDispatchWords = 21;
        private static readonly int s_OrmEnableNarrow = Shader.PropertyToID("_OrmEnableNarrow");
        private static readonly int s_NarrowOrmRequests = Shader.PropertyToID("_OrmNarrowRequests");
        private static readonly int s_NarrowOrmInput = Shader.PropertyToID("_OrmNarrowInput");
        private static ComputeShader s_NarrowOrmShader;
        private static int s_NarrowOrmClear, s_NarrowOrmEncode, s_NarrowOrmEncodeStrip;
        private static int s_NarrowOrmRouteMedium, s_NarrowOrmRouteThorough, s_NarrowOrmRouteMediumStrip, s_NarrowOrmRouteThoroughStrip;
        private static bool s_NarrowOrmLoadAttempted;
        private static readonly int s_WeatheredWork = Shader.PropertyToID("_OrmGridWork");
        private static readonly int s_WeatheredWorkInput = Shader.PropertyToID("_OrmGridWorkInput");
        private static readonly int s_WeatheredDispatch = Shader.PropertyToID("_OrmGridDispatch");
        private static readonly int s_WeatheredTier = Shader.PropertyToID("_OrmGridTier");
        private static readonly int s_WeatheredSeed = Shader.PropertyToID("_AstcWeatheredSeed");
        private static readonly int s_WeatheredSeedInput = Shader.PropertyToID("_OrmFastBlocks");
        private static readonly int s_WeatheredRefined = Shader.PropertyToID("_AstcWeatheredRefined");
        private static ComputeShader s_WeatheredFit, s_WeatheredRefit, s_WeatheredThorough, s_WeatheredFallbackFast;
        private static int s_WeatheredSelect, s_WeatheredEncode, s_WeatheredComplete, s_WeatheredRefitKernel, s_WeatheredRefineRanks;
        private static int s_WeatheredFastLinear;
        private static bool s_WeatheredLoadAttempted;

        private static HdrArguments RentOwnedWeatheredArguments(Texture source, TextureType type, BlockSize block,
            uint tier, bool alphaWeight) =>
            RentOrReuseWeatheredArguments(null, source, type, block, tier, alphaWeight);

        internal static HdrArguments RentQueuedLdrTierArguments(HdrArguments reserved, Texture source,
            AstcCompressOptions options)
        {
            uint tier = MapQualityTier(options.Quality);
            return RentOrReuseWeatheredArguments(reserved, source, options.TextureType, options.BlockSize, tier,
                       options.UseAlphaWeight) ??
                RentOwnedUiPaletteArguments(source, options.TextureType, options.BlockSize, tier,
                    options.UseAlphaWeight, reserved, allowAlphaIndirect: false) ??
                RentOwnedNaturalThoroughArguments(source, options.TextureType, options.BlockSize, tier,
                    options.UseAlphaWeight, reserved);
        }

        private static HdrArguments RentOrReuseWeatheredArguments(HdrArguments reserved, Texture source, TextureType type, BlockSize block,
            uint tier, bool alphaWeight)
        {
#if UNITY_2022_3_OR_NEWER
            if (!CanUseWeathered(source, type, block, tier, alphaWeight))
                return null;
            int requiredWords = 4 + (source.width / 4) * (source.height / 4);
            if (reserved != null)
            {
                // Commands already recorded in this batch still reference these allocations.
                return reserved.Weathered && HasCapacity(reserved.Buffer, requiredWords) &&
                    HasCapacity(reserved.SelectiveWork, k_WeatheredDispatchWords) ? reserved : null;
            }
            var arguments = RentHdrArguments(requiredWords, k_WeatheredDispatchWords);
            if (arguments != null)
                arguments.Weathered = true;
            return arguments;
#else
            return null;
#endif
        }

        private static bool CanUseWeathered(Texture source, TextureType type, BlockSize block, uint tier, bool alphaWeight)
        {
#if UNITY_2022_3_OR_NEWER
            var api = SystemInfo.graphicsDeviceType;
            if (Application.platform != RuntimePlatform.Android || !(source is Texture2D) ||
                source.graphicsFormat != GraphicsFormat.R8G8B8A8_UNorm || type != TextureType.Default ||
                alphaWeight || tier > 2u || block != AstcEnumValues.Block4x4 ||
                source.width < 32 || source.height < 32 || ((source.width | source.height) & 3) != 0 ||
                (api != GraphicsDeviceType.OpenGLES3 && api != GraphicsDeviceType.Vulkan) ||
                (api == GraphicsDeviceType.Vulkan && !SystemInfo.supportsGraphicsFence) ||
                !SystemInfo.supportsIndirectArgumentsBuffer)
                return false;
            long blocks = (long)(source.width / 4) * (source.height / 4);
            if (blocks > k_OrmMaximumWorkBlocks)
                return false;

            if (!s_WeatheredLoadAttempted)
            {
                s_WeatheredLoadAttempted = true;
                s_WeatheredFit = Resources.Load<ComputeShader>("AstcGpuOrmWeathered4x4");
                s_WeatheredRefit = Resources.Load<ComputeShader>("AstcGpuOrmWeatheredMedium4x4");
                s_WeatheredThorough = Resources.Load<ComputeShader>("AstcGpuOrmWeatheredThorough4x4");
                s_WeatheredFallbackFast = Resources.Load<ComputeShader>("AstcGpuEncoder_4x4Ldr");
                s_WeatheredSelect = FindSupportedHdrKernel(s_WeatheredFit, "SelectOrmGrid");
                s_WeatheredEncode = FindSupportedHdrKernel(s_WeatheredFit, "EncodeOrmGrid");
                s_WeatheredComplete = FindSupportedHdrKernel(s_WeatheredFit, "CompleteOrmGrid");
                s_WeatheredRefitKernel = FindSupportedHdrKernel(s_WeatheredRefit, "RefitOrmWeathered");
                s_WeatheredRefineRanks = FindSupportedHdrKernel(s_WeatheredThorough, "RefineOrmWeatheredGrid");
                s_WeatheredFastLinear = FindSupportedHdrKernel(s_WeatheredFallbackFast, "EncodeFastLinear");
            }

            if (s_WeatheredSelect < 0 || s_WeatheredEncode < 0 || s_WeatheredComplete < 0 ||
                (tier == 0u && s_WeatheredFastLinear < 0) || (tier > 0u &&
                    (s_WeatheredRefitKernel < 0 || !SupportsOrmFour(source.graphicsFormat, type, alphaWeight,
                         block, tier, source.width, source.height))) || (tier == 2u && s_WeatheredRefineRanks < 0))
                return false;
            return true;
#else
            return false;
#endif
        }

        private static void RecordOrmWeatheredFour(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int columns, int rows, uint tier,
            AstcGpuTimestamp timestamp, HdrArguments weatheredArguments) =>
            RecordWeathered(cmd, source, output, width, height, columns, rows, tier, timestamp,
                weatheredArguments.Buffer, weatheredArguments.SelectiveWork);

        private static void RecordWeathered(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int columns, int rows, uint tier,
            AstcGpuTimestamp timestamp, ComputeBuffer work, ComputeBuffer dispatch, WeatheredStripRoute strip = null, int y = 0)
        {
            bool refit = tier > 0u;
            bool thorough = tier == 2u;
            var seed = new RenderTargetIdentifier(s_WeatheredSeed);
            var refined = new RenderTargetIdentifier(s_WeatheredRefined);
            var gridOutput = refit ? seed : output;
            var refitOutput = thorough ? refined : output;
            var descriptor = CreateBlockRTDescriptor(columns, rows);
            if (refit)
                cmd.GetTemporaryRT(s_WeatheredSeed, descriptor, FilterMode.Point);
            if (thorough)
                cmd.GetTemporaryRT(s_WeatheredRefined, descriptor, FilterMode.Point);
            var fit = strip?.FitShader ?? s_WeatheredFit;
            var refitShader = strip?.RefitShader ?? s_WeatheredRefit;
            var rankShader = strip?.RankShader ?? s_WeatheredThorough;
            int select = strip?.Select ?? s_WeatheredSelect;
            int encode = strip?.Encode ?? s_WeatheredEncode;
            int complete = strip?.Complete ?? s_WeatheredComplete;
            int refitKernel = strip?.Refit ?? s_WeatheredRefitKernel;
            int rankKernel = strip?.Rank ?? s_WeatheredRefineRanks;
            bool narrower = tier != 0u && (strip?.NarrowShader != null ||
                (strip == null && CanUseNarrowOrm(tier, columns, rows, false)));
            SetCommonUniforms(cmd, fit, width, height, 0, columns, rows, k_ModeLdrRgba, false, false, tier);
            cmd.SetComputeIntParam(fit, s_OrmEnableNarrow, narrower ? 1 : 0);
            cmd.SetComputeIntParam(fit, s_WeatheredTier, (int)tier);
            cmd.SetComputeTextureParam(fit, select, s_PropSourceTex, source);
            cmd.SetComputeBufferParam(fit, select, s_WeatheredDispatch, dispatch);
            cmd.SetComputeBufferParam(fit, select, s_WeatheredWork, work);
            BindHdrFourPass(cmd, fit, encode, source, gridOutput, width, height, 0, columns, rows, tier, k_ModeLdrRgba);
            cmd.SetComputeBufferParam(fit, encode, s_WeatheredWork, work);
            BindHdrFourPass(cmd, fit, complete, source, gridOutput, width, height, 0, columns, rows, tier, k_ModeLdrRgba);
            cmd.SetComputeBufferParam(fit, complete, s_WeatheredWorkInput, work);

            if (refit)
            {
                BindHdrFourPass(cmd, refitShader, refitKernel, source, refitOutput, width, height, 0,
                    columns, rows, tier, k_ModeLdrRgba);
                cmd.SetComputeTextureParam(refitShader, refitKernel, s_WeatheredSeedInput, seed);
            }
            if (thorough)
            {
                BindHdrFourPass(cmd, rankShader, rankKernel, source, output, width, height, 0,
                    columns, rows, tier, k_ModeLdrRgba);
                cmd.SetComputeTextureParam(rankShader, rankKernel, s_WeatheredSeedInput, refined);
            }

            timestamp?.RecordStart(cmd);
            if (strip != null)
            {
                cmd.SetComputeIntParam(fit, s_PropSrcYOffset, y);
                cmd.SetComputeIntParam(fit, s_WeatheredFullHeight, strip.FullHeight);
                if (y == 0)
                {
                    cmd.SetComputeIntParam(fit, s_WeatheredStripRows, rows);
                    cmd.SetComputeIntParam(fit, s_PropBlockCountY, strip.FullHeight / 4);
                    cmd.DispatchCompute(fit, select, 1, 1, 1);
                    cmd.SetComputeIntParam(fit, s_PropBlockCountY, rows);
                }
                else
                {
                    cmd.SetComputeBufferParam(fit, strip.Reset, s_WeatheredWork, work);
                    cmd.DispatchCompute(fit, strip.Reset, 1, 1, 1);
                }
                if (refit)
                    cmd.SetComputeIntParam(refitShader, s_PropSrcYOffset, y);
                if (thorough)
                    cmd.SetComputeIntParam(rankShader, s_PropSrcYOffset, y);
            }
            else
                cmd.DispatchCompute(fit, select, 1, 1, 1);
            cmd.DispatchCompute(fit, encode, dispatch, 0);
            cmd.DispatchCompute(fit, complete, work, 0);
            RecordWeatheredFallback(cmd, source, output, width, height, columns, rows, tier, dispatch, strip, y,
                narrower ? work : null);
            if (refit)
            {
                cmd.DispatchCompute(refitShader, refitKernel, dispatch, k_WeatheredRefitOffset);
                cmd.ReleaseTemporaryRT(s_WeatheredSeed);
            }
            if (thorough)
            {
                cmd.DispatchCompute(rankShader, rankKernel, dispatch, k_WeatheredRefitOffset);
                cmd.ReleaseTemporaryRT(s_WeatheredRefined);
            }
        }

        private static bool CanUseNarrowOrm(uint tier, int columns, int rows, bool compact)
        {
            bool thorough = tier == 2u;
            int route = thorough ? s_OrmRouteThorough : s_OrmRouteMedium;
            int complete = thorough ? s_OrmSearchThorough : s_OrmSearchMedium;
            compact = compact || (columns * rows >= k_OrmMinimumWorkBlocks &&
                columns * 2 <= SystemInfo.maxTextureSize && s_OrmClear >= 0 && route >= 0 && complete >= 0 &&
                IsLoadStoreSupported(GraphicsFormat.R32_UInt));
            if (!compact)
                return false;
            if (!s_NarrowOrmLoadAttempted)
            {
                s_NarrowOrmLoadAttempted = true;
                s_NarrowOrmShader = Resources.Load<ComputeShader>("AstcGpuOrmWeatheredNarrow4x4");
                s_NarrowOrmClear = FindSupportedHdrKernel(s_NarrowOrmShader, "ClearNarrowRequests");
                s_NarrowOrmEncode = FindSupportedHdrKernel(s_NarrowOrmShader, "EncodeNarrowOrm");
                s_NarrowOrmEncodeStrip = FindSupportedHdrKernel(s_NarrowOrmShader, "EncodeNarrowOrmStrip");
                s_NarrowOrmRouteMedium = FindSupportedHdrKernel(s_OrmShader, "RouteNarrowOrmMedium");
                s_NarrowOrmRouteThorough = FindSupportedHdrKernel(s_OrmShader, "RouteNarrowOrmThorough");
                s_NarrowOrmRouteMediumStrip = FindSupportedHdrKernel(s_OrmShader, "RouteNarrowOrmMediumStrip");
                s_NarrowOrmRouteThoroughStrip = FindSupportedHdrKernel(s_OrmShader, "RouteNarrowOrmThoroughStrip");
            }
            // Require both geometries so that available full and strip routes agree.
            return s_NarrowOrmClear >= 0 && s_NarrowOrmEncode >= 0 && s_NarrowOrmEncodeStrip >= 0 &&
                (thorough ? s_NarrowOrmRouteThorough >= 0 && s_NarrowOrmRouteThoroughStrip >= 0 :
                    s_NarrowOrmRouteMedium >= 0 && s_NarrowOrmRouteMediumStrip >= 0);
        }

        private static bool TryDispatchOwnedWeatheredFour(Texture source, RenderTexture output, TextureType textureType,
            BlockSize block, uint tier, uint mode, bool alphaWeight)
        {
            if (mode != k_ModeLdrRgba)
                return false;
            var arguments = RentOwnedWeatheredArguments(source, textureType, block, tier, alphaWeight);
            if (arguments == null)
                return false;
            try
            {
                using var commands = new CommandBuffer { name = "ASTC ORM 4x4 raw encode" };
                RecordOrmWeatheredFour(commands, source, output, source.width, source.height, output.width, output.height,
                    tier, null, arguments);
                ExecuteOwnedCompression(commands, arguments);
                return true;
            }
            finally
            {
                ReleaseUnsubmittedHdrArguments(arguments);
            }
        }

        private static void RecordWeatheredFallback(CommandBuffer cmd, RenderTargetIdentifier source,
            RenderTargetIdentifier output, int width, int height, int columns, int rows, uint tier, ComputeBuffer dispatch,
            WeatheredStripRoute strip, int y, ComputeBuffer narrowWork)
        {
            bool fast = tier == 0u;
            bool thorough = tier == 2u;
            uint offset = fast ? k_WeatheredFallbackFastOffset :
                thorough ? k_WeatheredFallbackThoroughOffset : k_WeatheredFallbackMediumOffset;
            var shader = strip?.FallbackShader ?? (fast ? s_WeatheredFallbackFast : s_OrmShader);
            int clear = strip?.FallbackClear ?? s_OrmClear;
            int route = thorough ? s_OrmRouteThorough : s_OrmRouteMedium;
            int complete = thorough ? s_OrmSearchThorough : s_OrmSearchMedium;
            int dense = fast ? s_WeatheredFastLinear : thorough ? s_OrmDenseThorough : s_OrmDense;
            bool compact = !fast && columns * rows >= k_OrmMinimumWorkBlocks && columns * 2 <= SystemInfo.maxTextureSize &&
                s_OrmClear >= 0 && route >= 0 && complete >= 0 && IsLoadStoreSupported(GraphicsFormat.R32_UInt);
            if (strip != null)
            {
                compact = strip.FallbackCompact;
                dense = strip.FallbackDense;
                route = strip.FallbackRoute;
                complete = strip.FallbackComplete;
                cmd.SetComputeIntParam(shader, s_PropSrcYOffset, y);
            }
            int kernel = compact ? route : dense;
            BindHdrFourPass(cmd, shader, kernel, source, output, width, height, 0, columns, rows, tier, k_ModeLdrRgba);
            if (!compact)
            {
                cmd.DispatchCompute(shader, kernel, dispatch, offset);
                return;
            }

            var counter = new RenderTargetIdentifier(s_OrmCounter);
            var work = new RenderTargetIdentifier(s_OrmWorkTexture);
            var counterDescriptor = new RenderTextureDescriptor(1, 1, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
            cmd.GetTemporaryRT(s_OrmCounter, counterDescriptor, FilterMode.Point);
            cmd.GetTemporaryRT(s_OrmWorkTexture, CreateBlockRTDescriptor(columns * 2, rows), FilterMode.Point);
            cmd.SetComputeTextureParam(shader, clear, s_OrmCounter, counter);
            cmd.DispatchCompute(shader, clear, 1, 1, 1);
            cmd.SetComputeTextureParam(shader, route, s_OrmCounter, counter);
            cmd.SetComputeTextureParam(shader, route, s_OrmWorkTexture, work);
            cmd.DispatchCompute(shader, route, dispatch, offset);
            if (narrowWork != null)
            {
                var narrow = strip?.NarrowShader ?? s_NarrowOrmShader;
                int clearNarrow = strip?.NarrowClear ?? s_NarrowOrmClear;
                int produce = strip?.NarrowEncode ?? s_NarrowOrmEncode;
                int narrowRoute = strip?.NarrowRoute ??
                    (thorough ? s_NarrowOrmRouteThorough : s_NarrowOrmRouteMedium);
                BindHdrFourPass(cmd, narrow, produce, source, output, width, height, 0, columns, rows, tier, k_ModeLdrRgba);
                if (strip != null)
                    cmd.SetComputeIntParam(narrow, s_PropSrcYOffset, y);
                cmd.SetComputeBufferParam(narrow, clearNarrow, s_NarrowOrmRequests, narrowWork);
                cmd.SetComputeBufferParam(narrow, produce, s_NarrowOrmRequests, narrowWork);
                cmd.DispatchCompute(narrow, clearNarrow, 1, 1, 1);
                cmd.DispatchCompute(narrow, produce, dispatch, k_NarrowOrmDispatchOffset);
                BindHdrFourPass(cmd, shader, narrowRoute, source, output, width, height, 0, columns, rows, tier, k_ModeLdrRgba);
                cmd.SetComputeBufferParam(shader, narrowRoute, s_NarrowOrmInput, narrowWork);
                cmd.SetComputeTextureParam(shader, narrowRoute, s_OrmCounter, counter);
                cmd.SetComputeTextureParam(shader, narrowRoute, s_OrmWorkTexture, work);
                cmd.DispatchCompute(shader, narrowRoute, narrowWork, 0);
            }
            BindHdrFourPass(cmd, shader, complete, source, output, width, height, 0, columns, rows, tier, k_ModeLdrRgba);
            cmd.SetComputeTextureParam(shader, complete, s_OrmCounterInput, counter);
            cmd.SetComputeTextureParam(shader, complete, s_OrmWorkInput, work);
            cmd.DispatchCompute(shader, complete, dispatch, k_WeatheredFallbackCompleteOffset);
            if (narrowWork != null)
                cmd.DispatchCompute(shader, complete, narrowWork, 0);
            cmd.ReleaseTemporaryRT(s_OrmCounter);
            cmd.ReleaseTemporaryRT(s_OrmWorkTexture);
        }
    }
}

using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_WeatheredFullHeight = Shader.PropertyToID("_AstcSrcHeightFull");
        private static readonly int s_WeatheredStripRows = Shader.PropertyToID("_OrmGridStripRows");

        internal sealed class WeatheredStripRoute : IDisposable
        {
            internal readonly ComputeBuffer Work, Dispatch;
            internal readonly ComputeShader FitShader, RefitShader, RankShader, FallbackShader, NarrowShader;
            internal readonly int NarrowClear, NarrowEncode, NarrowRoute;
            internal readonly int FullHeight, Height;
            internal readonly uint Tier;
            internal readonly int Select, Reset, Encode, Complete, Refit, Rank;
            internal readonly bool FallbackCompact;
            internal readonly int FallbackDense, FallbackRoute, FallbackComplete, FallbackClear;

            internal WeatheredStripRoute(Texture2D source, int stripHeight, uint tier, int select, int reset,
                int encode, int complete, int refit, int rank, ComputeShader fallbackShader,
                bool compact, int dense, int route, int fallbackComplete)
            {
                FitShader = s_WeatheredFit;
                RefitShader = s_WeatheredRefit;
                RankShader = s_WeatheredThorough;
                FallbackShader = fallbackShader;
                FullHeight = source.height;
                Height = stripHeight;
                Tier = tier;
                Select = select;
                Reset = reset;
                Encode = encode;
                Complete = complete;
                Refit = refit;
                Rank = rank;
                FallbackCompact = compact;
                FallbackDense = dense;
                FallbackRoute = route;
                FallbackComplete = fallbackComplete;
                FallbackClear = s_OrmClear;
                if (tier != 0u && compact && CanUseNarrowOrm(tier, source.width / 4, source.height / 4, compact))
                {
                    NarrowShader = s_NarrowOrmShader;
                    NarrowClear = s_NarrowOrmClear;
                    NarrowEncode = s_NarrowOrmEncodeStrip;
                    NarrowRoute = tier == 2u ? s_NarrowOrmRouteThoroughStrip : s_NarrowOrmRouteMediumStrip;
                }
                Work = new ComputeBuffer(4 + (source.width / 4) * (stripHeight / 4), sizeof(uint),
                    ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                try
                {
                    Dispatch = new ComputeBuffer(k_WeatheredDispatchWords, sizeof(uint), ComputeBufferType.Raw | ComputeBufferType.IndirectArguments);
                }
                catch
                {
                    Work.Dispose();
                    throw;
                }
            }

            public void Dispose()
            {
                Work.Dispose();
                Dispatch.Dispose();
            }
        }

        internal static WeatheredStripRoute TryCreateWeatheredStripRoute(Texture2D source, AstcCompressOptions options, int height)
        {
            uint tier = MapQualityTier(options.Quality);
            if (source == null || height < 4 || (height & 3) != 0 || source.height % height != 0 ||
                height >= source.height || !CanUseWeathered(source, options.TextureType, options.BlockSize, tier, options.UseAlphaWeight))
                return null;

            int select = FindSupportedHdrKernel(s_WeatheredFit, "SelectOrmGridStrip");
            int reset = FindSupportedHdrKernel(s_WeatheredFit, "ResetOrmGridStrip");
            int encode = FindSupportedHdrKernel(s_WeatheredFit, "EncodeOrmGridStrip");
            int complete = FindSupportedHdrKernel(s_WeatheredFit, "CompleteOrmGridStrip");
            int refit = tier != 0u ? FindSupportedHdrKernel(s_WeatheredRefit, "RefitOrmWeatheredStrip") : -1;
            int rank = tier == 2u ? FindSupportedHdrKernel(s_WeatheredThorough, "RefineOrmWeatheredGridStrip") : -1;
            if (select < 0 || reset < 0 || encode < 0 || complete < 0 || (tier != 0u && refit < 0) || (tier == 2u && rank < 0))
                return null;

            bool fast = tier == 0u;
            bool thorough = tier == 2u;
            var fallbackShader = fast ? s_WeatheredFallbackFast : s_OrmShader;
            int columns = source.width / 4;
            int blockCount = columns * (source.height / 4);
            int stockRoute = thorough ? s_OrmRouteThorough : s_OrmRouteMedium;
            int stockComplete = thorough ? s_OrmSearchThorough : s_OrmSearchMedium;
            bool compact = !fast && blockCount >= k_OrmMinimumWorkBlocks && columns * 2 <= SystemInfo.maxTextureSize &&
                s_OrmClear >= 0 && stockRoute >= 0 && stockComplete >= 0 && IsLoadStoreSupported(GraphicsFormat.R32_UInt);
            int dense = -1;
            int route = -1;
            int fallbackComplete = -1;
            if (compact)
            {
                route = FindSupportedHdrKernel(fallbackShader, thorough ? "RouteThoroughTextureStrip" : "RouteMediumTextureStrip");
                fallbackComplete = FindSupportedHdrKernel(fallbackShader, thorough ? "CompleteThoroughTextureStrip" : "CompleteMediumTextureStrip");
                if (route < 0 || fallbackComplete < 0)
                    return null;
            }
            else
            {
                dense = FindSupportedHdrKernel(fallbackShader, fast ? "EncodeFastLinearStrip" : thorough ? "EncodeDenseThoroughStrip" : "EncodeDenseStrip");
                if (dense < 0)
                    return null;
            }
            return new WeatheredStripRoute(source, height, tier, select, reset, encode, complete, refit, rank,
                fallbackShader, compact, dense, route, fallbackComplete);
        }

        internal static void RecordWeatheredStrip(CommandBuffer cmd, Texture2D source, Texture2D destination,
            WeatheredStripRoute route, int y, ComputeBuffer capture = null)
        {
            if (y < 0 || y % route.Height != 0 || y + route.Height > route.FullHeight)
                throw new ArgumentOutOfRangeException(nameof(y));
            if (capture != null && !EnsureCopyShaderLoaded())
                throw new InvalidOperationException("Could not load the ASTC strip capture shader.");

            int columns = source.width / 4;
            int rows = route.Height / 4;
            var output = new RenderTargetIdentifier(s_PropTempBlocksRT);
            cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(columns, rows), FilterMode.Point);
            RecordWeathered(cmd, source, output, source.width, route.Height, columns, rows, route.Tier,
                null, route.Work, route.Dispatch, route, y);
            CopyEncodedMip(cmd, -1, default, output, source.width, route.Height, 0, columns, rows, k_ModeLdrRgba,
                destination, 0, 0, 0, y, captureBlocks: capture);
            cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
        }
    }
}

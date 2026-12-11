using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_OrmMaximumWorkBlocks = (8 * 1024 * 1024) / 32;
        private const int k_OrmMinimumWorkBlocks = 256;
        private static readonly int s_OrmCounter = Shader.PropertyToID("_OrmCounter");
        private static readonly int s_OrmCounterInput = Shader.PropertyToID("_OrmCounterInput");
        private static readonly int s_OrmWorkTexture = Shader.PropertyToID("_OrmWorkTexture");
        private static readonly int s_OrmWorkInput = Shader.PropertyToID("_OrmWorkInput");
        private static ComputeShader s_OrmShader;
        private static bool s_OrmLoadAttempted;
        private static int s_OrmClear, s_OrmRouteMedium, s_OrmSearchMedium, s_OrmRouteThorough, s_OrmSearchThorough;
        private static int s_OrmDense, s_OrmDenseThorough;

        private static bool SupportsOrmFour(GraphicsFormat format, TextureType type, bool alphaWeight,
            BlockSize block, uint tier, int width, int height)
        {
            if (Application.platform != RuntimePlatform.Android ||
                (SystemInfo.graphicsDeviceType != GraphicsDeviceType.Vulkan &&
                 SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3) ||
                block != AstcEnumValues.Block4x4 || (tier != 1u && tier != 2u) ||
                type != TextureType.Default || alphaWeight ||
                width < 4 || height < 4 || (width & 3) != 0 || (height & 3) != 0 ||
                (format != GraphicsFormat.R8G8B8A8_UNorm && format != GraphicsFormat.B8G8R8A8_UNorm))
                return false;

            if (!s_OrmLoadAttempted)
            {
                s_OrmLoadAttempted = true;
                s_OrmShader = Resources.Load<ComputeShader>("AstcGpuEncoder_Orm4x4");
                s_OrmClear = FindSupportedHdrKernel(s_OrmShader, "ClearWorkCounter");
                s_OrmRouteMedium = FindSupportedHdrKernel(s_OrmShader, "RouteMediumTexture");
                s_OrmSearchMedium = FindSupportedHdrKernel(s_OrmShader, "CompleteMediumTexture");
                s_OrmRouteThorough = FindSupportedHdrKernel(s_OrmShader, "RouteThoroughTexture");
                s_OrmSearchThorough = FindSupportedHdrKernel(s_OrmShader, "CompleteThoroughTexture");
                s_OrmDense = FindSupportedHdrKernel(s_OrmShader, "EncodeDense");
                s_OrmDenseThorough = FindSupportedHdrKernel(s_OrmShader, "EncodeDenseThorough");
            }

            return (tier == 2u ? s_OrmDenseThorough : s_OrmDense) >= 0;
        }

        private static void ReleaseOrmFour()
        {
            s_OrmShader = null;
            s_OrmLoadAttempted = false;
            s_WeatheredFit = s_WeatheredRefit = s_WeatheredThorough = s_WeatheredFallbackFast = null;
            s_WeatheredLoadAttempted = false;
            s_NarrowOrmShader = null;
            s_NarrowOrmLoadAttempted = false;
        }

        private static bool TryRecordOrmFour(CommandBuffer cmd, RenderTargetIdentifier source, GraphicsFormat format,
            RenderTargetIdentifier output, int width, int height, int sourceMip, int columns, int rows,
            TextureType type, bool alphaWeight, BlockSize block, uint tier, uint mode, AstcGpuTimestamp timestamp = null)
        {
            if (mode != k_ModeLdrRgba || !SupportsOrmFour(format, type, alphaWeight, block, tier, width, height))
                return false;

            var shader = s_OrmShader;
            SetCommonUniforms(cmd, shader, width, height, sourceMip, columns, rows, mode, false, false, tier);
            int dense = tier == 2u ? s_OrmDenseThorough : s_OrmDense;
            int route = tier == 2u ? s_OrmRouteThorough : s_OrmRouteMedium;
            int search = tier == 2u ? s_OrmSearchThorough : s_OrmSearchMedium;
            int groupsX = (columns + 7) / 8, groupsY = (rows + 7) / 8;
            int blockCount = columns * rows;
            bool compact = blockCount >= k_OrmMinimumWorkBlocks && blockCount <= k_OrmMaximumWorkBlocks &&
                columns * 2 <= SystemInfo.maxTextureSize && s_OrmClear >= 0 && route >= 0 && search >= 0 &&
                IsLoadStoreSupported(GraphicsFormat.R32_UInt);
            int main = compact ? route : dense;
            cmd.SetComputeTextureParam(shader, main, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, main, s_PropDestTex, output);

            if (!compact)
            {
                timestamp?.RecordStart(cmd);
                cmd.DispatchCompute(shader, dense, groupsX, groupsY, 1);
                return true;
            }

            var counter = new RenderTargetIdentifier(s_OrmCounter);
            var work = new RenderTargetIdentifier(s_OrmWorkTexture);
            var counterDescriptor = new RenderTextureDescriptor(1, 1, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            };
            cmd.GetTemporaryRT(s_OrmCounter, counterDescriptor, FilterMode.Point);
            cmd.GetTemporaryRT(s_OrmWorkTexture, CreateBlockRTDescriptor(columns * 2, rows), FilterMode.Point);
            timestamp?.RecordStart(cmd);
            cmd.SetComputeTextureParam(shader, s_OrmClear, s_OrmCounter, counter);
            cmd.DispatchCompute(shader, s_OrmClear, 1, 1, 1);

            cmd.SetComputeTextureParam(shader, route, s_OrmCounter, counter);
            cmd.SetComputeTextureParam(shader, route, s_OrmWorkTexture, work);
            cmd.DispatchCompute(shader, route, groupsX, groupsY, 1);

            cmd.SetComputeTextureParam(shader, search, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, search, s_PropDestTex, output);
            cmd.SetComputeTextureParam(shader, search, s_OrmCounterInput, counter);
            cmd.SetComputeTextureParam(shader, search, s_OrmWorkInput, work);
            cmd.DispatchCompute(shader, search, (blockCount + 63) / 64, 1, 1);
            cmd.ReleaseTemporaryRT(s_OrmCounter);
            cmd.ReleaseTemporaryRT(s_OrmWorkTexture);
            return true;
        }
    }
}

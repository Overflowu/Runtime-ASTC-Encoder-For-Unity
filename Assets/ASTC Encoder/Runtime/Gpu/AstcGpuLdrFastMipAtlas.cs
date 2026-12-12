using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_LdrAtlasLarge = Shader.PropertyToID("_AstcLdrAtlasLarge");
        private static readonly int s_LdrAtlasSmall = Shader.PropertyToID("_AstcLdrAtlasSmall");
        private static readonly int s_LdrAtlasBlocks = Shader.PropertyToID("_AstcLdrAtlasBlocks");
        private static readonly int s_LdrAtlasTile = Shader.PropertyToID("_AstcLdrAtlasTile");
        private static ComputeShader s_LdrAtlasGenerator, s_LdrAtlasEncoder;
        private static ComputeShader s_LdrAtlasTileGenerator, s_LdrAtlasTileEncoder;
        private static int s_LdrAtlasTileGenerateKernel, s_LdrAtlasTileEncodeKernel;
        private static bool s_LdrAtlasTileSupported, s_LdrAtlasCompactMip4Supported;
        private static ComputeShader s_LdrAtlasCompactMip4Large, s_LdrAtlasCompactMip4Small, s_LdrAtlasCompactMip4Encode;
        private static int s_LdrAtlasCompactMip4LargeKernel, s_LdrAtlasCompactMip4SmallKernel, s_LdrAtlasCompactMip4EncodeKernel;
        private static int s_LdrAtlasLargeKernel, s_LdrAtlasSmallKernel, s_LdrAtlasEncodeKernel;
        private static bool s_LdrAtlasAttempted, s_LdrAtlasSupported;

        private static readonly int s_LdrJoinedMip4 = Shader.PropertyToID("_AstcJoinedMip4");
        private static readonly int s_LdrJoinedBlocks = Shader.PropertyToID("_AstcJoinedBlocks");
        private static readonly int s_LdrJoinedMip9 = Shader.PropertyToID("_AstcJoinedMip9");
        private static readonly int s_LdrJoinedMip10 = Shader.PropertyToID("_AstcJoinedMip10");
        private static ComputeShader s_LdrJoinedShader;
        private static int s_LdrJoinedLargeSrgb = -1, s_LdrJoinedLargeLinear = -1, s_LdrJoinedSmall = -1;
        private static bool s_LdrJoinedAttempted, s_LdrJoinedSupported;


        private static void ReleaseLdrMipAtlas()
        {
            s_LdrAtlasAttempted = s_LdrAtlasSupported = false;
            s_LdrAtlasGenerator = s_LdrAtlasEncoder = null;
            s_LdrAtlasTileGenerator = s_LdrAtlasTileEncoder = null;
            s_LdrAtlasTileSupported = s_LdrAtlasCompactMip4Supported = false;
            s_LdrAtlasCompactMip4Large = s_LdrAtlasCompactMip4Small = s_LdrAtlasCompactMip4Encode = null;
            s_LdrJoinedAttempted = s_LdrJoinedSupported = false;
            s_LdrJoinedShader = null;
            s_LdrJoinedLargeSrgb = s_LdrJoinedLargeLinear = s_LdrJoinedSmall = -1;
        }

        private static bool TryRecordUnifiedLdrMipAtlas(CommandBuffer cmd, Texture source, Texture2D destination,
            TextureType type, BlockSize block, uint tier, uint mode, bool alphaWeight, int mipCount,
            AstcGlesMipTailTransfer tail)
        {
            var api = SystemInfo.graphicsDeviceType;
            if (Application.platform != RuntimePlatform.Android ||
                (api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3) ||
                source is not Texture2D || source.width != 1024 || source.height != 1024 || mipCount != 11 ||
                block != AstcEnumValues.Block4x4 || type != TextureType.Default || alphaWeight ||
                mode != k_ModeLdrRgba || !AstcStripConfig.IsQualityTierEnabled(tier) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt) ||
                !IsLoadStoreSupported(GraphicsFormat.R32_UInt))
                return false;

            bool isSrgb = source.graphicsFormat == GraphicsFormat.R8G8B8A8_SRGB;
            bool isLinear = source.graphicsFormat == GraphicsFormat.R8G8B8A8_UNorm;
            bool tierOk = (isSrgb && (tier == 0u || (tier == 1u && api == GraphicsDeviceType.OpenGLES3))) ||
                (isLinear && tier == 0u);
            if (!tierOk)
                return false;
            if (api == GraphicsDeviceType.OpenGLES3 &&
                (tail == null || !tail.IncludesMip(9) || tail.BlockOffset(9) != 0 || tail.Buffer.count != 2))
                return false;

            if (!s_LdrJoinedAttempted)
            {
                s_LdrJoinedAttempted = true;
                s_LdrJoinedShader = Resources.Load<ComputeShader>("AstcLdrFastJoinedAtlas");
                s_LdrJoinedLargeSrgb = FindSupportedHdrKernel(s_LdrJoinedShader, "EncodeLargeSrgb");
                s_LdrJoinedLargeLinear = FindSupportedHdrKernel(s_LdrJoinedShader, "EncodeLargeLinear");
                s_LdrJoinedSmall = FindSupportedHdrKernel(s_LdrJoinedShader, "EncodeSmall");
                s_LdrJoinedSupported = s_LdrJoinedLargeSrgb >= 0 && s_LdrJoinedLargeLinear >= 0 &&
                    s_LdrJoinedSmall >= 0;
            }
            if (!s_LdrJoinedSupported)
                return false;

            var shader = s_LdrJoinedShader;
            int largeKernel = isSrgb ? s_LdrJoinedLargeSrgb : s_LdrJoinedLargeLinear;
            var mip4 = new RenderTargetIdentifier(s_LdrJoinedMip4);
            var blocks = new RenderTargetIdentifier(s_LdrJoinedBlocks);
            cmd.GetTemporaryRT(s_LdrJoinedMip4, new RenderTextureDescriptor(64, 64, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            }, FilterMode.Point);
            cmd.GetTemporaryRT(s_LdrJoinedBlocks, CreateBlockRTDescriptor(128, 255), FilterMode.Point);

            cmd.SetComputeTextureParam(shader, largeKernel, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, largeKernel, "_Mip4Output", mip4);
            cmd.SetComputeTextureParam(shader, largeKernel, "_BlockAtlas", blocks);
            cmd.DispatchCompute(shader, largeKernel, 16, 16, 1);

            bool vulkan = api == GraphicsDeviceType.Vulkan;
            var mip9 = new RenderTargetIdentifier(s_LdrJoinedMip9);
            var mip10 = new RenderTargetIdentifier(s_LdrJoinedMip10);
            if (vulkan)
            {
                cmd.GetTemporaryRT(s_LdrJoinedMip9, CreateBlockRTDescriptor(1, 1), FilterMode.Point);
                cmd.GetTemporaryRT(s_LdrJoinedMip10, CreateBlockRTDescriptor(1, 1), FilterMode.Point);
                cmd.SetComputeTextureParam(shader, s_LdrJoinedSmall, "_Mip9Block", mip9);
                cmd.SetComputeTextureParam(shader, s_LdrJoinedSmall, "_Mip10Block", mip10);
            }
            else
            {
                cmd.SetComputeBufferParam(shader, s_LdrJoinedSmall, "_TailBlocks", tail.Buffer);
            }
            cmd.SetComputeTextureParam(shader, s_LdrJoinedSmall, "_Mip4Input", mip4);
            cmd.SetComputeTextureParam(shader, s_LdrJoinedSmall, "_BlockAtlas", blocks);
            cmd.DispatchCompute(shader, s_LdrJoinedSmall, 1, 1, 1);

            int row = 0;
            for (int mip = 1; mip <= 8; ++mip)
            {
                int columns = 256 >> mip;
                cmd.CopyTexture(blocks, 0, 0, 0, row, columns, columns, destination, 0, mip, 0, 0);
#if ASTC_GPU_ACCEPTANCE
                RecordStandardChainTexture(cmd, blocks, mip, columns, columns, row);
#endif
                row += columns;
            }
            if (vulkan)
            {
                cmd.CopyTexture(mip9, 0, 0, destination, 0, 9);
                cmd.CopyTexture(mip10, 0, 0, destination, 0, 10);
#if ASTC_GPU_ACCEPTANCE
                RecordStandardChainTexture(cmd, mip9, 9, 1, 1);
                RecordStandardChainTexture(cmd, mip10, 10, 1, 1);
#endif
                cmd.ReleaseTemporaryRT(s_LdrJoinedMip10);
                cmd.ReleaseTemporaryRT(s_LdrJoinedMip9);
            }
            else
            {
#if ASTC_GPU_ACCEPTANCE
                RecordStandardChainTail(cmd, tail.Buffer, 9);
#endif
                tail.RecordUpload(cmd);
            }
            cmd.ReleaseTemporaryRT(s_LdrJoinedBlocks);
            cmd.ReleaseTemporaryRT(s_LdrJoinedMip4);
            return true;
        }

        private static bool CanRecordLdrMipAtlas(Texture source, TextureType type, BlockSize block, uint tier,
            uint mode, bool alphaWeight, int mipCount, AstcGlesMipTailTransfer tail)
        {
            if (Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                SystemInfo.deviceModel != "Xiaomi 23127PN0CC" ||
                SystemInfo.graphicsDeviceVersion != "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)" ||
                !AstcStripConfig.IsFastQualityEnabled ||
                source is not Texture2D || source.graphicsFormat != GraphicsFormat.R8G8B8A8_SRGB ||
                source.width != 1024 || source.height != 1024 || mipCount != 11 ||
                block != AstcEnumValues.Block4x4 || type != TextureType.Default || tier != 0u ||
                mode != k_ModeLdrRgba || alphaWeight || tail == null || !tail.IncludesMip(9) || tail.BlockOffset(9) != 0 ||
                tail.Buffer.count != 2 || !IsLoadStoreSupported(GraphicsFormat.R16G16B16A16_SFloat) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            if (!s_LdrAtlasAttempted)
            {
                s_LdrAtlasAttempted = true;
                s_LdrAtlasGenerator = Resources.Load<ComputeShader>("AstcLdrFastMipAtlasGenerate");
                s_LdrAtlasEncoder = Resources.Load<ComputeShader>("AstcLdrFastMipAtlasEncode");
                s_LdrAtlasLargeKernel = FindSupportedHdrKernel(s_LdrAtlasGenerator, "GenerateLargeMips");
                s_LdrAtlasSmallKernel = FindSupportedHdrKernel(s_LdrAtlasGenerator, "GenerateSmallMips");
                s_LdrAtlasEncodeKernel = FindSupportedHdrKernel(s_LdrAtlasEncoder, "EncodeMipChain");
                s_LdrAtlasSupported = s_LdrAtlasLargeKernel >= 0 && s_LdrAtlasSmallKernel >= 0 && s_LdrAtlasEncodeKernel >= 0;
                if (s_LdrAtlasSupported && SystemInfo.maxTextureSize >= 3584)
                {
                    s_LdrAtlasTileGenerator = Resources.Load<ComputeShader>("AstcR400TileGenerate");
                    s_LdrAtlasTileEncoder = Resources.Load<ComputeShader>("AstcR400TileEncode");
                    s_LdrAtlasTileGenerateKernel = FindSupportedHdrKernel(s_LdrAtlasTileGenerator, "GenerateLargeMips");
                    s_LdrAtlasTileEncodeKernel = FindSupportedHdrKernel(s_LdrAtlasTileEncoder, "EncodeMipChain");
                    s_LdrAtlasTileSupported = s_LdrAtlasTileGenerateKernel >= 0 && s_LdrAtlasTileEncodeKernel >= 0;
                    if (s_LdrAtlasTileSupported)
                    {
                        s_LdrAtlasCompactMip4Large = Resources.Load<ComputeShader>("AstcCompactMip4Large");
                        s_LdrAtlasCompactMip4Small = Resources.Load<ComputeShader>("AstcCompactMip4Small");
                        s_LdrAtlasCompactMip4Encode = Resources.Load<ComputeShader>("AstcCompactMip4Encode");
                        s_LdrAtlasCompactMip4LargeKernel = FindSupportedHdrKernel(s_LdrAtlasCompactMip4Large, "GenerateLargeMips");
                        s_LdrAtlasCompactMip4SmallKernel = FindSupportedHdrKernel(s_LdrAtlasCompactMip4Small, "GenerateSmallMips");
                        s_LdrAtlasCompactMip4EncodeKernel = FindSupportedHdrKernel(s_LdrAtlasCompactMip4Encode, "EncodeMipChain");
                        s_LdrAtlasCompactMip4Supported = s_LdrAtlasCompactMip4LargeKernel >= 0 &&
                            s_LdrAtlasCompactMip4SmallKernel >= 0 && s_LdrAtlasCompactMip4EncodeKernel >= 0;
                    }
                }
            }
            return s_LdrAtlasSupported;
        }

        private static void RecordLdrMipAtlas(CommandBuffer cmd, Texture source, Texture2D destination,
            AstcGlesMipTailTransfer tail)
        {
            var large = new RenderTargetIdentifier(s_LdrAtlasLarge);
            var small = new RenderTargetIdentifier(s_LdrAtlasSmall);
            var blocks = new RenderTargetIdentifier(s_LdrAtlasBlocks);
            cmd.GetTemporaryRT(s_LdrAtlasSmall, CreateMipRTDescriptor(32, 63, true), FilterMode.Point);
            cmd.GetTemporaryRT(s_LdrAtlasBlocks, CreateBlockRTDescriptor(128, 257), FilterMode.Point);

            bool tiled = s_LdrAtlasTileSupported;
            bool compactMip4 = s_LdrAtlasCompactMip4Supported;
            int linearWidth = compactMip4 ? 64 : 512;
            int linearHeight = compactMip4 ? 64 : 960;
            cmd.GetTemporaryRT(s_LdrAtlasLarge, CreateMipRTDescriptor(linearWidth, linearHeight, true), FilterMode.Point);
            var generated = large;
            var largeGenerator = s_LdrAtlasGenerator;
            int largeKernel = s_LdrAtlasLargeKernel;
            if (tiled)
            {
                cmd.GetTemporaryRT(s_LdrAtlasTile, CreateMipRTDescriptor(128, 3584, true), FilterMode.Point);
                generated = new RenderTargetIdentifier(s_LdrAtlasTile);
                largeGenerator = compactMip4 ? s_LdrAtlasCompactMip4Large : s_LdrAtlasTileGenerator;
                largeKernel = compactMip4 ? s_LdrAtlasCompactMip4LargeKernel : s_LdrAtlasTileGenerateKernel;
                cmd.SetComputeTextureParam(largeGenerator, largeKernel, "_LinearMip4", large);
            }
            if (!compactMip4)
                cmd.SetComputeIntParam(largeGenerator, "_HalfRoundsTowardZero", 1);
            cmd.SetComputeTextureParam(largeGenerator, largeKernel, "_MipSource", source);
            cmd.SetComputeTextureParam(largeGenerator, largeKernel, "_MipAtlas", generated);
            cmd.DispatchCompute(largeGenerator, largeKernel, 32, 32, 1);

            var gen = compactMip4 ? s_LdrAtlasCompactMip4Small : s_LdrAtlasGenerator;
            int smallKernel = compactMip4 ? s_LdrAtlasCompactMip4SmallKernel : s_LdrAtlasSmallKernel;
            if (tiled && !compactMip4)
                cmd.SetComputeIntParam(gen, "_HalfRoundsTowardZero", 1);
            cmd.SetComputeTextureParam(gen, smallKernel, "_MipSource", large);
            cmd.SetComputeTextureParam(gen, smallKernel, "_MipAtlas", small);
            cmd.DispatchCompute(gen, smallKernel, 1, 1, 1);

            var enc = compactMip4 ? s_LdrAtlasCompactMip4Encode : tiled ? s_LdrAtlasTileEncoder : s_LdrAtlasEncoder;
            int kernel = compactMip4 ? s_LdrAtlasCompactMip4EncodeKernel : tiled ? s_LdrAtlasTileEncodeKernel : s_LdrAtlasEncodeKernel;
            if (tiled)
                cmd.SetComputeTextureParam(enc, kernel, "_LinearMip4", large);
            cmd.SetComputeTextureParam(enc, kernel, "_LargeMipAtlas", generated);
            cmd.SetComputeTextureParam(enc, kernel, "_SmallMipAtlas", small);
            cmd.SetComputeTextureParam(enc, kernel, "_BlockAtlas", blocks);
            cmd.SetComputeBufferParam(enc, kernel, "_TailBlocks", tail.Buffer);
            cmd.DispatchCompute(enc, kernel, 342, 1, 1);
            int row = 0;
            for (int mip = 1; mip <= 8; ++mip)
            {
                int columns = 256 >> mip;
                cmd.CopyTexture(blocks, 0, 0, 0, row, columns, columns, destination, 0, mip, 0, 0);
                row += columns;
            }
            tail.RecordUpload(cmd);
            if (tiled)
                cmd.ReleaseTemporaryRT(s_LdrAtlasTile);
            cmd.ReleaseTemporaryRT(s_LdrAtlasBlocks);
            cmd.ReleaseTemporaryRT(s_LdrAtlasSmall);
            cmd.ReleaseTemporaryRT(s_LdrAtlasLarge);
        }
    }
}

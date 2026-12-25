using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_FastAtlasBlocks = 21760;
        private static readonly int s_FastAtlasPixels = Shader.PropertyToID("_HdrFastAtlasPixels");
        private static readonly int s_FastAtlasBlocks = Shader.PropertyToID("_HdrFastAtlasBlocks");
        private static readonly int s_FastAtlasMip4 = Shader.PropertyToID("_HdrFastAtlasMip4");
        private static readonly string[] s_FastAtlasPassNames = { "Classify", "Environment", "Lightmap", "Resolve", "Dual" };
        private static readonly ComputeShader[] s_FastAtlasShaders = new ComputeShader[s_FastAtlasPassNames.Length];
        private static readonly int[] s_FastAtlasKernels = new int[s_FastAtlasPassNames.Length];
        private static ComputeShader s_FastAtlasGenerate;
        private static int s_FastAtlasGenerateKernel;
        private static bool s_FastAtlasInitialized, s_FastAtlasSupported;

        private static readonly int s_HdrJoinedMip2 = Shader.PropertyToID("_AstcHdrJoinedMip2");
        private static readonly int s_HdrJoinedMip5 = Shader.PropertyToID("_AstcHdrJoinedMip5");
        private static readonly int s_HdrJoinedBlocks = Shader.PropertyToID("_AstcHdrJoinedBlocks");
        private static readonly int s_HdrJoinedMip9 = Shader.PropertyToID("_AstcHdrJoinedMip9");
        private static readonly int s_HdrJoinedMip10 = Shader.PropertyToID("_AstcHdrJoinedMip10");
        private static ComputeShader s_HdrJoinedShader;
        private static int s_HdrJoinedMip1Kernel = -1, s_HdrJoinedMips2To5Kernel = -1, s_HdrJoinedMips6To10Kernel = -1;
        private static bool s_HdrJoinedAttempted, s_HdrJoinedSupported, s_HdrJoinedFusedMip1;

        private static bool CanRecordUnifiedHdrMipAtlas(Texture source, TextureType type, BlockSize block, uint tier,
            uint mode, bool alphaWeight, int mipCount, AstcGlesMipTailTransfer tail)
        {
            var api = SystemInfo.graphicsDeviceType;
            if (Application.platform != RuntimePlatform.Android ||
                (api != GraphicsDeviceType.Vulkan && api != GraphicsDeviceType.OpenGLES3) ||
                source is not Texture2D || source.width != 1024 || source.height != 1024 || mipCount != 11 ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat ||
                block != AstcEnumValues.Block4x4 || type != TextureType.Default || alphaWeight ||
                mode != k_ModeHdrRgba || tier > 1u ||
                !AstcStripConfig.IsHdrEnabled || !AstcStripConfig.IsQualityTierEnabled(tier) ||
                !IsLoadStoreSupported(GraphicsFormat.R16G16B16A16_SFloat) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (api == GraphicsDeviceType.OpenGLES3 &&
                (tail == null || !tail.IncludesMip(9) || tail.BlockOffset(9) != 0 || tail.Buffer.count != 2))
                return false;
            if (!s_HdrJoinedAttempted)
            {
                s_HdrJoinedAttempted = true;
                s_HdrJoinedShader = Resources.Load<ComputeShader>("AstcHdrFastJoinedAtlas");
                s_HdrJoinedMip1Kernel = FindSupportedHdrKernel(s_HdrJoinedShader, "EncodeMip1Hdr");
                s_HdrJoinedMips2To5Kernel = FindSupportedHdrKernel(s_HdrJoinedShader, "EncodeMips2To5Hdr");
                s_HdrJoinedMips6To10Kernel = FindSupportedHdrKernel(s_HdrJoinedShader, "EncodeMips6To10Hdr");
                s_HdrJoinedSupported = s_HdrJoinedMip1Kernel >= 0 && s_HdrJoinedMips2To5Kernel >= 0 &&
                    s_HdrJoinedMips6To10Kernel >= 0;
            }
            return s_HdrJoinedSupported;
        }

        private static bool TryRecordUnifiedHdrMipAtlas(CommandBuffer cmd, Texture source, Texture2D destination,
            TextureType type, BlockSize block, uint tier, uint mode, bool alphaWeight, int mipCount,
            AstcGlesMipTailTransfer tail, bool skipMip1 = false)
        {
            if (!CanRecordUnifiedHdrMipAtlas(source, type, block, tier, mode, alphaWeight, mipCount, tail))
                return false;

            var shader = s_HdrJoinedShader;
            var mip2 = new RenderTargetIdentifier(s_HdrJoinedMip2);
            var mip5 = new RenderTargetIdentifier(s_HdrJoinedMip5);
            var blocks = new RenderTargetIdentifier(s_HdrJoinedBlocks);
            if (!skipMip1)
            {
                cmd.GetTemporaryRT(s_HdrJoinedMip2, CreateMipRTDescriptor(256, 256, true), FilterMode.Point);
                cmd.GetTemporaryRT(s_HdrJoinedBlocks, CreateBlockRTDescriptor(128, 255), FilterMode.Point);
            }
            cmd.GetTemporaryRT(s_HdrJoinedMip5, CreateMipRTDescriptor(32, 32, true), FilterMode.Bilinear);

            if (!skipMip1)
            {
                cmd.SetComputeTextureParam(shader, s_HdrJoinedMip1Kernel, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(shader, s_HdrJoinedMip1Kernel, "_Mip2Output", mip2);
                cmd.SetComputeTextureParam(shader, s_HdrJoinedMip1Kernel, "_BlockAtlas", blocks);
                cmd.DispatchCompute(shader, s_HdrJoinedMip1Kernel, 8, 16, 1);
            }

            cmd.SetComputeTextureParam(shader, s_HdrJoinedMips2To5Kernel, "_Mip2Input", mip2);
            cmd.SetComputeTextureParam(shader, s_HdrJoinedMips2To5Kernel, "_Mip5Output", mip5);
            cmd.SetComputeTextureParam(shader, s_HdrJoinedMips2To5Kernel, "_BlockAtlas", blocks);
            cmd.DispatchCompute(shader, s_HdrJoinedMips2To5Kernel, 8, 8, 1);

            bool vulkan = SystemInfo.graphicsDeviceType == GraphicsDeviceType.Vulkan;
            var mip9 = new RenderTargetIdentifier(s_HdrJoinedMip9);
            var mip10 = new RenderTargetIdentifier(s_HdrJoinedMip10);
            if (vulkan)
            {
                cmd.GetTemporaryRT(s_HdrJoinedMip9, CreateBlockRTDescriptor(1, 1), FilterMode.Point);
                cmd.GetTemporaryRT(s_HdrJoinedMip10, CreateBlockRTDescriptor(1, 1), FilterMode.Point);
                cmd.SetComputeTextureParam(shader, s_HdrJoinedMips6To10Kernel, "_Mip9Block", mip9);
                cmd.SetComputeTextureParam(shader, s_HdrJoinedMips6To10Kernel, "_Mip10Block", mip10);
            }
            else
            {
                cmd.SetComputeBufferParam(shader, s_HdrJoinedMips6To10Kernel, "_TailBlocks", tail.Buffer);
            }
            cmd.SetComputeTextureParam(shader, s_HdrJoinedMips6To10Kernel, "_Mip5Input", mip5);
            cmd.SetComputeTextureParam(shader, s_HdrJoinedMips6To10Kernel, "_BlockAtlas", blocks);
            cmd.DispatchCompute(shader, s_HdrJoinedMips6To10Kernel, 1, 1, 1);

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
                cmd.ReleaseTemporaryRT(s_HdrJoinedMip10);
                cmd.ReleaseTemporaryRT(s_HdrJoinedMip9);
            }
            else
            {
#if ASTC_GPU_ACCEPTANCE
                RecordStandardChainTail(cmd, tail.Buffer, 9);
#endif
                tail.RecordUpload(cmd);
            }
            cmd.ReleaseTemporaryRT(s_HdrJoinedBlocks);
            cmd.ReleaseTemporaryRT(s_HdrJoinedMip5);
            cmd.ReleaseTemporaryRT(s_HdrJoinedMip2);
            return true;
        }


        private static bool CanRecordFastMipAtlas(Texture source, int mipCount, uint tier, uint mode,
            bool verifiedMipRounding, HdrArguments arguments)
        {
            if (!IsVulkanOrGles3Device || !verifiedMipRounding || tier != 0u || source.width != 1024 || source.height != 1024 || mipCount != 11 ||
                mode != k_ModeHdrRgba || arguments?.FastRoute == null ||
                !SystemInfo.supportsIndirectArgumentsBuffer || SystemInfo.maxTextureSize < 1024 ||
                !HasCapacity(arguments.Buffer, k_FastAtlasBlocks + 8) || !HasCapacity(arguments.SelectiveWork, k_FastAtlasBlocks + 4) ||
                ReferenceEquals(arguments.Buffer, arguments.SelectiveWork) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            if (s_FastAtlasInitialized)
                return s_FastAtlasSupported;
            s_FastAtlasInitialized = true;
            s_FastAtlasGenerate = Resources.Load<ComputeShader>("AstcHdrFastAtlasGenerateAtlas");
            s_FastAtlasGenerateKernel = FindSupportedHdrKernel(s_FastAtlasGenerate, "GenerateAtlas");
            if (s_FastAtlasGenerateKernel < 0)
                return false;
            for (int i = 0; i < s_FastAtlasPassNames.Length; ++i)
            {
                string name = s_FastAtlasPassNames[i];
                var shader = Resources.Load<ComputeShader>("AstcHdrFastAtlas" + name);
                s_FastAtlasShaders[i] = shader;
                int kernel = FindSupportedHdrKernel(shader, name);
                if (kernel < 0)
                    return false;
                s_FastAtlasKernels[i] = kernel;
            }
            return s_FastAtlasSupported = true;
        }

        private static void ReleaseFastMipAtlas()
        {
            s_FastAtlasInitialized = s_FastAtlasSupported = false;
            s_FastAtlasGenerate = null;
            System.Array.Clear(s_FastAtlasShaders, 0, s_FastAtlasShaders.Length);
            s_HdrJoinedAttempted = s_HdrJoinedSupported = s_HdrJoinedFusedMip1 = false;
            s_HdrJoinedShader = null;
            s_HdrJoinedMip1Kernel = s_HdrJoinedMips2To5Kernel = s_HdrJoinedMips6To10Kernel = -1;
        }

        private static int RecordFastMipAtlas(CommandBuffer cmd, Texture source, Texture2D destination,
            HdrArguments arguments, uint mode)
        {
            var pixels = new RenderTargetIdentifier(s_FastAtlasPixels);
            var blocks = new RenderTargetIdentifier(s_FastAtlasBlocks);
            var mip4 = new RenderTargetIdentifier(s_FastAtlasMip4);
            cmd.GetTemporaryRT(s_FastAtlasPixels, CreateMipRTDescriptor(512, 960, true), FilterMode.Point);
            cmd.GetTemporaryRT(s_FastAtlasBlocks, CreateBlockRTDescriptor(128, 240), FilterMode.Point);
            cmd.GetTemporaryRT(s_FastAtlasMip4, CreateMipRTDescriptor(64, 64, true), FilterMode.Point);

            var generate = s_FastAtlasGenerate;
            int kernel = s_FastAtlasGenerateKernel;
            cmd.SetComputeTextureParam(generate, kernel, "_Source", source);
            cmd.SetComputeTextureParam(generate, kernel, "_Atlas", pixels);
            cmd.DispatchCompute(generate, kernel, 32, 32, 1);

            var dual = arguments.Buffer;
            var rejected = arguments.SelectiveWork;
            for (int pass = 0; pass < s_FastAtlasPassNames.Length; ++pass)
            {
                var shader = s_FastAtlasShaders[pass];
                kernel = s_FastAtlasKernels[pass];
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, pixels);
                if (pass != 0)
                    cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, blocks);
                if (pass <= 2)
                {
                    cmd.SetComputeIntParam(shader, "_MipFirst", 0);
                    cmd.SetComputeIntParam(shader, "_MipCount", 4);
                }
                if (pass == 1 || pass == 2 || pass == 3)
                    cmd.SetComputeIntParam(shader, s_PropMode, (int)mode);
                cmd.SetComputeBufferParam(shader, kernel, pass == 2 || pass == 4 ? "_ScheduleRead" : "_Schedule", dual);
                if (pass == 0 || pass == 2 || pass == 3)
                    cmd.SetComputeBufferParam(shader, kernel, pass == 3 ? "_RejectedRead" : "_Rejected", rejected);
                if (pass <= 2)
                    cmd.DispatchCompute(shader, kernel, pass == 0 ? 4 : k_FastAtlasBlocks / 64, 1, 1);
                else
                    cmd.DispatchCompute(shader, kernel, pass == 3 ? rejected : dual, 0);
            }

            int row = 0;
            for (int mip = 1; mip <= 4; ++mip)
            {
                int columns = 256 >> mip;
                cmd.CopyTexture(blocks, 0, 0, 0, row, columns, columns, destination, 0, mip, 0, 0);
                row += columns;
            }
            cmd.CopyTexture(pixels, 0, 0, 0, 896, 64, 64, mip4, 0, 0, 0, 0);
            cmd.ReleaseTemporaryRT(s_FastAtlasPixels);
            cmd.ReleaseTemporaryRT(s_FastAtlasBlocks);
            return s_FastAtlasMip4;
        }
    }
}

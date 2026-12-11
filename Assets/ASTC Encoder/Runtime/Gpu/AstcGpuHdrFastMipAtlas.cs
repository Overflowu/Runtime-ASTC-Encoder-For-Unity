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


        private static bool CanRecordFastMipAtlas(Texture source, int mipCount, uint tier, uint mode,
            bool verifiedMipRounding, HdrArguments arguments)
        {
            if (!verifiedMipRounding || tier != 0u || source.width != 1024 || source.height != 1024 || mipCount != 11 ||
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

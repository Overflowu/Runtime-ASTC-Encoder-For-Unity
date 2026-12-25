using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_OrmJoinedMip4 = Shader.PropertyToID("_AstcOrmJoinedMip4");
        private static readonly int s_OrmJoinedBlocks = Shader.PropertyToID("_AstcOrmJoinedBlocks");
        private static ComputeShader s_LinearFastAtlasShader;
        private static int s_LinearFastAtlasLarge, s_LinearFastAtlasSmall;
        private static bool s_LinearFastAtlasAttempted;
        private static ComputeShader s_LinearByteAtlasShader;
        private static int s_LinearByteAtlasLarge, s_LinearByteAtlasSmall;
        private static bool s_LinearByteAtlasAttempted;

#if ASTC_GPU_ACCEPTANCE
        internal static bool DisableLinearFastAtlasForProbe;
        internal static int OrmJoinedAtlasRecordCount;
        internal static bool UseStockLinearAtlasForProbe;
        internal static int OrmByteAtlasRecordCount;
#endif

        private static void ReleaseLinearFastMipAtlas()
        {
            s_LinearFastAtlasShader = null;
            s_LinearFastAtlasAttempted = false;
            s_LinearByteAtlasShader = null;
            s_LinearByteAtlasAttempted = false;
        }

        private static bool TryRecordLinearFastMipAtlas(CommandBuffer cmd, Texture source, Texture2D destination,
            BlockSize block, uint tier, uint mode, TextureType type, bool alphaWeight, int mipCount,
            AstcGlesMipTailTransfer tail)
        {
#if ASTC_GPU_ACCEPTANCE
            if (DisableLinearFastAtlasForProbe)
                return false;
#endif
            if (!AstcStripConfig.IsFastQualityEnabled ||
                Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                SystemInfo.deviceModel != "Xiaomi 23127PN0CC" ||
                SystemInfo.graphicsDeviceVersion != "OpenGL ES 3.2 V@0762.30 (GIT@0c7c4b37d5, I3988f0db60, 1729254319) (Date:10/18/24)" ||
                tier != 0u || mode != k_ModeLdrRgba || block != AstcEnumValues.Block4x4 ||
                type != TextureType.Default || alphaWeight || source is not Texture2D ||
                source.graphicsFormat != GraphicsFormat.R8G8B8A8_UNorm || source.width != 1024 ||
                source.height != 1024 || mipCount != 11 || tail == null || !tail.IncludesMip(9) ||
                tail.BlockOffset(9) != 0 || tail.Buffer.count != 2 ||
                !IsLoadStoreSupported(GraphicsFormat.R32_UInt) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;

            bool useByteAtlas = true;
#if ASTC_GPU_ACCEPTANCE
            useByteAtlas = !UseStockLinearAtlasForProbe;
#endif
            if (useByteAtlas && !s_LinearByteAtlasAttempted)
            {
                s_LinearByteAtlasAttempted = true;
                s_LinearByteAtlasShader = LoadLinearFastAtlas("AstcOrmFastJoinedAtlasByte",
                    out s_LinearByteAtlasLarge, out s_LinearByteAtlasSmall);
            }

            var shader = useByteAtlas ? s_LinearByteAtlasShader : null;
            int large = s_LinearByteAtlasLarge, small = s_LinearByteAtlasSmall;
            bool byteAtlas = shader != null;
            if (!byteAtlas)
            {
                if (!s_LinearFastAtlasAttempted)
                {
                    s_LinearFastAtlasAttempted = true;
                    s_LinearFastAtlasShader = LoadLinearFastAtlas("AstcOrmFastJoinedAtlas",
                        out s_LinearFastAtlasLarge, out s_LinearFastAtlasSmall);
                }
                shader = s_LinearFastAtlasShader;
                if (shader == null)
                    return false;
                large = s_LinearFastAtlasLarge;
                small = s_LinearFastAtlasSmall;
            }
#if ASTC_GPU_ACCEPTANCE
            ++OrmJoinedAtlasRecordCount;
            if (byteAtlas)
                ++OrmByteAtlasRecordCount;
#endif
            var mip4 = new RenderTargetIdentifier(s_OrmJoinedMip4);
            var blocks = new RenderTargetIdentifier(s_OrmJoinedBlocks);
            cmd.GetTemporaryRT(s_OrmJoinedMip4, new RenderTextureDescriptor(64, 64, GraphicsFormat.R32_UInt, 0)
            {
                enableRandomWrite = true
            }, FilterMode.Point);
            cmd.GetTemporaryRT(s_OrmJoinedBlocks, CreateBlockRTDescriptor(128, 255), FilterMode.Point);

            cmd.SetComputeTextureParam(shader, large, s_PropSourceTex, source);
            cmd.SetComputeTextureParam(shader, large, "_Mip4Output", mip4);
            cmd.SetComputeTextureParam(shader, large, "_BlockAtlas", blocks);
            cmd.DispatchCompute(shader, large, 16, 16, 1);

            cmd.SetComputeTextureParam(shader, small, "_Mip4Input", mip4);
            cmd.SetComputeTextureParam(shader, small, "_BlockAtlas", blocks);
            cmd.SetComputeBufferParam(shader, small, "_TailBlocks", tail.Buffer);
            cmd.DispatchCompute(shader, small, 1, 1, 1);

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
#if ASTC_GPU_ACCEPTANCE
            RecordStandardChainTail(cmd, tail.Buffer, 9);
#endif
            tail.RecordUpload(cmd);
            cmd.ReleaseTemporaryRT(s_OrmJoinedBlocks);
            cmd.ReleaseTemporaryRT(s_OrmJoinedMip4);
            return true;
        }

        private static ComputeShader LoadLinearFastAtlas(string name, out int large, out int small)
        {
            var shader = Resources.Load<ComputeShader>(name);
            large = FindSupportedHdrKernel(shader, "EncodeLargeMips");
            small = FindSupportedHdrKernel(shader, "EncodeSmallMips");
            return large >= 0 && small >= 0 ? shader : null;
        }
    }
}

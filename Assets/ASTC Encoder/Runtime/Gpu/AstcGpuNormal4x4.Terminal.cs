using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int s_TerminalNormal8 = Shader.PropertyToID("_TerminalNormal8");
        private static readonly int s_TerminalNormal4 = Shader.PropertyToID("_TerminalNormal4");
        private static readonly int s_TerminalNormalTail = Shader.PropertyToID("_TerminalNormalTail");
        private static ComputeShader s_NormalTerminalShader;
        private static int s_NormalTerminalKernel = -1;
        private static bool s_NormalTerminalLoadAttempted;

        private static int GetNormalTerminalStart(Texture source, TextureType type, BlockSize block, uint tier,
            int mipCount, AstcGlesMipTailTransfer tail, ComputeShader encoder)
        {
            int terminalStart = mipCount - 4;
            int width = source.width;
            // Later normal mips use the generic filter. Each of these four reductions needs an even input.
            if (tail == null || terminalStart < 3 || type != TextureType.Normal || block != AstcEnumValues.Block4x4 ||
                tier != 0u || Application.platform != RuntimePlatform.Android ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3 ||
                source.graphicsFormat != GraphicsFormat.R8G8B8A8_UNorm || width != source.height ||
                (width & (width - 1)) != 0 || (width >> (terminalStart - 1)) != 16 ||
                !tail.IncludesMip(terminalStart + 2) || tail.BlockOffset(terminalStart + 2) != 0 ||
                encoder != s_SpecializedFourShaders[1] || s_MobileNormalAlignedKernels[0] < 0)
                return mipCount;

            if (!s_NormalTerminalLoadAttempted)
            {
                s_NormalTerminalLoadAttempted = true;
                s_NormalTerminalShader = Resources.Load<ComputeShader>("AstcGpuEncoder_4x4NormalTerminal");
                s_NormalTerminalKernel = FindSupportedHdrKernel(s_NormalTerminalShader, "EncodeTerminalNormal");
            }
            return s_NormalTerminalKernel >= 0 ? terminalStart : mipCount;
        }

        private static void ResetNormalTerminal()
        {
            s_NormalTerminalShader = null;
            s_NormalTerminalKernel = -1;
            s_NormalTerminalLoadAttempted = false;
        }

        private static void RecordNormalTerminal(CommandBuffer cmd, RenderTargetIdentifier previous,
            Texture2D destination, AstcGlesMipTailTransfer tail, int mip)
        {
            var blocks8 = new RenderTargetIdentifier(s_TerminalNormal8);
            var blocks4 = new RenderTargetIdentifier(s_TerminalNormal4);
            cmd.GetTemporaryRT(s_TerminalNormal8, CreateBlockRTDescriptor(2, 2), FilterMode.Point);
            cmd.GetTemporaryRT(s_TerminalNormal4, CreateBlockRTDescriptor(1, 1), FilterMode.Point);
            cmd.SetComputeTextureParam(s_NormalTerminalShader, s_NormalTerminalKernel, s_PropSourceTex, previous);
            cmd.SetComputeTextureParam(s_NormalTerminalShader, s_NormalTerminalKernel, s_TerminalNormal8, blocks8);
            cmd.SetComputeTextureParam(s_NormalTerminalShader, s_NormalTerminalKernel, s_TerminalNormal4, blocks4);
            cmd.SetComputeBufferParam(s_NormalTerminalShader, s_NormalTerminalKernel, s_TerminalNormalTail, tail.Buffer);
            cmd.DispatchCompute(s_NormalTerminalShader, s_NormalTerminalKernel, 1, 1, 1);
            CopyEncodedBlocks(cmd, blocks8, 2, 2, destination, 0, mip, 0, 0);
            CopyEncodedBlocks(cmd, blocks4, 1, 1, destination, 0, mip + 1, 0, 0);
            cmd.ReleaseTemporaryRT(s_TerminalNormal8);
            cmd.ReleaseTemporaryRT(s_TerminalNormal4);
        }
    }
}

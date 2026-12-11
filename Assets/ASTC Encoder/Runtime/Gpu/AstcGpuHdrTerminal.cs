using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private const int k_HdrTerminalFirstMip = 7;
        private static readonly int s_HdrTerminal8 = Shader.PropertyToID("_Terminal8");
        private static readonly int s_HdrTerminal4 = Shader.PropertyToID("_Terminal4");
        private static readonly int s_HdrTerminal2 = Shader.PropertyToID("_Terminal2");
        private static readonly int s_HdrTerminal1 = Shader.PropertyToID("_Terminal1");
        private static readonly int s_HdrTerminalTail = Shader.PropertyToID("_TerminalTail");
        private static readonly int s_HdrTerminalSeed = Shader.PropertyToID("_TerminalSeed");
        private static readonly int s_HdrTerminalSeedWrite = Shader.PropertyToID("_TerminalSeedWrite");
        private static ComputeShader s_HdrTerminalShader;
        private static int s_HdrTerminalFast, s_HdrTerminalMedium, s_HdrTerminalResolve;
        private static bool s_HdrTerminalLoadAttempted;


        private static bool CanRecordHdrTerminal(Texture source, TextureType type, BlockSize block, uint tier,
            uint mode, int mipCount, bool alphaWeight, bool batchMipPair, AstcGlesMipTailTransfer tail)
        {
            // The batch mip gate requires an Android driver whose FP16 UAV stores round toward zero.
            if (!batchMipPair || source.width != 1024 || source.height != 1024 || mipCount != 11 ||
                source.graphicsFormat != GraphicsFormat.R16G16B16A16_SFloat || type != TextureType.Default ||
                block != AstcEnumValues.Block4x4 || tier > 1u || alphaWeight ||
                (mode != k_ModeHdrRgb && mode != k_ModeHdrRgba) ||
                !IsLoadStoreSupported(GraphicsFormat.R32G32B32A32_UInt))
                return false;
            bool gles = SystemInfo.graphicsDeviceType == GraphicsDeviceType.OpenGLES3;
            if (gles && (tail == null || tail.BlockOffset(9) != 0 || tail.Buffer.count != 2))
                return false;
            if (tier == 1u && (!CanUseHdrFourTiers(block, 1u, mode) || (!gles && s_HdrFourFixedMediumKernel < 0)))
                return false;

            if (!s_HdrTerminalLoadAttempted)
            {
                s_HdrTerminalLoadAttempted = true;
                s_HdrTerminalShader = Resources.Load<ComputeShader>("AstcHdrTerminal");
                s_HdrTerminalFast = FindSupportedHdrKernel(s_HdrTerminalShader, "EncodeTerminalFast");
                s_HdrTerminalMedium = FindSupportedHdrKernel(s_HdrTerminalShader, "EncodeTerminalMedium");
                s_HdrTerminalResolve = FindSupportedHdrKernel(s_HdrTerminalShader, "ResolveTerminalMedium");
            }
            return tier == 0u ? s_HdrTerminalFast >= 0 : s_HdrTerminalMedium >= 0 && s_HdrTerminalResolve >= 0;
        }

        private static void ResetHdrTerminal()
        {
            s_HdrTerminalShader = null;
            s_HdrTerminalLoadAttempted = false;
        }

        private static void RecordHdrTerminal(CommandBuffer cmd, RenderTargetIdentifier previous,
            Texture2D destination, AstcGlesMipTailTransfer tail, uint tier, uint mode)
        {
            var shader = s_HdrTerminalShader;
            int final = s_HdrTerminalFast;
            cmd.SetComputeIntParam(shader, s_PropMode, (int)mode);
            cmd.SetComputeIntParam(shader, s_PropQuality, (int)tier);
            cmd.SetComputeIntParam(shader, s_PropIsSRGB, 0);
            cmd.SetComputeIntParam(shader, s_PropUseAlphaWeight, 0);
            if (tier == 1u)
            {
                var seed = new RenderTargetIdentifier(s_HdrTerminalSeed);
                cmd.GetTemporaryRT(s_HdrTerminalSeed, CreateBlockRTDescriptor(7, 1), FilterMode.Point);
                cmd.SetComputeTextureParam(shader, s_HdrTerminalMedium, s_PropSourceTex, previous);
                cmd.SetComputeTextureParam(shader, s_HdrTerminalMedium, s_HdrTerminalSeedWrite, seed);
                cmd.DispatchCompute(shader, s_HdrTerminalMedium, 1, 1, 1);
                final = s_HdrTerminalResolve;
                cmd.SetComputeTextureParam(shader, final, s_HdrTerminalSeed, seed);
            }
            var blocks8 = BindOutput(s_HdrTerminal8, 2);
            var blocks4 = BindOutput(s_HdrTerminal4, 1);
            RenderTargetIdentifier blocks2 = default, blocks1 = default;
            if (tail != null)
                cmd.SetComputeBufferParam(shader, final, s_HdrTerminalTail, tail.Buffer);
            else
            {
                blocks2 = BindOutput(s_HdrTerminal2, 1);
                blocks1 = BindOutput(s_HdrTerminal1, 1);
            }
            cmd.SetComputeTextureParam(shader, final, s_PropSourceTex, previous);
            cmd.DispatchCompute(shader, final, 1, 1, 1);
            CopyEncodedBlocks(cmd, blocks8, 2, 2, destination, 0, 7, 0, 0);
            CopyEncodedBlocks(cmd, blocks4, 1, 1, destination, 0, 8, 0, 0);
            if (tail == null)
            {
                CopyEncodedBlocks(cmd, blocks2, 1, 1, destination, 0, 9, 0, 0);
                CopyEncodedBlocks(cmd, blocks1, 1, 1, destination, 0, 10, 0, 0);
                cmd.ReleaseTemporaryRT(s_HdrTerminal2);
                cmd.ReleaseTemporaryRT(s_HdrTerminal1);
            }
            if (tier == 1u)
                cmd.ReleaseTemporaryRT(s_HdrTerminalSeed);
            cmd.ReleaseTemporaryRT(s_HdrTerminal8);
            cmd.ReleaseTemporaryRT(s_HdrTerminal4);

            RenderTargetIdentifier BindOutput(int id, int size)
            {
                var blocks = new RenderTargetIdentifier(id);
                cmd.GetTemporaryRT(id, CreateBlockRTDescriptor(size, size), FilterMode.Point);
                cmd.SetComputeTextureParam(shader, final, id, blocks);
                return blocks;
            }
        }
    }
}

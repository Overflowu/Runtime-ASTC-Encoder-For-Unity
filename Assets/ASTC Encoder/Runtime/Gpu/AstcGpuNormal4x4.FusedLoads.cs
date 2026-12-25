using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_NormalFusedLoadsShader;
        private static int s_NormalFusedLoadsKernel = -1;
        private static bool s_NormalFusedLoadsAttempted;

        private static void ResetNormalFusedLoads()
        {
            s_NormalFusedLoadsShader = null;
            s_NormalFusedLoadsKernel = -1;
            s_NormalFusedLoadsAttempted = false;
            ResetNormalSuffix();
        }

        private static bool TryRecordNormalFusedLoads(CommandBuffer cmd, Texture source, Texture2D destination,
            int terminalStart, AstcGlesMipTailTransfer tail, ComputeShader encoder, int encoderKernel,
            uint mode, uint qualityTier)
        {
            if (!IsVulkanOrGles3Device)
                return false;
            if (!s_NormalFusedLoadsAttempted)
            {
                s_NormalFusedLoadsAttempted = true;
                s_NormalFusedLoadsShader = Resources.Load<ComputeShader>("AstcGpuEncoder_4x4NormalFusedLoads");
                s_NormalFusedLoadsKernel = FindSupportedHdrKernel(s_NormalFusedLoadsShader, "EncodeAndDownsampleFastNormal");
            }
            if (s_NormalFusedLoadsKernel < 0)
                return false;

            var shader = s_NormalFusedLoadsShader;
            int kernel = s_NormalFusedLoadsKernel;
            var blocks = new RenderTargetIdentifier(s_PropTempBlocksRT);
            var input = new RenderTargetIdentifier(source);
            int inputId = 0;
            bool joinSuffix = terminalStart == 7 && CanRecordNormalSuffix();
            int suffixStart = joinSuffix ? 5 : terminalStart - 1;
            for (int mip = 0; mip < suffixStart; ++mip)
            {
                int side = source.width >> mip;
                int columns = side / 4;
                int nextSide = side / 2;
                int nextId = (mip & 1) == 0 ? s_PropTempMipA : s_PropTempMipB;
                var next = new RenderTargetIdentifier(nextId);
                cmd.GetTemporaryRT(nextId, CreateMipRTDescriptor(nextSide, nextSide, false), FilterMode.Point);
                cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(columns, columns), FilterMode.Point);
                cmd.SetComputeTextureParam(shader, kernel, s_PropSourceTex, input);
                cmd.SetComputeTextureParam(shader, kernel, s_PropDestTex, blocks);
                cmd.SetComputeTextureParam(shader, kernel, s_PropMipDstTex, next);
                cmd.SetComputeIntParam(shader, s_PropSrcWidth, side);
                cmd.SetComputeIntParam(shader, s_PropSrcHeight, side);
                cmd.SetComputeIntParam(shader, s_PropMipLevel, 0);
                cmd.SetComputeIntParam(shader, s_PropBlockCountX, columns);
                cmd.SetComputeIntParam(shader, s_PropBlockCountY, columns);
                int groups = (columns + 7) / 8;
                cmd.DispatchCompute(shader, kernel, groups, groups, 1);
                CopyEncodedBlocks(cmd, blocks, columns, columns, destination, 0, mip, 0, 0);
                cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
                if (inputId != 0)
                    cmd.ReleaseTemporaryRT(inputId);
                input = next;
                inputId = nextId;
            }

            if (joinSuffix)
            {
                RecordNormalSuffix(cmd, input, destination, tail);
                cmd.ReleaseTemporaryRT(inputId);
                tail.RecordUpload(cmd);
                return true;
            }

            int lastMip = terminalStart - 1;
            int lastSide = source.width >> lastMip;
            int lastColumns = lastSide / 4;
            int aligned = GetNormalAlignedKernel(encoder, encoderKernel, qualityTier, lastSide, lastSide);
            cmd.GetTemporaryRT(s_PropTempBlocksRT, CreateBlockRTDescriptor(lastColumns, lastColumns), FilterMode.Point);
            cmd.SetComputeTextureParam(encoder, aligned, s_PropSourceTex, input);
            cmd.SetComputeTextureParam(encoder, aligned, s_PropDestTex, blocks);
            SetCommonUniforms(cmd, encoder, lastSide, lastSide, 0, lastColumns, lastColumns, mode, false, false, qualityTier);
            var encodeGroups = GetEncoderDispatchSize(lastColumns, lastColumns, AstcEnumValues.Block4x4, false, qualityTier);
            cmd.DispatchCompute(encoder, aligned, encodeGroups.x, encodeGroups.y, encodeGroups.z);
            CopyEncodedBlocks(cmd, blocks, lastColumns, lastColumns, destination, 0, lastMip, 0, 0);
            cmd.ReleaseTemporaryRT(s_PropTempBlocksRT);
            RecordNormalTerminal(cmd, input, destination, tail, terminalStart);
            cmd.ReleaseTemporaryRT(inputId);
            tail.RecordUpload(cmd);
            return true;
        }
    }
}

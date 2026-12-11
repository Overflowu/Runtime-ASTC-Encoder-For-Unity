#if ASTC_GPU_ACCEPTANCE
using System;
using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static readonly int[] s_StandardChainOffsets =
            { 0, 65536, 81920, 86016, 87040, 87296, 87360, 87376, 87380, 87381, 87382 };
        private static ComputeBuffer s_StandardChainEvidence;
        private static ComputeShader s_StandardChainShader;
        private static int s_StandardChainTexture, s_StandardChainTail;

        internal static void SetStandardChainEvidence(ComputeBuffer buffer)
        {
            if (buffer != null && (s_StandardChainEvidence != null || buffer.count != 87383 || buffer.stride != 16))
                throw new ArgumentException("Capture requires an exclusive 4x4 chain of 87383 blocks.", nameof(buffer));
            s_StandardChainEvidence = buffer;
        }

        private static void RecordStandardChainTexture(CommandBuffer cmd, RenderTargetIdentifier texture,
            int mip, int columns, int rows, int inputY = 0)
        {
            if (s_StandardChainEvidence == null)
                return;
            LoadStandardChainShader();
            var shader = s_StandardChainShader;
            int kernel = s_StandardChainTexture;
            cmd.SetComputeTextureParam(shader, kernel, "_ChainTexture", texture);
            cmd.SetComputeBufferParam(shader, kernel, "_ChainOutput", s_StandardChainEvidence);
            cmd.SetComputeIntParam(shader, "_ChainColumns", columns);
            cmd.SetComputeIntParam(shader, "_ChainRows", rows);
            cmd.SetComputeIntParam(shader, "_ChainInputY", inputY);
            cmd.SetComputeIntParam(shader, "_ChainOffset", s_StandardChainOffsets[mip]);
            cmd.DispatchCompute(shader, kernel, (columns + 7) / 8, (rows + 7) / 8, 1);
        }

        private static void RecordStandardChainTail(CommandBuffer cmd, ComputeBuffer tail, int mip)
        {
            if (s_StandardChainEvidence == null)
                return;
            LoadStandardChainShader();
            var shader = s_StandardChainShader;
            int kernel = s_StandardChainTail;
            cmd.SetComputeBufferParam(shader, kernel, "_ChainTail", tail);
            cmd.SetComputeBufferParam(shader, kernel, "_ChainOutput", s_StandardChainEvidence);
            cmd.SetComputeIntParam(shader, "_ChainOffset", s_StandardChainOffsets[mip]);
            cmd.DispatchCompute(shader, kernel, 1, 1, 1);
        }

        private static void LoadStandardChainShader()
        {
            if (s_StandardChainShader != null)
                return;
            var shader = Resources.Load<ComputeShader>("AstcStandardChainEvidence");
            s_StandardChainTexture = FindSupportedHdrKernel(shader, "CaptureTexture");
            s_StandardChainTail = FindSupportedHdrKernel(shader, "CaptureTail");
            if (s_StandardChainTexture < 0 || s_StandardChainTail < 0)
                throw new InvalidOperationException("The benchmark chain capture shader is unavailable.");
            s_StandardChainShader = shader;
        }
    }
}
#endif

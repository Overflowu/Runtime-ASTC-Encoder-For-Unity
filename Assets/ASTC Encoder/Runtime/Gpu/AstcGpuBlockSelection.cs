using System;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal static partial class AstcGpuBackend
    {
        private static ComputeShader s_BlockSelection;
        private static ComputeShader s_GridCandidates;
        private static readonly ComputeShader[] s_DirectionalCandidates = new ComputeShader[2];
        private static readonly Texture2D[] s_DirectionalEndpointCodes = new Texture2D[2];
        private static readonly Texture2D[] s_SelectionScratch = new Texture2D[6];
        private static readonly int s_SelectCandidate = Shader.PropertyToID("_AstcSelectCandidate");
        private static readonly int s_SelectRefined = Shader.PropertyToID("_AstcSelectRefined");
        private static readonly int s_SelectError = Shader.PropertyToID("_AstcSelectError");

        private static bool CanSelectBlocks(GraphicsFormat sourceFormat, TextureType type, bool alphaWeight,
            BlockSize size, uint tier, int width, int height)
        {
            if (IsWebGpuDevice || tier == 0u || size == AstcEnumValues.Block4x4 || !UseLdrFour(sourceFormat, type, alphaWeight, size))
                return false;
            if (!Encoder.GetBlockSize(size, out uint bx, out uint by, out _))
                return false;
            int columns = (width + (int)bx - 1) / (int)bx;
            int rows = (height + (int)by - 1) / (int)by;
            return columns * 2 <= SystemInfo.maxTextureSize && columns * bx <= SystemInfo.maxTextureSize &&
                rows * by <= SystemInfo.maxTextureSize && IsLoadStoreSupported(GraphicsFormat.R32_UInt) &&
                SupportsDirectCopy(size, false, false);
        }

        // Only immediately submitted work uses these textures. A caller-owned command
        // buffer instead samples its own compressed destination at the requested mip.
        private static Texture2D GetSelectionScratch(BlockSize size, int columns, int rows)
        {
            int slot = BlockSizeToSlot(size);
            Encoder.GetBlockSize(size, out uint bx, out uint by, out _);
            int width = columns * (int)bx, height = rows * (int)by;
            var old = s_SelectionScratch[slot];
            if (old != null && old.width >= width && old.height >= height)
                return old;
            var texture = new Texture2D(width, height, GetAstcGraphicsFormat(size, false, false), 1,
                TextureCreationFlags.DontInitializePixels | TextureCreationFlags.DontUploadUponCreate);
            try
            {
                texture.hideFlags = HideFlags.HideAndDontSave;
                texture.Apply(false, true);
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(texture);
                throw;
            }
            s_SelectionScratch[slot] = texture;
            if (old != null) UnityEngine.Object.DestroyImmediate(old);
            return texture;
        }

        private static void ReleaseBlockSelection()
        {
            for (int i = 0; i < s_SelectionScratch.Length; i++)
            {
                if (s_SelectionScratch[i] != null) UnityEngine.Object.DestroyImmediate(s_SelectionScratch[i]);
                s_SelectionScratch[i] = null;
            }
            s_BlockSelection = null;
            s_GridCandidates = null;
            for (int i = 0; i < s_LdrFastLarge.Length; i++)
            {
                s_LdrFastLarge[i] = null;
                s_LdrFastLargeKernels[i] = -1;
                s_LdrFastLargeAttempted[i] = false;
            }
            for (int i = 0; i < s_DirectionalCandidates.Length; i++)
            {
                s_DirectionalCandidates[i] = null;
                if (s_DirectionalEndpointCodes[i] != null)
                    UnityEngine.Object.DestroyImmediate(s_DirectionalEndpointCodes[i]);
                s_DirectionalEndpointCodes[i] = null;
            }
        }

        // Each table maps a pair of source endpoint bytes to the codes and decoded
        // bytes for the differential endpoint quantizer of this footprint.
        private static Texture2D GetDirectionalEndpointCodes(int slot, uint footprint)
        {
            if (s_DirectionalEndpointCodes[slot] != null) return s_DirectionalEndpointCodes[slot];
            var data = Resources.Load<TextAsset>($"AstcDirectional{footprint}EndpointCodes");
            var bytes = data != null ? data.bytes : null;
            if (bytes == null || bytes.Length != 256 * 256 * 4)
                throw new InvalidOperationException($"Invalid ASTC {footprint}x{footprint} directional endpoint table.");
            var texture = new Texture2D(256, 256, TextureFormat.RGBA32, false, true);
            try
            {
                texture.hideFlags = HideFlags.HideAndDontSave;
                texture.LoadRawTextureData(bytes);
                texture.Apply(false, true);
                s_DirectionalEndpointCodes[slot] = texture;
                return texture;
            }
            catch
            {
                UnityEngine.Object.DestroyImmediate(texture);
                throw;
            }
        }

        private static void SelectBlocksImmediate(Texture source, int sourceMip, RenderTexture winner,
            int width, int height, BlockSize size, uint tier, uint mode, int refinement)
        {
            var decoded = GetSelectionScratch(size, winner.width, winner.height);
            using var cmd = new CommandBuffer { name = "ASTC select candidate blocks" };
            RecordBlockSelection(cmd, source, sourceMip, winner, decoded, 0, 0, 0, width, height,
                winner.width, winner.height, size, tier, mode, refinement);
            Graphics.ExecuteCommandBuffer(cmd);
        }

        private static void RecordBlockSelection(CommandBuffer cmd, RenderTargetIdentifier source, int sourceMip,
            RenderTargetIdentifier winner, Texture decoded, int destMip, int destX, int destY, int width,
            int height, int columns, int rows, BlockSize size, uint tier, uint mode, int refinement,
            AstcGpuTimestamp timestamp = null)
        {
            int slot = BlockSizeToSlot(size);
            Encoder.GetBlockSize(size, out uint bx, out uint by, out _);
            if (s_BlockSelection == null)
                s_BlockSelection = Resources.Load<ComputeShader>("AstcGpuEncoder_BlockSelection");
            if (s_BlockSelection == null) throw new InvalidOperationException("Missing ASTC block selection shader.");
            var score = s_BlockSelection;
            int initialize = score.FindKernel("InitializeWinner");
            int improve = score.FindKernel("ImproveWinner");
            var descriptor = CreateBlockRTDescriptor(columns, rows);
            cmd.GetTemporaryRT(s_SelectCandidate, descriptor, FilterMode.Point);
            if (refinement >= 0) cmd.GetTemporaryRT(s_SelectRefined, descriptor, FilterMode.Point);
            var errorDescriptor = CreateBlockRTDescriptor(columns * 2, rows);
            errorDescriptor.graphicsFormat = GraphicsFormat.R32_UInt;
            cmd.GetTemporaryRT(s_SelectError, errorDescriptor, FilterMode.Point);

            cmd.SetComputeIntParam(score, "_Width", width);
            cmd.SetComputeIntParam(score, "_Height", height);
            cmd.SetComputeIntParam(score, "_SourceMip", sourceMip);
            cmd.SetComputeIntParam(score, "_DestinationMip", destMip);
            cmd.SetComputeIntParam(score, "_DestinationX", destX);
            cmd.SetComputeIntParam(score, "_DestinationY", destY);
            cmd.SetComputeIntParam(score, "_BlockWidth", (int)bx);
            cmd.SetComputeIntParam(score, "_BlockHeight", (int)by);
            bool initialized = false;
            void Score(RenderTargetIdentifier candidate)
            {
                CopyEncodedBlocks(cmd, candidate, columns, rows, decoded, 0, destMip, destX, destY);
                int kernel = initialized ? improve : initialize;
                cmd.SetComputeTextureParam(score, kernel, "_Input", source);
                cmd.SetComputeTextureParam(score, kernel, "_Decoded", decoded);
                cmd.SetComputeTextureParam(score, kernel, "_Candidate", candidate);
                cmd.SetComputeTextureParam(score, kernel, "_Best", winner);
                cmd.SetComputeTextureParam(score, kernel, "_Error", s_SelectError);
                cmd.DispatchCompute(score, kernel, (columns + 7) / 8, (rows + 7) / 8, 1);
                initialized = true;
            }

            void EncodeGrid(string name, uint level)
            {
                if (s_GridCandidates == null)
                    s_GridCandidates = Resources.Load<ComputeShader>("AstcGpuEncoder_GridCandidates");
                if (s_GridCandidates == null) throw new InvalidOperationException("Missing ASTC grid candidate shader.");
                int k = s_GridCandidates.FindKernel(name);
                cmd.SetComputeTextureParam(s_GridCandidates, k, s_PropSourceTex, source);
                cmd.SetComputeTextureParam(s_GridCandidates, k, s_PropDestTex, s_SelectCandidate);
                SetCommonUniforms(cmd, s_GridCandidates, width, height, sourceMip, columns, rows, mode, false, false, level);
                if (!initialized)
                    timestamp?.RecordStart(cmd);
                cmd.DispatchCompute(s_GridCandidates, k, (columns + 7) / 8, (rows + 7) / 8, 1);
                Score(s_SelectCandidate);
            }

            bool usedSmallGrid = false;
            bool usedDirectional = false;
            for (uint level = 0; level <= tier; level++)
            {
                if (!AstcStripConfig.IsQualityTierEnabled(level)) continue;
                // Budgeted tiers: Medium adds only the cheap structured candidates below.
                // Thorough adds one generic search, using the Medium kernel because the
                // two-partition Full search costs several times more on mobile GPUs.
                uint searchLevel = level == 2u && AstcStripConfig.IsQualityTierEnabled(1u) ? 1u : level;
                bool runSearch = level != 1u;
                if (runSearch)
                {
                    // CanSelectBlocks already requires the linear LDR input accepted by UseLdrFour.
                    if (!TryGetEncoderShader(slot, false, searchLevel, out var encoder, out int kernel, useLdrFour: true))
                        throw new InvalidOperationException($"Missing ASTC {size} encoder at tier {searchLevel}.");
                    cmd.SetComputeTextureParam(encoder, kernel, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(encoder, kernel, s_PropDestTex, s_SelectCandidate);
                    SetCommonUniforms(cmd, encoder, width, height, sourceMip, columns, rows, mode, false, false, searchLevel);
                    var groups = GetEncoderDispatchSize(columns, rows, size, false, searchLevel);
                    if (!initialized)
                        timestamp?.RecordStart(cmd);
                    cmd.DispatchCompute(encoder, kernel, groups.x, groups.y, groups.z);
                    if (level == 2u && refinement >= 0)
                    {
                        RecordRefineBlocks(cmd, refinement, source, s_SelectCandidate, s_SelectRefined, width, height,
                            sourceMip, columns, rows, mode);
                        Score(s_SelectRefined);
                    }
                    else
                        Score(s_SelectCandidate);
                }

                if (!usedSmallGrid)
                {
                    EncodeGrid("EncodeSmallGrid" + bx, level);
                    usedSmallGrid = true;
                }
                if (size == AstcEnumValues.Block8x8)
                    EncodeGrid("EncodeBinaryGrid8", level);
                // The directional fit depends on the input texels and footprint.
                // Higher tiers inherit its winner and only need to evaluate it once.
                if (!usedDirectional && level > 0 && (bx == 5 || bx == 6))
                {
                    int directionalSlot = (int)bx - 5;
                    var shader = s_DirectionalCandidates[directionalSlot];
                    if (shader == null)
                    {
                        shader = Resources.Load<ComputeShader>($"AstcGpuEncoder_Directional{bx}");
                        if (shader == null) throw new InvalidOperationException($"Missing ASTC {bx}x{bx} directional candidate.");
                        s_DirectionalCandidates[directionalSlot] = shader;
                    }
                    int fit = shader.FindKernel("EncodeDirectional");
                    cmd.SetComputeTextureParam(shader, fit, s_PropSourceTex, source);
                    cmd.SetComputeTextureParam(shader, fit, s_PropDestTex, s_SelectCandidate);
                    cmd.SetComputeTextureParam(shader, fit, "_IncumbentBlocks", winner);
                    cmd.SetComputeTextureParam(shader, fit, "_DeltaEndpointCodes", GetDirectionalEndpointCodes(directionalSlot, bx));
                    SetCommonUniforms(cmd, shader, width, height, sourceMip, columns, rows, mode, false, false, level);
                    cmd.DispatchCompute(shader, fit, (columns + 7) / 8, (rows + 7) / 8, 1);
                    Score(s_SelectCandidate);
                    usedDirectional = true;
                }
            }

            cmd.ReleaseTemporaryRT(s_SelectCandidate);
            cmd.ReleaseTemporaryRT(s_SelectError);
            if (refinement >= 0) cmd.ReleaseTemporaryRT(s_SelectRefined);
        }

    }
}

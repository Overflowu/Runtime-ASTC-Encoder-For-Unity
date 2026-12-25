using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using UnityEngine;
using UnityEngine.Experimental.Rendering;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    internal sealed class AstcGlesMipTailTransfer : IDisposable
    {
        private const string Library = "astc-gles-mip-tail";
        private const int BlockBytes = 16;
        private static readonly List<AstcGlesMipTailTransfer> s_Pending = new List<AstcGlesMipTailTransfer>();
        private static IntPtr s_CopyCallback;
        private static IntPtr s_PollCallback;
        private static bool s_Unavailable;

        private readonly Texture2D m_Destination;
        private readonly ComputeBuffer m_Buffer;
        private readonly uint m_Id;
        private readonly int[] m_Offsets;
        private readonly int[] m_EdgeCounts;
        private readonly int[] m_FullCols;
        private readonly int[] m_FullRows;
        private readonly bool[] m_HasRight;
        private readonly bool[] m_HasBottom;
        private readonly bool[] m_HasCorner;
        private bool m_Retained;

        [DllImport(Library)] [return: MarshalAs(UnmanagedType.I1)]
        private static extern bool AstcGlesMipTailCallbacks(out IntPtr copy, out IntPtr poll);

        [DllImport(Library)]
        private static extern uint AstcGlesMipTailCreateGeneral(uint texture, uint buffer, uint format,
            int blockWidth, int blockHeight, int texWidth, int texHeight, int mipCount);

        [DllImport(Library)] private static extern int AstcGlesMipTailStatus(uint id);
        [DllImport(Library)] private static extern int AstcGlesMipTailSubmissionStatus(uint id);
        [DllImport(Library)] private static extern void AstcGlesMipTailRelease(uint id);

        internal static bool IsAvailable
        {
            get
            {
                if (s_Unavailable || Application.platform != RuntimePlatform.Android || IntPtr.Size != 8 ||
                    SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3)
                    return false;
                try { return AstcGlesMipTailCallbacks(out s_CopyCallback, out s_PollCallback); }
                catch (DllNotFoundException) { s_Unavailable = true; }
                catch (EntryPointNotFoundException) { s_Unavailable = true; }
                return false;
            }
        }

        internal static bool TryGetGlAstcFormat(BlockSize blockSize, bool srgb, out uint glFormat)
        {
            glFormat = 0;
            if (!Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _))
                return false;
            uint linear = (bx, by) switch
            {
                (4u, 4u) => 0x93B0u,
                (5u, 4u) => 0x93B1u,
                (5u, 5u) => 0x93B2u,
                (6u, 5u) => 0x93B3u,
                (6u, 6u) => 0x93B4u,
                (8u, 5u) => 0x93B5u,
                (8u, 6u) => 0x93B6u,
                (8u, 8u) => 0x93B7u,
                (10u, 5u) => 0x93B8u,
                (10u, 6u) => 0x93B9u,
                (10u, 8u) => 0x93BAu,
                (10u, 10u) => 0x93BBu,
                (12u, 10u) => 0x93BCu,
                (12u, 12u) => 0x93BDu,
                _ => 0u
            };
            if (linear == 0u)
                return false;
            glFormat = srgb ? linear + 0x20u : linear;
            return true;
        }

        internal static bool NeedsTransfer(int width, int height, int mipCount, BlockSize blockSize, GraphicsFormat format)
        {
            if (width <= 0 || height <= 0 || mipCount <= 0 || !IsAvailable ||
                !Encoder.GetBlockSize(blockSize, out uint bx, out uint by, out _) ||
                !TryGetGlAstcFormat(blockSize, GraphicsFormatUtility.IsSRGBFormat(format), out _))
                return false;

            for (int mip = 0; mip < mipCount; mip++)
            {
                int mipW = Math.Max(1, width >> mip);
                int mipH = Math.Max(1, height >> mip);
                if (mipW % (int)bx != 0 || mipH % (int)by != 0)
                    return true;
            }
            return false;
        }

        internal AstcGlesMipTailTransfer(Texture2D destination, BlockSize blockSize)
        {
            m_Destination = destination;
            if (!Encoder.GetBlockSize(blockSize, out uint ubx, out uint uby, out _))
                throw new ArgumentException($"Unsupported ASTC block size: {blockSize}", nameof(blockSize));
            if (!TryGetGlAstcFormat(blockSize, GraphicsFormatUtility.IsSRGBFormat(destination.graphicsFormat), out uint glFormat))
                throw new NotSupportedException($"Unsupported GLES ASTC format: {destination.graphicsFormat}");

            int bx = (int)ubx, by = (int)uby;
            int mipCount = destination.mipmapCount;
            m_Offsets = new int[mipCount];
            m_EdgeCounts = new int[mipCount];
            m_FullCols = new int[mipCount];
            m_FullRows = new int[mipCount];
            m_HasRight = new bool[mipCount];
            m_HasBottom = new bool[mipCount];
            m_HasCorner = new bool[mipCount];

            int totalEdgeBlocks = 0;
            for (int mip = 0; mip < mipCount; mip++)
            {
                int mipW = Math.Max(1, destination.width >> mip);
                int mipH = Math.Max(1, destination.height >> mip);
                int fullCols = mipW / bx;
                int fullRows = mipH / by;
                int remW = mipW - fullCols * bx;
                int remH = mipH - fullRows * by;
                m_FullCols[mip] = fullCols;
                m_FullRows[mip] = fullRows;
                if (remW == 0 && remH == 0)
                    continue;

                bool hasRight = remW > 0 && fullRows > 0;
                bool hasBottom = remH > 0 && fullCols > 0;
                bool hasCorner = remW > 0 && remH > 0;
                int count = (hasRight ? fullRows : 0) + (hasBottom ? fullCols : 0) + (hasCorner ? 1 : 0);
                m_HasRight[mip] = hasRight;
                m_HasBottom[mip] = hasBottom;
                m_HasCorner[mip] = hasCorner;
                m_Offsets[mip] = totalEdgeBlocks;
                m_EdgeCounts[mip] = count;
                totalEdgeBlocks += count;
            }

            if (totalEdgeBlocks <= 0)
                throw new InvalidOperationException("GLES ASTC edge transfer created with zero unaligned blocks.");

            m_Buffer = new ComputeBuffer(totalEdgeBlocks, BlockBytes, ComputeBufferType.Structured);
            try
            {
                uint texture = checked((uint)destination.GetNativeTexturePtr().ToInt64());
                uint buffer = checked((uint)m_Buffer.GetNativeBufferPtr().ToInt64());
                m_Id = AstcGlesMipTailCreateGeneral(texture, buffer, glFormat, bx, by,
                    destination.width, destination.height, mipCount);
                if (m_Id == 0)
                    throw new InvalidOperationException("GLES ASTC tail upload allocation failed.");
            }
            catch
            {
                m_Buffer.Dispose();
                throw;
            }
        }

        internal bool IncludesMip(int mip) => (uint)mip < (uint)m_EdgeCounts.Length && m_EdgeCounts[mip] > 0;
        internal int BlockOffset(int mip) => m_Offsets[mip];
        internal int EdgeCount(int mip) => m_EdgeCounts[mip];
        internal int FullCols(int mip) => m_FullCols[mip];
        internal int FullRows(int mip) => m_FullRows[mip];
        internal bool HasRight(int mip) => m_HasRight[mip];
        internal bool HasBottom(int mip) => m_HasBottom[mip];
        internal bool HasCorner(int mip) => m_HasCorner[mip];
        internal ComputeBuffer Buffer => m_Buffer;

        internal void RecordUpload(CommandBuffer cmd) =>
            cmd.IssuePluginEventAndData(s_CopyCallback, 0, new IntPtr(m_Id));

        internal void VerifySubmitted()
        {
            int status = AstcGlesMipTailSubmissionStatus(m_Id);
            if (status != 1)
                throw new InvalidOperationException($"GLES ASTC tail upload submission reported status {status}.");
        }

        // Call only when the recording was discarded before submission.
        internal void CancelUnsubmitted()
        {
            if (m_Retained)
                return;
            m_Retained = true;
            Release();
        }

        // The caller has submitted the command buffer. Keep its resources through the native fence.
        public void Dispose()
        {
            if (m_Retained)
                return;
            m_Retained = true;
            if (s_Pending.Count == 0)
                Application.onBeforeRender += Poll;
            s_Pending.Add(this);
        }

        private static void Poll()
        {
            for (int i = s_Pending.Count - 1; i >= 0; --i)
            {
                var transfer = s_Pending[i];
                int status = AstcGlesMipTailStatus(transfer.m_Id);
                if (status == 0)
                    continue;
                s_Pending.RemoveAt(i);
                transfer.Release();
                if (status < 0)
                    Debug.LogError($"GLES ASTC tail upload failed with status {status}.");
            }
            if (s_Pending.Count != 0)
                GL.IssuePluginEvent(s_PollCallback, 0);
            else
                Application.onBeforeRender -= Poll;
        }

        private void Release()
        {
            AstcGlesMipTailRelease(m_Id);
            m_Buffer.Dispose();
            GC.KeepAlive(m_Destination);
        }
    }
}
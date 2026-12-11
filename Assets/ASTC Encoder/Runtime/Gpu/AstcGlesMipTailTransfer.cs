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
        private readonly int m_FirstMip;
        private bool m_Retained;

        [DllImport(Library)] [return: MarshalAs(UnmanagedType.I1)]
        private static extern bool AstcGlesMipTailCallbacks(out IntPtr copy, out IntPtr poll);

        [DllImport(Library)]
        private static extern uint AstcGlesMipTailCreate(uint texture, uint buffer, uint format, int mip, int size, int count);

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

        internal AstcGlesMipTailTransfer(Texture2D destination, int firstMip)
        {
            m_Destination = destination;
            m_FirstMip = firstMip;
            int count = destination.mipmapCount - firstMip;
            m_Buffer = new ComputeBuffer(count, BlockBytes, ComputeBufferType.Structured);
            try
            {
                uint texture = checked((uint)destination.GetNativeTexturePtr().ToInt64());
                uint buffer = checked((uint)m_Buffer.GetNativeBufferPtr().ToInt64());
                uint format = GraphicsFormatUtility.IsSRGBFormat(destination.graphicsFormat) ? 0x93D0u : 0x93B0u;
                m_Id = AstcGlesMipTailCreate(texture, buffer, format, firstMip, Math.Max(1, destination.width >> firstMip), count);
                if (m_Id == 0)
                    throw new InvalidOperationException("GLES ASTC tail upload allocation failed.");
            }
            catch
            {
                m_Buffer.Dispose();
                throw;
            }
        }

        internal bool IncludesMip(int mip) => mip >= m_FirstMip;
        internal int BlockOffset(int mip) => mip - m_FirstMip;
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

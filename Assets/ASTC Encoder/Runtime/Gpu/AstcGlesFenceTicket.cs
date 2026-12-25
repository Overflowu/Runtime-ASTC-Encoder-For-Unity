using System;
using System.Runtime.InteropServices;
using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Runtime
{
    // The owner keeps any referenced GPU resources alive until Passed is true.
    internal sealed class AstcGlesFenceTicket : IDisposable
    {
        private const string Library = "astc-gles-mip-tail";
        private static IntPtr s_Insert;
        private static IntPtr s_Poll;
        private static bool s_PluginUnavailable;
        private uint m_Id;

        [DllImport(Library)] [return: MarshalAs(UnmanagedType.I1)]
        private static extern bool AstcGlesFenceCallbacks(out IntPtr insert, out IntPtr poll);

        [DllImport(Library)] private static extern uint AstcGlesFenceCreate();
        [DllImport(Library)] private static extern int AstcGlesFenceStatus(uint id);
        [DllImport(Library)] private static extern void AstcGlesFenceRelease(uint id);

        private AstcGlesFenceTicket(uint id) => m_Id = id;

        internal static AstcGlesFenceTicket TryCreate()
        {
            if (s_PluginUnavailable || Application.platform != RuntimePlatform.Android || IntPtr.Size != 8 ||
                SystemInfo.graphicsDeviceType != GraphicsDeviceType.OpenGLES3)
                return null;

            try
            {
                if (s_Insert == IntPtr.Zero && !AstcGlesFenceCallbacks(out s_Insert, out s_Poll))
                    return null;
                uint id = AstcGlesFenceCreate();
                return id != 0 ? new AstcGlesFenceTicket(id) : null;
            }
            catch (DllNotFoundException) { s_PluginUnavailable = true; }
            catch (EntryPointNotFoundException) { s_PluginUnavailable = true; }
            return null;
        }

        private int Status => m_Id != 0 ? AstcGlesFenceStatus(m_Id) : -1;
        internal bool Passed => Status == 1;
        internal bool Failed => Status < 0;

        // Record after the last use on the graphics queue. A repeated event for this ticket is ignored.
        internal void Record(CommandBuffer command)
        {
            if (m_Id == 0)
                throw new ObjectDisposedException(nameof(AstcGlesFenceTicket));
            if (command == null)
                throw new ArgumentNullException(nameof(command));
            command.IssuePluginEventAndData(s_Insert, 0, new IntPtr(m_Id));
        }

        internal static void Pump()
        {
            if (!s_PluginUnavailable && s_Poll != IntPtr.Zero)
                GL.IssuePluginEvent(s_Poll, 0);
        }

        public void Dispose()
        {
            if (m_Id == 0)
                return;
            AstcGlesFenceRelease(m_Id);
            m_Id = 0;
        }
    }
}

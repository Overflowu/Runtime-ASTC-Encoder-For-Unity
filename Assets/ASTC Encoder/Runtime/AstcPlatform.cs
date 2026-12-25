using System.Runtime.InteropServices;
using UnityEngine;

namespace Aperture.Astcenc.Runtime
{
    /// <summary>
    /// Cross-engine runtime platform helper that isolates OpenHarmony references behind
    /// <c>UNITY_OPENHARMONY</c> / <c>TUANJIE_1_0_OR_NEWER</c> so international Unity compiles cleanly.
    /// </summary>
    internal static class AstcPlatform
    {
        internal static bool IsMobileVulkanOrGlesPlatform
        {
            get
            {
                RuntimePlatform platform = Application.platform;
                if (platform == RuntimePlatform.Android)
                    return true;
#if UNITY_OPENHARMONY || TUANJIE_1_0_OR_NEWER
                if (platform == RuntimePlatform.OpenHarmony)
                    return true;
#endif
                return false;
            }
        }

        internal static bool IsOpenHarmonyPlatform
        {
            get
            {
#if UNITY_OPENHARMONY || TUANJIE_1_0_OR_NEWER
                return Application.platform == RuntimePlatform.OpenHarmony;
#else
                return false;
#endif
            }
        }

        internal static string ResolveOpenHarmonyLibraryName(Architecture architecture)
        {
            if (architecture == Architecture.Arm64)
                return "libastcenc-neon-shared";
            if (architecture == Architecture.X64)
                return "libastcenc-sse4.1-shared";
            return "libastcenc-none-shared";
        }
    }
}

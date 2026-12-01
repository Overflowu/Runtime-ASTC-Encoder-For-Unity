using System;

namespace Aperture.Astcenc.Runtime
{
    public enum CompressQuality
    {
#if ASTC_STRIP_FAST
        [Obsolete("CompressQuality.Fastest is disabled by ASTC_STRIP_FAST.", error: true)]
#endif
        Fastest = 0,
#if ASTC_STRIP_FAST
        [Obsolete("CompressQuality.Fast is disabled by ASTC_STRIP_FAST.", error: true)]
#endif
        Fast = 1,
#if ASTC_STRIP_MED
        [Obsolete("CompressQuality.Medium is disabled by ASTC_STRIP_MED.", error: true)]
#endif
        Medium = 2,
#if ASTC_STRIP_FULL
        [Obsolete("CompressQuality.Thorough is disabled by ASTC_STRIP_FULL.", error: true)]
#endif
        Thorough = 3,
#if ASTC_STRIP_FULL
        [Obsolete("CompressQuality.VeryThorough is disabled by ASTC_STRIP_FULL.", error: true)]
#endif
        VeryThorough = 4,
#if ASTC_STRIP_FULL
        [Obsolete("CompressQuality.Exhaustive is disabled by ASTC_STRIP_FULL.", error: true)]
#endif
        Exhaustive = 5,
    }
}
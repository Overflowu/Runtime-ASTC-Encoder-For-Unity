using System;

namespace Aperture.Astcenc.Runtime
{
    public enum BlockSize
    {
        ASTC_None = 0,
        // 2D block sizes
#if ASTC_STRIP_4X4
        [Obsolete("BlockSize.ASTC_4x4 is disabled by ASTC_STRIP_4X4.", error: true)]
#endif
        ASTC_4x4 = 1,
        //ASTC_5x4,
#if ASTC_STRIP_5X5
        [Obsolete("BlockSize.ASTC_5x5 is disabled by ASTC_STRIP_5X5.", error: true)]
#endif
        ASTC_5x5 = 2,
        //ASTC_6x5,
#if ASTC_STRIP_6X6
        [Obsolete("BlockSize.ASTC_6x6 is disabled by ASTC_STRIP_6X6.", error: true)]
#endif
        ASTC_6x6 = 3,
        //ASTC_8x5,
        //ASTC_8x6,
        //ASTC_10x5,
        //ASTC_10x6,
#if ASTC_STRIP_8X8
        [Obsolete("BlockSize.ASTC_8x8 is disabled by ASTC_STRIP_8X8.", error: true)]
#endif
        ASTC_8x8 = 4,
        //ASTC_10x8,
#if ASTC_STRIP_10X10
        [Obsolete("BlockSize.ASTC_10x10 is disabled by ASTC_STRIP_10X10.", error: true)]
#endif
        ASTC_10x10 = 5,
        //ASTC_12x10,
#if ASTC_STRIP_12X12
        [Obsolete("BlockSize.ASTC_12x12 is disabled by ASTC_STRIP_12X12.", error: true)]
#endif
        ASTC_12x12 = 6,
        // 3D block sizes
        //ASTC_3x3x3,
        //ASTC_4x3x3,
        //ASTC_4x4x3,
        //ASTC_5x4x4,
        //ASTC_5x5x4,
        //ASTC_5x5x5,
        //ASTC_6x5x5,
        //ASTC_6x6x5,
        //ASTC_6x6x6,
    }
}

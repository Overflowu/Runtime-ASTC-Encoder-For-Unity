using UnityEngine;

namespace Aperture.Astcenc.Runtime
{
    /// <summary>
    /// Internal raw enum constants so runtime internals can reference all enum values cleanly
    /// without triggering CS0619 when any <c>ASTC_STRIP_*</c> define marks a public enum member obsolete.
    /// </summary>
    internal static class AstcEnumValues
    {
        internal const BlockSize Block4x4 = (BlockSize)1;
        internal const BlockSize Block5x5 = (BlockSize)2;
        internal const BlockSize Block6x6 = (BlockSize)3;
        internal const BlockSize Block8x8 = (BlockSize)4;
        internal const BlockSize Block10x10 = (BlockSize)5;
        internal const BlockSize Block12x12 = (BlockSize)6;

        internal const CompressQuality QualityFastest = (CompressQuality)0;
        internal const CompressQuality QualityFast = (CompressQuality)1;
        internal const CompressQuality QualityMedium = (CompressQuality)2;
        internal const CompressQuality QualityThorough = (CompressQuality)3;
        internal const CompressQuality QualityVeryThorough = (CompressQuality)4;
        internal const CompressQuality QualityExhaustive = (CompressQuality)5;

        // Default parameter fallbacks: pick the first non-stripped value so public API signatures
        // always compile cleanly under any combination of ASTC_STRIP_* defines.
#if !ASTC_STRIP_6X6
        internal const BlockSize DefaultBlockSize = Block6x6;
#elif !ASTC_STRIP_4X4
        internal const BlockSize DefaultBlockSize = Block4x4;
#elif !ASTC_STRIP_5X5
        internal const BlockSize DefaultBlockSize = Block5x5;
#elif !ASTC_STRIP_8X8
        internal const BlockSize DefaultBlockSize = Block8x8;
#elif !ASTC_STRIP_10X10
        internal const BlockSize DefaultBlockSize = Block10x10;
#elif !ASTC_STRIP_12X12
        internal const BlockSize DefaultBlockSize = Block12x12;
#else
        internal const BlockSize DefaultBlockSize = BlockSize.ASTC_None;
#endif

#if !ASTC_STRIP_FAST
        internal const CompressQuality DefaultFastQuality = QualityFast;
#elif !ASTC_STRIP_MED
        internal const CompressQuality DefaultFastQuality = QualityMedium;
#elif !ASTC_STRIP_FULL
        internal const CompressQuality DefaultFastQuality = QualityThorough;
#else
        internal const CompressQuality DefaultFastQuality = QualityFast;
#endif

#if !ASTC_STRIP_MED
        internal const CompressQuality DefaultMediumQuality = QualityMedium;
#elif !ASTC_STRIP_FAST
        internal const CompressQuality DefaultMediumQuality = QualityFast;
#elif !ASTC_STRIP_FULL
        internal const CompressQuality DefaultMediumQuality = QualityThorough;
#else
        internal const CompressQuality DefaultMediumQuality = QualityMedium;
#endif
    }

    /// <summary>
    /// Unified CPU + GPU feature stripping configuration driven by Scripting Define Symbols
    /// (<c>ASTC_STRIP_4X4</c>.. <c>ASTC_STRIP_12X12</c>, <c>ASTC_STRIP_HDR</c>,
    /// <c>ASTC_STRIP_FAST</c>, <c>ASTC_STRIP_MED</c>, <c>ASTC_STRIP_FULL</c>).
    /// The same defines control C# compile-time enum checks, runtime CPU/GPU validation,
    /// and build-time ComputeShader variant stripping.
    /// </summary>
    public static class AstcStripConfig
    {
        public const string DefineStrip4x4 = "ASTC_STRIP_4X4";
        public const string DefineStrip5x5 = "ASTC_STRIP_5X5";
        public const string DefineStrip6x6 = "ASTC_STRIP_6X6";
        public const string DefineStrip8x8 = "ASTC_STRIP_8X8";
        public const string DefineStrip10x10 = "ASTC_STRIP_10X10";
        public const string DefineStrip12x12 = "ASTC_STRIP_12X12";
        public const string DefineStripHdr = "ASTC_STRIP_HDR";
        public const string DefineStripFast = "ASTC_STRIP_FAST";
        public const string DefineStripMed = "ASTC_STRIP_MED";
        public const string DefineStripFull = "ASTC_STRIP_FULL";

#if ASTC_STRIP_HDR
        public const bool IsHdrEnabled = false;
#else
        public const bool IsHdrEnabled = true;
#endif

#if ASTC_STRIP_FAST
        public const bool IsFastQualityEnabled = false;
#else
        public const bool IsFastQualityEnabled = true;
#endif

#if ASTC_STRIP_MED
        public const bool IsMediumQualityEnabled = false;
#else
        public const bool IsMediumQualityEnabled = true;
#endif

#if ASTC_STRIP_FULL
        public const bool IsFullQualityEnabled = false;
#else
        public const bool IsFullQualityEnabled = true;
#endif

        public static bool IsBlockSizeEnabled(BlockSize blockSize)
        {
            switch (blockSize)
            {
#if !ASTC_STRIP_4X4
                case AstcEnumValues.Block4x4: return true;
#endif
#if !ASTC_STRIP_5X5
                case AstcEnumValues.Block5x5: return true;
#endif
#if !ASTC_STRIP_6X6
                case AstcEnumValues.Block6x6: return true;
#endif
#if !ASTC_STRIP_8X8
                case AstcEnumValues.Block8x8: return true;
#endif
#if !ASTC_STRIP_10X10
                case AstcEnumValues.Block10x10: return true;
#endif
#if !ASTC_STRIP_12X12
                case AstcEnumValues.Block12x12: return true;
#endif
                default: return false;
            }
        }

        public static bool IsQualityEnabled(CompressQuality quality)
        {
            switch (quality)
            {
                case AstcEnumValues.QualityFastest:
                case AstcEnumValues.QualityFast:
                    return IsFastQualityEnabled;
                case AstcEnumValues.QualityMedium:
                    return IsMediumQualityEnabled;
                case AstcEnumValues.QualityThorough:
                case AstcEnumValues.QualityVeryThorough:
                case AstcEnumValues.QualityExhaustive:
                    return IsFullQualityEnabled;
                default:
                    return false;
            }
        }

        public static bool IsQualityTierEnabled(uint tier)
        {
            return tier == 0u ? IsFastQualityEnabled
                 : tier == 1u ? IsMediumQualityEnabled
                 : IsFullQualityEnabled;
        }

        internal static string GetStripDefineForBlockSize(BlockSize blockSize)
        {
            return blockSize switch
            {
                AstcEnumValues.Block4x4 => DefineStrip4x4,
                AstcEnumValues.Block5x5 => DefineStrip5x5,
                AstcEnumValues.Block6x6 => DefineStrip6x6,
                AstcEnumValues.Block8x8 => DefineStrip8x8,
                AstcEnumValues.Block10x10 => DefineStrip10x10,
                AstcEnumValues.Block12x12 => DefineStrip12x12,
                _ => null,
            };
        }

        internal static string GetStripDefineForQuality(CompressQuality quality)
        {
            return quality switch
            {
                AstcEnumValues.QualityFastest => DefineStripFast,
                AstcEnumValues.QualityFast => DefineStripFast,
                AstcEnumValues.QualityMedium => DefineStripMed,
                AstcEnumValues.QualityThorough => DefineStripFull,
                AstcEnumValues.QualityVeryThorough => DefineStripFull,
                AstcEnumValues.QualityExhaustive => DefineStripFull,
                _ => null,
            };
        }

        internal static bool ValidateEncodingArgs(BlockSize blockSize, CompressQuality quality, bool isHdr, out string error)
        {
            if (!IsBlockSizeEnabled(blockSize))
            {
                string def = GetStripDefineForBlockSize(blockSize);
                error = def != null
                    ? $"ASTC block size '{blockSize}' is disabled by Scripting Define Symbol '{def}'."
                    : $"Unsupported ASTC block size: '{blockSize}'.";
                return false;
            }

            if (!IsQualityEnabled(quality))
            {
                string def = GetStripDefineForQuality(quality);
                error = def != null
                    ? $"ASTC quality '{quality}' is disabled by Scripting Define Symbol '{def}'."
                    : $"Unsupported ASTC quality: '{quality}'.";
                return false;
            }

            if (isHdr && !IsHdrEnabled)
            {
                error = $"ASTC HDR encoding is disabled by Scripting Define Symbol '{DefineStripHdr}'.";
                return false;
            }

            error = null;
            return true;
        }

        internal static bool ValidateEncodingArgsWithLog(BlockSize blockSize, CompressQuality quality, bool isHdr)
        {
            if (!ValidateEncodingArgs(blockSize, quality, isHdr, out string error))
            {
                Debug.LogError(error);
                return false;
            }
            return true;
        }
    }
}

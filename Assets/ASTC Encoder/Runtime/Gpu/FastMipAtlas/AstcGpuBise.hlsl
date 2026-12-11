#ifndef ASTC_GPU_BISE_HLSL
#define ASTC_GPU_BISE_HLSL

// Pure-ALU ASTC Bounded Integer Sequence Encoding (BISE), Quantization/Unquantization,
// and 128-bit physical block assembly.
// Zero large static const tables to guarantee mobile GPU (Android Vulkan/GLES3.1 & iOS Metal) compatibility.

#define ASTC_QUANT_2   0u
#define ASTC_QUANT_3   1u
#define ASTC_QUANT_4   2u
#define ASTC_QUANT_5   3u
#define ASTC_QUANT_6   4u
#define ASTC_QUANT_8   5u
#define ASTC_QUANT_10  6u
#define ASTC_QUANT_12  7u
#define ASTC_QUANT_16  8u
#define ASTC_QUANT_20  9u
#define ASTC_QUANT_24  10u
#define ASTC_QUANT_32  11u
#define ASTC_QUANT_40  12u
#define ASTC_QUANT_48  13u
#define ASTC_QUANT_64  14u
#define ASTC_QUANT_80  15u
#define ASTC_QUANT_96  16u
#define ASTC_QUANT_128 17u
#define ASTC_QUANT_160 18u
#define ASTC_QUANT_192 19u
#define ASTC_QUANT_256 20u

// Color Endpoint Modes (CEM)
#define ASTC_CEM_LDR_LUM_ALPHA_DIRECT  4u  // 4 endpoint values (used for GGGR Normal Maps)
#define ASTC_CEM_LDR_RGB_DIRECT        8u  // 6 endpoint values
#define ASTC_CEM_HDR_RGB_DIRECT        11u // 6 endpoint values (HDR RGB, A = 1.0)
#define ASTC_CEM_LDR_RGBA_DIRECT       12u // 8 endpoint values
#define ASTC_CEM_HDR_RGB_LDR_ALPHA     14u // 8 endpoint values (HDR RGB + LDR A)
#define ASTC_CEM_HDR_RGBA_DIRECT       15u // 8 endpoint values (HDR RGB + HDR A)

// Compact 21-entry packed LUT: rangeVal (bits 0..8) | bits (9..12) | trits (13) | quints (14)
static const uint kAstcQuantTable[21] =
{
      2u | (1u << 9u),
      3u | (0u << 9u) | (1u << 13u),
      4u | (2u << 9u),
      5u | (0u << 9u) | (1u << 14u),
      6u | (1u << 9u) | (1u << 13u),
      8u | (3u << 9u),
     10u | (1u << 9u) | (1u << 14u),
     12u | (2u << 9u) | (1u << 13u),
     16u | (4u << 9u),
     20u | (2u << 9u) | (1u << 14u),
     24u | (3u << 9u) | (1u << 13u),
     32u | (5u << 9u),
     40u | (3u << 9u) | (1u << 14u),
     48u | (4u << 9u) | (1u << 13u),
     64u | (6u << 9u),
     80u | (4u << 9u) | (1u << 14u),
     96u | (5u << 9u) | (1u << 13u),
    128u | (7u << 9u),
    160u | (5u << 9u) | (1u << 14u),
    192u | (6u << 9u) | (1u << 13u),
    256u | (8u << 9u)
};

// Returns (range, bits, trits, quints) for a quantization mode 0..20.
void AstcGetQuantParams(uint q, out uint rangeVal, out uint bits, out uint trits, out uint quints)
{
    uint packed = kAstcQuantTable[min(q, 20u)];
    rangeVal = packed & 0x1FFu;
    bits     = (packed >> 9u) & 0xFu;
    trits    = (packed >> 13u) & 1u;
    quints   = (packed >> 14u) & 1u;
}

uint AstcGetBiseBitCount(uint count, uint q)
{
    uint rangeVal, b, t, qu;
    AstcGetQuantParams(q, rangeVal, b, t, qu);
    uint total = count * b;
    if (t != 0u)
    {
        total += (count * 8u + 4u) / 5u;
    }
    else if (qu != 0u)
    {
        total += (count * 7u + 2u) / 3u;
    }
    return total;
}

// Pure-ALU BISE 5-trit packer -> 8-bit integer (exact match to Khronos ASTC spec).
uint AstcPack5Trits(uint t0, uint t1, uint t2, uint t3, uint t4)
{
    uint C;
    if (t2 == 2u)
    {
        C = (t1 == 2u) ? ((3u << 2u) | t0) : ((t1 << 4u) | (t0 << 2u) | 3u);
    }
    else
    {
        C = (t2 << 4u) | (t1 << 2u) | t0;
    }

    uint res;
    if (t4 == 2u)
    {
        res = (t3 == 2u)
            ? (((C >> 2u) << 5u) | (7u << 2u) | (C & 3u))
            : ((t3 << 7u) | (3u << 5u) | C);
    }
    else
    {
        res = (t4 << 7u) | (t3 << 5u) | C;
    }
    return res;
}

// Pure-ALU BISE 3-quint packer -> 7-bit integer (exact match to Khronos ASTC spec).
uint AstcPack3Quints(uint q0, uint q1, uint q2)
{
    uint res;
    if (q2 == 4u)
    {
        if (q1 == 4u)
        {
            res = (q0 == 4u) ? 7u : ((1u << 5u) | (q0 << 3u) | 7u);
        }
        else if (q0 == 4u)
        {
            res = (1u << 5u) | (q1 << 3u) | 6u;
        }
        else
        {
            res = ((3u - (q0 >> 1u)) << 5u) | (q1 << 3u) | 6u | (q0 & 1u);
        }
    }
    else if (q1 == 4u)
    {
        res = (q0 == 4u) ? ((q2 << 3u) | 6u) : ((q2 << 5u) | (q0 << 3u) | 5u);
    }
    else
    {
        res = (q2 << 5u) | (q1 << 3u) | q0;
    }
    return res;
}

// Maps a monotonically ordered quantized level k in [0, range-1] to the ASTC BISE code.
// Uses exact reciprocal multiplies for /3 and /5 (valid for all k < 256) to avoid GPU integer div/mod.
uint AstcLinearToCode(uint k, uint q)
{
    uint rangeVal, b, t, qu;
    AstcGetQuantParams(q, rangeVal, b, t, qu);
    uint res = k;
    if (!((t == 0u && qu == 0u) || b == 0u))
    {
        uint halfR = rangeVal >> 1u;
        uint val = (k < halfR) ? k : ((rangeVal - 1u) - k);
        uint oddBit = (k < halfR) ? 0u : 1u;

        uint m, d;
        if (t != 0u)
        {
            m = (val * 0xAAABu) >> 17u;
            d = val - m * 3u;
        }
        else
        {
            m = (val * 0xCCCDu) >> 18u;
            d = val - m * 5u;
        }
        res = (d << b) | (m << 1u) | oddBit;
    }
    return res;
}

// Exact Khronos ASTC color unquantization: BISE code v -> [0, 255].
uint AstcUnquantizeColor(uint v, uint q)
{
    uint rangeVal, b, t, qu;
    AstcGetQuantParams(q, rangeVal, b, t, qu);
    uint res;

    if (t == 0u && qu == 0u)
    {
        uint r = v << (8u - b);
        if (b < 8u) r |= v >> max((int)b * 2 - 8, 0);
        // Exact bit replication for b = 1..8:
        // b=8: v, b=7: (v<<1)|(v>>6), b=6: (v<<2)|(v>>4), b=5: (v<<3)|(v>>2),
        // b=4: (v<<4)|v, b=3: (v<<5)|(v<<2)|(v>>1), b=2: v*85, b=1: v*255
        if (b <= 3u)
        {
            r = (b == 3u) ? ((v << 5u) | (v << 2u) | (v >> 1u)) : ((b == 2u) ? (v * 85u) : (v * 255u));
        }
        res = r & 0xFFu;
    }
    else
    {
        uint D = v >> b;
        uint low = v & ((1u << b) - 1u);
        uint A = ((low & 1u) != 0u) ? 0x1FFu : 0u;
        uint m = low >> 1u;

        uint C = 0u;
        uint B = 0u;
        if (t != 0u)
        {
            C = (b == 1u) ? 204u : ((b == 2u) ? 93u : ((b == 3u) ? 44u : ((b == 4u) ? 22u : ((b == 5u) ? 11u : 5u))));
            B = (b == 1u) ? 0u
              : (b == 2u) ? ((m << 8u) | (m << 4u) | (m << 2u) | (m << 1u))
              : (b == 3u) ? ((m << 7u) | (m << 2u) | m)
              : (b == 4u) ? ((m << 6u) | m)
              : (b == 5u) ? ((m << 5u) | (m >> 2u))
                          : ((m << 4u) | (m >> 4u));
        }
        else
        {
            C = (b == 1u) ? 113u : ((b == 2u) ? 54u : ((b == 3u) ? 26u : ((b == 4u) ? 13u : 6u)));
            B = (b == 1u) ? 0u
              : (b == 2u) ? ((m << 8u) | (m << 3u) | (m << 2u))
              : (b == 3u) ? ((m << 7u) | (m << 1u) | (m >> 1u))
              : (b == 4u) ? ((m << 6u) | (m >> 1u))
                          : ((m << 5u) | (m >> 3u));
        }

        uint T = (D * C + B) ^ A;
        res = (A & 0x80u) | (T >> 2u);
    }
    return res;
}

uint AstcUnquantizePow2Weight(uint v, uint b)
{
    uint t;
    if (b == 1u)      t = (v != 0u) ? 63u : 0u;
    else if (b == 2u) t = v * 21u;
    else if (b == 3u) t = (v << 3u) | v;
    else if (b == 4u) t = (v << 2u) | (v >> 2u);
    else              t = (v << 1u) | (v >> 4u);
    return t + (t > 32u ? 1u : 0u);
}

// Exact Khronos ASTC weight unquantization: BISE code v -> [0, 64].
uint AstcUnquantizeWeight(uint v, uint q)
{
    uint rangeVal, b, t, qu;
    AstcGetQuantParams(q, rangeVal, b, t, qu);
    uint T = 0u;

    if (t == 0u && qu == 0u)
    {
        return AstcUnquantizePow2Weight(v, b);
    }
    else if (t != 0u)
    {
        uint D = v >> b;
        uint low = v & ((1u << b) - 1u);
        if (b == 0u)
        {
            T = (D == 0u) ? 0u : ((D == 1u) ? 32u : 63u);
        }
        else
        {
            uint A = ((low & 1u) != 0u) ? 0x7Fu : 0u;
            uint m = low >> 1u;
            uint B = 0u;
            uint C = 50u;
            if (b == 2u)      { C = 23u; B = (m << 6u) | (m << 2u) | m; }
            else if (b == 3u) { C = 11u; B = (m << 5u) | m; }
            T = (D * C + B) ^ A;
            T = (A & 0x20u) | (T >> 2u);
        }
    }
    else
    {
        uint D = v >> b;
        uint low = v & ((1u << b) - 1u);
        if (b == 0u)
        {
            if (D == 0u) T = 0u;
            else if (D == 1u) T = 16u;
            else if (D == 2u) T = 32u;
            else if (D == 3u) T = 47u;
            else T = 63u;
        }
        else
        {
            uint A = ((low & 1u) != 0u) ? 0x7Fu : 0u;
            uint m = low >> 1u;
            uint B = 0u;
            uint C = 28u;
            if (b == 2u) { C = 13u; B = (m << 6u) | (m << 1u); }
            T = (D * C + B) ^ A;
            T = (A & 0x20u) | (T >> 2u);
        }
    }

    if (T > 32u) T += 1u;
    return T;
}

#if defined(ASTC_DIRECT_ENDPOINT_RANK)
// Each bit encodes nearestRank(c) - round(c * (range-1) / 255) for a lower-half input c.
// Upper-half codes toggle bit zero and their decoded bytes are complemented. Both
// operations preserve the original nearest-candidate tie break.
static const uint4 kAstcEndpointRankCorrection[15] =
{
    uint4(0u, 0u, 0u, 0u),                                 // Q6
    uint4(0u, 0u, 0u, 0u),                                 // Q8 (unused)
    uint4(0u, 0u, 0u, 0x00000008u),                       // Q10
    uint4(0u, 0u, 0x00020000u, 0u),                       // Q12
    uint4(0u, 0u, 0u, 0u),                                 // Q16 (unused)
    uint4(0u, 0u, 0u, 0u),                                 // Q20
    uint4(0u, 0u, 0x40080100u, 0x00100200u),              // Q24
    uint4(0u, 0u, 0u, 0u),                                 // Q32 (unused)
    uint4(0u, 0x40020000u, 0x01000800u, 0x00040020u),     // Q40
    uint4(0u, 0x00004000u, 0x00100000u, 0x04008000u),     // Q48
    uint4(0u, 0u, 0u, 0u),                                 // Q64 (unused)
    uint4(0x01000100u, 0x00240020u, 0x80048004u, 0x12009000u), // Q80
    uint4(0x10101010u, 0x80800000u, 0u, 0x04040400u),     // Q96
    uint4(0u, 0u, 0u, 0u),                                 // Q128 (unused)
    uint4(0x10101010u, 0x10101010u, 0x12101010u, 0x12121212u)  // Q160
};
#endif

// Quantizes an 8-bit endpoint value c8 in [0, 255] to the exact nearest BISE code for quant mode q.
// When min128 is true, constrains the unquantized value to >= 128 (HDR modeval/majcomp == 3 direct endpoints).
uint AstcQuantizeColorRange(uint c8, uint q, bool min128, out uint unquantOut)
{
    if (min128) c8 = max(c8, 128u);
    if (q == ASTC_QUANT_192)
    {
        // The lower half contains 4*m + {0, 1, 2}. Fold the upper half
        // and round the missing value down to match the general path's ties.
        uint upper = c8 >> 7u;
        uint mirror = upper * 255u;
        uint lower = c8 ^ mirror;
        uint group = lower >> 2u;
        uint trit = min(lower & 3u, 2u);
        unquantOut = ((group << 2u) | trit) ^ mirror;
        return (trit << 6u) | (group << 1u) | upper;
    }

    unquantOut = 0u;
    uint rangeVal, b, t, qu;
    AstcGetQuantParams(q, rangeVal, b, t, qu);

    uint resultCode;
    if (q == ASTC_QUANT_256)
    {
        unquantOut = c8;
        resultCode = c8;
    }
    else
    {
        int minK = min128 ? (int)(rangeVal >> 1u) : 0;
        int maxK = (int)rangeVal - 1;
        int kEst = clamp((int)floor((float)c8 * (float)maxK / 255.0 + 0.5), minK, maxK);

        // O(1) fast path for pure power-of-2 quantization ranges (no trit/quint search loop or integer div/mod).
        if (t == 0u && qu == 0u)
        {
            uint v = (uint)kEst;
            uint r = v << (8u - b);
            if (b < 8u) r |= v >> max((int)b * 2 - 8, 0);
            if (b <= 3u)
            {
                r = (b == 3u) ? ((v << 5u) | (v << 2u) | (v >> 1u)) : ((b == 2u) ? (v * 85u) : (v * 255u));
            }
            unquantOut = r & 0xFFu;
            resultCode = v;
        }
        else
        {
#if defined(ASTC_DIRECT_ENDPOINT_RANK)
            if (q >= ASTC_QUANT_6 && q <= ASTC_QUANT_160)
            {
                uint upper = c8 >> 7u;
                uint folded = c8 ^ (upper * 255u);
                uint scaled = folded * (rangeVal - 1u) + 127u;
                uint rank = (scaled + 1u + (scaled >> 8u)) >> 8u;
                uint mask = kAstcEndpointRankCorrection[q - ASTC_QUANT_6][folded >> 5u];
                rank += (mask >> (folded & 31u)) & 1u;
                uint code = AstcLinearToCode(rank, q) | upper;
                unquantOut = AstcUnquantizeColor(code, q);
                return code;
            }
#endif
            uint bestCode = 0u;
            uint bestUq = 0u;
            int bestErr = 10000;

            [loop] for (int step = 0; step < 3; ++step)
            {
                int dk = (step == 0) ? 0 : ((step == 1) ? -1 : 1);
                int k = kEst + dk;
                if (k < minK || k > maxK) continue;
                uint code = AstcLinearToCode((uint)k, q);
                uint uq = AstcUnquantizeColor(code, q);
                int err = abs((int)uq - (int)c8);
                if (err < bestErr) { bestErr = err; bestCode = code; bestUq = uq; }
            }

            unquantOut = bestUq;
            resultCode = bestCode;
        }
    }
    return resultCode;
}

uint AstcQuantizeColor(uint c8, uint q, out uint unquantOut)
{
    return AstcQuantizeColorRange(c8, q, false, unquantOut);
}

uint AstcQuantizeColorMin128(uint c8, uint q, out uint unquantOut)
{
    return AstcQuantizeColorRange(c8, q, true, unquantOut);
}

// Reverses the lowest b bits (b in 1..4) of a power-of-2 weight code for direct MSB-descending packing.
uint AstcReverseSmallBits(uint v, uint b)
{
    return (b == 2u) ? (((v & 1u) << 1u) | (v >> 1u))
         : (b == 3u) ? (((v & 1u) << 2u) | (v & 2u) | (v >> 2u))
         : (b == 4u) ? (((v & 1u) << 3u) | ((v & 2u) << 1u) | ((v & 4u) >> 1u) | (v >> 3u))
                     : (v & 1u);
}

// Compact 56-entry packed LUT for all non-power-of-2 ASTC weight quant modes (QUANT_3/5/6/10/12/20).
// Each entry packs (code | (unquantizedWeight64 << 8)) in monotonic order of unquantized weight.
static const uint kAstcWeightLut[56] =
{
    // QUANT_3 (offset 0, range 3)
    0x0000u, 0x2001u, 0x4002u,
    // QUANT_5 (offset 3, range 5)
    0x0000u, 0x1001u, 0x2002u, 0x3003u, 0x4004u,
    // QUANT_6 (offset 8, range 6)
    0x0000u, 0x0C02u, 0x1904u, 0x2705u, 0x3403u, 0x4001u,
    // QUANT_10 (offset 14, range 10)
    0x0000u, 0x0702u, 0x0E04u, 0x1506u, 0x1C08u, 0x2409u, 0x2B07u, 0x3205u, 0x3903u, 0x4001u,
    // QUANT_12 (offset 24, range 12)
    0x0000u, 0x0504u, 0x0B08u, 0x1102u, 0x1706u, 0x1C0Au, 0x240Bu, 0x2907u, 0x2F03u, 0x3509u, 0x3B05u, 0x4001u,
    // QUANT_20 (offset 36, range 20)
    0x0000u, 0x0304u, 0x0608u, 0x090Cu, 0x0D10u, 0x1002u, 0x1306u, 0x170Au, 0x1A0Eu, 0x1D12u,
    0x2313u, 0x260Fu, 0x290Bu, 0x2D07u, 0x3003u, 0x3311u, 0x370Du, 0x3A09u, 0x3D05u, 0x4001u
};

uint AstcWeightNeighbor(uint k, uint maxK, float error)
{
    return (error > 0.0) ? min(k + 1u, maxK) : max(k, 1u) - 1u;
}

uint AstcQuantizePow2Weight(float w01, uint maxK, uint b, out uint unquantOut)
{
    float sw = saturate(w01);
    uint k = min((uint)floor(sw * (float)maxK + 0.5), maxK);
    uint uq = AstcUnquantizePow2Weight(k, b);
    float target = sw * 64.0;
    float error = target - (float)uq;

    // Uniform rounding locates the candidates, but decoded weights are not uniformly spaced.
    uint kNbr = AstcWeightNeighbor(k, maxK, error);
    uint uqNbr = AstcUnquantizePow2Weight(kNbr, b);
    bool useNeighbor = abs(target - (float)uqNbr) < abs(error);
    unquantOut = useNeighbor ? uqNbr : uq;
    return useNeighbor ? kNbr : k;
}

// Quantizes a normalized weight w01 in [0, 1] to the exact nearest BISE code and returns unquantized [0, 64].
uint AstcQuantizeWeight(float w01, uint q, out uint unquantOut)
{
    unquantOut = 0u;
    uint rangeVal, b, t, qu;
    AstcGetQuantParams(q, rangeVal, b, t, qu);

    uint maxK = rangeVal - 1u;
    uint resultCode;
    if (t == 0u && qu == 0u)
    {
        resultCode = AstcQuantizePow2Weight(w01, maxK, b, unquantOut);
    }
    else
    {
        float sw = saturate(w01);
        uint kEst = min((uint)floor(sw * (float)maxK + 0.5), maxK);

        // O(1) exact LUT path for all trit/quint weight ranges (QUANT_3/5/6/10/12/20):
        // because unquantized weights are strictly monotonic, checking kEst and 1 neighbor in the
        // direction of (w64 - uqEst) guarantees the exact nearest BISE code with zero loops.
        uint lutBase = (q == ASTC_QUANT_3)  ? 0u
                     : (q == ASTC_QUANT_5)  ? 3u
                     : (q == ASTC_QUANT_6)  ? 8u
                     : (q == ASTC_QUANT_10) ? 14u
                     : (q == ASTC_QUANT_12) ? 24u
                                            : 36u;

        uint e0 = kAstcWeightLut[lutBase + kEst];
        uint uq0 = e0 >> 8u;
        float w64 = sw * 64.0;
        float diff0 = w64 - (float)uq0;

        uint kNbr = AstcWeightNeighbor(kEst, maxK, diff0);
        uint e1 = kAstcWeightLut[lutBase + kNbr];
        uint uq1 = e1 >> 8u;

        uint bestEntry = (abs(w64 - (float)uq1) < abs(diff0)) ? e1 : e0;
        unquantOut = bestEntry >> 8u;
        resultCode = bestEntry & 0xFFu;
    }
    return resultCode;
}

// Writes up to 24 bits into a 128-bit block (little-endian uint4), branchless.
void AstcWriteBits128(inout uint4 blk, uint bitPos, uint numBits, uint val)
{
    uint mask = (numBits >= 32u) ? 0xFFFFFFFFu : ((1u << (numBits & 31u)) - 1u);
    val &= mask;

    uint wordIdx = bitPos >> 5u;
    uint bitOff = bitPos & 31u;

    uint lo = val << bitOff;
    // Shader translators can evaluate shifts on both sides of the select.
    uint carryShift = (32u - bitOff) & 31u;
    uint hi = (bitOff > 0u && (bitOff + numBits > 32u)) ? (val >> carryShift) : 0u;

    blk.x |= (wordIdx == 0u) ? lo : 0u;
    blk.y |= ((wordIdx == 1u) ? lo : 0u) | ((wordIdx == 0u) ? hi : 0u);
    blk.z |= ((wordIdx == 2u) ? lo : 0u) | ((wordIdx == 1u) ? hi : 0u);
    blk.w |= ((wordIdx == 3u) ? lo : 0u) | ((wordIdx == 2u) ? hi : 0u);
}

// Pure-integer SWAR 32-bit bit-reversal (avoids Unity 2021.3 HLSLcc Metal transpiler bug
// where vectorized reversebits(uint4) emits bitReverse(int4) assigned to float4).
uint AstcReverseBits32(uint x)
{
    x = ((x & 0x55555555u) << 1u) | ((x >> 1u) & 0x55555555u);
    x = ((x & 0x33333333u) << 2u) | ((x >> 2u) & 0x33333333u);
    x = ((x & 0x0F0F0F0Fu) << 4u) | ((x >> 4u) & 0x0F0F0F0Fu);
    x = ((x & 0x00FF00FFu) << 8u) | ((x >> 8u) & 0x00FF00FFu);
    return (x << 16u) | (x >> 16u);
}

// Reverses all 128 bits of a uint4 (places BISE weight stream at MSB descending).
uint4 AstcReverse128(uint4 v)
{
    return uint4(
        AstcReverseBits32(v.w),
        AstcReverseBits32(v.z),
        AstcReverseBits32(v.y),
        AstcReverseBits32(v.x));
}

// Unified per-thread weight grid + BISE symbol scratch array (eliminates separate g_AstcBiseVals and X4714).
// - Non-Fast: uint4[ASTC_MAX_GRID]: .x = asuint(w0), .y = asuint(w1), .z = packed uq0|(uq1<<8), .w = 2x 8-bit BISE symbols.
// - Fast:     uint3[ASTC_MAX_GRID]: .x = asuint(w0), .y = asuint(w1), .z = 2x 8-bit BISE symbols.
#if (BLOCK_X <= 5) && (BLOCK_Y <= 5)
#define ASTC_MAX_GRID (BLOCK_X * BLOCK_Y)
#else
#define ASTC_MAX_GRID 36
#endif

#if defined(ASTC_FAST_ONLY)
static uint3 g_AstcGrid[ASTC_MAX_GRID];
#define ASTC_BISE_WORD(slot) g_AstcGrid[(slot)].z
#else
static uint4 g_AstcGrid[ASTC_MAX_GRID];
#define ASTC_BISE_WORD(slot) g_AstcGrid[(slot)].w
#endif

uint AstcGetBiseVal(uint idx)
{
    uint w = ASTC_BISE_WORD(idx >> 1u);
    return ((idx & 1u) == 0u) ? (w & 0xFFu) : ((w >> 8u) & 0xFFu);
}

void AstcSetBiseVal(uint idx, uint val)
{
    uint slot = idx >> 1u;
    uint w = ASTC_BISE_WORD(slot);
    ASTC_BISE_WORD(slot) = ((idx & 1u) == 0u)
        ? ((w & 0xFF00u) | (val & 0xFFu))
        : ((w & 0x00FFu) | ((val & 0xFFu) << 8u));
}

// Encodes up to 2*ASTC_MAX_GRID BISE symbols packed in g_AstcGrid into a 128-bit block starting at startBit.
void AstcEncodeBise(inout uint4 dst, uint startBit, uint q, uint count)
{
    uint rangeVal, b, t, qu;
    AstcGetQuantParams(q, rangeVal, b, t, qu);
    uint bitPos = startBit;

    if (t == 0u && qu == 0u)
    {
        [loop] for (uint i = 0u; i < count; ++i)
        {
            AstcWriteBits128(dst, bitPos, b, AstcGetBiseVal(i));
            bitPos += b;
        }
    }
    else if (t != 0u)
    {
        uint lowMask = (b > 0u) ? ((1u << b) - 1u) : 0u;
        [loop] for (uint i = 0u; i < count; i += 5u)
        {
            uint v0 = AstcGetBiseVal(i);
            uint v1 = (i + 1u < count) ? AstcGetBiseVal(i + 1u) : 0u;
            uint v2 = (i + 2u < count) ? AstcGetBiseVal(i + 2u) : 0u;
            uint v3 = (i + 3u < count) ? AstcGetBiseVal(i + 3u) : 0u;
            uint v4 = (i + 4u < count) ? AstcGetBiseVal(i + 4u) : 0u;

            uint T = AstcPack5Trits(v0 >> b, v1 >> b, v2 >> b, v3 >> b, v4 >> b);

            uint tOff = 0u;
            [loop] for (uint j = 0u; j < 5u; ++j)
            {
                if (i + j >= count) break;
                uint vj = AstcGetBiseVal(i + j);
                uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
                uint tMask = (tBits == 1u) ? 1u : 3u;
                AstcWriteBits128(dst, bitPos, b, vj & lowMask); bitPos += b;
                AstcWriteBits128(dst, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
                tOff += tBits;
            }
        }
    }
    else
    {
        uint lowMask = (b > 0u) ? ((1u << b) - 1u) : 0u;
        [loop] for (uint i = 0u; i < count; i += 3u)
        {
            uint v0 = AstcGetBiseVal(i);
            uint v1 = (i + 1u < count) ? AstcGetBiseVal(i + 1u) : 0u;
            uint v2 = (i + 2u < count) ? AstcGetBiseVal(i + 2u) : 0u;

            uint Q = AstcPack3Quints(v0 >> b, v1 >> b, v2 >> b);

            uint qOff = 0u;
            [loop] for (uint j = 0u; j < 3u; ++j)
            {
                if (i + j >= count) break;
                uint vj = AstcGetBiseVal(i + j);
                uint qBits = (j == 0u) ? 3u : 2u;
                uint qMask = (qBits == 3u) ? 7u : 3u;
                AstcWriteBits128(dst, bitPos, b, vj & lowMask); bitPos += b;
                AstcWriteBits128(dst, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
                qOff += qBits;
            }
        }
    }
}

// Encodes 2D LDR Void-Extent constant color block (UNorm16 per channel).
uint4 AstcEncodeVoidExtentLDR(uint4 rgba16)
{
    uint w2 = (rgba16.r & 0xFFFFu) | ((rgba16.g & 0xFFFFu) << 16u);
    uint w3 = (rgba16.b & 0xFFFFu) | ((rgba16.a & 0xFFFFu) << 16u);
    return uint4(0xFFFFFDFCu, 0xFFFFFFFFu, w2, w3);
}

// Encodes 2D HDR Void-Extent constant color block (FP16 per channel).
uint4 AstcEncodeVoidExtentHDR(uint4 rgbaF16)
{
    uint w2 = (rgbaF16.r & 0xFFFFu) | ((rgbaF16.g & 0xFFFFu) << 16u);
    uint w3 = (rgbaF16.b & 0xFFFFu) | ((rgbaF16.a & 0xFFFFu) << 16u);
    return uint4(0xFFFFFFFCu, 0xFFFFFFFFu, w2, w3);
}

#endif // ASTC_GPU_BISE_HLSL

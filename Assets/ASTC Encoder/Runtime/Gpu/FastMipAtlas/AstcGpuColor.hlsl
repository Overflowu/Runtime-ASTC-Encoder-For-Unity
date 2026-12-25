#ifndef ASTC_GPU_COLOR_HLSL
#define ASTC_GPU_COLOR_HLSL

#include "AstcGpuBise.hlsl"

// ============================================================================
// Color Space & HDR LNS Conversions
// ============================================================================

float AstcLinearToSRGBScalar(float c)
{
    c = saturate(c);
    float s1 = sqrt(c);
    float s2 = sqrt(s1);
    float s3 = sqrt(s2);
    float hi = saturate(0.662002687 * s1 + 0.684122060 * s2 - 0.323583601 * s3 - 0.0225411470 * c);
    return (c <= 0.0031308) ? (c * 12.92) : hi;
}

float3 AstcLinearToSRGB(float3 rgb)
{
    float3 c = saturate(rgb);
    float3 s1 = sqrt(c);
    float3 s2 = sqrt(s1);
    float3 s3 = sqrt(s2);
    float3 hi = saturate(0.662002687 * s1 + 0.684122060 * s2 - 0.323583601 * s3 - 0.0225411470 * c);
    return lerp(hi, c * 12.92, float3(c <= 0.0031308));
}

#if defined(ASTC_HDR_VARIANT)

// Exact Khronos ASTC float4 -> 16-bit LNS [0, 65535] conversion (branchless vectorized).
// Negative values and NaNs clamp to 0; values >= 65536 clamp to 65535.
float4 AstcFloatToLns4(float4 c)
{
    float4 validPos = float4(c > (1.0 / 67108864.0));
    float4 tooLarge = float4(c >= 65536.0);
    float4 safeC = lerp(float4(1.0, 1.0, 1.0, 1.0), min(c, 65536.0), validPos);

    uint4 ai = asuint(safeC);
    int4 expVal = (int4)((ai >> 23u) & 0xFFu) - 126;
    uint4 mantBits = (ai & 0x807FFFFFu) | 0x3F000000u;
    float4 mant = asfloat(mantBits);

    float4 subnorm = float4(expVal < -13);
    float4 scaled = lerp((mant - 0.5) * 4096.0, safeC * 33554432.0, subnorm);
    float4 lnsExp = (1.0 - subnorm) * (float4)(expVal + 14);

    float4 isLo = float4(scaled < 384.0);
    float4 isMid = float4(scaled <= 1408.0);
    float4 lnsMant = lerp(lerp((scaled + 512.0) * (4.0 / 5.0), scaled + 128.0, isMid), scaled * (4.0 / 3.0), isLo);

    float4 res = clamp(lnsMant + lnsExp * 2048.0 + 1.0, 0.0, 65535.0);
    res = lerp(res, float4(65535.0, 65535.0, 65535.0, 65535.0), tooLarge);
    return res * validPos;
}

uint AstcFloatToHalfU16(float x)
{
    // ASTC HDR UFloat profile encodes non-negative FP16 values in [0, 65504].
    float clamped = (x > 0.0) ? min(x, 65504.0) : 0.0;
    return f32tof16(clamped) & 0xFFFFu;
}

// ============================================================================
// ASTC HDR Endpoint Quantization (CEM 11 / CEM 14 / CEM 15)
// ============================================================================

#if defined(ASTC_HDR_VARIANT)
// Shared per-thread scratch array for HDR endpoint quantization (x=Codes, y=RawV, z=CandCodes, w=UqV).
static uint4 g_AstcHdrWork[6];

// Exact Khronos ASTC Spec CEM 11 (HDR RGB Direct) hardware unpacker.
// Reads 6 unquantized 8-bit endpoint values from g_AstcHdrWork[0..5].w, returns hardware-reconstructed LNS endpoints in [0, 65535].
void AstcUnpackHdrRgb(out float3 outE0Lns, out float3 outE1Lns)
{
    outE0Lns = 0.0;
    outE1Lns = 0.0;
    uint v0 = g_AstcHdrWork[0].w;
    uint v1 = g_AstcHdrWork[1].w;
    uint v2 = g_AstcHdrWork[2].w;
    uint v3 = g_AstcHdrWork[3].w;
    uint v4 = g_AstcHdrWork[4].w;
    uint v5 = g_AstcHdrWork[5].w;

    uint majcomp = ((v4 & 0x80u) >> 7u) | (((v5 & 0x80u) >> 7u) << 1u);
    if (majcomp == 3u)
    {
        outE0Lns = float3((float)(v0 << 8u), (float)(v2 << 8u), (float)((v4 & 0x7Fu) << 9u));
        outE1Lns = float3((float)(v1 << 8u), (float)(v3 << 8u), (float)((v5 & 0x7Fu) << 9u));
        return;
    }

    uint modeval = ((v1 & 0x80u) >> 7u) | (((v2 & 0x80u) >> 7u) << 1u) | (((v3 & 0x80u) >> 7u) << 2u);

    uint a  = v0 | ((v1 & 0x40u) << 2u);
    uint b0 = v2 & 0x3Fu;
    uint b1 = v3 & 0x3Fu;
    uint c  = v1 & 0x3Fu;
    uint d0 = v4 & 0x1Fu;
    uint d1 = v5 & 0x1Fu;

    uint dbits = ((modeval == 0u || modeval == 2u) ? 7u : ((modeval == 4u || modeval == 6u) ? 5u : 6u));

    uint bit0 = (v2 >> 6u) & 1u;
    uint bit1 = (v3 >> 6u) & 1u;
    uint bit2 = (v4 >> 6u) & 1u;
    uint bit3 = (v5 >> 6u) & 1u;
    uint bit4 = (v4 >> 5u) & 1u;
    uint bit5 = (v5 >> 5u) & 1u;

    uint ohmod = 1u << modeval;
    if ((ohmod & 0xA4u) != 0u) a |= bit0 << 9u;
    if ((ohmod & 0x08u) != 0u) a |= bit2 << 9u;
    if ((ohmod & 0x50u) != 0u) a |= bit4 << 9u;
    if ((ohmod & 0x50u) != 0u) a |= bit5 << 10u;
    if ((ohmod & 0xA0u) != 0u) a |= bit1 << 10u;
    if ((ohmod & 0xC0u) != 0u) a |= bit2 << 11u;

    if ((ohmod & 0x04u) != 0u) c |= bit1 << 6u;
    if ((ohmod & 0xE8u) != 0u) c |= bit3 << 6u;
    if ((ohmod & 0x20u) != 0u) c |= bit2 << 7u;

    if ((ohmod & 0x5Bu) != 0u) { b0 |= bit0 << 6u; b1 |= bit1 << 6u; }
    if ((ohmod & 0x12u) != 0u) { b0 |= bit2 << 7u; b1 |= bit3 << 7u; }

    if ((ohmod & 0xAFu) != 0u) { d0 |= bit4 << 5u; d1 |= bit5 << 5u; }
    if ((ohmod & 0x05u) != 0u) { d0 |= bit2 << 6u; d1 |= bit3 << 6u; }

    // Sign-extend d0 and d1 from dbits
    uint sxShamt = 32u - dbits;
    int d0s = (int)(d0 << sxShamt) >> (int)sxShamt;
    int d1s = (int)(d1 << sxShamt) >> (int)sxShamt;

    uint valShamt = (modeval >> 1u) ^ 3u;
    int ia  = (int)(a  << valShamt);
    int ib0 = (int)(b0 << valShamt);
    int ib1 = (int)(b1 << valShamt);
    int ic  = (int)(c  << valShamt);
    int id0 = d0s * (int)(1u << valShamt);
    int id1 = d1s * (int)(1u << valShamt);

    int r1 = clamp(ia, 0, 4095);
    int g1 = clamp(ia - ib0, 0, 4095);
    int bl1 = clamp(ia - ib1, 0, 4095);
    int r0 = clamp(ia - ic, 0, 4095);
    int g0 = clamp(ia - ib0 - ic - id0, 0, 4095);
    int bl0 = clamp(ia - ib1 - ic - id1, 0, 4095);

    if (majcomp == 1u)
    {
        int t0 = r0; r0 = g0; g0 = t0;
        int t1 = r1; r1 = g1; g1 = t1;
    }
    else if (majcomp == 2u)
    {
        int t0 = r0; r0 = bl0; bl0 = t0;
        int t1 = r1; r1 = bl1; bl1 = t1;
    }

    outE0Lns = float3((float)(r0 << 4), (float)(g0 << 4), (float)(bl0 << 4));
    outE1Lns = float3((float)(r1 << 4), (float)(g1 << 4), (float)(bl1 << 4));
}

// Packs CEM 11 delta mode fields into 6 8-bit endpoint values in g_AstcHdrWork[0..5].y.
void AstcPackHdrRgbDeltaMode(uint majcomp, uint modeval, uint a, uint b0, uint b1, uint c, uint d0, uint d1)
{
    uint v0 = a & 0xFFu;
    uint v1 = ((modeval & 1u) << 7u) | (((a >> 8u) & 1u) << 6u) | (c & 0x3Fu);
    uint v2 = (((modeval >> 1u) & 1u) << 7u) | (b0 & 0x3Fu);
    uint v3 = (((modeval >> 2u) & 1u) << 7u) | (b1 & 0x3Fu);
    uint v4 = ((majcomp & 1u) << 7u) | (d0 & 0x1Fu);
    uint v5 = (((majcomp >> 1u) & 1u) << 7u) | (d1 & 0x1Fu);

    uint bit0 = 0u, bit1 = 0u, bit2 = 0u, bit3 = 0u, bit4 = 0u, bit5 = 0u;
    if (modeval == 0u)
    {
        bit0 = (b0 >> 6u) & 1u; bit1 = (b1 >> 6u) & 1u;
        bit2 = (d0 >> 6u) & 1u; bit3 = (d1 >> 6u) & 1u;
        bit4 = (d0 >> 5u) & 1u; bit5 = (d1 >> 5u) & 1u;
    }
    else if (modeval == 1u)
    {
        bit0 = (b0 >> 6u) & 1u; bit1 = (b1 >> 6u) & 1u;
        bit2 = (b0 >> 7u) & 1u; bit3 = (b1 >> 7u) & 1u;
        bit4 = (d0 >> 5u) & 1u; bit5 = (d1 >> 5u) & 1u;
    }
    else if (modeval == 2u)
    {
        bit0 = (a >> 9u) & 1u;  bit1 = (c >> 6u) & 1u;
        bit2 = (d0 >> 6u) & 1u; bit3 = (d1 >> 6u) & 1u;
        bit4 = (d0 >> 5u) & 1u; bit5 = (d1 >> 5u) & 1u;
    }
    else if (modeval == 3u)
    {
        bit0 = (b0 >> 6u) & 1u; bit1 = (b1 >> 6u) & 1u;
        bit2 = (a >> 9u) & 1u;  bit3 = (c >> 6u) & 1u;
        bit4 = (d0 >> 5u) & 1u; bit5 = (d1 >> 5u) & 1u;
    }
    else if (modeval == 4u)
    {
        bit0 = (b0 >> 6u) & 1u; bit1 = (b1 >> 6u) & 1u;
        bit2 = (b0 >> 7u) & 1u; bit3 = (b1 >> 7u) & 1u;
        bit4 = (a >> 9u) & 1u;  bit5 = (a >> 10u) & 1u;
    }
    else if (modeval == 5u)
    {
        bit0 = (a >> 9u) & 1u;  bit1 = (a >> 10u) & 1u;
        bit2 = (c >> 7u) & 1u;  bit3 = (c >> 6u) & 1u;
        bit4 = (d0 >> 5u) & 1u; bit5 = (d1 >> 5u) & 1u;
    }
    else if (modeval == 6u)
    {
        bit0 = (b0 >> 6u) & 1u; bit1 = (b1 >> 6u) & 1u;
        bit2 = (a >> 11u) & 1u; bit3 = (c >> 6u) & 1u;
        bit4 = (a >> 9u) & 1u;  bit5 = (a >> 10u) & 1u;
    }
    else
    {
        bit0 = (a >> 9u) & 1u;  bit1 = (a >> 10u) & 1u;
        bit2 = (a >> 11u) & 1u; bit3 = (c >> 6u) & 1u;
        bit4 = (d0 >> 5u) & 1u; bit5 = (d1 >> 5u) & 1u;
    }

    v2 |= bit0 << 6u;
    v3 |= bit1 << 6u;
    v4 |= (bit2 << 6u) | (bit4 << 5u);
    v5 |= (bit3 << 6u) | (bit5 << 5u);

    g_AstcHdrWork[0].y = v0; g_AstcHdrWork[1].y = v1; g_AstcHdrWork[2].y = v2;
    g_AstcHdrWork[3].y = v3; g_AstcHdrWork[4].y = v4; g_AstcHdrWork[5].y = v5;
}

// Encodes HDR RGB endpoints e0, e1 (in LNS [0, 65535]) into g_AstcHdrWork[0..5].x
// using CEM_HDR_RGB_DIRECT (11): tries high-precision majcomp 0/1/2 delta modes (up to 12-bit)
// and compares exact hardware-reconstructed LNS MSE against majcomp == 3 direct mode.
void AstcQuantizeHdrRgbEndpoints(
    float3 e0Lns,
    float3 e1Lns,
    uint epQuant,
    out float3 uq0Lns,
    out float3 uq1Lns)
{
    uq0Lns = 0.0;
    uq1Lns = 0.0;
    float bestErr = 1e30;

    // Pass 0: baseline majcomp == 3 direct mode (always valid).
    // Pass 1: high-precision majcomp 0/1/2 delta mode (if e1 holds major component and a mode fits).
    // Shares a single AstcQuantizeColorRange call site to halve HDR endpoint quantization IR.
    [loop] for (uint hPass = 0u; hPass < 2u; ++hPass)
    {
        if (hPass == 0u)
        {
            g_AstcHdrWork[0].y = (uint)clamp(floor(e0Lns.r / 256.0 + 0.5), 0.0, 255.0);
            g_AstcHdrWork[1].y = (uint)clamp(floor(e1Lns.r / 256.0 + 0.5), 0.0, 255.0);
            g_AstcHdrWork[2].y = (uint)clamp(floor(e0Lns.g / 256.0 + 0.5), 0.0, 255.0);
            g_AstcHdrWork[3].y = (uint)clamp(floor(e1Lns.g / 256.0 + 0.5), 0.0, 255.0);
            g_AstcHdrWork[4].y = 128u + (uint)clamp(floor(e0Lns.b / 512.0 + 0.5), 0.0, 127.0);
            g_AstcHdrWork[5].y = 128u + (uint)clamp(floor(e1Lns.b / 512.0 + 0.5), 0.0, 127.0);
        }
        else
        {
            int3 c0_12 = int3(
                clamp((int)floor(e0Lns.r / 16.0 + 0.5), 0, 4095),
                clamp((int)floor(e0Lns.g / 16.0 + 0.5), 0, 4095),
                clamp((int)floor(e0Lns.b / 16.0 + 0.5), 0, 4095));
            int3 c1_12 = int3(
                clamp((int)floor(e1Lns.r / 16.0 + 0.5), 0, 4095),
                clamp((int)floor(e1Lns.g / 16.0 + 0.5), 0, 4095),
                clamp((int)floor(e1Lns.b / 16.0 + 0.5), 0, 4095));

            int max0 = max(c0_12.r, max(c0_12.g, c0_12.b));
            int max1 = max(c1_12.r, max(c1_12.g, c1_12.b));
            if (max1 < max0) break;

            uint majcomp = 0u;
            int R0 = c0_12.r, G0 = c0_12.g, B0 = c0_12.b;
            int R1 = c1_12.r, G1 = c1_12.g, B1 = c1_12.b;
            if (c1_12.g >= c1_12.r && c1_12.g >= c1_12.b)
            {
                majcomp = 1u;
                R0 = c0_12.g; G0 = c0_12.r; B0 = c0_12.b;
                R1 = c1_12.g; G1 = c1_12.r; B1 = c1_12.b;
            }
            else if (c1_12.b > c1_12.r && c1_12.b > c1_12.g)
            {
                majcomp = 2u;
                R0 = c0_12.b; G0 = c0_12.g; B0 = c0_12.r;
                R1 = c1_12.b; G1 = c1_12.g; B1 = c1_12.r;
            }

            int A_12  = R1;
            int B0_12 = R1 - G1;
            int B1_12 = R1 - B1;
            int C_12  = R1 - R0;
            int D0_12 = (R0 - G0) - B0_12;
            int D1_12 = (R0 - B0) - B1_12;

            bool foundMode = false;
            [loop] for (uint mi = 0u; mi < 8u; ++mi)
            {
                uint mv = 7u - mi;
                uint sh = (mv >> 1u) ^ 3u;
                uint bb = (mv == 1u || mv == 4u) ? 8u : ((mv == 0u || mv == 3u || mv == 6u) ? 7u : 6u);
                uint cb = (mv == 5u) ? 8u : ((mv == 2u || mv == 3u || mv == 6u || mv == 7u) ? 7u : 6u);
                uint db = (mv == 0u || mv == 2u) ? 7u : ((mv == 4u || mv == 6u) ? 5u : 6u);

                int halfStep = (int)((1u << sh) >> 1u);
                int aS  = min((int)((1u << (12u - sh)) - 1u), (A_12 + halfStep) >> (int)sh);
                int b0S = (B0_12 + halfStep) >> (int)sh;
                int b1S = (B1_12 + halfStep) >> (int)sh;
                int cS  = (C_12 + halfStep) >> (int)sh;
                // Signed shifts preserve floor rounding for negative channel deltas.
                int d0S = (D0_12 + halfStep) >> (int)sh;
                int d1S = (D1_12 + halfStep) >> (int)sh;

                int dMin = -(int)(1u << (db - 1u));
                int dMax = (int)(1u << (db - 1u)) - 1;
                if (b0S >= 0 && b0S < (int)(1u << bb)
                    && b1S >= 0 && b1S < (int)(1u << bb)
                    && cS >= 0 && cS < (int)(1u << cb)
                    && d0S >= dMin && d0S <= dMax
                    && d1S >= dMin && d1S <= dMax)
                {
                    uint dMask = (1u << db) - 1u;
                    AstcPackHdrRgbDeltaMode(majcomp, mv, (uint)aS, (uint)b0S, (uint)b1S, (uint)cS, ((uint)d0S) & dMask, ((uint)d1S) & dMask);
                    foundMode = true;
                    break;
                }
            }
            if (!foundMode) break;
        }

        [loop] for (uint qi = 0u; qi < 6u; ++qi)
        {
            uint uqTmp;
            g_AstcHdrWork[qi].z = AstcQuantizeColorRange(g_AstcHdrWork[qi].y, epQuant, (hPass == 0u) && (qi >= 4u), uqTmp);
            g_AstcHdrWork[qi].w = uqTmp;
        }

        float3 cand0, cand1;
        if (hPass == 0u)
        {
            cand0 = float3((float)(g_AstcHdrWork[0].w << 8u), (float)(g_AstcHdrWork[2].w << 8u), (float)((g_AstcHdrWork[4].w & 0x7Fu) << 9u));
            cand1 = float3((float)(g_AstcHdrWork[1].w << 8u), (float)(g_AstcHdrWork[3].w << 8u), (float)((g_AstcHdrWork[5].w & 0x7Fu) << 9u));
        }
        else
        {
            AstcUnpackHdrRgb(cand0, cand1);
        }

        float3 cd0 = cand0 - e0Lns;
        float3 cd1 = cand1 - e1Lns;
        float candErr = dot(cd0, cd0) + dot(cd1, cd1);
        if (hPass == 0u || candErr < bestErr)
        {
            bestErr = candErr;
            [loop] for (uint cj = 0u; cj < 6u; ++cj) g_AstcHdrWork[cj].x = g_AstcHdrWork[cj].z;
            uq0Lns = cand0;
            uq1Lns = cand1;
        }
    }
}
#endif // ASTC_HDR_VARIANT
#endif // ASTC_HDR_VARIANT

#if !defined(ASTC_FAST_ONLY) && !defined(ASTC_NO_2P)

// ============================================================================
// ASTC 2-Partition Procedural Hash (Khronos Spec Section 22.21)
// ============================================================================

uint AstcHash52(uint inp)
{
    inp ^= inp >> 15u;
    inp *= 0xEEDE0891u;
    inp ^= inp >> 5u;
    inp += inp << 16u;
    inp ^= inp >> 7u;
    inp ^= inp >> 3u;
    inp ^= inp << 6u;
    inp ^= inp >> 17u;
    return inp;
}

struct AstcPart2Params
{
    uint seed1;
    uint seed2;
    uint seed3;
    uint seed4;
    uint offA;
    uint offB;
};

// Precomputes all seed-dependent Khronos Section 22.21 2-partition hash parameters once outside pixel loops.
AstcPart2Params AstcPreparePartition2(uint seed, bool smallBlock)
{
    uint s = seed + 1024u;
    uint rnum = AstcHash52(s);

    uint seed1 = (rnum & 0xFu);         seed1 *= seed1;
    uint seed2 = ((rnum >> 4u) & 0xFu); seed2 *= seed2;
    uint seed3 = ((rnum >> 8u) & 0xFu); seed3 *= seed3;
    uint seed4 = ((rnum >> 12u) & 0xFu); seed4 *= seed4;

    uint sh1, sh2;
    if ((s & 1u) != 0u)
    {
        sh1 = ((s & 2u) != 0u) ? 4u : 5u;
        sh2 = 5u;
    }
    else
    {
        sh1 = 5u;
        sh2 = ((s & 2u) != 0u) ? 4u : 5u;
    }

    seed1 >>= sh1;
    seed2 >>= sh2;
    seed3 >>= sh1;
    seed4 >>= sh2;

    if (smallBlock)
    {
        seed1 <<= 1u;
        seed2 <<= 1u;
        seed3 <<= 1u;
        seed4 <<= 1u;
    }

    AstcPart2Params p;
    p.seed1 = seed1;
    p.seed2 = seed2;
    p.seed3 = seed3;
    p.seed4 = seed4;
    p.offA = rnum >> 14u;
    p.offB = rnum >> 10u;
    return p;
}

uint AstcEvalPartition2(AstcPart2Params p, uint x, uint y)
{
    uint a = (p.seed1 * x + p.seed2 * y + p.offA) & 0x3Fu;
    uint b = (p.seed3 * x + p.seed4 * y + p.offB) & 0x3Fu;
    return (b > a) ? 1u : 0u;
}

// Returns partition index (0 or 1) for 2-partition ASTC block at texel (x, y).
// smallBlock must be true when (blockX * blockY) < 32 (i.e. 4x4 and 5x5).
uint AstcSelectPartition2(uint seed, uint x, uint y, bool smallBlock)
{
    return AstcEvalPartition2(AstcPreparePartition2(seed, smallBlock), x, y);
}

#endif // !ASTC_FAST_ONLY

// ============================================================================
// ASTC Hardware Bilinear Weight Grid Infill (Khronos Spec Section 22.17)
// ============================================================================

uint AstcInfillScale(uint blockSize, uint gridSize)
{
    return ((1024u + (blockSize >> 1u)) / (blockSize - 1u)) * (gridSize - 1u);
}

uint AstcInfillCoord(uint texel, uint scale)
{
    return (texel * scale + 32u) >> 6u;
}

uint4 AstcInfillWeights(uint s, uint t)
{
    uint fs = s & 15u;
    uint ft = t & 15u;
    uint w11 = (fs * ft + 8u) >> 4u;
    return uint4(16u - fs - ft + w11, fs - w11, ft - w11, w11);
}

// Invert the rounded infill coordinate for the two cells adjacent to this grid node.
uint2 AstcGatherSpan(uint node, uint scale, uint blockSize)
{
    uint lo = ((max(node, 1u) - 1u) << 10u) + 32u;
    uint hi = ((node + 1u) << 10u) - 33u;
    return uint2(node == 0u ? 0u : (lo + scale - 1u) / scale,
                 min(blockSize - 1u, hi / scale));
}

uint AstcGatherTap(uint s, uint t, uint gx, uint gy)
{
    uint4 w = AstcInfillWeights(s, t);
    bool right = (gx != (s >> 4u));
    bool bottom = (gy != (t >> 4u));
    uint row0 = right ? w.y : w.x;
    uint row1 = right ? w.w : w.z;
    return bottom ? row1 : row0;
}

// Computes bilinear grid coordinates (js, jt) and 4 integer weights (w00, w10, w01, w11)
// summing to 16 for texel (x, y) in a (blockX, blockY) block using a (gridW, gridH) weight grid.
void AstcComputeInfillTap(
    uint x, uint y,
    uint blockX, uint blockY,
    uint gridW, uint gridH,
    out uint js, out uint jt,
    out uint4 tapWeights)
{
    uint gs = AstcInfillCoord(x, AstcInfillScale(blockX, gridW));
    uint gt = AstcInfillCoord(y, AstcInfillScale(blockY, gridH));

    js = gs >> 4u;
    jt = gt >> 4u;
    tapWeights = AstcInfillWeights(gs, gt);
}

// Evaluates exact ASTC hardware interpolated weights [0, 64] for plane 0 (and plane 1 when isDual)
// at texel (x, y) in a single bilinear tap + single 4-tap grid load (halves both compile-time IR and dual-plane runtime ALU).
#define ASTC_EVAL_INFILL_PAIR(gridArr, isDual, tx, ty, bx, by, gw, gh, outW0, outW1)                  \
    if ((gw) == (bx) && (gh) == (by))                                                                 \
    {                                                                                                 \
        uint _pk = (gridArr)[(ty) * (gw) + (tx)].z;                                                   \
        (outW0) = _pk & 0xFFu;                                                                        \
        (outW1) = (isDual) ? ((_pk >> 8u) & 0xFFu) : (outW0);                                         \
    }                                                                                                 \
    else                                                                                              \
    {                                                                                                 \
        uint _js, _jt;                                                                                \
        uint4 _tw;                                                                                    \
        AstcComputeInfillTap((tx), (ty), (bx), (by), (gw), (gh), _js, _jt, _tw);                      \
        uint _js1 = min(_js + 1u, (gw) - 1u);                                                        \
        uint _jt1 = min(_jt + 1u, (gh) - 1u);                                                        \
        uint _top = _jt * (gw);                                                                      \
        uint _bottom = _jt1 * (gw);                                                                  \
        uint _v00 = (gridArr)[_top + _js].z;                                                          \
        uint _v10 = (gridArr)[_top + _js1].z;                                                         \
        uint _v01 = (gridArr)[_bottom + _js].z;                                                       \
        uint _v11 = (gridArr)[_bottom + _js1].z;                                                      \
        (outW0) = ((_v00 & 0xFFu) * _tw.x + (_v10 & 0xFFu) * _tw.y + (_v01 & 0xFFu) * _tw.z + (_v11 & 0xFFu) * _tw.w + 8u) >> 4u; \
        (outW1) = (isDual)                                                                            \
            ? ((((_v00 >> 8u) & 0xFFu) * _tw.x + ((_v10 >> 8u) & 0xFFu) * _tw.y + ((_v01 >> 8u) & 0xFFu) * _tw.z + ((_v11 >> 8u) & 0xFFu) * _tw.w + 8u) >> 4u) \
            : (outW0);                                                                                \
    }

#endif // ASTC_GPU_COLOR_HLSL

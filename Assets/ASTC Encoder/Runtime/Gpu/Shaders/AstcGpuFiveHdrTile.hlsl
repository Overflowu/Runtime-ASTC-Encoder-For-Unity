#ifndef ASTC_GPU_FIVE_HDR_TILE_HLSL
#define ASTC_GPU_FIVE_HDR_TILE_HLSL

#ifndef BLOCK_X
#define BLOCK_X 5u
#endif
#ifndef BLOCK_Y
#define BLOCK_Y 5u
#endif
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK

#include "AstcGpuBise.hlsl"

// ============================================================================
// ASTC 5x5 HDR Tile Shared Header (Stage 5B)
// Zero-LDS, zero dynamic indexing (IDX=0, IMMCB=0), zero countbits (SWAR only),
// zero bool across loops (uint 0u/1u flags only).
// ============================================================================

Texture2D<float4> _AstcSourceTex;
SamplerState sampler_LinearClamp;
RWTexture2D<uint4> _AstcDestTex;

#if defined(ASTC5H_USE_ERR_META)
RWTexture2D<uint> _AstcErrorTex;
RWTexture2D<uint4> _AstcBlockMeta;
#endif

uint _AstcSrcWidth;
uint _AstcSrcHeight;
uint _AstcMipLevel;
uint _AstcBlockCountX;
uint _AstcBlockCountY;
uint _AstcMode;
uint _AstcIsSRGB;
uint _AstcUseAlphaWeight;
uint _AstcQuality;
uint _AstcPassParam;

// ============================================================================
// 6-Instruction Exact Khronos ASTC LNS & Perceptual Weighting
// ============================================================================

float3 FloatToLns3_5(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    float3 hump = min(min(f * (2048.0 / 3.0) + 1.0, 129.0), 410.6 - f * 409.6);
    return e * 2048.0 + hump;
}

float3 FloatToLnsQuad3_5(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    return mad(e, 2048.0, mad(mad(-f, f, f), 540.0, 4.0));
}

float3 FloatToLnsFast3_5(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    return (float3)asuint(v) * (1.0 / 4096.0) - 229296.0;
}

#if defined(ASTC5H_USE_QUAD_LNS)
#define ASTC5H_TO_LNS(c) FloatToLnsQuad3_5(c)
#else
#define ASTC5H_TO_LNS(c) FloatToLns3_5(c)
#endif

float3 HdrPerceptWeight3(float3 lns)
{
    float3 t = saturate((lns - 10000.0) * (1.0 / 10000.0));
    return 0.08 + 0.92 * (t * t);
}

uint FloatToHalfU16_5(float x)
{
    float clamped = (x > 0.0) ? min(x, 65504.0) : 0.0;
    return f32tof16(clamped) & 0xFFFFu;
}

uint PopCount25_5H(uint v)
{
    v &= 0x1FFFFFFu;
    v = v - ((v >> 1u) & 0x55555555u);
    v = (v & 0x33333333u) + ((v >> 2u) & 0x33333333u);
    return (((v + (v >> 4u)) & 0x0F0F0F0Fu) * 0x01010101u) >> 24u;
}

void StoreBits2H(inout uint2 pr, uint bitOff, uint val)
{
    uint s = bitOff & 31u;
    if (bitOff < 32u)
    {
        pr.x |= val << s;
        if (s > 24u) pr.y |= val >> (32u - s);
    }
    else
    {
        pr.y |= val << s;
    }
}

void StoreBits4H(inout uint4 pr, uint bitOff, uint val)
{
    uint w = bitOff >> 5u;
    uint s = bitOff & 31u;
    if (w == 0u)      { pr.x |= val << s; if (s > 24u) pr.y |= val >> (32u - s); }
    else if (w == 1u) { pr.y |= val << s; if (s > 24u) pr.z |= val >> (32u - s); }
    else if (w == 2u) { pr.z |= val << s; if (s > 24u) pr.w |= val >> (32u - s); }
    else              { pr.w |= val << s; }
}

uint ReadBits4H(uint4 pr, uint bitOff, uint count)
{
    uint w = bitOff >> 5u;
    uint s = bitOff & 31u;
    uint lo = (w == 0u) ? pr.x : ((w == 1u) ? pr.y : ((w == 2u) ? pr.z : pr.w));
    uint hi = (w == 0u) ? pr.y : ((w == 1u) ? pr.z : ((w == 2u) ? pr.w : 0u));
    uint v = lo >> s;
    if (s + count > 32u) v |= hi << (32u - s);
    return v & ((1u << count) - 1u);
}

// Exact ASTC 5x5 hardware weight grid coordinate (Ds = 256 -> (p * 256 * (N-1) + 32) >> 6 == 4*p*(N-1))
uint GsCoord5H(uint p, uint N)
{
    return 4u * p * (N - 1u);
}

uint MapGridCoord5H(uint g, uint N)
{
    if (N == 5u) return g;
    if (N == 4u) return (g == 0u) ? 0u : ((g == 1u) ? 1u : ((g == 2u) ? 3u : 4u));
    if (N == 3u) return g * 2u;
    return g * 4u;
}

float3 SampleTileGridLns5(uint2 origin, uint2 last, float2 invSize, uint gx, uint gy, uint gxi, uint gyi)
{
    float3 res;
    if ((gx == 5u || gx == 3u || gx == 2u) && (gy == 5u || gy == 3u || gy == 2u))
    {
        uint sx = (gx == 5u) ? gxi : ((gx == 3u) ? (gxi * 2u) : (gxi * 4u));
        uint sy = (gy == 5u) ? gyi : ((gy == 3u) ? (gyi * 2u) : (gyi * 4u));
        uint2 p = min(origin + uint2(sx, sy), last);
        res = ASTC5H_TO_LNS(_AstcSourceTex.Load(int3(p, (int)_AstcMipLevel)).rgb);
    }
    else
    {
        float fx = (gx > 1u) ? ((float)gxi * 4.0 / (float)(gx - 1u)) : 2.0;
        float fy = (gy > 1u) ? ((float)gyi * 4.0 / (float)(gy - 1u)) : 2.0;
        float2 p = min((float2)origin + float2(fx, fy), (float2)last);
        res = ASTC5H_TO_LNS(_AstcSourceTex.SampleLevel(sampler_LinearClamp, (p + 0.5) * invSize, (float)_AstcMipLevel).rgb);
    }
    return res;
}

// ============================================================================
// Exact Centered Closed-Form Post-Refit SSE & Constrained CEM 7 LS Solver
// ============================================================================

uint EvalClosedFormSseH(
    float3 baseLns, float sCC, float3 s00, float3 s01, float3 s11, float3 r0, float3 r1,
    float3 u0, float3 u1)
{
    float3 a = (u0 - baseLns) * (1.0 / 16.0);
    float3 b = (u1 - baseLns) * (1.0 / 16.0);
    float sse = sCC
        - 2.0 * (dot(a, r0) + dot(b, r1))
        + dot(s00, a * a)
        + 2.0 * dot(s01, a * b)
        + dot(s11, b * b);
    return (uint)min(max(sse, 0.0), 4000000000.0);
}

void SolveCem7ConstrainedLsH(
    float3 baseLns, float3 s00, float3 s01, float3 s11, float3 r0, float3 r1,
    float3 fallback0, float3 fallback1,
    out float3 ref0, out float3 ref1)
{
    float3 sW = max(s00 + 2.0 * s01 + s11, 1e-5);
    float3 sU = s00 + s01;
    float3 sC = r0 + r1;
    float3 meanC = sC / sW;
    float3 meanU = sU / sW;
    float varU = dot(max(s00 - sU * meanU, 0.0), float3(1.0, 1.0, 1.0));
    float covUC = dot(r0 - sU * meanC, float3(1.0, 1.0, 1.0));

    if (varU > 1e-4)
    {
        if (covUC <= 0.0)
        {
            float sc = -covUC / varU;
            float3 hi = baseLns + (meanC + meanU * sc) * 16.0;
            float3 lo = hi - sc * 16.0;
            ref0 = clamp(lo, 0.0, 65535.0);
            ref1 = clamp(hi, 0.0, 65535.0);
        }
        else
        {
            float sc = covUC / varU;
            float3 hi = baseLns + (meanC + (1.0 - meanU) * sc) * 16.0;
            float3 lo = hi - sc * 16.0;
            ref0 = clamp(hi, 0.0, 65535.0);
            ref1 = clamp(lo, 0.0, 65535.0);
        }
    }
    else
    {
        ref0 = fallback0;
        ref1 = fallback1;
    }
}

void SolveUnconstrainedLsH(
    float3 baseLns, float3 s00, float3 s01, float3 s11, float3 r0, float3 r1,
    float3 fallback0, float3 fallback1,
    out float3 ref0, out float3 ref1)
{
    float3 det = s00 * s11 - s01 * s01;
    float3 safeDet = (det > 1e-4) ? det : float3(1.0, 1.0, 1.0);
    float3 e0 = clamp(baseLns + ((r0 * s11 - r1 * s01) / safeDet) * 16.0, 0.0, 65535.0);
    float3 e1 = clamp(baseLns + ((r1 * s00 - r0 * s01) / safeDet) * 16.0, 0.0, 65535.0);
    ref0 = (det > 1e-4) ? e0 : fallback0;
    ref1 = (det > 1e-4) ? e1 : fallback1;
}

// ============================================================================
// Exact Centered 3x3 PCA Principal Axis (3 Power Iterations)
// ============================================================================

void ComputePcaAxisHdr3(
    float3 sumD, float3 covDiag, float3 covOff, float invN,
    out float3 axis, out float lambda, out float3 varDiag)
{
    float3 mu = sumD * invN;
    float cRR = max(covDiag.x * invN - mu.x * mu.x, 0.0);
    float cGG = max(covDiag.y * invN - mu.y * mu.y, 0.0);
    float cBB = max(covDiag.z * invN - mu.z * mu.z, 0.0);
    float cRG = covOff.x * invN - mu.x * mu.y;
    float cRB = covOff.y * invN - mu.x * mu.z;
    float cGB = covOff.z * invN - mu.y * mu.z;
    varDiag = float3(cRR, cGG, cBB);

    float3 v = (cGG >= cRR && cGG >= cBB) ? float3(cRG, cGG, cGB)
             : ((cBB > cRR && cBB > cGG)  ? float3(cRB, cGB, cBB)
                                          : float3(cRR, cRG, cRB));
    float l0 = dot(v, v);
    v = (l0 > 1e-6) ? (v * rsqrt(l0)) : float3(0.57735027, 0.57735027, 0.57735027);

    [unroll] for (uint it = 0u; it < 3u; ++it)
    {
        float3 w = float3(
            cRR * v.x + cRG * v.y + cRB * v.z,
            cRG * v.x + cGG * v.y + cGB * v.z,
            cRB * v.x + cGB * v.y + cBB * v.z);
        float lw = dot(w, w);
        if (lw > 1e-6) v = w * rsqrt(lw);
    }

    if (v.x + v.y + v.z < 0.0) v = -v;
    axis = v;
    float3 Cv = float3(
        cRR * v.x + cRG * v.y + cRB * v.z,
        cRG * v.x + cGG * v.y + cGB * v.z,
        cRB * v.x + cGB * v.y + cBB * v.z);
    lambda = max(dot(v, Cv), 0.0);
}

// ============================================================================
// Block Metadata Packing (128-bit per tile: 12-bit LNS e0/e1, mean8, CCS, flags)
// ============================================================================

uint4 PackHdrMeta5(
    float3 e0Lns, float3 e1Lns, float3 meanLns,
    uint ccs, uint flags, float minCcsLns, float maxCcsLns)
{
    uint3 q0 = (uint3)clamp(floor(e0Lns * (1.0 / 16.0) + 0.5), 0.0, 4095.0);
    uint3 q1 = (uint3)clamp(floor(e1Lns * (1.0 / 16.0) + 0.5), 0.0, 4095.0);
    uint3 qm = (uint3)clamp(floor(meanLns * (1.0 / 256.0) + 0.5), 0.0, 255.0);
    uint cLo = (uint)clamp(floor(minCcsLns * (1.0 / 16.0) + 0.5), 0.0, 4095.0);
    uint cHi = (uint)clamp(floor(maxCcsLns * (1.0 / 16.0) + 0.5), 0.0, 4095.0);

    uint w0 = q0.r | (q0.g << 12u) | ((q0.b & 0xFFu) << 24u);
    uint w1 = ((q0.b >> 8u) & 0xFu) | (q1.r << 4u) | (q1.g << 16u) | ((q1.b & 0xFu) << 28u);
    uint w2 = ((q1.b >> 4u) & 0xFFu) | (qm.r << 8u) | (qm.g << 16u) | (qm.b << 24u);
    uint w3 = (ccs & 3u) | ((flags & 0x3Fu) << 2u) | (cLo << 8u) | (cHi << 20u);
    return uint4(w0, w1, w2, w3);
}

void UnpackHdrMeta5(
    uint4 meta,
    out float3 e0Lns, out float3 e1Lns, out float3 meanLns,
    out uint ccs, out uint flags, out float minCcsLns, out float maxCcsLns)
{
    uint3 q0 = uint3(
        meta.x & 0xFFFu,
        (meta.x >> 12u) & 0xFFFu,
        ((meta.x >> 24u) & 0xFFu) | ((meta.y & 0xFu) << 8u));
    uint3 q1 = uint3(
        (meta.y >> 4u) & 0xFFFu,
        (meta.y >> 16u) & 0xFFFu,
        ((meta.y >> 28u) & 0xFu) | ((meta.z & 0xFFu) << 4u));
    uint3 qm = uint3(
        (meta.z >> 8u) & 0xFFu,
        (meta.z >> 16u) & 0xFFu,
        (meta.z >> 24u) & 0xFFu);

    e0Lns = (float3)(q0 * 16u);
    e1Lns = (float3)(q1 * 16u);
    meanLns = (float3)(qm * 256u);
    ccs = meta.w & 3u;
    flags = (meta.w >> 2u) & 0x3Fu;
    minCcsLns = (float)(((meta.w >> 8u) & 0xFFFu) * 16u);
    maxCcsLns = (float)(((meta.w >> 20u) & 0xFFFu) * 16u);
}

// ============================================================================
// Scalar-Only HDR Endpoint Encoders & Exact Unpackers
// (CEM 11 Q256/Q128/Q64, CEM 7 Q256/Q128/Q96/Q64, CEM 14 Q256)
// ============================================================================

void PackHdrCem11Delta_5(
    uint majcomp, uint modeval,
    uint a, uint b0, uint b1, uint c, uint d0, uint d1,
    out uint4 v03, out uint2 v45)
{
    uint oh = 1u << modeval;
    uint bit0 = ((oh & 0xA4u) != 0u) ? ((a >> 9u) & 1u) : ((b0 >> 6u) & 1u);
    uint bit1 = ((oh & 0xA0u) != 0u) ? ((a >> 10u) & 1u) : (((oh & 0x04u) != 0u) ? ((c >> 6u) & 1u) : ((b1 >> 6u) & 1u));
    uint bit2 = ((oh & 0xC0u) != 0u) ? ((a >> 11u) & 1u)
              : (((oh & 0x20u) != 0u) ? ((c >> 7u) & 1u)
              : (((oh & 0x08u) != 0u) ? ((a >> 9u) & 1u)
              : (((oh & 0x12u) != 0u) ? ((b0 >> 7u) & 1u) : ((d0 >> 6u) & 1u))));
    uint bit3 = ((oh & 0xE8u) != 0u) ? ((c >> 6u) & 1u)
              : (((oh & 0x12u) != 0u) ? ((b1 >> 7u) & 1u) : ((d1 >> 6u) & 1u));
    uint bit4 = ((oh & 0x50u) != 0u) ? ((a >> 9u) & 1u) : ((d0 >> 5u) & 1u);
    uint bit5 = ((oh & 0x50u) != 0u) ? ((a >> 10u) & 1u) : ((d1 >> 5u) & 1u);

    uint v0 = a & 0xFFu;
    uint v1 = ((modeval & 1u) << 7u) | (((a >> 8u) & 1u) << 6u) | (c & 0x3Fu);
    uint v2 = (((modeval >> 1u) & 1u) << 7u) | (bit0 << 6u) | (b0 & 0x3Fu);
    uint v3 = (((modeval >> 2u) & 1u) << 7u) | (bit1 << 6u) | (b1 & 0x3Fu);
    uint v4 = ((majcomp & 1u) << 7u) | (bit2 << 6u) | (bit4 << 5u) | (d0 & 0x1Fu);
    uint v5 = (((majcomp >> 1u) & 1u) << 7u) | (bit3 << 6u) | (bit5 << 5u) | (d1 & 0x1Fu);
    v03 = uint4(v0, v1, v2, v3);
    v45 = uint2(v4, v5);
}

void UnpackHdrCem11_5(uint4 uq03, uint2 uq45, out float3 decLo, out float3 decHi)
{
    uint v0 = uq03.x, v1 = uq03.y, v2 = uq03.z, v3 = uq03.w, v4 = uq45.x, v5 = uq45.y;
    uint majcomp = ((v4 >> 7u) & 1u) | (((v5 >> 7u) & 1u) << 1u);
    if (majcomp == 3u)
    {
        decLo = float3((float)(v0 << 8u), (float)(v2 << 8u), (float)((v4 & 0x7Fu) << 9u));
        decHi = float3((float)(v1 << 8u), (float)(v3 << 8u), (float)((v5 & 0x7Fu) << 9u));
        return;
    }

    uint mv = ((v1 >> 7u) & 1u) | (((v2 >> 7u) & 1u) << 1u) | (((v3 >> 7u) & 1u) << 2u);
    uint a  = v0 | (((v1 >> 6u) & 1u) << 8u);
    uint c  = v1 & 0x3Fu;
    uint b0 = v2 & 0x3Fu;
    uint b1 = v3 & 0x3Fu;
    uint d0 = v4 & 0x1Fu;
    uint d1 = v5 & 0x1Fu;
    uint bit0 = (v2 >> 6u) & 1u;
    uint bit1 = (v3 >> 6u) & 1u;
    uint bit2 = (v4 >> 6u) & 1u;
    uint bit3 = (v5 >> 6u) & 1u;
    uint bit4 = (v4 >> 5u) & 1u;
    uint bit5 = (v5 >> 5u) & 1u;

    uint oh = 1u << mv;
    if ((oh & 0xA4u) != 0u) a |= (bit0 << 9u);  else b0 |= (bit0 << 6u);
    if ((oh & 0xA0u) != 0u) a |= (bit1 << 10u); else if ((oh & 0x04u) != 0u) c |= (bit1 << 6u); else b1 |= (bit1 << 6u);
    if ((oh & 0xC0u) != 0u) a |= (bit2 << 11u);
    else if ((oh & 0x20u) != 0u) c |= (bit2 << 7u);
    else if ((oh & 0x08u) != 0u) a |= (bit2 << 9u);
    else if ((oh & 0x12u) != 0u) b0 |= (bit2 << 7u);
    else d0 |= (bit2 << 6u);

    if ((oh & 0xE8u) != 0u) c |= (bit3 << 6u);
    else if ((oh & 0x12u) != 0u) b1 |= (bit3 << 7u);
    else d1 |= (bit3 << 6u);

    if ((oh & 0x50u) != 0u) { a |= (bit4 << 9u); a |= (bit5 << 10u); }
    else                    { d0 |= (bit4 << 5u); d1 |= (bit5 << 5u); }

    uint sh = (mv >> 1u) ^ 3u;
    uint db = (mv == 0u || mv == 2u) ? 7u : ((mv == 4u || mv == 6u) ? 5u : 6u);
    uint signBit = 1u << (db - 1u);
    int sd0 = ((d0 & signBit) != 0u) ? ((int)d0 - (int)(1u << db)) : (int)d0;
    int sd1 = ((d1 & signBit) != 0u) ? ((int)d1 - (int)(1u << db)) : (int)d1;

    int ia  = (int)(a << sh);
    int ib0 = (int)(b0 << sh);
    int ib1 = (int)(b1 << sh);
    int ic  = (int)(c << sh);
    int id0 = sd0 * (int)(1u << sh);
    int id1 = sd1 * (int)(1u << sh);

    int3 p1 = clamp(int3(ia, ia - ib0, ia - ib1), 0, 4095);
    int3 p0 = clamp(int3(ia - ic, ia - ib0 - ic - id0, ia - ib1 - ic - id1), 0, 4095);
    int3 r0 = (majcomp == 0u) ? p0 : ((majcomp == 1u) ? p0.grb : p0.bgr);
    int3 r1 = (majcomp == 0u) ? p1 : ((majcomp == 1u) ? p1.grb : p1.bgr);
    decLo = (float3)(r0 << 4);
    decHi = (float3)(r1 << 4);
}

void EncodeHdrCem11_8Bit(
    float3 inE0, float3 inE1,
    out uint4 v03, out uint2 v45,
    out float3 uq0Lns, out float3 uq1Lns,
    out uint flip)
{
    float3 e0 = clamp(inE0, 0.0, 65535.0);
    float3 e1 = clamp(inE1, 0.0, 65535.0);
    float m0 = max(e0.r, max(e0.g, e0.b));
    float m1 = max(e1.r, max(e1.g, e1.b));
    flip = (m0 > m1) ? 1u : 0u;
    float3 lo = (flip != 0u) ? e1 : e0;
    float3 hi = (flip != 0u) ? e0 : e1;

    uint b0 = (uint)clamp(floor(lo.r * (1.0 / 256.0) + 0.5), 0.0, 255.0);
    uint b1 = (uint)clamp(floor(hi.r * (1.0 / 256.0) + 0.5), 0.0, 255.0);
    uint b2 = (uint)clamp(floor(lo.g * (1.0 / 256.0) + 0.5), 0.0, 255.0);
    uint b3 = (uint)clamp(floor(hi.g * (1.0 / 256.0) + 0.5), 0.0, 255.0);
    uint b4 = (uint)clamp(floor(lo.b * (1.0 / 512.0) + 0.5), 0.0, 127.0);
    uint b5 = (uint)clamp(floor(hi.b * (1.0 / 512.0) + 0.5), 0.0, 127.0);

    v03 = uint4(b0, b1, b2, b3);
    v45 = uint2(128u | b4, 128u | b5);
    float3 decLo = float3((float)(b0 << 8u), (float)(b2 << 8u), (float)(b4 << 9u));
    float3 decHi = float3((float)(b1 << 8u), (float)(b3 << 8u), (float)(b5 << 9u));
    float3 dl = decLo - lo;
    float3 dh = decHi - hi;
    float bestErr = dot(dl, dl) + dot(dh, dh);

    uint majcomp = (hi.g >= hi.r && hi.g >= hi.b) ? 1u
                 : ((hi.b > hi.r && hi.b > hi.g) ? 2u : 0u);
    float3 s0F = (majcomp == 0u) ? lo : ((majcomp == 1u) ? lo.grb : lo.bgr);
    float3 s1F = (majcomp == 0u) ? hi : ((majcomp == 1u) ? hi.grb : hi.bgr);

    float3 e0_12 = s0F * (1.0 / 16.0);
    float3 e1_12 = s1F * (1.0 / 16.0);
    float cmax = max(e1_12.r - e1_12.g, e1_12.r - e1_12.b);
    float sp = e1_12.r - e0_12.r;
    float sl0 = (e0_12.r - e0_12.g) - (e1_12.r - e1_12.g);
    float sl1 = (e0_12.r - e0_12.b) - (e1_12.r - e1_12.b);
    float slMin = min(sl0, sl1);
    float slMax = max(sl0, sl1);
    uint modeMask = 0u;
    if (sp >= 0.0)
    {
        if (cmax <= 62.0   && sp <= 126.0 && slMin >= -31.0  && slMax <= 30.0)  modeMask |= 128u;
        if (cmax <= 126.0  && sp <= 126.0 && slMin >= -15.0  && slMax <= 14.0)  modeMask |= 64u;
        if (cmax <= 124.0  && sp <= 508.0 && slMin >= -62.0  && slMax <= 60.0)  modeMask |= 32u;
        if (cmax <= 508.0  && sp <= 124.0 && slMin >= -30.0  && slMax <= 28.0)  modeMask |= 16u;
        if (cmax <= 504.0  && sp <= 504.0 && slMin >= -124.0 && slMax <= 120.0) modeMask |= 8u;
        if (cmax <= 248.0  && sp <= 504.0 && slMin >= -252.0 && slMax <= 248.0) modeMask |= 4u;
        if (cmax <= 2032.0 && sp <= 496.0 && slMin >= -248.0 && slMax <= 240.0) modeMask |= 2u;
        if (cmax <= 1008.0 && sp <= 496.0 && slMin >= -504.0 && slMax <= 496.0) modeMask |= 1u;
    }

    if (modeMask != 0u)
    {
        uint mv = (uint)firstbithigh(modeMask);
        uint sh = (mv >> 1u) ^ 3u;
        uint db = (mv == 0u || mv == 2u) ? 7u : ((mv == 4u || mv == 6u) ? 5u : 6u);

        float invStep = rcp((float)(16u << sh));
        int limA = (int)((1u << (12u - sh)) - 1u);
        int aS   = min(limA, (int)floor(s1F.r * invStep + 0.5));
        int g1S  = min(aS,   (int)floor(s1F.g * invStep + 0.5));
        int b1S_ = min(aS,   (int)floor(s1F.b * invStep + 0.5));
        int r0S  = min(aS,   (int)floor(s0F.r * invStep + 0.5));
        int g0S  = (int)floor(s0F.g * invStep + 0.5);
        int b0S_ = (int)floor(s0F.b * invStep + 0.5);
        int b0S  = aS - g1S;
        int b1S  = aS - b1S_;
        int cS   = aS - r0S;
        int d0S  = (r0S - g0S) - b0S;
        int d1S  = (r0S - b0S_) - b1S;

        int ia  = aS << (int)sh;
        int ib0 = b0S << (int)sh;
        int ib1 = b1S << (int)sh;
        int ic  = cS << (int)sh;
        int id0 = d0S * (int)(1u << sh);
        int id1 = d1S * (int)(1u << sh);

        int3 p1 = clamp(int3(ia, ia - ib0, ia - ib1), 0, 4095);
        int3 p0 = clamp(int3(ia - ic, ia - ib0 - ic - id0, ia - ib1 - ic - id1), 0, 4095);
        int3 r0 = (majcomp == 0u) ? p0 : ((majcomp == 1u) ? p0.grb : p0.bgr);
        int3 r1 = (majcomp == 0u) ? p1 : ((majcomp == 1u) ? p1.grb : p1.bgr);
        float3 dLo = (float3)(r0 << 4);
        float3 dHi = (float3)(r1 << 4);
        float3 eL = dLo - lo;
        float3 eH = dHi - hi;
        if (dot(eL, eL) + dot(eH, eH) < bestErr)
        {
            decLo = dLo;
            decHi = dHi;
            uint dMask = (1u << db) - 1u;
            PackHdrCem11Delta_5(
                majcomp, mv,
                (uint)aS, (uint)b0S, (uint)b1S, (uint)cS,
                ((uint)d0S) & dMask, ((uint)d1S) & dMask,
                v03, v45);
        }
    }

    uq0Lns = (flip != 0u) ? decHi : decLo;
    uq1Lns = (flip != 0u) ? decLo : decHi;
}

uint QuantPow2PreserveTop2_5(uint v, uint epBits, out uint uq)
{
    uint maxQ = (1u << epBits) - 1u;
    uint q = (v * maxQ + 127u) / 255u;
    uint loBits = epBits - 2u;
    uint baseQ = (v >> 6u) << loBits;
    q = clamp(q, baseQ, baseQ + ((1u << loBits) - 1u));
    uq = (q << (8u - epBits)) | (q >> (2u * epBits - 8u));
    return q;
}

uint QuantPow2PreserveTop3_5(uint v, uint epBits, out uint uq)
{
    uint maxQ = (1u << epBits) - 1u;
    uint q = (v * maxQ + 127u) / 255u;
    uint loBits = epBits - 3u;
    uint baseQ = (v >> 5u) << loBits;
    q = clamp(q, baseQ, baseQ + ((1u << loBits) - 1u));
    uq = (q << (8u - epBits)) | (q >> (2u * epBits - 8u));
    return q;
}

void EncodeHdrCem11_Pow2Quant(
    float3 inE0, float3 inE1, uint epBits,
    out uint4 qc03, out uint2 qc45,
    out float3 uq0Lns, out float3 uq1Lns,
    out uint flip)
{
    uint4 v03; uint2 v45; float3 tmp0, tmp1;
    EncodeHdrCem11_8Bit(inE0, inE1, v03, v45, tmp0, tmp1, flip);

    uint maxQ = (1u << epBits) - 1u;
    uint4 uq03; uint2 uq45;
    qc03.x = (v03.x * maxQ + 127u) / 255u;
    uq03.x = (qc03.x << (8u - epBits)) | (qc03.x >> (2u * epBits - 8u));
    qc03.y = QuantPow2PreserveTop2_5(v03.y, epBits, uq03.y);
    qc03.z = QuantPow2PreserveTop2_5(v03.z, epBits, uq03.z);
    qc03.w = QuantPow2PreserveTop2_5(v03.w, epBits, uq03.w);
    qc45.x = QuantPow2PreserveTop3_5(v45.x, epBits, uq45.x);
    qc45.y = QuantPow2PreserveTop3_5(v45.y, epBits, uq45.y);

    float3 decLo, decHi;
    UnpackHdrCem11_5(uq03, uq45, decLo, decHi);
    uq0Lns = (flip != 0u) ? decHi : decLo;
    uq1Lns = (flip != 0u) ? decLo : decHi;
}

uint SafeQ192Top2_5(uint v)
{
    uint lo = v & 63u;
    uint r = v;
    if (lo == 0u && v >= 64u) r = v + 1u;
    else if (lo == 63u && v < 192u) r = v - 1u;
    return r;
}

uint SafeQ192Top3_5(uint v)
{
    uint lo = v & 31u;
    uint r = v;
    if (lo == 0u && v >= 32u) r = v + 1u;
    else if (lo == 31u && v < 224u) r = v - 1u;
    return r;
}

void EncodeHdrCem11_Q192(
    float3 inE0, float3 inE1,
    out uint4 qc03, out uint2 qc45,
    out float3 uq0Lns, out float3 uq1Lns,
    out uint flip)
{
    uint4 v03; uint2 v45; float3 tmp0, tmp1;
    EncodeHdrCem11_8Bit(inE0, inE1, v03, v45, tmp0, tmp1, flip);

    uint4 uq03; uint2 uq45;
    qc03.x = AstcQuantizeColor(v03.x, ASTC_QUANT_192, uq03.x);
    qc03.y = AstcQuantizeColor(SafeQ192Top2_5(v03.y), ASTC_QUANT_192, uq03.y);
    qc03.z = AstcQuantizeColor(SafeQ192Top2_5(v03.z), ASTC_QUANT_192, uq03.z);
    qc03.w = AstcQuantizeColor(SafeQ192Top2_5(v03.w), ASTC_QUANT_192, uq03.w);
    qc45.x = AstcQuantizeColor(SafeQ192Top3_5(v45.x), ASTC_QUANT_192, uq45.x);
    qc45.y = AstcQuantizeColor(SafeQ192Top3_5(v45.y), ASTC_QUANT_192, uq45.y);

    float3 decLo, decHi;
    UnpackHdrCem11_5(uq03, uq45, decLo, decHi);
    uq0Lns = (flip != 0u) ? decHi : decLo;
    uq1Lns = (flip != 0u) ? decLo : decHi;
}

#if defined(F5HO_ONLY) || defined(F5HM_BIG) || defined(F5HM_SMALL)
void EncodeHdrCem11_CodeOnly_Fast(
    float3 inE0, float3 inE1,
    out uint4 v03, out uint2 v45,
    out uint flip)
{
    float3 e0 = clamp(inE0, 0.0, 65535.0);
    float3 e1 = clamp(inE1, 0.0, 65535.0);
    float m0 = max(e0.r, max(e0.g, e0.b));
    float m1 = max(e1.r, max(e1.g, e1.b));
    flip = (m0 > m1) ? 1u : 0u;
    float3 lo = (flip != 0u) ? e1 : e0;
    float3 hi = (flip != 0u) ? e0 : e1;

    uint majcomp = (hi.g >= hi.r && hi.g >= hi.b) ? 1u
                 : ((hi.b > hi.r && hi.b > hi.g) ? 2u : 0u);
    float3 s0F = (majcomp == 0u) ? lo : ((majcomp == 1u) ? lo.grb : lo.bgr);
    float3 s1F = (majcomp == 0u) ? hi : ((majcomp == 1u) ? hi.grb : hi.bgr);

    float3 e0_12 = s0F * (1.0 / 16.0);
    float3 e1_12 = s1F * (1.0 / 16.0);
    float cmax = max(e1_12.r - e1_12.g, e1_12.r - e1_12.b);
    float sp = e1_12.r - e0_12.r;
    float sl0 = (e0_12.r - e0_12.g) - (e1_12.r - e1_12.g);
    float sl1 = (e0_12.r - e0_12.b) - (e1_12.r - e1_12.b);
    float slMin = min(sl0, sl1);
    float slMax = max(sl0, sl1);
    uint modeMask = 0u;
    if (sp >= 0.0)
    {
        if (cmax <= 62.0   && sp <= 126.0 && slMin >= -31.0  && slMax <= 30.0)  modeMask |= 128u;
        if (cmax <= 126.0  && sp <= 126.0 && slMin >= -15.0  && slMax <= 14.0)  modeMask |= 64u;
        if (cmax <= 124.0  && sp <= 508.0 && slMin >= -62.0  && slMax <= 60.0)  modeMask |= 32u;
        if (cmax <= 508.0  && sp <= 124.0 && slMin >= -30.0  && slMax <= 28.0)  modeMask |= 16u;
        if (cmax <= 504.0  && sp <= 504.0 && slMin >= -124.0 && slMax <= 120.0) modeMask |= 8u;
        if (cmax <= 248.0  && sp <= 504.0 && slMin >= -252.0 && slMax <= 248.0) modeMask |= 4u;
        if (cmax <= 2032.0 && sp <= 496.0 && slMin >= -248.0 && slMax <= 240.0) modeMask |= 2u;
        if (cmax <= 1008.0 && sp <= 496.0 && slMin >= -504.0 && slMax <= 496.0) modeMask |= 1u;
    }

    if (modeMask != 0u)
    {
        uint mv = (uint)firstbithigh(modeMask);
        uint sh = (mv >> 1u) ^ 3u;
        uint db = (mv == 0u || mv == 2u) ? 7u : ((mv == 4u || mv == 6u) ? 5u : 6u);

        float invStep = rcp((float)(16u << sh));
        int limA = (int)((1u << (12u - sh)) - 1u);
        int aS   = min(limA, (int)floor(s1F.r * invStep + 0.5));
        int g1S  = min(aS,   (int)floor(s1F.g * invStep + 0.5));
        int b1S_ = min(aS,   (int)floor(s1F.b * invStep + 0.5));
        int r0S  = min(aS,   (int)floor(s0F.r * invStep + 0.5));
        int g0S  = (int)floor(s0F.g * invStep + 0.5);
        int b0S_ = (int)floor(s0F.b * invStep + 0.5);
        int b0S  = aS - g1S;
        int b1S  = aS - b1S_;
        int cS   = aS - r0S;
        int d0S  = (r0S - g0S) - b0S;
        int d1S  = (r0S - b0S_) - b1S;

        uint dMask = (1u << db) - 1u;
        PackHdrCem11Delta_5(
            majcomp, mv,
            (uint)aS, (uint)b0S, (uint)b1S, (uint)cS,
            ((uint)d0S) & dMask, ((uint)d1S) & dMask,
            v03, v45);
    }
    else
    {
        uint b0 = (uint)clamp(floor(lo.r * (1.0 / 256.0) + 0.5), 0.0, 255.0);
        uint b1 = (uint)clamp(floor(hi.r * (1.0 / 256.0) + 0.5), 0.0, 255.0);
        uint b2 = (uint)clamp(floor(lo.g * (1.0 / 256.0) + 0.5), 0.0, 255.0);
        uint b3 = (uint)clamp(floor(hi.g * (1.0 / 256.0) + 0.5), 0.0, 255.0);
        uint b4 = (uint)clamp(floor(lo.b * (1.0 / 512.0) + 0.5), 0.0, 127.0);
        uint b5 = (uint)clamp(floor(hi.b * (1.0 / 512.0) + 0.5), 0.0, 127.0);
        v03 = uint4(b0, b1, b2, b3);
        v45 = uint2(128u | b4, 128u | b5);
    }
}
#endif

void UnpackHdrCem7_5(uint4 uq, out float3 decLow, out float3 decHigh)
{
    uint v0 = uq.x, v1 = uq.y, v2 = uq.z, v3 = uq.w;
    uint modeval = ((v0 & 0xC0u) >> 6u) | ((v1 & 0x80u) >> 5u) | ((v2 & 0x80u) >> 4u);
    uint mode = ((modeval & 0xCu) != 0xCu) ? (modeval & 3u) : ((modeval != 15u) ? 4u : 5u);
    uint majcomp = ((modeval & 0xCu) != 0xCu) ? (modeval >> 2u) : ((modeval != 15u) ? (modeval & 3u) : 0u);

    uint r = v0 & 0x3Fu;
    uint g = v1 & 0x1Fu;
    uint b = v2 & 0x1Fu;
    uint sc = v3 & 0x1Fu;
    uint b0 = (v1 >> 6u) & 1u, b1 = (v1 >> 5u) & 1u;
    uint b2 = (v2 >> 6u) & 1u, b3 = (v2 >> 5u) & 1u;
    uint b4 = (v3 >> 7u) & 1u, b5 = (v3 >> 6u) & 1u, b6 = (v3 >> 5u) & 1u;

    uint sh = 1u;
    if (mode == 0u)
    {
        r |= (b4 << 6u) | (b2 << 7u) | (b1 << 8u) | (b0 << 9u) | (b3 << 10u);
        sc |= (b6 << 5u) | (b5 << 6u);
        sh = 1u;
    }
    else if (mode == 1u)
    {
        r |= (b4 << 6u) | (b2 << 7u) | (b0 << 8u) | (b6 << 9u) | (b5 << 10u);
        g |= (b1 << 5u); b |= (b3 << 5u);
        sh = 1u;
    }
    else if (mode == 2u)
    {
        r |= (b3 << 6u) | (b2 << 7u) | (b1 << 8u) | (b0 << 9u);
        sc |= (b6 << 5u) | (b5 << 6u) | (b4 << 7u);
        sh = 2u;
    }
    else if (mode == 3u)
    {
        r |= (b4 << 6u) | (b2 << 7u) | (b0 << 8u);
        g |= (b1 << 5u); b |= (b3 << 5u);
        sc |= (b6 << 5u) | (b5 << 6u);
        sh = 3u;
    }
    else if (mode == 4u)
    {
        r |= (b4 << 6u) | (b5 << 7u);
        g |= (b1 << 5u) | (b0 << 6u);
        b |= (b3 << 5u) | (b2 << 6u);
        sc |= (b6 << 5u);
        sh = 4u;
    }
    else
    {
        r |= (b4 << 6u);
        g |= (b1 << 5u) | (b0 << 6u);
        b |= (b3 << 5u) | (b2 << 6u);
        sc |= (b6 << 5u) | (b5 << 6u);
        sh = 5u;
    }

    int ir = (int)r;
    int ig = (mode != 5u) ? max(0, ir - (int)g) : (int)g;
    int ib = (mode != 5u) ? max(0, ir - (int)b) : (int)b;
    int3 rgb = (majcomp == 0u) ? int3(ir, ig, ib)
             : ((majcomp == 1u) ? int3(ig, ir, ib) : int3(ib, ig, ir));
    float step = (float)(16u << sh);
    decHigh = clamp((float3)rgb * step, 0.0, 65535.0);
    decLow  = clamp(decHigh - (float)sc * step, 0.0, 65535.0);
}

void SelectHdrCem7Raw_5(
    float3 low, float3 high,
    out uint4 rawC, out float3 decLow, out float3 decHigh)
{
    float span = max(0.0, dot(high - low, 1.0 / 3.0));
    float3 optHigh = clamp(0.5 * (high + low + span), 0.0, 65535.0);
    float majVal = max(optHigh.r, max(optHigh.g, optHigh.b));
    float maxDiff = max(majVal - optHigh.r, max(majVal - optHigh.g, majVal - optHigh.b));

    uint mode = (maxDiff <= 992.0   && span <= 4064.0)  ? 0u
              : ((maxDiff <= 2016.0 && span <= 992.0)   ? 1u
              : ((maxDiff <= 1984.0 && span <= 16320.0) ? 2u
              : ((maxDiff <= 8064.0 && span <= 16256.0) ? 3u
              : ((maxDiff <= 32512.0 && span <= 16128.0) ? 4u : 5u))));

    uint sh = max(mode, 1u);
    int step = (int)(16u << sh);
    int br = 12 - (int)sh;
    int bg = (mode == 0u || mode == 2u) ? 5 : ((mode == 1u || mode == 3u) ? 6 : 7);
    int bb = (mode == 1u) ? 5 : ((mode == 4u) ? 6 : ((mode == 2u) ? 8 : 7));
    int3 limits = (1 << int3(br, bg, bb)) - 1;
    float invStep = rcp((float)step);
    int3 rgb = (int3)clamp(floor(optHigh * invStep + 0.5), 0.0, (float)limits.r);
    uint major = (mode == 5u || (rgb.r >= rgb.g && rgb.r >= rgb.b)) ? 0u :
        ((rgb.g >= rgb.b) ? 1u : 2u);
    int3 reordered = (major == 0u) ? rgb : ((major == 1u) ? rgb.grb : rgb.bgr);
    int r = reordered.r;
    int g = (mode == 5u) ? reordered.g : min(r - reordered.g, limits.g);
    int b = (mode == 5u) ? reordered.b : min(r - reordered.b, limits.g);
    int scale = (int)clamp(floor(span * invStep + 0.5), 0.0, (float)limits.b);

    int3 decReo = (mode == 5u) ? int3(r, g, b) : int3(r, r - g, r - b);
    int3 decRgb = (major == 0u) ? decReo : ((major == 1u) ? decReo.grb : decReo.bgr);
    decHigh = (float3)(decRgb * step);
    decLow  = max(0.0, decHigh - (float)(scale * step));

    uint format = (mode < 4u) ? (mode | (major << 2u)) : ((mode == 4u) ? (12u | major) : 15u);
    uint bit0 = (mode == 0u || mode == 2u) ? (uint)r >> 9u : ((mode == 1u || mode == 3u) ? (uint)r >> 8u : (uint)g >> 6u);
    uint bit1 = (mode == 0u || mode == 2u) ? (uint)r >> 8u : (uint)g >> 5u;
    uint bit2 = (mode <= 3u) ? (uint)r >> 7u : (uint)b >> 6u;
    uint bit3 = (mode == 0u) ? (uint)r >> 10u : ((mode == 2u) ? (uint)r >> 6u : (uint)b >> 5u);
    uint bit4 = (mode == 2u) ? (uint)scale >> 7u : (uint)r >> 6u;
    uint bit5 = (mode == 1u) ? (uint)r >> 10u : ((mode == 4u) ? (uint)r >> 7u : (uint)scale >> 6u);
    uint bit6 = (mode == 1u) ? (uint)r >> 9u : (uint)scale >> 5u;
    rawC = uint4(
        ((uint)r & 63u) | ((format & 3u) << 6u),
        ((uint)g & 31u) | ((bit0 & 1u) << 6u) | ((bit1 & 1u) << 5u) | ((format & 4u) << 5u),
        ((uint)b & 31u) | ((bit2 & 1u) << 6u) | ((bit3 & 1u) << 5u) | ((format & 8u) << 4u),
        ((uint)scale & 31u) | ((bit4 & 1u) << 7u) | ((bit5 & 1u) << 6u) | ((bit6 & 1u) << 5u));
}

uint SafeQ96C0(uint v)
{
    uint lo = v & 63u;
    uint r = v;
    if (lo == 63u && v < 192u) r = v - 1u;
    else if (lo == 0u && v >= 160u) r = v + 1u;
    return r;
}

uint SafeQ96E0(uint v)
{
    uint lo = v & 31u;
    uint r = v;
    if (lo == 31u && v < 224u) r = v - 1u;
    else if (lo == 0u && v >= 160u) r = v + 1u;
    return r;
}

void EncodeHdrCem7_8Bit(
    float3 inE0, float3 inE1,
    out uint4 codes,
    out float3 uq0Lns, out float3 uq1Lns,
    out uint flip)
{
    float3 e0 = clamp(inE0, 0.0, 65535.0);
    float3 e1 = clamp(inE1, 0.0, 65535.0);
    flip = (dot(e0, float3(1.0, 1.0, 1.0)) > dot(e1, float3(1.0, 1.0, 1.0))) ? 1u : 0u;
    float3 low  = (flip != 0u) ? e1 : e0;
    float3 high = (flip != 0u) ? e0 : e1;

    float3 decLow, decHigh;
    SelectHdrCem7Raw_5(low, high, codes, decLow, decHigh);
    uq0Lns = (flip != 0u) ? decHigh : decLow;
    uq1Lns = (flip != 0u) ? decLow : decHigh;
}

void EncodeHdrCem7_8Bit_CodeOnly(
    float3 inE0, float3 inE1,
    out uint4 codes,
    out uint flip)
{
    float3 e0 = clamp(inE0, 0.0, 65535.0);
    float3 e1 = clamp(inE1, 0.0, 65535.0);
    flip = (dot(e0, float3(1.0, 1.0, 1.0)) > dot(e1, float3(1.0, 1.0, 1.0))) ? 1u : 0u;
    float3 low  = (flip != 0u) ? e1 : e0;
    float3 high = (flip != 0u) ? e0 : e1;

    float3 decLow, decHigh;
    SelectHdrCem7Raw_5(low, high, codes, decLow, decHigh);
}

void EncodeHdrCem7_Q96(
    float3 inE0, float3 inE1,
    out uint4 qCodes,
    out float3 uq0Lns, out float3 uq1Lns,
    out uint flip)
{
    float3 e0 = clamp(inE0, 0.0, 65535.0);
    float3 e1 = clamp(inE1, 0.0, 65535.0);
    flip = (dot(e0, float3(1.0, 1.0, 1.0)) > dot(e1, float3(1.0, 1.0, 1.0))) ? 1u : 0u;
    float3 low  = (flip != 0u) ? e1 : e0;
    float3 high = (flip != 0u) ? e0 : e1;

    uint4 bestRaw; float3 tmpLo, tmpHi;
    SelectHdrCem7Raw_5(low, high, bestRaw, tmpLo, tmpHi);

    uint4 qc, uq;
    qc.x = AstcQuantizeColor(SafeQ96C0(bestRaw.x), ASTC_QUANT_96, uq.x);
    qc.y = AstcQuantizeColor(SafeQ96E0(bestRaw.y), ASTC_QUANT_96, uq.y);
    qc.z = AstcQuantizeColor(SafeQ96E0(bestRaw.z), ASTC_QUANT_96, uq.z);
    qc.w = AstcQuantizeColor(SafeQ96E0(bestRaw.w), ASTC_QUANT_96, uq.w);

    float3 decLow, decHigh;
    UnpackHdrCem7_5(uq, decLow, decHigh);
    qCodes = qc;
    uq0Lns = (flip != 0u) ? decHigh : decLow;
    uq1Lns = (flip != 0u) ? decLow : decHigh;
}

void EncodeHdrCem7_Pow2Quant(
    float3 inE0, float3 inE1, uint epBits,
    out uint4 qCodes,
    out float3 uq0Lns, out float3 uq1Lns,
    out uint flip)
{
    float3 e0 = clamp(inE0, 0.0, 65535.0);
    float3 e1 = clamp(inE1, 0.0, 65535.0);
    flip = (dot(e0, float3(1.0, 1.0, 1.0)) > dot(e1, float3(1.0, 1.0, 1.0))) ? 1u : 0u;
    float3 low  = (flip != 0u) ? e1 : e0;
    float3 high = (flip != 0u) ? e0 : e1;

    uint4 rawC; float3 decLow, decHigh;
    SelectHdrCem7Raw_5(low, high, rawC, decLow, decHigh);
    if (epBits >= 8u)
    {
        qCodes = rawC;
        uq0Lns = (flip != 0u) ? decHigh : decLow;
        uq1Lns = (flip != 0u) ? decLow : decHigh;
        return;
    }

    uint maxQ = (1u << epBits) - 1u;
    uint4 qc, uq;
    // Preserve top 2 bits of rawC.x (format[1:0]) and top 3 bits of rawC.yzw (format[3:2] & bit0..bit6)
    uint loX = epBits - 2u;
    uint bx = (rawC.x >> 6u) << loX;
    qc.x = clamp((rawC.x * maxQ + 127u) / 255u, bx, bx + ((1u << loX) - 1u));
    uq.x = (qc.x << (8u - epBits)) | (qc.x >> (2u * epBits - 8u));
    qc.y = QuantPow2PreserveTop3_5(rawC.y, epBits, uq.y);
    qc.z = QuantPow2PreserveTop3_5(rawC.z, epBits, uq.z);
    qc.w = QuantPow2PreserveTop3_5(rawC.w, epBits, uq.w);

    UnpackHdrCem7_5(uq, decLow, decHigh);
    qCodes = qc;
    uq0Lns = (flip != 0u) ? decHigh : decLow;
    uq1Lns = (flip != 0u) ? decLow : decHigh;
}

void EncodeHdrCem14_8Bit(
    float3 inE0, float3 inE1, float a0_255, float a1_255,
    out uint4 v03, out uint4 v47,
    out float4 uq0, out float4 uq1,
    out uint flip)
{
    uint2 v45;
    float3 u0Rgb, u1Rgb;
    EncodeHdrCem11_8Bit(inE0, inE1, v03, v45, u0Rgb, u1Rgb, flip);
    float loA = (flip != 0u) ? a1_255 : a0_255;
    float hiA = (flip != 0u) ? a0_255 : a1_255;
    uint qa0 = (uint)clamp(floor(loA + 0.5), 0.0, 255.0);
    uint qa1 = (uint)clamp(floor(hiA + 0.5), 0.0, 255.0);
    v47 = uint4(v45.x, v45.y, qa0, qa1);
    uq0 = float4(u0Rgb, (flip != 0u) ? (float)qa1 : (float)qa0);
    uq1 = float4(u1Rgb, (flip != 0u) ? (float)qa0 : (float)qa1);
}

// ============================================================================
// Weight Quantization, Packing & Block Finalizers (All uint — ZERO bool across loops)
// ============================================================================

uint FastQuant5H(float w, uint wq)
{
    uint res = 0u;
    if      (wq == ASTC_QUANT_2)  res = (w >= 32.0) ? 1u : 0u;
    else if (wq == ASTC_QUANT_3)  res = (w < 16.0) ? 0u : ((w < 48.0) ? 1u : 2u);
    else if (wq == ASTC_QUANT_4)  res = (w < 11.0) ? 0u : ((w < 32.0) ? 1u : ((w < 54.0) ? 2u : 3u));
    else if (wq == ASTC_QUANT_5)  res = min((uint)((w + 8.0) * 0.0625), 4u);
    else if (wq == ASTC_QUANT_6)  res = (w < 6.0) ? 0u : ((w < 19.0) ? 1u : ((w < 32.0) ? 2u : ((w < 45.0) ? 3u : ((w < 58.0) ? 4u : 5u))));
    else if (wq == ASTC_QUANT_8)  res = (w < 32.0) ? min((uint)((w + 4.5) * (1.0 / 9.0)), 3u) : min((uint)((w + 3.5) * (1.0 / 9.0)), 7u);
#if defined(ASTC5H_USE_Q10)
    else if (wq == ASTC_QUANT_10) res = (w < 32.0) ? min((uint)((w + 3.5) * (1.0 / 7.0)), 4u) : min((uint)((w + 2.5) * (1.0 / 7.0)), 9u);
#endif
#if defined(ASTC5H_USE_Q12)
    else if (wq == ASTC_QUANT_12) res = (w < 32.0) ? min((uint)((w + 3.0) * (1.0 / 5.8)), 5u) : (11u - min((uint)((64.0 - w + 3.0) * (1.0 / 5.8)), 5u));
#endif
    else if (wq == ASTC_QUANT_16) res = (w < 32.0) ? min((uint)((w + 2.0) * 0.25), 7u) : min((uint)((w + 1.0) * 0.25), 15u);
    else                          res = (w < 32.0) ? min((uint)((w + 1.0) * 0.5), 15u) : min((uint)(w * 0.5), 31u);
    return res;
}

uint FastUnquant5H(uint rk, uint wq)
{
    uint res = 0u;
    if      (wq == ASTC_QUANT_2)  res = rk * 64u;
    else if (wq == ASTC_QUANT_3)  res = rk * 32u;
    else if (wq == ASTC_QUANT_4)  res = 21u * rk + (rk >> 1u);
    else if (wq == ASTC_QUANT_5)  res = rk * 16u;
    else if (wq == ASTC_QUANT_6)  res = ((rk < 4u ? 0x27190c00u : 0x00004034u) >> ((rk & 3u) * 8u)) & 127u;
    else if (wq == ASTC_QUANT_8)  res = 9u * rk + (rk >> 2u);
#if defined(ASTC5H_USE_Q10)
    else if (wq == ASTC_QUANT_10) res = (rk <= 4u) ? (rk * 7u) : ((rk == 9u) ? 64u : (rk * 7u + 1u));
#endif
#if defined(ASTC5H_USE_Q12)
    else if (wq == ASTC_QUANT_12) { uint r = (rk < 6u) ? rk : (11u - rk); uint v = (r == 0u) ? 0u : ((r == 5u) ? 28u : (r * 6u - 1u)); res = (rk < 6u) ? v : (64u - v); }
#endif
    else if (wq == ASTC_QUANT_16) { res = (rk << 2u) | (rk >> 2u); if (rk >= 8u) res += 1u; }
    else                          { res = (rk << 1u) | (rk >> 4u); if (rk >= 16u) res += 1u; }
    return res;
}

uint4 PackW_Pow2_H(uint4 pr, uint bpr, uint total, uint flip)
{
    if (flip == 0u) return pr;
    uint totalBits = total * bpr;
    uint4 r = ~pr;
    if (totalBits < 32u)       { r.x &= (1u << totalBits) - 1u; r.y = 0u; r.z = 0u; r.w = 0u; }
    else if (totalBits == 32u) { r.y = 0u; r.z = 0u; r.w = 0u; }
    else if (totalBits < 64u)  { r.y &= (1u << (totalBits - 32u)) - 1u; r.z = 0u; r.w = 0u; }
    else if (totalBits == 64u) { r.z = 0u; r.w = 0u; }
    else if (totalBits < 96u)  { r.z &= (1u << (totalBits - 64u)) - 1u; r.w = 0u; }
    else if (totalBits == 96u) { r.w = 0u; }
    else if (totalBits < 128u) { r.w &= (1u << (totalBits - 96u)) - 1u; }
    return r;
}

uint ReadFlippedRankH(uint4 pr, uint bpr, uint idx, uint total, uint maxRk, uint fl)
{
    uint s = (idx < total) ? ReadBits4H(pr, idx * bpr, bpr) : 0u;
    uint sf = fl * maxRk + s - fl * 2u * s;
    return (idx < total) ? sf : 0u;
}

uint4 PackW_Q3_H(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = ReadFlippedRankH(pr, bpr, i + 0u, total, 2u, fl);
        uint s1 = ReadFlippedRankH(pr, bpr, i + 1u, total, 2u, fl);
        uint s2 = ReadFlippedRankH(pr, bpr, i + 2u, total, 2u, fl);
        uint s3 = ReadFlippedRankH(pr, bpr, i + 3u, total, 2u, fl);
        uint s4 = ReadFlippedRankH(pr, bpr, i + 4u, total, 2u, fl);
        uint T = AstcPack5Trits(s0, s1, s2, s3, s4);
        uint rem = min(total - i, 5u);
        uint nBits = (rem == 5u) ? 8u : ((rem == 4u) ? 7u : ((rem == 3u) ? 5u : ((rem == 2u) ? 4u : 2u)));
        AstcWriteBits128(ws, bitPos, nBits, T & ((1u << nBits) - 1u));
        bitPos += nBits;
    }
    return ws;
}

uint Q6SymH(uint rk)
{
    return (0x135420u >> (rk * 4u)) & 15u;
}

uint4 PackW_Q6_H(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = Q6SymH(ReadFlippedRankH(pr, bpr, i + 0u, total, 5u, fl));
        uint s1 = Q6SymH(ReadFlippedRankH(pr, bpr, i + 1u, total, 5u, fl));
        uint s2 = Q6SymH(ReadFlippedRankH(pr, bpr, i + 2u, total, 5u, fl));
        uint s3 = Q6SymH(ReadFlippedRankH(pr, bpr, i + 3u, total, 5u, fl));
        uint s4 = Q6SymH(ReadFlippedRankH(pr, bpr, i + 4u, total, 5u, fl));
        uint T = AstcPack5Trits(s0 >> 1u, s1 >> 1u, s2 >> 1u, s3 >> 1u, s4 >> 1u);
        uint chunk13 = (s0 & 1u) | ((T & 3u) << 1u)
                     | ((s1 & 1u) << 3u) | (((T >> 2u) & 3u) << 4u)
                     | ((s2 & 1u) << 6u) | (((T >> 4u) & 1u) << 7u)
                     | ((s3 & 1u) << 8u) | (((T >> 5u) & 3u) << 9u)
                     | ((s4 & 1u) << 11u) | (((T >> 7u) & 1u) << 12u);
        uint rem = min(total - i, 5u);
        uint nBits = (rem == 5u) ? 13u : ((rem == 4u) ? 11u : ((rem == 3u) ? 8u : ((rem == 2u) ? 6u : 3u)));
        AstcWriteBits128(ws, bitPos, nBits, chunk13 & ((1u << nBits) - 1u));
        bitPos += nBits;
    }
    return ws;
}

#if defined(ASTC5H_USE_Q10)
uint4 PackW_Q10_H(uint4 pr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint r0 = ReadFlippedRankH(pr, 4u, i + 0u, total, 9u, fl);
        uint r1 = ReadFlippedRankH(pr, 4u, i + 1u, total, 9u, fl);
        uint r2 = ReadFlippedRankH(pr, 4u, i + 2u, total, 9u, fl);
        uint s0 = (r0 < 5u) ? (r0 * 2u) : (19u - r0 * 2u);
        uint s1 = (r1 < 5u) ? (r1 * 2u) : (19u - r1 * 2u);
        uint s2 = (r2 < 5u) ? (r2 * 2u) : (19u - r2 * 2u);
        uint Q = AstcPack3Quints(s0 >> 1u, s1 >> 1u, s2 >> 1u);
        uint chunk10 = (s0 & 1u) | ((Q & 7u) << 1u)
                     | ((s1 & 1u) << 4u) | (((Q >> 3u) & 3u) << 5u)
                     | ((s2 & 1u) << 7u) | (((Q >> 5u) & 3u) << 8u);
        uint rem = min(total - i, 3u);
        uint nBits = (rem == 3u) ? 10u : ((rem == 2u) ? 7u : 4u);
        AstcWriteBits128(ws, bitPos, nBits, chunk10 & ((1u << nBits) - 1u));
        bitPos += nBits;
    }
    return ws;
}
#endif

#if defined(ASTC5H_USE_Q12)
uint Q12SymH(uint rk)
{
    return ((rk < 8u) ? (0x7BA62840u >> (rk * 4u)) : (0x1593u >> ((rk - 8u) * 4u))) & 15u;
}

uint4 PackW_Q12_H(uint4 pr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = Q12SymH(ReadFlippedRankH(pr, 4u, i + 0u, total, 11u, fl));
        uint s1 = Q12SymH(ReadFlippedRankH(pr, 4u, i + 1u, total, 11u, fl));
        uint s2 = Q12SymH(ReadFlippedRankH(pr, 4u, i + 2u, total, 11u, fl));
        uint s3 = Q12SymH(ReadFlippedRankH(pr, 4u, i + 3u, total, 11u, fl));
        uint s4 = Q12SymH(ReadFlippedRankH(pr, 4u, i + 4u, total, 11u, fl));
        uint T = AstcPack5Trits(s0 >> 2u, s1 >> 2u, s2 >> 2u, s3 >> 2u, s4 >> 2u);
        uint chunk18 = (s0 & 3u) | ((T & 3u) << 2u)
                     | ((s1 & 3u) << 4u) | (((T >> 2u) & 3u) << 6u)
                     | ((s2 & 3u) << 8u) | (((T >> 4u) & 1u) << 10u)
                     | ((s3 & 3u) << 11u) | (((T >> 5u) & 3u) << 13u)
                     | ((s4 & 3u) << 15u) | (((T >> 7u) & 1u) << 17u);
        uint rem = min(total - i, 5u);
        uint nBits = (rem == 5u) ? 18u : ((rem == 4u) ? 15u : ((rem == 3u) ? 11u : ((rem == 2u) ? 8u : 4u)));
        AstcWriteBits128(ws, bitPos, nBits, chunk18 & ((1u << nBits) - 1u));
        bitPos += nBits;
    }
    return ws;
}
#endif

uint4 PackW_Quints_H(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint s0 = ReadFlippedRankH(pr, bpr, i + 0u, total, 4u, fl);
        uint s1 = ReadFlippedRankH(pr, bpr, i + 1u, total, 4u, fl);
        uint s2 = ReadFlippedRankH(pr, bpr, i + 2u, total, 4u, fl);
        uint Q = AstcPack3Quints(s0, s1, s2);
        uint rem = min(total - i, 3u);
        uint nBits = (rem == 3u) ? 7u : ((rem == 2u) ? 5u : 3u);
        AstcWriteBits128(ws, bitPos, nBits, Q & ((1u << nBits) - 1u));
        bitPos += nBits;
    }
    return ws;
}

uint4 PackW_Any_H(uint4 pr, uint bpr, uint total, uint packKind, uint flip)
{
    uint4 ws;
    if (packKind == 0u)      ws = PackW_Pow2_H(pr, bpr, total, flip);
#if defined(ASTC5H_USE_Q10)
    else if (packKind == 3u) ws = PackW_Q10_H(pr, total, flip);
#endif
#if defined(ASTC5H_USE_Q12)
    else if (packKind == 4u) ws = PackW_Q12_H(pr, total, flip);
#endif
    else if (packKind == 5u) ws = PackW_Quints_H(pr, bpr, total, flip);
    else if (packKind == 2u) ws = PackW_Q6_H(pr, bpr, total, flip);
    else                     ws = PackW_Q3_H(pr, bpr, total, flip);
    return ws;
}

uint4 PackW_DualPow2_H(uint4 pr0, uint4 pr1, uint bpr, uint gridCount, uint flip0, uint flip1)
{
    uint4 ws = 0u;
    uint bitPos = 0u;
    uint fm0 = (flip0 != 0u) ? ((1u << bpr) - 1u) : 0u;
    uint fm1 = (flip1 != 0u) ? ((1u << bpr) - 1u) : 0u;
    [loop] for (uint i = 0u; i < gridCount; ++i)
    {
        AstcWriteBits128(ws, bitPos, bpr, ReadBits4H(pr0, i * bpr, bpr) ^ fm0); bitPos += bpr;
        AstcWriteBits128(ws, bitPos, bpr, ReadBits4H(pr1, i * bpr, bpr) ^ fm1); bitPos += bpr;
    }
    return ws;
}

uint4 MergeWeightsRev_H(uint4 hdr, uint4 ws)
{
    return hdr | uint4(0u, reversebits(ws.z), reversebits(ws.y), reversebits(ws.x));
}

uint4 Finalize1P_HdrCem11(uint bm, uint4 v03, uint2 v45, uint4 ws)
{
    uint4 hdr = uint4(
        bm | (11u << 13u) | (v03.x << 17u) | ((v03.y & 0x7Fu) << 25u),
        (v03.y >> 7u) | (v03.z << 1u) | (v03.w << 9u) | (v45.x << 17u) | ((v45.y & 0x7Fu) << 25u),
        v45.y >> 7u,
        0u);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_HdrCem11_Pow2Ep(uint bm, uint epBits, uint4 qc03, uint2 qc45, uint4 ws)
{
    uint4 hdr = uint4(bm | (11u << 13u), 0u, 0u, 0u);
    uint bp = 17u;
    AstcWriteBits128(hdr, bp, epBits, qc03.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc03.y); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc03.z); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc03.w); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc45.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc45.y);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_HdrCem11_Q192(uint bm, uint4 qc03, uint2 qc45, uint4 ws)
{
    uint4 hdr = uint4(bm | (11u << 13u), 0u, 0u, 0u);
    uint T0 = AstcPack5Trits(qc03.x >> 6u, qc03.y >> 6u, qc03.z >> 6u, qc03.w >> 6u, qc45.x >> 6u);
    uint T1 = AstcPack5Trits(qc45.y >> 6u, 0u, 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, (qc03.x & 63u) | ((T0 & 3u) << 6u));
    AstcWriteBits128(hdr, 25u, 8u, (qc03.y & 63u) | (((T0 >> 2u) & 3u) << 6u));
    AstcWriteBits128(hdr, 33u, 7u, (qc03.z & 63u) | (((T0 >> 4u) & 1u) << 6u));
    AstcWriteBits128(hdr, 40u, 8u, (qc03.w & 63u) | (((T0 >> 5u) & 3u) << 6u));
    AstcWriteBits128(hdr, 48u, 7u, (qc45.x & 63u) | (((T0 >> 7u) & 1u) << 6u));
    AstcWriteBits128(hdr, 55u, 8u, (qc45.y & 63u) | ((T1 & 3u) << 6u));
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_HdrCem7(uint bm, uint4 codes, uint4 ws)
{
    uint4 hdr = uint4(
        bm | (7u << 13u) | (codes.x << 17u) | ((codes.y & 0x7Fu) << 25u),
        (codes.y >> 7u) | (codes.z << 1u) | (codes.w << 9u),
        0u,
        0u);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_HdrCem7_Q96(uint bm, uint4 qc, uint4 ws)
{
    uint4 hdr = uint4(bm | (7u << 13u), 0u, 0u, 0u);
    uint T = AstcPack5Trits(qc.x >> 5u, qc.y >> 5u, qc.z >> 5u, qc.w >> 5u, 0u);
    AstcWriteBits128(hdr, 17u, 5u, qc.x & 31u);
    AstcWriteBits128(hdr, 22u, 2u, T & 3u);
    AstcWriteBits128(hdr, 24u, 5u, qc.y & 31u);
    AstcWriteBits128(hdr, 29u, 2u, (T >> 2u) & 3u);
    AstcWriteBits128(hdr, 31u, 5u, qc.z & 31u);
    AstcWriteBits128(hdr, 36u, 1u, (T >> 4u) & 1u);
    AstcWriteBits128(hdr, 37u, 5u, qc.w & 31u);
    AstcWriteBits128(hdr, 42u, 2u, (T >> 5u) & 3u);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_HdrCem14(uint bm, uint4 v03, uint4 v47, uint4 ws)
{
    uint4 hdr = uint4(bm | (14u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, v03.x);
    AstcWriteBits128(hdr, 25u, 8u, v03.y);
    AstcWriteBits128(hdr, 33u, 8u, v03.z);
    AstcWriteBits128(hdr, 41u, 8u, v03.w);
    AstcWriteBits128(hdr, 49u, 8u, v47.x);
    AstcWriteBits128(hdr, 57u, 8u, v47.y);
    AstcWriteBits128(hdr, 65u, 8u, v47.z);
    AstcWriteBits128(hdr, 73u, 8u, v47.w);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_Dp_HdrCem11(uint bm, uint wb, uint ccs, uint4 v03, uint2 v45, uint4 ws)
{
    uint4 hdr = uint4(bm | (11u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, v03.x);
    AstcWriteBits128(hdr, 25u, 8u, v03.y);
    AstcWriteBits128(hdr, 33u, 8u, v03.z);
    AstcWriteBits128(hdr, 41u, 8u, v03.w);
    AstcWriteBits128(hdr, 49u, 8u, v45.x);
    AstcWriteBits128(hdr, 57u, 8u, v45.y);
    AstcWriteBits128(hdr, 126u - wb, 2u, ccs & 3u);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_Dp_HdrCem11_Pow2Ep(uint bm, uint wb, uint ccs, uint epBits, uint4 qc03, uint2 qc45, uint4 ws)
{
    uint4 hdr = uint4(bm | (11u << 13u), 0u, 0u, 0u);
    uint bp = 17u;
    AstcWriteBits128(hdr, bp, epBits, qc03.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc03.y); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc03.z); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc03.w); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc45.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qc45.y);
    AstcWriteBits128(hdr, 126u - wb, 2u, ccs & 3u);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_Dp_HdrCem7(uint bm, uint wb, uint ccs, uint4 codes, uint4 ws)
{
    uint4 hdr = uint4(bm | (7u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, codes.x);
    AstcWriteBits128(hdr, 25u, 8u, codes.y);
    AstcWriteBits128(hdr, 33u, 8u, codes.z);
    AstcWriteBits128(hdr, 41u, 8u, codes.w);
    AstcWriteBits128(hdr, 126u - wb, 2u, ccs & 3u);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize2P_HdrCem7_Pow2Ep(uint bm, uint seed, uint epBits, uint4 qcA, uint4 qcB, uint4 ws)
{
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (7u << 25u), 0u, 0u, 0u);
    uint bp = 29u;
    AstcWriteBits128(hdr, bp, epBits, qcA.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA.y); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA.z); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA.w); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB.y); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB.z); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB.w);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize2P_HdrCem11_Pow2Ep(
    uint bm, uint seed, uint epBits,
    uint4 qcA03, uint2 qcA45,
    uint4 qcB03, uint2 qcB45,
    uint4 ws)
{
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (11u << 25u), 0u, 0u, 0u);
    uint bp = 29u;
    AstcWriteBits128(hdr, bp, epBits, qcA03.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA03.y); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA03.z); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA03.w); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA45.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcA45.y); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB03.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB03.y); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB03.z); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB03.w); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB45.x); bp += epBits;
    AstcWriteBits128(hdr, bp, epBits, qcB45.y);
    return MergeWeightsRev_H(hdr, ws);
}

// ============================================================================
// Exact Khronos ASTC 5x5 2D Hardware Weight Infill (All gx, gy in 2..5)
// ============================================================================

uint EvalUpsample1P_Row5H(uint4 pr, uint bpr, uint wq, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 5u) ? (x << 4u) : GsCoord5H(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = FastUnquant5H(ReadBits4H(pr, (r0Base + js) * bpr, bpr), wq);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = FastUnquant5H(ReadBits4H(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr), wq);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = FastUnquant5H(ReadBits4H(pr, (r1Base + js) * bpr, bpr), wq);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = FastUnquant5H(ReadBits4H(pr, (r0Base + js1) * bpr, bpr), wq);
        uint p01 = FastUnquant5H(ReadBits4H(pr, (r1Base + js ) * bpr, bpr), wq);
        uint p11 = FastUnquant5H(ReadBits4H(pr, (r1Base + js1) * bpr, bpr), wq);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

// ============================================================================
// Exact 25-Texel 5x5 Encoders (Undecimated 1:1 + Decimated Sub-Grids)
// ============================================================================

#if defined(ASTC5H_USE_ERR_META)
uint4 ProjectGridHdr5_1P(
    uint2 origin, uint2 last,
    float3 e0, float3 e1,
    uint gx, uint gy, uint wq, uint bpr)
{
    float3 dir = e1 - e0;
    float3 pwMid = HdrPerceptWeight3(0.5 * (e0 + e1));
    float3 pwDir = dir * pwMid;
    float dd = dot(dir, pwDir);
    float3 dirScaled = (dd > 1.0) ? (pwDir * (64.0 / dd)) : float3(0.0, 0.0, 0.0);
    float2 invSize = float2(1.0 / (float)_AstcSrcWidth, 1.0 / (float)_AstcSrcHeight);

    uint4 pr = 0u;
    [loop] for (uint gyi = 0u; gyi < gy; ++gyi)
    {
        [loop] for (uint gxi = 0u; gxi < gx; ++gxi)
        {
            float3 c = SampleTileGridLns5(origin, last, invSize, gx, gy, gxi, gyi);
            float w = clamp(dot(c - e0, dirScaled), 0.0, 64.0);
            StoreBits4H(pr, (gyi * gx + gxi) * bpr, FastQuant5H(w, wq));
        }
    }
    return pr;
}

uint EvalLsSseHdr5_Grid(
    uint2 origin, uint2 last,
    uint4 pr, uint bpr, uint gx, uint gy, uint wq,
    float3 uq0, float3 uq1, uint isCem7U,
    out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float sse = 0.0, sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0, sC = 0.0, sTC = 0.0;
    float3 span = uq1 - uq0;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint gt = (gy == 5u) ? (y << 4u) : GsCoord5H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);

        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC5H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float t = (float)EvalUpsample1P_Row5H(pr, bpr, wq, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float3 d = (c - (uq0 + span * t)) * (1.0 / 16.0);
            sse += dot(pw, d * d);

            sCC += dot(pw, dc * dc);
            float3 pt = pw * t;
            sW  += pw;
            sT  += pt;
            sTT += pt * t;
            sC  += pw * dc;
            sTC += pt * dc;
        }
    }

    float3 s01 = sT - sTT;
    float3 s00 = sW - sT - s01;
    float3 s11 = sTT;
    float3 r0  = sC - sTC;
    float3 r1  = sTC;

    if (isCem7U != 0u) SolveCem7ConstrainedLsH(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);
    else               SolveUnconstrainedLsH(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);

    outSCC = sCC; outS00 = s00; outS01 = s01; outS11 = s11; outR0 = r0; outR1 = r1;
    return (uint)min(sse, 4000000000.0);
}

// Fused 1-pass undecimated 5x5 evaluator (ZERO bilinear upsampling, exact 25-texel SSE!)
uint EvalUndecimated5x5_1Pass(
    uint2 origin, uint2 last,
    float3 uq0, float3 uq1, uint wq, uint bpr, uint isCem7U,
    out uint4 outPr, out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float3 span = uq1 - uq0;
    float3 pwMid = HdrPerceptWeight3(0.5 * (uq0 + uq1));
    float3 pwSpan = span * pwMid;
    float dd = dot(span, pwSpan);
    float3 dirS = (dd > 1.0) ? (pwSpan * (64.0 / dd)) : float3(0.0, 0.0, 0.0);

    uint4 pr = 0u;
    float sse = 0.0, sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0, sC = 0.0, sTC = 0.0;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC5H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float w = clamp(dot(c - uq0, dirS), 0.0, 64.0);
            uint rk = FastQuant5H(w, wq);
            StoreBits4H(pr, (y * 5u + x) * bpr, rk);
            float t = (float)FastUnquant5H(rk, wq) * (1.0 / 64.0);
            float3 d = (c - (uq0 + span * t)) * (1.0 / 16.0);
            sse += dot(pw, d * d);

            sCC += dot(pw, dc * dc);
            float3 pt = pw * t;
            sW  += pw;
            sT  += pt;
            sTT += pt * t;
            sC  += pw * dc;
            sTC += pt * dc;
        }
    }

    float3 s01 = sT - sTT;
    float3 s00 = sW - sT - s01;
    float3 s11 = sTT;
    float3 r0  = sC - sTC;
    float3 r1  = sTC;

    if (isCem7U != 0u) SolveCem7ConstrainedLsH(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);
    else               SolveUnconstrainedLsH(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);

    outPr = pr;
    outSCC = sCC; outS00 = s00; outS01 = s01; outS11 = s11; outR0 = r0; outR1 = r1;
    return (uint)min(sse, 4000000000.0);
}

// 0x0f3 (5x5 Q8 + 8-bit CEM 7 Q256, pure pow2, undecimated 25-texel)
uint Encode5x5Q8_HdrCem7_Q256(
    uint2 origin, uint2 last,
    inout float3 ioE0, inout float3 ioE1, uint iters,
    out uint4 outBlk)
{
    uint bestErr = 0xFFFFFFFFu;
    uint4 bestCodes = 0u; uint bestFlip = 0u; uint4 bestPr = 0u;
    float3 curE0 = ioE0, curE1 = ioE1;

    [loop] for (uint iter = 0u; iter < iters; ++iter)
    {
        uint4 codes; float3 u0, u1; uint flip;
        EncodeHdrCem7_8Bit(curE0, curE1, codes, u0, u1, flip);
        uint4 pr; float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
        uint err = EvalUndecimated5x5_1Pass(origin, last, u0, u1, ASTC_QUANT_8, 3u, 1u, pr, ref0, ref1, sCC, s00, s01, s11, r0, r1);
        if (err < bestErr)
        {
            bestErr = err; bestCodes = codes; bestFlip = flip; bestPr = pr;
        }
        uint4 codesR; float3 u0r, u1r; uint flipR;
        EncodeHdrCem7_8Bit(ref0, ref1, codesR, u0r, u1r, flipR);
        uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
        if (errR < bestErr)
        {
            bestErr = errR; bestCodes = codesR; bestFlip = flipR; bestPr = pr;
        }
        curE0 = ref0; curE1 = ref1;
    }
    ioE0 = curE0; ioE1 = curE1;
    outBlk = Finalize1P_HdrCem7(0x0f3u, bestCodes, PackW_Pow2_H(bestPr, 3u, 25u, bestFlip));
    return bestErr;
}

#if defined(ASTC5H_USE_Q10)
// 0x2e1 (5x5 Q10 + CEM 7 Q96, Arm's #1 hdr-arboretum mode!)
uint Encode5x5Q10_HdrCem7_Q96(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    out uint4 outBlk)
{
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Q96(initE0, initE1, qc, u0, u1, flip);
    uint4 pr; float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalUndecimated5x5_1Pass(origin, last, u0, u1, ASTC_QUANT_10, 4u, 1u, pr, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc = qc; uint bestFlip = flip;

    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Q96(ref0, ref1, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestQc = qcR; bestFlip = flipR;
    }
    outBlk = Finalize1P_HdrCem7_Q96(0x2e1u, bestQc, PackW_Q10_H(pr, 25u, bestFlip));
    return bestErr;
}
#endif

// 0x0f2 (5x5 Q5 + 8-bit CEM 11 Q256, undecimated 25-texel)
uint Encode5x5Q5_HdrCem11_Q256(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    out uint4 outBlk)
{
    uint4 v03; uint2 v45; float3 u0, u1; uint flip;
    EncodeHdrCem11_8Bit(initE0, initE1, v03, v45, u0, u1, flip);
    uint4 pr; float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalUndecimated5x5_1Pass(origin, last, u0, u1, ASTC_QUANT_5, 3u, 0u, pr, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestV03 = v03; uint2 bestV45 = v45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_8Bit(ref0, ref1, v03, v45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestV03 = v03; bestV45 = v45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11(0x0f2u, bestV03, bestV45, PackW_Quints_H(pr, 3u, 25u, bestFlip));
    return bestErr;
}

// 0x0f3 (5x5 Q8 + CEM 11 Q64) and 0x0e3 (5x5 Q6 + CEM 11 Q128) — undecimated 25-texel
uint Encode5x5_HdrCem11_Pow2Ep(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint wq, uint bpr, uint packKind, uint epBits,
    out uint4 outBlk)
{
    uint4 qc03; uint2 qc45; float3 u0, u1; uint flip;
    EncodeHdrCem11_Pow2Quant(initE0, initE1, epBits, qc03, qc45, u0, u1, flip);
    uint4 pr; float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalUndecimated5x5_1Pass(origin, last, u0, u1, wq, bpr, 0u, pr, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc03 = qc03; uint2 bestQc45 = qc45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_Pow2Quant(ref0, ref1, epBits, qc03, qc45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestQc03 = qc03; bestQc45 = qc45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11_Pow2Ep(bm, epBits, bestQc03, bestQc45, PackW_Any_H(pr, bpr, 25u, packKind, bestFlip));
    return bestErr;
}

// 0x0e3 (5x5 Q6 + CEM 11 Q192, undecimated 25-texel)
uint Encode5x5Q6_HdrCem11_Q192(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    out uint4 outBlk)
{
    uint4 qc03; uint2 qc45; float3 u0, u1; uint flip;
    EncodeHdrCem11_Q192(initE0, initE1, qc03, qc45, u0, u1, flip);
    uint4 pr; float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalUndecimated5x5_1Pass(origin, last, u0, u1, ASTC_QUANT_6, 3u, 0u, pr, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc03 = qc03; uint2 bestQc45 = qc45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_Q192(ref0, ref1, qc03, qc45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestQc03 = qc03; bestQc45 = qc45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11_Q192(0x0e3u, bestQc03, bestQc45, PackW_Q6_H(pr, 3u, 25u, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem11(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 v03; uint2 v45; float3 u0, u1; uint flip;
    EncodeHdrCem11_8Bit(initE0, initE1, v03, v45, u0, u1, flip);
    uint4 pr = ProjectGridHdr5_1P(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr5_Grid(origin, last, pr, bpr, gx, gy, wq, u0, u1, 0u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestV03 = v03; uint2 bestV45 = v45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_8Bit(ref0, ref1, v03, v45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestV03 = v03; bestV45 = v45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11(bm, bestV03, bestV45, PackW_Any_H(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem11_Q128(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 qc03; uint2 qc45; float3 u0, u1; uint flip;
    EncodeHdrCem11_Pow2Quant(initE0, initE1, 7u, qc03, qc45, u0, u1, flip);
    uint4 pr = ProjectGridHdr5_1P(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr5_Grid(origin, last, pr, bpr, gx, gy, wq, u0, u1, 0u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc03 = qc03; uint2 bestQc45 = qc45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_Pow2Quant(ref0, ref1, 7u, qc03, qc45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestQc03 = qc03; bestQc45 = qc45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11_Pow2Ep(bm, 7u, bestQc03, bestQc45, PackW_Any_H(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem7(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 codes; float3 u0, u1; uint flip;
    EncodeHdrCem7_8Bit(initE0, initE1, codes, u0, u1, flip);
    uint4 pr = ProjectGridHdr5_1P(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr5_Grid(origin, last, pr, bpr, gx, gy, wq, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestCodes = codes; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem7_8Bit(ref0, ref1, codes, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestCodes = codes; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem7(bm, bestCodes, PackW_Any_H(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem7_Q96(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Q96(initE0, initE1, qc, u0, u1, flip);
    uint4 pr = ProjectGridHdr5_1P(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr5_Grid(origin, last, pr, bpr, gx, gy, wq, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc = qc; uint bestFlip = flip;

    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Q96(ref0, ref1, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR; bestQc = qcR; bestFlip = flipR;
    }
    outBlk = Finalize1P_HdrCem7_Q96(bm, bestQc, PackW_Any_H(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

// ============================================================================
// Dual-Plane 5x5 HDR Encoders (Exact 25-Texel Hardware Infill)
// ============================================================================

#if defined(ASTC5H_USE_DP)
void ProjectDpGridHdr5(
    uint2 origin, uint2 last,
    float3 u0, float3 u1, uint ccs,
    uint gx, uint gy, uint wq, uint bpr,
    out uint4 pr0, out uint4 pr1)
{
    float3 mask0 = float3(ccs == 0u ? 0.0 : 1.0, ccs == 1u ? 0.0 : 1.0, ccs == 2u ? 0.0 : 1.0);
    float3 dir0 = (u1 - u0) * mask0;
    float dd0 = dot(dir0, dir0);
    float3 dir0S = (dd0 > 1.0) ? (dir0 * (64.0 / dd0)) : float3(0.0, 0.0, 0.0);

    float c0 = (ccs == 0u) ? u0.r : ((ccs == 1u) ? u0.g : u0.b);
    float c1 = (ccs == 0u) ? u1.r : ((ccs == 1u) ? u1.g : u1.b);
    float dc = c1 - c0;
    float invDc = (abs(dc) > 1.0) ? (64.0 / dc) : 0.0;
    float2 invSize = float2(1.0 / (float)_AstcSrcWidth, 1.0 / (float)_AstcSrcHeight);

    pr0 = 0u;
    pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < gy; ++gyi)
    {
        [loop] for (uint gxi = 0u; gxi < gx; ++gxi)
        {
            float3 c = SampleTileGridLns5(origin, last, invSize, gx, gy, gxi, gyi);
            float w0 = clamp(dot(c - u0, dir0S), 0.0, 64.0);
            float cc = (ccs == 0u) ? c.r : ((ccs == 1u) ? c.g : c.b);
            float w1 = clamp((cc - c0) * invDc, 0.0, 64.0);
            uint idx = (gyi * gx + gxi) * bpr;
            StoreBits4H(pr0, idx, FastQuant5H(w0, wq));
            StoreBits4H(pr1, idx, FastQuant5H(w1, wq));
        }
    }
}

uint EvalUpsampleDp_Row5H(uint4 pr, uint bpr, uint wq, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 5u) ? (x << 4u) : GsCoord5H(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = FastUnquant5H(ReadBits4H(pr, (r0Base + js) * bpr, bpr), wq);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = FastUnquant5H(ReadBits4H(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr), wq);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = FastUnquant5H(ReadBits4H(pr, (r1Base + js) * bpr, bpr), wq);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = FastUnquant5H(ReadBits4H(pr, (r0Base + js1) * bpr, bpr), wq);
        uint p01 = FastUnquant5H(ReadBits4H(pr, (r1Base + js ) * bpr, bpr), wq);
        uint p11 = FastUnquant5H(ReadBits4H(pr, (r1Base + js1) * bpr, bpr), wq);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint EvalLsSseDpHdr5(
    uint2 origin, uint2 last,
    uint4 pr0, uint4 pr1, uint bpr, uint gx, uint gy, uint wq,
    uint ccs, float3 u0, float3 u1,
    out float3 ref0, out float3 ref1)
{
    float sse = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0;
    float b00 = 0.0, b01 = 0.0, b11 = 0.0;
    float3 rA0 = 0.0, rA1 = 0.0;
    float rB0 = 0.0, rB1 = 0.0;
    float3 span = u1 - u0;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint gt = (gy == 5u) ? (y << 4u) : GsCoord5H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);

        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLns3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float ta = (float)EvalUpsampleDp_Row5H(pr0, bpr, wq, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float tb = (float)EvalUpsampleDp_Row5H(pr1, bpr, wq, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float3 tv = float3(ccs == 0u ? tb : ta, ccs == 1u ? tb : ta, ccs == 2u ? tb : ta);
            float3 d = (c - (u0 + span * tv)) * (1.0 / 16.0);
            sse += dot(pw, d * d);

            float ua = 1.0 - ta, ub = 1.0 - tb;
            a00 += pw * (ua * ua); a01 += pw * (ua * ta); a11 += pw * (ta * ta);
            rA0 += pw * (c * ua);  rA1 += pw * (c * ta);
            float cc = (ccs == 0u) ? c.r : ((ccs == 1u) ? c.g : c.b);
            float pwc = (ccs == 0u) ? pw.r : ((ccs == 1u) ? pw.g : pw.b);
            b00 += pwc * (ub * ub); b01 += pwc * (ub * tb); b11 += pwc * (tb * tb);
            rB0 += pwc * (cc * ub); rB1 += pwc * (cc * tb);
        }
    }

    float3 detA = a00 * a11 - a01 * a01;
    float3 safeA = (detA > 1e-4) ? detA : float3(1.0, 1.0, 1.0);
    ref0 = (detA > 1e-4) ? clamp((rA0 * a11 - rA1 * a01) / safeA, 0.0, 65535.0) : u0;
    ref1 = (detA > 1e-4) ? clamp((rA1 * a00 - rA0 * a01) / safeA, 0.0, 65535.0) : u1;

    float detB = b00 * b11 - b01 * b01;
    if (detB > 1e-4)
    {
        float invB = 1.0 / detB;
        float eB0 = clamp((rB0 * b11 - rB1 * b01) * invB, 0.0, 65535.0);
        float eB1 = clamp((rB1 * b00 - rB0 * b01) * invB, 0.0, 65535.0);
        if (ccs == 0u)      { ref0.r = eB0; ref1.r = eB1; }
        else if (ccs == 1u) { ref0.g = eB0; ref1.g = eB1; }
        else                { ref0.b = eB0; ref1.b = eB1; }
    }
    return (uint)min(sse, 4000000000.0);
}
#endif

// ============================================================================
// 2-Partition 5x5 HDR Binary-Tree Table (0 ImmCB, 0 countbits!) & Encoders
// ============================================================================

#if defined(ASTC5H_USE_P2)
uint2 GetPart2SeedMask64_5H(uint i)
{
    if (i < 32u)
    {
        if (i < 16u)
        {
            if (i < 8u)
            {
                if (i < 4u)
                {
                    if (i < 2u) return (i == 0u) ? uint2(120u, 0x000001fu) : uint2(256u, 0x00003ffu);
                    return (i == 2u) ? uint2( 60u, 0x1ff8000u) : uint2( 81u, 0x00fffffu);
                }
                if (i < 6u) return (i == 4u) ? uint2( 16u, 0x0108421u) : uint2( 28u, 0x1ce739cu);
                return (i == 6u) ? uint2( 31u, 0x18c6318u) : uint2(145u, 0x0f7bdefu);
            }
            if (i < 12u)
            {
                if (i < 10u) return (i == 8u) ? uint2(986u, 0x18e7bffu) : uint2(156u, 0x000431cu);
                return (i == 10u) ? uint2(275u, 0x0f38c20u) : uint2(261u, 0x0000218u);
            }
            if (i < 14u) return (i == 12u) ? uint2( 43u, 0x008639eu) : uint2(188u, 0x077ffffu);
            return (i == 14u) ? uint2(697u, 0x00073ffu) : uint2(198u, 0x00873ffu);
        }
        if (i < 24u)
        {
            if (i < 20u)
            {
                if (i < 18u) return (i == 16u) ? uint2( 10u, 0x1ce73deu) : uint2(580u, 0x1cc4000u);
                return (i == 18u) ? uint2(283u, 0x1ffffdcu) : uint2( 72u, 0x0008cefu);
            }
            if (i < 22u) return (i == 20u) ? uint2(217u, 0x0000467u) : uint2(782u, 0x0108000u);
            return (i == 22u) ? uint2(280u, 0x1fe0000u) : uint2(593u, 0x000439eu);
        }
        if (i < 28u)
        {
            if (i < 26u) return (i == 24u) ? uint2(534u, 0x18c739cu) : uint2(240u, 0x0f79c61u);
            return (i == 26u) ? uint2( 17u, 0x00001ffu) : uint2(993u, 0x00003dfu);
        }
        if (i < 30u) return (i == 28u) ? uint2(476u, 0x0738c61u) : uint2(601u, 0x000031fu);
        return (i == 30u) ? uint2(684u, 0x18e7bdfu) : uint2( 73u, 0x00c73deu);
    }
    if (i < 48u)
    {
        if (i < 40u)
        {
            if (i < 36u)
            {
                if (i < 34u) return (i == 32u) ? uint2( 13u, 0x073bfffu) : uint2(361u, 0x1ffff98u);
                return (i == 34u) ? uint2(  9u, 0x1fffbdcu) : uint2(410u, 0x0004218u);
            }
            if (i < 38u) return (i == 36u) ? uint2(596u, 0x1ffffd8u) : uint2(814u, 0x077bfffu);
            return (i == 38u) ? uint2(289u, 0x1ce7318u) : uint2(559u, 0x1cc6318u);
        }
        if (i < 44u)
        {
            if (i < 42u) return (i == 40u) ? uint2(281u, 0x1ce739eu) : uint2(561u, 0x01fffffu);
            return (i == 42u) ? uint2(996u, 0x0f7bdffu) : uint2(492u, 0x0739defu);
        }
        if (i < 46u) return (i == 44u) ? uint2(799u, 0x0108c63u) : uint2(692u, 0x0f7bce7u);
        return (i == 46u) ? uint2(792u, 0x18c4210u) : uint2(  2u, 0x0008463u);
    }
    if (i < 56u)
    {
        if (i < 52u)
        {
            if (i < 50u) return (i == 48u) ? uint2(324u, 0x000006fu) : uint2(961u, 0x0084318u);
            return (i == 50u) ? uint2(415u, 0x1000023u) : uint2(444u, 0x077bdefu);
        }
        if (i < 54u) return (i == 52u) ? uint2(  8u, 0x0118ce7u) : uint2( 91u, 0x0319cefu);
        return (i == 54u) ? uint2(389u, 0x1fff200u) : uint2(473u, 0x1ff6000u);
    }
    if (i < 60u)
    {
        if (i < 58u) return (i == 56u) ? uint2(149u, 0x1fe6000u) : uint2(153u, 0x10c631cu);
        return (i == 58u) ? uint2(224u, 0x0000cffu) : uint2(443u, 0x000bfffu);
    }
    if (i < 62u) return (i == 60u) ? uint2(200u, 0x0339dffu) : uint2(182u, 0x01003ffu);
    return (i == 62u) ? uint2(209u, 0x0ce739cu) : uint2(502u, 0x0007fefu);
}

uint ComputePcaSignMaskHdrTile5(uint2 origin, uint2 last, float3 meanAll, float3 axis)
{
    float mp = dot(meanAll, axis);
    uint mask25 = 0u;
    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsFast3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            if (dot(c, axis) >= mp)
                mask25 |= (1u << (y * 5u + x));
        }
    }
    return mask25;
}

uint2 ScreenPart2HdrTop2_5(uint signMask25, uint count)
{
    uint i0 = 0u, i1 = 1u;
    uint s0 = 0u, s1 = 0u;
    [loop] for (uint i = 0u; i < count; ++i)
    {
        uint m25 = GetPart2SeedMask64_5H(i).y;
        uint diff = PopCount25_5H(signMask25 ^ m25);
        uint score = max(diff, 25u - diff);
        if (score > s0)      { s1 = s0; i1 = i0; s0 = score; i0 = i; }
        else if (score > s1) { s1 = score; i1 = i; }
    }
    return uint2(i0, i1);
}

void Init2PHdr_Lum1Pass5(
    uint2 origin, uint2 last, uint mask25,
    out float3 a0, out float3 a1, out float3 b0, out float3 b1)
{
    a0 = 0.0; a1 = 0.0; b0 = 0.0; b1 = 0.0;
    float minLA = 1e30, maxLA = -1.0;
    float minLB = 1e30, maxLB = -1.0;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsFast3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float lum = c.r + c.g + c.b;
            if (((mask25 >> (y * 5u + x)) & 1u) == 0u)
            {
                if (lum < minLA) { minLA = lum; a0 = c; }
                if (lum > maxLA) { maxLA = lum; a1 = c; }
            }
            else
            {
                if (lum < minLB) { minLB = lum; b0 = c; }
                if (lum > maxLB) { maxLB = lum; b1 = c; }
            }
        }
    }
    if (maxLA < 0.0) { a0 = b0; a1 = b1; }
    if (maxLB < 0.0) { b0 = a0; b1 = a1; }
}

// Undecimated 5x5 2-Partition CEM 7 encoder:
// - 0x0e2 (5x5 Q4 pow2 + 6-bit CEM 7 Q64) -> isQ4=1, epBits=6
// - 0x0f1 (5x5 Q3 trit + 7-bit CEM 7 Q128) -> isQ4=0, epBits=7
void Encode2P_5x5_HdrCem7_Pow2Ep(
    uint2 origin, uint2 last, uint2 seedMask,
    uint isQ4, uint epBits,
    float3 initA0, float3 initA1, float3 initB0, float3 initB1,
    inout uint bestErr, inout uint4 bestBlk, inout uint improved)
{
    uint winErr = bestErr;
    uint4 winA = 0u, winB = 0u, winPr = 0u;
    uint localImp = 0u;

    uint4 qcA, qcB; float3 uA0, uA1, uB0, uB1; uint flA, flB;
    EncodeHdrCem7_Pow2Quant(initA0, initA1, epBits, qcA, uA0, uA1, flA);
    EncodeHdrCem7_Pow2Quant(initB0, initB1, epBits, qcB, uB0, uB1, flB);
    if (flA != 0u) { float3 tmp = uA0; uA0 = uA1; uA1 = tmp; }
    if (flB != 0u) { float3 tmp = uB0; uB0 = uB1; uB1 = tmp; }

    float3 spA = uA1 - uA0; float3 spA16 = spA * (1.0 / 16.0); float ddA = dot(spA, spA);
    float3 dAS = (ddA > 1.0) ? (spA * (64.0 / ddA)) : float3(0.0, 0.0, 0.0);
    float3 spB = uB1 - uB0; float3 spB16 = spB * (1.0 / 16.0); float ddB = dot(spB, spB);
    float3 dBS = (ddB > 1.0) ? (spB * (64.0 / ddB)) : float3(0.0, 0.0, 0.0);

    uint4 pr = 0u;
    float sse = 0.0, sCCA = 0.0, sCCB = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0, sA0 = 0.0, sA1 = 0.0;
    float3 b00 = 0.0, b01 = 0.0, b11 = 0.0, sB0 = 0.0, sB1 = 0.0;
    uint mask25 = seedMask.y;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsQuad3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            uint idx = y * 5u + x;
            uint part = (mask25 >> idx) & 1u;
            float w = (part == 0u) ? clamp(dot(c - uA0, dAS), 0.0, 64.0) : clamp(dot(c - uB0, dBS), 0.0, 64.0);
            uint rk = (isQ4 != 0u)
                ? ((w < 11.0) ? 0u : ((w < 32.0) ? 1u : ((w < 54.0) ? 2u : 3u)))
                : ((w < 16.0) ? 0u : ((w < 48.0) ? 1u : 2u));
            StoreBits4H(pr, idx * 2u, rk);
            uint uqW = (isQ4 != 0u) ? (21u * rk + (rk >> 1u)) : (rk << 5u);
            float t = (float)uqW * (1.0 / 64.0);
            float u = 1.0 - t;

            if (part == 0u)
            {
                float3 dc = (c - uA0) * (1.0 / 16.0);
                float3 d = dc - spA16 * t;
                sse += dot(pw, d * d);
                sCCA += dot(pw, dc * dc);
                a00 += pw * (u * u); a01 += pw * (u * t); a11 += pw * (t * t);
                sA0 += pw * (dc * u); sA1 += pw * (dc * t);
            }
            else
            {
                float3 dc = (c - uB0) * (1.0 / 16.0);
                float3 d = dc - spB16 * t;
                sse += dot(pw, d * d);
                sCCB += dot(pw, dc * dc);
                b00 += pw * (u * u); b01 += pw * (u * t); b11 += pw * (t * t);
                sB0 += pw * (dc * u); sB1 += pw * (dc * t);
            }
        }
    }

    uint err = (uint)min(sse, 4000000000.0);
    if (err < winErr) { winErr = err; winA = qcA; winB = qcB; winPr = pr; localImp = 1u; }

    float3 rA0, rA1, rB0, rB1;
    SolveCem7ConstrainedLsH(uA0, a00, a01, a11, sA0, sA1, uA0, uA1, rA0, rA1);
    SolveCem7ConstrainedLsH(uB0, b00, b01, b11, sB0, sB1, uB0, uB1, rB0, rB1);

    float3 uA0r, uA1r, uB0r, uB1r;
    EncodeHdrCem7_Pow2Quant(rA0, rA1, epBits, qcA, uA0r, uA1r, flA);
    EncodeHdrCem7_Pow2Quant(rB0, rB1, epBits, qcB, uB0r, uB1r, flB);
    if (flA != 0u) { float3 tmp = uA0r; uA0r = uA1r; uA1r = tmp; }
    if (flB != 0u) { float3 tmp = uB0r; uB0r = uB1r; uB1r = tmp; }
    uint eA = EvalClosedFormSseH(uA0, sCCA, a00, a01, a11, sA0, sA1, uA0r, uA1r);
    uint eB = EvalClosedFormSseH(uB0, sCCB, b00, b01, b11, sB0, sB1, uB0r, uB1r);
    uint errR = (eA > 4000000000u - eB) ? 4000000000u : (eA + eB);
    if (errR < winErr) { winErr = errR; winA = qcA; winB = qcB; winPr = pr; localImp = 1u; }

    if (localImp != 0u)
    {
        bestErr = winErr;
        uint bm = (isQ4 != 0u) ? 0x0e2u : 0x0f1u;
        uint4 ws = (isQ4 != 0u) ? winPr : PackW_Q3_H(winPr, 2u, 25u, 0u);
        bestBlk = Finalize2P_HdrCem7_Pow2Ep(bm, seedMask.x, epBits, winA, winB, ws);
        improved = 1u;
    }
}

// 2-Partition 4x5 / 5x4 Q3 (0x071 / 0x0d1) + full unquantized 8-bit CEM 7 Q256!
void Encode2P_GridQ3_HdrCem7_Q256(
    uint2 origin, uint2 last, uint2 seedMask,
    uint anisoX,
    float3 initA0, float3 initA1, float3 initB0, float3 initB1,
    inout uint bestErr, inout uint4 bestBlk, inout uint improved)
{
    uint gx = (anisoX != 0u) ? 5u : 4u;
    uint gy = (anisoX != 0u) ? 4u : 5u;
    uint bm = (anisoX != 0u) ? 0x0d1u : 0x071u;
    uint winErr = bestErr;
    uint4 winA = 0u, winB = 0u, winPr = 0u;
    uint localImp = 0u;

    uint4 qcA, qcB; float3 uA0, uA1, uB0, uB1; uint flA, flB;
    EncodeHdrCem7_8Bit(initA0, initA1, qcA, uA0, uA1, flA);
    EncodeHdrCem7_8Bit(initB0, initB1, qcB, uB0, uB1, flB);
    if (flA != 0u) { float3 tmp = uA0; uA0 = uA1; uA1 = tmp; }
    if (flB != 0u) { float3 tmp = uB0; uB0 = uB1; uB1 = tmp; }

    float3 spA = uA1 - uA0; float3 spA16 = spA * (1.0 / 16.0); float ddA = dot(spA, spA);
    float3 dAS = (ddA > 1.0) ? (spA * (64.0 / ddA)) : float3(0.0, 0.0, 0.0);
    float3 spB = uB1 - uB0; float3 spB16 = spB * (1.0 / 16.0); float ddB = dot(spB, spB);
    float3 dBS = (ddB > 1.0) ? (spB * (64.0 / ddB)) : float3(0.0, 0.0, 0.0);
    uint mask25 = seedMask.y;

    uint4 pr = 0u;
    [loop] for (uint gyi = 0u; gyi < gy; ++gyi)
    {
        uint sy = MapGridCoord5H(gyi, gy);
        uint py = min(origin.y + sy, last.y);
        [loop] for (uint gxi = 0u; gxi < gx; ++gxi)
        {
            uint sx = MapGridCoord5H(gxi, gx);
            uint px = min(origin.x + sx, last.x);
            float3 c = FloatToLnsQuad3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float w = (((mask25 >> (sy * 5u + sx)) & 1u) == 0u)
                ? clamp(dot(c - uA0, dAS), 0.0, 64.0)
                : clamp(dot(c - uB0, dBS), 0.0, 64.0);
            uint rk = (w < 16.0) ? 0u : ((w < 48.0) ? 1u : 2u);
            StoreBits4H(pr, (gyi * gx + gxi) * 2u, rk);
        }
    }

    float sse = 0.0, sCCA = 0.0, sCCB = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0, sA0 = 0.0, sA1 = 0.0;
    float3 b00 = 0.0, b01 = 0.0, b11 = 0.0, sB0 = 0.0, sB1 = 0.0;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint gt = (gy == 5u) ? (y << 4u) : GsCoord5H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsQuad3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float t = (float)EvalUpsample1P_Row5H(pr, 2u, ASTC_QUANT_3, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float u = 1.0 - t;
            if (((mask25 >> (y * 5u + x)) & 1u) == 0u)
            {
                float3 dc = (c - uA0) * (1.0 / 16.0);
                float3 d = dc - spA16 * t;
                sse += dot(pw, d * d);
                sCCA += dot(pw, dc * dc);
                a00 += pw * (u * u); a01 += pw * (u * t); a11 += pw * (t * t);
                sA0 += pw * (dc * u); sA1 += pw * (dc * t);
            }
            else
            {
                float3 dc = (c - uB0) * (1.0 / 16.0);
                float3 d = dc - spB16 * t;
                sse += dot(pw, d * d);
                sCCB += dot(pw, dc * dc);
                b00 += pw * (u * u); b01 += pw * (u * t); b11 += pw * (t * t);
                sB0 += pw * (dc * u); sB1 += pw * (dc * t);
            }
        }
    }

    uint err = (uint)min(sse, 4000000000.0);
    if (err < winErr) { winErr = err; winA = qcA; winB = qcB; winPr = pr; localImp = 1u; }

    float3 rA0, rA1, rB0, rB1;
    SolveCem7ConstrainedLsH(uA0, a00, a01, a11, sA0, sA1, uA0, uA1, rA0, rA1);
    SolveCem7ConstrainedLsH(uB0, b00, b01, b11, sB0, sB1, uB0, uB1, rB0, rB1);

    float3 uA0r, uA1r, uB0r, uB1r;
    EncodeHdrCem7_8Bit(rA0, rA1, qcA, uA0r, uA1r, flA);
    EncodeHdrCem7_8Bit(rB0, rB1, qcB, uB0r, uB1r, flB);
    if (flA != 0u) { float3 tmp = uA0r; uA0r = uA1r; uA1r = tmp; }
    if (flB != 0u) { float3 tmp = uB0r; uB0r = uB1r; uB1r = tmp; }
    uint eA = EvalClosedFormSseH(uA0, sCCA, a00, a01, a11, sA0, sA1, uA0r, uA1r);
    uint eB = EvalClosedFormSseH(uB0, sCCB, b00, b01, b11, sB0, sB1, uB0r, uB1r);
    uint errR = (eA > 4000000000u - eB) ? 4000000000u : (eA + eB);
    if (errR < winErr) { winErr = errR; winA = qcA; winB = qcB; winPr = pr; localImp = 1u; }

    if (localImp != 0u)
    {
        bestErr = winErr;
        bestBlk = Finalize2P_HdrCem7_Pow2Ep(bm, seedMask.x, 8u, winA, winB, PackW_Q3_H(winPr, 2u, 20u, 0u));
        improved = 1u;
    }
}

// 2-Partition Undecimated 5x5 Q2 (0x0e1) + 6-bit CEM 11 Q64 (pure pow2 weights + endpoints!)
void Encode2P_5x5Q2_HdrCem11_Q64(
    uint2 origin, uint2 last, uint2 seedMask,
    float3 initA0, float3 initA1, float3 initB0, float3 initB1,
    inout uint bestErr, inout uint4 bestBlk, inout uint improved)
{
    uint winErr = bestErr;
    uint4 winA03 = 0u, winB03 = 0u; uint2 winA45 = 0u, winB45 = 0u;
    uint winPr25 = 0u;
    uint localImp = 0u;

    uint4 qcA03, qcB03; uint2 qcA45, qcB45; float3 uA0, uA1, uB0, uB1; uint flA, flB;
    EncodeHdrCem11_Pow2Quant(initA0, initA1, 6u, qcA03, qcA45, uA0, uA1, flA);
    EncodeHdrCem11_Pow2Quant(initB0, initB1, 6u, qcB03, qcB45, uB0, uB1, flB);
    if (flA != 0u) { float3 tmp = uA0; uA0 = uA1; uA1 = tmp; }
    if (flB != 0u) { float3 tmp = uB0; uB0 = uB1; uB1 = tmp; }

    float3 spA = uA1 - uA0; float3 spA16 = spA * (1.0 / 16.0);
    float3 pwMidA = HdrPerceptWeight3(0.5 * (uA0 + uA1));
    float3 pwSpA = spA * pwMidA; float ddA = dot(spA, pwSpA);
    float3 dAS = (ddA > 1.0) ? (pwSpA * (64.0 / ddA)) : float3(0.0, 0.0, 0.0);

    float3 spB = uB1 - uB0; float3 spB16 = spB * (1.0 / 16.0);
    float3 pwMidB = HdrPerceptWeight3(0.5 * (uB0 + uB1));
    float3 pwSpB = spB * pwMidB; float ddB = dot(spB, pwSpB);
    float3 dBS = (ddB > 1.0) ? (pwSpB * (64.0 / ddB)) : float3(0.0, 0.0, 0.0);

    uint pr25 = 0u;
    float sse = 0.0, sCCA = 0.0, sCCB = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0, sA0 = 0.0, sA1 = 0.0;
    float3 b00 = 0.0, b01 = 0.0, b11 = 0.0, sB0 = 0.0, sB1 = 0.0;
    uint mask25 = seedMask.y;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsQuad3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            uint idx = y * 5u + x;
            uint part = (mask25 >> idx) & 1u;
            float w = (part == 0u) ? clamp(dot(c - uA0, dAS), 0.0, 64.0) : clamp(dot(c - uB0, dBS), 0.0, 64.0);
            uint rk = (w >= 32.0) ? 1u : 0u;
            pr25 |= (rk << idx);
            float t = (float)rk;
            float u = 1.0 - t;

            if (part == 0u)
            {
                float3 dc = (c - uA0) * (1.0 / 16.0);
                float3 d = dc - spA16 * t;
                sse += dot(pw, d * d);
                sCCA += dot(pw, dc * dc);
                a00 += pw * (u * u); a01 += pw * (u * t); a11 += pw * (t * t);
                sA0 += pw * (dc * u); sA1 += pw * (dc * t);
            }
            else
            {
                float3 dc = (c - uB0) * (1.0 / 16.0);
                float3 d = dc - spB16 * t;
                sse += dot(pw, d * d);
                sCCB += dot(pw, dc * dc);
                b00 += pw * (u * u); b01 += pw * (u * t); b11 += pw * (t * t);
                sB0 += pw * (dc * u); sB1 += pw * (dc * t);
            }
        }
    }

    uint err = (uint)min(sse, 4000000000.0);
    if (err < winErr)
    {
        winErr = err; winA03 = qcA03; winA45 = qcA45; winB03 = qcB03; winB45 = qcB45; winPr25 = pr25; localImp = 1u;
    }

    float3 rA0, rA1, rB0, rB1;
    SolveUnconstrainedLsH(uA0, a00, a01, a11, sA0, sA1, uA0, uA1, rA0, rA1);
    SolveUnconstrainedLsH(uB0, b00, b01, b11, sB0, sB1, uB0, uB1, rB0, rB1);

    float3 uA0r, uA1r, uB0r, uB1r;
    EncodeHdrCem11_Pow2Quant(rA0, rA1, 6u, qcA03, qcA45, uA0r, uA1r, flA);
    EncodeHdrCem11_Pow2Quant(rB0, rB1, 6u, qcB03, qcB45, uB0r, uB1r, flB);
    uint eA = EvalClosedFormSseH(uA0, sCCA, a00, a01, a11, sA0, sA1, uA0r, uA1r);
    uint eB = EvalClosedFormSseH(uB0, sCCB, b00, b01, b11, sB0, sB1, uB0r, uB1r);
    uint errR = (eA > 4000000000u - eB) ? 4000000000u : (eA + eB);
    if (errR < winErr)
    {
        uint pr25R = pr25;
        if (flA != 0u) pr25R ^= (~mask25) & 0x1FFFFFFu;
        if (flB != 0u) pr25R ^= mask25 & 0x1FFFFFFu;
        winErr = errR; winA03 = qcA03; winA45 = qcA45; winB03 = qcB03; winB45 = qcB45; winPr25 = pr25R; localImp = 1u;
    }

    if (localImp != 0u)
    {
        bestErr = winErr;
        bestBlk = Finalize2P_HdrCem11_Pow2Ep(0x0e1u, seedMask.x, 6u, winA03, winA45, winB03, winB45, uint4(winPr25, 0u, 0u, 0u));
        improved = 1u;
    }
}

// 2-Partition 4x3 / 3x4 Q4 (0x022 / 0x1ce) + 6-bit CEM 11 Q64 (pure pow2 weights + endpoints!)
void Encode2P_Grid43Q4_HdrCem11_Q64(
    uint2 origin, uint2 last, uint2 seedMask,
    uint anisoX,
    float3 initA0, float3 initA1, float3 initB0, float3 initB1,
    inout uint bestErr, inout uint4 bestBlk, inout uint improved)
{
    uint gx = (anisoX != 0u) ? 4u : 3u;
    uint gy = (anisoX != 0u) ? 3u : 4u;
    uint bm = (anisoX != 0u) ? 0x022u : 0x1ceu;
    uint winErr = bestErr;
    uint4 winA03 = 0u, winB03 = 0u, winPr = 0u;
    uint2 winA45 = 0u, winB45 = 0u;
    uint localImp = 0u;

    uint4 qcA03, qcB03; uint2 qcA45, qcB45; float3 uA0, uA1, uB0, uB1; uint flA, flB;
    EncodeHdrCem11_Pow2Quant(initA0, initA1, 6u, qcA03, qcA45, uA0, uA1, flA);
    EncodeHdrCem11_Pow2Quant(initB0, initB1, 6u, qcB03, qcB45, uB0, uB1, flB);
    if (flA != 0u) { float3 tmp = uA0; uA0 = uA1; uA1 = tmp; }
    if (flB != 0u) { float3 tmp = uB0; uB0 = uB1; uB1 = tmp; }

    float3 spA = uA1 - uA0; float3 spA16 = spA * (1.0 / 16.0);
    float3 pwMidA = HdrPerceptWeight3(0.5 * (uA0 + uA1));
    float3 pwSpA = spA * pwMidA; float ddA = dot(spA, pwSpA);
    float3 dAS = (ddA > 1.0) ? (pwSpA * (64.0 / ddA)) : float3(0.0, 0.0, 0.0);

    float3 spB = uB1 - uB0; float3 spB16 = spB * (1.0 / 16.0);
    float3 pwMidB = HdrPerceptWeight3(0.5 * (uB0 + uB1));
    float3 pwSpB = spB * pwMidB; float ddB = dot(spB, pwSpB);
    float3 dBS = (ddB > 1.0) ? (pwSpB * (64.0 / ddB)) : float3(0.0, 0.0, 0.0);
    uint mask25 = seedMask.y;

    uint4 pr = 0u;
    [loop] for (uint gyi = 0u; gyi < gy; ++gyi)
    {
        uint sy = MapGridCoord5H(gyi, gy);
        uint py = min(origin.y + sy, last.y);
        [loop] for (uint gxi = 0u; gxi < gx; ++gxi)
        {
            uint sx = MapGridCoord5H(gxi, gx);
            uint px = min(origin.x + sx, last.x);
            float3 c = FloatToLnsQuad3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float w = (((mask25 >> (sy * 5u + sx)) & 1u) == 0u)
                ? clamp(dot(c - uA0, dAS), 0.0, 64.0)
                : clamp(dot(c - uB0, dBS), 0.0, 64.0);
            uint rk = (w < 11.0) ? 0u : ((w < 32.0) ? 1u : ((w < 54.0) ? 2u : 3u));
            StoreBits4H(pr, (gyi * gx + gxi) * 2u, rk);
        }
    }

    float sse = 0.0, sCCA = 0.0, sCCB = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0, sA0 = 0.0, sA1 = 0.0;
    float3 b00 = 0.0, b01 = 0.0, b11 = 0.0, sB0 = 0.0, sB1 = 0.0;

    [loop] for (uint y = 0u; y < 5u; ++y)
    {
        uint gt = GsCoord5H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 5u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsQuad3_5(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float t = (float)EvalUpsample1P_Row5H(pr, 2u, ASTC_QUANT_4, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float u = 1.0 - t;
            if (((mask25 >> (y * 5u + x)) & 1u) == 0u)
            {
                float3 dc = (c - uA0) * (1.0 / 16.0);
                float3 d = dc - spA16 * t;
                sse += dot(pw, d * d);
                sCCA += dot(pw, dc * dc);
                a00 += pw * (u * u); a01 += pw * (u * t); a11 += pw * (t * t);
                sA0 += pw * (dc * u); sA1 += pw * (dc * t);
            }
            else
            {
                float3 dc = (c - uB0) * (1.0 / 16.0);
                float3 d = dc - spB16 * t;
                sse += dot(pw, d * d);
                sCCB += dot(pw, dc * dc);
                b00 += pw * (u * u); b01 += pw * (u * t); b11 += pw * (t * t);
                sB0 += pw * (dc * u); sB1 += pw * (dc * t);
            }
        }
    }

    uint err = (uint)min(sse, 4000000000.0);
    if (err < winErr)
    {
        winErr = err; winA03 = qcA03; winA45 = qcA45; winB03 = qcB03; winB45 = qcB45; winPr = pr; localImp = 1u;
    }

    float3 rA0, rA1, rB0, rB1;
    SolveUnconstrainedLsH(uA0, a00, a01, a11, sA0, sA1, uA0, uA1, rA0, rA1);
    SolveUnconstrainedLsH(uB0, b00, b01, b11, sB0, sB1, uB0, uB1, rB0, rB1);

    float3 uA0r, uA1r, uB0r, uB1r;
    EncodeHdrCem11_Pow2Quant(rA0, rA1, 6u, qcA03, qcA45, uA0r, uA1r, flA);
    EncodeHdrCem11_Pow2Quant(rB0, rB1, 6u, qcB03, qcB45, uB0r, uB1r, flB);
    if (flA != 0u) { float3 tmp = uA0r; uA0r = uA1r; uA1r = tmp; }
    if (flB != 0u) { float3 tmp = uB0r; uB0r = uB1r; uB1r = tmp; }
    uint eA = EvalClosedFormSseH(uA0, sCCA, a00, a01, a11, sA0, sA1, uA0r, uA1r);
    uint eB = EvalClosedFormSseH(uB0, sCCB, b00, b01, b11, sB0, sB1, uB0r, uB1r);
    uint errR = (eA > 4000000000u - eB) ? 4000000000u : (eA + eB);
    if (errR < winErr)
    {
        winErr = errR; winA03 = qcA03; winA45 = qcA45; winB03 = qcB03; winB45 = qcB45; winPr = pr; localImp = 1u;
    }

    if (localImp != 0u)
    {
        bestErr = winErr;
        bestBlk = Finalize2P_HdrCem11_Pow2Ep(bm, seedMask.x, 6u, winA03, winA45, winB03, winB45, PackW_Pow2_H(winPr, 2u, 12u, 0u));
        improved = 1u;
    }
}
#endif
#endif // ASTC5H_USE_ERR_META

#endif // ASTC_GPU_FIVE_HDR_TILE_HLSL

#ifndef ASTC_GPU_TEN_HDR_TILE_HLSL
#define ASTC_GPU_TEN_HDR_TILE_HLSL

#ifndef BLOCK_X
#define BLOCK_X 10u
#endif
#ifndef BLOCK_Y
#define BLOCK_Y 10u
#endif
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK

#include "AstcGpuBise.hlsl"

// ============================================================================
// ASTC 10x10 HDR Tile Shared Header (Stage 6B)
// ============================================================================

Texture2D<float4> _AstcSourceTex;
SamplerState sampler_LinearClamp;
RWTexture2D<uint4> _AstcDestTex;

#if defined(ASTC10H_USE_ERR_META)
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

float3 FloatToLns3_10(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    float3 hump = min(min(f * (2048.0 / 3.0) + 1.0, 129.0), 410.6 - f * 409.6);
    return e * 2048.0 + hump;
}

float3 FloatToLnsQuad3_10(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    return mad(e, 2048.0, mad(mad(-f, f, f), 540.0, 4.0));
}

float3 FloatToLnsFast3_10(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    return (float3)asuint(v) * (1.0 / 4096.0) - 229296.0;
}

#if defined(ASTC10H_USE_QUAD_LNS)
#define ASTC10H_TO_LNS(c) FloatToLnsQuad3_10(c)
#else
#define ASTC10H_TO_LNS(c) FloatToLns3_10(c)
#endif

float3 HdrPerceptWeight3_10(float3 lns)
{
    float3 t = saturate((lns - 10000.0) * (1.0 / 10000.0));
    return 0.08 + 0.92 * (t * t);
}

uint FloatToHalfU16_10(float x)
{
    float clamped = (x > 0.0) ? min(x, 65504.0) : 0.0;
    return f32tof16(clamped) & 0xFFFFu;
}

void StoreBits2H10(inout uint2 pr, uint bitOff, uint val)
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

void StoreBits4H10(inout uint4 pr, uint bitOff, uint val)
{
    uint w = bitOff >> 5u;
    uint s = bitOff & 31u;
    if (w == 0u)      { pr.x |= val << s; if (s > 24u) pr.y |= val >> (32u - s); }
    else if (w == 1u) { pr.y |= val << s; if (s > 24u) pr.z |= val >> (32u - s); }
    else if (w == 2u) { pr.z |= val << s; if (s > 24u) pr.w |= val >> (32u - s); }
    else              { pr.w |= val << s; }
}

uint ReadBits4H10(uint4 pr, uint bitOff, uint count)
{
    uint w = bitOff >> 5u;
    uint s = bitOff & 31u;
    uint lo = (w == 0u) ? pr.x : ((w == 1u) ? pr.y : ((w == 2u) ? pr.z : pr.w));
    uint hi = (w == 0u) ? pr.y : ((w == 1u) ? pr.z : ((w == 2u) ? pr.w : 0u));
    uint v = lo >> s;
    if (s + count > 32u) v |= hi << (32u - s);
    return v & ((1u << count) - 1u);
}

uint MapGridCoord10H(uint g, uint N)
{
    if (N == 10u) return g;
    if (N == 9u)  return (g <= 3u) ? g : (g + 1u);
    if (N == 8u)  return (g == 0u) ? 0u : ((g == 1u) ? 1u : ((g == 2u) ? 3u : ((g == 3u) ? 4u : ((g == 4u) ? 5u : ((g == 5u) ? 6u : ((g == 6u) ? 8u : 9u))))));
    if (N == 7u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 3u : ((g == 3u) ? 5u : ((g == 4u) ? 6u : ((g == 5u) ? 8u : 9u)))));
    if (N == 6u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 4u : ((g == 3u) ? 5u : ((g == 4u) ? 7u : 9u))));
    if (N == 5u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 5u : ((g == 3u) ? 7u : 9u)));
    if (N == 4u)  return (g == 0u) ? 0u : ((g == 1u) ? 3u : ((g == 2u) ? 6u : 9u));
    if (N == 3u)  return (g == 0u) ? 0u : ((g == 1u) ? 5u : 9u);
    return (g == 0u) ? 0u : 9u;
}

uint GsCoord10H(uint p, uint N)
{
    // Exact ASTC 10x10 Ds = floor((1024 + 5) / 9) = 114 (for N == 10, identically p << 4)
    return (p * 114u * (N - 1u) + 32u) >> 6u;
}

float3 SampleTileGridLns10(uint2 origin, uint2 last, float2 invSize, uint gx, uint gy, uint gxi, uint gyi)
{
    float3 res;
    if ((gx == 10u || gx == 2u) && (gy == 10u || gy == 2u))
    {
        uint sx = (gx == 2u) ? (gxi * 9u) : gxi;
        uint sy = (gy == 2u) ? (gyi * 9u) : gyi;
        uint2 p = min(origin + uint2(sx, sy), last);
        res = ASTC10H_TO_LNS(_AstcSourceTex.Load(int3(p, (int)_AstcMipLevel)).rgb);
    }
    else
    {
        float fx = (gx > 1u) ? ((float)gxi * 9.0 / (float)(gx - 1u)) : 4.5;
        float fy = (gy > 1u) ? ((float)gyi * 9.0 / (float)(gy - 1u)) : 4.5;
        float2 p = min((float2)origin + float2(fx, fy), (float2)last);
        res = ASTC10H_TO_LNS(_AstcSourceTex.SampleLevel(sampler_LinearClamp, (p + 0.5) * invSize, (float)_AstcMipLevel).rgb);
    }
    return res;
}

// ============================================================================
// Exact Centered Closed-Form Post-Refit SSE & Constrained CEM 7 LS Solver
// ============================================================================

uint EvalClosedFormSseH10(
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

void SolveCem7ConstrainedLsH10(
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

void SolveUnconstrainedLsH10(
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

void ComputePcaAxisHdr3_10(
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

uint4 PackHdrMeta10(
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

void UnpackHdrMeta10(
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
// Scalar-Only HDR Endpoint Encoders (CEM 11, CEM 7 Q256/Q96/Q32, CEM 14)
// ============================================================================

void PackHdrCem11Delta_10(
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

void EncodeHdrCem11_8Bit_10(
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
            PackHdrCem11Delta_10(
                majcomp, mv,
                (uint)aS, (uint)b0S, (uint)b1S, (uint)cS,
                ((uint)d0S) & dMask, ((uint)d1S) & dMask,
                v03, v45);
        }
    }

    uq0Lns = (flip != 0u) ? decHi : decLo;
    uq1Lns = (flip != 0u) ? decLo : decHi;
}

#if defined(F10HO_CEM11) || defined(F10HO_MAIN)
void EncodeHdrCem11_CodeOnly_Fast10(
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
        PackHdrCem11Delta_10(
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

void UnpackHdrCem7_10(uint4 uq, out float3 decLow, out float3 decHigh)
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

void SelectHdrCem7Raw_10(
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

uint SafeQ96C0_10(uint v)
{
    uint lo = v & 63u;
    uint r = v;
    if (lo == 63u && v < 192u) r = v - 1u;
    else if (lo == 0u && v >= 160u) r = v + 1u;
    return r;
}

uint SafeQ96E0_10(uint v)
{
    uint lo = v & 31u;
    uint r = v;
    if (lo == 31u && v < 224u) r = v - 1u;
    else if (lo == 0u && v >= 160u) r = v + 1u;
    return r;
}

void EncodeHdrCem7_8Bit_10(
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
    SelectHdrCem7Raw_10(low, high, codes, decLow, decHigh);
    uq0Lns = (flip != 0u) ? decHigh : decLow;
    uq1Lns = (flip != 0u) ? decLow : decHigh;
}

void EncodeHdrCem7_Quant_10(
    float3 inE0, float3 inE1, uint isQ96U,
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
    SelectHdrCem7Raw_10(low, high, bestRaw, tmpLo, tmpHi);

    uint4 qc, uq;
    if (isQ96U != 0u)
    {
        qc.x = AstcQuantizeColor(SafeQ96C0_10(bestRaw.x), ASTC_QUANT_96, uq.x);
        qc.y = AstcQuantizeColor(SafeQ96E0_10(bestRaw.y), ASTC_QUANT_96, uq.y);
        qc.z = AstcQuantizeColor(SafeQ96E0_10(bestRaw.z), ASTC_QUANT_96, uq.z);
        qc.w = AstcQuantizeColor(SafeQ96E0_10(bestRaw.w), ASTC_QUANT_96, uq.w);
    }
    else
    {
        qc = (bestRaw * 31u + 127u) / 255u;
        uint qxB = (bestRaw.x >> 6u) << 3u;
        uint qyB = (bestRaw.y >> 5u) << 2u;
        uint qzB = (bestRaw.z >> 5u) << 2u;
        uint qwB = (bestRaw.w >> 5u) << 2u;
        qc.x = clamp(qc.x, qxB, qxB + 7u);
        qc.y = clamp(qc.y, qyB, qyB + 3u);
        qc.z = clamp(qc.z, qzB, qzB + 3u);
        qc.w = clamp(qc.w, qwB, qwB + 3u);
        uq = (qc << 3u) | (qc >> 2u);
    }

    float3 decLow, decHigh;
    UnpackHdrCem7_10(uq, decLow, decHigh);
    qCodes = qc;
    uq0Lns = (flip != 0u) ? decHigh : decLow;
    uq1Lns = (flip != 0u) ? decLow : decHigh;
}

uint QuantQ96CodeOnly_H10(uint c8)
{
    uint upper = c8 >> 7u;
    uint folded = c8 ^ (upper * 255u);
    uint scaled = folded * 95u + 127u;
    uint rank = (scaled + 1u + (scaled >> 8u)) >> 8u;
    uint w = folded >> 5u;
    uint mask = (w == 0u) ? 0x10101010u : ((w == 1u) ? 0x80800000u : ((w == 2u) ? 0u : 0x04040400u));
    rank += (mask >> (folded & 31u)) & 1u;
    uint m = (rank * 0xAAABu) >> 17u;
    uint d = rank - m * 3u;
    return (d << 5u) | (m << 1u) | upper;
}

void EncodeHdrCem7_Q96_CodeOnly_10(
    float3 inE0, float3 inE1,
    out uint4 qCodes,
    out uint flip)
{
    float3 e0 = clamp(inE0, 0.0, 65535.0);
    float3 e1 = clamp(inE1, 0.0, 65535.0);
    flip = (dot(e0, float3(1.0, 1.0, 1.0)) > dot(e1, float3(1.0, 1.0, 1.0))) ? 1u : 0u;
    float3 low  = (flip != 0u) ? e1 : e0;
    float3 high = (flip != 0u) ? e0 : e1;

    uint4 bestRaw; float3 tmpLo, tmpHi;
    SelectHdrCem7Raw_10(low, high, bestRaw, tmpLo, tmpHi);

    qCodes = uint4(
        QuantQ96CodeOnly_H10(SafeQ96C0_10(bestRaw.x)),
        QuantQ96CodeOnly_H10(SafeQ96E0_10(bestRaw.y)),
        QuantQ96CodeOnly_H10(SafeQ96E0_10(bestRaw.z)),
        QuantQ96CodeOnly_H10(SafeQ96E0_10(bestRaw.w)));
}

void EncodeHdrCem14_8Bit_10(
    float3 inE0, float3 inE1, float a0_255, float a1_255,
    out uint4 v03, out uint4 v47,
    out float4 uq0, out float4 uq1,
    out uint flip)
{
    uint2 v45;
    float3 u0Rgb, u1Rgb;
    EncodeHdrCem11_8Bit_10(inE0, inE1, v03, v45, u0Rgb, u1Rgb, flip);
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

uint FastQuantH10(float w, uint wq)
{
    uint res = 0u;
    if      (wq == ASTC_QUANT_2)  res = (w >= 32.0) ? 1u : 0u;
    else if (wq == ASTC_QUANT_3)  res = (w < 16.0) ? 0u : ((w < 48.0) ? 1u : 2u);
    else if (wq == ASTC_QUANT_4)  res = (w < 11.0) ? 0u : ((w < 32.0) ? 1u : ((w < 54.0) ? 2u : 3u));
    else if (wq == ASTC_QUANT_5)  res = min((uint)((w + 8.0) * 0.0625), 4u);
    else if (wq == ASTC_QUANT_6)  res = (w < 6.0) ? 0u : ((w < 19.0) ? 1u : ((w < 32.0) ? 2u : ((w < 45.0) ? 3u : ((w < 58.0) ? 4u : 5u))));
    else if (wq == ASTC_QUANT_8)  res = (w < 32.0) ? min((uint)((w + 4.5) * (1.0 / 9.0)), 3u) : min((uint)((w + 3.5) * (1.0 / 9.0)), 7u);
#if defined(ASTC10H_USE_Q10)
    else if (wq == ASTC_QUANT_10) res = (w < 32.0) ? min((uint)((w + 3.5) * (1.0 / 7.0)), 4u) : min((uint)((w + 2.5) * (1.0 / 7.0)), 9u);
#endif
#if defined(ASTC10H_USE_Q12)
    else if (wq == ASTC_QUANT_12) res = (w < 32.0) ? min((uint)((w + 3.0) * (1.0 / 5.8)), 5u) : (11u - min((uint)((64.0 - w + 3.0) * (1.0 / 5.8)), 5u));
#endif
    else if (wq == ASTC_QUANT_16) res = (w < 32.0) ? min((uint)((w + 2.0) * 0.25), 7u) : min((uint)((w + 1.0) * 0.25), 15u);
    else                          res = (w < 32.0) ? min((uint)((w + 1.0) * 0.5), 15u) : min((uint)(w * 0.5), 31u);
    return res;
}

uint FastUnquantH10(uint rk, uint wq)
{
    uint res = 0u;
    if      (wq == ASTC_QUANT_2)  res = rk * 64u;
    else if (wq == ASTC_QUANT_3)  res = rk * 32u;
    else if (wq == ASTC_QUANT_4)  res = 21u * rk + (rk >> 1u);
    else if (wq == ASTC_QUANT_5)  res = rk * 16u;
    else if (wq == ASTC_QUANT_6)  res = ((rk < 4u ? 0x27190c00u : 0x00004034u) >> ((rk & 3u) * 8u)) & 127u;
    else if (wq == ASTC_QUANT_8)  res = 9u * rk + (rk >> 2u);
#if defined(ASTC10H_USE_Q10)
    else if (wq == ASTC_QUANT_10) res = (rk <= 4u) ? (rk * 7u) : ((rk == 9u) ? 64u : (rk * 7u + 1u));
#endif
#if defined(ASTC10H_USE_Q12)
    else if (wq == ASTC_QUANT_12) { uint r = (rk < 6u) ? rk : (11u - rk); uint v = (r == 0u) ? 0u : ((r == 5u) ? 28u : (r * 6u - 1u)); res = (rk < 6u) ? v : (64u - v); }
#endif
    else if (wq == ASTC_QUANT_16) { res = (rk << 2u) | (rk >> 2u); if (rk >= 8u) res += 1u; }
    else                          { res = (rk << 1u) | (rk >> 4u); if (rk >= 16u) res += 1u; }
    return res;
}

uint4 PackW_Pow2_H10(uint4 pr, uint bpr, uint total, uint flip)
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

uint ReadFlippedRankH10(uint4 pr, uint bpr, uint idx, uint total, uint maxRk, uint fl)
{
    uint s = (idx < total) ? ReadBits4H10(pr, idx * bpr, bpr) : 0u;
    uint sf = fl * maxRk + s - fl * 2u * s;
    return (idx < total) ? sf : 0u;
}

uint4 PackW_Q3_H10(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = ReadFlippedRankH10(pr, bpr, i + 0u, total, 2u, fl);
        uint s1 = ReadFlippedRankH10(pr, bpr, i + 1u, total, 2u, fl);
        uint s2 = ReadFlippedRankH10(pr, bpr, i + 2u, total, 2u, fl);
        uint s3 = ReadFlippedRankH10(pr, bpr, i + 3u, total, 2u, fl);
        uint s4 = ReadFlippedRankH10(pr, bpr, i + 4u, total, 2u, fl);
        uint T = AstcPack5Trits(s0, s1, s2, s3, s4);
        uint rem = min(total - i, 5u);
        uint nBits = (rem == 5u) ? 8u : ((rem == 4u) ? 7u : ((rem == 3u) ? 5u : ((rem == 2u) ? 4u : 2u)));
        AstcWriteBits128(ws, bitPos, nBits, T & ((1u << nBits) - 1u));
        bitPos += nBits;
    }
    return ws;
}

uint Q6SymH10(uint rk)
{
    return (0x135420u >> (rk * 4u)) & 15u;
}

uint4 PackW_Q6_H10(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = Q6SymH10(ReadFlippedRankH10(pr, bpr, i + 0u, total, 5u, fl));
        uint s1 = Q6SymH10(ReadFlippedRankH10(pr, bpr, i + 1u, total, 5u, fl));
        uint s2 = Q6SymH10(ReadFlippedRankH10(pr, bpr, i + 2u, total, 5u, fl));
        uint s3 = Q6SymH10(ReadFlippedRankH10(pr, bpr, i + 3u, total, 5u, fl));
        uint s4 = Q6SymH10(ReadFlippedRankH10(pr, bpr, i + 4u, total, 5u, fl));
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

#if defined(ASTC10H_USE_Q10)
uint4 PackW_Q10_H10(uint4 pr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint r0 = ReadFlippedRankH10(pr, 4u, i + 0u, total, 9u, fl);
        uint r1 = ReadFlippedRankH10(pr, 4u, i + 1u, total, 9u, fl);
        uint r2 = ReadFlippedRankH10(pr, 4u, i + 2u, total, 9u, fl);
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

#if defined(ASTC10H_USE_Q12)
uint Q12SymH10(uint rk)
{
    return ((rk < 8u) ? (0x7BA62840u >> (rk * 4u)) : (0x1593u >> ((rk - 8u) * 4u))) & 15u;
}

uint4 PackW_Q12_16_H10(uint2 pr, uint flip)
{
    uint4 ws = 0u;
    [unroll] for (uint g = 0u; g < 3u; ++g)
    {
        uint base = g * 5u;
        uint s0 = (((base + 0u) < 8u) ? (pr.x >> ((base + 0u) * 4u)) : (pr.y >> (((base + 0u) - 8u) * 4u))) & 15u;
        uint s1 = (((base + 1u) < 8u) ? (pr.x >> ((base + 1u) * 4u)) : (pr.y >> (((base + 1u) - 8u) * 4u))) & 15u;
        uint s2 = (((base + 2u) < 8u) ? (pr.x >> ((base + 2u) * 4u)) : (pr.y >> (((base + 2u) - 8u) * 4u))) & 15u;
        uint s3 = (((base + 3u) < 8u) ? (pr.x >> ((base + 3u) * 4u)) : (pr.y >> (((base + 3u) - 8u) * 4u))) & 15u;
        uint s4 = (((base + 4u) < 8u) ? (pr.x >> ((base + 4u) * 4u)) : (pr.y >> (((base + 4u) - 8u) * 4u))) & 15u;
        if (flip != 0u) { s0 = 11u - s0; s1 = 11u - s1; s2 = 11u - s2; s3 = 11u - s3; s4 = 11u - s4; }
        s0 = Q12SymH10(s0); s1 = Q12SymH10(s1); s2 = Q12SymH10(s2); s3 = Q12SymH10(s3); s4 = Q12SymH10(s4);
        uint T = AstcPack5Trits(s0 >> 2u, s1 >> 2u, s2 >> 2u, s3 >> 2u, s4 >> 2u);
        uint chunk18 = (s0 & 3u) | ((T & 3u) << 2u)
                     | ((s1 & 3u) << 4u) | (((T >> 2u) & 3u) << 6u)
                     | ((s2 & 3u) << 8u) | (((T >> 4u) & 1u) << 10u)
                     | ((s3 & 3u) << 11u) | (((T >> 5u) & 3u) << 13u)
                     | ((s4 & 3u) << 15u) | (((T >> 7u) & 1u) << 17u);
        AstcWriteBits128(ws, g * 18u, 18u, chunk18);
    }
    uint s15 = (pr.y >> 28u) & 15u;
    if (flip != 0u) s15 = 11u - s15;
    s15 = Q12SymH10(s15);
    uint T15 = AstcPack5Trits(s15 >> 2u, 0u, 0u, 0u, 0u);
    AstcWriteBits128(ws, 54u, 4u, (s15 & 3u) | ((T15 & 3u) << 2u));
    return ws;
}
#endif

uint4 PackW_Quints_H10(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint fl = (flip != 0u) ? 1u : 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint s0 = ReadFlippedRankH10(pr, bpr, i + 0u, total, 4u, fl);
        uint s1 = ReadFlippedRankH10(pr, bpr, i + 1u, total, 4u, fl);
        uint s2 = ReadFlippedRankH10(pr, bpr, i + 2u, total, 4u, fl);
        uint Q = AstcPack3Quints(s0, s1, s2);
        uint rem = min(total - i, 3u);
        uint nBits = (rem == 3u) ? 7u : ((rem == 2u) ? 5u : 3u);
        AstcWriteBits128(ws, bitPos, nBits, Q & ((1u << nBits) - 1u));
        bitPos += nBits;
    }
    return ws;
}

uint4 PackW_Any_H10(uint4 pr, uint bpr, uint total, uint packKind, uint flip)
{
    uint4 ws;
    if (packKind == 0u)      ws = PackW_Pow2_H10(pr, bpr, total, flip);
#if defined(ASTC10H_USE_Q10)
    else if (packKind == 3u) ws = PackW_Q10_H10(pr, total, flip);
#endif
#if defined(ASTC10H_USE_Q12)
    else if (packKind == 4u) ws = PackW_Q12_16_H10(pr.xy, flip);
#endif
    else if (packKind == 5u) ws = PackW_Quints_H10(pr, bpr, total, flip);
    else if (packKind == 2u) ws = PackW_Q6_H10(pr, bpr, total, flip);
    else                     ws = PackW_Q3_H10(pr, bpr, total, flip);
    return ws;
}

uint4 PackW_DualPow2_H10(uint4 pr0, uint4 pr1, uint bpr, uint gridCount, uint flip0, uint flip1)
{
    uint4 ws = 0u;
    uint bitPos = 0u;
    uint fm0 = (flip0 != 0u) ? ((1u << bpr) - 1u) : 0u;
    uint fm1 = (flip1 != 0u) ? ((1u << bpr) - 1u) : 0u;
    [loop] for (uint i = 0u; i < gridCount; ++i)
    {
        AstcWriteBits128(ws, bitPos, bpr, ReadBits4H10(pr0, i * bpr, bpr) ^ fm0); bitPos += bpr;
        AstcWriteBits128(ws, bitPos, bpr, ReadBits4H10(pr1, i * bpr, bpr) ^ fm1); bitPos += bpr;
    }
    return ws;
}

uint4 MergeWeightsRev_H10(uint4 hdr, uint4 ws)
{
    return hdr | uint4(0u, reversebits(ws.z), reversebits(ws.y), reversebits(ws.x));
}

uint4 Finalize1P_HdrCem11_10(uint bm, uint4 v03, uint2 v45, uint4 ws)
{
    uint4 hdr = uint4(bm | (11u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, v03.x);
    AstcWriteBits128(hdr, 25u, 8u, v03.y);
    AstcWriteBits128(hdr, 33u, 8u, v03.z);
    AstcWriteBits128(hdr, 41u, 8u, v03.w);
    AstcWriteBits128(hdr, 49u, 8u, v45.x);
    AstcWriteBits128(hdr, 57u, 8u, v45.y);
    return MergeWeightsRev_H10(hdr, ws);
}

uint4 Finalize1P_HdrCem7_10(uint bm, uint4 codes, uint4 ws)
{
    uint4 hdr = uint4(bm | (7u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, codes.x);
    AstcWriteBits128(hdr, 25u, 8u, codes.y);
    AstcWriteBits128(hdr, 33u, 8u, codes.z);
    AstcWriteBits128(hdr, 41u, 8u, codes.w);
    return MergeWeightsRev_H10(hdr, ws);
}

uint4 Finalize1P_HdrCem7_Q96_10(uint bm, uint4 qc, uint4 ws)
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
    return MergeWeightsRev_H10(hdr, ws);
}

uint4 Finalize1P_HdrCem7_Q32_10(uint bm, uint4 qc, uint4 ws)
{
    uint4 hdr = uint4(bm | (7u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 5u, qc.x & 31u);
    AstcWriteBits128(hdr, 22u, 5u, qc.y & 31u);
    AstcWriteBits128(hdr, 27u, 5u, qc.z & 31u);
    AstcWriteBits128(hdr, 32u, 5u, qc.w & 31u);
    return MergeWeightsRev_H10(hdr, ws);
}

uint4 Finalize1P_HdrCem14_10(uint bm, uint4 v03, uint4 v47, uint4 ws)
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
    return MergeWeightsRev_H10(hdr, ws);
}

uint4 Finalize1P_Dp_HdrCem11_10(uint bm, uint wb, uint ccs, uint4 v03, uint2 v45, uint4 ws)
{
    uint4 hdr = uint4(bm | (11u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, v03.x);
    AstcWriteBits128(hdr, 25u, 8u, v03.y);
    AstcWriteBits128(hdr, 33u, 8u, v03.z);
    AstcWriteBits128(hdr, 41u, 8u, v03.w);
    AstcWriteBits128(hdr, 49u, 8u, v45.x);
    AstcWriteBits128(hdr, 57u, 8u, v45.y);
    AstcWriteBits128(hdr, 126u - wb, 2u, ccs & 3u);
    return MergeWeightsRev_H10(hdr, ws);
}

uint4 Finalize1P_Dp_HdrCem7_10(uint bm, uint wb, uint ccs, uint4 codes, uint4 ws)
{
    uint4 hdr = uint4(bm | (7u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, codes.x);
    AstcWriteBits128(hdr, 25u, 8u, codes.y);
    AstcWriteBits128(hdr, 33u, 8u, codes.z);
    AstcWriteBits128(hdr, 41u, 8u, codes.w);
    AstcWriteBits128(hdr, 126u - wb, 2u, ccs & 3u);
    return MergeWeightsRev_H10(hdr, ws);
}

uint4 Finalize2P_HdrCem7_Q32_10(uint bm, uint seed, uint4 qcA, uint4 qcB, uint4 ws)
{
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (7u << 25u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 29u, 5u, qcA.x & 31u);
    AstcWriteBits128(hdr, 34u, 5u, qcA.y & 31u);
    AstcWriteBits128(hdr, 39u, 5u, qcA.z & 31u);
    AstcWriteBits128(hdr, 44u, 5u, qcA.w & 31u);
    AstcWriteBits128(hdr, 49u, 5u, qcB.x & 31u);
    AstcWriteBits128(hdr, 54u, 5u, qcB.y & 31u);
    AstcWriteBits128(hdr, 59u, 5u, qcB.z & 31u);
    AstcWriteBits128(hdr, 64u, 5u, qcB.w & 31u);
    return MergeWeightsRev_H10(hdr, ws);
}

// ============================================================================
// Exact Khronos ASTC 10x10 2D Hardware Weight Infill (All gx, gy in 2..10)
// ============================================================================

uint EvalUpsample1P_Row10H(uint4 pr, uint bpr, uint wq, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 10u) ? (x << 4u) : GsCoord10H(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = FastUnquantH10(ReadBits4H10(pr, (r0Base + js) * bpr, bpr), wq);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = FastUnquantH10(ReadBits4H10(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr), wq);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = FastUnquantH10(ReadBits4H10(pr, (r1Base + js) * bpr, bpr), wq);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = FastUnquantH10(ReadBits4H10(pr, (r0Base + js1) * bpr, bpr), wq);
        uint p01 = FastUnquantH10(ReadBits4H10(pr, (r1Base + js ) * bpr, bpr), wq);
        uint p11 = FastUnquantH10(ReadBits4H10(pr, (r1Base + js1) * bpr, bpr), wq);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

#if !defined(ASTC10H_USE_CHECKER50)
uint EvalUpsample6x6Q5_Row10H(uint4 pr, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = GsCoord10H(x, 6u);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = ReadBits4H10(pr, (r0Base + js) * 3u, 3u) << 4u;
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = ReadBits4H10(pr, (r0Base + min(js + 1u, 5u)) * 3u, 3u) << 4u;
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = ReadBits4H10(pr, (r1Base + js) * 3u, 3u) << 4u;
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, 5u);
        uint p10 = ReadBits4H10(pr, (r0Base + js1) * 3u, 3u) << 4u;
        uint p01 = ReadBits4H10(pr, (r1Base + js ) * 3u, 3u) << 4u;
        uint p11 = ReadBits4H10(pr, (r1Base + js1) * 3u, 3u) << 4u;
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}
#endif

// ============================================================================
// Grid Projection & Exact 100-Px / Checker50 Perceptual SSE + Closed-Form Post-Refit
// ============================================================================

#if defined(ASTC10H_USE_ERR_META)
uint4 ProjectGridHdr_1P_10(
    uint2 origin, uint2 last,
    float3 e0, float3 e1,
    uint gx, uint gy, uint wq, uint bpr)
{
    float3 dir = e1 - e0;
    float dd = dot(dir, dir);
    float3 dirScaled = (dd > 1.0) ? (dir * (64.0 / dd)) : float3(0.0, 0.0, 0.0);
    float2 invSize = float2(1.0 / (float)_AstcSrcWidth, 1.0 / (float)_AstcSrcHeight);

    uint4 pr = 0u;
    [loop] for (uint gyi = 0u; gyi < gy; ++gyi)
    {
        [loop] for (uint gxi = 0u; gxi < gx; ++gxi)
        {
            float3 c = SampleTileGridLns10(origin, last, invSize, gx, gy, gxi, gyi);
            float w = clamp(dot(c - e0, dirScaled), 0.0, 64.0);
            StoreBits4H10(pr, (gyi * gx + gxi) * bpr, FastQuantH10(w, wq));
        }
    }
    return pr;
}

uint EvalLsSseHdr_Grid_10(
    uint2 origin, uint2 last,
    uint4 pr, uint bpr, uint gx, uint gy, uint wq,
    float3 uq0, float3 uq1, uint isCem7U,
    out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float sse = 0.0;
    float sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0;
    float3 sC = 0.0, sTC = 0.0;
    float3 span = uq1 - uq0;

    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint gt = (gy == 10u) ? (y << 4u) : GsCoord10H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);

        [loop] for (uint x = 0u; x < 10u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC10H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3_10(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float t = (float)EvalUpsample1P_Row10H(pr, bpr, wq, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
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

    if (isCem7U != 0u) SolveCem7ConstrainedLsH10(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);
    else               SolveUnconstrainedLsH10(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);

    outSCC = sCC; outS00 = s00; outS01 = s01; outS11 = s11; outR0 = r0; outR1 = r1;
    return (uint)min(sse, 4000000000.0);
}

#if defined(ASTC10H_USE_CHECKER50)
uint EvalLsSseHdr_Grid_Checker50(
    uint2 origin, uint2 last,
    uint4 pr, uint bpr, uint gx, uint gy, uint wq, uint yStep,
    float3 uq0, float3 uq1, uint isCem7U,
    out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float sse = 0.0;
    float sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0;
    float3 sC = 0.0, sTC = 0.0;
    float3 span = uq1 - uq0;

    [loop] for (uint y = 0u; y < 10u; y += yStep)
    {
        uint gt = (gy == 10u) ? (y << 4u) : GsCoord10H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);
        uint x0 = (yStep == 2u) ? ((y >> 1u) & 1u) : (y & 1u);

        [loop] for (uint k = 0u; k < 5u; ++k)
        {
            uint x = x0 + k * 2u;
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC10H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3_10(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float t = (float)EvalUpsample1P_Row10H(pr, bpr, wq, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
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

    if (isCem7U != 0u) SolveCem7ConstrainedLsH10(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);
    else               SolveUnconstrainedLsH10(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);

    float kScale = (yStep == 2u) ? 4.0 : 2.0;
    outSCC = sCC * kScale; outS00 = s00 * kScale; outS01 = s01 * kScale; outS11 = s11 * kScale; outR0 = r0 * kScale; outR1 = r1 * kScale;
    return (uint)min(sse * kScale, 4000000000.0);
}

uint EncodeGrid1P_HdrCem11_Checker50(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind, uint yStep,
    out uint4 outBlk)
{
    uint4 v03; uint2 v45; float3 u0, u1; uint flip;
    EncodeHdrCem11_8Bit_10(initE0, initE1, v03, v45, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_Checker50(origin, last, pr, bpr, gx, gy, wq, yStep, u0, u1, 0u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestV03 = v03; uint2 bestV45 = v45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_8Bit_10(ref0, ref1, v03, v45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestV03 = v03; bestV45 = v45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11_10(bm, bestV03, bestV45, PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem7_Quant_Checker50(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind, uint isQ96U,
    out uint4 outBlk)
{
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Quant_10(initE0, initE1, isQ96U, qc, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_Checker50(origin, last, pr, bpr, gx, gy, wq, 1u, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc = qc; uint bestFlip = flip;

    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Quant_10(ref0, ref1, isQ96U, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestQc = qcR; bestFlip = flipR;
    }
    uint4 ws = PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip);
    outBlk = (isQ96U != 0u) ? Finalize1P_HdrCem7_Q96_10(bm, bestQc, ws) : Finalize1P_HdrCem7_Q32_10(bm, bestQc, ws);
    return bestErr;
}
#endif

#if defined(ASTC10H_USE_C50_THO)
uint EvalLsSseHdr_Grid_C50_10(
    uint2 origin, uint2 last,
    uint4 pr, uint bpr, uint gx, uint gy, uint wq,
    float3 uq0, float3 uq1, uint isCem7U,
    out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float sse = 0.0;
    float sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0;
    float3 sC = 0.0, sTC = 0.0;
    float3 span = uq1 - uq0;

    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint gt = (gy == 10u) ? (y << 4u) : GsCoord10H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);
        uint x0 = y & 1u;

        [loop] for (uint k = 0u; k < 5u; ++k)
        {
            uint x = x0 + k * 2u;
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC10H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3_10(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float t = (float)EvalUpsample1P_Row10H(pr, bpr, wq, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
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

    if (isCem7U != 0u) SolveCem7ConstrainedLsH10(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);
    else               SolveUnconstrainedLsH10(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);

    outSCC = sCC * 2.0; outS00 = s00 * 2.0; outS01 = s01 * 2.0; outS11 = s11 * 2.0; outR0 = r0 * 2.0; outR1 = r1 * 2.0;
    return (uint)min(sse * 2.0, 4000000000.0);
}

uint EncodeGrid1P_HdrCem11_C50_10(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 v03; uint2 v45; float3 u0, u1; uint flip;
    EncodeHdrCem11_8Bit_10(initE0, initE1, v03, v45, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_C50_10(origin, last, pr, bpr, gx, gy, wq, u0, u1, 0u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestV03 = v03; uint2 bestV45 = v45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_8Bit_10(ref0, ref1, v03, v45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestV03 = v03; bestV45 = v45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11_10(bm, bestV03, bestV45, PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem7_C50_10(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 codes; float3 u0, u1; uint flip;
    EncodeHdrCem7_8Bit_10(initE0, initE1, codes, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_C50_10(origin, last, pr, bpr, gx, gy, wq, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestCodes = codes; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem7_8Bit_10(ref0, ref1, codes, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestCodes = codes; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem7_10(bm, bestCodes, PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem7_Quant_C50_10(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind, uint isQ96U,
    out uint4 outBlk)
{
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Quant_10(initE0, initE1, isQ96U, qc, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_C50_10(origin, last, pr, bpr, gx, gy, wq, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc = qc; uint bestFlip = flip;

    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Quant_10(ref0, ref1, isQ96U, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestQc = qcR; bestFlip = flipR;
    }
    uint4 ws = PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip);
    outBlk = (isQ96U != 0u) ? Finalize1P_HdrCem7_Q96_10(bm, bestQc, ws) : Finalize1P_HdrCem7_Q32_10(bm, bestQc, ws);
    return bestErr;
}
#endif

uint EncodeGrid1P_HdrCem11_10(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 v03; uint2 v45; float3 u0, u1; uint flip;
    EncodeHdrCem11_8Bit_10(initE0, initE1, v03, v45, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_10(origin, last, pr, bpr, gx, gy, wq, u0, u1, 0u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestV03 = v03; uint2 bestV45 = v45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_8Bit_10(ref0, ref1, v03, v45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestV03 = v03; bestV45 = v45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11_10(bm, bestV03, bestV45, PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem7_10(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 codes; float3 u0, u1; uint flip;
    EncodeHdrCem7_8Bit_10(initE0, initE1, codes, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_10(origin, last, pr, bpr, gx, gy, wq, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestCodes = codes; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem7_8Bit_10(ref0, ref1, codes, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestCodes = codes; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem7_10(bm, bestCodes, PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

uint EncodeGrid1P_HdrCem7_Quant_10(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind, uint isQ96U,
    out uint4 outBlk)
{
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Quant_10(initE0, initE1, isQ96U, qc, u0, u1, flip);
    uint4 pr = ProjectGridHdr_1P_10(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_10(origin, last, pr, bpr, gx, gy, wq, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc = qc; uint bestFlip = flip;

    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Quant_10(ref0, ref1, isQ96U, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestQc = qcR; bestFlip = flipR;
    }
    uint4 ws = PackW_Any_H10(pr, bpr, gx * gy, packKind, bestFlip);
    outBlk = (isQ96U != 0u) ? Finalize1P_HdrCem7_Q96_10(bm, bestQc, ws) : Finalize1P_HdrCem7_Q32_10(bm, bestQc, ws);
    return bestErr;
}

#if !defined(ASTC10H_USE_CHECKER50)
uint4 Project6x6Q5Hdr_1P_10(uint2 origin, uint2 last, float3 e0, float3 e1)
{
    float3 dir = e1 - e0;
    float dd = dot(dir, dir);
    float3 dirScaled = (dd > 1.0) ? (dir * (64.0 / dd)) : float3(0.0, 0.0, 0.0);
    float2 invSize = float2(1.0 / (float)_AstcSrcWidth, 1.0 / (float)_AstcSrcHeight);

    uint4 pr = 0u;
    [loop] for (uint gyi = 0u; gyi < 6u; ++gyi)
    {
        [loop] for (uint gxi = 0u; gxi < 6u; ++gxi)
        {
            float3 c = SampleTileGridLns10(origin, last, invSize, 6u, 6u, gxi, gyi);
            float w = clamp(dot(c - e0, dirScaled), 0.0, 64.0);
            StoreBits4H10(pr, (gyi * 6u + gxi) * 3u, min((uint)((w + 8.0) * 0.0625), 4u));
        }
    }
    return pr;
}

uint EvalLsSseHdr_6x6Q5_10(
    uint2 origin, uint2 last, uint4 pr,
    float3 uq0, float3 uq1,
    out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float sse = 0.0, sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0, sC = 0.0, sTC = 0.0;
    float3 span = uq1 - uq0;
    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint gt = GsCoord10H(y, 6u);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, 5u);
        uint r0Base = jt * 6u, r1Base = jt1 * 6u;
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 10u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC10H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3_10(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float t = (float)EvalUpsample6x6Q5_Row10H(pr, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float3 d = (c - (uq0 + span * t)) * (1.0 / 16.0);
            sse += dot(pw, d * d);
            sCC += dot(pw, dc * dc);
            float3 pt = pw * t;
            sW += pw; sT += pt; sTT += pt * t; sC += pw * dc; sTC += pt * dc;
        }
    }
    float3 s01 = sT - sTT; float3 s00 = sW - sT - s01; float3 s11 = sTT;
    float3 r0 = sC - sTC; float3 r1 = sTC;
    SolveCem7ConstrainedLsH10(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);
    outSCC = sCC; outS00 = s00; outS01 = s01; outS11 = s11; outR0 = r0; outR1 = r1;
    return (uint)min(sse, 4000000000.0);
}
#endif

// 0x118 (6x6 Q5 CEM 7 Q96) with 100-px ASTC infill (Thorough) or fused 36-knot 1-pass (Medium)!
uint Encode6x6Q5_HdrCem7_10(
    uint2 origin, uint2 last,
    inout float3 ioE0, inout float3 ioE1, uint iters,
    out uint4 outBlk)
{
    uint bestErr = 0xFFFFFFFFu;
    uint4 bestQc = 0u; uint bestFlip = 0u; uint4 bestPr = 0u;
#if defined(ASTC10H_ALLOW_ITER2)
    float3 curE0 = ioE0, curE1 = ioE1;
    [loop] for (uint iter = 0u; iter < iters; ++iter)
    {
        uint4 qc; float3 u0, u1; uint flip;
        EncodeHdrCem7_Quant_10(curE0, curE1, 1u, qc, u0, u1, flip);
        uint4 pr = Project6x6Q5Hdr_1P_10(origin, last, u0, u1);
        float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
        uint err = EvalLsSseHdr_6x6Q5_10(origin, last, pr, u0, u1, ref0, ref1, sCC, s00, s01, s11, r0, r1);
        if (err < bestErr)
        {
            bestErr = err;
            bestQc = qc; bestFlip = flip; bestPr = pr;
        }
        uint4 qcR; float3 u0r, u1r; uint flipR;
        EncodeHdrCem7_Quant_10(ref0, ref1, 1u, qcR, u0r, u1r, flipR);
        uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
        if (errR < bestErr)
        {
            bestErr = errR;
            bestQc = qcR; bestFlip = flipR; bestPr = pr;
        }
        curE0 = ref0; curE1 = ref1;
    }
    ioE0 = curE0; ioE1 = curE1;
#elif defined(ASTC10H_USE_CHECKER50)
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Quant_10(ioE0, ioE1, 1u, qc, u0, u1, flip);
    float3 span = u1 - u0;
    float dd = dot(span, span);
    float3 dirS = (dd > 1.0) ? (span * (64.0 / dd)) : float3(0.0, 0.0, 0.0);
    uint4 pr = 0u;
    float sse = 0.0, sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0, sC = 0.0, sTC = 0.0;
    [loop] for (uint gyi = 0u; gyi < 6u; ++gyi)
    {
        uint py = min(origin.y + MapGridCoord10H(gyi, 6u), last.y);
        [loop] for (uint gxi = 0u; gxi < 6u; ++gxi)
        {
            uint px = min(origin.x + MapGridCoord10H(gxi, 6u), last.x);
            float3 c = FloatToLnsQuad3_10(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3_10(c);
            float3 dc = (c - u0) * (1.0 / 16.0);
            float w = clamp(dot(c - u0, dirS), 0.0, 64.0);
            uint rk = min((uint)((w + 8.0) * 0.0625), 4u);
            StoreBits4H10(pr, (gyi * 6u + gxi) * 3u, rk);
            float t = (float)rk * 0.25;
            float3 d = (c - (u0 + span * t)) * (1.0 / 16.0);
            sse += dot(pw, d * d);
            sCC += dot(pw, dc * dc);
            float3 pt = pw * t;
            sW += pw; sT += pt; sTT += pt * t; sC += pw * dc; sTC += pt * dc;
        }
    }
    const float kScale100 = 100.0 / 36.0;
    float3 s01 = (sT - sTT) * kScale100;
    float3 s00 = (sW - sT - (sT - sTT)) * kScale100;
    float3 s11 = sTT * kScale100;
    float3 r0  = (sC - sTC) * kScale100;
    float3 r1  = sTC * kScale100;
    sCC *= kScale100;
    float3 ref0, ref1;
    SolveCem7ConstrainedLsH10(u0, s00, s01, s11, r0, r1, u0, u1, ref0, ref1);
    bestErr = (uint)min(sse * kScale100, 4000000000.0);
    bestQc = qc; bestFlip = flip; bestPr = pr;
    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Quant_10(ref0, ref1, 1u, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestQc = qcR; bestFlip = flipR;
    }
    ioE0 = ref0; ioE1 = ref1;
#else
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Quant_10(ioE0, ioE1, 1u, qc, u0, u1, flip);
    uint4 pr = Project6x6Q5Hdr_1P_10(origin, last, u0, u1);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    bestErr = EvalLsSseHdr_6x6Q5_10(origin, last, pr, u0, u1, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    bestQc = qc; bestFlip = flip; bestPr = pr;
    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Quant_10(ref0, ref1, 1u, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH10(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestQc = qcR; bestFlip = flipR;
    }
    ioE0 = ref0; ioE1 = ref1;
#endif
    outBlk = Finalize1P_HdrCem7_Q96_10(0x118u, bestQc, PackW_Quints_H10(bestPr, 3u, 36u, bestFlip));
    return bestErr;
}

// ============================================================================
// Dual-Plane HDR Encoders (Rectangular gx x gy, exact 100-px 10x10 hardware infill)
// ============================================================================

#if defined(ASTC10H_USE_DP)
void ProjectDpGridHdr_10(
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
            float3 c = SampleTileGridLns10(origin, last, invSize, gx, gy, gxi, gyi);
            float w0 = clamp(dot(c - u0, dir0S), 0.0, 64.0);
            float cc = (ccs == 0u) ? c.r : ((ccs == 1u) ? c.g : c.b);
            float w1 = clamp((cc - c0) * invDc, 0.0, 64.0);
            uint idx = (gyi * gx + gxi) * bpr;
            StoreBits4H10(pr0, idx, FastQuantH10(w0, wq));
            StoreBits4H10(pr1, idx, FastQuantH10(w1, wq));
        }
    }
}

uint EvalUpsampleDp_Row10H(uint4 pr, uint bpr, uint isQ4, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 10u) ? (x << 4u) : GsCoord10H(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint rk00 = ReadBits4H10(pr, (r0Base + js) * bpr, bpr);
    uint p00 = (isQ4 != 0u) ? (21u * rk00 + (rk00 >> 1u)) : (9u * rk00 + (rk00 >> 2u));
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint rk10 = ReadBits4H10(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr);
            uint p10 = (isQ4 != 0u) ? (21u * rk10 + (rk10 >> 1u)) : (9u * rk10 + (rk10 >> 2u));
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint rk01 = ReadBits4H10(pr, (r1Base + js) * bpr, bpr);
        uint p01 = (isQ4 != 0u) ? (21u * rk01 + (rk01 >> 1u)) : (9u * rk01 + (rk01 >> 2u));
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint rk10 = ReadBits4H10(pr, (r0Base + js1) * bpr, bpr);
        uint rk01 = ReadBits4H10(pr, (r1Base + js ) * bpr, bpr);
        uint rk11 = ReadBits4H10(pr, (r1Base + js1) * bpr, bpr);
        uint p10 = (isQ4 != 0u) ? (21u * rk10 + (rk10 >> 1u)) : (9u * rk10 + (rk10 >> 2u));
        uint p01 = (isQ4 != 0u) ? (21u * rk01 + (rk01 >> 1u)) : (9u * rk01 + (rk01 >> 2u));
        uint p11 = (isQ4 != 0u) ? (21u * rk11 + (rk11 >> 1u)) : (9u * rk11 + (rk11 >> 2u));
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint EvalLsSseDpHdr_10(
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
    uint isQ4 = (wq == ASTC_QUANT_4) ? 1u : 0u;

    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint gt = (gy == 10u) ? (y << 4u) : GsCoord10H(y, gy);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gy - 1u);
        uint r0Base = jt * gx, r1Base = jt1 * gx;
        uint py = min(origin.y + y, last.y);

        [loop] for (uint x = 0u; x < 10u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLns3_10(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3_10(c);
            float ta = (float)EvalUpsampleDp_Row10H(pr0, bpr, isQ4, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float tb = (float)EvalUpsampleDp_Row10H(pr1, bpr, isQ4, gx, x, r0Base, r1Base, ft) * (1.0 / 64.0);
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
// 2-Partition 10x10 Procedural Partition Engine & 0x114 (6x6 Q3 CEM 7 Q32) Encoder
// ============================================================================

#if defined(ASTC10H_USE_P2)
struct AstcPart2Params10H
{
    uint seed1, seed2, seed3, seed4, offA, offB;
};

uint AstcHash52_10H(uint inp)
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

AstcPart2Params10H AstcPreparePartition2_10H(uint seed)
{
    uint s = (seed & 1023u) + 1024u;
    uint rnum = AstcHash52_10H(s);
    uint seed1 = (rnum & 0xFu);         seed1 *= seed1;
    uint seed2 = ((rnum >> 4u) & 0xFu); seed2 *= seed2;
    uint seed3 = ((rnum >> 8u) & 0xFu); seed3 *= seed3;
    uint seed4 = ((rnum >> 12u) & 0xFu); seed4 *= seed4;
    uint sh1, sh2;
    if ((s & 1u) != 0u) { sh1 = ((s & 2u) != 0u) ? 4u : 5u; sh2 = 5u; }
    else                { sh1 = 5u; sh2 = ((s & 2u) != 0u) ? 4u : 5u; }
    AstcPart2Params10H p;
    p.seed1 = seed1 >> sh1;
    p.seed2 = seed2 >> sh2;
    p.seed3 = seed3 >> sh1;
    p.seed4 = seed4 >> sh2;
    p.offA = (rnum >> 14u) & 0x3Fu;
    p.offB = (rnum >> 10u) & 0x3Fu;
    return p;
}

uint AstcEvalPartition2_10H(AstcPart2Params10H p, uint x, uint y)
{
    uint a = (p.seed1 * x + p.seed2 * y + p.offA) & 0x3Fu;
    uint b = (p.seed3 * x + p.seed4 * y + p.offB) & 0x3Fu;
    return (b > a) ? 1u : 0u;
}

// Verified 10x10 2-partition (seed, 25-bit mask) table tagged with 0x40000000u (normal IEEE-754 float in [2.0, 2.5))
// so HLSLcc ImmCB lowering on Adreno GLES3 never flushes subnormals to zero!
static const uint2 kPart2Table10H[24] = {
    uint2(0x40000000u | 120u, 0x40000000u | 0x000001fu),
    uint2(0x40000000u | 256u, 0x40000000u | 0x00003ffu),
    uint2(0x40000000u | 528u, 0x40000000u | 0x00003ffu),
    uint2(0x40000000u |  60u, 0x40000000u | 0x1fffc00u),
    uint2(0x40000000u | 118u, 0x40000000u | 0x1ff8000u),
    uint2(0x40000000u | 152u, 0x40000000u | 0x0007fffu),
    uint2(0x40000000u |  81u, 0x40000000u | 0x00fffffu),
    uint2(0x40000000u | 238u, 0x40000000u | 0x1ef7bdeu),
    uint2(0x40000000u | 321u, 0x40000000u | 0x1ce739cu),
    uint2(0x40000000u |  28u, 0x40000000u | 0x1ce739cu),
    uint2(0x40000000u | 179u, 0x40000000u | 0x0318c63u),
    uint2(0x40000000u | 274u, 0x40000000u | 0x18c6318u),
    uint2(0x40000000u | 522u, 0x40000000u | 0x18c6318u),
    uint2(0x40000000u | 221u, 0x40000000u | 0x1084210u),
    uint2(0x40000000u |  43u, 0x40000000u | 0x008639eu),
    uint2(0x40000000u | 116u, 0x40000000u | 0x00bce30u),
    uint2(0x40000000u |  14u, 0x40000000u | 0x0667373u),
    uint2(0x40000000u | 438u, 0x40000000u | 0x008ecf8u),
    uint2(0x40000000u | 643u, 0x40000000u | 0x02947b9u),
    uint2(0x40000000u | 139u, 0x40000000u | 0x039ef02u),
    uint2(0x40000000u | 215u, 0x40000000u | 0x0e52948u),
    uint2(0x40000000u | 354u, 0x40000000u | 0x0e40b62u),
    uint2(0x40000000u |  36u, 0x40000000u | 0x00003e0u),
    uint2(0x40000000u | 136u, 0x40000000u | 0x0007c00u)
};

// Branchless SWAR popcount (avoids HLSLcc GLES3 uint=bitCount(int) codegen bug)
uint PopCount25_10H(uint x)
{
    x = x - ((x >> 1u) & 0x55555555u);
    x = (x & 0x33333333u) + ((x >> 2u) & 0x33333333u);
    return (((x + (x >> 4u)) & 0x0F0F0F0Fu) * 0x01010101u) >> 24u;
}

uint4 ComputePcaSignMaskHdrTile10(uint2 origin, uint2 last, float3 meanAll, float3 axis)
{
    float mp = dot(meanAll, axis);
    uint m = 0u;
    [loop] for (uint cy = 0u; cy < 5u; ++cy)
    {
        uint py = min(origin.y + ((0x97520u >> (cy * 4u)) & 15u), last.y);
        [unroll] for (uint cx = 0u; cx < 5u; ++cx)
        {
            uint px = min(origin.x + ((0x97520u >> (cx * 4u)) & 15u), last.x);
            float3 c = FloatToLnsFast3_10(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            if (dot(c, axis) >= mp)
                m |= (1u << (cy * 5u + cx));
        }
    }
    return uint4(m, 0u, 0u, 0u);
}

uint2 ScreenPart2HdrTop2_10(uint signMask25, uint count)
{
    uint s0 = 0u, s1 = 0u;
    uint bestSeed0 = 120u, bestSeed1 = 256u;
    [loop] for (uint i = 0u; i < count; ++i)
    {
        uint2 ent = kPart2Table10H[i];
        uint sd = ent.x & 1023u;
        uint diff = PopCount25_10H((ent.y ^ signMask25) & 0x1FFFFFFu);
        uint score = max(diff, 25u - diff);
        if (score > s0)      { s1 = s0; bestSeed1 = bestSeed0; s0 = score; bestSeed0 = sd; }
        else if (score > s1) { s1 = score; bestSeed1 = sd; }
    }
    return uint2(bestSeed0, bestSeed1);
}

void Init2PHdr_Lum1Pass10(
    uint2 origin, uint2 last, AstcPart2Params10H pp,
    out float3 a0, out float3 a1, out float3 b0, out float3 b1)
{
    a0 = 0.0; a1 = 0.0; b0 = 0.0; b1 = 0.0;
    float minLA = 1e30, maxLA = -1.0;
    float minLB = 1e30, maxLB = -1.0;

    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        uint x0 = y & 1u;
        [loop] for (uint k = 0u; k < 5u; ++k)
        {
            uint x = x0 + k * 2u;
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsFast3_10(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float lum = c.r + c.g + c.b;
            if (AstcEvalPartition2_10H(pp, x, y) == 0u)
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

uint ReadQ3Unquant_Aligned10H(uint4 pr, uint idx)
{
    uint w = idx >> 4u;
    uint s = (idx & 15u) << 1u;
    uint word = (w == 0u) ? pr.x : ((w == 1u) ? pr.y : pr.z);
    return ((word >> s) & 3u) << 5u;
}

uint EvalUpsample6x6Q3_Row10H(uint4 pr, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = GsCoord10H(x, 6u);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = ReadQ3Unquant_Aligned10H(pr, r0Base + js);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = ReadQ3Unquant_Aligned10H(pr, r0Base + min(js + 1u, 5u));
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = ReadQ3Unquant_Aligned10H(pr, r1Base + js);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, 5u);
        uint p10 = ReadQ3Unquant_Aligned10H(pr, r0Base + js1);
        uint p01 = ReadQ3Unquant_Aligned10H(pr, r1Base + js);
        uint p11 = ReadQ3Unquant_Aligned10H(pr, r1Base + js1);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

void Encode2P_Grid_HdrCem7_Q32_10(
    uint2 origin, uint2 last, uint seed, AstcPart2Params10H pp,
    float3 initA0, float3 initA1, float3 initB0, float3 initB1,
    inout uint bestErr, inout uint4 bestBlk, inout uint improved)
{
    uint winErr = bestErr;
    uint4 winA = 0u, winB = 0u;
    uint4 winPr = 0u;
    uint localImp = 0u;

    uint4 qcA, qcB; float3 uA0, uA1, uB0, uB1; uint flA, flB;
    EncodeHdrCem7_Quant_10(initA0, initA1, 0u, qcA, uA0, uA1, flA);
    EncodeHdrCem7_Quant_10(initB0, initB1, 0u, qcB, uB0, uB1, flB);
    if (flA != 0u) { float3 tmp = uA0; uA0 = uA1; uA1 = tmp; }
    if (flB != 0u) { float3 tmp = uB0; uB0 = uB1; uB1 = tmp; }

    float3 spA = uA1 - uA0; float3 spA16 = spA * (1.0 / 16.0); float ddA = dot(spA, spA);
    float3 dAS = (ddA > 1.0) ? (spA * (64.0 / ddA)) : float3(0.0, 0.0, 0.0);
    float3 spB = uB1 - uB0; float3 spB16 = spB * (1.0 / 16.0); float ddB = dot(spB, spB);
    float3 dBS = (ddB > 1.0) ? (spB * (64.0 / ddB)) : float3(0.0, 0.0, 0.0);

    uint4 pr = 0u;
    [loop] for (uint gyi = 0u; gyi < 6u; ++gyi)
    {
        uint sy = MapGridCoord10H(gyi, 6u);
        uint py = min(origin.y + sy, last.y);
        [loop] for (uint gxi = 0u; gxi < 6u; ++gxi)
        {
            uint sx = MapGridCoord10H(gxi, 6u);
            uint px = min(origin.x + sx, last.x);
            float3 c = FloatToLnsQuad3_10(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float w = (AstcEvalPartition2_10H(pp, sx, sy) == 0u)
                ? clamp(dot(c - uA0, dAS), 0.0, 64.0)
                : clamp(dot(c - uB0, dBS), 0.0, 64.0);
            uint rk = (w < 16.0) ? 0u : ((w < 48.0) ? 1u : 2u);
            StoreBits4H10(pr, (gyi * 6u + gxi) * 2u, rk);
        }
    }

    float sse = 0.0, sCCA = 0.0, sCCB = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0, sA0 = 0.0, sA1 = 0.0;
    float3 b00 = 0.0, b01 = 0.0, b11 = 0.0, sB0 = 0.0, sB1 = 0.0;

    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint gt = GsCoord10H(y, 6u);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, 5u);
        uint r0Base = jt * 6u, r1Base = jt1 * 6u;
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 10u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsQuad3_10(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3_10(c);
            float t = (float)EvalUpsample6x6Q3_Row10H(pr, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float u = 1.0 - t;
            if (AstcEvalPartition2_10H(pp, x, y) == 0u)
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
    SolveCem7ConstrainedLsH10(uA0, a00, a01, a11, sA0, sA1, uA0, uA1, rA0, rA1);
    SolveCem7ConstrainedLsH10(uB0, b00, b01, b11, sB0, sB1, uB0, uB1, rB0, rB1);

    float3 uA0r, uA1r, uB0r, uB1r;
    EncodeHdrCem7_Quant_10(rA0, rA1, 0u, qcA, uA0r, uA1r, flA);
    EncodeHdrCem7_Quant_10(rB0, rB1, 0u, qcB, uB0r, uB1r, flB);
    if (flA != 0u) { float3 tmp = uA0r; uA0r = uA1r; uA1r = tmp; }
    if (flB != 0u) { float3 tmp = uB0r; uB0r = uB1r; uB1r = tmp; }
    uint eA = EvalClosedFormSseH10(uA0, sCCA, a00, a01, a11, sA0, sA1, uA0r, uA1r);
    uint eB = EvalClosedFormSseH10(uB0, sCCB, b00, b01, b11, sB0, sB1, uB0r, uB1r);
    uint errR = (eA > 4000000000u - eB) ? 4000000000u : (eA + eB);
    if (errR < winErr) { winErr = errR; winA = qcA; winB = qcB; winPr = pr; localImp = 1u; }

    if (localImp != 0u)
    {
        bestErr = winErr;
        bestBlk = Finalize2P_HdrCem7_Q32_10(0x114u, seed, winA, winB, PackW_Q3_H10(winPr, 2u, 36u, 0u));
        improved = 1u;
    }
}
#endif

#endif // ASTC10H_USE_ERR_META

#endif // ASTC_GPU_TEN_HDR_TILE_HLSL

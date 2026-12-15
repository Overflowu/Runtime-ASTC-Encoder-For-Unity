#ifndef ASTC_GPU_SIX_HDR_TILE_HLSL
#define ASTC_GPU_SIX_HDR_TILE_HLSL

#ifndef BLOCK_X
#define BLOCK_X 6u
#endif
#ifndef BLOCK_Y
#define BLOCK_Y 6u
#endif
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK

#include "AstcGpuBise.hlsl"

// ============================================================================
// ASTC 6x6 HDR Tile Shared Header (Stage 3B-v4: Constrained CEM7 LS + Percept)
// ============================================================================

Texture2D<float4> _AstcSourceTex;
SamplerState sampler_LinearClamp;
RWTexture2D<uint4> _AstcDestTex;

#if defined(ASTC6H_USE_ERR_META)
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

float3 FloatToLns3_6(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    float3 hump = min(min(f * (2048.0 / 3.0) + 1.0, 129.0), 410.6 - f * 409.6);
    return e * 2048.0 + hump;
}

float3 FloatToLnsQuad3_6(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    return mad(e, 2048.0, mad(mad(-f, f, f), 540.0, 4.0));
}

float3 FloatToLnsFast3_6(float3 c)
{
    float3 v = clamp(c, 3.0517578125e-5, 65504.0);
    return (float3)asuint(v) * (1.0 / 4096.0) - 229296.0;
}

#if defined(ASTC6H_USE_QUAD_LNS)
#define ASTC6H_TO_LNS(c) FloatToLnsQuad3_6(c)
#else
#define ASTC6H_TO_LNS(c) FloatToLns3_6(c)
#endif

// Perceptual mPSNR + linear-RMSE weight: downweights sub-black LNS < 20000 where mPSNR sensitivity drops 20-138x
float3 HdrPerceptWeight3(float3 lns)
{
    float3 t = saturate((lns - 10000.0) * (1.0 / 10000.0));
    return 0.08 + 0.92 * (t * t);
}

uint FloatToHalfU16_6(float x)
{
    float clamped = (x > 0.0) ? min(x, 65504.0) : 0.0;
    return f32tof16(clamped) & 0xFFFFu;
}

uint PackLns11_11_10(float3 c)
{
    uint r = (uint)clamp(c.r * (1.0 / 32.0) + 0.5, 0.0, 2047.0);
    uint g = (uint)clamp(c.g * (1.0 / 32.0) + 0.5, 0.0, 2047.0);
    uint b = (uint)clamp(c.b * (1.0 / 64.0) + 0.5, 0.0, 1023.0);
    return r | (g << 11u) | (b << 22u);
}

float3 UnpackLns11_11_10(uint p)
{
    return float3(
        (float)((p & 2047u) * 32u),
        (float)(((p >> 11u) & 2047u) * 32u),
        (float)((p >> 22u) * 64u));
}

uint PackDelta10H(float3 d)
{
    uint3 q = (uint3)clamp(floor(d * 0.5 + 512.5), 0.0, 1023.0);
    return q.r | (q.g << 10u) | (q.b << 20u);
}

float3 UnpackDelta10H(uint p)
{
    return (float3(
        (float)(p & 1023u),
        (float)((p >> 10u) & 1023u),
        (float)((p >> 20u) & 1023u)) - 512.0) * 2.0;
}

void StoreBits2H(inout uint2 pr, uint bitOff, uint val)
{
    uint s = bitOff & 31u;
    if (bitOff < 32u)
    {
        pr.x |= val << s;
        if (s > 27u) pr.y |= val >> (32u - s);
    }
    else
    {
        pr.y |= val << s;
    }
}

uint Q12SymH(uint rk)
{
    return ((rk < 8u) ? (0x7BA62840u >> (rk * 4u)) : (0x1593u >> ((rk - 8u) * 4u))) & 15u;
}

uint4 PackW_Q12_16_H(uint2 pr, uint flip)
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
        s0 = Q12SymH(s0); s1 = Q12SymH(s1); s2 = Q12SymH(s2); s3 = Q12SymH(s3); s4 = Q12SymH(s4);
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
    s15 = Q12SymH(s15);
    uint T15 = AstcPack5Trits(s15 >> 2u, 0u, 0u, 0u, 0u);
    AstcWriteBits128(ws, 54u, 4u, (s15 & 3u) | ((T15 & 3u) << 2u));
    return ws;
}

float3 SampleTileGridLns6(uint2 origin, uint2 last, float2 invSize, uint gx, uint gy, uint gxi, uint gyi)
{
    float3 res;
    if ((gx == 6u && (gy == 6u || gy == 2u)) || (gx == 2u && gy == 6u))
    {
        uint sx = (gx == 2u) ? (gxi * 5u) : gxi;
        uint sy = (gy == 2u) ? (gyi * 5u) : gyi;
        uint2 p = min(origin + uint2(sx, sy), last);
        res = ASTC6H_TO_LNS(_AstcSourceTex.Load(int3(p, (int)_AstcMipLevel)).rgb);
    }
    else
    {
        float fx = (gx > 1u) ? ((float)gxi * 5.0 / (float)(gx - 1u)) : 2.5;
        float fy = (gy > 1u) ? ((float)gyi * 5.0 / (float)(gy - 1u)) : 2.5;
        float2 p = min((float2)origin + float2(fx, fy), (float2)last);
        res = ASTC6H_TO_LNS(_AstcSourceTex.SampleLevel(sampler_LinearClamp, (p + 0.5) * invSize, (float)_AstcMipLevel).rgb);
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

uint4 PackHdrMeta6(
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

void UnpackHdrMeta6(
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

void PackHdrCem11Delta_6(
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
            PackHdrCem11Delta_6(
                majcomp, mv,
                (uint)aS, (uint)b0S, (uint)b1S, (uint)cS,
                ((uint)d0S) & dMask, ((uint)d1S) & dMask,
                v03, v45);
        }
    }

    uq0Lns = (flip != 0u) ? decHi : decLo;
    uq1Lns = (flip != 0u) ? decLo : decHi;
}

#if defined(F6HO_SMOOTH) || defined(F6HO_4X4)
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
        PackHdrCem11Delta_6(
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

#if !defined(F6HO_MAIN)
static const int3 kHdrScaleBits6[6] = {
    int3(11, 5, 7), int3(11, 6, 5), int3(10, 5, 8),
    int3(9, 6, 7),  int3(8, 7, 6),  int3(7, 7, 7)
};
static const int kHdrScaleStep6[6] = { 32, 32, 64, 128, 256, 512 };
#endif

void UnpackHdrCem7_6(uint4 uq, out float3 decLow, out float3 decHigh)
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

// Zero-loop branchless CEM 7 mode selector (~45 insts instead of ~250 insts!)
void SelectHdrCem7Raw_6(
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

#if defined(F6HO_MAIN)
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
#else
    int3 bits = kHdrScaleBits6[mode];
    int3 limits = (1 << bits) - 1;
    int step = kHdrScaleStep6[mode];
    int3 rgb = (int3)clamp(floor(optHigh / (float)step + 0.5), 0.0, (float)limits.r);
    uint major = (mode == 5u || (rgb.r >= rgb.g && rgb.r >= rgb.b)) ? 0u :
        ((rgb.g >= rgb.b) ? 1u : 2u);
    int3 reordered = (major == 0u) ? rgb : ((major == 1u) ? rgb.grb : rgb.bgr);
    int r = reordered.r;
    int g = (mode == 5u) ? reordered.g : min(r - reordered.g, limits.g);
    int b = (mode == 5u) ? reordered.b : min(r - reordered.b, limits.g);
    int scale = (int)clamp(floor(span / (float)step + 0.5), 0.0, (float)limits.b);
#endif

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

// Exact 5-value Q96 boundary guards (preserves top 0xC0/0xE0 mode+exponent bits with zero pure-grey tint!)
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
    SelectHdrCem7Raw_6(low, high, codes, decLow, decHigh);
    uq0Lns = (flip != 0u) ? decHigh : decLow;
    uq1Lns = (flip != 0u) ? decLow : decHigh;
}

void EncodeHdrCem7_Quant(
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
    SelectHdrCem7Raw_6(low, high, bestRaw, tmpLo, tmpHi);

    uint4 qc, uq;
    if (isQ96U != 0u)
    {
        qc.x = AstcQuantizeColor(SafeQ96C0(bestRaw.x), ASTC_QUANT_96, uq.x);
        qc.y = AstcQuantizeColor(SafeQ96E0(bestRaw.y), ASTC_QUANT_96, uq.y);
        qc.z = AstcQuantizeColor(SafeQ96E0(bestRaw.z), ASTC_QUANT_96, uq.z);
        qc.w = AstcQuantizeColor(SafeQ96E0(bestRaw.w), ASTC_QUANT_96, uq.w);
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
    UnpackHdrCem7_6(uq, decLow, decHigh);
    qCodes = qc;
    uq0Lns = (flip != 0u) ? decHigh : decLow;
    uq1Lns = (flip != 0u) ? decLow : decHigh;
}

uint QuantQ96CodeOnly_H(uint c8)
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

void EncodeHdrCem7_Q96_CodeOnly(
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
    SelectHdrCem7Raw_6(low, high, bestRaw, tmpLo, tmpHi);

    qCodes = uint4(
        QuantQ96CodeOnly_H(SafeQ96C0(bestRaw.x)),
        QuantQ96CodeOnly_H(SafeQ96E0(bestRaw.y)),
        QuantQ96CodeOnly_H(SafeQ96E0(bestRaw.z)),
        QuantQ96CodeOnly_H(SafeQ96E0(bestRaw.w)));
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
// Bitstream & Weight Packing Helpers (All uint flags — ZERO bool across loops)
// ============================================================================

void StoreBits3H(inout uint3 pr, uint bitOff, uint val)
{
    uint w = bitOff >> 5u;
    uint s = bitOff & 31u;
    if (w == 0u)      { pr.x |= val << s; if (s > 24u) pr.y |= val >> (32u - s); }
    else if (w == 1u) { pr.y |= val << s; if (s > 24u) pr.z |= val >> (32u - s); }
    else              { pr.z |= val << s; }
}

uint ReadBits3H(uint3 pr, uint bitOff, uint count)
{
    uint w = bitOff >> 5u;
    uint s = bitOff & 31u;
    uint lo = (w == 0u) ? pr.x : ((w == 1u) ? pr.y : pr.z);
    uint hi = (w == 0u) ? pr.y : ((w == 1u) ? pr.z : 0u);
    uint v = lo >> s;
    if (s + count > 32u) v |= hi << (32u - s);
    return v & ((1u << count) - 1u);
}

void StoreBits4H(inout uint4 pr, uint bitOff, uint val)
{
    uint w = bitOff >> 5u;
    uint s = bitOff & 31u;
    if (w == 0u)      { pr.x |= val << s; if (s > 27u) pr.y |= val >> (32u - s); }
    else if (w == 1u) { pr.y |= val << s; if (s > 27u) pr.z |= val >> (32u - s); }
    else if (w == 2u) { pr.z |= val << s; if (s > 27u) pr.w |= val >> (32u - s); }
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

uint FastQuantH(float w, uint wq)
{
    uint res = 0u;
    if      (wq == ASTC_QUANT_2)  res = (w >= 32.0) ? 1u : 0u;
    else if (wq == ASTC_QUANT_3)  res = (w < 16.0) ? 0u : ((w < 48.0) ? 1u : 2u);
    else if (wq == ASTC_QUANT_4)  res = (w < 11.0) ? 0u : ((w < 32.0) ? 1u : ((w < 54.0) ? 2u : 3u));
    else if (wq == ASTC_QUANT_5)  res = (w < 8.0) ? 0u : ((w < 24.0) ? 1u : ((w < 40.0) ? 2u : ((w < 56.0) ? 3u : 4u)));
    else if (wq == ASTC_QUANT_6)  res = (w < 6.0) ? 0u : ((w < 19.0) ? 1u : ((w < 32.0) ? 2u : ((w < 45.0) ? 3u : ((w < 58.0) ? 4u : 5u))));
    else if (wq == ASTC_QUANT_8)  res = (w < 32.0) ? min((uint)((w + 4.5) * (1.0 / 9.0)), 3u) : min((uint)((w + 3.5) * (1.0 / 9.0)), 7u);
    else if (wq == ASTC_QUANT_10) res = (w < 32.0) ? min((uint)((w + 3.5) * (1.0 / 7.0)), 4u) : min((uint)((w + 2.5) * (1.0 / 7.0)), 9u);
    else if (wq == ASTC_QUANT_16) res = (w < 32.0) ? min((uint)((w + 2.0) * 0.25), 7u) : min((uint)((w + 1.0) * 0.25), 15u);
    else                          res = (w < 32.0) ? min((uint)((w + 1.0) * 0.5), 15u) : min((uint)(w * 0.5), 31u);
    return res;
}

uint FastUnquantH(uint rk, uint wq)
{
    uint res = 0u;
    if      (wq == ASTC_QUANT_2)  res = rk * 64u;
    else if (wq == ASTC_QUANT_3)  res = rk * 32u;
    else if (wq == ASTC_QUANT_4)  res = 21u * rk + (rk >> 1u);
    else if (wq == ASTC_QUANT_5)  res = rk * 16u;
    else if (wq == ASTC_QUANT_6)  res = ((rk < 4u ? 0x27190c00u : 0x00004034u) >> ((rk & 3u) * 8u)) & 127u;
    else if (wq == ASTC_QUANT_8)  res = 9u * rk + (rk >> 2u);
    else if (wq == ASTC_QUANT_10) res = (rk <= 4u) ? (rk * 7u) : ((rk == 9u) ? 64u : (rk * 7u + 1u));
    else if (wq == ASTC_QUANT_16) { res = (rk << 2u) | (rk >> 2u); if (rk >= 8u) res += 1u; }
    else                          { res = (rk << 1u) | (rk >> 4u); if (rk >= 16u) res += 1u; }
    return res;
}

void FastCoord6H(uint s, uint gridN, out uint j0, out uint j1, out uint f)
{
    if (gridN == 6u) { j0 = s; j1 = s; f = 0u; }
    else if (gridN == 5u)
    {
        uint ds = (s == 0u) ? 0u : ((s == 5u) ? 64u : (s * 13u));
        j0 = ds >> 4u; j1 = min(j0 + 1u, 4u); f = ds & 15u;
    }
    else if (gridN == 4u)
    {
        j0 = (s <= 1u) ? 0u : ((s <= 3u) ? 1u : ((s == 4u) ? 2u : 3u));
        j1 = min(j0 + 1u, 3u);
        f = (s == 1u) ? 10u : ((s == 2u) ? 3u : ((s == 3u) ? 13u : ((s == 4u) ? 6u : 0u)));
    }
    else if (gridN == 3u)
    {
        j0 = (s <= 2u) ? 0u : ((s <= 4u) ? 1u : 2u);
        j1 = min(j0 + 1u, 2u);
        f = (s == 1u) ? 6u : ((s == 2u) ? 13u : ((s == 3u) ? 3u : ((s == 4u) ? 10u : 0u)));
    }
    else
    {
        j0 = 0u; j1 = 1u;
        f = (s == 0u) ? 0u : ((s == 1u) ? 3u : ((s == 2u) ? 6u : ((s == 3u) ? 10u : ((s == 4u) ? 13u : 16u))));
    }
}

uint4 PackW_Pow2_H(uint3 pr, uint bpr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint bitPos = 0u;
    uint fm = (flip != 0u) ? ((1u << bpr) - 1u) : 0u;
    [loop] for (uint i = 0u; i < total; ++i)
    {
        AstcWriteBits128(ws, bitPos, bpr, ReadBits3H(pr, i * bpr, bpr) ^ fm);
        bitPos += bpr;
    }
    return ws;
}

uint4 PackW_Trits_H(uint3 pr, uint bpr, uint total, uint isQ6U, uint flip)
{
    uint4 ws = 0u;
    uint b = (isQ6U != 0u) ? 1u : 0u;
    uint maxRk = (isQ6U != 0u) ? 5u : 2u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = ReadBits3H(pr, i * bpr, bpr);
        uint s1 = (i + 1u < total) ? ReadBits3H(pr, (i + 1u) * bpr, bpr) : 0u;
        uint s2 = (i + 2u < total) ? ReadBits3H(pr, (i + 2u) * bpr, bpr) : 0u;
        uint s3 = (i + 3u < total) ? ReadBits3H(pr, (i + 3u) * bpr, bpr) : 0u;
        uint s4 = (i + 4u < total) ? ReadBits3H(pr, (i + 4u) * bpr, bpr) : 0u;
        if (flip != 0u)
        {
            s0 = maxRk - s0;
            if (i + 1u < total) s1 = maxRk - s1;
            if (i + 2u < total) s2 = maxRk - s2;
            if (i + 3u < total) s3 = maxRk - s3;
            if (i + 4u < total) s4 = maxRk - s4;
        }
        if (isQ6U != 0u)
        {
            s0 = (s0 < 3u) ? (s0 * 2u) : (11u - s0 * 2u);
            s1 = (i + 1u < total) ? ((s1 < 3u) ? (s1 * 2u) : (11u - s1 * 2u)) : 0u;
            s2 = (i + 2u < total) ? ((s2 < 3u) ? (s2 * 2u) : (11u - s2 * 2u)) : 0u;
            s3 = (i + 3u < total) ? ((s3 < 3u) ? (s3 * 2u) : (11u - s3 * 2u)) : 0u;
            s4 = (i + 4u < total) ? ((s4 < 3u) ? (s4 * 2u) : (11u - s4 * 2u)) : 0u;
        }
        uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, s4 >> b);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= total) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : ((j == 2u) ? s2 : ((j == 3u) ? s3 : s4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            if (isQ6U != 0u) { AstcWriteBits128(ws, bitPos, 1u, sj & 1u); bitPos += 1u; }
            AstcWriteBits128(ws, bitPos, tBits, (T >> tOff) & tMask);
            bitPos += tBits; tOff += tBits;
        }
    }
    return ws;
}

#if defined(ASTC6H_USE_Q10)
uint4 PackW_Q10_H(uint3 pr, uint total, uint flip)
{
    uint4 ws = 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint s0 = ReadBits3H(pr, i * 4u, 4u);
        uint s1 = (i + 1u < total) ? ReadBits3H(pr, (i + 1u) * 4u, 4u) : 0u;
        uint s2 = (i + 2u < total) ? ReadBits3H(pr, (i + 2u) * 4u, 4u) : 0u;
        if (flip != 0u)
        {
            s0 = 9u - s0;
            if (i + 1u < total) s1 = 9u - s1;
            if (i + 2u < total) s2 = 9u - s2;
        }
        s0 = (s0 < 5u) ? (s0 * 2u) : (19u - s0 * 2u);
        s1 = (i + 1u < total) ? ((s1 < 5u) ? (s1 * 2u) : (19u - s1 * 2u)) : 0u;
        s2 = (i + 2u < total) ? ((s2 < 5u) ? (s2 * 2u) : (19u - s2 * 2u)) : 0u;
        uint Q = AstcPack3Quints(s0 >> 1u, s1 >> 1u, s2 >> 1u);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= total) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : s2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            AstcWriteBits128(ws, bitPos, 1u, sj & 1u); bitPos += 1u;
            AstcWriteBits128(ws, bitPos, qBits, (Q >> qOff) & qMask);
            bitPos += qBits; qOff += qBits;
        }
    }
    return ws;
}
#endif

uint4 PackW_Quints36_H(uint4 pr4, uint flip)
{
    uint4 ws = 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < 36u; i += 3u)
    {
        uint s0 = ReadBits4H(pr4, (i + 0u) * 3u, 3u);
        uint s1 = ReadBits4H(pr4, (i + 1u) * 3u, 3u);
        uint s2 = ReadBits4H(pr4, (i + 2u) * 3u, 3u);
        if (flip != 0u) { s0 = 4u - s0; s1 = 4u - s1; s2 = 4u - s2; }
        uint Q = AstcPack3Quints(s0, s1, s2);
        AstcWriteBits128(ws, bitPos, 7u, Q);
        bitPos += 7u;
    }
    return ws;
}

uint4 PackW_Any_H(uint3 pr, uint bpr, uint total, uint packKind, uint flip)
{
    uint4 ws;
    if (packKind == 0u)      ws = PackW_Pow2_H(pr, bpr, total, flip);
#if defined(ASTC6H_USE_Q10)
    else if (packKind == 3u) ws = PackW_Q10_H(pr, total, flip);
#endif
    else                     ws = PackW_Trits_H(pr, bpr, total, (packKind == 2u) ? 1u : 0u, flip);
    return ws;
}

uint4 PackW_DualPow2_H(uint3 pr0, uint3 pr1, uint bpr, uint gridCount, uint flip0, uint flip1)
{
    uint4 ws = 0u;
    uint bitPos = 0u;
    uint fm0 = (flip0 != 0u) ? ((1u << bpr) - 1u) : 0u;
    uint fm1 = (flip1 != 0u) ? ((1u << bpr) - 1u) : 0u;
    [loop] for (uint i = 0u; i < gridCount; ++i)
    {
        AstcWriteBits128(ws, bitPos, bpr, ReadBits3H(pr0, i * bpr, bpr) ^ fm0); bitPos += bpr;
        AstcWriteBits128(ws, bitPos, bpr, ReadBits3H(pr1, i * bpr, bpr) ^ fm1); bitPos += bpr;
    }
    return ws;
}

uint4 MergeWeightsRev_H(uint4 hdr, uint4 ws)
{
    return hdr | uint4(0u, reversebits(ws.z), reversebits(ws.y), reversebits(ws.x));
}

uint4 Finalize1P_HdrCem11(uint bm, uint4 v03, uint2 v45, uint4 ws)
{
    uint4 hdr = uint4(bm | (11u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, v03.x);
    AstcWriteBits128(hdr, 25u, 8u, v03.y);
    AstcWriteBits128(hdr, 33u, 8u, v03.z);
    AstcWriteBits128(hdr, 41u, 8u, v03.w);
    AstcWriteBits128(hdr, 49u, 8u, v45.x);
    AstcWriteBits128(hdr, 57u, 8u, v45.y);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize1P_HdrCem7(uint bm, uint4 codes, uint4 ws)
{
    uint4 hdr = uint4(bm | (7u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 8u, codes.x);
    AstcWriteBits128(hdr, 25u, 8u, codes.y);
    AstcWriteBits128(hdr, 33u, 8u, codes.z);
    AstcWriteBits128(hdr, 41u, 8u, codes.w);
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

uint4 Finalize1P_HdrCem7_Q32(uint bm, uint4 qc, uint4 ws)
{
    uint4 hdr = uint4(bm | (7u << 13u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 17u, 5u, qc.x & 31u);
    AstcWriteBits128(hdr, 22u, 5u, qc.y & 31u);
    AstcWriteBits128(hdr, 27u, 5u, qc.z & 31u);
    AstcWriteBits128(hdr, 32u, 5u, qc.w & 31u);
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

uint4 Finalize2P_HdrCem7(uint bm, uint seed, uint4 cA, uint4 cB, uint4 ws)
{
    uint4 hdr = uint4(bm | (1u << 11u) | (seed << 13u) | (7u << 25u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 29u, 8u, cA.x);
    AstcWriteBits128(hdr, 37u, 8u, cA.y);
    AstcWriteBits128(hdr, 45u, 8u, cA.z);
    AstcWriteBits128(hdr, 53u, 8u, cA.w);
    AstcWriteBits128(hdr, 61u, 8u, cB.x);
    AstcWriteBits128(hdr, 69u, 8u, cB.y);
    AstcWriteBits128(hdr, 77u, 8u, cB.z);
    AstcWriteBits128(hdr, 85u, 8u, cB.w);
    return MergeWeightsRev_H(hdr, ws);
}

uint4 Finalize2P_HdrCem7_Q32(uint seed, uint4 qcA, uint4 qcB, uint4 ws)
{
    uint4 hdr = uint4(0x114u | (1u << 11u) | (seed << 13u) | (7u << 25u), 0u, 0u, 0u);
    AstcWriteBits128(hdr, 29u, 5u, qcA.x & 31u);
    AstcWriteBits128(hdr, 34u, 5u, qcA.y & 31u);
    AstcWriteBits128(hdr, 39u, 5u, qcA.z & 31u);
    AstcWriteBits128(hdr, 44u, 5u, qcA.w & 31u);
    AstcWriteBits128(hdr, 49u, 5u, qcB.x & 31u);
    AstcWriteBits128(hdr, 54u, 5u, qcB.y & 31u);
    AstcWriteBits128(hdr, 59u, 5u, qcB.z & 31u);
    AstcWriteBits128(hdr, 64u, 5u, qcB.w & 31u);
    return MergeWeightsRev_H(hdr, ws);
}

// ============================================================================
// Hoisted Per-Row ASTC Hardware Weight Infill
// ============================================================================

void EvalGridRowH(
    uint3 pr, uint bpr, uint gx, uint gy, uint wq, uint y,
    out uint4 w03, out uint2 w45)
{
    w03 = 0u;
    w45 = 0u;
    if (gx == 6u && gy == 6u)
    {
        uint base = y * 6u;
        w03 = uint4(
            FastUnquantH(ReadBits3H(pr, (base + 0u) * bpr, bpr), wq),
            FastUnquantH(ReadBits3H(pr, (base + 1u) * bpr, bpr), wq),
            FastUnquantH(ReadBits3H(pr, (base + 2u) * bpr, bpr), wq),
            FastUnquantH(ReadBits3H(pr, (base + 3u) * bpr, bpr), wq));
        w45 = uint2(
            FastUnquantH(ReadBits3H(pr, (base + 4u) * bpr, bpr), wq),
            FastUnquantH(ReadBits3H(pr, (base + 5u) * bpr, bpr), wq));
    }
    else
    {
        uint j0y, j1y, fy;
        FastCoord6H(y, gy, j0y, j1y, fy);
        uint b0 = j0y * gx;
        uint b1 = j1y * gx;
        uint iy = 16u - fy;

        uint g0 = (FastUnquantH(ReadBits3H(pr, (b0 + 0u) * bpr, bpr), wq) * iy
                 + FastUnquantH(ReadBits3H(pr, (b1 + 0u) * bpr, bpr), wq) * fy + 8u) >> 4u;
        uint g1 = (FastUnquantH(ReadBits3H(pr, (b0 + 1u) * bpr, bpr), wq) * iy
                 + FastUnquantH(ReadBits3H(pr, (b1 + 1u) * bpr, bpr), wq) * fy + 8u) >> 4u;
        uint g2 = (gx > 2u) ? ((FastUnquantH(ReadBits3H(pr, (b0 + 2u) * bpr, bpr), wq) * iy
                 + FastUnquantH(ReadBits3H(pr, (b1 + 2u) * bpr, bpr), wq) * fy + 8u) >> 4u) : 0u;
        uint g3 = (gx > 3u) ? ((FastUnquantH(ReadBits3H(pr, (b0 + 3u) * bpr, bpr), wq) * iy
                 + FastUnquantH(ReadBits3H(pr, (b1 + 3u) * bpr, bpr), wq) * fy + 8u) >> 4u) : 0u;
        uint g4 = (gx > 4u) ? ((FastUnquantH(ReadBits3H(pr, (b0 + 4u) * bpr, bpr), wq) * iy
                 + FastUnquantH(ReadBits3H(pr, (b1 + 4u) * bpr, bpr), wq) * fy + 8u) >> 4u) : 0u;
        uint g5 = (gx > 5u) ? ((FastUnquantH(ReadBits3H(pr, (b0 + 5u) * bpr, bpr), wq) * iy
                 + FastUnquantH(ReadBits3H(pr, (b1 + 5u) * bpr, bpr), wq) * fy + 8u) >> 4u) : 0u;

        if (gx == 6u)
        {
            w03 = uint4(g0, g1, g2, g3);
            w45 = uint2(g4, g5);
        }
        else if (gx == 5u)
        {
            w03 = uint4(g0, (g0 * 3u + g1 * 13u + 8u) >> 4u, (g1 * 6u + g2 * 10u + 8u) >> 4u, (g2 * 9u + g3 * 7u + 8u) >> 4u);
            w45 = uint2((g3 * 12u + g4 * 4u + 8u) >> 4u, g4);
        }
        else if (gx == 4u)
        {
            w03 = uint4(g0, (g0 * 6u + g1 * 10u + 8u) >> 4u, (g1 * 13u + g2 * 3u + 8u) >> 4u, (g1 * 3u + g2 * 13u + 8u) >> 4u);
            w45 = uint2((g2 * 10u + g3 * 6u + 8u) >> 4u, g3);
        }
        else if (gx == 3u)
        {
            w03 = uint4(g0, (g0 * 10u + g1 * 6u + 8u) >> 4u, (g0 * 3u + g1 * 13u + 8u) >> 4u, (g1 * 13u + g2 * 3u + 8u) >> 4u);
            w45 = uint2((g1 * 6u + g2 * 10u + 8u) >> 4u, g2);
        }
        else
        {
            w03 = uint4(g0, (g0 * 13u + g1 * 3u + 8u) >> 4u, (g0 * 10u + g1 * 6u + 8u) >> 4u, (g0 * 6u + g1 * 10u + 8u) >> 4u);
            w45 = uint2((g0 * 3u + g1 * 13u + 8u) >> 4u, g1);
        }
    }
}

uint PickRowWeightH(uint4 w03, uint2 w45, uint x)
{
    return (x < 4u) ? ((x == 0u) ? w03.x : ((x == 1u) ? w03.y : ((x == 2u) ? w03.z : w03.w)))
                    : ((x == 4u) ? w45.x : w45.y);
}

// ============================================================================
// Grid Projection & Exact 36-Px Perceptual SSE + Closed-Form Post-Refit
// ============================================================================

#if defined(ASTC6H_USE_ERR_META)
uint3 ProjectGridHdr_1P(
    uint2 origin, uint2 last,
    float3 e0, float3 e1,
    uint gx, uint gy, uint wq, uint bpr)
{
    float3 dir = e1 - e0;
    float dd = dot(dir, dir);
    float3 dirScaled = (dd > 1.0) ? (dir * (64.0 / dd)) : float3(0.0, 0.0, 0.0);
    float2 invSize = float2(1.0 / (float)_AstcSrcWidth, 1.0 / (float)_AstcSrcHeight);

    uint3 pr = 0u;
    [loop] for (uint gyi = 0u; gyi < gy; ++gyi)
    {
        [loop] for (uint gxi = 0u; gxi < gx; ++gxi)
        {
            float3 c = SampleTileGridLns6(origin, last, invSize, gx, gy, gxi, gyi);
            float w = clamp(dot(c - e0, dirScaled), 0.0, 64.0);
            StoreBits3H(pr, (gyi * gx + gxi) * bpr, FastQuantH(w, wq));
        }
    }
    return pr;
}

uint EvalLsSseHdr_Grid(
    uint2 origin, uint2 last,
    uint3 pr, uint bpr, uint gx, uint gy, uint wq,
    float3 uq0, float3 uq1, uint isCem7U,
    out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float sse = 0.0;
    float sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0;
    float3 sC = 0.0, sTC = 0.0;
    float3 span = uq1 - uq0;

    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint4 w03; uint2 w45;
        EvalGridRowH(pr, bpr, gx, gy, wq, y, w03, w45);
        uint py = min(origin.y + y, last.y);

        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC6H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float t = (float)PickRowWeightH(w03, w45, x) * (1.0 / 64.0);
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

uint EncodeGrid1P_HdrCem11(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 v03; uint2 v45; float3 u0, u1; uint flip;
    EncodeHdrCem11_8Bit(initE0, initE1, v03, v45, u0, u1, flip);
    uint3 pr = ProjectGridHdr_1P(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid(origin, last, pr, bpr, gx, gy, wq, u0, u1, 0u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestV03 = v03; uint2 bestV45 = v45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_8Bit(ref0, ref1, v03, v45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestV03 = v03; bestV45 = v45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11(bm, bestV03, bestV45, PackW_Any_H(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

#if defined(ASTC6H_USE_CHECKER18)
uint EvalLsSseHdr_Grid_Checker18(
    uint2 origin, uint2 last,
    uint3 pr, uint bpr, uint gx, uint gy, uint wq,
    float3 uq0, float3 uq1,
    out float3 refE0, out float3 refE1,
    out float outSCC, out float3 outS00, out float3 outS01, out float3 outS11, out float3 outR0, out float3 outR1)
{
    float sse = 0.0;
    float sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0;
    float3 sC = 0.0, sTC = 0.0;
    float3 span = uq1 - uq0;

    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint4 w03; uint2 w45;
        EvalGridRowH(pr, bpr, gx, gy, wq, y, w03, w45);
        uint py = min(origin.y + y, last.y);
        uint x0 = y & 1u;

        [loop] for (uint k = 0u; k < 3u; ++k)
        {
            uint x = x0 + k * 2u;
            uint px = min(origin.x + x, last.x);
            float3 c = ASTC6H_TO_LNS(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float3 dc = (c - uq0) * (1.0 / 16.0);
            float t = (float)PickRowWeightH(w03, w45, x) * (1.0 / 64.0);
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

    SolveUnconstrainedLsH(uq0, s00, s01, s11, r0, r1, uq0, uq1, refE0, refE1);

    outSCC = sCC * 2.0; outS00 = s00 * 2.0; outS01 = s01 * 2.0; outS11 = s11 * 2.0; outR0 = r0 * 2.0; outR1 = r1 * 2.0;
    return (uint)min(sse * 2.0, 4000000000.0);
}

uint EncodeGrid1P_HdrCem11_Checker18(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 v03; uint2 v45; float3 u0, u1; uint flip;
    EncodeHdrCem11_8Bit(initE0, initE1, v03, v45, u0, u1, flip);
    uint3 pr = ProjectGridHdr_1P(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid_Checker18(origin, last, pr, bpr, gx, gy, wq, u0, u1, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestV03 = v03; uint2 bestV45 = v45; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem11_8Bit(ref0, ref1, v03, v45, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestV03 = v03; bestV45 = v45; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem11(bm, bestV03, bestV45, PackW_Any_H(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}
#endif

uint EncodeGrid1P_HdrCem7(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy, uint wq, uint bpr, uint packKind,
    out uint4 outBlk)
{
    uint4 codes; float3 u0, u1; uint flip;
    EncodeHdrCem7_8Bit(initE0, initE1, codes, u0, u1, flip);
    uint3 pr = ProjectGridHdr_1P(origin, last, u0, u1, gx, gy, wq, bpr);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid(origin, last, pr, bpr, gx, gy, wq, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestCodes = codes; uint bestFlip = flip;

    float3 u0r, u1r;
    EncodeHdrCem7_8Bit(ref0, ref1, codes, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestCodes = codes; bestFlip = flip;
    }
    outBlk = Finalize1P_HdrCem7(bm, bestCodes, PackW_Any_H(pr, bpr, gx * gy, packKind, bestFlip));
    return bestErr;
}

// Direct 36-px 0x118 (6x6 Q5 CEM 7 Q96) with centered constrained CEM 7 LS + optional 2-iter Lloyd-Max!
uint Encode6x6Q5_HdrCem7(
    uint2 origin, uint2 last,
    inout float3 ioE0, inout float3 ioE1, uint iters,
    out uint4 outBlk)
{
    uint bestErr = 0xFFFFFFFFu;
    uint4 bestQc = 0u; uint bestFlip = 0u; uint4 bestPr4 = 0u;
#if defined(ASTC6H_ALLOW_ITER2)
    float3 curE0 = ioE0, curE1 = ioE1;
    [loop] for (uint iter = 0u; iter < iters; ++iter)
    {
        uint4 qc; float3 u0, u1; uint flip;
        EncodeHdrCem7_Quant(curE0, curE1, 1u, qc, u0, u1, flip);
        float3 span = u1 - u0;
        float dd = dot(span, span);
        float3 dirS = (dd > 1.0) ? (span * (64.0 / dd)) : float3(0.0, 0.0, 0.0);

        uint4 pr4 = 0u;
        float sse = 0.0, sCC = 0.0;
        float3 sW = 0.0, sT = 0.0, sTT = 0.0;
        float3 sC = 0.0, sTC = 0.0;

        [loop] for (uint y = 0u; y < 6u; ++y)
        {
            uint py = min(origin.y + y, last.y);
            [loop] for (uint x = 0u; x < 6u; ++x)
            {
                uint px = min(origin.x + x, last.x);
                float3 c = FloatToLnsQuad3_6(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
                float3 pw = HdrPerceptWeight3(c);
                float3 dc = (c - u0) * (1.0 / 16.0);
                float w = clamp(dot(c - u0, dirS), 0.0, 64.0);
                uint rk = FastQuantH(w, ASTC_QUANT_5);
                StoreBits4H(pr4, (y * 6u + x) * 3u, rk);
                float t = (float)(rk * 16u) * (1.0 / 64.0);
                float3 d = (c - (u0 + span * t)) * (1.0 / 16.0);
                sse += dot(pw, d * d);
                sCC += dot(pw, dc * dc);
                float3 pt = pw * t;
                sW += pw; sT += pt; sTT += pt * t;
                sC += pw * dc; sTC += pt * dc;
            }
        }

        uint err = (uint)min(sse, 4000000000.0);
        if (err < bestErr)
        {
            bestErr = err;
            bestQc = qc; bestFlip = flip; bestPr4 = pr4;
        }

        float3 s01 = sT - sTT;
        float3 s00 = sW - sT - s01;
        float3 s11 = sTT;
        float3 r0  = sC - sTC;
        float3 r1  = sTC;
        float3 ref0, ref1;
        SolveCem7ConstrainedLsH(u0, s00, s01, s11, r0, r1, u0, u1, ref0, ref1);
        EncodeHdrCem7_Quant(ref0, ref1, 1u, qc, u1, curE1, flip);
        uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u1, curE1);
        if (errR < bestErr)
        {
            bestErr = errR;
            bestQc = qc; bestFlip = flip; bestPr4 = pr4;
        }
        curE0 = ref0;
        curE1 = ref1;
    }
    ioE0 = curE0;
    ioE1 = curE1;
#else
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Quant(ioE0, ioE1, 1u, qc, u0, u1, flip);
    float3 span = u1 - u0;
    float dd = dot(span, span);
    float3 dirS = (dd > 1.0) ? (span * (64.0 / dd)) : float3(0.0, 0.0, 0.0);

    uint4 pr4 = 0u;
    float sse = 0.0, sCC = 0.0;
    float3 sW = 0.0, sT = 0.0, sTT = 0.0;
    float3 sC = 0.0, sTC = 0.0;

    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsQuad3_6(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float3 dc = (c - u0) * (1.0 / 16.0);
            float w = clamp(dot(c - u0, dirS), 0.0, 64.0);
            uint rk = FastQuantH(w, ASTC_QUANT_5);
            StoreBits4H(pr4, (y * 6u + x) * 3u, rk);
            float t = (float)(rk * 16u) * (1.0 / 64.0);
            float3 d = (c - (u0 + span * t)) * (1.0 / 16.0);
            sse += dot(pw, d * d);
            sCC += dot(pw, dc * dc);
            float3 pt = pw * t;
            sW += pw; sT += pt; sTT += pt * t;
            sC += pw * dc; sTC += pt * dc;
        }
    }

    bestErr = (uint)min(sse, 4000000000.0);
    bestQc = qc; bestFlip = flip; bestPr4 = pr4;

    float3 s01 = sT - sTT;
    float3 s00 = sW - sT - s01;
    float3 s11 = sTT;
    float3 r0  = sC - sTC;
    float3 r1  = sTC;
    float3 ref0, ref1;
    SolveCem7ConstrainedLsH(u0, s00, s01, s11, r0, r1, u0, u1, ref0, ref1);
    float3 u0r, u1r;
    EncodeHdrCem7_Quant(ref0, ref1, 1u, qc, u0r, u1r, flip);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestQc = qc; bestFlip = flip;
    }
    ioE0 = ref0;
    ioE1 = ref1;
#endif
    outBlk = Finalize1P_HdrCem7_Q96(0x118u, bestQc, PackW_Quints36_H(bestPr4, bestFlip));
    return bestErr;
}

uint Encode5x6Q8_HdrCem7(
    uint2 origin, uint2 last,
    float3 initE0, float3 initE1,
    uint bm, uint gx, uint gy,
    out uint4 outBlk)
{
    uint4 qc; float3 u0, u1; uint flip;
    EncodeHdrCem7_Quant(initE0, initE1, 0u, qc, u0, u1, flip);
    uint3 pr = ProjectGridHdr_1P(origin, last, u0, u1, gx, gy, ASTC_QUANT_8, 3u);
    float3 ref0, ref1; float sCC; float3 s00, s01, s11, r0, r1;
    uint bestErr = EvalLsSseHdr_Grid(origin, last, pr, 3u, gx, gy, ASTC_QUANT_8, u0, u1, 1u, ref0, ref1, sCC, s00, s01, s11, r0, r1);
    uint4 bestQc = qc; uint bestFlip = flip;

    uint4 qcR; float3 u0r, u1r; uint flipR;
    EncodeHdrCem7_Quant(ref0, ref1, 0u, qcR, u0r, u1r, flipR);
    uint errR = EvalClosedFormSseH(u0, sCC, s00, s01, s11, r0, r1, u0r, u1r);
    if (errR < bestErr)
    {
        bestErr = errR;
        bestQc = qcR; bestFlip = flipR;
    }
    outBlk = Finalize1P_HdrCem7_Q32(bm, bestQc, PackW_Pow2_H(pr, 3u, gx * gy, bestFlip));
    return bestErr;
}

// ============================================================================
// Dual-Plane HDR Encoders (0x5bf: 3x3 Q8 CEM 11, 0x442: 4x4 Q4 CEM 7)
// ============================================================================

#if defined(ASTC6H_USE_DP)
void ProjectDpGridHdr(
    uint2 origin, uint2 last,
    float3 u0, float3 u1, uint ccs,
    uint gN, uint wq, uint bpr,
    out uint3 pr0, out uint3 pr1)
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
    [loop] for (uint gyi = 0u; gyi < gN; ++gyi)
    {
        [loop] for (uint gxi = 0u; gxi < gN; ++gxi)
        {
            float3 c = SampleTileGridLns6(origin, last, invSize, gN, gN, gxi, gyi);
            float w0 = clamp(dot(c - u0, dir0S), 0.0, 64.0);
            float cc = (ccs == 0u) ? c.r : ((ccs == 1u) ? c.g : c.b);
            float w1 = clamp((cc - c0) * invDc, 0.0, 64.0);
            uint idx = (gyi * gN + gxi) * bpr;
            StoreBits3H(pr0, idx, FastQuantH(w0, wq));
            StoreBits3H(pr1, idx, FastQuantH(w1, wq));
        }
    }
}

uint EvalLsSseDpHdr(
    uint2 origin, uint2 last,
    uint3 pr0, uint3 pr1, uint bpr, uint gN, uint wq,
    uint ccs, float3 u0, float3 u1,
    out float3 ref0, out float3 ref1)
{
    float sse = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0;
    float b00 = 0.0, b01 = 0.0, b11 = 0.0;
    float3 rA0 = 0.0, rA1 = 0.0;
    float rB0 = 0.0, rB1 = 0.0;
    float3 span = u1 - u0;

    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint4 wa03, wb03; uint2 wa45, wb45;
        EvalGridRowH(pr0, bpr, gN, gN, wq, y, wa03, wa45);
        EvalGridRowH(pr1, bpr, gN, gN, wq, y, wb03, wb45);
        uint py = min(origin.y + y, last.y);

        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLns3_6(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            float ta = (float)PickRowWeightH(wa03, wa45, x) * (1.0 / 64.0);
            float tb = (float)PickRowWeightH(wb03, wb45, x) * (1.0 / 64.0);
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
// 2-Partition HDR Table & Encoders (P2_0x114_C7: 6x6 Q3 CEM 7 Q32)
// ============================================================================

#if defined(ASTC6H_USE_P2)
static const uint3 kPart2Table6H[64] = {
    uint3( 136u, 0xff000000u, 0xfu), uint3( 132u, 0x0003ffffu, 0x0u), uint3(  19u, 0x3cf3cf3cu, 0xfu), uint3(  67u, 0x38e38e38u, 0xeu),
    uint3(  78u, 0xfffff000u, 0xfu), uint3(  62u, 0xffffffc0u, 0xfu), uint3(  28u, 0x30c30c30u, 0xcu), uint3(  60u, 0xc0000000u, 0xfu),
    uint3( 993u, 0x0083efffu, 0x0u), uint3(  51u, 0x20820820u, 0x8u), uint3(  16u, 0x41041041u, 0x0u), uint3(  17u, 0x001fffffu, 0x0u),
    uint3( 697u, 0x30fbffffu, 0x0u), uint3( 684u, 0x3cf3efffu, 0xeu), uint3( 475u, 0x00001fffu, 0x0u), uint3( 758u, 0x0001ffffu, 0x0u),
    uint3( 593u, 0x00030e3cu, 0x0u), uint3( 198u, 0x38fbffffu, 0x8u), uint3(  10u, 0x38f3cf3eu, 0xeu), uint3( 232u, 0xfffff0c1u, 0xfu),
    uint3(1006u, 0xffff0000u, 0xfu), uint3( 116u, 0xcf1c3040u, 0x7u), uint3( 191u, 0x30e38f3cu, 0xcu), uint3( 533u, 0x30e3cf3eu, 0xcu),
    uint3( 220u, 0xf8000000u, 0xfu), uint3(  43u, 0x20c38f3eu, 0x0u), uint3( 470u, 0x00000f3fu, 0x0u), uint3( 534u, 0x30c38e38u, 0xcu),
    uint3( 578u, 0xc1000fffu, 0x0u), uint3(1016u, 0xffc00000u, 0xfu), uint3( 639u, 0xc30c30c7u, 0x0u), uint3( 374u, 0x007fffffu, 0x0u),
    uint3( 601u, 0x00020f3fu, 0x0u), uint3( 178u, 0x00000fbfu, 0x0u), uint3( 499u, 0xc71c70c3u, 0x1u), uint3( 572u, 0x00830f3eu, 0x0u),
    uint3( 210u, 0x3cfbffffu, 0xeu), uint3( 999u, 0xc3041000u, 0x0u), uint3( 281u, 0x38e38e3cu, 0xeu), uint3(  50u, 0xfce20000u, 0xfu),
    uint3( 596u, 0xffffcc00u, 0xfu), uint3( 240u, 0xff7cf1c3u, 0xfu), uint3( 476u, 0xcf3c71c3u, 0x7u), uint3( 207u, 0x00ffffdfu, 0x0u),
    uint3( 799u, 0xc71c71cfu, 0x1u), uint3( 583u, 0xcf3cf3dfu, 0x3u), uint3( 363u, 0x0c30c30cu, 0x3u), uint3( 402u, 0x0000083fu, 0x0u),
    uint3( 726u, 0x433fffffu, 0x0u), uint3( 646u, 0x000001ffu, 0x0u), uint3( 740u, 0xfff30000u, 0xfu), uint3( 625u, 0x00020c30u, 0x0u),
    uint3(   2u, 0xc31c73cfu, 0x0u), uint3( 273u, 0x00820c38u, 0x0u), uint3( 842u, 0x007fffcfu, 0x0u), uint3( 594u, 0xfff20000u, 0xfu),
    uint3( 876u, 0x00fbfffcu, 0x0u), uint3( 361u, 0xfffb8c00u, 0xfu), uint3( 103u, 0x18618618u, 0x6u), uint3( 129u, 0xcf3df7dfu, 0x3u),
    uint3(  69u, 0xc77fffffu, 0x0u), uint3(  24u, 0xdf7cf3cfu, 0x7u), uint3(  73u, 0x30e3effcu, 0x8u), uint3(  66u, 0xdf7df3cfu, 0x7u)
};

uint GetPart2Bit6H(uint3 p2e, uint idx)
{
    return (idx < 32u) ? ((p2e.y >> idx) & 1u) : ((p2e.z >> (idx - 32u)) & 1u);
}

uint2 ComputePcaSignMaskHdrTile6(uint2 origin, uint2 last, float3 meanAll, float3 axis)
{
    float mp = dot(meanAll, axis);
    uint lo = 0u, hi = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsFast3_6(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            if (dot(c, axis) >= mp)
            {
                uint idx = y * 6u + x;
                if (idx < 32u) lo |= (1u << idx);
                else           hi |= (1u << (idx - 32u));
            }
        }
    }
    return uint2(lo, hi);
}

uint2 ScreenPart2HdrTop2(uint2 signMask, uint count)
{
    uint i0 = 0u, i1 = 1u;
    uint s0 = 0u, s1 = 0u;
    [loop] for (uint i = 0u; i < count; ++i)
    {
        uint3 e = kPart2Table6H[i];
        uint same = countbits(~(signMask.x ^ e.y)) + countbits((~(signMask.y ^ e.z)) & 0xFu);
        uint score = max(same, 36u - same);
        if (score > s0)      { s1 = s0; i1 = i0; s0 = score; i0 = i; }
        else if (score > s1) { s1 = score; i1 = i; }
    }
    return uint2(i0, i1);
}

void Init2PHdr_Lum1Pass(
    uint2 origin, uint2 last, uint3 p2e,
    out float3 a0, out float3 a1, out float3 b0, out float3 b1)
{
    a0 = 0.0; a1 = 0.0; b0 = 0.0; b1 = 0.0;
    float minLA = 1e30, maxLA = -1.0;
    float minLB = 1e30, maxLB = -1.0;

    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        uint x0 = y & 1u;
        [loop] for (uint k = 0u; k < 3u; ++k)
        {
            uint x = x0 + k * 2u;
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsFast3_6(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float lum = c.r + c.g + c.b;
            if (GetPart2Bit6H(p2e, y * 6u + x) == 0u)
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

// Compact 36-px P2_0x114_C7 (6x6 Q3 CEM 7 Q32 2-partition) with centered closed-form post-refit!
void Encode2P_6x6Q3_HdrCem7_Q32(
    uint2 origin, uint2 last, uint3 p2e,
    float3 initA0, float3 initA1, float3 initB0, float3 initB1,
    inout uint bestErr, inout uint4 bestBlk, inout uint improved)
{
    uint winErr = bestErr;
    uint4 winA = 0u, winB = 0u;
    uint3 winPr = 0u;
    uint localImp = 0u;

    uint4 qcA, qcB; float3 uA0, uA1, uB0, uB1; uint flA, flB;
    EncodeHdrCem7_Quant(initA0, initA1, 0u, qcA, uA0, uA1, flA);
    EncodeHdrCem7_Quant(initB0, initB1, 0u, qcB, uB0, uB1, flB);
    if (flA != 0u) { float3 tmp = uA0; uA0 = uA1; uA1 = tmp; }
    if (flB != 0u) { float3 tmp = uB0; uB0 = uB1; uB1 = tmp; }

    float3 spA = uA1 - uA0; float3 spA16 = spA * (1.0 / 16.0); float ddA = dot(spA, spA);
    float3 dAS = (ddA > 1.0) ? (spA * (64.0 / ddA)) : float3(0.0, 0.0, 0.0);
    float3 spB = uB1 - uB0; float3 spB16 = spB * (1.0 / 16.0); float ddB = dot(spB, spB);
    float3 dBS = (ddB > 1.0) ? (spB * (64.0 / ddB)) : float3(0.0, 0.0, 0.0);

    uint3 pr = 0u;
    float sse = 0.0, sCCA = 0.0, sCCB = 0.0;
    float3 a00 = 0.0, a01 = 0.0, a11 = 0.0, sA0 = 0.0, sA1 = 0.0;
    float3 b00 = 0.0, b01 = 0.0, b11 = 0.0, sB0 = 0.0, sB1 = 0.0;

    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint px = min(origin.x + x, last.x);
            float3 c = FloatToLnsQuad3_6(_AstcSourceTex.Load(int3(px, py, (int)_AstcMipLevel)).rgb);
            float3 pw = HdrPerceptWeight3(c);
            uint idx = y * 6u + x;
            if (GetPart2Bit6H(p2e, idx) == 0u)
            {
                uint rk = FastQuantH(clamp(dot(c - uA0, dAS), 0.0, 64.0), ASTC_QUANT_3);
                StoreBits3H(pr, idx * 2u, rk);
                float t = (float)(rk * 32u) * (1.0 / 64.0);
                float u = 1.0 - t;
                float3 dc = (c - uA0) * (1.0 / 16.0);
                float3 d = dc - spA16 * t;
                sse += dot(pw, d * d);
                sCCA += dot(pw, dc * dc);
                a00 += pw * (u * u); a01 += pw * (u * t); a11 += pw * (t * t);
                sA0 += pw * (dc * u); sA1 += pw * (dc * t);
            }
            else
            {
                uint rk = FastQuantH(clamp(dot(c - uB0, dBS), 0.0, 64.0), ASTC_QUANT_3);
                StoreBits3H(pr, idx * 2u, rk);
                float t = (float)(rk * 32u) * (1.0 / 64.0);
                float u = 1.0 - t;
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
    EncodeHdrCem7_Quant(rA0, rA1, 0u, qcA, uA0r, uA1r, flA);
    EncodeHdrCem7_Quant(rB0, rB1, 0u, qcB, uB0r, uB1r, flB);
    if (flA != 0u) { float3 tmp = uA0r; uA0r = uA1r; uA1r = tmp; }
    if (flB != 0u) { float3 tmp = uB0r; uB0r = uB1r; uB1r = tmp; }
    uint eA = EvalClosedFormSseH(uA0, sCCA, a00, a01, a11, sA0, sA1, uA0r, uA1r);
    uint eB = EvalClosedFormSseH(uB0, sCCB, b00, b01, b11, sB0, sB1, uB0r, uB1r);
    uint errR = (eA > 4000000000u - eB) ? 4000000000u : (eA + eB);
    if (errR < winErr) { winErr = errR; winA = qcA; winB = qcB; winPr = pr; localImp = 1u; }

    if (localImp != 0u)
    {
        bestErr = winErr;
        bestBlk = Finalize2P_HdrCem7_Q32(p2e.x, winA, winB, PackW_Trits_H(winPr, 2u, 36u, 0u, 0u));
        improved = 1u;
    }
}
#endif
#endif // ASTC6H_USE_ERR_META

#endif // ASTC_GPU_SIX_HDR_TILE_HLSL

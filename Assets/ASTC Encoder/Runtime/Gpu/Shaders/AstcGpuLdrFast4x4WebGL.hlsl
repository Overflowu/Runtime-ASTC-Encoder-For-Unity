#ifndef ASTC_GPU_LDR_FAST4X4_WEBGL_HLSL
#define ASTC_GPU_LDR_FAST4X4_WEBGL_HLSL

// Dedicated WebGL 2.0 4x4 LDR Fast pure-ALU encoder kernels (RGB / RGBA / Normal).
// Zero global arrays, zero LUT tables, zero general BISE loops: keeps all 16 texels in
// a compact 4-element uint4[4] row block so mobile GPUs (Adreno/Mali/Apple) and Windows
// ANGLE D3D11 FXC achieve tiny GLSL (< 15 KB), fast compilation, and high wave occupancy.
//
// Compile-time mode selector (defined by generate-webgl2-shaders.py):
//   ASTC_FAST4_WEBGL_MODE == 0 : LDR RGB   (CEM 8, 6x Q192, 4x4 Q16)
//   ASTC_FAST4_WEBGL_MODE == 1 : LDR RGBA  (Opaque->RGB 0x242, GrayAlpha->0x8242, DP 0x451, 1P 0x053)
//   ASTC_FAST4_WEBGL_MODE == 2 : LDR Normal(CEM 4, 4x Q256, Dual-Plane 4x4 Q5 0x452)

float3 AstcFast4LinearToSRGB(float3 rgb)
{
    float3 c = saturate(rgb);
    // Exact IEC 61966-2-1 sRGB using 2 SFUs/channel (log2+exp2 via pow) instead of 3 dependent sqrts.
    // max(c, 0.0031308) guarantees strictly positive input to pow() per GLSL ES 3.00 spec §8.2.
    float3 hi = saturate(1.055 * pow(max(c, 0.0031308), 1.0 / 2.4) - 0.055);
    return lerp(hi, c * 12.92, float3(c <= 0.0031308));
}

uint AstcFast4Rev32(uint x)
{
    x = ((x & 0x55555555u) << 1u) | ((x >> 1u) & 0x55555555u);
    x = ((x & 0x33333333u) << 2u) | ((x >> 2u) & 0x33333333u);
    x = ((x & 0x0F0F0F0Fu) << 4u) | ((x >> 4u) & 0x0F0F0F0Fu);
    x = ((x & 0x00FF00FFu) << 8u) | ((x >> 8u) & 0x00FF00FFu);
    return (x << 16u) | (x >> 16u);
}

uint4 AstcFast4VoidExtent(uint4 rgba8)
{
    uint4 c16 = rgba8 * 257u;
    return uint4(0xFFFFFDFCu, 0xFFFFFFFFu, c16.r | (c16.g << 16u), c16.b | (c16.a << 16u));
}

#if ASTC_FAST4_WEBGL_MODE != 2

uint AstcFast4Pack5Trits(uint t0, uint t1, uint t2, uint t3, uint t4)
{
    uint C = (t2 == 2u)
        ? ((t1 == 2u) ? ((3u << 2u) | t0) : ((t1 << 4u) | (t0 << 2u) | 3u))
        : ((t2 << 4u) | (t1 << 2u) | t0);
    return (t4 == 2u)
        ? ((t3 == 2u) ? (((C >> 2u) << 5u) | (7u << 2u) | (C & 3u)) : ((t3 << 7u) | (3u << 5u) | C))
        : ((t4 << 7u) | (t3 << 5u) | C);
}

uint3 AstcFast4EncodeQ192_3(uint3 v, out uint3 uq)
{
    uint3 upper = v >> 7u;
    uint3 mirror = upper * 255u;
    uint3 lower = v ^ mirror;
    uint3 group = lower >> 2u;
    uint3 trit = min(lower & 3u, 2u);
    uq = ((group << 2u) | trit) ^ mirror;
    return (trit << 6u) | (group << 1u) | upper;
}

float3 AstcFast4UnpackRgb(uint p)
{
    return float3(float(p & 255u), float((p >> 8u) & 255u), float((p >> 16u) & 255u));
}

uint4 AstcFast4AssembleRgb(
    uint4 rows[4],
    uint3 min8, uint3 max8,
    float3 meanP,
    float c00, float c01, float c02, float c11, float c12, float c22)
{
    float3 covR = float3(c00, c01, c02);
    float3 covG = float3(c01, c11, c12);
    float3 covB = float3(c02, c12, c22);
    float3 axis = float3(max8 - min8) + 1e-4;
    for (uint pit = 0u; pit < 4u; ++pit)
    {
        float3 nv = float3(dot(covR, axis), dot(covG, axis), dot(covB, axis));
        float nlSq = dot(nv, nv);
        if (nlSq > 1e-12) axis = nv * rsqrt(nlSq);
    }

    float mp = dot(meanP, axis);
    float4 tRows[4];
    float minT = 1e30, maxT = -1e30;
    for (uint y = 0u; y < 4u; ++y)
    {
        uint4 row = rows[y];
        float4 t = float4(
            dot(AstcFast4UnpackRgb(row.x), axis) - mp,
            dot(AstcFast4UnpackRgb(row.y), axis) - mp,
            dot(AstcFast4UnpackRgb(row.z), axis) - mp,
            dot(AstcFast4UnpackRgb(row.w), axis) - mp);
        tRows[y] = t;
        minT = min(minT, min(min(t.x, t.y), min(t.z, t.w)));
        maxT = max(maxT, max(max(t.x, t.y), max(t.z, t.w)));
    }

    uint3 q0 = min(uint3(floor(clamp(meanP + axis * minT, 0.0, 255.0) + 0.5)), 255u);
    uint3 q1 = min(uint3(floor(clamp(meanP + axis * maxT, 0.0, 255.0) + 0.5)), 255u);
    uint3 uq0, uq1;
    uint3 cd0 = AstcFast4EncodeQ192_3(q0, uq0);
    uint3 cd1 = AstcFast4EncodeQ192_3(q1, uq1);
    bool swapped = (uq0.x + uq0.y + uq0.z) > (uq1.x + uq1.y + uq1.z);
    if (swapped)
    {
        uint3 tc = cd0; cd0 = cd1; cd1 = tc;
    }

    float span = maxT - minT;
    float invSpan = (span > 1e-6) ? (1.0 / span) : 0.0;
    uint w0 = 0u, w1 = 0u;
    for (uint wy = 0u; wy < 4u; ++wy)
    {
        uint4 k = min(uint4(floor(saturate((tRows[wy] - minT) * invSpan) * 15.0 + 0.5)), 15u);
        if (swapped) k = 15u - k;
        uint rw = k.x | (k.y << 4u) | (k.z << 8u) | (k.w << 12u);
        if (wy == 0u) w0 |= rw;
        else if (wy == 1u) w0 |= (rw << 16u);
        else if (wy == 2u) w1 |= rw;
        else w1 |= (rw << 16u);
    }

    uint T0 = AstcFast4Pack5Trits(cd0.x >> 6u, cd1.x >> 6u, cd0.y >> 6u, cd1.y >> 6u, cd0.z >> 6u);
    uint p0 = (cd0.x & 63u) | ((T0 & 3u) << 6u);
    uint p1 = (cd1.x & 63u) | (((T0 >> 2u) & 3u) << 6u);
    uint p2 = (cd0.y & 63u) | (((T0 >> 4u) & 1u) << 6u);
    uint p3 = (cd1.y & 63u) | (((T0 >> 5u) & 3u) << 6u);
    uint p4 = (cd0.z & 63u) | (((T0 >> 7u) & 1u) << 6u);
    uint p5 = (cd1.z & 63u) | ((cd1.z >> 6u) << 6u);

    uint bx = 0x10242u | (p0 << 17u) | (p1 << 25u);
    uint by = (p1 >> 7u) | (p2 << 1u) | (p3 << 8u) | (p4 << 16u) | (p5 << 23u);
    return uint4(bx, by, AstcFast4Rev32(w1), AstcFast4Rev32(w0));
}

#endif // ASTC_FAST4_WEBGL_MODE != 2

// ============================================================================
// Mode 0: Dedicated WebGL 2.0 4x4 LDR Fast RGB
// ============================================================================
#if ASTC_FAST4_WEBGL_MODE == 0

uint AstcFast4LoadRgbPx(uint px, uint py)
{
    float3 raw = _AstcSourceTex.Load(int3(px, py, _AstcMipLevel)).rgb;
    float3 rgb = (_AstcIsSRGB != 0u) ? AstcFast4LinearToSRGB(raw) : saturate(raw);
    uint3 c = min(uint3(floor(rgb * 255.0 + 0.5)), 255u);
    return c.r | (c.g << 8u) | (c.b << 16u);
}

uint4 AstcEncodeLdrFast4x4WebGL(uint2 blockIdx)
{
    uint2 base = blockIdx * 4u;
    uint4 xs = min(base.x + uint4(0u, 1u, 2u, 3u), _AstcSrcWidth - 1u);
    uint4 ys = min(base.y + uint4(0u, 1u, 2u, 3u), _AstcSrcHeight - 1u);

    uint4 rows[4];
    uint3 min8 = uint3(255u, 255u, 255u);
    uint3 max8 = uint3(0u, 0u, 0u);
    float3 firstF = 0.0;
    float3 sumD = 0.0;
    float3 cov0 = 0.0;
    float3 cov1 = 0.0;

    for (uint y = 0u; y < 4u; ++y)
    {
        uint py = (y == 0u) ? ys.x : ((y == 1u) ? ys.y : ((y == 2u) ? ys.z : ys.w));
        uint p0 = AstcFast4LoadRgbPx(xs.x, py);
        uint p1 = AstcFast4LoadRgbPx(xs.y, py);
        uint p2 = AstcFast4LoadRgbPx(xs.z, py);
        uint p3 = AstcFast4LoadRgbPx(xs.w, py);
        rows[y] = uint4(p0, p1, p2, p3);

        uint3 c0 = uint3(p0 & 255u, (p0 >> 8u) & 255u, (p0 >> 16u) & 255u);
        uint3 c1 = uint3(p1 & 255u, (p1 >> 8u) & 255u, (p1 >> 16u) & 255u);
        uint3 c2 = uint3(p2 & 255u, (p2 >> 8u) & 255u, (p2 >> 16u) & 255u);
        uint3 c3 = uint3(p3 & 255u, (p3 >> 8u) & 255u, (p3 >> 16u) & 255u);

        min8 = min(min8, min(min(c0, c1), min(c2, c3)));
        max8 = max(max8, max(max(c0, c1), max(c2, c3)));

        float3 f0 = float3(c0);
        if (y == 0u) firstF = f0;
        float3 d0 = f0 - firstF;
        float3 d1 = float3(c1) - firstF;
        float3 d2 = float3(c2) - firstF;
        float3 d3 = float3(c3) - firstF;
        sumD += d0 + d1 + d2 + d3;
        cov0 += d0.x * d0 + d1.x * d1 + d2.x * d2 + d3.x * d3;
        cov1 += float3(d0.y * d0.y, d0.y * d0.z, d0.z * d0.z)
              + float3(d1.y * d1.y, d1.y * d1.z, d1.z * d1.z)
              + float3(d2.y * d2.y, d2.y * d2.z, d2.z * d2.z)
              + float3(d3.y * d3.y, d3.y * d3.z, d3.z * d3.z);
    }

    if (min8.x == max8.x && min8.y == max8.y && min8.z == max8.z)
        return AstcFast4VoidExtent(uint4(min8, 255u));

    float3 meanD = sumD * (1.0 / 16.0);
    float3 meanP = firstF + meanD;
    float3 c0 = cov0 - sumD.x * meanD;
    float c11 = cov1.x - sumD.y * meanD.y;
    float c12 = cov1.y - sumD.y * meanD.z;
    float c22 = cov1.z - sumD.z * meanD.z;

    return AstcFast4AssembleRgb(rows, min8, max8, meanP, c0.x, c0.y, c0.z, c11, c12, c22);
}

// ============================================================================
// Mode 1: Dedicated WebGL 2.0 4x4 LDR Fast RGBA
// ============================================================================
#elif ASTC_FAST4_WEBGL_MODE == 1

uint4 AstcFast4EncodeQ192_4(uint4 v, out uint4 uq)
{
    uint4 upper = v >> 7u;
    uint4 mirror = upper * 255u;
    uint4 lower = v ^ mirror;
    uint4 group = lower >> 2u;
    uint4 trit = min(lower & 3u, 2u);
    uq = ((group << 2u) | trit) ^ mirror;
    return (trit << 6u) | (group << 1u) | upper;
}

float4 AstcFast4UnpackRgba(uint p)
{
    return float4(float(p & 255u), float((p >> 8u) & 255u), float((p >> 16u) & 255u), float(p >> 24u));
}

uint AstcFast4LoadRgbaPx(uint px, uint py)
{
    float4 raw = _AstcSourceTex.Load(int3(px, py, _AstcMipLevel));
    float3 rgb = (_AstcIsSRGB != 0u) ? AstcFast4LinearToSRGB(raw.rgb) : saturate(raw.rgb);
    uint4 c = min(uint4(floor(float4(rgb, saturate(raw.a)) * 255.0 + 0.5)), 255u);
    return c.r | (c.g << 8u) | (c.b << 16u) | (c.a << 24u);
}

uint AstcFast4QuantRgbaQ8AwPx(uint packed, float4 f0, float4 dir)
{
    float4 p = AstcFast4UnpackRgba(packed);
    float imp = max(p.a * (1.0 / 255.0), 0.02);
    float4 wDir = dir * float4(imp, imp, imp, 1.0);
    float denom = dot(wDir, dir);
    float t = (denom > 1e-6) ? saturate(dot(p - f0, wDir) / denom) : 0.0;
    return min(uint(floor(t * 7.0 + 0.5)), 7u);
}

uint4 AstcEncodeLdrFast4x4WebGL(uint2 blockIdx)
{
    uint2 base = blockIdx * 4u;
    uint4 xs = min(base.x + uint4(0u, 1u, 2u, 3u), _AstcSrcWidth - 1u);
    uint4 ys = min(base.y + uint4(0u, 1u, 2u, 3u), _AstcSrcHeight - 1u);

    uint4 rows[4];
    uint4 min8 = uint4(255u, 255u, 255u, 255u);
    uint4 max8 = uint4(0u, 0u, 0u, 0u);
    float4 firstF = 0.0;
    float4 sumD = 0.0;
    float4 cov0 = 0.0;
    float4 cov1 = 0.0;
    float2 cov2 = 0.0;

    for (uint y = 0u; y < 4u; ++y)
    {
        uint py = (y == 0u) ? ys.x : ((y == 1u) ? ys.y : ((y == 2u) ? ys.z : ys.w));
        uint p0 = AstcFast4LoadRgbaPx(xs.x, py);
        uint p1 = AstcFast4LoadRgbaPx(xs.y, py);
        uint p2 = AstcFast4LoadRgbaPx(xs.z, py);
        uint p3 = AstcFast4LoadRgbaPx(xs.w, py);
        rows[y] = uint4(p0, p1, p2, p3);

        uint4 c0 = uint4(p0 & 255u, (p0 >> 8u) & 255u, (p0 >> 16u) & 255u, p0 >> 24u);
        uint4 c1 = uint4(p1 & 255u, (p1 >> 8u) & 255u, (p1 >> 16u) & 255u, p1 >> 24u);
        uint4 c2 = uint4(p2 & 255u, (p2 >> 8u) & 255u, (p2 >> 16u) & 255u, p2 >> 24u);
        uint4 c3 = uint4(p3 & 255u, (p3 >> 8u) & 255u, (p3 >> 16u) & 255u, p3 >> 24u);

        min8 = min(min8, min(min(c0, c1), min(c2, c3)));
        max8 = max(max8, max(max(c0, c1), max(c2, c3)));

        float4 f0 = float4(c0);
        if (y == 0u) firstF = f0;
        float4 d0 = f0 - firstF;
        float4 d1 = float4(c1) - firstF;
        float4 d2 = float4(c2) - firstF;
        float4 d3 = float4(c3) - firstF;
        sumD += d0 + d1 + d2 + d3;
        cov0 += d0.x * d0 + d1.x * d1 + d2.x * d2 + d3.x * d3;
        cov1 += float4(d0.y * d0.y, d0.y * d0.z, d0.y * d0.w, d0.z * d0.z)
              + float4(d1.y * d1.y, d1.y * d1.z, d1.y * d1.w, d1.z * d1.z)
              + float4(d2.y * d2.y, d2.y * d2.z, d2.y * d2.w, d2.z * d2.z)
              + float4(d3.y * d3.y, d3.y * d3.z, d3.y * d3.w, d3.z * d3.z);
        cov2 += float2(d0.z * d0.w, d0.w * d0.w)
              + float2(d1.z * d1.w, d1.w * d1.w)
              + float2(d2.z * d2.w, d2.w * d2.w)
              + float2(d3.z * d3.w, d3.w * d3.w);
    }

    float4 meanD = sumD * (1.0 / 16.0);
    float4 meanP = firstF + meanD;
    float v00 = cov0.x - sumD.x * meanD.x;
    float v01 = cov0.y - sumD.x * meanD.y;
    float v02 = cov0.z - sumD.x * meanD.z;
    float v03 = cov0.w - sumD.x * meanD.w;
    float v11 = cov1.x - sumD.y * meanD.y;
    float v12 = cov1.y - sumD.y * meanD.z;
    float v13 = cov1.z - sumD.y * meanD.w;
    float v22 = cov1.w - sumD.z * meanD.z;
    float v23 = cov2.x - sumD.z * meanD.w;
    float v33 = cov2.y - sumD.w * meanD.w;

    // Auto-promote opaque RGBA blocks to higher-precision RGB CEM 8 (0x242u).
    if (min8.a == 255u)
    {
        if (min8.r == max8.r && min8.g == max8.g && min8.b == max8.b)
            return AstcFast4VoidExtent(uint4(min8.rgb, 255u));
        return AstcFast4AssembleRgb(rows, min8.rgb, max8.rgb, meanP.rgb, v00, v01, v02, v11, v12, v22);
    }

    if (min8.r == max8.r && min8.g == max8.g && min8.b == max8.b && min8.a == max8.a)
        return AstcFast4VoidExtent(min8);

    // Near-lossless fast path for constant-grayscale + varying-alpha masks (CEM 4, 0x8242u).
    if (_AstcIsSRGB == 0u && min8.r == max8.r && min8.g == max8.g && min8.b == max8.b
        && min8.r == min8.g && min8.g == min8.b)
    {
        float fMinA = float(min8.a);
        float invA = 1.0 / max(float(max8.a - min8.a), 1.0);
        uint gw0 = 0u, gw1 = 0u;
        for (uint gy = 0u; gy < 4u; ++gy)
        {
            uint4 a4 = rows[gy] >> 24u;
            uint4 k = min(uint4(floor(saturate((float4(a4) - fMinA) * invA) * 15.0 + 0.5)), 15u);
            uint rw = k.x | (k.y << 4u) | (k.z << 8u) | (k.w << 12u);
            if (gy == 0u) gw0 |= rw;
            else if (gy == 1u) gw0 |= (rw << 16u);
            else if (gy == 2u) gw1 |= rw;
            else gw1 |= (rw << 16u);
        }
        uint g = min8.r;
        uint gbx = 0x8242u | (g << 17u) | (g << 25u);
        uint gby = (g >> 7u) | (min8.a << 1u) | (max8.a << 9u);
        return uint4(gbx, gby, AstcFast4Rev32(gw1), AstcFast4Rev32(gw0));
    }

    bool useAlphaW = (_AstcUseAlphaWeight != 0u);
    float rgbVar = v00 + v11 + v22;

    // Conditional Dual-Plane 4x4 Q3 (0x451u, CCS=3 Alpha, 8x Q128 endpoints) when alpha is uncorrelated with RGB.
    if (!useAlphaW && v33 > 32.0 && rgbVar > 32.0)
    {
        float3 v3 = float3(max8.rgb - min8.rgb) + 1e-4;
        for (uint pit3 = 0u; pit3 < 4u; ++pit3)
        {
            float3 nv = float3(
                v00 * v3.x + v01 * v3.y + v02 * v3.z,
                v01 * v3.x + v11 * v3.y + v12 * v3.z,
                v02 * v3.x + v12 * v3.y + v22 * v3.z);
            float nlSq = dot(nv, nv);
            if (nlSq > 1e-12) v3 = nv * rsqrt(nlSq);
        }
        float rgbEig = dot(v3, float3(
            v00 * v3.x + v01 * v3.y + v02 * v3.z,
            v01 * v3.x + v11 * v3.y + v12 * v3.z,
            v02 * v3.x + v12 * v3.y + v22 * v3.z));
        float covRA = v03 * v3.x + v13 * v3.y + v23 * v3.z;
        float aResid = max(0.0, v33 - (covRA * covRA) / max(rgbEig, 1e-6));
        float rgbOff = max(0.0, rgbVar - rgbEig);

        if (aResid > 64.0 && rgbOff < rgbEig * 0.60)
        {
            float mp3 = dot(meanP.rgb, v3);
            float4 tRows[4];
            float minT = 1e30, maxT = -1e30;
            for (uint dy = 0u; dy < 4u; ++dy)
            {
                uint4 row = rows[dy];
                float4 t = float4(
                    dot(AstcFast4UnpackRgb(row.x), v3) - mp3,
                    dot(AstcFast4UnpackRgb(row.y), v3) - mp3,
                    dot(AstcFast4UnpackRgb(row.z), v3) - mp3,
                    dot(AstcFast4UnpackRgb(row.w), v3) - mp3);
                tRows[dy] = t;
                minT = min(minT, min(min(t.x, t.y), min(t.z, t.w)));
                maxT = max(maxT, max(max(t.x, t.y), max(t.z, t.w)));
            }

            float spanR = maxT - minT;
            float invSpanR = (spanR > 1e-6) ? (1.0 / spanR) : 0.0;
            float minA = float(min8.a);
            float maxA = float(max8.a);
            float spanA = maxA - minA;
            float invSpanA = (spanA > 1e-6) ? (1.0 / spanA) : 0.0;

            float s1r = 0.0, s2r = 0.0, s1a = 0.0, s2a = 0.0;
            float3 b1r = 0.0;
            float b1a = 0.0;
            uint wBits0 = 0u, wBits1 = 0u;
            for (uint ly = 0u; ly < 4u; ++ly)
            {
                uint4 row = rows[ly];
                float4 tr = saturate((tRows[ly] - minT) * invSpanR);
                float4 p0 = AstcFast4UnpackRgba(row.x);
                float4 p1 = AstcFast4UnpackRgba(row.y);
                float4 p2 = AstcFast4UnpackRgba(row.z);
                float4 p3 = AstcFast4UnpackRgba(row.w);
                float4 ta = saturate((float4(p0.a, p1.a, p2.a, p3.a) - minA) * invSpanA);

                uint4 kR = uint4(tr >= (1.0 / 3.0)) + uint4(tr >= (2.0 / 3.0));
                uint4 kA = uint4(ta >= (1.0 / 3.0)) + uint4(ta >= (2.0 / 3.0));
                float4 wr = float4(kR) * 0.5;
                float4 wa = float4(kA) * 0.5;

                s1r += wr.x + wr.y + wr.z + wr.w;
                s2r += dot(wr, wr);
                s1a += wa.x + wa.y + wa.z + wa.w;
                s2a += dot(wa, wa);
                b1r += (p0.rgb - meanP.rgb) * wr.x + (p1.rgb - meanP.rgb) * wr.y
                     + (p2.rgb - meanP.rgb) * wr.z + (p3.rgb - meanP.rgb) * wr.w;
                b1a += (p0.a - meanP.a) * wa.x + (p1.a - meanP.a) * wa.y
                     + (p2.a - meanP.a) * wa.z + (p3.a - meanP.a) * wa.w;

                uint4 pair = kR | (kA << 2u);
                uint rw = pair.x | (pair.y << 4u) | (pair.z << 8u) | (pair.w << 12u);
                if (ly == 0u) wBits0 |= rw;
                else if (ly == 1u) wBits0 |= (rw << 16u);
                else if (ly == 2u) wBits1 |= rw;
                else wBits1 |= (rw << 16u);
            }

            float4 ep0 = float4(clamp(meanP.rgb + v3 * minT, 0.0, 255.0), minA);
            float4 ep1 = float4(clamp(meanP.rgb + v3 * maxT, 0.0, 255.0), maxA);
            float a01r = s1r - s2r;
            float a00r = 16.0 - 2.0 * s1r + s2r;
            float detR = a00r * s2r - a01r * a01r;
            if (detR > 1e-4)
            {
                float invR = 1.0 / detR;
                ep0.rgb = clamp(meanP.rgb - b1r * (s1r * invR), 0.0, 255.0);
                ep1.rgb = clamp(meanP.rgb + b1r * ((16.0 - s1r) * invR), 0.0, 255.0);
            }
            float a01a = s1a - s2a;
            float a00a = 16.0 - 2.0 * s1a + s2a;
            float detA = a00a * s2a - a01a * a01a;
            if (detA > 1e-4)
            {
                float invA = 1.0 / detA;
                ep0.a = clamp(meanP.a - b1a * (s1a * invA), 0.0, 255.0);
                ep1.a = clamp(meanP.a + b1a * ((16.0 - s1a) * invA), 0.0, 255.0);
            }

            uint4 e0 = min(uint4(floor(ep0 * (127.0 / 255.0) + 0.5)), 127u);
            uint4 e1 = min(uint4(floor(ep1 * (127.0 / 255.0) + 0.5)), 127u);
            uint4 u0 = ((e0 << 1u) | (e0 >> 6u)) & 255u;
            uint4 u1 = ((e1 << 1u) | (e1 >> 6u)) & 255u;
            bool swapped = (u0.x + u0.y + u0.z) > (u1.x + u1.y + u1.z);
            if (swapped)
            {
                uint4 te = e0; e0 = e1; e1 = te;
            }

            uint wLo = 0u, wHi = 0u;
            uint ps0 = wBits0, ps1 = wBits1;
            for (uint g = 0u; g < 6u; ++g)
            {
                uint tr0 =  ps0        & 3u;
                uint tr1 = (ps0 >> 2u) & 3u;
                uint tr2 = (ps0 >> 4u) & 3u;
                uint tr3 = (ps0 >> 6u) & 3u;
                uint tr4 = (ps0 >> 8u) & 3u;
                if (swapped) { tr0 = 2u - tr0; tr1 = 2u - tr1; tr2 = 2u - tr2; tr3 = 2u - tr3; tr4 = 2u - tr4; }
                uint pk = AstcFast4Pack5Trits(tr0, tr1, tr2, tr3, tr4);
                if (g < 4u) wLo |= (pk << (g * 8u));
                else        wHi |= (pk << ((g - 4u) * 8u));
                ps0 = (ps0 >> 10u) | (ps1 << 22u);
                ps1 =  ps1 >> 10u;
            }
            uint tr30 = ps0 & 3u, tr31 = (ps0 >> 2u) & 3u;
            if (swapped) { tr30 = 2u - tr30; tr31 = 2u - tr31; }
            wHi |= ((AstcFast4Pack5Trits(tr30, tr31, 0u, 0u, 0u) & 0xFu) << 16u);

            uint dbx = 0x18451u | (e0.x << 17u) | (e1.x << 24u) | (e0.y << 31u);
            uint dby = (e0.y >> 1u) | (e1.y << 6u) | (e0.z << 13u) | (e1.z << 20u) | (e0.w << 27u);
            uint dbz = (e0.w >> 5u) | (e1.w << 2u) | (3u << 10u) | AstcFast4Rev32(wHi);
            return uint4(dbx, dby, dbz, AstcFast4Rev32(wLo));
        }
    }

    // 1-Plane RGBA 4x4 Q8 (0x053u, CEM 12, 8x Q192 endpoints).
    float4 covR = float4(v00, v01, v02, v03);
    float4 covG = float4(v01, v11, v12, v13);
    float4 covB = float4(v02, v12, v22, v23);
    float4 covA = float4(v03, v13, v23, v33);
    float4 axis = float4(max8 - min8) + 1e-4;
    for (uint pit = 0u; pit < 4u; ++pit)
    {
        float4 nv = float4(dot(covR, axis), dot(covG, axis), dot(covB, axis), dot(covA, axis));
        float nlSq = dot(nv, nv);
        if (nlSq > 1e-12) axis = nv * rsqrt(nlSq);
    }

    float mp = dot(meanP, axis);
    float4 tRows[4];
    float minT = 1e30, maxT = -1e30;
    for (uint py = 0u; py < 4u; ++py)
    {
        uint4 row = rows[py];
        float4 t = float4(
            dot(AstcFast4UnpackRgba(row.x), axis) - mp,
            dot(AstcFast4UnpackRgba(row.y), axis) - mp,
            dot(AstcFast4UnpackRgba(row.z), axis) - mp,
            dot(AstcFast4UnpackRgba(row.w), axis) - mp);
        tRows[py] = t;
        minT = min(minT, min(min(t.x, t.y), min(t.z, t.w)));
        maxT = max(maxT, max(max(t.x, t.y), max(t.z, t.w)));
    }

    uint4 q0 = min(uint4(floor(clamp(meanP + axis * minT, 0.0, 255.0) + 0.5)), 255u);
    uint4 q1 = min(uint4(floor(clamp(meanP + axis * maxT, 0.0, 255.0) + 0.5)), 255u);
    uint4 uq0, uq1;
    uint4 cd0 = AstcFast4EncodeQ192_4(q0, uq0);
    uint4 cd1 = AstcFast4EncodeQ192_4(q1, uq1);
    bool swapped = (uq0.x + uq0.y + uq0.z) > (uq1.x + uq1.y + uq1.z);
    if (swapped)
    {
        uint4 tu = uq0; uq0 = uq1; uq1 = tu;
        uint4 tc = cd0; cd0 = cd1; cd1 = tc;
    }

    float span = maxT - minT;
    float invSpan = (span > 1e-6) ? (1.0 / span) : 0.0;
    float4 f0 = float4(uq0);
    float4 dir = float4(uq1) - f0;

    uint w0 = 0u, w1 = 0u;
    for (uint wy = 0u; wy < 4u; ++wy)
    {
        uint rw;
        if (useAlphaW)
        {
            uint4 row = rows[wy];
            uint k0 = AstcFast4QuantRgbaQ8AwPx(row.x, f0, dir);
            uint k1 = AstcFast4QuantRgbaQ8AwPx(row.y, f0, dir);
            uint k2 = AstcFast4QuantRgbaQ8AwPx(row.z, f0, dir);
            uint k3 = AstcFast4QuantRgbaQ8AwPx(row.w, f0, dir);
            rw = k0 | (k1 << 3u) | (k2 << 6u) | (k3 << 9u);
        }
        else
        {
            uint4 k = min(uint4(floor(saturate((tRows[wy] - minT) * invSpan) * 7.0 + 0.5)), 7u);
            if (swapped) k = 7u - k;
            rw = k.x | (k.y << 3u) | (k.z << 6u) | (k.w << 9u);
        }
        if (wy == 0u) w0 |= rw;
        else if (wy == 1u) w0 |= (rw << 12u);
        else if (wy == 2u) { w0 |= (rw << 24u); w1 |= (rw >> 8u); }
        else w1 |= (rw << 4u);
    }

    uint T0 = AstcFast4Pack5Trits(cd0.x >> 6u, cd1.x >> 6u, cd0.y >> 6u, cd1.y >> 6u, cd0.z >> 6u);
    uint T1 = AstcFast4Pack5Trits(cd1.z >> 6u, cd0.w >> 6u, cd1.w >> 6u, 0u, 0u);
    uint p0 = (cd0.x & 63u) | ((T0 & 3u) << 6u);
    uint p1 = (cd1.x & 63u) | (((T0 >> 2u) & 3u) << 6u);
    uint p2 = (cd0.y & 63u) | (((T0 >> 4u) & 1u) << 6u);
    uint p3 = (cd1.y & 63u) | (((T0 >> 5u) & 3u) << 6u);
    uint p4 = (cd0.z & 63u) | (((T0 >> 7u) & 1u) << 6u);
    uint p5 = (cd1.z & 63u) | ((T1 & 3u) << 6u);
    uint p6 = (cd0.w & 63u) | (((T1 >> 2u) & 3u) << 6u);
    uint p7 = (cd1.w & 63u) | (((T1 >> 4u) & 1u) << 6u);

    uint bx = 0x18053u | (p0 << 17u) | (p1 << 25u);
    uint by = (p1 >> 7u) | (p2 << 1u) | (p3 << 8u) | (p4 << 16u) | (p5 << 23u) | (p6 << 31u);
    uint bz = (p6 >> 1u) | (p7 << 7u) | AstcFast4Rev32(w1);
    return uint4(bx, by, bz, AstcFast4Rev32(w0));
}

// ============================================================================
// Mode 2: Dedicated WebGL 2.0 4x4 LDR Fast Normal (GGGR: L=G, A=R, Dual-Plane Q5 0x452u)
// ============================================================================
#else

uint AstcFast4Pack3Quints(uint q0, uint q1, uint q2)
{
    if (q2 == 4u)
    {
        if (q1 == 4u) return (q0 == 4u) ? 7u : ((1u << 5u) | (q0 << 3u) | 7u);
        if (q0 == 4u) return (1u << 5u) | (q1 << 3u) | 6u;
        return ((3u - (q0 >> 1u)) << 5u) | (q1 << 3u) | 6u | (q0 & 1u);
    }
    if (q1 == 4u)
        return (q0 == 4u) ? ((q2 << 3u) | 6u) : ((q2 << 5u) | (q0 << 3u) | 5u);
    return (q2 << 5u) | (q1 << 3u) | q0;
}

uint AstcFast4LoadNormalPx(uint px, uint py)
{
    float3 raw = _AstcSourceTex.Load(int3(px, py, _AstcMipLevel)).rgb;
    float3 rgb = (_AstcIsSRGB != 0u) ? AstcFast4LinearToSRGB(raw) : saturate(raw);
    uint g8 = min(uint(floor(rgb.g * 255.0 + 0.5)), 255u);
    uint r8 = min(uint(floor(rgb.r * 255.0 + 0.5)), 255u);
    return g8 | (r8 << 8u);
}

uint4 AstcEncodeLdrFast4x4WebGL(uint2 blockIdx)
{
    uint2 base = blockIdx * 4u;
    uint4 xs = min(base.x + uint4(0u, 1u, 2u, 3u), _AstcSrcWidth - 1u);
    uint4 ys = min(base.y + uint4(0u, 1u, 2u, 3u), _AstcSrcHeight - 1u);

    uint4 rows[4];
    uint2 minGR = uint2(255u, 255u);
    uint2 maxGR = uint2(0u, 0u);
    for (uint y = 0u; y < 4u; ++y)
    {
        uint py = (y == 0u) ? ys.x : ((y == 1u) ? ys.y : ((y == 2u) ? ys.z : ys.w));
        uint4 row = uint4(
            AstcFast4LoadNormalPx(xs.x, py),
            AstcFast4LoadNormalPx(xs.y, py),
            AstcFast4LoadNormalPx(xs.z, py),
            AstcFast4LoadNormalPx(xs.w, py));
        rows[y] = row;
        uint4 g = row & 255u;
        uint4 r = row >> 8u;
        minGR.x = min(minGR.x, min(min(g.x, g.y), min(g.z, g.w)));
        maxGR.x = max(maxGR.x, max(max(g.x, g.y), max(g.z, g.w)));
        minGR.y = min(minGR.y, min(min(r.x, r.y), min(r.z, r.w)));
        maxGR.y = max(maxGR.y, max(max(r.x, r.y), max(r.z, r.w)));
    }

    if (minGR.x == maxGR.x && minGR.y == maxGR.y)
        return AstcFast4VoidExtent(uint4(minGR.x, minGR.x, minGR.x, minGR.y));

    float fMinG = float(minGR.x);
    float fMinR = float(minGR.y);
    float invG = (maxGR.x > minGR.x) ? (4.0 / float(maxGR.x - minGR.x)) : 0.0;
    float invR = (maxGR.y > minGR.y) ? (4.0 / float(maxGR.y - minGR.y)) : 0.0;

    uint q0 = 0u, q1 = 0u, q2 = 0u, q3 = 0u;
    for (uint qy = 0u; qy < 4u; ++qy)
    {
        uint4 row = rows[qy];
        uint4 qg = min(uint4(floor((float4(row & 255u) - fMinG) * invG + 0.5)), 4u);
        uint4 qr = min(uint4(floor((float4(row >> 8u) - fMinR) * invR + 0.5)), 4u);
        uint4 pair = qg | (qr << 3u);
        uint packed = pair.x | (pair.y << 6u) | (pair.z << 12u) | (pair.w << 18u);
        if (qy == 0u) q0 = packed;
        else if (qy == 1u) q1 = packed;
        else if (qy == 2u) q2 = packed;
        else q3 = packed;
    }

    uint s0 = q0 | (q1 << 24u);
    uint s1 = (q1 >> 8u) | (q2 << 16u);
    uint s2 = (q2 >> 16u) | (q3 << 8u);

    uint w0 = 0u, w1 = 0u, w2 = 0u;
    for (uint g = 0u; g < 10u; ++g)
    {
        uint Q = AstcFast4Pack3Quints(s0 & 7u, (s0 >> 3u) & 7u, (s0 >> 6u) & 7u);
        uint pos = g * 7u;
        if (pos < 32u)
        {
            w0 |= (Q << pos);
            if (pos + 7u > 32u) w1 |= (Q >> ((32u - pos) & 31u));
        }
        else if (pos < 64u)
        {
            uint p = pos - 32u;
            w1 |= (Q << p);
            if (p + 7u > 32u) w2 |= (Q >> ((32u - p) & 31u));
        }
        else
        {
            w2 |= (Q << (pos - 64u));
        }
        s0 = (s0 >> 9u) | (s1 << 23u);
        s1 = (s1 >> 9u) | (s2 << 23u);
        s2 >>= 9u;
    }
    uint Q10 = AstcFast4Pack3Quints(s0 & 7u, (s0 >> 3u) & 7u, 0u) & 0x1Fu;
    w2 |= (Q10 << 6u);

    uint bx = 0x8452u | (minGR.x << 17u) | (maxGR.x << 25u);
    uint by = (maxGR.x >> 7u) | (minGR.y << 1u) | (maxGR.y << 9u) | (3u << 19u) | AstcFast4Rev32(w2);
    return uint4(bx, by, AstcFast4Rev32(w1), AstcFast4Rev32(w0));
}

#endif // ASTC_FAST4_WEBGL_MODE

#endif // ASTC_GPU_LDR_FAST4X4_WEBGL_HLSL

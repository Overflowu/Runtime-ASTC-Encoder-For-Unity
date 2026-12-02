#ifndef ASTC_GPU_CORE_HLSL
#define ASTC_GPU_CORE_HLSL

#include "AstcGpuColor.hlsl"

#define ASTC_MODE_LDR_RGB     0u
#define ASTC_MODE_LDR_RGBA    1u
#define ASTC_MODE_LDR_NORMAL  2u
#define ASTC_MODE_HDR_RGB     3u
#define ASTC_MODE_HDR_RGBA    4u

// Internal effective sub-modes resolved per block (HDR RGBA can auto-select CEM 11/14/15)
#define ASTC_EFF_LDR_RGB           0u // CEM 8  (6 ep)
#define ASTC_EFF_LDR_RGBA          1u // CEM 12 (8 ep)
#define ASTC_EFF_LDR_NORMAL        2u // CEM 4  (4 ep: L=G, A=R)
#define ASTC_EFF_HDR_RGB           3u // CEM 11 (6 ep: HDR RGB)
#define ASTC_EFF_HDR_RGB_LDR_ALPHA 4u // CEM 14 (8 ep: HDR RGB + LDR A)
#define ASTC_EFF_HDR_RGBA          5u // CEM 15 (8 ep: HDR RGB + HDR A)

#if !defined(ASTC_FAST_ONLY) && !defined(ASTC_NO_2P)
#define ASTC_ENABLE_2P 1
#else
#define ASTC_ENABLE_2P 0
#endif

struct AstcCandidate
{
    uint blockMode;
    uint gridW;
    uint gridH;
    uint wQuant;
    uint epQuant;
    uint isDualPlane;
    uint dualPlaneChannel;
#if ASTC_ENABLE_2P
    uint isTwoPart;
    uint partSeed;
#endif
    float error;
    float4 e0;
    float4 e1;
#if ASTC_ENABLE_2P
    float4 e0_p1;
    float4 e1_p1;
#endif
};

#define ASTC_MAX_BLOCK (BLOCK_X * BLOCK_Y)

#if ASTC_ENABLE_2P
#define ASTC_MAX_EP_CODES 16
#else
#define ASTC_MAX_EP_CODES 8
#endif

// Shared per-thread endpoint code scratch array (g_AstcGrid is declared in AstcGpuBise.hlsl).
#if defined(ASTC_FAST_ONLY)
static uint  g_AstcEpCodes[ASTC_MAX_EP_CODES];
#define ASTC_EP_CUR(i) g_AstcEpCodes[(i)]
#else
static uint2 g_AstcEpCodes[ASTC_MAX_EP_CODES];
#define ASTC_EP_CUR(i)  g_AstcEpCodes[(i)].x
#define ASTC_EP_BEST(i) g_AstcEpCodes[(i)].y
#endif

// On-chip per-thread working-pixel cache:
// - LDR variants pack RGBA8 into a single uint (64 bytes for 4x4, 576 bytes for 12x12).
// - HDR variants pack 4x16-bit LNS into uint2 (128 bytes for 4x4, 1152 bytes for 12x12).
#define ASTC_ENABLE_PIXEL_CACHE 1
#if defined(ASTC_HDR_VARIANT)
// Pack 2 HDR LNS16 pixels per uint4 slot (.xy = even index, .zw = odd index) to halve indexable temp slots.
static uint4 g_AstcPackedBlock[(ASTC_MAX_BLOCK + 1) / 2];

uint2 AstcPackRgba16(float4 v)
{
    uint4 u = (uint4)clamp(floor(v + 0.5), 0.0, 65535.0);
    return uint2(u.x | (u.y << 16u), u.z | (u.w << 16u));
}
#else
static uint g_AstcPackedBlock[ASTC_MAX_BLOCK];

uint AstcPackRgba8(uint4 u)
{
    return (u.x & 0xFFu) | ((u.y & 0xFFu) << 8u) | ((u.z & 0xFFu) << 16u) | ((u.w & 0xFFu) << 24u);
}
#endif

// Fetches one texel in the encoder's working space for the current effective mode from the pre-populated block cache.
float4 AstcFetchWorkingPixel(uint baseX, uint baseY, uint x, uint y, uint effMode, out float impWeight)
{
    impWeight = 1.0;
#if defined(ASTC_HDR_VARIANT)
    uint idx = y * BLOCK_X + x;
    uint4 pair = g_AstcPackedBlock[idx >> 1u];
    uint2 packed = ((idx & 1u) == 0u) ? pair.xy : pair.zw;
    return float4(
        (float)(packed.x & 0xFFFFu),
        (float)(packed.x >> 16u),
        (float)(packed.y & 0xFFFFu),
        (float)(packed.y >> 16u));
#else
    uint packed = g_AstcPackedBlock[y * BLOCK_X + x];
    float4 cached = float4(
        (float)(packed & 0xFFu),
        (float)((packed >> 8u) & 0xFFu),
        (float)((packed >> 16u) & 0xFFu),
        (float)(packed >> 24u));
    if (effMode == ASTC_EFF_LDR_RGBA && _AstcUseAlphaWeight != 0u)
    {
        impWeight = max(cached.a * (1.0 / 255.0), 0.02);
    }
    return cached;
#endif
}

// Per-channel importance weight: weights RGB by alpha when UseAlphaWeight is active,
// while always keeping Alpha at full 1.0 weight so transparent edges stay accurate.
float4 AstcGetChannelImp(uint effMode, float imp)
{
#if defined(ASTC_HDR_VARIANT)
    return float4(1.0, 1.0, 1.0, 1.0);
#else
    return (effMode == ASTC_EFF_LDR_RGBA && _AstcUseAlphaWeight != 0u)
        ? float4(imp, imp, imp, 1.0)
        : float4(1.0, 1.0, 1.0, 1.0);
#endif
}

float4 AstcClampWorkingColor(float4 c, uint effMode)
{
#if defined(ASTC_HDR_VARIANT)
    return clamp(c, 0.0, 65535.0);
#else
    return clamp(c, 0.0, 255.0);
#endif
}

uint AstcGetCemForEffMode(uint effMode)
{
#if defined(ASTC_HDR_VARIANT)
    return (effMode == ASTC_EFF_HDR_RGB) ? ASTC_CEM_HDR_RGB_DIRECT
         : (effMode == ASTC_EFF_HDR_RGB_LDR_ALPHA) ? ASTC_CEM_HDR_RGB_LDR_ALPHA
         : ASTC_CEM_HDR_RGBA_DIRECT;
#else
    return (effMode == ASTC_EFF_LDR_NORMAL) ? ASTC_CEM_LDR_LUM_ALPHA_DIRECT
         : (effMode == ASTC_EFF_LDR_RGB) ? ASTC_CEM_LDR_RGB_DIRECT
         : ASTC_CEM_LDR_RGBA_DIRECT;
#endif
}

uint AstcGetEpCountForEffMode(uint effMode)
{
#if defined(ASTC_HDR_VARIANT)
    return (effMode == ASTC_EFF_HDR_RGB) ? 6u : 8u;
#else
    return (effMode == ASTC_EFF_LDR_NORMAL) ? 4u
         : (effMode == ASTC_EFF_LDR_RGB) ? 6u
         : 8u;
#endif
}

float AstcGetChannel(float4 v, uint ch)
{
    return (ch == 0u) ? v.r
         : (ch == 1u) ? v.g
         : (ch == 2u) ? v.b
         : v.a;
}

float4 AstcSetChannel(float4 v, uint ch, float val)
{
    if (ch == 0u) v.r = val;
    else if (ch == 1u) v.g = val;
    else if (ch == 2u) v.b = val;
    else v.a = val;
    return v;
}

// Channel mask for 1-plane or dual-plane (plane 0) calculations.
// excludedChannel == 4u means no channel is excluded.
float4 AstcChannelMaskEx(uint effMode, uint excludedChannel)
{
    float4 m;
#if defined(ASTC_HDR_VARIANT)
    if (effMode == ASTC_EFF_HDR_RGB)
    {
        m = float4(1.0, 1.0, 1.0, 0.0);
    }
    else
    {
        m = float4(1.0, 1.0, 1.0, 1.0);
    }
#else
    if (effMode == ASTC_EFF_LDR_NORMAL)
    {
        m = float4(1.0, 0.0, 0.0, 1.0);
    }
    else if (effMode == ASTC_EFF_LDR_RGB)
    {
        m = float4(1.0, 1.0, 1.0, 0.0);
    }
    else
    {
        m = float4(1.0, 1.0, 1.0, 1.0);
    }
#endif

    if (excludedChannel < 4u)
    {
        m = AstcSetChannel(m, excludedChannel, 0.0);
    }
    return m;
}

// Canonicalizes endpoint order so hardware decoding (LDR CEM 8/12 blue-contraction
// avoidance and HDR CEM 11/14/15 major-component delta modes) does not invert weights
// that were projected prior to endpoint quantization.
void AstcCanonicalizeEndpoints(uint effMode, inout float4 e0, inout float4 e1)
{
#if defined(ASTC_HDR_VARIANT)
    float maxRgb0 = max(e0.r, max(e0.g, e0.b));
    float maxRgb1 = max(e1.r, max(e1.g, e1.b));
    if (maxRgb0 > maxRgb1)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
    }
#else
    if (effMode == ASTC_EFF_LDR_RGB || effMode == ASTC_EFF_LDR_RGBA)
    {
        if ((e0.r + e0.g + e0.b) > (e1.r + e1.g + e1.b))
        {
            float4 tmp = e0; e0 = e1; e1 = tmp;
        }
    }
#endif
}

// Quantizes one partition's endpoints (e0, e1) according to effMode and epQuant.
// Writes codes into g_AstcEpCodes[codeOffset..] and returns exact hardware-reconstructed uqE0, uqE1.
void AstcQuantizeEndpoints(
    float4 e0,
    float4 e1,
    uint effMode,
    uint epQuant,
    uint codeOffset,
    out float4 uqE0,
    out float4 uqE1,
    out bool swapped)
{
    uqE0 = float4(0.0, 0.0, 0.0, 255.0);
    uqE1 = float4(0.0, 0.0, 0.0, 255.0);
    swapped = false;

#if !defined(ASTC_HDR_VARIANT)
    uint4 q0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 q1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint cnt = (effMode == ASTC_EFF_LDR_NORMAL) ? 4u : ((effMode == ASTC_EFF_LDR_RGBA) ? 8u : 6u);
    uint4 u0 = uint4(0u, 0u, 0u, 255u);
    uint4 u1 = uint4(0u, 0u, 0u, 255u);

    [loop] for (uint i = 0u; i < cnt; ++i)
    {
        uint ch = (effMode == ASTC_EFF_LDR_NORMAL) ? ((i < 2u) ? 0u : 3u) : (i >> 1u);
        uint val = ((i & 1u) == 0u)
            ? ((ch == 0u) ? q0.x : ((ch == 1u) ? q0.y : ((ch == 2u) ? q0.z : q0.w)))
            : ((ch == 0u) ? q1.x : ((ch == 1u) ? q1.y : ((ch == 2u) ? q1.z : q1.w)));
        uint uqTmp;
        ASTC_EP_CUR(codeOffset + i) = AstcQuantizeColor(val, epQuant, uqTmp);
        if ((i & 1u) == 0u)
        {
            if (ch == 0u) u0.x = uqTmp; else if (ch == 1u) u0.y = uqTmp; else if (ch == 2u) u0.z = uqTmp; else u0.w = uqTmp;
        }
        else
        {
            if (ch == 0u) u1.x = uqTmp; else if (ch == 1u) u1.y = uqTmp; else if (ch == 2u) u1.z = uqTmp; else u1.w = uqTmp;
        }
    }

    // Khronos ASTC spec: CEM 8/12 triggers blue-contraction & endpoint swap whenever (r1+g1+b1) < (r0+g0+b0).
    // Guarantee s1 >= s0 so hardware always decodes direct endpoints without unexpected contraction/inversion.
    if (effMode != ASTC_EFF_LDR_NORMAL && (u0.x + u0.y + u0.z) > (u1.x + u1.y + u1.z))
    {
        swapped = true;
        uint4 tu = u0; u0 = u1; u1 = tu;
        [loop] for (uint s = 0u; s < cnt; s += 2u)
        {
            uint tc = ASTC_EP_CUR(codeOffset + s);
            ASTC_EP_CUR(codeOffset + s) = ASTC_EP_CUR(codeOffset + s + 1u);
            ASTC_EP_CUR(codeOffset + s + 1u) = tc;
        }
    }

    uqE0 = (float4)u0;
    uqE1 = (float4)u1;
#else
    // HDR RGB / HDR RGB + LDR Alpha / HDR RGBA
    // Orient endpoints so e1 holds the major RGB component, enabling CEM 11 high-precision delta modes.
    float maxRgb0 = max(e0.r, max(e0.g, e0.b));
    float maxRgb1 = max(e1.r, max(e1.g, e1.b));
    if (maxRgb0 > maxRgb1)
    {
        swapped = true;
        float4 tmp = e0; e0 = e1; e1 = tmp;
    }

    float3 uqRgb0, uqRgb1;
    AstcQuantizeHdrRgbEndpoints(e0.rgb, e1.rgb, epQuant, uqRgb0, uqRgb1);
    [loop] for (uint hi = 0u; hi < 6u; ++hi)
    {
        ASTC_EP_CUR(codeOffset + hi) = g_AstcHdrWork[hi].x;
    }

    uqE0 = float4(uqRgb0, 65535.0);
    uqE1 = float4(uqRgb1, 65535.0);

    if (effMode == ASTC_EFF_HDR_RGB_LDR_ALPHA || effMode == ASTC_EFF_HDR_RGBA)
    {
        bool isHdrA = (effMode == ASTC_EFF_HDR_RGBA);
        uint aIn0 = isHdrA
            ? (128u + (uint)clamp(floor(e0.a / 512.0 + 0.5), 0.0, 127.0))
            : (uint)clamp(floor(e0.a / 257.0 + 0.5), 0.0, 255.0);
        uint aIn1 = isHdrA
            ? (128u + (uint)clamp(floor(e1.a / 512.0 + 0.5), 0.0, 127.0))
            : (uint)clamp(floor(e1.a / 257.0 + 0.5), 0.0, 255.0);
        uint uqA0 = 0u, uqA1 = 0u;
        [loop] for (uint ai = 0u; ai < 2u; ++ai)
        {
            uint uqTmp;
            ASTC_EP_CUR(codeOffset + 6u + ai) = AstcQuantizeColorRange((ai == 0u) ? aIn0 : aIn1, epQuant, isHdrA, uqTmp);
            if (ai == 0u) uqA0 = uqTmp; else uqA1 = uqTmp;
        }
        uqE0.a = isHdrA ? (float)((uqA0 & 0x7Fu) << 9u) : (float)(uqA0 * 257u);
        uqE1.a = isHdrA ? (float)((uqA1 & 0x7Fu) << 9u) : (float)(uqA1 * 257u);
    }
#endif
}

// Fits principal-axis endpoints for a single subset (partFilter == 2 means all texels).
// excludedChannel == 4u means all active channels participate; 0..3 excludes that channel for Dual-Plane plane 0.
void AstcFitSubsetEndpoints(
    uint baseX, uint baseY,
    uint effMode,
    uint excludedChannel,
    uint partSeed,
    uint partFilter,
    uint refineIters,
    bool hasPreStats,
    float4 preMeanP,
    float4 preMinC,
    float4 preMaxC,
    out float4 outE0,
    out float4 outE1)
{
    outE0 = 0.0;
    outE1 = 0.0;
    float4 mask = AstcChannelMaskEx(effMode, excludedChannel);
#if ASTC_ENABLE_2P
    bool smallBlock = (BLOCK_X * BLOCK_Y) < 32u;
#endif

    // Pass 1: per-channel weighted mean & bounds (skipped when Step 1 already computed full-block stats)
    float4 meanP = preMeanP;
    float4 minC = preMinC;
    float4 maxC = preMaxC;

    if (!hasPreStats)
    {
        float4 sumP = 0.0;
        float4 sumW = 0.0;
        minC = float4(1e9, 1e9, 1e9, 1e9);
        maxC = float4(-1e9, -1e9, -1e9, -1e9);

        [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
        {
            [loop] for (uint x = 0u; x < BLOCK_X; ++x)
            {
#if ASTC_ENABLE_2P
                if (partFilter < 2u && AstcSelectPartition2(partSeed, x, y, smallBlock) != partFilter)
                    continue;
#endif

                float imp;
                float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                float4 chImp = AstcGetChannelImp(effMode, imp);
                sumP += p * chImp;
                sumW += chImp;
                minC = min(minC, p);
                maxC = max(maxC, p);
            }
        }

        if (sumW.a <= 1e-6)
        {
            outE0 = 0.0;
            outE1 = 0.0;
            return;
        }

        meanP = sumP / max(sumW, 1e-6);
    }

#if !defined(ASTC_HDR_VARIANT)
    // Special fast exact path for 1D channels (Normal plane0 = L only)
    if (effMode == ASTC_EFF_LDR_NORMAL && excludedChannel == 3u)
    {
        outE0 = float4(minC.x, 0.0, 0.0, minC.w);
        outE1 = float4(maxC.x, 0.0, 0.0, maxC.w);
        return;
    }
#endif

    // Pass 2: MaxAccum principal axis (ARM astcenc style)
    float4 acc0 = 0.0, acc1 = 0.0, acc2 = 0.0, acc3 = 0.0;
    [loop] for (uint y2 = 0u; y2 < BLOCK_Y; ++y2)
    {
        [loop] for (uint x2 = 0u; x2 < BLOCK_X; ++x2)
        {
#if ASTC_ENABLE_2P
            if (partFilter < 2u && AstcSelectPartition2(partSeed, x2, y2, smallBlock) != partFilter)
                continue;
#endif

            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            float4 d = (p - meanP) * mask * chImp;
            acc0 += (d.x >= 0.0) ? d : -d;
            acc1 += (d.y >= 0.0) ? d : -d;
            acc2 += (d.z >= 0.0) ? d : -d;
            acc3 += (d.w >= 0.0) ? d : -d;
        }
    }

    float l0 = dot(acc0, acc0);
    float l1 = dot(acc1, acc1);
    float l2 = dot(acc2, acc2);
    float l3 = dot(acc3, acc3);

    float4 axis = acc0;
    float bestL = l0;
    if (l1 > bestL) { bestL = l1; axis = acc1; }
    if (l2 > bestL) { bestL = l2; axis = acc2; }
    if (l3 > bestL) { bestL = l3; axis = acc3; }

    if (bestL <= 1e-8)
    {
        outE0 = AstcClampWorkingColor(minC, effMode);
        outE1 = AstcClampWorkingColor(maxC, effMode);
        return;
    }

    axis *= rsqrt(bestL);
    float4 maskedAxis = axis * mask;
    float meanProj = dot(meanP, maskedAxis);

    // Pass 3: Project onto principal axis for initial [minT, maxT] endpoints
    float minT = 1e9;
    float maxT = -1e9;
    [loop] for (uint y3 = 0u; y3 < BLOCK_Y; ++y3)
    {
        [loop] for (uint x3 = 0u; x3 < BLOCK_X; ++x3)
        {
#if ASTC_ENABLE_2P
            if (partFilter < 2u && AstcSelectPartition2(partSeed, x3, y3, smallBlock) != partFilter)
                continue;
#endif

            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            float t = dot(p, maskedAxis) - meanProj;
            minT = min(minT, t);
            maxT = max(maxT, t);
        }
    }

    float4 e0 = AstcClampWorkingColor(meanP + axis * minT, effMode);
    float4 e1 = AstcClampWorkingColor(meanP + axis * maxT, effMode);

#if !defined(ASTC_FAST_ONLY)
    // Optional least-squares endpoint refinement with separate RGB (imp) and Alpha (1.0) normal equations
#if defined(ASTC_NO_2P)
    if (refineIters > 0u)
#else
    [loop] for (uint iter = 0u; iter < refineIters; ++iter)
#endif
    {
        float4 dir = (e1 - e0) * mask;
        float dirLenSq = dot(dir, dir);
        if (dirLenSq > 1e-6)
        {
            bool useAlphaW = (effMode == ASTC_EFF_LDR_RGBA && _AstcUseAlphaWeight != 0u);
            float4 scaledDir = dir / max(dirLenSq, 1e-6);
            float projBias = -dot(e0, scaledDir);

            float a00_rgb = 0.0, a01_rgb = 0.0, a11_rgb = 0.0;
            float a00_a   = 0.0, a01_a   = 0.0, a11_a   = 0.0;
            float4 b0 = 0.0, b1 = 0.0;

            [loop] for (uint yr = 0u; yr < BLOCK_Y; ++yr)
            {
                [loop] for (uint xr = 0u; xr < BLOCK_X; ++xr)
                {
#if ASTC_ENABLE_2P
                    if (partFilter < 2u && AstcSelectPartition2(partSeed, xr, yr, smallBlock) != partFilter)
                        continue;
#endif

                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, xr, yr, effMode, imp);
                    float4 chImp = AstcGetChannelImp(effMode, imp);
                    float w;
                    if (useAlphaW)
                    {
                        float4 wDir = dir * chImp;
                        float denom = dot(wDir, dir);
                        w = (denom > 1e-6) ? saturate(dot((p - e0) * mask, wDir) / max(denom, 1e-6)) : 0.0;
                    }
                    else
                    {
                        w = saturate(dot(p, scaledDir) + projBias);
                    }
                    float omw = 1.0 - w;

                    float wRgb = chImp.x;
                    a00_rgb += wRgb * omw * omw;
                    a01_rgb += wRgb * w * omw;
                    a11_rgb += wRgb * w * w;

                    a00_a += omw * omw;
                    a01_a += w * omw;
                    a11_a += w * w;

                    b0 += p * (chImp * omw);
                    b1 += p * (chImp * w);
                }
            }

            float detRgb = a00_rgb * a11_rgb - a01_rgb * a01_rgb;
            if (detRgb > 1e-4)
            {
                float invDetRgb = 1.0 / detRgb;
                float3 newE0Rgb = (a11_rgb * b0.rgb - a01_rgb * b1.rgb) * invDetRgb;
                float3 newE1Rgb = (a00_rgb * b1.rgb - a01_rgb * b0.rgb) * invDetRgb;
                e0.rgb = lerp(e0.rgb, AstcClampWorkingColor(float4(newE0Rgb, 0.0), effMode).rgb, mask.rgb);
                e1.rgb = lerp(e1.rgb, AstcClampWorkingColor(float4(newE1Rgb, 0.0), effMode).rgb, mask.rgb);
            }

            float detA = a00_a * a11_a - a01_a * a01_a;
            if (mask.a > 0.0 && detA > 1e-4)
            {
                float invDetA = 1.0 / detA;
                float newE0A = (a11_a * b0.a - a01_a * b1.a) * invDetA;
                float newE1A = (a00_a * b1.a - a01_a * b0.a) * invDetA;
                e0.a = AstcClampWorkingColor(float4(0.0, 0.0, 0.0, newE0A), effMode).a;
                e1.a = AstcClampWorkingColor(float4(0.0, 0.0, 0.0, newE1A), effMode).a;
            }
        }
    }
#endif

    if (excludedChannel < 4u)
    {
        e0 = AstcSetChannel(e0, excludedChannel, AstcGetChannel(minC, excludedChannel));
        e1 = AstcSetChannel(e1, excludedChannel, AstcGetChannel(maxC, excludedChannel));
    }

    AstcCanonicalizeEndpoints(effMode, e0, e1);
    outE0 = e0;
    outE1 = e1;
}

// Projects block pixels onto (e0, e1) and decimates onto g_AstcGrid0 (gridW x gridH) using register-only Gather.
void AstcComputeWeightGrid1P(
    uint baseX, uint baseY,
    uint effMode,
    uint excludedChannel,
    float4 e0, float4 e1,
    uint gridW, uint gridH)
{
    bool exactGrid = (gridW == BLOCK_X && gridH == BLOCK_Y);
    float4 mask = AstcChannelMaskEx(effMode, excludedChannel);
    float4 dir = (e1 - e0) * mask;
    float dirLenSq = dot(dir, dir);
    float invDirLenSq = (dirLenSq > 1e-6) ? (1.0 / dirLenSq) : 0.0;
    float4 scaledDir = dir * invDirLenSq;
    float projBias = -dot(e0, scaledDir);

#if defined(ASTC_HDR_VARIANT)
    bool useAlphaW = false;
    bool alphaWeightsRgbOnly = false;
#else
    bool useAlphaW = (effMode == ASTC_EFF_LDR_RGBA && _AstcUseAlphaWeight != 0u);
    bool alphaWeightsRgbOnly = (mask.a == 0.0 && useAlphaW);
#endif

    if (exactGrid)
    {
        [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
        {
            uint rowOff = y * gridW;
            [loop] for (uint x = 0u; x < BLOCK_X; ++x)
            {
                float imp;
                float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                float t;
                if (useAlphaW)
                {
                    float4 chImp = AstcGetChannelImp(effMode, imp);
                    float4 wDir = dir * chImp;
                    float denom = dot(wDir, dir);
                    t = (denom > 1e-6) ? saturate(dot((p - e0) * mask, wDir) / denom) : 0.0;
                }
                else
                {
                    t = saturate(dot(p, scaledDir) + projBias);
                }
                g_AstcGrid[rowOff + x].x = asuint(t);
            }
        }
        return;
    }

    // Gather the decoder's integer taps without storing scatter accumulators.
    uint scaleX = AstcInfillScale(BLOCK_X, gridW);
    uint scaleY = AstcInfillScale(BLOCK_Y, gridH);

    [loop] for (uint gy = 0u; gy < gridH; ++gy)
    {
        uint2 ys = AstcGatherSpan(gy, scaleY, BLOCK_Y);
        uint gRow = gy * gridW;

        [loop] for (uint gx = 0u; gx < gridW; ++gx)
        {
            uint2 xs = AstcGatherSpan(gx, scaleX, BLOCK_X);

            float num = 0.0;
            float den = 0.0;
            [loop] for (uint y = ys.x; y <= ys.y; ++y)
            {
                uint gt = AstcInfillCoord(y, scaleY);
                [loop] for (uint x = xs.x; x <= xs.y; ++x)
                {
                    uint gs = AstcInfillCoord(x, scaleX);
                    float tap = (float)AstcGatherTap(gs, gt, gx, gy);
                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                    float t;
                    if (useAlphaW)
                    {
                        float4 chImp = AstcGetChannelImp(effMode, imp);
                        float4 wDir = dir * chImp;
                        float denom = dot(wDir, dir);
                        t = (denom > 1e-6) ? saturate(dot((p - e0) * mask, wDir) / denom) : 0.0;
                    }
                    else
                    {
                        t = saturate(dot(p, scaledDir) + projBias);
                    }
                    float fw = tap * (alphaWeightsRgbOnly ? imp : 1.0);
                    num += fw * t;
                    den += fw;
                }
            }
            g_AstcGrid[gRow + gx].x = asuint((den > 1e-6) ? saturate(num / den) : 0.0);
        }
    }
}

// Projects a single channel (plane 1, CCS in 0..3) onto [c0, c1] and decimates onto g_AstcGrid1 (gridW x gridH).
void AstcComputePlane1WeightGrid(
    uint baseX, uint baseY,
    uint effMode,
    uint plane1Channel,
    float c0, float c1,
    uint gridW, uint gridH)
{
    float delta = c1 - c0;
    float invDelta = (abs(delta) > 1e-6) ? (1.0 / delta) : 0.0;
    bool exactGrid = (gridW == BLOCK_X && gridH == BLOCK_Y);
#if defined(ASTC_HDR_VARIANT)
    bool weightByAlpha = false;
#else
    bool weightByAlpha = (plane1Channel < 3u && effMode == ASTC_EFF_LDR_RGBA && _AstcUseAlphaWeight != 0u);
#endif

    if (exactGrid)
    {
        [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
        {
            uint rowOff = y * gridW;
            [loop] for (uint x = 0u; x < BLOCK_X; ++x)
            {
                float imp;
                float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                float pv = AstcGetChannel(p, plane1Channel);
                g_AstcGrid[rowOff + x].y = asuint(saturate((pv - c0) * invDelta));
            }
        }
        return;
    }

    uint scaleX = AstcInfillScale(BLOCK_X, gridW);
    uint scaleY = AstcInfillScale(BLOCK_Y, gridH);

    [loop] for (uint gy = 0u; gy < gridH; ++gy)
    {
        uint2 ys = AstcGatherSpan(gy, scaleY, BLOCK_Y);
        uint gRow = gy * gridW;

        [loop] for (uint gx = 0u; gx < gridW; ++gx)
        {
            uint2 xs = AstcGatherSpan(gx, scaleX, BLOCK_X);

            float num = 0.0;
            float den = 0.0;
            [loop] for (uint y = ys.x; y <= ys.y; ++y)
            {
                uint gt = AstcInfillCoord(y, scaleY);
                [loop] for (uint x = xs.x; x <= xs.y; ++x)
                {
                    uint gs = AstcInfillCoord(x, scaleX);
                    float tap = (float)AstcGatherTap(gs, gt, gx, gy);
                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                    float pv = AstcGetChannel(p, plane1Channel);
                    float t = saturate((pv - c0) * invDelta);
                    float fw = tap * (weightByAlpha ? imp : 1.0);
                    num += fw * t;
                    den += fw;
                }
            }
            g_AstcGrid[gRow + gx].y = asuint((den > 1e-6) ? saturate(num / den) : 0.0);
        }
    }
}

#if !defined(ASTC_FAST_ONLY)

#if ASTC_ENABLE_2P
// Projects 2-partition block pixels onto partition 0/1 endpoints and decimates onto g_AstcGrid0 (gridW x gridH).
void AstcComputeWeightGrid2P(
    uint baseX, uint baseY,
    uint effMode,
    uint partSeed,
    float4 e0_p0, float4 e1_p0,
    float4 e0_p1, float4 e1_p1,
    uint gridW, uint gridH)
{
    float4 mask = AstcChannelMaskEx(effMode, 4u);
    float4 dir0 = (e1_p0 - e0_p0) * mask;
    float4 dir1 = (e1_p1 - e0_p1) * mask;
    float lenSq0 = dot(dir0, dir0);
    float lenSq1 = dot(dir1, dir1);
    float4 scaledDir0 = dir0 * ((lenSq0 > 1e-6) ? (1.0 / max(lenSq0, 1e-6)) : 0.0);
    float4 scaledDir1 = dir1 * ((lenSq1 > 1e-6) ? (1.0 / max(lenSq1, 1e-6)) : 0.0);
    float projBias0 = -dot(e0_p0, scaledDir0);
    float projBias1 = -dot(e0_p1, scaledDir1);

#if defined(ASTC_HDR_VARIANT)
    bool useAlphaW = false;
#else
    bool useAlphaW = (effMode == ASTC_EFF_LDR_RGBA && _AstcUseAlphaWeight != 0u);
#endif

    bool exactGrid = (gridW == BLOCK_X && gridH == BLOCK_Y);
    bool smallBlock = (BLOCK_X * BLOCK_Y) < 32u;
    AstcPart2Params p2 = AstcPreparePartition2(partSeed, smallBlock);

    if (exactGrid)
    {
        [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
        {
            uint rowOff = y * gridW;
            [loop] for (uint x = 0u; x < BLOCK_X; ++x)
            {
                float imp;
                float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                uint part = AstcEvalPartition2(p2, x, y);
                float t;
                if (useAlphaW)
                {
                    float4 chImp = AstcGetChannelImp(effMode, imp);
                    if (part == 0u)
                    {
                        float4 wDir0 = dir0 * chImp;
                        float denom0 = dot(wDir0, dir0);
                        t = (denom0 > 1e-6) ? saturate(dot((p - e0_p0) * mask, wDir0) / max(denom0, 1e-6)) : 0.0;
                    }
                    else
                    {
                        float4 wDir1 = dir1 * chImp;
                        float denom1 = dot(wDir1, dir1);
                        t = (denom1 > 1e-6) ? saturate(dot((p - e0_p1) * mask, wDir1) / max(denom1, 1e-6)) : 0.0;
                    }
                }
                else
                {
                    t = (part == 0u)
                        ? saturate(dot(p, scaledDir0) + projBias0)
                        : saturate(dot(p, scaledDir1) + projBias1);
                }
                g_AstcGrid[rowOff + x].x = asuint(t);
            }
        }
        return;
    }

    uint scaleX = AstcInfillScale(BLOCK_X, gridW);
    uint scaleY = AstcInfillScale(BLOCK_Y, gridH);

    [loop] for (uint gy = 0u; gy < gridH; ++gy)
    {
        uint2 ys = AstcGatherSpan(gy, scaleY, BLOCK_Y);
        uint gRow = gy * gridW;

        [loop] for (uint gx = 0u; gx < gridW; ++gx)
        {
            uint2 xs = AstcGatherSpan(gx, scaleX, BLOCK_X);

            float num = 0.0;
            float den = 0.0;
            [loop] for (uint y = ys.x; y <= ys.y; ++y)
            {
                uint gt = AstcInfillCoord(y, scaleY);
                [loop] for (uint x = xs.x; x <= xs.y; ++x)
                {
                    uint gs = AstcInfillCoord(x, scaleX);
                    float tap = (float)AstcGatherTap(gs, gt, gx, gy);
                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                    uint part = AstcEvalPartition2(p2, x, y);
                    float t;
                    if (useAlphaW)
                    {
                        float4 chImp = AstcGetChannelImp(effMode, imp);
                        if (part == 0u)
                        {
                            float4 wDir0 = dir0 * chImp;
                            float denom0 = dot(wDir0, dir0);
                            t = (denom0 > 1e-6) ? saturate(dot((p - e0_p0) * mask, wDir0) / max(denom0, 1e-6)) : 0.0;
                        }
                        else
                        {
                            float4 wDir1 = dir1 * chImp;
                            float denom1 = dot(wDir1, dir1);
                            t = (denom1 > 1e-6) ? saturate(dot((p - e0_p1) * mask, wDir1) / max(denom1, 1e-6)) : 0.0;
                        }
                    }
                    else
                    {
                        t = (part == 0u)
                            ? saturate(dot(p, scaledDir0) + projBias0)
                            : saturate(dot(p, scaledDir1) + projBias1);
                    }
                    num += tap * t;
                    den += tap;
                }
            }
            g_AstcGrid[gRow + gx].x = asuint((den > 1e-6) ? saturate(num / den) : 0.0);
        }
    }
}
#endif // ASTC_ENABLE_2P

// Unified exact hardware-reconstructed candidate error evaluator for 1P (stage=0), Dual-Plane (stage=1), and 2P (stage=2).
// When skipWeightQuant is true, reuses the already-quantized g_AstcGridUq weights (for endpoint refit evaluation).
float AstcEvalCandidateError(
    uint baseX, uint baseY,
    uint effMode,
    uint stage,
    uint ccs,
    bool skipWeightQuant,
#if ASTC_ENABLE_2P
    AstcPart2Params p2,
#endif
    float4 e0_p0, float4 e1_p0,
#if ASTC_ENABLE_2P
    float4 e0_p1, float4 e1_p1,
#endif
    uint gridW, uint gridH,
    uint wQuant, uint epQuant,
    float bestError,
    out float4 outChanErr,
    out float4 outUq0_p0, out float4 outUq1_p0
#if ASTC_ENABLE_2P
    , out float4 outUq0_p1, out float4 outUq1_p1
#endif
)
{
    bool isDual = (stage == 1u);
    float4 uq0_p0 = 0.0, uq1_p0 = 0.0;
    bool swap0 = false;
#if ASTC_ENABLE_2P
    bool isTwoP = (stage == 2u);
    uint epPerPart = AstcGetEpCountForEffMode(effMode);
    uint partCnt = isTwoP ? 2u : 1u;
    float4 uq0_p1 = 0.0, uq1_p1 = 0.0;
    bool swap1 = false;
    [loop] for (uint pi = 0u; pi < partCnt; ++pi)
    {
        float4 te0 = (pi == 0u) ? e0_p0 : e0_p1;
        float4 te1 = (pi == 0u) ? e1_p0 : e1_p1;
        float4 uq0, uq1;
        bool sw;
        AstcQuantizeEndpoints(te0, te1, effMode, epQuant, pi * epPerPart, uq0, uq1, sw);
        if (pi == 0u) { uq0_p0 = uq0; uq1_p0 = uq1; swap0 = sw; }
        else          { uq0_p1 = uq0; uq1_p1 = uq1; swap1 = sw; }
    }
    outUq0_p1 = uq0_p1;
    outUq1_p1 = uq1_p1;
#else
    AstcQuantizeEndpoints(e0_p0, e1_p0, effMode, epQuant, 0u, uq0_p0, uq1_p0, swap0);
#endif
    outUq0_p0 = uq0_p0;
    outUq1_p0 = uq1_p0;

    if (!skipWeightQuant)
    {
        uint gridCount = gridW * gridH;
        uint planes = isDual ? 2u : 1u;
        [loop] for (uint k = 0u; k < gridCount; ++k)
        {
            uint packedUq = 0u;
            [loop] for (uint pl = 0u; pl < planes; ++pl)
            {
                float wf = asfloat((pl == 0u) ? g_AstcGrid[k].x : g_AstcGrid[k].y);
                uint uqP;
                AstcQuantizeWeight(wf, wQuant, uqP);
                packedUq |= (uqP << (pl * 8u));
            }
            g_AstcGrid[k].z = packedUq;
        }
    }

    float4 mask = AstcChannelMaskEx(effMode, 4u);
    float totalErr = 0.0;
    outChanErr = 0.0;
    bool applySwap0 = !skipWeightQuant && swap0;

    [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
    {
        [loop] for (uint x = 0u; x < BLOCK_X; ++x)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
            uint w0, w1;
            ASTC_EVAL_INFILL_PAIR(g_AstcGrid, isDual, x, y, BLOCK_X, BLOCK_Y, gridW, gridH, w0, w1);

            float4 recon;
#if ASTC_ENABLE_2P
            if (isTwoP)
            {
                uint part = AstcEvalPartition2(p2, x, y);
                uint effW0 = ((part == 0u) ? applySwap0 : swap1) ? (64u - w0) : w0;
                recon = (part == 0u)
                    ? lerp(uq0_p0, uq1_p0, (float)effW0 * (1.0 / 64.0))
                    : lerp(uq0_p1, uq1_p1, (float)effW0 * (1.0 / 64.0));
            }
            else
#endif
            {
                uint effW0 = applySwap0 ? (64u - w0) : w0;
                recon = lerp(uq0_p0, uq1_p0, (float)effW0 * (1.0 / 64.0));
                if (isDual)
                {
                    uint effW1 = applySwap0 ? (64u - w1) : w1;
                    float p1Val = lerp(AstcGetChannel(uq0_p0, ccs), AstcGetChannel(uq1_p0, ccs), (float)effW1 * (1.0 / 64.0));
                    recon = AstcSetChannel(recon, ccs, p1Val);
                }
            }

            if (isDual && effMode == ASTC_EFF_LDR_NORMAL)
            {
                float2 nOrig = float2(p.w, p.x) * (2.0 / 255.0) - 1.0;
                float zOrig = sqrt(saturate(1.0 - dot(nOrig, nOrig)));
                float2 nRec = float2(recon.a, recon.r) * (2.0 / 255.0) - 1.0;
                float zRec = sqrt(saturate(1.0 - dot(nRec, nRec)));
                totalErr += max(0.0, 1.0 - (dot(nOrig, nRec) + zOrig * zRec));
            }
            else
            {
                float4 diff = (p - recon) * mask;
                float4 chImp = AstcGetChannelImp(effMode, imp);
                float4 sq = diff * diff * chImp;
                if (!skipWeightQuant && stage == 0u) outChanErr += sq;
                totalErr += sq.r + sq.g + sq.b + sq.a;
            }
        }
        if (totalErr >= bestError)
            break;
    }
    return totalErr;
}

#if ASTC_ENABLE_2P
// Fits both 2-partition subsets simultaneously in 3 shared passes (mean + covariance + projection) instead of 8 separate passes.
void AstcFitBothPartitions2P(
    uint baseX, uint baseY,
    uint effMode,
    AstcPart2Params p2,
    out float4 outE0_p0, out float4 outE1_p0,
    out float4 outE0_p1, out float4 outE1_p1)
{
    float4 mask = AstcChannelMaskEx(effMode, 4u);
    float4 sum0 = 0.0, sum1 = 0.0;
    float4 wSum0 = 0.0, wSum1 = 0.0;

    // Pass 1: means for both partitions
    [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
    {
        [loop] for (uint x = 0u; x < BLOCK_X; ++x)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            if (AstcEvalPartition2(p2, x, y) == 0u)
            {
                sum0 += p * chImp;
                wSum0 += chImp;
            }
            else
            {
                sum1 += p * chImp;
                wSum1 += chImp;
            }
        }
    }

    float4 mean0 = sum0 / max(wSum0, 1e-6);
    float4 mean1 = sum1 / max(wSum1, 1e-6);

    // Pass 2: covariance + principal axis via power iteration seed for both partitions
    float4 cov0R = 0.0, cov0G = 0.0, cov0B = 0.0, cov0A = 0.0;
    float4 cov1R = 0.0, cov1G = 0.0, cov1B = 0.0, cov1A = 0.0;
    [loop] for (uint y2 = 0u; y2 < BLOCK_Y; ++y2)
    {
        [loop] for (uint x2 = 0u; x2 < BLOCK_X; ++x2)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            if (AstcEvalPartition2(p2, x2, y2) == 0u)
            {
                float4 d = (p - mean0) * mask;
                float4 dw = d * chImp;
                cov0R += dw.r * d; cov0G += dw.g * d; cov0B += dw.b * d; cov0A += dw.a * d;
            }
            else
            {
                float4 d = (p - mean1) * mask;
                float4 dw = d * chImp;
                cov1R += dw.r * d; cov1G += dw.g * d; cov1B += dw.b * d; cov1A += dw.a * d;
            }
        }
    }

    float4 axis0 = float4(cov0R.r, cov0G.g, cov0B.b, cov0A.a);
    float4 axis1 = float4(cov1R.r, cov1G.g, cov1B.b, cov1A.a);
    [loop] for (uint it = 0u; it < 3u; ++it)
    {
        float4 n0 = float4(dot(cov0R, axis0), dot(cov0G, axis0), dot(cov0B, axis0), dot(cov0A, axis0)) * mask;
        float l0 = length(n0);
        if (l0 > 1e-6) axis0 = n0 / l0;

        float4 n1 = float4(dot(cov1R, axis1), dot(cov1G, axis1), dot(cov1B, axis1), dot(cov1A, axis1)) * mask;
        float l1 = length(n1);
        if (l1 > 1e-6) axis1 = n1 / l1;
    }
    if (length(axis0) <= 1e-6) axis0 = mask;
    if (length(axis1) <= 1e-6) axis1 = mask;
    axis0 = normalize(axis0);
    axis1 = normalize(axis1);

    // Pass 3: min/max projection along each partition's principal axis
    float minT0 = 1e30, maxT0 = -1e30;
    float minT1 = 1e30, maxT1 = -1e30;
    [loop] for (uint y3 = 0u; y3 < BLOCK_Y; ++y3)
    {
        [loop] for (uint x3 = 0u; x3 < BLOCK_X; ++x3)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            if (AstcEvalPartition2(p2, x3, y3) == 0u)
            {
                float t = dot((p - mean0) * mask, axis0);
                minT0 = min(minT0, t);
                maxT0 = max(maxT0, t);
            }
            else
            {
                float t = dot((p - mean1) * mask, axis1);
                minT1 = min(minT1, t);
                maxT1 = max(maxT1, t);
            }
        }
    }

    if (minT0 > maxT0) { minT0 = 0.0; maxT0 = 0.0; }
    if (minT1 > maxT1) { minT1 = 0.0; maxT1 = 0.0; }

    outE0_p0 = AstcClampWorkingColor(mean0 + axis0 * minT0, effMode);
    outE1_p0 = AstcClampWorkingColor(mean0 + axis0 * maxT0, effMode);
    outE0_p1 = AstcClampWorkingColor(mean1 + axis1 * minT1, effMode);
    outE1_p1 = AstcClampWorkingColor(mean1 + axis1 * maxT1, effMode);
    AstcCanonicalizeEndpoints(effMode, outE0_p0, outE1_p0);
    AstcCanonicalizeEndpoints(effMode, outE0_p1, outE1_p1);
}
#endif // ASTC_ENABLE_2P

// Solves the post-quantization least-squares endpoint refit for 1P single-plane and Dual-Plane blocks.
// Returns true if endpoints changed; caller evaluates refit error through the shared AstcEvalCandidateError site.
bool AstcSolveRefitEndpoints(
    uint baseX, uint baseY,
    uint effMode,
    bool isDualPlane,
    uint ccs,
    uint gridW, uint gridH,
    float4 curUqE0, float4 curUqE1,
    out float origErr,
    out float4 refitE0, out float4 refitE1)
{
    float4 mask = AstcChannelMaskEx(effMode, 4u);
    origErr = 0.0;

    float a00_p0 = 0.0, a01_p0 = 0.0, a11_p0 = 0.0;
    float a00_p0a = 0.0, a01_p0a = 0.0, a11_p0a = 0.0;
    float a00_p1 = 0.0, a01_p1 = 0.0, a11_p1 = 0.0;
    float4 b0_p0 = 0.0, b1_p0 = 0.0;
    float b0_p1 = 0.0, b1_p1 = 0.0;

    [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
    {
        [loop] for (uint x = 0u; x < BLOCK_X; ++x)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            uint w0_64, w1_64;
            ASTC_EVAL_INFILL_PAIR(g_AstcGrid, isDualPlane, x, y, BLOCK_X, BLOCK_Y, gridW, gridH, w0_64, w1_64);
            float w0 = (float)w0_64 * (1.0 / 64.0);
            float omw0 = 1.0 - w0;

            float4 recon = lerp(curUqE0, curUqE1, w0);
            float w1 = (float)w1_64 * (1.0 / 64.0);
            if (isDualPlane)
            {
                recon = AstcSetChannel(recon, ccs, lerp(AstcGetChannel(curUqE0, ccs), AstcGetChannel(curUqE1, ccs), w1));
            }

            if (isDualPlane && effMode == ASTC_EFF_LDR_NORMAL)
            {
                float2 nOrig = float2(p.w, p.x) * (2.0 / 255.0) - 1.0;
                float zOrig = sqrt(saturate(1.0 - dot(nOrig, nOrig)));
                float2 nRec = float2(recon.a, recon.r) * (2.0 / 255.0) - 1.0;
                float zRec = sqrt(saturate(1.0 - dot(nRec, nRec)));
                origErr += max(0.0, 1.0 - (dot(nOrig, nRec) + zOrig * zRec));
            }
            else
            {
                float4 diff = (p - recon) * mask;
                origErr += dot(diff * diff, chImp);
            }

            float wRgb = chImp.x;
            a00_p0 += wRgb * omw0 * omw0;
            a01_p0 += wRgb * w0 * omw0;
            a11_p0 += wRgb * w0 * w0;

            a00_p0a += omw0 * omw0;
            a01_p0a += w0 * omw0;
            a11_p0a += w0 * w0;

            b0_p0 += p * (chImp * omw0);
            b1_p0 += p * (chImp * w0);

            if (isDualPlane)
            {
                float omw1 = 1.0 - w1;
                float p1Imp = AstcGetChannel(chImp, ccs);
                float p1Val = AstcGetChannel(p, ccs);
                a00_p1 += p1Imp * omw1 * omw1;
                a01_p1 += p1Imp * w1 * omw1;
                a11_p1 += p1Imp * w1 * w1;
                b0_p1 += p1Val * (p1Imp * omw1);
                b1_p1 += p1Val * (p1Imp * w1);
            }
        }
    }

    refitE0 = curUqE0;
    refitE1 = curUqE1;
    bool changed = false;

    float detP0 = a00_p0 * a11_p0 - a01_p0 * a01_p0;
    if (detP0 > 1e-4)
    {
        float invDet = 1.0 / detP0;
        refitE0.rgb = AstcClampWorkingColor(float4((a11_p0 * b0_p0.rgb - a01_p0 * b1_p0.rgb) * invDet, 0.0), effMode).rgb;
        refitE1.rgb = AstcClampWorkingColor(float4((a00_p0 * b1_p0.rgb - a01_p0 * b0_p0.rgb) * invDet, 0.0), effMode).rgb;
        changed = true;
    }

    float detP0A = a00_p0a * a11_p0a - a01_p0a * a01_p0a;
    if ((!isDualPlane || ccs != 3u) && mask.a > 0.0 && detP0A > 1e-4)
    {
        float invDetA = 1.0 / detP0A;
        refitE0.a = AstcClampWorkingColor(float4(0.0, 0.0, 0.0, (a11_p0a * b0_p0.a - a01_p0a * b1_p0.a) * invDetA), effMode).a;
        refitE1.a = AstcClampWorkingColor(float4(0.0, 0.0, 0.0, (a00_p0a * b1_p0.a - a01_p0a * b0_p0.a) * invDetA), effMode).a;
        changed = true;
    }

    float detP1 = a00_p1 * a11_p1 - a01_p1 * a01_p1;
    if (isDualPlane && detP1 > 1e-4)
    {
        float invDet1 = 1.0 / detP1;
        float maxVal = (effMode >= ASTC_EFF_HDR_RGB) ? 65535.0 : 255.0;
        float n0 = clamp((a11_p1 * b0_p1 - a01_p1 * b1_p1) * invDet1, 0.0, maxVal);
        float n1 = clamp((a00_p1 * b1_p1 - a01_p1 * b0_p1) * invDet1, 0.0, maxVal);
        refitE0 = AstcSetChannel(refitE0, ccs, n0);
        refitE1 = AstcSetChannel(refitE1, ccs, n1);
        changed = true;
    }

    return changed;
}

#endif // !ASTC_FAST_ONLY

#if defined(ASTC_FAST_ONLY)
// Assembles the final winning AstcCandidate into a 128-bit physical ASTC block (Fast path).
uint4 AstcAssembleBlock(uint baseX, uint baseY, uint effMode, AstcCandidate c)
{
    uint epPerPart = AstcGetEpCountForEffMode(effMode);
    uint cem = AstcGetCemForEffMode(effMode);

    uint gridCount = c.gridW * c.gridH;
    uint totalWeights = gridCount;

    float4 uqE0 = 0.0, uqE1 = 0.0;
    bool dummySwapped;

    uint4 block = uint4(0u, 0u, 0u, 0u);
    bool weightsPackedDirect = false;

#if (BLOCK_X == 6) && (BLOCK_Y == 6) && defined(ASTC_HDR_VARIANT)
    // Specialized 6x6 HDR Fast 1-plane path: single 36-texel pass projects once, quantizes with
    // Lloyd-Max thresholds for both 6x6 Q3 (epQ 256/96) and 6x6 Q4 (epQ 80/24), solves centered
    // closed-form least-squares endpoints via algebraically reduced accumulators (s1, s2, sumDp, b1),
    // selects the lower-error mode analytically, and invokes AstcQuantizeEndpoints only once.
    if (c.isDualPlane == 0u)
    {
        float4 mask = AstcChannelMaskEx(effMode, 4u);
        float4 dir = (c.e1 - c.e0) * mask;
        float dirLenSq = dot(dir, dir);
        float invDirLenSq = (dirLenSq > 1e-6) ? (1.0 / dirLenSq) : 0.0;
        float4 scaledDir = dir * invDirLenSq;
        float projBias = -dot(c.e0, scaledDir);
        float4 center = 0.5 * (c.e0 + c.e1);
        bool hasAlpha = (effMode != ASTC_EFF_HDR_RGB);

        uint q3Bits0 = 0u, q3Bits1 = 0u, q3Bits2 = 0u;
        uint q4Bits0 = 0u, q4Bits1 = 0u, q4Bits2 = 0u;

        float sumW_rgb = 0.0;
        float4 sumDp = 0.0;
        float s1_3_rgb = 0.0, s2_3_rgb = 0.0;
        float s1_4_rgb = 0.0, s2_4_rgb = 0.0;
        float4 b1_3 = 0.0, b1_4 = 0.0;

        [loop] for (uint wy = 0u; wy < 6u; ++wy)
        {
            [loop] for (uint wx = 0u; wx < 6u; ++wx)
            {
                float imp;
                float4 p = AstcFetchWorkingPixel(baseX, baseY, wx, wy, effMode, imp);
                float t = saturate(dot(p, scaledDir) + projBias);

                float4 wDp = p - center;
                sumDp += wDp;
                sumW_rgb += 1.0;

                uint wIdx = wy * 6u + wx;
                uint shift = (wIdx & 15u) * 2u;

                uint k3 = (t < (1.0 / 3.0)) ? 0u : ((t < (2.0 / 3.0)) ? 1u : 2u);
                if (wIdx < 16u)      q3Bits0 |= (k3 << shift);
                else if (wIdx < 32u) q3Bits1 |= (k3 << shift);
                else                 q3Bits2 |= (k3 << shift);

                float wf3 = (float)k3 * 0.5;
                s1_3_rgb += wf3;
                s2_3_rgb += wf3 * wf3;
                b1_3 += wDp * wf3;

                uint k4 = min((uint)floor(t * 4.0), 3u);
                if (wIdx < 16u)      q4Bits0 |= (k4 << shift);
                else if (wIdx < 32u) q4Bits1 |= (k4 << shift);
                else                 q4Bits2 |= (k4 << shift);

                float wf4 = (k4 == 0u) ? 0.0 : ((k4 == 1u) ? (21.0 / 64.0) : ((k4 == 2u) ? (43.0 / 64.0) : 1.0));
                s1_4_rgb += wf4;
                s2_4_rgb += wf4 * wf4;
                b1_4 += wDp * wf4;
            }
        }

        float4 winE0 = c.e0;
        float4 winE1 = c.e1;
        float bestErr = 1e30;
        bool bestIsQ3 = true;

        [loop] for (uint cPass = 0u; cPass < 2u; ++cPass)
        {
            bool isQ3 = (cPass == 0u);
            float s1r = isQ3 ? s1_3_rgb : s1_4_rgb;
            float s2r = isQ3 ? s2_3_rgb : s2_4_rgb;
            float a11r = s2r;
            float a01r = s1r - s2r;
            float a00r = sumW_rgb - 2.0 * s1r + s2r;
            float epVar = isQ3
                ? (hasAlpha ? ((65535.0 / 95.0) * (65535.0 / 95.0) / 12.0) : (16.0 * 16.0 / 12.0))
                : (hasAlpha ? ((65535.0 / 23.0) * (65535.0 / 23.0) / 12.0) : ((65535.0 / 79.0) * (65535.0 / 79.0) / 12.0));
            float4 b1c = isQ3 ? b1_3 : b1_4;
            float4 b0c = sumDp - b1c;

            float4 r0 = c.e0;
            float4 r1 = c.e1;
            float detR = a00r * a11r - a01r * a01r;
            if (detR > 1e-4)
            {
                float invDetR = 1.0 / detR;
                r0 = AstcClampWorkingColor(center + (a11r * b0c - a01r * b1c) * invDetR, effMode);
                r1 = AstcClampWorkingColor(center + (a00r * b1c - a01r * b0c) * invDetR, effMode);
            }

            float4 de0 = r0 - center;
            float4 de1 = r1 - center;
            float candErr = a00r * dot(de0.rgb, de0.rgb) + a11r * dot(de1.rgb, de1.rgb)
                          + 2.0 * a01r * dot(de0.rgb, de1.rgb)
                          - 2.0 * dot(de0.rgb, b0c.rgb) - 2.0 * dot(de1.rgb, b1c.rgb)
                          + 3.0 * (a00r + a11r) * epVar;
            if (hasAlpha)
            {
                candErr += a00r * (de0.a * de0.a) + a11r * (de1.a * de1.a)
                         + 2.0 * a01r * (de0.a * de1.a)
                         - 2.0 * (de0.a * b0c.a + de1.a * b1c.a)
                         + (a00r + a11r) * epVar;
            }

            if (cPass == 0u || candErr < bestErr)
            {
                bestErr = candErr;
                bestIsQ3 = isQ3;
                winE0 = r0;
                winE1 = r1;
            }
        }

        c.blockMode = bestIsQ3 ? 0x114u : 0x108u;
        c.wQuant = bestIsQ3 ? ASTC_QUANT_3 : ASTC_QUANT_4;
        c.epQuant = bestIsQ3
            ? (hasAlpha ? ASTC_QUANT_96 : ASTC_QUANT_256)
            : (hasAlpha ? ASTC_QUANT_24 : ASTC_QUANT_80);

        bool bestSwapped;
        AstcQuantizeEndpoints(winE0, winE1, effMode, c.epQuant, 0u, uqE0, uqE1, bestSwapped);

        if (bestIsQ3)
        {
            uint wLo = 0u, wHi = 0u;
            uint s0 = q3Bits0, s1 = q3Bits1, s2 = q3Bits2;
            [loop] for (uint g = 0u; g < 7u; ++g)
            {
                uint t0 =  s0        & 3u;
                uint t1 = (s0 >> 2u) & 3u;
                uint t2 = (s0 >> 4u) & 3u;
                uint t3 = (s0 >> 6u) & 3u;
                uint t4 = (s0 >> 8u) & 3u;
                if (bestSwapped)
                {
                    t0 = 2u - t0; t1 = 2u - t1; t2 = 2u - t2; t3 = 2u - t3; t4 = 2u - t4;
                }
                uint packed5 = AstcPack5Trits(t0, t1, t2, t3, t4);
                if (g < 4u) wLo |= (packed5 << (g * 8u));
                else        wHi |= (packed5 << ((g - 4u) * 8u));
                s0 = (s0 >> 10u) | (s1 << 22u);
                s1 = (s1 >> 10u) | (s2 << 22u);
                s2 =  s2 >> 10u;
            }
            uint t35 = s0 & 3u;
            if (bestSwapped) t35 = 2u - t35;
            wHi |= (t35 << 24u);
            block = uint4(0u, 0u, AstcReverseBits32(wHi), AstcReverseBits32(wLo));
        }
        else
        {
            if (bestSwapped)
            {
                q4Bits0 ^= 0xFFFFFFFFu;
                q4Bits1 ^= 0xFFFFFFFFu;
                q4Bits2 ^= 0x000000FFu;
            }
            block = uint4(0u, AstcReverseBits32(q4Bits2), AstcReverseBits32(q4Bits1), AstcReverseBits32(q4Bits0));
        }
        weightsPackedDirect = true;
    }
#elif (BLOCK_X == 6) && (BLOCK_Y == 6)
    // LDR 6x6 Fast only enters AstcAssembleBlock for Dual-Plane Normal maps (CEM 4, ASTC_QUANT_256);
    // 1-plane LDR RGB/RGBA uses AstcEncodeFast6x6Ldr directly.
    {
        uint4 q0 = (uint4)clamp(floor(c.e0 + 0.5), 0.0, 255.0);
        uint4 q1 = (uint4)clamp(floor(c.e1 + 0.5), 0.0, 255.0);
        ASTC_EP_CUR(0u) = q0.x; ASTC_EP_CUR(1u) = q1.x;
        ASTC_EP_CUR(2u) = q0.w; ASTC_EP_CUR(3u) = q1.w;
        uqE0 = float4((float)q0.x, 0.0, 0.0, (float)q0.w);
        uqE1 = float4((float)q1.x, 0.0, 0.0, (float)q1.w);
        dummySwapped = false;
    }
#else
    AstcQuantizeEndpoints(c.e0, c.e1, effMode, c.epQuant, 0u, uqE0, uqE1, dummySwapped);

    // Fast direct MSB-descending weight packing for 1-plane exact-grid power-of-2 weight modes:
    // eliminates g_AstcGrid0, g_AstcBiseVals, AstcEncodeBise (weights), and AstcReverse128.
    if (c.isDualPlane == 0u && c.gridW == BLOCK_X && c.gridH == BLOCK_Y)
    {
        uint wRange, wBits, wTrits, wQuints;
        AstcGetQuantParams(c.wQuant, wRange, wBits, wTrits, wQuints);
        if (wTrits == 0u && wQuints == 0u && wBits >= 1u && wBits <= 4u)
        {
            float4 mask = AstcChannelMaskEx(effMode, 4u);
            float4 dir = (uqE1 - uqE0) * mask;
            float dirLenSq = dot(dir, dir);
            float invDirLenSq = (dirLenSq > 1e-6) ? (1.0 / dirLenSq) : 0.0;
            float4 scaledDir = dir * invDirLenSq;
            float projBias = -dot(uqE0, scaledDir);
#if defined(ASTC_HDR_VARIANT)
            bool useAlphaW = false;
#else
            bool useAlphaW = (effMode == ASTC_EFF_LDR_RGBA && _AstcUseAlphaWeight != 0u);
#endif

            [loop] for (uint wy = 0u; wy < BLOCK_Y; ++wy)
            {
                [loop] for (uint wx = 0u; wx < BLOCK_X; ++wx)
                {
                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, wx, wy, effMode, imp);
                    float t;
                    if (useAlphaW)
                    {
                        float4 chImp = AstcGetChannelImp(effMode, imp);
                        float4 wDir = dir * chImp;
                        float denom = dot(wDir, dir);
                        t = (denom > 1e-6) ? saturate(dot((p - uqE0) * mask, wDir) / denom) : 0.0;
                    }
                    else
                    {
                        t = saturate(dot(p, scaledDir) + projBias);
                    }

                    uint unusedWeight;
                    uint code = AstcQuantizePow2Weight(t, wRange - 1u, wBits, unusedWeight);
                    uint revCode = AstcReverseSmallBits(code, wBits);
                    uint wIdx = wy * BLOCK_X + wx;
                    AstcWriteBits128(block, 128u - (wIdx + 1u) * wBits, wBits, revCode);
                }
            }
            weightsPackedDirect = true;
        }
    }
#endif

    if (!weightsPackedDirect)
    {
        bool isDual = (c.isDualPlane != 0u);
        uint exclCh = isDual ? c.dualPlaneChannel : 4u;
        AstcComputeWeightGrid1P(baseX, baseY, effMode, exclCh, uqE0, uqE1, c.gridW, c.gridH);
        if (isDual)
        {
            AstcComputePlane1WeightGrid(baseX, baseY, effMode, c.dualPlaneChannel, AstcGetChannel(uqE0, c.dualPlaneChannel), AstcGetChannel(uqE1, c.dualPlaneChannel), c.gridW, c.gridH);
        }

        [loop] for (uint k = 0u; k < gridCount; ++k)
        {
#if defined(ASTC_HDR_VARIANT)
            uint dummyUq;
            AstcSetBiseVal(k, AstcQuantizeWeight(asfloat(g_AstcGrid[k].x), c.wQuant, dummyUq));
#else
            uint planes = isDual ? 2u : 1u;
            [loop] for (uint pl = 0u; pl < planes; ++pl)
            {
                float wf = asfloat((pl == 0u) ? g_AstcGrid[k].x : g_AstcGrid[k].y);
                uint dummyUq;
                AstcSetBiseVal(isDual ? (2u * k + pl) : k, AstcQuantizeWeight(wf, c.wQuant, dummyUq));
            }
#endif
        }
        if (isDual) totalWeights = gridCount * 2u;

        uint wRange2, wBits2, wTrits2, wQuints2;
        AstcGetQuantParams(c.wQuant, wRange2, wBits2, wTrits2, wQuints2);
        if (wTrits2 == 0u && wQuints2 == 0u && wBits2 >= 1u && wBits2 <= 4u)
        {
            [loop] for (uint wi = 0u; wi < totalWeights; ++wi)
            {
                uint revW = AstcReverseSmallBits(AstcGetBiseVal(wi), wBits2);
                AstcWriteBits128(block, 128u - (wi + 1u) * wBits2, wBits2, revW);
            }
            weightsPackedDirect = true;
        }
    }

    [loop] for (uint bisePass = 0u; bisePass < 2u; ++bisePass)
    {
        if (bisePass == 0u && weightsPackedDirect) continue;

        uint4 dstBuf = uint4(0u, 0u, 0u, 0u);
        uint startBit = 0u;
        uint biseQ = c.wQuant;
        uint biseCnt = totalWeights;

        if (bisePass == 1u)
        {
            AstcWriteBits128(block, 0u, 11u, c.blockMode);
            AstcWriteBits128(block, 11u, 2u, 0u);
            AstcWriteBits128(block, 13u, 4u, cem);
            if (c.isDualPlane != 0u)
            {
                uint weightBits = AstcGetBiseBitCount(totalWeights, c.wQuant);
                AstcWriteBits128(block, 128u - weightBits - 2u, 2u, c.dualPlaneChannel);
            }
            [loop] for (uint ei = 0u; ei < epPerPart; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
            dstBuf = block;
            startBit = 17u;
            biseQ = c.epQuant;
            biseCnt = epPerPart;
        }

        AstcEncodeBise(dstBuf, startBit, biseQ, biseCnt);
        block = (bisePass == 0u) ? AstcReverse128(dstBuf) : dstBuf;
    }

    return block;
}

#if !defined(ASTC_HDR_VARIANT) && (BLOCK_X == 6) && (BLOCK_Y == 6)
// Precomputed 16 geometric 6x6 2-partition masks (10 exact V/H splits + 6 diagonal/corner splits).
// .x = low 32 texel bits (0..31), .y = high 4 texel bits (32..35), .z = Khronos ASTC 10-bit partition seed.
static const uint3 kAstc6x6PartTable[16] =
{
    uint3(0x41041041u, 0x0u,  16u),
    uint3(0x3CF3CF3Cu, 0xFu,  19u),
    uint3(0x38E38E38u, 0xEu,  67u),
    uint3(0x30C30C30u, 0xCu,  28u),
    uint3(0x20820820u, 0x8u,  51u),
    uint3(0xFFFFFFC0u, 0xFu,  62u),
    uint3(0xFFFFF000u, 0xFu,  78u),
    uint3(0x0003FFFFu, 0x0u, 132u),
    uint3(0xFF000000u, 0xFu, 136u),
    uint3(0xC0000000u, 0xFu,  60u),
    uint3(0x001FFFFFu, 0x0u,  17u),
    uint3(0x3FFDF7DFu, 0x0u,  39u),
    uint3(0xCF7FFFFFu, 0x1u,  72u),
    uint3(0x010C73DFu, 0x0u, 107u),
    uint3(0xF0C30C13u, 0x3u, 110u),
    uint3(0xFFFDF001u, 0xFu, 252u)
};

// 3-pass LDR 6x6 Fast encoder:
// - Uses Pass-1 4x4 covariance (Parallel Axis Theorem) to compute exact PCA axis & off-axis variance
//   without a separate MaxAccum pass.
// - On high-collinearity-error blocks matching one of 16 exact 6x6 2-partition masks (Hamming == 0),
//   encodes 2-Partition 4x4 Q2 (bm 0x041, Po2 epQuant 32/64, CEM 9/13 Base+Offset with CEM 8/12 fallback).
// - Otherwise encodes 1-Partition 6x6 Q3 (bm 0x114, epQuant 256/96) or 6x6 Q4 (bm 0x108, epQuant 80/24)
//   with Lloyd-Max thresholds, closed-form LS endpoints, and SWAR register weight packing.
uint4 AstcEncodeFast6x6Ldr(
    uint baseX, uint baseY,
    uint effMode,
    bool hasAlpha,
    bool useAlphaW,
    float4 preMeanP,
    float4 preMinC,
    float4 preMaxC,
    float4 firstF,
    float4 sumD,
    float4 cov0,
    float4 cov1,
    float2 cov2)
{
    float4 mask = hasAlpha ? float4(1.0, 1.0, 1.0, 1.0) : float4(1.0, 1.0, 1.0, 0.0);
    float4 meanD = sumD * (1.0 / 36.0);
    float4 meanP = firstF + meanD;

    // Centered 4x4 symmetric covariance via Parallel Axis Theorem
    float c00 = cov0.x - sumD.x * meanD.x;
    float c01 = cov0.y - sumD.x * meanD.y;
    float c02 = cov0.z - sumD.x * meanD.z;
    float c03 = hasAlpha ? (cov0.w - sumD.x * meanD.w) : 0.0;
    float c11 = cov1.x - sumD.y * meanD.y;
    float c12 = cov1.y - sumD.y * meanD.z;
    float c13 = hasAlpha ? (cov1.z - sumD.y * meanD.w) : 0.0;
    float c22 = cov1.w - sumD.z * meanD.z;
    float c23 = hasAlpha ? (cov2.x - sumD.z * meanD.w) : 0.0;
    float c33 = hasAlpha ? (cov2.y - sumD.w * meanD.w) : 0.0;

    float totalVar = c00 + c11 + c22 + c33;
    float4 covR = float4(c00, c01, c02, c03);
    float4 covG = float4(c01, c11, c12, c13);
    float4 covB = float4(c02, c12, c22, c23);
    float4 covA = float4(c03, c13, c23, c33);

    float4 axis = float4(max(c00, 0.0) + 1e-4, max(c11, 0.0) + 1e-4, max(c22, 0.0) + 1e-4, hasAlpha ? (max(c33, 0.0) + 1e-4) : 0.0);
    [loop] for (uint pit = 0u; pit < 3u; ++pit)
    {
        float4 nv = float4(dot(covR, axis), dot(covG, axis), dot(covB, axis), dot(covA, axis));
        float nlSq = dot(nv, nv);
        if (nlSq > 1e-12) axis = nv * rsqrt(nlSq);
    }
    axis *= mask;
    float eigVal = max(0.0, dot(axis, float4(dot(covR, axis), dot(covG, axis), dot(covB, axis), dot(covA, axis))));
    float offAxisVar = max(0.0, totalVar - eigVal);

    // Pass 2: minT, maxT along PCA axis + 36-bit signMask
    float mp = dot(meanP, axis);
    float minT = 1e9, maxT = -1e9;
    uint signLo = 0u, signHi = 0u;
    [loop] for (uint y2 = 0u; y2 < 6u; ++y2)
    {
        uint rowOff = y2 * 6u;
        [loop] for (uint x2 = 0u; x2 < 6u; ++x2)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float t = dot(p, axis) - mp;
            minT = min(minT, t);
            maxT = max(maxT, t);
            if (t >= 0.0)
            {
                uint idx = rowOff + x2;
                if (idx < 32u) signLo |= (1u << idx);
                else           signHi |= (1u << (idx - 32u));
            }
        }
    }

    // Fast 16-seed Hamming match for 2-Partition 5x5 Q2 (0x0E1u: 25 weight bits >= 24 Khronos min; 16 RGBA eps in 74 bits == ASTC_QUANT_24)
    uint4 resultBlock = uint4(0u, 0u, 0u, 0u);
    bool encoded2P = false;
    if (hasAlpha && !useAlphaW && offAxisVar > 600.0)
    {
        uint bestSeedIdx = 0u;
        uint bestHam = 99u;
        [loop] for (uint si = 0u; si < 16u; ++si)
        {
            uint3 pm = kAstc6x6PartTable[si];
            uint h1 = countbits(pm.x ^ signLo) + countbits((pm.y ^ signHi) & 0xFu);
            uint h = min(h1, 36u - h1);
            if (h < bestHam) { bestHam = h; bestSeedIdx = si; }
        }

        if (bestHam == 0u)
        {
            uint3 pm = kAstc6x6PartTable[bestSeedIdx];
            // 2nd eigenvector via covariance deflation (2 power iterations, zero extra pixel pass)
            float4 dR = covR - axis * (eigVal * axis.x);
            float4 dG = covG - axis * (eigVal * axis.y);
            float4 dB = covB - axis * (eigVal * axis.z);
            float4 dA = covA - axis * (eigVal * axis.w);
            float4 ax2 = float4(max(dR.x, 0.0) + 1e-4, max(dG.y, 0.0) + 1e-4, max(dB.z, 0.0) + 1e-4, max(dA.w, 0.0) + 1e-4);
            [loop] for (uint pit2 = 0u; pit2 < 2u; ++pit2)
            {
                float4 nv = float4(dot(dR, ax2), dot(dG, ax2), dot(dB, ax2), dot(dA, ax2));
                float nlSq = dot(nv, nv);
                if (nlSq > 1e-12) ax2 = nv * rsqrt(nlSq);
            }
            if ((ax2.x + ax2.y + ax2.z) < 0.0) ax2 = -ax2;

            // Pass 2P-A: scatter 36 texels into 25 5x5 cells in g_AstcGrid[0..24].xy
            [loop] for (uint ci = 0u; ci < 25u; ++ci)
            {
                g_AstcGrid[ci].x = asuint(0.0);
                g_AstcGrid[ci].y = 0u;
            }
            float p0Sum = 0.0, p1Sum = 0.0, n0 = 0.0, n1 = 0.0;
            [loop] for (uint ya = 0u; ya < 6u; ++ya)
            {
                uint ct = (205u * ya * 4u + 32u) >> 6u;
                uint js = ct >> 4u, ft = ct & 15u;
                uint gy5 = (js + ((ft >= 8u && js < 4u) ? 1u : 0u)) * 5u;
                uint rowOff = ya * 6u;
                [loop] for (uint xa = 0u; xa < 6u; ++xa)
                {
                    uint cs = (205u * xa * 4u + 32u) >> 6u;
                    uint is = cs >> 4u, fs = cs & 15u;
                    uint gx = is + ((fs >= 8u && is < 4u) ? 1u : 0u);
                    uint idx = rowOff + xa;
                    uint k = gy5 + gx;
                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, xa, ya, effMode, imp);
                    float t = dot(p, ax2);
                    g_AstcGrid[k].x = asuint(asfloat(g_AstcGrid[k].x) + t);
                    uint pt = (idx < 32u) ? ((pm.x >> idx) & 1u) : ((pm.y >> (idx - 32u)) & 1u);
                    if (pt == 0u) { p0Sum += t; n0 += 1.0; g_AstcGrid[k].y += 1u; }
                    else          { p1Sum += t; n1 += 1.0; g_AstcGrid[k].y += 256u; }
                }
            }

            float mid0 = (n0 > 0.5) ? (p0Sum / n0) : 0.0;
            float mid1 = (n1 > 0.5) ? (p1Sum / n1) : 0.0;
            uint w25Bits = 0u;
            [loop] for (uint wk = 0u; wk < 25u; ++wk)
            {
                uint cc = g_AstcGrid[wk].y;
                float c0f = (float)(cc & 0xFFu);
                float c1f = (float)(cc >> 8u);
                if (asfloat(g_AstcGrid[wk].x) >= c0f * mid0 + c1f * mid1)
                {
                    w25Bits |= (1u << wk);
                }
            }

            // Pass 2P-B: closed-form LS endpoints for both partitions on exact 5x5->6x6 infilled weights
            float pa00_0 = 0.0, pa01_0 = 0.0, pa11_0 = 0.0;
            float pa00_1 = 0.0, pa01_1 = 0.0, pa11_1 = 0.0;
            float4 pb0_0 = 0.0, pb1_0 = 0.0, pb0_1 = 0.0, pb1_1 = 0.0;
            [loop] for (uint yb = 0u; yb < 6u; ++yb)
            {
                uint ct = (205u * yb * 4u + 32u) >> 6u;
                uint jt = ct >> 4u, ft = ct & 15u;
                uint rowOff = yb * 6u;
                [loop] for (uint xb = 0u; xb < 6u; ++xb)
                {
                    uint cs = (205u * xb * 4u + 32u) >> 6u;
                    uint js = cs >> 4u, fs = cs & 15u;
                    uint tw11 = (fs * ft + 8u) >> 4u;
                    uint tw00 = 16u - fs - ft + tw11;
                    uint tw10 = fs - tw11;
                    uint tw01 = ft - tw11;
                    uint gIdx = jt * 5u + js;
                    uint w16 = (((w25Bits >> gIdx) & 1u) * tw00)
                             + ((js < 4u) ? (((w25Bits >> (gIdx + 1u)) & 1u) * tw10) : 0u)
                             + ((jt < 4u) ? (((w25Bits >> (gIdx + 5u)) & 1u) * tw01) : 0u)
                             + ((js < 4u && jt < 4u) ? (((w25Bits >> (gIdx + 6u)) & 1u) * tw11) : 0u);
                    float wf = (float)w16 * (1.0 / 16.0);
                    float om = 1.0 - wf;

                    uint idx = rowOff + xb;
                    uint pt = (idx < 32u) ? ((pm.x >> idx) & 1u) : ((pm.y >> (idx - 32u)) & 1u);
                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, xb, yb, effMode, imp);
                    if (pt == 0u)
                    {
                        pa00_0 += om * om; pa01_0 += wf * om; pa11_0 += wf * wf;
                        pb0_0 += p * om;   pb1_0 += p * wf;
                    }
                    else
                    {
                        pa00_1 += om * om; pa01_1 += wf * om; pa11_1 += wf * wf;
                        pb0_1 += p * om;   pb1_1 += p * wf;
                    }
                }
            }

            float4 pe0_0 = meanP, pe1_0 = meanP, pe0_1 = meanP, pe1_1 = meanP;
            float tot0 = pa00_0 + 2.0 * pa01_0 + pa11_0;
            if (tot0 > 1e-4) { pe0_0 = (pb0_0 + pb1_0) * (1.0 / tot0); pe1_0 = pe0_0; }
            float dt0 = pa00_0 * pa11_0 - pa01_0 * pa01_0;
            if (dt0 > 1e-4)
            {
                float inv0 = 1.0 / dt0;
                pe0_0 = clamp((pb0_0 * pa11_0 - pb1_0 * pa01_0) * inv0, 0.0, 255.0);
                pe1_0 = clamp((pb1_0 * pa00_0 - pb0_0 * pa01_0) * inv0, 0.0, 255.0);
            }
            float tot1 = pa00_1 + 2.0 * pa01_1 + pa11_1;
            if (tot1 > 1e-4) { pe0_1 = (pb0_1 + pb1_1) * (1.0 / tot1); pe1_1 = pe0_1; }
            float dt1 = pa00_1 * pa11_1 - pa01_1 * pa01_1;
            if (dt1 > 1e-4)
            {
                float inv1 = 1.0 / dt1;
                pe0_1 = clamp((pb0_1 * pa11_1 - pb1_1 * pa01_1) * inv1, 0.0, 255.0);
                pe1_1 = clamp((pb1_1 * pa00_1 - pb0_1 * pa01_1) * inv1, 0.0, 255.0);
            }

            // ASTC_QUANT_24 endpoint quantization (16 endpoints in 74 bits = exact 74-bit BISE fit).
            // Try CEM 13 (RGBA Base+Offset) first (2x endpoint precision when both partitions have delta in [-32, 31]).
            uint4 b0_p0 = (uint4)clamp(floor(pe0_0 + 0.5), 0.0, 255.0);
            uint4 b1_p0 = (uint4)clamp(floor(pe1_0 + 0.5), 0.0, 255.0);
            uint4 b0_p1 = (uint4)clamp(floor(pe0_1 + 0.5), 0.0, 255.0);
            uint4 b1_p1 = (uint4)clamp(floor(pe1_1 + 0.5), 0.0, 255.0);

            int4 d_p0 = (int4)b1_p0 - (int4)b0_p0;
            int4 d_p1 = (int4)b1_p1 - (int4)b0_p1;
            bool boOk = (d_p0.x + d_p0.y + d_p0.z >= 0) && (d_p1.x + d_p1.y + d_p1.z >= 0)
                && (d_p0.x >= -32 && d_p0.x <= 31) && (d_p0.y >= -32 && d_p0.y <= 31) && (d_p0.z >= -32 && d_p0.z <= 31) && (d_p0.w >= -32 && d_p0.w <= 31)
                && (d_p1.x >= -32 && d_p1.x <= 31) && (d_p1.y >= -32 && d_p1.y <= 31) && (d_p1.z >= -32 && d_p1.z <= 31) && (d_p1.w >= -32 && d_p1.w <= 31);

            if (boOk)
            {
                [loop] for (uint pt = 0u; pt < 2u; ++pt)
                {
                    uint4 bv = (pt == 0u) ? b0_p0 : b0_p1;
                    int4 dv = (pt == 0u) ? d_p0 : d_p1;
                    int sdSum = 0;
                    uint baseOff = pt * 8u;
                    [loop] for (uint ch = 0u; ch < 4u; ++ch)
                    {
                        uint bc = (ch == 0u) ? bv.x : ((ch == 1u) ? bv.y : ((ch == 2u) ? bv.z : bv.w));
                        int dc = (ch == 0u) ? dv.x : ((ch == 1u) ? dv.y : ((ch == 2u) ? dv.z : dv.w));
                        uint raw0 = (bc & 0x7Fu) << 1u;
                        uint raw1 = (bc & 0x80u) | ((((uint)dc) & 0x3Fu) << 1u);
                        uint uq0_unused = 0u, uq1 = 0u;
                        uint k0 = AstcQuantizeColor(raw0, ASTC_QUANT_24, uq0_unused);
                        uint k1 = AstcQuantizeColor(raw1, ASTC_QUANT_24, uq1);
                        // Preserve bit 7 (base MSB): ASTC_QUANT_24 rank 11 (code 22 -> 121) is max < 128, rank 12 (code 23 -> 134) is min >= 128
                        if ((bc < 128u && uq1 >= 128u) || (bc >= 128u && uq1 < 128u))
                        {
                            k1 = (bc < 128u) ? 22u : 23u;
                            uq1 = (bc < 128u) ? 121u : 134u;
                        }
                        AstcSetBiseVal(baseOff + ch * 2u,      k0);
                        AstcSetBiseVal(baseOff + ch * 2u + 1u, k1);
                        if (ch < 3u)
                        {
                            int sd = (int)((uq1 >> 1u) & 0x3Fu);
                            if (sd >= 32) sd -= 64;
                            sdSum += sd;
                        }
                    }
                    if (sdSum < 0) boOk = false;
                }
            }

            uint cem2P = boOk ? 13u : 12u;
            if (!boOk)
            {
                [loop] for (uint pt = 0u; pt < 2u; ++pt)
                {
                    uint4 q0 = (pt == 0u) ? b0_p0 : b0_p1;
                    uint4 q1 = (pt == 0u) ? b1_p0 : b1_p1;
                    uint u0r = 0u, u0g = 0u, u0b = 0u, u0a = 0u;
                    uint u1r = 0u, u1g = 0u, u1b = 0u, u1a = 0u;
                    uint k0r = AstcQuantizeColor(q0.x, ASTC_QUANT_24, u0r);
                    uint k1r = AstcQuantizeColor(q1.x, ASTC_QUANT_24, u1r);
                    uint k0g = AstcQuantizeColor(q0.y, ASTC_QUANT_24, u0g);
                    uint k1g = AstcQuantizeColor(q1.y, ASTC_QUANT_24, u1g);
                    uint k0b = AstcQuantizeColor(q0.z, ASTC_QUANT_24, u0b);
                    uint k1b = AstcQuantizeColor(q1.z, ASTC_QUANT_24, u1b);
                    uint k0a = AstcQuantizeColor(q0.w, ASTC_QUANT_24, u0a);
                    uint k1a = AstcQuantizeColor(q1.w, ASTC_QUANT_24, u1a);
                    if ((u0r + u0g + u0b) > (u1r + u1g + u1b))
                    {
                        uint dummy = 0u;
                        k0r = AstcQuantizeColor((q0.x + q1.x + 1u) >> 1u, ASTC_QUANT_24, dummy); k1r = k0r;
                        k0g = AstcQuantizeColor((q0.y + q1.y + 1u) >> 1u, ASTC_QUANT_24, dummy); k1g = k0g;
                        k0b = AstcQuantizeColor((q0.z + q1.z + 1u) >> 1u, ASTC_QUANT_24, dummy); k1b = k0b;
                    }
                    uint baseOff = pt * 8u;
                    AstcSetBiseVal(baseOff + 0u, k0r); AstcSetBiseVal(baseOff + 1u, k1r);
                    AstcSetBiseVal(baseOff + 2u, k0g); AstcSetBiseVal(baseOff + 3u, k1g);
                    AstcSetBiseVal(baseOff + 4u, k0b); AstcSetBiseVal(baseOff + 5u, k1b);
                    AstcSetBiseVal(baseOff + 6u, k0a); AstcSetBiseVal(baseOff + 7u, k1a);
                }
            }

            resultBlock = uint4(0u, 0u, 0u, AstcReverseBits32(w25Bits) & 0xFFFFFF80u);
            AstcWriteBits128(resultBlock, 0u, 11u, 0x0E1u);
            AstcWriteBits128(resultBlock, 11u, 2u, 1u);
            AstcWriteBits128(resultBlock, 13u, 10u, pm.z);
            AstcWriteBits128(resultBlock, 23u, 6u, cem2P << 2u);
            AstcEncodeBise(resultBlock, 29u, ASTC_QUANT_24, 16u);
            encoded2P = true;
        }
    }

    if (!encoded2P)
    {
    // Pass 3 (1-Partition): select 6x6 Q3 (0x114, epQ 256/96) vs 6x6 Q4 (0x108, epQ 80/24) before the loop
    float span = maxT - minT;
    bool useQ4 = (!hasAlpha && span > 140.0 && offAxisVar < eigVal * 0.25)
              || ( hasAlpha && span > 220.0 && offAxisVar < eigVal * 0.15);
    float invSpan = (span > 1e-6) ? (1.0 / span) : 0.0;

    uint wBits0 = 0u, wBits1 = 0u, wBits2 = 0u;
    float sumW_rgb = 0.0, s1_rgb = 0.0, s2_rgb = 0.0;
    float s1_a = 0.0, s2_a = 0.0;
    float4 sumDp = 0.0, b1 = 0.0;

    [loop] for (uint y3 = 0u; y3 < 6u; ++y3)
    {
        uint rowOff = y3 * 6u;
        [loop] for (uint x3 = 0u; x3 < 6u; ++x3)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            float t = saturate((dot(p, axis) - mp - minT) * invSpan);

            uint wIdx = rowOff + x3;
            uint shift = (wIdx & 15u) * 2u;
            uint k;
            float wf;
            if (!useQ4)
            {
                k = (t < (1.0 / 3.0)) ? 0u : ((t < (2.0 / 3.0)) ? 1u : 2u);
                wf = (float)k * 0.5;
            }
            else
            {
                k = min((uint)floor(t * 4.0), 3u);
                wf = (k == 0u) ? 0.0 : ((k == 1u) ? (21.0 / 64.0) : ((k == 2u) ? (43.0 / 64.0) : 1.0));
            }

            if (wIdx < 16u)      wBits0 |= (k << shift);
            else if (wIdx < 32u) wBits1 |= (k << shift);
            else                 wBits2 |= (k << shift);

            float4 wDp = (p - preMeanP) * chImp;
            float wRgb = chImp.x;
            sumDp += wDp;
            sumW_rgb += wRgb;
            float wRgbW = wRgb * wf;
            s1_rgb += wRgbW;
            s2_rgb += wRgbW * wf;
            s1_a += wf;
            s2_a += wf * wf;
            b1 += wDp * wf;
        }
    }

    float4 b0 = sumDp - b1;
    float a11r = s2_rgb, a01r = s1_rgb - s2_rgb, a00r = sumW_rgb - 2.0 * s1_rgb + s2_rgb;
    float a11a = s2_a,   a01a = s1_a   - s2_a,   a00a = 36.0     - 2.0 * s1_a   + s2_a;
    float4 r0 = clamp(meanP + axis * minT, 0.0, 255.0);
    float4 r1 = clamp(meanP + axis * maxT, 0.0, 255.0);
    float detR = a00r * a11r - a01r * a01r;
    if (detR > 1e-4)
    {
        float invDetR = 1.0 / detR;
        r0.rgb = clamp(preMeanP.rgb + (a11r * b0.rgb - a01r * b1.rgb) * invDetR, 0.0, 255.0);
        r1.rgb = clamp(preMeanP.rgb + (a00r * b1.rgb - a01r * b0.rgb) * invDetR, 0.0, 255.0);
    }
    float detA = a00a * a11a - a01a * a01a;
    if (hasAlpha && detA > 1e-4)
    {
        float invDetA = 1.0 / detA;
        r0.a = clamp(preMeanP.a + (a11a * b0.a - a01a * b1.a) * invDetA, 0.0, 255.0);
        r1.a = clamp(preMeanP.a + (a00a * b1.a - a01a * b0.a) * invDetA, 0.0, 255.0);
    }

    uint epQ = (!useQ4)
        ? (hasAlpha ? ASTC_QUANT_96 : ASTC_QUANT_256)
        : (hasAlpha ? ASTC_QUANT_24 : ASTC_QUANT_80);
    float4 uq0, uq1;
    bool swapped;
    AstcQuantizeEndpoints(r0, r1, effMode, epQ, 0u, uq0, uq1, swapped);

    if (!useQ4)
    {
        uint wLo = 0u, wHi = 0u;
        uint s0 = wBits0, s1 = wBits1, s2 = wBits2;
        [loop] for (uint g = 0u; g < 7u; ++g)
        {
            uint t0 =  s0        & 3u;
            uint t1 = (s0 >> 2u) & 3u;
            uint t2 = (s0 >> 4u) & 3u;
            uint t3 = (s0 >> 6u) & 3u;
            uint t4 = (s0 >> 8u) & 3u;
            if (swapped) { t0 = 2u - t0; t1 = 2u - t1; t2 = 2u - t2; t3 = 2u - t3; t4 = 2u - t4; }
            uint packed5 = AstcPack5Trits(t0, t1, t2, t3, t4);
            if (g < 4u) wLo |= (packed5 << (g * 8u));
            else        wHi |= (packed5 << ((g - 4u) * 8u));
            s0 = (s0 >> 10u) | (s1 << 22u);
            s1 = (s1 >> 10u) | (s2 << 22u);
            s2 =  s2 >> 10u;
        }
        uint t35 = s0 & 3u;
        if (swapped) t35 = 2u - t35;
        wHi |= (t35 << 24u);
        resultBlock = uint4(0u, 0u, AstcReverseBits32(wHi), AstcReverseBits32(wLo));
        AstcWriteBits128(resultBlock, 0u, 11u, 0x114u);
    }
    else
    {
        if (swapped)
        {
            wBits0 ^= 0xFFFFFFFFu;
            wBits1 ^= 0xFFFFFFFFu;
            wBits2 ^= 0x000000FFu;
        }
        resultBlock = uint4(0u, AstcReverseBits32(wBits2), AstcReverseBits32(wBits1), AstcReverseBits32(wBits0));
        AstcWriteBits128(resultBlock, 0u, 11u, 0x108u);
    }

    uint epPerPart = hasAlpha ? 8u : 6u;
    AstcWriteBits128(resultBlock, 11u, 2u, 0u);
    AstcWriteBits128(resultBlock, 13u, 4u, hasAlpha ? ASTC_CEM_LDR_RGBA_DIRECT : ASTC_CEM_LDR_RGB_DIRECT);
    [loop] for (uint ei = 0u; ei < epPerPart; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
    AstcEncodeBise(resultBlock, 17u, epQ, epPerPart);
    }
    return resultBlock;
}
#elif !defined(ASTC_HDR_VARIANT)
#if BLOCK_X == 5 && BLOCK_Y == 5
// 16 canonical geometric 2-partition seeds for 5x5 (uint2(mask25, seed)), zero-mismatch verified against Khronos hash52.
static const uint2 kAstc5x5PartTable[16] =
{
    uint2(0x00003FFu, 256u), uint2(0x1FF8000u,  60u), uint2(0x000001Fu, 120u), uint2(0x1CE739Cu,  28u),
    uint2(0x18C6318u,  31u), uint2(0x0108421u,  16u), uint2(0x0008CEFu,  72u), uint2(0x0000467u, 125u),
    uint2(0x0119DFEu, 424u), uint2(0x0F38C20u, 512u), uint2(0x008639Eu, 293u), uint2(0x10C73DFu, 601u),
    uint2(0x1FE6000u,  15u), uint2(0x002339Cu, 830u), uint2(0x18C23FBu, 909u), uint2(0x00339CEu, 179u)
};
#endif

// 3-pass LDR Fast encoder for 4x4, 5x5, 8x8, 10x10, and 12x12:
// - Uses Pass-1 4x4 covariance (Parallel Axis Theorem) to compute exact PCA axis without a MaxAccum pass.
// - 4x4 & 8x8: Conditional Dual-Plane 4x4 Q3 (0x451, ccs=3 Alpha) on uncorrelated alpha blocks,
//   otherwise 1P 4x4 Q16/Q8 (4x4) or 5x5 Q6/Q4 (8x8) with closed-form LS endpoints.
// - 5x5: Adaptive Dual-Plane (5x5 Q2 sharp 0x4E1 / 4x4 Q3 smooth 0x451), conditional exact 2P 5x5 Q2 (0x0E1, CEM 13/12),
//   otherwise 1P 5x5 Q4 (epQ 256/192) or 5x5 Q8 (high-span RGB) with closed-form LS endpoints.
// - 10x10: 5-candidate 1P selector (7x9/9x7 Q2, 9x4/4x9/5x5 Q4; zero ASTC_QUANT_48) + closed-form LS endpoints.
// - 12x12: 1P 6x6 Q3 (0x114, 36 trits, epQ 256/96) with exact 2x2 cell scatter + Lloyd-Max + LS endpoints.
uint4 AstcEncodeFastOtherLdr(
    uint baseX, uint baseY,
    uint effMode,
    bool hasAlpha,
    bool useAlphaW,
    float4 preMeanP,
    float4 preMinC,
    float4 preMaxC,
    float4 firstF,
    float4 sumD,
    float4 cov0,
    float4 cov1,
    float2 cov2)
{
    const float fN = (float)(BLOCK_X * BLOCK_Y);
    const float invN = 1.0 / fN;
    float4 mask = hasAlpha ? float4(1.0, 1.0, 1.0, 1.0) : float4(1.0, 1.0, 1.0, 0.0);
    float4 meanD = sumD * invN;
    float4 meanP = firstF + meanD;

    float c00 = cov0.x - sumD.x * meanD.x;
    float c01 = cov0.y - sumD.x * meanD.y;
    float c02 = cov0.z - sumD.x * meanD.z;
    float c03 = hasAlpha ? (cov0.w - sumD.x * meanD.w) : 0.0;
    float c11 = cov1.x - sumD.y * meanD.y;
    float c12 = cov1.y - sumD.y * meanD.z;
    float c13 = hasAlpha ? (cov1.z - sumD.y * meanD.w) : 0.0;
    float c22 = cov1.w - sumD.z * meanD.z;
    float c23 = hasAlpha ? (cov2.x - sumD.z * meanD.w) : 0.0;
    float c33 = hasAlpha ? (cov2.y - sumD.w * meanD.w) : 0.0;

    uint4 resultBlock = uint4(0u, 0u, 0u, 0u);
    bool encodedDP = false;

#if (BLOCK_X == 4 && BLOCK_Y == 4) || (BLOCK_X == 5 && BLOCK_Y == 5) || (BLOCK_X == 8 && BLOCK_Y == 8)
    // Conditional Dual-Plane (plane 1 = Alpha, CCS = 3) when Alpha has significant variance orthogonal to RGB
    float rgbVar = c00 + c11 + c22;
    float aVar = hasAlpha ? c33 : 0.0;
    if (hasAlpha && !useAlphaW && aVar > fN * 2.0 && rgbVar > fN * 2.0)
    {
        float3 v3 = (preMaxC.rgb - preMinC.rgb) + 1e-4;
        [loop] for (uint pit3 = 0u; pit3 < 4u; ++pit3)
        {
            float3 nv = float3(
                c00 * v3.x + c01 * v3.y + c02 * v3.z,
                c01 * v3.x + c11 * v3.y + c12 * v3.z,
                c02 * v3.x + c12 * v3.y + c22 * v3.z);
            float nlSq = dot(nv, nv);
            if (nlSq > 1e-12) v3 = nv * rsqrt(nlSq);
        }
        float rgbEig = dot(v3, float3(
            c00 * v3.x + c01 * v3.y + c02 * v3.z,
            c01 * v3.x + c11 * v3.y + c12 * v3.z,
            c02 * v3.x + c12 * v3.y + c22 * v3.z));
        float covRA = c03 * v3.x + c13 * v3.y + c23 * v3.z;
        float aResid = max(0.0, aVar - (covRA * covRA) / max(rgbEig, 1e-6));
        float rgbOff = max(0.0, rgbVar - rgbEig);

#if BLOCK_X == 5 && BLOCK_Y == 5
        if (aResid > fN * 4.0 && rgbOff < rgbEig * 0.05)
#else
        if (aResid > fN * 4.0 && rgbOff < rgbEig * 0.60)
#endif
        {
            float mp3 = dot(meanP.rgb, v3);
#if BLOCK_X == 5 && BLOCK_Y == 5
            if (rgbEig > 3000.0)
            {
                // Sharp 5x5 block: exact 5x5 Q2 Dual-Plane (0x4E1, 50 1-bit weights, epQ = 160), zero downsampling blur
                uint w0 = 0u, w1 = 0u;
                float s1r = 0.0, s1a = 0.0;
                float3 b1r = 0.0;
                float b1a = 0.0;
                [loop] for (uint y = 0u; y < 5u; ++y)
                {
                    uint rowOff = y * 5u;
                    [loop] for (uint x = 0u; x < 5u; ++x)
                    {
                        float imp;
                        float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                        uint kR = (dot(p.rgb, v3) - mp3 >= 0.0) ? 1u : 0u;
                        uint kA = (p.a - meanP.a >= 0.0) ? 1u : 0u;
                        uint bp = (rowOff + x) * 2u;
                        uint pair = kR | (kA << 1u);
                        if (bp < 32u) w0 |= (pair << bp);
                        else          w1 |= (pair << (bp - 32u));
                        float wr = (float)kR, wa = (float)kA;
                        float4 dp = p - meanP;
                        s1r += wr; b1r += dp.rgb * wr;
                        s1a += wa; b1a += dp.a * wa;
                    }
                }
                float4 r0 = meanP, r1 = meanP;
                if (s1r > 0.5 && s1r < 24.5)
                {
                    r1.rgb = clamp(meanP.rgb + b1r * (1.0 / s1r), 0.0, 255.0);
                    r0.rgb = clamp(meanP.rgb - b1r * (1.0 / (25.0 - s1r)), 0.0, 255.0);
                }
                if (s1a > 0.5 && s1a < 24.5)
                {
                    r1.a = clamp(meanP.a + b1a * (1.0 / s1a), 0.0, 255.0);
                    r0.a = clamp(meanP.a - b1a * (1.0 / (25.0 - s1a)), 0.0, 255.0);
                }
                float4 uq0, uq1;
                bool swapped;
                AstcQuantizeEndpoints(r0, r1, effMode, ASTC_QUANT_160, 0u, uq0, uq1, swapped);
                if (swapped) { w0 ^= 0xFFFFFFFFu; w1 ^= 0x0003FFFFu; }
                resultBlock = uint4(0u, 0u, AstcReverseBits32(w1), AstcReverseBits32(w0));
                AstcWriteBits128(resultBlock, 128u - 52u, 2u, 3u);
                AstcWriteBits128(resultBlock, 0u, 11u, 0x4E1u);
                AstcWriteBits128(resultBlock, 11u, 2u, 0u);
                AstcWriteBits128(resultBlock, 13u, 4u, ASTC_CEM_LDR_RGBA_DIRECT);
                [loop] for (uint ei = 0u; ei < 8u; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
                AstcEncodeBise(resultBlock, 17u, ASTC_QUANT_160, 8u);
                encodedDP = true;
            }
            else
#endif
            {
                // 4x4, smooth 5x5, or 8x8 Dual-Plane 4x4 Q3 (0x451, ccs=3 Alpha, epQ=128)
                float minT = 1e30, maxT = -1e30;
                float minA = preMinC.a, maxA = preMaxC.a;
                float spanA = maxA - minA;
                float invSpanA = (spanA > 1e-6) ? (1.0 / spanA) : 0.0;

                [loop] for (uint ci = 0u; ci < 16u; ++ci)
                {
                    g_AstcGrid[ci].x = asuint(0.0);
                    g_AstcGrid[ci].y = asuint(0.0);
#if BLOCK_X == 5 && BLOCK_Y == 5
                    g_AstcGrid[ci].z = asuint(0.0);
#endif
                }
                [loop] for (uint y2 = 0u; y2 < BLOCK_Y; ++y2)
                {
#if BLOCK_X == 4
                    uint gy4 = y2 * 4u;
#elif BLOCK_X == 5
                    uint ct2 = (256u * y2 * 3u + 32u) >> 6u;
                    uint js2 = ct2 >> 4u, ft2 = ct2 & 15u;
                    uint gy4 = (js2 + ((ft2 >= 8u && js2 < 3u) ? 1u : 0u)) * 4u;
#else
                    uint gy4 = (y2 >> 1u) * 4u;
#endif
                    [loop] for (uint x2 = 0u; x2 < BLOCK_X; ++x2)
                    {
                        float imp;
                        float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
                        float t = dot(p.rgb, v3) - mp3;
                        minT = min(minT, t);
                        maxT = max(maxT, t);
#if BLOCK_X == 4
                        uint gi = gy4 + x2;
                        g_AstcGrid[gi].x = asuint(t);
                        g_AstcGrid[gi].y = asuint(p.a - minA);
#elif BLOCK_X == 5
                        uint cs2 = (256u * x2 * 3u + 32u) >> 6u;
                        uint is2 = cs2 >> 4u, fs2 = cs2 & 15u;
                        uint gi = gy4 + is2 + ((fs2 >= 8u && is2 < 3u) ? 1u : 0u);
                        g_AstcGrid[gi].x = asuint(asfloat(g_AstcGrid[gi].x) + t);
                        g_AstcGrid[gi].y = asuint(asfloat(g_AstcGrid[gi].y) + (p.a - minA));
                        g_AstcGrid[gi].z = asuint(asfloat(g_AstcGrid[gi].z) + 1.0);
#else
                        uint gi = gy4 + (x2 >> 1u);
                        g_AstcGrid[gi].x = asuint(asfloat(g_AstcGrid[gi].x) + t);
                        g_AstcGrid[gi].y = asuint(asfloat(g_AstcGrid[gi].y) + (p.a - minA));
#endif
                    }
                }

                float spanR = maxT - minT;
                float invSpanR = (spanR > 1e-6) ? (1.0 / spanR) : 0.0;
                uint wBits0 = 0u, wBits1 = 0u;
                [loop] for (uint gi = 0u; gi < 16u; ++gi)
                {
#if BLOCK_X == 4
                    float tr = saturate((asfloat(g_AstcGrid[gi].x) - minT) * invSpanR);
                    float ta = saturate(asfloat(g_AstcGrid[gi].y) * invSpanA);
#elif BLOCK_X == 5
                    float invCnt = 1.0 / max(asfloat(g_AstcGrid[gi].z), 1.0);
                    float tr = saturate((asfloat(g_AstcGrid[gi].x) * invCnt - minT) * invSpanR);
                    float ta = saturate((asfloat(g_AstcGrid[gi].y) * invCnt) * invSpanA);
#else
                    float tr = saturate((asfloat(g_AstcGrid[gi].x) * 0.25 - minT) * invSpanR);
                    float ta = saturate((asfloat(g_AstcGrid[gi].y) * 0.25) * invSpanA);
#endif
                    uint kR = (tr < (1.0 / 3.0)) ? 0u : ((tr < (2.0 / 3.0)) ? 1u : 2u);
                    uint kA = (ta < (1.0 / 3.0)) ? 0u : ((ta < (2.0 / 3.0)) ? 1u : 2u);
                    uint pair = kR | (kA << 2u);
                    if (gi < 8u) wBits0 |= (pair << (gi * 4u));
                    else         wBits1 |= (pair << ((gi - 8u) * 4u));
                    g_AstcGrid[gi].x = kR * 32u;
                    g_AstcGrid[gi].y = kA * 32u;
                }

                float s1r = 0.0, s2r = 0.0, s1a = 0.0, s2a = 0.0;
                float3 b1r = 0.0;
                float b1a = 0.0;
                [loop] for (uint y3 = 0u; y3 < BLOCK_Y; ++y3)
                {
#if BLOCK_X == 5 || BLOCK_X == 8
                    const uint dpDs = (BLOCK_X == 5) ? 256u : 147u;
                    uint ct = (dpDs * y3 * 3u + 32u) >> 6u;
                    uint js = ct >> 4u, ft = ct & 15u;
                    uint js1 = min(js + 1u, 3u);
#endif
                    [loop] for (uint x3 = 0u; x3 < BLOCK_X; ++x3)
                    {
                        float wr, wa;
#if BLOCK_X == 4
                        uint gi = y3 * 4u + x3;
                        wr = (float)g_AstcGrid[gi].x * (1.0 / 64.0);
                        wa = (float)g_AstcGrid[gi].y * (1.0 / 64.0);
#else
                        uint cs = (dpDs * x3 * 3u + 32u) >> 6u;
                        uint is = cs >> 4u, fs = cs & 15u;
                        uint is1 = min(is + 1u, 3u);
                        uint w11 = (fs * ft + 8u) >> 4u;
                        uint w10 = ft - w11, w01 = fs - w11, w00 = 16u - fs - ft + w11;
                        uint r64 = (g_AstcGrid[js * 4u + is].x * w00
                            + g_AstcGrid[js * 4u + is1].x * w01
                            + g_AstcGrid[js1 * 4u + is].x * w10
                            + g_AstcGrid[js1 * 4u + is1].x * w11 + 8u) >> 4u;
                        uint a64 = (g_AstcGrid[js * 4u + is].y * w00
                            + g_AstcGrid[js * 4u + is1].y * w01
                            + g_AstcGrid[js1 * 4u + is].y * w10
                            + g_AstcGrid[js1 * 4u + is1].y * w11 + 8u) >> 4u;
                        wr = (float)r64 * (1.0 / 64.0);
                        wa = (float)a64 * (1.0 / 64.0);
#endif
                        float imp;
                        float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
                        float4 dp = p - meanP;
                        s1r += wr; s2r += wr * wr; b1r += dp.rgb * wr;
                        s1a += wa; s2a += wa * wa; b1a += dp.a * wa;
                    }
                }

                float4 r0 = float4(clamp(meanP.rgb + v3 * minT, 0.0, 255.0), minA);
                float4 r1 = float4(clamp(meanP.rgb + v3 * maxT, 0.0, 255.0), maxA);
                float a11r = s2r, a01r = s1r - s2r, a00r = fN - 2.0 * s1r + s2r;
                float detR = a00r * a11r - a01r * a01r;
                if (detR > 1e-4)
                {
                    float invR = 1.0 / detR;
                    r0.rgb = clamp(meanP.rgb - b1r * (s1r * invR), 0.0, 255.0);
                    r1.rgb = clamp(meanP.rgb + b1r * ((fN - s1r) * invR), 0.0, 255.0);
                }
                float a11a = s2a, a01a = s1a - s2a, a00a = fN - 2.0 * s1a + s2a;
                float detA = a00a * a11a - a01a * a01a;
                if (detA > 1e-4)
                {
                    float invA = 1.0 / detA;
                    r0.a = clamp(meanP.a - b1a * (s1a * invA), 0.0, 255.0);
                    r1.a = clamp(meanP.a + b1a * ((fN - s1a) * invA), 0.0, 255.0);
                }

                float4 uq0, uq1;
                bool swapped;
                AstcQuantizeEndpoints(r0, r1, effMode, ASTC_QUANT_128, 0u, uq0, uq1, swapped);
                uint wLo = 0u, wHi = 0u;
                uint ps0 = wBits0, ps1 = wBits1;
                [loop] for (uint g = 0u; g < 6u; ++g)
                {
                    uint t0 =  ps0        & 3u;
                    uint t1 = (ps0 >> 2u) & 3u;
                    uint t2 = (ps0 >> 4u) & 3u;
                    uint t3 = (ps0 >> 6u) & 3u;
                    uint t4 = (ps0 >> 8u) & 3u;
                    if (swapped) { t0 = 2u - t0; t1 = 2u - t1; t2 = 2u - t2; t3 = 2u - t3; t4 = 2u - t4; }
                    uint pk = AstcPack5Trits(t0, t1, t2, t3, t4);
                    if (g < 4u) wLo |= (pk << (g * 8u));
                    else        wHi |= (pk << ((g - 4u) * 8u));
                    ps0 = (ps0 >> 10u) | (ps1 << 22u);
                    ps1 =  ps1 >> 10u;
                }
                uint t30 = ps0 & 3u, t31 = (ps0 >> 2u) & 3u;
                if (swapped) { t30 = 2u - t30; t31 = 2u - t31; }
                wHi |= ((AstcPack5Trits(t30, t31, 0u, 0u, 0u) & 0xFu) << 16u);
                resultBlock = uint4(0u, 0u, AstcReverseBits32(wHi), AstcReverseBits32(wLo));
                AstcWriteBits128(resultBlock, 128u - 54u, 2u, 3u);
                AstcWriteBits128(resultBlock, 0u, 11u, 0x451u);
                AstcWriteBits128(resultBlock, 11u, 2u, 0u);
                AstcWriteBits128(resultBlock, 13u, 4u, ASTC_CEM_LDR_RGBA_DIRECT);
                [loop] for (uint ei = 0u; ei < 8u; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
                AstcEncodeBise(resultBlock, 17u, ASTC_QUANT_128, 8u);
                encodedDP = true;
            }
        }
    }
#endif // BLOCK_X == 4 || 5 || 8

    if (!encodedDP)
    {

    // 1-Plane 4D PCA via 4 power iterations on exact Pass-1 covariance
    float4 covR = float4(c00, c01, c02, c03);
    float4 covG = float4(c01, c11, c12, c13);
    float4 covB = float4(c02, c12, c22, c23);
    float4 covA = float4(c03, c13, c23, c33);
    float4 axis = ((preMaxC - preMinC) + 1e-4) * mask;
    [loop] for (uint pit = 0u; pit < 4u; ++pit)
    {
        float4 nv = float4(dot(covR, axis), dot(covG, axis), dot(covB, axis), dot(covA, axis));
        float nlSq = dot(nv, nv);
        if (nlSq > 1e-12) axis = nv * rsqrt(nlSq);
    }
    axis *= mask;
    float mp = dot(meanP, axis);

#if BLOCK_X == 4 && BLOCK_Y == 4
    // 4x4 1P: quantize endpoints first (Q16/Q8 have fine weights), then direct SWAR projection
    float minT = 1e30, maxT = -1e30;
    [loop] for (uint y2 = 0u; y2 < 4u; ++y2)
    {
        [loop] for (uint x2 = 0u; x2 < 4u; ++x2)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float t = dot(p, axis) - mp;
            minT = min(minT, t);
            maxT = max(maxT, t);
        }
    }
    float4 r0 = clamp(meanP + axis * minT, 0.0, 255.0);
    float4 r1 = clamp(meanP + axis * maxT, 0.0, 255.0);
    float4 uq0, uq1;
    bool swapped;
    AstcQuantizeEndpoints(r0, r1, effMode, ASTC_QUANT_192, 0u, uq0, uq1, swapped);
    float4 dir = (uq1 - uq0) * mask;
    float invD = 1.0 / max(dot(dir, dir), 1e-6);
    uint w0 = 0u, w1 = 0u;
    [loop] for (uint y3 = 0u; y3 < 4u; ++y3)
    {
        uint rowOff = y3 * 4u;
        [loop] for (uint x3 = 0u; x3 < 4u; ++x3)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            float t = saturate(dot((p - uq0) * mask, dir) * invD);
            uint wi = rowOff + x3;
            if (!hasAlpha)
            {
                uint k = min((uint)floor(t * 15.0 + 0.5), 15u);
                if (wi < 8u) w0 |= (k << (wi * 4u));
                else         w1 |= (k << ((wi - 8u) * 4u));
            }
            else
            {
                uint k = min((uint)floor(t * 7.0 + 0.5), 7u);
                uint bp = wi * 3u;
                if (bp < 32u) { w0 |= (k << bp); if (bp + 3u > 32u) w1 |= (k >> (32u - bp)); }
                else          { w1 |= (k << (bp - 32u)); }
            }
        }
    }
    uint4 blk = uint4(0u, 0u, AstcReverseBits32(w1), AstcReverseBits32(w0));
    AstcWriteBits128(blk, 0u, 11u, hasAlpha ? 0x053u : 0x242u);
    AstcWriteBits128(blk, 11u, 2u, 0u);
    AstcWriteBits128(blk, 13u, 4u, hasAlpha ? ASTC_CEM_LDR_RGBA_DIRECT : ASTC_CEM_LDR_RGB_DIRECT);
    uint epCnt = hasAlpha ? 8u : 6u;
    [loop] for (uint ei = 0u; ei < epCnt; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
    AstcEncodeBise(blk, 17u, ASTC_QUANT_192, epCnt);
    resultBlock = blk;

#elif BLOCK_X == 5 && BLOCK_Y == 5
    // Conditional exact 2-Partition 5x5 Q2 (0x0E1, 25 1-bit weights, epQ 24, CEM 13/12) for high off-axis variance RGBA blocks
    bool encoded2P = false;
    float eig4 = dot(axis, float4(dot(covR, axis), dot(covG, axis), dot(covB, axis), dot(covA, axis)));
    float offAxisVar = max(0.0, (c00 + c11 + c22 + (hasAlpha ? c33 : 0.0)) - eig4);
    if (hasAlpha && !useAlphaW && offAxisVar > 500.0)
    {
        uint mask25 = 0u;
        [loop] for (uint y2p = 0u; y2p < 5u; ++y2p)
        {
            uint rowOff = y2p * 5u;
            [loop] for (uint x2p = 0u; x2p < 5u; ++x2p)
            {
                float imp;
                float4 p = AstcFetchWorkingPixel(baseX, baseY, x2p, y2p, effMode, imp);
                if (dot(p, axis) - mp >= 0.0) mask25 |= (1u << (rowOff + x2p));
            }
        }
        uint bestIdx = 0u;
        uint bestDiff = 99u;
        [loop] for (uint si = 0u; si < 16u; ++si)
        {
            uint d = countbits((mask25 ^ kAstc5x5PartTable[si].x) & 0x1FFFFFFu);
            d = min(d, 25u - d);
            if (d < bestDiff) { bestDiff = d; bestIdx = si; }
        }
        if (bestDiff <= 5u)
        {
            uint pmask = kAstc5x5PartTable[bestIdx].x;
            uint pseed = kAstc5x5PartTable[bestIdx].y;
            float4 pSum0 = 0.0, pSum1 = 0.0;
            float pCnt0 = 0.0, pCnt1 = 0.0;
            [loop] for (uint y2p = 0u; y2p < 5u; ++y2p)
            {
                uint rowOff = y2p * 5u;
                [loop] for (uint x2p = 0u; x2p < 5u; ++x2p)
                {
                    float imp;
                    float4 p = AstcFetchWorkingPixel(baseX, baseY, x2p, y2p, effMode, imp);
                    if (((pmask >> (rowOff + x2p)) & 1u) == 0u) { pSum0 += p; pCnt0 += 1.0; }
                    else                                        { pSum1 += p; pCnt1 += 1.0; }
                }
            }
            if (pCnt0 >= 1.0 && pCnt1 >= 1.0)
            {
                float4 pm0 = pSum0 * (1.0 / pCnt0);
                float4 pm1 = pSum1 * (1.0 / pCnt1);
                float mp0 = dot(pm0, axis);
                float mp1 = dot(pm1, axis);

                uint wBits = 0u;
                float4 s0_0 = 0.0, s1_0 = 0.0, s0_1 = 0.0, s1_1 = 0.0;
                float n0_0 = 0.0, n1_0 = 0.0, n0_1 = 0.0, n1_1 = 0.0;
                [loop] for (uint y3p = 0u; y3p < 5u; ++y3p)
                {
                    uint rowOff = y3p * 5u;
                    [loop] for (uint x3p = 0u; x3p < 5u; ++x3p)
                    {
                        uint bitIdx = rowOff + x3p;
                        float imp;
                        float4 p = AstcFetchWorkingPixel(baseX, baseY, x3p, y3p, effMode, imp);
                        uint pt = (pmask >> bitIdx) & 1u;
                        float t = dot(p, axis);
                        if (pt == 0u)
                        {
                            if (t >= mp0) { wBits |= (1u << bitIdx); s1_0 += p; n1_0 += 1.0; }
                            else          { s0_0 += p; n0_0 += 1.0; }
                        }
                        else
                        {
                            if (t >= mp1) { wBits |= (1u << bitIdx); s1_1 += p; n1_1 += 1.0; }
                            else          { s0_1 += p; n0_1 += 1.0; }
                        }
                    }
                }
                float4 pe0_0 = (n0_0 > 0.5) ? (s0_0 * (1.0 / n0_0)) : pm0;
                float4 pe1_0 = (n1_0 > 0.5) ? (s1_0 * (1.0 / n1_0)) : pm0;
                float4 pe0_1 = (n0_1 > 0.5) ? (s0_1 * (1.0 / n0_1)) : pm1;
                float4 pe1_1 = (n1_1 > 0.5) ? (s1_1 * (1.0 / n1_1)) : pm1;

                if ((pe1_0.x - pe0_0.x) + (pe1_0.y - pe0_0.y) + (pe1_0.z - pe0_0.z) < 0.0)
                {
                    float4 tmp = pe0_0; pe0_0 = pe1_0; pe1_0 = tmp;
                    wBits ^= (~pmask & 0x1FFFFFFu);
                }
                if ((pe1_1.x - pe0_1.x) + (pe1_1.y - pe0_1.y) + (pe1_1.z - pe0_1.z) < 0.0)
                {
                    float4 tmp = pe0_1; pe0_1 = pe1_1; pe1_1 = tmp;
                    wBits ^= (pmask & 0x1FFFFFFu);
                }

                uint4 b0_p0 = (uint4)clamp(floor(pe0_0 + 0.5), 0.0, 255.0);
                uint4 b1_p0 = (uint4)clamp(floor(pe1_0 + 0.5), 0.0, 255.0);
                uint4 b0_p1 = (uint4)clamp(floor(pe0_1 + 0.5), 0.0, 255.0);
                uint4 b1_p1 = (uint4)clamp(floor(pe1_1 + 0.5), 0.0, 255.0);

                int4 d_p0 = (int4)b1_p0 - (int4)b0_p0;
                int4 d_p1 = (int4)b1_p1 - (int4)b0_p1;
                bool boOk = (d_p0.x + d_p0.y + d_p0.z >= 0) && (d_p1.x + d_p1.y + d_p1.z >= 0)
                    && (d_p0.x >= -32 && d_p0.x <= 31) && (d_p0.y >= -32 && d_p0.y <= 31) && (d_p0.z >= -32 && d_p0.z <= 31) && (d_p0.w >= -32 && d_p0.w <= 31)
                    && (d_p1.x >= -32 && d_p1.x <= 31) && (d_p1.y >= -32 && d_p1.y <= 31) && (d_p1.z >= -32 && d_p1.z <= 31) && (d_p1.w >= -32 && d_p1.w <= 31);

                if (boOk)
                {
                    [loop] for (uint pt = 0u; pt < 2u; ++pt)
                    {
                        uint4 bv = (pt == 0u) ? b0_p0 : b0_p1;
                        int4 dv = (pt == 0u) ? d_p0 : d_p1;
                        int sdSum = 0;
                        uint baseOff = pt * 8u;
                        [loop] for (uint ch = 0u; ch < 4u; ++ch)
                        {
                            uint bc = (ch == 0u) ? bv.x : ((ch == 1u) ? bv.y : ((ch == 2u) ? bv.z : bv.w));
                            int dc = (ch == 0u) ? dv.x : ((ch == 1u) ? dv.y : ((ch == 2u) ? dv.z : dv.w));
                            uint raw0 = (bc & 0x7Fu) << 1u;
                            uint raw1 = (bc & 0x80u) | ((((uint)dc) & 0x3Fu) << 1u);
                            uint uq0_unused = 0u, uq1 = 0u;
                            uint k0 = AstcQuantizeColor(raw0, ASTC_QUANT_24, uq0_unused);
                            uint k1 = AstcQuantizeColor(raw1, ASTC_QUANT_24, uq1);
                            if ((bc < 128u && uq1 >= 128u) || (bc >= 128u && uq1 < 128u))
                            {
                                k1 = (bc < 128u) ? 22u : 23u;
                                uq1 = (bc < 128u) ? 121u : 134u;
                            }
                            AstcSetBiseVal(baseOff + ch * 2u,      k0);
                            AstcSetBiseVal(baseOff + ch * 2u + 1u, k1);
                            if (ch < 3u)
                            {
                                int sd = (int)((uq1 >> 1u) & 0x3Fu);
                                if (sd >= 32) sd -= 64;
                                sdSum += sd;
                            }
                        }
                        if (sdSum < 0) boOk = false;
                    }
                }

                uint cem2P = boOk ? 13u : 12u;
                if (!boOk)
                {
                    [loop] for (uint pt = 0u; pt < 2u; ++pt)
                    {
                        uint4 q0 = (pt == 0u) ? b0_p0 : b0_p1;
                        uint4 q1 = (pt == 0u) ? b1_p0 : b1_p1;
                        uint u0r = 0u, u0g = 0u, u0b = 0u, u0a = 0u;
                        uint u1r = 0u, u1g = 0u, u1b = 0u, u1a = 0u;
                        uint k0r = AstcQuantizeColor(q0.x, ASTC_QUANT_24, u0r);
                        uint k1r = AstcQuantizeColor(q1.x, ASTC_QUANT_24, u1r);
                        uint k0g = AstcQuantizeColor(q0.y, ASTC_QUANT_24, u0g);
                        uint k1g = AstcQuantizeColor(q1.y, ASTC_QUANT_24, u1g);
                        uint k0b = AstcQuantizeColor(q0.z, ASTC_QUANT_24, u0b);
                        uint k1b = AstcQuantizeColor(q1.z, ASTC_QUANT_24, u1b);
                        uint k0a = AstcQuantizeColor(q0.w, ASTC_QUANT_24, u0a);
                        uint k1a = AstcQuantizeColor(q1.w, ASTC_QUANT_24, u1a);
                        if ((u0r + u0g + u0b) > (u1r + u1g + u1b))
                        {
                            uint tk;
                            tk = k0r; k0r = k1r; k1r = tk;
                            tk = k0g; k0g = k1g; k1g = tk;
                            tk = k0b; k0b = k1b; k1b = tk;
                            tk = k0a; k0a = k1a; k1a = tk;
                            wBits ^= (pt == 0u) ? (~pmask & 0x1FFFFFFu) : (pmask & 0x1FFFFFFu);
                        }
                        uint baseOff = pt * 8u;
                        AstcSetBiseVal(baseOff + 0u, k0r); AstcSetBiseVal(baseOff + 1u, k1r);
                        AstcSetBiseVal(baseOff + 2u, k0g); AstcSetBiseVal(baseOff + 3u, k1g);
                        AstcSetBiseVal(baseOff + 4u, k0b); AstcSetBiseVal(baseOff + 5u, k1b);
                        AstcSetBiseVal(baseOff + 6u, k0a); AstcSetBiseVal(baseOff + 7u, k1a);
                    }
                }

                uint4 blk2P = uint4(0u, 0u, 0u, AstcReverseBits32(wBits));
                AstcWriteBits128(blk2P, 0u, 11u, 0x0E1u);
                AstcWriteBits128(blk2P, 11u, 2u, 1u);
                AstcWriteBits128(blk2P, 13u, 10u, pseed);
                AstcWriteBits128(blk2P, 23u, 6u, cem2P << 2u);
                AstcEncodeBise(blk2P, 29u, ASTC_QUANT_24, 16u);
                resultBlock = blk2P;
                encoded2P = true;
            }
        }
    }

    if (!encoded2P)
    {
    // 5x5 1P: 5x5 Q4 (0x0E2, epQ 256/192) or high-span RGB 5x5 Q8 (0x0F3, epQ 64) + LS endpoints
    float minT = 1e30, maxT = -1e30;
    [loop] for (uint y2 = 0u; y2 < 5u; ++y2)
    {
        [loop] for (uint x2 = 0u; x2 < 5u; ++x2)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float t = dot(p, axis) - mp;
            minT = min(minT, t);
            maxT = max(maxT, t);
        }
    }
    float span = maxT - minT;
    float invSpan = (span > 1e-6) ? (1.0 / span) : 0.0;
    bool useQ8 = (!hasAlpha && span > 90.0);

    uint w0 = 0u, w1 = 0u, w2 = 0u;
    float sumW_rgb = 0.0, s1_rgb = 0.0, s2_rgb = 0.0, s1_a = 0.0, s2_a = 0.0;
    float4 sumDp = 0.0, b1 = 0.0;
    [loop] for (uint y3 = 0u; y3 < 5u; ++y3)
    {
        uint rowOff = y3 * 5u;
        [loop] for (uint x3 = 0u; x3 < 5u; ++x3)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            float t = saturate((dot(p, axis) - mp - minT) * invSpan);
            uint wi = rowOff + x3;
            float wf;
            if (!useQ8)
            {
                uint k = min((uint)floor(t * 4.0), 3u);
                if (wi < 16u) w0 |= (k << (wi * 2u));
                else          w1 |= (k << ((wi - 16u) * 2u));
                wf = (k == 0u) ? 0.0 : ((k == 1u) ? (21.0 / 64.0) : ((k == 2u) ? (43.0 / 64.0) : 1.0));
            }
            else
            {
                uint k = min((uint)floor(t * 7.0 + 0.5), 7u);
                uint bp = wi * 3u;
                if (bp < 32u)      { w0 |= (k << bp); if (bp + 3u > 32u) w1 |= (k >> (32u - bp)); }
                else if (bp < 64u) { w1 |= (k << (bp - 32u)); if (bp + 3u > 64u) w2 |= (k >> (64u - bp)); }
                else               { w2 |= (k << (bp - 64u)); }
                uint uq = (k << 3u) | k; uq += (uq > 32u) ? 1u : 0u;
                wf = (float)uq * (1.0 / 64.0);
            }
            float4 wDp = (p - preMeanP) * chImp;
            float wRgb = chImp.x;
            sumDp += wDp; sumW_rgb += wRgb;
            float wRgbW = wRgb * wf;
            s1_rgb += wRgbW; s2_rgb += wRgbW * wf;
            s1_a += wf; s2_a += wf * wf;
            b1 += wDp * wf;
        }
    }
    float4 b0 = sumDp - b1;
    float a11r = s2_rgb, a01r = s1_rgb - s2_rgb, a00r = sumW_rgb - 2.0 * s1_rgb + s2_rgb;
    float a11a = s2_a,   a01a = s1_a   - s2_a,   a00a = 25.0     - 2.0 * s1_a   + s2_a;
    float4 r0 = clamp(meanP + axis * minT, 0.0, 255.0);
    float4 r1 = clamp(meanP + axis * maxT, 0.0, 255.0);
    float detR = a00r * a11r - a01r * a01r;
    if (detR > 1e-4)
    {
        float invDetR = 1.0 / detR;
        r0.rgb = clamp(preMeanP.rgb + (a11r * b0.rgb - a01r * b1.rgb) * invDetR, 0.0, 255.0);
        r1.rgb = clamp(preMeanP.rgb + (a00r * b1.rgb - a01r * b0.rgb) * invDetR, 0.0, 255.0);
    }
    float detA = a00a * a11a - a01a * a01a;
    if (hasAlpha && detA > 1e-4)
    {
        float invDetA = 1.0 / detA;
        r0.a = clamp(preMeanP.a + (a11a * b0.a - a01a * b1.a) * invDetA, 0.0, 255.0);
        r1.a = clamp(preMeanP.a + (a00a * b1.a - a01a * b0.a) * invDetA, 0.0, 255.0);
    }
    uint epQ = useQ8 ? ASTC_QUANT_64 : (hasAlpha ? ASTC_QUANT_192 : ASTC_QUANT_256);
    float4 uq0, uq1;
    bool swapped;
    AstcQuantizeEndpoints(r0, r1, effMode, epQ, 0u, uq0, uq1, swapped);
    uint4 blk;
    if (!useQ8)
    {
        if (swapped) { w0 ^= 0xFFFFFFFFu; w1 ^= 0x0003FFFFu; }
        blk = uint4(0u, 0u, AstcReverseBits32(w1), AstcReverseBits32(w0));
        AstcWriteBits128(blk, 0u, 11u, 0x0E2u);
    }
    else
    {
        if (swapped) { w0 ^= 0xFFFFFFFFu; w1 ^= 0xFFFFFFFFu; w2 ^= 0x000007FFu; }
        blk = uint4(0u, AstcReverseBits32(w2), AstcReverseBits32(w1), AstcReverseBits32(w0));
        AstcWriteBits128(blk, 0u, 11u, 0x0F3u);
    }
    AstcWriteBits128(blk, 11u, 2u, 0u);
    AstcWriteBits128(blk, 13u, 4u, hasAlpha ? ASTC_CEM_LDR_RGBA_DIRECT : ASTC_CEM_LDR_RGB_DIRECT);
    uint epCnt = hasAlpha ? 8u : 6u;
    [loop] for (uint ei = 0u; ei < epCnt; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
    AstcEncodeBise(blk, 17u, epQ, epCnt);
    resultBlock = blk;
    }

#elif BLOCK_X == 8 && BLOCK_Y == 8
    // 8x8 1P: 5x5 Q6 (RGB, 0x0E3, epQ 192) or 5x5 Q4 (RGBA, 0x0E2, epQ 192) + LS endpoints
    [loop] for (uint ci = 0u; ci < 25u; ++ci)
    {
        g_AstcGrid[ci].x = asuint(0.0);
        g_AstcGrid[ci].y = asuint(0.0);
    }
    float minT = 1e30, maxT = -1e30;
    [loop] for (uint y2 = 0u; y2 < 8u; ++y2)
    {
        uint ct = (147u * y2 * 4u + 32u) >> 6u;
        uint js = ct >> 4u, ft = ct & 15u;
        [loop] for (uint x2 = 0u; x2 < 8u; ++x2)
        {
            uint cs = (147u * x2 * 4u + 32u) >> 6u;
            uint is = cs >> 4u, fs = cs & 15u;
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float t = dot(p, axis) - mp;
            minT = min(minT, t);
            maxT = max(maxT, t);
            float f00 = (float)((16u - fs) * (16u - ft));
            float f01 = (float)(fs * (16u - ft));
            float f10 = (float)((16u - fs) * ft);
            float f11 = (float)(fs * ft);
            uint i00 = js * 5u + is;
            g_AstcGrid[i00].x = asuint(asfloat(g_AstcGrid[i00].x) + t * f00);
            g_AstcGrid[i00].y = asuint(asfloat(g_AstcGrid[i00].y) + f00);
            if (is < 4u)
            {
                g_AstcGrid[i00 + 1u].x = asuint(asfloat(g_AstcGrid[i00 + 1u].x) + t * f01);
                g_AstcGrid[i00 + 1u].y = asuint(asfloat(g_AstcGrid[i00 + 1u].y) + f01);
            }
            if (js < 4u)
            {
                g_AstcGrid[i00 + 5u].x = asuint(asfloat(g_AstcGrid[i00 + 5u].x) + t * f10);
                g_AstcGrid[i00 + 5u].y = asuint(asfloat(g_AstcGrid[i00 + 5u].y) + f10);
            }
            if (is < 4u && js < 4u)
            {
                g_AstcGrid[i00 + 6u].x = asuint(asfloat(g_AstcGrid[i00 + 6u].x) + t * f11);
                g_AstcGrid[i00 + 6u].y = asuint(asfloat(g_AstcGrid[i00 + 6u].y) + f11);
            }
        }
    }
    float span = maxT - minT;
    float invSpan = (span > 1e-6) ? (1.0 / span) : 0.0;
    [loop] for (uint gi = 0u; gi < 25u; ++gi)
    {
        float t = saturate((asfloat(g_AstcGrid[gi].x) / max(asfloat(g_AstcGrid[gi].y), 1e-6) - minT) * invSpan);
        uint k, uq;
        if (!hasAlpha)
        {
            k = min((uint)floor(t * 5.0 + 0.5), 5u);
            uq = (k == 0u) ? 0u : ((k == 1u) ? 12u : ((k == 2u) ? 25u : ((k == 3u) ? 39u : ((k == 4u) ? 52u : 64u))));
        }
        else
        {
            k = min((uint)floor(t * 4.0), 3u);
            uq = (k == 0u) ? 0u : ((k == 1u) ? 21u : ((k == 2u) ? 43u : 64u));
        }
        g_AstcGrid[gi].x = uq;
        g_AstcGrid[gi].y = k;
    }
    float sumW_rgb = 0.0, s1_rgb = 0.0, s2_rgb = 0.0, s1_a = 0.0, s2_a = 0.0;
    float4 sumDp = 0.0, b1 = 0.0;
    [loop] for (uint y3 = 0u; y3 < 8u; ++y3)
    {
        uint ct = (147u * y3 * 4u + 32u) >> 6u;
        uint js = ct >> 4u, ft = ct & 15u;
        uint js1 = min(js + 1u, 4u);
        [loop] for (uint x3 = 0u; x3 < 8u; ++x3)
        {
            uint cs = (147u * x3 * 4u + 32u) >> 6u;
            uint is = cs >> 4u, fs = cs & 15u;
            uint is1 = min(is + 1u, 4u);
            uint w11 = (fs * ft + 8u) >> 4u;
            uint w10 = ft - w11, w01 = fs - w11, w00 = 16u - fs - ft + w11;
            uint w64 = (g_AstcGrid[js * 5u + is].x * w00
                + g_AstcGrid[js * 5u + is1].x * w01
                + g_AstcGrid[js1 * 5u + is].x * w10
                + g_AstcGrid[js1 * 5u + is1].x * w11 + 8u) >> 4u;
            float wf = (float)w64 * (1.0 / 64.0);
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            float4 wDp = (p - preMeanP) * chImp;
            float wRgb = chImp.x;
            sumDp += wDp; sumW_rgb += wRgb;
            float wRgbW = wRgb * wf;
            s1_rgb += wRgbW; s2_rgb += wRgbW * wf;
            s1_a += wf; s2_a += wf * wf;
            b1 += wDp * wf;
        }
    }
    float4 b0 = sumDp - b1;
    float a11r = s2_rgb, a01r = s1_rgb - s2_rgb, a00r = sumW_rgb - 2.0 * s1_rgb + s2_rgb;
    float a11a = s2_a,   a01a = s1_a   - s2_a,   a00a = 64.0     - 2.0 * s1_a   + s2_a;
    float4 r0 = clamp(meanP + axis * minT, 0.0, 255.0);
    float4 r1 = clamp(meanP + axis * maxT, 0.0, 255.0);
    float detR = a00r * a11r - a01r * a01r;
    if (detR > 1e-4)
    {
        float invDetR = 1.0 / detR;
        r0.rgb = clamp(preMeanP.rgb + (a11r * b0.rgb - a01r * b1.rgb) * invDetR, 0.0, 255.0);
        r1.rgb = clamp(preMeanP.rgb + (a00r * b1.rgb - a01r * b0.rgb) * invDetR, 0.0, 255.0);
    }
    float detA = a00a * a11a - a01a * a01a;
    if (hasAlpha && detA > 1e-4)
    {
        float invDetA = 1.0 / detA;
        r0.a = clamp(preMeanP.a + (a11a * b0.a - a01a * b1.a) * invDetA, 0.0, 255.0);
        r1.a = clamp(preMeanP.a + (a00a * b1.a - a01a * b0.a) * invDetA, 0.0, 255.0);
    }
    float4 uq0, uq1;
    bool swapped;
    AstcQuantizeEndpoints(r0, r1, effMode, ASTC_QUANT_192, 0u, uq0, uq1, swapped);
    uint4 blk;
    if (!hasAlpha)
    {
        [loop] for (uint gi = 0u; gi < 25u; ++gi)
        {
            uint k = swapped ? (5u - g_AstcGrid[gi].y) : g_AstcGrid[gi].y;
            uint code6 = (k < 3u) ? (k << 1u) : (((5u - k) << 1u) | 1u);
            AstcSetBiseVal(gi, code6);
        }
        uint4 revW = uint4(0u, 0u, 0u, 0u);
        AstcEncodeBise(revW, 0u, ASTC_QUANT_6, 25u);
        blk = uint4(0u, AstcReverseBits32(revW.z), AstcReverseBits32(revW.y), AstcReverseBits32(revW.x));
        AstcWriteBits128(blk, 0u, 11u, 0x0E3u);
    }
    else
    {
        uint w0 = 0u, w1 = 0u;
        [loop] for (uint gi = 0u; gi < 25u; ++gi)
        {
            uint k = swapped ? (3u - g_AstcGrid[gi].y) : g_AstcGrid[gi].y;
            if (gi < 16u) w0 |= (k << (gi * 2u));
            else          w1 |= (k << ((gi - 16u) * 2u));
        }
        blk = uint4(0u, 0u, AstcReverseBits32(w1), AstcReverseBits32(w0));
        AstcWriteBits128(blk, 0u, 11u, 0x0E2u);
    }
    AstcWriteBits128(blk, 11u, 2u, 0u);
    AstcWriteBits128(blk, 13u, 4u, hasAlpha ? ASTC_CEM_LDR_RGBA_DIRECT : ASTC_CEM_LDR_RGB_DIRECT);
    uint epCnt = hasAlpha ? 8u : 6u;
    [loop] for (uint ei = 0u; ei < epCnt; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
    AstcEncodeBise(blk, 17u, ASTC_QUANT_192, epCnt);
    resultBlock = blk;

#elif BLOCK_X == 10 && BLOCK_Y == 10
    // 10x10 1P: 5-candidate adaptive grid selector (7x9 Q2, 9x7 Q2, 9x4 Q4, 4x9 Q4, 5x5 Q4; zero ASTC_QUANT_48)
    // Pass 2: fetch 100 texels once, pack 1D projections as signed 16-bit fixed-point (scale 32) into g_AstcGrid[0..24].xy
    [loop] for (uint ci0 = 0u; ci0 < 25u; ++ci0)
    {
        g_AstcGrid[ci0].x = 0u;
        g_AstcGrid[ci0].y = 0u;
    }
    float minT = 1e30, maxT = -1e30;
    [loop] for (uint y2 = 0u; y2 < 10u; ++y2)
    {
        uint row10 = y2 * 10u;
        [loop] for (uint x2 = 0u; x2 < 10u; ++x2)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float t = dot(p, axis) - mp;
            minT = min(minT, t);
            maxT = max(maxT, t);
            uint idx = row10 + x2;
            uint slot = idx >> 2u;
            uint q16 = ((uint)(int)clamp(floor(t * 32.0 + 0.5), -32767.0, 32767.0)) & 0xFFFFu;
            uint shift16 = (idx & 1u) * 16u;
            if ((idx & 2u) == 0u) g_AstcGrid[slot].x |= (q16 << shift16);
            else                  g_AstcGrid[slot].y |= (q16 << shift16);
        }
    }
    float spanT = maxT - minT;
    float invSpanT = (spanT > 1e-6) ? (1.0 / spanT) : 0.0;

    // Score 5 verified Q2/Q4 grids in pure ALU without extra texture reads or scratch arrays:
    // 0: 7x9 Q2 (0x724, Q64/Q256), 1: 9x7 Q2 (0x364, Q64/Q256),
    // 2: 9x4 Q4 (0x0C6, Q24/Q80),  3: 4x9 Q4 (0x0CA, Q24/Q80), 4: 5x5 Q4 (0x0E2, Q192/Q256)
    uint bestCi = 0u;
    float bestSc = -1.0;
    uint bestW0 = 0u, bestW1 = 0u, bestW2 = 0u;
    [loop] for (uint ci = 0u; ci < 5u; ++ci)
    {
        uint gw = (ci == 0u) ? 7u : ((ci == 1u || ci == 2u) ? 9u : ((ci == 3u) ? 4u : 5u));
        uint gh = (ci == 0u || ci == 3u) ? 9u : ((ci == 1u) ? 7u : ((ci == 2u) ? 4u : 5u));
        bool isQ4 = (ci >= 2u);
        uint tw0 = 0u, tw1 = 0u, tw2 = 0u;

        // Quantize each grid node directly from its mapped texels into scalar bitmasks tw0..tw2
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            uint yEst = (gy * 9u) / (gh - 1u);
            uint yLo = (yEst > 1u) ? (yEst - 1u) : 0u;
            uint yHi = min(yEst + 2u, 9u);
            [loop] for (uint gx = 0u; gx < gw; ++gx)
            {
                uint xEst = (gx * 9u) / (gw - 1u);
                uint xLo = (xEst > 1u) ? (xEst - 1u) : 0u;
                uint xHi = min(xEst + 2u, 9u);
                float nSum = 0.0, nCnt = 0.0;
                [loop] for (uint py = yLo; py <= yHi; ++py)
                {
                    uint ct = (114u * py * (gh - 1u) + 32u) >> 6u;
                    uint js = ct >> 4u, ft = ct & 15u;
                    uint mgy = js + ((ft >= 8u && js + 1u < gh) ? 1u : 0u);
                    if (mgy != gy) continue;
                    uint row10 = py * 10u;
                    [loop] for (uint px = xLo; px <= xHi; ++px)
                    {
                        uint cs = (114u * px * (gw - 1u) + 32u) >> 6u;
                        uint is = cs >> 4u, fs = cs & 15u;
                        uint mgx = is + ((fs >= 8u && is + 1u < gw) ? 1u : 0u);
                        if (mgx != gx) continue;
                        uint idx = row10 + px;
                        uint slot = idx >> 2u;
                        uint pk = ((idx & 2u) == 0u) ? g_AstcGrid[slot].x : g_AstcGrid[slot].y;
                        uint h16 = ((idx & 1u) == 0u) ? (pk & 0xFFFFu) : (pk >> 16u);
                        float pt = (float)((int)(h16 << 16u) >> 16) * (1.0 / 32.0);
                        nSum += pt;
                        nCnt += 1.0;
                    }
                }
                uint gi = gy * gw + gx;
                if (!isQ4)
                {
                    if (nSum >= 0.0)
                    {
                        if (gi < 32u) tw0 |= (1u << (gi & 31u));
                        else          tw1 |= (1u << ((gi - 32u) & 31u));
                    }
                }
                else
                {
                    float tNorm = saturate((nSum / max(nCnt, 1.0) - minT) * invSpanT);
                    uint k = min((uint)floor(tNorm * 4.0), 3u);
                    if (gi < 16u)      tw0 |= (k << ((gi & 15u) * 2u));
                    else if (gi < 32u) tw1 |= (k << (((gi - 16u) & 15u) * 2u));
                    else               tw2 |= (k << (((gi - 32u) & 15u) * 2u));
                }
            }
        }

        // Compute 1D explained variance for candidate ci
        float cs1 = 0.0, cs2 = 0.0, cb1 = 0.0;
        [loop] for (uint py = 0u; py < 10u; ++py)
        {
            uint ct = (114u * py * (gh - 1u) + 32u) >> 6u;
            uint js = ct >> 4u, ft = ct & 15u;
            uint js1 = min(js + 1u, gh - 1u);
            uint row10 = py * 10u;
            [loop] for (uint px = 0u; px < 10u; ++px)
            {
                uint cs = (114u * px * (gw - 1u) + 32u) >> 6u;
                uint is = cs >> 4u, fs = cs & 15u;
                uint is1 = min(is + 1u, gw - 1u);
                uint w11 = (fs * ft + 8u) >> 4u;
                uint w10 = ft - w11, w01 = fs - w11, w00 = 16u - fs - ft + w11;
                uint i00 = js * gw + is, i01 = js * gw + is1, i10 = js1 * gw + is, i11 = js1 * gw + is1;
                float wf;
                if (!isQ4)
                {
                    uint b00 = ((i00 < 32u) ? (tw0 >> (i00 & 31u)) : (tw1 >> ((i00 - 32u) & 31u))) & 1u;
                    uint b01 = ((i01 < 32u) ? (tw0 >> (i01 & 31u)) : (tw1 >> ((i01 - 32u) & 31u))) & 1u;
                    uint b10 = ((i10 < 32u) ? (tw0 >> (i10 & 31u)) : (tw1 >> ((i10 - 32u) & 31u))) & 1u;
                    uint b11 = ((i11 < 32u) ? (tw0 >> (i11 & 31u)) : (tw1 >> ((i11 - 32u) & 31u))) & 1u;
                    wf = (float)(b00 * w00 + b01 * w01 + b10 * w10 + b11 * w11) * (1.0 / 16.0);
                }
                else
                {
                    uint k00 = ((i00 < 16u) ? (tw0 >> ((i00 & 15u) * 2u)) : ((i00 < 32u) ? (tw1 >> (((i00 - 16u) & 15u) * 2u)) : (tw2 >> (((i00 - 32u) & 15u) * 2u)))) & 3u;
                    uint k01 = ((i01 < 16u) ? (tw0 >> ((i01 & 15u) * 2u)) : ((i01 < 32u) ? (tw1 >> (((i01 - 16u) & 15u) * 2u)) : (tw2 >> (((i01 - 32u) & 15u) * 2u)))) & 3u;
                    uint k10 = ((i10 < 16u) ? (tw0 >> ((i10 & 15u) * 2u)) : ((i10 < 32u) ? (tw1 >> (((i10 - 16u) & 15u) * 2u)) : (tw2 >> (((i10 - 32u) & 15u) * 2u)))) & 3u;
                    uint k11 = ((i11 < 16u) ? (tw0 >> ((i11 & 15u) * 2u)) : ((i11 < 32u) ? (tw1 >> (((i11 - 16u) & 15u) * 2u)) : (tw2 >> (((i11 - 32u) & 15u) * 2u)))) & 3u;
                    uint u00 = (k00 == 0u) ? 0u : ((k00 == 1u) ? 21u : ((k00 == 2u) ? 43u : 64u));
                    uint u01 = (k01 == 0u) ? 0u : ((k01 == 1u) ? 21u : ((k01 == 2u) ? 43u : 64u));
                    uint u10 = (k10 == 0u) ? 0u : ((k10 == 1u) ? 21u : ((k10 == 2u) ? 43u : 64u));
                    uint u11 = (k11 == 0u) ? 0u : ((k11 == 1u) ? 21u : ((k11 == 2u) ? 43u : 64u));
                    uint w64 = (u00 * w00 + u01 * w01 + u10 * w10 + u11 * w11 + 8u) >> 4u;
                    wf = (float)w64 * (1.0 / 64.0);
                }
                uint idx = row10 + px;
                uint slot = idx >> 2u;
                uint pk = ((idx & 2u) == 0u) ? g_AstcGrid[slot].x : g_AstcGrid[slot].y;
                uint h16 = ((idx & 1u) == 0u) ? (pk & 0xFFFFu) : (pk >> 16u);
                float pt = (float)((int)(h16 << 16u) >> 16) * (1.0 / 32.0);
                cs1 += wf; cs2 += wf * wf; cb1 += pt * wf;
            }
        }
        float sc = (cb1 * cb1) / max(cs2 - cs1 * cs1 * 0.01, 1e-6);
        if (sc > bestSc)
        {
            bestSc = sc;
            bestCi = ci;
            bestW0 = tw0;
            bestW1 = tw1;
            bestW2 = tw2;
        }
    }

    // Pass 3: closed-form LS endpoints for the winning grid candidate
    uint bgw = (bestCi == 0u) ? 7u : ((bestCi == 1u || bestCi == 2u) ? 9u : ((bestCi == 3u) ? 4u : 5u));
    uint bgh = (bestCi == 0u || bestCi == 3u) ? 9u : ((bestCi == 1u) ? 7u : ((bestCi == 2u) ? 4u : 5u));
    bool bestIsQ4 = (bestCi >= 2u);
    float sumW_rgb = 0.0, s1_rgb = 0.0, s2_rgb = 0.0, s1_a = 0.0, s2_a = 0.0;
    float4 sumDp = 0.0, b1 = 0.0;
    [loop] for (uint y3 = 0u; y3 < 10u; ++y3)
    {
        uint ct = (114u * y3 * (bgh - 1u) + 32u) >> 6u;
        uint js = ct >> 4u, ft = ct & 15u;
        uint js1 = min(js + 1u, bgh - 1u);
        [loop] for (uint x3 = 0u; x3 < 10u; ++x3)
        {
            uint cs = (114u * x3 * (bgw - 1u) + 32u) >> 6u;
            uint is = cs >> 4u, fs = cs & 15u;
            uint is1 = min(is + 1u, bgw - 1u);
            uint w11 = (fs * ft + 8u) >> 4u;
            uint w10 = ft - w11, w01 = fs - w11, w00 = 16u - fs - ft + w11;
            uint i00 = js * bgw + is, i01 = js * bgw + is1, i10 = js1 * bgw + is, i11 = js1 * bgw + is1;
            float wf;
            if (!bestIsQ4)
            {
                uint b00 = ((i00 < 32u) ? (bestW0 >> (i00 & 31u)) : (bestW1 >> ((i00 - 32u) & 31u))) & 1u;
                uint b01 = ((i01 < 32u) ? (bestW0 >> (i01 & 31u)) : (bestW1 >> ((i01 - 32u) & 31u))) & 1u;
                uint b10 = ((i10 < 32u) ? (bestW0 >> (i10 & 31u)) : (bestW1 >> ((i10 - 32u) & 31u))) & 1u;
                uint b11 = ((i11 < 32u) ? (bestW0 >> (i11 & 31u)) : (bestW1 >> ((i11 - 32u) & 31u))) & 1u;
                wf = (float)(b00 * w00 + b01 * w01 + b10 * w10 + b11 * w11) * (1.0 / 16.0);
            }
            else
            {
                uint k00 = ((i00 < 16u) ? (bestW0 >> ((i00 & 15u) * 2u)) : ((i00 < 32u) ? (bestW1 >> (((i00 - 16u) & 15u) * 2u)) : (bestW2 >> (((i00 - 32u) & 15u) * 2u)))) & 3u;
                uint k01 = ((i01 < 16u) ? (bestW0 >> ((i01 & 15u) * 2u)) : ((i01 < 32u) ? (bestW1 >> (((i01 - 16u) & 15u) * 2u)) : (bestW2 >> (((i01 - 32u) & 15u) * 2u)))) & 3u;
                uint k10 = ((i10 < 16u) ? (bestW0 >> ((i10 & 15u) * 2u)) : ((i10 < 32u) ? (bestW1 >> (((i10 - 16u) & 15u) * 2u)) : (bestW2 >> (((i10 - 32u) & 15u) * 2u)))) & 3u;
                uint k11 = ((i11 < 16u) ? (bestW0 >> ((i11 & 15u) * 2u)) : ((i11 < 32u) ? (bestW1 >> (((i11 - 16u) & 15u) * 2u)) : (bestW2 >> (((i11 - 32u) & 15u) * 2u)))) & 3u;
                uint u00 = (k00 == 0u) ? 0u : ((k00 == 1u) ? 21u : ((k00 == 2u) ? 43u : 64u));
                uint u01 = (k01 == 0u) ? 0u : ((k01 == 1u) ? 21u : ((k01 == 2u) ? 43u : 64u));
                uint u10 = (k10 == 0u) ? 0u : ((k10 == 1u) ? 21u : ((k10 == 2u) ? 43u : 64u));
                uint u11 = (k11 == 0u) ? 0u : ((k11 == 1u) ? 21u : ((k11 == 2u) ? 43u : 64u));
                uint w64 = (u00 * w00 + u01 * w01 + u10 * w10 + u11 * w11 + 8u) >> 4u;
                wf = (float)w64 * (1.0 / 64.0);
            }
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            float4 wDp = (p - preMeanP) * chImp;
            float wRgb = chImp.x;
            sumDp += wDp; sumW_rgb += wRgb;
            float wRgbW = wRgb * wf;
            s1_rgb += wRgbW; s2_rgb += wRgbW * wf;
            s1_a += wf; s2_a += wf * wf;
            b1 += wDp * wf;
        }
    }
    float4 b0 = sumDp - b1;
    float a11r = s2_rgb, a01r = s1_rgb - s2_rgb, a00r = sumW_rgb - 2.0 * s1_rgb + s2_rgb;
    float a11a = s2_a,   a01a = s1_a   - s2_a,   a00a = 100.0    - 2.0 * s1_a   + s2_a;
    float4 r0 = preMeanP, r1 = preMeanP;
    float detR = a00r * a11r - a01r * a01r;
    if (detR > 1e-4)
    {
        float invDetR = 1.0 / detR;
        r0.rgb = clamp(preMeanP.rgb + (a11r * b0.rgb - a01r * b1.rgb) * invDetR, 0.0, 255.0);
        r1.rgb = clamp(preMeanP.rgb + (a00r * b1.rgb - a01r * b0.rgb) * invDetR, 0.0, 255.0);
    }
    float detA = a00a * a11a - a01a * a01a;
    if (hasAlpha && detA > 1e-4)
    {
        float invDetA = 1.0 / detA;
        r0.a = clamp(preMeanP.a + (a11a * b0.a - a01a * b1.a) * invDetA, 0.0, 255.0);
        r1.a = clamp(preMeanP.a + (a00a * b1.a - a01a * b0.a) * invDetA, 0.0, 255.0);
    }
    uint bm = (bestCi == 0u) ? 0x724u : ((bestCi == 1u) ? 0x364u : ((bestCi == 2u) ? 0x0C6u : ((bestCi == 3u) ? 0x0CAu : 0x0E2u)));
    uint epQ = hasAlpha
        ? ((bestCi < 2u) ? ASTC_QUANT_64 : ((bestCi < 4u) ? ASTC_QUANT_24 : ASTC_QUANT_192))
        : ((bestCi == 2u || bestCi == 3u) ? ASTC_QUANT_80 : ASTC_QUANT_256);
    float4 uq0, uq1;
    bool swapped;
    AstcQuantizeEndpoints(r0, r1, effMode, epQ, 0u, uq0, uq1, swapped);
    uint4 blk;
    if (bestCi < 2u)
    {
        if (swapped) { bestW0 ^= 0xFFFFFFFFu; bestW1 ^= 0x7FFFFFFFu; }
        blk = uint4(0u, 0u, AstcReverseBits32(bestW1), AstcReverseBits32(bestW0));
    }
    else if (bestCi < 4u)
    {
        if (swapped) { bestW0 ^= 0xFFFFFFFFu; bestW1 ^= 0xFFFFFFFFu; bestW2 ^= 0x000000FFu; }
        blk = uint4(0u, AstcReverseBits32(bestW2), AstcReverseBits32(bestW1), AstcReverseBits32(bestW0));
    }
    else
    {
        if (swapped) { bestW0 ^= 0xFFFFFFFFu; bestW1 ^= 0x0003FFFFu; }
        blk = uint4(0u, 0u, AstcReverseBits32(bestW1), AstcReverseBits32(bestW0));
    }
    AstcWriteBits128(blk, 0u, 11u, bm);
    AstcWriteBits128(blk, 11u, 2u, 0u);
    AstcWriteBits128(blk, 13u, 4u, hasAlpha ? ASTC_CEM_LDR_RGBA_DIRECT : ASTC_CEM_LDR_RGB_DIRECT);
    uint epCnt = hasAlpha ? 8u : 6u;
    [loop] for (uint ei = 0u; ei < epCnt; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
    AstcEncodeBise(blk, 17u, epQ, epCnt);
    resultBlock = blk;

#else
    // 12x12 1P: 6x6 Q3 (0x114, 36 trits, epQ 256 RGB / 96 RGBA) with exact 2x2 cell scatter + Lloyd-Max + LS endpoints
    [loop] for (uint ci = 0u; ci < 36u; ++ci) g_AstcGrid[ci].x = asuint(0.0);
    float minT = 1e30, maxT = -1e30;
    [loop] for (uint y2 = 0u; y2 < 12u; ++y2)
    {
        uint gy6 = (y2 >> 1u) * 6u;
        [loop] for (uint x2 = 0u; x2 < 12u; ++x2)
        {
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x2, y2, effMode, imp);
            float t = dot(p, axis) - mp;
            minT = min(minT, t);
            maxT = max(maxT, t);
            uint gi = gy6 + (x2 >> 1u);
            g_AstcGrid[gi].x = asuint(asfloat(g_AstcGrid[gi].x) + t);
        }
    }
    float span = maxT - minT;
    float invSpan = (span > 1e-6) ? (1.0 / span) : 0.0;
    uint wBits0 = 0u, wBits1 = 0u, wBits2 = 0u;
    [loop] for (uint gi = 0u; gi < 36u; ++gi)
    {
        float t = saturate((asfloat(g_AstcGrid[gi].x) * 0.25 - minT) * invSpan);
        uint k = (t < (1.0 / 3.0)) ? 0u : ((t < (2.0 / 3.0)) ? 1u : 2u);
        uint sh = (gi & 15u) * 2u;
        if (gi < 16u)      wBits0 |= (k << sh);
        else if (gi < 32u) wBits1 |= (k << sh);
        else               wBits2 |= (k << sh);
        g_AstcGrid[gi].y = k * 32u;
    }
    float sumW_rgb = 0.0, s1_rgb = 0.0, s2_rgb = 0.0, s1_a = 0.0, s2_a = 0.0;
    float4 sumDp = 0.0, b1 = 0.0;
    [loop] for (uint y3 = 0u; y3 < 12u; ++y3)
    {
        uint ct = (93u * y3 * 5u + 32u) >> 6u;
        uint js = ct >> 4u, ft = ct & 15u;
        uint js1 = min(js + 1u, 5u);
        [loop] for (uint x3 = 0u; x3 < 12u; ++x3)
        {
            uint cs = (93u * x3 * 5u + 32u) >> 6u;
            uint is = cs >> 4u, fs = cs & 15u;
            uint is1 = min(is + 1u, 5u);
            uint w11 = (fs * ft + 8u) >> 4u;
            uint w10 = ft - w11, w01 = fs - w11, w00 = 16u - fs - ft + w11;
            uint w64 = (g_AstcGrid[js * 6u + is].y * w00
                + g_AstcGrid[js * 6u + is1].y * w01
                + g_AstcGrid[js1 * 6u + is].y * w10
                + g_AstcGrid[js1 * 6u + is1].y * w11 + 8u) >> 4u;
            float wf = (float)w64 * (1.0 / 64.0);
            float imp;
            float4 p = AstcFetchWorkingPixel(baseX, baseY, x3, y3, effMode, imp);
            float4 chImp = AstcGetChannelImp(effMode, imp);
            float4 wDp = (p - preMeanP) * chImp;
            float wRgb = chImp.x;
            sumDp += wDp; sumW_rgb += wRgb;
            float wRgbW = wRgb * wf;
            s1_rgb += wRgbW; s2_rgb += wRgbW * wf;
            s1_a += wf; s2_a += wf * wf;
            b1 += wDp * wf;
        }
    }
    float4 b0 = sumDp - b1;
    float a11r = s2_rgb, a01r = s1_rgb - s2_rgb, a00r = sumW_rgb - 2.0 * s1_rgb + s2_rgb;
    float a11a = s2_a,   a01a = s1_a   - s2_a,   a00a = 144.0    - 2.0 * s1_a   + s2_a;
    float4 r0 = clamp(meanP + axis * minT, 0.0, 255.0);
    float4 r1 = clamp(meanP + axis * maxT, 0.0, 255.0);
    float detR = a00r * a11r - a01r * a01r;
    if (detR > 1e-4)
    {
        float invDetR = 1.0 / detR;
        r0.rgb = clamp(preMeanP.rgb + (a11r * b0.rgb - a01r * b1.rgb) * invDetR, 0.0, 255.0);
        r1.rgb = clamp(preMeanP.rgb + (a00r * b1.rgb - a01r * b0.rgb) * invDetR, 0.0, 255.0);
    }
    float detA = a00a * a11a - a01a * a01a;
    if (hasAlpha && detA > 1e-4)
    {
        float invDetA = 1.0 / detA;
        r0.a = clamp(preMeanP.a + (a11a * b0.a - a01a * b1.a) * invDetA, 0.0, 255.0);
        r1.a = clamp(preMeanP.a + (a00a * b1.a - a01a * b0.a) * invDetA, 0.0, 255.0);
    }
    uint epQ = hasAlpha ? ASTC_QUANT_96 : ASTC_QUANT_256;
    float4 uq0, uq1;
    bool swapped;
    AstcQuantizeEndpoints(r0, r1, effMode, epQ, 0u, uq0, uq1, swapped);
    uint wLo = 0u, wHi = 0u;
    uint ps0 = wBits0, ps1 = wBits1, ps2 = wBits2;
    [loop] for (uint g = 0u; g < 7u; ++g)
    {
        uint t0 =  ps0        & 3u;
        uint t1 = (ps0 >> 2u) & 3u;
        uint t2 = (ps0 >> 4u) & 3u;
        uint t3 = (ps0 >> 6u) & 3u;
        uint t4 = (ps0 >> 8u) & 3u;
        if (swapped) { t0 = 2u - t0; t1 = 2u - t1; t2 = 2u - t2; t3 = 2u - t3; t4 = 2u - t4; }
        uint pk = AstcPack5Trits(t0, t1, t2, t3, t4);
        if (g < 4u) wLo |= (pk << (g * 8u));
        else        wHi |= (pk << ((g - 4u) * 8u));
        ps0 = (ps0 >> 10u) | (ps1 << 22u);
        ps1 = (ps1 >> 10u) | (ps2 << 22u);
        ps2 =  ps2 >> 10u;
    }
    uint t35 = ps0 & 3u;
    if (swapped) t35 = 2u - t35;
    wHi |= (t35 << 24u);
    uint4 blk = uint4(0u, 0u, AstcReverseBits32(wHi), AstcReverseBits32(wLo));
    AstcWriteBits128(blk, 0u, 11u, 0x114u);
    AstcWriteBits128(blk, 11u, 2u, 0u);
    AstcWriteBits128(blk, 13u, 4u, hasAlpha ? ASTC_CEM_LDR_RGBA_DIRECT : ASTC_CEM_LDR_RGB_DIRECT);
    uint epCnt = hasAlpha ? 8u : 6u;
    [loop] for (uint ei = 0u; ei < epCnt; ++ei) AstcSetBiseVal(ei, ASTC_EP_CUR(ei));
    AstcEncodeBise(blk, 17u, epQ, epCnt);
    resultBlock = blk;
#endif
    }
    return resultBlock;
}
#endif // !ASTC_HDR_VARIANT
#else
// Packs pre-computed weights (packed in g_AstcGrid.w) and endpoints (ASTC_EP_BEST) into a 128-bit ASTC block.
uint4 AstcPackFinalBlock(uint effMode, AstcCandidate c, uint totalWeights)
{
    uint epPerPart = AstcGetEpCountForEffMode(effMode);
    uint cem = AstcGetCemForEffMode(effMode);
    uint4 block = uint4(0u, 0u, 0u, 0u);

    uint wRange2, wBits2, wTrits2, wQuints2;
    AstcGetQuantParams(c.wQuant, wRange2, wBits2, wTrits2, wQuints2);
    bool directPo2Weights = (wTrits2 == 0u && wQuints2 == 0u && wBits2 >= 1u && wBits2 <= 4u);
    if (directPo2Weights)
    {
        [loop] for (uint wi = 0u; wi < totalWeights; ++wi)
        {
            uint revW = AstcReverseSmallBits(AstcGetBiseVal(wi), wBits2);
            AstcWriteBits128(block, 128u - (wi + 1u) * wBits2, wBits2, revW);
        }
    }

    // Single AstcEncodeBise call site: pass 0 packs non-Po2 weights (reversed), pass 1 writes header and packs endpoints.
    [loop] for (uint bisePass = 0u; bisePass < 2u; ++bisePass)
    {
        if (bisePass == 0u && directPo2Weights) continue;

        uint4 dstBuf = uint4(0u, 0u, 0u, 0u);
        uint startBit = 0u;
        uint biseQ = c.wQuant;
        uint biseCnt = totalWeights;

        if (bisePass == 1u)
        {
            // Header: BlockMode (11 bits) + PartitionCount-1 (2 bits)
            AstcWriteBits128(block, 0u, 11u, c.blockMode);
            startBit = 17u;
            biseCnt = epPerPart;
            biseQ = c.epQuant;
#if ASTC_ENABLE_2P
            if (c.isTwoPart != 0u)
            {
                AstcWriteBits128(block, 11u, 2u, 1u);
                AstcWriteBits128(block, 13u, 10u, c.partSeed);
                // Matched CEM for both partitions: low 2 bits = 00, upper 4 bits = cem
                AstcWriteBits128(block, 23u, 6u, cem << 2u);
                startBit = 29u;
                biseCnt = epPerPart * 2u;
            }
            else
#endif
            {
                AstcWriteBits128(block, 11u, 2u, 0u);
                AstcWriteBits128(block, 13u, 4u, cem);
                if (c.isDualPlane != 0u)
                {
                    uint weightBits = AstcGetBiseBitCount(totalWeights, c.wQuant);
                    AstcWriteBits128(block, 128u - weightBits - 2u, 2u, c.dualPlaneChannel);
                }
            }
            [loop] for (uint ei = 0u; ei < biseCnt; ++ei) AstcSetBiseVal(ei, ASTC_EP_BEST(ei));
            dstBuf = block;
        }

        AstcEncodeBise(dstBuf, startBit, biseQ, biseCnt);
        block = (bisePass == 0u) ? AstcReverse128(dstBuf) : dstBuf;
    }

    return block;
}

void AstcTryCandidate(
    uint baseX, uint baseY, uint effMode,
    uint stage, uint ccs,
    bool isRefitPass, float refitThreshold,
#if ASTC_ENABLE_2P
    uint partSeed, AstcPart2Params p2,
#endif
    float4 e0_p0, float4 e1_p0,
#if ASTC_ENABLE_2P
    float4 e0_p1, float4 e1_p1,
#endif
    uint bm, uint gw, uint gh,
    uint wQ, uint epQ,
    inout AstcCandidate best,
    inout float4 bestChanErr)
{
    float4 chanErr;
    float4 uq0_p0, uq1_p0;
    float errLimit = isRefitPass ? refitThreshold : best.error;
#if ASTC_ENABLE_2P
    float4 uq0_p1, uq1_p1;
    float err = AstcEvalCandidateError(baseX, baseY, effMode, stage, ccs, isRefitPass, p2, e0_p0, e1_p0, e0_p1, e1_p1, gw, gh, wQ, epQ, errLimit, chanErr, uq0_p0, uq1_p0, uq0_p1, uq1_p1);
#else
    float err = AstcEvalCandidateError(baseX, baseY, effMode, stage, ccs, isRefitPass, e0_p0, e1_p0, gw, gh, wQ, epQ, errLimit, chanErr, uq0_p0, uq1_p0);
#endif
    if (err < errLimit)
    {
        uint epPerPart = AstcGetEpCountForEffMode(effMode);
#if ASTC_ENABLE_2P
        uint epTotal = (!isRefitPass && stage == 2u) ? (epPerPart * 2u) : epPerPart;
#else
        uint epTotal = epPerPart;
#endif
        [loop] for (uint ei = 0u; ei < epTotal; ++ei) ASTC_EP_BEST(ei) = ASTC_EP_CUR(ei);

        if (!isRefitPass)
        {
            best.blockMode = bm;
            best.gridW = gw;
            best.gridH = gh;
            best.wQuant = wQ;
            best.epQuant = epQ;
            best.isDualPlane = (stage == 1u) ? 1u : 0u;
            best.dualPlaneChannel = (stage == 1u) ? ccs : 3u;
            best.error = err;
            best.e0 = uq0_p0;
            best.e1 = uq1_p0;
#if ASTC_ENABLE_2P
            best.isTwoPart = (stage == 2u) ? 1u : 0u;
            best.partSeed = (stage == 2u) ? partSeed : 0u;
            if (stage == 2u)
            {
                best.e0_p1 = uq0_p1;
                best.e1_p1 = uq1_p1;
            }
#endif
            if (stage == 0u)
            {
                bestChanErr = chanErr;
            }
        }
    }
}

#if ASTC_ENABLE_2P
// Curated 16 geometrically diverse ASTC 2-partition seeds (vertical, horizontal, diagonals, corners).
static const uint kAstcCuratedSeeds[16] =
{
    16u, 28u, 31u, 78u, 17u, 39u, 116u, 72u,
    107u, 43u, 110u, 252u, 61u, 76u, 210u, 137u
};

uint AstcGetCuratedSeed(uint idx)
{
    return kAstcCuratedSeeds[idx & 15u];
}

// Fast heuristic to select the best 2-partition seed by minimizing per-channel weighted intra-partition variance.
// Evaluates 16 curated seeds in 4 batches of 4 with hoisted AstcPreparePartition2 hash parameters.
uint AstcSelectBestSeed2P(uint baseX, uint baseY, uint effMode)
{
    float4 mask = AstcChannelMaskEx(effMode, 4u);
    bool smallBlock = (BLOCK_X * BLOCK_Y) < 32u;

    uint bestSeed = 17u;
    float bestScore = -1.0;

    [loop] for (uint batch = 0u; batch < 16u; batch += 4u)
    {
        uint seed0 = AstcGetCuratedSeed(batch + 0u);
        uint seed1 = AstcGetCuratedSeed(batch + 1u);
        uint seed2 = AstcGetCuratedSeed(batch + 2u);
        uint seed3 = AstcGetCuratedSeed(batch + 3u);

        AstcPart2Params p0 = AstcPreparePartition2(seed0, smallBlock);
        AstcPart2Params p1 = AstcPreparePartition2(seed1, smallBlock);
        AstcPart2Params p2 = AstcPreparePartition2(seed2, smallBlock);
        AstcPart2Params p3 = AstcPreparePartition2(seed3, smallBlock);

        float4 sumAll = 0.0;
        float4 cntAll = 0.0;

        float4 s1_0 = 0.0, s1_1 = 0.0, s1_2 = 0.0, s1_3 = 0.0;
        float4 c1_0 = 0.0, c1_1 = 0.0, c1_2 = 0.0, c1_3 = 0.0;

        [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
        {
            [loop] for (uint x = 0u; x < BLOCK_X; ++x)
            {
                float imp;
                float4 p = AstcFetchWorkingPixel(baseX, baseY, x, y, effMode, imp);
                float4 chImp = AstcGetChannelImp(effMode, imp) * mask;
                float4 pw = p * chImp;
                sumAll += pw;
                cntAll += chImp;

                if (AstcEvalPartition2(p0, x, y) != 0u) { s1_0 += pw; c1_0 += chImp; }
                if (AstcEvalPartition2(p1, x, y) != 0u) { s1_1 += pw; c1_1 += chImp; }
                if (AstcEvalPartition2(p2, x, y) != 0u) { s1_2 += pw; c1_2 += chImp; }
                if (AstcEvalPartition2(p3, x, y) != 0u) { s1_3 += pw; c1_3 += chImp; }
            }
        }

        // Maximizing sum_c (s0_c^2 / c0_c + s1_c^2 / c1_c) minimizes per-channel weighted within-cluster variance.
        float4 c0_0 = cntAll - c1_0;
        if (dot(c0_0, mask) >= 0.5 && dot(c1_0, mask) >= 0.5)
        {
            float4 s0_0 = sumAll - s1_0;
            float score = dot((s0_0 * s0_0) / max(c0_0, 1e-6) + (s1_0 * s1_0) / max(c1_0, 1e-6), mask);
            if (score > bestScore) { bestScore = score; bestSeed = seed0; }
        }

        float4 c0_1 = cntAll - c1_1;
        if (dot(c0_1, mask) >= 0.5 && dot(c1_1, mask) >= 0.5)
        {
            float4 s0_1 = sumAll - s1_1;
            float score = dot((s0_1 * s0_1) / max(c0_1, 1e-6) + (s1_1 * s1_1) / max(c1_1, 1e-6), mask);
            if (score > bestScore) { bestScore = score; bestSeed = seed1; }
        }

        float4 c0_2 = cntAll - c1_2;
        if (dot(c0_2, mask) >= 0.5 && dot(c1_2, mask) >= 0.5)
        {
            float4 s0_2 = sumAll - s1_2;
            float score = dot((s0_2 * s0_2) / max(c0_2, 1e-6) + (s1_2 * s1_2) / max(c1_2, 1e-6), mask);
            if (score > bestScore) { bestScore = score; bestSeed = seed2; }
        }

        float4 c0_3 = cntAll - c1_3;
        if (dot(c0_3, mask) >= 0.5 && dot(c1_3, mask) >= 0.5)
        {
            float4 s0_3 = sumAll - s1_3;
            float score = dot((s0_3 * s0_3) / max(c0_3, 1e-6) + (s1_3 * s1_3) / max(c1_3, 1e-6), mask);
            if (score > bestScore) { bestScore = score; bestSeed = seed3; }
        }
    }

    return bestSeed;
}
#endif // ASTC_ENABLE_2P

#endif // !ASTC_FAST_ONLY

// Main per-block ASTC encoder entrypoint.
uint4 AstcEncodeBlock(uint blockXIdx, uint blockYIdx)
{
    uint baseX = blockXIdx * BLOCK_X;
    uint baseY = blockYIdx * BLOCK_Y;

    uint effMode;
    float4 preMeanP = 0.0;
    float4 preMinC = 0.0;
    float4 preMaxC = 0.0;
    bool hasPreStats = true;
    bool isVoid = false;
    uint4 resultBlock = uint4(0u, 0u, 0u, 0u);

#if !defined(ASTC_HDR_VARIANT)
    // ------------------------------------------------------------------------
    // Step 1 + 2 (LDR): Single-pass texture load -> compact RGBA8 cache + Void-Extent + block stats
    // ------------------------------------------------------------------------
    bool isNormalMode = (_AstcMode == ASTC_MODE_LDR_NORMAL);
    bool isRgbOnlyMode = (_AstcMode == ASTC_MODE_LDR_RGB);
    bool useAlphaW = (_AstcMode == ASTC_MODE_LDR_RGBA && _AstcUseAlphaWeight != 0u);

    uint4 min8 = uint4(255u, 255u, 255u, 255u);
    uint4 max8 = uint4(0u, 0u, 0u, 0u);
    uint4 first8 = uint4(0u, 0u, 0u, 255u);
    float4 sumP = 0.0;
    float4 sumW = 0.0;
#if defined(ASTC_FAST_ONLY)
    float4 firstF = 0.0;
    float4 sumD = 0.0;
    float4 cov0 = 0.0;
    float4 cov1 = 0.0;
    float2 cov2 = 0.0;
#endif

    [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
    {
        uint py = min(baseY + y, _AstcSrcHeight - 1u);
        uint rowOff = y * BLOCK_X;
        [loop] for (uint x = 0u; x < BLOCK_X; ++x)
        {
            uint px = min(baseX + x, _AstcSrcWidth - 1u);
            float4 raw = _AstcSourceTex.Load(int3(px, py, _AstcMipLevel));
            float3 rgb = (_AstcIsSRGB != 0u) ? AstcLinearToSRGB(raw.rgb) : saturate(raw.rgb);

            uint4 c8;
            if (isNormalMode)
            {
                uint g8 = (uint)clamp(floor(rgb.g * 255.0 + 0.5), 0.0, 255.0);
                uint r8 = (uint)clamp(floor(rgb.r * 255.0 + 0.5), 0.0, 255.0);
                c8 = uint4(g8, 0u, 0u, r8);
            }
            else
            {
                uint a8 = isRgbOnlyMode ? 255u : (uint)clamp(floor(saturate(raw.a) * 255.0 + 0.5), 0.0, 255.0);
                c8 = uint4(
                    (uint)clamp(floor(rgb.r * 255.0 + 0.5), 0.0, 255.0),
                    (uint)clamp(floor(rgb.g * 255.0 + 0.5), 0.0, 255.0),
                    (uint)clamp(floor(rgb.b * 255.0 + 0.5), 0.0, 255.0),
                    a8);
            }

            g_AstcPackedBlock[rowOff + x] = AstcPackRgba8(c8);
            if (x == 0u && y == 0u) first8 = c8;
            min8 = min(min8, c8);
            max8 = max(max8, c8);

            float4 pf = (float4)c8;
#if defined(ASTC_FAST_ONLY)
            if (x == 0u && y == 0u) firstF = pf;
            float4 d = pf - firstF;
            sumD += d;
            cov0 += d.x * d;
            cov1 += float4(d.y * d.y, d.y * d.z, d.y * d.w, d.z * d.z);
            cov2 += float2(d.z * d.w, d.w * d.w);
#endif
            float imp = useAlphaW ? max(pf.a * (1.0 / 255.0), 0.02) : 1.0;
            float4 chImp = useAlphaW ? float4(imp, imp, imp, 1.0) : float4(1.0, 1.0, 1.0, 1.0);
            sumP += pf * chImp;
            sumW += chImp;
        }
    }

    if (isNormalMode)
    {
        effMode = ASTC_EFF_LDR_NORMAL;
        if (min8.x == max8.x && min8.w == max8.w)
        {
            resultBlock = AstcEncodeVoidExtentLDR(uint4(first8.x, first8.x, first8.x, first8.w) * 257u);
            isVoid = true;
        }
    }
    else if (isRgbOnlyMode || min8.a == 255u)
    {
        // Auto-promote opaque RGBA blocks to RGB CEM (6 endpoints -> higher precision!)
        effMode = ASTC_EFF_LDR_RGB;
        if (min8.r == max8.r && min8.g == max8.g && min8.b == max8.b)
        {
            resultBlock = AstcEncodeVoidExtentLDR(uint4(first8.rgb, 255u) * 257u);
            isVoid = true;
        }
    }
    else
    {
        effMode = ASTC_EFF_LDR_RGBA;
        if (min8.r == max8.r && min8.g == max8.g && min8.b == max8.b && min8.a == max8.a)
        {
            resultBlock = AstcEncodeVoidExtentLDR(first8 * 257u);
            isVoid = true;
        }
    }

    if (!isVoid)
    {
        preMeanP = sumP / max(sumW, 1e-6);
        preMinC = (float4)min8;
        preMaxC = (float4)max8;
    }
#else
    // ------------------------------------------------------------------------
    // Step 1 + 2 (HDR): Single-pass texture load -> LNS16 cache + Void-Extent + block stats
    // ------------------------------------------------------------------------
    float4 rawMin = float4(1e30, 1e30, 1e30, 1e30);
    float4 rawMax = float4(-1e30, -1e30, -1e30, -1e30);
    float4 rawFirst = 0.0;
    float4 sumLns = 0.0;
    float4 minLns = float4(65535.0, 65535.0, 65535.0, 65535.0);
    float4 maxLns = float4(0.0, 0.0, 0.0, 0.0);
    bool isHdrRgbOnly = (_AstcMode == ASTC_MODE_HDR_RGB);

    [loop] for (uint y = 0u; y < BLOCK_Y; ++y)
    {
        uint py = min(baseY + y, _AstcSrcHeight - 1u);
        uint rowOff = y * BLOCK_X;
        [loop] for (uint x = 0u; x < BLOCK_X; ++x)
        {
            uint px = min(baseX + x, _AstcSrcWidth - 1u);
            float4 r = _AstcSourceTex.Load(int3(px, py, _AstcMipLevel));
            // Sanitize NaN / Inf / negative values consistently with AstcFloatToLns4 & AstcFloatToHalfU16
            r = float4(
                (r.r > 0.0) ? min(r.r, 65504.0) : 0.0,
                (r.g > 0.0) ? min(r.g, 65504.0) : 0.0,
                (r.b > 0.0) ? min(r.b, 65504.0) : 0.0,
                (r.a > 0.0) ? min(r.a, 65504.0) : 0.0);

            if (x == 0u && y == 0u) rawFirst = r;
            rawMin = min(rawMin, r);
            rawMax = max(rawMax, r);

            float4 lns = AstcFloatToLns4(r);
            if (isHdrRgbOnly) lns.a = 65535.0;
            uint pIdx = rowOff + x;
            uint2 pk16 = AstcPackRgba16(lns);
            if ((pIdx & 1u) == 0u) g_AstcPackedBlock[pIdx >> 1u].xy = pk16;
            else                   g_AstcPackedBlock[pIdx >> 1u].zw = pk16;
            sumLns += lns;
            minLns = min(minLns, lns);
            maxLns = max(maxLns, lns);
        }
    }

    if (isHdrRgbOnly)
    {
        effMode = ASTC_EFF_HDR_RGB;
    }
    else
    {
        if (rawMin.a >= 0.999 && rawMax.a <= 1.001)
            effMode = ASTC_EFF_HDR_RGB;
        else if (rawMin.a >= -1e-4 && rawMax.a <= 1.0001)
            effMode = ASTC_EFF_HDR_RGB_LDR_ALPHA;
        else
            effMode = ASTC_EFF_HDR_RGBA;
    }

    bool isConstRgb = all(rawMax.rgb - rawMin.rgb <= max(abs(rawMax.rgb) * 1e-4, 1e-5));
    bool isConstA = (effMode == ASTC_EFF_HDR_RGB) || ((rawMax.a - rawMin.a) <= max(abs(rawMax.a) * 1e-4, 1e-5));
    if (isConstRgb && isConstA)
    {
        uint4 f16 = uint4(
            AstcFloatToHalfU16(rawFirst.r),
            AstcFloatToHalfU16(rawFirst.g),
            AstcFloatToHalfU16(rawFirst.b),
            (effMode == ASTC_EFF_HDR_RGB) ? 0x3C00u : AstcFloatToHalfU16(rawFirst.a));
        resultBlock = AstcEncodeVoidExtentHDR(f16);
        isVoid = true;
    }

    if (!isVoid && effMode == ASTC_EFF_HDR_RGB_LDR_ALPHA)
    {
        // Scale LDR alpha [0,1] into [0,65535] to match CEM 14 working space.
        [loop] for (uint cy = 0u; cy < BLOCK_Y; ++cy)
        {
            uint py = min(baseY + cy, _AstcSrcHeight - 1u);
            uint rowOff = cy * BLOCK_X;
            [loop] for (uint cx = 0u; cx < BLOCK_X; ++cx)
            {
                uint px = min(baseX + cx, _AstcSrcWidth - 1u);
                float ra = saturate(_AstcSourceTex.Load(int3(px, py, _AstcMipLevel)).a);
                uint a16 = (uint)clamp(floor(ra * 65535.0 + 0.5), 0.0, 65535.0);
                uint cIdx = rowOff + cx;
                uint cSlot = cIdx >> 1u;
                if ((cIdx & 1u) == 0u) g_AstcPackedBlock[cSlot].y = (g_AstcPackedBlock[cSlot].y & 0xFFFFu) | (a16 << 16u);
                else                   g_AstcPackedBlock[cSlot].w = (g_AstcPackedBlock[cSlot].w & 0xFFFFu) | (a16 << 16u);
            }
        }
        hasPreStats = false;
    }
    else if (!isVoid)
    {
        preMeanP = sumLns * (1.0 / (float)(BLOCK_X * BLOCK_Y));
        preMinC = minLns;
        preMaxC = maxLns;
    }
#endif

    // ------------------------------------------------------------------------
    // Step 3: Endpoint Fitting & Mode Selection
    // ------------------------------------------------------------------------
    if (!isVoid)
    {
    AstcCandidate best;
    best.blockMode = 0x251u;
    best.gridW = 4u;
    best.gridH = 4u;
    best.wQuant = ASTC_QUANT_12;
    best.epQuant = ASTC_QUANT_256;
    best.isDualPlane = 0u;
    best.dualPlaneChannel = 3u;
    best.error = 1e30;
    best.e0 = 0.0;
    best.e1 = 0.0;
#if ASTC_ENABLE_2P
    best.isTwoPart = 0u;
    best.partSeed = 0u;
    best.e0_p1 = 0.0;
    best.e1_p1 = 0.0;
#endif

#if defined(ASTC_HDR_VARIANT)
    bool isNormal = false;
    bool hasAlpha = (effMode != ASTC_EFF_HDR_RGB);
#else
    bool isNormal = (effMode == ASTC_EFF_LDR_NORMAL);
    bool hasAlpha = (effMode == ASTC_EFF_LDR_RGBA);
#endif

#if defined(ASTC_FAST_ONLY)
#if !defined(ASTC_HDR_VARIANT)
    if (!isNormal)
    {
#if (BLOCK_X == 6) && (BLOCK_Y == 6)
        resultBlock = AstcEncodeFast6x6Ldr(
            baseX, baseY, effMode, hasAlpha, useAlphaW,
            preMeanP, preMinC, preMaxC,
            firstF, sumD, cov0, cov1, cov2);
#else
        resultBlock = AstcEncodeFastOtherLdr(
            baseX, baseY, effMode, hasAlpha, useAlphaW,
            preMeanP, preMinC, preMaxC,
            firstF, sumD, cov0, cov1, cov2);
#endif
    }
    else
    {
        float4 e0, e1;
        AstcFitSubsetEndpoints(baseX, baseY, effMode, 3u, 0u, 2u, 0u, hasPreStats, preMeanP, preMinC, preMaxC, e0, e1);
        best.e0 = e0;
        best.e1 = e1;
        best.blockMode = 0x452u; best.gridW = 4u; best.gridH = 4u; best.wQuant = ASTC_QUANT_5; best.epQuant = ASTC_QUANT_256;
        best.isDualPlane = 1u; best.dualPlaneChannel = 3u;
        resultBlock = AstcAssembleBlock(baseX, baseY, effMode, best);
    }
#else
    float4 e0, e1;
    AstcFitSubsetEndpoints(baseX, baseY, effMode, isNormal ? 3u : 4u, 0u, 2u, 0u, hasPreStats, preMeanP, preMinC, preMaxC, e0, e1);
    best.e0 = e0;
    best.e1 = e1;
    if (isNormal)
    {
        best.blockMode = 0x452u; best.gridW = 4u; best.gridH = 4u; best.wQuant = ASTC_QUANT_5; best.epQuant = ASTC_QUANT_256;
        best.isDualPlane = 1u; best.dualPlaneChannel = 3u;
    }
    else if (!hasAlpha)
    {
#if BLOCK_X == 4
        best.blockMode = 0x242u; best.gridW = 4u; best.gridH = 4u; best.wQuant = ASTC_QUANT_16; best.epQuant = ASTC_QUANT_192;
#elif BLOCK_X == 5
        best.blockMode = 0x0F3u; best.gridW = 5u; best.gridH = 5u; best.wQuant = ASTC_QUANT_8;  best.epQuant = ASTC_QUANT_64;
#elif BLOCK_X == 6
        best.blockMode = 0x108u; best.gridW = 6u; best.gridH = 6u; best.wQuant = ASTC_QUANT_4;  best.epQuant = ASTC_QUANT_80;
#else
        best.blockMode = 0x0E3u; best.gridW = 5u; best.gridH = 5u; best.wQuant = ASTC_QUANT_6;  best.epQuant = ASTC_QUANT_192;
#endif
    }
    else
    {
#if BLOCK_X == 4
        best.blockMode = 0x053u; best.gridW = 4u; best.gridH = 4u; best.wQuant = ASTC_QUANT_8;  best.epQuant = ASTC_QUANT_192;
#elif BLOCK_X == 5
        best.blockMode = 0x0E2u; best.gridW = 5u; best.gridH = 5u; best.wQuant = ASTC_QUANT_4;  best.epQuant = ASTC_QUANT_192;
#elif BLOCK_X == 6
        best.blockMode = 0x108u; best.gridW = 6u; best.gridH = 6u; best.wQuant = ASTC_QUANT_4;  best.epQuant = ASTC_QUANT_24;
#else
        best.blockMode = 0x0E2u; best.gridW = 5u; best.gridH = 5u; best.wQuant = ASTC_QUANT_4;  best.epQuant = ASTC_QUANT_192;
#endif
    }
    resultBlock = AstcAssembleBlock(baseX, baseY, effMode, best);
#endif
#else
    uint finalTotalWeights = 16u;
    {
#if defined(ASTC_NO_2P)
        uint refineIters = (!isNormal) ? 1u : 0u;
#else
        uint refineIters = (!isNormal && _AstcQuality >= 1u) ? ((_AstcQuality >= 2u) ? 2u : 1u) : 0u;
#endif
        float4 bestChanErr = 0.0;
#if ASTC_ENABLE_2P
        AstcPart2Params p2Params;
        p2Params.seed1 = 0u; p2Params.seed2 = 0u; p2Params.seed3 = 0u; p2Params.seed4 = 0u;
        p2Params.offA = 0u; p2Params.offB = 0u;
#endif

#if defined(ASTC_NO_2P) && !defined(ASTC_HDR_VARIANT)
        // Use the unweighted LDR working-space SSE, not a decoded-image PSNR guarantee.
        bool canEarlyOut = !isNormal && (!hasAlpha || _AstcUseAlphaWeight == 0u);
        float earlyOutErr = (hasAlpha ? 4.0 : 3.0) * (255.0 * 255.0 * 1e-5) * (float)(BLOCK_X * BLOCK_Y);
#endif

        // Unified multi-stage candidate search + finalization pass:
        // stage 0 = 1P, stage 1 = Dual-Plane, [stage 2 = 2P], stage == maxStage = final weight quant & endpoint refit.
        // Consolidates AstcFitSubsetEndpoints, AstcQuantizeEndpoints, AstcEvalCandidateError, and weight-grid functions
        // to single inlined sites to minimize FXC/DXC/HLSLcc compile time and VGPR pressure.
#if ASTC_ENABLE_2P
        const uint maxStage = 3u;
#else
        const uint maxStage = 2u;
#endif
        [loop] for (uint stage = 0u; stage <= maxStage; ++stage)
        {
            bool isFinalPass = (stage == maxStage);
            if (!isFinalPass)
            {
                if (stage == 0u && isNormal) continue;
#if defined(ASTC_NO_2P) && !defined(ASTC_HDR_VARIANT)
                if (stage == 1u && canEarlyOut && best.error <= earlyOutErr) continue;
#endif
#if ASTC_ENABLE_2P
                if (stage == 2u && (isNormal || _AstcQuality < 2u)) continue;
#endif
            }

            uint effStage = stage;
            uint stageCcs = 4u;
            float4 sE0_p0 = 0.0, sE1_p0 = 0.0;
#if ASTC_ENABLE_2P
            uint stageSeed = 0u;
            float4 sE0_p1 = 0.0, sE1_p1 = 0.0;
#endif
            uint candCount = 1u;

            if (isFinalPass)
            {
#if ASTC_ENABLE_2P
                if (best.isTwoPart != 0u)
                {
                    effStage = 2u;
                    stageSeed = best.partSeed;
                    sE0_p0 = best.e0; sE1_p0 = best.e1;
                    sE0_p1 = best.e0_p1; sE1_p1 = best.e1_p1;
                }
                else
#endif
                {
                    effStage = (best.isDualPlane != 0u) ? 1u : 0u;
                    stageCcs = (best.isDualPlane != 0u) ? best.dualPlaneChannel : 4u;
                    sE0_p0 = best.e0; sE1_p0 = best.e1;
                }
            }
            else if (stage < 2u)
            {
                uint fitRefine = refineIters;
                if (stage == 0u)
                {
                    stageCcs = 4u;
#if defined(ASTC_NO_2P)
#if BLOCK_X >= 6
                    candCount = 4u;
#elif BLOCK_X >= 5
                    candCount = 3u;
#else
                    candCount = 2u;
#endif
#else
                    if (!hasAlpha)
                    {
#if BLOCK_X >= 8
                        candCount = 12u;
#elif BLOCK_X >= 6
                        candCount = 10u;
#elif BLOCK_X >= 5
                        candCount = 6u;
#else
                        candCount = 3u;
#endif
                    }
                    else
                    {
#if BLOCK_X >= 6
                        candCount = 8u;
#elif BLOCK_X >= 5
                        candCount = 5u;
#else
                        candCount = 3u;
#endif
                    }
#endif
                }
                else
                {
                    stageCcs = 3u;
                    fitRefine = isNormal ? 0u : 1u;
                    if (!isNormal)
                    {
                        stageCcs = 0u;
                        float maxChErr = bestChanErr.r;
                        if (bestChanErr.g > maxChErr) { maxChErr = bestChanErr.g; stageCcs = 1u; }
                        if (bestChanErr.b > maxChErr) { maxChErr = bestChanErr.b; stageCcs = 2u; }
                        if (hasAlpha && bestChanErr.a > maxChErr) { stageCcs = 3u; }
                    }
#if BLOCK_X >= 5
#if defined(ASTC_NO_2P)
                    candCount = isNormal ? 4u : 2u;
#else
                    candCount = isNormal ? 4u : 3u;
#endif
#else
                    candCount = 2u;
#endif
                }
                AstcFitSubsetEndpoints(baseX, baseY, effMode, stageCcs, 0u, 2u, fitRefine, hasPreStats, preMeanP, preMinC, preMaxC, sE0_p0, sE1_p0);
            }
#if ASTC_ENABLE_2P
            else
            {
                bool smallBlock = (BLOCK_X * BLOCK_Y) < 32u;
                stageSeed = AstcSelectBestSeed2P(baseX, baseY, effMode);
                p2Params = AstcPreparePartition2(stageSeed, smallBlock);
                AstcFitBothPartitions2P(baseX, baseY, effMode, p2Params, sE0_p0, sE1_p0, sE0_p1, sE1_p1);
#if BLOCK_X >= 5
                candCount = 4u;
#else
                candCount = 2u;
#endif
            }
#endif

            uint cachedGW = 0u, cachedGH = 0u;
            [loop] for (uint ci = 0u; ci < candCount; ++ci)
            {
                uint bm = 0u, gw = 4u, gh = 4u, wQ = 0u, epQ = 0u;
                if (isFinalPass)
                {
                    bm = best.blockMode; gw = best.gridW; gh = best.gridH; wQ = best.wQuant; epQ = best.epQuant;
                }
                else if (stage == 0u)
                {
#if defined(ASTC_NO_2P)
                    if (!hasAlpha)
                    {
#if BLOCK_X == 4
                        if (ci == 0u)      { bm = 0x251u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_12; epQ = ASTC_QUANT_256; }
                        else               { bm = 0x242u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_16; epQ = ASTC_QUANT_192; }
#elif BLOCK_X == 5
                        if (ci == 0u)      { bm = 0x251u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_12; epQ = ASTC_QUANT_256; }
                        else if (ci == 1u) { bm = 0x0E3u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_192; }
                        else               { bm = 0x0F3u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_64;  }
#elif BLOCK_X == 6
                        if (ci == 0u)      { bm = 0x108u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_80;  }
                        else if (ci == 1u) { bm = 0x114u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_3;  epQ = ASTC_QUANT_256; }
                        else if (ci == 2u) { bm = 0x0E3u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_192; }
                        else               { bm = 0x251u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_12; epQ = ASTC_QUANT_256; }
#else
                        if (ci == 0u)      { bm = 0x0E3u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_192; }
                        else if (ci == 1u) { bm = 0x114u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_3;  epQ = ASTC_QUANT_256; }
                        else if (ci == 2u) { bm = 0x108u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_80;  }
                        else               { bm = 0x251u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_12; epQ = ASTC_QUANT_256; }
#endif
                    }
                    else
                    {
#if BLOCK_X == 4
                        if (ci == 0u)      { bm = 0x053u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_192; }
                        else               { bm = 0x043u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_256; }
#elif BLOCK_X == 5
                        if (ci == 0u)      { bm = 0x053u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_192; }
                        else if (ci == 1u) { bm = 0x0E2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
                        else               { bm = 0x0F2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_5;  epQ = ASTC_QUANT_80;  }
#elif BLOCK_X == 6
                        if (ci == 0u)      { bm = 0x114u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_3;  epQ = ASTC_QUANT_96;  }
                        else if (ci == 1u) { bm = 0x108u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_24;  }
                        else if (ci == 2u) { bm = 0x0E2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
                        else               { bm = 0x053u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_192; }
#else
                        if (ci == 0u)      { bm = 0x0E2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
                        else if (ci == 1u) { bm = 0x0F2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_5;  epQ = ASTC_QUANT_80;  }
                        else if (ci == 2u) { bm = 0x114u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_3;  epQ = ASTC_QUANT_96;  }
                        else               { bm = 0x053u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_192; }
#endif
                    }
#else
                    if (!hasAlpha)
                    {
                        if (ci == 0u)      { bm = 0x251u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_12; epQ = ASTC_QUANT_256; }
                        else if (ci == 1u) { bm = 0x242u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_16; epQ = ASTC_QUANT_192; }
#if BLOCK_X >= 5
                        else if (ci == 2u) { bm = 0x252u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_20; epQ = ASTC_QUANT_96;  }
                        else if (ci == 3u) { bm = 0x0F2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_5;  epQ = ASTC_QUANT_256; }
                        else if (ci == 4u) { bm = 0x0E3u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_192; }
#if BLOCK_X >= 6
                        else if (ci == 5u) { bm = 0x0F3u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_64;  }
                        else if (ci == 6u) { bm = 0x114u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_3;  epQ = ASTC_QUANT_256; }
                        else if (ci == 7u) { bm = 0x108u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_80;  }
                        else if (ci == 8u) { bm = 0x143u; gw = 6u; gh = 4u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_256; }
#if BLOCK_X >= 8
                        else if (ci == 9u) { bm = 0x04Fu; gw = 4u; gh = 6u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_256; }
                        else if (ci == 10u){ bm = 0x046u; gw = 8u; gh = 4u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
                        else               { bm = 0x04Au; gw = 4u; gh = 8u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
#else
                        else               { bm = 0x04Fu; gw = 4u; gh = 6u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_256; }
#endif
#else
                        else               { bm = 0x0F3u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_64;  }
#endif
#else
                        else               { bm = 0x252u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_20; epQ = ASTC_QUANT_96;  }
#endif
                    }
                    else
                    {
                        if (ci == 0u)      { bm = 0x043u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_6;  epQ = ASTC_QUANT_256; }
                        else if (ci == 1u) { bm = 0x053u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_8;  epQ = ASTC_QUANT_192; }
#if BLOCK_X >= 5
                        else if (ci == 2u) { bm = 0x251u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_12; epQ = ASTC_QUANT_96;  }
                        else if (ci == 3u) { bm = 0x0E2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
#if BLOCK_X >= 6
                        else if (ci == 4u) { bm = 0x0F2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_5;  epQ = ASTC_QUANT_80;  }
                        else if (ci == 5u) { bm = 0x114u; gw = 6u; gh = 6u; wQ = ASTC_QUANT_3;  epQ = ASTC_QUANT_96;  }
                        else if (ci == 6u) { bm = 0x142u; gw = 6u; gh = 4u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
                        else               { bm = 0x04Eu; gw = 4u; gh = 6u; wQ = ASTC_QUANT_4;  epQ = ASTC_QUANT_192; }
#else
                        else               { bm = 0x0F2u; gw = 5u; gh = 5u; wQ = ASTC_QUANT_5;  epQ = ASTC_QUANT_80;  }
#endif
#else
                        else               { bm = 0x251u; gw = 4u; gh = 4u; wQ = ASTC_QUANT_12; epQ = ASTC_QUANT_96;  }
#endif
                    }
#endif
                }
                else if (stage == 1u)
                {
                    uint4 cfg;
                    if (isNormal)
                    {
                        cfg = (ci == 0u) ? uint4(0x452u, 4u, ASTC_QUANT_5, ASTC_QUANT_256)
                            : (ci == 1u) ? uint4(0x442u, 4u, ASTC_QUANT_4, ASTC_QUANT_256)
                            : (ci == 2u) ? uint4(0x4F1u, 5u, ASTC_QUANT_3, ASTC_QUANT_128)
                                         : uint4(0x4E1u, 5u, ASTC_QUANT_2, ASTC_QUANT_256);
                    }
                    else if (!hasAlpha)
                    {
                        cfg = (ci == 0u) ? uint4(0x451u, 4u, ASTC_QUANT_3, ASTC_QUANT_256)
                            : (ci == 1u) ? uint4(0x442u, 4u, ASTC_QUANT_4, ASTC_QUANT_160)
                                         : uint4(0x4E1u, 5u, ASTC_QUANT_2, ASTC_QUANT_256);
                    }
                    else
                    {
                        cfg = (ci == 0u) ? uint4(0x451u, 4u, ASTC_QUANT_3, ASTC_QUANT_128)
                            : (ci == 1u) ? uint4(0x442u, 4u, ASTC_QUANT_4, ASTC_QUANT_48)
                                         : uint4(0x4E1u, 5u, ASTC_QUANT_2, ASTC_QUANT_160);
                    }
                    bm = cfg.x; gw = cfg.y; gh = cfg.y; wQ = cfg.z; epQ = cfg.w;
                }
#if ASTC_ENABLE_2P
                else
                {
                    uint4 cfg;
                    if (!hasAlpha)
                    {
                        if (ci == 0u)      cfg = uint4(0x042u, 4u, ASTC_QUANT_4, ASTC_QUANT_40);
                        else if (ci == 1u) cfg = uint4(0x043u, 4u, ASTC_QUANT_6, ASTC_QUANT_24);
                        else if (ci == 2u) cfg = uint4(0x0F1u, 5u, ASTC_QUANT_3, ASTC_QUANT_24);
                        else               cfg = uint4(0x0E2u, 5u, ASTC_QUANT_4, ASTC_QUANT_16);
                    }
                    else
                    {
                        if (ci == 0u)      cfg = uint4(0x051u, 4u, ASTC_QUANT_3, ASTC_QUANT_20);
                        else if (ci == 1u) cfg = uint4(0x042u, 4u, ASTC_QUANT_4, ASTC_QUANT_16);
                        else if (ci == 2u) cfg = uint4(0x0E1u, 5u, ASTC_QUANT_2, ASTC_QUANT_24);
                        else               cfg = uint4(0x0F1u, 5u, ASTC_QUANT_3, ASTC_QUANT_12);
                    }
                    bm = cfg.x; gw = cfg.y; gh = cfg.y; wQ = cfg.z; epQ = cfg.w;
                }
#endif

                if (gw != cachedGW || gh != cachedGH)
                {
#if ASTC_ENABLE_2P
                    if (effStage == 2u)
                    {
                        AstcComputeWeightGrid2P(baseX, baseY, effMode, stageSeed, sE0_p0, sE1_p0, sE0_p1, sE1_p1, gw, gh);
                    }
                    else
#endif
                    {
                        AstcComputeWeightGrid1P(baseX, baseY, effMode, stageCcs, sE0_p0, sE1_p0, gw, gh);
                        if (effStage == 1u)
                        {
                            AstcComputePlane1WeightGrid(baseX, baseY, effMode, stageCcs, AstcGetChannel(sE0_p0, stageCcs), AstcGetChannel(sE1_p0, stageCcs), gw, gh);
                        }
                    }
                    cachedGW = gw;
                    cachedGH = gh;
                }

                bool runEval = !isFinalPass;
                float refitOrigErr = 0.0;
                float4 evalE0 = sE0_p0, evalE1 = sE1_p0;

                if (isFinalPass)
                {
                    uint gridCount = gw * gh;
                    bool isDualFinal = (effStage == 1u);
                    uint planes = isDualFinal ? 2u : 1u;
                    [loop] for (uint k = 0u; k < gridCount; ++k)
                    {
                        uint packedUq = 0u;
                        [loop] for (uint pl = 0u; pl < planes; ++pl)
                        {
                            float wf = asfloat((pl == 0u) ? g_AstcGrid[k].x : g_AstcGrid[k].y);
                            uint uqP;
                            AstcSetBiseVal(isDualFinal ? (2u * k + pl) : k, AstcQuantizeWeight(wf, wQ, uqP));
                            packedUq |= (uqP << (pl * 8u));
                        }
                        g_AstcGrid[k].z = packedUq;
                    }
                    finalTotalWeights = isDualFinal ? (gridCount * 2u) : gridCount;

                    if (effStage < 2u && _AstcQuality >= 1u)
                    {
                        runEval = AstcSolveRefitEndpoints(baseX, baseY, effMode, isDualFinal, stageCcs, gw, gh, best.e0, best.e1, refitOrigErr, evalE0, evalE1);
                    }
                }

                if (runEval)
                {
#if ASTC_ENABLE_2P
                    AstcTryCandidate(baseX, baseY, effMode, effStage, stageCcs, isFinalPass, refitOrigErr, stageSeed, p2Params, evalE0, evalE1, sE0_p1, sE1_p1, bm, gw, gh, wQ, epQ, best, bestChanErr);
#else
                    AstcTryCandidate(baseX, baseY, effMode, effStage, stageCcs, isFinalPass, refitOrigErr, evalE0, evalE1, bm, gw, gh, wQ, epQ, best, bestChanErr);
#endif
                }
            }
        }
    }
    resultBlock = AstcPackFinalBlock(effMode, best, finalTotalWeights);
#endif // !ASTC_FAST_ONLY
    }
    return resultBlock;
}

#endif // ASTC_GPU_CORE_HLSL

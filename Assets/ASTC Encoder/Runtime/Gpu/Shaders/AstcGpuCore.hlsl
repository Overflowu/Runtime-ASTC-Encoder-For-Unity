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
            uint w0;
            ASTC_EVAL_INFILL(g_AstcGrid, x, y, BLOCK_X, BLOCK_Y, gridW, gridH, w0);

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
                    uint w1;
                    ASTC_EVAL_INFILL_SHIFT(g_AstcGrid, 8u, x, y, BLOCK_X, BLOCK_Y, gridW, gridH, w1);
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
            uint w0_64;
            ASTC_EVAL_INFILL(g_AstcGrid, x, y, BLOCK_X, BLOCK_Y, gridW, gridH, w0_64);
            float w0 = (float)w0_64 * (1.0 / 64.0);
            float omw0 = 1.0 - w0;

            float4 recon = lerp(curUqE0, curUqE1, w0);
            float w1 = w0;
            if (isDualPlane)
            {
                uint w1_64;
                ASTC_EVAL_INFILL_SHIFT(g_AstcGrid, 8u, x, y, BLOCK_X, BLOCK_Y, gridW, gridH, w1_64);
                w1 = (float)w1_64 * (1.0 / 64.0);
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
    AstcQuantizeEndpoints(c.e0, c.e1, effMode, c.epQuant, 0u, uqE0, uqE1, dummySwapped);

    uint4 block = uint4(0u, 0u, 0u, 0u);
    bool weightsPackedDirect = false;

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

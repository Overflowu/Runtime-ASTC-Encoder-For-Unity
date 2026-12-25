#if defined(ASTC_FIT_ORM_RANGE)
#include "AstcGpuFitOrmRange4x4.hlsl"
#endif

uint4 AstcFitTierSearch4x4(float4 pixels[16], float4 low, float4 high, float4 sum,
    uint2 extent, uint fastFamily, uint4 best, uint2 bestError, bool thorough)
{
    float4 spread = high - low;
    bool opaque = low.a == 255.0;
    float span = max(spread.r, max(spread.g, spread.b));
    if (!opaque) span = max(span, spread.a);
    float4 axis = spread.r == span ? float4(1,0,0,0) : spread.g == span ? float4(0,1,0,0)
                : spread.b == span ? float4(0,0,1,0) : float4(0,0,0,1);
    float4 mean = sum / 16.0;
    float4 covariance = 0.0;
    [unroll] for (uint i=0u; i<16u; ++i)
    {
        float4 d = pixels[i] - mean;
        covariance += d * dot(d, axis);
    }
    float4 slope = covariance / max(dot(covariance,axis), 1e-6);
    float4 initial0 = mean + slope * dot(low - mean,axis);
    float4 initial1 = mean + slope * dot(high - mean,axis);

    // Candidate loops index the same RGBA8 inputs repeatedly. Store each
    // texel in one lane to reduce the live footprint of the indexed arrays.
    [unroll] for (uint k = 0u; k < 16u; ++k)
    {
        uint4 bytes = (uint4)pixels[k];
        g_AstcFitPixels[k] = bytes.r | (bytes.g << 8u) | (bytes.b << 16u) | (bytes.a << 24u);
    }

    uint original = opaque ? (span <= 32.0 ? kFitRgbQ12 : kFitRgbQ24)
                           : (fastFamily == 0x442u ? kFitSeparateAlpha : kFitRgbaQ8);
    uint alternate = opaque ? (original == kFitRgbQ12 ? kFitRgbQ24 : kFitRgbQ12)
                            : (original == kFitSeparateAlpha ? kFitRgbaQ8 : kFitSeparateAlpha);
    float4 first = initial0, last = initial1;
    // Preserve the Medium candidate sequence and incumbent before extending the search.
#if defined(ASTC_FIT_CENTER_PREFIX) && defined(SHADER_API_VULKAN)
    if (original == kFitSeparateAlpha)
    {
        first.a = low.a;
        last.a = high.a;
    }
    AstcFitCenterTrial4x4(extent, original, true, sum, first, last, bestError, best);
    if ((bestError.x | bestError.y) != 0u)
        AstcFitCenterTrial4x4(extent, original, false, sum, first, last, bestError, best);
#else
    if (original == kFitSeparateAlpha)
    {
        first.a = low.a;
        last.a = high.a;
    }
    AstcFitTrial(extent, original, true, sum, first, last, bestError, best);
    if ((bestError.x | bestError.y) != 0u)
        AstcFitTrial(extent, original, true, sum, first, last, bestError, best);
#endif
    if (opaque && bestError.x != 0u)
        AstcFitRgbDualPlanes(low, high, mean, sum.rgb, extent, false, bestError, best);

    // A low-error Medium result needs no extra candidates in this profile.
    // The incumbent score tracks summed RGB error and independent alpha error.
    if (!thorough || all(bestError <= 8u))
        return best;

    [loop] for (uint trial = 2u; trial < (opaque ? 6u : 8u); ++trial)
    {
        uint mode = (trial == 2u || trial == 3u || trial == 5u) ? alternate : original;
        if (trial >= 6u)
            mode = kFitRgbaQ12;
        if (trial == 2u || trial == 4u || trial == 5u || trial == 6u)
        {
            first = initial0;
            last = initial1;
            if (mode == kFitSeparateAlpha) { first.a = low.a; last.a = high.a; }
            if (trial == 4u || trial == 5u)
            {
                float4 shift = sign(last - first) * max(abs(last - first) * 0.035, 0.75);
                first -= shift;
                last += shift;
            }
        }
        AstcFitTrial(extent, mode, false, sum, first, last, bestError, best);
        if ((bestError.x | bestError.y) == 0u)
            break;
    }
    if (opaque && bestError.x != 0u)
        AstcFitRgbDualPlanes(low, high, mean, sum.rgb, extent, true, bestError, best);
    return best;
}

uint4 AstcFitMediumWithScore4x4(float4 pixels[16], float4 low, float4 high, float4 sum,
    uint2 extent, uint fastFamily, uint4 best, inout uint2 bestError)
{
    float4 spread = high - low;
    bool opaque = low.a == 255.0;
    float span = max(spread.r, max(spread.g, spread.b));
    if (!opaque) span = max(span, spread.a);
    float4 axis = spread.r == span ? float4(1,0,0,0) : spread.g == span ? float4(0,1,0,0)
                : spread.b == span ? float4(0,0,1,0) : float4(0,0,0,1);
    float4 mean = sum / 16.0;
    float4 covariance = 0.0;
    [unroll] for (uint i=0u; i<16u; ++i)
    {
        float4 d = pixels[i] - mean;
        covariance += d * dot(d, axis);
    }
    float4 slope = covariance / max(dot(covariance,axis), 1e-6);
    float4 initial0 = mean + slope * dot(low - mean,axis);
    float4 initial1 = mean + slope * dot(high - mean,axis);

    // Candidate loops index the same RGBA8 inputs repeatedly. Store each
    // texel in one lane to reduce the live footprint of the indexed arrays.
    [unroll] for (uint k = 0u; k < 16u; ++k)
    {
        uint4 bytes = (uint4)pixels[k];
        g_AstcFitPixels[k] = bytes.r | (bytes.g << 8u) | (bytes.b << 16u) | (bytes.a << 24u);
    }

    uint original = opaque ? (span <= 32.0 ? kFitRgbQ12 : kFitRgbQ24)
                           : (fastFamily == 0x442u ? kFitSeparateAlpha : kFitRgbaQ8);
    uint alternate = opaque ? (original == kFitRgbQ12 ? kFitRgbQ24 : kFitRgbQ12)
                            : (original == kFitSeparateAlpha ? kFitRgbaQ8 : kFitSeparateAlpha);
    float4 first = initial0, last = initial1;
    // Preserve the Medium candidate sequence and incumbent before extending the search.
#if defined(ASTC_FIT_CENTER_PREFIX) && defined(SHADER_API_VULKAN)
    if (original == kFitSeparateAlpha)
    {
        first.a = low.a;
        last.a = high.a;
    }
    AstcFitCenterTrial4x4(extent, original, true, sum, first, last, bestError, best);
    if ((bestError.x | bestError.y) != 0u)
        AstcFitCenterTrial4x4(extent, original, false, sum, first, last, bestError, best);
#else
    if (original == kFitSeparateAlpha)
    {
        first.a = low.a;
        last.a = high.a;
    }
    AstcFitTrial(extent, original, true, sum, first, last, bestError, best);
    if ((bestError.x | bestError.y) != 0u)
        AstcFitTrial(extent, original, true, sum, first, last, bestError, best);
#endif
    if (opaque && bestError.x != 0u)
        AstcFitRgbDualPlanes(low, high, mean, sum.rgb, extent, false, bestError, best);

    return best;
}

uint4 AstcFitThoroughContinuation4x4(float4 pixels[16], float4 low, float4 high, float4 sum,
    uint2 extent, uint fastFamily, uint4 best, uint2 bestError)
{
    float4 spread = high - low;
    bool opaque = low.a == 255.0;
    float span = max(spread.r, max(spread.g, spread.b));
    if (!opaque) span = max(span, spread.a);
    float4 axis = spread.r == span ? float4(1,0,0,0) : spread.g == span ? float4(0,1,0,0)
                : spread.b == span ? float4(0,0,1,0) : float4(0,0,0,1);
    float4 mean = sum / 16.0;
    float4 covariance = 0.0;
    [unroll] for (uint i=0u; i<16u; ++i)
    {
        float4 d = pixels[i] - mean;
        covariance += d * dot(d, axis);
    }
    float4 slope = covariance / max(dot(covariance,axis), 1e-6);
    float4 initial0 = mean + slope * dot(low - mean,axis);
    float4 initial1 = mean + slope * dot(high - mean,axis);

    // Candidate loops index the same RGBA8 inputs repeatedly. Store each
    // texel in one lane to reduce the live footprint of the indexed arrays.
    [unroll] for (uint k = 0u; k < 16u; ++k)
    {
        uint4 bytes = (uint4)pixels[k];
        g_AstcFitPixels[k] = bytes.r | (bytes.g << 8u) | (bytes.b << 16u) | (bytes.a << 24u);
    }

    uint original = opaque ? (span <= 32.0 ? kFitRgbQ12 : kFitRgbQ24)
                           : (fastFamily == 0x442u ? kFitSeparateAlpha : kFitRgbaQ8);
    uint alternate = opaque ? (original == kFitRgbQ12 ? kFitRgbQ24 : kFitRgbQ12)
                            : (original == kFitSeparateAlpha ? kFitRgbaQ8 : kFitSeparateAlpha);
    float4 first = initial0, last = initial1;
    [loop] for (uint trial = 2u; trial < (opaque ? 6u : 8u); ++trial)
    {
        uint mode = (trial == 2u || trial == 3u || trial == 5u) ? alternate : original;
        if (trial >= 6u)
            mode = kFitRgbaQ12;
        if (trial == 2u || trial == 4u || trial == 5u || trial == 6u)
        {
            first = initial0;
            last = initial1;
            if (mode == kFitSeparateAlpha) { first.a = low.a; last.a = high.a; }
            if (trial == 4u || trial == 5u)
            {
                float4 shift = sign(last - first) * max(abs(last - first) * 0.035, 0.75);
                first -= shift;
                last += shift;
            }
        }
        AstcFitTrial(extent, mode, false, sum, first, last, bestError, best);
        if ((bestError.x | bestError.y) == 0u)
            break;
    }
    if (opaque && bestError.x != 0u)
        AstcFitRgbDualPlanes(low, high, mean, sum.rgb, extent, true, bestError, best);
    return best;
}

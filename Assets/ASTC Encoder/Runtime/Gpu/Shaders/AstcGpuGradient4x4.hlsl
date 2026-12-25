#ifndef ASTC_GPU_GRADIENT_4X4_HLSL
#define ASTC_GPU_GRADIENT_4X4_HLSL

#include "AstcPopCount16Gles.hlsl"

struct GradientFit
{
    uint3 low;
    uint3 high;
    uint plane;
    uint score;
    bool q3;
    uint sharedMask;
};

// Expand a 16-bit plane to the even bits in the interleaved Q2 stream.
uint GradientSpread16(uint bits)
{
    bits = (bits | (bits << 8u)) & 0x00ff00ffu;
    bits = (bits | (bits << 4u)) & 0x0f0f0f0fu;
    bits = (bits | (bits << 2u)) & 0x33333333u;
    return (bits | (bits << 1u)) & 0x55555555u;
}

void GradientTryAdjacent(uint3 bits, uint3 low, uint3 span, uint isolated, uint driver, inout GradientFit best)
{
    uint linked = 3u - isolated - driver;
    uint highGroup = bits[driver] & (0u - span[driver]);
    uint linkMask = bits[linked] & (0u - span[linked]);
    uint lowCount = 16u - AstcPopCount16(highGroup);
    uint highCount = 16u - lowCount;
    uint lowHits = AstcPopCount16(linkMask & (65535u ^ highGroup));
    uint highHits = AstcPopCount16(linkMask & highGroup);
    bool loBit = 2u * lowHits >= lowCount;
    bool hiBit = 2u * highHits >= highCount;
    if (lowCount == 0u)
        loBit = hiBit;
    if (highCount == 0u)
        hiBit = loBit;
    uint score = min(lowHits, lowCount-lowHits) + min(highHits, highCount-highHits);
    if (score < best.score)
    {
        uint3 first = low;
        uint3 last = low+span;
        first[linked] = low[linked] + (uint)loBit * span[linked];
        last[linked] = low[linked] + (uint)hiBit * span[linked];
        if (span[driver] == 0u)
        {
            first = low;
            last = low + span;
            score = 0u;
        }
        best.low = first;
        best.high = last;
        best.plane = isolated;
        best.score = score;
        best.q3 = false;
        best.sharedMask = span[driver] == 0u ? linkMask : highGroup;
    }
}

// A two-channel Q3 fit needs only the masks for decoded ranks 1 and 2.
uint2 GradientSharedTritMasks(uint a, uint a2, uint b, uint b2, uint spanA, uint spanB, bool crossed)
{
    const uint full = 65535u;
    if (spanA == 0u)
    {
        if (spanB == 0u) return 0u;
        if (spanB == 1u) return crossed ? uint2(0u, full ^ b) : uint2(b, 0u);
        return crossed ? uint2(b ^ b2, full ^ b) : uint2(b ^ b2, b2);
    }
    if (spanB == 0u)
        return spanA == 1u ? uint2(a, 0u) : uint2(a ^ a2, a2);
    if (spanA == 1u && spanB == 1u)
        return crossed ? uint2(a & b, a & (full ^ b)) : uint2(a & b, 0u);
    if (spanA == 1u)
        return crossed ? uint2(a & b & (full ^ b2), full ^ b) : uint2(a & b & (full ^ b2), b2);
    if (spanB == 1u)
        return crossed ? uint2(a & (b | (full ^ a2)), a2 & (full ^ b)) : uint2(a & b & (full ^ a2), a2);
    if (crossed)
        return uint2(((full ^ a) & (full ^ b)) | ((a ^ a2) & (full ^ b2)) | (a2 & b), a2 & (full ^ b));
    return uint2(((full ^ a) & b2) | ((a ^ a2) & b) | (a2 & (full ^ b2)), a2 & b2);
}

uint GradientReadTrit(uint one, uint two, uint index)
{
    return ((one >> index) & 1u) | (((two >> index) & 1u) << 1u);
}

void GradientTryQ3Mask(uint3 lowerBits, uint3 upperBits, uint3 low, uint3 span,
                       uint isolated, uint pairedA, uint pairedB, inout GradientFit best)
{
    uint a = lowerBits[pairedA], a2 = upperBits[pairedA];
    uint b = lowerBits[pairedB], b2 = upperBits[pairedB];
    uint spanA = span[pairedA], spanB = span[pairedB];
    uint aligned = 0u, crossed = 0u;
    if (spanA == 2u && spanB == 2u)
    {
        aligned = AstcPopCount16(a ^ b) + AstcPopCount16(a2 ^ b2);
        crossed = AstcPopCount16(a ^ b2 ^ 65535u) + AstcPopCount16(a2 ^ b ^ 65535u);
    }
    else if (spanA != 0u && spanB != 0u)
    {
        aligned = AstcPopCount16(a ^ b);
        crossed = spanA == 2u ? AstcPopCount16(a2 ^ b ^ 65535u) :
                 (spanB == 2u ? AstcPopCount16(a ^ b2 ^ 65535u) : AstcPopCount16((a | b) ^ 65535u));
    }

    uint score = min(aligned, crossed);
    if (score < best.score)
    {
        best.low = low;
        best.high = low + span;
        if (crossed < aligned)
        {
            best.low[pairedB] += spanB;
            best.high[pairedB] -= spanB;
        }
        best.plane = isolated;
        best.score = score;
        best.q3 = true;
        best.sharedMask = (uint)(crossed < aligned);
    }
}
uint4 GradientSerialize(GradientFit fit, uint3 bits1, uint3 bits2)
{
    uint isolate = fit.plane;
    uint p0 = (isolate + 1u) % 3u;
    uint p1 = (isolate + 2u) % 3u;
    bool swapped = fit.low.r + fit.low.g + fit.low.b > fit.high.r + fit.high.g + fit.high.b;
    if (swapped)
    {
        uint3 swap = fit.low;
        fit.low = fit.high;
        fit.high = swap;
    }
    if (!fit.q3)
    {
        uint3 span = max(fit.low, fit.high) - min(fit.low, fit.high);
        uint independent = span[isolate] != 0u ? bits1[isolate] : 0u;
        uint sharedPlane = fit.sharedMask;
        if (swapped)
        {
            sharedPlane ^= 65535u;
            if (span[isolate] != 0u)
                independent ^= 65535u;
        }
        uint4 block = AstcFitPackLiteralQ256(uint4(fit.low,255u),uint4(fit.high,255u),true);
        block.x = (block.x & ~2047u) | 0x441u;
        block.z |= isolate << 30u;
        block.w = reversebits(GradientSpread16(sharedPlane) | (GradientSpread16(independent) << 1u));
        return block;
    }
    uint3 spanQ3 = max(fit.low, fit.high) - min(fit.low, fit.high);
    uint2 planes = GradientSharedTritMasks(bits1[p0], bits2[p0], bits1[p1], bits2[p1],
                                          spanQ3[p0], spanQ3[p1], fit.sharedMask != 0u);
    uint isolatedOne = bits1[isolate] ^ bits2[isolate];
    uint isolatedTwo = bits2[isolate];
    isolatedOne &= 0u - (uint)(spanQ3[isolate] != 0u);
    isolatedTwo &= 0u - (uint)(spanQ3[isolate] > 1u);
    if (swapped)
    {
        planes.y = 65535u ^ (planes.x | planes.y);
        isolatedTwo = 65535u ^ (isolatedOne | isolatedTwo);
    }
    uint allOne = GradientSpread16(planes.x) | (GradientSpread16(isolatedOne) << 1u);
    uint allTwo = GradientSpread16(planes.y) | (GradientSpread16(isolatedTwo) << 1u);
    uint4 block = AstcFitPackLiteralQ256(uint4(fit.low,255u),uint4(fit.high,255u),false);
    uint packed[7];
    [unroll] for (uint group = 0u; group < 6u; ++group)
    {
        uint first = 5u*group;
        packed[group] = AstcPack5Trits(GradientReadTrit(allOne,allTwo,first),
                                     GradientReadTrit(allOne,allTwo,first+1u),
                                     GradientReadTrit(allOne,allTwo,first+2u),
                                     GradientReadTrit(allOne,allTwo,first+3u),
                                     GradientReadTrit(allOne,allTwo,first+4u));
    }
    packed[6] = (GradientReadTrit(allOne,allTwo,31u) << 2u) | GradientReadTrit(allOne,allTwo,30u);
    uint stream0 = packed[0] | (packed[1] << 8u) | (packed[2] << 16u) | (packed[3] << 24u);
    uint stream1 = packed[4] | (packed[5] << 8u) | (packed[6] << 16u);
    block.x = (block.x & ~2047u) | 0x451u;
    block.z |= reversebits(stream1) | (fit.plane << 10u);
    block.w = reversebits(stream0);
    return block;
}

uint4 GradientFinish(uint3 lowBits, uint3 highBits, uint3 sourceLow, uint3 span, uint range)
{
    GradientFit best = (GradientFit)0;
    best.score = 0xffffffffu;
    if (range <= 1u)
    {
        [unroll] for (uint isolated = 0u; isolated < 3u; ++isolated)
        {
            GradientTryAdjacent(lowBits, sourceLow, span, isolated, (isolated+1u)%3u, best);
            GradientTryAdjacent(lowBits, sourceLow, span, isolated, (isolated+2u)%3u, best);
        }
    }
    else
    {
        GradientTryQ3Mask(lowBits, highBits, sourceLow, span, 0u, 1u, 2u, best);
        GradientTryQ3Mask(lowBits, highBits, sourceLow, span, 1u, 2u, 0u, best);
        GradientTryQ3Mask(lowBits, highBits, sourceLow, span, 2u, 0u, 1u, best);
    }
    return GradientSerialize(best, lowBits, highBits);
}

bool AstcTryNarrowSrgbGradient(float4 pixels[16], float4 sourceLow, float4 sourceHigh, out uint4 block)
{
    block = 0u;
    float3 rawSpan = sourceHigh.rgb - sourceLow.rgb;
    // A distance of two byte values is never larger than 0.018 in linear sRGB.
    if (sourceLow.a != 1.0 || max(rawSpan.r, max(rawSpan.g, rawSpan.b)) > 0.018)
        return false;
    uint3 low = (uint3)AstcFitSourceToBytes(sourceLow).rgb;
    uint3 high = (uint3)AstcFitSourceToBytes(sourceHigh).rgb;
    uint3 span = high - low;
    uint range = max(span.r, max(span.g, span.b));
    if (range > 2u)
        return false;

    uint3 lower = 0u, upper = 0u;
    // At mip 0 a byte sRGB source maps to one sampled value per input code.
    [unroll] for (uint texel = 0u; texel < 16u; ++texel)
    {
        lower |= (uint3)(pixels[texel].rgb > sourceLow.rgb) << texel;
        upper |= (uint3)(pixels[texel].rgb >= sourceHigh.rgb) << texel;
    }
    upper &= 0u - (uint3)(span == 2u);
    if (!any((lower ^ upper) & (0u - (uint3)(span == 2u))))
    {
        uint3 flipped = lower ^ ((0u - (lower & 1u)) & 65535u);
        uint sharedPlane = span.r > 0u ? flipped.r : (span.g > 0u ? flipped.g : flipped.b);
        if (all((flipped == sharedPlane) | (span == 0u)))
        {
            uint3 first = low + (lower & 1u) * span;
            uint3 last = low + ((lower & 1u) ^ 1u) * span;
            if (dot(first,1u) > dot(last,1u))
            {
                uint3 temp = first;
                first = last;
                last = temp;
                sharedPlane ^= 65535u;
            }
            block = AstcFitPackLiteralQ256(uint4(first,255u), uint4(last,255u), true);
            uint bits = GradientSpread16(sharedPlane);
            block.w = reversebits(bits | (bits << 1u));
            return true;
        }
    }
    block = GradientFinish(lower, upper, low, span, range);
    return true;
}

#endif

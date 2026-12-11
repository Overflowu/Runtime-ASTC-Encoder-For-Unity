#ifndef ASTC_GPU_FIT_CHANNELS_4X4
#define ASTC_GPU_FIT_CHANNELS_4X4

// Below the Q160 palette midpoint, groups of eight contain 0, 1, 3, 4 and 6.
// The upper half is the bytewise reflection of the lower half.
uint3 AstcFitQuantizeQ160(float3 endpoint)
{
    uint3 bytes = (uint3)floor(clamp(endpoint, 0.0, 255.0) + 0.5);
    uint3 upper = bytes >> 7u;
    uint3 folded = bytes ^ (upper * 255u);
    uint3 group = folded >> 3u;
    uint3 remainder = folded & 7u;
    uint3 quint = (uint3)(remainder >= 1u) + (uint3)(remainder >= 3u)
                + (uint3)(remainder >= 4u) + (uint3)(remainder >= 6u);
    return (quint << 5u) | (group << 1u) | upper;
}

uint3 AstcFitUnquantizeQ160(uint3 code)
{
    uint3 folded = (((code >> 1u) & 15u) << 3u) + ((3u * (code >> 5u)) >> 1u);
    return folded ^ ((code & 1u) * 255u);
}

// Three Q160 values occupy 22 bits: 5+3, 5+2 and 5+2.
uint AstcFitPackQ160Group(uint a, uint b, uint c)
{
    uint q = AstcPack3Quints(a >> 5u, b >> 5u, c >> 5u);
    return (a & 31u) | ((q & 7u) << 5u) | ((b & 31u) << 8u)
         | ((q & 24u) << 10u) | ((c & 31u) << 15u) | ((q & 96u) << 15u);
}

#if defined(ASTC_FIT_ORM_COMMAND)
uint4 AstcFitPackQ160Dual(uint3 first, uint3 last, uint component, uint2 weights)
{
    uint3 firstBytes = AstcFitUnquantizeQ160(first);
    uint3 lastBytes = AstcFitUnquantizeQ160(last);
    uint firstSum = firstBytes.r + firstBytes.g + firstBytes.b;
    uint lastSum = lastBytes.r + lastBytes.g + lastBytes.b;
    uint mask = 0u - (uint)(firstSum > lastSum);
    uint3 exchanged = (first ^ last) & mask;
    first ^= exchanged;
    last ^= exchanged;
    // Reversing both planes keeps the palette interpolation identical.
    weights ^= mask;
    uint group0 = AstcFitPackQ160Group(first.r, last.r, first.g);
    uint group1 = AstcFitPackQ160Group(last.g, first.b, last.b);
    return uint4(0x10442u | (group0 << 17u), (group0 >> 15u) | (group1 << 7u) | (component << 30u),
        AstcReverseBits32(weights.y), AstcReverseBits32(weights.x));
}
#endif

uint AstcFitQ16Weight(uint rank)
{
    return (rank << 2u) + (rank >> 2u) + (rank >> 3u);
}

uint AstcFitAlphaRank(float alpha, float low, float scale)
{
    return (uint)clamp((alpha - low) * scale + 0.5, 0.0, 15.0);
}

// Give the alpha ramp more weight levels when RGB changes little over the block.
uint4 AstcFitAlphaDominant4x4(float4 pixels[16], float4 low, float4 high, float4 sum,
                              uint2 extent, out uint2 error)
{
    float alphaScale = 15.0 / (high.a - low.a);
    float weightSum = 0.0;
    float squaredWeightSum = 0.0;
    float4 weightedPixels = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint rank = AstcFitAlphaRank(pixels[i].a, low.a, alphaScale);
        float weight = float(AstcFitQ16Weight(rank)) / 64.0;
        weightSum += weight;
        squaredWeightSum += weight * weight;
        weightedPixels += weight * pixels[i];
    }
    float determinant = 16.0 * squaredWeightSum - weightSum * weightSum;
    float4 direction = (16.0 * weightedPixels - weightSum * sum) / max(determinant, 1e-6);
    float4 first = (sum - direction * weightSum) / 16.0;
    float4 last = first + direction;
    float4 decodedFirst, decodedLast;
    uint4 codeFirst = AstcFitQuantizeQ48((uint4)floor(clamp(first, 0.0, 255.0) + 0.5), decodedFirst);
    uint4 codeLast = AstcFitQuantizeQ48((uint4)floor(clamp(last, 0.0, 255.0) + 0.5), decodedLast);
    if (dot(decodedFirst.rgb - decodedLast.rgb, float3(1, 1, 1)) > 0.0)
    {
        uint4 code = codeFirst;
        codeFirst = codeLast;
        codeLast = code;
        float4 decoded = decodedFirst;
        decodedFirst = decodedLast;
        decodedLast = decoded;
    }

    // Q16 single-plane weights reserve the same endpoint positions as Q4 dual-plane.
    uint4 block = AstcFitPackDualQ48(codeFirst, codeLast);
    block.x = (block.x & ~2047u) | 0x242u;
    block.y &= 0x3fffffffu;

    float alphaSpan = decodedLast.a - decodedFirst.a;
    alphaScale = 15.0 * alphaSpan / max(alphaSpan * alphaSpan, 1e-6);
    float bias = AstcFitUsesSrgbSource() ? 0.0 : 0.49805 - sum.a / (16.0 * 257.0);
    uint2 weights = 0u;
    error = 0u;
    [unroll] for (uint j = 0u; j < 16u; ++j)
    {
        uint rank = AstcFitAlphaRank(pixels[j].a + bias, decodedFirst.a, alphaScale);
        weights[j >> 3u] |= rank << (4u * (j & 7u));
#if defined(ASTC_FIT_TIERS)
        if ((j & 3u) < extent.x && (j >> 2u) < extent.y)
        {
            uint weight = AstcFitQ16Weight(rank);
            uint4 decoded = AstcFitDecodeBytes((uint4)decodedFirst * (64u - weight) +
                                               (uint4)decodedLast * weight);
            int4 difference = (int4)pixels[j] - (int4)decoded;
            uint4 squared = (uint4)(difference * difference);
            error += uint2(squared.r + squared.g + squared.b, squared.a);
        }
#endif
    }
    block.z = AstcReverseBits32(weights.y);
    block.w = AstcReverseBits32(weights.x);
    return block;
}

float3 AstcFitRgbCovarianceColumn(float3 variance, float3 cross, uint axis)
{
    if (axis == 0u) return float3(variance.r, cross.b, cross.g);
    if (axis == 1u) return float3(cross.b, variance.g, cross.r);
    return float3(cross.g, cross.r, variance.b);
}

bool AstcFitIndependentRgb4x4(float4 pixels[16], float4 low, float4 high, float4 mean, uint2 extent,
                              out uint2 error, out uint4 block)
{
    block = 0u;
    error = 0u;
    float4 span = high - low;
    float spanSquared = dot(span.rgb, span.rgb);
    if (span.a > 0.0 || spanSquared < 1024.0)
        return false;

    float3 variance = 0.0;
    float3 cross = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float3 delta = pixels[i].rgb - mean.rgb;
        variance += delta * delta;
        cross += delta.yzx * delta.zxy;
    }

    // The preserved channel pair has the lowest estimated residual for a shared line.
    float3 pairError = max(0.0, (variance.yzx * variance.zxy - cross * cross) /
                                    max(variance.yzx + variance.zxy, 1.0));
    uint component = pairError.x <= min(pairError.y, pairError.z) ? 0u :
                     pairError.y <= pairError.z ? 1u : 2u;
    uint dominant = variance.r >= max(variance.g, variance.b) ? 0u :
                    variance.g >= variance.b ? 1u : 2u;
    float3 dominantColumn = AstcFitRgbCovarianceColumn(variance, cross, dominant);
    float residual = variance.r + variance.g + variance.b -
                     dot(dominantColumn, dominantColumn) / max(variance[dominant], 1.0);
    // Four levels have three intervals. Compare the expected quantization error
    // across sixteen texels before sacrificing single-plane weight precision.
    float quantizationError = (16.0 / 108.0) * spanSquared;
    if (residual - pairError[component] <= quantizationError)
        return false;

    uint peerA = (component + 1u) % 3u;
    uint peerB = (component + 2u) % 3u;
    uint axis = variance[peerA] >= variance[peerB] ? peerA : peerB;
    float3 channel = component == 0u ? float3(1, 0, 0) :
                     component == 1u ? float3(0, 1, 0) : float3(0, 0, 1);
    float3 slope = AstcFitRgbCovarianceColumn(variance, cross, axis) / max(variance[axis], 1.0);
    float3 first = lerp(mean.rgb + slope * (low[axis] - mean[axis]), low.rgb, channel);
    float3 last = lerp(mean.rgb + slope * (high[axis] - mean[axis]), high.rgb, channel);

    bool opaque = low.a == 255.0;
    uint4 codeFirst, codeLast, decodedFirst, decodedLast;
    if (opaque)
    {
        codeFirst = uint4(AstcFitQuantizeQ160(first), 255u);
        codeLast = uint4(AstcFitQuantizeQ160(last), 255u);
        decodedFirst = uint4(AstcFitUnquantizeQ160(codeFirst.rgb), 255u);
        decodedLast = uint4(AstcFitUnquantizeQ160(codeLast.rgb), 255u);
    }
    else
    {
        float4 firstBytes, lastBytes;
        codeFirst = AstcFitQuantizeQ48(uint4((uint3)floor(clamp(first, 0.0, 255.0) + 0.5), (uint)low.a), firstBytes);
        codeLast = AstcFitQuantizeQ48(uint4((uint3)floor(clamp(last, 0.0, 255.0) + 0.5), (uint)high.a), lastBytes);
        decodedFirst = (uint4)firstBytes;
        decodedLast = (uint4)lastBytes;
    }
    if (decodedFirst.r + decodedFirst.g + decodedFirst.b > decodedLast.r + decodedLast.g + decodedLast.b)
    {
        uint4 code = codeFirst;
        codeFirst = codeLast;
        codeLast = code;
        uint4 decoded = decodedFirst;
        decodedFirst = decodedLast;
        decodedLast = decoded;
    }

    float3 origin = (float3)decodedFirst.rgb;
    float3 direction = (float3)decodedLast.rgb - origin;
    float3 sharedDirection = direction * (1.0 - channel);
    float3 isolated = direction * channel;
    float3 sharedProjection = 3.0 * sharedDirection / max(dot(sharedDirection, sharedDirection), 1e-6);
    float3 isolatedProjection = 3.0 * isolated / max(dot(isolated, isolated), 1e-6);
    float3 bias = AstcFitUsesSrgbSource() ? 0.0 : 0.49805 - mean.rgb / 257.0;
    uint2 weights = 0u;
    [unroll] for (uint j = 0u; j < 16u; ++j)
    {
        float3 pixel = pixels[j].rgb - origin + bias;
        uint sharedRank = (uint)clamp(dot(pixel, sharedProjection) + 0.5, 0.0, 3.0);
        uint isolatedRank = (uint)clamp(dot(pixel, isolatedProjection) + 0.5, 0.0, 3.0);
        weights[j >> 3u] |= (sharedRank | (isolatedRank << 2u)) << (4u * (j & 7u));
#if defined(ASTC_FIT_TIERS)
        if ((j & 3u) < extent.x && (j >> 2u) < extent.y)
        {
            uint sharedWeight = sharedRank * 21u + (sharedRank >> 1u);
            uint isolatedWeight = isolatedRank * 21u + (isolatedRank >> 1u);
            uint3 rgbWeights = (uint3)lerp((float3)sharedWeight, (float3)isolatedWeight, channel);
            uint4 weight = uint4(rgbWeights, sharedWeight);
            uint4 decoded = AstcFitDecodeBytes(decodedFirst * (64u - weight) + decodedLast * weight);
            int4 difference = (int4)pixels[j] - (int4)decoded;
            uint4 squared = (uint4)(difference * difference);
            error += uint2(squared.r + squared.g + squared.b, squared.a);
        }
#endif
    }

    if (opaque)
    {
#if defined(ASTC_FIT_ORM_COMMAND)
        block = AstcFitPackQ160Dual(codeFirst.rgb, codeLast.rgb, component, weights);
        return true;
#else
        uint group0 = AstcFitPackQ160Group(codeFirst.r, codeLast.r, codeFirst.g);
        uint group1 = AstcFitPackQ160Group(codeLast.g, codeFirst.b, codeLast.b);
        block = uint4(0x10442u | (group0 << 17u), (group0 >> 15u) | (group1 << 7u) | (component << 30u), 0u, 0u);
#endif
    }
    else
    {
        block = AstcFitPackDualQ48(codeFirst, codeLast);
        block.y = (block.y & 0x3fffffffu) | (component << 30u);
    }
    block.z = AstcReverseBits32(weights.y);
    block.w = AstcReverseBits32(weights.x);
    return true;
}

#endif

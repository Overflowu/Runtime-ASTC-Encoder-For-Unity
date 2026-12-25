uint AstcFitFullRangeWeight(uint rank)
{
    uint folded = min(rank, 5u - rank);
    uint weight = (folded * 50u) >> 2u;
    return rank == folded ? weight : 64u - weight;
}

uint AstcFitFullRangeCode(uint rank)
{
    uint folded = min(rank, 5u - rank);
    return (folded << 1u) | (uint)(rank != folded);
}

uint AstcFitQ6Symbol(uint2 ranks, uint index)
{
    uint rank = (ranks[index >> 3u] >> (3u * (index & 7u))) & 7u;
    return AstcFitFullRangeCode(rank);
}

uint4 AstcFitPackQ6Weights(uint2 ranks)
{
    uint4 weights = 0u;
    [unroll] for (uint group = 0u; group < 3u; ++group)
    {
        uint i = 5u * group;
        AstcFitWriteTritGroup(weights, 13u * group, 1u, 5u,
            AstcFitQ6Symbol(ranks, i), AstcFitQ6Symbol(ranks, i + 1u),
            AstcFitQ6Symbol(ranks, i + 2u), AstcFitQ6Symbol(ranks, i + 3u),
            AstcFitQ6Symbol(ranks, i + 4u));
    }
    AstcFitWriteTritGroup(weights, 39u, 1u, 1u,
                          AstcFitQ6Symbol(ranks, 15u), 0u, 0u, 0u, 0u);
    return AstcReverse128(weights);
}

float4 AstcFitClampEndpoint(float4 endpoint)
{
    return floor(clamp(endpoint, 0.0, 255.0) + 0.5);
}

bool AstcFitTryFullRange4x4(float4 pixels[16], float4 low, float4 high, float4 sum, uint2 extent,
                            uint channel, inout uint2 bestError, inout uint4 best)
{
    float weightSum = 0.0, squaredWeightSum = 0.0;
    float4 weightedPixels = 0.0;
    float scale = 5.0 / max(high[channel] - low[channel], 1e-6);
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint rank = (uint)clamp((pixels[i][channel] - low[channel]) * scale + 0.5, 0.0, 5.0);
        float weight = (float)AstcFitFullRangeWeight(rank) / 64.0;
        weightSum += weight;
        squaredWeightSum += weight * weight;
        weightedPixels += weight * pixels[i];
    }
    float determinant = 16.0 * squaredWeightSum - weightSum * weightSum;
    float4 direction = (16.0 * weightedPixels - weightSum * sum) / max(determinant, 1e-6);
    float4 first = (sum - direction * weightSum) / 16.0;
    float4 last = first + direction;

    uint4 ep0 = (uint4)AstcFitClampEndpoint(first);
    uint4 ep1 = (uint4)AstcFitClampEndpoint(last);
    if (ep0.r + ep0.g + ep0.b > ep1.r + ep1.g + ep1.b)
    {
        uint4 swap = ep0;
        ep0 = ep1;
        ep1 = swap;
    }

    float4 lineDirection = (float4)ep1 - (float4)ep0;
    float4 projection = lineDirection * (5.0 / max(dot(lineDirection, lineDirection), 1e-6));
    uint4 channelError = 0u;
    uint2 packedRanks = 0u;
    [unroll] for (uint j = 0u; j < 16u; ++j)
    {
        int center = (int)clamp(dot(pixels[j] - (float4)ep0, projection) + 0.5, 0.0, 5.0);
        uint rank = (uint)center;
        uint weight = AstcFitFullRangeWeight(rank);
        int4 difference = (int4)pixels[j] - (int4)AstcFitDecodeBytes(ep0 * (64u - weight) + ep1 * weight);
        uint4 squared = (uint4)(difference * difference);
        if ((j & 3u) < extent.x && (j >> 2u) < extent.y)
            channelError += squared;
        packedRanks[j >> 3u] |= rank << (3u * (j & 7u));
    }
    uint2 error = uint2(channelError.r+channelError.g+channelError.b, channelError.a);
    if (all(error <= bestError) && any(error < bestError))
    {
        uint4 block = AstcFitPackLiteralQ256(ep0,ep1,true);
        block.x = (block.x & ~2047u) | 0x43u;
        best = block | AstcFitPackQ6Weights(packedRanks);
        bestError = error;
        return all(channelError <= 8u);
    }
    return false;
}

bool AstcFitTryOrmRange4x4(float4 pixels[16], float4 low, float4 high, float4 sum, uint2 extent,
    inout uint2 bestError, inout uint4 best)
{
    float4 spread = high - low;
    float span = max(max(spread.r, spread.g), max(spread.b, spread.a));
    uint axis = spread.r == span ? 0u : spread.g == span ? 1u : spread.b == span ? 2u : 3u;
    float otherSpan = dot(spread, 1.0) - span;
    bool constantAlpha = spread.a == 0.0 && low.a < 255.0;
    bool eligible = constantAlpha ? 3.0 * otherSpan <= span : otherSpan <= 8.0 && span >= 64.0;
    if (!eligible)
        return false;

    bool smallError = AstcFitTryFullRange4x4(pixels, low, high, sum, extent, axis, bestError, best);
    return constantAlpha && smallError;
}

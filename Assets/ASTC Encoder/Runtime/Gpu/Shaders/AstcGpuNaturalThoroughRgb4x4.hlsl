// Opaque sRGB Q12/Q24 scores use byte-domain interpolation, just as the
// original Thorough path. Offsets are tested in original tie order.
uint OpaqueWeight(uint rank, uint limit, uint multiplier)
{
    uint fold = min(rank, limit - rank);
    uint value = (fold * multiplier) >> 2u;
    return rank == fold ? value : 64u - value;
}

uint OpaqueRankError(int3 value, int3 start, int3 delta, uint rank, uint limit, uint multiplier)
{
    uint weight = OpaqueWeight(rank, limit, multiplier);
    int3 diff = value - ((start + delta * (int)weight) >> 6);
    return (uint)dot(diff, diff);
}

void OpaqueRgbTrial(uint2 extent, uint mode, bool centerOnly, bool refit,
    float3 sum, inout float4 first, inout float4 last, inout uint2 bestError, inout uint4 bestBlock)
{
    uint4 ep0, ep1;
    uint4 low = AstcFitQuantizeTrial(float4(first.rgb, 255.0), mode, ep0);
    uint4 high = AstcFitQuantizeTrial(float4(last.rgb, 255.0), mode, ep1);
    if (ep0.r + ep0.g + ep0.b > ep1.r + ep1.g + ep1.b)
    {
        uint4 temporary = low;
        low = high;
        high = temporary;
        temporary = ep0;
        ep0 = ep1;
        ep1 = temporary;
    }
    uint limit = mode == kFitRgbQ24 ? 23u : 11u;
    uint multiplier = mode == kFitRgbQ24 ? 11u : 23u;
    int3 start = (int3)(ep0.rgb * 64u + 32u);
    int3 delta = (int3)ep1.rgb - (int3)ep0.rgb;
    float3 axis = (float3)delta;
    float3 projection = axis * ((float)limit / max(dot(axis, axis), 1e-6));
    uint4 ranks = 0u;
    uint error = 0u;
    float3 weighted = 0.0;
    float sumWeight = 0.0, sumSquared = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        uint packed = g_AstcFitPixels[i];
        int3 value = (int3)((packed >> uint3(0u, 8u, 16u)) & 255u);
        uint center = (uint)clamp(dot((float3)value - (float3)ep0.rgb, projection) + 0.5, 0.0, (float)limit);
        uint tagged = (OpaqueRankError(value, start, delta, center, limit, multiplier) << 5u) | center;
        if (!centerOnly)
        {
            uint left = max(center, 1u) - 1u;
            uint right = min(center + 1u, limit);
            uint leftScore = (OpaqueRankError(value, start, delta, left, limit, multiplier) << 5u) | left;
            uint rightScore = (OpaqueRankError(value, start, delta, right, limit, multiplier) << 5u) | right;
            tagged = min(tagged, min(leftScore, rightScore));
        }
        uint rank = tagged & 31u;
        if ((i & 3u) < extent.x && (i >> 2u) < extent.y)
            error += tagged >> 5u;
        uint4 rowMask = (uint4)(uint4(0u, 1u, 2u, 3u) == (i >> 2u));
        ranks |= rowMask * (rank << (5u * (i & 3u)));
        if (refit)
        {
            float weight = (float)OpaqueWeight(rank, limit, multiplier) / 64.0;
            weighted += (float3)value * weight;
            sumWeight += weight;
            sumSquared += weight * weight;
        }
    }
    if (error < bestError.x)
    {
        bestBlock = AstcFitPackTrial(mode, low, high, ranks);
        bestError = uint2(error, 0u);
    }
    if (refit)
    {
        float determinant = 16.0 * sumSquared - sumWeight * sumWeight;
        float3 direction = (16.0 * weighted - sumWeight * sum) / max(determinant, 1e-5);
        first = float4((sum - direction * sumWeight) / 16.0, 255.0);
        last = float4(first.rgb + direction, 255.0);
    }
}

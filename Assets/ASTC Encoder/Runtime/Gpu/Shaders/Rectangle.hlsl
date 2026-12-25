// The tier search cannot strictly improve this Q160 incumbent. Each input
// channel has one or two byte values and the two varying channels have at least
// three rectangle corners, including a right angle.
bool TryKeepRectangularRgb(float4 pixels[16], float4 low, float4 high, float4 sum, out uint4 block)
{
    block = 0u;
    float3 span = high.rgb - low.rgb;
    bool3 varying = span > 0.0;
    if (low.a != 255.0 || high.a != 255.0 || !AstcFitUsesSrgbSource() ||
        dot(uint3(varying), 1u) != 2u || any(varying && (span < 64.0)))
        return false;

    uint first = varying.r ? 0u : 1u;
    uint second = varying.b ? 2u : 1u;
    uint corners = 0u;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float a = pixels[i][first], b = pixels[i][second];
        bool hiA = a == high[first], hiB = b == high[second];
        if ((!hiA && a != low[first]) || (!hiB && b != low[second]))
            return false;
        corners |= 1u << ((uint)hiA + 2u * (uint)hiB);
    }
    // Clear the first two visited corners and require a third.
    uint remainingCorners = corners & (corners - 1u);
    remainingCorners &= remainingCorners - 1u;
    if (remainingCorners == 0u)
        return false;

    uint2 error;
    if (!AstcFitIndependentRgb4x4(pixels, low, high, sum / 16.0, 4u, error, block))
        return false;
    uint isolated = block.y >> 30u;
    if (isolated != first && isolated != second)
        return false;

    // Verify the same endpoint codes the two orthogonal dual-plane trials use.
    // Their low/high ranks refit to the original byte endpoints because the
    // per-channel sample groups are constant and each occurs at least once.
    uint3 lowCodes = AstcFitQuantizeQ160(low.rgb), highCodes = AstcFitQuantizeQ160(high.rgb);
    uint packedLow = AstcFitPackQ160Group(lowCodes.r, highCodes.r, lowCodes.g);
    uint packedHigh = AstcFitPackQ160Group(highCodes.g, lowCodes.b, highCodes.b);
    uint2 header = uint2(0x10442u | (packedLow << 17u),
        (packedLow >> 15u) | (packedHigh << 7u) | (isolated << 30u));
    if (any(block.xy != header))
        return false;

    uint3 decodedLow = AstcFitUnquantizeQ160(lowCodes), decodedHigh = AstcFitUnquantizeQ160(highCodes);
    uint2 weights = 0u;
    uint endpointError = 0u;
    [unroll] for (uint j = 0u; j < 16u; ++j)
    {
        bool3 highRank = pixels[j].rgb == high.rgb;
        uint sharedChannel = isolated == first ? second : first;
        uint ranks = (highRank[sharedChannel] ? 3u : 0u) | (highRank[isolated] ? 12u : 0u);
        weights[j >> 3u] |= ranks << (4u * (j & 7u));
        int3 delta = (int3)pixels[j].rgb - (int3)(highRank ? decodedHigh : decodedLow);
        int3 squared = delta * delta;
        endpointError += (uint)(squared.r + squared.g + squared.b);
    }
    if (any(block.zw != uint2(reversebits(weights.y), reversebits(weights.x))) || endpointError != error.x)
        return false;

    // When neither varying channel is isolated, the decoded samples lie on
    // one line before byte rounding. A shift at each point of at most epsilon
    // cannot collapse the area of the right-angle triangle to zero.
    float epsilon = ceil(sqrt((float)endpointError)) + 1.0;
    float a = span[first], b = span[second];
    return a * b > 2.0 * epsilon * (a + b) + 8.0 * epsilon * epsilon;
}

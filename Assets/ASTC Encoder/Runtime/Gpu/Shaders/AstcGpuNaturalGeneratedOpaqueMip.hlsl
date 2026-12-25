void ExactOpaqueDual(uint component, float3 first, float3 last, inout uint2 bestError, inout uint4 bestBlock)
{
    uint3 low = AstcFitQuantizeQ160(first);
    uint3 high = AstcFitQuantizeQ160(last);
    uint3 ep0 = AstcFitUnquantizeQ160(low);
    uint3 ep1 = AstcFitUnquantizeQ160(high);
    if (ep0.r + ep0.g + ep0.b > ep1.r + ep1.g + ep1.b)
    {
        uint3 codes = low; low = high; high = codes;
        uint3 decoded = ep0; ep0 = ep1; ep1 = decoded;
    }
    uint a = (component + 1u) % 3u, b = (component + 2u) % 3u;
    int3 start = (int3)(ep0 * 64u + 32u);
    int3 delta = (int3)ep1 - (int3)ep0;
    int3 colors[4];
    [unroll] for (uint j = 0u; j < 4u; ++j)
        colors[j] = (start + delta * (int)(j * 21u + (j >> 1u))) >> 6;
    int4 isolated = int4(colors[0][component], colors[1][component], colors[2][component], colors[3][component]);
    uint2 packed = 0u;
    uint error = 0u;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        int3 sample = (int3)((g_AstcFitPixels[i] >> uint3(0u, 8u, 16u)) & 255u);
        int4 independentDelta = sample[component] - isolated;
        uint4 independentSquare = (uint4)(independentDelta * independentDelta);
        uint4 ranked = (independentSquare << 2u) | uint4(0u, 1u, 2u, 3u);
        uint independentScore = min(min(ranked.x, ranked.y), min(ranked.z, ranked.w));
        uint rankIndependent = independentScore & 3u;
        int2 samplePair = int2(sample[a], sample[b]);
        uint lineScore = 0xffffffffu;
        [unroll] for (uint j = 0u; j < 4u; ++j)
        {
            int2 diff = samplePair - int2(colors[j][a], colors[j][b]);
            uint square = (uint)(diff.x * diff.x + diff.y * diff.y);
            lineScore = min(lineScore, (square << 2u) | j);
        }
        uint rankLine = lineScore & 3u;
        uint code = rankLine | (rankIndependent << 2u);
        if (i < 8u) packed.x |= code << (4u * i);
        else packed.y |= code << (4u * (i - 8u));
        error += (lineScore >> 2u) + (independentScore >> 2u);
    }
    if (error < bestError.x)
    {
        uint group0 = AstcFitPackQ160Group(low.r, high.r, low.g);
        uint group1 = AstcFitPackQ160Group(high.g, low.b, high.b);
        bestBlock = uint4(0x10442u | (group0 << 17u),
            (group0 >> 15u) | (group1 << 7u) | (component << 30u),
            AstcReverseBits32(packed.y), AstcReverseBits32(packed.x));
        bestError = uint2(error, 0u);
    }
}

uint4 FitOpaqueGenerated(float4 pixels[16], float4 low, float4 high, float4 sum)
{
    uint2 error;
    uint4 best = AstcFitFast4x4(pixels, low, high, sum, 4u, error);
    if ((error.x | error.y) == 0u || AstcFitNarrowPlanes(pixels, low, high, sum, 4u, error, best))
        return best;

    float3 spread = high.rgb - low.rgb, mean = sum.rgb / 16.0;
    float3 variance = 0.0, cross = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint3 bytes = (uint3)pixels[i].rgb;
        g_AstcFitPixels[i] = bytes.r | (bytes.g << 8u) | (bytes.b << 16u) | 0xff000000u;
        float3 delta = pixels[i].rgb - mean;
        variance += delta * delta;
        cross += delta.yzx * delta.zxy;
    }
    float span = max(spread.r, max(spread.g, spread.b));
    uint axis = spread.r == span ? 0u : spread.g == span ? 1u : 2u;
    float3 slope = AstcFitRgbCovarianceColumn(variance, cross, axis) / max(variance[axis], 1e-6);
    float3 initial0 = mean + slope * (low[axis] - mean[axis]);
    float3 initial1 = mean + slope * (high[axis] - mean[axis]);
    uint original = span <= 32.0 ? kFitRgbQ12 : kFitRgbQ24;
    float4 first = float4(initial0, 255.0), last = float4(initial1, 255.0);


    OpaqueRgbTrial(4u, original, true, true, sum.rgb, first, last, error, best);
    if (error.x != 0u)
        OpaqueRgbTrial(4u, original, true, false, sum.rgb, first, last, error, best);
    if (error.x == 0u)
        return best;

    float3 residual = max(0.0, (variance.yzx * variance.zxy - cross * cross) /
                               max(variance.yzx + variance.zxy, 1.0));
    uint channel = residual.x <= min(residual.y, residual.z) ? 0u : residual.y <= residual.z ? 1u : 2u;
    uint peer0 = (channel + 1u) % 3u;
    uint peer1 = (channel + 2u) % 3u;
    uint peerAxis = spread[peer0] >= spread[peer1] ? peer0 : peer1;
    float3 peerSlope = AstcFitRgbCovarianceColumn(variance, cross, peerAxis) / max(variance[peerAxis], 1e-5);
    bool3 replaceChannel = uint3(0u, 1u, 2u) == channel;
    float3 firstRgb = replaceChannel ? low.rgb : mean + peerSlope * (low[peerAxis] - mean[peerAxis]);
    float3 lastRgb = replaceChannel ? high.rgb : mean + peerSlope * (high[peerAxis] - mean[peerAxis]);
    ExactOpaqueDual(channel, firstRgb, lastRgb, error, best);
    return best;
}

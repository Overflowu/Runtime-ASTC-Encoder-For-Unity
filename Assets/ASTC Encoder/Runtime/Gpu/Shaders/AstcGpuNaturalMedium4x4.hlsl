struct NaturalRgbFit
{
    uint error;
    uint3 low;
    uint3 high;
    uint4 ranks;
};

void NaturalFitSingle(in float4 pixels[16], uint mode, float3 pixelSum, bool refit,
                      inout float3 first, inout float3 last, inout NaturalRgbFit best)
{
    uint4 lo, hi;
    uint3 codeLo = AstcFitQuantizeTrial(float4(first, 255.0), mode, lo).rgb;
    uint3 codeHi = AstcFitQuantizeTrial(float4(last, 255.0), mode, hi).rgb;
    if (lo.r + lo.g + lo.b > hi.r + hi.g + hi.b)
    {
        uint3 swap = codeLo;
        codeLo = codeHi;
        codeHi = swap;
        uint4 decoded = lo;
        lo = hi;
        hi = decoded;
    }
    uint limit = mode == kFitRgbQ24 ? 23u : 11u;
    uint multiplier = mode == kFitRgbQ24 ? 11u : 23u;
    int3 endpointDelta = (int3)hi.rgb - (int3)lo.rgb;
    int3 weightedStart = (int3)(lo.rgb << 6u) + 32;
    float3 axis = (float3)endpointDelta;
    float3 projection = axis * ((float)limit / max(dot(axis, axis), 1e-6));
    uint4 ranks = 0u;
    uint error = 0u;
    float3 weightedPixelSum = 0.0;
    float weightSum = 0.0;
    float squaredWeightSum = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float3 pixel = pixels[i].rgb;
        uint rank = (uint)clamp(dot(pixel - (float3)lo.rgb, projection) + 0.5, 0.0, (float)limit);
        uint reflected = min(rank, limit - rank);
        uint weight = (reflected * multiplier) >> 2u;
        weight = rank == reflected ? weight : 64u - weight;
        int3 decoded = (weightedStart + endpointDelta * (int)weight) >> 6;
        int3 delta = (int3)pixel - decoded;
        ranks[i >> 2u] |= rank << (5u * (i & 3u));
        error += (uint)dot(delta, delta);
        if (refit)
        {
            float normalized = (float)weight / 64.0;
            weightedPixelSum += pixel * normalized;
            weightSum += normalized;
            squaredWeightSum += normalized * normalized;
        }
    }
    if (error < best.error)
    {
        best.error = error;
        best.low = codeLo;
        best.high = codeHi;
        best.ranks = ranks;
    }
    if (refit)
    {
        float determinant = 16.0 * squaredWeightSum - weightSum * weightSum;
        float3 direction = (16.0 * weightedPixelSum - weightSum * pixelSum) / max(determinant, 1e-5);
        first = (pixelSum - direction * weightSum) / 16.0;
        last = first + direction;
    }
}

void NaturalFitFrozenRefit(in float4 pixels[16], uint mode, float3 first, float3 last,
                           inout NaturalRgbFit best)
{
    uint4 low, high;
    uint3 codeLow = AstcFitQuantizeTrial(float4(first, 255.0), mode, low).rgb;
    uint3 codeHigh = AstcFitQuantizeTrial(float4(last, 255.0), mode, high).rgb;
    uint error = 0u;
    uint limit = mode == kFitRgbQ24 ? 23u : 11u;
    uint multiplier = mode == kFitRgbQ24 ? 11u : 23u;
    int3 delta = (int3)high.rgb - (int3)low.rgb;
    int3 bias = (int3)(low.rgb << 6u) + 32;
    uint4 ranks = best.ranks;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint rank = (ranks[i >> 2u] >> (5u * (i & 3u))) & 31u;
        uint reflected = min(rank, limit - rank);
        uint weight = (reflected * multiplier) >> 2u;
        weight = rank == reflected ? weight : 64u - weight;
        int3 decoded = (bias + delta * (int)weight) >> 6;
        int3 difference = (int3)pixels[i].rgb - decoded;
        error += (uint)dot(difference, difference);
    }
    if (error >= best.error)
        return;
    best.error = error;
    best.low = codeLow;
    best.high = codeHigh;
    if (low.r + low.g + low.b > high.r + high.g + high.b)
    {
        best.low = codeHigh;
        best.high = codeLow;
        // Four 5-bit ranks per word. Reversing endpoints also reverses every rank.
        uint reversed = 0x8421u * limit;
        best.ranks = reversed - ranks;
    }
}

uint4 AstcFitNaturalMedium(in float4 pixels[16], float4 low, float4 high, float4 pixelSum, out uint fallbackSse)
{
    fallbackSse = 0u;
    NaturalRgbFit best = (NaturalRgbFit)0;
    best.error = 0xffffffffu;
    float3 mean = pixelSum.rgb / 16.0;
    float3 span = high.rgb - low.rgb;
    float rgbSpan = max(span.r, max(span.g, span.b));
    uint dominant = span.r == rgbSpan ? 0u : span.g == rgbSpan ? 1u : 2u;
    float3 variance = 0.0;
    float3 cross = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float3 delta = pixels[i].rgb - mean;
        variance += delta * delta;
        cross += delta.yzx * delta.zxy;
    }
    float3 slope = AstcFitRgbCovarianceColumn(variance, cross, dominant) / max(variance[dominant], 1e-6);
    float3 first = mean + slope * (low[dominant] - mean[dominant]);
    float3 last = mean + slope * (high[dominant] - mean[dominant]);
    uint mode = rgbSpan <= 32.0 ? kFitRgbQ12 : kFitRgbQ24;
    NaturalFitSingle(pixels, mode, pixelSum.rgb, true, first, last, best);
    if (best.error != 0u)
        NaturalFitFrozenRefit(pixels, mode, first, last, best);

    // Queue the Fast comparison only when both fitted error and
    // perpendicular or unexplained color variance are substantial.
    float3 column = AstcFitRgbCovarianceColumn(variance, cross, dominant);
    float varianceSum = variance.r + variance.g + variance.b;
    float residual = max(0.0, varianceSum - dot(column, column) / max(variance[dominant], 1e-6));
    if (best.error > 256u && (residual > 0.12 * varianceSum ||
        best.error > 4.0 * residual + 128.0))
        fallbackSse = best.error;
    return AstcFitPackTrial(mode, uint4(best.low, 0u), uint4(best.high, 0u), best.ranks);
}

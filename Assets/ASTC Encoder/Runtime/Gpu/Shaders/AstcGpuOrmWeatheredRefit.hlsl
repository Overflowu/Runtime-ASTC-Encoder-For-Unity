uint2 DecodeOrmFixedQ16Rank(uint2 rank)
{
    return (rank << 2u) + (rank >> 2u) + (rank >> 3u);
}

void DecodeOrmFixedEndpoints(uint4 block, out uint3 low, out uint3 high)
{
    uint3 first = uint3((block.x >> 17u) & 63u, ((block.x >> 29u) | (block.y << 3u)) & 63u,
                           (block.y >> 9u) & 63u);
    uint3 last = uint3((block.x >> 23u) & 63u, (block.y >> 3u) & 63u, (block.y >> 15u) & 63u);
    low = AstcFastOrmDecodeQ64(first);
    high = AstcFastOrmDecodeQ64(last);
    if ((block.x & 0x1ffffu) == 0x127aeu)
    {
        low = (low >> 1u) | (high & 128u);
        int3 change = (int3)((high >> 1u) & 63u);
        change -= (change & 32) << 1u;
        high = (uint3)clamp((int3)low + change, 0, 255);
    }
}

uint OrmRefitSquaredError(float3 source, uint3 low, uint3 high, uint3 weight)
{
    uint3 decoded = ((low * (64u - weight) + high * weight) * 257u + 32u) >> 14u;
    int3 diff = (int3)decoded - (int3)source;
    int3 squared = diff * diff;
    return (uint)(squared.r + squared.g + squared.b);
}

float OrmWindowScore(uint3 low, uint3 high, float3 weightSum, float3 weightSquares,
    float3 weightedPixels, float3 sum)
{
    float3 start = low;
    float3 slope = (float3(high) - start) * (1.0 / 64.0);
    return dot(16.0 * start - 2.0 * sum, start) +
        dot(slope, slope * weightSquares + 2.0 * (start * weightSum - weightedPixels));
}

uint4 RefitOrmFixedRanks(float4 pixels[16], float3 sum, uint4 incumbent)
{
    uint mode = incumbent.x & 0x1ffffu;
    if (mode != 0x107aeu && mode != 0x127aeu)
        return incumbent;

    uint component = (incumbent.y >> 22u) & 3u;
    bool3 mask = uint3(0u, 1u, 2u) == component;
    uint3 packed = reversebits(incumbent.wzy);
    uint2 grid[9];
    [unroll] for (uint node = 0u; node < 9u; ++node)
    {
        uint ranks = (packed[node >> 2u] >> (8u * (node & 3u))) & 255u;
        grid[node] = DecodeOrmFixedQ16Rank(uint2(ranks & 15u, ranks >> 4u));
    }
    uint3 texelWeights[16];
    uint2 halfTie = 0u;
    uint2 weightSum = 0u, weightSquares = 0u;
    float3 weightedPixels = 0.0;
    uint3 stockLow, stockHigh;
    DecodeOrmFixedEndpoints(incumbent, stockLow, stockHigh);
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint x, y;
        uint4 tap;
        AstcComputeInfillTap(i & 3u, i >> 2u, 4u, 4u, 3u, 3u, x, y, tap);
        uint x1 = min(x + 1u, 2u), y1 = min(y + 1u, 2u);
        uint2 numerator = grid[y * 3u + x] * tap.x + grid[y * 3u + x1] * tap.y +
            grid[y1 * 3u + x] * tap.z + grid[y1 * 3u + x1] * tap.w;
        uint2 infill = (numerator + 8u) >> 4u;
        halfTie |= uint2((numerator & 15u) == 8u) << i;
        weightSum += infill;
        weightSquares += infill * infill;
        uint3 w = mask ? infill.y : infill.x;
        texelWeights[i] = w;
        weightedPixels += pixels[i].rgb * float3(w);
    }

    float3 sumW = mask ? weightSum.y : weightSum.x;
    float3 sumW2 = mask ? weightSquares.y : weightSquares.x;
    float3 determinant = 16.0 * sumW2 - sumW * sumW;
#if defined(SHADER_API_WEBGPU)
    float3 direction = ((16.0 * weightedPixels - sumW * sum) * 64.0) / max(determinant, 1.0);
    float3 first = (sum - direction * (sumW / 64.0)) / 16.0;
    float3 last = first + direction;
#else
    precise float3 direction = ((16.0 * weightedPixels - sumW * sum) * 64.0) / max(determinant, 1.0);
    precise float3 first = (sum - direction * (sumW / 64.0)) / 16.0;
    precise float3 last = first + direction;
#endif
    first = clamp(first, 0.0, 255.0);
    last = clamp(last, 0.0, 255.0);
    bool flip = dot(first - last, 1.0) > 0.0;
    float3 lowFit = flip ? last : first;
    float3 highFit = flip ? first : last;

    uint3 direct0 = AstcFastOrmEncodeQ64(lowFit), direct1 = AstcFastOrmEncodeQ64(highFit);
    uint3 directLow = AstcFastOrmDecodeQ64(direct0), directHigh = AstcFastOrmDecodeQ64(direct1);
    bool directLegal = directLow.r + directLow.g + directLow.b <= directHigh.r + directHigh.g + directHigh.b;
    uint3 base = (uint3)floor(lowFit + .5);
    int3 delta = (int3)floor(highFit + .5) - (int3)base;
    uint3 delta0 = AstcFastOrmEncodeQ64(float3((base & 127u) << 1u));
    uint3 delta1 = AstcFastOrmEncodeQ64(float3((base & 128u) | (((uint3)clamp(delta, -32, 31) & 63u) << 1u)));
    uint3 bits = AstcFastOrmDecodeQ64(delta1);
    uint3 deltaLow = (AstcFastOrmDecodeQ64(delta0) >> 1u) | (bits & 128u);
    int3 change = (int3)((bits >> 1u) & 63u);
    change -= (change & 32) << 1u;
    uint3 deltaHigh = (uint3)clamp((int3)deltaLow + change, 0, 255);
    bool deltaLegal = all(delta >= -32) && all(delta <= 31) && change.r + change.g + change.b >= 0;
    if (!directLegal && !deltaLegal)
        return incumbent;
    float3 accumW = sumW;
    float3 accumW2 = sumW2;
    float3 accumWP = weightedPixels;
    if (flip)
    {
        accumW = 1024.0 - sumW;
        accumW2 = 65536.0 - 128.0 * sumW + sumW2;
        accumWP = 64.0 * sum - weightedPixels;
    }
    float stockScore = OrmWindowScore(stockLow, stockHigh, sumW, sumW2, weightedPixels, sum);
    float directScore = directLegal ? OrmWindowScore(directLow, directHigh, accumW, accumW2, accumWP, sum) : 1e20;
    float deltaScore = deltaLegal ? OrmWindowScore(deltaLow, deltaHigh, accumW, accumW2, accumWP, sum) : 1e20;
    bool useDelta = deltaScore < directScore;
    if (min(directScore, deltaScore) >= stockScore)
        return incumbent;
    uint3 candidateLow = useDelta ? deltaLow : directLow;
    uint3 candidateHigh = useDelta ? deltaHigh : directHigh;
    uint stockError = 0u, candidateError = 0u;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint3 tie = mask ? halfTie.y : halfTie.x;
        uint3 w = flip ? 64u - texelWeights[i] + ((tie >> i) & 1u) : texelWeights[i];
        stockError += OrmRefitSquaredError(pixels[i].rgb, stockLow, stockHigh, texelWeights[i]);
        candidateError += OrmRefitSquaredError(pixels[i].rgb, candidateLow, candidateHigh, w);
    }
    if (candidateError >= stockError)
        return incumbent;
    uint3 code0 = useDelta ? delta0 : direct0, code1 = useDelta ? delta1 : direct1;
    // Only the high byte of the second word contains ranks.
    uint3 weights = incumbent.yzw ^ (flip ? uint3(0xff000000u, 0xffffffffu, 0xffffffffu) : 0u);
    return uint4((useDelta ? 0x127aeu : 0x107aeu) | (code0.r << 17u) | (code1.r << 23u) | (code0.g << 29u),
        (weights.x & 0xff000000u) | (code0.g >> 3u) | (code1.g << 3u) | (code0.b << 9u) |
            (code1.b << 15u) | (component << 22u), weights.y, weights.z);
}

uint AstcSeparableWeightCode(uint rank)
{
    uint folded = min(rank, 5u - rank);
    return (folded << 1u) | (uint)(folded != rank);
}

bool AstcSeparablePlane(uint4 samples, uint low, uint high, bool longAxis, out uint4 ranks)
{
    if (longAxis)
    {
        uint range = high - low;
        // All four byte steps of a span up to three have a representative in Q6.
        ranks = (5u * (samples - low) + range / 2u) / range;
        return true;
    }

    bool ascending = samples.x == low && samples.w == high;
    bool descending = samples.x == high && samples.w == low;
    const uint2 weights = uint2(20u, 44u);
    uint2 expected = low + (((high - low) * weights + 32u) >> 6u);
    ranks = ascending ? 0u : 5u;
    return (ascending && all(samples.yz == expected)) || (descending && all(samples.yz == expected.yx));
}

bool AstcTrySeparableAlpha4x4(float4 pixels[16], float4 rawLow, float4 rawHigh, out uint4 block)
{
    block = 0u;
    float3 rawSpan = rawHigh.rgb - rawLow.rgb;
    if (rawLow.a != rawHigh.a || any(rawSpan > 0.027))
        return false;

    uint3 varying = (uint3)(rawSpan != 0.0);
    if (varying.r + varying.g + varying.b != 2u)
        return false;
    uint primary = varying.r != 0u ? 0u : 1u;
    uint secondary = varying.b != 0u ? 2u : 1u;

    bool2 repeatRows = true;
    bool2 repeatColumns = true;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float2 value = float2(pixels[i][primary], pixels[i][secondary]);
        uint alongX = i & 3u;
        uint alongY = i & 12u;
        repeatRows = repeatRows && (value == float2(pixels[alongX][primary], pixels[alongX][secondary]));
        repeatColumns = repeatColumns && (value == float2(pixels[alongY][primary], pixels[alongY][secondary]));
    }
    if (!all(repeatRows || repeatColumns))
        return false;

    uint4 lo = (uint4)AstcFitSourceToBytes(rawLow);
    uint4 hi = (uint4)AstcFitSourceToBytes(rawHigh);
    uint3 span = hi.rgb - lo.rgb;
    if (any(span > 3u) || span[primary] == 0u || span[secondary] == 0u)
        return false;

    uint4 firstLine, secondLine;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        float4 sample = float4(pixels[repeatRows.x ? i : i * 4u][primary],
            pixels[repeatRows.y ? i : i * 4u][secondary], 0.0, 0.0);
        uint2 colors = (uint2)AstcFitSourceToBytes(sample).rg;
        firstLine[i] = colors.x;
        secondLine[i] = colors.y;
    }

    bool horizontal = true;
    uint4 firstRanks, secondRanks;
    if (!AstcSeparablePlane(firstLine, lo[primary], hi[primary], repeatRows.x, firstRanks) ||
        !AstcSeparablePlane(secondLine, lo[secondary], hi[secondary], repeatRows.y, secondRanks))
    {
        horizontal = false;
        if (!AstcSeparablePlane(firstLine, lo[primary], hi[primary], repeatColumns.x, firstRanks) ||
            !AstcSeparablePlane(secondLine, lo[secondary], hi[secondary], repeatColumns.y, secondRanks))
            return false;
    }

    uint4 weights = 0u;
    [unroll] for (uint node = 0u; node < 8u; ++node)
    {
        uint longNode = horizontal ? node & 3u : node >> 1u;
        uint shortNode = horizontal ? node >> 2u : node & 1u;
        uint first = (horizontal ? repeatRows.x : repeatColumns.x) ?
            firstRanks[longNode] : (shortNode == 0u ? firstRanks.x : 5u - firstRanks.x);
        uint second = (horizontal ? repeatRows.y : repeatColumns.y) ?
            secondRanks[longNode] : (shortNode == 0u ? secondRanks.x : 5u - secondRanks.x);
        AstcSetBiseVal(node * 2u, AstcSeparableWeightCode(first));
        AstcSetBiseVal(node * 2u + 1u, AstcSeparableWeightCode(second));
    }
    AstcEncodeBise(weights, 0u, ASTC_QUANT_6, 16u);
    block = AstcFitPackLiteralQ256(lo, hi, true) | AstcReverse128(weights);
    block.x = (block.x & ~2047u) | (horizontal ? 0x403u : 0x54Fu);
    block.z |= secondary << 20u;
    return true;
}

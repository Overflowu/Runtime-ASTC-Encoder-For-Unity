struct HdrFit
{
    uint2 weights;
    uint2 endpoints;
    uint blockMode;
    uint weightQuant;
    uint endpointQuant;
    uint separateChannel;
    float3 channelError;
    float3 refitLow;
    float3 refitHigh;
};

float3 FetchRgb(uint index)
{
    float importance;
    return AstcFetchWorkingPixel(0, 0, index & 3u, index >> 2u, ASTC_EFF_HDR_RGB, importance).rgb;
}

#if defined(ASTC_HDR_FIXED_MEDIUM_WEIGHT)
uint HdrMediumWeight(float fraction, uint quant, out uint decoded)
{
    float weight = saturate(fraction) * 64.0;
    float folded = min(weight, 64.0 - weight);
    bool upper = weight >= 32.0;
    uint rank;
    uint lower;
    uint symbol;
    if (quant == ASTC_QUANT_12)
    {
        rank = (uint)(folded > 2.5) + (uint)(folded > 8.0) + (uint)(folded > 14.0) +
            (uint)(folded > 20.0) + (uint)(folded > 25.5);
        lower = (rank * 23u) >> 2u;
        uint group = rank / 3u;
        symbol = group * 2u + (rank - group * 3u) * 4u + (uint)upper;
    }
    else if (quant == ASTC_QUANT_16)
    {
        rank = (uint)(folded > 2.0) + (uint)(folded > 6.0) + (uint)(folded > 10.0) +
            (uint)(folded > 14.5) + (uint)(folded > 19.0) + (uint)(folded > 23.0) +
            (uint)(folded > 27.0);
        lower = (rank << 2u) + (rank >> 2u);
        symbol = upper ? 15u - rank : rank;
    }
    else
    {
        rank = (uint)(folded > 10.5);
        lower = rank * 21u;
        symbol = upper ? 3u - rank : rank;
    }
    decoded = upper ? 64u - lower : lower;
    return symbol;
}
#endif

HdrFit Evaluate(float3 low, float3 high, uint blockMode, uint weightQuant, uint endpointQuant, uint separateChannel)
{
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }
    float3 decodedLow, decodedHigh;
    AstcQuantizeHdrRgbEndpoints(low, high, endpointQuant, decodedLow, decodedHigh);
    uint2 packedEndpoints = uint2(
        g_AstcHdrWork[0].x | (g_AstcHdrWork[1].x << 8) | (g_AstcHdrWork[2].x << 16),
        g_AstcHdrWork[3].x | (g_AstcHdrWork[4].x << 8) | (g_AstcHdrWork[5].x << 16));
    bool dual = separateChannel < 3u;
    float3 separate = float3(separateChannel == 0u, separateChannel == 1u, separateChannel == 2u);
    float3 delta = decodedHigh - decodedLow;
    float3 direction = delta * (1.0 - separate);
    direction /= max(dot(direction, direction), 1e-6);
    float separateDelta = dot(delta, separate);
    float separateScale = (separateDelta >= 0.0 ? 1.0 : -1.0) / max(abs(separateDelta), 1e-6);
    uint2 packedWeights = 0u;
    float3 error = 0.0;
    float3 sumWeight = 0.0, sumWeightSq = 0.0;
    float3 sumPixel = 0.0, sumPixelWeight = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        float3 p = FetchRgb(i);
        float3 centered = p - decodedLow;
        uint decodedWeight;
#if defined(ASTC_HDR_FIXED_MEDIUM_WEIGHT)
        uint symbol = HdrMediumWeight(dot(centered, direction), weightQuant, decodedWeight);
#else
        uint symbol = AstcQuantizeWeight(saturate(dot(centered, direction)), weightQuant, decodedWeight);
#endif
        float3 t = (float)decodedWeight * (1.0 / 64.0);
        if (dual)
        {
            uint decodedSeparate;
#if defined(ASTC_HDR_FIXED_MEDIUM_WEIGHT)
            uint symbolSeparate = HdrMediumWeight(dot(centered, separate) * separateScale, ASTC_QUANT_4, decodedSeparate);
#else
            uint symbolSeparate = AstcQuantizePow2Weight(saturate(dot(centered, separate) * separateScale), 3u, 2u,
                decodedSeparate);
#endif
            symbol |= symbolSeparate << 2u;
            t = lerp(t, (float)decodedSeparate * (1.0 / 64.0), separate);
        }
        uint bits = symbol << (4u * (i & 7u));
        if (i < 8u)
            packedWeights.x |= bits;
        else
            packedWeights.y |= bits;
        float3 diff = p - floor(lerp(decodedLow, decodedHigh, t) + 0.5);
        error += diff * diff;
        sumWeight += t;
        sumWeightSq += t * t;
        sumPixel += p;
        sumPixelWeight += p * t;
    }
    float3 det = 16.0 * sumWeightSq - sumWeight * sumWeight;
    float3 reconstructedDelta = (16.0 * sumPixelWeight - sumPixel * sumWeight) / max(det, 1e-6);
    float3 reconstructedLow = (sumPixel - reconstructedDelta * sumWeight) * (1.0 / 16.0);
    HdrFit result;
    result.weights = packedWeights;
    result.endpoints = packedEndpoints;
    result.blockMode = blockMode;
    result.weightQuant = weightQuant;
    result.endpointQuant = endpointQuant;
    result.separateChannel = separateChannel;
    result.channelError = error;
    result.refitLow = clamp(lerp(decodedLow, reconstructedLow, float3(det > 1e-6)), 0.0, 65535.0);
    result.refitHigh = clamp(lerp(decodedHigh, reconstructedLow + reconstructedDelta, float3(det > 1e-6)), 0.0, 65535.0);
    return result;
}

void Select(inout HdrFit best, HdrFit candidate)
{
    if (dot(candidate.channelError, 1.0) < dot(best.channelError, 1.0))
        best = candidate;
}

uint4 Pack(HdrFit winner)
{
    bool dual = winner.separateChannel < 3u;
    uint4 result = 0u;
    if (winner.weightQuant == ASTC_QUANT_12)
    {
        [loop] for (uint i = 0u; i < 16u; ++i)
            AstcSetBiseVal(i, (winner.weights[i >> 3u] >> (4u * (i & 7u))) & 15u);
        AstcEncodeBise(result, 0u, ASTC_QUANT_12, 16u);
        result = AstcReverse128(result);
    }
    else
    {
        result.z = reversebits(winner.weights.y);
        result.w = reversebits(winner.weights.x);
    }
    uint header = winner.blockMode | (ASTC_CEM_HDR_RGB_DIRECT << 13u);
    if (winner.weightQuant == ASTC_QUANT_12 && winner.endpointQuant == ASTC_QUANT_256)
    {
        // Six 8-bit endpoints occupy bits 17 through 64. Retain only weight bits 70 through 127.
        return uint4(header | ((winner.endpoints.x & 0x7FFFu) << 17u),
            (winner.endpoints.x >> 15u) | (winner.endpoints.y << 9u),
            (result.z & 0xFFFFFFC0u) | (winner.endpoints.y >> 23u), result.w);
    }
    result.x |= header;
    if (dual)
        AstcWriteBits128(result, 62u, 2u, winner.separateChannel);
    [unroll] for (uint k = 0u; k < 6u; ++k)
        AstcSetBiseVal(k, (winner.endpoints[k / 3u] >> (8u * (k % 3u))) & 255u);
    AstcEncodeBise(result, 17u, winner.endpointQuant, 6u);
    return result;
}

#if defined(TEST_TWO_PARTITION)
static const uint kPartitionSeed[4] = { 28u, 17u, 116u, 43u };
static const uint kPartitionMask[4] = { 0xCCCCu, 0x00FFu, 0x7310u, 0x08CEu };

uint2 SaveEndpoints()
{
    return uint2(g_AstcHdrWork[0].x | (g_AstcHdrWork[1].x << 8u) | (g_AstcHdrWork[2].x << 16u),
        g_AstcHdrWork[3].x | (g_AstcHdrWork[4].x << 8u) | (g_AstcHdrWork[5].x << 16u));
}

uint4 TryTwoPartitions(HdrFit incumbent, float3 total)
{
    float3 partitionSums[4];
    [unroll] for (uint clear = 0u; clear < 4u; ++clear)
        partitionSums[clear] = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        float3 sample = FetchRgb(i);
        [unroll] for (uint maskIndex = 0u; maskIndex < 4u; ++maskIndex)
            if ((kPartitionMask[maskIndex] & (1u << i)) != 0u)
                partitionSums[maskIndex] += sample;
    }

    uint winner = 0u;
    float bestSeparation = -1.0;
    [unroll] for (uint shape = 0u; shape < 4u; ++shape)
    {
        float n1 = shape < 2u ? 8.0 : 6.0;
        float3 centered = partitionSums[shape] - total * (n1 / 16.0);
        float separation = dot(centered, centered) / (n1 * (16.0 - n1));
        if (separation > bestSeparation)
        {
            winner = shape;
            bestSeparation = separation;
        }
    }
    uint mask = kPartitionMask[winner];
    float n1 = winner < 2u ? 8.0 : 6.0;
    float3 mean[2], accR[2], accG[2], accB[2];
    mean[0] = (total - partitionSums[winner]) / (16.0 - n1);
    mean[1] = partitionSums[winner] / n1;
    [unroll] for (uint part = 0u; part < 2u; ++part)
    {
        accR[part] = 0.0;
        accG[part] = 0.0;
        accB[part] = 0.0;
    }
    [loop] for (uint j = 0u; j < 16u; ++j)
    {
        uint part = (mask >> j) & 1u;
        float3 d = FetchRgb(j) - mean[part];
        accR[part] += d.r >= 0.0 ? d : -d;
        accG[part] += d.g >= 0.0 ? d : -d;
        accB[part] += d.b >= 0.0 ? d : -d;
    }
    float3 axis[2];
    [unroll] for (uint part = 0u; part < 2u; ++part)
    {
        float3 a = accR[part];
        float mag = dot(a, a);
        float green = dot(accG[part], accG[part]);
        float blue = dot(accB[part], accB[part]);
        if (green > mag)
        {
            a = accG[part];
            mag = green;
        }
        if (blue > mag)
        {
            a = accB[part];
            mag = blue;
        }
        axis[part] = a * rsqrt(max(mag, 1e-8));
    }
    float2 lower = 1e9, upper = -1e9;
    [loop] for (uint k = 0u; k < 16u; ++k)
    {
        uint part = (mask >> k) & 1u;
        float t = dot(FetchRgb(k) - mean[part], axis[part]);
        if (part == 0u)
        {
            lower.x = min(lower.x, t);
            upper.x = max(upper.x, t);
        }
        else
        {
            lower.y = min(lower.y, t);
            upper.y = max(upper.y, t);
        }
    }
    float3 decodedLow[2], decodedHigh[2], direction[2];
    uint2 endpointCodes[2];
    [unroll] for (uint partIndex = 0u; partIndex < 2u; ++partIndex)
    {
        float3 low = clamp(mean[partIndex] + axis[partIndex] * lower[partIndex], 0.0, 65535.0);
        float3 high = clamp(mean[partIndex] + axis[partIndex] * upper[partIndex], 0.0, 65535.0);
        if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
        {
            float3 swap = low;
            low = high;
            high = swap;
        }
        AstcQuantizeHdrRgbEndpoints(low, high, ASTC_QUANT_40, decodedLow[partIndex], decodedHigh[partIndex]);
        endpointCodes[partIndex] = SaveEndpoints();
        float3 d = decodedHigh[partIndex] - decodedLow[partIndex];
        direction[partIndex] = d / max(dot(d, d), 1e-6);
    }

    uint packed = 0u;
    float error = 0.0;
    [loop] for (uint pixel = 0u; pixel < 16u; ++pixel)
    {
        uint part = (mask >> pixel) & 1u;
        float3 p = FetchRgb(pixel);
        uint decoded;
        uint symbol = AstcQuantizePow2Weight(saturate(dot(p - decodedLow[part], direction[part])), 3u, 2u, decoded);
        packed |= symbol << (2u * pixel);
        float3 diff = p - floor(lerp(decodedLow[part], decodedHigh[part], (float)decoded * (1.0 / 64.0)) + 0.5);
        error += dot(diff, diff);
    }
    if (error >= dot(incumbent.channelError, 1.0))
        return Pack(incumbent);
    uint4 result = uint4(0x042u | (1u << 11u) | (kPartitionSeed[winner] << 13u) |
        (ASTC_CEM_HDR_RGB_DIRECT << 25u), 0u, 0u, reversebits(packed));
    [unroll] for (uint symbolIndex = 0u; symbolIndex < 12u; ++symbolIndex)
    {
        uint offset = symbolIndex % 6u;
        AstcSetBiseVal(symbolIndex, (endpointCodes[symbolIndex / 6u][offset / 3u] >> (8u * (offset % 3u))) & 255u);
    }
    AstcEncodeBise(result, 29u, ASTC_QUANT_40, 12u);
    return result;
}
#endif

uint4 EncodeOpaqueHdr(uint2 blockPosition, bool thorough)
{
    uint2 viewportEnd = uint2(g_TerminalSide, g_TerminalSide) - 1;
    uint2 basePixel = blockPosition * 4u;
    float3 first = 0.0;
#if defined(CLASSIFY_ALPHA)
    bool hasAlpha = false;
#endif
    float3 rawMin = 65504.0, rawMax = 0.0;
    float4 sum = 0.0, lo = 65535.0, hi = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 position = min(basePixel + uint2(i & 3u, i >> 2u), viewportEnd);
        float4 sample = ReadTerminalPixel(uint2(position));
        float3 raw = sample.rgb;
#if defined(CLASSIFY_ALPHA)
        hasAlpha = hasAlpha || !(sample.a >= 0.999 && sample.a <= 1.001);
#endif
        raw = float3(raw.r > 0.0 ? min(raw.r, 65504.0) : 0.0,
            raw.g > 0.0 ? min(raw.g, 65504.0) : 0.0,
            raw.b > 0.0 ? min(raw.b, 65504.0) : 0.0);
        if (i == 0u)
            first = raw;
        rawMin = min(rawMin, raw);
        rawMax = max(rawMax, raw);
        float4 lns = AstcFloatToLns4(float4(raw, 1.0));
        uint2 packed = AstcPackRgba16(lns);
        if ((i & 1u) == 0u)
            g_AstcPackedBlock[i >> 1u].xy = packed;
        else
            g_AstcPackedBlock[i >> 1u].zw = packed;
        sum += lns;
        lo = min(lo, lns);
        hi = max(hi, lns);
    }
#if defined(CLASSIFY_ALPHA)
    // A valid opaque ASTC block always has a nonzero low word.
    if (hasAlpha)
        return 0u;
#endif
    if (all(rawMax - rawMin <= max(rawMax * 1e-4, 1e-5)))
        return AstcEncodeVoidExtentHDR(uint4(AstcFloatToHalfU16(first.r), AstcFloatToHalfU16(first.g),
            AstcFloatToHalfU16(first.b), 0x3C00u));

    float4 firstLow, firstHigh;
    AstcFitSubsetEndpoints(0, 0, ASTC_EFF_HDR_RGB, 4u, 0u, 2u, 0u, true,
        sum * (1.0 / 16.0), lo, hi, firstLow, firstHigh);
    HdrFit best = Evaluate(firstLow.rgb, firstHigh.rgb, 0x251u, ASTC_QUANT_12, ASTC_QUANT_256, 3u);
    Select(best, Evaluate(firstLow.rgb, firstHigh.rgb, 0x242u, ASTC_QUANT_16, ASTC_QUANT_192, 3u));
    Select(best, Evaluate(best.refitLow, best.refitHigh, best.blockMode, best.weightQuant, best.endpointQuant,
        best.separateChannel));
    if (thorough
#if defined(TEST_DUAL_MEDIUM)
        || true
#endif
        )
    {
        // Plane one is eligible only when its largest residual exceeds approximately one LNS step per texel.
        float3 channelError = best.channelError;
        uint channel = channelError.g > channelError.r ? 1u : 0u;
        channel = channelError.b > channelError[channel] ? 2u : channel;
        if (channelError[channel] >= 16.0 * 64.0 * 64.0)
        {
            float4 dualLow, dualHigh;
            AstcFitSubsetEndpoints(0, 0, ASTC_EFF_HDR_RGB, channel, 0u, 2u, 0u, true,
                sum * (1.0 / 16.0), lo, hi, dualLow, dualHigh);
            HdrFit alternate = Evaluate(dualLow.rgb, dualHigh.rgb, 0x442u, ASTC_QUANT_4, ASTC_QUANT_160, channel);
            Select(best, alternate);
            if (best.separateChannel < 3u)
                Select(best, Evaluate(best.refitLow, best.refitHigh, best.blockMode, best.weightQuant,
                    best.endpointQuant, best.separateChannel));
        }
    }
#if defined(TEST_TWO_PARTITION)
    if (thorough && dot(best.channelError, 1.0) >= 16.0 * 96.0 * 96.0)
    {
        // Use the rounded working pixels for the 2-partition sums.
        float3 roundedTotal = 0.0;
        [loop] for (uint pixel = 0u; pixel < 16u; ++pixel)
            roundedTotal += FetchRgb(pixel);
        return TryTwoPartitions(best, roundedTotal);
    }
#endif
#if defined(ASTC_HDR_BRIGHT_TAIL_PRIMARY)
    // Keep the expensive second fit off the primary encoder and out of the alpha path.
    if (max(rawMax.r, max(rawMax.g, rawMax.b)) >= 1.5 && dot(best.channelError, 1.0) >= 16384.0)
        AppendBrightTail(blockPosition, best, sum.rgb * (1.0 / 16.0));
#endif
    return Pack(best);
}


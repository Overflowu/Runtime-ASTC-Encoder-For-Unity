#ifndef ASTC_GPU_HDR_FAST_QUEUE4X4_HLSL
#define ASTC_GPU_HDR_FAST_QUEUE4X4_HLSL

float3 AstcFetchHdr4Rgb(uint index)
{
    uint4 pair = g_AstcPackedBlock[index >> 1u];
    uint2 pixel = ((index & 1u) == 0u) ? pair.xy : pair.zw;
    return float3(pixel.x & 0xFFFFu, pixel.x >> 16u, pixel.y & 0xFFFFu);
}

float3 AstcHdr4RgbToLns(float3 color)
{
    float3 v = max(color, 3.0517578125e-5);
    float3 e = (float3)(asuint(v) - 0x38000000u) * (1.0 / 8388608.0);
    float3 f = frac(e);
    float3 hump1 = min(min(f * (2048.0 / 3.0) + 1.0, 129.0),
        410.6 - f * 409.6);
    return e * 2048.0 + hump1;
}

#if !defined(SHADER_API_VULKAN)
uint AstcHdr4Q12DecodedWeight(uint rank)
{
    uint reflected = min(rank, 11u - rank);
    uint decoded = (reflected * 23u) >> 2u;
    return rank == reflected ? decoded : 64u - decoded;
}
#endif

uint AstcHdr4Q12Weight(uint index, float3 projection, float offset)
{
    float weight = saturate(dot(AstcFetchHdr4Rgb(index), projection) + offset);
    float scaled = weight * 64.0;
#if defined(SHADER_API_VULKAN)
    bool upper = scaled >= 32.0;
    float folded = min(scaled, 64.0 - scaled);
    // Midpoints for the lower decoded weights (0, 5, 11, 17, 23, 28).
    // Strict comparisons keep the lower reflected rank on a tie.
    uint reflected = (uint)(folded > 2.5) + (uint)(folded > 8.0) + (uint)(folded > 14.0) +
                     (uint)(folded > 20.0) + (uint)(folded > 25.5);
#else
    uint rank = min((uint)floor(weight * 11.0 + 0.5), 11u);
    float delta = scaled - (float)AstcHdr4Q12DecodedWeight(rank);
    uint neighbor = AstcWeightNeighbor(rank, 11u, delta);
    if (abs(scaled - (float)AstcHdr4Q12DecodedWeight(neighbor)) < abs(delta))
        rank = neighbor;

    uint reflected = min(rank, 11u - rank);
    bool upper = rank != reflected;
#endif
    // Q12 uses mirrored lower-half ranks and two binary bits per trit.
    uint group = reflected / 3u;
    return group * 2u + (reflected - group * 3u) * 4u + (uint)upper;
}

uint4 AstcPackHdr4Q12Weights(float3 projection, float offset)
{
    uint4 weights = 0u;
    [loop] for (uint group = 0u; group < 3u; ++group)
    {
        uint first = group * 5u;
        uint a = AstcHdr4Q12Weight(first, projection, offset);
        uint b = AstcHdr4Q12Weight(first + 1u, projection, offset);
        uint c = AstcHdr4Q12Weight(first + 2u, projection, offset);
        uint d = AstcHdr4Q12Weight(first + 3u, projection, offset);
        uint e = AstcHdr4Q12Weight(first + 4u, projection, offset);
        uint trits = AstcPack5Trits(a >> 2u, b >> 2u, c >> 2u, d >> 2u, e >> 2u);
        // Each group has two weight bits per code and 2, 2, 1, 2, 1 trit bits.
        uint packed = (a & 3u) | ((trits & 3u) << 2u)
                    | ((b & 3u) << 4u) | ((trits & 12u) << 4u)
                    | ((c & 3u) << 8u) | ((trits & 16u) << 6u)
                    | ((d & 3u) << 11u) | ((trits & 96u) << 8u)
                    | ((e & 3u) << 15u) | ((trits & 128u) << 10u);
        AstcWriteBits128(weights, group * 18u, 18u, packed);
    }
    uint last = AstcHdr4Q12Weight(15u, projection, offset);
    uint trit = AstcPack5Trits(last >> 2u, 0u, 0u, 0u, 0u);
    AstcWriteBits128(weights, 54u, 4u, (last & 3u) | ((trit & 3u) << 2u));
    return AstcReverse128(weights);
}

// Select the most precise CEM 11 delta representation that can hold the rounded endpoints.
bool AstcHdr4FindDelta(float3 low, float3 high, out uint major, out uint mode, out uint shift,
    out int baseCode, out int2 colorCode, out int spanCode, out int2 slopeCode, out uint slopeBits)
{
    major = mode = shift = slopeBits = 0u;
    baseCode = spanCode = 0;
    colorCode = slopeCode = 0;
    int3 e0 = (int3)min(low * (1.0 / 16.0) + 0.5, 4095.0);
    int3 e1 = (int3)min(high * (1.0 / 16.0) + 0.5, 4095.0);
    if (max(e1.r, max(e1.g, e1.b)) < max(e0.r, max(e0.g, e0.b)))
        return false;
    major = (e1.g >= max(e1.r, e1.b)) ? 1u : (e1.b > max(e1.r, e1.g)) ? 2u : 0u;
    int3 a = major == 0u ? e0 : major == 1u ? e0.grb : e0.bgr;
    int3 b = major == 0u ? e1 : major == 1u ? e1.grb : e1.bgr;
    int base = b.r;
    int2 colorDelta = base - b.gb;
    int span = base - a.r;
    int2 slope = a.r - a.gb - colorDelta;

    int colorMax = max(colorDelta.x, colorDelta.y);
    int slopeMin = min(slope.x, slope.y), slopeMax = max(slope.x, slope.y);
    if (span < 0)
        return false;
    bool4 upper = (colorMax <= int4(63, 127, 126, 510)) &
        (span <= int4(127, 127, 510, 126)) &
        (slopeMin >= int4(-32, -16, -65, -33)) &
        (slopeMax <= int4(31, 15, 62, 30));
    bool4 lower = (colorMax <= int4(509, 253, 2043, 1019)) &
        (span <= int4(509, 509, 507, 507)) &
        (slopeMin >= int4(-130, -258, -260, -516)) &
        (slopeMax <= int4(125, 253, 251, 507));
    uint modeMask = dot((uint4)upper, uint4(128u, 64u, 32u, 16u)) |
                    dot((uint4)lower, uint4(8u, 4u, 2u, 1u));
    if (modeMask != 0u)
    {
        mode = (uint)firstbithigh(modeMask);
        shift = (mode >> 1u) ^ 3u;
        slopeBits = (mode == 0u || mode == 2u) ? 7u : ((mode == 4u || mode == 6u) ? 5u : 6u);
        int rounding = (int)((1u << shift) >> 1u);
        baseCode = min((int)((1u << (12u - shift)) - 1u), (base + rounding) >> (int)shift);
        colorCode = (colorDelta + rounding) >> (int)shift;
        spanCode = (span + rounding) >> (int)shift;
        slopeCode = (slope + rounding) >> (int)shift;
        return true;
    }
    return false;
}

// Q256 endpoint symbols are the endpoint bytes. Evaluate decoded deltas directly and only pack the winner.
void AstcHdr4QuantizeQ256(float3 low, float3 high, out float3 decodedLow, out float3 decodedHigh)
{
    uint3 directLow = (uint3)min(floor(low * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5),
        float3(255.0, 255.0, 127.0));
    uint3 directHigh = (uint3)min(floor(high * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5),
        float3(255.0, 255.0, 127.0));
    decodedLow = (float3)(directLow << uint3(8u, 8u, 9u));
    decodedHigh = (float3)(directHigh << uint3(8u, 8u, 9u));

    g_AstcHdrWork[0].x = directLow.r;
    g_AstcHdrWork[1].x = directHigh.r;
    g_AstcHdrWork[2].x = directLow.g;
    g_AstcHdrWork[3].x = directHigh.g;
    g_AstcHdrWork[4].x = directLow.b | 128u;
    g_AstcHdrWork[5].x = directHigh.b | 128u;

    uint major, mode, shift, slopeBits;
    int baseCode, spanCode;
    int2 colorCode, slopeCode;
    if (!AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
        return;

    int3 reconstructedHigh = baseCode - int3(0, colorCode);
    int3 reconstructedLow = reconstructedHigh - spanCode - int3(0, slopeCode);
    int stepLns = (int)(16u << shift);
    float3 candidateLow = (float3)clamp(reconstructedLow * stepLns, 0, 65520);
    float3 candidateHigh = (float3)clamp(reconstructedHigh * stepLns, 0, 65520);
    candidateLow = major == 0u ? candidateLow : major == 1u ? candidateLow.grb : candidateLow.bgr;
    candidateHigh = major == 0u ? candidateHigh : major == 1u ? candidateHigh.grb : candidateHigh.bgr;
    float3 directErrorLow = decodedLow - low, directErrorHigh = decodedHigh - high;
    float3 deltaErrorLow = candidateLow - low, deltaErrorHigh = candidateHigh - high;
    if (dot(deltaErrorLow, deltaErrorLow) + dot(deltaErrorHigh, deltaErrorHigh) <
        dot(directErrorLow, directErrorLow) + dot(directErrorHigh, directErrorHigh))
    {
        uint slopeMask = (1u << slopeBits) - 1u;
        AstcPackHdrRgbDeltaMode(major, mode, (uint)baseCode, (uint)colorCode.x, (uint)colorCode.y,
            (uint)spanCode, (uint)slopeCode.x & slopeMask, (uint)slopeCode.y & slopeMask);
        [unroll] for (uint endpoint = 0u; endpoint < 6u; ++endpoint)
            g_AstcHdrWork[endpoint].x = g_AstcHdrWork[endpoint].y;
        decodedLow = candidateLow;
        decodedHigh = candidateHigh;
    }
}

#if defined(SHADER_API_VULKAN) || defined(SHADER_API_GLES3)
// Keep Q192 endpoint triples in fixed registers instead of indexing the generic work array.
uint3 AstcHdr4EncodeQ192(uint3 values, out uint3 decoded)
{
    uint3 upper = values >> 7u;
    uint3 mirror = upper * 255u;
    uint3 folded = values ^ mirror;
    uint3 group = folded >> 2u;
    uint3 trit = min(folded & 3u, 2u);
    decoded = ((group << 2u) | trit) ^ mirror;
    return (trit << 6u) | (group << 1u) | upper;
}

void AstcHdr4QuantizeQ192(float3 low, float3 high, out float3 decodedLow, out float3 decodedHigh,
    out uint3 codeLow, out uint3 codeHigh)
{
    const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
    const float3 limit = float3(255.0, 255.0, 127.0);
    uint3 directLow = (uint3)min(floor(low * reciprocal + 0.5), limit);
    uint3 directHigh = (uint3)min(floor(high * reciprocal + 0.5), limit);
    uint3 quantizedLow, quantizedHigh;
    codeLow = AstcHdr4EncodeQ192(directLow | uint3(0u, 0u, 128u), quantizedLow);
    codeHigh = AstcHdr4EncodeQ192(directHigh | uint3(0u, 0u, 128u), quantizedHigh);
    decodedLow = (float3)((quantizedLow & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));
    decodedHigh = (float3)((quantizedHigh & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));

    uint major, mode, shift, slopeBits;
    int baseCode, spanCode;
    int2 colorCode, slopeCode;
    if (!AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
        return;

    uint slopeMask = (1u << slopeBits) - 1u;
    AstcPackHdrRgbDeltaMode(major, mode, (uint)baseCode, (uint)colorCode.x, (uint)colorCode.y,
        (uint)spanCode, (uint)slopeCode.x & slopeMask, (uint)slopeCode.y & slopeMask);

    uint3 packedLow = uint3(g_AstcHdrWork[0].y, g_AstcHdrWork[2].y, g_AstcHdrWork[4].y);
    uint3 packedHigh = uint3(g_AstcHdrWork[1].y, g_AstcHdrWork[3].y, g_AstcHdrWork[5].y);
    uint3 deltaCodesLow = AstcHdr4EncodeQ192(packedLow, quantizedLow);
    uint3 deltaCodesHigh = AstcHdr4EncodeQ192(packedHigh, quantizedHigh);
    g_AstcHdrWork[0].w = quantizedLow.x;
    g_AstcHdrWork[1].w = quantizedHigh.x;
    g_AstcHdrWork[2].w = quantizedLow.y;
    g_AstcHdrWork[3].w = quantizedHigh.y;
    g_AstcHdrWork[4].w = quantizedLow.z;
    g_AstcHdrWork[5].w = quantizedHigh.z;

    float3 candidateLow, candidateHigh;
    AstcUnpackHdrRgb(candidateLow, candidateHigh);
    float3 directErrorLow = decodedLow - low, directErrorHigh = decodedHigh - high;
    float3 deltaErrorLow = candidateLow - low, deltaErrorHigh = candidateHigh - high;
    if (dot(deltaErrorLow, deltaErrorLow) + dot(deltaErrorHigh, deltaErrorHigh) <
        dot(directErrorLow, directErrorLow) + dot(directErrorHigh, directErrorHigh))
    {
        decodedLow = candidateLow;
        decodedHigh = candidateHigh;
        codeLow = deltaCodesLow;
        codeHigh = deltaCodesHigh;
    }
}
#endif

// CEM 11 uses a full grid of sixteen weights.
#if defined(ASTC_DUAL_FIXED_PACK)

uint AstcHdrQ32Rank(float sample)
{
    float scaled = saturate(sample) * 64.0;
    // The 32 levels are mirrored around 32, with 30 and 34 either side.
    // Midpoint ties select the lower reflected rank, except at the center.
    bool upper = scaled >= 32.0;
    float folded = min(scaled, 64.0 - scaled);
    uint reflected = min((uint)ceil(max(0.0, folded - 1.0) * 0.5), 15u);
    return upper ? 31u - reflected : reflected;
}

uint4 AstcPackHdr4SparseQ32(float3 projection, float offset)
{
    float4 rows[4];
    float horizontal = 0.0, vertical = 0.0;
    [unroll] for (uint y = 0u; y < 4u; ++y)
    {
        rows[y] = saturate(float4(dot(AstcFetchHdr4Rgb(y * 4u), projection),
            dot(AstcFetchHdr4Rgb(y * 4u + 1u), projection),
            dot(AstcFetchHdr4Rgb(y * 4u + 2u), projection),
            dot(AstcFetchHdr4Rgb(y * 4u + 3u), projection)) + offset);
        horizontal += abs(rows[y].w - rows[y].x);
    }
    float4 verticalDelta = abs(rows[3] - rows[0]);
    vertical = ((verticalDelta.x + verticalDelta.y) + verticalDelta.z) + verticalDelta.w;
    const float4 edge = float4(537.0, 80.0, -80.0, 25.0) / 562.0;
    const float4 middle = float4(-5.0, 16.0, 16.0, -5.0) / 22.0;
    bool reduceY = horizontal >= vertical;
    uint4 ranks;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        float4 samples = reduceY ? float4(rows[0][i], rows[1][i], rows[2][i], rows[3][i]) : rows[i];
#if defined(ASTC_DUAL_DIRECT_RANK)
        uint3 code = uint3(AstcHdrQ32Rank(dot(samples, edge)), AstcHdrQ32Rank(dot(samples, middle)),
                          AstcHdrQ32Rank(dot(samples, edge.wzyx)));
#else
        uint unused;
        uint3 code;
        code.x = AstcQuantizePow2Weight(dot(samples, edge), 31u, 5u, unused);
        code.y = AstcQuantizePow2Weight(dot(samples, middle), 31u, 5u, unused);
        code.z = AstcQuantizePow2Weight(dot(samples, edge.wzyx), 31u, 5u, unused);
#endif
        ranks[i] = code.x | (code.y << 5u) | (code.z << 10u);
    }

    uint lowBits, highBits;
    if (reduceY)
    {
        uint4 sh = uint4(0u, 5u, 10u, 15u);
        uint4 a = (ranks & 31u) << sh;
        uint4 b = ((ranks >> 5u) & 31u) << sh;
        uint4 c = (ranks >> 10u) << sh;
        uint packedA = a.x | a.y | a.z | a.w;
        uint packedB = b.x | b.y | b.z | b.w;
        uint packedC = c.x | c.y | c.z | c.w;
        lowBits = packedA | (packedB << 20u);
        highBits = (packedB >> 12u) | (packedC << 8u);
    }
    else
    {
        lowBits = ranks.x | (ranks.y << 15u) | (ranks.z << 30u);
        highBits = (ranks.z >> 2u) | (ranks.w << 13u);
    }
    return uint4(reduceY ? 0x233u : 0x3dfu, 0u, reversebits(highBits), reversebits(lowBits));
}

#else
uint4 AstcPackHdr4SparseQ32(float3 projection, float offset)
{
    float weights[16];
    [unroll] for (uint i = 0u; i < 16u; ++i)
        weights[i] = saturate(dot(AstcFetchHdr4Rgb(i), projection) + offset);

    float horizontal = 0.0, vertical = 0.0;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        horizontal += abs(weights[i * 4u + 3u] - weights[i * 4u]);
        vertical += abs(weights[i + 12u] - weights[i]);
    }

    const float4 edge = float4(537.0, 80.0, -80.0, 25.0) / 562.0;
    const float4 middle = float4(-5.0, 16.0, 16.0, -5.0) / 22.0;
    bool reduceY = horizontal >= vertical;
    uint4 stream = 0u;
    [unroll] for (uint column = 0u; column < 4u; ++column)
    {
        float4 samples = reduceY
            ? float4(weights[column], weights[column + 4u], weights[column + 8u], weights[column + 12u])
            : float4(weights[4u * column], weights[4u * column + 1u], weights[4u * column + 2u], weights[4u * column + 3u]);
        [unroll] for (uint j = 0u; j < 3u; ++j)
        {
            float4 coeff = j == 0u ? edge : j == 1u ? middle : edge.wzyx;
            uint position = reduceY ? 4u * j + column : 3u * column + j;
            uint decoded;
            uint code = AstcQuantizePow2Weight(dot(samples, coeff), 31u, 5u, decoded);
            AstcWriteBits128(stream, position * 5u, 5u, code);
        }
    }
    uint4 block = AstcReverse128(stream);
    block.x |= reduceY ? 0x233u : 0x3dfu;
    return block;
}

#endif

// Covariance channels are GB, BR and RG respectively. Estimate how much
// residual a separate channel can remove after fitting the shared plane.
bool AstcFastWideDualChannel(float3 variance, float3 covariance, out uint separateChannel)
{
    float bestResidual = max(1.0, dot(variance, 1.0)) * 0.10;
    separateChannel = 3u;
    [unroll] for (uint candidate = 0u; candidate < 3u; ++candidate)
    {
        uint first = candidate == 0u ? 1u : 0u;
        uint second = candidate == 2u ? 1u : 2u;
        uint leader = variance[first] >= variance[second] ? first : second;
        uint partner = first + second - leader;
        float inverse = rcp(max(1.0, variance[leader]));
        float sharedCovariance = covariance[candidate];
        float separateCovariance = covariance[3u - candidate - leader];
        float sharedResidual = max(0.0, variance[partner] - sharedCovariance * sharedCovariance * inverse);
        float separateResidual = max(0.0, variance[candidate] - separateCovariance * separateCovariance * inverse);
        float improvement = separateResidual - sharedResidual;
        if (improvement > bestResidual)
        {
            bestResidual = improvement;
            separateChannel = candidate;
        }
    }
    return separateChannel < 3u;
}

uint ExactQ4(float value, out uint level)
{
    float target = saturate(value) * 64.0;
    uint rank = (uint)(target > 10.5) + (uint)(target >= 32.0) + (uint)(target >= 53.5);
    level = rank * 21u + (rank >> 1u);
    return rank;
}

uint2 AstcFastFitDualWeights(inout float3 low, inout float3 high, float3 separate, bool refit)
{
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }
    float3 decodedLow, decodedHigh;
    AstcQuantizeHdrRgbEndpoints(low, high, ASTC_QUANT_160, decodedLow, decodedHigh);
    float3 delta = decodedHigh - decodedLow;
    float3 direction = delta * (1.0 - separate);
    direction /= max(dot(direction, direction), 1e-6);
    float separateDelta = dot(delta, separate);
    float separateScale = (separateDelta >= 0.0 ? 1.0 : -1.0) / max(abs(separateDelta), 1e-6);
    uint2 packedWeights = 0u;
    float3 sumWeight = 0.0, sumWeightSq = 0.0;
    float3 sumPixel = 0.0, sumPixelWeight = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        float3 pixel = AstcFetchHdr4Rgb(i);
        float3 centered = pixel - decodedLow;
        uint decodedWeight, decodedSeparate;
        uint symbol = ExactQ4(dot(centered, direction), decodedWeight);
        uint symbolSeparate = ExactQ4(dot(centered, separate) * separateScale, decodedSeparate);
        if (refit)
        {
            float3 t = lerp((float)decodedWeight * (1.0 / 64.0),
                (float)decodedSeparate * (1.0 / 64.0), separate);
            sumWeight += t;
            sumWeightSq += t * t;
            sumPixel += pixel;
            sumPixelWeight += pixel * t;
        }
        else
        {
            uint bits = (symbol | (symbolSeparate << 2u)) << (4u * (i & 7u));
            if (i < 8u)
                packedWeights.x |= bits;
            else
                packedWeights.y |= bits;
        }
    }
    if (refit)
    {
        float3 determinant = 16.0 * sumWeightSq - sumWeight * sumWeight;
        float3 reconstructedDelta = (16.0 * sumPixelWeight - sumPixel * sumWeight) / max(determinant, 1e-6);
        float3 reconstructedLow = (sumPixel - reconstructedDelta * sumWeight) * (1.0 / 16.0);
        float3 fitted = float3(determinant > 1e-6);
        low = clamp(lerp(decodedLow, reconstructedLow, fitted), 0.0, 65535.0);
        high = clamp(lerp(decodedHigh, reconstructedLow + reconstructedDelta, fitted), 0.0, 65535.0);
    }
    return packedWeights;
}

uint4 AstcFastPackWideDual(float3 mean, float3 minLns, float3 maxLns, uint separateChannel)
{
    float4 low, high;
    AstcFitSubsetEndpoints(0u, 0u, ASTC_EFF_HDR_RGB, separateChannel, 0u, 2u, 0u, true,
        float4(mean, 0.0), float4(minLns, 0.0), float4(maxLns, 0.0), low, high);
    float3 lowRgb = low.rgb, highRgb = high.rgb;
    float3 separate = float3(separateChannel == 0u, separateChannel == 1u, separateChannel == 2u);
    AstcFastFitDualWeights(lowRgb, highRgb, separate, true);
    uint2 weights = AstcFastFitDualWeights(lowRgb, highRgb, separate, false);
    uint4 block = uint4(0x442u | (ASTC_CEM_HDR_RGB_DIRECT << 13u), 0u,
        reversebits(weights.y), reversebits(weights.x));
    AstcWriteBits128(block, 62u, 2u, separateChannel);
    [unroll] for (uint k = 0u; k < 6u; ++k)
        AstcSetBiseVal(k, g_AstcHdrWork[k].x);
    AstcEncodeBise(block, 17u, ASTC_QUANT_160, 6u);
    return block;
}

#if defined(ASTC_DUAL_QUEUE_PRIMARY)
static uint g_AstcDualChannel;
#endif

float3 AstcLoadDualLns(uint2 basePixel, uint index)
{
    uint2 viewportEnd = uint2(_AstcSrcWidth, _AstcSrcHeight) - 1u;
    uint2 position = min(basePixel + uint2(index & 3u, index >> 2u), viewportEnd);
    float3 color = _AstcSourceTex.Load(int3(position, _AstcMipLevel)).rgb;
    color = float3(color.r > 0.0 ? min(color.r, 65504.0) : 0.0,
                   color.g > 0.0 ? min(color.g, 65504.0) : 0.0,
                   color.b > 0.0 ? min(color.b, 65504.0) : 0.0);
    return AstcHdr4RgbToLns(color);
}

bool AstcFastSampledDualChannel(float3 mean, out uint separateChannel)
{
    static const uint2 positions[4] = { uint2(0,14), uint2(3,13), uint2(12,2), uint2(15,1) };
    float3 sum = 0.0, squared = 0.0, cross = 0.0;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        float3 a = AstcFetchHdr4Rgb(positions[i].x) - mean;
        float3 b = AstcFetchHdr4Rgb(positions[i].y) - mean;
        sum += a + b;
        squared += a * a + b * b;
        cross += a.yzx * a.zxy + b.yzx * b.zxy;
    }
    float3 variance = max(0.0, squared - sum * sum * (1.0 / 8.0));
    float3 covariance = cross - sum.yzx * sum.zxy * (1.0 / 8.0);
    return AstcFastWideDualChannel(variance, covariance, separateChannel);
}

#if defined(ASTC_DUAL_QUEUE_REFINE)
void AstcDualPackHdrRgbDeltaReg(uint majcomp, uint modeval, uint a, uint b0, uint b1, uint c, uint d0, uint d1,
    out uint3 epLo, out uint3 epHi)
{
    uint ohmod = 1u << modeval;
    uint bit0 = ((ohmod & 0xA4u) != 0u ? (a >> 9u) : (b0 >> 6u)) & 1u;
    uint bit1 = ((ohmod & 0xA0u) != 0u ? (a >> 10u) : ((ohmod & 0x04u) != 0u ? (c >> 6u) : (b1 >> 6u))) & 1u;
    uint bit2 = ((ohmod & 0x05u) != 0u ? (d0 >> 6u) : ((ohmod & 0x12u) != 0u ? (b0 >> 7u) : ((ohmod & 0x08u) != 0u ? (a >> 9u) : ((ohmod & 0x20u) != 0u ? (c >> 7u) : (a >> 11u))))) & 1u;
    uint bit3 = ((ohmod & 0x05u) != 0u ? (d1 >> 6u) : ((ohmod & 0x12u) != 0u ? (b1 >> 7u) : (c >> 6u))) & 1u;
    uint bit4 = ((ohmod & 0x50u) != 0u ? (a >> 9u) : (d0 >> 5u)) & 1u;
    uint bit5 = ((ohmod & 0x50u) != 0u ? (a >> 10u) : (d1 >> 5u)) & 1u;
    epLo = uint3(
        a & 0xFFu,
        (((modeval >> 1u) & 1u) << 7u) | (bit0 << 6u) | (b0 & 0x3Fu),
        ((majcomp & 1u) << 7u) | (bit2 << 6u) | (bit4 << 5u) | (d0 & 0x1Fu));
    epHi = uint3(
        ((modeval & 1u) << 7u) | (((a >> 8u) & 1u) << 6u) | (c & 0x3Fu),
        (((modeval >> 2u) & 1u) << 7u) | (bit1 << 6u) | (b1 & 0x3Fu),
        (((majcomp >> 1u) & 1u) << 7u) | (bit3 << 6u) | (bit5 << 5u) | (d1 & 0x1Fu));
}

uint3 AstcHdr4DecodeQ160Folded(uint3 rank)
{
    uint3 m = (rank * 0xCCCDu) >> 18u;
    uint3 d = rank - m * 5u;
    return (d * 6u + (m << 5u) + (m >> 3u)) >> 2u;
}

uint3 AstcHdr4EncodeQ160(uint3 values)
{
    uint3 upper = values >> 7u;
    uint3 mirror = upper * 255u;
    uint3 folded = values ^ mirror;
    uint3 r0 = min((folded * 159u + 127u) >> 8u, 79u);
    uint3 d0 = AstcHdr4DecodeQ160Folded(r0);
    uint3 r1 = (d0 < folded) ? min(r0 + 1u, 79u) : max(r0, 1u) - 1u;
    uint3 d1 = AstcHdr4DecodeQ160Folded(r1);
    uint3 err0 = (d0 >= folded) ? (d0 - folded) : (folded - d0);
    uint3 err1 = (d1 >= folded) ? (d1 - folded) : (folded - d1);
    uint3 rank = (err1 < err0) ? r1 : r0;
    uint3 m = (rank * 0xCCCDu) >> 18u;
    uint3 d = rank - m * 5u;
    return (d << 5u) | (m << 1u) | upper;
}

void AstcDualQuantizeQ160(float3 low, float3 high, out uint3 codeLow, out uint3 codeHigh)
{
    uint major, mode, shift, slopeBits;
    int baseCode, spanCode;
    int2 colorCode, slopeCode;
    [branch] if (AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
    {
        uint slopeMask = (1u << slopeBits) - 1u;
        uint3 packedLow, packedHigh;
        AstcDualPackHdrRgbDeltaReg(major, mode, (uint)baseCode, (uint)colorCode.x, (uint)colorCode.y,
            (uint)spanCode, (uint)slopeCode.x & slopeMask, (uint)slopeCode.y & slopeMask, packedLow, packedHigh);
        codeLow = AstcHdr4EncodeQ160(packedLow);
        codeHigh = AstcHdr4EncodeQ160(packedHigh);
        return;
    }
    const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
    const float3 limit = float3(255.0, 255.0, 127.0);
    uint3 directLow = (uint3)min(low * reciprocal + 0.5, limit);
    uint3 directHigh = (uint3)min(high * reciprocal + 0.5, limit);
    codeLow = AstcHdr4EncodeQ160(directLow | uint3(0u, 0u, 128u));
    codeHigh = AstcHdr4EncodeQ160(directHigh | uint3(0u, 0u, 128u));
}

SamplerState sampler_AstcSourceTex;

float4 AstcDualLns4(float4 c)
{
    float4 e0 = (float4)asuint(max(c, 3.0517578125e-5)) * (1.0 / 8388608.0);
    float4 f = frac(e0);
    float4 hump1 = min(min(f * (2048.0 / 3.0) - 229375.0, -229247.0),
        -228965.4 - f * 409.6);
    return e0 * 2048.0 + hump1;
}

float AstcDualMin4(float4 v)
{
    float2 m = min(v.xy, v.zw);
    return min(m.x, m.y);
}

float AstcDualMax4(float4 v)
{
    float2 m = max(v.xy, v.zw);
    return max(m.x, m.y);
}

uint4 ExactQ4Quad(float4 v, out float4 levelNorm)
{
    float4 t = saturate(v) * 64.0;
    uint4 r = (uint4)(t > 10.5) + (uint4)(t >= 32.0) + (uint4)(t >= 53.5);
    levelNorm = (float4)(r * 21u + (r >> 1u)) * (1.0 / 64.0);
    return r;
}

uint4 ExactQ4QuadRank(float4 v)
{
    float4 t = saturate(v) * 64.0;
    return (uint4)(t > 10.5) + (uint4)(t >= 32.0) + (uint4)(t >= 53.5);
}

void AstcAccumDualQuadLns(float4 r, float4 g, float4 b, float3 sharedHalf,
    float3 refColor, float refU, inout float3 minLns, inout float3 maxLns, inout float3 sumLns,
    inout float minU, inout float maxU, inout float3 lumaCross, inout float lumaSquare)
{
    minLns = min(minLns, float3(AstcDualMin4(r), AstcDualMin4(g), AstcDualMin4(b)));
    maxLns = max(maxLns, float3(AstcDualMax4(r), AstcDualMax4(g), AstcDualMax4(b)));
    sumLns += float3(dot(r, 1.0), dot(g, 1.0), dot(b, 1.0));
    float4 u = r * sharedHalf.r + g * sharedHalf.g + b * sharedHalf.b;
    minU = min(minU, AstcDualMin4(u));
    maxU = max(maxU, AstcDualMax4(u));
    float4 dr = r - refColor.r, dg = g - refColor.g, db = b - refColor.b, du = u - refU;
    lumaCross += float3(dot(dr, du), dot(dg, du), dot(db, du));
    lumaSquare += dot(du, du);
}

void AstcDualRefitQuad(float4 r, float4 g, float4 b, uint separateChannel,
    float3 direction, float dirBias, float sepLow, float sepScale,
    inout float totW, inout float totW2, inout float totSepW, inout float totSepW2,
    inout float3 totPTw, inout float totPTs)
{
    float4 sep4 = separateChannel == 0u ? r : (separateChannel == 1u ? g : b);
    float4 tw, ts;
    ExactQ4Quad(r * direction.r + g * direction.g + b * direction.b + dirBias, tw);
    ExactQ4Quad((sep4 - sepLow) * sepScale, ts);
    totW += dot(tw, 1.0);
    totW2 += dot(tw, tw);
    totSepW += dot(ts, 1.0);
    totSepW2 += dot(ts, ts);
    totPTw += float3(dot(r, tw), dot(g, tw), dot(b, tw));
    totPTs += dot(sep4, ts);
}

void AstcDualPackQuad(uint q, float4 r, float4 g, float4 b, uint separateChannel,
    float3 direction, float dirBias, float sepLow, float sepScale, inout uint2 packedWeights)
{
    float4 sep4 = separateChannel == 0u ? r : (separateChannel == 1u ? g : b);
    uint4 qSh = ExactQ4QuadRank(r * direction.r + g * direction.g + b * direction.b + dirBias);
    uint4 qSep = ExactQ4QuadRank((sep4 - sepLow) * sepScale);
    uint4 nib = qSh | (qSep << 2u);
    uint topPair = nib.w | (nib.z << 4u);
    uint botPair = nib.x | (nib.y << 4u);
    uint quadBits = (topPair | (botPair << 16u)) << ((q & 1u) * 8u);
    if (q < 2u)
        packedWeights.x |= quadBits;
    else
        packedWeights.y |= quadBits;
}

uint4 AstcReloadAndPackDual(uint2 basePixel, uint separateChannel)
{
    float2 invSize = rcp(float2(_AstcSrcWidth, _AstcSrcHeight));
    float2 uv0 = float2(basePixel + uint2(1u, 1u)) * invSize;
    float2 uv1 = uv0 + float2(2.0 * invSize.x, 0.0);
    float2 uv2 = uv0 + float2(0.0, 2.0 * invSize.y);
    float2 uv3 = uv0 + 2.0 * invSize;

    float4 r0 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv0);
    float4 r1 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv1);
    float4 r2 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv2);
    float4 r3 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv3);
    float4 g0 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv0);
    float4 g1 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv1);
    float4 g2 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv2);
    float4 g3 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv3);
    float4 b0 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv0);
    float4 b1 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv1);
    float4 b2 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv2);
    float4 b3 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv3);

    float3 separate = float3(separateChannel == 0u, separateChannel == 1u, separateChannel == 2u);
    float3 sharedMask = 1.0 - separate;
    float3 sharedHalf = sharedMask * 0.5;
    float3 minLns = 65535.0, maxLns = 0.0, sumLns = 0.0;
    float minU = 65535.0, maxU = 0.0, lumaSquare = 0.0;
    float3 lumaCross = 0.0;

    r0 = AstcDualLns4(r0); g0 = AstcDualLns4(g0); b0 = AstcDualLns4(b0);
    float3 refColor = float3(r0.w, g0.w, b0.w);
    float refU = dot(refColor, sharedHalf);
    AstcAccumDualQuadLns(r0, g0, b0, sharedHalf, refColor, refU, minLns, maxLns, sumLns, minU, maxU, lumaCross, lumaSquare);

    r1 = AstcDualLns4(r1); g1 = AstcDualLns4(g1); b1 = AstcDualLns4(b1);
    AstcAccumDualQuadLns(r1, g1, b1, sharedHalf, refColor, refU, minLns, maxLns, sumLns, minU, maxU, lumaCross, lumaSquare);

    r2 = AstcDualLns4(r2); g2 = AstcDualLns4(g2); b2 = AstcDualLns4(b2);
    AstcAccumDualQuadLns(r2, g2, b2, sharedHalf, refColor, refU, minLns, maxLns, sumLns, minU, maxU, lumaCross, lumaSquare);

    r3 = AstcDualLns4(r3); g3 = AstcDualLns4(g3); b3 = AstcDualLns4(b3);
    AstcAccumDualQuadLns(r3, g3, b3, sharedHalf, refColor, refU, minLns, maxLns, sumLns, minU, maxU, lumaCross, lumaSquare);

    float3 mean = sumLns * (1.0 / 16.0);
    float3 momentSum = sumLns - refColor * 16.0;
    float centerShift = dot(momentSum, sharedHalf) * (1.0 / 16.0);
    float variance = lumaSquare - (16.0 * centerShift) * centerShift;
    float3 slope = (lumaCross - momentSum * centerShift) / max(variance, 1.0);
    float center = dot(mean, sharedHalf);
    float3 low = clamp(lerp(mean + slope * (minU - center), minLns, separate), 0.0, 65535.0);
    float3 high = clamp(lerp(mean + slope * (maxU - center), maxLns, separate), 0.0, 65535.0);

    // Pass 1: Refit endpoints
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }
    float3 delta = high - low;
    float3 direction = delta * sharedMask;
    direction /= max(dot(direction, direction), 1e-6);
    float dirBias = -dot(low, direction);
    float sepDelta = dot(delta, separate);
    float sepScale = (sepDelta >= 0.0 ? 1.0 : -1.0) / max(abs(sepDelta), 1e-6);
    float sepLow = dot(low, separate);

    float totW = 0.0, totW2 = 0.0, totSepW = 0.0, totSepW2 = 0.0, totPTs = 0.0;
    float3 totPTw = 0.0;
    AstcDualRefitQuad(r0, g0, b0, separateChannel, direction, dirBias, sepLow, sepScale, totW, totW2, totSepW, totSepW2, totPTw, totPTs);
    AstcDualRefitQuad(r1, g1, b1, separateChannel, direction, dirBias, sepLow, sepScale, totW, totW2, totSepW, totSepW2, totPTw, totPTs);
    AstcDualRefitQuad(r2, g2, b2, separateChannel, direction, dirBias, sepLow, sepScale, totW, totW2, totSepW, totSepW2, totPTw, totPTs);
    AstcDualRefitQuad(r3, g3, b3, separateChannel, direction, dirBias, sepLow, sepScale, totW, totW2, totSepW, totSepW2, totPTw, totPTs);
    float3 sumW = lerp(totW, totSepW, separate);
    float3 sumW2 = lerp(totW2, totSepW2, separate);
    float3 sumPW = lerp(totPTw, totPTs, separate);
    float3 det = 16.0 * sumW2 - sumW * sumW;
    float3 recDelta = (16.0 * sumPW - sumLns * sumW) / max(det, 1e-6);
    float3 recLow = (sumLns - recDelta * sumW) * (1.0 / 16.0);
    float3 fitted = float3(det > 1e-6);
    low = clamp(lerp(low, recLow, fitted), 0.0, 65535.0);
    high = clamp(lerp(high, recLow + recDelta, fitted), 0.0, 65535.0);

    // Pass 2: Pack weights
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }
    delta = high - low;
    direction = delta * sharedMask;
    direction /= max(dot(direction, direction), 1e-6);
    dirBias = -dot(low, direction);
    sepDelta = dot(delta, separate);
    sepScale = (sepDelta >= 0.0 ? 1.0 : -1.0) / max(abs(sepDelta), 1e-6);
    sepLow = dot(low, separate);

    uint2 packedWeights = 0u;
    AstcDualPackQuad(0u, r0, g0, b0, separateChannel, direction, dirBias, sepLow, sepScale, packedWeights);
    AstcDualPackQuad(1u, r1, g1, b1, separateChannel, direction, dirBias, sepLow, sepScale, packedWeights);
    AstcDualPackQuad(2u, r2, g2, b2, separateChannel, direction, dirBias, sepLow, sepScale, packedWeights);
    AstcDualPackQuad(3u, r3, g3, b3, separateChannel, direction, dirBias, sepLow, sepScale, packedWeights);
    uint3 codeLo, codeHi;
    AstcDualQuantizeQ160(low, high, codeLo, codeHi);

    uint v0 = codeLo.r, v1 = codeHi.r, v2 = codeLo.g, v3 = codeHi.g, v4 = codeLo.b, v5 = codeHi.b;
    uint Q0 = AstcPack3Quints(v0 >> 5u, v1 >> 5u, v2 >> 5u);
    uint Q1 = AstcPack3Quints(v3 >> 5u, v4 >> 5u, v5 >> 5u);
    uint g0u = (v0 & 31u) | ((Q0 & 7u) << 5u) | ((v1 & 31u) << 8u) | (((Q0 >> 3u) & 3u) << 13u) |
        ((v2 & 31u) << 15u) | (((Q0 >> 5u) & 3u) << 20u);
    uint g1u = (v3 & 31u) | ((Q1 & 7u) << 5u) | ((v4 & 31u) << 8u) | (((Q1 >> 3u) & 3u) << 13u) |
        ((v5 & 31u) << 15u) | (((Q1 >> 5u) & 3u) << 20u);
    return uint4(0x442u | (ASTC_CEM_HDR_RGB_DIRECT << 13u) | (g0u << 17u),
        (g0u >> 15u) | (g1u << 7u) | (separateChannel << 30u),
        reversebits(packedWeights.y), reversebits(packedWeights.x));
}
#else
uint4 AstcReloadAndPackDual(uint2 basePixel, uint separateChannel)
{
    float3 sum = 0.0;
    float3 minimum = 65535.0;
    float3 maximum = 0.0;
    [loop] for (uint index = 0u; index < 16u; ++index)
    {
        float3 lns = AstcLoadDualLns(basePixel, index);
        uint2 packed = AstcPackRgba16(float4(lns, 0.0));
        uint slot = index >> 1u;
        if ((index & 1u) == 0u)
            g_AstcPackedBlock[slot].xy = packed;
        else
            g_AstcPackedBlock[slot].zw = packed;
        sum += lns;
        minimum = min(minimum, lns);
        maximum = max(maximum, lns);
    }
    return AstcFastPackWideDual(sum * (1.0 / 16.0), minimum, maximum, separateChannel);
}
#endif

uint4 AstcAssembleHdr4Rgb(float3 sumLns, float3 minLns, float3 maxLns)
{
    float3 mean = sumLns * (1.0 / 16.0);
    float3 dualSpan = maxLns - minLns;
    bool wide = max(dualSpan.r, max(dualSpan.g, dualSpan.b)) > 1024.0;
#if defined(ASTC_DUAL_QUEUE_PRIMARY)
    uint separateChannel;
    if (wide && AstcFastSampledDualChannel(mean, separateChannel))
    {
        g_AstcDualChannel = separateChannel + 1u;
        return 0u;
    }
#endif
    float3 accR = 0.0, accG = 0.0, accB = 0.0;
#if defined(ASTC_HDR_PAIRED_SWEEPS)
    [loop] for (uint pair = 0u; pair < 8u; ++pair)
    {
        uint4 packed = g_AstcPackedBlock[pair];
        float3 left = float3(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u) - mean;
        float3 right = float3(packed.z & 65535u, packed.z >> 16u, packed.w & 65535u) - mean;
        accR += left.r >= 0.0 ? left : -left;
        accG += left.g >= 0.0 ? left : -left;
        accB += left.b >= 0.0 ? left : -left;
        accR += right.r >= 0.0 ? right : -right;
        accG += right.g >= 0.0 ? right : -right;
        accB += right.b >= 0.0 ? right : -right;
    }
#else
    [loop] for (uint j = 0; j < 16u; ++j)
    {
        float3 p = AstcFetchHdr4Rgb(j);
        float3 d = p - mean;
        accR += d.r >= 0.0 ? d : -d;
        accG += d.g >= 0.0 ? d : -d;
        accB += d.b >= 0.0 ? d : -d;
    }
#endif
    float3 axis = accR;
    float axisLength = dot(accR, accR);
    float greenLength = dot(accG, accG);
    float blueLength = dot(accB, accB);
    if (greenLength > axisLength)
    {
        axis = accG;
        axisLength = greenLength;
    }
    if (blueLength > axisLength)
    {
        axis = accB;
        axisLength = blueLength;
    }

    float3 low = minLns, high = maxLns;
    if (axisLength > 1e-8)
    {
        axis *= rsqrt(axisLength);
        float center = dot(mean, axis);
        float minProjection = 1e9, maxProjection = -1e9;
#if defined(ASTC_HDR_PAIRED_SWEEPS)
        [loop] for (uint pair = 0u; pair < 8u; ++pair)
        {
            uint4 packed = g_AstcPackedBlock[pair];
            float3 a = float3(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u);
            float3 b = float3(packed.z & 65535u, packed.z >> 16u, packed.w & 65535u);
            float lo = dot(a, axis) - center;
            float hi = dot(b, axis) - center;
            minProjection = min(minProjection, min(lo, hi));
            maxProjection = max(maxProjection, max(lo, hi));
        }
#else
        [loop] for (uint k = 0; k < 16u; ++k)
        {
            float3 p = AstcFetchHdr4Rgb(k);
            float t = dot(p, axis) - center;
            minProjection = min(minProjection, t);
            maxProjection = max(maxProjection, t);
        }
#endif
        low = clamp(mean + axis * minProjection, 0.0, 65535.0);
        high = clamp(mean + axis * maxProjection, 0.0, 65535.0);
    }
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

    // Within half an LNS exponent interval, endpoint precision dominates
    // the difference between Q12 and Q16 weights.
    float3 span = maxLns - minLns;
    if (max(span.r, max(span.g, span.b)) <= 1024.0)
    {
        float3 decodedLow, decodedHigh;
        AstcHdr4QuantizeQ256(low, high, decodedLow, decodedHigh);
        float3 delta = decodedHigh - decodedLow;
        float lengthSquared = dot(delta, delta);
        float3 projection = delta * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
        float offset = -dot(decodedLow, projection);
        uint4 block;
        if (max(span.r, max(span.g, span.b)) <= 224.0)
            block = AstcPackHdr4SparseQ32(projection, offset);
        else
        {
            block = AstcPackHdr4Q12Weights(projection, offset);
            block.x |= 0x251u;
        }
        block.x |= 11u << 13u;
        [unroll] for (uint c = 0u; c < 6u; ++c)
            AstcWriteBits128(block, 17u + 8u * c, 8u, g_AstcHdrWork[c].x);
        return block;
    }

    float3 quantizedLow, quantizedHigh;
#if defined(SHADER_API_VULKAN) || defined(SHADER_API_GLES3)
    uint3 lowCodes, highCodes;
    AstcHdr4QuantizeQ192(low, high, quantizedLow, quantizedHigh, lowCodes, highCodes);
#else
    AstcQuantizeHdrRgbEndpoints(low, high, ASTC_QUANT_192, quantizedLow, quantizedHigh);
    uint3 lowCodes = uint3(g_AstcHdrWork[0].x, g_AstcHdrWork[2].x, g_AstcHdrWork[4].x);
    uint3 highCodes = uint3(g_AstcHdrWork[1].x, g_AstcHdrWork[3].x, g_AstcHdrWork[5].x);
#endif

    float3 direction = quantizedHigh - quantizedLow;
    float lengthSquared = dot(direction, direction);
    float3 projectionAxis = direction * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
    float bias = -dot(quantizedLow, projectionAxis);
    uint lowWeightBits = 0u, highWeightBits = 0u;
    [loop] for (uint w = 0; w < 16u; ++w)
    {
        float3 p = AstcFetchHdr4Rgb(w);
        float t = saturate(dot(p, projectionAxis) + bias);
        uint unused;
        uint weight = AstcQuantizePow2Weight(t, 15u, 4u, unused);
        if (w < 8u)
            lowWeightBits |= weight << (4u * w);
        else
            highWeightBits |= weight << (4u * (w - 8u));
    }

    uint4 firstCodes = uint4(lowCodes.r, highCodes.r, lowCodes.g, highCodes.g);
    uint penultimate = lowCodes.b;
    uint last = highCodes.b;
    uint firstTrits = AstcPack5Trits(firstCodes.x >> 6u, firstCodes.y >> 6u,
        firstCodes.z >> 6u, firstCodes.w >> 6u, penultimate >> 6u);
    uint lastTrit = AstcPack5Trits(last >> 6u, 0u, 0u, 0u, 0u);
    uint4 packed = (firstCodes & 63u) | (uint4(3u, 3u, 1u, 3u) &
        (firstTrits >> uint4(0u, 2u, 4u, 5u))) << 6u;
    uint4 block = uint4(0x242u | (11u << 13u), 0u, reversebits(highWeightBits), reversebits(lowWeightBits));
    // Six Q192 symbols begin at bit 17. Each has six payload bits and one or two trit bits.
    AstcWriteBits128(block, 17u, 8u, packed.x);
    AstcWriteBits128(block, 25u, 8u, packed.y);
    AstcWriteBits128(block, 33u, 7u, packed.z);
    AstcWriteBits128(block, 40u, 8u, packed.w);
    AstcWriteBits128(block, 48u, 7u, (penultimate & 63u) | (((firstTrits >> 7u) & 1u) << 6u));
    AstcWriteBits128(block, 55u, 8u, (last & 63u) | ((lastTrit & 3u) << 6u));
    return block;
}

uint4 AstcEncodeHdrFast4x4(uint2 basePixel)
{
    float4 firstColor = 0.0;
    float4 minColor = 65504.0;
    float4 maxColor = 0.0;
    float3 sumLns = 0.0;
    float3 minLns = 65535.0;
    float3 maxLns = 0.0;
    uint2 viewportEnd = uint2(_AstcSrcWidth, _AstcSrcHeight) - 1u;
    [loop] for (uint index = 0u; index < 16u; ++index)
    {
        uint2 pos = min(basePixel + uint2(index & 3u, index >> 2u), viewportEnd);
        float4 color = _AstcSourceTex.Load(int3(pos, _AstcMipLevel));
        color = float4(color.r > 0.0 ? min(color.r, 65504.0) : 0.0,
            color.g > 0.0 ? min(color.g, 65504.0) : 0.0,
            color.b > 0.0 ? min(color.b, 65504.0) : 0.0,
            color.a > 0.0 ? min(color.a, 65504.0) : 0.0);
        if (index == 0u)
            firstColor = color;
        minColor = min(minColor, color);
        maxColor = max(maxColor, color);

        float3 lns = AstcHdr4RgbToLns(color.rgb);
        uint2 packed = AstcPackRgba16(float4(lns, 0.0));
        uint slot = index >> 1u;
        if ((index & 1u) == 0u)
            g_AstcPackedBlock[slot].xy = packed;
        else
            g_AstcPackedBlock[slot].zw = packed;
        sumLns += lns;
#if !defined(ASTC_HDR_REUSE_RAW_BOUNDS)
        minLns = min(minLns, lns);
        maxLns = max(maxLns, lns);
#endif
    }

    bool opaque = _AstcMode == ASTC_MODE_HDR_RGB || (minColor.a >= 0.999 && maxColor.a <= 1.001);
    float4 colorSpan = maxColor - minColor;
    float4 constantTolerance = max(abs(maxColor) * 1e-4, 1e-5);
    if (all(colorSpan.rgb <= constantTolerance.rgb) && (opaque || colorSpan.a <= constantTolerance.a))
    {
        return AstcEncodeVoidExtentHDR(uint4(AstcFloatToHalfU16(firstColor.r),
            AstcFloatToHalfU16(firstColor.g), AstcFloatToHalfU16(firstColor.b),
            opaque ? 0x3C00u : AstcFloatToHalfU16(firstColor.a)));
    }
#if defined(ASTC_HDR_REUSE_RAW_BOUNDS)
    minLns = AstcHdr4RgbToLns(minColor.rgb);
    maxLns = AstcHdr4RgbToLns(maxColor.rgb);
#endif
    if (opaque)
        return AstcAssembleHdr4Rgb(sumLns, minLns, maxLns);

    // CEM 14 uses linear alpha while CEM 15 uses the HDR fitting space.
    bool hdrAlpha = maxColor.a > 1.0001;
    uint effectiveMode = hdrAlpha ? ASTC_EFF_HDR_RGBA : ASTC_EFF_HDR_RGB_LDR_ALPHA;
    float alphaSum = 0.0, alphaMin = 65535.0, alphaMax = 0.0;
    [loop] for (uint pixel = 0u; pixel < 16u; ++pixel)
    {
        uint2 pos = min(basePixel + uint2(pixel & 3u, pixel >> 2u), viewportEnd);
        float alpha = _AstcSourceTex.Load(int3(pos, _AstcMipLevel)).a;
        float encodedAlpha;
        if (hdrAlpha)
        {
            alpha = alpha > 0.0 ? min(alpha, 65504.0) : 0.0;
            encodedAlpha = AstcFloatToLns4(float4(alpha, 0.0, 0.0, 0.0)).x;
            alphaSum += encodedAlpha;
            alphaMin = min(alphaMin, encodedAlpha);
            alphaMax = max(alphaMax, encodedAlpha);
        }
        else
            encodedAlpha = saturate(alpha) * 65535.0;
        uint alpha16 = (uint)clamp(floor(encodedAlpha + 0.5), 0.0, 65535.0);
        uint slot = pixel >> 1u;
        if ((pixel & 1u) == 0u)
            g_AstcPackedBlock[slot].y |= alpha16 << 16u;
        else
            g_AstcPackedBlock[slot].w |= alpha16 << 16u;
    }
    AstcCandidate candidate = (AstcCandidate)0;
    candidate.blockMode = 0x053u;
    candidate.gridW = 4u;
    candidate.gridH = 4u;
    candidate.wQuant = ASTC_QUANT_8;
    candidate.epQuant = ASTC_QUANT_192;
    AstcFitSubsetEndpoints(basePixel.x, basePixel.y, effectiveMode, 4u, 0u, 2u, 0u,
        hdrAlpha, float4(sumLns, alphaSum) * (1.0 / 16.0), float4(minLns, alphaMin),
        float4(maxLns, alphaMax), candidate.e0, candidate.e1);
    return AstcAssembleBlock(basePixel.x, basePixel.y, effectiveMode, candidate);
}

#endif

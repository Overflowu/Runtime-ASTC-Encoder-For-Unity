#ifndef ASTC_GPU_HDR_FAST_QUEUE4X4_HLSL
#define ASTC_GPU_HDR_FAST_QUEUE4X4_HLSL

float3 AstcFetchHdr4Rgb(uint index)
{
    uint4 pair = g_AstcPackedBlock[index >> 1u];
    uint2 pixel = ((index & 1u) == 0u) ? pair.xy : pair.zw;
    return float3(pixel.x & 0xFFFFu, pixel.x >> 16u, pixel.y & 0xFFFFu);
}

#if defined(HDR_HALF_SOURCE)
float3 AstcHdr4RgbToLns(float3 color)
{
    uint3 raw = asuint(color);
    float3 x = (float3)(raw - 0x38000000u) * (1.0 / 4096.0);
    float3 f = frac(x * (1.0 / 2048.0));
    float3 hump = min(min(f * (2048.0 / 3.0), 128.0), (1.0 - f) * 409.6);
    return raw >= 0x38800000u ? (x + hump + 1.0) : (color * 33554432.0);
}
#else
float3 AstcHdr4RgbToLns(float3 color)
{
    // Input is already finite and clamped to the supported HDR range.
    uint3 bits = asuint(color);
    int3 exponent = (int3)((bits >> 23u) & 0xFFu) - 126;
#if defined(ASTC_HDR_INTEGER_MANTISSA)
    float3 mantissaScaled = (float3)(bits & 0x7FFFFFu) * (1.0 / 4096.0);
#else
    float3 mantissa = asfloat((bits & 0x7FFFFFu) | 0x3F000000u);
    float3 mantissaScaled = (mantissa - 0.5) * 4096.0;
#endif
    float3 subnormal = float3(exponent < -13);
    float3 scaled = lerp(mantissaScaled, color * 33554432.0, subnormal);
    float3 exponentLns = (1.0 - subnormal) * (float3)(exponent + 14);
#if defined(ASTC_HDR_LNS_HINGES)
    float3 mantissaLns = min(min(scaled * (4.0 / 3.0), scaled + 128.0), (scaled + 512.0) * (4.0 / 5.0));
#else
    float3 low = float3(scaled < 384.0);
    float3 mid = float3(scaled <= 1408.0);
    float3 mantissaLns = lerp(lerp((scaled + 512.0) * (4.0 / 5.0), scaled + 128.0, mid),
        scaled * (4.0 / 3.0), low);
#endif
    float3 lns = clamp(mantissaLns + exponentLns * 2048.0 + 1.0, 0.0, 65535.0);
    return lns * float3(color > (1.0 / 67108864.0));
}
#endif

#if !defined(SHADER_API_VULKAN) && !defined(SHADER_API_GLES3)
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
#if defined(SHADER_API_VULKAN) || defined(SHADER_API_GLES3)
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
    uint group = reflected >= 3u ? 1u : 0u;
    return group * 2u + (reflected - group * 3u) * 4u + (uint)upper;
}

uint AstcPackQ12Group5(uint a, uint b, uint c, uint d, uint e)
{
    uint trits = AstcPack5Trits(a >> 2u, b >> 2u, c >> 2u, d >> 2u, e >> 2u);
    return (a & 3u) | ((trits & 3u) << 2u)
         | ((b & 3u) << 4u) | ((trits & 12u) << 4u)
         | ((c & 3u) << 8u) | ((trits & 16u) << 6u)
         | ((d & 3u) << 11u) | ((trits & 96u) << 8u)
         | ((e & 3u) << 15u) | ((trits & 128u) << 10u);
}

uint4 AstcPackHdr4Q12Weights(float3 projection, float offset)
{
    uint c[16];
    [unroll] for (uint i = 0u; i < 16u; ++i)
        c[i] = AstcHdr4Q12Weight(i, projection, offset);
    uint g0 = AstcPackQ12Group5(c[0], c[1], c[2], c[3], c[4]);
    uint g1 = AstcPackQ12Group5(c[5], c[6], c[7], c[8], c[9]);
    uint g2 = AstcPackQ12Group5(c[10], c[11], c[12], c[13], c[14]);
    uint tail = (c[15] & 3u) | ((AstcPack5Trits(c[15] >> 2u, 0u, 0u, 0u, 0u) & 3u) << 2u);
    uint lo = g0 | (g1 << 18u);
    uint hi = (g1 >> 14u) | (g2 << 4u) | (tail << 22u);
    return uint4(0u, 0u, reversebits(hi), reversebits(lo));
}

// Select the most precise CEM 11 delta representation that can hold the rounded endpoints.
bool AstcHdr4FindDelta(float3 low, float3 high, out uint major, out uint mode, out uint shift,
    out int baseCode, out int2 colorCode, out int spanCode, out int2 slopeCode, out uint slopeBits)
{
    major = mode = shift = slopeBits = 0u;
    baseCode = spanCode = 0;
    colorCode = slopeCode = 0;
    int3 e0 = (int3)min(floor(low * (1.0 / 16.0) + 0.5), 4095.0);
    int3 e1 = (int3)min(floor(high * (1.0 / 16.0) + 0.5), 4095.0);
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

uint AstcFastQueueQ4(float value, out uint level)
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
        uint symbol = AstcFastQueueQ4(dot(centered, direction), decodedWeight);
        uint symbolSeparate = AstcFastQueueQ4(dot(centered, separate) * separateScale, decodedSeparate);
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
        uint a = g_AstcHdrWork[0].x, b = g_AstcHdrWork[1].x, c = g_AstcHdrWork[2].x;
        uint d = g_AstcHdrWork[3].x, e = g_AstcHdrWork[4].x, f = g_AstcHdrWork[5].x;
        block.x |= (11u << 13u) | (a << 17u) | (b << 25u);
        block.y = (b >> 7u) | (c << 1u) | (d << 9u) | (e << 17u) | (f << 25u);
        block.z |= f >> 7u;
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
    [unroll] for (uint pair = 0u; pair < 8u; ++pair)
    {
        uint4 packedPair = g_AstcPackedBlock[pair];
        float3 lo = float3(packedPair.x & 65535u, packedPair.x >> 16u, packedPair.y & 65535u);
        float3 hi = float3(packedPair.z & 65535u, packedPair.z >> 16u, packedPair.w & 65535u);
        float2 t = saturate(float2(dot(lo, projectionAxis), dot(hi, projectionAxis)) + bias) * 64.0;
        uint2 upper = (uint2)(t >= 32.0);
        float2 folded = min(t, 64.0 - t);
        uint2 rank = min((uint2)((folded + 2.0) * 0.25), 7u);
        float2 top = (float2)rank * 4.0 - 2.0 + (float2)(rank >= 4u) * 0.5 + (float2)(rank >= 5u) * 0.5;
        rank -= (uint2)(folded <= top);
        rank ^= upper * 15u;
        uint duo = (rank.y << 4u) | rank.x;
        uint shift = (pair & 3u) * 8u;
        if (pair < 4u)
            lowWeightBits |= duo << shift;
        else
            highWeightBits |= duo << shift;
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
    block.x |= (packed.x << 17u) | (packed.y << 25u);
    block.y = (packed.y >> 7u) | (packed.z << 1u) | (packed.w << 8u) |
        (((penultimate & 63u) | ((firstTrits >> 1u) & 64u)) << 16u) |
        (((last & 63u) | ((lastTrit & 3u) << 6u)) << 23u);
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

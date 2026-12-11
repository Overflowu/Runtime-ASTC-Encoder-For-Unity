#ifndef ASTC_GPU_HDR_FAST4X4_HLSL
#define ASTC_GPU_HDR_FAST4X4_HLSL

float3 AstcFetchHdr4Rgb(uint index)
{
    uint4 pair = g_AstcPackedBlock[index >> 1u];
    uint2 pixel = ((index & 1u) == 0u) ? pair.xy : pair.zw;
    return float3(pixel.x & 0xFFFFu, pixel.x >> 16u, pixel.y & 0xFFFFu);
}

#if defined(HDR_HALF_SOURCE)
float3 AstcHdr4RgbToLns(float3 color)
{
    // This kernel is specialized for a binary16 source clamped to finite RGB.
    uint3 bits = f32tof16(color);
#if defined(ENV_LINEAR_HALF)
    return (float3)(bits << 1u);
#endif
    float3 scaled = (float3)((bits & 1023u) << 1u);
    float3 exponent = (float3)(bits >> 10u);
    float3 mantissa = min(min(scaled * (4.0 / 3.0), scaled + 128.0), (scaled + 512.0) * (4.0 / 5.0));
    return (mantissa + exponent * 2048.0 + 1.0) * float3(bits != 0u);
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
#if defined(SHADER_API_VULKAN) || defined(HDR_GLES_THRESHOLD)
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

#if defined(HDR_PACK_MODE_MASK)
    // Validate unrounded deltas against the equivalent pre-shift limits.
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
#else
#if defined(HDR_LIGHTMAP_MODES)
    [unroll] for (uint i = 0u; i < 3u; ++i)
    {
        mode = 7u - i - (uint)(i == 2u);
#elif defined(HDR_LIGHTMAP_MODE4_ONLY)
    {
        mode = 4u;
#else
    [loop] for (uint i = 0u; i < 8u; ++i)
    {
        mode = 7u - i;
#endif
        shift = (mode >> 1u) ^ 3u;
        uint gbBits = (mode == 1u || mode == 4u) ? 8u : ((mode == 0u || mode == 3u || mode == 6u) ? 7u : 6u);
        uint spanBits = (mode == 5u) ? 8u : ((mode == 2u || mode == 3u || mode == 6u || mode == 7u) ? 7u : 6u);
        slopeBits = (mode == 0u || mode == 2u) ? 7u : ((mode == 4u || mode == 6u) ? 5u : 6u);
        int roundOffset = (int)((1u << shift) >> 1u);
        baseCode = min((int)((1u << (12u - shift)) - 1u), (base + roundOffset) >> (int)shift);
        colorCode = (colorDelta + roundOffset) >> (int)shift;
        spanCode = (span + roundOffset) >> (int)shift;
        slopeCode = (slope + roundOffset) >> (int)shift;
        int slopeLimit = (int)(1u << (slopeBits - 1u));
        if (any(colorCode < 0) || any(colorCode >= (int)(1u << gbBits)) ||
            spanCode < 0 || spanCode >= (int)(1u << spanBits) ||
            any(slopeCode < -slopeLimit) || any(slopeCode >= slopeLimit))
#if defined(HDR_LIGHTMAP_MODE4_ONLY)
            return false;
#else
            continue;
#endif

        return true;
    }
#endif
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
#if defined(ENV_DELTA_FIRST)
    uint major, mode, shift, slopeBits;
    int baseCode, spanCode;
    int2 colorCode, slopeCode;
    if (!AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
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
        return;
    }
    uint3 quantizedLow, quantizedHigh;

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
    decodedLow = candidateLow;
    decodedHigh = candidateHigh;
    codeLow = deltaCodesLow;
    codeHigh = deltaCodesHigh;
#else
    const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
    const float3 limit = float3(255.0, 255.0, 127.0);
    uint3 directLow = (uint3)min(floor(low * reciprocal + 0.5), limit);
    uint3 directHigh = (uint3)min(floor(high * reciprocal + 0.5), limit);
    uint3 quantizedLow, quantizedHigh;
    codeLow = AstcHdr4EncodeQ192(directLow | uint3(0u, 0u, 128u), quantizedLow);
    codeHigh = AstcHdr4EncodeQ192(directHigh | uint3(0u, 0u, 128u), quantizedHigh);
    decodedLow = (float3)((quantizedLow & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));
    decodedHigh = (float3)((quantizedHigh & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));

#if !defined(FAST_WIDE_DIRECT)
#if defined(FAST_BRIGHT_DIRECT)
    // Skip delta-mode search when every channel starts above display white.
    if (min(low.r, min(low.g, low.b)) >= 33792.0)
        return;
#endif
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
#endif
#endif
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
#if defined(HDR_LIGHTMAP_CORNERS)
        uint3 code = uint3(AstcHdrQ32Rank(samples.x), AstcHdrQ32Rank((samples.y + samples.z) * 0.5),
                          AstcHdrQ32Rank(samples.w));
        ranks[i] = code.x | (code.y << 5u) | (code.z << 10u);
#else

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
#endif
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
        uint symbol = AstcQuantizeWeight(saturate(dot(centered, direction)), ASTC_QUANT_4, decodedWeight);
        uint symbolSeparate = AstcQuantizePow2Weight(saturate(dot(centered, separate) * separateScale), 3u, 2u,
            decodedSeparate);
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

#if defined(ASTC_DUAL_POST_PRIMARY)
static uint4 g_AstcDualMeta;
#elif defined(ASTC_DUAL_QUEUE_PRIMARY)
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

float3 AstcDualGatePixel(uint2 basePixel, uint index)
{
#if defined(ASTC_DUAL_POST_REFINE)
    return clamp(floor(AstcLoadDualLns(basePixel, index) + 0.5), 0.0, 65535.0);
#else
    return AstcFetchHdr4Rgb(index);
#endif
}

bool AstcFastSampledDualChannel(uint2 basePixel, float3 mean, out uint separateChannel)
{
    static const uint2 positions[4] = { uint2(0,14), uint2(3,13), uint2(12,2), uint2(15,1) };
    float3 sum = 0.0, squared = 0.0, cross = 0.0;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        float3 a = AstcDualGatePixel(basePixel, positions[i].x) - mean;
        float3 b = AstcDualGatePixel(basePixel, positions[i].y) - mean;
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

#if defined(ENV_ANALYTIC_LUMA)
// The source's LNS texels are already in the three-channel fitting space.
// Use their common-mode component to solve a color line.
float EnvironmentDescriptor(float3 value)
{
    return dot(value, 1.0 / 3.0);
}
#endif

uint4 AstcAssembleHdr4Rgb(float3 sumLns, float3 minLns, float3 maxLns
#if defined(ENV_ANALYTIC_LUMA)
    , float3 lumaCross, float lumaSquare, float2 lumaBounds, float3 momentSum, float3 referenceColor
#endif
#if defined(FAST_LOAD_MOMENTS)
    , float3 sumSquare, float3 sumCross
    #if defined(ENV_CENTERED_MOMENT)
    , float3 refOrigin, float3 centeredSum
    #endif
#endif
    )
{
    float3 mean = sumLns * (1.0 / 16.0);
    float3 dualSpan = maxLns - minLns;
    bool wide = max(dualSpan.r, max(dualSpan.g, dualSpan.b)) > 1024.0;
#if defined(ASTC_DUAL_POST_PRIMARY)
    if (wide)
        g_AstcDualMeta = uint4(asuint(mean), 1u);
#elif defined(ASTC_DUAL_QUEUE_PRIMARY) && !defined(HDR_LIGHTMAP)
    uint separateChannel;
#if defined(ENV_DUAL_CHROMA_SCREEN)
    float3 c0 = AstcFetchHdr4Rgb(0u), c1 = AstcFetchHdr4Rgb(3u);
    float3 c2 = AstcFetchHdr4Rgb(12u), c3 = AstcFetchHdr4Rgb(15u);
    float3 chroma0 = c0 - c0.yzx, chroma1 = c1 - c1.yzx;
    float3 chroma2 = c2 - c2.yzx, chroma3 = c3 - c3.yzx;
    float3 chromaRange = max(max(chroma0, chroma1), max(chroma2, chroma3)) -
        min(min(chroma0, chroma1), min(chroma2, chroma3));
    wide = wide && any(chromaRange > max(64.0, 0.12 * max(dualSpan.r, max(dualSpan.g, dualSpan.b))));
#endif
    if (wide && AstcFastSampledDualChannel(0u, mean, separateChannel))
    {
        g_AstcDualChannel = separateChannel + 1u;
        return 0u;
    }
#endif
    float3 low, high;
    float3 spanLns = maxLns - minLns;
    uint major = spanLns.r >= max(spanLns.g, spanLns.b) ? 0u : (spanLns.g >= spanLns.b ? 1u : 2u);
#if defined(ENV_COLOR_EXTREMA)
    low = minLns;
    high = maxLns;
    #if defined(ENV_BOUNDS_SIGN)
    float3 a = AstcFetchHdr4Rgb(0u) - AstcFetchHdr4Rgb(15u);
    float3 b = AstcFetchHdr4Rgb(3u) - AstcFetchHdr4Rgb(12u);
    float3 correlation = a * a[major] + b * b[major];
    low = correlation >= 0.0 ? minLns : maxLns;
    high = correlation >= 0.0 ? maxLns : minLns;
    #endif
    #if defined(ENV_BOUNDS_SHORT)
    low = lerp(low, mean, 0.05);
    high = lerp(high, mean, 0.05);
    #endif
#elif defined(ENV_ANALYTIC_LUMA)
    float center = EnvironmentDescriptor(mean);
#if defined(ENV_REGRESSION_APPROX)
    momentSum = sumLns - referenceColor * 16.0;
#endif
    float centerShift = EnvironmentDescriptor(momentSum) * (1.0 / 16.0);
    float variance = lumaSquare - (16.0 * centerShift) * centerShift;
    float3 slope = (lumaCross - momentSum * centerShift) / max(variance, 1.0);
    #if defined(ENV_LUMA_BOUNDS)
    lumaBounds = float2(EnvironmentDescriptor(minLns), EnvironmentDescriptor(maxLns));
    #endif
    low = clamp(mean + slope * (lumaBounds.x - center), 0.0, 65535.0);
    high = clamp(mean + slope * (lumaBounds.y - center), 0.0, 65535.0);
#else
#if defined(HDR_DOMINANT_AXIS)
#if defined(FAST_LOAD_MOMENTS)
    #if defined(ENV_CENTERED_MOMENT)
    float3 center = centeredSum * (1.0 / 16.0);
    float3 variance3 = sumSquare - centeredSum * center;
    float3 covariance = sumCross - centeredSum.yzx * center.zxy;
#else
    float3 variance3 = sumSquare - sumLns * mean;
    float3 covariance = sumCross - sumLns.yzx * mean.zxy;
#endif
    float variance = variance3[major];
    float3 colR = float3(variance3.r, covariance.b, covariance.g);
    float3 colG = float3(covariance.b, variance3.g, covariance.r);
    float3 colB = float3(covariance.g, covariance.r, variance3.b);
    float3 slope = (major == 0u ? colR : major == 1u ? colG : colB) / max(variance, 1.0);
#if defined(ENV_CENTERED_MOMENT)
    float scalarMean = (center + refOrigin - minLns)[major];
#else
    float scalarMean = mean[major] - minLns[major];
#endif
#else
    float sumScalar = 0.0, sumSquared = 0.0;
    float3 sumCross = 0.0;
#if defined(FAST_HALF_MOMENTS)
    float3 sampledSum = 0.0;
#if defined(ENV_FIT_12)
    // Omit two staggered pairs while retaining the end rows.
    static const uint pairOrder[6] = { 0u, 1u, 2u, 5u, 6u, 7u };
    [unroll] for (uint i = 0u; i < 6u; ++i)
    {
        uint pair = pairOrder[i];
#else
    // Stagger pairs to sample both halves of the tile without repeated channels.
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        uint pair = i * 2u + (i & 1u);
#endif
#else
    [loop] for (uint pair = 0u; pair < 8u; ++pair)
    {
#endif
        uint4 packed = g_AstcPackedBlock[pair];
        float3 first = float3(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u) - minLns;
        float3 second = float3(packed.z & 65535u, packed.z >> 16u, packed.w & 65535u) - minLns;
        float a = first[major], b = second[major];
        sumScalar += a + b;
        sumSquared += a * a + b * b;
        sumCross += a * first + b * second;
#if defined(FAST_HALF_MOMENTS)
        sampledSum += first + second;
#endif
    }
#if defined(FAST_HALF_MOMENTS)
    // Use the sampled mean for covariance and the full mean to center endpoints.
#if defined(ENV_FIT_12)
    const float inverseSamples = 1.0 / 12.0;
#else
    const float inverseSamples = 0.125;
#endif
    float sampledMean = sumScalar * inverseSamples;
    float3 d = mean - minLns;
    float scalarMean = d[major];
    float variance = sumSquared - sumScalar * sampledMean;
    float3 slope = (sumCross - sumScalar * sampledSum * inverseSamples) / max(variance, 1.0);
#else
    float scalarMean = sumScalar * (1.0 / 16.0);
    float3 centeredMean = mean - minLns;
    float variance = sumSquared - sumScalar * scalarMean;
    float3 slope = (sumCross - sumScalar * centeredMean) / max(variance, 1.0);
#endif
#endif
    low = clamp(mean - slope * scalarMean, 0.0, 65535.0);
    high = clamp(low + slope * spanLns[major], 0.0, 65535.0);
#else
    low = high = AstcFetchHdr4Rgb(0u);
    [loop] for (uint pair = 0u; pair < 8u; ++pair)
    {
        uint4 packed = g_AstcPackedBlock[pair];
        float3 first = float3(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u);
        float3 second = float3(packed.z & 65535u, packed.z >> 16u, packed.w & 65535u);
        float3 pairMin = first[major] <= second[major] ? first : second;
        float3 pairMax = first[major] >= second[major] ? first : second;
        low = pairMin[major] < low[major] ? pairMin : low;
        high = pairMax[major] > high[major] ? pairMax : high;
    }
#endif
#endif
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

#if !defined(ENV_ALL_Q192)
    // Within half an LNS exponent interval, endpoint precision dominates
    // the difference between Q12 and Q16 weights.
    float3 span = maxLns - minLns;
#if !defined(HDR_LIGHTMAP) && !defined(HDR_FORCE_SPARSE)
#if defined(ENV_KEEP_256)
    const float narrowLimit = 256.0;
#elif defined(ENV_KEEP_512)
    const float narrowLimit = 512.0;
#else
    const float narrowLimit = 1024.0;
#endif
    if (max(span.r, max(span.g, span.b)) <= narrowLimit)
#endif
    {
        float3 decodedLow, decodedHigh;
        AstcHdr4QuantizeQ256(low, high, decodedLow, decodedHigh);
        float3 delta = decodedHigh - decodedLow;
        float lengthSquared = dot(delta, delta);
        float3 projection = delta * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
        float offset = -dot(decodedLow, projection);
        uint4 block;
#if !defined(ENV_NO_SPARSE_Q32)
#if defined(HDR_FORCE_SPARSE)
        if (true)
#else
        if (max(span.r, max(span.g, span.b)) <= 224.0)
#endif
            block = AstcPackHdr4SparseQ32(projection, offset);
        else
#endif
        {
            block = AstcPackHdr4Q12Weights(projection, offset);
            block.x |= 0x251u;
        }
        block.x |= 11u << 13u;
        [unroll] for (uint c = 0u; c < 6u; ++c)
            AstcWriteBits128(block, 17u + 8u * c, 8u, g_AstcHdrWork[c].x);
        return block;
    }

#endif
#if !defined(HDR_LIGHTMAP) && !defined(HDR_FORCE_SPARSE)
#if defined(ENV_WIDE_Q12)
    {
    float3 decodedLow, decodedHigh;
    AstcHdr4QuantizeQ256(low, high, decodedLow, decodedHigh);
    float3 delta = decodedHigh - decodedLow;
    float lengthSquared = dot(delta, delta);
    float3 projection = delta * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
    uint4 result = AstcPackHdr4Q12Weights(projection, -dot(decodedLow, projection));
    uint a = g_AstcHdrWork[0].x, b = g_AstcHdrWork[1].x, c = g_AstcHdrWork[2].x;
    uint d = g_AstcHdrWork[3].x, e = g_AstcHdrWork[4].x, f = g_AstcHdrWork[5].x;
    result.x |= 0x251u | (11u << 13u) | (a << 17u) | (b << 25u);
    result.y = (b >> 7u) | (c << 1u) | (d << 9u) | (e << 17u) | (f << 25u);
    result.z |= f >> 7u;
    return result;
    }
#endif
    float3 quantizedLow, quantizedHigh;
#if defined(HDR_ENVIRONMENT_Q8)
    AstcHdr4QuantizeQ256(low, high, quantizedLow, quantizedHigh);
    float3 delta = quantizedHigh - quantizedLow;
    float lengthSquared = dot(delta, delta);
    float3 projection = delta * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
    float offset = -dot(quantizedLow, projection);
    uint firstBits = 0u, lastBits = 0u;
    [loop] for (uint pair = 0u; pair < 8u; ++pair)
    {
        uint4 packed = g_AstcPackedBlock[pair];
        float3 first = float3(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u);
        float3 last = float3(packed.z & 65535u, packed.z >> 16u, packed.w & 65535u);
        float2 scaled = saturate(float2(dot(first, projection), dot(last, projection)) + offset) * 64.0;
        uint2 rank = (uint2)(scaled > 4.5) + (uint2)(scaled > 13.5) + (uint2)(scaled > 22.5) +
            (uint2)(scaled >= 32.0) + (uint2)(scaled > 41.5) + (uint2)(scaled > 50.5) + (uint2)(scaled > 59.5);
        uint codes = rank.x | (rank.y << 3u);
        if (pair < 5u)
            firstBits |= codes << (pair * 6u);
        else if (pair == 5u)
        {
            firstBits |= codes << 30u;
            lastBits = codes >> 2u;
        }
        else
            lastBits |= codes << (pair * 6u - 32u);
    }
    uint4 output = uint4(0x053u | (11u << 13u), 0u, reversebits(lastBits), reversebits(firstBits));
    [unroll] for (uint component = 0u; component < 6u; ++component)
        AstcWriteBits128(output, 17u + 8u * component, 8u, g_AstcHdrWork[component].x);
    return output;
#else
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
#if defined(ENV_ANALYTIC_RANK)
    float d0 = EnvironmentDescriptor(quantizedLow);
    float width = EnvironmentDescriptor(direction);
    float lumaScale = abs(width) > 1.0 ? rcp(width) : 0.0;
    float lumaBias = -d0 * lumaScale;
    #if defined(ENV_ANALYTIC_GUARD)
    float lumaSafe = abs(width) >= 0.52 * max(abs(direction.r), max(abs(direction.g), abs(direction.b)));
    #else
    const bool lumaSafe = true;
    #endif
#endif
    uint lowWeightBits = 0u, highWeightBits = 0u;
#if defined(FAST_Q16_THRESHOLDS)
    #if defined(FAST_UNROLL_CYCLES)
    [unroll]
    #else
    [loop]
    #endif
    for (uint pair = 0u; pair < 8u; ++pair)
    {
        uint4 packed = g_AstcPackedBlock[pair];
        float3 lo = float3(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u);
        float3 hi = float3(packed.z & 65535u, packed.z >> 16u, packed.w & 65535u);
        float2 t;
#if defined(ENV_ANALYTIC_RANK)
        if (lumaSafe)
            t = saturate((float2)(uint2(packed.y, packed.w) >> 16u) * lumaScale + lumaBias) * 64.0;
        else
#endif
            t = saturate(float2(dot(lo, projectionAxis), dot(hi, projectionAxis)) + bias) * 64.0;
        uint2 upper = (uint2)(t >= 32.0);
        float2 folded = min(t, 64.0 - t);
    #if defined(FAST_Q16_ARITHMETIC)
        uint2 rank = min((uint2)((folded + 2.0) * 0.25), 7u);
        float2 top = (float2)rank * 4.0 - 2.0 + (float2)(rank >= 4u) * 0.5 + (float2)(rank >= 5u) * 0.5;
        rank -= (uint2)(folded <= top);
    #else
        uint2 rank = (uint2)(folded > 2.0) + (uint2)(folded > 6.0) + (uint2)(folded > 10.0) +
            (uint2)(folded > 14.5) + (uint2)(folded > 19.0) + (uint2)(folded > 23.0) + (uint2)(folded > 27.0);
    #endif
        rank ^= upper * 15u;
        uint duo = (rank.y << 4u) | rank.x;
        uint shift = (pair & 3u) * 8u;
        if (pair < 4u)
            lowWeightBits |= duo << shift;
        else
            highWeightBits |= duo << shift;
    }
#else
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

#endif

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
#if defined(ENV_PACKED_Q192)
    block.x |= (packed.x << 17u) | (packed.y << 25u);
    block.y = (packed.y >> 7u) | (packed.z << 1u) | (packed.w << 8u) |
        (((penultimate & 63u) | ((firstTrits >> 1u) & 64u)) << 16u) |
        (((last & 63u) | ((lastTrit & 3u) << 6u)) << 23u);
#else
    AstcWriteBits128(block, 17u, 8u, packed.x);
    AstcWriteBits128(block, 25u, 8u, packed.y);
    AstcWriteBits128(block, 33u, 7u, packed.z);
    AstcWriteBits128(block, 40u, 8u, packed.w);
    AstcWriteBits128(block, 48u, 7u, (penultimate & 63u) | (((firstTrits >> 7u) & 1u) << 6u));
    AstcWriteBits128(block, 55u, 8u, (last & 63u) | ((lastTrit & 3u) << 6u));
#endif
    return block;
#endif
#endif
}

#if defined(ENV_HDR_GATHER)

SamplerState astc_point_clamp_sampler;

void LoadHdrEnvironmentGather(uint2 basePixel, out float4 pixels[16])
{
    float2 texel = rcp(float2(_AstcSrcWidth, _AstcSrcHeight));
    [unroll] for (uint row = 0u; row < 4u; row += 2u)
    {
        [unroll] for (uint col = 0u; col < 4u; col += 2u)
        {
            float2 uv = (float2(basePixel) + float2(col + 1u, row + 1u)) * texel;
            float4 r = _AstcSourceTex.GatherRed(astc_point_clamp_sampler, uv);
            float4 g = _AstcSourceTex.GatherGreen(astc_point_clamp_sampler, uv);
            float4 b = _AstcSourceTex.GatherBlue(astc_point_clamp_sampler, uv);
            float4 a = _AstcMode == ASTC_MODE_HDR_RGB ? 1.0 : _AstcSourceTex.GatherAlpha(astc_point_clamp_sampler, uv);
            uint offset = 4u * row + col;
            pixels[offset] = float4(r.w, g.w, b.w, a.w);
            pixels[offset + 1u] = float4(r.z, g.z, b.z, a.z);
            pixels[offset + 4u] = float4(r.x, g.x, b.x, a.x);
            pixels[offset + 5u] = float4(r.y, g.y, b.y, a.y);
        }
    }
}
#endif
uint4 AstcEncodeHdrFast4x4(uint2 basePixel)
{
    float4 firstColor = 0.0;
    float4 minColor = 65504.0;
    float4 maxColor = 0.0;
    float3 sumLns = 0.0;
    float3 minLns = 65535.0;
    float3 maxLns = 0.0;
    uint2 viewportEnd = uint2(_AstcSrcWidth, _AstcSrcHeight) - 1u;
#if defined(ENV_ANALYTIC_LUMA)
    float3 lumaCross = 0.0;
    float lumaSquare = 0.0;
    float2 lumaBounds = float2(65535.0, 0.0);
    float3 referenceColor = 0.0;
    float3 momentSum = 0.0;
#endif
#if defined(FAST_PAIR_LOAD)
    #if defined(ENV_HDR_GATHER)
    float4 gathered[16];
    LoadHdrEnvironmentGather(basePixel, gathered);
    #endif
    #if defined(FAST_LOAD_MOMENTS)
    float3 sumSquare = 0.0, sumCross = 0.0;
    #if defined(ENV_CENTERED_MOMENT)
    float3 refOrigin = 0.0, centeredSum = 0.0;
    #endif
    #endif
    #if defined(FAST_UNROLL_CYCLES)
    [unroll]
    #else
    [loop]
    #endif
    for (uint pair = 0u; pair < 8u; ++pair)
    {
#if defined(ENV_HDR_GATHER)
        float4 a = gathered[pair * 2u];
        float4 b = gathered[pair * 2u + 1u];
#else
        uint2 pos = basePixel + uint2((pair & 1u) * 2u, pair >> 1u);
        float4 a = _AstcSourceTex.Load(int3(min(pos, viewportEnd), _AstcMipLevel));
        float4 b = _AstcSourceTex.Load(int3(min(pos + uint2(1, 0), viewportEnd), _AstcMipLevel));
#endif
        a = ((a > 0.0) ? min(a, 65504.0) : 0.0);
        b = ((b > 0.0) ? min(b, 65504.0) : 0.0);
        if (pair == 0u)
            firstColor = a;
        minColor = min(minColor, min(a, b));
        maxColor = max(maxColor, max(a, b));
        float3 p = AstcHdr4RgbToLns(a.rgb);
        float3 q = AstcHdr4RgbToLns(b.rgb);
        g_AstcPackedBlock[pair] = uint4(AstcPackRgba16(float4(p, 0.0)), AstcPackRgba16(float4(q, 0.0)));
        sumLns += p + q;
#if defined(ENV_ANALYTIC_LUMA)
        float u = EnvironmentDescriptor(p), v = EnvironmentDescriptor(q);
        if (pair == 0u)
            referenceColor = p;
        float deltaU = u - EnvironmentDescriptor(referenceColor);
        float deltaV = v - EnvironmentDescriptor(referenceColor);
        float3 x = p - referenceColor, y = q - referenceColor;
    #if !defined(ENV_REGRESSION_APPROX)
        momentSum += x + y;
    #endif
        lumaCross += x * deltaU + y * deltaV;
        lumaSquare += deltaU * deltaU + deltaV * deltaV;
    #if !defined(ENV_LUMA_BOUNDS)
        lumaBounds.x = min(lumaBounds.x, min(u, v));
        lumaBounds.y = max(lumaBounds.y, max(u, v));
    #endif
    #if defined(ENV_ANALYTIC_RANK)
        g_AstcPackedBlock[pair].y |= (uint)floor(u + 0.5) << 16u;
        g_AstcPackedBlock[pair].w |= (uint)floor(v + 0.5) << 16u;
    #endif
#endif
    #if defined(FAST_LOAD_MOMENTS)
    #if defined(ENV_CENTERED_MOMENT)
        if (pair == 0u)
            refOrigin = floor(p + 0.5);
        p = floor(p + 0.5) - refOrigin;
        q = floor(q + 0.5) - refOrigin;
        centeredSum += p + q;
    #endif
        sumSquare += p * p + q * q;
        sumCross += p.yzx * p.zxy + q.yzx * q.zxy;
    #endif
    }
#else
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

#endif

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
#if defined(HDR_BLOCK_FALLBACK)
    if (any(maxLns - minLns > 1024.0))
        return 0u;
#endif
    if (opaque)
        return AstcAssembleHdr4Rgb(sumLns, minLns, maxLns
#if defined(ENV_ANALYTIC_LUMA)
            , lumaCross, lumaSquare, lumaBounds, momentSum, referenceColor
#endif
#if defined(FAST_LOAD_MOMENTS)
            , sumSquare, sumCross
    #if defined(ENV_CENTERED_MOMENT)
            , refOrigin, centeredSum
    #endif
#endif
        );

#if defined(ASTC_HDR_FAST_OPAQUE_ONLY)
    g_AstcDualChannel = 4u;
    return 0u;
#else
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
#endif
}

#endif

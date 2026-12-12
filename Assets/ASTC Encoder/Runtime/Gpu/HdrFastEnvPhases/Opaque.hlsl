#ifndef ASTC_GPU_HDR_FAST4X4_HLSL
#define ASTC_GPU_HDR_FAST4X4_HLSL

float3 AstcFetchHdr4Rgb(uint index)
{
    uint4 pair = g_AstcPackedBlock[index >> 1u];
    uint2 pixel = ((index & 1u) == 0u) ? pair.xy : pair.zw;
    return float3(pixel.x & 0xFFFFu, pixel.x >> 16u, pixel.y & 0xFFFFu);
}

#if defined(HDR_HALF_SOURCE)
float3 AstcHdr4RgbToLnsFast(float3 color)
{
    float3 v = max(color, 3.0517578125e-5);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    float3 hump1 = min(min(f * (2048.0 / 3.0) + 1.0, 129.0), 410.6 - f * 409.6);
    return e * 2048.0 + hump1;
}

float3 AstcHdr4RgbToLns(float3 color)
{
    return AstcHdr4RgbToLnsFast(color);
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

uint AstcPackQ12Group5(uint a, uint b, uint c, uint d, uint e)
{
    uint trits = AstcPack5Trits(a >> 2u, b >> 2u, c >> 2u, d >> 2u, e >> 2u);
    return (a & 3u) | ((trits & 3u) << 2u)
         | ((b & 3u) << 4u) | ((trits & 12u) << 4u)
         | ((c & 3u) << 8u) | ((trits & 16u) << 6u)
         | ((d & 3u) << 11u) | ((trits & 96u) << 8u)
         | ((e & 3u) << 15u) | ((trits & 128u) << 10u);
}

uint4 AstcPackQ12Codes16(uint4 c0, uint4 c1, uint4 c2, uint4 c3)
{
    uint g0 = AstcPackQ12Group5(c0.x, c0.y, c0.z, c0.w, c1.x);
    uint g1 = AstcPackQ12Group5(c1.y, c1.z, c1.w, c2.x, c2.y);
    uint g2 = AstcPackQ12Group5(c2.z, c2.w, c3.x, c3.y, c3.z);
    uint tail = c3.w;
    uint lo = g0 | (g1 << 18u);
    uint hi = (g1 >> 14u) | (g2 << 4u) | (tail << 22u);
    return uint4(0u, 0u, reversebits(hi), reversebits(lo));
}

uint4 AstcPackHdr4Q12Weights(float3 projection, float offset)
{
    uint4 c0, c1, c2, c3;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        c0[i] = AstcHdr4Q12Weight(i, projection, offset);
        c1[i] = AstcHdr4Q12Weight(4u + i, projection, offset);
        c2[i] = AstcHdr4Q12Weight(8u + i, projection, offset);
        c3[i] = AstcHdr4Q12Weight(12u + i, projection, offset);
    }
    return AstcPackQ12Codes16(c0, c1, c2, c3);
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
    [branch] if (!AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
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
    [branch] if (!AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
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
    [branch] if (!AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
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
    float bestResidual = max(1.0, variance.r + variance.g + variance.b) * 0.10;
    separateChannel = 3u;
    {
        bool gLead = variance.g >= variance.b;
        float vLead = gLead ? variance.g : variance.b;
        float vPart = gLead ? variance.b : variance.g;
        float inv = rcp(max(1.0, vLead));
        float sepCov = gLead ? covariance.b : covariance.g;
        float imp = max(0.0, variance.r - sepCov * sepCov * inv) -
                    max(0.0, vPart - covariance.r * covariance.r * inv);
        if (imp > bestResidual) { bestResidual = imp; separateChannel = 0u; }
    }
    {
        bool rLead = variance.r >= variance.b;
        float vLead = rLead ? variance.r : variance.b;
        float vPart = rLead ? variance.b : variance.r;
        float inv = rcp(max(1.0, vLead));
        float sepCov = rLead ? covariance.b : covariance.r;
        float imp = max(0.0, variance.g - sepCov * sepCov * inv) -
                    max(0.0, vPart - covariance.g * covariance.g * inv);
        if (imp > bestResidual) { bestResidual = imp; separateChannel = 1u; }
    }
    {
        bool rLead = variance.r >= variance.g;
        float vLead = rLead ? variance.r : variance.g;
        float vPart = rLead ? variance.g : variance.r;
        float inv = rcp(max(1.0, vLead));
        float sepCov = rLead ? covariance.g : covariance.r;
        float imp = max(0.0, variance.b - sepCov * sepCov * inv) -
                    max(0.0, vPart - covariance.b * covariance.b * inv);
        if (imp > bestResidual) { bestResidual = imp; separateChannel = 2u; }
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
        uint a = g_AstcHdrWork[0].x, b = g_AstcHdrWork[1].x, c = g_AstcHdrWork[2].x;
        uint d = g_AstcHdrWork[3].x, e = g_AstcHdrWork[4].x, f = g_AstcHdrWork[5].x;
        block.x |= (11u << 13u) | (a << 17u) | (b << 25u);
        block.y = (b >> 7u) | (c << 1u) | (d << 9u) | (e << 17u) | (f << 25u);
        block.z |= f >> 7u;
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
#if (defined(ENV_SINGLE_ENTRY) || defined(ENV_MIXED_ENTRY)) && defined(ENV_ANALYTIC_LUMA) && defined(ENV_ANALYTIC_RANK) && defined(FAST_PAIR_LOAD) && defined(ASTC_DUAL_QUEUE_PRIMARY) && !defined(HDR_LIGHTMAP)
void AstcPackHdrRgbDeltaReg(uint majcomp, uint modeval, uint a, uint b0, uint b1, uint c, uint d0, uint d1,
    out uint3 epLo, out uint3 epHi)
{
    uint ohmod = 1u << modeval;
    uint bit0 = ((ohmod & 0xA4u) != 0u ? (a >> 9u) : (b0 >> 6u)) & 1u;
    uint bit1 = ((ohmod & 0xA0u) != 0u ? (a >> 10u) : ((ohmod & 0x04u) != 0u ? (c >> 6u) : (b1 >> 6u))) & 1u;
    uint bit2 = ((ohmod & 0x05u) != 0u ? (d0 >> 6u) : ((ohmod & 0x12u) != 0u ? (b0 >> 7u) : ((ohmod & 0x08u) != 0u ? (a >> 9u) : ((ohmod & 0x20u) != 0u ? (c >> 7u) : (a >> 11u))))) & 1u;
    uint bit3 = ((ohmod & 0x05u) != 0u ? (d1 >> 6u) : ((ohmod & 0x12u) != 0u ? (b1 >> 7u) : (c >> 6u))) & 1u;
    uint bit4 = ((ohmod & 0x50u) != 0u ? (a >> 9u) : (d0 >> 5u)) & 1u;
    uint bit5 = ((ohmod & 0x50u) != 0u ? (a >> 10u) : (d1 >> 5u)) & 1u;
    uint v0 = a & 0xFFu;
    uint v1 = ((modeval & 1u) << 7u) | (((a >> 8u) & 1u) << 6u) | (c & 0x3Fu);
    uint v2 = (((modeval >> 1u) & 1u) << 7u) | (bit0 << 6u) | (b0 & 0x3Fu);
    uint v3 = (((modeval >> 2u) & 1u) << 7u) | (bit1 << 6u) | (b1 & 0x3Fu);
    uint v4 = ((majcomp & 1u) << 7u) | (bit2 << 6u) | (bit4 << 5u) | (d0 & 0x1Fu);
    uint v5 = (((majcomp >> 1u) & 1u) << 7u) | (bit3 << 6u) | (bit5 << 5u) | (d1 & 0x1Fu);
    epLo = uint3(v0, v2, v4);
    epHi = uint3(v1, v3, v5);
}

void AstcHdr4QuantizeQ256Reg(float3 low, float3 high, out float3 decodedLow, out float3 decodedHigh,
    out uint3 epLo, out uint3 epHi)
{
    uint major, mode, shift, slopeBits;
    int baseCode, spanCode;
    int2 colorCode, slopeCode;
    [branch] if (AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
    {
        int3 reconstructedHigh = baseCode - int3(0, colorCode);
        int3 reconstructedLow = reconstructedHigh - spanCode - int3(0, slopeCode);
        int stepLns = (int)(16u << shift);
        float3 candidateLow = (float3)clamp(reconstructedLow * stepLns, 0, 65520);
        float3 candidateHigh = (float3)clamp(reconstructedHigh * stepLns, 0, 65520);
        decodedLow = major == 0u ? candidateLow : major == 1u ? candidateLow.grb : candidateLow.bgr;
        decodedHigh = major == 0u ? candidateHigh : major == 1u ? candidateHigh.grb : candidateHigh.bgr;
        uint slopeMask = (1u << slopeBits) - 1u;
        AstcPackHdrRgbDeltaReg(major, mode, (uint)baseCode, (uint)colorCode.x, (uint)colorCode.y,
            (uint)spanCode, (uint)slopeCode.x & slopeMask, (uint)slopeCode.y & slopeMask, epLo, epHi);
    }
    else
    {
        uint3 directLow = (uint3)min(low * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5,
            float3(255.0, 255.0, 127.0));
        uint3 directHigh = (uint3)min(high * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5,
            float3(255.0, 255.0, 127.0));
        decodedLow = (float3)(directLow << uint3(8u, 8u, 9u));
        decodedHigh = (float3)(directHigh << uint3(8u, 8u, 9u));
        epLo = uint3(directLow.r, directLow.g, directLow.b | 128u);
        epHi = uint3(directHigh.r, directHigh.g, directHigh.b | 128u);
    }
}

#if defined(FAST_HDR_ULTRA) && defined(ENV_MIXED_ENTRY)
void AstcHdr4QuantizeQ256LumaFast(float3 low, float3 high, out float d0, out float d1,
    out uint3 epLo, out uint3 epHi)
{
    int3 e0 = (int3)min(low * (1.0 / 16.0) + 0.5, 4095.0);
    int3 e1 = (int3)min(high * (1.0 / 16.0) + 0.5, 4095.0);
    uint major = (e1.g >= max(e1.r, e1.b)) ? 1u : (e1.b > max(e1.r, e1.g)) ? 2u : 0u;
    int3 ea = major == 0u ? e0 : major == 1u ? e0.grb : e0.bgr;
    int3 eb = major == 0u ? e1 : major == 1u ? e1.grb : e1.bgr;
    int base = eb.r;
    int2 colorDelta = base - eb.gb;
    int span = base - ea.r;
    int2 slope = (ea.r - ea.gb) - colorDelta;
    int colorMax = max(colorDelta.x, colorDelta.y);
    int slopeMin = min(slope.x, slope.y);
    int slopeMax = max(slope.x, slope.y);
    bool validOrder = max(e1.r, max(e1.g, e1.b)) >= max(e0.r, max(e0.g, e0.b)) && span >= 0;
    bool use4 = validOrder && colorMax <= 510 && span <= 126 && slopeMin >= -33 && slopeMax <= 30;
    bool use2 = validOrder && !use4 && colorMax <= 253 && span <= 509 && slopeMin >= -258 && slopeMax <= 253;
    [branch] if (use4 || use2)
    {
        uint shift = use4 ? 1u : 2u;
        int rounding = use4 ? 1 : 2;
        int baseCode = min(use4 ? 2047 : 1023, (base + rounding) >> (int)shift);
        int2 colorCode = (colorDelta + rounding) >> (int)shift;
        int spanCode = (span + rounding) >> (int)shift;
        int2 slopeCode = (slope + rounding) >> (int)shift;

        int3 re1 = clamp(int3(baseCode, baseCode - colorCode.x, baseCode - colorCode.y) << shift, 0, 4095);
        int3 re0 = clamp(int3(baseCode - spanCode, baseCode - colorCode.x - spanCode - slopeCode.x,
            baseCode - colorCode.y - spanCode - slopeCode.y) << shift, 0, 4095);
        d0 = (float)(re0.x + re0.y + re0.z) * 16.0;
        d1 = (float)(re1.x + re1.y + re1.z) * 16.0;

        uint a = (uint)baseCode, b0 = (uint)colorCode.x, b1 = (uint)colorCode.y;
        uint c = (uint)spanCode, d0u = (uint)slopeCode.x, d1u = (uint)slopeCode.y;
        epLo = uint3(
            a & 255u,
            use4 ? (b0 & 127u) : (128u | ((a >> 3u) & 64u) | (b0 & 63u)),
            ((major & 1u) << 7u) | (use4 ? (((b0 >> 1u) & 64u) | ((a >> 4u) & 32u) | (d0u & 31u)) : (d0u & 127u)));
        epHi = uint3(
            ((a >> 2u) & 64u) | (c & 63u),
            use4 ? (128u | (b1 & 127u)) : ((c & 64u) | (b1 & 63u)),
            ((major << 6u) & 128u) | (use4 ? (((b1 >> 1u) & 64u) | ((a >> 5u) & 32u) | (d1u & 31u)) : (d1u & 127u)));
    }
    else
    {
        uint3 directLow = (uint3)min(low * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5,
            float3(255.0, 255.0, 127.0));
        uint3 directHigh = (uint3)min(high * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5,
            float3(255.0, 255.0, 127.0));
        float3 decodedLow = (float3)(directLow << uint3(8u, 8u, 9u));
        float3 decodedHigh = (float3)(directHigh << uint3(8u, 8u, 9u));
        d0 = decodedLow.r + decodedLow.g + decodedLow.b;
        d1 = decodedHigh.r + decodedHigh.g + decodedHigh.b;
        epLo = uint3(directLow.r, directLow.g, directLow.b | 128u);
        epHi = uint3(directHigh.r, directHigh.g, directHigh.b | 128u);
    }
}
#endif

#if defined(ENV_SINGLE_ENTRY)
void AstcHdr4QuantizeQ192Luma(float3 low, float3 high, out float d0, out float d1,
    out uint3 codeLow, out uint3 codeHigh)
{
#if defined(FAST_HDR_ULTRA)
    int3 e0 = (int3)min(low * (1.0 / 16.0) + 0.5, 4095.0);
    int3 e1 = (int3)min(high * (1.0 / 16.0) + 0.5, 4095.0);
    uint major = (e1.g >= max(e1.r, e1.b)) ? 1u : (e1.b > max(e1.r, e1.g)) ? 2u : 0u;
    int3 ea = major == 0u ? e0 : major == 1u ? e0.grb : e0.bgr;
    int3 eb = major == 0u ? e1 : major == 1u ? e1.grb : e1.bgr;
    int base = eb.r;
    int2 colorDelta = base - eb.gb;
    int span = base - ea.r;
    int2 slope = (ea.r - ea.gb) - colorDelta;
    int colorMax = max(colorDelta.x, colorDelta.y);
    int slopeMin = min(slope.x, slope.y);
    int slopeMax = max(slope.x, slope.y);
    bool validOrder = max(e1.r, max(e1.g, e1.b)) >= max(e0.r, max(e0.g, e0.b)) && span >= 0;
    bool use5 = validOrder && colorMax <= 126 && span <= 510 && slopeMin >= -65 && slopeMax <= 62;
    bool use2 = validOrder && !use5 && colorMax <= 253 && span <= 509 && slopeMin >= -258 && slopeMax <= 253;
    [branch] if (!(use5 || use2))
    {
        const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
        const float3 limit = float3(255.0, 255.0, 127.0);
        uint3 directLow = (uint3)min(low * reciprocal + 0.5, limit);
        uint3 directHigh = (uint3)min(high * reciprocal + 0.5, limit);
        uint3 quantizedLow, quantizedHigh;
        codeLow = AstcHdr4EncodeQ192(directLow | uint3(0u, 0u, 128u), quantizedLow);
        codeHigh = AstcHdr4EncodeQ192(directHigh | uint3(0u, 0u, 128u), quantizedHigh);
        float3 decodedLow = (float3)((quantizedLow & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));
        float3 decodedHigh = (float3)((quantizedHigh & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));
        d0 = decodedLow.r + decodedLow.g + decodedLow.b;
        d1 = decodedHigh.r + decodedHigh.g + decodedHigh.b;
        return;
    }

    uint shift = use5 ? 1u : 2u;
    int rounding = use5 ? 1 : 2;
    int baseCode = min(use5 ? 2047 : 1023, (base + rounding) >> (int)shift);
    int2 colorCode = (colorDelta + rounding) >> (int)shift;
    int spanCode = (span + rounding) >> (int)shift;
    int2 slopeCode = (slope + rounding) >> (int)shift;

    uint a = (uint)baseCode, b0 = (uint)colorCode.x, b1 = (uint)colorCode.y;
    uint c = (uint)spanCode, d0u = (uint)slopeCode.x, d1u = (uint)slopeCode.y;
    uint3 packedLow = uint3(
        a & 255u,
        (use5 ? 0u : 128u) | ((a >> 3u) & 64u) | (b0 & 63u),
        ((major & 1u) << 7u) | (use5 ? (((c >> 1u) & 64u) | (d0u & 63u)) : (d0u & 127u)));
    uint3 packedHigh = uint3(
        (use5 ? 128u : 0u) | ((a >> 2u) & 64u) | (c & 63u),
        (use5 ? (128u | ((a >> 4u) & 64u)) : (c & 64u)) | (b1 & 63u),
        ((major << 6u) & 128u) | (use5 ? ((c & 64u) | (d1u & 63u)) : (d1u & 127u)));

    uint3 quantizedLow, quantizedHigh;
    codeLow = AstcHdr4EncodeQ192(packedLow, quantizedLow);
    codeHigh = AstcHdr4EncodeQ192(packedHigh, quantizedHigh);
    int qa = (baseCode & ~3) | (int)(quantizedLow.x & 3u);
    int qc = (spanCode & ~3) | (int)(quantizedHigh.x & 3u);
    int qb0 = (colorCode.x & ~3) | (int)(quantizedLow.y & 3u);
    int qb1 = (colorCode.y & ~3) | (int)(quantizedHigh.y & 3u);
    int qd0 = (slopeCode.x & ~3) | (int)(quantizedLow.z & 3u);
    int qd1 = (slopeCode.y & ~3) | (int)(quantizedHigh.z & 3u);
    int3 re1 = clamp(int3(qa, qa - qb0, qa - qb1) << shift, 0, 4095);
    int3 re0 = clamp(int3(qa - qc, qa - qb0 - qc - qd0, qa - qb1 - qc - qd1) << shift, 0, 4095);
    d0 = (float)(re0.x + re0.y + re0.z) * 16.0;
    d1 = (float)(re1.x + re1.y + re1.z) * 16.0;
#else
    uint major, mode, shift, slopeBits;
    int baseCode, spanCode;
    int2 colorCode, slopeCode;
    [branch] if (!AstcHdr4FindDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
    {
        const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
        const float3 limit = float3(255.0, 255.0, 127.0);
        uint3 directLow = (uint3)min(low * reciprocal + 0.5, limit);
        uint3 directHigh = (uint3)min(high * reciprocal + 0.5, limit);
        uint3 quantizedLow, quantizedHigh;
        codeLow = AstcHdr4EncodeQ192(directLow | uint3(0u, 0u, 128u), quantizedLow);
        codeHigh = AstcHdr4EncodeQ192(directHigh | uint3(0u, 0u, 128u), quantizedHigh);
        float3 decodedLow = (float3)((quantizedLow & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));
        float3 decodedHigh = (float3)((quantizedHigh & uint3(255u, 255u, 127u)) << uint3(8u, 8u, 9u));
        d0 = decodedLow.r + decodedLow.g + decodedLow.b;
        d1 = decodedHigh.r + decodedHigh.g + decodedHigh.b;
        return;
    }

    uint slopeMask = (1u << slopeBits) - 1u;
    uint3 packedLow, packedHigh, quantizedLow, quantizedHigh;
    AstcPackHdrRgbDeltaReg(major, mode, (uint)baseCode, (uint)colorCode.x, (uint)colorCode.y,
        (uint)spanCode, (uint)slopeCode.x & slopeMask, (uint)slopeCode.y & slopeMask, packedLow, packedHigh);
    codeLow = AstcHdr4EncodeQ192(packedLow, quantizedLow);
    codeHigh = AstcHdr4EncodeQ192(packedHigh, quantizedHigh);
    int qa = (baseCode & ~3) | (int)(quantizedLow.x & 3u);
    int qc = (spanCode & ~3) | (int)(quantizedHigh.x & 3u);
    int qb0 = (colorCode.x & ~3) | (int)(quantizedLow.y & 3u);
    int qb1 = (colorCode.y & ~3) | (int)(quantizedHigh.y & 3u);
    int qd0 = (slopeCode.x & ~3) | (int)(quantizedLow.z & 3u);
    int qd1 = (slopeCode.y & ~3) | (int)(quantizedHigh.z & 3u);
    int3 e1 = clamp(int3(qa, qa - qb0, qa - qb1) << shift, 0, 4095);
    int3 e0 = clamp(int3(qa - qc, qa - qb0 - qc - qd0, qa - qb1 - qc - qd1) << shift, 0, 4095);
    d0 = (float)(e0.x + e0.y + e0.z) * 16.0;
    d1 = (float)(e1.x + e1.y + e1.z) * 16.0;
#endif
}

uint AstcPackQ16QuadBits(float4 du4, float lumaScale, float lumaBias)
{
#if defined(FAST_HDR_ULTRA)
    uint4 rank = (uint4)(saturate(du4 * lumaScale + lumaBias) * 15.0 + 0.5);
#else
    float4 t = saturate(du4 * lumaScale + lumaBias);
    uint4 upper = (uint4)(t >= 0.5);
    float4 folded = min(t, 1.0 - t);
    uint4 rank = min((uint4)(folded * 15.2 + 0.56), 7u) ^ (upper * 15u);
#endif
    return rank.w | (rank.z << 4u) | (rank.x << 16u) | (rank.y << 20u);
}
#else
uint4 AstcQuantizeQ12UnitQuad(float4 t)
{
    uint4 upper = (uint4)(t >= 0.5);
    float4 folded = min(t, 1.0 - t);
    uint4 reflected = min((uint4)(folded * (64.0 / 5.75) + (3.25 / 5.75)), 5u);
    return reflected * 4u - (uint4)(reflected >= 3u) * 10u + upper;
}
#endif

SamplerState sampler_AstcSourceTex;

float AstcEnvMin4(float4 v)
{
    float2 m = min(v.xy, v.zw);
    return min(m.x, m.y);
}

float AstcEnvMax4(float4 v)
{
    float2 m = max(v.xy, v.zw);
    return max(m.x, m.y);
}

float4 AstcEnvLns4(float4 c)
{
    float4 e0 = (float4)asuint(max(c, 3.0517578125e-5)) * (1.0 / 8388608.0);
    float4 f = frac(e0);
#if defined(FAST_HDR_ULTRA)
    return f * (489.2870 - f * 521.2774) + (e0 * 2048.0 - 229350.8853);
#else
    float4 hump1 = min(min(f * (2048.0 / 3.0) - 229375.0, -229247.0),
        -228965.4 - f * 409.6);
    return e0 * 2048.0 + hump1;
#endif
}

#if defined(FAST_HDR_ULTRA) && defined(ENV_SINGLE_ENTRY)
float4 AstcEnvLinearSum3(float4 r, float4 g, float4 b, float bias)
{
    uint4 s = asuint(max(r, 3.0517578125e-5)) + asuint(max(g, 3.0517578125e-5)) + asuint(max(b, 3.0517578125e-5));
    return (float4)s * (1.0 / 4096.0) - bias;
}
#endif

#if defined(ENV_SINGLE_ENTRY)
#if !defined(FAST_HDR_ULTRA)
float4 AstcAccumOneQuadLns(float4 r, float4 g, float4 b, float3 refColor,
    inout float3 sumD, inout float3 sumSq, inout float3 lumaCross, inout float lumaSquare)
{
    float4 dr = r - refColor.r;
    float4 dg = g - refColor.g;
    float4 db = b - refColor.b;
    float4 du = dr + dg + db;
    sumD += float3(dot(dr, 1.0), dot(dg, 1.0), dot(db, 1.0));
    sumSq += float3(dot(dr, dr), dot(dg, dg), dot(db, db));
    lumaCross += float3(dot(dr, du), dot(dg, du), dot(db, du));
    lumaSquare += dot(du, du);
    return du;
}
#endif

#if defined(ASTC_FUSE_MIP1)
uint4 AstcEncodeHdrFast4x4(uint2 basePixel, uint lane, uint2 blockId, uint2 gtid)
#else
uint4 AstcEncodeHdrFast4x4(uint2 basePixel, uint lane)
#endif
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

#if defined(FAST_HDR_ULTRA)
    float4 a0 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv0);
    float4 a1 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv1);
    float4 a2 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv2);
    float4 a3 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv3);
#if defined(ASTC_FUSE_MIP1)
    AstcStoreFusedMip1(blockId, gtid, r0, r1, r2, r3, g0, g1, g2, g3, b0, b1, b2, b3, a0, a1, a2, a3);
#endif
    float a0w = a0.w;
    float minA = AstcEnvMin4(min(min(a0, a1), min(a2, a3)));
    float maxA = AstcEnvMax4(max(max(a0, a1), max(a2, a3)));
    bool opaque = (minA >= 0.999 && maxA <= 1.001);
#else
    bool opaque = true;
    float minA = 1.0, maxA = 1.0, a0w = 1.0;
    if (_AstcMode != ASTC_MODE_HDR_RGB)
    {
        float4 a0 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv0);
        float4 a1 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv1);
        float4 a2 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv2);
        float4 a3 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv3);
        a0w = a0.w;
        minA = AstcEnvMin4(min(min(a0, a1), min(a2, a3)));
        maxA = AstcEnvMax4(max(max(a0, a1), max(a2, a3)));
        opaque = (minA >= 0.999 && maxA <= 1.001);
    }
#endif

    float3 minRaw = float3(
        AstcEnvMin4(min(min(r0, r1), min(r2, r3))),
        AstcEnvMin4(min(min(g0, g1), min(g2, g3))),
        AstcEnvMin4(min(min(b0, b1), min(b2, b3))));
    float3 maxRaw = float3(
        AstcEnvMax4(max(max(r0, r1), max(r2, r3))),
        AstcEnvMax4(max(max(g0, g1), max(g2, g3))),
        AstcEnvMax4(max(max(b0, b1), max(b2, b3))));
    uint3 minU = asuint(max(minRaw, 3.0517578125e-5));
    uint3 maxU = asuint(max(maxRaw, 3.0517578125e-5));
    uint3 spanU = maxU - minU;

    float alphaTol = max(abs(maxA) * 1e-4, 1e-5);
    [branch] if (all(spanU <= 1024u) && (opaque || (maxA - minA) <= alphaTol))
    {
        float4 firstColor = clamp(float4(r0.w, g0.w, b0.w, a0w), 0.0, 65504.0);
        return AstcEncodeVoidExtentHDR(uint4(AstcFloatToHalfU16(firstColor.r),
            AstcFloatToHalfU16(firstColor.g), AstcFloatToHalfU16(firstColor.b),
            opaque ? 0x3C00u : AstcFloatToHalfU16(firstColor.a)));
    }
    if (!opaque)
    {
        g_AstcDualChannel = 4u;
        return 0u;
    }

#if defined(FAST_HDR_ULTRA)
    float4 r01 = AstcEnvLns4(float4(r0.wy, r1.wy));
    float4 g01 = AstcEnvLns4(float4(g0.wy, g1.wy));
    float4 b01 = AstcEnvLns4(float4(b0.wy, b1.wy));
    float4 r23 = AstcEnvLns4(float4(r2.wy, r3.wy));
    float4 g23 = AstcEnvLns4(float4(g2.wy, g3.wy));
    float4 b23 = AstcEnvLns4(float4(b2.wy, b3.wy));
    float3 referenceColor = float3(r01.x, g01.x, b01.x);
    float refLuma3 = referenceColor.r + referenceColor.g + referenceColor.b;
    float4 dr01 = r01 - referenceColor.r; float4 dg01 = g01 - referenceColor.g; float4 db01 = b01 - referenceColor.b;
    float4 dr23 = r23 - referenceColor.r; float4 dg23 = g23 - referenceColor.g; float4 db23 = b23 - referenceColor.b;
    float4 du01_wy = dr01 + dg01 + db01;
    float4 du23_wy = dr23 + dg23 + db23;
    float3 sumD = float3(dot(dr01, 1.0) + dot(dr23, 1.0), dot(dg01, 1.0) + dot(dg23, 1.0), dot(db01, 1.0) + dot(db23, 1.0));
    float3 lumaCross = float3(dot(dr01, du01_wy) + dot(dr23, du23_wy), dot(dg01, du01_wy) + dot(dg23, du23_wy), dot(db01, du01_wy) + dot(db23, du23_wy));
    float lumaSquare = dot(du01_wy, du01_wy) + dot(du23_wy, du23_wy);
    float linBias = 3.0 * 229288.5 + refLuma3;
    float4 du01_xz = AstcEnvLinearSum3(float4(r0.xz, r1.xz), float4(g0.xz, g1.xz), float4(b0.xz, b1.xz), linBias);
    float4 du23_xz = AstcEnvLinearSum3(float4(r2.xz, r3.xz), float4(g2.xz, g3.xz), float4(b2.xz, b3.xz), linBias);
    float4 du0 = float4(du01_xz.x, du01_wy.y, du01_xz.y, du01_wy.x);
    float4 du1 = float4(du01_xz.z, du01_wy.w, du01_xz.w, du01_wy.z);
    float4 du2 = float4(du23_xz.x, du23_wy.y, du23_xz.y, du23_wy.x);
    float4 du3 = float4(du23_xz.z, du23_wy.w, du23_xz.w, du23_wy.z);
    float3 mean = referenceColor + sumD * (1.0 / 8.0);
    float centerShift3 = (sumD.r + sumD.g + sumD.b) * (1.0 / 8.0);
    float variance9 = lumaSquare - (8.0 * centerShift3) * centerShift3;
    float3 cov3 = lumaCross - sumD * centerShift3;
    float3 slope3 = cov3 / max(variance9, 9.0);
    float minDu3 = AstcEnvMin4(min(min(du01_wy, du01_xz), min(du23_wy, du23_xz)));
    float maxDu3 = AstcEnvMax4(max(max(du01_wy, du01_xz), max(du23_wy, du23_xz)));
#else
    r0 = AstcEnvLns4(r0); g0 = AstcEnvLns4(g0); b0 = AstcEnvLns4(b0);
    float3 referenceColor = float3(r0.w, g0.w, b0.w);
    float refLuma3 = referenceColor.r + referenceColor.g + referenceColor.b;
    float3 sumD = 0.0, lumaCross = 0.0;
    float lumaSquare = 0.0;
    float3 sumSq = 0.0;
    float4 du0 = AstcAccumOneQuadLns(r0, g0, b0, referenceColor, sumD, sumSq, lumaCross, lumaSquare);
    float4 du1 = AstcAccumOneQuadLns(AstcEnvLns4(r1), AstcEnvLns4(g1), AstcEnvLns4(b1), referenceColor, sumD, sumSq, lumaCross, lumaSquare);
    float4 du2 = AstcAccumOneQuadLns(AstcEnvLns4(r2), AstcEnvLns4(g2), AstcEnvLns4(b2), referenceColor, sumD, sumSq, lumaCross, lumaSquare);
    float4 du3 = AstcAccumOneQuadLns(AstcEnvLns4(r3), AstcEnvLns4(g3), AstcEnvLns4(b3), referenceColor, sumD, sumSq, lumaCross, lumaSquare);
    float3 mean = referenceColor + sumD * (1.0 / 16.0);
    float centerShift3 = (sumD.r + sumD.g + sumD.b) * (1.0 / 16.0);
    float variance9 = lumaSquare - (16.0 * centerShift3) * centerShift3;
    float3 cov3 = lumaCross - sumD * centerShift3;
    float3 slope3 = cov3 / max(variance9, 9.0);

    [branch] if (any(spanU > 0x00400000u))
    {
        float3 var3 = max(0.0, sumSq - sumD * sumD * (1.0 / 16.0));
        float3 resid3 = max(0.0, var3 - slope3 * cov3);
        float maxResid = max(resid3.r, max(resid3.g, resid3.b));
        float totVar = max(1.0, var3.r + var3.g + var3.b);
        if (maxResid > totVar * 0.13 && maxResid > 180000.0)
        {
            uint separateChannel = (resid3.g >= max(resid3.r, resid3.b)) ? 1u : (resid3.b > resid3.r ? 2u : 0u);
            g_AstcDualChannel = separateChannel + 1u;
            return 0u;
        }
    }

    float minDu3 = AstcEnvMin4(min(min(du0, du1), min(du2, du3)));
    float maxDu3 = AstcEnvMax4(max(max(du0, du1), max(du2, du3)));
#endif
    float3 low = clamp(mean + slope3 * (minDu3 - centerShift3), 0.0, 65535.0);
    float3 high = clamp(mean + slope3 * (maxDu3 - centerShift3), 0.0, 65535.0);
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

    float d0_3, d1_3;
    uint3 lowCodes, highCodes;
    AstcHdr4QuantizeQ192Luma(low, high, d0_3, d1_3, lowCodes, highCodes);
    uint4 firstCodes = uint4(lowCodes.r, highCodes.r, lowCodes.g, highCodes.g);
    uint penultimate = lowCodes.b;
    uint last = highCodes.b;
    uint firstTrits = AstcPack5Trits(firstCodes.x >> 6u, firstCodes.y >> 6u,
        firstCodes.z >> 6u, firstCodes.w >> 6u, penultimate >> 6u);
    uint4 packed = (firstCodes & 63u) | (uint4(3u, 3u, 1u, 3u) &
        (firstTrits >> uint4(0u, 2u, 4u, 5u))) << 6u;
    uint epX = 0x242u | (11u << 13u) | (packed.x << 17u) | (packed.y << 25u);
    uint epY = (packed.y >> 7u) | (packed.z << 1u) | (packed.w << 8u) |
        (((penultimate & 63u) | ((firstTrits >> 1u) & 64u)) << 16u) |
        (last << 23u);
    float d0 = d0_3 - refLuma3;
    float width = d1_3 - d0_3;
    float lumaScale = abs(width) > 3.0 ? rcp(width) : 0.0;
    float lumaBias = -d0 * lumaScale;
    uint lowWeightBits = AstcPackQ16QuadBits(du0, lumaScale, lumaBias) |
        (AstcPackQ16QuadBits(du1, lumaScale, lumaBias) << 8u);
    uint highWeightBits = AstcPackQ16QuadBits(du2, lumaScale, lumaBias) |
        (AstcPackQ16QuadBits(du3, lumaScale, lumaBias) << 8u);
    return uint4(epX, epY, reversebits(highWeightBits), reversebits(lowWeightBits));
}
#else
#if defined(FAST_HDR_ULTRA)
float4 AstcAccumMixedQuadFast(float4 r, float4 g, float4 b, float3 refColor,
    inout float3 sumD, inout float3 lumaCross, inout float lumaSquare)
{
    float4 dr = r - refColor.r;
    float4 dg = g - refColor.g;
    float4 db = b - refColor.b;
    float4 du = dr + dg + db;
    sumD += float3(dot(dr, 1.0), dot(dg, 1.0), dot(db, 1.0));
    lumaCross += float3(dot(dr, du), dot(dg, du), dot(db, du));
    lumaSquare += dot(du, du);
    return du;
}
#endif

void AstcAccumMixedQuadLns(inout float4 r, inout float4 g, inout float4 b, float3 refColor,
    inout float3 sumD, inout float3 lumaCross, inout float lumaSquare, inout float minDu3, inout float maxDu3)
{
    r -= refColor.r;
    g -= refColor.g;
    b -= refColor.b;
    float4 du3 = r + g + b;
    sumD += float3(dot(r, 1.0), dot(g, 1.0), dot(b, 1.0));
    lumaCross += float3(dot(r, du3), dot(g, du3), dot(b, du3));
    lumaSquare += dot(du3, du3);
    minDu3 = min(minDu3, AstcEnvMin4(du3));
    maxDu3 = max(maxDu3, AstcEnvMax4(du3));
}

#if defined(ASTC_FUSE_MIP1)
uint4 AstcEncodeHdrFast4x4(uint2 basePixel, uint lane, uint2 blockId, uint2 gtid)
#else
uint4 AstcEncodeHdrFast4x4(uint2 basePixel, uint lane)
#endif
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

#if defined(FAST_HDR_ULTRA)
    float4 a0 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv0);
    float4 a1 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv1);
    float4 a2 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv2);
    float4 a3 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv3);
#if defined(ASTC_FUSE_MIP1)
    AstcStoreFusedMip1(blockId, gtid, r0, r1, r2, r3, g0, g1, g2, g3, b0, b1, b2, b3, a0, a1, a2, a3);
#endif
    float a0w = a0.w;
    float minA = AstcEnvMin4(min(min(a0, a1), min(a2, a3)));
    float maxA = AstcEnvMax4(max(max(a0, a1), max(a2, a3)));
    bool opaque = (minA >= 0.999 && maxA <= 1.001);
#else
    bool opaque = true;
    float minA = 1.0, maxA = 1.0, a0w = 1.0;
    if (_AstcMode != ASTC_MODE_HDR_RGB)
    {
        float4 a0 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv0);
        float4 a1 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv1);
        float4 a2 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv2);
        float4 a3 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv3);
        a0w = a0.w;
        minA = AstcEnvMin4(min(min(a0, a1), min(a2, a3)));
        maxA = AstcEnvMax4(max(max(a0, a1), max(a2, a3)));
        opaque = (minA >= 0.999 && maxA <= 1.001);
    }
#endif

    float3 minRaw = float3(
        AstcEnvMin4(min(min(r0, r1), min(r2, r3))),
        AstcEnvMin4(min(min(g0, g1), min(g2, g3))),
        AstcEnvMin4(min(min(b0, b1), min(b2, b3))));
    float3 maxRaw = float3(
        AstcEnvMax4(max(max(r0, r1), max(r2, r3))),
        AstcEnvMax4(max(max(g0, g1), max(g2, g3))),
        AstcEnvMax4(max(max(b0, b1), max(b2, b3))));
    uint3 minU = asuint(max(minRaw, 3.0517578125e-5));
    uint3 maxU = asuint(max(maxRaw, 3.0517578125e-5));
    uint3 spanU = maxU - minU;

    float alphaTol = max(abs(maxA) * 1e-4, 1e-5);
    [branch] if (all(spanU <= 1024u) && (opaque || (maxA - minA) <= alphaTol))
    {
        float4 firstColor = clamp(float4(r0.w, g0.w, b0.w, a0w), 0.0, 65504.0);
        return AstcEncodeVoidExtentHDR(uint4(AstcFloatToHalfU16(firstColor.r),
            AstcFloatToHalfU16(firstColor.g), AstcFloatToHalfU16(firstColor.b),
            opaque ? 0x3C00u : AstcFloatToHalfU16(firstColor.a)));
    }
    if (!opaque)
    {
        g_AstcDualChannel = 4u;
        return 0u;
    }

    r0 = AstcEnvLns4(r0); g0 = AstcEnvLns4(g0); b0 = AstcEnvLns4(b0);
    float3 referenceColor = float3(r0.w, g0.w, b0.w);
    float3 sumD = 0.0, lumaCross = 0.0;
    float lumaSquare = 0.0;
#if defined(FAST_HDR_ULTRA)
    float refLuma3 = referenceColor.r + referenceColor.g + referenceColor.b;
    float4 du0 = AstcAccumMixedQuadFast(r0, g0, b0, referenceColor, sumD, lumaCross, lumaSquare);
    float4 du1 = AstcAccumMixedQuadFast(AstcEnvLns4(r1), AstcEnvLns4(g1), AstcEnvLns4(b1), referenceColor, sumD, lumaCross, lumaSquare);
    float4 du2 = AstcAccumMixedQuadFast(AstcEnvLns4(r2), AstcEnvLns4(g2), AstcEnvLns4(b2), referenceColor, sumD, lumaCross, lumaSquare);
    float4 du3 = AstcAccumMixedQuadFast(AstcEnvLns4(r3), AstcEnvLns4(g3), AstcEnvLns4(b3), referenceColor, sumD, lumaCross, lumaSquare);
    float3 mean = referenceColor + sumD * (1.0 / 16.0);
    float centerShift3 = (sumD.r + sumD.g + sumD.b) * (1.0 / 16.0);
    float variance9 = lumaSquare - (16.0 * centerShift3) * centerShift3;
    float3 cov3 = lumaCross - sumD * centerShift3;
    float3 slope3 = cov3 / max(variance9, 9.0);
    float minDu3 = AstcEnvMin4(min(min(du0, du1), min(du2, du3)));
    float maxDu3 = AstcEnvMax4(max(max(du0, du1), max(du2, du3)));
    float3 low = clamp(mean + slope3 * (minDu3 - centerShift3), 0.0, 65535.0);
    float3 high = clamp(mean + slope3 * (maxDu3 - centerShift3), 0.0, 65535.0);
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

    float d0_3, d1_3;
    uint3 epLo, epHi;
    AstcHdr4QuantizeQ256LumaFast(low, high, d0_3, d1_3, epLo, epHi);
    uint epX = 0x251u | (11u << 13u) | (epLo.r << 17u) | (epHi.r << 25u);
    uint epY = (epHi.r >> 7u) | (epLo.g << 1u) | (epHi.g << 9u) | (epLo.b << 17u) | (epHi.b << 25u);
    uint epZ = epHi.b >> 7u;
    float width = d1_3 - d0_3;
    float lumaScale = abs(width) > 3.0 ? rcp(width) : 0.0;
    float lumaBias = -(d0_3 - refLuma3) * lumaScale;
    uint4 q0 = AstcQuantizeQ12UnitQuad(saturate(du0 * lumaScale + lumaBias));
    uint4 q1 = AstcQuantizeQ12UnitQuad(saturate(du1 * lumaScale + lumaBias));
    uint4 q2 = AstcQuantizeQ12UnitQuad(saturate(du2 * lumaScale + lumaBias));
    uint4 q3 = AstcQuantizeQ12UnitQuad(saturate(du3 * lumaScale + lumaBias));
    uint4 block = AstcPackQ12Codes16(
        uint4(q0.wz, q1.wz), uint4(q0.xy, q1.xy),
        uint4(q2.wz, q3.wz), uint4(q2.xy, q3.xy));
    block.x |= epX;
    block.y = epY;
    block.z |= epZ;
    return block;
#else
    r1 = AstcEnvLns4(r1); g1 = AstcEnvLns4(g1); b1 = AstcEnvLns4(b1);
    r2 = AstcEnvLns4(r2); g2 = AstcEnvLns4(g2); b2 = AstcEnvLns4(b2);
    r3 = AstcEnvLns4(r3); g3 = AstcEnvLns4(g3); b3 = AstcEnvLns4(b3);

    float minDu3 = 1e9, maxDu3 = -1e9;
    AstcAccumMixedQuadLns(r0, g0, b0, referenceColor, sumD, lumaCross, lumaSquare, minDu3, maxDu3);
    AstcAccumMixedQuadLns(r1, g1, b1, referenceColor, sumD, lumaCross, lumaSquare, minDu3, maxDu3);
    AstcAccumMixedQuadLns(r2, g2, b2, referenceColor, sumD, lumaCross, lumaSquare, minDu3, maxDu3);
    AstcAccumMixedQuadLns(r3, g3, b3, referenceColor, sumD, lumaCross, lumaSquare, minDu3, maxDu3);

    float3 mean = referenceColor + sumD * (1.0 / 16.0);
    float centerShift3 = (sumD.r + sumD.g + sumD.b) * (1.0 / 16.0);
    float variance9 = lumaSquare - (16.0 * centerShift3) * centerShift3;
    float3 cov3 = lumaCross - sumD * centerShift3;
    float3 slope3 = cov3 / max(variance9, 9.0);

    [branch] if (any(spanU > 0x00400000u))
    {
        float3 sumSq = float3(
            dot(r0, r0) + dot(r1, r1) + dot(r2, r2) + dot(r3, r3),
            dot(g0, g0) + dot(g1, g1) + dot(g2, g2) + dot(g3, g3),
            dot(b0, b0) + dot(b1, b1) + dot(b2, b2) + dot(b3, b3));
        float3 var3 = max(0.0, sumSq - sumD * sumD * (1.0 / 16.0));
        float3 resid3 = max(0.0, var3 - slope3 * cov3);
        float maxResid = max(resid3.r, max(resid3.g, resid3.b));
        float totVar = max(1.0, var3.r + var3.g + var3.b);
        if (maxResid > totVar * 0.13 && maxResid > 180000.0)
        {
            uint separateChannel = (resid3.g >= max(resid3.r, resid3.b)) ? 1u : (resid3.b > resid3.r ? 2u : 0u);
            g_AstcDualChannel = separateChannel + 1u;
            return 0u;
        }
    }

    float3 low = clamp(mean + slope3 * (minDu3 - centerShift3), 0.0, 65535.0);
    float3 high = clamp(mean + slope3 * (maxDu3 - centerShift3), 0.0, 65535.0);
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

    float3 decodedLow, decodedHigh;
    uint3 epLo, epHi;
    AstcHdr4QuantizeQ256Reg(low, high, decodedLow, decodedHigh, epLo, epHi);
    uint epX = 0x251u | (11u << 13u) | (epLo.r << 17u) | (epHi.r << 25u);
    uint epY = (epHi.r >> 7u) | (epLo.g << 1u) | (epHi.g << 9u) | (epLo.b << 17u) | (epHi.b << 25u);
    uint epZ = epHi.b >> 7u;
    float3 delta = decodedHigh - decodedLow;
    float lenSq = dot(delta, delta);
    float3 proj = delta * (lenSq > 1e-6 ? rcp(lenSq) : 0.0);
    float off = dot(referenceColor - decodedLow, proj);
    uint4 q0 = AstcQuantizeQ12UnitQuad(saturate(r0 * proj.r + g0 * proj.g + b0 * proj.b + off));
    uint4 q1 = AstcQuantizeQ12UnitQuad(saturate(r1 * proj.r + g1 * proj.g + b1 * proj.b + off));
    uint4 q2 = AstcQuantizeQ12UnitQuad(saturate(r2 * proj.r + g2 * proj.g + b2 * proj.b + off));
    uint4 q3 = AstcQuantizeQ12UnitQuad(saturate(r3 * proj.r + g3 * proj.g + b3 * proj.b + off));
    uint4 block = AstcPackQ12Codes16(
        uint4(q0.wz, q1.wz), uint4(q0.xy, q1.xy),
        uint4(q2.wz, q3.wz), uint4(q2.xy, q3.xy));
    block.x |= epX;
    block.y = epY;
    block.z |= epZ;
    return block;
#endif
}
#endif
#else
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
#endif

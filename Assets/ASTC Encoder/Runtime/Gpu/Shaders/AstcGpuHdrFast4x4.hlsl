#ifndef ASTC_GPU_HDR_FAST4X4_HLSL
#define ASTC_GPU_HDR_FAST4X4_HLSL

float3 AstcFetchHdr4Rgb(uint index)
{
    uint4 pair = g_AstcPackedBlock[index >> 1u];
    uint2 pixel = ((index & 1u) == 0u) ? pair.xy : pair.zw;
    return float3(pixel.x & 0xFFFFu, pixel.x >> 16u, pixel.y & 0xFFFFu);
}

float3 AstcHdr4RgbToLns(float3 color)
{
    // Input is already finite and clamped to the supported HDR range.
    uint3 bits = asuint(color);
    int3 exponent = (int3)((bits >> 23u) & 0xFFu) - 126;
    float3 mantissa = asfloat((bits & 0x7FFFFFu) | 0x3F000000u);
    float3 subnormal = float3(exponent < -13);
    float3 scaled = lerp((mantissa - 0.5) * 4096.0, color * 33554432.0, subnormal);
    float3 exponentLns = (1.0 - subnormal) * (float3)(exponent + 14);
    float3 low = float3(scaled < 384.0);
    float3 mid = float3(scaled <= 1408.0);
    float3 mantissaLns = lerp(lerp((scaled + 512.0) * (4.0 / 5.0), scaled + 128.0, mid),
        scaled * (4.0 / 3.0), low);
    float3 lns = clamp(mantissaLns + exponentLns * 2048.0 + 1.0, 0.0, 65535.0);
    return lns * float3(color > (1.0 / 67108864.0));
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

#if defined(SHADER_API_VULKAN)
    // Compare the raw deltas against the rounded code bounds for shifts 0 and 1.
    // The score is mode + 1, with zero reserved for values that require direct coding.
    int chroma = max(colorDelta.x, colorDelta.y);
    int minSlope = min(slope.x, slope.y);
    int maxSlope = max(slope.x, slope.y);
    const uint4 highMode = uint4(8u, 7u, 6u, 5u);
    bool4 fits = (chroma < int4(64, 128, 127, 511)) &
                 (span < int4(128, 128, 511, 127)) &
                 (minSlope >= int4(-32, -16, -65, -33)) &
                 (maxSlope < int4(32, 16, 63, 31));
    uint4 score = highMode * uint4(fits);
    uint selected = max(max(score.x, score.y), max(score.z, score.w));
    if (selected == 0u)
    {
        // The remaining representable fields use shifts 2 and 3.
        const uint4 lowMode = uint4(4u, 3u, 2u, 1u);
        fits = (chroma < int4(510, 254, 2044, 1020)) &
               (span < int4(510, 510, 508, 508)) &
               (minSlope >= int4(-130, -258, -260, -516)) &
               (maxSlope < int4(126, 254, 252, 508));
        score = lowMode * uint4(fits);
        selected = max(max(score.x, score.y), max(score.z, score.w));
        if (selected == 0u)
            return false;
    }

    mode = selected - 1u;
    shift = (mode >> 1u) ^ 3u;
    slopeBits = (mode == 0u || mode == 2u) ? 7u : ((mode == 4u || mode == 6u) ? 5u : 6u);
    int roundOffset = (int)((1u << shift) >> 1u);
    baseCode = min((int)((1u << (12u - shift)) - 1u), (base + roundOffset) >> (int)shift);
    colorCode = (colorDelta + roundOffset) >> (int)shift;
    spanCode = (span + roundOffset) >> (int)shift;
    slopeCode = (slope + roundOffset) >> (int)shift;
    return true;
#else
    [loop] for (uint i = 0u; i < 8u; ++i)
    {
        mode = 7u - i;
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
            continue;

        return true;
    }
    return false;
#endif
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
uint4 AstcAssembleHdr4Rgb(float3 sumLns, float3 minLns, float3 maxLns)
{
    float3 mean = sumLns * (1.0 / 16.0);
    float3 accR = 0.0, accG = 0.0, accB = 0.0;
    [loop] for (uint j = 0; j < 16u; ++j)
    {
        float3 p = AstcFetchHdr4Rgb(j);
        float3 d = p - mean;
        accR += d.r >= 0.0 ? d : -d;
        accG += d.g >= 0.0 ? d : -d;
        accB += d.b >= 0.0 ? d : -d;
    }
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
        [loop] for (uint k = 0; k < 16u; ++k)
        {
            float3 p = AstcFetchHdr4Rgb(k);
            float t = dot(p, axis) - center;
            minProjection = min(minProjection, t);
            maxProjection = max(maxProjection, t);
        }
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
        uint4 block = AstcPackHdr4Q12Weights(projection, offset);
        block.x |= 0x251u | (11u << 13u);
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
        minLns = min(minLns, lns);
        maxLns = max(maxLns, lns);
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
    if (opaque)
        return AstcAssembleHdr4Rgb(sumLns, minLns, maxLns);

#if defined(ASTC_HDR_FAST_OPAQUE_ONLY)
    // A zero header marks a block for the separate alpha pass.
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

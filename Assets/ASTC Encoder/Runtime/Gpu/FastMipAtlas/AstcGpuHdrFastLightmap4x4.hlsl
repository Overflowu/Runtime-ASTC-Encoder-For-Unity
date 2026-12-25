// The source is binary16 and already sanitized to the supported finite HDR range.
float3 AstcLightmapRgbToLns(float3 rgb)
{
    uint3 bits = f32tof16(rgb);
    float3 fraction = (float3)((bits & 1023u) << 1u);
    float3 exponent = (float3)(bits >> 10u);
    float3 mantissa = min(min(fraction * (4.0 / 3.0), fraction + 128.0), (fraction + 512.0) * (4.0 / 5.0));
    return (mantissa + exponent * 2048.0 + 1.0) * float3(bits != 0u);
}

// These three CEM 11 delta modes cover the narrow Lightmap representation.
bool AstcFindLightmapDelta(float3 low, float3 high, out uint major, out uint mode, out uint shift,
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
#if defined(SHADER_API_GLES3)
    int chroma = max(colorDelta.x, colorDelta.y);
    int slopeMin = min(slope.x, slope.y), slopeMax = max(slope.x, slope.y);
    if (span < 0 || span > 127)
        return false;
    bool fine = chroma <= 63 && slopeMin >= -32 && slopeMax <= 31;
    bool intermediate = chroma <= 127 && slopeMin >= -16 && slopeMax <= 15;
    bool broad = span <= 126 && chroma <= 510 && slopeMin >= -33 && slopeMax <= 30;
    if (!(fine || intermediate || broad))
        return false;
    mode = fine ? 7u : intermediate ? 6u : 4u;
    shift = mode == 4u ? 1u : 0u;
    slopeBits = mode == 7u ? 6u : 5u;
    uint roundOffset = shift;
    baseCode = min((int)(4095u >> shift), (base + (int)roundOffset) >> shift);
    colorCode = (colorDelta + (int)roundOffset) >> shift;
    spanCode = (span + (int)roundOffset) >> shift;
    slopeCode = (slope + (int)roundOffset) >> shift;
    return true;
#else
    static const uint modes[3] = { 7u, 6u, 4u };
    [unroll] for (uint i = 0u; i < 3u; ++i)
    {
        mode = modes[i];
        shift = (mode >> 1u) ^ 3u;
        uint colorBits = mode == 4u ? 8u : mode == 6u ? 7u : 6u;
        uint spanBits = mode == 4u ? 6u : 7u;
        slopeBits = mode == 7u ? 6u : 5u;
        int roundOffset = (int)((1u << shift) >> 1u);
        baseCode = min((int)((1u << (12u - shift)) - 1u), (base + roundOffset) >> (int)shift);
        colorCode = (colorDelta + roundOffset) >> (int)shift;
        spanCode = (span + roundOffset) >> (int)shift;
        slopeCode = (slope + roundOffset) >> (int)shift;
        int slopeLimit = (int)(1u << (slopeBits - 1u));
        if (any(colorCode < 0) || any(colorCode >= (int)(1u << colorBits)) ||
            spanCode < 0 || spanCode >= (int)(1u << spanBits) ||
            any(slopeCode < -slopeLimit) || any(slopeCode >= slopeLimit))
            continue;

        return true;
    }
    return false;
#endif
}

void AstcQuantizeLightmapQ256(float3 low, float3 high, out float3 decodedLow, out float3 decodedHigh)
{
    const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
    const float3 limit = float3(255.0, 255.0, 127.0);
    uint3 directLow = (uint3)min(floor(low * reciprocal + 0.5), limit);
    uint3 directHigh = (uint3)min(floor(high * reciprocal + 0.5), limit);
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
    if (!AstcFindLightmapDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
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
#if defined(SHADER_API_GLES3)
        uint a = (uint)baseCode, b0 = (uint)colorCode.x, b1 = (uint)colorCode.y;
        uint c = (uint)spanCode, d0 = (uint)slopeCode.x & slopeMask, d1 = (uint)slopeCode.y & slopeMask;
        uint2 extraB = mode == 7u ? uint2(a >> 9u, a >> 10u) : uint2(b0 >> 6u, b1 >> 6u);
        uint2 extraD = mode == 4u ? uint2(b0 >> 7u, b1 >> 7u) : uint2(a >> 11u, c >> 6u);
        uint2 extraA = mode == 7u ? uint2(d0 >> 5u, d1 >> 5u) : uint2(a >> 9u, a >> 10u);
        g_AstcHdrWork[0].x = a & 255u;
        g_AstcHdrWork[1].x = ((mode & 1u) << 7u) | ((a >> 2u) & 64u) | (c & 63u);
        g_AstcHdrWork[2].x = ((mode << 6u) & 128u) | ((extraB.x & 1u) << 6u) | (b0 & 63u);
        g_AstcHdrWork[3].x = ((mode << 5u) & 128u) | ((extraB.y & 1u) << 6u) | (b1 & 63u);
        g_AstcHdrWork[4].x = ((major & 1u) << 7u) | ((extraD.x & 1u) << 6u) | ((extraA.x & 1u) << 5u) | (d0 & 31u);
        g_AstcHdrWork[5].x = ((major << 6u) & 128u) | ((extraD.y & 1u) << 6u) | ((extraA.y & 1u) << 5u) | (d1 & 31u);
#else
        AstcPackHdrRgbDeltaMode(major, mode, (uint)baseCode, (uint)colorCode.x, (uint)colorCode.y,
            (uint)spanCode, (uint)slopeCode.x & slopeMask, (uint)slopeCode.y & slopeMask);
        [unroll] for (uint endpoint = 0u; endpoint < 6u; ++endpoint)
            g_AstcHdrWork[endpoint].x = g_AstcHdrWork[endpoint].y;
#endif
        decodedLow = candidateLow;
        decodedHigh = candidateHigh;
    }
}

uint4 AstcPackLightmapQ32(float3 projection, float offset)
{
    float4 rows[4];
    float horizontal = 0.0;
    [unroll] for (uint y = 0u; y < 4u; ++y)
    {
        uint index = y * 4u;
        rows[y] = saturate(float4(dot(AstcFetchHdr4Rgb(index), projection),
            dot(AstcFetchHdr4Rgb(index + 1u), projection), dot(AstcFetchHdr4Rgb(index + 2u), projection),
            dot(AstcFetchHdr4Rgb(index + 3u), projection)) + offset);
        horizontal += abs(rows[y].w - rows[y].x);
    }
    float4 vertical = abs(rows[3] - rows[0]);
    bool reduceY = horizontal >= ((vertical.x + vertical.y) + vertical.z) + vertical.w;
    uint4 ranks;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        float4 samples = reduceY ? float4(rows[0][i], rows[1][i], rows[2][i], rows[3][i]) : rows[i];
        uint3 code = uint3(AstcHdrQ32Rank(samples.x), AstcHdrQ32Rank((samples.y + samples.z) * 0.5),
            AstcHdrQ32Rank(samples.w));
        ranks[i] = code.x | (code.y << 5u) | (code.z << 10u);
    }

    uint lowBits, highBits;
    if (reduceY)
    {
        const uint4 shifts = uint4(0u, 5u, 10u, 15u);
        uint4 a = (ranks & 31u) << shifts;
        uint4 b = ((ranks >> 5u) & 31u) << shifts;
        uint4 c = (ranks >> 10u) << shifts;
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

uint4 AstcEncodeHdrFastLightmap(uint2 basePixel)
{
    float4 firstColor = 0.0, minColor = 65504.0, maxColor = 0.0;
    float3 sumLns = 0.0;
#if defined(SHADER_API_GLES3)
    [loop] for (uint pair = 0u; pair < 8u; ++pair)
    {
        uint2 pos = basePixel + uint2((pair & 1u) * 2u, pair >> 1u);
        uint2 next = pos + uint2(1u, 0u);
        float4 a = ReadFastAtlas(uint2(pos));
        float4 b = ReadFastAtlas(uint2(next));
        a = a > 0.0 ? min(a, 65504.0) : 0.0;
        b = b > 0.0 ? min(b, 65504.0) : 0.0;
        if (pair == 0u)
            firstColor = a;
        minColor = min(minColor, min(a, b));
        maxColor = max(maxColor, max(a, b));
        float3 x = AstcLightmapRgbToLns(a.rgb), y = AstcLightmapRgbToLns(b.rgb);
        uint3 lo = (uint3)floor(x + 0.5), hi = (uint3)floor(y + 0.5);
        g_AstcPackedBlock[pair] = uint4(lo.r | (lo.g << 16u), lo.b, hi.r | (hi.g << 16u), hi.b);
        sumLns += x;
        sumLns += y;
    }
#else
    uint2 viewportEnd = uint2(g_Side, g_Side) - 1u;
    [loop] for (uint index = 0u; index < 16u; ++index)
    {
        uint2 pos = min(basePixel + uint2(index & 3u, index >> 2u), viewportEnd);
        float4 color = ReadFastAtlas(uint2(pos));
        color = float4(color.r > 0.0 ? min(color.r, 65504.0) : 0.0,
            color.g > 0.0 ? min(color.g, 65504.0) : 0.0,
            color.b > 0.0 ? min(color.b, 65504.0) : 0.0,
            color.a > 0.0 ? min(color.a, 65504.0) : 0.0);
        if (index == 0u)
            firstColor = color;
        minColor = min(minColor, color);
        maxColor = max(maxColor, color);

        float3 lns = AstcLightmapRgbToLns(color.rgb);
        uint2 packed = AstcPackRgba16(float4(lns, 0.0));
        uint slot = index >> 1u;
        if ((index & 1u) == 0u)
            g_AstcPackedBlock[slot].xy = packed;
        else
            g_AstcPackedBlock[slot].zw = packed;
        sumLns += lns;
    }
#endif

    bool opaque = _AstcMode == ASTC_MODE_HDR_RGB || (minColor.a >= 0.999 && maxColor.a <= 1.001);
    float4 colorSpan = maxColor - minColor;
    float4 constantTolerance = max(abs(maxColor) * 1e-4, 1e-5);
    if (all(colorSpan.rgb <= constantTolerance.rgb) && (opaque || colorSpan.a <= constantTolerance.a))
    {
        return AstcEncodeVoidExtentHDR(uint4(AstcFloatToHalfU16(firstColor.r), AstcFloatToHalfU16(firstColor.g),
            AstcFloatToHalfU16(firstColor.b), opaque ? 0x3C00u : AstcFloatToHalfU16(firstColor.a)));
    }

    float3 minLns = AstcLightmapRgbToLns(minColor.rgb);
    float3 span = AstcLightmapRgbToLns(maxColor.rgb) - minLns;
    if (!opaque || any(span > 1024.0))
        return 0u;

    // Fit RGB against the pixel's widest channel in one sweep of the packed tile.
    float3 mean = sumLns * (1.0 / 16.0);
    uint major = span.r >= max(span.g, span.b) ? 0u : span.g >= span.b ? 1u : 2u;
    float sumScalar = 0.0, sumSquared = 0.0;
    float3 sumCross = 0.0;
    [loop] for (uint pair = 0u; pair < 8u; ++pair)
    {
        uint4 packed = g_AstcPackedBlock[pair];
        float3 first = float3(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u) - minLns;
        float3 second = float3(packed.z & 65535u, packed.z >> 16u, packed.w & 65535u) - minLns;
        float a = first[major], b = second[major];
        sumScalar += a + b;
        sumSquared += a * a + b * b;
        sumCross += a * first + b * second;
    }
    float scalarMean = sumScalar * (1.0 / 16.0);
    float3 centeredMean = mean - minLns;
    float variance = sumSquared - sumScalar * scalarMean;
    float3 slope = (sumCross - sumScalar * centeredMean) / max(variance, 1.0);
    float3 low = clamp(mean - slope * scalarMean, 0.0, 65535.0);
    float3 high = clamp(low + slope * span[major], 0.0, 65535.0);
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

    float3 decodedLow, decodedHigh;
    AstcQuantizeLightmapQ256(low, high, decodedLow, decodedHigh);
    float3 delta = decodedHigh - decodedLow;
    float lengthSquared = dot(delta, delta);
    float3 projection = delta * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
    float offset = -dot(decodedLow, projection);
    uint4 block = AstcPackLightmapQ32(projection, offset);
#if defined(SHADER_API_GLES3)
    uint a = g_AstcHdrWork[0].x, b = g_AstcHdrWork[1].x, c = g_AstcHdrWork[2].x;
    uint d = g_AstcHdrWork[3].x, e = g_AstcHdrWork[4].x, f = g_AstcHdrWork[5].x;
    block.x |= (11u << 13u) | (a << 17u) | (b << 25u);
    block.y = (b >> 7u) | (c << 1u) | (d << 9u) | (e << 17u) | (f << 25u);
    block.z |= f >> 7u;
#else
    block.x |= 11u << 13u;
    [unroll] for (uint c = 0u; c < 6u; ++c)
        AstcWriteBits128(block, 17u + 8u * c, 8u, g_AstcHdrWork[c].x);
#endif
    return block;
}

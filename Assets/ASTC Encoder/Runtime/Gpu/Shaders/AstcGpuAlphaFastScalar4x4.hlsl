#ifndef ASTC_GPU_ALPHA_FAST_SCALAR_4X4_HLSL
#define ASTC_GPU_ALPHA_FAST_SCALAR_4X4_HLSL

bool TryPackLoadedExact(float4 pixels[16], float4 sourceLow, float4 sourceHigh, out uint4 exactBlock)
{
    exactBlock = 0u;
    if (all(sourceLow == sourceHigh))
    {
        exactBlock = AstcEncodeVoidExtentLDR((uint4)AstcFitSourceToBytes(sourceLow) * 257u);
        return true;
    }

    // When the block contains two colors, each component's opposite endpoint
    // is the bound that differs from the first texel.
    float4 first = pixels[0];
    float4 second = float4(first.r == sourceLow.r ? sourceHigh.r : sourceLow.r,
                           first.g == sourceLow.g ? sourceHigh.g : sourceLow.g,
                           first.b == sourceLow.b ? sourceHigh.b : sourceLow.b,
                           first.a == sourceLow.a ? sourceHigh.a : sourceLow.a);
    uint weights = 0u;
    bool binary = true;
    [unroll] for (uint i = 1u; i < 16u; ++i)
    {
        bool isSecond = all(pixels[i] == second);
        binary = binary && (isSecond || all(pixels[i] == first));
        if (isSecond) weights |= 3u << (2u * i);
    }
    if (binary)
    {
        uint4 firstBytes = (uint4)AstcFitSourceToBytes(first);
        uint4 secondBytes = (uint4)AstcFitSourceToBytes(second);
        if (firstBytes.r + firstBytes.g + firstBytes.b > secondBytes.r + secondBytes.g + secondBytes.b)
        {
            uint4 temp = firstBytes;
            firstBytes = secondBytes;
            secondBytes = temp;
            weights = ~weights;
        }
        exactBlock = AstcFitPackLiteralQ256(firstBytes, secondBytes, true);
        exactBlock.w = AstcReverseBits32(weights);
        return true;
    }

    return false;
}

void ConvertLoadedFast(inout float4 pixels[16], out float4 low, out float4 high, out float4 sum)
{
    sum = 0.0;
    low = 255.0;
    high = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float4 color = AstcFitSourceToBytes(pixels[i]);
        pixels[i] = color;
        low = min(low, color);
        high = max(high, color);
        sum += color;
    }
}

uint AlphaQ6Rank(uint alpha, uint4 bounds, uint finalBound)
{
    uint target = alpha * 2u;
    return (uint)(target > bounds.x) + (uint)(target > bounds.y) +
           (uint)(target > bounds.z) + (uint)(target > bounds.w) +
           (uint)(target > finalBound);
}

uint AlphaRankQ6Code(uint rank)
{
    uint folded = min(rank, 5u - rank);
    return (folded << 1u) | (uint)(folded != rank);
}

uint4 AlphaPaletteQ6(uint first, uint last)
{
    return first + (((last - first) * uint4(12u, 25u, 39u, 52u) + 32u) >> 6u);
}

uint AlphaQ6PackFive(uint a, uint b, uint c, uint d, uint e)
{
    uint trits = AstcPack5Trits(a >> 1u, b >> 1u, c >> 1u, d >> 1u, e >> 1u);
    return (a & 1u) | ((trits & 3u) << 1u) | ((b & 1u) << 3u) | ((trits & 12u) << 2u) |
        ((c & 1u) << 6u) | ((trits & 16u) << 3u) | ((d & 1u) << 8u) |
        ((trits & 96u) << 4u) | ((e & 1u) << 11u) | ((trits & 128u) << 5u);
}

uint4 PackScalarFirstPass(uint alpha[16], uint3 rgb, uint first, uint last)
{
    uint4 inner = AlphaPaletteQ6(first, last);
    uint4 limits = uint4(first, inner.xyz) + inner;
    uint tail = inner.w + last;
    uint codes[16];
    [unroll] for (uint i = 0u; i < 16u; ++i)
        codes[i] = AlphaRankQ6Code(AlphaQ6Rank(alpha[i], limits, tail));
    uint a = AlphaQ6PackFive(codes[0], codes[1], codes[2], codes[3], codes[4]);
    uint b = AlphaQ6PackFive(codes[5], codes[6], codes[7], codes[8], codes[9]);
    uint c = AlphaQ6PackFive(codes[10], codes[11], codes[12], codes[13], codes[14]);
    uint d = AlphaQ6PackFive(codes[15], 0u, 0u, 0u, 0u) & 7u;
    uint4 block = AstcFitPackLiteralQ256(uint4(rgb, first), uint4(rgb, last), true);
    block.x = (block.x & ~2047u) | 0x43u;
    block.zw |= uint2(reversebits((c >> 6u) | (d << 7u)), reversebits(a | (b << 13u) | (c << 26u)));
    return block;
}

bool TryScalarFirstPass(float4 pixels[16], float4 rawLow, float4 rawHigh, out uint4 block)
{
    block = 0u;
    // Unorm alpha spans of 8–64 bytes. Avoid a second conversion for large color spans.
    float alphaSpan = (rawHigh.a - rawLow.a) * 255.0;
    if (alphaSpan < 7.5 || alphaSpan > 64.5 || any(rawHigh.rgb - rawLow.rgb > 0.019))
        return false;

    uint4 low = (uint4)AstcFitSourceToBytes(rawLow);
    uint4 high = (uint4)AstcFitSourceToBytes(rawHigh);
    if (any(high.rgb - low.rgb > 2u))
        return false;

    uint alpha[16];
    float3 sum = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        alpha[i] = (uint)floor(pixels[i].a * 255.0 + 0.5);
        sum += pixels[i].rgb;
    }
    uint3 rgb = (uint3)AstcFitSourceToBytes(float4(sum / 16.0, 1.0)).rgb;
    uint first = low.a, last = high.a;
    block = PackScalarFirstPass(alpha, rgb, first, last);
    return true;
}

#if defined(ASTC_FAST_GRADIENT_INDIRECT) && defined(ASTC_ALPHA_FAST_Q6)
uint4 AlphaQ6Code4(uint4 alpha, uint4 limits, uint tail)
{
    uint4 target = alpha * 2u;
    uint4 rank = (uint4)(target > limits.x) + (uint4)(target > limits.y) +
                 (uint4)(target > limits.z) + (uint4)(target > limits.w) +
                 (uint4)(target > tail);
    uint4 folded = min(rank, 5u - rank);
    return (folded << 1u) | (uint4)(folded != rank);
}

float4 NarrowDelta4(float4 q, float lo, float hi, float span2)
{
    return (float4)(q > lo) + (float4)(q == hi) * span2;
}

bool AstcTryEncodeAlphaQ6Streaming(uint2 tile, out uint4 block)
{
    block = 0u;
    float4 r00, r01, r10, r11, g00, g01, g10, g11, b00, b01, b10, b11, a00, a01, a10, a11;
    LoadBlockSoA(tile, r00, r01, r10, r11, g00, g01, g10, g11, b00, b01, b10, b11, a00, a01, a10, a11);

    float2 rMM = MinMaxQuad4(r00, r01, r10, r11);
    float2 gMM = MinMaxQuad4(g00, g01, g10, g11);
    float2 bMM = MinMaxQuad4(b00, b01, b10, b11);
    float2 aMM = MinMaxQuad4(a00, a01, a10, a11);
    float4 rawLow = float4(rMM.x, gMM.x, bMM.x, aMM.x);
    float4 rawHigh = float4(rMM.y, gMM.y, bMM.y, aMM.y);

    float alphaSpan = (rawHigh.a - rawLow.a) * 255.0;
    bool isQ6 = (alphaSpan >= 7.5 && alphaSpan <= 64.5);
    bool isNarrowConstAlpha = (rawLow.a == rawHigh.a && rawLow.a < 1.0);
    if (any(rawHigh.rgb - rawLow.rgb > 0.019) || !(isQ6 || isNarrowConstAlpha) || all(rawLow == rawHigh))
        return false;

    uint4 low = (uint4)AstcFitSourceToBytes(rawLow);
    uint4 high = (uint4)AstcFitSourceToBytes(rawHigh);
    if (any(high.rgb - low.rgb > 2u))
        return false;

    float4 first = float4(r00.w, g00.w, b00.w, a00.w);
    float4 second = float4(first.r == rawLow.r ? rawHigh.r : rawLow.r,
                           first.g == rawLow.g ? rawHigh.g : rawLow.g,
                           first.b == rawLow.b ? rawHigh.b : rawLow.b,
                           first.a == rawLow.a ? rawHigh.a : rawLow.a);
    [branch] if (IsBinarySoAQuad(r00, g00, b00, a00, first, second))
    {
        if (IsBinarySoAQuad(r01, g01, b01, a01, first, second) &&
            IsBinarySoAQuad(r10, g10, b10, a10, first, second) &&
            IsBinarySoAQuad(r11, g11, b11, a11, first, second))
            return false;
    }

    uint4 ep0, ep1;
    uint wLow = 0u;
    uint wHigh = 0u;

    [branch] if (!isQ6)
    {
        uint3 byteSpan = high.rgb - low.rgb;
        float3 span2 = float3(byteSpan == 2u);
        r00 = NarrowDelta4(r00, rawLow.r, rawHigh.r, span2.r);
        r01 = NarrowDelta4(r01, rawLow.r, rawHigh.r, span2.r);
        r10 = NarrowDelta4(r10, rawLow.r, rawHigh.r, span2.r);
        r11 = NarrowDelta4(r11, rawLow.r, rawHigh.r, span2.r);

        g00 = NarrowDelta4(g00, rawLow.g, rawHigh.g, span2.g);
        g01 = NarrowDelta4(g01, rawLow.g, rawHigh.g, span2.g);
        g10 = NarrowDelta4(g10, rawLow.g, rawHigh.g, span2.g);
        g11 = NarrowDelta4(g11, rawLow.g, rawHigh.g, span2.g);

        b00 = NarrowDelta4(b00, rawLow.b, rawHigh.b, span2.b);
        b01 = NarrowDelta4(b01, rawLow.b, rawHigh.b, span2.b);
        b10 = NarrowDelta4(b10, rawLow.b, rawHigh.b, span2.b);
        b11 = NarrowDelta4(b11, rawLow.b, rawHigh.b, span2.b);

        float3 sumDelta = float3(
            dot(r00 + r01 + r10 + r11, 1.0),
            dot(g00 + g01 + g10 + g11, 1.0),
            dot(b00 + b01 + b10 + b11, 1.0));
        float3 lowRgb = (float3)low.rgb;
        float3 highRgb = (float3)high.rgb;
        float3 spread = highRgb - lowRgb;
        float3 mean = lowRgb + sumDelta / 16.0;
        float rgbSpan = max(spread.r, max(spread.g, spread.b));
        float3 rgbAxis = spread.r == rgbSpan ? float3(1.0, 0.0, 0.0) :
                         spread.g == rgbSpan ? float3(0.0, 1.0, 0.0) : float3(0.0, 0.0, 1.0);

        float3 d0 = float3(r00.w - r11.x, g00.w - g11.x, b00.w - b11.x);
        float3 d1 = float3(r01.z - r10.y, g01.z - g10.y, b01.z - b10.y);
        float3 d2 = float3(r10.x - r01.w, g10.x - g01.w, b10.x - b01.w);
        float3 d3 = float3(r11.y - r00.z, g11.y - g00.z, b11.y - b00.z);
        float3 rgbCov = 2.0 * (d0 * dot(d0, rgbAxis) + d1 * dot(d1, rgbAxis) +
                               d2 * dot(d2, rgbAxis) + d3 * dot(d3, rgbAxis));

        float axisEnergy = dot(rgbCov, rgbAxis);
        float3 slope = axisEnergy > 0.0 ? rgbCov / axisEnergy : spread / max(dot(spread, rgbAxis), 1.0);
        float3 firstEp = mean + slope * dot(lowRgb - mean, rgbAxis);
        float3 lastEp = mean + slope * dot(highRgb - mean, rgbAxis);
        ep0 = uint4((uint3)floor(clamp(firstEp, 0.0, 255.0) + 0.5), low.a);
        ep1 = uint4((uint3)floor(clamp(lastEp, 0.0, 255.0) + 0.5), low.a);
        if (dot((float3)ep0.rgb - (float3)ep1.rgb, float3(1.0, 1.0, 1.0)) > 0.0)
        {
            uint4 tmp = ep0;
            ep0 = ep1;
            ep1 = tmp;
        }
        float3 dir = (float3)ep1.rgb - (float3)ep0.rgb;
        float3 proj = dir * (3.0 / max(dot(dir, dir), 1e-6));
        float dBias = 0.5 + dot(lowRgb - (float3)ep0.rgb, proj);
        uint4 q0 = (uint4)clamp(r00 * proj.r + g00 * proj.g + b00 * proj.b + dBias, 0.0, 3.0);
        uint4 q1 = (uint4)clamp(r01 * proj.r + g01 * proj.g + b01 * proj.b + dBias, 0.0, 3.0);
        uint4 q2 = (uint4)clamp(r10 * proj.r + g10 * proj.g + b10 * proj.b + dBias, 0.0, 3.0);
        uint4 q3 = (uint4)clamp(r11 * proj.r + g11 * proj.g + b11 * proj.b + dBias, 0.0, 3.0);
        uint w00 = q0.w | (q0.z << 2u) | (q0.x << 8u) | (q0.y << 10u);
        uint w01 = q1.w | (q1.z << 2u) | (q1.x << 8u) | (q1.y << 10u);
        uint w10 = q2.w | (q2.z << 2u) | (q2.x << 8u) | (q2.y << 10u);
        uint w11 = q3.w | (q3.z << 2u) | (q3.x << 8u) | (q3.y << 10u);
        wLow = reversebits(w00 | (w01 << 4u) | (w10 << 16u) | (w11 << 20u));
    }
    else
    {
        float3 rgbSum = float3(
            dot(r00 + r01 + r10 + r11, 1.0),
            dot(g00 + g01 + g10 + g11, 1.0),
            dot(b00 + b01 + b10 + b11, 1.0));
        uint3 rgb = (uint3)AstcFitSourceToBytes(float4(rgbSum / 16.0, 1.0)).rgb;

        uint firstAlpha = low.a;
        uint lastAlpha = high.a;
        uint4 inner = AlphaPaletteQ6(firstAlpha, lastAlpha);
        uint4 limits = uint4(firstAlpha, inner.xyz) + inner;
        uint tail = inner.w + lastAlpha;

        uint4 c00 = AlphaQ6Code4((uint4)floor(a00 * 255.0 + 0.5), limits, tail);
        uint4 c01 = AlphaQ6Code4((uint4)floor(a01 * 255.0 + 0.5), limits, tail);
        uint4 c10 = AlphaQ6Code4((uint4)floor(a10 * 255.0 + 0.5), limits, tail);
        uint4 c11 = AlphaQ6Code4((uint4)floor(a11 * 255.0 + 0.5), limits, tail);

        uint a = AlphaQ6PackFive(c00.w, c00.z, c01.w, c01.z, c00.x);
        uint b = AlphaQ6PackFive(c00.y, c01.x, c01.y, c10.w, c10.z);
        uint c = AlphaQ6PackFive(c11.w, c11.z, c10.x, c10.y, c11.x);
        uint d = c11.y;

        ep0 = uint4(rgb, firstAlpha);
        ep1 = uint4(rgb, lastAlpha);
        wHigh = reversebits((c >> 6u) | (d << 7u));
        wLow = reversebits(a | (b << 13u) | (c << 26u));
    }

    block = AstcFitPackLiteralQ256(ep0, ep1, true);
    if (isQ6)
        block.x = (block.x & ~2047u) | 0x43u;
    block.z |= wHigh;
    block.w = wLow;
    return true;
}
#endif

#endif

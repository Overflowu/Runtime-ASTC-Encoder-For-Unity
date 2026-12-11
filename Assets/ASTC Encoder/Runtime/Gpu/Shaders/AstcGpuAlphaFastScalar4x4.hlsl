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

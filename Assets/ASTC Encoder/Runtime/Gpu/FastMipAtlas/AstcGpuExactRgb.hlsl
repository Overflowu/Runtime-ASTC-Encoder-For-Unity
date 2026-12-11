// Exact candidates for a 4x4 opaque LDR block, using 8-bit ASTC decode rounding.
uint AstcExactRgbComponent(uint first, uint last, uint weight)
{
    return (257u * ((64u - weight) * first + weight * last) + 32u) >> 14u;
}

uint AstcExactQ160Code(uint value)
{
    uint upper = value >> 7u;
    uint pair = (value ^ (upper * 255u)) >> 1u;
    uint remainder = pair & 3u;
    uint quint = remainder == 0u ? 0u : remainder + 1u;
    return (quint << 5u) | ((pair >> 2u) << 1u) | upper;
}

uint AstcPackExactEndpointQuints(uint a, uint b, uint c)
{
    uint quint = AstcPack3Quints(a >> 5u, b >> 5u, c >> 5u);
    return (a & 31u) | ((quint & 7u) << 5u)
        | ((b & 31u) << 8u) | (((quint >> 3u) & 3u) << 13u)
        | ((c & 31u) << 15u) | ((quint >> 5u) << 20u);
}

bool AstcTryExactSingleChannel(uint3 low, uint3 high, uint channel, out uint4 block)
{
    block = 0u;
    float inverseSpan = rcp((float)(high[channel] - low[channel]));
    uint codes[16];
    bool exact = true;
    [unroll] for (uint texel = 0u; texel < 16u; ++texel)
    {
        uint value = (g_AstcPackedBlock[texel] >> (8u * channel)) & 255u;
        float binCenter = ((float)value + 0.5) * (256.0 / 257.0) - 0.5 / 257.0;
        float weight = saturate((binCenter - (float)low[channel]) * inverseSpan);
        uint decodedWeight;
        codes[texel] = AstcQuantizeWeight(weight, ASTC_QUANT_12, decodedWeight);
        exact = exact && AstcExactRgbComponent(low[channel], high[channel], decodedWeight) == value;
    }
    if (!exact)
        return false;

    [unroll] for (uint group = 0u; group < 3u; ++group)
    {
        uint i = group * 5u;
        uint a = codes[i], b = codes[i + 1u], c = codes[i + 2u], d = codes[i + 3u], e = codes[i + 4u];
        uint t = AstcPack5Trits(a >> 2u, b >> 2u, c >> 2u, d >> 2u, e >> 2u);
        uint bits = (a & 3u) | ((t & 3u) << 2u)
            | ((b & 3u) << 4u) | (((t >> 2u) & 3u) << 6u)
            | ((c & 3u) << 8u) | (((t >> 4u) & 1u) << 10u)
            | ((d & 3u) << 11u) | (((t >> 5u) & 3u) << 13u)
            | ((e & 3u) << 15u) | ((t >> 7u) << 17u);
        AstcWriteBits128(block, group * 18u, 18u, bits);
    }
    uint tail = AstcPack5Trits(codes[15] >> 2u, 0u, 0u, 0u, 0u);
    AstcWriteBits128(block, 54u, 4u, (codes[15] & 3u) | ((tail & 3u) << 2u));
    block = AstcReverse128(block);
    AstcWriteBits128(block, 0u, 11u, 0x251u);
    AstcWriteBits128(block, 13u, 4u, ASTC_CEM_LDR_RGB_DIRECT);
    [unroll] for (uint c = 0u; c < 3u; ++c)
    {
        AstcWriteBits128(block, 17u + c * 16u, 8u, low[c]);
        AstcWriteBits128(block, 25u + c * 16u, 8u, high[c]);
    }
    return true;
}

bool AstcTryExactTwoChannels(uint3 low, uint3 high, uint primary, uint secondary, out uint4 block)
{
    uint2 first = uint2(low[primary], low[secondary]);
    uint2 last = uint2(high[primary], high[secondary]);
    uint2 middle0 = uint2(AstcExactRgbComponent(first.x, last.x, 21u), AstcExactRgbComponent(first.y, last.y, 21u));
    uint2 middle1 = uint2(AstcExactRgbComponent(first.x, last.x, 43u), AstcExactRgbComponent(first.y, last.y, 43u));
    uint2 weights = 0u;
    bool exact = true;
    [unroll] for (uint texel = 0u; texel < 16u; ++texel)
    {
        uint packed = g_AstcPackedBlock[texel];
        uint2 value = uint2(packed >> (8u * primary), packed >> (8u * secondary)) & 255u;
        uint a = value.x == first.x ? 0u : value.x == middle0.x ? 1u : value.x == middle1.x ? 2u : 3u;
        uint b = value.y == first.y ? 0u : value.y == middle0.y ? 1u : value.y == middle1.y ? 2u : 3u;
        exact = exact && (a != 3u || value.x == last.x) && (b != 3u || value.y == last.y);
        if (texel < 8u)
            weights.x |= (a | (b << 2u)) << ((texel & 7u) * 4u);
        else
            weights.y |= (a | (b << 2u)) << ((texel & 7u) * 4u);
    }

    block = 0u;
    if (!exact)
        return false;

    block.z = AstcReverseBits32(weights.y);
    block.w = AstcReverseBits32(weights.x);
    AstcWriteBits128(block, 0u, 11u, 0x442u);
    AstcWriteBits128(block, 13u, 4u, 9u);
    AstcWriteBits128(block, 62u, 2u, secondary);
    uint3 bases = (low & 127u) << 1u;
    uint3 offsets = (low & 128u) | ((high - low) << 1u);
    uint group0 = AstcPackExactEndpointQuints(
        AstcExactQ160Code(bases.r), AstcExactQ160Code(offsets.r), AstcExactQ160Code(bases.g));
    uint group1 = AstcPackExactEndpointQuints(
        AstcExactQ160Code(offsets.g), AstcExactQ160Code(bases.b), AstcExactQ160Code(offsets.b));
    AstcWriteBits128(block, 17u, 22u, group0);
    AstcWriteBits128(block, 39u, 22u, group1);
    return true;
}

bool AstcTryExactNarrowRgb(uint3 low, uint3 high, out uint4 block)
{
    block = 0u;
    uint3 span = high - low;
    if (any(span > 5u))
        return false;
    uint count = (uint)(span.r != 0u) + (uint)(span.g != 0u) + (uint)(span.b != 0u);
    uint first = span.r != 0u ? 0u : (span.g != 0u ? 1u : 2u);
    if (count == 1u)
        return AstcTryExactSingleChannel(low, high, first, block);
    if (count == 2u)
        return AstcTryExactTwoChannels(low, high, first, span.b != 0u ? 2u : 1u, block);
    return false;
}

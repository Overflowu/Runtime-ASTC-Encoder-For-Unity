int3 AstcWeatheredOrder(int3 rgb, uint channel)
{
    return channel == 0u ? rgb.gbr : channel == 1u ? rgb.rbg : rgb.rgb;
}

uint AstcWeatheredSource(int3 colors)
{
    return (uint)colors.x | ((uint)colors.y << 8u) | ((uint)colors.z << 16u);
}

int2 AstcWeatheredWeight(uint2 rank)
{
    uint2 decoded = (rank << 2u) | (rank >> 2u);
    return (int2)(decoded + uint2(decoded > 32u));
}

uint2 AstcWeatheredScore(int4 mainWeight, int4 separateWeight, int3 loTimes64, int3 signedSlope, uint4 texels)
{
    int4 red = ((loTimes64.r + signedSlope.r * mainWeight) * 257 + 32) >> 14;
    int4 green = ((loTimes64.g + signedSlope.g * mainWeight) * 257 + 32) >> 14;
    int4 blue = ((loTimes64.b + signedSlope.b * separateWeight) * 257 + 32) >> 14;
    red -= (int4)(texels & 255u);
    green -= (int4)((texels >> 8u) & 255u);
    blue -= (int4)(texels >> 16u);
    return uint2(dot(red, red) + dot(green, green), dot(blue, blue));
}

void AstcWeatheredImprove(inout uint2 rank, inout int2 sum0, inout int2 sum1, inout int2 sum2, inout int2 sum3,
                         int4 coefficients, uint4 texels, int3 loTimes64, int3 signedSlope
)
{
    uint2 leftRank = max(rank, 1u) - 1u;
    uint2 rightRank = min(rank + 1u, 15u);
    int2 before = AstcWeatheredWeight(rank);
    int2 left = AstcWeatheredWeight(leftRank) - before;
    int2 right = AstcWeatheredWeight(rightRank) - before;
    int4 main = int4(sum0.x, sum1.x, sum2.x, sum3.x) + 8;
    int4 isolated = int4(sum0.y, sum1.y, sum2.y, sum3.y) + 8;
    uint2 base = AstcWeatheredScore(main >> 4, isolated >> 4, loTimes64, signedSlope, texels);
    uint2 l = AstcWeatheredScore((main + left.x * coefficients) >> 4, (isolated + left.y * coefficients) >> 4,
                               loTimes64, signedSlope, texels);
    uint2 r = AstcWeatheredScore((main + right.x * coefficients) >> 4, (isolated + right.y * coefficients) >> 4,
                               loTimes64, signedSlope, texels);
    bool2 pickLeft = (l < base) && (l <= r);
    bool2 pickRight = (r < min(base, l));
    rank = pickLeft ? leftRank : pickRight ? rightRank : rank;
    int2 delta = pickLeft ? left : pickRight ? right : 0;
    sum0 += coefficients.x * delta;
    sum1 += coefficients.y * delta;
    sum2 += coefficients.z * delta;
    sum3 += coefficients.w * delta;
}


uint4 RefineOrmWeatheredRanks(uint4 block, uint2 basePixel)
{
    uint mode = block.x & 0x1ffffu;
    if (mode != 0x107aeu && mode != 0x127aeu)
        return block;
    uint channel = (block.y >> 22u) & 3u;
    if (channel > 2u)
        return block;
    uint3 nearColor, farColor;
    DecodeOrmFixedEndpoints(block, nearColor, farColor);
    int3 low = AstcWeatheredOrder((int3)nearColor, channel);
    int3 slope = AstcWeatheredOrder((int3)farColor, channel) - low;
    int3 endpoint = low * 64;
    uint samples[16];
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 pos = basePixel + uint2(i & 3u, i >> 2u);
        int3 rgb = (int3)floor(_AstcSourceTex.Load(int3(pos, _AstcMipLevel)).rgb * 255.0 + 0.5);
        samples[i] = AstcWeatheredSource(AstcWeatheredOrder(rgb, channel));
    }
    uint3 words = reversebits(block.wzy);
    uint2 ranks[9];
    int2 weights[9];
    [unroll] for (uint node = 0u; node < 9u; ++node)
    {
        uint packed = words[node >> 2u] >> (8u * (node & 3u));
        ranks[node] = uint2(packed & 15u, (packed >> 4u) & 15u);
        weights[node] = AstcWeatheredWeight(ranks[node]);
    }
    int2 sums[16];
    sums[0] = 16 * weights[0];
    sums[1] = 5 * weights[0] + 11 * weights[1];
    sums[2] = 11 * weights[1] + 5 * weights[2];
    sums[3] = 16 * weights[2];
    sums[4] = 5 * weights[0] + 11 * weights[3];
    sums[5] = 2 * weights[0] + 3 * weights[1] + 3 * weights[3] + 8 * weights[4];
    sums[6] = 3 * weights[1] + 2 * weights[2] + 8 * weights[4] + 3 * weights[5];
    sums[7] = 5 * weights[2] + 11 * weights[5];
    sums[8] = 11 * weights[3] + 5 * weights[6];
    sums[9] = 3 * weights[3] + 8 * weights[4] + 2 * weights[6] + 3 * weights[7];
    sums[10] = 8 * weights[4] + 3 * weights[5] + 3 * weights[7] + 2 * weights[8];
    sums[11] = 11 * weights[5] + 5 * weights[8];
    sums[12] = 16 * weights[6];
    sums[13] = 5 * weights[6] + 11 * weights[7];
    sums[14] = 11 * weights[7] + 5 * weights[8];
    sums[15] = 16 * weights[8];
    AstcWeatheredImprove(ranks[0], sums[0], sums[1], sums[4], sums[5], int4(16, 5, 5, 2),
        uint4(samples[0], samples[1], samples[4], samples[5]), endpoint, slope);
    AstcWeatheredImprove(ranks[2], sums[2], sums[3], sums[6], sums[7], int4(5, 16, 2, 5),
        uint4(samples[2], samples[3], samples[6], samples[7]), endpoint, slope);
    AstcWeatheredImprove(ranks[6], sums[8], sums[9], sums[12], sums[13], int4(5, 2, 16, 5),
        uint4(samples[8], samples[9], samples[12], samples[13]), endpoint, slope);
    AstcWeatheredImprove(ranks[8], sums[10], sums[11], sums[14], sums[15], int4(2, 5, 5, 16),
        uint4(samples[10], samples[11], samples[14], samples[15]), endpoint, slope);
    AstcWeatheredImprove(ranks[1], sums[1], sums[2], sums[5], sums[6], int4(11, 11, 3, 3),
        uint4(samples[1], samples[2], samples[5], samples[6]), endpoint, slope);
    AstcWeatheredImprove(ranks[3], sums[4], sums[5], sums[8], sums[9], int4(11, 3, 11, 3),
        uint4(samples[4], samples[5], samples[8], samples[9]), endpoint, slope);
    AstcWeatheredImprove(ranks[5], sums[6], sums[7], sums[10], sums[11], int4(3, 11, 3, 11),
        uint4(samples[6], samples[7], samples[10], samples[11]), endpoint, slope);
    AstcWeatheredImprove(ranks[7], sums[9], sums[10], sums[13], sums[14], int4(3, 3, 11, 11),
        uint4(samples[9], samples[10], samples[13], samples[14]), endpoint, slope);
    AstcWeatheredImprove(ranks[4], sums[5], sums[6], sums[9], sums[10], int4(8, 8, 8, 8),
        uint4(samples[5], samples[6], samples[9], samples[10]), endpoint, slope);
    words = 0u;
    [unroll] for (uint node = 0u; node < 9u; ++node)
    {
        uint packed = ranks[node].x | (ranks[node].y << 4u);
        words[node >> 2u] |= packed << (8u * (node & 3u));
    }
    return uint4(block.x, (block.y & 0x00ffffffu) | reversebits(words.z),
        reversebits(words.y), reversebits(words.x));
}

bool AstcTryFastAlphaAxisRamp(float4 pixels[16], out uint4 block)
{
    block = 0u;
    float4 origin = pixels[0];
    float4 end = pixels[15];
    float2 span = abs(end.gb - origin.gb);
    if (any(span <= 0.0) || any(span > 0.027) || end.r != origin.r || end.a != origin.a || end.b < origin.b)
        return false;

    [unroll] for (uint row = 0u; row < 4u; ++row)
    {
        float green = pixels[row * 4u].g;
        [unroll] for (uint column = 0u; column < 4u; ++column)
            if (any(pixels[row * 4u + column] != float4(origin.r, green, pixels[column].b, origin.a)))
                return false;
    }
    uint4 low = (uint4)AstcFitSourceToBytes(min(origin, end));
    uint4 high = (uint4)AstcFitSourceToBytes(max(origin, end));
    if (high.g - low.g != 3u)
        return false;

    float4 sample = float4(pixels[4].g, pixels[8].g, pixels[1].b, pixels[2].b);
    float3 first = float3(sample.xyz);
    uint3 firstBytes = (uint3)AstcFitSourceToBytes(float4(first, 1.0)).rgb;
    uint lastByte = (uint)AstcFitSourceToBytes(float4(sample.w, 0.0, 0.0, 1.0)).r;
    uint2 greenSteps = firstBytes.xy - low.g;
    uint3 blueSteps = uint3(firstBytes.z, lastByte, high.b) - low.b;
    if (blueSteps.z > 3u || any(blueSteps.xy > blueSteps.z))
        return false;
    uint selector = blueSteps.x | (blueSteps.y << 2u) | (blueSteps.z << 4u);
    uint2 weights;
    if (origin.g < end.g)
    {
        if (any(greenSteps != uint2(1u, 2u)) || selector != 0x39u)
            return false;
        weights = uint2(0xad000000u, 0x00251421u);
    }
    else
    {
        if (any(greenSteps != uint2(2u, 1u)))
            return false;
        switch (selector)
        {
            case 0x15u: weights = uint2(0x21000000u, 0x82949004u); break;
            case 0x29u: weights = uint2(0x21000000u, 0x82b49005u); break;
            case 0x24u: weights = uint2(0x29000000u, 0x82159000u); break;
            case 0x10u: weights = uint2(0x01000000u, 0x82109000u); break;
            default: return false;
        }
    }
    block = AstcFitPackLiteralQ256(low, high, true);
    block.x = (block.x & ~2047u) | 0x403u;
    block.zw |= weights | uint2(2u << 20u, 0u);
    return true;
}

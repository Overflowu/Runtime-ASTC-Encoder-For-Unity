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

#if defined(ASTC_FAST_GRADIENT_INDIRECT) && (defined(ASTC_ALPHA_FAST_AXIS) || defined(ASTC_FAST_GRADIENT_ENCODE))
uint4 AlphaAxisSrgbBytes4(float4 c)
{
    float4 r = sqrt(sqrt(max(c, 0.0)));
    float4 nl = (((20.751915 * r - 85.588181) * r + 286.319427) * r + 49.999340) * r - 16.473646;
    float4 bytes = floor((c <= 0.0031308 ? c * 3294.6 : nl) + 0.5);
    return (uint4)min(bytes, 255.0);
}

uint AlphaAxisSrgbByte1(float c)
{
    float r = sqrt(sqrt(max(c, 0.0)));
    float nl = (((20.751915 * r - 85.588181) * r + 286.319427) * r + 49.999340) * r - 16.473646;
    float bytes = floor((c <= 0.0031308 ? c * 3294.6 : nl) + 0.5);
    return (uint)min(bytes, 255.0);
}

bool AstcTryFastAlphaAxisRampStreaming(uint2 tile, out uint4 block)
{
    block = 0u;
    uint2 origin = tile * 4u;

    float4 p00 = _AstcSourceTex.Load(int3(origin, 0));
    float4 p01 = _AstcSourceTex.Load(int3(origin + uint2(1u, 0u), 0));
    float4 p02 = _AstcSourceTex.Load(int3(origin + uint2(2u, 0u), 0));
    float4 p03 = _AstcSourceTex.Load(int3(origin + uint2(3u, 0u), 0));
    float originR = p00.r;
    float originA = p00.a;
    float g0 = p00.g;
    float4 colB = float4(p00.b, p01.b, p02.b, p03.b);
    float spanB = colB.w - colB.x;
    if (spanB <= 0.0 || spanB > 0.027 ||
        any(float3(p01.r, p02.r, p03.r) != originR) ||
        any(float3(p01.a, p02.a, p03.a) != originA) ||
        any(float3(p01.g, p02.g, p03.g) != g0))
        return false;

    float4 q0 = _AstcSourceTex.Load(int3(origin + uint2(0u, 1u), 0));
    float4 q1 = _AstcSourceTex.Load(int3(origin + uint2(1u, 1u), 0));
    float4 q2 = _AstcSourceTex.Load(int3(origin + uint2(2u, 1u), 0));
    float4 q3 = _AstcSourceTex.Load(int3(origin + uint2(3u, 1u), 0));
    float g1 = q0.g;
    bool rowsOk =
        all(float4(q0.r, q1.r, q2.r, q3.r) == originR) &&
        all(float4(q0.a, q1.a, q2.a, q3.a) == originA) &&
        all(float3(q1.g, q2.g, q3.g) == g1) &&
        all(float4(q0.b, q1.b, q2.b, q3.b) == colB);

    q0 = _AstcSourceTex.Load(int3(origin + uint2(0u, 2u), 0));
    q1 = _AstcSourceTex.Load(int3(origin + uint2(1u, 2u), 0));
    q2 = _AstcSourceTex.Load(int3(origin + uint2(2u, 2u), 0));
    q3 = _AstcSourceTex.Load(int3(origin + uint2(3u, 2u), 0));
    float g2 = q0.g;
    rowsOk = rowsOk &&
        all(float4(q0.r, q1.r, q2.r, q3.r) == originR) &&
        all(float4(q0.a, q1.a, q2.a, q3.a) == originA) &&
        all(float3(q1.g, q2.g, q3.g) == g2) &&
        all(float4(q0.b, q1.b, q2.b, q3.b) == colB);

    q0 = _AstcSourceTex.Load(int3(origin + uint2(0u, 3u), 0));
    q1 = _AstcSourceTex.Load(int3(origin + uint2(1u, 3u), 0));
    q2 = _AstcSourceTex.Load(int3(origin + uint2(2u, 3u), 0));
    q3 = _AstcSourceTex.Load(int3(origin + uint2(3u, 3u), 0));
    float g3 = q0.g;
    rowsOk = rowsOk &&
        all(float4(q0.r, q1.r, q2.r, q3.r) == originR) &&
        all(float4(q0.a, q1.a, q2.a, q3.a) == originA) &&
        all(float3(q1.g, q2.g, q3.g) == g3) &&
        all(float4(q0.b, q1.b, q2.b, q3.b) == colB);

    float4 rowG = float4(g0, g1, g2, g3);
    float spanG = abs(g3 - g0);
    if (!rowsOk || spanG <= 0.0 || spanG > 0.027)
        return false;

    uint4 gbEnds = AlphaAxisSrgbBytes4(float4(min(rowG.x, rowG.w), max(rowG.x, rowG.w), colB.x, colB.w));
    if (gbEnds.y - gbEnds.x != 3u || gbEnds.w - gbEnds.z > 3u)
        return false;

    uint4 midBytes = AlphaAxisSrgbBytes4(float4(rowG.y, rowG.z, colB.y, colB.z));
    uint2 greenSteps = midBytes.xy - gbEnds.x;
    uint3 blueSteps = uint3(midBytes.z, midBytes.w, gbEnds.w) - gbEnds.z;
    if (any(blueSteps.xy > blueSteps.z))
        return false;
    uint selector = blueSteps.x | (blueSteps.y << 2u) | (blueSteps.z << 4u);
    uint2 weights;
    if (rowG.x < rowG.w)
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
    uint rByte = AlphaAxisSrgbByte1(originR);
    uint aByte = (uint)floor(saturate(originA) * 255.0 + 0.5);
    uint4 low = uint4(rByte, gbEnds.x, gbEnds.z, aByte);
    uint4 high = uint4(rByte, gbEnds.y, gbEnds.w, aByte);
    block = AstcFitPackLiteralQ256(low, high, true);
    block.x = (block.x & ~2047u) | 0x403u;
    block.zw |= weights | uint2(2u << 20u, 0u);
    return true;
}
#endif

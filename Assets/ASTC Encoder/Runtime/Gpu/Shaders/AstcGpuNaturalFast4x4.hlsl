struct NaturalQuad
{
    float4 red;
    float4 green;
    float4 blue;
};

NaturalQuad LoadNaturalQuad(uint2 coord, inout float4 alphaSum)
{
    float4 a = _AstcSourceTex.Load(int3(coord + uint2(0, 1), 0));
    float4 b = _AstcSourceTex.Load(int3(coord + uint2(1, 1), 0));
    float4 c = _AstcSourceTex.Load(int3(coord + uint2(1, 0), 0));
    float4 d = _AstcSourceTex.Load(int3(coord, 0));
    alphaSum += float4(a.a, b.a, c.a, d.a);
    NaturalQuad q;
    q.red = float4(a.r, b.r, c.r, d.r);
    q.green = float4(a.g, b.g, c.g, d.g);
    q.blue = float4(a.b, b.b, c.b, d.b);
    return q;
}

struct LumaStatistics
{
    float3 colorSum;
    float3 colorTimedLuma;
    float lumaSquareSum;
};

float4 ToSrgbBytes(float4 input)
{
    float4 root = sqrt(input);
    float4 nonlinear = (((-78.9408264 * root + 214.911743) * root - 240.939545) * root +
                        369.214325) * root - 9.43619061;
    return floor((input <= 0.0031308 ? input * 3294.6 : nonlinear) + 0.5);
}

float4 AccumulateLumaQuad(NaturalQuad quad, inout LumaStatistics sums)
{
    float4 r = quad.red;
    float4 g = quad.green;
    float4 b = quad.blue;
    // Scale by four to keep the moments integer-valued.
    float4 luma = r + g + g + b;
    sums.colorSum += float3(dot(r, 1.0), dot(g, 1.0), dot(b, 1.0));
    sums.colorTimedLuma += float3(dot(r, luma), dot(g, luma), dot(b, luma));
    sums.lumaSquareSum += dot(luma, luma);
    return luma;
}

uint PackQuadRanks(float4 luma, float lo, float scale)
{
    // The extrema come from the same four quads. The shifted rank is in [0.5, 15.5].
    uint4 ranks = (uint4)((luma - lo) * scale + 0.5);
    return ranks.w | (ranks.z << 4u) | (ranks.x << 16u) | (ranks.y << 20u);
}

uint4 FitLumaQuads(LumaStatistics sums, float4 luma0, float4 luma1, float4 luma2, float4 luma3)
{
    float4 minimum = min(min(luma0, luma1), min(luma2, luma3));
    float4 maximum = max(max(luma0, luma1), max(luma2, luma3));
    float lo = min(min(minimum.x, minimum.y), min(minimum.z, minimum.w));
    float hi = max(max(maximum.x, maximum.y), max(maximum.z, maximum.w));
    float lumaSum = sums.colorSum.r + 2.0 * sums.colorSum.g + sums.colorSum.b;
    float3 mean = sums.colorSum / 16.0;
    float lumaMean = lumaSum / 16.0;
    float3 covariance = sums.colorTimedLuma - mean * lumaSum;
    float variance = sums.lumaSquareSum - lumaMean * lumaSum;
    float3 direction = covariance * rcp(max(variance, 1e-6));
    float3 first = mean + (lo - lumaMean) * direction;
    float3 last = mean + (hi - lumaMean) * direction;
    float4 decodedFirst, decodedLast;
    uint4 firstBytes = (uint4)floor(clamp(float4(first, 255.0), 0.0, 255.0) + 0.5);
    uint4 lastBytes = (uint4)floor(clamp(float4(last, 255.0), 0.0, 255.0) + 0.5);
    uint4 low = AstcFitQuantizeQ192(firstBytes, false, decodedFirst);
    uint4 high = AstcFitQuantizeQ192(lastBytes, false, decodedLast);
    bool exchange = dot(decodedFirst.rgb - decodedLast.rgb, float3(1, 1, 1)) > 0.0;
    float scale = 15.0 / max(hi - lo, 1.0);
    uint2 bits = uint2(PackQuadRanks(luma0, lo, scale) | (PackQuadRanks(luma1, lo, scale) << 8u),
                       PackQuadRanks(luma2, lo, scale) | (PackQuadRanks(luma3, lo, scale) << 8u));
    if (exchange)
        bits = ~bits;
    uint4 block = AstcFitPackQ192(exchange ? high : low, exchange ? low : high, false);
    block.zw |= uint2(reversebits(bits.y), reversebits(bits.x));
    return block;
}

NaturalQuad LoadNaturalBytes(uint2 coord, inout float4 alphaSum, out uint4 packed)
{
    NaturalQuad q = LoadNaturalQuad(coord, alphaSum);
    q.red = ToSrgbBytes(q.red);
    q.green = ToSrgbBytes(q.green);
    q.blue = ToSrgbBytes(q.blue);
    packed = (uint4)q.red | ((uint4)q.green << 8u) | ((uint4)q.blue << 16u);
    return q;
}

bool MatchPackedColors(uint4 colors, uint first, uint second, out uint weights)
{
    bool4 matchSecond = colors == second;
    weights = dot((uint4)matchSecond, uint4(0x300u, 0xc00u, 0xcu, 0x3u));
    return all((colors == first) | matchSecond);
}

uint4 FitPointLoadedNatural(uint2 origin, out bool opaque)
{
    uint4 p0, p1, p2, p3;
    float4 alphaSum = 0.0;
    LumaStatistics sums = (LumaStatistics)0;
    float4 luma0, luma1, luma2, luma3;
    {
        NaturalQuad q0 = LoadNaturalBytes(origin, alphaSum, p0);
        luma0 = AccumulateLumaQuad(q0, sums);
    }
    {
        NaturalQuad q1 = LoadNaturalBytes(origin + uint2(2, 0), alphaSum, p1);
        luma1 = AccumulateLumaQuad(q1, sums);
    }
    {
        NaturalQuad q2 = LoadNaturalBytes(origin + uint2(0, 2), alphaSum, p2);
        luma2 = AccumulateLumaQuad(q2, sums);
    }
    {
        NaturalQuad q3 = LoadNaturalBytes(origin + uint2(2, 2), alphaSum, p3);
        luma3 = AccumulateLumaQuad(q3, sums);
    }
    // RGBA8 alpha is held as float32. A single nonopaque texel is at least 1/255 below one.
    opaque = all(alphaSum == 4.0);
    if (!opaque)
        return 0u;
    uint first = p0.w;
    uint4 differing = (p0 ^ first) | (p1 ^ first) | (p2 ^ first) | (p3 ^ first);
    uint diff = differing.x | differing.y | differing.z | differing.w;
    if (diff == 0u)
        return AstcEncodeVoidExtentLDR(uint4((first >> uint3(0, 8, 16)) & 255u, 255u) * 257u);

    uint second = first ^ diff;
    uint a, b, c, d;
    if (MatchPackedColors(p0, first, second, a) && MatchPackedColors(p1, first, second, b) &&
        MatchPackedColors(p2, first, second, c) && MatchPackedColors(p3, first, second, d))
    {
        uint4 lo = uint4((first >> uint3(0, 8, 16)) & 255u, 255u);
        uint4 hi = uint4((second >> uint3(0, 8, 16)) & 255u, 255u);
        uint ranks = a | (b << 4u) | (c << 16u) | (d << 20u);
        bool exchange = dot(lo.rgb, 1u) > dot(hi.rgb, 1u);
        uint4 block = AstcFitPackLiteralQ256(exchange ? hi : lo, exchange ? lo : hi, true);
        block.w = reversebits(exchange ? ~ranks : ranks);
        return block;
    }

    return FitLumaQuads(sums, luma0, luma1, luma2, luma3);
}

#if defined(ASTC_NATURAL_FAST_TEXTURE)
Texture2D<uint> _GradientGateRead;
#endif

#if defined(ASTC_FAST_GRADIENT_INDIRECT)
[numthreads(16, 8, 1)]
#else
[numthreads(8, 8, 1)]
#endif
#if defined(ASTC_FIT_STRIP)
void EncodeFastNaturalStrip(uint2 tile : SV_DispatchThreadID)
#elif defined(ASTC_NATURAL_FAST_TEXTURE)
void EncodeFastNaturalTexture(uint2 tile : SV_DispatchThreadID)
#else
void EncodeFastNatural(uint2 tile : SV_DispatchThreadID)
#endif
{
#if defined(ASTC_NATURAL_FAST_TEXTURE)
    if (_GradientGateRead.Load(int3(0, 0, 0)) != k_FastRouteNatural)
        return;
#endif
    if (any(tile >= uint2(_AstcBlockCountX, _AstcBlockCountY)))
        return;

    uint2 origin = tile * 4u + uint2(0u, _AstcSrcYOffset);
    bool opaque;
    uint4 block = FitPointLoadedNatural(origin, opaque);
    if (!opaque)
    {
#if defined(ASTC_FAST_GRADIENT_INDIRECT)
        QueueGradientFallback(tile);
        return;
#else
        float4 pixels[16], low, high, sum;
        if (!AstcLoadFit4x4(tile, true, pixels, low, high, sum, block))
        {
            uint2 error;
            block = AstcFitFast4x4(pixels, low, high, sum, 4u, error);
        }
#endif
    }
    _AstcDestTex[tile] = block;
}

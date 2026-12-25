#ifndef ASTC_GPU_FIT_4X4_HLSL
#define ASTC_GPU_FIT_4X4_HLSL

#if defined(ASTC_FIT_SRGB_SOURCE)
#include "AstcGpuColor.hlsl"
#else
#include "AstcGpuBise.hlsl"
#endif
#include "AstcGpuExactGrayAlpha.hlsl"

bool AstcFitUsesSrgbSource()
{
#if defined(ASTC_FIT_STATIC_LINEAR)
    return false;
#elif defined(ASTC_FIT_ALWAYS_SRGB)
    return true;
#elif defined(ASTC_FIT_SRGB_SOURCE)
    return _AstcIsSRGB != 0u;
#else
    return false;
#endif
}

uint4 AstcFitDecodeBytes(uint4 weightedEndpoints)
{
    // Each weight pair sums to 64. The sRGB profile expands an endpoint
    // to (byte << 8) | 0x80 before interpolation in astcenc.
    bool srgb = AstcFitUsesSrgbSource();
    uint scale = srgb ? 256u : 257u;
    uint bias = srgb ? 8224u : 32u;
    return (weightedEndpoints * scale + bias) >> 14u;
}

uint4 AstcFitQuantizeQ192(uint4 bytes, bool alpha, out float4 decoded)
{
    // Q192 keeps three of every four bytes in the lower half and mirrors
    // those levels in the upper half. Keep the four channels vectorized.
    uint4 sign = bytes >> 7u;
    uint4 mirror = sign * 255u;
    uint4 lower = bytes ^ mirror;
    uint4 trit = min(lower & 3u, 2u);
    uint4 code = (trit << 6u) | ((lower >> 2u) << 1u) | sign;
    decoded = (float4)(((lower & ~3u) | trit) ^ mirror);
    code.a = alpha ? code.a : 0u;
    decoded.a = alpha ? decoded.a : bytes.a;
    return code;
}

// Direct Q48 has 24 lower-half levels and a reflected upper half. Computing
// the rank arithmetically avoids a divergent search through the color table.
uint4 AstcFitQuantizeQ48(uint4 value, out float4 decoded)
{
    uint4 sign = value >> 7u;
    uint4 mirror = sign * 255u;
    uint4 lower = value ^ mirror;
    uint4 rank = min((lower * 23u + 62u) / 124u, 23u);
    uint4 group = rank / 3u;
    uint4 trit = rank - group * 3u;
    // Invert Q48 using the group and trit already available before packing.
    uint4 lowerByte = ((group << 6u) + group + trit * 22u) >> 2u;
    decoded = (float4)(lowerByte ^ mirror);
    return (trit << 4u) | (group << 1u) | sign;
}

uint4 AstcFitPackDualQ48(uint4 l, uint4 h)
{
    uint a = AstcPack5Trits(l.r >> 4, h.r >> 4, l.g >> 4, h.g >> 4, l.b >> 4);
    uint b = AstcPack5Trits(h.b >> 4, l.a >> 4, h.a >> 4, 0u, 0u);
    l &= 15u;
    h &= 15u;
    uint first = l.r | ((a & 3u) << 4) | (h.r << 6) | (((a >> 2) & 3u) << 10)
               | (l.g << 12) | (((a >> 4) & 1u) << 16) | (h.g << 17)
               | (((a >> 5) & 3u) << 21) | (l.b << 23) | ((a >> 7) << 27);
    uint last = h.b | ((b & 3u) << 4) | (l.a << 6) | (((b >> 2) & 3u) << 10)
              | (h.a << 12) | (((b >> 4) & 1u) << 16);
    return uint4(0x18442u | (first << 17), (first >> 15) | (last << 13) | (3u << 30), 0u, 0u);
}

uint4 AstcFitPackLiteralQ256(uint4 low, uint4 high, bool alpha)
{
    uint mode = alpha ? 0x18042u : 0x10053u;
    uint4 block = uint4(mode | (low.r << 17u) | (high.r << 25u),
                        (high.r >> 7u) | (low.g << 1u) | (high.g << 9u) |
                        (low.b << 17u) | (high.b << 25u),
                        high.b >> 7u, 0u);
    if (alpha)
        block.z |= (low.a << 1u) | (high.a << 9u);
    return block;
}

uint4 AstcFitPackQ192(uint4 l, uint4 h, bool alpha)
{
    uint t = AstcPack5Trits(l.r>>6,h.r>>6,l.g>>6,h.g>>6,l.b>>6);
    uint u = AstcPack5Trits(h.b>>6,alpha ? l.a>>6 : 0u,alpha ? h.a>>6 : 0u,0,0);
    l &= 63u; h &= 63u;
    uint lo = l.r | ((t&3u)<<6) | (h.r<<8) | (((t>>2)&3u)<<14)
        | (l.g<<16) | (((t>>4)&1u)<<22) | (h.g<<23) | (((t>>5)&3u)<<29);
    uint hi = l.b | (((t>>7)&1u)<<6) | (h.b<<7) | ((u&3u)<<13);
    if (alpha) hi |= (l.a<<15) | (((u>>2)&3u)<<21) | (h.a<<23) | (((u>>4)&1u)<<29);
    return uint4((alpha?0x18053u:0x10242u) | (lo<<17), (lo>>15)|(hi<<16), hi>>16,0);
}

#if defined(ASTC_FIT_SRGB_SOURCE)
float4 AstcFitSourceToBytes(float4 color)
{
    if (AstcFitUsesSrgbSource())
    {
        float3 nonlinear = 1.055 * pow(max(color.rgb, 1e-8), 5.0 / 12.0) - 0.055;
        color.rgb = lerp(nonlinear, color.rgb * 12.92, float3(color.rgb <= 0.0031308));
    }
    return floor(color * 255.0 + 0.5);
}

#if defined(ASTC_FIT_GRADIENT_PREFIX)
#include "AstcGpuGradient4x4.hlsl"
#endif

bool TryScalarQ6(float4 pixels[16], float4 minimum, float4 maximum, float4 sum, out uint4 block);

// The stock Q256 opaque endpoint fit is an axis-only regression when only one
// byte channel varies. Keep its exact half-rank bias, including the G tie
// behavior, and skip the general RGB/alpha endpoint solver.
bool TryOrmExactOpaqueQ8(float4 pixels[16], float4 low, float4 high, float4 sum, out uint4 block)
{
    block = 0u;
    float3 span = high.rgb - low.rgb;
    float width = max(span.r, max(span.g, span.b));
    if (low.a != 255.0 || width == 0.0 || width > 12.0 || dot(span, 1.0) != width)
        return false;

    uint axis = span.r == width ? 0u : span.g == width ? 1u : 2u;
    float projection = width * (7.0 / (width * width));
    float bias = 0.5 - low[axis] * projection;
    bias += (0.49805 - (sum[axis] / 16.0) / 257.0) * projection;
    uint2 weights = 0u;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint rank = (uint)clamp(pixels[i][axis] * projection + bias, 0.0, 7.0);
        weights[i >> 3u] |= rank << (3u * (i & 7u));
    }
    block = AstcFitPackLiteralQ256((uint4)low, (uint4)high, false);
    block.z |= reversebits(weights.y >> 8u);
    block.w = reversebits(weights.x | (weights.y << 24u));
    return true;
}

bool AstcLoadFit4x4(uint2 blockIndex, bool readAlpha, out float4 pixels[16],
                    out float4 low, out float4 high, out float4 sum, out uint4 exactBlock)
{
    uint2 lastTexel = uint2(_AstcSrcWidth, _AstcSrcHeight) - 1u;
    float4 sourceLow = 1.0, sourceHigh = 0.0;
    sum = 0.0;
    low = 0.0;
    high = 0.0;
    exactBlock = 0u;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 pos = min(blockIndex * 4u + uint2(i & 3u, i >> 2u), lastTexel);
        #if defined(ASTC_FIT_STRIP)
        pos.y += _AstcSrcYOffset;
#endif
        float4 color = saturate(_AstcSourceTex.Load(int3(pos, _AstcMipLevel)));
        if (!readAlpha) color.a = 1.0;
        pixels[i] = floor(color * 255.0 + 0.5);
        sum += pixels[i];
        sourceLow = min(sourceLow, color);
        sourceHigh = max(sourceHigh, color);
    }

    low = floor(sourceLow * 255.0 + 0.5);
    high = floor(sourceHigh * 255.0 + 0.5);
    sourceLow = low;
    sourceHigh = high;
    if (all(sourceLow == sourceHigh))
    {
        exactBlock = AstcEncodeVoidExtentLDR((uint4)low * 257u);
        return true;
    }

#if defined(ASTC_FIT_GRADIENT_PREFIX)
    if (_AstcMipLevel == 0u && all(blockIndex * 4u + 3u <= lastTexel) &&
        AstcTryNarrowSrgbGradient(pixels, sourceLow, sourceHigh, exactBlock))
        return true;
#endif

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
        uint4 firstBytes = (uint4)first;
        uint4 secondBytes = (uint4)second;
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
#endif

#if defined(ASTC_FIT_SRGB_SOURCE)
#include "AstcGpuFitChannels4x4.hlsl"
#endif

uint4 AstcFitFast4x4(float4 pixels[16], float4 low, float4 high, float4 sum, uint2 extent, out uint2 error)
{
    error = 0u;
    float4 spread = high - low;
#if defined(ASTC_FIT_SRGB_SOURCE)
    float rgbSpread = max(spread.r, max(spread.g, spread.b));
    if (spread.a >= 32.0 && rgbSpread <= max(8.0, 0.12 * spread.a))
        return AstcFitAlphaDominant4x4(pixels, low, high, sum, extent, error);

    uint4 independentBlock;
    if (AstcFitIndependentRgb4x4(pixels, low, high, sum / 16.0, extent, error, independentBlock))
        return independentBlock;
#endif
    if (all(spread == 0.0))
        return AstcEncodeVoidExtentLDR((uint4)low * 257u);

    if (!AstcFitUsesSrgbSource() && all(spread.rgb == 0.0) && low.r == low.g && low.g == low.b)
    {
        uint alphaBytes[16];
        [unroll] for (uint i = 0u; i < 16u; ++i)
            alphaBytes[i] = (uint)pixels[i].a << 24u;
        uint4 exactBlock;
        if (AstcTryExactGrayAlpha((uint)low.r, (uint)low.a, (uint)high.a, alphaBytes, exactBlock))
            return exactBlock;
    }

    float rgbSpan = max(spread.r, max(spread.g, spread.b));
    bool opaque = low.a == 255.0;
    bool opaqueNarrow = opaque && rgbSpan <= 12.0;
    bool alphaDominates = spread.a > rgbSpan;
    bool narrow = !opaque && max(rgbSpan, spread.a) <= 2.0;
    float3 rgbAxis = spread.r == rgbSpan ? float3(1,0,0) :
                     spread.g == rgbSpan ? float3(0,1,0) : float3(0,0,1);
    float4 mean = sum / 16.0;
    // Estimate the regression direction from four long, crossed baselines.
    // Their four orientations cover both X slopes and both checkerboard phases.
    // Bounds, mean and final weights still use every texel.
    float4 rgbCov = 0.0;
    float4 alphaCov = 0.0;
    static const uint2 baselines[4] = { uint2(0,14), uint2(3,13), uint2(12,2), uint2(15,1) };
    [unroll] for (uint i = 0; i < 4u; ++i)
    {
        float4 change = pixels[baselines[i].x] - pixels[baselines[i].y];
        rgbCov += change * dot(change.rgb, rgbAxis);
        alphaCov += change * change.a;
    }
    rgbCov *= 2.0;
    alphaCov *= 2.0;

    // The covariance determinant measures the part of alpha variation that
    // one color line cannot explain. Compare its gain with the coarser Q4
    // weights of a dual-plane block before fitting or packing either mode.
    float vr = dot(rgbCov.rgb, rgbAxis) / 16.0;
    float va = alphaCov.a / 16.0;
    float covariance = rgbCov.a / 16.0;
    bool dual = vr * va - covariance * covariance >
                (vr + va) * (1.0 + dot(spread, spread) / 180.0);
    // Strong coverage edges can cross between the sampled pixel pairs.
    dual = dual || (low.a == 0.0 && spread.a >= 192.0 && rgbSpan > 32.0);
    bool useAlphaAxis = alphaDominates && !dual;
    float4 axis = useAlphaAxis ? float4(0,0,0,1) : float4(rgbAxis, 0);
    float4 column = useAlphaAxis ? alphaCov : rgbCov;
    float axisEnergy = dot(column, axis);
    float4 slope = axisEnergy > 0.0 ? column / axisEnergy : spread / max(dot(spread, axis), 1.0);
    float4 first = mean + slope * dot(low - mean, axis);
    float4 last = mean + slope * dot(high - mean, axis);
    if (dual) { first.a = low.a; last.a = high.a; }
    float4 decodedLow, decodedHigh;
    uint4 loByte = (uint4)floor(clamp(first, 0.0, 255.0) + 0.5);
    uint4 hiByte = (uint4)floor(clamp(last, 0.0, 255.0) + 0.5);
    uint4 l, h;
    if (dual)
    {
        l = AstcFitQuantizeQ48(loByte, decodedLow);
        h = AstcFitQuantizeQ48(hiByte, decodedHigh);
    }
    else if (narrow || opaqueNarrow)
    {
        l = loByte; h = hiByte; decodedLow = l; decodedHigh = h;
    }
    else
    {
        l = AstcFitQuantizeQ192(loByte, !opaque, decodedLow);
        h = AstcFitQuantizeQ192(hiByte, !opaque, decodedHigh);
    }
    if (dot(decodedLow.rgb - decodedHigh.rgb, float3(1,1,1)) > 0)
    {
        uint4 t = l; l = h; h = t;
        float4 c = decodedLow; decodedLow = decodedHigh; decodedHigh = c;
    }
    // Fully opaque blocks devote alpha's endpoint bits to the RGB fit.
    uint4 block;
    if (dual) block = AstcFitPackDualQ48(l,h);
    else if (narrow || opaqueNarrow)
        block = AstcFitPackLiteralQ256(l, h, !opaque);
    else
        block = AstcFitPackQ192(l, h, !opaque);
    float4 direction = decodedHigh - decodedLow;
    float weightLimit = (dual || narrow) ? 3.0 : (opaque && !opaqueNarrow ? 15.0 : 7.0);
    float alphaScale = direction.a * (3.0 / max(direction.a * direction.a, 1e-6));
    if (dual) direction.a = 0;
    float4 projection = direction * (weightLimit / max(dot(direction,direction),1e-6));
    float bias = 0.5 - dot(decodedLow,projection);
    if (!AstcFitUsesSrgbSource())
        bias += dot(0.49805 - mean / 257.0, projection);
    uint bits = (dual || (opaque && !opaqueNarrow)) ? 4u : narrow ? 2u : 3u;
#if defined(SHADER_API_VULKAN) && !defined(ASTC_FIT_TIERS)
    uint2 pair = 0u;
    [unroll] for (uint pos=0u; pos<8u; ++pos)
    {
        uint k=7u-pos;
        float2 proj=float2(dot(pixels[k],projection),dot(pixels[k+8u],projection));
        uint2 weights=(uint2)clamp(proj+bias,0.0,weightLimit);
        if (dual)
        {
            float2 sampleAlpha=float2(pixels[k].a,pixels[k+8u].a);
            weights|=(uint2)clamp((sampleAlpha-decodedLow.a)*alphaScale+0.5,0.0,3.0)<<2u;
        }
        pair=(pair<<bits)|weights;
    }
#else
    uint2 pair = 0;
    [unroll] for (uint k = 0; k < 16; ++k)
    {
        uint weight = (uint)clamp(dot(pixels[k],projection) + bias, 0.0, weightLimit);
        if (dual)
            weight |= (uint)clamp((pixels[k].a - decodedLow.a) * alphaScale + 0.5, 0.0, 3.0) << 2;
#if defined(ASTC_FIT_TIERS)
        if ((k & 3u) < extent.x && (k >> 2u) < extent.y)
        {
            uint colorRank = dual ? weight & 3u : weight;
            uint colorWeight;
            if (dual || narrow)
                colorWeight = colorRank * 21u + (colorRank >> 1u);
            else if (opaque && !opaqueNarrow)
                colorWeight = (colorRank << 2u) + (colorRank >> 2u) + (colorRank >> 3u);
            else
                colorWeight = colorRank * 9u + (colorRank >> 2u);
            uint alphaRank = weight >> 2u;
            uint alphaWeight = dual ? alphaRank * 21u + (alphaRank >> 1u) : colorWeight;
            uint4 unquantized = uint4(colorWeight, colorWeight, colorWeight, alphaWeight);
            uint4 decoded = AstcFitDecodeBytes((uint4)decodedLow * (64u - unquantized) +
                                               (uint4)decodedHigh * unquantized);
            int4 delta = (int4)decoded - (int4)pixels[k];
            uint4 squared = (uint4)(delta * delta);
            uint rgb = squared.r + squared.g + squared.b;
            error += uint2(rgb, squared.a);
        }
#endif
        pair[k >> 3u] |= weight << (bits * (k & 7u));
    }
#endif
    uint lower = bits == 4u ? pair.x : (pair.x | (pair.y << (8u * bits)));
    uint upper = bits == 4u ? pair.y : narrow ? 0u : pair.y >> 8u;
    block.z |= reversebits(upper);
    block.w = reversebits(lower);
    return block;
}

#endif

void AstcFitWriteTritGroup(inout uint4 stream, uint start, uint bits, uint count,
                          uint a, uint b, uint c, uint d, uint e)
{
    // BISE interleaves the trit group with 2, 2, 1, 2 and 1 bits per value.
    uint trits = AstcPack5Trits(a >> bits, b >> bits, c >> bits, d >> bits, e >> bits);
    uint mask = (1u << bits) - 1u;
    AstcWriteBits128(stream, start, bits + 2u, (a & mask) | ((trits & 3u) << bits));
    if (count >= 2u)
        AstcWriteBits128(stream, start + bits + 2u, bits + 2u, (b & mask) | (((trits >> 2u) & 3u) << bits));
    if (count >= 3u)
        AstcWriteBits128(stream, start + 2u * bits + 4u, bits + 1u, (c & mask) | (((trits >> 4u) & 1u) << bits));
    if (count >= 4u)
        AstcWriteBits128(stream, start + 3u * bits + 5u, bits + 2u, (d & mask) | (((trits >> 5u) & 3u) << bits));
    if (count >= 5u)
        AstcWriteBits128(stream, start + 4u * bits + 7u, bits + 1u, (e & mask) | ((trits >> 7u) << bits));
}
uint AstcFitFullRangeWeight(uint rank)
{
    uint folded = min(rank, 5u - rank);
    uint weight = (folded * 50u) >> 2u;
    return rank == folded ? weight : 64u - weight;
}

uint AstcFitFullRangeCode(uint rank)
{
    uint folded = min(rank, 5u - rank);
    return (folded << 1u) | (uint)(rank != folded);
}

uint AstcFitQ6Symbol(uint2 ranks, uint index)
{
    uint rank = (ranks[index >> 3u] >> (3u * (index & 7u))) & 7u;
    return AstcFitFullRangeCode(rank);
}

uint4 AstcFitPackQ6Weights(uint2 ranks)
{
    uint4 weights = 0u;
    [unroll] for (uint group = 0u; group < 3u; ++group)
    {
        uint i = 5u * group;
        AstcFitWriteTritGroup(weights, 13u * group, 1u, 5u,
            AstcFitQ6Symbol(ranks, i), AstcFitQ6Symbol(ranks, i + 1u),
            AstcFitQ6Symbol(ranks, i + 2u), AstcFitQ6Symbol(ranks, i + 3u),
            AstcFitQ6Symbol(ranks, i + 4u));
    }
    AstcFitWriteTritGroup(weights, 39u, 1u, 1u,
                          AstcFitQ6Symbol(ranks, 15u), 0u, 0u, 0u, 0u);
    return AstcReverse128(weights);
}

bool TryScalarQ6(float4 pixels[16], float4 minimum, float4 maximum, float4 sum, out uint4 block)
{
    block = 0u;
    uint4 lo = (uint4)minimum;
    uint4 hi = (uint4)maximum;
    uint4 span = hi - lo;
    uint width = max(span.r, max(span.g, span.b));
    if (span.a != 0u || width == 0u || width > 8u || span.r + span.g + span.b - width > 1u)
        return false;
    uint axis = span.r == width ? 0u : (span.g == width ? 1u : 2u);
    uint start = lo[axis];
    uint4 decoded = ((start * 64u + width * uint4(12u,25u,39u,52u))*257u+32u)>>14u;
    uint4 levels = (uint4(start, decoded.xyz) + decoded) / 2u + 1u - start;
    uint lastLevel = (decoded.w + hi[axis]) / 2u + 1u - start;
    // Compare all five nearest-decode boundaries with a single packed subtract.
    const uint fields = 0x00108421u;
    const uint highBits = fields << 4u;
    uint limits = levels.x | (levels.y << 5u) | (levels.z << 10u) |
                  (levels.w << 15u) | (lastLevel << 20u);
    uint2 packed = 0u;
    [unroll] for (uint index = 0u; index < 16u; ++index)
    {
        uint scalar = (uint)pixels[index][axis] - start;
        uint compare = ((((scalar * fields) | highBits) - limits) & highBits) >> 4u;
        uint rank = ((compare * fields) >> 20u) & 7u;
        packed[index >> 3u] |= rank << (3u * (index & 7u));
    }
    uint4 mean = ((uint4)sum + 8u) >> 4u;
    bool4 selected = uint4(0u,1u,2u,3u) == axis;
    uint4 a = selected ? lo : mean;
    uint4 b = selected ? hi : mean;
    block = AstcFitPackLiteralQ256(a,b,true);
    block.x = (block.x & ~2047u) | 0x43u;
    block |= AstcFitPackQ6Weights(packed);
    return true;
}
uint4 PackOrmPlatesWeights(uint4 green, uint2 red)
{
    uint2 ranks = 0u;
    [unroll] for (uint y = 0u; y < 4u; ++y)
    {
        uint first = green[y] | (red.x << 3u);
        uint second = green[y] | (red.y << 3u);
        ranks[y >> 1u] |= (first | (second << 6u)) << (12u * (y & 1u));
    }
    return AstcFitPackQ6Weights(ranks);
}

uint OrmPlateWeight(uint rank)
{
    uint folded = min(rank, 5u - rank);
    uint low = (50u * folded) >> 2u;
    return rank <= 2u ? low : 64u - low;
}

uint4 DecodeOrmPlateRed(uint2 endpoints, uint2 ranks)
{
    uint2 w = uint2(OrmPlateWeight(ranks.x), OrmPlateWeight(ranks.y));
    uint4 grid = uint4(16u * w.x, 11u * w.x + 5u * w.y, 5u * w.x + 11u * w.y, 16u * w.y);
    uint4 weight = (grid + 8u) >> 4u;
    return ((endpoints.x * 64u + (endpoints.y - endpoints.x) * weight) * 257u + 32u) >> 14u;
}

bool TryOrmPlatesExact(float4 pixels[16], float4 low, float4 high, out uint4 block)
{
    block = 0u;
    float4 span = high - low;
    if (low.a != 255.0 || span.r > 1.0 || span.g < 1.0 || span.g > 4.0 || span.b != 0.0)
        return false;
    uint4 red = uint4(pixels[0].r, pixels[1].r, pixels[2].r, pixels[3].r);
    uint4 green = uint4(pixels[0].g, pixels[4].g, pixels[8].g, pixels[12].g);
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        if (any(pixels[i].rg != float2(red[i & 3u], green[i >> 2u])))
            return false;
    }
    uint4 start = (uint4)low, end = (uint4)high;
    uint2 redRanks = 0u;
    if (span.r != 0.0)
    {
        uint r = start.r;
        uint4 redSteps = red - r;
        uint2 endpoints;
        if (all(redSteps == uint4(1u,0u,0u,0u)))
        {
            bool lower = r < 208u;
            if (r < 2u)
                return false;
            endpoints = uint2(r - (lower ? 2u : 1u), r + (lower ? 2u : 1u));
            redRanks = lower ? uint2(3u,2u) : uint2(3u,1u);
        }
        else if (all(redSteps == uint4(1u,1u,0u,0u)))
        {
            if (r == 0u)
                return false;
            endpoints = r == 254u ? uint2(r - 2u, r + 1u) : uint2(r - 1u, r + 2u);
            redRanks = r == 254u ? uint2(4u,2u) : uint2(3u,1u);
        }
        else if (all(redSteps == uint4(1u,1u,1u,0u)))
        {
            if (r == 0u)
                return false;
            endpoints = uint2(r - (uint)(r < 176u), r + 1u);
            redRanks = r < 176u ? uint2(5u,3u) : uint2(5u,0u);
        }
        else
            return false;
        if (any(DecodeOrmPlateRed(endpoints, redRanks) != red))
            return false;
        start.r = endpoints.x;
        end.r = endpoints.y;
    }
    uint greenSpan = end.g - start.g;
    uint4 interior = (start.g * 64u + greenSpan * uint4(12u, 25u, 39u, 52u)) * 257u + 32u;
    interior >>= 14u;
    uint4 greenRanks = uint4(green.x > start.g, green.y > start.g, green.z > start.g, green.w > start.g);
    [unroll] for (uint level = 0u; level < 4u; ++level)
        greenRanks += (uint4)(green > interior[level]);
    uint4 weights = uint4(OrmPlateWeight(greenRanks.x), OrmPlateWeight(greenRanks.y),
        OrmPlateWeight(greenRanks.z), OrmPlateWeight(greenRanks.w));
    if (any((((start.g * 64u + greenSpan * weights) * 257u + 32u) >> 14u) != green))
        return false;
    block = AstcFitPackLiteralQ256(start,end,true) | PackOrmPlatesWeights(greenRanks,redRanks);
    block.x = (block.x & ~2047u) | 0x54fu;
    return true;
}

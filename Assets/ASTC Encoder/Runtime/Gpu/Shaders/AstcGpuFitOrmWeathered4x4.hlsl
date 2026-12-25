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
bool AstcFitFastOrmSparse4x4(float4 pixels[16], float4 low, float4 high, float4 sum, out uint4 block);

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
#if defined(ORM_FAST_BYTE_SOURCE)
        float4 color = _AstcSourceTex.Load(int3(pos, _AstcMipLevel));
#else
        float4 color = saturate(_AstcSourceTex.Load(int3(pos, _AstcMipLevel)));
#endif
        if (!readAlpha) color.a = 1.0;
#if defined(ORM_FAST_BYTE_SOURCE)
        pixels[i] = color * 255.0;
#else
        pixels[i] = floor(color * 255.0 + 0.5);
#endif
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

#if defined(ORM_FUSED_EARLY)
    if (all(blockIndex * 4u + 3u <= lastTexel))
    {
#if defined(ORM_OPAQUE_EXACT_Q8)
        if (TryOrmExactOpaqueQ8(pixels, low, high, sum, exactBlock))
            return true;
#endif
#if defined(ORM_OPAQUE_SCALAR)
        if (TryScalarQ6(pixels, low, high, sum, exactBlock))
#else
        if (low.a < 255.0 && TryScalarQ6(pixels, low, high, sum, exactBlock))
#endif
            return true;
        if (AstcFitFastOrmSparse4x4(pixels, low, high, sum, exactBlock))
            return true;
    }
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
uint3 AstcFastOrmEncodeQ64(float3 endpoint)
{
    return (uint3)floor(clamp(endpoint, 0.0, 255.0) * (63.0 / 255.0) + 0.5);
}

uint3 AstcFastOrmDecodeQ64(uint3 code)
{
    return (code << 2u) | (code >> 4u);
}

uint2 AstcFastOrmQ16Rank(float2 projected)
{
#if defined(ORM_LINEAR_RANKS)
    return (uint2)(saturate(projected) * 15.0 + 0.5);
#else
    float2 target = saturate(projected) * 64.0;
    bool2 upper = target > 32.0;
    float2 folded = min(target, 64.0 - target);
    bool2 highGroup = (folded > 14.5) || (upper && folded == 14.5);
    float2 middle = lerp(6.0, 23.0, float2(highGroup));
    bool2 highPair = (folded > middle) || (upper && folded == middle);
    float2 edge = middle - 4.0 + 8.0 * float2(highPair);
    uint2 rank = (uint2(highGroup) << 2u) | (uint2(highPair) << 1u) |
        uint2((folded > edge) || (upper && folded == edge));
    return rank ^ (uint2(upper) * 15u);
#endif
}

#if defined(ORM_FAST_ROTATED)
float3 AstcFastOrmRotate(float3 value, uint component)
{
    return component == 0u ? value.yzx : component == 1u ? value.zxy : value.xyz;
}

float3 AstcFastOrmUndoRotate(float3 value, uint component)
{
    return component == 0u ? value.zxy : component == 1u ? value.yzx : value.xyz;
}

bool AstcFitFastOrmSparse4x4(float4 pixels[16], float4 low, float4 high, float4 sum, out uint4 block)
{
    block = 0u;
    float3 span = high.rgb - low.rgb;
    float maxSpan = max(span.r, max(span.g, span.b));
    float minSpan = min(span.r, min(span.g, span.b));
    if (low.a != 255.0 || maxSpan > 96.0 || dot(span, 1.0) - maxSpan - minSpan <= 4.0)
        return false;

    float3 variance = 0.0, cross = 0.0;
    static const uint2 baselines[4] = {uint2(0,14), uint2(3,13), uint2(12,2), uint2(15,1)};
    [unroll] for (uint pair = 0u; pair < 4u; ++pair)
    {
        float3 delta = pixels[baselines[pair].x].rgb - pixels[baselines[pair].y].rgb;
        variance += delta * delta;
        cross += delta.yzx * delta.zxy;
    }
    variance *= 2.0;
    cross *= 2.0;
    float3 pairDet = max(0.0, variance.yzx * variance.zxy - cross * cross);
    float3 pairEnergy = max(variance.yzx + variance.zxy, 1.0);
    bool firstPair = pairDet.r * pairEnergy.g <= pairDet.g * pairEnergy.r;
    float bestDet = firstPair ? pairDet.r : pairDet.g;
    float bestEnergy = firstPair ? pairEnergy.r : pairEnergy.g;
    uint component = pairDet.b * bestEnergy < bestDet * pairEnergy.b ? 2u : firstPair ? 0u : 1u;
    float2 pairVariance = AstcFastOrmRotate(variance, component).xy;
    float pairCross = component == 0u ? cross.r : component == 1u ? cross.g : cross.b;
    bool xMajor = pairVariance.x >= pairVariance.y;
    float3 pairLow = AstcFastOrmRotate(low.rgb, component);
    float3 pairHigh = AstcFastOrmRotate(high.rgb, component);
    float3 mean = AstcFastOrmRotate(sum.rgb, component) * (1.0 / 16.0);
    float axisEnergy = max(xMajor ? pairVariance.x : pairVariance.y, 1e-6);
    float2 slope = float2(xMajor ? pairVariance.x : pairCross, xMajor ? pairCross : pairVariance.y) / axisEnergy;
    float axisLow = xMajor ? pairLow.x - mean.x : pairLow.y - mean.y;
    float axisHigh = xMajor ? pairHigh.x - mean.x : pairHigh.y - mean.y;
    float3 first = float3(mean.xy + slope * axisLow, pairLow.z);
    float3 last = float3(mean.xy + slope * axisHigh, pairHigh.z);
    float3 direction = last - first;
    float2 pairProjection = direction.xy / max(dot(direction.xy, direction.xy), 1e-6);
    float isolatedProjection = direction.z / max(direction.z * direction.z, 1e-6);
    float3 sharedProjection = AstcFastOrmUndoRotate(float3(pairProjection, 0.0), component);
    float3 separateProjection = AstcFastOrmUndoRotate(float3(0.0, 0.0, isolatedProjection), component);
    float3 firstRgb = AstcFastOrmUndoRotate(first, component);

    float3 boundFirst = clamp(firstRgb, 0.0, 255.0);
    float3 boundLast = clamp(AstcFastOrmUndoRotate(last, component), 0.0, 255.0);
#if defined(ORM_FAST_AFFINE_RANKS)
    float2 bias = 0.5 - 15.0 * float2(dot(firstRgb, sharedProjection), dot(firstRgb, separateProjection));
    sharedProjection *= 15.0;
    separateProjection *= 15.0;
#endif
    bool flip = dot(boundFirst - boundLast, 1.0) > 0.0;
    float3 nearEndpoint = flip ? boundLast : boundFirst;
    float3 farEndpoint = flip ? boundFirst : boundLast;
    uint3 direct0 = AstcFastOrmEncodeQ64(nearEndpoint), direct1 = AstcFastOrmEncodeQ64(farEndpoint);
    uint3 directStart = AstcFastOrmDecodeQ64(direct0), directEnd = AstcFastOrmDecodeQ64(direct1);
    bool directFits = directStart.r + directStart.g + directStart.b <= directEnd.r + directEnd.g + directEnd.b;
    uint3 baseBytes = (uint3)floor(nearEndpoint + 0.5);
    int3 delta = (int3)floor(farEndpoint + 0.5) - (int3)baseBytes;
    bool deltaFits = all(delta >= -32) && all(delta <= 31);
    bool useDelta = false;
    uint3 code0 = direct0, code1 = direct1;
#if defined(ORM_FAST_BRANCH_DELTA)
    [branch] if (deltaFits)
#endif
    {
        uint3 delta0 = AstcFastOrmEncodeQ64(float3((baseBytes & 127u) << 1u));
        uint3 delta1 = AstcFastOrmEncodeQ64(float3((baseBytes & 128u) | (((uint3)clamp(delta, -32, 31) & 63u) << 1u)));
        uint3 deltaBits = AstcFastOrmDecodeQ64(delta1);
        uint3 deltaStart = (AstcFastOrmDecodeQ64(delta0) >> 1u) | (deltaBits & 128u);
        int3 deltaSlope = (int3)((deltaBits >> 1u) & 63u);
        deltaSlope -= (deltaSlope & 32) << 1u;
        deltaFits = deltaFits && deltaSlope.r + deltaSlope.g + deltaSlope.b >= 0;

        float3 directLoError = (float3)directStart - nearEndpoint, directHiError = (float3)directEnd - farEndpoint;
        float3 deltaLoError = (float3)deltaStart - nearEndpoint;
        float3 deltaHiError = (float3)clamp((int3)deltaStart + deltaSlope, 0, 255) - farEndpoint;
        useDelta = deltaFits && (!directFits || dot(deltaLoError, deltaLoError) + dot(deltaHiError, deltaHiError) <
            dot(directLoError, directLoError) + dot(directHiError, directHiError));
        code0 = useDelta ? delta0 : direct0;
        code1 = useDelta ? delta1 : direct1;
    }
    if (!directFits && !deltaFits)
        return false;

    float3 grid[9];
    grid[0] = pixels[0].rgb;
    grid[1] = (pixels[1].rgb + pixels[2].rgb) * 0.5;
    grid[2] = pixels[3].rgb;
    grid[3] = (pixels[4].rgb + pixels[8].rgb) * 0.5;
    grid[4] = (pixels[5].rgb + pixels[6].rgb + pixels[9].rgb + pixels[10].rgb) * 0.25;
    grid[5] = (pixels[7].rgb + pixels[11].rgb) * 0.5;
    grid[6] = pixels[12].rgb;
    grid[7] = (pixels[13].rgb + pixels[14].rgb) * 0.5;
    grid[8] = pixels[15].rgb;
    uint3 words = 0u;
    [unroll] for (uint node = 0u; node < 9u; ++node)
    {
#if defined(ORM_FAST_AFFINE_RANKS)
        float2 q = float2(dot(grid[node], sharedProjection), dot(grid[node], separateProjection)) + bias;
        uint2 rank = (uint2)clamp(q, 0.0, 15.0);
#else
        float3 value = grid[node] - firstRgb;
        uint2 rank = AstcFastOrmQ16Rank(float2(dot(value, sharedProjection), dot(value, separateProjection)));
#endif
        rank = flip ? 15u - rank : rank;
        words[node >> 2u] |= (rank.x | (rank.y << 4u)) << (8u * (node & 3u));
    }
    block = uint4((useDelta ? 0x127aeu : 0x107aeu) | (code0.r << 17u) | (code1.r << 23u) | (code0.g << 29u),
        reversebits(words.z) | (code0.g >> 3u) | (code1.g << 3u) | (code0.b << 9u) | (code1.b << 15u) |
        (component << 22u), reversebits(words.y), reversebits(words.x));
    return true;
}

#else
bool AstcFitFastOrmSparse4x4(float4 pixels[16], float4 low, float4 high, float4 sum, out uint4 block)
{
    block = 0u;
    float3 span = high.rgb - low.rgb;
    float maxSpan = max(span.r, max(span.g, span.b));
    float minSpan = min(span.r, min(span.g, span.b));
    if (low.a != 255.0 || maxSpan > 96.0 || dot(span, 1.0) - maxSpan - minSpan <= 4.0)
        return false;

    float3 variance = 0.0, cross = 0.0;
    static const uint2 baselines[4] = {uint2(0,14), uint2(3,13), uint2(12,2), uint2(15,1)};
    [unroll] for (uint pair = 0u; pair < 4u; ++pair)
    {
        float3 delta = pixels[baselines[pair].x].rgb - pixels[baselines[pair].y].rgb;
        variance += delta * delta;
        cross += delta.yzx * delta.zxy;
    }
    variance *= 2.0;
    cross *= 2.0;
    float3 pairDet = max(0.0, variance.yzx * variance.zxy - cross * cross);
    float3 pairEnergy = max(variance.yzx + variance.zxy, 1.0);
    uint component = pairDet.r * pairEnergy.g <= pairDet.g * pairEnergy.r ? 0u : 1u;
    if (pairDet.b * pairEnergy[component] < pairDet[component] * pairEnergy.b)
        component = 2u;
    uint dominant = variance.r >= max(variance.g, variance.b) ? 0u : variance.g >= variance.b ? 1u : 2u;
    float3 column = AstcFitRgbCovarianceColumn(variance, cross, dominant);
    float total = dot(variance, 1.0);
    float dominantVariance = max(variance[dominant], 1.0);
    float residual = ((total - 0.01 * max(1.0, total)) * dominantVariance - dot(column, column));
#if !defined(ORM_NO_RESIDUAL_GATE)
    if (residual * pairEnergy[component] < pairDet[component] * dominantVariance)
        return false;
#endif

    uint peer0 = (component + 1u) % 3u, peer1 = (component + 2u) % 3u;
    uint axis = variance[peer0] >= variance[peer1] ? peer0 : peer1;
    float3 isolated = float3(component == 0u, component == 1u, component == 2u);
    float3 slope = AstcFitRgbCovarianceColumn(variance, cross, axis) / max(variance[axis], 1e-6);
    float3 mean = sum.rgb * (1.0 / 16.0);
    float3 first = lerp(mean + slope * (low[axis] - mean[axis]), low.rgb, isolated);
    float3 last = lerp(mean + slope * (high[axis] - mean[axis]), high.rgb, isolated);
    float3 direction = last - first;
    float3 sharedDirection = direction * (1.0 - isolated);
    float3 separateDirection = direction * isolated;
    float3 sharedProjection = sharedDirection / max(dot(sharedDirection, sharedDirection), 1e-6);
    float3 separateProjection = separateDirection / max(dot(separateDirection, separateDirection), 1e-6);

    float3 boundFirst = clamp(first, 0.0, 255.0), boundLast = clamp(last, 0.0, 255.0);
    bool flip = dot(boundFirst - boundLast, 1.0) > 0.0;
    float3 nearEndpoint = flip ? boundLast : boundFirst;
    float3 farEndpoint = flip ? boundFirst : boundLast;
    uint3 direct0 = AstcFastOrmEncodeQ64(nearEndpoint), direct1 = AstcFastOrmEncodeQ64(farEndpoint);
    uint3 directStart = AstcFastOrmDecodeQ64(direct0), directEnd = AstcFastOrmDecodeQ64(direct1);
    bool directFits = directStart.r + directStart.g + directStart.b <= directEnd.r + directEnd.g + directEnd.b;
    uint3 baseBytes = (uint3)floor(nearEndpoint + 0.5);
    int3 delta = (int3)floor(farEndpoint + 0.5) - (int3)baseBytes;
    bool deltaFits = all(delta >= -32) && all(delta <= 31);
    uint3 delta0 = AstcFastOrmEncodeQ64(float3((baseBytes & 127u) << 1u));
    uint3 delta1 = AstcFastOrmEncodeQ64(float3((baseBytes & 128u) | (((uint3)clamp(delta, -32, 31) & 63u) << 1u)));
    uint3 deltaBits = AstcFastOrmDecodeQ64(delta1);
    uint3 deltaStart = (AstcFastOrmDecodeQ64(delta0) >> 1u) | (deltaBits & 128u);
    int3 deltaSlope = (int3)((deltaBits >> 1u) & 63u);
    deltaSlope -= (deltaSlope & 32) << 1u;
    deltaFits = deltaFits && deltaSlope.r + deltaSlope.g + deltaSlope.b >= 0;
    if (!directFits && !deltaFits)
        return false;

    float3 directLoError = (float3)directStart - nearEndpoint, directHiError = (float3)directEnd - farEndpoint;
    float3 deltaLoError = (float3)deltaStart - nearEndpoint;
    float3 deltaHiError = (float3)clamp((int3)deltaStart + deltaSlope, 0, 255) - farEndpoint;
    bool useDelta = deltaFits && (!directFits || dot(deltaLoError, deltaLoError) + dot(deltaHiError, deltaHiError) <
        dot(directLoError, directLoError) + dot(directHiError, directHiError));
    uint3 code0 = useDelta ? delta0 : direct0, code1 = useDelta ? delta1 : direct1;

    float3 grid[9];
    grid[0] = pixels[0].rgb;
    grid[1] = (pixels[1].rgb + pixels[2].rgb) * 0.5;
    grid[2] = pixels[3].rgb;
    grid[3] = (pixels[4].rgb + pixels[8].rgb) * 0.5;
    grid[4] = (pixels[5].rgb + pixels[6].rgb + pixels[9].rgb + pixels[10].rgb) * 0.25;
    grid[5] = (pixels[7].rgb + pixels[11].rgb) * 0.5;
    grid[6] = pixels[12].rgb;
    grid[7] = (pixels[13].rgb + pixels[14].rgb) * 0.5;
    grid[8] = pixels[15].rgb;
    uint3 words = 0u;
    [unroll] for (uint node = 0u; node < 9u; ++node)
    {
        float3 value = grid[node] - first;
        uint2 rank = AstcFastOrmQ16Rank(float2(dot(value, sharedProjection), dot(value, separateProjection)));
        rank = flip ? 15u - rank : rank;
        words[node >> 2u] |= (rank.x | (rank.y << 4u)) << (8u * (node & 3u));
    }
    block = uint4((useDelta ? 0x127aeu : 0x107aeu) | (code0.r << 17u) | (code1.r << 23u) | (code0.g << 29u),
        reversebits(words.z) | (code0.g >> 3u) | (code1.g << 3u) | (code0.b << 9u) | (code1.b << 15u) |
        (component << 22u), reversebits(words.y), reversebits(words.x));
    return true;
}

#endif

#if defined(ORM_GRID_FILTERED)
#ifndef ORM_GRID_MIN_SPAN
#define ORM_GRID_MIN_SPAN 4.0
#endif
float3 AstcFastOrmRotate(float3 value, uint component)
{
    return component == 0u ? value.yzx : component == 1u ? value.zxy : value.xyz;
}

float3 AstcFastOrmUndoRotate(float3 value, uint component)
{
    return component == 0u ? value.zxy : component == 1u ? value.yzx : value.xyz;
}

SamplerState sampler_LinearClamp;
#if defined(ORM_GRID_EXACT_ALPHA)
SamplerState sampler_PointClamp;
#endif

float4 AstcOrmGridSample(float2 base, float2 offset, float2 inverseSize)
{
    return _AstcSourceTex.SampleLevel(sampler_LinearClamp, (base + offset) * inverseSize, _AstcMipLevel) * 255.0;
}

bool AstcTryOrmSampleGrid(uint2 blockIndex, out uint4 block)
{
    block = 0u;
    uint2 origin = blockIndex * 4u;
    if (any(origin + 3u >= uint2(_AstcSrcWidth, _AstcSrcHeight)))
        return false;
    float2 base = origin;
    uint fullHeight = _AstcSrcHeight;
#if defined(ASTC_FIT_STRIP)
    base.y += _AstcSrcYOffset;
    fullHeight = _AstcSrcHeightFull;
#endif
    float2 inverseSize = rcp(float2(_AstcSrcWidth, fullHeight));
    float4 a0 = AstcOrmGridSample(base, float2(0.5, 0.5), inverseSize);
    float4 a2 = AstcOrmGridSample(base, float2(3.5, 0.5), inverseSize);
    float4 a6 = AstcOrmGridSample(base, float2(0.5, 3.5), inverseSize);
    float4 a8 = AstcOrmGridSample(base, float2(3.5, 3.5), inverseSize);
    if (min(min(a0.a, a2.a), min(a6.a, a8.a)) < 254.999)
        return false;
    // Three distinct exact colors certify that the exact two-color path cannot apply.
    bool different2 = any(a2.rgb != a0.rgb);
    bool different6 = any(a6.rgb != a0.rgb);
    bool different8 = any(a8.rgb != a0.rgb);
    bool threeColors = (different2 && different6 && any(a2.rgb != a6.rgb)) ||
        (different2 && different8 && any(a2.rgb != a8.rgb)) ||
        (different6 && different8 && any(a6.rgb != a8.rgb));
    if (!threeColors)
        return false;

    float4 a1 = AstcOrmGridSample(base, float2(2.0, 0.5), inverseSize);
    float4 a3 = AstcOrmGridSample(base, float2(0.5, 2.0), inverseSize);
    float4 a4 = AstcOrmGridSample(base, float2(2.0, 2.0), inverseSize);
    float4 a5 = AstcOrmGridSample(base, float2(3.5, 2.0), inverseSize);
    float4 a7 = AstcOrmGridSample(base, float2(2.0, 3.5), inverseSize);
    if (min(min(min(a1.a, a3.a), min(a5.a, a7.a)), a4.a) < 254.999)
        return false;
#if defined(ORM_GRID_EXACT_ALPHA)
    // Check the four 2x2 footprints before encoding alpha implicitly.
    float4 opaque = _AstcSourceTex.GatherAlpha(sampler_PointClamp, (base + float2(1.0, 1.0)) * inverseSize);
    opaque = min(opaque, _AstcSourceTex.GatherAlpha(sampler_PointClamp, (base + float2(3.0, 1.0)) * inverseSize));
    opaque = min(opaque, _AstcSourceTex.GatherAlpha(sampler_PointClamp, (base + float2(1.0, 3.0)) * inverseSize));
    opaque = min(opaque, _AstcSourceTex.GatherAlpha(sampler_PointClamp, (base + float2(3.0, 3.0)) * inverseSize));
    if (any(opaque < 1.0))
        return false;
#endif
    float3 grid[9] = { a0.rgb, a1.rgb, a2.rgb, a3.rgb, a4.rgb, a5.rgb, a6.rgb, a7.rgb, a8.rgb };
    float3 minimum = min(min(min(grid[0], grid[1]), min(grid[2], grid[3])),
                         min(min(grid[4], grid[5]), min(grid[6], min(grid[7], grid[8]))));
    float3 maximum = max(max(max(grid[0], grid[1]), max(grid[2], grid[3])),
                         max(max(grid[4], grid[5]), max(grid[6], max(grid[7], grid[8]))));
    float3 span = maximum - minimum;
    float maxSpan = max(span.r, max(span.g, span.b));
    float minSpan = min(span.r, min(span.g, span.b));
    if (maxSpan > 70.0 || dot(span, 1.0) - maxSpan - minSpan <= ORM_GRID_MIN_SPAN)
        return false;
    float3 corners = grid[0] + grid[2] + grid[6] + grid[8];
    float3 edges = grid[1] + grid[3] + grid[5] + grid[7];
    float4 sum = float4(corners + 2.0 * edges + 4.0 * grid[4], 4080.0);
    float4 low = float4(minimum - 0.05 * span, 255.0);
    float4 high = float4(maximum + 0.05 * span, 255.0);
    float3 diag0 = grid[0] - grid[8];
    float3 diag1 = grid[2] - grid[6];
    float3 variance = 2.0 * (diag0 * diag0 + diag1 * diag1);
    float3 cross = 2.0 * (diag0.yzx * diag0.zxy + diag1.yzx * diag1.zxy);
#if defined(ORM_GRID_CROSS)
    float3 middle0 = grid[3] - grid[5];
    float3 middle1 = grid[1] - grid[7];
    variance += 2.0 * (middle0 * middle0 + middle1 * middle1);
    cross += 2.0 * (middle0.yzx * middle0.zxy + middle1.yzx * middle1.zxy);
#elif defined(ORM_GRID_WEIGHTED)
    variance = 0.0;
    cross = 0.0;
    static const float counts[9] = {1,2,1,2,4,2,1,2,1};
    float3 center = sum.rgb * (1.0 / 16.0);
    [unroll] for (uint i = 0u; i < 9u; ++i)
    {
        float3 change = grid[i] - center;
        variance += counts[i] * change * change;
        cross += counts[i] * change.yzx * change.zxy;
    }
#endif
    float3 pairDet = max(0.0, variance.yzx * variance.zxy - cross * cross);
    float3 pairEnergy = max(variance.yzx + variance.zxy, 1.0);
    bool firstPair = pairDet.r * pairEnergy.g <= pairDet.g * pairEnergy.r;
    float bestDet = firstPair ? pairDet.r : pairDet.g;
    float bestEnergy = firstPair ? pairEnergy.r : pairEnergy.g;
    uint component = pairDet.b * bestEnergy < bestDet * pairEnergy.b ? 2u : firstPair ? 0u : 1u;
    float2 pairVariance = AstcFastOrmRotate(variance, component).xy;
    float pairCross = component == 0u ? cross.r : component == 1u ? cross.g : cross.b;
    bool xMajor = pairVariance.x >= pairVariance.y;
    float3 pairLow = AstcFastOrmRotate(low.rgb, component);
    float3 pairHigh = AstcFastOrmRotate(high.rgb, component);
    float3 mean = AstcFastOrmRotate(sum.rgb, component) * (1.0 / 16.0);
    float axisEnergy = max(xMajor ? pairVariance.x : pairVariance.y, 1e-6);
    float2 slope = float2(xMajor ? pairVariance.x : pairCross, xMajor ? pairCross : pairVariance.y) / axisEnergy;
    float axisLow = xMajor ? pairLow.x - mean.x : pairLow.y - mean.y;
    float axisHigh = xMajor ? pairHigh.x - mean.x : pairHigh.y - mean.y;
    float3 first = float3(mean.xy + slope * axisLow, pairLow.z);
    float3 last = float3(mean.xy + slope * axisHigh, pairHigh.z);
    float3 direction = last - first;
    float2 pairProjection = direction.xy / max(dot(direction.xy, direction.xy), 1e-6);
    float isolatedProjection = direction.z / max(direction.z * direction.z, 1e-6);
    float3 sharedProjection = AstcFastOrmUndoRotate(float3(pairProjection, 0.0), component);
    float3 separateProjection = AstcFastOrmUndoRotate(float3(0.0, 0.0, isolatedProjection), component);
    float3 firstRgb = AstcFastOrmUndoRotate(first, component);

    float3 boundFirst = clamp(firstRgb, 0.0, 255.0);
    float3 boundLast = clamp(AstcFastOrmUndoRotate(last, component), 0.0, 255.0);
#if defined(ORM_FAST_AFFINE_RANKS)
    float2 bias = 0.5 - 15.0 * float2(dot(firstRgb, sharedProjection), dot(firstRgb, separateProjection));
    sharedProjection *= 15.0;
    separateProjection *= 15.0;
#endif
    bool flip = dot(boundFirst - boundLast, 1.0) > 0.0;
    float3 nearEndpoint = flip ? boundLast : boundFirst;
    float3 farEndpoint = flip ? boundFirst : boundLast;
    uint3 direct0 = AstcFastOrmEncodeQ64(nearEndpoint), direct1 = AstcFastOrmEncodeQ64(farEndpoint);
    uint3 directStart = AstcFastOrmDecodeQ64(direct0), directEnd = AstcFastOrmDecodeQ64(direct1);
    bool directFits = directStart.r + directStart.g + directStart.b <= directEnd.r + directEnd.g + directEnd.b;
    uint3 baseBytes = (uint3)floor(nearEndpoint + 0.5);
    int3 delta = (int3)floor(farEndpoint + 0.5) - (int3)baseBytes;
    bool deltaFits = all(delta >= -32) && all(delta <= 31);
    bool useDelta = false;
    uint3 code0 = direct0, code1 = direct1;
#if defined(ORM_FAST_BRANCH_DELTA)
    [branch] if (deltaFits)
#endif
    {
        uint3 delta0 = AstcFastOrmEncodeQ64(float3((baseBytes & 127u) << 1u));
        uint3 delta1 = AstcFastOrmEncodeQ64(float3((baseBytes & 128u) | (((uint3)clamp(delta, -32, 31) & 63u) << 1u)));
        uint3 deltaBits = AstcFastOrmDecodeQ64(delta1);
        uint3 deltaStart = (AstcFastOrmDecodeQ64(delta0) >> 1u) | (deltaBits & 128u);
        int3 deltaSlope = (int3)((deltaBits >> 1u) & 63u);
        deltaSlope -= (deltaSlope & 32) << 1u;
        deltaFits = deltaFits && deltaSlope.r + deltaSlope.g + deltaSlope.b >= 0;

        float3 directLoError = (float3)directStart - nearEndpoint, directHiError = (float3)directEnd - farEndpoint;
        float3 deltaLoError = (float3)deltaStart - nearEndpoint;
        float3 deltaHiError = (float3)clamp((int3)deltaStart + deltaSlope, 0, 255) - farEndpoint;
        useDelta = deltaFits && (!directFits || dot(deltaLoError, deltaLoError) + dot(deltaHiError, deltaHiError) <
            dot(directLoError, directLoError) + dot(directHiError, directHiError));
        code0 = useDelta ? delta0 : direct0;
        code1 = useDelta ? delta1 : direct1;
    }
    if (!directFits && !deltaFits)
        return false;

    uint3 words = 0u;
    [unroll] for (uint node = 0u; node < 9u; ++node)
    {
#if defined(ORM_FAST_AFFINE_RANKS)
        float2 q = float2(dot(grid[node], sharedProjection), dot(grid[node], separateProjection)) + bias;
        uint2 rank = (uint2)clamp(q, 0.0, 15.0);
#else
        float3 value = grid[node] - firstRgb;
        uint2 rank = AstcFastOrmQ16Rank(float2(dot(value, sharedProjection), dot(value, separateProjection)));
#endif
        rank = flip ? 15u - rank : rank;
        words[node >> 2u] |= (rank.x | (rank.y << 4u)) << (8u * (node & 3u));
    }
    block = uint4((useDelta ? 0x127aeu : 0x107aeu) | (code0.r << 17u) | (code1.r << 23u) | (code0.g << 29u),
        reversebits(words.z) | (code0.g >> 3u) | (code1.g << 3u) | (code0.b << 9u) | (code1.b << 15u) |
        (component << 22u), reversebits(words.y), reversebits(words.x));
    return true;
}

#endif

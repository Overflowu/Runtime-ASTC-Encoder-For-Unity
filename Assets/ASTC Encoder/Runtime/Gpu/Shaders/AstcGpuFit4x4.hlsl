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

#if !defined(ASTC_FIT_HELPERS_ONLY)
#if defined(ASTC_FIT_GRADIENT_PREFIX)
#include "AstcGpuGradient4x4.hlsl"
#endif

bool AstcLoadFit4x4(uint2 blockIndex, bool readAlpha, out float4 pixels[16],
                    out float4 low, out float4 high, out float4 sum, out uint4 exactBlock)
{
    uint2 lastTexel = uint2(_AstcSrcWidth, _AstcSrcHeight) - 1u;
    sum = 0.0;
    exactBlock = 0u;
#if defined(ASTC_FIT_STATIC_LINEAR)
    low = 255.0;
    high = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 pos = min(blockIndex * 4u + uint2(i & 3u, i >> 2u), lastTexel);
#if defined(ASTC_FIT_STRIP)
        pos.y += _AstcSrcYOffset;
#endif
#if defined(ASTC_FIT_ATLAS_SOURCE)
        float4 color = saturate(LoadAtlasTexel(pos));
#else
        float4 color = saturate(_AstcSourceTex.Load(int3(pos, _AstcMipLevel)));
#endif
        if (!readAlpha) color.a = 1.0;
        float4 byteColor = floor(color * 255.0 + 0.5);
        pixels[i] = byteColor;
        low = min(low, byteColor);
        high = max(high, byteColor);
        sum += byteColor;
    }

    [branch] if (all(low == high))
    {
        exactBlock = AstcEncodeVoidExtentLDR((uint4)low * 257u);
        return true;
    }

    float4 first = pixels[0];
    float4 second = float4(first.r == low.r ? high.r : low.r,
                           first.g == low.g ? high.g : low.g,
                           first.b == low.b ? high.b : low.b,
                           first.a == low.a ? high.a : low.a);
    uint weights = 0u;
    bool binary = true;
    [unroll] for (uint k = 1u; k < 16u; ++k)
    {
        bool isSecond = all(pixels[k] == second);
        binary = binary && (isSecond || all(pixels[k] == first));
        weights |= (uint)isSecond * (3u << (2u * k));
    }
    [branch] if (binary)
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
#elif defined(ASTC_FIT_SINGLE_PASS_SRGB)
    low = 255.0;
    high = 0.0;
    uint2 blockOrigin = blockIndex * 4u;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 pos = blockOrigin + uint2(i & 3u, i >> 2u);
        float4 color = saturate(_AstcSourceTex.Load(int3(pos, 0)));
        float4 byteColor = AstcFitSourceToBytes(color);
        pixels[i] = byteColor;
        low = min(low, byteColor);
        high = max(high, byteColor);
        sum += byteColor;
    }

    [branch] if (all(low == high))
    {
        exactBlock = AstcEncodeVoidExtentLDR((uint4)low * 257u);
        return true;
    }

    float4 first = pixels[0];
    float4 second = float4(first.r == low.r ? high.r : low.r,
                           first.g == low.g ? high.g : low.g,
                           first.b == low.b ? high.b : low.b,
                           first.a == low.a ? high.a : low.a);
    uint weights = 0u;
    bool binary = true;
    [unroll] for (uint j = 1u; j < 16u; ++j)
    {
        bool isSecond = all(pixels[j] == second);
        binary = binary && (isSecond || all(pixels[j] == first));
        weights |= (uint)isSecond * (3u << (2u * j));
    }
    [branch] if (binary)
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
#else
    float4 sourceLow = 1.0, sourceHigh = 0.0;
    low = 0.0;
    high = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 pos = min(blockIndex * 4u + uint2(i & 3u, i >> 2u), lastTexel);
        #if defined(ASTC_FIT_STRIP)
        pos.y += _AstcSrcYOffset;
#endif
#if defined(ASTC_FIT_ATLAS_SOURCE)
        float4 color = saturate(LoadAtlasTexel(pos));
#else
        float4 color = saturate(_AstcSourceTex.Load(int3(pos, _AstcMipLevel)));
#endif
        if (!readAlpha) color.a = 1.0;
        pixels[i] = color;
        sourceLow = min(sourceLow, color);
        sourceHigh = max(sourceHigh, color);
    }

    if (all(sourceLow == sourceHigh))
    {
        exactBlock = AstcEncodeVoidExtentLDR((uint4)AstcFitSourceToBytes(sourceLow) * 257u);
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
    return false;
#endif
}
#endif // !ASTC_FIT_HELPERS_ONLY
#endif // ASTC_FIT_SRGB_SOURCE

#if !defined(ASTC_FIT_HELPERS_ONLY)
#if defined(ASTC_FIT_SRGB_SOURCE)
#include "AstcGpuFitChannels4x4.hlsl"
#endif

uint4 AstcFitFast4x4(float4 pixels[16], float4 low, float4 high, float4 sum, uint2 extent, out uint2 error)
{
    error = 0u;
    float4 spread = high - low;
#if defined(ASTC_FIT_SRGB_SOURCE)
    float rgbSpread = max(spread.r, max(spread.g, spread.b));
    [branch] if (spread.a >= 32.0 && rgbSpread <= max(8.0, 0.12 * spread.a))
        return AstcFitAlphaDominant4x4(pixels, low, high, sum, extent, error);

    uint4 independentBlock;
    [branch] if (AstcFitIndependentRgb4x4(pixels, low, high, sum / 16.0, extent, error, independentBlock))
        return independentBlock;
#endif
    if (all(spread == 0.0))
        return AstcEncodeVoidExtentLDR((uint4)low * 257u);

    [branch] if (!AstcFitUsesSrgbSource() && all(spread.rgb == 0.0) && low.r == low.g && low.g == low.b)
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
#if !defined(ASTC_FIT_TIERS)
    [branch] if (spread.a == 0.0)
    {
        bool constNarrow = opaque ? opaqueNarrow : (rgbSpan <= 2.0);
        uint alphaByte = (uint)low.a;
        float3 rgbAxis = spread.r == rgbSpan ? float3(1.0, 0.0, 0.0) :
                         spread.g == rgbSpan ? float3(0.0, 1.0, 0.0) : float3(0.0, 0.0, 1.0);
        float3 meanRgb = sum.rgb / 16.0;
        float3 rgbCov = 0.0;
        static const uint2 opaqueBaselines[4] = { uint2(0u, 14u), uint2(3u, 13u), uint2(12u, 2u), uint2(15u, 1u) };
        [unroll] for (uint opIdx = 0u; opIdx < 4u; ++opIdx)
        {
            float3 change = pixels[opaqueBaselines[opIdx].x].rgb - pixels[opaqueBaselines[opIdx].y].rgb;
            rgbCov += change * dot(change, rgbAxis);
        }
        rgbCov *= 2.0;
        float axisEnergy = dot(rgbCov, rgbAxis);
        float3 slope = axisEnergy > 0.0 ? rgbCov / axisEnergy : spread.rgb / max(dot(spread.rgb, rgbAxis), 1.0);
        float3 firstRgb = meanRgb + slope * dot(low.rgb - meanRgb, rgbAxis);
        float3 lastRgb = meanRgb + slope * dot(high.rgb - meanRgb, rgbAxis);
        uint4 loByte = uint4((uint3)floor(clamp(firstRgb, 0.0, 255.0) + 0.5), alphaByte);
        uint4 hiByte = uint4((uint3)floor(clamp(lastRgb, 0.0, 255.0) + 0.5), alphaByte);
        float4 decodedLow, decodedHigh;
        uint4 l, h;
        if (constNarrow)
        {
            l = loByte; h = hiByte; decodedLow = l; decodedHigh = h;
        }
        else
        {
            l = AstcFitQuantizeQ192(loByte, !opaque, decodedLow);
            h = AstcFitQuantizeQ192(hiByte, !opaque, decodedHigh);
        }
        if (dot(decodedLow.rgb - decodedHigh.rgb, float3(1.0, 1.0, 1.0)) > 0.0)
        {
            uint4 t = l; l = h; h = t;
            float4 c = decodedLow; decodedLow = decodedHigh; decodedHigh = c;
        }
        uint4 block = constNarrow ? AstcFitPackLiteralQ256(l, h, !opaque) : AstcFitPackQ192(l, h, !opaque);
        float3 direction = decodedHigh.rgb - decodedLow.rgb;
        float weightLimit = opaque ? (opaqueNarrow ? 7.0 : 15.0) : (constNarrow ? 3.0 : 7.0);
        float3 projection = direction * (weightLimit / max(dot(direction, direction), 1e-6));
        float bias = 0.5 - dot(decodedLow.rgb, projection);
        if (!AstcFitUsesSrgbSource())
            bias += dot(0.49805 - meanRgb / 257.0, projection);
        uint bits = opaque ? (opaqueNarrow ? 3u : 4u) : (constNarrow ? 2u : 3u);
        uint2 pair = 0u;
        [unroll] for (uint opPos = 0u; opPos < 8u; ++opPos)
        {
            uint k = 7u - opPos;
            float2 proj = float2(dot(pixels[k].rgb, projection), dot(pixels[k + 8u].rgb, projection));
            uint2 weights = (uint2)clamp(proj + bias, 0.0, weightLimit);
            pair = (pair << bits) | weights;
        }
        uint lower = bits == 4u ? pair.x : (pair.x | (pair.y << (8u * bits)));
        uint upper = bits == 4u ? pair.y : ((constNarrow && !opaque) ? 0u : (pair.y >> 8u));
        block.z |= reversebits(upper);
        block.w = reversebits(lower);
        return block;
    }
#endif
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
#if (defined(SHADER_API_VULKAN) || defined(SHADER_API_GLES3)) && !defined(ASTC_FIT_TIERS)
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
#endif // !ASTC_FIT_HELPERS_ONLY

#endif

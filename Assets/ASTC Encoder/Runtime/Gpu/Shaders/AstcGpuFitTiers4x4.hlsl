#ifndef ASTC_GPU_FIT_TIERS_4X4
#define ASTC_GPU_FIT_TIERS_4X4

// All trial blocks have one 4x4 weight grid per plane. Rank selection and
// acceptance use the UNORM8 bytes the sampler will reconstruct.
static const uint kFitRgbQ12 = 0u;     // Q256 RGB endpoints
static const uint kFitRgbQ24 = 1u;     // Q64 RGB endpoints
static const uint kFitRgbaQ12 = 2u;     // Q96 RGBA endpoints
static const uint kFitRgbaQ8 = 3u;     // Q192 RGBA endpoints
static const uint kFitSeparateAlpha = 4u; // Q48 endpoints, two Q4 planes

uint AstcFitWeight(uint mode, uint rank)
{
    // Callers bound the rank to the selected mode's range.
    if (mode == kFitSeparateAlpha) return rank * 21u + (rank >> 1u);
    if (mode == kFitRgbaQ8) return rank * 9u + (rank >> 2u);
    bool q24 = mode == kFitRgbQ24;
    uint reflected = min(rank, (q24 ? 23u : 11u) - rank);
    // Trit-based Q12 and Q24 both have a mirrored upper half.
    uint weight = (reflected * (q24 ? 11u : 23u)) >> 2u;
    return rank == reflected ? weight : 64u - weight;
}

uint4 AstcFitQuantizeTrial(float4 endpoint, uint mode, out uint4 decoded)
{
    uint4 value = (uint4)floor(clamp(endpoint, 0.0, 255.0) + 0.5);
    decoded = value;
    if (mode == kFitRgbQ24)
    {
        value = (value * 63u + 127u) / 255u;
        decoded = (value << 2u) | (value >> 4u);
    }
    else if (mode == kFitRgbaQ12)
    {
        [unroll] for (uint c = 0u; c < 4u; ++c)
        {
            uint unquant;
            value[c] = AstcQuantizeColor(value[c], ASTC_QUANT_96, unquant);
            decoded[c] = unquant;
        }
    }
    else if (mode == kFitRgbaQ8 || mode == kFitSeparateAlpha)
    {
        float4 bytes;
        if (mode == kFitSeparateAlpha) value = AstcFitQuantizeQ48(value, bytes);
        else value = AstcFitQuantizeQ192(value, true, bytes);
        decoded = (uint4)bytes;
    }
    if (mode <= kFitRgbQ24) decoded.a = 255u;
    return value;
}

// Four ranks per word at five bits each, including the two-plane pairs.
uint AstcFitReadRank(uint4 packedRanks, uint index)
{
    return (packedRanks[index >> 2u] >> (5u * (index & 3u))) & 31u;
}

uint AstcFitTritWeightCode(uint rank, uint bits)
{
    uint base = 1u << bits;
    uint reflected = min(rank, 3u * base - 1u - rank);
    uint groups = reflected / 3u;
    return groups * 2u + (reflected - groups * 3u) * base + (uint)(rank > reflected);
}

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

uint4 AstcFitPackTritWeights(uint4 ranks, uint bits)
{
    uint4 stream = 0u;
    [unroll] for (uint group = 0u; group < 3u; ++group)
    {
        uint i = 5u * group;
        AstcFitWriteTritGroup(stream, group * (5u * bits + 8u), bits, 5u,
            AstcFitTritWeightCode(AstcFitReadRank(ranks, i), bits),
            AstcFitTritWeightCode(AstcFitReadRank(ranks, i + 1u), bits),
            AstcFitTritWeightCode(AstcFitReadRank(ranks, i + 2u), bits),
            AstcFitTritWeightCode(AstcFitReadRank(ranks, i + 3u), bits),
            AstcFitTritWeightCode(AstcFitReadRank(ranks, i + 4u), bits));
    }
    AstcFitWriteTritGroup(stream, 3u * (5u * bits + 8u), bits, 1u,
                          AstcFitTritWeightCode(AstcFitReadRank(ranks, 15u), bits), 0u, 0u, 0u, 0u);
    return AstcReverse128(stream);
}

uint4 AstcFitPackPow2Weights(uint4 ranks, uint bits)
{
    uint4 stream = 0u;
    [unroll] for (uint i = 0u; i < 16u; ++i)
        AstcWriteBits128(stream, i * bits, bits, AstcFitReadRank(ranks, i));
    return AstcReverse128(stream);
}

uint4 AstcFitPackTrial(uint mode, uint4 low, uint4 high, uint4 ranks)
{
    uint4 block;
    if (mode <= kFitRgbaQ12)
    {
        if (mode == kFitRgbaQ12)
        {
            block = uint4(0x18251u, 0u, 0u, 0u);
            AstcFitWriteTritGroup(block, 17u, 5u, 5u, low.r, high.r, low.g, high.g, low.b);
            AstcFitWriteTritGroup(block, 50u, 5u, 3u, high.b, low.a, high.a, 0u, 0u);
        }
        else if (mode == kFitRgbQ24)
        {
            block = uint4(0x10243u | (low.r << 17u) | (high.r << 23u) | (low.g << 29u),
                (low.g >> 3u) | (high.g << 3u) | (low.b << 9u) | (high.b << 15u), 0u, 0u);
        }
        else
        {
            block = uint4(0x10251u | (low.r << 17u) | (high.r << 25u),
                (high.r >> 7u) | (low.g << 1u) | (high.g << 9u) | (low.b << 17u) | (high.b << 25u),
                high.b >> 7u, 0u);
        }
        uint4 weights = mode == kFitRgbQ24 ? AstcFitPackTritWeights(ranks, 3u) : AstcFitPackTritWeights(ranks, 2u);
        return block | weights;
    }

    if (mode == kFitSeparateAlpha)
        return AstcFitPackDualQ48(low, high) | AstcFitPackPow2Weights(ranks, 4u);
    return AstcFitPackQ192(low, high, true) | AstcFitPackPow2Weights(ranks, 3u);
}

// Keep one thread-private copy of the packed RGBA8 texels for the candidate loops.
static uint g_AstcFitPixels[16];

float4 AstcFitUnpackPixel(uint code)
{
    return (float4)((code >> uint4(0u, 8u, 16u, 24u)) & 255u);
}

void AstcFitTrial(uint2 extent, uint mode, bool centerOnly, float4 sumPixel, inout float4 first, inout float4 last,
                  inout uint2 bestError, inout uint4 bestBlock)
{
    uint4 ep0, ep1;
    uint4 low = AstcFitQuantizeTrial(first, mode, ep0);
    uint4 high = AstcFitQuantizeTrial(last, mode, ep1);
    if (ep0.r + ep0.g + ep0.b > ep1.r + ep1.g + ep1.b)
    {
        uint4 temp = low; low = high; high = temp;
        temp = ep0; ep0 = ep1; ep1 = temp;
    }

    uint limit = (mode == kFitRgbQ12 || mode == kFitRgbaQ12) ? 11u : mode == kFitRgbQ24 ? 23u : mode == kFitRgbaQ8 ? 7u : 3u;
    float4 axis = (float4)ep1 - (float4)ep0;
    float alphaScale = 3.0 * axis.a / max(axis.a * axis.a, 1e-6);
    if (mode == kFitSeparateAlpha) axis.a = 0.0;
    float4 projection = axis * (float(limit) / max(dot(axis, axis), 1e-6));
    uint4 ranks = 0u;
    uint2 total = 0u;
    float4 sumWeightPixel = 0.0;
    float2 sumWeight = 0.0, sumWeight2 = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        float4 pixel = AstcFitUnpackPixel(g_AstcFitPixels[i]);
        float4 delta = pixel - (float4)ep0;
        int center = (int)clamp(dot(delta, projection) + 0.5, 0.0, float(limit));
        uint alphaRank = (uint)clamp(delta.a * alphaScale + 0.5, 0.0, 3.0);
        uint alphaWeight = AstcFitWeight(kFitSeparateAlpha, alphaRank);
#if defined(SHADER_API_GLES3) && defined(ASTC_FIT_MEDIUM)
        bool separateAlpha = mode == kFitSeparateAlpha;
        uint independentAlphaError = 0u;
        if (separateAlpha)
        {
            uint alphaBlend = ep0.a * (64u - alphaWeight) + ep1.a * alphaWeight;
            uint alphaColor = AstcFitDecodeBytes(alphaBlend.xxxx).x;
            int alphaDelta = (int)pixel.a - (int)alphaColor;
            independentAlphaError = (uint)(alphaDelta * alphaDelta);
        }
#endif
        uint2 rankError = uint2(0xffffffffu, 0u);
        uint rank = 0u;
        uint4 weights = 0u;
        [unroll] for (int offset = -1; offset <= 1; ++offset)
        {
            if (centerOnly && offset != 0)
                continue;
            uint candidate = (uint)clamp(center + offset, 0, (int)limit);
            uint w = AstcFitWeight(mode, candidate);
#if defined(SHADER_API_GLES3) && defined(ASTC_FIT_MEDIUM)
            // The independent alpha plane has the same weight in all three RGB trials.
            uint4 ws = uint4(w.xxx, separateAlpha ? alphaWeight : w);
            uint3 rgbColor = AstcFitDecodeBytes(uint4(ep0.rgb * (64u - w) + ep1.rgb * w, 0u)).rgb;
            int3 rgbDelta = (int3)pixel.rgb - (int3)rgbColor;
            uint3 squared = (uint3)(rgbDelta * rgbDelta);
            uint alphaError = independentAlphaError;
            if (!separateAlpha)
            {
                uint alphaBlend = ep0.a * (64u - w) + ep1.a * w;
                uint alphaColor = AstcFitDecodeBytes(alphaBlend.xxxx).x;
                int alphaDelta = (int)pixel.a - (int)alphaColor;
                alphaError = (uint)(alphaDelta * alphaDelta);
            }
            uint2 candidateError = uint2(squared.r + squared.g + squared.b, alphaError);
#else
            uint4 ws = uint4(w.xxx, mode == kFitSeparateAlpha ? alphaWeight : w);
            uint4 color = AstcFitDecodeBytes(ep0 * (64u - ws) + ep1 * ws);
            int4 diff = (int4)pixel - (int4)color;
            uint4 squared = (uint4)(diff * diff);
            uint rgb = squared.r + squared.g + squared.b;
            uint2 candidateError = uint2(rgb, squared.a);
#endif
            uint candidateTotal = candidateError.x + candidateError.y;
            uint bestTotal = rankError.x + rankError.y;
            if (candidateTotal < bestTotal || (candidateTotal == bestTotal && candidateError.x < rankError.x))
            {
                rankError = candidateError;
                rank = candidate;
                weights = ws;
            }
        }
        uint packedRank = rank | (mode == kFitSeparateAlpha ? alphaRank << 2u : 0u);
        uint shifted = packedRank << (5u * (i & 3u));
        uint4 rowMask = (uint4)(uint4(0u, 1u, 2u, 3u) == (i >> 2u));
        ranks |= rowMask * shifted;
        if ((i & 3u) < extent.x && (i >> 2u) < extent.y) total += rankError;
        // RGB shares one weight. Alpha is the only channel that can use a second.
        float2 planeWeights = (float2)weights.ra / 64.0;
        sumWeightPixel += pixel * planeWeights.xxxy;
        sumWeight += planeWeights;
        sumWeight2 += planeWeights * planeWeights;
    }

    if (all(total <= bestError) && any(total < bestError))
    {
        bestBlock = AstcFitPackTrial(mode, low, high, ranks);
        bestError = total;
    }

    // Refit each endpoint channel by least squares using the quantized weights.
    float2 det = 16.0 * sumWeight2 - sumWeight * sumWeight;
    float4 direction = (16.0 * sumWeightPixel - sumWeight.xxxy * sumPixel) / max(det.xxxy, 1e-5);
    first = (sumPixel - direction * sumWeight.xxxy) / 16.0;
    last = first + direction;
}

#if defined(ASTC_FIT_CENTER_PREFIX) && defined(SHADER_API_VULKAN)
void AstcFitCenterTrial4x4(uint2 extent, uint mode, bool refit, float4 sumPixel,
                           inout float4 first, inout float4 last,
                           inout uint2 bestError, inout uint4 bestBlock)
{
    uint4 decodedFirst, decodedLast;
    uint4 codeFirst = AstcFitQuantizeTrial(first, mode, decodedFirst);
    uint4 codeLast = AstcFitQuantizeTrial(last, mode, decodedLast);
    if (decodedFirst.r + decodedFirst.g + decodedFirst.b > decodedLast.r + decodedLast.g + decodedLast.b)
    {
        uint4 code = codeFirst;
        codeFirst = codeLast;
        codeLast = code;
        uint4 decoded = decodedFirst;
        decodedFirst = decodedLast;
        decodedLast = decoded;
    }

    bool separateAlpha = mode == kFitSeparateAlpha;
    uint limit = separateAlpha ? 3u : mode == kFitRgbaQ8 ? 7u : mode == kFitRgbQ24 ? 23u : 11u;
    uint multiplier = separateAlpha ? 84u : mode == kFitRgbaQ8 ? 36u : mode == kFitRgbQ24 ? 11u : 23u;
    int4 endpointDelta = (int4)decodedLast - (int4)decodedFirst;
    int4 weightedStart = (int4)(decodedFirst << 6u);
    float4 axis = (float4)endpointDelta;
    float alphaScale = 3.0 * axis.a / max(axis.a * axis.a, 1e-6);
    if (separateAlpha)
        axis.a = 0.0;
    float4 projection = axis * (float(limit) / max(dot(axis, axis), 1e-6));

    uint4 ranks = 0u;
    uint2 total = 0u;
    float4 weightedPixelSum = 0.0;
    float2 weightSum = 0.0;
    float2 squaredWeightSum = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        float4 pixel = AstcFitUnpackPixel(g_AstcFitPixels[i]);
        float4 delta = pixel - (float4)decodedFirst;
        uint rank = (uint)clamp(dot(delta, projection) + 0.5, 0.0, float(limit));
        uint reflected = min(rank, limit - rank);
        uint weight = (reflected * multiplier) >> 2u;
        weight = rank == reflected ? weight : 64u - weight;
        uint alphaRank = (uint)clamp(delta.a * alphaScale + 0.5, 0.0, 3.0);
        uint alphaWeight = separateAlpha ? alphaRank * 21u + (alphaRank >> 1u) : weight;
        if ((i & 3u) < extent.x && (i >> 2u) < extent.y)
        {
            int4 weighted = weightedStart + endpointDelta * int4(weight, weight, weight, alphaWeight);
            int4 difference = (int4)pixel - (int4)AstcFitDecodeBytes((uint4)weighted);
            uint4 squared = (uint4)(difference * difference);
            total += uint2(squared.r + squared.g + squared.b, squared.a);
        }

        uint payload = rank | (separateAlpha ? alphaRank << 2u : 0u);
        uint4 rowMask = (uint4)(uint4(0u, 1u, 2u, 3u) == (i >> 2u));
        ranks |= rowMask * (payload << (5u * (i & 3u)));
        if (refit)
        {
            float2 planeWeights = float2(weight, alphaWeight) / 64.0;
            weightedPixelSum += pixel * planeWeights.xxxy;
            weightSum += planeWeights;
            squaredWeightSum += planeWeights * planeWeights;
        }
    }

    if (all(total <= bestError) && any(total < bestError))
    {
        bestBlock = AstcFitPackTrial(mode, codeFirst, codeLast, ranks);
        bestError = total;
    }
    if (refit)
    {
        float2 determinant = 16.0 * squaredWeightSum - weightSum * weightSum;
        float4 direction = (16.0 * weightedPixelSum - weightSum.xxxy * sumPixel) / max(determinant.xxxy, 1e-5);
        first = (sumPixel - direction * weightSum.xxxy) / 16.0;
        last = first + direction;
    }
}
#endif

// Full-resolution Q4 weights for a color line and an independent RGB component.
void AstcFitRgbDualTrial(uint2 extent, uint component, float3 sumPixel,
                         inout float4 first, inout float4 last, inout uint2 bestError, inout uint4 bestBlock)
{
#if defined(ASTC_FIT_ORM_COMMAND)
    uint3 firstCodes = AstcFitQuantizeQ160(first.rgb);
    uint3 lastCodes = AstcFitQuantizeQ160(last.rgb);
    uint3 firstDecoded = AstcFitUnquantizeQ160(firstCodes);
    uint3 lastDecoded = AstcFitUnquantizeQ160(lastCodes);
    uint firstSum = firstDecoded.r + firstDecoded.g + firstDecoded.b;
    uint lastSum = lastDecoded.r + lastDecoded.g + lastDecoded.b;
    uint swapMask = 0u - (uint)(firstSum > lastSum);
    uint3 exchanged = (firstCodes ^ lastCodes) & swapMask;
    uint3 low = firstCodes ^ exchanged;
    uint3 high = lastCodes ^ exchanged;
    // Score the same quantized endpoints that will be packed.
    uint3 ep0 = AstcFitUnquantizeQ160(low);
    uint3 ep1 = AstcFitUnquantizeQ160(high);
#else
    uint3 low = AstcFitQuantizeQ160(first.rgb);
    uint3 high = AstcFitQuantizeQ160(last.rgb);
    uint3 ep0 = AstcFitUnquantizeQ160(low);
    uint3 ep1 = AstcFitUnquantizeQ160(high);
    if (ep0.r + ep0.g + ep0.b > ep1.r + ep1.g + ep1.b)
    {
        uint3 temp = low; low = high; high = temp;
        temp = ep0; ep0 = ep1; ep1 = temp;
    }
#endif
    float3 channel = component == 0u ? float3(1,0,0) : component == 1u ? float3(0,1,0) : float3(0,0,1);
    uint3 palette[4];
    [unroll] for (uint j=0u;j<4u;++j)
    {
        uint weight=AstcFitWeight(kFitSeparateAlpha,j);
        palette[j] = AstcFitDecodeBytes(uint4(ep0 * (64u - weight) + ep1 * weight, 0u)).rgb;
    }
    uint2 packed=0u;
    uint error = 0u;
    float3 sumWeightPixel = 0.0;
    float2 sumWeight = 0.0, sumWeight2 = 0.0;
    [loop] for (uint i=0u;i<16u;++i)
    {
        float3 pixel = AstcFitUnpackPixel(g_AstcFitPixels[i]).rgb;
        uint minLine=0xffffffffu, minSeparate=0xffffffffu, rankLine=0u, rankSeparate=0u;
        [unroll] for (uint j=0u;j<4u;++j)
        {
            int3 delta=(int3)pixel-(int3)palette[j];
            uint3 squared=(uint3)(delta*delta);
            uint independent=(uint)dot((float3)squared,channel);
            uint lineError=squared.r+squared.g+squared.b-independent;
            if(lineError < minLine) {minLine=lineError; rankLine=j;}
            if(independent < minSeparate) {minSeparate=independent; rankSeparate=j;}
        }
        uint code=rankLine | (rankSeparate<<2u);
        if(i<8u) packed.x |= code<<(4u*i); else packed.y |= code<<(4u*(i-8u));
        // Each palette entry uses the decoded endpoints and the ASTC weight.
        // The two planes cover disjoint channels, so their minima add exactly.
        if ((i & 3u) < extent.x && (i >> 2u) < extent.y)
            error += minLine + minSeparate;
        float2 planeWeights = float2(AstcFitWeight(kFitSeparateAlpha, rankLine),
                                     AstcFitWeight(kFitSeparateAlpha, rankSeparate)) / 64.0;
        sumWeightPixel += pixel * lerp(planeWeights.xxx, planeWeights.yyy, channel);
        sumWeight += planeWeights;
        sumWeight2 += planeWeights * planeWeights;
    }
    if (error < bestError.x)
    {
#if defined(ASTC_FIT_ORM_COMMAND)
        bestBlock = AstcFitPackQ160Dual(low, high, component, packed);
#else
        uint firstGroup = AstcFitPackQ160Group(low.r, high.r, low.g);
        uint secondGroup = AstcFitPackQ160Group(high.g, low.b, high.b);
        bestBlock = uint4(0x10442u | (firstGroup << 17u),
                          (firstGroup >> 15u) | (secondGroup << 7u) | (component << 30u),
                          AstcReverseBits32(packed.y), AstcReverseBits32(packed.x));
#endif
        bestError = uint2(error, 0u);
    }
    float2 det = 16.0 * sumWeight2 - sumWeight * sumWeight;
    float3 sumWeightByChannel = lerp(sumWeight.xxx, sumWeight.yyy, channel);
    float3 detByChannel = lerp(det.xxx, det.yyy, channel);
    float3 colorDirection = (16.0 * sumWeightPixel - sumWeightByChannel * sumPixel) / max(detByChannel, 1e-5);
    first = float4((sumPixel - colorDirection * sumWeightByChannel) / 16.0, 255.0);
    last = float4(first.rgb + colorDirection, 255.0);
}

void AstcFitRgbDualPlanes(float4 low, float4 high, float4 mean, float3 sumPixel, uint2 extent,
                          bool thorough, inout uint2 bestError, inout uint4 bestBlock)
{
    uint begin = 0u, end = 3u;
    if (!thorough)
    {
        float3 variance = 0.0;
        float3 cross = 0.0;
        [loop] for (uint i = 0u; i < 16u; ++i)
        {
            float3 delta = AstcFitUnpackPixel(g_AstcFitPixels[i]).rgb - mean.rgb;
            variance += delta * delta;
            cross += delta.yzx * delta.zxy;
        }
        float3 pairResidual = max(0.0, (variance.yzx * variance.zxy - cross * cross) /
                               max(variance.yzx + variance.zxy, 1.0));
        begin = pairResidual.x <= min(pairResidual.y, pairResidual.z) ? 0u :
                pairResidual.y <= pairResidual.z ? 1u : 2u;
        end = begin + 1u;
    }
    [loop] for (uint channel = begin; channel < end; ++channel)
    {
        uint a=(channel+1u)%3u, b=(channel+2u)%3u;
        uint axis=high[a]-low[a] >= high[b]-low[b] ? a : b;
        float4 cov=0.0;
        [loop] for (uint i=0u;i<16u;++i)
        {
            float4 d = AstcFitUnpackPixel(g_AstcFitPixels[i]) - mean;
            cov+=d*d[axis];
        }
        float4 slope=cov/max(cov[axis],1e-5);
        float4 first=mean+slope*(low[axis]-mean[axis]);
        float4 last=mean+slope*(high[axis]-mean[axis]);
        float4 chooseChannel=channel == 0u ? float4(1,0,0,0) : channel == 1u ? float4(0,1,0,0) : float4(0,0,1,0);
        first = lerp(first,low,chooseChannel);
        last = lerp(last,high,chooseChannel);
        AstcFitRgbDualTrial(extent, channel, sumPixel, first, last, bestError, bestBlock);
        if (thorough)
            AstcFitRgbDualTrial(extent, channel, sumPixel, first, last, bestError, bestBlock);
    }
}

#if defined(ASTC_FIT_NARROW_PLANES)
static uint g_AstcPackedBlock[16];
#define ASTC_CEM_LDR_RGB_DIRECT 8u
#include "AstcGpuExactRgb.hlsl"
#undef ASTC_CEM_LDR_RGB_DIRECT

bool AstcFitNarrowPlanes(float4 pixels[16], float4 low, float4 high, float4 sum, uint2 extent,
                        inout uint2 bestError, inout uint4 best)
{
    float4 span = high - low;
    if (span.a != 0.0 || max(span.r,max(span.g,span.b)) > 5.0)
        return false;

    bool opaque = low.a == 255.0;
    if (opaque && !AstcFitUsesSrgbSource())
    {
        [unroll] for (uint i=0u; i<16u; ++i)
        {
            uint4 code = (uint4)pixels[i];
            g_AstcPackedBlock[i] = code.r | (code.g << 8u) | (code.b << 16u) | (code.a << 24u);
        }
        uint4 exact;
        if (AstcTryExactNarrowRgb((uint3)low.rgb,(uint3)high.rgb,exact))
        {
            best = exact;
            bestError = 0u;
            return true;
        }
    }

    // Two independently varying channels can use one bit per plane and
    // preserve the full RGBA8 endpoint precision. The third channel is constant.
    uint varying = (uint)(span.r != 0.0) + (uint)(span.g != 0.0) + (uint)(span.b != 0.0);
    if (varying != 2u)
        return false;
    uint primary = span.r != 0.0 ? 0u : 1u;
    uint secondary = span.b != 0.0 ? 2u : 1u;
    float4 mean = sum / 16.0;
    float2 total = float2(sum[primary],sum[secondary]);
    float2 split = float2(mean[primary],mean[secondary]);
    float2 counts = 0.0, highSum = 0.0;
    uint weightBits = 0u;
    [unroll] for (uint j=0u; j<16u; ++j)
    {
        float2 pixel = float2(pixels[j][primary], pixels[j][secondary]);
        uint2 highGroup = (uint2)(pixel >= split);
        counts += highGroup;
        highSum += pixel*highGroup;
        weightBits |= (highGroup.x | (highGroup.y << 1u)) << (2u*j);
    }
    float2 lo = (total-highSum) / max(16.0-counts,1.0);
    float2 hi = highSum / max(counts,1.0);
    uint4 first = (uint4)low, last = (uint4)high;
#if defined(SHADER_API_WEBGPU)
    uint loX = (uint)floor(lo.x+0.5), loY = (uint)floor(lo.y+0.5);
    uint hiX = (uint)floor(hi.x+0.5), hiY = (uint)floor(hi.y+0.5);
    first = uint4((0u == secondary) ? loY : ((0u == primary) ? loX : first.x),
                  (1u == secondary) ? loY : ((1u == primary) ? loX : first.y),
                  (2u == secondary) ? loY : ((2u == primary) ? loX : first.z),
                  (3u == secondary) ? loY : ((3u == primary) ? loX : first.w));
    last  = uint4((0u == secondary) ? hiY : ((0u == primary) ? hiX : last.x),
                  (1u == secondary) ? hiY : ((1u == primary) ? hiX : last.y),
                  (2u == secondary) ? hiY : ((2u == primary) ? hiX : last.z),
                  (3u == secondary) ? hiY : ((3u == primary) ? hiX : last.w));
#else
    uint4 channelIndices = uint4(0u,1u,2u,3u);
    first = (channelIndices == primary) ? (uint4)floor(lo.x+0.5) : first;
    first = (channelIndices == secondary) ? (uint4)floor(lo.y+0.5) : first;
    last = (channelIndices == primary) ? (uint4)floor(hi.x+0.5) : last;
    last = (channelIndices == secondary) ? (uint4)floor(hi.y+0.5) : last;
#endif

    uint rgbError = 0u;
    [unroll] for (uint j=0u; j<16u; ++j)
    {
        if ((j&3u)>=extent.x || (j>>2u)>=extent.y)
            continue;
        uint pair = (weightBits>>(2u*j)) & 3u;
        uint2 decoded = uint2((pair&1u)!=0u ? last[primary] : first[primary],
                              (pair&2u)!=0u ? last[secondary] : first[secondary]);
        int2 diff = int2(pixels[j][primary],pixels[j][secondary]) - (int2)decoded;
        rgbError += (uint)(diff.x*diff.x+diff.y*diff.y);
    }
    if (rgbError <= bestError.x)
    {
        uint4 block=AstcFitPackLiteralQ256(first,last,true);
        block.x=(block.x&~2047u)|0x441u;
        block.z |= secondary << 30u;
        block.w=AstcReverseBits32(weightBits);
        best=block;
        bestError=uint2(rgbError,0u);
        return rgbError==0u;
    }
    return false;
}

#endif

#if defined(ASTC_FIT_ORM_COMMAND)
#include "AstcGpuOrmTierSearch.hlsl"
#else
uint4 AstcFitTier4x4(float4 pixels[16], float4 low, float4 high, float4 sum, uint2 extent, bool thorough)
{
    uint2 bestError;
    uint4 best = AstcFitFast4x4(pixels, low, high, sum, extent, bestError);
    if ((bestError.x | bestError.y) == 0u) return best;
#if defined(ASTC_FIT_NARROW_PLANES)
    if (AstcFitNarrowPlanes(pixels, low, high, sum, extent, bestError, best))
        return best;
#endif


    float4 spread = high - low;
    bool opaque = low.a == 255.0;
    float span = max(spread.r, max(spread.g, spread.b));
    if (!opaque) span = max(span, spread.a);
    float4 axis = spread.r == span ? float4(1,0,0,0) : spread.g == span ? float4(0,1,0,0)
                : spread.b == span ? float4(0,0,1,0) : float4(0,0,0,1);
    float4 mean = sum / 16.0;
    float4 covariance = 0.0;
    [unroll] for (uint i=0u; i<16u; ++i)
    {
        float4 d = pixels[i] - mean;
        covariance += d * dot(d, axis);
    }
    float4 slope = covariance / max(dot(covariance,axis), 1e-6);
    float4 initial0 = mean + slope * dot(low - mean,axis);
    float4 initial1 = mean + slope * dot(high - mean,axis);

    // Candidate loops index the same RGBA8 inputs repeatedly. Store each
    // texel in one lane to reduce the live footprint of the indexed arrays.
    [unroll] for (uint k = 0u; k < 16u; ++k)
    {
        uint4 bytes = (uint4)pixels[k];
        g_AstcFitPixels[k] = bytes.r | (bytes.g << 8u) | (bytes.b << 16u) | (bytes.a << 24u);
    }

    uint original = opaque ? (span <= 32.0 ? kFitRgbQ12 : kFitRgbQ24)
                           : ((best.x & 2047u) == 0x442u ? kFitSeparateAlpha : kFitRgbaQ8);
    uint alternate = opaque ? (original == kFitRgbQ12 ? kFitRgbQ24 : kFitRgbQ12)
                            : (original == kFitSeparateAlpha ? kFitRgbaQ8 : kFitSeparateAlpha);
    float4 first = initial0, last = initial1;
    // Medium searches and refits one mode. Thorough includes exactly that
    // prefix, then searches a second mode and perturbs the starting endpoints.
#if defined(ASTC_FIT_CENTER_PREFIX) && defined(SHADER_API_VULKAN)
    if (original == kFitSeparateAlpha)
    {
        first.a = low.a;
        last.a = high.a;
    }
    AstcFitCenterTrial4x4(extent, original, true, sum, first, last, bestError, best);
    if ((bestError.x | bestError.y) != 0u)
        AstcFitCenterTrial4x4(extent, original, false, sum, first, last, bestError, best);
#else
#if defined(ASTC_FIT_GENERATED_FOUR_ALPHA_TRIALS)
    const uint alphaTrials = 4u;
#else
    const uint alphaTrials = 8u;
#endif
    [loop] for (uint trial = 0u; trial < (thorough ? (opaque ? 6u : alphaTrials) : 2u); ++trial)
    {
        uint mode = (trial == 2u || trial == 3u || trial == 5u) ? alternate : original;
        if (trial >= 6u) mode = kFitRgbaQ12;
        if (trial == 0u || trial == 2u || trial == 4u || trial == 5u || trial == 6u)
        {
            first = initial0;
            last = initial1;
            if (mode == kFitSeparateAlpha) { first.a = low.a; last.a = high.a; }
            if (trial == 4u || trial == 5u)
            {
                float4 shift = sign(last - first) * max(abs(last - first) * 0.035, 0.75);
                first -= shift;
                last += shift;
            }
        }
        AstcFitTrial(extent, mode, trial < 2u, sum, first, last, bestError, best);
        if ((bestError.x | bestError.y) == 0u) break;
    }
#endif
    if (opaque && bestError.x != 0u)
        AstcFitRgbDualPlanes(low, high, mean, sum.rgb, extent, thorough, bestError, best);
    return best;
}
#endif
#endif




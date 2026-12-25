#ifndef ASTC_GPU_HDR_Q256_REFIT_4X4_HLSL
#define ASTC_GPU_HDR_Q256_REFIT_4X4_HLSL

uint ReadBits(uint4 block, uint offset, uint count)
{
    uint shift = offset & 31u;
    uint index = offset >> 5u;
    uint value = block[index] >> shift;
    if (shift + count > 32u)
        value |= block[index + 1u] << (32u - shift);
    return value & ((1u << count) - 1u);
}

float3 DecodeLns(uint3 value)
{
    uint3 mantissa = value & 2047u;
    mantissa = mantissa < 512u ? mantissa * 3u :
        (mantissa < 1536u ? mantissa * 4u - 512u : mantissa * 5u - 2048u);
    return f16tof32(min(((value >> 11u) << 10u) | (mantissa >> 3u), 0x7bffu));
}

float3 DecodeTexel(float3 low, float3 high, uint weight)
{
    return DecodeLns(((uint3)low * (64u - weight) + (uint3)high * weight + 32u) >> 6u);
}

uint Infill(uint packed, uint index)
{
    uint a = AstcUnquantizePow2Weight(packed & 31u, 5u);
    uint b = AstcUnquantizePow2Weight((packed >> 5u) & 31u, 5u);
    uint c = AstcUnquantizePow2Weight((packed >> 10u) & 31u, 5u);
    return index == 0u ? a : (index == 3u ? c : (11u * b + 5u * (index == 1u ? a : c) + 8u) >> 4u);
}

#include "AstcGpuHdrLightmapDecode4x4.hlsl"

float3 AstcHdr4RgbToLns(float3 color)
{
    // Input is already finite and clamped to the supported HDR range.
    uint3 bits = asuint(color);
    int3 exponent = (int3)((bits >> 23u) & 0xFFu) - 126;
#if defined(ASTC_HDR_INTEGER_MANTISSA)
    float3 mantissaScaled = (float3)(bits & 0x7FFFFFu) * (1.0 / 4096.0);
#else
    float3 mantissa = asfloat((bits & 0x7FFFFFu) | 0x3F000000u);
    float3 mantissaScaled = (mantissa - 0.5) * 4096.0;
#endif
    float3 subnormal = float3(exponent < -13);
    float3 scaled = lerp(mantissaScaled, color * 33554432.0, subnormal);
    float3 exponentLns = (1.0 - subnormal) * (float3)(exponent + 14);
#if defined(ASTC_HDR_LNS_HINGES)
    float3 mantissaLns = min(min(scaled * (4.0 / 3.0), scaled + 128.0), (scaled + 512.0) * (4.0 / 5.0));
#else
    float3 low = float3(scaled < 384.0);
    float3 mid = float3(scaled <= 1408.0);
    float3 mantissaLns = lerp(lerp((scaled + 512.0) * (4.0 / 5.0), scaled + 128.0, mid),
        scaled * (4.0 / 3.0), low);
#endif
    float3 lns = clamp(mantissaLns + exponentLns * 2048.0 + 1.0, 0.0, 65535.0);
    return lns * float3(color > (1.0 / 67108864.0));
}

float3 LoadColor(uint2 origin, uint index)
{
    float4 raw = _AstcSourceTex.Load(int3(origin + uint2(index & 3u, index >> 2u), _AstcMipLevel));
    return float3(raw.r > 0.0 ? min(raw.r, 65504.0) : 0.0,
        raw.g > 0.0 ? min(raw.g, 65504.0) : 0.0,
        raw.b > 0.0 ? min(raw.b, 65504.0) : 0.0);
}

uint LocalWeight(uint4 packed, uint index)
{
    return (packed[index >> 2u] >> ((index & 3u) * 8u)) & 255u;
}

float3 FitError(float3 low, float3 high, float3 normalTerms)
{
    return normalTerms.x * low * low + 2.0 * normalTerms.y * low * high + normalTerms.z * high * high;
}

bool TestEndpointFields(int3 low, int3 high, uint major, uint mode, out int a, out int c,
    out int2 b, out int2 d)
{
    low = major == 0u ? low : (major == 1u ? low.grb : low.bgr);
    high = major == 0u ? high : (major == 1u ? high.grb : high.bgr);
    a = high.r;
    c = high.r - low.r;
    b = a - high.gb;
    d = low.r - low.gb - b;
    int baseLimit = mode == 4u ? 2048 : 4096;
    int chromaLimit = mode == 4u ? 256 : (mode == 6u ? 128 : 64);
    int spanLimit = mode == 4u ? 64 : 128;
    int slopeLimit = mode == 7u ? 32 : 16;
    return a >= 0 && a < baseLimit && c >= 0 && c < spanLimit &&
        all(b >= 0) && all(b < chromaLimit) && all(d >= -slopeLimit) && all(d < slopeLimit);
}

float4 StopRoots(float value)
{
    return saturate(sqrt(value) * float4(0.25, 0.5, 1.0, 2.0));
}

float StopSse(float3 reference, float3 actual)
{
    float4 red = StopRoots(reference.r) - StopRoots(actual.r);
    float4 green = StopRoots(reference.g) - StopRoots(actual.g);
    float4 blue = StopRoots(reference.b) - StopRoots(actual.b);
    return dot(red, red) + dot(green, green) + dot(blue, blue);
}

uint4 FitBlock(uint4 block, uint2 pos)
{
    uint blockMode = block.x & 2047u;
    if ((block.x & 0x1f800u) != (11u << 13u) ||
        (blockMode != 0x233u && blockMode != 0x3dfu && blockMode != 0x251u))
        return block;

    uint mode = (block.y & 1u) | (((block.y >> 8u) & 1u) << 1u) |
        (((block.y >> 16u) & 1u) << 2u);
    uint major = ((block.y >> 24u) & 1u) | ((block.z & 1u) << 1u);
    if ((mode != 4u && mode != 6u && mode != 7u) || major > 2u)
        return block;
    // Q256 direct endpoints place the mode bits at 32, 40 and 48, majors at 56 and 64.
    uint4 weights;
    float3 oldLow, oldHigh;
    if (!DecodeTailIncumbent(block, oldLow, oldHigh, weights))
        return block;

    uint2 origin = pos * 4u;
#if defined(ASTC_HDR_Q256_CORNER_GATE)
    float cornerError = 0.0;
    [unroll] for (uint corner = 0u; corner < 4u; ++corner)
    {
        uint index = (corner & 1u) * 3u + (corner >> 1u) * 12u;
        uint weight = LocalWeight(weights, index);
        float3 reference = AstcHdr4RgbToLns(LoadColor(origin, index));
        float3 decoded = AstcHdr4RgbToLns(DecodeTexel(oldLow, oldHigh, weight));
        float3 error = reference - decoded;
        cornerError += dot(error, error);
    }
    if (cornerError < 36.0 * 12.0)
        return block;
#endif
    float3 normalTerms = 0.0;
    float3 valueA = 0.0, valueB = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        float w = (float)LocalWeight(weights, i) * (1.0 / 64.0);
        float u = 1.0 - w;
        float3 lns = AstcHdr4RgbToLns(LoadColor(origin, i)) - oldLow;
        normalTerms += float3(u * u, u * w, w * w);
        valueA += lns * u;
        valueB += lns * w;
    }
    float determinant = normalTerms.x * normalTerms.z - normalTerms.y * normalTerms.y;
    if (determinant <= 1e-7)
        return block;

    float step = mode == 4u ? 32.0 : 16.0;
    float inverse = rcp(determinant);
    float3 exactLow = (normalTerms.z * valueA - normalTerms.y * valueB) * inverse + oldLow;
    float3 exactHigh = (normalTerms.x * valueB - normalTerms.y * valueA) * inverse + oldLow;
    float3 floorLow = floor(exactLow / step) * step;
    float3 floorHigh = floor(exactHigh / step) * step;
    float3 bestLow = floorLow, bestHigh = floorHigh;
    float3 bestError = FitError(floorLow - exactLow, floorHigh - exactHigh, normalTerms);
    [unroll] for (uint index = 1u; index < 4u; ++index)
    {
        float3 low = floorLow + (index >> 1u) * step;
        float3 high = floorHigh + (index & 1u) * step;
        float3 score = FitError(low - exactLow, high - exactHigh, normalTerms);
        bool3 better = score < bestError;
        bestLow = lerp(bestLow, low, float3(better));
        bestHigh = lerp(bestHigh, high, float3(better));
        bestError = min(bestError, score);
    }
    if (all(bestLow == oldLow) && all(bestHigh == oldHigh))
        return block;

    int a, c;
    int2 b, d;
    if (!TestEndpointFields((int3)(bestLow / step), (int3)(bestHigh / step), major, mode, a, c, b, d))
        return block;
    if (any(bestLow < 0.0) || any(bestHigh > 65520.0) ||
        any(bestLow > 65520.0) || any(bestHigh < 0.0))
        return block;

#if defined(ASTC_REFIT_QUADRATIC_GUARD)
    float3 oldError = FitError(oldLow - exactLow, oldHigh - exactHigh, normalTerms);
    if (dot(bestError - oldError, 1.0) >= 0.0)
        return block;
#else
    float2 error = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        uint w = LocalWeight(weights, i);
        float3 source = LoadColor(origin, i);
        error.x += StopSse(source, DecodeTexel(oldLow, oldHigh, w));
        error.y += StopSse(source, DecodeTexel(bestLow, bestHigh, w));
    }
    if (error.y >= error.x)
        return block;
#endif
    uint slopeMask = mode == 7u ? 63u : 31u;
    AstcPackHdrRgbDeltaMode(major, mode, (uint)a, (uint)b.x, (uint)b.y, (uint)c,
        (uint)d.x & slopeMask, (uint)d.y & slopeMask);
    block &= uint4(0x1ffffu, 0u, 0xfffffffeu, 0xffffffffu);
    [unroll] for (uint endpoint = 0u; endpoint < 6u; ++endpoint)
        AstcWriteBits128(block, 17u + endpoint * 8u, 8u, g_AstcHdrWork[endpoint].y);
    return block;
}


#endif

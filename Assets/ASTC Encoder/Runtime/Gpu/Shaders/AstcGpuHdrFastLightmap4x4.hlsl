// The source is binary16 and already sanitized to the supported finite HDR range.
float3 AstcLightmapRgbToLns(float3 rgb)
{
    float3 v = max(rgb, 3.0517578125e-5);
    float3 e = (float3)asuint(v) * (1.0 / 8388608.0) - 112.0;
    float3 f = frac(e);
    float3 hump1 = min(min(f * (2048.0 / 3.0) + 1.0, 129.0), 410.6 - f * 409.6);
    return e * 2048.0 + hump1;
}

// These three CEM 11 delta modes cover the narrow Lightmap representation.
bool AstcFindLightmapDelta(float3 low, float3 high, out uint major, out uint mode, out uint shift,
    out int baseCode, out int2 colorCode, out int spanCode, out int2 slopeCode, out uint slopeBits)
{
    major = mode = shift = slopeBits = 0u;
    baseCode = spanCode = 0;
    colorCode = slopeCode = 0;
    int3 e0 = (int3)min(low * (1.0 / 16.0) + 0.5, 4095.0);
    int3 e1 = (int3)min(high * (1.0 / 16.0) + 0.5, 4095.0);
    if (max(e1.r, max(e1.g, e1.b)) < max(e0.r, max(e0.g, e0.b)))
        return false;

    major = (e1.g >= max(e1.r, e1.b)) ? 1u : (e1.b > max(e1.r, e1.g)) ? 2u : 0u;
    int3 a = major == 0u ? e0 : major == 1u ? e0.grb : e0.bgr;
    int3 b = major == 0u ? e1 : major == 1u ? e1.grb : e1.bgr;
    int base = b.r;
    int2 colorDelta = base - b.gb;
    int span = base - a.r;
    int2 slope = a.r - a.gb - colorDelta;
    int chroma = max(colorDelta.x, colorDelta.y);
    int slopeMin = min(slope.x, slope.y), slopeMax = max(slope.x, slope.y);
    if (span < 0 || span > 127)
        return false;
    bool fine = chroma <= 63 && slopeMin >= -32 && slopeMax <= 31;
    bool intermediate = chroma <= 127 && slopeMin >= -16 && slopeMax <= 15;
    bool broad = span <= 126 && chroma <= 510 && slopeMin >= -33 && slopeMax <= 30;
    if (!(fine || intermediate || broad))
        return false;
    mode = fine ? 7u : intermediate ? 6u : 4u;
    shift = mode == 4u ? 1u : 0u;
    slopeBits = mode == 7u ? 6u : 5u;
    uint roundOffset = shift;
    baseCode = min((int)(4095u >> shift), (base + (int)roundOffset) >> shift);
    colorCode = (colorDelta + (int)roundOffset) >> shift;
    spanCode = (span + (int)roundOffset) >> shift;
    slopeCode = (slope + (int)roundOffset) >> shift;
    return true;
}

void AstcQuantizeLightmapQ256(float3 low, float3 high, out float3 decodedLow, out float3 decodedHigh,
    out uint3 epLo, out uint3 epHi)
{
#if defined(FAST_HDR_ULTRA)
    int3 q0 = (int3)min(low * (1.0 / 32.0) + 0.5, 2047.0);
    int3 q1 = (int3)min(high * (1.0 / 32.0) + 0.5, 2047.0);
    uint major = (q1.g >= max(q1.r, q1.b)) ? 1u : (q1.b > max(q1.r, q1.g)) ? 2u : 0u;
    int3 qa = major == 0u ? q0 : major == 1u ? q0.grb : q0.bgr;
    int3 qb = major == 0u ? q1 : major == 1u ? q1.grb : q1.bgr;
    int baseCode = qb.r;
    int2 colorCode = baseCode - qb.gb;
    int spanCode = baseCode - qa.r;
    int2 slopeCode = (qa.r - qa.gb) - colorCode;
    [branch] if (max(q1.r, max(q1.g, q1.b)) >= max(q0.r, max(q0.g, q0.b)) &&
        spanCode >= 0 && spanCode <= 63 &&
        all(colorCode >= 0) && all(colorCode <= 255) &&
        all(slopeCode >= -16) && all(slopeCode <= 15))
    {
        decodedLow = (float3)clamp(q0 * 32, 0, 65520);
        decodedHigh = (float3)clamp(q1 * 32, 0, 65520);
        uint a = (uint)baseCode, b0 = (uint)colorCode.x, b1 = (uint)colorCode.y;
        uint c = (uint)spanCode, d0 = (uint)slopeCode.x & 31u, d1 = (uint)slopeCode.y & 31u;
        epLo = uint3(
            a & 255u,
            b0 & 127u,
            ((major & 1u) << 7u) | ((b0 >> 1u) & 64u) | ((a >> 4u) & 32u) | d0);
        epHi = uint3(
            ((a >> 2u) & 64u) | (c & 63u),
            128u | (b1 & 127u),
            ((major << 6u) & 128u) | ((b1 >> 1u) & 64u) | ((a >> 5u) & 32u) | d1);
    }
    else
    {
        const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
        const float3 limit = float3(255.0, 255.0, 127.0);
        uint3 directLow = (uint3)min(low * reciprocal + 0.5, limit);
        uint3 directHigh = (uint3)min(high * reciprocal + 0.5, limit);
        decodedLow = (float3)(directLow << uint3(8u, 8u, 9u));
        decodedHigh = (float3)(directHigh << uint3(8u, 8u, 9u));
        epLo = uint3(directLow.r, directLow.g, directLow.b | 128u);
        epHi = uint3(directHigh.r, directHigh.g, directHigh.b | 128u);
    }
#else
    uint major, mode, shift, slopeBits;
    int baseCode, spanCode;
    int2 colorCode, slopeCode;
    [branch] if (AstcFindLightmapDelta(low, high, major, mode, shift, baseCode, colorCode, spanCode, slopeCode, slopeBits))
    {
        int3 reconstructedHigh = baseCode - int3(0, colorCode);
        int3 reconstructedLow = reconstructedHigh - spanCode - int3(0, slopeCode);
        int stepLns = mode == 4u ? 32 : 16;
        float3 cLow = (float3)clamp(reconstructedLow * stepLns, 0, 65520);
        float3 cHigh = (float3)clamp(reconstructedHigh * stepLns, 0, 65520);
        decodedLow = major == 0u ? cLow : major == 1u ? cLow.grb : cLow.bgr;
        decodedHigh = major == 0u ? cHigh : major == 1u ? cHigh.grb : cHigh.bgr;
        uint slopeMask = mode == 7u ? 63u : 31u;
        uint a = (uint)baseCode, b0 = (uint)colorCode.x, b1 = (uint)colorCode.y;
        uint c = (uint)spanCode, d0 = (uint)slopeCode.x & slopeMask, d1 = (uint)slopeCode.y & slopeMask;
        uint2 extraB = mode == 7u ? uint2(a >> 9u, a >> 10u) : uint2(b0 >> 6u, b1 >> 6u);
        uint2 extraD = mode == 4u ? uint2(b0 >> 7u, b1 >> 7u) : uint2(a >> 11u, c >> 6u);
        uint2 extraA = mode == 7u ? uint2(d0 >> 5u, d1 >> 5u) : uint2(a >> 9u, a >> 10u);
        epLo = uint3(
            a & 255u,
            ((mode << 6u) & 128u) | ((extraB.x & 1u) << 6u) | (b0 & 63u),
            ((major & 1u) << 7u) | ((extraD.x & 1u) << 6u) | ((extraA.x & 1u) << 5u) | (d0 & 31u));
        epHi = uint3(
            ((mode & 1u) << 7u) | ((a >> 2u) & 64u) | (c & 63u),
            ((mode << 5u) & 128u) | ((extraB.y & 1u) << 6u) | (b1 & 63u),
            ((major << 6u) & 128u) | ((extraD.y & 1u) << 6u) | ((extraA.y & 1u) << 5u) | (d1 & 31u));
    }
    else
    {
        const float3 reciprocal = float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0);
        const float3 limit = float3(255.0, 255.0, 127.0);
        uint3 directLow = (uint3)min(low * reciprocal + 0.5, limit);
        uint3 directHigh = (uint3)min(high * reciprocal + 0.5, limit);
        decodedLow = (float3)(directLow << uint3(8u, 8u, 9u));
        decodedHigh = (float3)(directHigh << uint3(8u, 8u, 9u));
        epLo = uint3(directLow.r, directLow.g, directLow.b | 128u);
        epHi = uint3(directHigh.r, directHigh.g, directHigh.b | 128u);
    }
#endif
}

uint3 AstcQuantizeLightmapQ32Line(float4 s32)
{
    float3 u = float3(s32.x, (s32.y + s32.z) * 0.5, s32.w);
#if defined(FAST_HDR_ULTRA)
    return (uint3)(u + 0.5);
#else
    uint3 upper = (uint3)(u >= 16.0);
    float3 folded = min(u, 32.0 - u);
    return min((uint3)(folded + 0.5), 15u) ^ (upper * 31u);
#endif
}

uint AstcPackLightmapDelta10(float3 d)
{
    uint3 q = (uint3)clamp(d * 0.5 + 512.5, 0.0, 1023.0);
    return q.r | (q.g << 10u) | (q.b << 20u);
}

float4 AstcDotLightmapRow32(uint4 rowPx, float3 proj64, float off32)
{
    uint4 b = rowPx >> 20u;
    uint4 g = (rowPx >> 10u) & 1023u;
    uint4 r = rowPx & 1023u;
    return clamp((float4)r * proj64.r + (float4)g * proj64.g + (float4)b * proj64.b + off32, 0.0, 32.0);
}

uint4 AstcPackLightmapQ32Rows(float4 r0, float4 r1, float4 r2, float4 r3)
{
    float horizontal = abs(r0.w - r0.x) + abs(r1.w - r1.x) + abs(r2.w - r2.x) + abs(r3.w - r3.x);
    float4 vertical = abs(r3 - r0);
    bool reduceY = horizontal >= ((vertical.x + vertical.y) + vertical.z) + vertical.w;
    uint3 c0 = AstcQuantizeLightmapQ32Line(reduceY ? float4(r0.x, r1.x, r2.x, r3.x) : r0);
    uint3 c1 = AstcQuantizeLightmapQ32Line(reduceY ? float4(r0.y, r1.y, r2.y, r3.y) : r1);
    uint3 c2 = AstcQuantizeLightmapQ32Line(reduceY ? float4(r0.z, r1.z, r2.z, r3.z) : r2);
    uint3 c3 = AstcQuantizeLightmapQ32Line(reduceY ? float4(r0.w, r1.w, r2.w, r3.w) : r3);

    uint lowBits, highBits;
    [branch] if (reduceY)
    {
        uint packedA = c0.x | (c1.x << 5u) | (c2.x << 10u) | (c3.x << 15u);
        uint packedB = c0.y | (c1.y << 5u) | (c2.y << 10u) | (c3.y << 15u);
        uint packedC = c0.z | (c1.z << 5u) | (c2.z << 10u) | (c3.z << 15u);
        lowBits = packedA | (packedB << 20u);
        highBits = (packedB >> 12u) | (packedC << 8u);
    }
    else
    {
        uint l0 = c0.x | (c0.y << 5u) | (c0.z << 10u);
        uint l1 = c1.x | (c1.y << 5u) | (c1.z << 10u);
        uint l2 = c2.x | (c2.y << 5u) | (c2.z << 10u);
        uint l3 = c3.x | (c3.y << 5u) | (c3.z << 10u);
        lowBits = l0 | (l1 << 15u) | (l2 << 30u);
        highBits = (l2 >> 2u) | (l3 << 13u);
    }
    return uint4(reduceY ? 0x233u : 0x3dfu, 0u, reversebits(highBits), reversebits(lowBits));
}

uint4 AstcPackLightmapQ32(uint4 p0, uint4 p1, uint4 p2, uint4 p3, float3 projStep, float offStep)
{
    float3 proj64 = projStep * 32.0;
    float off32 = offStep * 32.0;
    return AstcPackLightmapQ32Rows(
        AstcDotLightmapRow32(p0, proj64, off32),
        AstcDotLightmapRow32(p1, proj64, off32),
        AstcDotLightmapRow32(p2, proj64, off32),
        AstcDotLightmapRow32(p3, proj64, off32));
}

#if defined(ASTC_HDR_MIP0)
SamplerState sampler_AstcSourceTex;

float4 AstcLightmapLns4(float4 c)
{
    float4 e0 = (float4)asuint(max(c, 3.0517578125e-5)) * (1.0 / 8388608.0);
    float4 f = frac(e0);
    float4 hump1 = min(min(f * (2048.0 / 3.0) - 229375.0, -229247.0),
        -228965.4 - f * 409.6);
    return e0 * 2048.0 + hump1;
}

float AstcLightmapMin4(float4 v)
{
    float2 m = min(v.xy, v.zw);
    return min(m.x, m.y);
}

float AstcLightmapMax4(float4 v)
{
    float2 m = max(v.xy, v.zw);
    return max(m.x, m.y);
}

#if defined(ASTC_FUSE_MIP1)
uint4 AstcEncodeHdrFastLightmap(uint2 basePixel, uint lane, uint2 blockId, uint2 gtid)
#else
uint4 AstcEncodeHdrFastLightmap(uint2 basePixel, uint lane)
#endif
{
    float2 invSize = rcp(float2(_AstcSrcWidth, _AstcSrcHeight));
    float2 uv0 = (float2(basePixel) + float2(1.0, 1.0)) * invSize;
    float2 uv1 = uv0 + float2(2.0 * invSize.x, 0.0);
    float2 uv2 = uv0 + float2(0.0, 2.0 * invSize.y);
    float2 uv3 = uv0 + 2.0 * invSize;

    float4 r0 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv0);
    float4 r1 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv1);
    float4 r2 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv2);
    float4 r3 = _AstcSourceTex.GatherRed(sampler_AstcSourceTex, uv3);
    float4 g0 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv0);
    float4 g1 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv1);
    float4 g2 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv2);
    float4 g3 = _AstcSourceTex.GatherGreen(sampler_AstcSourceTex, uv3);
    float4 b0 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv0);
    float4 b1 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv1);
    float4 b2 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv2);
    float4 b3 = _AstcSourceTex.GatherBlue(sampler_AstcSourceTex, uv3);

#if defined(FAST_HDR_ULTRA)
    float4 a0 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv0);
    float4 a1 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv1);
    float4 a2 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv2);
    float4 a3 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv3);
#if defined(ASTC_FUSE_MIP1)
    AstcStoreFusedMip1(blockId, gtid, r0, r1, r2, r3, g0, g1, g2, g3, b0, b1, b2, b3, a0, a1, a2, a3);
#endif
    float a0w = a0.w;
    float minA = AstcLightmapMin4(min(min(a0, a1), min(a2, a3)));
    float maxA = AstcLightmapMax4(max(max(a0, a1), max(a2, a3)));
    bool opaque = (minA >= 0.999 && maxA <= 1.001);
#else
    bool opaque = true;
    float minA = 1.0, maxA = 1.0, a0w = 1.0;
    if (_AstcMode != ASTC_MODE_HDR_RGB)
    {
        float4 a0 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv0);
        float4 a1 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv1);
        float4 a2 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv2);
        float4 a3 = _AstcSourceTex.GatherAlpha(sampler_AstcSourceTex, uv3);
        a0w = a0.w;
        minA = AstcLightmapMin4(min(min(a0, a1), min(a2, a3)));
        maxA = AstcLightmapMax4(max(max(a0, a1), max(a2, a3)));
        opaque = (minA >= 0.999 && maxA <= 1.001);
    }
#endif

    float3 minRaw = float3(
        AstcLightmapMin4(min(min(r0, r1), min(r2, r3))),
        AstcLightmapMin4(min(min(g0, g1), min(g2, g3))),
        AstcLightmapMin4(min(min(b0, b1), min(b2, b3))));
    float3 maxRaw = float3(
        AstcLightmapMax4(max(max(r0, r1), max(r2, r3))),
        AstcLightmapMax4(max(max(g0, g1), max(g2, g3))),
        AstcLightmapMax4(max(max(b0, b1), max(b2, b3))));
    float3 minLns = AstcLightmapRgbToLns(minRaw);
    float3 maxLns = AstcLightmapRgbToLns(maxRaw);
    float3 span = maxLns - minLns;

    float alphaTol = max(abs(maxA) * 1e-4, 1e-5);
    [branch] if (all(span <= 0.25) && (opaque || (maxA - minA) <= alphaTol))
    {
        float4 firstColor = clamp(float4(r0.w, g0.w, b0.w, a0w), 0.0, 65504.0);
        return AstcEncodeVoidExtentHDR(uint4(AstcFloatToHalfU16(firstColor.r),
            AstcFloatToHalfU16(firstColor.g), AstcFloatToHalfU16(firstColor.b),
            opaque ? 0x3C00u : AstcFloatToHalfU16(firstColor.a)));
    }
    if (!opaque || any(span > 1024.0))
        return 0u;

    r0 = AstcLightmapLns4(r0); g0 = AstcLightmapLns4(g0); b0 = AstcLightmapLns4(b0);
    r1 = AstcLightmapLns4(r1); g1 = AstcLightmapLns4(g1); b1 = AstcLightmapLns4(b1);
    r2 = AstcLightmapLns4(r2); g2 = AstcLightmapLns4(g2); b2 = AstcLightmapLns4(b2);
    r3 = AstcLightmapLns4(r3); g3 = AstcLightmapLns4(g3); b3 = AstcLightmapLns4(b3);

#if defined(FAST_HDR_ULTRA)
    float4 du0 = r0 + g0 + b0;
    float4 du1 = r1 + g1 + b1;
    float4 du2 = r2 + g2 + b2;
    float4 du3 = r3 + g3 + b3;
    float minLuma = minLns.r + minLns.g + minLns.b;
    float4 mr0 = float4(r0.wy, r1.wy) - minLns.r;
    float4 mg0 = float4(g0.wy, g1.wy) - minLns.g;
    float4 mb0 = float4(b0.wy, b1.wy) - minLns.b;
    float4 mr1 = float4(r2.wy, r3.wy) - minLns.r;
    float4 mg1 = float4(g2.wy, g3.wy) - minLns.g;
    float4 mb1 = float4(b2.wy, b3.wy) - minLns.b;
    float4 du0_m = float4(du0.wy, du1.wy) - minLuma;
    float4 du1_m = float4(du2.wy, du3.wy) - minLuma;
    float3 sumD = float3(dot(mr0, 1.0) + dot(mr1, 1.0), dot(mg0, 1.0) + dot(mg1, 1.0), dot(mb0, 1.0) + dot(mb1, 1.0));
    float3 lumaCross = float3(dot(mr0, du0_m) + dot(mr1, du1_m), dot(mg0, du0_m) + dot(mg1, du1_m), dot(mb0, du0_m) + dot(mb1, du1_m));
    float lumaSquare = dot(du0_m, du0_m) + dot(du1_m, du1_m);
#else
    float4 mr0 = float4(r0.wy, r1.wy) - minLns.r;
    float4 mg0 = float4(g0.wy, g1.wy) - minLns.g;
    float4 mb0 = float4(b0.wy, b1.wy) - minLns.b;
    float4 mr1 = float4(r2.wy, r3.wy) - minLns.r;
    float4 mg1 = float4(g2.wy, g3.wy) - minLns.g;
    float4 mb1 = float4(b2.wy, b3.wy) - minLns.b;
    float4 du0_m = mr0 + mg0 + mb0;
    float4 du1_m = mr1 + mg1 + mb1;
    float3 sumD = float3(dot(mr0, 1.0) + dot(mr1, 1.0), dot(mg0, 1.0) + dot(mg1, 1.0), dot(mb0, 1.0) + dot(mb1, 1.0));
    float3 lumaCross = float3(dot(mr0, du0_m) + dot(mr1, du1_m), dot(mg0, du0_m) + dot(mg1, du1_m), dot(mb0, du0_m) + dot(mb1, du1_m));
    float lumaSquare = dot(du0_m, du0_m) + dot(du1_m, du1_m);
#endif

    float3 mean = minLns + sumD * (1.0 / 8.0);
    float centerShift3 = (sumD.r + sumD.g + sumD.b) * (1.0 / 8.0);
    float variance9 = lumaSquare - (8.0 * centerShift3) * centerShift3;
    float3 slope3 = (lumaCross - sumD * centerShift3) / max(variance9, 9.0);
    float center3 = mean.r + mean.g + mean.b;
    float3 low = clamp(mean + slope3 * ((minLns.r + minLns.g + minLns.b) - center3), 0.0, 65535.0);
    float3 high = clamp(mean + slope3 * ((maxLns.r + maxLns.g + maxLns.b) - center3), 0.0, 65535.0);
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

    float3 decodedLow, decodedHigh;
    uint3 epLo, epHi;
    AstcQuantizeLightmapQ256(low, high, decodedLow, decodedHigh, epLo, epHi);
    uint epX = (11u << 13u) | (epLo.r << 17u) | (epHi.r << 25u);
    uint epY = (epHi.r >> 7u) | (epLo.g << 1u) | (epHi.g << 9u) | (epLo.b << 17u) | (epHi.b << 25u);
    uint epZ = epHi.b >> 7u;

#if defined(FAST_HDR_ULTRA)
    float d0 = decodedLow.r + decodedLow.g + decodedLow.b;
    float d1 = decodedHigh.r + decodedHigh.g + decodedHigh.b;
    float width = d1 - d0;
    float lumaScale = abs(width) > 3.0 ? rcp(width) : 0.0;
    float lumaBias = -d0 * lumaScale;
    float4 q0 = saturate(du0 * lumaScale + lumaBias) * 31.0;
    float4 q1 = saturate(du1 * lumaScale + lumaBias) * 31.0;
    float4 q2 = saturate(du2 * lumaScale + lumaBias) * 31.0;
    float4 q3 = saturate(du3 * lumaScale + lumaBias) * 31.0;
#else
    float3 delta = decodedHigh - decodedLow;
    float lengthSquared = dot(delta, delta);
    float3 projection = delta * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
    float offset = -dot(decodedLow, projection);
    float4 q0 = saturate(r0 * projection.r + g0 * projection.g + b0 * projection.b + offset) * 32.0;
    float4 q1 = saturate(r1 * projection.r + g1 * projection.g + b1 * projection.b + offset) * 32.0;
    float4 q2 = saturate(r2 * projection.r + g2 * projection.g + b2 * projection.b + offset) * 32.0;
    float4 q3 = saturate(r3 * projection.r + g3 * projection.g + b3 * projection.b + offset) * 32.0;
#endif
    uint4 block = AstcPackLightmapQ32Rows(
        float4(q0.wz, q1.wz), float4(q0.xy, q1.xy),
        float4(q2.wz, q3.wz), float4(q2.xy, q3.xy));
    block.x |= epX;
    block.y = epY;
    block.z |= epZ;
    return block;
}
#else
uint4 AstcLoadLightmapRow(uint2 rp, bool isFirstRow, inout float4 firstColor, inout float minA, inout float maxA,
    inout float3 minLns, inout float3 maxLns, inout float3 firstLns,
    inout float3 sumD, inout float3 lumaCross, inout float lumaSquare)
{
    float4 a0 = _AstcSourceTex.Load(int3(rp, _AstcMipLevel));
    float4 a1 = _AstcSourceTex.Load(int3(rp + uint2(1u, 0u), _AstcMipLevel));
    float4 a2 = _AstcSourceTex.Load(int3(rp + uint2(2u, 0u), _AstcMipLevel));
    float4 a3 = _AstcSourceTex.Load(int3(rp + uint2(3u, 0u), _AstcMipLevel));
    minA = min(minA, min(min(a0.a, a1.a), min(a2.a, a3.a)));
    maxA = max(maxA, max(max(a0.a, a1.a), max(a2.a, a3.a)));

    float3 p0 = AstcLightmapRgbToLns(a0.rgb);
    float3 p1 = AstcLightmapRgbToLns(a1.rgb);
    float3 p2 = AstcLightmapRgbToLns(a2.rgb);
    float3 p3 = AstcLightmapRgbToLns(a3.rgb);
    if (isFirstRow)
    {
        firstColor = a0;
        firstLns = p0;
    }
    minLns = min(minLns, min(min(p0, p1), min(p2, p3)));
    maxLns = max(maxLns, max(max(p0, p1), max(p2, p3)));
    float3 d0 = p0 - firstLns, d1 = p1 - firstLns, d2 = p2 - firstLns, d3 = p3 - firstLns;
    float du0 = d0.r + d0.g + d0.b;
    float du1 = d1.r + d1.g + d1.b;
    float du2 = d2.r + d2.g + d2.b;
    float du3 = d3.r + d3.g + d3.b;
    sumD += (d0 + d1) + (d2 + d3);
    lumaCross += (d0 * du0 + d1 * du1) + (d2 * du2 + d3 * du3);
    lumaSquare += (du0 * du0 + du1 * du1) + (du2 * du2 + du3 * du3);
    return uint4(AstcPackLightmapDelta10(d0), AstcPackLightmapDelta10(d1),
        AstcPackLightmapDelta10(d2), AstcPackLightmapDelta10(d3));
}

uint4 AstcEncodeHdrFastLightmap(uint2 basePixel)
{
    float3 minLns = 65535.0, maxLns = 0.0;
    float3 firstLns = 0.0;
    float3 sumD = 0.0, lumaCross = 0.0;
    float lumaSquare = 0.0;
    float4 firstColor = 0.0;
    float minA = 65504.0, maxA = 0.0;
    uint4 p0 = AstcLoadLightmapRow(basePixel, true, firstColor, minA, maxA, minLns, maxLns, firstLns, sumD, lumaCross, lumaSquare);
    uint4 p1 = AstcLoadLightmapRow(basePixel + uint2(0u, 1u), false, firstColor, minA, maxA, minLns, maxLns, firstLns, sumD, lumaCross, lumaSquare);
    uint4 p2 = AstcLoadLightmapRow(basePixel + uint2(0u, 2u), false, firstColor, minA, maxA, minLns, maxLns, firstLns, sumD, lumaCross, lumaSquare);
    uint4 p3 = AstcLoadLightmapRow(basePixel + uint2(0u, 3u), false, firstColor, minA, maxA, minLns, maxLns, firstLns, sumD, lumaCross, lumaSquare);

    bool opaque = _AstcMode == ASTC_MODE_HDR_RGB || (minA >= 0.999 && maxA <= 1.001);
    float alphaTol = max(abs(maxA) * 1e-4, 1e-5);
    [branch] if (all(maxLns - minLns <= 0.25) && (opaque || (maxA - minA) <= alphaTol))
    {
        firstColor = clamp(firstColor, 0.0, 65504.0);
        return AstcEncodeVoidExtentHDR(uint4(AstcFloatToHalfU16(firstColor.r), AstcFloatToHalfU16(firstColor.g),
            AstcFloatToHalfU16(firstColor.b), opaque ? 0x3C00u : AstcFloatToHalfU16(firstColor.a)));
    }

    float3 span = maxLns - minLns;
    if (!opaque || any(span > 1024.0))
        return 0u;

    float3 mean = firstLns + sumD * (1.0 / 16.0);
    float centerShift3 = (sumD.r + sumD.g + sumD.b) * (1.0 / 16.0);
    float variance9 = lumaSquare - (16.0 * centerShift3) * centerShift3;
    float3 slope3 = (lumaCross - sumD * centerShift3) / max(variance9, 9.0);
    float center3 = mean.r + mean.g + mean.b;
    float3 low = clamp(mean + slope3 * ((minLns.r + minLns.g + minLns.b) - center3), 0.0, 65535.0);
    float3 high = clamp(mean + slope3 * ((maxLns.r + maxLns.g + maxLns.b) - center3), 0.0, 65535.0);
    if (max(low.r, max(low.g, low.b)) > max(high.r, max(high.g, high.b)))
    {
        float3 swap = low;
        low = high;
        high = swap;
    }

    float3 decodedLow, decodedHigh;
    uint3 epLo, epHi;
    AstcQuantizeLightmapQ256(low, high, decodedLow, decodedHigh, epLo, epHi);
    float3 delta = decodedHigh - decodedLow;
    float lengthSquared = dot(delta, delta);
    float3 projection = delta * (lengthSquared > 1e-6 ? 1.0 / lengthSquared : 0.0);
    float offset = -dot(decodedLow, projection);
    uint4 block = AstcPackLightmapQ32(p0, p1, p2, p3, projection * 2.0, offset + dot(firstLns - 1024.0, projection));
    uint a = epLo.r, b = epHi.r, c = epLo.g;
    uint d = epHi.g, e = epLo.b, f = epHi.b;
    block.x |= (11u << 13u) | (a << 17u) | (b << 25u);
    block.y = (b >> 7u) | (c << 1u) | (d << 9u) | (e << 17u) | (f << 25u);
    block.z |= f >> 7u;
    return block;
}
#endif

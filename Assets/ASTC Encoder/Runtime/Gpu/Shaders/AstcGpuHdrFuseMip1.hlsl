#ifndef ASTC_GPU_HDR_FUSE_MIP1_HLSL
#define ASTC_GPU_HDR_FUSE_MIP1_HLSL

RWTexture2D<float4> _Mip2Output;
RWTexture2D<uint4> _BlockAtlas;
groupshared uint2 g_Mip1Shared[512];

float4 AstcFuseSanitize4(float4 c)
{
    return (c > 0.0) ? min(c, 65504.0) : 0.0;
}

uint2 AstcFusePackHalf4(float4 c)
{
    uint4 h = f32tof16(c);
    return uint2(h.r | (h.g << 16u), h.b | (h.a << 16u));
}

float4 AstcFuseUnpackHalf4(uint2 p)
{
    return f16tof32(uint4(p.x & 0xFFFFu, p.x >> 16u, p.y & 0xFFFFu, p.y >> 16u));
}

float3 AstcFuseLns3(float3 c)
{
    float3 e0 = (float3)asuint(max(c, 3.0517578125e-5)) * (1.0 / 8388608.0);
    float3 f = frac(e0);
    return f * (489.2870 - f * 521.2774) + (e0 * 2048.0 - 229350.8853);
}

float AstcFuseLinearLuma(float3 c)
{
    uint s = asuint(max(c.r, 3.0517578125e-5)) + asuint(max(c.g, 3.0517578125e-5)) + asuint(max(c.b, 3.0517578125e-5));
    return (float)s * (1.0 / 4096.0) - (3.0 * 229288.5);
}

void AstcStoreFusedMip1(uint2 id, uint2 gtid,
    float4 r0, float4 r1, float4 r2, float4 r3,
    float4 g0, float4 g1, float4 g2, float4 g3,
    float4 b0, float4 b1, float4 b2, float4 b3,
    float4 a0, float4 a1, float4 a2, float4 a3)
{
    uint baseIdx = gtid.x * 2u + 32u * (gtid.y * 2u);
    float4 m = AstcFuseSanitize4(float4(dot(r0, 1.0), dot(g0, 1.0), dot(b0, 1.0), dot(a0, 1.0)) * 0.25);
    g_Mip1Shared[baseIdx] = AstcFusePackHalf4(m);
    float4 sum = m;

    m = AstcFuseSanitize4(float4(dot(r1, 1.0), dot(g1, 1.0), dot(b1, 1.0), dot(a1, 1.0)) * 0.25);
    g_Mip1Shared[baseIdx + 1u] = AstcFusePackHalf4(m);
    sum += m;

    m = AstcFuseSanitize4(float4(dot(r2, 1.0), dot(g2, 1.0), dot(b2, 1.0), dot(a2, 1.0)) * 0.25);
    g_Mip1Shared[baseIdx + 32u] = AstcFusePackHalf4(m);
    sum += m;

    m = AstcFuseSanitize4(float4(dot(r3, 1.0), dot(g3, 1.0), dot(b3, 1.0), dot(a3, 1.0)) * 0.25);
    g_Mip1Shared[baseIdx + 33u] = AstcFusePackHalf4(m);
    sum += m;

    _Mip2Output[id] = sum * 0.25;
}

float4 AstcLoadFusedMip1Pixel(uint2 basePos, uint k)
{
    uint2 pos = basePos + uint2(k & 3u, k >> 2u);
    return AstcFuseUnpackHalf4(g_Mip1Shared[pos.x + 32u * pos.y]);
}

void AstcFinishFusedMip1(uint2 gid, uint lane)
{
    GroupMemoryBarrierWithGroupSync();
    if (lane >= 32u)
        return;

    uint2 m1Tile = uint2(lane & 7u, lane >> 3u);
    uint2 basePos = m1Tile * 4u;
    uint2 outCoord = gid * uint2(8u, 4u) + m1Tile;

    float4 firstColor = 0.0;
    float3 minRgb = 65504.0, maxRgb = 0.0;
    float minA = 65504.0, maxA = 0.0;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        float4 c = AstcLoadFusedMip1Pixel(basePos, i);
        if (i == 0u)
            firstColor = c;
        minRgb = min(minRgb, c.rgb);
        maxRgb = max(maxRgb, c.rgb);
        minA = min(minA, c.a);
        maxA = max(maxA, c.a);
    }

    bool opaque = minA >= 0.999 && maxA <= 1.001;
    uint3 minU = asuint(max(minRgb, 3.0517578125e-5));
    uint3 maxU = asuint(max(maxRgb, 3.0517578125e-5));
    float alphaTol = max(abs(maxA) * 1e-4, 1e-5);
    [branch] if (all(maxU - minU <= 1024u) && (opaque || (maxA - minA) <= alphaTol))
    {
        uint4 h = f32tof16(firstColor);
        _BlockAtlas[outCoord] = uint4(0xFFFFFFFCu, 0xFFFFFFFFu, h.r | (h.g << 16u), h.b | ((opaque ? 0x3C00u : h.a) << 16u));
        return;
    }

    float3 low = AstcFuseLns3(minRgb);
    float3 high = AstcFuseLns3(maxRgb);
    uint3 dLo = (uint3)min(low * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5, float3(255.0, 255.0, 127.0));
    uint3 dHi = (uint3)min(high * float3(1.0 / 256.0, 1.0 / 256.0, 1.0 / 512.0) + 0.5, float3(255.0, 255.0, 127.0));
    uint3 epLo = uint3(dLo.r, dLo.g, dLo.b | 128u);
    uint3 epHi = uint3(dHi.r, dHi.g, dHi.b | 128u);

    [branch] if (opaque)
    {
        float3 decLo = (float3)(dLo << uint3(8u, 8u, 9u));
        float3 decHi = (float3)(dHi << uint3(8u, 8u, 9u));
        float d0_3 = decLo.r + decLo.g + decLo.b;
        float d1_3 = decHi.r + decHi.g + decHi.b;
        float width = d1_3 - d0_3;
        float scale = abs(width) > 3.0 ? rcp(width) : 0.0;
        float bias = -d0_3 * scale;
        uint lo = 0u, hi = 0u;
        [loop] for (uint pair = 0u; pair < 8u; ++pair)
        {
            float lA = AstcFuseLinearLuma(AstcLoadFusedMip1Pixel(basePos, pair * 2u).rgb);
            float lB = AstcFuseLinearLuma(AstcLoadFusedMip1Pixel(basePos, pair * 2u + 1u).rgb);
            uint wA = (uint)(saturate(lA * scale + bias) * 7.0 + 0.5);
            uint wB = (uint)(saturate(lB * scale + bias) * 7.0 + 0.5);
            uint codes = wA | (wB << 3u);
            if (pair < 5u)
                lo |= codes << (pair * 6u);
            else if (pair == 5u)
            {
                lo |= codes << 30u;
                hi = codes >> 2u;
            }
            else
                hi |= codes << (pair * 6u - 32u);
        }
        _BlockAtlas[outCoord] = uint4(0x16053u | (epLo.r << 17u) | (epHi.r << 25u),
                                      (epHi.r >> 7u) | (epLo.g << 1u) | (epHi.g << 9u) | (epLo.b << 17u) | (epHi.b << 25u),
                                      (epHi.b >> 7u) | reversebits(hi), reversebits(lo));
        return;
    }

    bool hdrAlpha = maxA > 1.0001;
    float2 aLns = AstcFuseLns3(float3(minA, maxA, 0.0)).xy;
    uint aLoCode = (uint)min(floor((hdrAlpha ? aLns.x * (1.0 / 256.0) : minA * 255.0) + 0.5), 255.0);
    uint aHiCode = (uint)min(floor((hdrAlpha ? aLns.y * (1.0 / 256.0) : maxA * 255.0) + 0.5), 255.0);
    float4 dec0 = float4((float3)(dLo << uint3(8u, 8u, 9u)), hdrAlpha ? (float)(aLoCode << 8u) : ((float)aLoCode * (65535.0 / 255.0)));
    float4 dec1 = float4((float3)(dHi << uint3(8u, 8u, 9u)), hdrAlpha ? (float)(aHiCode << 8u) : ((float)aHiCode * (65535.0 / 255.0)));
    float4 delta = dec1 - dec0;
    float lenSq = dot(delta, delta);
    float4 proj = delta * (lenSq > 1e-4 ? rcp(lenSq) : 0.0);
    float off = -dot(dec0, proj);
    uint w32 = 0u;
    [loop] for (uint k = 0u; k < 16u; ++k)
    {
        float4 c = AstcLoadFusedMip1Pixel(basePos, k);
        float4 s = float4(AstcFuseLns3(c.rgb), hdrAlpha ? AstcFuseLns3(c.aaa).x : (saturate(c.a) * 65535.0));
        uint w = (uint)(saturate(dot(s, proj) + off) * 3.0 + 0.5);
        w32 |= w << (2u * k);
    }
    uint modeBits = hdrAlpha ? 0x1E042u : 0x1C042u;
    _BlockAtlas[outCoord] = uint4(modeBits | (epLo.r << 17u) | (epHi.r << 25u),
                                  (epHi.r >> 7u) | (epLo.g << 1u) | (epHi.g << 9u) | (epLo.b << 17u) | (epHi.b << 25u),
                                  (epHi.b >> 7u) | (aLoCode << 1u) | (aHiCode << 9u), reversebits(w32));
}

#endif

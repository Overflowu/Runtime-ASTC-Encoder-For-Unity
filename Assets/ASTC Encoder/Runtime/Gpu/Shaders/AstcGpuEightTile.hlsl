#ifndef ASTC_GPU_EIGHT_TILE_HLSL
#define ASTC_GPU_EIGHT_TILE_HLSL

#define BLOCK_X 8
#define BLOCK_Y 8
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK
#include "AstcGpuBise.hlsl"

// Zero-LDS L1-cached 8x8 LDR helpers + GLES3-safe bit packing (idx = 0, no bool across loops).

Texture2D<float4> _AstcSourceTex;
SamplerState sampler_LinearClamp;
RWTexture2D<uint4> _AstcDestTex;
RWTexture2D<uint> _AstcErrorTex;
RWTexture2D<uint4> _AstcBlockMeta;
RWByteAddressBuffer _AstcQueueA;
RWByteAddressBuffer _AstcQueueB;
RWByteAddressBuffer _AstcQueueC;
RWByteAddressBuffer _AstcQueueD;
ByteAddressBuffer _AstcQueueRead;

#define ENQUEUE_EIGHT_TILE(Q, TILE) \
    { \
        uint _qSlot; \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, (TILE).x | ((TILE).y << 16u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }

uint _AstcSrcWidth, _AstcSrcHeight, _AstcMipLevel;
uint _AstcBlockCountX, _AstcBlockCountY, _AstcMode, _AstcIsSRGB, _AstcUseAlphaWeight, _AstcQuality, _AstcPassParam;

#if defined(ASTC8_SRGB)
float3 ToSrgbBytesTile8(float3 input)
{
    float3 sq = sqrt(max(input, 0.0));
    float3 q  = sqrt(sq);
    float3 nl = (-0.12917134 * q + 0.93648667) * sq + 0.26622543 * q - 0.07379132;
    float3 s  = (input <= 0.0031308) ? (input * 12.92) : nl;
    return floor(saturate(s) * 255.0 + 0.5);
}
#endif

uint3 LoadPxRgb8(uint2 origin, uint2 last, uint x, uint y)
{
    float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rgb);
#if defined(ASTC8_SRGB)
    return (uint3)ToSrgbBytesTile8(raw);
#else
    return (uint3)floor(raw * 255.0 + 0.5);
#endif
}

uint4 LoadPxRgba8(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC8_SRGB)
    uint3 rgb = (uint3)ToSrgbBytesTile8(raw.rgb);
#else
    uint3 rgb = (uint3)floor(raw.rgb * 255.0 + 0.5);
#endif
    uint a = (uint)floor(raw.a * 255.0 + 0.5);
    return uint4(rgb, a);
}

uint2 LoadPxNorm8(uint2 origin, uint2 last, uint x, uint y)
{
    float2 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rg);
    uint2 rg = (uint2)floor(raw * 255.0 + 0.5);
    return uint2(rg.y, rg.x); // .x = L (G), .y = A (R)
}

float PickF3_8(float3 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : v.z); }
float PickF4_8(float4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
uint PickU4_8(uint4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
void SetF3_8(inout float3 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else v.z = val; }
void SetF4_8(inout float4 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else if (i == 2u) v.z = val; else v.w = val; }

struct LsStatsRgb8  { float sp2; float3 sp; float3 swp; float sw; float sw2; };
struct LsStatsRgba8 { float4 sp2; float4 sp; float4 swp; float sw; float sw2; };
struct LsStatsNorm8 { float2 sp2; float2 sp; float2 swp; float sw; float sw2; };

uint EvalLsSseRgb8(LsStatsRgb8 st, float nTot, float3 e0, uint3 u0, uint3 u1, uint fl)
{
    uint3 a0 = (fl != 0u) ? u1 : u0;
    uint3 a1 = (fl != 0u) ? u0 : u1;
    float3 da = (float3)a0 - e0;
    float3 dd = (float3)a1 - (float3)a0;
    float sseF = st.sp2 - 2.0 * (dot(da, st.sp) + dot(dd, st.swp))
               + nTot * dot(da, da) + 2.0 * dot(da, dd) * st.sw + dot(dd, dd) * st.sw2;
    return (uint)max(0.0, floor(sseF + 0.5));
}

uint EvalLsSseRgba8_W(LsStatsRgba8 st, float nTot, float4 e0, uint4 u0, uint4 u1, uint fl, float alphaW)
{
    uint4 a0 = (fl != 0u) ? u1 : u0;
    uint4 a1 = (fl != 0u) ? u0 : u1;
    float4 da = (float4)a0 - e0;
    float4 dd = (float4)a1 - (float4)a0;
    float4 cw = float4(1.0, 1.0, 1.0, alphaW);
    float4 ch = st.sp2 - 2.0 * (da * st.sp + dd * st.swp)
              + nTot * da * da + 2.0 * da * dd * st.sw + dd * dd * st.sw2;
    return (uint)max(0.0, floor(dot(cw, ch) + 0.5));
}

uint EvalLsSseRgba8(LsStatsRgba8 st, float nTot, float4 e0, uint4 u0, uint4 u1, uint fl)
{
    return EvalLsSseRgba8_W(st, nTot, e0, u0, u1, fl, 1.35);
}

uint EvalLsSseNorm8(LsStatsNorm8 st, float nTot, float2 e0, uint2 u0, uint2 u1)
{
    float2 da = (float2)u0 - e0;
    float2 dd = (float2)u1 - (float2)u0;
    float2 ch = st.sp2 - 2.0 * (da * st.sp + dd * st.swp)
              + nTot * da * da + 2.0 * da * dd * st.sw + dd * dd * st.sw2;
    return (uint)max(0.0, floor(ch.x + ch.y + 0.5));
}

uint EvalLsSseDpRgb8(
    float3 sp2, float3 sp, float3 swp0, float sw0, float sw20,
    float swp1C, float sw1, float sw21, float nTot,
    float3 e0, float3 mask0, uint ccs, uint3 u0, uint3 u1, uint fl)
{
    uint3 a0 = (fl != 0u) ? u1 : u0;
    uint3 a1 = (fl != 0u) ? u0 : u1;
    float3 da = (float3)a0 - e0;
    float3 dd = (float3)a1 - (float3)a0;
    float3 ch0 = (sp2 - 2.0 * (da * sp + dd * swp0) + nTot * da * da + 2.0 * da * dd * sw0 + dd * dd * sw20) * mask0;
    float3 mask1 = 1.0 - mask0;
    float daC = dot(da, mask1), ddC = dot(dd, mask1);
    float ch1 = dot(sp2, mask1) - 2.0 * (daC * dot(sp, mask1) + ddC * swp1C)
              + nTot * daC * daC + 2.0 * daC * ddC * sw1 + ddC * ddC * sw21;
    return (uint)max(0.0, floor(ch0.x + ch0.y + ch0.z + ch1 + 0.5));
}

uint EvalLsSseDpRgba8_W(
    float4 sp2, float4 sp, float4 swp0, float sw0, float sw20,
    float swp1C, float sw1, float sw21, float nTot,
    float4 e0, float4 mask0, uint ccs, uint4 u0, uint4 u1, uint fl, float alphaW)
{
    uint4 a0 = (fl != 0u) ? u1 : u0;
    uint4 a1 = (fl != 0u) ? u0 : u1;
    float4 da = (float4)a0 - e0;
    float4 dd = (float4)a1 - (float4)a0;
    float4 cw = float4(1.0, 1.0, 1.0, alphaW);
    float4 ch0 = (sp2 - 2.0 * (da * sp + dd * swp0) + nTot * da * da + 2.0 * da * dd * sw0 + dd * dd * sw20) * mask0;
    float4 mask1 = float4((ccs == 0u) ? 1.0 : 0.0, (ccs == 1u) ? 1.0 : 0.0, (ccs == 2u) ? 1.0 : 0.0, (ccs == 3u) ? 1.0 : 0.0);
    float daC = dot(da, mask1), ddC = dot(dd, mask1);
    float ch1 = dot(sp2, mask1) - 2.0 * (daC * dot(sp, mask1) + ddC * swp1C)
              + nTot * daC * daC + 2.0 * daC * ddC * sw1 + ddC * ddC * sw21;
    return (uint)max(0.0, floor(dot(cw, ch0) + dot(cw, mask1) * ch1 + 0.5));
}

uint EvalLsSseDpRgba8(
    float4 sp2, float4 sp, float4 swp0, float sw0, float sw20,
    float swp1C, float sw1, float sw21, float nTot,
    float4 e0, float4 mask0, uint ccs, uint4 u0, uint4 u1, uint fl)
{
    return EvalLsSseDpRgba8_W(sp2, sp, swp0, sw0, sw20, swp1C, sw1, sw21, nTot, e0, mask0, ccs, u0, u1, fl, 1.35);
}

uint EvalLsSseDpNorm8(
    float2 sp2, float2 sp, float swp0, float sw0, float sw20,
    float swp1, float sw1, float sw21, float nTot,
    float2 e0, uint2 u0, uint2 u1)
{
    float2 da = (float2)u0 - e0;
    float2 dd = (float2)u1 - (float2)u0;
    float c0 = sp2.x - 2.0 * (da.x * sp.x + dd.x * swp0) + nTot * da.x * da.x + 2.0 * da.x * dd.x * sw0 + dd.x * dd.x * sw20;
    float c1 = sp2.y - 2.0 * (da.y * sp.y + dd.y * swp1) + nTot * da.y * da.y + 2.0 * da.y * dd.y * sw1 + dd.y * dd.y * sw21;
    return (uint)max(0.0, floor(c0 + c1 + 0.5));
}

// ---------- Bitstream packing helpers (up to 128 bits in uint4) ----------

uint ReadBits4_8(uint4 buf, uint bitPos, uint numBits)
{
    uint wIdx = bitPos >> 5u;
    uint bitOff = bitPos & 31u;
    uint mask = (numBits == 32u) ? 0xFFFFFFFFu : ((1u << numBits) - 1u);
    uint lo = (wIdx == 0u) ? buf.x : ((wIdx == 1u) ? buf.y : ((wIdx == 2u) ? buf.z : buf.w));
    uint hi = (wIdx == 0u) ? buf.y : ((wIdx == 1u) ? buf.z : ((wIdx == 2u) ? buf.w : 0u));
    uint val = lo >> bitOff;
    if (bitOff + numBits > 32u) val |= hi << (32u - bitOff);
    return val & mask;
}

void WriteBits4_8(inout uint4 buf, uint bitPos, uint numBits, uint val)
{
    uint mask = (numBits >= 32u) ? 0xFFFFFFFFu : ((1u << numBits) - 1u);
    val &= mask;
    uint wIdx = bitPos >> 5u;
    uint bitOff = bitPos & 31u;
    uint lo = val << bitOff;
    if (wIdx == 0u) buf.x |= lo;
    else if (wIdx == 1u) buf.y |= lo;
    else if (wIdx == 2u) buf.z |= lo;
    else buf.w |= lo;
    if (bitOff + numBits > 32u)
    {
        uint hiBits = bitOff + numBits - 32u;
        uint hi = (val >> (32u - bitOff)) & ((1u << hiBits) - 1u);
        if (wIdx == 0u) buf.y |= hi;
        else if (wIdx == 1u) buf.z |= hi;
        else if (wIdx == 2u) buf.w |= hi;
    }
}

uint4 InvertBits4_8(uint4 v, uint totalBits)
{
    uint4 r = ~v;
    if (totalBits < 32u)       { r.x &= (1u << totalBits) - 1u; r.y = 0u; r.z = 0u; r.w = 0u; }
    else if (totalBits == 32u) { r.y = 0u; r.z = 0u; r.w = 0u; }
    else if (totalBits < 64u)  { r.y &= (1u << (totalBits - 32u)) - 1u; r.z = 0u; r.w = 0u; }
    else if (totalBits == 64u) { r.z = 0u; r.w = 0u; }
    else if (totalBits < 96u)  { r.z &= (1u << (totalBits - 64u)) - 1u; r.w = 0u; }
    else if (totalBits == 96u) { r.w = 0u; }
    else if (totalBits < 128u) { r.w &= (1u << (totalBits - 96u)) - 1u; }
    return r;
}

uint4 PackW_Pow2_8(uint4 pr, uint totalBits, uint flip)
{
    return (flip != 0u) ? InvertBits4_8(pr, totalBits) : pr;
}

uint MapQ6RankToCode8(uint rk)
{
    return (rk == 0u) ? 0u : ((rk == 1u) ? 2u : ((rk == 2u) ? 4u : ((rk == 3u) ? 5u : ((rk == 4u) ? 3u : 1u))));
}

uint4 PackW_Trits_8(uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    uint maxK = (isQ6 != 0u) ? 5u : 2u;
    uint b = (isQ6 != 0u) ? 1u : 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint k0 = ReadBits4_8(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_8(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_8(pr, (i + 2u) * bpr, bpr) : 0u;
        uint k3 = (i + 3u < total) ? ReadBits4_8(pr, (i + 3u) * bpr, bpr) : 0u;
        uint k4 = (i + 4u < total) ? ReadBits4_8(pr, (i + 4u) * bpr, bpr) : 0u;
        if (flip != 0u)
        {
            k0 = maxK - k0;
            if (i + 1u < total) k1 = maxK - k1;
            if (i + 2u < total) k2 = maxK - k2;
            if (i + 3u < total) k3 = maxK - k3;
            if (i + 4u < total) k4 = maxK - k4;
        }
        if (isQ6 != 0u)
        {
            k0 = MapQ6RankToCode8(k0);
            if (i + 1u < total) k1 = MapQ6RankToCode8(k1);
            if (i + 2u < total) k2 = MapQ6RankToCode8(k2);
            if (i + 3u < total) k3 = MapQ6RankToCode8(k3);
            if (i + 4u < total) k4 = MapQ6RankToCode8(k4);
        }
        uint t0 = (isQ6 != 0u) ? (k0 >> 1u) : k0;
        uint t1 = (isQ6 != 0u) ? (k1 >> 1u) : k1;
        uint t2 = (isQ6 != 0u) ? (k2 >> 1u) : k2;
        uint t3 = (isQ6 != 0u) ? (k3 >> 1u) : k3;
        uint t4 = (isQ6 != 0u) ? (k4 >> 1u) : k4;
        uint T = AstcPack5Trits(t0, t1, t2, t3, t4);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= total) break;
            uint kj = (j == 0u) ? k0 : ((j == 1u) ? k1 : ((j == 2u) ? k2 : ((j == 3u) ? k3 : k4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            if (b != 0u) { AstcWriteBits128(outW, bitPos, 1u, kj & 1u); bitPos += 1u; }
            AstcWriteBits128(outW, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
    return outW;
}

uint4 PackW_Quints_8(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint k0 = ReadBits4_8(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_8(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_8(pr, (i + 2u) * bpr, bpr) : 0u;
        if (flip != 0u)
        {
            k0 = 4u - k0;
            if (i + 1u < total) k1 = 4u - k1;
            if (i + 2u < total) k2 = 4u - k2;
        }
        uint Q = AstcPack3Quints(k0, k1, k2);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= total) break;
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            AstcWriteBits128(outW, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
    return outW;
}

// ---------- Endpoint quantizers and BISE endpoint packers ----------

uint PickEpByte8(uint4 ep0, uint2 ep1, uint idx)
{
    uint w = (idx < 4u) ? ep0.x : ((idx < 8u) ? ep0.y : ((idx < 12u) ? ep0.z : ((idx < 16u) ? ep0.w : ((idx < 20u) ? ep1.x : ep1.y))));
    return (w >> ((idx & 3u) * 8u)) & 255u;
}

void StoreEpByte8(inout uint4 ep0, inout uint2 ep1, uint idx, uint val)
{
    uint sh = (idx & 3u) * 8u;
    uint v = (val & 255u) << sh;
    if (idx < 4u) ep0.x |= v;
    else if (idx < 8u) ep0.y |= v;
    else if (idx < 12u) ep0.z |= v;
    else if (idx < 16u) ep0.w |= v;
    else if (idx < 20u) ep1.x |= v;
    else ep1.y |= v;
}

void WriteEpBits128_8(inout uint4 dst, uint bitPos, uint numBits, uint val)
{
    uint wIdx = bitPos >> 5u;
    uint bitOff = bitPos & 31u;
    uint loMask = (numBits >= 32u) ? 0xFFFFFFFFu : ((1u << numBits) - 1u);
    uint mv = val & loMask;
    uint lo = mv << bitOff;
    if (wIdx == 0u) dst.x |= lo;
    else if (wIdx == 1u) dst.y |= lo;
    else if (wIdx == 2u) dst.z |= lo;
    else dst.w |= lo;
    if (bitOff + numBits > 32u)
    {
        uint spillBits = bitOff + numBits - 32u;
        uint hiMask = (1u << spillBits) - 1u;
        uint hi = (mv >> (32u - bitOff)) & hiMask;
        if (wIdx == 0u) dst.y |= hi;
        else if (wIdx == 1u) dst.z |= hi;
        else if (wIdx == 2u) dst.w |= hi;
    }
}

void PackEpPow2_8(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (b == 8u) ? 255u : ((1u << b) - 1u);
    [loop] for (uint i = 0u; i < epCnt; ++i)
    {
        WriteEpBits128_8(hdr, bitPos, b, PickEpByte8(ep0, ep1, i) & lowMask);
        bitPos += b;
    }
}

void PackEpTrit_8(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 5u)
    {
        uint s0 = PickEpByte8(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte8(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte8(ep0, ep1, i + 2u) : 0u;
        uint s3 = (i + 3u < epCnt) ? PickEpByte8(ep0, ep1, i + 3u) : 0u;
        uint s4 = (i + 4u < epCnt) ? PickEpByte8(ep0, ep1, i + 4u) : 0u;
        uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, s4 >> b);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : ((j == 2u) ? s2 : ((j == 3u) ? s3 : s4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            WriteEpBits128_8(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteEpBits128_8(hdr, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
}

void PackEpQuint_8(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 3u)
    {
        uint s0 = PickEpByte8(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte8(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte8(ep0, ep1, i + 2u) : 0u;
        uint Q = AstcPack3Quints(s0 >> b, s1 >> b, s2 >> b);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : s2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            WriteEpBits128_8(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteEpBits128_8(hdr, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
}

uint QuantPow2Byte8(float c, uint b, out uint uq)
{
    uint maxK = (1u << b) - 1u;
    uint k = (uint)clamp(floor(c * ((float)maxK / 255.0) + 0.5), 0.0, (float)maxK);
    // ASTC bit-replication unquantization for b in {4, 5, 6, 7, 8}
    if (b == 8u) uq = k;
    else if (b == 7u) uq = (k << 1u) | (k >> 6u);
    else if (b == 6u) uq = (k << 2u) | (k >> 4u);
    else if (b == 5u) uq = (k << 3u) | (k >> 2u);
    else uq = (k << 4u) | k;
    return k;
}

void QuantRgbPow2_8(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 c0, c1;
    c0.r = QuantPow2Byte8(e0.r, b, u0.r); c0.g = QuantPow2Byte8(e0.g, b, u0.g); c0.b = QuantPow2Byte8(e0.b, b, u0.b);
    c1.r = QuantPow2Byte8(e1.r, b, u1.r); c1.g = QuantPow2Byte8(e1.g, b, u1.g); c1.b = QuantPow2Byte8(e1.b, b, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte8(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte8(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte8(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte8(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte8(ep0, ep1, baseIdx + 5u, c1.b);
}

uint QuantCodeFast4_8(uint inp, uint R, uint b, uint isTrit, out uint uq);
uint QuantCodeAny_8(uint inp, uint q, out uint uq);

void QuantRgbLut_8(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 6u; ++k)
    {
        uint inp = (k == 0u) ? b0.r : ((k == 1u) ? b0.g : ((k == 2u) ? b0.b : ((k == 3u) ? b1.r : ((k == 4u) ? b1.g : b1.b))));
        uint uq = 0u;
        uint cq = QuantCodeAny_8(inp, q, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c1.r = cq; u1.r = uq; }
        else if (k == 4u) { c1.g = cq; u1.g = uq; }
        else              { c1.b = cq; u1.b = uq; }
    }
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte8(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte8(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte8(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte8(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte8(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaPow2_8(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 c0, c1;
    c0.r = QuantPow2Byte8(e0.r, b, u0.r); c0.g = QuantPow2Byte8(e0.g, b, u0.g);
    c0.b = QuantPow2Byte8(e0.b, b, u0.b); c0.a = QuantPow2Byte8(e0.a, b, u0.a);
    c1.r = QuantPow2Byte8(e1.r, b, u1.r); c1.g = QuantPow2Byte8(e1.g, b, u1.g);
    c1.b = QuantPow2Byte8(e1.b, b, u1.b); c1.a = QuantPow2Byte8(e1.a, b, u1.a);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte8(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte8(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte8(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte8(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte8(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte8(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte8(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantRgbaLut_8(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 8u; ++k)
    {
        uint inp = (k < 4u) ? PickU4_8(b0, k) : PickU4_8(b1, k - 4u);
        uint uq = 0u;
        uint cq = QuantCodeAny_8(inp, q, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c0.a = cq; u0.a = uq; }
        else if (k == 4u) { c1.r = cq; u1.r = uq; }
        else if (k == 5u) { c1.g = cq; u1.g = uq; }
        else if (k == 6u) { c1.b = cq; u1.b = uq; }
        else              { c1.a = cq; u1.a = uq; }
    }
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte8(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte8(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte8(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte8(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte8(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte8(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte8(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantCem10Lut_8(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint3 b1 = (uint3)clamp(floor(e1.rgb + 0.5), 0.0, 255.0);
    uint cr = 0u, cg = 0u, cb = 0u; u1 = 0u; u0 = 0u;
    [loop] for (uint k = 0u; k < 3u; ++k)
    {
        uint inp = (k == 0u) ? b1.r : ((k == 1u) ? b1.g : b1.b);
        uint uq = 0u;
        uint cq = QuantCodeAny_8(inp, q, uq);
        if (k == 0u)      { cr = cq; u1.r = uq; }
        else if (k == 1u) { cg = cq; u1.g = uq; }
        else              { cb = cq; u1.b = uq; }
    }
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeAny_8((uint)floor(sf + 0.5), q, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ba0 = (uint)clamp(floor(e0.a + 0.5), 0.0, 255.0);
    uint ba1 = (uint)clamp(floor(e1.a + 0.5), 0.0, 255.0);
    uint ca0 = 0u, ca1 = 0u;
    [loop] for (uint ka = 0u; ka < 2u; ++ka)
    {
        uint uq = 0u;
        uint cq = QuantCodeAny_8((ka == 0u) ? ba0 : ba1, q, uq);
        if (ka == 0u) { ca0 = cq; u0.a = uq; }
        else          { ca1 = cq; u1.a = uq; }
    }
    StoreEpByte8(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte8(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte8(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte8(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte8(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem6Pow2_8(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint cr = QuantPow2Byte8(e1.r, b, u1.r);
    uint cg = QuantPow2Byte8(e1.g, b, u1.g);
    uint cb = QuantPow2Byte8(e1.b, b, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte8(sf, b, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte8(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte8(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte8(ep0, ep1, baseIdx + 3u, cs);
}

void QuantNormPow2_8(float2 e0, float2 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint2 u0, out uint2 u1)
{
    uint2 c0, c1;
    c0.x = QuantPow2Byte8(e0.x, b, u0.x); c0.y = QuantPow2Byte8(e0.y, b, u0.y);
    c1.x = QuantPow2Byte8(e1.x, b, u1.x); c1.y = QuantPow2Byte8(e1.y, b, u1.y);
    StoreEpByte8(ep0, ep1, baseIdx + 0u, c0.x); StoreEpByte8(ep0, ep1, baseIdx + 1u, c1.x);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, c0.y); StoreEpByte8(ep0, ep1, baseIdx + 3u, c1.y);
}

// ---------- Block finalizers (CRITICAL: pack & reverse weights BEFORE PackEp*_8 so flip is NEVER live across [loop]!) ----------

uint4 Finalize1P_Pow2_8(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_8(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_8(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_Pow2W_8(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_8(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_8(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_Pow2W_8(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_8(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_8(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_QuintW_8(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Quints_8(pr, bpr, total, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_8(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_TritW_8(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_8(pr, bpr, total, isQ6, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_8(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_TritW_8(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_8(pr, bpr, total, isQ6, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_8(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Pow2_8(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_8(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_DP_TritEp_8(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_8(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_DP_QuintEp_8(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_8(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize2P_Pow2_8(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpPow2_8(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_TritEp_8(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpTrit_8(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_QuintEp_8(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpQuint_8(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

void QuantRgbLut_8_NoSwap(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 6u; ++k)
    {
        uint inp = (k == 0u) ? b0.r : ((k == 1u) ? b0.g : ((k == 2u) ? b0.b : ((k == 3u) ? b1.r : ((k == 4u) ? b1.g : b1.b))));
        uint uq = 0u;
        uint cq = QuantCodeAny_8(inp, q, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c1.r = cq; u1.r = uq; }
        else if (k == 4u) { c1.g = cq; u1.g = uq; }
        else              { c1.b = cq; u1.b = uq; }
    }
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte8(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte8(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte8(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte8(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte8(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaLut_8_NoSwap(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint4 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 8u; ++k)
    {
        uint inp = (k < 4u) ? PickU4_8(b0, k) : PickU4_8(b1, k - 4u);
        uint uq = 0u;
        uint cq = QuantCodeAny_8(inp, q, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c0.a = cq; u0.a = uq; }
        else if (k == 4u) { c1.r = cq; u1.r = uq; }
        else if (k == 5u) { c1.g = cq; u1.g = uq; }
        else if (k == 6u) { c1.b = cq; u1.b = uq; }
        else              { c1.a = cq; u1.a = uq; }
    }
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte8(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte8(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte8(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte8(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte8(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte8(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte8(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte8(ep0, ep1, baseIdx + 7u, c1.a);
}

// Exact 2-color RGB encoder: uses Q256 (0 LSB error!) 8x2 Q4 (0x006) or 2x8 Q4 (0x00a) when 1D, else 8x8 Q2 (0x544, Q192).
uint4 EncodeExact2ColorRgb8(uint3 c0, uint3 c1, uint2 w64, out uint isExact256, out uint3 outU0, out uint3 outU1, out uint2 outW64)
{
    uint4 res = 0u;
    isExact256 = 0u; outU0 = 0u; outU1 = 0u; outW64 = w64;
    uint r0 = w64.x & 255u;
    uint rep = r0 * 0x01010101u;
    uint sameRows = (w64.x == rep && w64.y == rep) ? 1u : 0u;
    uint m0 = (w64.x ^ (w64.x >> 1u)) & 0x7F7F7F7Fu;
    uint m1 = (w64.y ^ (w64.y >> 1u)) & 0x7F7F7F7Fu;
    if (sameRows != 0u)
    {
        uint4 pr = 0u;
        [unroll] for (uint gx = 0u; gx < 8u; ++gx)
        {
            uint w = ((r0 >> gx) & 1u) * 3u;
            WriteBits4_8(pr, gx * 2u, 2u, w);
            WriteBits4_8(pr, (8u + gx) * 2u, 2u, w);
        }
        uint4 ep0 = 0u; uint2 ep1 = 0u; uint fl = 0u;
        QuantRgbPow2_8((float3)c0, (float3)c1, 8u, 0u, ep0, ep1, outU0, outU1, fl);
        outW64 = (fl != 0u) ? ~w64 : w64;
        isExact256 = 1u;
        res = Finalize1P_Pow2_8(0x006u, 8u, 8u, 6u, ep0, ep1, pr, 32u, fl);
    }
    else if (m0 == 0u && m1 == 0u)
    {
        uint4 pr = 0u;
        [unroll] for (uint gy = 0u; gy < 8u; ++gy)
        {
            uint b = (gy < 4u) ? ((w64.x >> (gy * 8u)) & 1u) : ((w64.y >> ((gy - 4u) * 8u)) & 1u);
            uint w = b * 3u;
            WriteBits4_8(pr, (gy * 2u) * 2u, 2u, w);
            WriteBits4_8(pr, (gy * 2u + 1u) * 2u, 2u, w);
        }
        uint4 ep0 = 0u; uint2 ep1 = 0u; uint fl = 0u;
        QuantRgbPow2_8((float3)c0, (float3)c1, 8u, 0u, ep0, ep1, outU0, outU1, fl);
        outW64 = (fl != 0u) ? ~w64 : w64;
        isExact256 = 1u;
        res = Finalize1P_Pow2_8(0x00au, 8u, 8u, 6u, ep0, ep1, pr, 32u, fl);
    }
    else
    {
        uint4 ep0 = 0u; uint2 ep1 = 0u; uint fl = 0u;
        QuantRgbLut_8((float3)c0, (float3)c1, ASTC_QUANT_192, 0u, ep0, ep1, outU0, outU1, fl);
        outW64 = (fl != 0u) ? ~w64 : w64;
        isExact256 = 0u;
        res = Finalize1P_TritEp_Pow2W_8(0x544u, 8u, 6u, 6u, ep0, ep1, uint4(outW64, 0u, 0u), 64u, 0u);
    }
    return res;
}

uint4 EncodeExact2ColorRgb8_Pow2(uint3 c0, uint3 c1, uint2 w64)
{
    uint m0 = (w64.x ^ (w64.x >> 1u)) & 0x7F7F7F7Fu;
    uint m1 = (w64.y ^ (w64.y >> 1u)) & 0x7F7F7F7Fu;
    uint r0 = w64.x & 255u;
    uint eqRow0 = (((w64.x >> 8u) & 255u) ^ r0) | (((w64.x >> 16u) & 255u) ^ r0) | (((w64.x >> 24u) & 255u) ^ r0);
    uint eqRow1 = ((w64.y & 255u) ^ r0) | (((w64.y >> 8u) & 255u) ^ r0) | (((w64.y >> 16u) & 255u) ^ r0) | (((w64.y >> 24u) & 255u) ^ r0);
    uint4 ep0 = 0u; uint2 ep1 = 0u; uint3 u0, u1; uint fl = 0u;
    uint4 res = 0u;
    if ((eqRow0 | eqRow1) == 0u)
    {
        uint4 pr = 0u;
        [unroll] for (uint gx = 0u; gx < 8u; ++gx)
        {
            uint w = ((r0 >> gx) & 1u) * 3u;
            WriteBits4_8(pr, gx * 2u, 2u, w);
            WriteBits4_8(pr, (8u + gx) * 2u, 2u, w);
        }
        QuantRgbPow2_8((float3)c0, (float3)c1, 8u, 0u, ep0, ep1, u0, u1, fl);
        res = Finalize1P_Pow2_8(0x006u, 8u, 8u, 6u, ep0, ep1, pr, 32u, fl);
    }
    else if (m0 == 0u && m1 == 0u)
    {
        uint4 pr = 0u;
        [unroll] for (uint gy = 0u; gy < 8u; ++gy)
        {
            uint b = (gy < 4u) ? ((w64.x >> (gy * 8u)) & 1u) : ((w64.y >> ((gy - 4u) * 8u)) & 1u);
            uint w = b * 3u;
            WriteBits4_8(pr, (gy * 2u) * 2u, 2u, w);
            WriteBits4_8(pr, (gy * 2u + 1u) * 2u, 2u, w);
        }
        QuantRgbPow2_8((float3)c0, (float3)c1, 8u, 0u, ep0, ep1, u0, u1, fl);
        res = Finalize1P_Pow2_8(0x00au, 8u, 8u, 6u, ep0, ep1, pr, 32u, fl);
    }
    else
    {
        QuantRgbPow2_8((float3)c0, (float3)c1, 7u, 0u, ep0, ep1, u0, u1, fl);
        if (fl != 0u) w64 = ~w64;
        res = Finalize1P_Pow2_8(0x544u, 8u, 7u, 6u, ep0, ep1, uint4(w64, 0u, 0u), 64u, 0u);
    }
    return res;
}

uint QuantCodeFast4_8(uint inp, uint R, uint b, uint isTrit, out uint uq)
{
    uint k = min((inp * (R - 1u) * 257u + 32768u) >> 16u, R - 1u);
    uint halfR = R >> 1u;
    uint val = (k < halfR) ? k : ((R - 1u) - k);
    uint oddBit = (k < halfR) ? 0u : 1u;
    uint m, d;
    if (isTrit != 0u) { m = (val * 0xAAABu) >> 17u; d = val - m * 3u; }
    else              { m = (val * 0xCCCDu) >> 18u; d = val - m * 5u; }
    uint v = (d << b) | (m << 1u) | oddBit;
    uint A = (oddBit != 0u) ? 0x1FFu : 0u;
    uint C, B;
    if (isTrit != 0u)
    {
        C = (b == 3u) ? 44u : ((b == 4u) ? 22u : 5u);
        B = (b == 3u) ? ((m << 7u) | (m << 2u) | m)
          : (b == 4u) ? ((m << 6u) | m)
                      : ((m << 4u) | (m >> 4u));
    }
    else
    {
        C = (b == 3u) ? 26u : 13u;
        B = (b == 3u) ? ((m << 7u) | (m << 1u) | (m >> 1u))
                      : ((m << 6u) | (m >> 1u));
    }
    uint T = (d * C + B) ^ A;
    uq = (A & 0x80u) | (T >> 2u);
    return v;
}

uint QuantCodeAny_8(uint inp, uint q, out uint uq)
{
    uint res = 0u;
    uq = 0u;
    if (q == ASTC_QUANT_16)
    {
        uint k = min((inp * 15u * 257u + 32768u) >> 16u, 15u);
        uq = (k << 4u) | k;
        res = k;
    }
    else if (q == ASTC_QUANT_32)
    {
        uint k = min((inp * 31u * 257u + 32768u) >> 16u, 31u);
        uq = (k << 3u) | (k >> 2u);
        res = k;
    }
    else if (q == ASTC_QUANT_12)
    {
        uint k = min((inp * 11u * 257u + 32768u) >> 16u, 11u);
        uint val = (k < 6u) ? k : (11u - k);
        uint oddBit = (k < 6u) ? 0u : 1u;
        uint m = (val * 0xAAABu) >> 17u;
        uint d = val - m * 3u;
        res = (d << 2u) | (m << 1u) | oddBit;
        uint A = (oddBit != 0u) ? 0x1FFu : 0u;
        uint B = (m << 8u) | (m << 4u) | (m << 2u) | (m << 1u);
        uint T = (d * 93u + B) ^ A;
        uq = (A & 0x80u) | (T >> 2u);
    }
    else if (q == ASTC_QUANT_20)
    {
        uint k = min((inp * 19u * 257u + 32768u) >> 16u, 19u);
        uint val = (k < 10u) ? k : (19u - k);
        uint oddBit = (k < 10u) ? 0u : 1u;
        uint m = (val * 0xCCCDu) >> 18u;
        uint d = val - m * 5u;
        res = (d << 2u) | (m << 1u) | oddBit;
        uint A = (oddBit != 0u) ? 0x1FFu : 0u;
        uint B = (m << 8u) | (m << 3u) | (m << 2u);
        uint T = (d * 54u + B) ^ A;
        uq = (A & 0x80u) | (T >> 2u);
    }
    else if (q == ASTC_QUANT_160)
    {
        uint k = min((inp * 159u * 257u + 32768u) >> 16u, 159u);
        uint val = (k < 80u) ? k : (159u - k);
        uint oddBit = (k < 80u) ? 0u : 1u;
        uint m = (val * 0xCCCDu) >> 18u;
        uint d = val - m * 5u;
        res = (d << 5u) | (m << 1u) | oddBit;
        uint A = (oddBit != 0u) ? 0x1FFu : 0u;
        uint B = (m << 5u) | (m >> 3u);
        uint T = (d * 6u + B) ^ A;
        uq = (A & 0x80u) | (T >> 2u);
    }
    else if (q == ASTC_QUANT_6)
    {
        uint k = min((inp * 5u * 257u + 32768u) >> 16u, 5u);
        uint val = (k < 3u) ? k : (5u - k);
        uint oddBit = (k < 3u) ? 0u : 1u;
        res = (val << 1u) | oddBit;
        uint A = (oddBit != 0u) ? 0x1FFu : 0u;
        uint T = (val * 204u) ^ A;
        uq = (A & 0x80u) | (T >> 2u);
    }
    else if (q == ASTC_QUANT_24)  { res = QuantCodeFast4_8(inp, 24u, 3u, 1u, uq); }
    else if (q == ASTC_QUANT_40)  { res = QuantCodeFast4_8(inp, 40u, 3u, 0u, uq); }
    else if (q == ASTC_QUANT_48)  { res = QuantCodeFast4_8(inp, 48u, 4u, 1u, uq); }
    else if (q == ASTC_QUANT_80)  { res = QuantCodeFast4_8(inp, 80u, 4u, 0u, uq); }
    else                          { res = QuantCodeFast4_8(inp, 192u, 6u, 1u, uq); }
    return res;
}

void QuantConstAlphaFast4_8(float3 e0, float3 e1, uint minA, uint isZeroA, uint epQ, out uint4 ep0, out uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    uint R = (epQ == ASTC_QUANT_192) ? 192u : ((epQ == ASTC_QUANT_80) ? 80u : ((epQ == ASTC_QUANT_48) ? 48u : 24u));
    uint b = (epQ == ASTC_QUANT_192) ? 6u : ((epQ == ASTC_QUANT_24) ? 3u : 4u);
    uint isTrit = (epQ == ASTC_QUANT_80) ? 0u : 1u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint cqA = 0u;
    uint cnt = 6u + isZeroA;
    [loop] for (uint k = 0u; k < cnt; ++k)
    {
        uint inp = (k == 0u) ? b0.r : ((k == 1u) ? b0.g : ((k == 2u) ? b0.b : ((k == 3u) ? b1.r : ((k == 4u) ? b1.g : ((k == 5u) ? b1.b : minA)))));
        uint uq = 0u;
        uint cq = QuantCodeFast4_8(inp, R, b, isTrit, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c1.r = cq; u1.r = uq; }
        else if (k == 4u) { c1.g = cq; u1.g = uq; }
        else if (k == 5u) { c1.b = cq; u1.b = uq; }
        else              { cqA = cq; }
    }
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte8(ep0, ep1, 0u, c0.r); StoreEpByte8(ep0, ep1, 1u, c1.r);
    StoreEpByte8(ep0, ep1, 2u, c0.g); StoreEpByte8(ep0, ep1, 3u, c1.g);
    StoreEpByte8(ep0, ep1, 4u, c0.b); StoreEpByte8(ep0, ep1, 5u, c1.b);
    if (isZeroA != 0u) { StoreEpByte8(ep0, ep1, 6u, cqA); StoreEpByte8(ep0, ep1, 7u, cqA); }
}

void QuantConstAlphaLut_8(float3 e0, float3 e1, uint minA, uint isZeroA, uint q, out uint4 ep0, out uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    uint3 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint cqA = 0u;
    uint cnt = 6u + isZeroA;
    [loop] for (uint k = 0u; k < cnt; ++k)
    {
        uint inp = (k == 0u) ? b0.r : ((k == 1u) ? b0.g : ((k == 2u) ? b0.b : ((k == 3u) ? b1.r : ((k == 4u) ? b1.g : ((k == 5u) ? b1.b : minA)))));
        uint uq = 0u;
        uint cq = QuantCodeAny_8(inp, q, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c1.r = cq; u1.r = uq; }
        else if (k == 4u) { c1.g = cq; u1.g = uq; }
        else if (k == 5u) { c1.b = cq; u1.b = uq; }
        else              { cqA = cq; }
    }
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte8(ep0, ep1, 0u, c0.r); StoreEpByte8(ep0, ep1, 1u, c1.r);
    StoreEpByte8(ep0, ep1, 2u, c0.g); StoreEpByte8(ep0, ep1, 3u, c1.g);
    StoreEpByte8(ep0, ep1, 4u, c0.b); StoreEpByte8(ep0, ep1, 5u, c1.b);
    if (isZeroA != 0u) { StoreEpByte8(ep0, ep1, 6u, cqA); StoreEpByte8(ep0, ep1, 7u, cqA); }
}

void QuantRgbaFast4_8(float4 e0, float4 e1, uint R, uint b, out uint4 ep0, out uint2 ep1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint4 c0 = 0u, c1 = 0u, u0 = 0u, u1 = 0u;
    [loop] for (uint k = 0u; k < 8u; ++k)
    {
        uint inp = (k < 4u) ? PickU4_8(b0, k) : PickU4_8(b1, k - 4u);
        uint uq = 0u;
        uint cq = QuantCodeFast4_8(inp, R, b, 1u, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c0.a = cq; u0.a = uq; }
        else if (k == 4u) { c1.r = cq; u1.r = uq; }
        else if (k == 5u) { c1.g = cq; u1.g = uq; }
        else if (k == 6u) { c1.b = cq; u1.b = uq; }
        else              { c1.a = cq; u1.a = uq; }
    }
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        flip = 1u;
    }
    StoreEpByte8(ep0, ep1, 0u, c0.r); StoreEpByte8(ep0, ep1, 1u, c1.r);
    StoreEpByte8(ep0, ep1, 2u, c0.g); StoreEpByte8(ep0, ep1, 3u, c1.g);
    StoreEpByte8(ep0, ep1, 4u, c0.b); StoreEpByte8(ep0, ep1, 5u, c1.b);
    StoreEpByte8(ep0, ep1, 6u, c0.a); StoreEpByte8(ep0, ep1, 7u, c1.a);
}

void QuantRgbaQ48Fast_8(float4 e0, float4 e1, out uint4 ep0, out uint2 ep1, out uint flip)
{
    QuantRgbaFast4_8(e0, e1, 48u, 4u, ep0, ep1, flip);
}

uint MapGridCoord8(uint g, uint N)
{
    if (N == 8u) return g;
    if (N == 6u) return (g == 0u) ? 0u : ((g == 1u) ? 1u : ((g == 2u) ? 3u : ((g == 3u) ? 4u : ((g == 4u) ? 6u : 7u))));
    if (N == 5u) return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 4u : ((g == 3u) ? 5u : 7u)));
    if (N == 4u) return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 5u : 7u));
    if (N == 3u) return (g == 0u) ? 0u : ((g == 1u) ? 4u : 7u);
    return (g == 0u) ? 0u : 7u;
}

// ---------- BlockMeta8 pack / unpack ----------

uint PackU4Bytes8(uint4 v) { return (v.r & 255u) | ((v.g & 255u) << 8u) | ((v.b & 255u) << 16u) | ((v.a & 255u) << 24u); }
uint4 UnpackU4Bytes8(uint p) { return uint4(p & 255u, (p >> 8u) & 255u, (p >> 16u) & 255u, p >> 24u); }

uint4 PackBlockMeta8(float4 e0, float4 e1, float4 meanAll, uint bestCcs, uint minA, uint maxA, uint flags)
{
    uint mx = PackU4Bytes8((uint4)clamp(floor(e0 + 0.5), 0.0, 255.0));
    uint my = PackU4Bytes8((uint4)clamp(floor(e1 + 0.5), 0.0, 255.0));
    uint3 mu = (uint3)clamp(floor(meanAll.rgb + 0.5), 0.0, 255.0);
    uint mz = mu.r | (mu.g << 8u) | (mu.b << 16u) | ((bestCcs & 3u) << 24u);
    uint mw = (minA & 255u) | ((maxA & 255u) << 8u) | ((flags & 255u) << 24u);
    return uint4(mx, my, mz, mw);
}

void UnpackBlockMeta8(uint4 meta, out float4 e0, out float4 e1, out float4 meanAll, out uint bestCcs, out uint minA, out uint maxA, out uint flags)
{
    e0 = (float4)UnpackU4Bytes8(meta.x);
    e1 = (float4)UnpackU4Bytes8(meta.y);
    bestCcs = (meta.z >> 24u) & 3u;
    minA = meta.w & 255u;
    maxA = (meta.w >> 8u) & 255u;
    flags = meta.w >> 24u;
    meanAll = float4((float)(meta.z & 255u), (float)((meta.z >> 8u) & 255u), (float)((meta.z >> 16u) & 255u),
                     ((flags & 1u) != 0u) ? 0.5 * (float)(minA + maxA) : 255.0);
}

// ---------- ASTC 8x8 Hardware Bilinear Weight Upsampling (Ds = 146) ----------

uint UnquantW8(uint rk, uint q)
{
    if (q == ASTC_QUANT_2)  return rk << 6u;
    if (q == ASTC_QUANT_3)  return rk << 5u;
    if (q == ASTC_QUANT_4)  return rk * 21u + (rk >> 1u);
    if (q == ASTC_QUANT_5)  return rk << 4u;
    if (q == ASTC_QUANT_6)  return min(rk * 13u, 64u) - ((rk == 1u || rk == 2u) ? 1u : 0u);
    if (q == ASTC_QUANT_8)  { uint w = (rk << 3u) | rk; return w + (w >> 5u); }
    if (q == ASTC_QUANT_16) { uint w = (rk << 2u) | (rk >> 2u); return w + (w >> 5u); }
    uint w32 = (rk << 1u) | (rk >> 4u);
    return w32 + (w32 >> 5u);
}

uint QuantW8(float t01, uint q)
{
    float w64 = clamp(t01, 0.0, 1.0) * 64.0;
    if (q == ASTC_QUANT_2)  return (w64 >= 32.0) ? 1u : 0u;
    if (q == ASTC_QUANT_3)  return (w64 < 16.0) ? 0u : ((w64 < 48.0) ? 1u : 2u);
    if (q == ASTC_QUANT_4)  return (w64 < 10.5) ? 0u : ((w64 < 32.0) ? 1u : ((w64 < 53.5) ? 2u : 3u));
    if (q == ASTC_QUANT_5)  return (uint)clamp(floor(w64 * (4.0 / 64.0) + 0.5), 0.0, 4.0);
    if (q == ASTC_QUANT_6)  return (w64 < 6.0) ? 0u : ((w64 < 18.5) ? 1u : ((w64 < 32.0) ? 2u : ((w64 < 45.5) ? 3u : ((w64 < 58.0) ? 4u : 5u))));
    if (q == ASTC_QUANT_8)  return (w64 < 32.0) ? min((uint)((w64 + 4.5) * (1.0 / 9.0)), 3u) : min((uint)((w64 + 3.5) * (1.0 / 9.0)), 7u);
    if (q == ASTC_QUANT_16) return (w64 < 32.0) ? min((uint)((w64 + 2.0) * 0.25), 7u) : min((uint)((w64 + 1.0) * 0.25), 15u);
    // ASTC_QUANT_32
    return (w64 < 32.0) ? min((uint)((w64 + 1.0) * 0.5), 15u) : min((uint)(w64 * 0.5), 31u);
}

uint GsCoord8(uint p, uint N)
{
    // Exact ASTC Ds = floor((1024 + 4) / 7) = 146
    return (p * 146u * (N - 1u) + 32u) >> 6u;
}

uint EvalUpsample1P_Row8(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 8u) ? (x << 4u) : GsCoord8(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = UnquantW8(ReadBits4_8(pr, (r0Base + js) * bpr, bpr), q);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = UnquantW8(ReadBits4_8(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr), q);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = UnquantW8(ReadBits4_8(pr, (r1Base + js) * bpr, bpr), q);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = UnquantW8(ReadBits4_8(pr, (r0Base + js1) * bpr, bpr), q);
        uint p01 = UnquantW8(ReadBits4_8(pr, (r1Base + js ) * bpr, bpr), q);
        uint p11 = UnquantW8(ReadBits4_8(pr, (r1Base + js1) * bpr, bpr), q);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint EvalUpsample6x6_Q4Q5_8(uint4 pr, uint useQ5, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint bpr = (useQ5 != 0u) ? 3u : 2u;
    uint gs = GsCoord8(x, 6u);
    uint js = gs >> 4u, fs = gs & 15u;
    uint rk00 = ReadBits4_8(pr, (r0Base + js) * bpr, bpr);
    uint p00 = (useQ5 != 0u) ? (rk00 << 4u) : (rk00 * 21u + (rk00 >> 1u));
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint rk10 = ReadBits4_8(pr, (r0Base + min(js + 1u, 5u)) * bpr, bpr);
            uint p10 = (useQ5 != 0u) ? (rk10 << 4u) : (rk10 * 21u + (rk10 >> 1u));
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint rk01 = ReadBits4_8(pr, (r1Base + js) * bpr, bpr);
        uint p01 = (useQ5 != 0u) ? (rk01 << 4u) : (rk01 * 21u + (rk01 >> 1u));
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, 5u);
        uint rk10 = ReadBits4_8(pr, (r0Base + js1) * bpr, bpr);
        uint rk01 = ReadBits4_8(pr, (r1Base + js ) * bpr, bpr);
        uint rk11 = ReadBits4_8(pr, (r1Base + js1) * bpr, bpr);
        uint p10 = (useQ5 != 0u) ? (rk10 << 4u) : (rk10 * 21u + (rk10 >> 1u));
        uint p01 = (useQ5 != 0u) ? (rk01 << 4u) : (rk01 * 21u + (rk01 >> 1u));
        uint p11 = (useQ5 != 0u) ? (rk11 << 4u) : (rk11 * 21u + (rk11 >> 1u));
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint ReadQ4_Aligned_8(uint4 pr, uint idx)
{
    uint bp = idx * 2u;
    uint rk = (PickU4_8(pr, bp >> 5u) >> (bp & 31u)) & 3u;
    return rk * 21u + (rk >> 1u);
}

uint EvalUpsampleQ4_Aligned_8(uint4 pr, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 8u) ? (x << 4u) : GsCoord8(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = ReadQ4_Aligned_8(pr, r0Base + js);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = ReadQ4_Aligned_8(pr, r0Base + min(js + 1u, gw - 1u));
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = ReadQ4_Aligned_8(pr, r1Base + js);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = ReadQ4_Aligned_8(pr, r0Base + js1);
        uint p01 = ReadQ4_Aligned_8(pr, r1Base + js);
        uint p11 = ReadQ4_Aligned_8(pr, r1Base + js1);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint EvalUpsample1P_8(uint4 pr, uint bpr, uint q, uint gw, uint gh, uint x, uint y)
{
    uint gt = (gh == 8u) ? (y << 4u) : GsCoord8(y, gh);
    uint jt = gt >> 4u, ft = gt & 15u;
    uint jt1 = min(jt + 1u, gh - 1u);
    return EvalUpsample1P_Row8(pr, bpr, q, gw, x, jt * gw, jt1 * gw, ft);
}

uint EvalUpsampleDP_8(uint4 pr, uint bpr, uint q, uint gw, uint gh, uint plane, uint x, uint y)
{
    uint gs = (gw == 8u) ? (x << 4u) : GsCoord8(x, gw);
    uint gt = (gh == 8u) ? (y << 4u) : GsCoord8(y, gh);
    uint js = gs >> 4u, fs = gs & 15u;
    uint jt = gt >> 4u, ft = gt & 15u;
    uint w11 = (fs * ft + 8u) >> 4u;
    uint w10 = fs - w11;
    uint w01 = ft - w11;
    uint w00 = 16u - fs - ft + w11;
    uint js1 = min(js + 1u, gw - 1u);
    uint jt1 = min(jt + 1u, gh - 1u);
    uint p00 = UnquantW8(ReadBits4_8(pr, ((jt  * gw + js ) * 2u + plane) * bpr, bpr), q);
    uint p10 = UnquantW8(ReadBits4_8(pr, ((jt  * gw + js1) * 2u + plane) * bpr, bpr), q);
    uint p01 = UnquantW8(ReadBits4_8(pr, ((jt1 * gw + js ) * 2u + plane) * bpr, bpr), q);
    uint p11 = UnquantW8(ReadBits4_8(pr, ((jt1 * gw + js1) * 2u + plane) * bpr, bpr), q);
    return (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
}

void EvalUpsampleDP_RowPair8(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft, out uint w0, out uint w1)
{
    uint gs = (gw == 8u) ? (x << 4u) : GsCoord8(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint w11 = (fs * ft + 8u) >> 4u;
    uint w10 = fs - w11;
    uint w01 = ft - w11;
    uint w00 = 16u - fs - ft + w11;
    uint js1 = min(js + 1u, gw - 1u);
    uint i00 = (r0Base + js ) * 2u;
    uint i10 = (r0Base + js1) * 2u;
    uint i01 = (r1Base + js ) * 2u;
    uint i11 = (r1Base + js1) * 2u;
    uint a00 = UnquantW8(ReadBits4_8(pr, i00 * bpr, bpr), q);
    uint a10 = UnquantW8(ReadBits4_8(pr, i10 * bpr, bpr), q);
    uint a01 = UnquantW8(ReadBits4_8(pr, i01 * bpr, bpr), q);
    uint a11 = UnquantW8(ReadBits4_8(pr, i11 * bpr, bpr), q);
    w0 = (a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11 + 8u) >> 4u;
    uint b00 = UnquantW8(ReadBits4_8(pr, (i00 + 1u) * bpr, bpr), q);
    uint b10 = UnquantW8(ReadBits4_8(pr, (i10 + 1u) * bpr, bpr), q);
    uint b01 = UnquantW8(ReadBits4_8(pr, (i01 + 1u) * bpr, bpr), q);
    uint b11 = UnquantW8(ReadBits4_8(pr, (i11 + 1u) * bpr, bpr), q);
    w1 = (b00 * w00 + b10 * w10 + b01 * w01 + b11 * w11 + 8u) >> 4u;
}

// ---------- Exact 2-Partition Hash (Khronos Section 22.21, smallBlock = false for 8x8) ----------

uint AstcHash52_8(uint inp)
{
    inp ^= inp >> 15u;
    inp *= 0xEEDE0891u;
    inp ^= inp >> 5u;
    inp += inp << 16u;
    inp ^= inp >> 7u;
    inp ^= inp >> 3u;
    inp ^= inp << 6u;
    inp ^= inp >> 17u;
    return inp;
}

struct AstcPart2Params8
{
    uint seed1, seed2, seed3, seed4, offA, offB;
};

AstcPart2Params8 AstcPreparePartition2_8(uint seed)
{
    uint s = seed + 1024u;
    uint rnum = AstcHash52_8(s);
    uint seed1 = (rnum & 0xFu);         seed1 *= seed1;
    uint seed2 = ((rnum >> 4u) & 0xFu); seed2 *= seed2;
    uint seed3 = ((rnum >> 8u) & 0xFu); seed3 *= seed3;
    uint seed4 = ((rnum >> 12u) & 0xFu); seed4 *= seed4;
    uint sh1, sh2;
    if ((s & 1u) != 0u) { sh1 = ((s & 2u) != 0u) ? 4u : 5u; sh2 = 5u; }
    else                { sh1 = 5u; sh2 = ((s & 2u) != 0u) ? 4u : 5u; }
    AstcPart2Params8 p;
    p.seed1 = seed1 >> sh1;
    p.seed2 = seed2 >> sh2;
    p.seed3 = seed3 >> sh1;
    p.seed4 = seed4 >> sh2;
    p.offA = rnum >> 14u;
    p.offB = rnum >> 10u;
    return p;
}

uint AstcEvalPartition2_8(AstcPart2Params8 p, uint x, uint y)
{
    uint a = (p.seed1 * x + p.seed2 * y + p.offA) & 0x3Fu;
    uint b = (p.seed3 * x + p.seed4 * y + p.offB) & 0x3Fu;
    return (b > a) ? 1u : 0u;
}

// Verified 0/64-error ASTC 8x8 2-partition seeds: H-split y >= k (k=1..7), V-split x >= k (k=1..7)
uint GetExactHSeed8(uint k)
{
    return (k == 1u) ? 333u : ((k == 2u) ? 120u : ((k == 3u) ? 182u : ((k == 4u) ? 400u : ((k == 5u) ? 60u : ((k == 6u) ? 118u : 152u)))));
}
uint GetExactVSeed8(uint k)
{
    return (k == 1u) ? 16u : ((k == 2u) ? 19u : ((k == 3u) ? 209u : ((k == 4u) ? 28u : ((k == 5u) ? 155u : ((k == 6u) ? 20u : 32u)))));
}
uint GetExactDiagSeed8(uint i)
{
    // 6 exact/near-exact diagonal seeds: x+y>=7(0), x+y>=5(0), x-y>=0(0), x-y>=2(0), x+y>=9(3), y-x>=2(5)
    return (i == 0u) ? 543u : ((i == 1u) ? 783u : ((i == 2u) ? 116u : ((i == 3u) ? 240u : ((i == 4u) ? 114u : 684u))));
}

// ---------- Exact 1D Separable Pseudoinverse (Py @ T @ Px.T, ZERO dcl_indexableTemp) ----------

float4 UnpackBytes4_8(uint w)
{
    return float4((float)(w & 255u), (float)((w >> 8u) & 255u), (float)((w >> 16u) & 255u), (float)(w >> 24u)) * (1.0 / 255.0);
}

uint ThresholdRow8(uint lo, uint hi, uint midLb)
{
    uint r = 0u;
    if (( lo        & 255u) >= midLb) r |= 1u;
    if (((lo >>  8u) & 255u) >= midLb) r |= 2u;
    if (((lo >> 16u) & 255u) >= midLb) r |= 4u;
    if (( lo >> 24u        ) >= midLb) r |= 8u;
    if (( hi        & 255u) >= midLb) r |= 16u;
    if (((hi >>  8u) & 255u) >= midLb) r |= 32u;
    if (((hi >> 16u) & 255u) >= midLb) r |= 64u;
    if (( hi >> 24u        ) >= midLb) r |= 128u;
    return r;
}

float P6Dot8(uint g, float4 r0, float4 r1)
{
    if (g == 0u) return dot(r0, float4(+0.967275, +0.104719, -0.127990, +0.064956)) + dot(r1, float4(-0.006723, -0.005112, +0.003834, -0.000959));
    if (g == 1u) return dot(r0, float4(-0.287351, +0.919524, +0.653915, -0.331864)) + dot(r1, float4(+0.034349, +0.026120, -0.019590, +0.004898));
    if (g == 2u) return dot(r0, float4(+0.076902, -0.246087, +0.300773, +1.007366)) + dot(r1, float4(-0.104266, -0.079287, +0.059465, -0.014866));
    if (g == 3u) return dot(r0, float4(-0.018670, +0.059743, -0.073019, -0.105833)) + dot(r1, float4(+0.996397, +0.323158, -0.242368, +0.060592));
    if (g == 4u) return dot(r0, float4(+0.005432, -0.017382, +0.021245, +0.030792)) + dot(r1, float4(-0.289905, +0.571013, +0.905074, -0.226268));
    return              dot(r0, float4(-0.000959, +0.003067, -0.003749, -0.005434)) + dot(r1, float4(+0.051160, -0.100767, +0.075575, +0.981106));
}

float P5Dot8(uint g, float4 r0, float4 r1)
{
    if (g == 0u) return dot(r0, float4(+0.881593, +0.270644, -0.169588, -0.012311)) + dot(r1, float4(+0.044870, -0.009481, -0.010179, +0.004453));
    if (g == 1u) return dot(r0, float4(-0.204539, +0.467517, +0.821023, +0.059603)) + dot(r1, float4(-0.217226, +0.045902, +0.049278, -0.021559));
    if (g == 2u) return dot(r0, float4(+0.075065, -0.171576, -0.159819, +0.756331)) + dot(r1, float4(+0.756331, -0.159819, -0.171576, +0.075065));
    if (g == 3u) return dot(r0, float4(-0.021559, +0.049278, +0.045902, -0.217226)) + dot(r1, float4(+0.059603, +0.821023, +0.467517, -0.204539));
    return              dot(r0, float4(+0.004453, -0.010179, -0.009481, +0.044870)) + dot(r1, float4(-0.012311, -0.169588, +0.270644, +0.881593));
}

float P6HalfDot8(uint g, float4 halfRow)
{
    if (g == 0u) return dot(halfRow, float4(+0.958685, +0.103789, -0.126853, +0.064379));
    if (g == 1u) return dot(halfRow, float4(-0.301136, +0.963635, +0.685285, -0.347784));
    if (g == 2u) return dot(halfRow, float4(+0.067520, -0.216064, +0.264078, +0.884466));
    if (g == 3u) return dot(halfRow, float4(+0.884466, +0.264078, -0.216064, +0.067520));
    if (g == 4u) return dot(halfRow, float4(-0.347784, +0.685285, +0.963635, -0.301136));
    return              dot(halfRow, float4(+0.064379, -0.126853, +0.103789, +0.958685));
}

float P3Dot8(uint g, float4 r0, float4 r1)
{
    if (g == 0u) return dot(r0, float4(+0.653806, +0.395689, +0.189195, -0.068923)) + dot(r1, float4(-0.143341, -0.071270, -0.013613, +0.058458));
    if (g == 1u) return dot(r0, float4(-0.172170, +0.040094, +0.209906, +0.422170)) + dot(r1, float4(+0.422170, +0.209906, +0.040094, -0.172170));
    return              dot(r0, float4(+0.058458, -0.013613, -0.071270, -0.143341)) + dot(r1, float4(-0.068923, +0.189195, +0.395689, +0.653806));
}

float P4Dot8(uint g, float4 r0, float4 r1)
{
    if (g == 0u) return dot(r0, float4(+0.805363, +0.363455, -0.078453, -0.121551)) + dot(r1, float4(-0.021756, +0.051682, +0.017647, -0.016387));
    if (g == 1u) return dot(r0, float4(-0.204713, +0.220460, +0.645632, +0.455481)) + dot(r1, float4(+0.081527, -0.193664, -0.066129, +0.061406));
    if (g == 2u) return dot(r0, float4(+0.061406, -0.066129, -0.193664, +0.081527)) + dot(r1, float4(+0.455481, +0.645632, +0.220460, -0.204713));
    return              dot(r0, float4(-0.016387, +0.017647, +0.051682, -0.021756)) + dot(r1, float4(-0.121551, -0.078453, +0.363455, +0.805363));
}

float P4HalfDot8(uint g, float4 halfRow)
{
    if (g == 0u) return dot(halfRow, float4(+0.831612, +0.375000, -0.080600, -0.126012));
    if (g == 1u) return dot(halfRow, float4(-0.183692, +0.197133, +0.578853, +0.407706));
    if (g == 2u) return dot(halfRow, float4(+0.407706, +0.578853, +0.197133, -0.183692));
    return              dot(halfRow, float4(-0.126012, -0.080600, +0.375000, +0.831612));
}

void PinvWeights8(uint N, uint g, out float4 w0, out float4 w1)
{
    if (N == 7u)
    {
        if (g == 0u)      { w0 = float4(+0.999714, +0.002285, -0.006397, +0.010053); w1 = float4(-0.010053, +0.005864, -0.001676, +0.000209); }
        else if (g == 1u) { w0 = float4(-0.140205, +1.121641, +0.059405, -0.093350); w1 = float4(+0.093350, -0.054454, +0.015558, -0.001945); }
        else if (g == 2u) { w0 = float4(+0.054424, -0.435394, +1.219104, +0.369980); w1 = float4(-0.369980, +0.215821, -0.061663, +0.007708); }
        else if (g == 3u) { w0 = float4(-0.024458, +0.195663, -0.547856, +0.860916); w1 = float4(+0.916862, -0.534836, +0.152810, -0.019101); }
        else if (g == 4u) { w0 = float4(+0.008467, -0.067739, +0.189668, -0.298050); w1 = float4(+0.298050, +1.159471, -0.331277, +0.041410); }
        else if (g == 5u) { w0 = float4(-0.001945, +0.015558, -0.043563, +0.068457); w1 = float4(-0.068457, +0.039933, +1.131448, -0.141431); }
        else              { w0 = float4(+0.000209, -0.001676, +0.004691, -0.007372); w1 = float4(+0.007372, -0.004300, +0.001229, +0.999846); }
    }
    else if (N == 6u)
    {
        if (g == 0u)      { w0 = float4(+0.967275, +0.104719, -0.127990, +0.064956); w1 = float4(-0.006723, -0.005112, +0.003834, -0.000959); }
        else if (g == 1u) { w0 = float4(-0.287351, +0.919524, +0.653915, -0.331864); w1 = float4(+0.034349, +0.026120, -0.019590, +0.004898); }
        else if (g == 2u) { w0 = float4(+0.076902, -0.246087, +0.300773, +1.007366); w1 = float4(-0.104266, -0.079287, +0.059465, -0.014866); }
        else if (g == 3u) { w0 = float4(-0.018670, +0.059743, -0.073019, -0.105833); w1 = float4(+0.996397, +0.323158, -0.242368, +0.060592); }
        else if (g == 4u) { w0 = float4(+0.005432, -0.017382, +0.021245, +0.030792); w1 = float4(-0.289905, +0.571013, +0.905074, -0.226268); }
        else              { w0 = float4(-0.000959, +0.003067, -0.003749, -0.005434); w1 = float4(+0.051160, -0.100767, +0.075575, +0.981106); }
    }
    else if (N == 5u)
    {
        if (g == 0u)      { w0 = float4(+0.881593, +0.270644, -0.169588, -0.012311); w1 = float4(+0.044870, -0.009481, -0.010179, +0.004453); }
        else if (g == 1u) { w0 = float4(-0.204539, +0.467517, +0.821023, +0.059603); w1 = float4(-0.217226, +0.045902, +0.049278, -0.021559); }
        else if (g == 2u) { w0 = float4(+0.075065, -0.171576, -0.159819, +0.756331); w1 = float4(+0.756331, -0.159819, -0.171576, +0.075065); }
        else if (g == 3u) { w0 = float4(-0.021559, +0.049278, +0.045902, -0.217226); w1 = float4(+0.059603, +0.821023, +0.467517, -0.204539); }
        else              { w0 = float4(+0.004453, -0.010179, -0.009481, +0.044870); w1 = float4(-0.012311, -0.169588, +0.270644, +0.881593); }
    }
    else if (N == 4u)
    {
        if (g == 0u)      { w0 = float4(+0.805363, +0.363455, -0.078453, -0.121551); w1 = float4(-0.021756, +0.051682, +0.017647, -0.016387); }
        else if (g == 1u) { w0 = float4(-0.204713, +0.220460, +0.645632, +0.455481); w1 = float4(+0.081527, -0.193664, -0.066129, +0.061406); }
        else if (g == 2u) { w0 = float4(+0.061406, -0.066129, -0.193664, +0.081527); w1 = float4(+0.455481, +0.645632, +0.220460, -0.204713); }
        else              { w0 = float4(-0.016387, +0.017647, +0.051682, -0.021756); w1 = float4(-0.121551, -0.078453, +0.363455, +0.805363); }
    }
    else if (N == 3u)
    {
        if (g == 0u)      { w0 = float4(+0.653806, +0.395689, +0.189195, -0.068923); w1 = float4(-0.143341, -0.071270, -0.013613, +0.058458); }
        else if (g == 1u) { w0 = float4(-0.172170, +0.040094, +0.209906, +0.422170); w1 = float4(+0.422170, +0.209906, +0.040094, -0.172170); }
        else              { w0 = float4(+0.058458, -0.013613, -0.071270, -0.143341); w1 = float4(-0.068923, +0.189195, +0.395689, +0.653806); }
    }
    else
    {
        // N == 2
        if (g == 0u)      { w0 = float4(+0.415909, +0.343182, +0.234091, +0.161364); w1 = float4(+0.088636, +0.015909, -0.093182, -0.165909); }
        else              { w0 = float4(-0.165909, -0.093182, +0.015909, +0.088636); w1 = float4(+0.161364, +0.234091, +0.343182, +0.415909); }
    }
}

float PinvDot8(uint N, uint g, float4 r0, float4 r1)
{
    if (N == 8u) return (g < 4u) ? PickF4_8(r0, g) : PickF4_8(r1, g - 4u);
    float4 w0, w1;
    PinvWeights8(N, g, w0, w1);
    return dot(r0, w0) + dot(r1, w1);
}

uint4 QuantGridPinv_8(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0, col1;
        if (gw == 8u)
        {
            uint sh = (gx & 3u) * 8u;
            uint4 w01 = (gx < 4u) ? uint4(t0.x, t0.z, t1.x, t1.z) : uint4(t0.y, t0.w, t1.y, t1.w);
            uint4 w23 = (gx < 4u) ? uint4(t2.x, t2.z, t3.x, t3.z) : uint4(t2.y, t2.w, t3.y, t3.w);
            col0 = float4((w01 >> sh) & 255u) * (1.0 / 255.0);
            col1 = float4((w23 >> sh) & 255u) * (1.0 / 255.0);
        }
        else
        {
            float4 wx0, wx1;
            PinvWeights8(gw, gx, wx0, wx1);
            col0 = 0.0; col1 = 0.0;
            [loop] for (uint y = 0u; y < 8u; ++y)
            {
                uint lo = (y == 0u) ? t0.x : ((y == 1u) ? t0.z : ((y == 2u) ? t1.x : ((y == 3u) ? t1.z : ((y == 4u) ? t2.x : ((y == 5u) ? t2.z : ((y == 6u) ? t3.x : t3.z))))));
                uint hi = (y == 0u) ? t0.y : ((y == 1u) ? t0.w : ((y == 2u) ? t1.y : ((y == 3u) ? t1.w : ((y == 4u) ? t2.y : ((y == 5u) ? t2.w : ((y == 6u) ? t3.y : t3.w))))));
                float rv = dot(UnpackBytes4_8(lo), wx0) + dot(UnpackBytes4_8(hi), wx1);
                if (y < 4u) SetF4_8(col0, y, rv); else SetF4_8(col1, y - 4u, rv);
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 8u)
            {
                v = (gy < 4u) ? PickF4_8(col0, gy) : PickF4_8(col1, gy - 4u);
            }
            else
            {
                float4 wy0, wy1;
                PinvWeights8(gh, gy, wy0, wy1);
                v = dot(col0, wy0) + dot(col1, wy1);
            }
            WriteBits4_8(pr, (gy * gw + gx) * bpr, bpr, QuantW8(saturate(v), q));
        }
    }
    return pr;
}

uint4 QuantGridPinv6_8(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint q, uint bpr)
{
    return QuantGridPinv_8(t0, t1, t2, t3, 6u, 6u, q, bpr);
}

// ---------- Direct fast grid projection (separable 1D pinv) + exact 64-px LS refit (1P RGB / RGBA / Norm) ----------

void ProjectRefit1P_Rgb8(
    uint2 origin, uint2 last, uint gw, uint gh, uint q, uint bpr,
    float3 e0, float3 e1,
    out uint4 pr, out float3 ne0, out float3 ne1, out LsStatsRgb8 st)
{
    float3 dv = e1 - e0;
    float dd = dot(dv, dv);
    float3 proj = (dd > 1e-4) ? (dv / dd) : float3(0.0, 0.0, 0.0);

    uint4 t0 = 0u, t1 = 0u, t2 = 0u, t3 = 0u;
    [loop] for (uint py = 0u; py < 8u; ++py)
    {
        uint lo = 0u, hi = 0u;
        [unroll] for (uint px = 0u; px < 8u; ++px)
        {
            float3 c = (float3)LoadPxRgb8(origin, last, px, py);
            uint b = (uint)clamp(floor(saturate(dot(c - e0, proj)) * 255.0 + 0.5), 0.0, 255.0);
            if (px < 4u) lo |= b << (px * 8u); else hi |= b << ((px - 4u) * 8u);
        }
        if (py == 0u)      { t0.x = lo; t0.y = hi; }
        else if (py == 1u) { t0.z = lo; t0.w = hi; }
        else if (py == 2u) { t1.x = lo; t1.y = hi; }
        else if (py == 3u) { t1.z = lo; t1.w = hi; }
        else if (py == 4u) { t2.x = lo; t2.y = hi; }
        else if (py == 5u) { t2.z = lo; t2.w = hi; }
        else if (py == 6u) { t3.x = lo; t3.y = hi; }
        else               { t3.z = lo; t3.w = hi; }
    }
    pr = QuantGridPinv_8(t0, t1, t2, t3, gw, gh, q, bpr);

    float sw = 0.0, sw2 = 0.0, sp2 = 0.0;
    float3 sp = 0.0, swp = 0.0;
    [loop] for (uint y = 0u; y < 8u; ++y)
    {
        uint gt = (gh == 8u) ? (y << 4u) : GsCoord8(y, gh);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gh - 1u);
        uint r0Base = jt * gw, r1Base = jt1 * gw;
        [loop] for (uint x = 0u; x < 8u; ++x)
        {
            float wf = (float)EvalUpsample1P_Row8(pr, bpr, q, gw, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float3 dp = (float3)LoadPxRgb8(origin, last, x, y) - e0;
            sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dot(dp, dp);
        }
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
    ne0 = e0; ne1 = e1;
    float dt = 64.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (64.0 * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) * (1.0 / 64.0), 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

void ProjectRefit1P_Rgba8(
    uint2 origin, uint2 last, uint gw, uint gh, uint q, uint bpr,
    float4 e0, float4 e1,
    out uint4 pr, out float4 ne0, out float4 ne1, out LsStatsRgba8 st)
{
    float4 dv = e1 - e0;
    float dd = dot(dv, dv);
    float4 proj = (dd > 1e-4) ? (dv / dd) : float4(0.0, 0.0, 0.0, 0.0);

    uint4 t0 = 0u, t1 = 0u, t2 = 0u, t3 = 0u;
    [loop] for (uint py = 0u; py < 8u; ++py)
    {
        uint lo = 0u, hi = 0u;
        [unroll] for (uint px = 0u; px < 8u; ++px)
        {
            float4 c = (float4)LoadPxRgba8(origin, last, px, py);
            uint b = (uint)clamp(floor(saturate(dot(c - e0, proj)) * 255.0 + 0.5), 0.0, 255.0);
            if (px < 4u) lo |= b << (px * 8u); else hi |= b << ((px - 4u) * 8u);
        }
        if (py == 0u)      { t0.x = lo; t0.y = hi; }
        else if (py == 1u) { t0.z = lo; t0.w = hi; }
        else if (py == 2u) { t1.x = lo; t1.y = hi; }
        else if (py == 3u) { t1.z = lo; t1.w = hi; }
        else if (py == 4u) { t2.x = lo; t2.y = hi; }
        else if (py == 5u) { t2.z = lo; t2.w = hi; }
        else if (py == 6u) { t3.x = lo; t3.y = hi; }
        else               { t3.z = lo; t3.w = hi; }
    }
    pr = QuantGridPinv_8(t0, t1, t2, t3, gw, gh, q, bpr);

    float sw = 0.0, sw2 = 0.0;
    float4 sp = 0.0, swp = 0.0, sp2 = 0.0;
    [loop] for (uint y = 0u; y < 8u; ++y)
    {
        uint gt = (gh == 8u) ? (y << 4u) : GsCoord8(y, gh);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gh - 1u);
        uint r0Base = jt * gw, r1Base = jt1 * gw;
        [loop] for (uint x = 0u; x < 8u; ++x)
        {
            float wf = (float)EvalUpsample1P_Row8(pr, bpr, q, gw, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float4 dp = (float4)LoadPxRgba8(origin, last, x, y) - e0;
            sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
        }
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
    ne0 = e0; ne1 = e1;
    float dt = 64.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (64.0 * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) * (1.0 / 64.0), 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

void ProjectRefit1P_Norm8(
    uint2 origin, uint2 last, uint gw, uint gh, uint q, uint bpr,
    float2 e0, float2 e1,
    out uint4 pr, out float2 ne0, out float2 ne1, out LsStatsNorm8 st)
{
    float2 dv = e1 - e0;
    float dd = dot(dv, dv);
    float2 proj = (dd > 1e-4) ? (dv / dd) : float2(0.0, 0.0);

    uint4 t0 = 0u, t1 = 0u, t2 = 0u, t3 = 0u;
    [loop] for (uint py = 0u; py < 8u; ++py)
    {
        uint lo = 0u, hi = 0u;
        [unroll] for (uint px = 0u; px < 8u; ++px)
        {
            float2 c = (float2)LoadPxNorm8(origin, last, px, py);
            uint b = (uint)clamp(floor(saturate(dot(c - e0, proj)) * 255.0 + 0.5), 0.0, 255.0);
            if (px < 4u) lo |= b << (px * 8u); else hi |= b << ((px - 4u) * 8u);
        }
        if (py == 0u)      { t0.x = lo; t0.y = hi; }
        else if (py == 1u) { t0.z = lo; t0.w = hi; }
        else if (py == 2u) { t1.x = lo; t1.y = hi; }
        else if (py == 3u) { t1.z = lo; t1.w = hi; }
        else if (py == 4u) { t2.x = lo; t2.y = hi; }
        else if (py == 5u) { t2.z = lo; t2.w = hi; }
        else if (py == 6u) { t3.x = lo; t3.y = hi; }
        else               { t3.z = lo; t3.w = hi; }
    }
    pr = QuantGridPinv_8(t0, t1, t2, t3, gw, gh, q, bpr);

    float sw = 0.0, sw2 = 0.0;
    float2 sp = 0.0, swp = 0.0, sp2 = 0.0;
    [loop] for (uint y = 0u; y < 8u; ++y)
    {
        uint gt = (gh == 8u) ? (y << 4u) : GsCoord8(y, gh);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gh - 1u);
        uint r0Base = jt * gw, r1Base = jt1 * gw;
        [loop] for (uint x = 0u; x < 8u; ++x)
        {
            float wf = (float)EvalUpsample1P_Row8(pr, bpr, q, gw, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float2 dp = (float2)LoadPxNorm8(origin, last, x, y) - e0;
            sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
        }
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
    ne0 = e0; ne1 = e1;
    float dt = 64.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float2 d = (64.0 * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) * (1.0 / 64.0), 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

#endif // ASTC_GPU_EIGHT_TILE_HLSL

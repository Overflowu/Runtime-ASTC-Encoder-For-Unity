#ifndef ASTC_GPU_TEN_TILE_HLSL
#define ASTC_GPU_TEN_TILE_HLSL

#define BLOCK_X 10
#define BLOCK_Y 10
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK
#include "AstcGpuBise.hlsl"

// Zero-LDS L1-cached 10x10 LDR helpers + GLES3-safe bit packing (idx = 0, no bool across loops).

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

#define ENQUEUE_TEN_TILE(Q, TILE) \
    { \
        uint _qSlot; \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, (TILE).x | ((TILE).y << 16u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }

uint _AstcSrcWidth, _AstcSrcHeight, _AstcMipLevel;
uint _AstcBlockCountX, _AstcBlockCountY, _AstcMode, _AstcIsSRGB, _AstcUseAlphaWeight, _AstcQuality, _AstcPassParam;

#if defined(ASTC10_SRGB)
float3 ToSrgbFloat255_10(float3 input)
{
    float3 x  = saturate(input);
    float3 h  = sqrt(x);
    float3 q  = sqrt(h);
    float3 hi = -0.06559687 + q * (0.20330157 + h * -0.31662347) + h * 1.10464239 + x * 0.07431787;
    float3 s  = (x <= 0.0031308) ? (x * 12.92) : hi;
    return saturate(s) * 255.0;
}

float3 ToSrgbBytesTile10(float3 input)
{
    return floor(ToSrgbFloat255_10(input) + 0.5);
}
#endif

uint3 LoadPxRgb10(uint2 origin, uint2 last, uint x, uint y)
{
    float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rgb);
#if defined(ASTC10_SRGB)
    return (uint3)ToSrgbBytesTile10(raw);
#else
    return (uint3)floor(raw * 255.0 + 0.5);
#endif
}

uint4 LoadPxRgba10(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC10_SRGB)
    uint3 rgb = (uint3)ToSrgbBytesTile10(raw.rgb);
#else
    uint3 rgb = (uint3)floor(raw.rgb * 255.0 + 0.5);
#endif
    uint a = (uint)floor(raw.a * 255.0 + 0.5);
    return uint4(rgb, a);
}

uint2 LoadPxNorm10(uint2 origin, uint2 last, uint x, uint y)
{
    float2 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rg);
    uint2 rg = (uint2)floor(raw * 255.0 + 0.5);
    return uint2(rg.y, rg.x); // .x = L (G), .y = A (R)
}

float4 LoadPxRgbaF10(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC10_SRGB)
    float3 rgb = ToSrgbBytesTile10(raw.rgb);
#else
    float3 rgb = floor(raw.rgb * 255.0 + 0.5);
#endif
    return float4(rgb, floor(raw.a * 255.0 + 0.5));
}

float3 LoadPxRgbF10(uint2 origin, uint2 last, uint x, uint y)
{
    return (float3)LoadPxRgb10(origin, last, x, y);
}

#if defined(ASTC10_SRGB)
float3 FastSrgb01_Tile10(float3 lin)
{
    float3 x = saturate(lin);
    float3 s = sqrt(x);
    return saturate(1.1389779 * s - 0.13923605 * x);
}

float3 ApproxSrgbToExactBytes_Tile10(float3 s01)
{
    float3 u = saturate((sqrt(max(1.29727065 - 0.55694420 * saturate(s01), 0.0)) - 1.1389779) * (-3.5910239));
    return ToSrgbBytesTile10(u * u);
}
#endif

float3 LoadPxRgbProj10(uint2 origin, uint2 last, uint x, uint y)
{
    float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rgb);
#if defined(ASTC10_SRGB)
    return FastSrgb01_Tile10(raw) * 255.0;
#else
    return floor(raw * 255.0 + 0.5);
#endif
}

float4 LoadPxRgbaProj10(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC10_SRGB)
    float3 rgb = FastSrgb01_Tile10(raw.rgb) * 255.0;
#else
    float3 rgb = floor(raw.rgb * 255.0 + 0.5);
#endif
    return float4(rgb, floor(raw.a * 255.0 + 0.5));
}

float PickF3_10(float3 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : v.z); }
float PickF4_10(float4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
uint PickU4_10(uint4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
void SetF3_10(inout float3 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else v.z = val; }
void SetF4_10(inout float4 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else if (i == 2u) v.z = val; else v.w = val; }

struct LsStatsRgb10  { float sp2; float3 sp; float3 swp; float sw; float sw2; };
struct LsStatsRgba10 { float4 sp2; float4 sp; float4 swp; float sw; float sw2; };
struct LsStatsNorm10 { float2 sp2; float2 sp; float2 swp; float sw; float sw2; };

uint EvalLsSseRgb10(LsStatsRgb10 st, float nTot, float3 e0, uint3 u0, uint3 u1, uint fl)
{
    uint3 a0 = (fl != 0u) ? u1 : u0;
    uint3 a1 = (fl != 0u) ? u0 : u1;
    float3 da = (float3)a0 - e0;
    float3 dd = (float3)a1 - (float3)a0;
    float sseF = st.sp2 - 2.0 * (dot(da, st.sp) + dot(dd, st.swp))
               + nTot * dot(da, da) + 2.0 * dot(da, dd) * st.sw + dot(dd, dd) * st.sw2;
    return (uint)max(0.0, floor(sseF + 0.5));
}

uint EvalLsSseRgba10_W(LsStatsRgba10 st, float nTot, float4 e0, uint4 u0, uint4 u1, uint fl, float alphaW)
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

uint EvalLsSseRgba10(LsStatsRgba10 st, float nTot, float4 e0, uint4 u0, uint4 u1, uint fl)
{
    return EvalLsSseRgba10_W(st, nTot, e0, u0, u1, fl, 2.8);
}

uint EvalLsSseNorm10(LsStatsNorm10 st, float nTot, float2 e0, uint2 u0, uint2 u1)
{
    float2 da = (float2)u0 - e0;
    float2 dd = (float2)u1 - (float2)u0;
    float2 ch = st.sp2 - 2.0 * (da * st.sp + dd * st.swp)
              + nTot * da * da + 2.0 * da * dd * st.sw + dd * dd * st.sw2;
    return (uint)max(0.0, floor(ch.x + ch.y + 0.5));
}

uint EvalLsSseDpRgb10(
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

uint EvalLsSseDpRgba10_W(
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

uint EvalLsSseDpNorm10(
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

uint ReadBits4_10(uint4 buf, uint bitPos, uint numBits)
{
    uint wIdx = bitPos >> 5u;
    uint bitOff = bitPos & 31u;
    uint mask = (numBits >= 32u) ? 0xFFFFFFFFu : ((1u << numBits) - 1u);
    uint lo = (wIdx == 0u) ? buf.x : ((wIdx == 1u) ? buf.y : ((wIdx == 2u) ? buf.z : buf.w));
    uint hi = (wIdx == 0u) ? buf.y : ((wIdx == 1u) ? buf.z : ((wIdx == 2u) ? buf.w : 0u));
    uint val = lo >> bitOff;
    if (bitOff + numBits > 32u) val |= hi << (32u - bitOff);
    return val & mask;
}

void WriteBits4_10(inout uint4 buf, uint bitPos, uint numBits, uint val)
{
    if (numBits == 0u) return;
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

uint4 MaskBits4_10(uint4 r, uint totalBits)
{
    if (totalBits < 32u)       { r.x &= (1u << totalBits) - 1u; r.y = 0u; r.z = 0u; r.w = 0u; }
    else if (totalBits == 32u) { r.y = 0u; r.z = 0u; r.w = 0u; }
    else if (totalBits < 64u)  { r.y &= (1u << (totalBits - 32u)) - 1u; r.z = 0u; r.w = 0u; }
    else if (totalBits == 64u) { r.z = 0u; r.w = 0u; }
    else if (totalBits < 96u)  { r.z &= (1u << (totalBits - 64u)) - 1u; r.w = 0u; }
    else if (totalBits == 96u) { r.w = 0u; }
    else if (totalBits < 128u) { r.w &= (1u << (totalBits - 96u)) - 1u; }
    return r;
}

uint4 InvertBits4_10(uint4 v, uint totalBits)
{
    return MaskBits4_10(~v, totalBits);
}

uint4 PackW_Pow2_10(uint4 pr, uint totalBits, uint flip)
{
    return (flip != 0u) ? InvertBits4_10(pr, totalBits) : MaskBits4_10(pr, totalBits);
}

uint MapQ6RankToCode10(uint rk)
{
    return (rk == 0u) ? 0u : ((rk == 1u) ? 2u : ((rk == 2u) ? 4u : ((rk == 3u) ? 5u : ((rk == 4u) ? 3u : 1u))));
}

uint4 PackW_Trits_10(uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    uint maxK = (isQ6 != 0u) ? 5u : 2u;
    uint b = (isQ6 != 0u) ? 1u : 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint k0 = ReadBits4_10(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_10(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_10(pr, (i + 2u) * bpr, bpr) : 0u;
        uint k3 = (i + 3u < total) ? ReadBits4_10(pr, (i + 3u) * bpr, bpr) : 0u;
        uint k4 = (i + 4u < total) ? ReadBits4_10(pr, (i + 4u) * bpr, bpr) : 0u;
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
            k0 = MapQ6RankToCode10(k0);
            if (i + 1u < total) k1 = MapQ6RankToCode10(k1);
            if (i + 2u < total) k2 = MapQ6RankToCode10(k2);
            if (i + 3u < total) k3 = MapQ6RankToCode10(k3);
            if (i + 4u < total) k4 = MapQ6RankToCode10(k4);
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
            if (b != 0u) { WriteBits4_10(outW, bitPos, 1u, kj & 1u); bitPos += 1u; }
            WriteBits4_10(outW, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
    return outW;
}

uint4 PackW_Quints_10(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint k0 = ReadBits4_10(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_10(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_10(pr, (i + 2u) * bpr, bpr) : 0u;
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
            WriteBits4_10(outW, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
    return outW;
}

// ---------- Endpoint quantizers and BISE endpoint packers ----------

uint PickEpByte10(uint4 ep0, uint2 ep1, uint idx)
{
    uint w = (idx < 4u) ? ep0.x : ((idx < 8u) ? ep0.y : ((idx < 12u) ? ep0.z : ((idx < 16u) ? ep0.w : ((idx < 20u) ? ep1.x : ep1.y))));
    return (w >> ((idx & 3u) * 8u)) & 255u;
}

void StoreEpByte10(inout uint4 ep0, inout uint2 ep1, uint idx, uint val)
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

void WriteEpBits128_10(inout uint4 dst, uint bitPos, uint numBits, uint val)
{
    WriteBits4_10(dst, bitPos, numBits, val);
}

void PackEpPow2_10(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (b == 8u) ? 255u : ((1u << b) - 1u);
    [loop] for (uint i = 0u; i < epCnt; ++i)
    {
        WriteEpBits128_10(hdr, bitPos, b, PickEpByte10(ep0, ep1, i) & lowMask);
        bitPos += b;
    }
}

void PackEpTrit_10(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 5u)
    {
        uint s0 = PickEpByte10(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte10(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte10(ep0, ep1, i + 2u) : 0u;
        uint s3 = (i + 3u < epCnt) ? PickEpByte10(ep0, ep1, i + 3u) : 0u;
        uint s4 = (i + 4u < epCnt) ? PickEpByte10(ep0, ep1, i + 4u) : 0u;
        uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, s4 >> b);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : ((j == 2u) ? s2 : ((j == 3u) ? s3 : s4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            WriteEpBits128_10(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteEpBits128_10(hdr, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
}

void PackEpQuint_10(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 3u)
    {
        uint s0 = PickEpByte10(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte10(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte10(ep0, ep1, i + 2u) : 0u;
        uint Q = AstcPack3Quints(s0 >> b, s1 >> b, s2 >> b);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : s2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            WriteEpBits128_10(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteEpBits128_10(hdr, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
}

uint QuantPow2Byte10(float c, uint b, out uint uq)
{
    uint maxK = (1u << b) - 1u;
    uint k = (uint)clamp(floor(c * ((float)maxK / 255.0) + 0.5), 0.0, (float)maxK);
    if (b == 8u)      uq = k;
    else if (b == 7u) uq = (k << 1u) | (k >> 6u);
    else if (b == 6u) uq = (k << 2u) | (k >> 4u);
    else if (b == 5u) uq = (k << 3u) | (k >> 2u);
    else if (b == 4u) uq = (k << 4u) | k;
    else              uq = (k << 5u) | (k << 2u) | (k >> 1u);
    return k;
}

uint QuantCodeFast4_10(uint inp, uint R, uint b, uint isTrit, out uint uq)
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
        C = (b == 2u) ? 93u : ((b == 3u) ? 44u : ((b == 4u) ? 22u : ((b == 5u) ? 11u : 5u)));
        B = (b == 2u) ? ((m << 8u) | (m << 4u) | (m << 2u) | (m << 1u))
          : (b == 3u) ? ((m << 7u) | (m << 2u) | m)
          : (b == 4u) ? ((m << 6u) | m)
          : (b == 5u) ? ((m << 5u) | (m >> 2u))
                      : ((m << 4u) | (m >> 4u));
    }
    else
    {
        if (b == 1u)
        {
            C = 113u;
            B = 0u;
        }
        else
        {
            C = (b == 2u) ? 54u : ((b == 3u) ? 26u : ((b == 4u) ? 13u : 6u));
            B = (b == 2u) ? ((m << 8u) | (m << 3u) | (m << 2u))
              : (b == 3u) ? ((m << 7u) | (m << 1u) | (m >> 1u))
              : (b == 4u) ? ((m << 6u) | (m >> 1u))
                          : ((m << 5u) | (m >> 3u));
        }
    }
    uint T = (d * C + B) ^ A;
    uq = (A & 0x80u) | (T >> 2u);
    return v;
}

uint QuantCodeAny_10(uint inp, uint q, out uint uq)
{
    uint res = 0u;
    uq = 0u;
    if (q == ASTC_QUANT_256)
    {
        uq = inp;
        res = inp;
    }
    else if (q == ASTC_QUANT_128)
    {
        uint k = min((inp * 127u * 257u + 32768u) >> 16u, 127u);
        uq = (k << 1u) | (k >> 6u);
        res = k;
    }
    else if (q == ASTC_QUANT_64)
    {
        uint k = min((inp * 63u * 257u + 32768u) >> 16u, 63u);
        uq = (k << 2u) | (k >> 4u);
        res = k;
    }
    else if (q == ASTC_QUANT_32)
    {
        uint k = min((inp * 31u * 257u + 32768u) >> 16u, 31u);
        uq = (k << 3u) | (k >> 2u);
        res = k;
    }
    else if (q == ASTC_QUANT_16)
    {
        uint k = min((inp * 15u * 257u + 32768u) >> 16u, 15u);
        uq = (k << 4u) | k;
        res = k;
    }
    else if (q == ASTC_QUANT_8)
    {
        uint k = min((inp * 7u * 257u + 32768u) >> 16u, 7u);
        uq = (k << 5u) | (k << 2u) | (k >> 1u);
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
    else if (q == ASTC_QUANT_10)
    {
        uint k = min((inp * 9u * 257u + 32768u) >> 16u, 9u);
        uint val = (k < 5u) ? k : (9u - k);
        uint oddBit = (k < 5u) ? 0u : 1u;
        res = (val << 1u) | oddBit;
        uint A = (oddBit != 0u) ? 0x1FFu : 0u;
        uint T = (val * 113u) ^ A;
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
    else if (q == ASTC_QUANT_24)  { res = QuantCodeFast4_10(inp, 24u, 3u, 1u, uq); }
    else if (q == ASTC_QUANT_40)  { res = QuantCodeFast4_10(inp, 40u, 3u, 0u, uq); }
    else if (q == ASTC_QUANT_48)  { res = QuantCodeFast4_10(inp, 48u, 4u, 1u, uq); }
    else if (q == ASTC_QUANT_80)  { res = QuantCodeFast4_10(inp, 80u, 4u, 0u, uq); }
    else if (q == ASTC_QUANT_96)  { res = QuantCodeFast4_10(inp, 96u, 5u, 1u, uq); }
    else if (q == ASTC_QUANT_160) { res = QuantCodeFast4_10(inp, 160u, 5u, 0u, uq); }
    else                          { res = QuantCodeFast4_10(inp, 192u, 6u, 1u, uq); }
    return res;
}

void QuantRgbPow2_10(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 c0, c1;
    c0.r = QuantPow2Byte10(e0.r, b, u0.r); c0.g = QuantPow2Byte10(e0.g, b, u0.g); c0.b = QuantPow2Byte10(e0.b, b, u0.b);
    c1.r = QuantPow2Byte10(e1.r, b, u1.r); c1.g = QuantPow2Byte10(e1.g, b, u1.g); c1.b = QuantPow2Byte10(e1.b, b, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaPow2_10(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 c0, c1;
    c0.r = QuantPow2Byte10(e0.r, b, u0.r); c0.g = QuantPow2Byte10(e0.g, b, u0.g);
    c0.b = QuantPow2Byte10(e0.b, b, u0.b); c0.a = QuantPow2Byte10(e0.a, b, u0.a);
    c1.r = QuantPow2Byte10(e1.r, b, u1.r); c1.g = QuantPow2Byte10(e1.g, b, u1.g);
    c1.b = QuantPow2Byte10(e1.b, b, u1.b); c1.a = QuantPow2Byte10(e1.a, b, u1.a);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte10(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte10(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantRgbLut_10(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeAny_10(b0.r, q, u0.r); c0.g = QuantCodeAny_10(b0.g, q, u0.g); c0.b = QuantCodeAny_10(b0.b, q, u0.b);
    c1.r = QuantCodeAny_10(b1.r, q, u1.r); c1.g = QuantCodeAny_10(b1.g, q, u1.g); c1.b = QuantCodeAny_10(b1.b, q, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaLut_10(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint4 c0, c1;
    c0.r = QuantCodeAny_10(b0.r, q, u0.r); c0.g = QuantCodeAny_10(b0.g, q, u0.g);
    c0.b = QuantCodeAny_10(b0.b, q, u0.b); c0.a = QuantCodeAny_10(b0.a, q, u0.a);
    c1.r = QuantCodeAny_10(b1.r, q, u1.r); c1.g = QuantCodeAny_10(b1.g, q, u1.g);
    c1.b = QuantCodeAny_10(b1.b, q, u1.b); c1.a = QuantCodeAny_10(b1.a, q, u1.a);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte10(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte10(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantRgbLut_10_NoSwap(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeAny_10(b0.r, q, u0.r); c0.g = QuantCodeAny_10(b0.g, q, u0.g); c0.b = QuantCodeAny_10(b0.b, q, u0.b);
    c1.r = QuantCodeAny_10(b1.r, q, u1.r); c1.g = QuantCodeAny_10(b1.g, q, u1.g); c1.b = QuantCodeAny_10(b1.b, q, u1.b);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaLut_10_NoSwap(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint4 c0, c1;
    c0.r = QuantCodeAny_10(b0.r, q, u0.r); c0.g = QuantCodeAny_10(b0.g, q, u0.g);
    c0.b = QuantCodeAny_10(b0.b, q, u0.b); c0.a = QuantCodeAny_10(b0.a, q, u0.a);
    c1.r = QuantCodeAny_10(b1.r, q, u1.r); c1.g = QuantCodeAny_10(b1.g, q, u1.g);
    c1.b = QuantCodeAny_10(b1.b, q, u1.b); c1.a = QuantCodeAny_10(b1.a, q, u1.a);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte10(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte10(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantCem10Lut_10(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint3 b1 = (uint3)clamp(floor(e1.rgb + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeAny_10(b1.r, q, u1.r);
    uint cg = QuantCodeAny_10(b1.g, q, u1.g);
    uint cb = QuantCodeAny_10(b1.b, q, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeAny_10((uint)floor(sf + 0.5), q, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantCodeAny_10((uint)clamp(floor(e0.a + 0.5), 0.0, 255.0), q, u0.a);
    uint ca1 = QuantCodeAny_10((uint)clamp(floor(e1.a + 0.5), 0.0, 255.0), q, u1.a);
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte10(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem6Pow2_10(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint cr = QuantPow2Byte10(e1.r, b, u1.r);
    uint cg = QuantPow2Byte10(e1.g, b, u1.g);
    uint cb = QuantPow2Byte10(e1.b, b, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte10(sf, b, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
}

void QuantCem6Lut_10_NoSwap(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeAny_10(b1.r, q, u1.r);
    uint cg = QuantCodeAny_10(b1.g, q, u1.g);
    uint cb = QuantCodeAny_10(b1.b, q, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeAny_10((uint)floor(sf + 0.5), q, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
}

void QuantNormPow2_10(float2 e0, float2 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint2 u0, out uint2 u1)
{
    uint2 c0, c1;
    c0.x = QuantPow2Byte10(e0.x, b, u0.x); c0.y = QuantPow2Byte10(e0.y, b, u0.y);
    c1.x = QuantPow2Byte10(e1.x, b, u1.x); c1.y = QuantPow2Byte10(e1.y, b, u1.y);
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.x); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.x);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.y); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.y);
}

void QuantConstAlphaLut_10(float3 e0, float3 e1, uint minA, uint isZeroA, uint q, out uint4 ep0, out uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeAny_10(b0.r, q, u0.r); c0.g = QuantCodeAny_10(b0.g, q, u0.g); c0.b = QuantCodeAny_10(b0.b, q, u0.b);
    c1.r = QuantCodeAny_10(b1.r, q, u1.r); c1.g = QuantCodeAny_10(b1.g, q, u1.g); c1.b = QuantCodeAny_10(b1.b, q, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, 0u, c0.r); StoreEpByte10(ep0, ep1, 1u, c1.r);
    StoreEpByte10(ep0, ep1, 2u, c0.g); StoreEpByte10(ep0, ep1, 3u, c1.g);
    StoreEpByte10(ep0, ep1, 4u, c0.b); StoreEpByte10(ep0, ep1, 5u, c1.b);
    if (isZeroA != 0u)
    {
        uint uqA = 0u;
        uint cqA = QuantCodeAny_10(minA, q, uqA);
        StoreEpByte10(ep0, ep1, 6u, cqA); StoreEpByte10(ep0, ep1, 7u, cqA);
    }
}

// Branch-free straight-line Fast4 quantizers (Q24/Q40/Q48/Q80/Q96/Q160/Q192, ZERO loops, ZERO q-switch)
void QuantRgbFast4_10(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeFast4_10(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_10(b0.g, R, b, isTrit, u0.g); c0.b = QuantCodeFast4_10(b0.b, R, b, isTrit, u0.b);
    c1.r = QuantCodeFast4_10(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_10(b1.g, R, b, isTrit, u1.g); c1.b = QuantCodeFast4_10(b1.b, R, b, isTrit, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbFast4_10_NoSwap(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeFast4_10(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_10(b0.g, R, b, isTrit, u0.g); c0.b = QuantCodeFast4_10(b0.b, R, b, isTrit, u0.b);
    c1.r = QuantCodeFast4_10(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_10(b1.g, R, b, isTrit, u1.g); c1.b = QuantCodeFast4_10(b1.b, R, b, isTrit, u1.b);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaFast4_10(float4 e0, float4 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint4 c0, c1;
    c0.r = QuantCodeFast4_10(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_10(b0.g, R, b, isTrit, u0.g);
    c0.b = QuantCodeFast4_10(b0.b, R, b, isTrit, u0.b); c0.a = QuantCodeFast4_10(b0.a, R, b, isTrit, u0.a);
    c1.r = QuantCodeFast4_10(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_10(b1.g, R, b, isTrit, u1.g);
    c1.b = QuantCodeFast4_10(b1.b, R, b, isTrit, u1.b); c1.a = QuantCodeFast4_10(b1.a, R, b, isTrit, u1.a);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte10(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte10(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantCem10Fast4_10(float4 e0, float4 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint3 b1 = (uint3)clamp(floor(e1.rgb + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeFast4_10(b1.r, R, b, isTrit, u1.r);
    uint cg = QuantCodeFast4_10(b1.g, R, b, isTrit, u1.g);
    uint cb = QuantCodeFast4_10(b1.b, R, b, isTrit, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeFast4_10((uint)floor(sf + 0.5), R, b, isTrit, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantCodeFast4_10((uint)clamp(floor(e0.a + 0.5), 0.0, 255.0), R, b, isTrit, u0.a);
    uint ca1 = QuantCodeFast4_10((uint)clamp(floor(e1.a + 0.5), 0.0, 255.0), R, b, isTrit, u1.a);
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte10(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem10Fast4_10_NoSwap(float4 e0, float4 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint3 b1 = (uint3)clamp(floor(e1.rgb + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeFast4_10(b1.r, R, b, isTrit, u1.r);
    uint cg = QuantCodeFast4_10(b1.g, R, b, isTrit, u1.g);
    uint cb = QuantCodeFast4_10(b1.b, R, b, isTrit, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeFast4_10((uint)floor(sf + 0.5), R, b, isTrit, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantCodeFast4_10((uint)clamp(floor(e0.a + 0.5), 0.0, 255.0), R, b, isTrit, u0.a);
    uint ca1 = QuantCodeFast4_10((uint)clamp(floor(e1.a + 0.5), 0.0, 255.0), R, b, isTrit, u1.a);
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte10(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem6Fast4_10_NoSwap(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeFast4_10(b1.r, R, b, isTrit, u1.r);
    uint cg = QuantCodeFast4_10(b1.g, R, b, isTrit, u1.g);
    uint cb = QuantCodeFast4_10(b1.b, R, b, isTrit, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeFast4_10((uint)floor(sf + 0.5), R, b, isTrit, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
}

void QuantConstAlphaFast4_10(float3 e0, float3 e1, uint minA, uint isZeroA, uint R, uint b, uint isTrit, out uint4 ep0, out uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeFast4_10(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_10(b0.g, R, b, isTrit, u0.g); c0.b = QuantCodeFast4_10(b0.b, R, b, isTrit, u0.b);
    c1.r = QuantCodeFast4_10(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_10(b1.g, R, b, isTrit, u1.g); c1.b = QuantCodeFast4_10(b1.b, R, b, isTrit, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte10(ep0, ep1, 0u, c0.r); StoreEpByte10(ep0, ep1, 1u, c1.r);
    StoreEpByte10(ep0, ep1, 2u, c0.g); StoreEpByte10(ep0, ep1, 3u, c1.g);
    StoreEpByte10(ep0, ep1, 4u, c0.b); StoreEpByte10(ep0, ep1, 5u, c1.b);
    if (isZeroA != 0u)
    {
        uint uqA = 0u;
        uint cqA = QuantCodeFast4_10(minA, R, b, isTrit, uqA);
        StoreEpByte10(ep0, ep1, 6u, cqA); StoreEpByte10(ep0, ep1, 7u, cqA);
    }
}

void QuantCem6Fast4_10(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    QuantCem6Fast4_10_NoSwap(e0, e1, R, b, isTrit, baseIdx, ep0, ep1, u0, u1);
}

void QuantCem10Pow2_10(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    u1 = 0u; u0 = 0u;
    uint cr = QuantPow2Byte10(e1.r, b, u1.r);
    uint cg = QuantPow2Byte10(e1.g, b, u1.g);
    uint cb = QuantPow2Byte10(e1.b, b, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte10(sf, b, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantPow2Byte10(e0.a, b, u0.a);
    uint ca1 = QuantPow2Byte10(e1.a, b, u1.a);
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte10(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem10Pow2_10_NoSwap(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    u1 = 0u; u0 = 0u;
    uint cr = QuantPow2Byte10(e1.r, b, u1.r);
    uint cg = QuantPow2Byte10(e1.g, b, u1.g);
    uint cb = QuantPow2Byte10(e1.b, b, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte10(sf, b, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantPow2Byte10(e0.a, b, u0.a);
    uint ca1 = QuantPow2Byte10(e1.a, b, u1.a);
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte10(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem6Pow2_10_NoSwap(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    u1 = 0u; u0 = 0u;
    uint cr = QuantPow2Byte10(e1.r, b, u1.r);
    uint cg = QuantPow2Byte10(e1.g, b, u1.g);
    uint cb = QuantPow2Byte10(e1.b, b, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte10(sf, b, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte10(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte10(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte10(ep0, ep1, baseIdx + 3u, cs);
}

void QuantRgbPow2_10_NoSwap(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 c0, c1;
    c0.r = QuantPow2Byte10(e0.r, b, u0.r); c0.g = QuantPow2Byte10(e0.g, b, u0.g); c0.b = QuantPow2Byte10(e0.b, b, u0.b);
    c1.r = QuantPow2Byte10(e1.r, b, u1.r); c1.g = QuantPow2Byte10(e1.g, b, u1.g); c1.b = QuantPow2Byte10(e1.b, b, u1.b);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaPow2_10_NoSwap(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint4 c0, c1;
    c0.r = QuantPow2Byte10(e0.r, b, u0.r); c0.g = QuantPow2Byte10(e0.g, b, u0.g);
    c0.b = QuantPow2Byte10(e0.b, b, u0.b); c0.a = QuantPow2Byte10(e0.a, b, u0.a);
    c1.r = QuantPow2Byte10(e1.r, b, u1.r); c1.g = QuantPow2Byte10(e1.g, b, u1.g);
    c1.b = QuantPow2Byte10(e1.b, b, u1.b); c1.a = QuantPow2Byte10(e1.a, b, u1.a);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte10(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte10(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte10(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte10(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte10(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte10(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte10(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte10(ep0, ep1, baseIdx + 7u, c1.a);
}

// ---------- Block finalizers (pack & reverse weights BEFORE PackEp*_10 so flip is never live across [loop]!) ----------

uint4 Finalize1P_Pow2_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_10(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_Pow2Ep_TritW_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_10(pr, bpr, total, isQ6, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_Pow2Ep_QuintW_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Quints_10(pr, bpr, total, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_Pow2W_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_10(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_Pow2W_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_10(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_QuintW_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Quints_10(pr, bpr, total, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_TritW_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_10(pr, bpr, total, isQ6, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_TritW_10(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_10(pr, bpr, total, isQ6, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Pow2_10(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_DP_TritEp_10(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_DP_QuintEp_10(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize2P_Pow2_10(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpPow2_10(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_TritEp_10(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpTrit_10(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_QuintEp_10(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpQuint_10(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

// Unified single-instance finalizers (prevents DXC from inlining duplicate PackW/PackEp loops!)
// epKind: 0 = Pow2, 1 = Trit, 2 = Quint
// wKind:  0 = Pow2 (wTotal = totalBits), 1 = Trit (wTotal = weightCount), 2 = Quint (wTotal = weightCount)
uint4 Finalize1P_Unified_10(
    uint bm, uint cem, uint epKind, uint epB, uint epCnt, uint4 ep0, uint2 ep1,
    uint wKind, uint4 pr, uint wBpr, uint wTotal, uint isQ6, uint flip)
{
    uint4 wPacked;
    if (wKind == 0u)      wPacked = PackW_Pow2_10(pr, wTotal, flip);
    else if (wKind == 1u) wPacked = PackW_Trits_10(pr, wBpr, wTotal, isQ6, flip);
    else                  wPacked = PackW_Quints_10(pr, wBpr, wTotal, flip);
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4((bm & 0x7FFu) | ((cem & 0xFu) << 13u), 0u, 0u, 0u);
    if (epKind == 0u)      PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epKind == 1u) PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else                   PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

// Fast-only unified 1P finalizer (Pow2 & Trit weights only — omits unused PackW_Quints_10!)
uint4 Finalize1P_Fast_10(
    uint bm, uint cem, uint epKind, uint epB, uint epCnt, uint4 ep0, uint2 ep1,
    uint wKind, uint4 pr, uint wBpr, uint wTotal, uint flip)
{
    uint4 wPacked;
    if (wKind == 0u) wPacked = PackW_Pow2_10(pr, wTotal, flip);
    else             wPacked = PackW_Trits_10(pr, wBpr, wTotal, 0u, flip);
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4((bm & 0x7FFu) | ((cem & 0xFu) << 13u), 0u, 0u, 0u);
    if (epKind == 0u)      PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epKind == 1u) PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else                   PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Unified_10(
    uint bm, uint cem, uint ccs, uint epKind, uint epB, uint epCnt, uint4 ep0, uint2 ep1,
    uint wKind, uint4 pr, uint wBpr, uint wTotal, uint wBits, uint flip)
{
    uint4 wPacked;
    if (wKind == 0u) wPacked = PackW_Pow2_10(pr, wBits, flip);
    else             wPacked = PackW_Trits_10(pr, wBpr, wTotal, 0u, flip);
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4((bm & 0x7FFu) | ((cem & 0xFu) << 13u), 0u, 0u, 0u);
    if (epKind == 0u)      PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epKind == 1u) PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else                   PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize2P_Unified_10(
    uint bm, uint seed, uint cem, uint epKind, uint epB, uint epCnt, uint4 ep0, uint2 ep1,
    uint4 pr, uint wBits)
{
    uint4 wRev = AstcReverse128(MaskBits4_10(pr, wBits));
    uint4 hdr = uint4((bm & 0x7FFu) | (1u << 11u) | ((seed & 1023u) << 13u) | ((cem & 0xFu) << 25u), 0u, 0u, 0u);
    if (epKind == 0u)      PackEpPow2_10(hdr, 29u, epB, epCnt, ep0, ep1);
    else if (epKind == 1u) PackEpTrit_10(hdr, 29u, epB, epCnt, ep0, ep1);
    else                   PackEpQuint_10(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

// Normal-float (bit 30 = 0x40000000u => IEEE-754 float in [2.0, 4.0)) descriptor packers & finalizers!
// Prevents Adreno 750 GLES3 FTZ from flushing small uint PHIs (1.4e-45) to 0.0 inside vec4 csel!
uint Pack1PDesc10(uint bm, uint cem, uint epK, uint epB, uint wK, uint fl)
{
    return 0x40000000u | (bm & 0x7FFu) | ((cem & 0xFu) << 11u) | ((epK & 3u) << 15u)
         | ((epB & 0xFu) << 17u) | ((wK & 1u) << 21u) | ((fl & 1u) << 22u);
}

uint4 Finalize1P_Pow2W_Desc10(uint desc, uint4 ep0, uint2 ep1, uint4 pr, uint wTotalTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, fl = (desc >> 22u) & 1u;
    uint epCnt = (cem == 12u) ? 8u : ((cem == 6u) ? 4u : 6u);
    uint4 wRev = AstcReverse128(PackW_Pow2_10(pr, wTotalTag & 127u, fl));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Pow2W_Desc10(uint desc, uint ccs, uint4 ep0, uint2 ep1, uint4 pr, uint wTotalTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, fl = (desc >> 22u) & 1u;
    uint epCnt = (cem == 12u) ? 8u : 6u;
    uint wBits = wTotalTag & 127u;
    uint4 wRev = AstcReverse128(PackW_Pow2_10(pr, wBits, fl));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_FastDesc_10(uint desc, uint4 ep0, uint2 ep1, uint4 pr, uint wBprAndTotTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, wK = (desc >> 21u) & 1u, fl = (desc >> 22u) & 1u;
    uint wTot = wBprAndTotTag & 127u, wBpr = (wBprAndTotTag >> 7u) & 7u;
    uint epCnt = (cem == 12u) ? 8u : ((cem == 6u) ? 4u : 6u);
    uint4 wPacked = (wK == 0u) ? PackW_Pow2_10(pr, wTot, fl) : PackW_Trits_10(pr, wBpr, wTot, 0u, fl);
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Desc10(uint desc, uint ccs, uint4 ep0, uint2 ep1, uint4 pr, uint wParamTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, wK = (desc >> 21u) & 1u, fl = (desc >> 22u) & 1u;
    uint wBits = wParamTag & 127u, wTot = (wParamTag >> 7u) & 127u, wBpr = (wParamTag >> 14u) & 7u;
    uint epCnt = (cem == 12u) ? 8u : 6u;
    uint4 wPacked = (wK == 0u) ? PackW_Pow2_10(pr, wBits, fl) : PackW_Trits_10(pr, wBpr, wTot, 0u, fl);
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_10(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_10(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs & 3u);
    return hdr | wRev;
}

uint4 Finalize2P_Pow2OrTrit_10(uint bm, uint seed, uint cem, uint epK, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits)
{
    uint4 wRev = AstcReverse128(MaskBits4_10(pr, wBits));
    uint4 hdr = uint4((bm & 0x7FFu) | (1u << 11u) | ((seed & 1023u) << 13u) | ((cem & 0xFu) << 25u), 0u, 0u, 0u);
    if (epK == 0u) PackEpPow2_10(hdr, 29u, epB, epCnt, ep0, ep1);
    else           PackEpTrit_10(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

// ---------- 100-bit binary mask helpers (3 rows x 10 bits in .x/.y/.z, row 9 in .w) ----------

void SetRow10Mask(inout uint4 w100, uint y, uint rb10)
{
    if (y < 3u)      w100.x |= rb10 << (y * 10u);
    else if (y < 6u) w100.y |= rb10 << ((y - 3u) * 10u);
    else if (y < 9u) w100.z |= rb10 << ((y - 6u) * 10u);
    else             w100.w  = rb10;
}

uint GetRow10Mask(uint4 w100, uint y)
{
    uint comp = (y < 3u) ? w100.x : ((y < 6u) ? w100.y : ((y < 9u) ? w100.z : w100.w));
    uint sh   = (y < 3u) ? (y * 10u) : ((y < 6u) ? ((y - 3u) * 10u) : ((y < 9u) ? ((y - 6u) * 10u) : 0u));
    return (comp >> sh) & 0x3FFu;
}

uint4 InvertW100(uint4 w100)
{
    return uint4((~w100.x) & 0x3FFFFFFFu, (~w100.y) & 0x3FFFFFFFu, (~w100.z) & 0x3FFFFFFFu, (~w100.w) & 0x3FFu);
}

uint MapGridCoord10(uint g, uint N)
{
    if (N == 10u) return g;
    if (N == 8u)  return (g == 0u) ? 0u : ((g == 1u) ? 1u : ((g == 2u) ? 3u : ((g == 3u) ? 4u : ((g == 4u) ? 5u : ((g == 5u) ? 6u : ((g == 6u) ? 8u : 9u))))));
    if (N == 7u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 3u : ((g == 3u) ? 5u : ((g == 4u) ? 6u : ((g == 5u) ? 8u : 9u)))));
    if (N == 6u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 4u : ((g == 3u) ? 5u : ((g == 4u) ? 7u : 9u))));
    if (N == 5u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 5u : ((g == 3u) ? 7u : 9u)));
    if (N == 4u)  return (g == 0u) ? 0u : ((g == 1u) ? 3u : ((g == 2u) ? 6u : 9u));
    if (N == 3u)  return (g == 0u) ? 0u : ((g == 1u) ? 5u : 9u);
    return (g == 0u) ? 0u : 9u;
}

uint4 PackW100ToGridQ2(uint4 w100, uint gw, uint gh)
{
    uint4 pr = 0u;
    [loop] for (uint gy = 0u; gy < gh; ++gy)
    {
        uint rb = GetRow10Mask(w100, MapGridCoord10(gy, gh));
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            uint b = (rb >> MapGridCoord10(gx, gw)) & 1u;
            WriteBits4_10(pr, gy * gw + gx, 1u, b);
        }
    }
    return pr;
}

// ---------- BlockMeta10 pack / unpack ----------

uint PackU4Bytes10(uint4 v) { return (v.r & 255u) | ((v.g & 255u) << 8u) | ((v.b & 255u) << 16u) | ((v.a & 255u) << 24u); }
uint4 UnpackU4Bytes10(uint p) { return uint4(p & 255u, (p >> 8u) & 255u, (p >> 16u) & 255u, p >> 24u); }

uint4 PackBlockMeta10(float4 e0, float4 e1, float4 meanAll, uint bestCcs, uint minA, uint maxA, uint flags)
{
    uint mx = PackU4Bytes10((uint4)clamp(floor(e0 + 0.5), 0.0, 255.0));
    uint my = PackU4Bytes10((uint4)clamp(floor(e1 + 0.5), 0.0, 255.0));
    uint3 mu = (uint3)clamp(floor(meanAll.rgb + 0.5), 0.0, 255.0);
    uint mz = mu.r | (mu.g << 8u) | (mu.b << 16u) | ((bestCcs & 3u) << 24u);
    uint mw = (minA & 255u) | ((maxA & 255u) << 8u) | ((flags & 255u) << 24u);
    return uint4(mx, my, mz, mw);
}

void UnpackBlockMeta10(uint4 meta, out float4 e0, out float4 e1, out float4 meanAll, out uint bestCcs, out uint minA, out uint maxA, out uint flags)
{
    e0 = (float4)UnpackU4Bytes10(meta.x);
    e1 = (float4)UnpackU4Bytes10(meta.y);
    bestCcs = (meta.z >> 24u) & 3u;
    minA = meta.w & 255u;
    maxA = (meta.w >> 8u) & 255u;
    flags = meta.w >> 24u;
    meanAll = float4((float)(meta.z & 255u), (float)((meta.z >> 8u) & 255u), (float)((meta.z >> 16u) & 255u),
                     ((flags & 1u) != 0u) ? 0.5 * (float)(minA + maxA) : 255.0);
}

// ---------- ASTC 10x10 Hardware Bilinear Weight Upsampling (Ds = 114, verified 0-diff vs ArmCodec!) ----------

uint UnquantW10(uint rk, uint q)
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

uint QuantW10(float t01, uint q)
{
    float w64 = clamp(t01, 0.0, 1.0) * 64.0;
    if (q == ASTC_QUANT_2)  return (w64 >= 32.0) ? 1u : 0u;
    if (q == ASTC_QUANT_3)  return (w64 < 16.0) ? 0u : ((w64 < 48.0) ? 1u : 2u);
    if (q == ASTC_QUANT_4)  return (w64 < 10.5) ? 0u : ((w64 < 32.0) ? 1u : ((w64 < 53.5) ? 2u : 3u));
    if (q == ASTC_QUANT_5)  return (uint)clamp(floor(w64 * (4.0 / 64.0) + 0.5), 0.0, 4.0);
    if (q == ASTC_QUANT_6)  return (w64 < 6.0) ? 0u : ((w64 < 18.5) ? 1u : ((w64 < 32.0) ? 2u : ((w64 < 45.5) ? 3u : ((w64 < 58.0) ? 4u : 5u))));
    if (q == ASTC_QUANT_8)  return (w64 < 32.0) ? min((uint)((w64 + 4.5) * (1.0 / 9.0)), 3u) : min((uint)((w64 + 3.5) * (1.0 / 9.0)), 7u);
    if (q == ASTC_QUANT_16) return (w64 < 32.0) ? min((uint)((w64 + 2.0) * 0.25), 7u) : min((uint)((w64 + 1.0) * 0.25), 15u);
    return (w64 < 32.0) ? min((uint)((w64 + 1.0) * 0.5), 15u) : min((uint)(w64 * 0.5), 31u);
}

uint GsCoord10(uint p, uint N)
{
    // Exact ASTC 10x10 Ds = floor((1024 + 5) / 9) = 114 (for N == 10, identically p << 4)
    return (p * 114u * (N - 1u) + 32u) >> 6u;
}

uint EvalUpsample1P_Row10(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 10u) ? (x << 4u) : GsCoord10(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = UnquantW10(ReadBits4_10(pr, (r0Base + js) * bpr, bpr), q);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = UnquantW10(ReadBits4_10(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr), q);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = UnquantW10(ReadBits4_10(pr, (r1Base + js) * bpr, bpr), q);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = UnquantW10(ReadBits4_10(pr, (r0Base + js1) * bpr, bpr), q);
        uint p01 = UnquantW10(ReadBits4_10(pr, (r1Base + js ) * bpr, bpr), q);
        uint p11 = UnquantW10(ReadBits4_10(pr, (r1Base + js1) * bpr, bpr), q);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint EvalUpsample1P_10(uint4 pr, uint bpr, uint q, uint gw, uint gh, uint x, uint y)
{
    uint gt = (gh == 10u) ? (y << 4u) : GsCoord10(y, gh);
    uint jt = gt >> 4u, ft = gt & 15u;
    uint jt1 = min(jt + 1u, gh - 1u);
    return EvalUpsample1P_Row10(pr, bpr, q, gw, x, jt * gw, jt1 * gw, ft);
}

uint EvalUpsampleQ2_Row10(uint2 pr, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 10u) ? (x << 4u) : GsCoord10(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint i00 = r0Base + js;
    uint p00 = (((i00 < 32u ? pr.x : pr.y) >> (i00 & 31u)) & 1u) << 6u;
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint i10 = r0Base + min(js + 1u, gw - 1u);
            uint p10 = (((i10 < 32u ? pr.x : pr.y) >> (i10 & 31u)) & 1u) << 6u;
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint i01 = r1Base + js;
        uint p01 = (((i01 < 32u ? pr.x : pr.y) >> (i01 & 31u)) & 1u) << 6u;
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint i10 = r0Base + js1, i01 = r1Base + js, i11 = r1Base + js1;
        uint p10 = (((i10 < 32u ? pr.x : pr.y) >> (i10 & 31u)) & 1u) << 6u;
        uint p01 = (((i01 < 32u ? pr.x : pr.y) >> (i01 & 31u)) & 1u) << 6u;
        uint p11 = (((i11 < 32u ? pr.x : pr.y) >> (i11 & 31u)) & 1u) << 6u;
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint ReadW2_10(uint4 pr, uint idx)
{
    uint w = (idx < 32u) ? ((idx < 16u) ? pr.x : pr.y) : ((idx < 48u) ? pr.z : pr.w);
    return (w >> ((idx & 15u) << 1u)) & 3u;
}

uint ReadNibble4_10(uint4 pr, uint idx)
{
    uint w = (idx < 16u) ? ((idx < 8u) ? pr.x : pr.y) : ((idx < 24u) ? pr.z : pr.w);
    return (w >> ((idx & 7u) << 2u)) & 15u;
}

uint UnquantW2_10(uint rk, uint isQ4)
{
    return (isQ4 != 0u) ? (rk * 21u + (rk >> 1u)) : (rk << 5u);
}

uint EvalUpsampleW2_Row10(uint4 pr, uint isQ4, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 10u) ? (x << 4u) : GsCoord10(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = UnquantW2_10(ReadW2_10(pr, r0Base + js), isQ4);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = UnquantW2_10(ReadW2_10(pr, r0Base + min(js + 1u, gw - 1u)), isQ4);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = UnquantW2_10(ReadW2_10(pr, r1Base + js), isQ4);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11, w01 = ft - w11, w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = UnquantW2_10(ReadW2_10(pr, r0Base + js1), isQ4);
        uint p01 = UnquantW2_10(ReadW2_10(pr, r1Base + js ), isQ4);
        uint p11 = UnquantW2_10(ReadW2_10(pr, r1Base + js1), isQ4);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint TapIdx3_10(uint N, uint g)
{
    // Packed 3 decimal indices (i0 | (i1 << 4) | (i2 << 8)) for N in {3, 4, 5, 6, 7, 8, 9, 10}
    if (N == 10u) return g | (g << 4u) | (g << 8u);
#if !defined(ASTC10_FAST_ONLY)
    if (N == 9u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x211u; if (g == 2u) return 0x322u;
        if (g == 3u) return 0x433u; if (g == 4u) return 0x544u; if (g == 5u) return 0x665u;
        if (g == 6u) return 0x776u; if (g == 7u) return 0x887u; return 0x999u;
    }
    if (N == 7u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x211u; if (g == 2u) return 0x333u;
        if (g == 3u) return 0x544u; if (g == 4u) return 0x666u; if (g == 5u) return 0x887u;
        return 0x999u;
    }
    if (N == 3u)
    {
        if (g == 0u) return 0x210u; if (g == 1u) return 0x654u; return 0x987u;
    }
#endif
    if (N == 8u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x211u; if (g == 2u) return 0x323u; if (g == 3u) return 0x444u;
        if (g == 4u) return 0x555u; if (g == 5u) return 0x766u; if (g == 6u) return 0x878u; return 0x999u;
    }
    if (N == 6u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x212u; if (g == 2u) return 0x434u;
        if (g == 3u) return 0x655u; if (g == 4u) return 0x877u; return 0x999u;
    }
    if (N == 5u)
    {
        if (g == 0u) return 0x100u; if (g == 1u) return 0x322u; if (g == 2u) return 0x554u;
        if (g == 3u) return 0x767u; return 0x989u;
    }
    // N == 4u
    if (g == 0u) return 0x100u; if (g == 1u) return 0x423u; if (g == 2u) return 0x756u; return 0x989u;
}

uint2 BuildMajorityQ2_10(uint4 w100, uint gw, uint gh)
{
    uint2 pr = 0u;
    [loop] for (uint gy = 0u; gy < gh; ++gy)
    {
        uint mr;
        if (gh == 10u)
        {
            mr = GetRow10Mask(w100, gy);
        }
        else
        {
            uint ty = TapIdx3_10(gh, gy);
            uint rA = GetRow10Mask(w100, ty & 15u);
            uint rB = GetRow10Mask(w100, (ty >> 4u) & 15u);
            uint rC = GetRow10Mask(w100, (ty >> 8u) & 15u);
            mr = (rA & rB) | (rA & rC) | (rB & rC);
        }
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            uint tx = TapIdx3_10(gw, gx);
            uint b0 = (mr >> (tx & 15u)) & 1u;
            uint b1 = (mr >> ((tx >> 4u) & 15u)) & 1u;
            uint b2 = (mr >> ((tx >> 8u) & 15u)) & 1u;
            uint bit = (b0 & b1) | (b0 & b2) | (b1 & b2);
            uint idx = gy * gw + gx;
            if (idx < 32u) pr.x |= bit << idx;
            else           pr.y |= bit << (idx - 32u);
        }
    }
    return pr;
}

// ---------- Pure-Load Sparse K7 (inv(S7 @ M7)) 7x7 Q3 + 10x5/5x10 Q3 + 4x4 Smooth ----------

void LoadK7EvenRow10(
    uint2 origin, uint2 last, uint y, float4 projVec, float projBias, uint useRgba,
    out float4 c0, out float4 c2, out float4 c4, out float4 c6,
    out float4 hA, out float3 hB)
{
    float s0, s1, s2, s3, s4, s5, s6;
    if (useRgba != 0u)
    {
        c0 = LoadPxRgbaF10(origin, last, 0u, y);
        float4 p1 = 0.5 * (LoadPxRgbaF10(origin, last, 1u, y) + LoadPxRgbaF10(origin, last, 2u, y));
        c2 = LoadPxRgbaF10(origin, last, 3u, y);
        float4 p3 = 0.5 * (LoadPxRgbaF10(origin, last, 4u, y) + LoadPxRgbaF10(origin, last, 5u, y));
        c4 = LoadPxRgbaF10(origin, last, 6u, y);
        float4 p5 = 0.5 * (LoadPxRgbaF10(origin, last, 7u, y) + LoadPxRgbaF10(origin, last, 8u, y));
        c6 = LoadPxRgbaF10(origin, last, 9u, y);
        s0 = dot(c0, projVec) + projBias; s1 = dot(p1, projVec) + projBias;
        s2 = dot(c2, projVec) + projBias; s3 = dot(p3, projVec) + projBias;
        s4 = dot(c4, projVec) + projBias; s5 = dot(p5, projVec) + projBias;
        s6 = dot(c6, projVec) + projBias;
    }
    else
    {
        c0 = float4(LoadPxRgbF10(origin, last, 0u, y), 255.0);
        float3 p1 = 0.5 * (LoadPxRgbF10(origin, last, 1u, y) + LoadPxRgbF10(origin, last, 2u, y));
        c2 = float4(LoadPxRgbF10(origin, last, 3u, y), 255.0);
        float3 p3 = 0.5 * (LoadPxRgbF10(origin, last, 4u, y) + LoadPxRgbF10(origin, last, 5u, y));
        c4 = float4(LoadPxRgbF10(origin, last, 6u, y), 255.0);
        float3 p5 = 0.5 * (LoadPxRgbF10(origin, last, 7u, y) + LoadPxRgbF10(origin, last, 8u, y));
        c6 = float4(LoadPxRgbF10(origin, last, 9u, y), 255.0);
        s0 = dot(c0.rgb, projVec.rgb) + projBias; s1 = dot(p1, projVec.rgb) + projBias;
        s2 = dot(c2.rgb, projVec.rgb) + projBias; s3 = dot(p3, projVec.rgb) + projBias;
        s4 = dot(c4.rgb, projVec.rgb) + projBias; s5 = dot(p5, projVec.rgb) + projBias;
        s6 = dot(c6.rgb, projVec.rgb) + projBias;
    }
    hA = float4(s0, 1.4545455 * s1 - 0.2272727 * (s0 + s2), s2, 1.4545455 * s3 - 0.2272727 * (s2 + s4));
    hB = float3(s4, 1.5238095 * s5 - 0.2380952 * s4 - 0.2857143 * s6, s6);
}

void LoadK7OddRow10(
    uint2 origin, uint2 last, uint y0, float4 projVec, float projBias, uint useRgba,
    out float4 hA, out float3 hB)
{
    uint y1 = y0 + 1u;
    float s0, s1, s2, s3, s4, s5, s6;
    if (useRgba != 0u)
    {
        s0 = dot(0.5 * (LoadPxRgbaF10(origin, last, 0u, y0) + LoadPxRgbaF10(origin, last, 0u, y1)), projVec) + projBias;
        s1 = dot(0.5 * (LoadPxRgbaF10(origin, last, 1u, y0) + LoadPxRgbaF10(origin, last, 2u, y1)), projVec) + projBias;
        s2 = dot(0.5 * (LoadPxRgbaF10(origin, last, 3u, y0) + LoadPxRgbaF10(origin, last, 3u, y1)), projVec) + projBias;
        s3 = dot(0.5 * (LoadPxRgbaF10(origin, last, 4u, y0) + LoadPxRgbaF10(origin, last, 5u, y1)), projVec) + projBias;
        s4 = dot(0.5 * (LoadPxRgbaF10(origin, last, 6u, y0) + LoadPxRgbaF10(origin, last, 6u, y1)), projVec) + projBias;
        s5 = dot(0.5 * (LoadPxRgbaF10(origin, last, 7u, y0) + LoadPxRgbaF10(origin, last, 8u, y1)), projVec) + projBias;
        s6 = dot(0.5 * (LoadPxRgbaF10(origin, last, 9u, y0) + LoadPxRgbaF10(origin, last, 9u, y1)), projVec) + projBias;
    }
    else
    {
        s0 = dot(0.5 * (LoadPxRgbF10(origin, last, 0u, y0) + LoadPxRgbF10(origin, last, 0u, y1)), projVec.rgb) + projBias;
        s1 = dot(0.5 * (LoadPxRgbF10(origin, last, 1u, y0) + LoadPxRgbF10(origin, last, 2u, y1)), projVec.rgb) + projBias;
        s2 = dot(0.5 * (LoadPxRgbF10(origin, last, 3u, y0) + LoadPxRgbF10(origin, last, 3u, y1)), projVec.rgb) + projBias;
        s3 = dot(0.5 * (LoadPxRgbF10(origin, last, 4u, y0) + LoadPxRgbF10(origin, last, 5u, y1)), projVec.rgb) + projBias;
        s4 = dot(0.5 * (LoadPxRgbF10(origin, last, 6u, y0) + LoadPxRgbF10(origin, last, 6u, y1)), projVec.rgb) + projBias;
        s5 = dot(0.5 * (LoadPxRgbF10(origin, last, 7u, y0) + LoadPxRgbF10(origin, last, 8u, y1)), projVec.rgb) + projBias;
        s6 = dot(0.5 * (LoadPxRgbF10(origin, last, 9u, y0) + LoadPxRgbF10(origin, last, 9u, y1)), projVec.rgb) + projBias;
    }
    hA = float4(s0, 1.4545455 * s1 - 0.2272727 * (s0 + s2), s2, 1.4545455 * s3 - 0.2272727 * (s2 + s4));
    hB = float3(s4, 1.5238095 * s5 - 0.2380952 * s4 - 0.2857143 * s6, s6);
}

uint PackK7RowQ3_10(float4 vA, float3 vB)
{
    return QuantW10(saturate(vA.x), ASTC_QUANT_3)
         | (QuantW10(saturate(vA.y), ASTC_QUANT_3) << 2u)
         | (QuantW10(saturate(vA.z), ASTC_QUANT_3) << 4u)
         | (QuantW10(saturate(vA.w), ASTC_QUANT_3) << 6u)
         | (QuantW10(saturate(vB.x), ASTC_QUANT_3) << 8u)
         | (QuantW10(saturate(vB.y), ASTC_QUANT_3) << 10u)
         | (QuantW10(saturate(vB.z), ASTC_QUANT_3) << 12u);
}

void AccumK7RowRefit4_10(
    uint row14, float4 baseE0, float4 c0, float4 c2, float4 c4, float4 c6,
    inout float sw, inout float sw2, inout float4 sp, inout float4 swp)
{
    float w0 = (float)((row14 & 3u) << 5u) * (1.0 / 64.0);
    float w2 = (float)(((row14 >> 4u) & 3u) << 5u) * (1.0 / 64.0);
    float w4 = (float)(((row14 >> 8u) & 3u) << 5u) * (1.0 / 64.0);
    float w6 = (float)(((row14 >> 12u) & 3u) << 5u) * (1.0 / 64.0);
    float4 d0 = c0 - baseE0, d2 = c2 - baseE0, d4 = c4 - baseE0, d6 = c6 - baseE0;
    sw += w0 + w2 + w4 + w6;
    sw2 += w0 * w0 + w2 * w2 + w4 * w4 + w6 * w6;
    sp += d0 + d2 + d4 + d6;
    swp += d0 * w0 + d2 * w2 + d4 * w4 + d6 * w6;
}

uint4 ProjectAndRefit49_K7_Q3_10(
    uint2 origin, uint2 last, float4 projVec, float projBias, uint useRgba,
    inout float4 ioE0, inout float4 ioE1)
{
    uint4 pr = 0u;
    float4 baseE0 = ioE0;
    float sw = 0.0, sw2 = 0.0;
    float4 sp = 0.0, swp = 0.0;
    float4 evA = 0.0, odA = 0.0, c0, c2, c4, c6;
    float3 evB = 0.0, odB = 0.0;
    LoadK7EvenRow10(origin, last, 0u, projVec, projBias, useRgba, c0, c2, c4, c6, evA, evB);
    uint r0 = PackK7RowQ3_10(evA, evB);
    WriteBits4_10(pr, 0u, 14u, r0);
    AccumK7RowRefit4_10(r0, baseE0, c0, c2, c4, c6, sw, sw2, sp, swp);

    [loop] for (uint pair = 0u; pair < 3u; ++pair)
    {
        uint yOdd0 = pair * 3u + 1u;
        uint yEven = pair * 3u + 3u;
        float4 nxA; float3 nxB;
        LoadK7OddRow10(origin, last, yOdd0, projVec, projBias, useRgba, odA, odB);
        LoadK7EvenRow10(origin, last, yEven, projVec, projBias, useRgba, c0, c2, c4, c6, nxA, nxB);

        float4 midA = (pair < 2u)
            ? (1.4545455 * odA - 0.2272727 * (evA + nxA))
            : (1.5238095 * odA - 0.2380952 * evA - 0.2857143 * nxA);
        float3 midB = (pair < 2u)
            ? (1.4545455 * odB - 0.2272727 * (evB + nxB))
            : (1.5238095 * odB - 0.2380952 * evB - 0.2857143 * nxB);

        uint oddRowIdx  = pair * 2u + 1u;
        uint evenRowIdx = pair * 2u + 2u;
        uint rOdd  = PackK7RowQ3_10(midA, midB);
        uint rEven = PackK7RowQ3_10(nxA,  nxB);
        WriteBits4_10(pr, oddRowIdx  * 14u, 14u, rOdd);
        WriteBits4_10(pr, evenRowIdx * 14u, 14u, rEven);
        AccumK7RowRefit4_10(rEven, baseE0, c0, c2, c4, c6, sw, sw2, sp, swp);
        evA = nxA; evB = nxB;
    }
    float dt = 16.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (16.0 * swp - sw * sp) / dt;
        ioE0 = clamp(baseE0 + (sp - d * sw) * (1.0 / 16.0), 0.0, 255.0);
        ioE1 = clamp(ioE0 + d, 0.0, 255.0);
    }
    return pr;
}

uint4 ProjectLoad49_K7_Q3_10(
    uint2 origin, uint2 last, float4 projVec, float projBias, uint useRgba)
{
    float4 d0 = 0.0, d1 = 0.0;
    return ProjectAndRefit49_K7_Q3_10(origin, last, projVec, projBias, useRgba, d0, d1);
}

float SampleAniso5TapScalar10(
    uint2 origin, uint2 last, uint g5, uint k10, uint horizDom, float4 projVec, float projBias, uint useRgba)
{
    uint c0 = (g5 == 0u) ? 0u : ((g5 == 1u) ? 2u : ((g5 == 2u) ? 4u : ((g5 == 3u) ? 6u : 9u)));
    uint c1 = (g5 == 0u || g5 == 4u) ? c0 : (c0 + 1u);
    float w1 = (g5 == 1u) ? 0.25 : ((g5 == 2u) ? 0.5 : ((g5 == 3u) ? 0.75 : 0.0));
    uint2 p0 = (horizDom != 0u) ? uint2(k10, c0) : uint2(c0, k10);
    uint2 p1 = (horizDom != 0u) ? uint2(k10, c1) : uint2(c1, k10);
    if (useRgba != 0u)
    {
        float4 v = (c0 == c1) ? LoadPxRgbaF10(origin, last, p0.x, p0.y)
                              : lerp(LoadPxRgbaF10(origin, last, p0.x, p0.y), LoadPxRgbaF10(origin, last, p1.x, p1.y), w1);
        return dot(v, projVec) + projBias;
    }
    else
    {
        float3 v = (c0 == c1) ? LoadPxRgbF10(origin, last, p0.x, p0.y)
                              : lerp(LoadPxRgbF10(origin, last, p0.x, p0.y), LoadPxRgbF10(origin, last, p1.x, p1.y), w1);
        return dot(v, projVec.rgb) + projBias;
    }
}

uint4 ProjectLoad50_AnisoQ3_10(
    uint2 origin, uint2 last, uint horizDom, float4 projVec, float projBias, uint useRgba)
{
    uint4 pr = 0u;
    uint gw = (horizDom != 0u) ? 10u : 5u;
    uint gh = (horizDom != 0u) ? 5u  : 10u;
    [loop] for (uint gy = 0u; gy < gh; ++gy)
    {
        uint rowBits = 0u;
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            uint g5  = (horizDom != 0u) ? gy : gx;
            uint k10 = (horizDom != 0u) ? gx : gy;
            float v = SampleAniso5TapScalar10(origin, last, g5, k10, horizDom, projVec, projBias, useRgba);
            rowBits |= QuantW10(saturate(v), ASTC_QUANT_3) << (gx * 2u);
        }
        WriteBits4_10(pr, gy * gw * 2u, gw * 2u, rowBits);
    }
    return pr;
}

uint4 ProjectLoad16_Smooth_10(
    uint2 origin, uint2 last, uint qS, uint bprS, float4 projVec, float projBias, uint useRgba)
{
    uint4 pr = 0u;
    [loop] for (uint gy = 0u; gy < 4u; ++gy)
    {
        uint y0 = (gy == 0u) ? 0u : ((gy == 1u) ? 2u : ((gy == 2u) ? 6u : 8u));
        uint rowBits = 0u;
        [loop] for (uint gx = 0u; gx < 4u; ++gx)
        {
            uint x0 = (gx == 0u) ? 0u : ((gx == 1u) ? 2u : ((gx == 2u) ? 6u : 8u));
            float v;
            if (useRgba != 0u)
            {
                float4 c = 0.5 * (LoadPxRgbaF10(origin, last, x0, y0) + LoadPxRgbaF10(origin, last, x0 + 1u, y0 + 1u));
                v = dot(c, projVec) + projBias;
            }
            else
            {
                float3 c = 0.5 * (LoadPxRgbF10(origin, last, x0, y0) + LoadPxRgbF10(origin, last, x0 + 1u, y0 + 1u));
                v = dot(c, projVec.rgb) + projBias;
            }
            rowBits |= QuantW10(saturate(v), qS) << (gx * bprS);
        }
        WriteBits4_10(pr, gy * 4u * bprS, 4u * bprS, rowBits);
    }
    return pr;
}

// ---------- Centered 5x5 hardware knot sampler for Fast10LinDp_Only ----------

float3 LoadKnot5Rgb10(uint2 origin, uint2 last, uint gx, uint gy)
{
    uint x0 = (gx == 0u) ? 0u : ((gx == 1u) ? 2u : ((gx == 2u) ? 4u : ((gx == 3u) ? 6u : 9u)));
    uint x1 = (gx == 0u || gx == 4u) ? x0 : (x0 + 1u);
    uint y0 = (gy == 0u) ? 0u : ((gy == 1u) ? 2u : ((gy == 2u) ? 4u : ((gy == 3u) ? 6u : 9u)));
    uint y1 = (gy == 0u || gy == 4u) ? y0 : (y0 + 1u);
    float wx = (gx == 1u) ? 0.25 : ((gx == 2u) ? 0.5 : ((gx == 3u) ? 0.75 : 0.0));
    float wy = (gy == 1u) ? 0.25 : ((gy == 2u) ? 0.5 : ((gy == 3u) ? 0.75 : 0.0));
    if (x0 == x1 && y0 == y1) return LoadPxRgbF10(origin, last, x0, y0);
    if (x0 == x1) return lerp(LoadPxRgbF10(origin, last, x0, y0), LoadPxRgbF10(origin, last, x0, y1), wy);
    if (y0 == y1) return lerp(LoadPxRgbF10(origin, last, x0, y0), LoadPxRgbF10(origin, last, x1, y0), wx);
    return lerp(LoadPxRgbF10(origin, last, x0, y0), LoadPxRgbF10(origin, last, x1, y1), 0.5 * (wx + wy));
}

void EvalUpsampleDP_RowPair10(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft, out uint w0, out uint w1)
{
    uint gs = (gw == 10u) ? (x << 4u) : GsCoord10(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint w11 = (fs * ft + 8u) >> 4u;
    uint w10 = fs - w11;
    uint w01 = ft - w11;
    uint w00 = 16u - fs - ft + w11;
    uint js1 = min(js + 1u, gw - 1u);
    uint a00, a10, a01, a11, b00, b10, b01, b11;
    if (bpr == 1u)
    {
        uint p00 = ReadW2_10(pr, r0Base + js);
        uint p10 = ReadW2_10(pr, r0Base + js1);
        uint p01 = ReadW2_10(pr, r1Base + js);
        uint p11 = ReadW2_10(pr, r1Base + js1);
        a00 = (p00 & 1u) << 6u; b00 = (p00 >> 1u) << 6u;
        a10 = (p10 & 1u) << 6u; b10 = (p10 >> 1u) << 6u;
        a01 = (p01 & 1u) << 6u; b01 = (p01 >> 1u) << 6u;
        a11 = (p11 & 1u) << 6u; b11 = (p11 >> 1u) << 6u;
    }
    else if (bpr == 2u)
    {
        uint isQ4 = (q == ASTC_QUANT_4) ? 1u : 0u;
        uint n00 = ReadNibble4_10(pr, r0Base + js);
        uint n10 = ReadNibble4_10(pr, r0Base + js1);
        uint n01 = ReadNibble4_10(pr, r1Base + js);
        uint n11 = ReadNibble4_10(pr, r1Base + js1);
        a00 = UnquantW2_10(n00 & 3u, isQ4); b00 = UnquantW2_10(n00 >> 2u, isQ4);
        a10 = UnquantW2_10(n10 & 3u, isQ4); b10 = UnquantW2_10(n10 >> 2u, isQ4);
        a01 = UnquantW2_10(n01 & 3u, isQ4); b01 = UnquantW2_10(n01 >> 2u, isQ4);
        a11 = UnquantW2_10(n11 & 3u, isQ4); b11 = UnquantW2_10(n11 >> 2u, isQ4);
    }
    else
    {
        uint i00 = (r0Base + js ) * 2u;
        uint i10 = (r0Base + js1) * 2u;
        uint i01 = (r1Base + js ) * 2u;
        uint i11 = (r1Base + js1) * 2u;
        a00 = UnquantW10(ReadBits4_10(pr, i00 * bpr, bpr), q);
        a10 = UnquantW10(ReadBits4_10(pr, i10 * bpr, bpr), q);
        a01 = UnquantW10(ReadBits4_10(pr, i01 * bpr, bpr), q);
        a11 = UnquantW10(ReadBits4_10(pr, i11 * bpr, bpr), q);
        b00 = UnquantW10(ReadBits4_10(pr, (i00 + 1u) * bpr, bpr), q);
        b10 = UnquantW10(ReadBits4_10(pr, (i10 + 1u) * bpr, bpr), q);
        b01 = UnquantW10(ReadBits4_10(pr, (i01 + 1u) * bpr, bpr), q);
        b11 = UnquantW10(ReadBits4_10(pr, (i11 + 1u) * bpr, bpr), q);
    }
    w0 = (a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11 + 8u) >> 4u;
    w1 = (b00 * w00 + b10 * w10 + b01 * w01 + b11 * w11 + 8u) >> 4u;
}

// ---------- Exact 2-Partition Hash (Khronos Section 22.21, smallBlock = false for 10x10) ----------

uint AstcHash52_10(uint inp)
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

struct AstcPart2Params10
{
    uint seed1, seed2, seed3, seed4, offA, offB;
};

AstcPart2Params10 AstcPreparePartition2_10(uint seed)
{
    uint s = (seed & 1023u) + 1024u;
    uint rnum = AstcHash52_10(s);
    uint seed1 = (rnum & 0xFu);         seed1 *= seed1;
    uint seed2 = ((rnum >> 4u) & 0xFu); seed2 *= seed2;
    uint seed3 = ((rnum >> 8u) & 0xFu); seed3 *= seed3;
    uint seed4 = ((rnum >> 12u) & 0xFu); seed4 *= seed4;
    uint sh1, sh2;
    if ((s & 1u) != 0u) { sh1 = ((s & 2u) != 0u) ? 4u : 5u; sh2 = 5u; }
    else                { sh1 = 5u; sh2 = ((s & 2u) != 0u) ? 4u : 5u; }
    AstcPart2Params10 p;
    p.seed1 = seed1 >> sh1;
    p.seed2 = seed2 >> sh2;
    p.seed3 = seed3 >> sh1;
    p.seed4 = seed4 >> sh2;
    p.offA = rnum >> 14u;
    p.offB = rnum >> 10u;
    return p;
}

uint AstcEvalPartition2_10(AstcPart2Params10 p, uint x, uint y)
{
    uint a = (p.seed1 * x + p.seed2 * y + p.offA) & 0x3Fu;
    uint b = (p.seed3 * x + p.seed4 * y + p.offB) & 0x3Fu;
    return (b > a) ? 1u : 0u;
}

// Verified ASTC 10x10 2-partition seeds tagged with 0x40000000u (IEEE-754 normal float in [2.0, 4.0)!)
uint GetExactHSeed10(uint k)
{
    return 0x40000000u | ((k == 1u) ? 333u : ((k == 2u) ? 120u : ((k == 3u) ? 256u : ((k == 4u) ? 528u
         : ((k == 5u) ? 60u : ((k == 6u) ? 118u : ((k == 7u) ? 152u : ((k == 8u) ? 81u : 461u))))))));
}
uint GetExactVSeed10(uint k)
{
    return 0x40000000u | ((k == 1u) ? 84u : ((k == 2u) ? 238u : ((k == 3u) ? 321u : ((k == 4u) ? 28u
         : ((k == 5u) ? 179u : ((k == 6u) ? 274u : ((k == 7u) ? 522u : ((k == 8u) ? 221u : 85u))))))));
}
uint GetExactHBandSeed10(uint cy)
{
    return 0x40000000u | ((cy <= 1u) ? 36u : ((cy == 2u) ? 797u : ((cy == 3u) ? 272u : ((cy <= 5u) ? 136u
         : ((cy == 6u) ? 82u : ((cy == 7u) ? 280u : 459u))))));
}
uint GetExactVBandSeed10(uint cx)
{
    return 0x40000000u | ((cx <= 1u) ? 266u : ((cx == 2u) ? 817u : ((cx == 3u) ? 103u : ((cx == 4u) ? 571u
         : ((cx == 5u) ? 650u : ((cx == 6u) ? 123u : ((cx == 7u) ? 20u : 358u)))))));
}
uint GetExactDiagSeed10(uint i)
{
    uint sd;
    if (i < 10u)
    {
        if (i < 5u) sd = (i == 0u) ? 747u : ((i == 1u) ? 543u : ((i == 2u) ? 114u : ((i == 3u) ? 13u : 385u)));
        else        sd = (i == 5u) ? 782u : ((i == 6u) ? 986u : ((i == 7u) ? 275u : ((i == 8u) ? 593u : 768u)));
    }
    else if (i < 20u)
    {
        if (i < 15u) sd = (i == 10u) ? 596u : ((i == 11u) ? 896u : ((i == 12u) ? 473u : ((i == 13u) ? 188u : 294u)));
        else         sd = (i == 15u) ? 601u : ((i == 16u) ? 993u : ((i == 17u) ? 198u : ((i == 18u) ? 452u : 782u)));
    }
    else if (i < 25u) sd = (i == 20u) ? 9u : ((i == 21u) ? 29u : ((i == 22u) ? 91u : ((i == 23u) ? 814u : 960u)));
    else              sd = (i == 25u) ? 684u : ((i == 26u) ? 534u : ((i == 27u) ? 153u : ((i == 28u) ? 286u : 856u)));
    return 0x40000000u | sd;
}

// ---------- Exact 1D Separable Pseudoinverse for 10x10 (6-bit packed 5x uint4, ZERO dcl_indexableTemp!) ----------

void UnpackRow10_6bit(uint lo, uint hi, out float4 r0, out float4 r1, out float2 r2)
{
    r0 = float4((float)(lo & 63u), (float)((lo >> 6u) & 63u), (float)((lo >> 12u) & 63u), (float)((lo >> 18u) & 63u)) * (1.0 / 63.0);
    r1 = float4((float)((lo >> 24u) & 63u), (float)(hi & 63u), (float)((hi >> 6u) & 63u), (float)((hi >> 12u) & 63u)) * (1.0 / 63.0);
    r2 = float2((float)((hi >> 18u) & 63u), (float)((hi >> 24u) & 63u)) * (1.0 / 63.0);
}

void GetRow10_6bit(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint y, out uint lo, out uint hi)
{
    if (y == 0u)      { lo = t0.x; hi = t0.y; }
    else if (y == 1u) { lo = t0.z; hi = t0.w; }
    else if (y == 2u) { lo = t1.x; hi = t1.y; }
    else if (y == 3u) { lo = t1.z; hi = t1.w; }
    else if (y == 4u) { lo = t2.x; hi = t2.y; }
    else if (y == 5u) { lo = t2.z; hi = t2.w; }
    else if (y == 6u) { lo = t3.x; hi = t3.y; }
    else if (y == 7u) { lo = t3.z; hi = t3.w; }
    else if (y == 8u) { lo = t4.x; hi = t4.y; }
    else              { lo = t4.z; hi = t4.w; }
}

void SetRow10_6bit(inout uint4 t0, inout uint4 t1, inout uint4 t2, inout uint4 t3, inout uint4 t4, uint y, uint lo, uint hi)
{
    if (y == 0u)      { t0.x = lo; t0.y = hi; }
    else if (y == 1u) { t0.z = lo; t0.w = hi; }
    else if (y == 2u) { t1.x = lo; t1.y = hi; }
    else if (y == 3u) { t1.z = lo; t1.w = hi; }
    else if (y == 4u) { t2.x = lo; t2.y = hi; }
    else if (y == 5u) { t2.z = lo; t2.w = hi; }
    else if (y == 6u) { t3.x = lo; t3.y = hi; }
    else if (y == 7u) { t3.z = lo; t3.w = hi; }
    else if (y == 8u) { t4.x = lo; t4.y = hi; }
    else              { t4.z = lo; t4.w = hi; }
}

void PinvWeights10(uint N, uint g, out float4 w0, out float4 w1, out float2 w2)
{
    if (N == 9u)
    {
        if (g == 0u)      { w0 = float4(+0.999986, +0.000111, -0.000519, +0.001350); w1 = float4(-0.002121, +0.002121, -0.001485, +0.000743); w2 = float2(-0.000212, +0.000027); }
        else if (g == 1u) { w0 = float4(-0.142728, +1.141824, +0.004821, -0.012536); w1 = float4(+0.019699, -0.019699, +0.013789, -0.006895); w2 = float2(+0.001970, -0.000246); }
        else if (g == 2u) { w0 = float4(+0.032298, -0.258385, +1.205798, +0.064924); w1 = float4(-0.102024, +0.102024, -0.071417, +0.035708); w2 = float2(-0.010202, +0.001275); }
        else if (g == 3u) { w0 = float4(-0.012717, +0.101739, -0.474780, +1.234429); w1 = float4(+0.345897, -0.345897, +0.242128, -0.121064); w2 = float2(+0.034590, -0.004324); }
        else if (g == 4u) { w0 = float4(+0.006120, -0.048958, +0.228472, -0.594028); w1 = float4(+0.933472, +0.844306, -0.591014, +0.295507); w2 = float2(-0.084431, +0.010554); }
        else if (g == 5u) { w0 = float4(-0.003019, +0.024154, -0.112720, +0.293071); w1 = float4(-0.460540, +0.460540, +1.277622, -0.638811); w2 = float2(+0.182517, -0.022815); }
        else if (g == 6u) { w0 = float4(+0.001072, -0.008577, +0.040025, -0.104064); w1 = float4(+0.163529, -0.163529, +0.114471, +1.276098); w2 = float2(-0.364599, +0.045575); }
        else if (g == 7u) { w0 = float4(-0.000246, +0.001970, -0.009193, +0.023902); w1 = float4(-0.037560, +0.037560, -0.026292, +0.013146); w2 = float2(+1.139101, -0.142388); }
        else              { w0 = float4(+0.000027, -0.000212, +0.000990, -0.002574); w1 = float4(+0.004045, -0.004045, +0.002831, -0.001416); w2 = float2(+0.000404, +0.999949); }
    }
    else if (N == 8u)
    {
        if (g == 0u)      { w0 = float4(+0.989975, +0.040100, -0.068742, +0.056243); w1 = float4(-0.020470, +0.002684, +0.000674, -0.000824); w2 = float2(+0.000480, -0.000120); }
        else if (g == 1u) { w0 = float4(-0.276526, +1.106103, +0.389538, -0.318713); w1 = float4(+0.115999, -0.015207, -0.003819, +0.004667); w2 = float2(-0.002723, +0.000681); }
        else if (g == 2u) { w0 = float4(+0.092867, -0.371470, +0.636806, +0.933523); w1 = float4(-0.339764, +0.044543, +0.011185, -0.013671); w2 = float2(+0.007975, -0.001994); }
        else if (g == 3u) { w0 = float4(-0.024329, +0.097317, -0.166830, +0.136497); w1 = float4(+1.114990, -0.146175, -0.036707, +0.044864); w2 = float2(-0.026171, +0.006543); }
        else if (g == 4u) { w0 = float4(+0.006543, -0.026171, +0.044864, -0.036707); w1 = float4(-0.146175, +1.114990, +0.136497, -0.166830); w2 = float2(+0.097317, -0.024329); }
        else if (g == 5u) { w0 = float4(-0.001994, +0.007975, -0.013671, +0.011185); w1 = float4(+0.044543, -0.339764, +0.933523, +0.636806); w2 = float2(-0.371470, +0.092867); }
        else if (g == 6u) { w0 = float4(+0.000681, -0.002723, +0.004667, -0.003819); w1 = float4(-0.015207, +0.115999, -0.318713, +0.389538); w2 = float2(+1.106103, -0.276526); }
        else              { w0 = float4(-0.000120, +0.000480, -0.000824, +0.000674); w1 = float4(+0.002684, -0.020470, +0.056243, -0.068742); w2 = float2(+0.040100, +0.989975); }
    }
    else if (N == 7u)
    {
        if (g == 0u)      { w0 = float4(+0.955428, +0.142631, -0.142631, +0.042586); w1 = float4(+0.006356, -0.006356, +0.001908, +0.000251); w2 = float2(-0.000276, +0.000103); }
        else if (g == 1u) { w0 = float4(-0.226821, +0.725828, +0.728717, -0.217576); w1 = float4(-0.032473, +0.032473, -0.009748, -0.001280); w2 = float2(+0.001408, -0.000528); }
        else if (g == 2u) { w0 = float4(+0.042586, -0.136276, +0.136276, +0.914750); w1 = float4(+0.136526, -0.136526, +0.040983, +0.005381); w2 = float2(-0.005919, +0.002220); }
        else if (g == 3u) { w0 = float4(-0.010112, +0.032359, -0.032359, -0.217212); w1 = float4(+0.727437, +0.727108, -0.218266, -0.028657); w2 = float2(+0.031523, -0.011821); }
        else if (g == 4u) { w0 = float4(+0.001908, -0.006105, +0.006105, +0.040983); w1 = float4(-0.137251, +0.137251, +0.919387, +0.120710); w2 = float2(-0.132781, +0.049793); }
        else if (g == 5u) { w0 = float4(-0.000503, +0.001609, -0.001609, -0.010802); w1 = float4(+0.036176, -0.036176, -0.242325, +0.811616); w2 = float2(+0.707222, -0.265208); }
        else              { w0 = float4(+0.000103, -0.000331, +0.000331, +0.002220); w1 = float4(-0.007433, +0.007433, +0.049793, -0.166770); w2 = float2(+0.183447, +0.931207); }
    }
    else if (N == 6u)
    {
        if (g == 0u)      { w0 = float4(+0.881097, +0.271779, -0.168531, -0.017314); w1 = float4(+0.044952, -0.003970, -0.012121, +0.002561); w2 = float2(+0.002750, -0.001203); }
        else if (g == 1u) { w0 = float4(-0.202135, +0.462023, +0.815906, +0.083823); w1 = float4(-0.217626, +0.019218, +0.058679, -0.012399); w2 = float2(-0.013311, +0.005824); }
        else if (g == 2u) { w0 = float4(+0.066695, -0.152447, -0.142000, +0.672005); w1 = float4(+0.757724, -0.066914, -0.204306, +0.043172); w2 = float2(+0.046347, -0.020277); }
        else if (g == 3u) { w0 = float4(-0.020277, +0.046347, +0.043172, -0.204306); w1 = float4(-0.006716, +0.747206, +0.596858, -0.126121); w2 = float2(-0.135399, +0.059237); }
        else if (g == 4u) { w0 = float4(+0.005824, -0.013311, -0.012399, +0.058679); w1 = float4(+0.001929, -0.214605, +0.105405, +0.811345); w2 = float2(+0.457127, -0.199993); }
        else              { w0 = float4(-0.001203, +0.002750, +0.002561, -0.012121); w1 = float4(-0.000398, +0.044328, -0.021772, -0.167589); w2 = float2(+0.272790, +0.880654); }
    }
    else if (N == 5u)
    {
        if (g == 0u)      { w0 = float4(+0.806966, +0.361729, -0.083508, -0.126300); w1 = float4(+0.008770, +0.040288, +0.006806, -0.014400); w2 = float2(-0.004917, +0.004566); }
        else if (g == 1u) { w0 = float4(-0.210719, +0.226928, +0.664574, +0.473278); w1 = float4(-0.032863, -0.150971, -0.025505, +0.053961); w2 = float2(+0.018426, -0.017110); }
        else if (g == 2u) { w0 = float4(+0.059421, -0.063992, -0.187405, +0.106533); w1 = float4(+0.633250, +0.563274, +0.095158, -0.201329); w2 = float2(-0.068747, +0.063836); }
        else if (g == 3u) { w0 = float4(-0.017110, +0.018426, +0.053961, -0.030675); w1 = float4(-0.182337, +0.016725, +0.464611, +0.660294); w2 = float2(+0.225466, -0.209361); }
        else              { w0 = float4(+0.004566, -0.004917, -0.014400, +0.008186); w1 = float4(+0.048659, -0.004463, -0.123987, -0.082366); w2 = float2(+0.362119, +0.806604); }
    }
    else if (N == 4u)
    {
        if (g == 0u)      { w0 = float4(+0.675575, +0.420193, +0.113735, -0.141647); w1 = float4(-0.087981, -0.023581, +0.030085, +0.018111); w2 = float2(+0.003742, -0.008232); }
        else if (g == 1u) { w0 = float4(-0.141647, +0.064385, +0.311624, +0.517656); w1 = float4(+0.321530, +0.086178, -0.109948, -0.066188); w2 = float2(-0.013675, +0.030085); }
        else if (g == 2u) { w0 = float4(+0.030085, -0.013675, -0.066188, -0.109948); w1 = float4(+0.086178, +0.321530, +0.517656, +0.311624); w2 = float2(+0.064385, -0.141647); }
        else              { w0 = float4(-0.008232, +0.003742, +0.018111, +0.030085); w1 = float4(-0.023581, -0.087981, -0.141647, +0.113735); w2 = float2(+0.420193, +0.675575); }
    }
    else if (N == 3u)
    {
        if (g == 0u)      { w0 = float4(+0.561781, +0.382021, +0.247201, +0.067440); w1 = float4(-0.067380, -0.130805, -0.091123, -0.038213); w2 = float2(+0.014697, +0.054380); }
        else if (g == 1u) { w0 = float4(-0.157260, -0.014591, +0.092410, +0.235079); w1 = float4(+0.342081, +0.343869, +0.239549, +0.100456); w2 = float2(-0.038637, -0.142957); }
        else              { w0 = float4(+0.054380, +0.005046, -0.031955, -0.081289); w1 = float4(-0.118290, -0.059095, +0.066698, +0.234422); w2 = float2(+0.402145, +0.527938); }
    }
    else
    {
        if (g == 0u)      { w0 = float4(+0.353968, +0.290476, +0.226984, +0.195238); w1 = float4(+0.131746, +0.068254, +0.004762, -0.026984); w2 = float2(-0.090476, -0.153968); }
        else              { w0 = float4(-0.153968, -0.090476, -0.026984, +0.004762); w1 = float4(+0.068254, +0.131746, +0.195238, +0.226984); w2 = float2(+0.290476, +0.353968); }
    }
}

float4 Pinv4Vec10(uint p)
{
    if (p == 0u)      return float4(+0.675575, -0.141647, +0.030085, -0.008232);
    else if (p == 1u) return float4(+0.420193, +0.064385, -0.013675, +0.003742);
    else if (p == 2u) return float4(+0.113735, +0.311624, -0.066188, +0.018111);
    else if (p == 3u) return float4(-0.141647, +0.517656, -0.109948, +0.030085);
    else if (p == 4u) return float4(-0.087981, +0.321530, +0.086178, -0.023581);
    else if (p == 5u) return float4(-0.023581, +0.086178, +0.321530, -0.087981);
    else if (p == 6u) return float4(+0.030085, -0.109948, +0.517656, -0.141647);
    else if (p == 7u) return float4(+0.018111, -0.066188, +0.311624, +0.113735);
    else if (p == 8u) return float4(+0.003742, -0.013675, +0.064385, +0.420193);
    else              return float4(-0.008232, +0.030085, -0.141647, +0.675575);
}

float4 Pinv5To4Vec10(uint b)
{
    if (b == 0u)      return float4( 1.209455, -0.177516,  0.049757, -0.017818);
    else if (b == 1u) return float4(-0.131058,  0.958584, -0.268689,  0.096215);
    else if (b == 2u) return float4(-0.156794,  0.437863,  0.437863, -0.156794);
    else if (b == 3u) return float4( 0.096215, -0.268689,  0.958584, -0.131058);
    else              return float4(-0.017818,  0.049757, -0.177516,  1.209455);
}

void WriteBits4_Even2_10(inout uint4 pr, uint idx, uint qw)
{
    uint bp = idx << 1u;
    if (bp < 32u)      pr.x |= qw << bp;
    else if (bp < 64u) pr.y |= qw << (bp - 32u);
    else if (bp < 96u) pr.z |= qw << (bp - 64u);
    else               pr.w |= qw << (bp - 96u);
}

uint4 QuantGridPinv_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    if (gh == 10u && gw < 10u)
    {
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [loop] for (uint gx = 0u; gx < gw; ++gx)
            {
                float4 wx0, wx1; float2 wx2;
                PinvWeights10(gw, gx, wx0, wx1, wx2);
                float v = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                rowBits |= QuantW10(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_10(pr, y * gw * bpr, gw * bpr, rowBits);
        }
        return pr;
    }
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0, col1 = 0.0;
        float2 col2 = 0.0;
        if (gw == 10u)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        else
        {
            float4 wx0, wx1; float2 wx2;
            PinvWeights10(gw, gx, wx0, wx1, wx2);
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float4 r0, r1; float2 r2;
                UnpackRow10_6bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 10u)
            {
                v = (gy < 4u) ? PickF4_10(col0, gy) : ((gy < 8u) ? PickF4_10(col1, gy - 4u) : ((gy == 8u) ? col2.x : col2.y));
            }
            else
            {
                float4 wy0, wy1; float2 wy2;
                PinvWeights10(gh, gy, wy0, wy1, wy2);
                v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            }
            uint qw = QuantW10(saturate(v), q);
            if (bpr == 2u) WriteBits4_Even2_10(pr, gy * gw + gx, qw);
            else           WriteBits4_10(pr, (gy * gw + gx) * bpr, bpr, qw);
        }
    }
    return pr;
}

void PinvWeights56_10(uint N, uint g, out float4 w0, out float4 w1, out float2 w2)
{
    if (N == 6u)
    {
        if (g == 0u)      { w0 = float4(+0.881097, +0.271779, -0.168531, -0.017314); w1 = float4(+0.044952, -0.003970, -0.012121, +0.002561); w2 = float2(+0.002750, -0.001203); }
        else if (g == 1u) { w0 = float4(-0.202135, +0.462023, +0.815906, +0.083823); w1 = float4(-0.217626, +0.019218, +0.058679, -0.012399); w2 = float2(-0.013311, +0.005824); }
        else if (g == 2u) { w0 = float4(+0.066695, -0.152447, -0.142000, +0.672005); w1 = float4(+0.757724, -0.066914, -0.204306, +0.043172); w2 = float2(+0.046347, -0.020277); }
        else if (g == 3u) { w0 = float4(-0.020277, +0.046347, +0.043172, -0.204306); w1 = float4(-0.006716, +0.747206, +0.596858, -0.126121); w2 = float2(-0.135399, +0.059237); }
        else if (g == 4u) { w0 = float4(+0.005824, -0.013311, -0.012399, +0.058679); w1 = float4(+0.001929, -0.214605, +0.105405, +0.811345); w2 = float2(+0.457127, -0.199993); }
        else              { w0 = float4(-0.001203, +0.002750, +0.002561, -0.012121); w1 = float4(-0.000398, +0.044328, -0.021772, -0.167589); w2 = float2(+0.272790, +0.880654); }
    }
    else
    {
        if (g == 0u)      { w0 = float4(+0.806966, +0.361729, -0.083508, -0.126300); w1 = float4(+0.008770, +0.040288, +0.006806, -0.014400); w2 = float2(-0.004917, +0.004566); }
        else if (g == 1u) { w0 = float4(-0.210719, +0.226928, +0.664574, +0.473278); w1 = float4(-0.032863, -0.150971, -0.025505, +0.053961); w2 = float2(+0.018426, -0.017110); }
        else if (g == 2u) { w0 = float4(+0.059421, -0.063992, -0.187405, +0.106533); w1 = float4(+0.633250, +0.563274, +0.095158, -0.201329); w2 = float2(-0.068747, +0.063836); }
        else if (g == 3u) { w0 = float4(-0.017110, +0.018426, +0.053961, -0.030675); w1 = float4(-0.182337, +0.016725, +0.464611, +0.660294); w2 = float2(+0.225466, -0.209361); }
        else              { w0 = float4(+0.004566, -0.004917, -0.014400, +0.008186); w1 = float4(+0.048659, -0.004463, -0.123987, -0.082366); w2 = float2(+0.362119, +0.806604); }
    }
}

uint4 QuantGridFast56_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0, col1 = 0.0;
        float2 col2 = 0.0;
        if (gw == 10u)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        else
        {
            float4 wx0, wx1; float2 wx2;
            PinvWeights56_10(gw, gx, wx0, wx1, wx2);
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float4 r0, r1; float2 r2;
                UnpackRow10_6bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 10u)
            {
                v = (gy < 4u) ? PickF4_10(col0, gy) : ((gy < 8u) ? PickF4_10(col1, gy - 4u) : ((gy == 8u) ? col2.x : col2.y));
            }
            else
            {
                float4 wy0, wy1; float2 wy2;
                PinvWeights56_10(gh, gy, wy0, wy1, wy2);
                v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            }
            WriteBits4_10(pr, (gy * gw + gx) * bpr, bpr, QuantW10(saturate((v - lo01) * invSpan01), q));
        }
    }
    return pr;
}

void PinvWeights7_10(uint g, out float4 w0, out float4 w1, out float2 w2)
{
    if (g == 0u)      { w0 = float4(+0.955428, +0.142631, -0.142631, +0.042586); w1 = float4(+0.006356, -0.006356, +0.001908, +0.000251); w2 = float2(-0.000276, +0.000103); }
    else if (g == 1u) { w0 = float4(-0.226821, +0.725828, +0.728717, -0.217576); w1 = float4(-0.032473, +0.032473, -0.009748, -0.001280); w2 = float2(+0.001408, -0.000528); }
    else if (g == 2u) { w0 = float4(+0.042586, -0.136276, +0.136276, +0.914750); w1 = float4(+0.136526, -0.136526, +0.040983, +0.005381); w2 = float2(-0.005919, +0.002220); }
    else if (g == 3u) { w0 = float4(-0.010112, +0.032359, -0.032359, -0.217212); w1 = float4(+0.727437, +0.727108, -0.218266, -0.028657); w2 = float2(+0.031523, -0.011821); }
    else if (g == 4u) { w0 = float4(+0.001908, -0.006105, +0.006105, +0.040983); w1 = float4(-0.137251, +0.137251, +0.919387, +0.120710); w2 = float2(-0.132781, +0.049793); }
    else if (g == 5u) { w0 = float4(-0.000503, +0.001609, -0.001609, -0.010802); w1 = float4(+0.036176, -0.036176, -0.242325, +0.811616); w2 = float2(+0.707222, -0.265208); }
    else              { w0 = float4(+0.000103, -0.000331, +0.000331, +0.002220); w1 = float4(-0.007433, +0.007433, +0.049793, -0.166770); w2 = float2(+0.183447, +0.931207); }
}

uint4 QuantGridPinv7_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 c01 = 0u, c23 = 0u, c45 = 0u; uint2 c6 = 0u;
    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint lo, hi;
        GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
        float4 r0, r1; float2 r2;
        UnpackRow10_6bit(lo, hi, r0, r1, r2);
        uint sh = ((y >= 5u) ? (y - 5u) : y) * 6u;
        [unroll] for (uint gx = 0u; gx < 7u; ++gx)
        {
            float4 wx0, wx1; float2 wx2;
            PinvWeights7_10(gx, wx0, wx1, wx2);
            float hv = saturate((dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2) - lo01) * invSpan01);
            uint hb6 = (uint)clamp(floor(hv * 63.0 + 0.5), 0.0, 63.0) << sh;
            if (y < 5u)
            {
                if (gx == 0u) c01.x |= hb6; else if (gx == 1u) c01.z |= hb6;
                else if (gx == 2u) c23.x |= hb6; else if (gx == 3u) c23.z |= hb6;
                else if (gx == 4u) c45.x |= hb6; else if (gx == 5u) c45.z |= hb6;
                else c6.x |= hb6;
            }
            else
            {
                if (gx == 0u) c01.y |= hb6; else if (gx == 1u) c01.w |= hb6;
                else if (gx == 2u) c23.y |= hb6; else if (gx == 3u) c23.w |= hb6;
                else if (gx == 4u) c45.y |= hb6; else if (gx == 5u) c45.w |= hb6;
                else c6.y |= hb6;
            }
        }
    }
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < 7u; ++gx)
    {
        uint2 lh = (gx == 0u) ? c01.xy : ((gx == 1u) ? c01.zw : ((gx == 2u) ? c23.xy : ((gx == 3u) ? c23.zw : ((gx == 4u) ? c45.xy : ((gx == 5u) ? c45.zw : c6)))));
        float4 col0, col1; float2 col2;
        UnpackRow10_6bit(lh.x, lh.y, col0, col1, col2);
        [loop] for (uint gy = 0u; gy < 7u; ++gy)
        {
            float4 wy0, wy1; float2 wy2;
            PinvWeights7_10(gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            uint qw = QuantW10(saturate(v), q);
            if (bpr == 2u) WriteBits4_Even2_10(pr, gy * 7u + gx, qw);
            else           WriteBits4_10(pr, (gy * 7u + gx) * bpr, bpr, qw);
        }
    }
    return pr;
}

#if !defined(ASTC10_FAST_ONLY)
void PinvWeights8_10(uint g, out float4 w0, out float4 w1, out float2 w2)
{
    if (g == 0u)      { w0 = float4(+0.989975, +0.040100, -0.068742, +0.056243); w1 = float4(-0.020470, +0.002684, +0.000674, -0.000824); w2 = float2(+0.000480, -0.000120); }
    else if (g == 1u) { w0 = float4(-0.276526, +1.106103, +0.389538, -0.318713); w1 = float4(+0.115999, -0.015207, -0.003819, +0.004667); w2 = float2(-0.002723, +0.000681); }
    else if (g == 2u) { w0 = float4(+0.092867, -0.371470, +0.636806, +0.933523); w1 = float4(-0.339764, +0.044543, +0.011185, -0.013671); w2 = float2(+0.007975, -0.001994); }
    else if (g == 3u) { w0 = float4(-0.024329, +0.097317, -0.166830, +0.136497); w1 = float4(+1.114990, -0.146175, -0.036707, +0.044864); w2 = float2(-0.026171, +0.006543); }
    else if (g == 4u) { w0 = float4(+0.006543, -0.026171, +0.044864, -0.036707); w1 = float4(-0.146175, +1.114990, +0.136497, -0.166830); w2 = float2(+0.097317, -0.024329); }
    else if (g == 5u) { w0 = float4(-0.001994, +0.007975, -0.013671, +0.011185); w1 = float4(+0.044543, -0.339764, +0.933523, +0.636806); w2 = float2(-0.371470, +0.092867); }
    else if (g == 6u) { w0 = float4(+0.000681, -0.002723, +0.004667, -0.003819); w1 = float4(-0.015207, +0.115999, -0.318713, +0.389538); w2 = float2(+1.106103, -0.276526); }
    else              { w0 = float4(-0.000120, +0.000480, -0.000824, +0.000674); w1 = float4(+0.002684, -0.020470, +0.056243, -0.068742); w2 = float2(+0.040100, +0.989975); }
}

uint4 QuantGridFast510_Q3_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint horizDom)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        // 10x5 Q3: direct x=0..9, 1D Pinv5 along y=0..9
        [loop] for (uint gx = 0u; gx < 10u; ++gx)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
            [loop] for (uint gy = 0u; gy < 5u; ++gy)
            {
                float4 wy0, wy1; float2 wy2;
                PinvWeights56_10(5u, gy, wy0, wy1, wy2);
                float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                WriteBits4_Even2_10(pr, gy * 10u + gx, QuantW10(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    else
    {
        // 5x10 Q3: direct y=0..9, 1D Pinv5 along x=0..9
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            [loop] for (uint gx = 0u; gx < 5u; ++gx)
            {
                float4 wx0, wx1; float2 wx2;
                PinvWeights56_10(5u, gx, wx0, wx1, wx2);
                float v = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                WriteBits4_Even2_10(pr, y * 5u + gx, QuantW10(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    return pr;
}

uint4 QuantGridPinv76_Q4_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint horizDom)
{
    uint gw = (horizDom != 0u) ? 7u : 6u;
    uint gh = (horizDom != 0u) ? 6u : 7u;
    uint4 c01 = 0u, c23 = 0u, c45 = 0u; uint2 c6 = 0u;
    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint lo, hi;
        GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
        float4 r0, r1; float2 r2;
        UnpackRow10_6bit(lo, hi, r0, r1, r2);
        uint sh = ((y >= 5u) ? (y - 5u) : y) * 6u;
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            float4 wx0, wx1; float2 wx2;
            if (gw == 7u) PinvWeights7_10(gx, wx0, wx1, wx2);
            else          PinvWeights56_10(6u, gx, wx0, wx1, wx2);
            float hv = saturate(dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2));
            uint hb6 = (uint)clamp(floor(hv * 63.0 + 0.5), 0.0, 63.0) << sh;
            if (y < 5u)
            {
                if (gx == 0u) c01.x |= hb6; else if (gx == 1u) c01.z |= hb6;
                else if (gx == 2u) c23.x |= hb6; else if (gx == 3u) c23.z |= hb6;
                else if (gx == 4u) c45.x |= hb6; else if (gx == 5u) c45.z |= hb6;
                else c6.x |= hb6;
            }
            else
            {
                if (gx == 0u) c01.y |= hb6; else if (gx == 1u) c01.w |= hb6;
                else if (gx == 2u) c23.y |= hb6; else if (gx == 3u) c23.w |= hb6;
                else if (gx == 4u) c45.y |= hb6; else if (gx == 5u) c45.w |= hb6;
                else c6.y |= hb6;
            }
        }
    }
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        uint2 lh = (gx == 0u) ? c01.xy : ((gx == 1u) ? c01.zw : ((gx == 2u) ? c23.xy : ((gx == 3u) ? c23.zw : ((gx == 4u) ? c45.xy : ((gx == 5u) ? c45.zw : c6)))));
        float4 col0, col1; float2 col2;
        UnpackRow10_6bit(lh.x, lh.y, col0, col1, col2);
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1; float2 wy2;
            if (gh == 7u) PinvWeights7_10(gy, wy0, wy1, wy2);
            else          PinvWeights56_10(6u, gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            WriteBits4_Even2_10(pr, gy * gw + gx, QuantW10(saturate(v), ASTC_QUANT_4));
        }
    }
    return pr;
}

uint4 QuantGridPinv86_Q4_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint horizDom)
{
    uint gw = (horizDom != 0u) ? 8u : 6u;
    uint gh = (horizDom != 0u) ? 6u : 8u;
    uint4 c01 = 0u, c23 = 0u, c45 = 0u, c67 = 0u;
    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint lo, hi;
        GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
        float4 r0, r1; float2 r2;
        UnpackRow10_6bit(lo, hi, r0, r1, r2);
        uint sh = ((y >= 5u) ? (y - 5u) : y) * 6u;
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            float4 wx0, wx1; float2 wx2;
            if (gw == 8u) PinvWeights8_10(gx, wx0, wx1, wx2);
            else          PinvWeights56_10(6u, gx, wx0, wx1, wx2);
            float hv = saturate(dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2));
            uint hb6 = (uint)clamp(floor(hv * 63.0 + 0.5), 0.0, 63.0) << sh;
            if (y < 5u)
            {
                if (gx == 0u) c01.x |= hb6; else if (gx == 1u) c01.z |= hb6;
                else if (gx == 2u) c23.x |= hb6; else if (gx == 3u) c23.z |= hb6;
                else if (gx == 4u) c45.x |= hb6; else if (gx == 5u) c45.z |= hb6;
                else if (gx == 6u) c67.x |= hb6; else c67.z |= hb6;
            }
            else
            {
                if (gx == 0u) c01.y |= hb6; else if (gx == 1u) c01.w |= hb6;
                else if (gx == 2u) c23.y |= hb6; else if (gx == 3u) c23.w |= hb6;
                else if (gx == 4u) c45.y |= hb6; else if (gx == 5u) c45.w |= hb6;
                else if (gx == 6u) c67.y |= hb6; else c67.w |= hb6;
            }
        }
    }
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        uint2 lh = (gx == 0u) ? c01.xy : ((gx == 1u) ? c01.zw : ((gx == 2u) ? c23.xy : ((gx == 3u) ? c23.zw : ((gx == 4u) ? c45.xy : ((gx == 5u) ? c45.zw : ((gx == 6u) ? c67.xy : c67.zw))))));
        float4 col0, col1; float2 col2;
        UnpackRow10_6bit(lh.x, lh.y, col0, col1, col2);
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1; float2 wy2;
            if (gh == 8u) PinvWeights8_10(gy, wy0, wy1, wy2);
            else          PinvWeights56_10(6u, gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            WriteBits4_Even2_10(pr, gy * gw + gx, QuantW10(saturate(v), ASTC_QUANT_4));
        }
    }
    return pr;
}
#endif

void PinvWeights456_10(uint N, uint g, out float4 w0, out float4 w1, out float2 w2)
{
    if (N == 4u)
    {
        if (g == 0u)      { w0 = float4(+0.675575, +0.420193, +0.113735, -0.141647); w1 = float4(-0.087981, -0.023581, +0.030085, +0.018111); w2 = float2(+0.003742, -0.008232); }
        else if (g == 1u) { w0 = float4(-0.141647, +0.064385, +0.311624, +0.517656); w1 = float4(+0.321530, +0.086178, -0.109948, -0.066188); w2 = float2(-0.013675, +0.030085); }
        else if (g == 2u) { w0 = float4(+0.030085, -0.013675, -0.066188, -0.109948); w1 = float4(+0.086178, +0.321530, +0.517656, +0.311624); w2 = float2(+0.064385, -0.141647); }
        else              { w0 = float4(-0.008232, +0.003742, +0.018111, +0.030085); w1 = float4(-0.023581, -0.087981, -0.141647, +0.113735); w2 = float2(+0.420193, +0.675575); }
    }
    else
    {
        PinvWeights56_10(N, g, w0, w1, w2);
    }
}

uint4 QuantGridPinvDp_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 wx0, wx1; float2 wx2;
        PinvWeights456_10(gw, gx, wx0, wx1, wx2);
        float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
            if (y < 4u) SetF4_10(col0, y, rv);
            else if (y < 8u) SetF4_10(col1, y - 4u, rv);
            else if (y == 8u) col2.x = rv;
            else col2.y = rv;
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1; float2 wy2;
            PinvWeights456_10(gh, gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            WriteBits4_10(pr, (gy * gw + gx) * bpr, bpr, QuantW10(saturate(v), q));
        }
    }
    return pr;
}

uint4 QuantGridFast410_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint horizDom, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 10u; ++gx)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
            [unroll] for (uint gy = 0u; gy < 4u; ++gy)
            {
                float4 wy0, wy1; float2 wy2;
                PinvWeights456_10(4u, gy, wy0, wy1, wy2);
                float v = (dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2) - lo01) * invSpan01;
                WriteBits4_10(pr, (gy * 10u + gx) * bpr, bpr, QuantW10(saturate(v), q));
            }
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [unroll] for (uint gx = 0u; gx < 4u; ++gx)
            {
                float4 wx0, wx1; float2 wx2;
                PinvWeights456_10(4u, gx, wx0, wx1, wx2);
                float v = (dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2) - lo01) * invSpan01;
                rowBits |= QuantW10(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_10(pr, y * 4u * bpr, 4u * bpr, rowBits);
        }
    }
    return pr;
}

uint4 QuantGridFast210_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint horizDom, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    float4 w0_0 = float4(+0.353968, +0.290476, +0.226984, +0.195238);
    float4 w1_0 = float4(+0.131746, +0.068254, +0.004762, -0.026984);
    float2 w2_0 = float2(-0.090476, -0.153968);
    float4 w0_1 = float4(-0.153968, -0.090476, -0.026984, +0.004762);
    float4 w1_1 = float4(+0.068254, +0.131746, +0.195238, +0.226984);
    float2 w2_1 = float2(+0.290476, +0.353968);
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 10u; ++gx)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
            float v0 = (dot(col0, w0_0) + dot(col1, w1_0) + dot(col2, w2_0) - lo01) * invSpan01;
            float v1 = (dot(col0, w0_1) + dot(col1, w1_1) + dot(col2, w2_1) - lo01) * invSpan01;
            WriteBits4_10(pr, gx * bpr, bpr, QuantW10(saturate(v0), q));
            WriteBits4_10(pr, (10u + gx) * bpr, bpr, QuantW10(saturate(v1), q));
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            float v0 = (dot(r0, w0_0) + dot(r1, w1_0) + dot(r2, w2_0) - lo01) * invSpan01;
            float v1 = (dot(r0, w0_1) + dot(r1, w1_1) + dot(r2, w2_1) - lo01) * invSpan01;
            uint rowBits = QuantW10(saturate(v0), q) | (QuantW10(saturate(v1), q) << bpr);
            WriteBits4_10(pr, y * 2u * bpr, 2u * bpr, rowBits);
        }
    }
    return pr;
}

#if !defined(ASTC10_FAST_ONLY)
uint4 QuantGridFast310_Q8_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint horizDom)
{
    uint4 pr = 0u;
    float4 w0_0 = float4(+0.561781, +0.382021, +0.247201, +0.067440);
    float4 w1_0 = float4(-0.067380, -0.130805, -0.091123, -0.038213);
    float2 w2_0 = float2(+0.014697, +0.054380);
    float4 w0_1 = float4(-0.157260, -0.014591, +0.092410, +0.235079);
    float4 w1_1 = float4(+0.342081, +0.343869, +0.239549, +0.100456);
    float2 w2_1 = float2(-0.038637, -0.142957);
    float4 w0_2 = float4(+0.054380, +0.005046, -0.031955, -0.081289);
    float4 w1_2 = float4(-0.118290, -0.059095, +0.066698, +0.234422);
    float2 w2_2 = float2(+0.402145, +0.527938);
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 10u; ++gx)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
            float v0 = dot(col0, w0_0) + dot(col1, w1_0) + dot(col2, w2_0);
            float v1 = dot(col0, w0_1) + dot(col1, w1_1) + dot(col2, w2_1);
            float v2 = dot(col0, w0_2) + dot(col1, w1_2) + dot(col2, w2_2);
            WriteBits4_10(pr, gx * 3u, 3u, QuantW10(saturate(v0), ASTC_QUANT_8));
            WriteBits4_10(pr, (10u + gx) * 3u, 3u, QuantW10(saturate(v1), ASTC_QUANT_8));
            WriteBits4_10(pr, (20u + gx) * 3u, 3u, QuantW10(saturate(v2), ASTC_QUANT_8));
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            float v0 = dot(r0, w0_0) + dot(r1, w1_0) + dot(r2, w2_0);
            float v1 = dot(r0, w0_1) + dot(r1, w1_1) + dot(r2, w2_1);
            float v2 = dot(r0, w0_2) + dot(r1, w1_2) + dot(r2, w2_2);
            uint rowBits = QuantW10(saturate(v0), ASTC_QUANT_8)
                         | (QuantW10(saturate(v1), ASTC_QUANT_8) << 3u)
                         | (QuantW10(saturate(v2), ASTC_QUANT_8) << 6u);
            WriteBits4_10(pr, y * 9u, 9u, rowBits);
        }
    }
    return pr;
}
#endif

float BilinCoord6_10(uint g)
{
    if (g == 0u)      return 0.875;
    else if (g == 1u) return 2.25;
    else if (g == 2u) return 4.125;
    else if (g == 3u) return 5.875;
    else if (g == 4u) return 7.75;
    else              return 9.125;
}

uint PackRgb30_10(float3 cf)
{
    uint3 u = (uint3)clamp(floor(cf * 4.0 + 0.5), 0.0, 1020.0);
    return u.r | (u.g << 10u) | (u.b << 20u);
}

float3 UnpackRgb30_10(uint pk)
{
    return float3((float)(pk & 1023u), (float)((pk >> 10u) & 1023u), (float)((pk >> 20u) & 1023u)) * 0.25;
}

void SetRow6_Rgb30_10(
    inout uint4 c0, inout uint4 c1, inout uint4 c2, inout uint4 c3, inout uint4 c4,
    inout uint4 c5, inout uint4 c6, inout uint4 c7, inout uint4 c8,
    uint y, uint p0, uint p1, uint p2, uint p3, uint p4, uint p5)
{
    if (y == 0u)      { c0 = uint4(p0, p1, p2, p3); c1.x = p4; c1.y = p5; }
    else if (y == 1u) { c1.z = p0; c1.w = p1; c2 = uint4(p2, p3, p4, p5); }
    else if (y == 2u) { c3 = uint4(p0, p1, p2, p3); c4.x = p4; c4.y = p5; }
    else if (y == 3u) { c4.z = p0; c4.w = p1; c5 = uint4(p2, p3, p4, p5); }
    else if (y == 4u) { c6 = uint4(p0, p1, p2, p3); c7.x = p4; c7.y = p5; }
    else              { c7.z = p0; c7.w = p1; c8 = uint4(p2, p3, p4, p5); }
}

void UnpackRow6_Rgb30_10(
    uint4 c0, uint4 c1, uint4 c2, uint4 c3, uint4 c4,
    uint4 c5, uint4 c6, uint4 c7, uint4 c8,
    uint y, out float3 s0, out float3 s1, out float3 s2, out float3 s3, out float3 s4, out float3 s5)
{
    uint4 a; uint2 b;
    if (y == 0u)      { a = c0; b = c1.xy; }
    else if (y == 1u) { a = uint4(c1.zw, c2.xy); b = c2.zw; }
    else if (y == 2u) { a = c3; b = c4.xy; }
    else if (y == 3u) { a = uint4(c4.zw, c5.xy); b = c5.zw; }
    else if (y == 4u) { a = c6; b = c7.xy; }
    else              { a = uint4(c7.zw, c8.xy); b = c8.zw; }
    s0 = UnpackRgb30_10(a.x); s1 = UnpackRgb30_10(a.y); s2 = UnpackRgb30_10(a.z);
    s3 = UnpackRgb30_10(a.w); s4 = UnpackRgb30_10(b.x); s5 = UnpackRgb30_10(b.y);
}

void SetRow6_16bit_10(inout uint4 q0, inout uint4 q1, inout uint4 q2, inout uint4 q3, inout uint4 q4, uint y, uint w01, uint w23, uint w45)
{
    if (y == 0u)      { q0.x = w01; q0.y = w23; q0.z = w45; }
    else if (y == 1u) { q0.w = w01; q1.x = w23; q1.y = w45; }
    else if (y == 2u) { q1.z = w01; q1.w = w23; q2.x = w45; }
    else if (y == 3u) { q2.y = w01; q2.z = w23; q2.w = w45; }
    else if (y == 4u) { q3.x = w01; q3.y = w23; q3.z = w45; }
    else              { q3.w = w01; q4.x = w23; q4.y = w45; q4.z = 0u; q4.w = 0u; }
}

void UnpackRow6_16bit_10(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, uint y, out float4 v03, out float2 v45)
{
    uint w01, w23, w45;
    if (y == 0u)      { w01 = q0.x; w23 = q0.y; w45 = q0.z; }
    else if (y == 1u) { w01 = q0.w; w23 = q1.x; w45 = q1.y; }
    else if (y == 2u) { w01 = q1.z; w23 = q1.w; w45 = q2.x; }
    else if (y == 3u) { w01 = q2.y; w23 = q2.z; w45 = q2.w; }
    else if (y == 4u) { w01 = q3.x; w23 = q3.y; w45 = q3.z; }
    else              { w01 = q3.w; w23 = q4.x; w45 = q4.y; }
    v03 = float4((float)(w01 & 0xFFFFu), (float)(w01 >> 16u), (float)(w23 & 0xFFFFu), (float)(w23 >> 16u)) * (1.0 / 65535.0);
    v45 = float2((float)(w45 & 0xFFFFu), (float)(w45 >> 16u)) * (1.0 / 65535.0);
}

void SetRow6_8bitU4_10(inout uint4 a, inout uint4 b, inout uint4 c, uint y, uint w03, uint w45)
{
    if (y == 0u)      { a.x = w03; b.z = w45; }
    else if (y == 1u) { a.y = w03; b.w = w45; }
    else if (y == 2u) { a.z = w03; c.x = w45; }
    else if (y == 3u) { a.w = w03; c.y = w45; }
    else if (y == 4u) { b.x = w03; c.z = w45; }
    else              { b.y = w03; c.w = w45; }
}

void UnpackRow6_8bitU4_10(uint4 a, uint4 b, uint4 c, uint y, out float4 v03, out float2 v45)
{
    uint w03 = (y < 4u) ? PickU4_10(a, y) : ((y == 4u) ? b.x : b.y);
    uint w45 = (y == 0u) ? b.z : ((y == 1u) ? b.w : PickU4_10(c, y - 2u));
    v03 = float4((float)(w03 & 255u), (float)((w03 >> 8u) & 255u), (float)((w03 >> 16u) & 255u), (float)(w03 >> 24u)) * (1.0 / 255.0);
    v45 = float2((float)(w45 & 255u), (float)((w45 >> 8u) & 255u)) * (1.0 / 255.0);
}

float DotM6_N_10(uint N, uint g, float4 v03, float2 v45)
{
    uint rev = 0u;
    uint idx = g;
    if (g * 2u >= N)
    {
        rev = 1u;
        idx = N - 1u - g;
    }
    float4 a = (rev != 0u) ? float4(v45.y, v45.x, v03.w, v03.z) : v03;
    float2 b = (rev != 0u) ? float2(v03.y, v03.x) : v45;
    float4 w0; float2 w1;
    if (N == 6u)
    {
        if (idx == 0u)      { w0 = float4( 1.28734, -0.33107,  0.04725, -0.01043); w1 = float2( 0.00082,  0.00048); }
        else if (idx == 1u) { w0 = float4(-0.14118,  1.29670, -0.18705,  0.04294); w1 = float2(-0.00273, -0.00256); }
        else                { w0 = float4( 0.00583, -0.19718,  1.44350, -0.29306); w1 = float2( 0.03323,  0.00475); }
    }
    else if (N == 4u)
    {
        if (idx == 0u)      { w0 = float4( 1.07098,  0.11594, -0.22487,  0.01515); w1 = float2( 0.03610, -0.01341); }
        else                { w0 = float4(-0.21442,  0.52801,  0.82425, -0.05580); w1 = float2(-0.13185,  0.04901); }
    }
    else if (N == 2u)
    {
        w0 = float4(0.56202, 0.33703, 0.31921, 0.05797); w1 = float2(-0.03852, -0.23824);
    }
    else if (N == 5u)
    {
        if (idx == 0u)      { w0 = float4( 1.25583, -0.21247, -0.11564,  0.12335); w1 = float2(-0.07097,  0.01990); }
        else if (idx == 1u) { w0 = float4(-0.34939,  1.24614,  0.27531, -0.29367); w1 = float2( 0.16897, -0.04738); }
        else                { w0 = float4( 0.12635, -0.45066,  0.82431,  0.82431); w1 = float2(-0.45066,  0.12635); }
    }
    else
    {
        if (idx == 0u)      { w0 = float4( 1.22708, -0.27816,  0.03791, -0.00687); w1 = float2( 0.00113, -0.00020); }
        else if (idx == 1u) { w0 = float4( 0.62153,  0.46360, -0.06318,  0.01145); w1 = float2(-0.00189,  0.00033); }
        else if (idx == 2u) { w0 = float4(-0.20718,  1.17880,  0.02106, -0.00382); w1 = float2( 0.00063, -0.00011); }
        else if (idx == 3u) { w0 = float4(-0.05178,  0.29463,  0.88349, -0.16011); w1 = float2( 0.02645, -0.00465); }
        else                { w0 = float4( 0.03107, -0.17678,  1.06990,  0.09606); w1 = float2(-0.01587,  0.00279); }
    }
    return dot(a, w0) + dot(b, w1);
}

uint4 QuantGridBilin6Rows_10(
    float4 r0_03, float2 r0_45, float4 r1_03, float2 r1_45, float4 r2_03, float2 r2_45,
    float4 r3_03, float2 r3_45, float4 r4_03, float2 r4_45, float4 r5_03, float2 r5_45,
    uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col03 = float4(
            DotM6_N_10(gw, gx, r0_03, r0_45),
            DotM6_N_10(gw, gx, r1_03, r1_45),
            DotM6_N_10(gw, gx, r2_03, r2_45),
            DotM6_N_10(gw, gx, r3_03, r3_45));
        float2 col45 = float2(
            DotM6_N_10(gw, gx, r4_03, r4_45),
            DotM6_N_10(gw, gx, r5_03, r5_45));
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v = (DotM6_N_10(gh, gy, col03, col45) - lo01) * invSpan01;
            WriteBits4_10(pr, (gy * gw + gx) * bpr, bpr, QuantW10(saturate(v), q));
        }
    }
    return pr;
}

uint4 QuantGridBilin6_16_10(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 0u, r0_03, r0_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 1u, r1_03, r1_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 2u, r2_03, r2_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 3u, r3_03, r3_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 4u, r4_03, r4_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 5u, r5_03, r5_45);
    return QuantGridBilin6Rows_10(r0_03, r0_45, r1_03, r1_45, r2_03, r2_45, r3_03, r3_45, r4_03, r4_45, r5_03, r5_45, gw, gh, q, bpr, lo01, invSpan01);
}

float DotM6_4_10(uint g, float4 v03, float2 v45)
{
    float4 a = (g >= 2u) ? float4(v45.y, v45.x, v03.w, v03.z) : v03;
    float2 b = (g >= 2u) ? float2(v03.y, v03.x) : v45;
    uint idx = (g >= 2u) ? (3u - g) : g;
    float4 w0 = (idx == 0u) ? float4( 1.07098,  0.11594, -0.22487,  0.01515)
                            : float4(-0.21442,  0.52801,  0.82425, -0.05580);
    float2 w1 = (idx == 0u) ? float2( 0.03610, -0.01341)
                            : float2(-0.13185,  0.04901);
    return dot(a, w0) + dot(b, w1);
}

float DotM6_6_10(uint g, float4 v03, float2 v45)
{
    float4 a = (g >= 3u) ? float4(v45.y, v45.x, v03.w, v03.z) : v03;
    float2 b = (g >= 3u) ? float2(v03.y, v03.x) : v45;
    uint idx = (g >= 3u) ? (5u - g) : g;
    float4 w0 = (idx == 0u) ? float4( 1.28734, -0.33107,  0.04725, -0.01043)
              : ((idx == 1u) ? float4(-0.14118,  1.29670, -0.18705,  0.04294)
                             : float4( 0.00583, -0.19718,  1.44350, -0.29306));
    float2 w1 = (idx == 0u) ? float2( 0.00082,  0.00048)
              : ((idx == 1u) ? float2(-0.00273, -0.00256)
                             : float2( 0.03323,  0.00475));
    return dot(a, w0) + dot(b, w1);
}

uint4 QuantGridBilin6Rows_4x4_10(
    float4 r0_03, float2 r0_45, float4 r1_03, float2 r1_45, float4 r2_03, float2 r2_45,
    float4 r3_03, float2 r3_45, float4 r4_03, float2 r4_45, float4 r5_03, float2 r5_45,
    uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < 4u; ++gx)
    {
        float4 col03 = float4(
            DotM6_4_10(gx, r0_03, r0_45),
            DotM6_4_10(gx, r1_03, r1_45),
            DotM6_4_10(gx, r2_03, r2_45),
            DotM6_4_10(gx, r3_03, r3_45));
        float2 col45 = float2(
            DotM6_4_10(gx, r4_03, r4_45),
            DotM6_4_10(gx, r5_03, r5_45));
        [loop] for (uint gy = 0u; gy < 4u; ++gy)
        {
            uint qw = QuantW10(saturate((DotM6_4_10(gy, col03, col45) - lo01) * invSpan01), q);
            uint bp = ((gy << 2u) + gx) * bpr;
            if (bp < 32u)
            {
                pr.x |= qw << bp;
                if (bp + bpr > 32u) pr.y |= qw >> (32u - bp);
            }
            else
            {
                pr.y |= qw << (bp - 32u);
            }
        }
    }
    return pr;
}

uint4 QuantGridBilin6Rows_6x6_Q4_10(
    float4 r0_03, float2 r0_45, float4 r1_03, float2 r1_45, float4 r2_03, float2 r2_45,
    float4 r3_03, float2 r3_45, float4 r4_03, float2 r4_45, float4 r5_03, float2 r5_45,
    float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < 6u; ++gx)
    {
        float4 col03 = float4(
            DotM6_6_10(gx, r0_03, r0_45),
            DotM6_6_10(gx, r1_03, r1_45),
            DotM6_6_10(gx, r2_03, r2_45),
            DotM6_6_10(gx, r3_03, r3_45));
        float2 col45 = float2(
            DotM6_6_10(gx, r4_03, r4_45),
            DotM6_6_10(gx, r5_03, r5_45));
        [loop] for (uint gy = 0u; gy < 6u; ++gy)
        {
            uint qw = QuantW10(saturate((DotM6_6_10(gy, col03, col45) - lo01) * invSpan01), ASTC_QUANT_4);
            uint bp = (gy * 6u + gx) << 1u;
            if (bp < 32u)      pr.x |= qw << bp;
            else if (bp < 64u) pr.y |= qw << (bp - 32u);
            else               pr.z |= qw << (bp - 64u);
        }
    }
    return pr;
}

uint4 QuantGridBilin6_16_4x4_10(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, uint q, uint bpr, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 0u, r0_03, r0_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 1u, r1_03, r1_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 2u, r2_03, r2_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 3u, r3_03, r3_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 4u, r4_03, r4_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 5u, r5_03, r5_45);
    return QuantGridBilin6Rows_4x4_10(r0_03, r0_45, r1_03, r1_45, r2_03, r2_45, r3_03, r3_45, r4_03, r4_45, r5_03, r5_45, q, bpr, lo01, invSpan01);
}

uint4 QuantGridBilin6_16_6x6_Q4_10(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 0u, r0_03, r0_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 1u, r1_03, r1_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 2u, r2_03, r2_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 3u, r3_03, r3_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 4u, r4_03, r4_45);
    UnpackRow6_16bit_10(q0, q1, q2, q3, q4, 5u, r5_03, r5_45);
    return QuantGridBilin6Rows_6x6_Q4_10(r0_03, r0_45, r1_03, r1_45, r2_03, r2_45, r3_03, r3_45, r4_03, r4_45, r5_03, r5_45, lo01, invSpan01);
}

uint4 QuantGridBilin6_8_10(uint4 a, uint4 b, uint4 c, uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_8bitU4_10(a, b, c, 0u, r0_03, r0_45);
    UnpackRow6_8bitU4_10(a, b, c, 1u, r1_03, r1_45);
    UnpackRow6_8bitU4_10(a, b, c, 2u, r2_03, r2_45);
    UnpackRow6_8bitU4_10(a, b, c, 3u, r3_03, r3_45);
    UnpackRow6_8bitU4_10(a, b, c, 4u, r4_03, r4_45);
    UnpackRow6_8bitU4_10(a, b, c, 5u, r5_03, r5_45);
    return QuantGridBilin6Rows_10(r0_03, r0_45, r1_03, r1_45, r2_03, r2_45, r3_03, r3_45, r4_03, r4_45, r5_03, r5_45, gw, gh, q, bpr, lo01, invSpan01);
}

void PinvWeightsP2_10(uint N, uint g, out float4 w0, out float4 w1, out float2 w2)
{
    if (N == 8u)
    {
        if (g == 0u)      { w0 = float4(+0.989975, +0.040100, -0.068742, +0.056243); w1 = float4(-0.020470, +0.002684, +0.000674, -0.000824); w2 = float2(+0.000480, -0.000120); }
        else if (g == 1u) { w0 = float4(-0.276526, +1.106103, +0.389538, -0.318713); w1 = float4(+0.115999, -0.015207, -0.003819, +0.004667); w2 = float2(-0.002723, +0.000681); }
        else if (g == 2u) { w0 = float4(+0.092867, -0.371470, +0.636806, +0.933523); w1 = float4(-0.339764, +0.044543, +0.011185, -0.013671); w2 = float2(+0.007975, -0.001994); }
        else if (g == 3u) { w0 = float4(-0.024329, +0.097317, -0.166830, +0.136497); w1 = float4(+1.114990, -0.146175, -0.036707, +0.044864); w2 = float2(-0.026171, +0.006543); }
        else if (g == 4u) { w0 = float4(+0.006543, -0.026171, +0.044864, -0.036707); w1 = float4(-0.146175, +1.114990, +0.136497, -0.166830); w2 = float2(+0.097317, -0.024329); }
        else if (g == 5u) { w0 = float4(-0.001994, +0.007975, -0.013671, +0.011185); w1 = float4(+0.044543, -0.339764, +0.933523, +0.636806); w2 = float2(-0.371470, +0.092867); }
        else if (g == 6u) { w0 = float4(+0.000681, -0.002723, +0.004667, -0.003819); w1 = float4(-0.015207, +0.115999, -0.318713, +0.389538); w2 = float2(+1.106103, -0.276526); }
        else              { w0 = float4(-0.000120, +0.000480, -0.000824, +0.000674); w1 = float4(+0.002684, -0.020470, +0.056243, -0.068742); w2 = float2(+0.040100, +0.989975); }
    }
    else if (N == 3u)
    {
        if (g == 0u)      { w0 = float4(+0.561781, +0.382021, +0.247201, +0.067440); w1 = float4(-0.067380, -0.130805, -0.091123, -0.038213); w2 = float2(+0.014697, +0.054380); }
        else if (g == 1u) { w0 = float4(-0.157260, -0.014591, +0.092410, +0.235079); w1 = float4(+0.342081, +0.343869, +0.239549, +0.100456); w2 = float2(-0.038637, -0.142957); }
        else              { w0 = float4(+0.054380, +0.005046, -0.031955, -0.081289); w1 = float4(-0.118290, -0.059095, +0.066698, +0.234422); w2 = float2(+0.402145, +0.527938); }
    }
    else
    {
        PinvWeights456_10(N, g, w0, w1, w2);
    }
}

uint4 QuantGridPinvP2_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    if (gh == 10u && gw < 10u)
    {
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [loop] for (uint gx = 0u; gx < gw; ++gx)
            {
                float4 wx0, wx1; float2 wx2;
                PinvWeightsP2_10(gw, gx, wx0, wx1, wx2);
                float v = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                rowBits |= QuantW10(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_10(pr, y * gw * bpr, gw * bpr, rowBits);
        }
        return pr;
    }
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
        if (gw == 10u)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        else
        {
            float4 wx0, wx1; float2 wx2;
            PinvWeightsP2_10(gw, gx, wx0, wx1, wx2);
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float4 r0, r1; float2 r2;
                UnpackRow10_6bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 10u)
            {
                v = (gy < 4u) ? PickF4_10(col0, gy) : ((gy < 8u) ? PickF4_10(col1, gy - 4u) : ((gy == 8u) ? col2.x : col2.y));
            }
            else
            {
                float4 wy0, wy1; float2 wy2;
                PinvWeightsP2_10(gh, gy, wy0, wy1, wy2);
                v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            }
            WriteBits4_10(pr, (gy * gw + gx) * bpr, bpr, QuantW10(saturate(v), q));
        }
    }
    return pr;
}

void PinvWeights6_10(uint g, out float4 w0, out float4 w1, out float2 w2)
{
    if (g == 0u)      { w0 = float4(+0.881097, +0.271779, -0.168531, -0.017314); w1 = float4(+0.044952, -0.003970, -0.012121, +0.002561); w2 = float2(+0.002750, -0.001203); }
    else if (g == 1u) { w0 = float4(-0.202135, +0.462023, +0.815906, +0.083823); w1 = float4(-0.217626, +0.019218, +0.058679, -0.012399); w2 = float2(-0.013311, +0.005824); }
    else if (g == 2u) { w0 = float4(+0.066695, -0.152447, -0.142000, +0.672005); w1 = float4(+0.757724, -0.066914, -0.204306, +0.043172); w2 = float2(+0.046347, -0.020277); }
    else if (g == 3u) { w0 = float4(-0.020277, +0.046347, +0.043172, -0.204306); w1 = float4(-0.006716, +0.747206, +0.596858, -0.126121); w2 = float2(-0.135399, +0.059237); }
    else if (g == 4u) { w0 = float4(+0.005824, -0.013311, -0.012399, +0.058679); w1 = float4(+0.001929, -0.214605, +0.105405, +0.811345); w2 = float2(+0.457127, -0.199993); }
    else              { w0 = float4(-0.001203, +0.002750, +0.002561, -0.012121); w1 = float4(-0.000398, +0.044328, -0.021772, -0.167589); w2 = float2(+0.272790, +0.880654); }
}

uint4 QuantGridFast6_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    if (gh == 10u)
    {
        [loop] for (uint y = 0u; y < 10u; ++y)
        {
            uint lo, hi;
            GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
            float4 r0, r1; float2 r2;
            UnpackRow10_6bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [unroll] for (uint gx = 0u; gx < 6u; ++gx)
            {
                float4 wx0, wx1; float2 wx2;
                PinvWeights6_10(gx, wx0, wx1, wx2);
                float v = (dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2) - lo01) * invSpan01;
                rowBits |= QuantW10(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_10(pr, y * 6u * bpr, 6u * bpr, rowBits);
        }
        return pr;
    }
    if (gw == 10u)
    {
        [loop] for (uint gx = 0u; gx < 10u; ++gx)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
            [loop] for (uint gy = 0u; gy < 6u; ++gy)
            {
                float4 wy0, wy1; float2 wy2;
                PinvWeights6_10(gy, wy0, wy1, wy2);
                float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                WriteBits4_10(pr, (gy * 10u + gx) * bpr, bpr, QuantW10(saturate((v - lo01) * invSpan01), q));
            }
        }
        return pr;
    }
    uint4 c01 = 0u, c23 = 0u, c45 = 0u;
    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint lo, hi;
        GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
        float4 r0, r1; float2 r2;
        UnpackRow10_6bit(lo, hi, r0, r1, r2);
        uint sh = ((y >= 5u) ? (y - 5u) : y) * 6u;
        [unroll] for (uint gx = 0u; gx < 6u; ++gx)
        {
            float4 wx0, wx1; float2 wx2;
            PinvWeights6_10(gx, wx0, wx1, wx2);
            float hv = saturate((dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2) - lo01) * invSpan01);
            uint hb6 = (uint)clamp(floor(hv * 63.0 + 0.5), 0.0, 63.0) << sh;
            if (y < 5u)
            {
                if (gx == 0u) c01.x |= hb6; else if (gx == 1u) c01.z |= hb6;
                else if (gx == 2u) c23.x |= hb6; else if (gx == 3u) c23.z |= hb6;
                else if (gx == 4u) c45.x |= hb6; else c45.z |= hb6;
            }
            else
            {
                if (gx == 0u) c01.y |= hb6; else if (gx == 1u) c01.w |= hb6;
                else if (gx == 2u) c23.y |= hb6; else if (gx == 3u) c23.w |= hb6;
                else if (gx == 4u) c45.y |= hb6; else c45.w |= hb6;
            }
        }
    }
    [loop] for (uint gx = 0u; gx < 6u; ++gx)
    {
        uint2 lh = (gx == 0u) ? c01.xy : ((gx == 1u) ? c01.zw : ((gx == 2u) ? c23.xy : ((gx == 3u) ? c23.zw : ((gx == 4u) ? c45.xy : c45.zw))));
        float4 col0, col1; float2 col2;
        UnpackRow10_6bit(lh.x, lh.y, col0, col1, col2);
        [loop] for (uint gy = 0u; gy < 6u; ++gy)
        {
            float4 wy0, wy1; float2 wy2;
            PinvWeights6_10(gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            WriteBits4_10(pr, (gy * 6u + gx) * bpr, bpr, QuantW10(saturate(v), q));
        }
    }
    return pr;
}

uint2 QuantGridPinvQ2_10(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint gw, uint gh)
{
    uint2 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0, col1 = 0.0; float2 col2 = 0.0;
        if (gw == 10u)
        {
            uint useHi = (gx >= 5u) ? 1u : 0u;
            uint sh = ((gx >= 5u) ? (gx - 5u) : gx) * 6u;
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 63u) * (1.0 / 63.0);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        else
        {
            float4 wx0, wx1; float2 wx2;
            PinvWeightsP2_10(gw, gx, wx0, wx1, wx2);
            [loop] for (uint y = 0u; y < 10u; ++y)
            {
                uint lo, hi;
                GetRow10_6bit(t0, t1, t2, t3, t4, y, lo, hi);
                float4 r0, r1; float2 r2;
                UnpackRow10_6bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u) SetF4_10(col0, y, rv);
                else if (y < 8u) SetF4_10(col1, y - 4u, rv);
                else if (y == 8u) col2.x = rv;
                else col2.y = rv;
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 10u)
            {
                v = (gy < 4u) ? PickF4_10(col0, gy) : ((gy < 8u) ? PickF4_10(col1, gy - 4u) : ((gy == 8u) ? col2.x : col2.y));
            }
            else
            {
                float4 wy0, wy1; float2 wy2;
                PinvWeightsP2_10(gh, gy, wy0, wy1, wy2);
                v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            }
            if (v >= 0.5)
            {
                uint idx = gy * gw + gx;
                if (idx < 32u) pr.x |= 1u << idx;
                else           pr.y |= 1u << (idx - 32u);
            }
        }
    }
    return pr;
}

void ProjectRefit1P_Norm10(
    uint2 origin, uint2 last, uint gw, uint gh, uint q, uint bpr,
    float2 e0, float2 e1,
    out uint4 pr, out float2 ne0, out float2 ne1, out LsStatsNorm10 st)
{
    float2 dv = e1 - e0;
    float dd = dot(dv, dv);
    float2 proj = (dd > 1e-4) ? (dv / dd) : float2(0.0, 0.0);

    uint4 t0 = 0u, t1 = 0u, t2 = 0u, t3 = 0u, t4 = 0u;
    [loop] for (uint py = 0u; py < 10u; ++py)
    {
        uint lo = 0u, hi = 0u;
        [unroll] for (uint px = 0u; px < 10u; ++px)
        {
            float2 c = (float2)LoadPxNorm10(origin, last, px, py);
            uint b6 = (uint)clamp(floor(saturate(dot(c - e0, proj)) * 63.0 + 0.5), 0.0, 63.0);
            if (px < 5u) lo |= b6 << (px * 6u); else hi |= b6 << ((px - 5u) * 6u);
        }
        SetRow10_6bit(t0, t1, t2, t3, t4, py, lo, hi);
    }
    pr = QuantGridPinv_10(t0, t1, t2, t3, t4, gw, gh, q, bpr);

    uint isMed = (_AstcQuality == 1u) ? 1u : 0u;
    uint xStep = (isMed != 0u) ? 2u : 1u;
    float nPx = (isMed != 0u) ? 50.0 : 100.0;
    float invNPx = (isMed != 0u) ? 0.02 : 0.01;
    float sw = 0.0, sw2 = 0.0;
    float2 sp = 0.0, swp = 0.0, sp2 = 0.0;
    [loop] for (uint y = 0u; y < 10u; ++y)
    {
        uint gt = (gh == 10u) ? (y << 4u) : GsCoord10(y, gh);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gh - 1u);
        uint r0Base = jt * gw, r1Base = jt1 * gw;
        uint xStart = (isMed != 0u) ? (y & 1u) : 0u;
        [loop] for (uint x = xStart; x < 10u; x += xStep)
        {
            float wf = (float)EvalUpsample1P_Row10(pr, bpr, q, gw, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float2 dp = (float2)LoadPxNorm10(origin, last, x, y) - e0;
            sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
        }
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
    ne0 = e0; ne1 = e1;
    float dt = nPx * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float2 d = (nPx * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) * invNPx, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

#endif

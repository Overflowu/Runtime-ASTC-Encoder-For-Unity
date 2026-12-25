#ifndef ASTC_GPU_TWELVE_TILE_HLSL
#define ASTC_GPU_TWELVE_TILE_HLSL

#define BLOCK_X 12
#define BLOCK_Y 12
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK
#include "AstcGpuBise.hlsl"

// Zero-LDS L1-cached 12x12 LDR helpers + GLES3-safe bit packing (0x40000000u normal-float PHIs, no countbits->uint).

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

#define ENQUEUE_TWELVE_TILE(Q, TILE) \
    { \
        uint _qSlot; \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, (TILE).x | ((TILE).y << 16u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }

uint _AstcSrcWidth, _AstcSrcHeight, _AstcMipLevel;
uint _AstcBlockCountX, _AstcBlockCountY, _AstcMode, _AstcIsSRGB, _AstcUseAlphaWeight, _AstcQuality, _AstcPassParam;

#if defined(ASTC12_SRGB)
float3 ToSrgbFloat255_12(float3 input)
{
    float3 x  = saturate(input);
    float3 h  = sqrt(x);
    float3 q  = sqrt(h);
    float3 hi = -0.06559687 + q * (0.20330157 + h * -0.31662347) + h * 1.10464239 + x * 0.07431787;
    float3 s  = (x <= 0.0031308) ? (x * 12.92) : hi;
    return saturate(s) * 255.0;
}

float3 ToSrgbBytesTile12(float3 input)
{
    return floor(ToSrgbFloat255_12(input) + 0.5);
}

float3 FastSrgb01_Tile12(float3 lin)
{
    float3 x = saturate(lin);
    float3 s = sqrt(x);
    return saturate(1.1389779 * s - 0.13923605 * x);
}

float3 ApproxSrgbToExactBytes_Tile12(float3 s01)
{
    float3 u = saturate((sqrt(max(1.29727065 - 0.55694420 * saturate(s01), 0.0)) - 1.1389779) * (-3.5910239));
    return ToSrgbBytesTile12(u * u);
}
#endif

uint3 LoadPxRgb12(uint2 origin, uint2 last, uint x, uint y)
{
    float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rgb);
#if defined(ASTC12_SRGB)
    return (uint3)ToSrgbBytesTile12(raw);
#else
    return (uint3)floor(raw * 255.0 + 0.5);
#endif
}

uint4 LoadPxRgba12(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC12_SRGB)
    uint3 rgb = (uint3)ToSrgbBytesTile12(raw.rgb);
#else
    uint3 rgb = (uint3)floor(raw.rgb * 255.0 + 0.5);
#endif
    uint a = (uint)floor(raw.a * 255.0 + 0.5);
    return uint4(rgb, a);
}

uint2 LoadPxNorm12(uint2 origin, uint2 last, uint x, uint y)
{
    float2 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rg);
    uint2 rg = (uint2)floor(raw * 255.0 + 0.5);
    return uint2(rg.y, rg.x); // .x = L (G), .y = A (R)
}

float4 LoadPxRgbaF12(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC12_SRGB)
    float3 rgb = ToSrgbBytesTile12(raw.rgb);
#else
    float3 rgb = floor(raw.rgb * 255.0 + 0.5);
#endif
    return float4(rgb, floor(raw.a * 255.0 + 0.5));
}

float3 LoadPxRgbProj12(uint2 origin, uint2 last, uint x, uint y)
{
    float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rgb);
#if defined(ASTC12_SRGB)
    return FastSrgb01_Tile12(raw) * 255.0;
#else
    return floor(raw * 255.0 + 0.5);
#endif
}

float4 LoadPxRgbaProj12(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC12_SRGB)
    float3 rgb = FastSrgb01_Tile12(raw.rgb) * 255.0;
#else
    float3 rgb = floor(raw.rgb * 255.0 + 0.5);
#endif
    return float4(rgb, floor(raw.a * 255.0 + 0.5));
}

float PickF3_12(float3 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : v.z); }
float PickF4_12(float4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
uint PickU4_12(uint4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
void SetF3_12(inout float3 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else v.z = val; }
void SetF4_12(inout float4 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else if (i == 2u) v.z = val; else v.w = val; }

struct LsStatsRgb12  { float sp2; float3 sp; float3 swp; float sw; float sw2; };
struct LsStatsRgba12 { float4 sp2; float4 sp; float4 swp; float sw; float sw2; };
struct LsStatsNorm12 { float2 sp2; float2 sp; float2 swp; float sw; float sw2; };

uint EvalLsSseRgb12(LsStatsRgb12 st, float nTot, float3 e0, uint3 u0, uint3 u1, uint fl)
{
    uint3 a0 = (fl != 0u) ? u1 : u0;
    uint3 a1 = (fl != 0u) ? u0 : u1;
    float3 da = (float3)a0 - e0;
    float3 dd = (float3)a1 - (float3)a0;
    float sseF = st.sp2 - 2.0 * (dot(da, st.sp) + dot(dd, st.swp))
               + nTot * dot(da, da) + 2.0 * dot(da, dd) * st.sw + dot(dd, dd) * st.sw2;
    return (uint)max(0.0, floor(sseF + 0.5));
}

uint EvalLsSseRgba12_W(LsStatsRgba12 st, float nTot, float4 e0, uint4 u0, uint4 u1, uint fl, float alphaW)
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

uint EvalLsSseNorm12(LsStatsNorm12 st, float nTot, float2 e0, uint2 u0, uint2 u1)
{
    float2 da = (float2)u0 - e0;
    float2 dd = (float2)u1 - (float2)u0;
    float2 ch = st.sp2 - 2.0 * (da * st.sp + dd * st.swp)
              + nTot * da * da + 2.0 * da * dd * st.sw + dd * dd * st.sw2;
    return (uint)max(0.0, floor(ch.x + ch.y + 0.5));
}

uint EvalLsSseDpRgba12_W(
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

uint EvalLsSseDpNorm12(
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

uint ReadBits4_12(uint4 buf, uint bitPos, uint numBits)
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

void WriteBits4_12(inout uint4 buf, uint bitPos, uint numBits, uint val)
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

uint4 MaskBits4_12(uint4 r, uint totalBits)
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

uint4 InvertBits4_12(uint4 v, uint totalBits)
{
    return MaskBits4_12(~v, totalBits);
}

uint4 PackW_Pow2_12(uint4 pr, uint totalBits, uint flip)
{
    return (flip != 0u) ? InvertBits4_12(pr, totalBits) : MaskBits4_12(pr, totalBits);
}

uint MapQ6RankToCode12(uint rk)
{
    return (rk == 0u) ? 0u : ((rk == 1u) ? 2u : ((rk == 2u) ? 4u : ((rk == 3u) ? 5u : ((rk == 4u) ? 3u : 1u))));
}

uint4 PackW_Trits_12(uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    uint maxK = (isQ6 != 0u) ? 5u : 2u;
    uint b = (isQ6 != 0u) ? 1u : 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint k0 = ReadBits4_12(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_12(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_12(pr, (i + 2u) * bpr, bpr) : 0u;
        uint k3 = (i + 3u < total) ? ReadBits4_12(pr, (i + 3u) * bpr, bpr) : 0u;
        uint k4 = (i + 4u < total) ? ReadBits4_12(pr, (i + 4u) * bpr, bpr) : 0u;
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
            k0 = MapQ6RankToCode12(k0);
            if (i + 1u < total) k1 = MapQ6RankToCode12(k1);
            if (i + 2u < total) k2 = MapQ6RankToCode12(k2);
            if (i + 3u < total) k3 = MapQ6RankToCode12(k3);
            if (i + 4u < total) k4 = MapQ6RankToCode12(k4);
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
            if (b != 0u) { WriteBits4_12(outW, bitPos, 1u, kj & 1u); bitPos += 1u; }
            WriteBits4_12(outW, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
    return outW;
}

uint4 PackW_Quints_12(uint4 pr, uint bpr, uint total, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint k0 = ReadBits4_12(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_12(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_12(pr, (i + 2u) * bpr, bpr) : 0u;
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
            WriteBits4_12(outW, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
    return outW;
}

// ---------- Endpoint quantizers and BISE endpoint packers ----------

uint PickEpByte12(uint4 ep0, uint2 ep1, uint idx)
{
    uint w = (idx < 4u) ? ep0.x : ((idx < 8u) ? ep0.y : ((idx < 12u) ? ep0.z : ((idx < 16u) ? ep0.w : ((idx < 20u) ? ep1.x : ep1.y))));
    return (w >> ((idx & 3u) * 8u)) & 255u;
}

void StoreEpByte12(inout uint4 ep0, inout uint2 ep1, uint idx, uint val)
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

void PackEpPow2_12(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (b == 8u) ? 255u : ((1u << b) - 1u);
    [loop] for (uint i = 0u; i < epCnt; ++i)
    {
        WriteBits4_12(hdr, bitPos, b, PickEpByte12(ep0, ep1, i) & lowMask);
        bitPos += b;
    }
}

void PackEpTrit_12(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 5u)
    {
        uint s0 = PickEpByte12(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte12(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte12(ep0, ep1, i + 2u) : 0u;
        uint s3 = (i + 3u < epCnt) ? PickEpByte12(ep0, ep1, i + 3u) : 0u;
        uint s4 = (i + 4u < epCnt) ? PickEpByte12(ep0, ep1, i + 4u) : 0u;
        uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, s4 >> b);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : ((j == 2u) ? s2 : ((j == 3u) ? s3 : s4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            WriteBits4_12(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteBits4_12(hdr, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
}

void PackEpQuint_12(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 3u)
    {
        uint s0 = PickEpByte12(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte12(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte12(ep0, ep1, i + 2u) : 0u;
        uint Q = AstcPack3Quints(s0 >> b, s1 >> b, s2 >> b);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : s2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            WriteBits4_12(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteBits4_12(hdr, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
}

uint QuantPow2Byte12(float c, uint b, out uint uq)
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

uint QuantCodeFast4_12(uint inp, uint R, uint b, uint isTrit, out uint uq)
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

void QuantRgbPow2_12(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 c0, c1;
    c0.r = QuantPow2Byte12(e0.r, b, u0.r); c0.g = QuantPow2Byte12(e0.g, b, u0.g); c0.b = QuantPow2Byte12(e0.b, b, u0.b);
    c1.r = QuantPow2Byte12(e1.r, b, u1.r); c1.g = QuantPow2Byte12(e1.g, b, u1.g); c1.b = QuantPow2Byte12(e1.b, b, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaPow2_12(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 c0, c1;
    c0.r = QuantPow2Byte12(e0.r, b, u0.r); c0.g = QuantPow2Byte12(e0.g, b, u0.g);
    c0.b = QuantPow2Byte12(e0.b, b, u0.b); c0.a = QuantPow2Byte12(e0.a, b, u0.a);
    c1.r = QuantPow2Byte12(e1.r, b, u1.r); c1.g = QuantPow2Byte12(e1.g, b, u1.g);
    c1.b = QuantPow2Byte12(e1.b, b, u1.b); c1.a = QuantPow2Byte12(e1.a, b, u1.a);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte12(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte12(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantCem6Pow2_12(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint cr = QuantPow2Byte12(e1.r, b, u1.r);
    uint cg = QuantPow2Byte12(e1.g, b, u1.g);
    uint cb = QuantPow2Byte12(e1.b, b, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte12(sf, b, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte12(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte12(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte12(ep0, ep1, baseIdx + 3u, cs);
}

void QuantNormPow2_12(float2 e0, float2 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint2 u0, out uint2 u1)
{
    uint2 c0, c1;
    c0.x = QuantPow2Byte12(e0.x, b, u0.x); c0.y = QuantPow2Byte12(e0.y, b, u0.y);
    c1.x = QuantPow2Byte12(e1.x, b, u1.x); c1.y = QuantPow2Byte12(e1.y, b, u1.y);
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.x); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.x);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.y); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.y);
}

void QuantRgbFast4_12(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeFast4_12(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_12(b0.g, R, b, isTrit, u0.g); c0.b = QuantCodeFast4_12(b0.b, R, b, isTrit, u0.b);
    c1.r = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g); c1.b = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbFast4_12_NoSwap(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeFast4_12(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_12(b0.g, R, b, isTrit, u0.g); c0.b = QuantCodeFast4_12(b0.b, R, b, isTrit, u0.b);
    c1.r = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g); c1.b = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaFast4_12(float4 e0, float4 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint4 c0, c1;
    c0.r = QuantCodeFast4_12(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_12(b0.g, R, b, isTrit, u0.g);
    c0.b = QuantCodeFast4_12(b0.b, R, b, isTrit, u0.b); c0.a = QuantCodeFast4_12(b0.a, R, b, isTrit, u0.a);
    c1.r = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g);
    c1.b = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b); c1.a = QuantCodeFast4_12(b1.a, R, b, isTrit, u1.a);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte12(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte12(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantRgbaFast4_12_NoSwap(float4 e0, float4 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint4 c0, c1;
    c0.r = QuantCodeFast4_12(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_12(b0.g, R, b, isTrit, u0.g);
    c0.b = QuantCodeFast4_12(b0.b, R, b, isTrit, u0.b); c0.a = QuantCodeFast4_12(b0.a, R, b, isTrit, u0.a);
    c1.r = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g);
    c1.b = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b); c1.a = QuantCodeFast4_12(b1.a, R, b, isTrit, u1.a);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte12(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte12(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantCem10Fast4_12(float4 e0, float4 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint3 b1 = (uint3)clamp(floor(e1.rgb + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r);
    uint cg = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g);
    uint cb = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeFast4_12((uint)floor(sf + 0.5), R, b, isTrit, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantCodeFast4_12((uint)clamp(floor(e0.a + 0.5), 0.0, 255.0), R, b, isTrit, u0.a);
    uint ca1 = QuantCodeFast4_12((uint)clamp(floor(e1.a + 0.5), 0.0, 255.0), R, b, isTrit, u1.a);
    StoreEpByte12(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte12(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte12(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte12(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem10Fast4_12_NoSwap(float4 e0, float4 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint3 b1 = (uint3)clamp(floor(e1.rgb + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r);
    uint cg = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g);
    uint cb = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeFast4_12((uint)floor(sf + 0.5), R, b, isTrit, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantCodeFast4_12((uint)clamp(floor(e0.a + 0.5), 0.0, 255.0), R, b, isTrit, u0.a);
    uint ca1 = QuantCodeFast4_12((uint)clamp(floor(e1.a + 0.5), 0.0, 255.0), R, b, isTrit, u1.a);
    StoreEpByte12(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte12(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte12(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte12(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem6Fast4_12_NoSwap(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    u1 = 0u; u0 = 0u;
    uint cr = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r);
    uint cg = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g);
    uint cb = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeFast4_12((uint)floor(sf + 0.5), R, b, isTrit, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte12(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte12(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte12(ep0, ep1, baseIdx + 3u, cs);
}

void QuantCem6Fast4_12(float3 e0, float3 e1, uint R, uint b, uint isTrit, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    QuantCem6Fast4_12_NoSwap(e0, e1, R, b, isTrit, baseIdx, ep0, ep1, u0, u1);
}

void QuantConstAlphaFast4_12(float3 e0, float3 e1, uint minA, uint isZeroA, uint R, uint b, uint isTrit, out uint4 ep0, out uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint3 c0, c1;
    c0.r = QuantCodeFast4_12(b0.r, R, b, isTrit, u0.r); c0.g = QuantCodeFast4_12(b0.g, R, b, isTrit, u0.g); c0.b = QuantCodeFast4_12(b0.b, R, b, isTrit, u0.b);
    c1.r = QuantCodeFast4_12(b1.r, R, b, isTrit, u1.r); c1.g = QuantCodeFast4_12(b1.g, R, b, isTrit, u1.g); c1.b = QuantCodeFast4_12(b1.b, R, b, isTrit, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte12(ep0, ep1, 0u, c0.r); StoreEpByte12(ep0, ep1, 1u, c1.r);
    StoreEpByte12(ep0, ep1, 2u, c0.g); StoreEpByte12(ep0, ep1, 3u, c1.g);
    StoreEpByte12(ep0, ep1, 4u, c0.b); StoreEpByte12(ep0, ep1, 5u, c1.b);
    if (isZeroA != 0u)
    {
        uint uqA = 0u;
        uint cqA = QuantCodeFast4_12(minA, R, b, isTrit, uqA);
        StoreEpByte12(ep0, ep1, 6u, cqA); StoreEpByte12(ep0, ep1, 7u, cqA);
    }
}

void QuantCem10Pow2_12(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    u1 = 0u; u0 = 0u;
    uint cr = QuantPow2Byte12(e1.r, b, u1.r);
    uint cg = QuantPow2Byte12(e1.g, b, u1.g);
    uint cb = QuantPow2Byte12(e1.b, b, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte12(sf, b, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantPow2Byte12(e0.a, b, u0.a);
    uint ca1 = QuantPow2Byte12(e1.a, b, u1.a);
    StoreEpByte12(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte12(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte12(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte12(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem10Pow2_12_NoSwap(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    u1 = 0u; u0 = 0u;
    uint cr = QuantPow2Byte12(e1.r, b, u1.r);
    uint cg = QuantPow2Byte12(e1.g, b, u1.g);
    uint cb = QuantPow2Byte12(e1.b, b, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte12(sf, b, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantPow2Byte12(e0.a, b, u0.a);
    uint ca1 = QuantPow2Byte12(e1.a, b, u1.a);
    StoreEpByte12(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte12(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte12(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte12(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem6Pow2_12_NoSwap(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    u1 = 0u; u0 = 0u;
    uint cr = QuantPow2Byte12(e1.r, b, u1.r);
    uint cg = QuantPow2Byte12(e1.g, b, u1.g);
    uint cb = QuantPow2Byte12(e1.b, b, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte12(sf, b, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte12(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte12(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte12(ep0, ep1, baseIdx + 3u, cs);
}

void QuantRgbPow2_12_NoSwap(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 c0, c1;
    c0.r = QuantPow2Byte12(e0.r, b, u0.r); c0.g = QuantPow2Byte12(e0.g, b, u0.g); c0.b = QuantPow2Byte12(e0.b, b, u0.b);
    c1.r = QuantPow2Byte12(e1.r, b, u1.r); c1.g = QuantPow2Byte12(e1.g, b, u1.g); c1.b = QuantPow2Byte12(e1.b, b, u1.b);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaPow2_12_NoSwap(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint4 c0, c1;
    c0.r = QuantPow2Byte12(e0.r, b, u0.r); c0.g = QuantPow2Byte12(e0.g, b, u0.g);
    c0.b = QuantPow2Byte12(e0.b, b, u0.b); c0.a = QuantPow2Byte12(e0.a, b, u0.a);
    c1.r = QuantPow2Byte12(e1.r, b, u1.r); c1.g = QuantPow2Byte12(e1.g, b, u1.g);
    c1.b = QuantPow2Byte12(e1.b, b, u1.b); c1.a = QuantPow2Byte12(e1.a, b, u1.a);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte12(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte12(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte12(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte12(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte12(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte12(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte12(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte12(ep0, ep1, baseIdx + 7u, c1.a);
}

// ---------- Block finalizers ----------

uint4 Finalize1P_Pow2_12(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_12(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_12(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_Pow2Ep_TritW_12(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint isQ6, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_12(pr, bpr, total, isQ6, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_12(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_Pow2W_12(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_12(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_12(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_Pow2W_12(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_12(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_12(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Pow2_12(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_12(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize2P_Pow2_12(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpPow2_12(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_TritEp_12(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr)
{
    uint4 wRev = AstcReverse128(pr);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpTrit_12(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_Unified_12(
    uint bm, uint seed, uint cem, uint epKind, uint epB, uint epCnt, uint4 ep0, uint2 ep1,
    uint4 pr, uint wBits)
{
    uint4 wRev = AstcReverse128(MaskBits4_12(pr, wBits));
    uint4 hdr = uint4((bm & 0x7FFu) | (1u << 11u) | ((seed & 1023u) << 13u) | ((cem & 0xFu) << 25u), 0u, 0u, 0u);
    if (epKind == 0u)      PackEpPow2_12(hdr, 29u, epB, epCnt, ep0, ep1);
    else if (epKind == 1u) PackEpTrit_12(hdr, 29u, epB, epCnt, ep0, ep1);
    else                   PackEpQuint_12(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

// Normal-float (bit 30 = 0x40000000u) descriptor packers & unified finalizers!
uint Pack1PDesc12(uint bm, uint cem, uint epK, uint epB, uint wK, uint fl)
{
    return 0x40000000u | (bm & 0x7FFu) | ((cem & 0xFu) << 11u) | ((epK & 3u) << 15u)
         | ((epB & 0xFu) << 17u) | ((wK & 1u) << 21u) | ((fl & 1u) << 22u);
}

uint4 Finalize1P_Pow2W_Desc12(uint desc, uint4 ep0, uint2 ep1, uint4 pr, uint wTotalTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, fl = (desc >> 22u) & 1u;
    uint epCnt = (cem == 12u) ? 8u : ((cem == 6u) ? 4u : ((cem == 0u) ? 2u : 6u));
    uint4 wRev = AstcReverse128(PackW_Pow2_12(pr, wTotalTag & 127u, fl));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_12(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Pow2W_Desc12(uint desc, uint ccs, uint4 ep0, uint2 ep1, uint4 pr, uint wTotalTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, fl = (desc >> 22u) & 1u;
    uint epCnt = (cem == 12u) ? 8u : 6u;
    uint wBits = wTotalTag & 127u;
    uint4 wRev = AstcReverse128(PackW_Pow2_12(pr, wBits, fl));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_12(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_FastDesc_12(uint desc, uint4 ep0, uint2 ep1, uint4 pr, uint wBprAndTotTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, wK = (desc >> 21u) & 1u, fl = (desc >> 22u) & 1u;
    uint wTot = wBprAndTotTag & 127u, wBpr = (wBprAndTotTag >> 7u) & 7u;
    uint epCnt = (cem == 12u) ? 8u : ((cem == 6u) ? 4u : ((cem == 0u) ? 2u : 6u));
    uint4 wPacked = (wK == 0u) ? PackW_Pow2_12(pr, wTot, fl) : PackW_Trits_12(pr, wBpr, wTot, 0u, fl);
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_12(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Desc12(uint desc, uint ccs, uint4 ep0, uint2 ep1, uint4 pr, uint wParamTag)
{
    uint bm = desc & 0x7FFu, cem = (desc >> 11u) & 0xFu, epK = (desc >> 15u) & 3u;
    uint epB = (desc >> 17u) & 0xFu, wK = (desc >> 21u) & 1u, fl = (desc >> 22u) & 1u;
    uint wBits = wParamTag & 127u, wTot = (wParamTag >> 7u) & 127u, wBpr = (wParamTag >> 14u) & 7u;
    uint epCnt = (cem == 12u) ? 8u : 6u;
    uint4 wPacked = (wK == 0u) ? PackW_Pow2_12(pr, wBits, fl) : PackW_Trits_12(pr, wBpr, wTot, 0u, fl);
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    if (epK == 0u)      PackEpPow2_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else if (epK == 1u) PackEpTrit_12(hdr, 17u, epB, epCnt, ep0, ep1);
    else                PackEpQuint_12(hdr, 17u, epB, epCnt, ep0, ep1);
    AstcWriteBits128(hdr, 126u - wBits, 2u, ccs & 3u);
    return hdr | wRev;
}

// ---------- 144-bit binary mask helpers (2 rows x 12 bits per uint: even in [0..11], odd in [16..27]) ----------

void SetRow12Mask(inout uint4 w0, inout uint2 w1, uint y, uint rb12)
{
    uint sh = (y & 1u) * 16u;
    uint clr = ~(0xFFFu << sh);
    uint val = (rb12 & 0xFFFu) << sh;
    if (y < 2u)       w0.x = (w0.x & clr) | val;
    else if (y < 4u)  w0.y = (w0.y & clr) | val;
    else if (y < 6u)  w0.z = (w0.z & clr) | val;
    else if (y < 8u)  w0.w = (w0.w & clr) | val;
    else if (y < 10u) w1.x = (w1.x & clr) | val;
    else              w1.y = (w1.y & clr) | val;
}

uint GetRow12Mask(uint4 w0, uint2 w1, uint y)
{
    uint comp = (y < 2u) ? w0.x : ((y < 4u) ? w0.y : ((y < 6u) ? w0.z : ((y < 8u) ? w0.w : ((y < 10u) ? w1.x : w1.y))));
    return ((y & 1u) != 0u) ? ((comp >> 16u) & 0xFFFu) : (comp & 0xFFFu);
}

void InvertW144(inout uint4 w0, inout uint2 w1)
{
    w0 = (~w0) & 0x0FFF0FFFu;
    w1 = (~w1) & 0x0FFF0FFFu;
}

uint MapGridCoord12(uint g, uint N)
{
    if (N == 12u) return g;
    if (N == 10u) return (g == 0u) ? 0u : ((g == 1u) ? 1u : ((g == 2u) ? 2u : ((g == 3u) ? 4u : ((g == 4u) ? 5u : ((g == 5u) ? 6u : ((g == 6u) ? 7u : ((g == 7u) ? 9u : ((g == 8u) ? 10u : 11u))))))));
    if (N == 9u)  return (g == 0u) ? 0u : ((g == 1u) ? 1u : ((g == 2u) ? 3u : ((g == 3u) ? 4u : ((g == 4u) ? 5u : ((g == 5u) ? 7u : ((g == 6u) ? 8u : ((g == 7u) ? 10u : 11u)))))));
    if (N == 8u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 3u : ((g == 3u) ? 5u : ((g == 4u) ? 6u : ((g == 5u) ? 8u : ((g == 6u) ? 9u : 11u))))));
    if (N == 7u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 4u : ((g == 3u) ? 5u : ((g == 4u) ? 7u : ((g == 5u) ? 9u : 11u)))));
    if (N == 6u)  return (g == 0u) ? 0u : ((g == 1u) ? 2u : ((g == 2u) ? 4u : ((g == 3u) ? 7u : ((g == 4u) ? 9u : 11u))));
    if (N == 5u)  return (g == 0u) ? 0u : ((g == 1u) ? 3u : ((g == 2u) ? 5u : ((g == 3u) ? 8u : 11u)));
    if (N == 4u)  return (g == 0u) ? 0u : ((g == 1u) ? 4u : ((g == 2u) ? 7u : 11u));
    if (N == 3u)  return (g == 0u) ? 0u : ((g == 1u) ? 5u : 11u);
    return (g == 0u) ? 0u : 11u;
}

// ---------- BlockMeta12 pack / unpack ----------

uint PackU4Bytes12(uint4 v) { return (v.r & 255u) | ((v.g & 255u) << 8u) | ((v.b & 255u) << 16u) | ((v.a & 255u) << 24u); }
uint4 UnpackU4Bytes12(uint p) { return uint4(p & 255u, (p >> 8u) & 255u, (p >> 16u) & 255u, p >> 24u); }

uint4 PackBlockMeta12(float4 e0, float4 e1, float4 meanAll, uint bestCcs, uint minA, uint maxA, uint flags)
{
    uint mx = PackU4Bytes12((uint4)clamp(floor(e0 + 0.5), 0.0, 255.0));
    uint my = PackU4Bytes12((uint4)clamp(floor(e1 + 0.5), 0.0, 255.0));
    uint3 mu = (uint3)clamp(floor(meanAll.rgb + 0.5), 0.0, 255.0);
    uint mz = mu.r | (mu.g << 8u) | (mu.b << 16u) | ((bestCcs & 3u) << 24u);
    uint mw = (minA & 255u) | ((maxA & 255u) << 8u) | ((flags & 255u) << 24u);
    return uint4(mx, my, mz, mw);
}

void UnpackBlockMeta12(uint4 meta, out float4 e0, out float4 e1, out float4 meanAll, out uint bestCcs, out uint minA, out uint maxA, out uint flags)
{
    e0 = (float4)UnpackU4Bytes12(meta.x);
    e1 = (float4)UnpackU4Bytes12(meta.y);
    bestCcs = (meta.z >> 24u) & 3u;
    minA = meta.w & 255u;
    maxA = (meta.w >> 8u) & 255u;
    flags = meta.w >> 24u;
    meanAll = float4((float)(meta.z & 255u), (float)((meta.z >> 8u) & 255u), (float)((meta.z >> 16u) & 255u),
                     ((flags & 1u) != 0u) ? 0.5 * (float)(minA + maxA) : 255.0);
}

// ---------- ASTC 12x12 Hardware Bilinear Weight Upsampling (Ds = 93, exact Khronos spec!) ----------

uint UnquantW12(uint rk, uint q)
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

uint QuantW12(float t01, uint q)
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

uint GsCoord12(uint p, uint N)
{
    // Exact ASTC 12x12 Ds = floor((1024 + 6) / 11) = 93 (for N == 12, identically p << 4)
    return (p * 93u * (N - 1u) + 32u) >> 6u;
}

uint EvalUpsample1P_Row12(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 12u) ? (x << 4u) : GsCoord12(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = UnquantW12(ReadBits4_12(pr, (r0Base + js) * bpr, bpr), q);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = UnquantW12(ReadBits4_12(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr), q);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = UnquantW12(ReadBits4_12(pr, (r1Base + js) * bpr, bpr), q);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = UnquantW12(ReadBits4_12(pr, (r0Base + js1) * bpr, bpr), q);
        uint p01 = UnquantW12(ReadBits4_12(pr, (r1Base + js ) * bpr, bpr), q);
        uint p11 = UnquantW12(ReadBits4_12(pr, (r1Base + js1) * bpr, bpr), q);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint EvalUpsampleQ2_Row12(uint2 pr, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 12u) ? (x << 4u) : GsCoord12(x, gw);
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

uint ReadW2_12(uint4 pr, uint idx)
{
    uint w = (idx < 32u) ? ((idx < 16u) ? pr.x : pr.y) : ((idx < 48u) ? pr.z : pr.w);
    return (w >> ((idx & 15u) << 1u)) & 3u;
}

uint ReadNibble4_12(uint4 pr, uint idx)
{
    uint w = (idx < 16u) ? ((idx < 8u) ? pr.x : pr.y) : ((idx < 24u) ? pr.z : pr.w);
    return (w >> ((idx & 7u) << 2u)) & 15u;
}

uint UnquantW2_12(uint rk, uint isQ4)
{
    return (isQ4 != 0u) ? (rk * 21u + (rk >> 1u)) : (rk << 5u);
}

uint EvalUpsampleW2_Row12(uint4 pr, uint isQ4, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 12u) ? (x << 4u) : GsCoord12(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = UnquantW2_12(ReadW2_12(pr, r0Base + js), isQ4);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = UnquantW2_12(ReadW2_12(pr, r0Base + min(js + 1u, gw - 1u)), isQ4);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = UnquantW2_12(ReadW2_12(pr, r1Base + js), isQ4);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11, w01 = ft - w11, w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = UnquantW2_12(ReadW2_12(pr, r0Base + js1), isQ4);
        uint p01 = UnquantW2_12(ReadW2_12(pr, r1Base + js ), isQ4);
        uint p11 = UnquantW2_12(ReadW2_12(pr, r1Base + js1), isQ4);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

void EvalUpsampleDP_RowPair12(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft, out uint w0, out uint w1)
{
    uint gs = (gw == 12u) ? (x << 4u) : GsCoord12(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint w11 = (fs * ft + 8u) >> 4u;
    uint w10 = fs - w11;
    uint w01 = ft - w11;
    uint w00 = 16u - fs - ft + w11;
    uint js1 = min(js + 1u, gw - 1u);
    uint a00, a10, a01, a11, b00, b10, b01, b11;
    if (bpr == 1u)
    {
        uint p00 = ReadW2_12(pr, r0Base + js);
        uint p10 = ReadW2_12(pr, r0Base + js1);
        uint p01 = ReadW2_12(pr, r1Base + js);
        uint p11 = ReadW2_12(pr, r1Base + js1);
        a00 = (p00 & 1u) << 6u; b00 = (p00 >> 1u) << 6u;
        a10 = (p10 & 1u) << 6u; b10 = (p10 >> 1u) << 6u;
        a01 = (p01 & 1u) << 6u; b01 = (p01 >> 1u) << 6u;
        a11 = (p11 & 1u) << 6u; b11 = (p11 >> 1u) << 6u;
    }
    else if (bpr == 2u)
    {
        uint isQ4 = (q == ASTC_QUANT_4) ? 1u : 0u;
        uint n00 = ReadNibble4_12(pr, r0Base + js);
        uint n10 = ReadNibble4_12(pr, r0Base + js1);
        uint n01 = ReadNibble4_12(pr, r1Base + js);
        uint n11 = ReadNibble4_12(pr, r1Base + js1);
        a00 = UnquantW2_12(n00 & 3u, isQ4); b00 = UnquantW2_12(n00 >> 2u, isQ4);
        a10 = UnquantW2_12(n10 & 3u, isQ4); b10 = UnquantW2_12(n10 >> 2u, isQ4);
        a01 = UnquantW2_12(n01 & 3u, isQ4); b01 = UnquantW2_12(n01 >> 2u, isQ4);
        a11 = UnquantW2_12(n11 & 3u, isQ4); b11 = UnquantW2_12(n11 >> 2u, isQ4);
    }
    else
    {
        uint i00 = (r0Base + js ) * 2u;
        uint i10 = (r0Base + js1) * 2u;
        uint i01 = (r1Base + js ) * 2u;
        uint i11 = (r1Base + js1) * 2u;
        a00 = UnquantW12(ReadBits4_12(pr, i00 * bpr, bpr), q);
        a10 = UnquantW12(ReadBits4_12(pr, i10 * bpr, bpr), q);
        a01 = UnquantW12(ReadBits4_12(pr, i01 * bpr, bpr), q);
        a11 = UnquantW12(ReadBits4_12(pr, i11 * bpr, bpr), q);
        b00 = UnquantW12(ReadBits4_12(pr, (i00 + 1u) * bpr, bpr), q);
        b10 = UnquantW12(ReadBits4_12(pr, (i10 + 1u) * bpr, bpr), q);
        b01 = UnquantW12(ReadBits4_12(pr, (i01 + 1u) * bpr, bpr), q);
        b11 = UnquantW12(ReadBits4_12(pr, (i11 + 1u) * bpr, bpr), q);
    }
    w0 = (a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11 + 8u) >> 4u;
    w1 = (b00 * w00 + b10 * w10 + b01 * w01 + b11 * w11 + 8u) >> 4u;
}

uint TapIdx3_12(uint N, uint g)
{
    if (N == 12u) return g | (g << 4u) | (g << 8u);
    if (N == 10u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x121u; if (g == 2u) return 0x132u; if (g == 3u) return 0x434u;
        if (g == 4u) return 0x545u; if (g == 5u) return 0x676u; if (g == 6u) return 0x787u; if (g == 7u) return 0xa89u;
        if (g == 8u) return 0xa9au; return 0xbbbu;
    }
    if (N == 9u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x121u; if (g == 2u) return 0x323u; if (g == 3u) return 0x454u;
        if (g == 4u) return 0x756u; if (g == 5u) return 0x767u; if (g == 6u) return 0x898u; if (g == 7u) return 0xa9au;
        return 0xbbbu;
    }
    if (N == 8u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x212u; if (g == 2u) return 0x243u; if (g == 3u) return 0x545u;
        if (g == 4u) return 0x676u; if (g == 5u) return 0x978u; if (g == 6u) return 0x9a9u; return 0xbbbu;
    }
    if (N == 7u)
    {
        if (g == 0u) return 0x000u; if (g == 1u) return 0x312u; if (g == 2u) return 0x534u; if (g == 3u) return 0x656u;
        if (g == 4u) return 0x687u; if (g == 5u) return 0x8a9u; return 0xbbbu;
    }
    if (N == 6u)
    {
        if (g == 0u) return 0x010u; if (g == 1u) return 0x132u; if (g == 2u) return 0x354u;
        if (g == 3u) return 0x867u; if (g == 4u) return 0xa89u; return 0xbabu;
    }
    if (N == 5u)
    {
        if (g == 0u) return 0x210u; if (g == 1u) return 0x423u; if (g == 2u) return 0x756u;
        if (g == 3u) return 0x798u; return 0x9abu;
    }
    if (N == 4u)
    {
        if (g == 0u) return 0x210u; if (g == 1u) return 0x534u; if (g == 2u) return 0x687u; return 0x9abu;
    }
    if (N == 3u)
    {
        if (g == 0u) return 0x210u; if (g == 1u) return 0x756u; return 0x9abu;
    }
    return (g == 0u) ? 0x420u : 0xb97u;
}

uint TapIdx3_Fast12(uint N, uint g)
{
    if (N == 12u) return g | (g << 4u) | (g << 8u);
    if (N == 5u)
    {
        if (g == 0u) return 0x210u; if (g == 1u) return 0x423u; if (g == 2u) return 0x756u;
        if (g == 3u) return 0x798u; return 0x9abu;
    }
    if (g == 0u) return 0x210u; if (g == 1u) return 0x534u; if (g == 2u) return 0x687u; return 0x9abu;
}

uint2 BuildMajorityQ2_Fast12(uint4 w0, uint2 w1, uint gw, uint gh)
{
    uint2 pr = 0u;
    [loop] for (uint gy = 0u; gy < gh; ++gy)
    {
        uint mr;
        if (gh == 12u)
        {
            mr = GetRow12Mask(w0, w1, gy);
        }
        else
        {
            uint ty = TapIdx3_Fast12(gh, gy);
            uint rA = GetRow12Mask(w0, w1, ty & 15u);
            uint rB = GetRow12Mask(w0, w1, (ty >> 4u) & 15u);
            uint rC = GetRow12Mask(w0, w1, (ty >> 8u) & 15u);
            mr = (rA & rB) | (rA & rC) | (rB & rC);
        }
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            uint tx = TapIdx3_Fast12(gw, gx);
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

uint2 BuildMajorityQ2_12(uint4 w0, uint2 w1, uint gw, uint gh)
{
    uint2 pr = 0u;
    [loop] for (uint gy = 0u; gy < gh; ++gy)
    {
        uint mr;
        if (gh == 12u)
        {
            mr = GetRow12Mask(w0, w1, gy);
        }
        else
        {
            uint ty = TapIdx3_12(gh, gy);
            uint rA = GetRow12Mask(w0, w1, ty & 15u);
            uint rB = GetRow12Mask(w0, w1, (ty >> 4u) & 15u);
            uint rC = GetRow12Mask(w0, w1, (ty >> 8u) & 15u);
            mr = (rA & rB) | (rA & rC) | (rB & rC);
        }
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            uint tx = TapIdx3_12(gw, gx);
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

// ---------- Exact 2-Partition Hash (Khronos Section 22.21, smallBlock = false for 12x12) ----------

uint AstcHash52_12(uint inp)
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

struct AstcPart2Params12
{
    uint seed1, seed2, seed3, seed4, offA, offB;
};

AstcPart2Params12 AstcPreparePartition2_12(uint seed)
{
    uint s = (seed & 1023u) + 1024u;
    uint rnum = AstcHash52_12(s);
    uint seed1 = (rnum & 0xFu);         seed1 *= seed1;
    uint seed2 = ((rnum >> 4u) & 0xFu); seed2 *= seed2;
    uint seed3 = ((rnum >> 8u) & 0xFu); seed3 *= seed3;
    uint seed4 = ((rnum >> 12u) & 0xFu); seed4 *= seed4;
    uint sh1, sh2;
    if ((s & 1u) != 0u) { sh1 = ((s & 2u) != 0u) ? 4u : 5u; sh2 = 5u; }
    else                { sh1 = 5u; sh2 = ((s & 2u) != 0u) ? 4u : 5u; }
    AstcPart2Params12 p;
    p.seed1 = seed1 >> sh1;
    p.seed2 = seed2 >> sh2;
    p.seed3 = seed3 >> sh1;
    p.seed4 = seed4 >> sh2;
    p.offA = (rnum >> 14u) & 0x3Fu;
    p.offB = (rnum >> 10u) & 0x3Fu;
    return p;
}

uint AstcEvalPartition2_12(AstcPart2Params12 p, uint x, uint y)
{
    uint a = (p.seed1 * x + p.seed2 * y + p.offA) & 0x3Fu;
    uint b = (p.seed3 * x + p.seed4 * y + p.offB) & 0x3Fu;
    return (b > a) ? 1u : 0u;
}

// Verified ASTC 12x12 2-partition seeds tagged with 0x40000000u (IEEE-754 normal float in [2.0, 4.0)!)
uint GetExactHSeed12(uint k)
{
    uint sd = (k == 1u) ? 333u : ((k == 2u) ? 186u : ((k == 3u) ? 256u : ((k == 4u) ? 660u
            : ((k == 5u) ? 60u : ((k == 6u) ? 118u : ((k == 7u) ? 152u : ((k == 8u) ? 81u
            : ((k == 9u) ? 461u : ((k == 10u) ? 269u : 863u)))))))));
    return 0x40000000u | sd;
}
uint GetExactVSeed12(uint k)
{
    uint sd = (k == 1u) ? 84u : ((k == 2u) ? 238u : ((k == 3u) ? 321u : ((k == 4u) ? 244u
            : ((k == 5u) ? 179u : ((k == 6u) ? 274u : ((k == 7u) ? 671u : ((k == 8u) ? 221u
            : ((k == 9u) ? 85u : ((k == 10u) ? 80u : 64u)))))))));
    return 0x40000000u | sd;
}
uint GetExactHBandSeed12(uint cy)
{
    uint sd = (cy <= 1u) ? 660u : ((cy == 2u) ? 60u : ((cy == 3u) ? 124u : ((cy == 4u) ? 132u
            : ((cy == 5u) ? 400u : ((cy == 6u) ? 82u : ((cy == 7u) ? 246u : ((cy == 8u) ? 815u
            : ((cy == 9u) ? 81u : 803u))))))));
    return 0x40000000u | sd;
}
uint GetExactVBandSeed12(uint cx)
{
    uint sd = (cx <= 1u) ? 244u : ((cx == 2u) ? 932u : ((cx == 3u) ? 31u : ((cx == 4u) ? 67u
            : ((cx == 5u) ? 193u : ((cx == 6u) ? 624u : ((cx == 7u) ? 787u : ((cx == 8u) ? 944u
            : ((cx == 9u) ? 221u : 785u))))))));
    return 0x40000000u | sd;
}
uint GetExactDiagSeed12(uint i)
{
    uint sd;
    if (i < 10u)
    {
        if (i < 5u) sd = (i == 0u) ? 9u : ((i == 1u) ? 452u : ((i == 2u) ? 72u : ((i == 3u) ? 149u : 580u)));
        else        sd = (i == 5u) ? 743u : ((i == 6u) ? 34u : ((i == 7u) ? 126u : ((i == 8u) ? 782u : 782u)));
    }
    else if (i < 20u)
    {
        if (i < 15u) sd = (i == 10u) ? 986u : ((i == 11u) ? 986u : ((i == 12u) ? 721u : ((i == 13u) ? 156u : 156u)));
        else         sd = (i == 15u) ? 829u : ((i == 16u) ? 9u : ((i == 17u) ? 353u : ((i == 18u) ? 91u : 13u)));
    }
    else if (i < 25u) sd = (i == 20u) ? 960u : ((i == 21u) ? 324u : ((i == 22u) ? 896u : ((i == 23u) ? 473u : 118u)));
    else              sd = (i == 25u) ? 294u : ((i == 26u) ? 557u : ((i == 27u) ? 782u : ((i == 28u) ? 476u : 856u)));
    return 0x40000000u | sd;
}

// ---------- Exact 1D Separable Pseudoinverse for 12x12 (5-bit packed 6x uint4, ZERO dcl_indexableTemp!) ----------

void UnpackRow12_5bit(uint lo, uint hi, out float4 r0, out float4 r1, out float4 r2)
{
    r0 = float4((float)(lo & 31u), (float)((lo >> 5u) & 31u), (float)((lo >> 10u) & 31u), (float)((lo >> 15u) & 31u)) * (1.0 / 31.0);
    r1 = float4((float)((lo >> 20u) & 31u), (float)((lo >> 25u) & 31u), (float)(hi & 31u), (float)((hi >> 5u) & 31u)) * (1.0 / 31.0);
    r2 = float4((float)((hi >> 10u) & 31u), (float)((hi >> 15u) & 31u), (float)((hi >> 20u) & 31u), (float)((hi >> 25u) & 31u)) * (1.0 / 31.0);
}

void GetRow12_5bit(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint y, out uint lo, out uint hi)
{
    if (y == 0u)       { lo = t0.x; hi = t0.y; }
    else if (y == 1u)  { lo = t0.z; hi = t0.w; }
    else if (y == 2u)  { lo = t1.x; hi = t1.y; }
    else if (y == 3u)  { lo = t1.z; hi = t1.w; }
    else if (y == 4u)  { lo = t2.x; hi = t2.y; }
    else if (y == 5u)  { lo = t2.z; hi = t2.w; }
    else if (y == 6u)  { lo = t3.x; hi = t3.y; }
    else if (y == 7u)  { lo = t3.z; hi = t3.w; }
    else if (y == 8u)  { lo = t4.x; hi = t4.y; }
    else if (y == 9u)  { lo = t4.z; hi = t4.w; }
    else if (y == 10u) { lo = t5.x; hi = t5.y; }
    else               { lo = t5.z; hi = t5.w; }
}

void SetRow12_5bit(inout uint4 t0, inout uint4 t1, inout uint4 t2, inout uint4 t3, inout uint4 t4, inout uint4 t5, uint y, uint lo, uint hi)
{
    if (y == 0u)       { t0.x = lo; t0.y = hi; }
    else if (y == 1u)  { t0.z = lo; t0.w = hi; }
    else if (y == 2u)  { t1.x = lo; t1.y = hi; }
    else if (y == 3u)  { t1.z = lo; t1.w = hi; }
    else if (y == 4u)  { t2.x = lo; t2.y = hi; }
    else if (y == 5u)  { t2.z = lo; t2.w = hi; }
    else if (y == 6u)  { t3.x = lo; t3.y = hi; }
    else if (y == 7u)  { t3.z = lo; t3.w = hi; }
    else if (y == 8u)  { t4.x = lo; t4.y = hi; }
    else if (y == 9u)  { t4.z = lo; t4.w = hi; }
    else if (y == 10u) { t5.x = lo; t5.y = hi; }
    else               { t5.z = lo; t5.w = hi; }
}

void PinvWeights12(uint N, uint g, out float4 w0, out float4 w1, out float4 w2)
{
    uint rev = (N != 7u && g * 2u >= N) ? 1u : 0u;
    uint idx = (rev != 0u) ? (N - 1u - g) : g;
    if (N == 9u)
    {
        if (idx == 0u)      { w0 = float4(+0.981565, +0.073739, -0.098319, +0.053687); w1 = float4(-0.009699, -0.002596, +0.002596, -0.001045); w2 = float4(+0.000035, +0.000084, -0.000063, +0.000016); }
        else if (idx == 1u) { w0 = float4(-0.228870, +0.915480, +0.557138, -0.304225); w1 = float4(+0.054961, +0.014711, -0.014711, +0.005924); w2 = float4(-0.000200, -0.000474, +0.000356, -0.000089); }
        else if (idx == 2u) { w0 = float4(+0.069533, -0.278133, +0.370844, +1.045615); w1 = float4(-0.188899, -0.050561, +0.050561, -0.020362); w2 = float4(+0.000689, +0.001630, -0.001222, +0.000306); }
        else if (idx == 3u) { w0 = float4(-0.014981, +0.059924, -0.079899, -0.033767); w1 = float4(+0.998264, +0.187890, -0.187890, +0.075668); w2 = float4(-0.002560, -0.006056, +0.004542, -0.001136); }
        else                { w0 = float4(+0.004835, -0.019340, +0.025787, +0.010898); w1 = float4(-0.322180, +0.800000, +0.800000, -0.322180); w2 = float4(+0.010898, +0.025787, -0.019340, +0.004835); }
    }
    else if (N == 8u)
    {
        if (idx == 0u)      { w0 = float4(+0.926263, +0.196632, -0.166951, +0.037091); w1 = float4(+0.015920, -0.011270, +0.001074, +0.002205); w2 = float4(-0.001015, -0.000052, +0.000164, -0.000061); }
        else if (idx == 1u) { w0 = float4(-0.241147, +0.643060, +0.812493, -0.180508); w1 = float4(-0.077479, +0.054845, -0.005228, -0.010730); w2 = float4(+0.004940, +0.000252, -0.000796, +0.000299); }
        else if (idx == 2u) { w0 = float4(+0.055640, -0.148373, +0.046926, +0.920619); w1 = float4(+0.286144, -0.202555, +0.019308, +0.039629); w2 = float4(-0.018246, -0.000930, +0.002941, -0.001103); }
        else                { w0 = float4(-0.014973, +0.039927, -0.012628, -0.247740); w1 = float4(+0.538088, +0.877551, -0.083650, -0.171689); w2 = float4(+0.079047, +0.004029, -0.012740, +0.004777); }
    }
    else if (N == 7u)
    {
        if (g == 0u)      { w0 = float4(+0.874894, +0.285956, -0.158232, -0.033355); w1 = float4(+0.037605, +0.000731, -0.010449, +0.001270); w2 = float4(+0.002666, -0.000682, -0.000717, +0.000314); }
        else if (g == 1u) { w0 = float4(-0.172107, +0.393387, +0.766042, +0.161481); w1 = float4(-0.182054, -0.003538, +0.050588, -0.006146); w2 = float4(-0.012905, +0.003300, +0.003470, -0.001518); }
        else if (g == 2u) { w0 = float4(+0.049896, -0.114048, -0.160237, +0.571664); w1 = float4(+0.798579, +0.015518, -0.221903, +0.026961); w2 = float4(+0.056606, -0.014474, -0.015223, +0.006660); }
        else if (g == 3u) { w0 = float4(-0.015658, +0.035789, +0.050283, -0.179392); w1 = float4(-0.077465, +0.687669, +0.685864, -0.083333); w2 = float4(-0.174960, +0.044735, +0.047052, -0.020585); }
        else if (g == 4u) { w0 = float4(+0.005176, -0.011831, -0.016622, +0.059301); w1 = float4(+0.025607, -0.227320, +0.016452, +0.817864); w2 = float4(+0.558770, -0.142871, -0.150270, +0.065743); }
        else if (g == 5u) { w0 = float4(-0.001518, +0.003470, +0.004876, -0.017396); w1 = float4(-0.007512, +0.066683, -0.004826, -0.239917); w2 = float4(+0.156101, +0.788610, +0.446984, -0.195556); }
        else              { w0 = float4(+0.000314, -0.000717, -0.001007, +0.003593); w1 = float4(+0.001552, -0.013774, +0.000997, +0.049557); w2 = float4(-0.032244, -0.162893, +0.274885, +0.879738); }
    }
    else if (N == 6u)
    {
        if (idx == 0u)      { w0 = float4(+0.797974, +0.371933, -0.114971, -0.090569); w1 = float4(+0.008908, +0.034997, +0.001911, -0.011145); w2 = float4(-0.003007, +0.003663, +0.001221, -0.000916); }
        else if (idx == 1u) { w0 = float4(-0.175834, +0.234445, +0.703336, +0.392464); w1 = float4(-0.038600, -0.151655, -0.008281, +0.048293); w2 = float4(+0.013029, -0.015875, -0.005292, +0.003969); }
        else                { w0 = float4(+0.051540, -0.068721, -0.206162, +0.169199); w1 = float4(+0.627163, +0.559132, +0.030529, -0.178051); w2 = float4(-0.048035, +0.058529, +0.019510, -0.014632); }
    }
    else if (N == 5u)
    {
        if (idx == 0u)      { w0 = float4(+0.738337, +0.396664, +0.054992, -0.158897); w1 = float4(-0.075541, +0.007814, +0.037871, +0.014628); w2 = float4(-0.008615, -0.008461, -0.002417, +0.003626); }
        else if (idx == 1u) { w0 = float4(-0.172790, +0.115193, +0.403176, +0.547313); w1 = float4(+0.260198, -0.026916, -0.130444, -0.050384); w2 = float4(+0.029675, +0.029142, +0.008326, -0.012489); }
        else                { w0 = float4(+0.049492, -0.032995, -0.115482, -0.117597); w1 = float4(+0.199662, +0.516920, +0.516920, +0.199662); w2 = float4(-0.117597, -0.115482, -0.032995, +0.049492); }
    }
    else if (N == 4u)
    {
        if (idx == 0u)      { w0 = float4(+0.609802, +0.418536, +0.179453, -0.011813); w1 = float4(-0.143045, -0.081952, -0.033078, +0.028014); w2 = float4(+0.030218, +0.016866, +0.000176, -0.013177); }
        else                { w0 = float4(-0.155263, +0.002070, +0.198737, +0.356070); w1 = float4(+0.436763, +0.250228, +0.100999, -0.085536); w2 = float4(-0.092266, -0.051497, -0.000536, +0.040232); }
    }
    else if (N == 3u)
    {
        if (idx == 0u)      { w0 = float4(+0.478487, +0.366449, +0.254411, +0.142374); w1 = float4(+0.030336, -0.081702, -0.108774, -0.077955); w2 = float4(-0.047136, -0.016316, +0.014503, +0.045323); }
        else                { w0 = float4(-0.119048, -0.038095, +0.042857, +0.123810); w1 = float4(+0.204762, +0.285714, +0.285714, +0.204762); w2 = float4(+0.123810, +0.042857, -0.038095, -0.119048); }
    }
    else
    {
        w0 = float4(+0.284591, +0.259434, +0.209119, +0.183962); w1 = float4(+0.133648, +0.108491, +0.058176, +0.033019); w2 = float4(-0.017296, -0.042453, -0.092767, -0.117925);
    }
    if (rev != 0u)
    {
        float4 rw0 = w2.wzyx;
        float4 rw1 = w1.wzyx;
        float4 rw2 = w0.wzyx;
        w0 = rw0; w1 = rw1; w2 = rw2;
    }
}

float4 Pinv4Vec12(uint p)
{
    if (p == 0u)       return float4(+0.609802, -0.155263, +0.040232, -0.013177);
    else if (p == 1u)  return float4(+0.418536, +0.002070, -0.000536, +0.000176);
    else if (p == 2u)  return float4(+0.179453, +0.198737, -0.051497, +0.016866);
    else if (p == 3u)  return float4(-0.011813, +0.356070, -0.092266, +0.030218);
    else if (p == 4u)  return float4(-0.143045, +0.436763, -0.085536, +0.028014);
    else if (p == 5u)  return float4(-0.081952, +0.250228, +0.100999, -0.033078);
    else if (p == 6u)  return float4(-0.033078, +0.100999, +0.250228, -0.081952);
    else if (p == 7u)  return float4(+0.028014, -0.085536, +0.436763, -0.143045);
    else if (p == 8u)  return float4(+0.030218, -0.092266, +0.356070, -0.011813);
    else if (p == 9u)  return float4(+0.016866, -0.051497, +0.198737, +0.179453);
    else if (p == 10u) return float4(+0.000176, -0.000536, +0.002070, +0.418536);
    else               return float4(-0.013177, +0.040232, -0.155263, +0.609802);
}

void WriteBits4_Even2_12(inout uint4 pr, uint idx, uint qw)
{
    uint bp = idx << 1u;
    if (bp < 32u)      pr.x |= qw << bp;
    else if (bp < 64u) pr.y |= qw << (bp - 32u);
    else if (bp < 96u) pr.z |= qw << (bp - 64u);
    else               pr.w |= qw << (bp - 96u);
}

uint4 QuantGridPinv_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    if (gh == 12u && gw < 12u)
    {
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [loop] for (uint gx = 0u; gx < gw; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeights12(gw, gx, wx0, wx1, wx2);
                float v = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                rowBits |= QuantW12(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_12(pr, y * gw * bpr, gw * bpr, rowBits);
        }
    }
    else
    {
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            if (gw == 12u)
            {
                uint useHi = (gx >= 6u) ? 1u : 0u;
                uint sh = ((gx >= 6u) ? (gx - 6u) : gx) * 5u;
                [loop] for (uint y = 0u; y < 12u; ++y)
                {
                    uint lo, hi;
                    GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                    float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 31u) * (1.0 / 31.0);
                    if (y < 4u)      SetF4_12(col0, y, rv);
                    else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                    else             SetF4_12(col2, y - 8u, rv);
                }
            }
            else
            {
                float4 wx0, wx1, wx2;
                PinvWeights12(gw, gx, wx0, wx1, wx2);
                [loop] for (uint y = 0u; y < 12u; ++y)
                {
                    uint lo, hi;
                    GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                    float4 r0, r1, r2;
                    UnpackRow12_5bit(lo, hi, r0, r1, r2);
                    float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                    if (y < 4u)      SetF4_12(col0, y, rv);
                    else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                    else             SetF4_12(col2, y - 8u, rv);
                }
            }
            [loop] for (uint gy = 0u; gy < gh; ++gy)
            {
                float v;
                if (gh == 12u)
                {
                    v = (gy < 4u) ? PickF4_12(col0, gy) : ((gy < 8u) ? PickF4_12(col1, gy - 4u) : PickF4_12(col2, gy - 8u));
                }
                else
                {
                    float4 wy0, wy1, wy2;
                    PinvWeights12(gh, gy, wy0, wy1, wy2);
                    v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                }
                uint qw = QuantW12(saturate(v), q);
                if (bpr == 2u) WriteBits4_Even2_12(pr, gy * gw + gx, qw);
                else           WriteBits4_12(pr, (gy * gw + gx) * bpr, bpr, qw);
            }
        }
    }
    return pr;
}

void PinvWeights56_12(uint N, uint g, out float4 w0, out float4 w1, out float4 w2)
{
    uint rev = (g * 2u >= N) ? 1u : 0u;
    uint idx = (rev != 0u) ? (N - 1u - g) : g;
    if (N == 6u)
    {
        if (idx == 0u)      { w0 = float4(+0.797974, +0.371933, -0.114971, -0.090569); w1 = float4(+0.008908, +0.034997, +0.001911, -0.011145); w2 = float4(-0.003007, +0.003663, +0.001221, -0.000916); }
        else if (idx == 1u) { w0 = float4(-0.175834, +0.234445, +0.703336, +0.392464); w1 = float4(-0.038600, -0.151655, -0.008281, +0.048293); w2 = float4(+0.013029, -0.015875, -0.005292, +0.003969); }
        else                { w0 = float4(+0.051540, -0.068721, -0.206162, +0.169199); w1 = float4(+0.627163, +0.559132, +0.030529, -0.178051); w2 = float4(-0.048035, +0.058529, +0.019510, -0.014632); }
    }
    else
    {
        if (idx == 0u)      { w0 = float4(+0.738337, +0.396664, +0.054992, -0.158897); w1 = float4(-0.075541, +0.007814, +0.037871, +0.014628); w2 = float4(-0.008615, -0.008461, -0.002417, +0.003626); }
        else if (idx == 1u) { w0 = float4(-0.172790, +0.115193, +0.403176, +0.547313); w1 = float4(+0.260198, -0.026916, -0.130444, -0.050384); w2 = float4(+0.029675, +0.029142, +0.008326, -0.012489); }
        else                { w0 = float4(+0.049492, -0.032995, -0.115482, -0.117597); w1 = float4(+0.199662, +0.516920, +0.516920, +0.199662); w2 = float4(-0.117597, -0.115482, -0.032995, +0.049492); }
    }
    if (rev != 0u) { float4 rw0 = w2.wzyx; float4 rw1 = w1.wzyx; float4 rw2 = w0.wzyx; w0 = rw0; w1 = rw1; w2 = rw2; }
}

void PinvWeights456_12(uint N, uint g, out float4 w0, out float4 w1, out float4 w2)
{
    if (N == 4u)
    {
        uint rev = (g >= 2u) ? 1u : 0u;
        uint idx = (rev != 0u) ? (3u - g) : g;
        if (idx == 0u) { w0 = float4(+0.609802, +0.418536, +0.179453, -0.011813); w1 = float4(-0.143045, -0.081952, -0.033078, +0.028014); w2 = float4(+0.030218, +0.016866, +0.000176, -0.013177); }
        else           { w0 = float4(-0.155263, +0.002070, +0.198737, +0.356070); w1 = float4(+0.436763, +0.250228, +0.100999, -0.085536); w2 = float4(-0.092266, -0.051497, -0.000536, +0.040232); }
        if (rev != 0u) { float4 rw0 = w2.wzyx; float4 rw1 = w1.wzyx; float4 rw2 = w0.wzyx; w0 = rw0; w1 = rw1; w2 = rw2; }
    }
    else
    {
        PinvWeights56_12(N, g, w0, w1, w2);
    }
}

void PinvWeights346_12(uint N, uint g, out float4 w0, out float4 w1, out float4 w2)
{
    uint rev = (g * 2u >= N) ? 1u : 0u;
    uint idx = (rev != 0u) ? (N - 1u - g) : g;
    if (N == 6u)
    {
        if (idx == 0u)      { w0 = float4(+0.797974, +0.371933, -0.114971, -0.090569); w1 = float4(+0.008908, +0.034997, +0.001911, -0.011145); w2 = float4(-0.003007, +0.003663, +0.001221, -0.000916); }
        else if (idx == 1u) { w0 = float4(-0.175834, +0.234445, +0.703336, +0.392464); w1 = float4(-0.038600, -0.151655, -0.008281, +0.048293); w2 = float4(+0.013029, -0.015875, -0.005292, +0.003969); }
        else                { w0 = float4(+0.051540, -0.068721, -0.206162, +0.169199); w1 = float4(+0.627163, +0.559132, +0.030529, -0.178051); w2 = float4(-0.048035, +0.058529, +0.019510, -0.014632); }
    }
    else if (N == 4u)
    {
        if (idx == 0u)      { w0 = float4(+0.609802, +0.418536, +0.179453, -0.011813); w1 = float4(-0.143045, -0.081952, -0.033078, +0.028014); w2 = float4(+0.030218, +0.016866, +0.000176, -0.013177); }
        else                { w0 = float4(-0.155263, +0.002070, +0.198737, +0.356070); w1 = float4(+0.436763, +0.250228, +0.100999, -0.085536); w2 = float4(-0.092266, -0.051497, -0.000536, +0.040232); }
    }
    else
    {
        if (idx == 0u)      { w0 = float4(+0.478487, +0.366449, +0.254411, +0.142374); w1 = float4(+0.030336, -0.081702, -0.108774, -0.077955); w2 = float4(-0.047136, -0.016316, +0.014503, +0.045323); }
        else                { w0 = float4(-0.119048, -0.038095, +0.042857, +0.123810); w1 = float4(+0.204762, +0.285714, +0.285714, +0.204762); w2 = float4(+0.123810, +0.042857, -0.038095, -0.119048); }
    }
    if (rev != 0u) { float4 rw0 = w2.wzyx; float4 rw1 = w1.wzyx; float4 rw2 = w0.wzyx; w0 = rw0; w1 = rw1; w2 = rw2; }
}

uint4 QuantGridPinv346_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 wx0, wx1, wx2;
        PinvWeights346_12(gw, gx, wx0, wx1, wx2);
        float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
            if (y < 4u)      SetF4_12(col0, y, rv);
            else if (y < 8u) SetF4_12(col1, y - 4u, rv);
            else             SetF4_12(col2, y - 8u, rv);
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights346_12(gh, gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            WriteBits4_12(pr, (gy * gw + gx) * bpr, bpr, QuantW12(saturate(v), q));
        }
    }
    return pr;
}

uint4 QuantNormDp43_Q8_12(uint4 tL0, uint4 tL1, uint4 tL2, uint4 tL3, uint4 tL4, uint4 tL5, uint4 tA0, uint4 tA1, uint4 tA2, uint4 tA3, uint4 tA4, uint4 tA5, uint horizDom)
{
    uint gw = (horizDom != 0u) ? 4u : 3u;
    uint gh = (horizDom != 0u) ? 3u : 4u;
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 wx0, wx1, wx2;
        PinvWeights346_12(gw, gx, wx0, wx1, wx2);
        float4 cL0 = 0.0, cL1 = 0.0, cL2 = 0.0;
        float4 cA0 = 0.0, cA1 = 0.0, cA2 = 0.0;
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint loL, hiL, loA, hiA;
            GetRow12_5bit(tL0, tL1, tL2, tL3, tL4, tL5, y, loL, hiL);
            GetRow12_5bit(tA0, tA1, tA2, tA3, tA4, tA5, y, loA, hiA);
            float4 rL0, rL1, rL2, rA0, rA1, rA2;
            UnpackRow12_5bit(loL, hiL, rL0, rL1, rL2);
            UnpackRow12_5bit(loA, hiA, rA0, rA1, rA2);
            float rvL = dot(rL0, wx0) + dot(rL1, wx1) + dot(rL2, wx2);
            float rvA = dot(rA0, wx0) + dot(rA1, wx1) + dot(rA2, wx2);
            if (y < 4u)      { SetF4_12(cL0, y, rvL);      SetF4_12(cA0, y, rvA); }
            else if (y < 8u) { SetF4_12(cL1, y - 4u, rvL); SetF4_12(cA1, y - 4u, rvA); }
            else             { SetF4_12(cL2, y - 8u, rvL); SetF4_12(cA2, y - 8u, rvA); }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights346_12(gh, gy, wy0, wy1, wy2);
            uint qL = QuantW12(saturate(dot(cL0, wy0) + dot(cL1, wy1) + dot(cL2, wy2)), ASTC_QUANT_8);
            uint qA = QuantW12(saturate(dot(cA0, wy0) + dot(cA1, wy1) + dot(cA2, wy2)), ASTC_QUANT_8);
            WriteBits4_12(pr, (gy * gw + gx) * 6u, 6u, qL | (qA << 3u));
        }
    }
    return pr;
}

uint4 QuantNormDp64_Q3_12(uint4 tL0, uint4 tL1, uint4 tL2, uint4 tL3, uint4 tL4, uint4 tL5, uint4 tA0, uint4 tA1, uint4 tA2, uint4 tA3, uint4 tA4, uint4 tA5, uint horizDom)
{
    uint gw = (horizDom != 0u) ? 6u : 4u;
    uint gh = (horizDom != 0u) ? 4u : 6u;
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 wx0, wx1, wx2;
        PinvWeights346_12(gw, gx, wx0, wx1, wx2);
        float4 cL0 = 0.0, cL1 = 0.0, cL2 = 0.0;
        float4 cA0 = 0.0, cA1 = 0.0, cA2 = 0.0;
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint loL, hiL, loA, hiA;
            GetRow12_5bit(tL0, tL1, tL2, tL3, tL4, tL5, y, loL, hiL);
            GetRow12_5bit(tA0, tA1, tA2, tA3, tA4, tA5, y, loA, hiA);
            float4 rL0, rL1, rL2, rA0, rA1, rA2;
            UnpackRow12_5bit(loL, hiL, rL0, rL1, rL2);
            UnpackRow12_5bit(loA, hiA, rA0, rA1, rA2);
            float rvL = dot(rL0, wx0) + dot(rL1, wx1) + dot(rL2, wx2);
            float rvA = dot(rA0, wx0) + dot(rA1, wx1) + dot(rA2, wx2);
            if (y < 4u)      { SetF4_12(cL0, y, rvL);      SetF4_12(cA0, y, rvA); }
            else if (y < 8u) { SetF4_12(cL1, y - 4u, rvL); SetF4_12(cA1, y - 4u, rvA); }
            else             { SetF4_12(cL2, y - 8u, rvL); SetF4_12(cA2, y - 8u, rvA); }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights346_12(gh, gy, wy0, wy1, wy2);
            uint qL = QuantW12(saturate(dot(cL0, wy0) + dot(cL1, wy1) + dot(cL2, wy2)), ASTC_QUANT_3);
            uint qA = QuantW12(saturate(dot(cA0, wy0) + dot(cA1, wy1) + dot(cA2, wy2)), ASTC_QUANT_3);
            WriteBits4_12(pr, (gy * gw + gx) * 4u, 4u, qL | (qA << 2u));
        }
    }
    return pr;
}

uint4 QuantNormDp33_Q16_12(uint4 tL0, uint4 tL1, uint4 tL2, uint4 tL3, uint4 tL4, uint4 tL5, uint4 tA0, uint4 tA1, uint4 tA2, uint4 tA3, uint4 tA4, uint4 tA5)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < 3u; ++gx)
    {
        float4 wx0, wx1, wx2;
        PinvWeights346_12(3u, gx, wx0, wx1, wx2);
        float4 cL0 = 0.0, cL1 = 0.0, cL2 = 0.0;
        float4 cA0 = 0.0, cA1 = 0.0, cA2 = 0.0;
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint loL, hiL, loA, hiA;
            GetRow12_5bit(tL0, tL1, tL2, tL3, tL4, tL5, y, loL, hiL);
            GetRow12_5bit(tA0, tA1, tA2, tA3, tA4, tA5, y, loA, hiA);
            float4 rL0, rL1, rL2, rA0, rA1, rA2;
            UnpackRow12_5bit(loL, hiL, rL0, rL1, rL2);
            UnpackRow12_5bit(loA, hiA, rA0, rA1, rA2);
            float rvL = dot(rL0, wx0) + dot(rL1, wx1) + dot(rL2, wx2);
            float rvA = dot(rA0, wx0) + dot(rA1, wx1) + dot(rA2, wx2);
            if (y < 4u)      { SetF4_12(cL0, y, rvL);      SetF4_12(cA0, y, rvA); }
            else if (y < 8u) { SetF4_12(cL1, y - 4u, rvL); SetF4_12(cA1, y - 4u, rvA); }
            else             { SetF4_12(cL2, y - 8u, rvL); SetF4_12(cA2, y - 8u, rvA); }
        }
        [loop] for (uint gy = 0u; gy < 3u; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights346_12(3u, gy, wy0, wy1, wy2);
            uint qL = QuantW12(saturate(dot(cL0, wy0) + dot(cL1, wy1) + dot(cL2, wy2)), ASTC_QUANT_16);
            uint qA = QuantW12(saturate(dot(cA0, wy0) + dot(cA1, wy1) + dot(cA2, wy2)), ASTC_QUANT_16);
            WriteBits4_12(pr, (gy * 3u + gx) * 8u, 8u, qL | (qA << 4u));
        }
    }
    return pr;
}

void PinvWeights7_12(uint g, out float4 w0, out float4 w1, out float4 w2)
{
    if (g == 0u)      { w0 = float4(+0.874894, +0.285956, -0.158232, -0.033355); w1 = float4(+0.037605, +0.000731, -0.010449, +0.001270); w2 = float4(+0.002666, -0.000682, -0.000717, +0.000314); }
    else if (g == 1u) { w0 = float4(-0.172107, +0.393387, +0.766042, +0.161481); w1 = float4(-0.182054, -0.003538, +0.050588, -0.006146); w2 = float4(-0.012905, +0.003300, +0.003470, -0.001518); }
    else if (g == 2u) { w0 = float4(+0.049896, -0.114048, -0.160237, +0.571664); w1 = float4(+0.798579, +0.015518, -0.221903, +0.026961); w2 = float4(+0.056606, -0.014474, -0.015223, +0.006660); }
    else if (g == 3u) { w0 = float4(-0.015658, +0.035789, +0.050283, -0.179392); w1 = float4(-0.077465, +0.687669, +0.685864, -0.083333); w2 = float4(-0.174960, +0.044735, +0.047052, -0.020585); }
    else if (g == 4u) { w0 = float4(+0.005176, -0.011831, -0.016622, +0.059301); w1 = float4(+0.025607, -0.227320, +0.016452, +0.817864); w2 = float4(+0.558770, -0.142871, -0.150270, +0.065743); }
    else if (g == 5u) { w0 = float4(-0.001518, +0.003470, +0.004876, -0.017396); w1 = float4(-0.007512, +0.066683, -0.004826, -0.239917); w2 = float4(+0.156101, +0.788610, +0.446984, -0.195556); }
    else              { w0 = float4(+0.000314, -0.000717, -0.001007, +0.003593); w1 = float4(+0.001552, -0.013774, +0.000997, +0.049557); w2 = float4(-0.032244, -0.162893, +0.274885, +0.879738); }
}

void PinvWeights8_12(uint g, out float4 w0, out float4 w1, out float4 w2)
{
    uint rev = (g >= 4u) ? 1u : 0u;
    uint idx = (rev != 0u) ? (7u - g) : g;
    if (idx == 0u)      { w0 = float4(+0.926263, +0.196632, -0.166951, +0.037091); w1 = float4(+0.015920, -0.011270, +0.001074, +0.002205); w2 = float4(-0.001015, -0.000052, +0.000164, -0.000061); }
    else if (idx == 1u) { w0 = float4(-0.241147, +0.643060, +0.812493, -0.180508); w1 = float4(-0.077479, +0.054845, -0.005228, -0.010730); w2 = float4(+0.004940, +0.000252, -0.000796, +0.000299); }
    else if (idx == 2u) { w0 = float4(+0.055640, -0.148373, +0.046926, +0.920619); w1 = float4(+0.286144, -0.202555, +0.019308, +0.039629); w2 = float4(-0.018246, -0.000930, +0.002941, -0.001103); }
    else                { w0 = float4(-0.014973, +0.039927, -0.012628, -0.247740); w1 = float4(+0.538088, +0.877551, -0.083650, -0.171689); w2 = float4(+0.079047, +0.004029, -0.012740, +0.004777); }
    if (rev != 0u) { float4 rw0 = w2.wzyx; float4 rw1 = w1.wzyx; float4 rw2 = w0.wzyx; w0 = rw0; w1 = rw1; w2 = rw2; }
}

uint4 QuantGridFast56_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
        if (gw == 12u)
        {
            uint useHi = (gx >= 6u) ? 1u : 0u;
            uint sh = ((gx >= 6u) ? (gx - 6u) : gx) * 5u;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 31u) * (1.0 / 31.0);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
        }
        else
        {
            float4 wx0, wx1, wx2;
            PinvWeights56_12(gw, gx, wx0, wx1, wx2);
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 12u)
            {
                v = (gy < 4u) ? PickF4_12(col0, gy) : ((gy < 8u) ? PickF4_12(col1, gy - 4u) : PickF4_12(col2, gy - 8u));
            }
            else
            {
                float4 wy0, wy1, wy2;
                PinvWeights56_12(gh, gy, wy0, wy1, wy2);
                v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            }
            WriteBits4_12(pr, (gy * gw + gx) * bpr, bpr, QuantW12(saturate((v - lo01) * invSpan01), q));
        }
    }
    return pr;
}

uint4 QuantGridPinv7_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 c01 = 0u, c23 = 0u, c45 = 0u; uint2 c6 = 0u;
    [loop] for (uint y = 0u; y < 12u; ++y)
    {
        uint lo, hi;
        GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
        float4 r0, r1, r2;
        UnpackRow12_5bit(lo, hi, r0, r1, r2);
        uint sh = ((y >= 6u) ? (y - 6u) : y) * 5u;
        [unroll] for (uint gx = 0u; gx < 7u; ++gx)
        {
            float4 wx0, wx1, wx2;
            PinvWeights7_12(gx, wx0, wx1, wx2);
            float hv = saturate((dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2) - lo01) * invSpan01);
            uint hb5 = (uint)clamp(floor(hv * 31.0 + 0.5), 0.0, 31.0) << sh;
            if (y < 6u)
            {
                if (gx == 0u) c01.x |= hb5; else if (gx == 1u) c01.z |= hb5;
                else if (gx == 2u) c23.x |= hb5; else if (gx == 3u) c23.z |= hb5;
                else if (gx == 4u) c45.x |= hb5; else if (gx == 5u) c45.z |= hb5;
                else c6.x |= hb5;
            }
            else
            {
                if (gx == 0u) c01.y |= hb5; else if (gx == 1u) c01.w |= hb5;
                else if (gx == 2u) c23.y |= hb5; else if (gx == 3u) c23.w |= hb5;
                else if (gx == 4u) c45.y |= hb5; else if (gx == 5u) c45.w |= hb5;
                else c6.y |= hb5;
            }
        }
    }
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < 7u; ++gx)
    {
        uint2 lh = (gx == 0u) ? c01.xy : ((gx == 1u) ? c01.zw : ((gx == 2u) ? c23.xy : ((gx == 3u) ? c23.zw : ((gx == 4u) ? c45.xy : ((gx == 5u) ? c45.zw : c6)))));
        float4 col0, col1, col2;
        UnpackRow12_5bit(lh.x, lh.y, col0, col1, col2);
        [loop] for (uint gy = 0u; gy < 7u; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights7_12(gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            uint qw = QuantW12(saturate(v), q);
            if (bpr == 2u) WriteBits4_Even2_12(pr, gy * 7u + gx, qw);
            else           WriteBits4_12(pr, (gy * 7u + gx) * bpr, bpr, qw);
        }
    }
    return pr;
}

#if !defined(ASTC12_FAST_ONLY)
uint4 QuantGridPinv76_Q4_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom)
{
    uint gw = (horizDom != 0u) ? 7u : 6u;
    uint gh = (horizDom != 0u) ? 6u : 7u;
    uint4 c01 = 0u, c23 = 0u, c45 = 0u; uint2 c6 = 0u;
    [loop] for (uint y = 0u; y < 12u; ++y)
    {
        uint lo, hi;
        GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
        float4 r0, r1, r2;
        UnpackRow12_5bit(lo, hi, r0, r1, r2);
        uint sh = ((y >= 6u) ? (y - 6u) : y) * 5u;
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            float4 wx0, wx1, wx2;
            if (gw == 7u) PinvWeights7_12(gx, wx0, wx1, wx2);
            else          PinvWeights56_12(6u, gx, wx0, wx1, wx2);
            float hv = saturate(dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2));
            uint hb5 = (uint)clamp(floor(hv * 31.0 + 0.5), 0.0, 31.0) << sh;
            if (y < 6u)
            {
                if (gx == 0u) c01.x |= hb5; else if (gx == 1u) c01.z |= hb5;
                else if (gx == 2u) c23.x |= hb5; else if (gx == 3u) c23.z |= hb5;
                else if (gx == 4u) c45.x |= hb5; else if (gx == 5u) c45.z |= hb5;
                else c6.x |= hb5;
            }
            else
            {
                if (gx == 0u) c01.y |= hb5; else if (gx == 1u) c01.w |= hb5;
                else if (gx == 2u) c23.y |= hb5; else if (gx == 3u) c23.w |= hb5;
                else if (gx == 4u) c45.y |= hb5; else if (gx == 5u) c45.w |= hb5;
                else c6.y |= hb5;
            }
        }
    }
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        uint2 lh = (gx == 0u) ? c01.xy : ((gx == 1u) ? c01.zw : ((gx == 2u) ? c23.xy : ((gx == 3u) ? c23.zw : ((gx == 4u) ? c45.xy : ((gx == 5u) ? c45.zw : c6)))));
        float4 col0, col1, col2;
        UnpackRow12_5bit(lh.x, lh.y, col0, col1, col2);
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1, wy2;
            if (gh == 7u) PinvWeights7_12(gy, wy0, wy1, wy2);
            else          PinvWeights56_12(6u, gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            WriteBits4_Even2_12(pr, gy * gw + gx, QuantW12(saturate(v), ASTC_QUANT_4));
        }
    }
    return pr;
}

uint4 QuantGridPinv86_Q4_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        // 8x6 Q4: collapse Y (6 rows) first in full float precision, then dot along X (8 cols)
        [loop] for (uint gy = 0u; gy < 6u; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights56_12(6u, gy, wy0, wy1, wy2);
            float4 h0 = 0.0, h1 = 0.0, h2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float wy = (y < 4u) ? PickF4_12(wy0, y) : ((y < 8u) ? PickF4_12(wy1, y - 4u) : PickF4_12(wy2, y - 8u));
                h0 += r0 * wy; h1 += r1 * wy; h2 += r2 * wy;
            }
            [loop] for (uint gx = 0u; gx < 8u; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeights8_12(gx, wx0, wx1, wx2);
                float v = dot(h0, wx0) + dot(h1, wx1) + dot(h2, wx2);
                WriteBits4_Even2_12(pr, gy * 8u + gx, QuantW12(saturate(v), ASTC_QUANT_4));
            }
        }
    }
    else
    {
        // 6x8 Q4: collapse X (6 cols) first in full float precision, then dot along Y (8 rows)
        [loop] for (uint gx = 0u; gx < 6u; ++gx)
        {
            float4 wx0, wx1, wx2;
            PinvWeights56_12(6u, gx, wx0, wx1, wx2);
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            [loop] for (uint gy = 0u; gy < 8u; ++gy)
            {
                float4 wy0, wy1, wy2;
                PinvWeights8_12(gy, wy0, wy1, wy2);
                float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                WriteBits4_Even2_12(pr, gy * 6u + gx, QuantW12(saturate(v), ASTC_QUANT_4));
            }
        }
    }
    return pr;
}

void PinvWeights9_12(uint g, out float4 w0, out float4 w1, out float4 w2)
{
    uint rev = (g >= 5u) ? 1u : 0u;
    uint idx = (rev != 0u) ? (8u - g) : g;
    if (idx == 0u)      { w0 = float4(+0.981565, +0.073739, -0.098319, +0.053687); w1 = float4(-0.009699, -0.002596, +0.002596, -0.001045); w2 = float4(+0.000035, +0.000084, -0.000063, +0.000016); }
    else if (idx == 1u) { w0 = float4(-0.228870, +0.915480, +0.557138, -0.304225); w1 = float4(+0.054961, +0.014711, -0.014711, +0.005924); w2 = float4(-0.000200, -0.000474, +0.000356, -0.000089); }
    else if (idx == 2u) { w0 = float4(+0.069533, -0.278133, +0.370844, +1.045615); w1 = float4(-0.188899, -0.050561, +0.050561, -0.020362); w2 = float4(+0.000689, +0.001630, -0.001222, +0.000306); }
    else if (idx == 3u) { w0 = float4(-0.014981, +0.059924, -0.079899, -0.033767); w1 = float4(+0.998264, +0.187890, -0.187890, +0.075668); w2 = float4(-0.002560, -0.006056, +0.004542, -0.001136); }
    else                { w0 = float4(+0.004835, -0.019340, +0.025787, +0.010898); w1 = float4(-0.322180, +0.800000, +0.800000, -0.322180); w2 = float4(+0.010898, +0.025787, -0.019340, +0.004835); }
    if (rev != 0u) { float4 rw0 = w2.wzyx; float4 rw1 = w1.wzyx; float4 rw2 = w0.wzyx; w0 = rw0; w1 = rw1; w2 = rw2; }
}

uint4 QuantGridPinv87_Q3_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        // 8x7 Q3: collapse Y (7 rows) first in full float precision, then dot along X (8 cols)
        [loop] for (uint gy = 0u; gy < 7u; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights7_12(gy, wy0, wy1, wy2);
            float4 h0 = 0.0, h1 = 0.0, h2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float wy = (y < 4u) ? PickF4_12(wy0, y) : ((y < 8u) ? PickF4_12(wy1, y - 4u) : PickF4_12(wy2, y - 8u));
                h0 += r0 * wy; h1 += r1 * wy; h2 += r2 * wy;
            }
            [loop] for (uint gx = 0u; gx < 8u; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeights8_12(gx, wx0, wx1, wx2);
                float v = dot(h0, wx0) + dot(h1, wx1) + dot(h2, wx2);
                WriteBits4_Even2_12(pr, gy * 8u + gx, QuantW12(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    else
    {
        // 7x8 Q3: collapse X (7 cols) first in full float precision, then dot along Y (8 rows)
        [loop] for (uint gx = 0u; gx < 7u; ++gx)
        {
            float4 wx0, wx1, wx2;
            PinvWeights7_12(gx, wx0, wx1, wx2);
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            [loop] for (uint gy = 0u; gy < 8u; ++gy)
            {
                float4 wy0, wy1, wy2;
                PinvWeights8_12(gy, wy0, wy1, wy2);
                float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                WriteBits4_Even2_12(pr, gy * 7u + gx, QuantW12(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    return pr;
}

uint4 QuantGridPinv96_Q3_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        [loop] for (uint gy = 0u; gy < 6u; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights56_12(6u, gy, wy0, wy1, wy2);
            float4 h0 = 0.0, h1 = 0.0, h2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float wy = (y < 4u) ? PickF4_12(wy0, y) : ((y < 8u) ? PickF4_12(wy1, y - 4u) : PickF4_12(wy2, y - 8u));
                h0 += r0 * wy; h1 += r1 * wy; h2 += r2 * wy;
            }
            [loop] for (uint gx = 0u; gx < 9u; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeights9_12(gx, wx0, wx1, wx2);
                float v = dot(h0, wx0) + dot(h1, wx1) + dot(h2, wx2);
                WriteBits4_Even2_12(pr, gy * 9u + gx, QuantW12(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    else
    {
        [loop] for (uint gx = 0u; gx < 6u; ++gx)
        {
            float4 wx0, wx1, wx2;
            PinvWeights56_12(6u, gx, wx0, wx1, wx2);
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            [loop] for (uint gy = 0u; gy < 9u; ++gy)
            {
                float4 wy0, wy1, wy2;
                PinvWeights9_12(gy, wy0, wy1, wy2);
                float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                WriteBits4_Even2_12(pr, gy * 6u + gx, QuantW12(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    return pr;
}

void PinvWeights10_12(uint g, out float4 w0, out float4 w1, out float4 w2)
{
    if (g == 0u)      { w0 = float4(+0.997423, +0.013745, -0.029782, +0.033091); w1 = float4(-0.019303, +0.005195, -0.000358, -0.000044); w2 = float4(+0.000076, -0.000068, +0.000032, -0.000006); }
    else if (g == 1u) { w0 = float4(-0.213257, +1.137371, +0.202363, -0.224847); w1 = float4(+0.131161, -0.035301, +0.002435, +0.000301); w2 = float4(-0.000516, +0.000464, -0.000214, +0.000040); }
    else if (g == 2u) { w0 = float4(+0.080304, -0.428286, +0.927952, +0.746720); w1 = float4(-0.435587, +0.117235, -0.008088, -0.001000); w2 = float4(+0.001714, -0.001542, +0.000712, -0.000133); }
    else if (g == 3u) { w0 = float4(-0.027611, +0.147261, -0.319065, +0.354517); w1 = float4(+1.126532, -0.303198, +0.020918, +0.002586); w2 = float4(-0.004432, +0.003989, -0.001841, +0.000345); }
    else if (g == 4u) { w0 = float4(+0.005622, -0.029986, +0.064971, -0.072189); w1 = float4(+0.042111, +1.065236, -0.073493, -0.009084); w2 = float4(+0.015572, -0.014015, +0.006468, -0.001213); }
    else if (g == 5u) { w0 = float4(-0.001213, +0.006468, -0.014015, +0.015572); w1 = float4(-0.009084, -0.149521, +1.139574, +0.048871); w2 = float4(-0.083778, +0.075400, -0.034800, +0.006525); }
    else if (g == 6u) { w0 = float4(+0.000345, -0.001841, +0.003989, -0.004432); w1 = float4(+0.002586, +0.042558, -0.324356, +1.124608); w2 = float4(+0.357815, -0.322034, +0.148631, -0.027868); }
    else if (g == 7u) { w0 = float4(-0.000133, +0.000712, -0.001542, +0.001714); w1 = float4(-0.001000, -0.016456, +0.125416, -0.434843); w2 = float4(+0.745444, +0.929100, -0.428815, +0.080403); }
    else if (g == 8u) { w0 = float4(+0.000040, -0.000214, +0.000464, -0.000516); w1 = float4(+0.000301, +0.004955, -0.037764, +0.130937); w2 = float4(-0.224463, +0.202017, +1.137531, -0.213287); }
    else              { w0 = float4(-0.000006, +0.000032, -0.000068, +0.000076); w1 = float4(-0.000044, -0.000729, +0.005558, -0.019270); w2 = float4(+0.033034, -0.029731, +0.013722, +0.997427); }
}

uint4 QuantGridPinv106_Q3_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        // 10x6 Q3: collapse Y (6 rows) first in full float precision, then dot along X (10 cols)
        [loop] for (uint gy = 0u; gy < 6u; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights56_12(6u, gy, wy0, wy1, wy2);
            float4 h0 = 0.0, h1 = 0.0, h2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float wy = (y < 4u) ? PickF4_12(wy0, y) : ((y < 8u) ? PickF4_12(wy1, y - 4u) : PickF4_12(wy2, y - 8u));
                h0 += r0 * wy; h1 += r1 * wy; h2 += r2 * wy;
            }
            [loop] for (uint gx = 0u; gx < 10u; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeights10_12(gx, wx0, wx1, wx2);
                float v = dot(h0, wx0) + dot(h1, wx1) + dot(h2, wx2);
                WriteBits4_Even2_12(pr, gy * 10u + gx, QuantW12(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    else
    {
        // 6x10 Q3: collapse X (6 cols) first in full float precision, then dot along Y (10 rows)
        [loop] for (uint gx = 0u; gx < 6u; ++gx)
        {
            float4 wx0, wx1, wx2;
            PinvWeights56_12(6u, gx, wx0, wx1, wx2);
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float4 r0, r1, r2;
                UnpackRow12_5bit(lo, hi, r0, r1, r2);
                float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            [loop] for (uint gy = 0u; gy < 10u; ++gy)
            {
                float4 wy0, wy1, wy2;
                PinvWeights10_12(gy, wy0, wy1, wy2);
                float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                WriteBits4_Even2_12(pr, gy * 6u + gx, QuantW12(saturate(v), ASTC_QUANT_3));
            }
        }
    }
    return pr;
}
#endif

uint4 QuantGridPinvDp_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 wx0, wx1, wx2;
        PinvWeights456_12(gw, gx, wx0, wx1, wx2);
        float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
            if (y < 4u)      SetF4_12(col0, y, rv);
            else if (y < 8u) SetF4_12(col1, y - 4u, rv);
            else             SetF4_12(col2, y - 8u, rv);
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float4 wy0, wy1, wy2;
            PinvWeights456_12(gh, gy, wy0, wy1, wy2);
            float v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
            WriteBits4_12(pr, (gy * gw + gx) * bpr, bpr, QuantW12(saturate(v), q));
        }
    }
    return pr;
}

uint4 QuantGridFast212_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    float4 w0_0 = float4(+0.284591, +0.259434, +0.209119, +0.183962);
    float4 w1_0 = float4(+0.133648, +0.108491, +0.058176, +0.033019);
    float4 w2_0 = float4(-0.017296, -0.042453, -0.092767, -0.117925);
    float4 w0_1 = float4(-0.117925, -0.092767, -0.042453, -0.017296);
    float4 w1_1 = float4(+0.033019, +0.058176, +0.108491, +0.133648);
    float4 w2_1 = float4(+0.183962, +0.209119, +0.259434, +0.284591);
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 12u; ++gx)
        {
            uint useHi = (gx >= 6u) ? 1u : 0u;
            uint sh = ((gx >= 6u) ? (gx - 6u) : gx) * 5u;
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 31u) * (1.0 / 31.0);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            float v0 = (dot(col0, w0_0) + dot(col1, w1_0) + dot(col2, w2_0) - lo01) * invSpan01;
            float v1 = (dot(col0, w0_1) + dot(col1, w1_1) + dot(col2, w2_1) - lo01) * invSpan01;
            WriteBits4_12(pr, gx * bpr, bpr, QuantW12(saturate(v0), q));
            WriteBits4_12(pr, (12u + gx) * bpr, bpr, QuantW12(saturate(v1), q));
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            float v0 = (dot(r0, w0_0) + dot(r1, w1_0) + dot(r2, w2_0) - lo01) * invSpan01;
            float v1 = (dot(r0, w0_1) + dot(r1, w1_1) + dot(r2, w2_1) - lo01) * invSpan01;
            uint rowBits = QuantW12(saturate(v0), q) | (QuantW12(saturate(v1), q) << bpr);
            WriteBits4_12(pr, y * 2u * bpr, 2u * bpr, rowBits);
        }
    }
    return pr;
}

uint4 QuantGridFast312_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    float4 w0_0 = float4(+0.478487, +0.366449, +0.254411, +0.142374);
    float4 w1_0 = float4(+0.030336, -0.081702, -0.108774, -0.077955);
    float4 w2_0 = float4(-0.047136, -0.016316, +0.014503, +0.045323);
    float4 w0_1 = float4(-0.119048, -0.038095, +0.042857, +0.123810);
    float4 w1_1 = float4(+0.204762, +0.285714, +0.285714, +0.204762);
    float4 w2_1 = float4(+0.123810, +0.042857, -0.038095, -0.119048);
    float4 w0_2 = float4(+0.045323, +0.014503, -0.016316, -0.047136);
    float4 w1_2 = float4(-0.077955, -0.108774, -0.081702, +0.030336);
    float4 w2_2 = float4(+0.142374, +0.254411, +0.366449, +0.478487);
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 12u; ++gx)
        {
            uint useHi = (gx >= 6u) ? 1u : 0u;
            uint sh = ((gx >= 6u) ? (gx - 6u) : gx) * 5u;
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 31u) * (1.0 / 31.0);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            float v0 = (dot(col0, w0_0) + dot(col1, w1_0) + dot(col2, w2_0) - lo01) * invSpan01;
            float v1 = (dot(col0, w0_1) + dot(col1, w1_1) + dot(col2, w2_1) - lo01) * invSpan01;
            float v2 = (dot(col0, w0_2) + dot(col1, w1_2) + dot(col2, w2_2) - lo01) * invSpan01;
            WriteBits4_12(pr, gx * bpr, bpr, QuantW12(saturate(v0), q));
            WriteBits4_12(pr, (12u + gx) * bpr, bpr, QuantW12(saturate(v1), q));
            WriteBits4_12(pr, (24u + gx) * bpr, bpr, QuantW12(saturate(v2), q));
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            float v0 = (dot(r0, w0_0) + dot(r1, w1_0) + dot(r2, w2_0) - lo01) * invSpan01;
            float v1 = (dot(r0, w0_1) + dot(r1, w1_1) + dot(r2, w2_1) - lo01) * invSpan01;
            float v2 = (dot(r0, w0_2) + dot(r1, w1_2) + dot(r2, w2_2) - lo01) * invSpan01;
            uint rowBits = QuantW12(saturate(v0), q)
                         | (QuantW12(saturate(v1), q) << bpr)
                         | (QuantW12(saturate(v2), q) << (bpr * 2u));
            WriteBits4_12(pr, y * 3u * bpr, 3u * bpr, rowBits);
        }
    }
    return pr;
}

uint4 QuantGridFast412_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 12u; ++gx)
        {
            uint useHi = (gx >= 6u) ? 1u : 0u;
            uint sh = ((gx >= 6u) ? (gx - 6u) : gx) * 5u;
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 31u) * (1.0 / 31.0);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            [unroll] for (uint gy = 0u; gy < 4u; ++gy)
            {
                float4 wy0, wy1, wy2;
                PinvWeights456_12(4u, gy, wy0, wy1, wy2);
                float v = (dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2) - lo01) * invSpan01;
                WriteBits4_12(pr, (gy * 12u + gx) * bpr, bpr, QuantW12(saturate(v), q));
            }
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [unroll] for (uint gx = 0u; gx < 4u; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeights456_12(4u, gx, wx0, wx1, wx2);
                float v = (dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2) - lo01) * invSpan01;
                rowBits |= QuantW12(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_12(pr, y * 4u * bpr, 4u * bpr, rowBits);
        }
    }
    return pr;
}

uint4 QuantGridFast512_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint horizDom, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 12u; ++gx)
        {
            uint useHi = (gx >= 6u) ? 1u : 0u;
            uint sh = ((gx >= 6u) ? (gx - 6u) : gx) * 5u;
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            [loop] for (uint y = 0u; y < 12u; ++y)
            {
                uint lo, hi;
                GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 31u) * (1.0 / 31.0);
                if (y < 4u)      SetF4_12(col0, y, rv);
                else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                else             SetF4_12(col2, y - 8u, rv);
            }
            [unroll] for (uint gy = 0u; gy < 5u; ++gy)
            {
                float4 wy0, wy1, wy2;
                PinvWeights56_12(5u, gy, wy0, wy1, wy2);
                float v = (dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2) - lo01) * invSpan01;
                WriteBits4_12(pr, (gy * 12u + gx) * bpr, bpr, QuantW12(saturate(v), q));
            }
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [unroll] for (uint gx = 0u; gx < 5u; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeights56_12(5u, gx, wx0, wx1, wx2);
                float v = (dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2) - lo01) * invSpan01;
                rowBits |= QuantW12(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_12(pr, y * 5u * bpr, 5u * bpr, rowBits);
        }
    }
    return pr;
}

void PinvWeightsP2_12(uint N, uint g, out float4 w0, out float4 w1, out float4 w2)
{
    uint rev = (g * 2u >= N) ? 1u : 0u;
    uint idx = (rev != 0u) ? (N - 1u - g) : g;
    if (N == 4u)
    {
        if (idx == 0u) { w0 = float4(+0.609802, +0.418536, +0.179453, -0.011813); w1 = float4(-0.143045, -0.081952, -0.033078, +0.028014); w2 = float4(+0.030218, +0.016866, +0.000176, -0.013177); }
        else           { w0 = float4(-0.155263, +0.002070, +0.198737, +0.356070); w1 = float4(+0.436763, +0.250228, +0.100999, -0.085536); w2 = float4(-0.092266, -0.051497, -0.000536, +0.040232); }
    }
    else if (N == 3u)
    {
        if (idx == 0u) { w0 = float4(+0.478487, +0.366449, +0.254411, +0.142374); w1 = float4(+0.030336, -0.081702, -0.108774, -0.077955); w2 = float4(-0.047136, -0.016316, +0.014503, +0.045323); }
        else           { w0 = float4(-0.119048, -0.038095, +0.042857, +0.123810); w1 = float4(+0.204762, +0.285714, +0.285714, +0.204762); w2 = float4(+0.123810, +0.042857, -0.038095, -0.119048); }
    }
    else
    {
        w0 = float4(+0.284591, +0.259434, +0.209119, +0.183962); w1 = float4(+0.133648, +0.108491, +0.058176, +0.033019); w2 = float4(-0.017296, -0.042453, -0.092767, -0.117925);
    }
    if (rev != 0u) { float4 rw0 = w2.wzyx; float4 rw1 = w1.wzyx; float4 rw2 = w0.wzyx; w0 = rw0; w1 = rw1; w2 = rw2; }
}

uint4 QuantGridPinvP2_12(uint4 t0, uint4 t1, uint4 t2, uint4 t3, uint4 t4, uint4 t5, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    if (gh == 12u && gw < 12u)
    {
        [loop] for (uint y = 0u; y < 12u; ++y)
        {
            uint lo, hi;
            GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
            float4 r0, r1, r2;
            UnpackRow12_5bit(lo, hi, r0, r1, r2);
            uint rowBits = 0u;
            [loop] for (uint gx = 0u; gx < gw; ++gx)
            {
                float4 wx0, wx1, wx2;
                PinvWeightsP2_12(gw, gx, wx0, wx1, wx2);
                float v = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                rowBits |= QuantW12(saturate(v), q) << (gx * bpr);
            }
            WriteBits4_12(pr, y * gw * bpr, gw * bpr, rowBits);
        }
    }
    else
    {
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            float4 col0 = 0.0, col1 = 0.0, col2 = 0.0;
            if (gw == 12u)
            {
                uint useHi = (gx >= 6u) ? 1u : 0u;
                uint sh = ((gx >= 6u) ? (gx - 6u) : gx) * 5u;
                [loop] for (uint y = 0u; y < 12u; ++y)
                {
                    uint lo, hi;
                    GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                    float rv = (float)((((useHi != 0u) ? hi : lo) >> sh) & 31u) * (1.0 / 31.0);
                    if (y < 4u)      SetF4_12(col0, y, rv);
                    else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                    else             SetF4_12(col2, y - 8u, rv);
                }
            }
            else
            {
                float4 wx0, wx1, wx2;
                PinvWeightsP2_12(gw, gx, wx0, wx1, wx2);
                [loop] for (uint y = 0u; y < 12u; ++y)
                {
                    uint lo, hi;
                    GetRow12_5bit(t0, t1, t2, t3, t4, t5, y, lo, hi);
                    float4 r0, r1, r2;
                    UnpackRow12_5bit(lo, hi, r0, r1, r2);
                    float rv = dot(r0, wx0) + dot(r1, wx1) + dot(r2, wx2);
                    if (y < 4u)      SetF4_12(col0, y, rv);
                    else if (y < 8u) SetF4_12(col1, y - 4u, rv);
                    else             SetF4_12(col2, y - 8u, rv);
                }
            }
            [loop] for (uint gy = 0u; gy < gh; ++gy)
            {
                float v;
                if (gh == 12u)
                {
                    v = (gy < 4u) ? PickF4_12(col0, gy) : ((gy < 8u) ? PickF4_12(col1, gy - 4u) : PickF4_12(col2, gy - 8u));
                }
                else
                {
                    float4 wy0, wy1, wy2;
                    PinvWeightsP2_12(gh, gy, wy0, wy1, wy2);
                    v = dot(col0, wy0) + dot(col1, wy1) + dot(col2, wy2);
                }
                WriteBits4_12(pr, (gy * gw + gx) * bpr, bpr, QuantW12(saturate(v), q));
            }
        }
    }
    return pr;
}

// ---------- Exact 36-tap Bilinear Box Average for 12x12 (2x2 exact boxes at {1,3,5,7,9,11}!) ----------

float BilinCoord6_12(uint g)
{
    return (float)g * 2.0 + 1.0;
}

uint PackRgb30_12(float3 cf)
{
    uint3 u = (uint3)clamp(floor(cf * 4.0 + 0.5), 0.0, 1020.0);
    return u.r | (u.g << 10u) | (u.b << 20u);
}

float3 UnpackRgb30_12(uint pk)
{
    return float3((float)(pk & 1023u), (float)((pk >> 10u) & 1023u), (float)((pk >> 20u) & 1023u)) * 0.25;
}

void SetRow6_Rgb30_12(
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

void UnpackRow6_Rgb30_12(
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
    s0 = UnpackRgb30_12(a.x); s1 = UnpackRgb30_12(a.y); s2 = UnpackRgb30_12(a.z);
    s3 = UnpackRgb30_12(a.w); s4 = UnpackRgb30_12(b.x); s5 = UnpackRgb30_12(b.y);
}

void SetRow6_16bit_12(inout uint4 q0, inout uint4 q1, inout uint4 q2, inout uint4 q3, inout uint4 q4, uint y, uint w01, uint w23, uint w45)
{
    if (y == 0u)      { q0.x = w01; q0.y = w23; q0.z = w45; }
    else if (y == 1u) { q0.w = w01; q1.x = w23; q1.y = w45; }
    else if (y == 2u) { q1.z = w01; q1.w = w23; q2.x = w45; }
    else if (y == 3u) { q2.y = w01; q2.z = w23; q2.w = w45; }
    else if (y == 4u) { q3.x = w01; q3.y = w23; q3.z = w45; }
    else              { q3.w = w01; q4.x = w23; q4.y = w45; q4.z = 0u; q4.w = 0u; }
}

void UnpackRow6_16bit_12(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, uint y, out float4 v03, out float2 v45)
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

float DotM6_N_12(uint N, uint g, float4 v03, float2 v45)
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
        if (idx == 0u)      { w0 = float4(+1.29495, -0.37364, +0.09210, -0.01518); w1 = float2(+0.00184, -0.00007); }
        else if (idx == 1u) { w0 = float4(-0.05338, +1.33442, -0.32893, +0.05421); w1 = float2(-0.00658, +0.00026); }
        else                { w0 = float4(+0.00658, -0.16447, +1.35521, -0.22334); w1 = float2(+0.02710, -0.00108); }
    }
    else if (N == 4u)
    {
        if (idx == 0u)      { w0 = float4(+1.09754, +0.12687, -0.29209, +0.01725); w1 = float2(+0.07842, -0.02801); }
        else                { w0 = float4(-0.22358, +0.62603, +0.77773, -0.04594); w1 = float2(-0.20881, +0.07458); }
    }
    else if (N == 3u)
    {
        if (idx == 0u)      { w0 = float4(+0.88090, +0.40216, -0.07657, -0.21510); w1 = float2(-0.06883, +0.07744); }
        else                { w0 = float4(-0.18750, +0.16667, +0.52083, +0.52083); w1 = float2(+0.16667, -0.18750); }
    }
    else if (N == 2u)
    {
        w0 = float4(+0.54762, +0.39524, +0.24286, +0.09048); w1 = float2(-0.06190, -0.21429);
    }
    else if (N == 5u)
    {
        if (idx == 0u)      { w0 = float4(+1.26843, -0.24482, -0.08338, +0.09787); w1 = float2(-0.04504, +0.00693); }
        else if (idx == 1u) { w0 = float4(-0.17420, +1.13228, +0.20614, -0.26894); w1 = float2(+0.12376, -0.01904); }
        else                { w0 = float4(+0.05797, -0.37681, +0.81884, +0.81884); w1 = float2(-0.37681, +0.05797); }
    }
    else // N == 12u (exact M6 @ pinv(B @ M6))
    {
        if (idx == 0u)      { w0 = float4(+1.294945, -0.373637, +0.092101, -0.015178); w1 = float2(+0.001842, -0.000074); }
        else if (idx == 1u) { w0 = float4(+0.705055, +0.373637, -0.092101, +0.015178); w1 = float2(-0.001842, +0.000074); }
        else if (idx == 2u) { w0 = float4(+0.030893, +1.227664, -0.302619, +0.049872); w1 = float2(-0.006052, +0.000242); }
        else if (idx == 3u) { w0 = float4(-0.030893, +0.772336, +0.302619, -0.049872); w1 = float2(+0.006052, -0.000242); }
        else if (idx == 4u) { w0 = float4(-0.004663, +0.116574, +1.039430, -0.171298); w1 = float2(+0.020789, -0.000832); }
        else                { w0 = float4(+0.004663, -0.116574, +0.960570, +0.171298); w1 = float2(-0.020789, +0.000832); }
    }
    return dot(a, w0) + dot(b, w1);
}

uint4 QuantGridBilin6Rows_12(
    float4 r0_03, float2 r0_45, float4 r1_03, float2 r1_45, float4 r2_03, float2 r2_45,
    float4 r3_03, float2 r3_45, float4 r4_03, float2 r4_45, float4 r5_03, float2 r5_45,
    uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col03 = float4(
            DotM6_N_12(gw, gx, r0_03, r0_45),
            DotM6_N_12(gw, gx, r1_03, r1_45),
            DotM6_N_12(gw, gx, r2_03, r2_45),
            DotM6_N_12(gw, gx, r3_03, r3_45));
        float2 col45 = float2(
            DotM6_N_12(gw, gx, r4_03, r4_45),
            DotM6_N_12(gw, gx, r5_03, r5_45));
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v = (DotM6_N_12(gh, gy, col03, col45) - lo01) * invSpan01;
            WriteBits4_12(pr, (gy * gw + gx) * bpr, bpr, QuantW12(saturate(v), q));
        }
    }
    return pr;
}

uint4 QuantGridBilin6_16_12(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, uint gw, uint gh, uint q, uint bpr, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 0u, r0_03, r0_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 1u, r1_03, r1_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 2u, r2_03, r2_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 3u, r3_03, r3_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 4u, r4_03, r4_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 5u, r5_03, r5_45);
    return QuantGridBilin6Rows_12(r0_03, r0_45, r1_03, r1_45, r2_03, r2_45, r3_03, r3_45, r4_03, r4_45, r5_03, r5_45, gw, gh, q, bpr, lo01, invSpan01);
}

float DotM6_4_12(uint g, float4 v03, float2 v45)
{
    float4 a = (g >= 2u) ? float4(v45.y, v45.x, v03.w, v03.z) : v03;
    float2 b = (g >= 2u) ? float2(v03.y, v03.x) : v45;
    uint idx = (g >= 2u) ? (3u - g) : g;
    float4 w0 = (idx == 0u) ? float4(+1.09754, +0.12687, -0.29209, +0.01725)
                            : float4(-0.22358, +0.62603, +0.77773, -0.04594);
    float2 w1 = (idx == 0u) ? float2(+0.07842, -0.02801)
                            : float2(-0.20881, +0.07458);
    return dot(a, w0) + dot(b, w1);
}

float DotM6_6_12(uint g, float4 v03, float2 v45)
{
    float4 a = (g >= 3u) ? float4(v45.y, v45.x, v03.w, v03.z) : v03;
    float2 b = (g >= 3u) ? float2(v03.y, v03.x) : v45;
    uint idx = (g >= 3u) ? (5u - g) : g;
    float4 w0 = (idx == 0u) ? float4(+1.29495, -0.37364, +0.09210, -0.01518)
              : ((idx == 1u) ? float4(-0.05338, +1.33442, -0.32893, +0.05421)
                             : float4(+0.00658, -0.16447, +1.35521, -0.22334));
    float2 w1 = (idx == 0u) ? float2(+0.00184, -0.00007)
              : ((idx == 1u) ? float2(-0.00658, +0.00026)
                             : float2(+0.02710, -0.00108));
    return dot(a, w0) + dot(b, w1);
}

uint4 QuantGridBilin6Rows_4x4_12(
    float4 r0_03, float2 r0_45, float4 r1_03, float2 r1_45, float4 r2_03, float2 r2_45,
    float4 r3_03, float2 r3_45, float4 r4_03, float2 r4_45, float4 r5_03, float2 r5_45,
    uint q, uint bpr, float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < 4u; ++gx)
    {
        float4 col03 = float4(
            DotM6_4_12(gx, r0_03, r0_45),
            DotM6_4_12(gx, r1_03, r1_45),
            DotM6_4_12(gx, r2_03, r2_45),
            DotM6_4_12(gx, r3_03, r3_45));
        float2 col45 = float2(
            DotM6_4_12(gx, r4_03, r4_45),
            DotM6_4_12(gx, r5_03, r5_45));
        [loop] for (uint gy = 0u; gy < 4u; ++gy)
        {
            uint qw = QuantW12(saturate((DotM6_4_12(gy, col03, col45) - lo01) * invSpan01), q);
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

uint4 QuantGridBilin6Rows_6x6_Q4_12(
    float4 r0_03, float2 r0_45, float4 r1_03, float2 r1_45, float4 r2_03, float2 r2_45,
    float4 r3_03, float2 r3_45, float4 r4_03, float2 r4_45, float4 r5_03, float2 r5_45,
    float lo01, float invSpan01)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < 6u; ++gx)
    {
        float4 col03 = float4(
            DotM6_6_12(gx, r0_03, r0_45),
            DotM6_6_12(gx, r1_03, r1_45),
            DotM6_6_12(gx, r2_03, r2_45),
            DotM6_6_12(gx, r3_03, r3_45));
        float2 col45 = float2(
            DotM6_6_12(gx, r4_03, r4_45),
            DotM6_6_12(gx, r5_03, r5_45));
        [loop] for (uint gy = 0u; gy < 6u; ++gy)
        {
            uint qw = QuantW12(saturate((DotM6_6_12(gy, col03, col45) - lo01) * invSpan01), ASTC_QUANT_4);
            uint bp = (gy * 6u + gx) << 1u;
            if (bp < 32u)      pr.x |= qw << bp;
            else if (bp < 64u) pr.y |= qw << (bp - 32u);
            else               pr.z |= qw << (bp - 64u);
        }
    }
    return pr;
}

uint4 QuantGridBilin6_16_4x4_12(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, uint q, uint bpr, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 0u, r0_03, r0_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 1u, r1_03, r1_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 2u, r2_03, r2_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 3u, r3_03, r3_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 4u, r4_03, r4_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 5u, r5_03, r5_45);
    return QuantGridBilin6Rows_4x4_12(r0_03, r0_45, r1_03, r1_45, r2_03, r2_45, r3_03, r3_45, r4_03, r4_45, r5_03, r5_45, q, bpr, lo01, invSpan01);
}

uint4 QuantGridBilin6_16_6x6_Q4_12(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 0u, r0_03, r0_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 1u, r1_03, r1_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 2u, r2_03, r2_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 3u, r3_03, r3_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 4u, r4_03, r4_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 5u, r5_03, r5_45);
    return QuantGridBilin6Rows_6x6_Q4_12(r0_03, r0_45, r1_03, r1_45, r2_03, r2_45, r3_03, r3_45, r4_03, r4_45, r5_03, r5_45, lo01, invSpan01);
}

float DotM6_3_12(uint g, float4 v03, float2 v45)
{
    float4 a = (g >= 2u) ? float4(v45.y, v45.x, v03.w, v03.z) : v03;
    float2 b = (g >= 2u) ? float2(v03.y, v03.x) : v45;
    uint idx = (g >= 2u) ? 0u : g;
    float4 w0 = (idx == 0u) ? float4(+0.88090, +0.40216, -0.07657, -0.21510)
                            : float4(-0.18750, +0.16667, +0.52083, +0.52083);
    float2 w1 = (idx == 0u) ? float2(-0.06883, +0.07744)
                            : float2(+0.16667, -0.18750);
    return dot(a, w0) + dot(b, w1);
}

float DotM6_12_12(uint g, float4 v03, float2 v45)
{
    uint rev = (g >= 6u) ? 1u : 0u;
    uint idx = (rev != 0u) ? (11u - g) : g;
    float4 a = (rev != 0u) ? float4(v45.y, v45.x, v03.w, v03.z) : v03;
    float2 b = (rev != 0u) ? float2(v03.y, v03.x) : v45;
    float4 w0; float2 w1;
    if (idx == 0u)      { w0 = float4(+1.294945, -0.373637, +0.092101, -0.015178); w1 = float2(+0.001842, -0.000074); }
    else if (idx == 1u) { w0 = float4(+0.705055, +0.373637, -0.092101, +0.015178); w1 = float2(-0.001842, +0.000074); }
    else if (idx == 2u) { w0 = float4(+0.030893, +1.227664, -0.302619, +0.049872); w1 = float2(-0.006052, +0.000242); }
    else if (idx == 3u) { w0 = float4(-0.030893, +0.772336, +0.302619, -0.049872); w1 = float2(+0.006052, -0.000242); }
    else if (idx == 4u) { w0 = float4(-0.004663, +0.116574, +1.039430, -0.171298); w1 = float2(+0.020789, -0.000832); }
    else                { w0 = float4(+0.004663, -0.116574, +0.960570, +0.171298); w1 = float2(-0.020789, +0.000832); }
    return dot(a, w0) + dot(b, w1);
}

uint4 QuantGridBilin6_16_312_Q4_12(uint4 q0, uint4 q1, uint4 q2, uint4 q3, uint4 q4, uint horizDom, float lo01, float invSpan01)
{
    float4 r0_03, r1_03, r2_03, r3_03, r4_03, r5_03;
    float2 r0_45, r1_45, r2_45, r3_45, r4_45, r5_45;
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 0u, r0_03, r0_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 1u, r1_03, r1_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 2u, r2_03, r2_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 3u, r3_03, r3_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 4u, r4_03, r4_45);
    UnpackRow6_16bit_12(q0, q1, q2, q3, q4, 5u, r5_03, r5_45);
    uint4 pr = 0u;
    if (horizDom != 0u)
    {
        [loop] for (uint gx = 0u; gx < 12u; ++gx)
        {
            float4 col03 = float4(DotM6_12_12(gx, r0_03, r0_45), DotM6_12_12(gx, r1_03, r1_45), DotM6_12_12(gx, r2_03, r2_45), DotM6_12_12(gx, r3_03, r3_45));
            float2 col45 = float2(DotM6_12_12(gx, r4_03, r4_45), DotM6_12_12(gx, r5_03, r5_45));
            [unroll] for (uint gy = 0u; gy < 3u; ++gy)
            {
                float v = (DotM6_3_12(gy, col03, col45) - lo01) * invSpan01;
                WriteBits4_Even2_12(pr, gy * 12u + gx, QuantW12(saturate(v), ASTC_QUANT_4));
            }
        }
    }
    else
    {
        [loop] for (uint gx = 0u; gx < 3u; ++gx)
        {
            float4 col03 = float4(DotM6_3_12(gx, r0_03, r0_45), DotM6_3_12(gx, r1_03, r1_45), DotM6_3_12(gx, r2_03, r2_45), DotM6_3_12(gx, r3_03, r3_45));
            float2 col45 = float2(DotM6_3_12(gx, r4_03, r4_45), DotM6_3_12(gx, r5_03, r5_45));
            [loop] for (uint gy = 0u; gy < 12u; ++gy)
            {
                float v = (DotM6_12_12(gy, col03, col45) - lo01) * invSpan01;
                WriteBits4_Even2_12(pr, gy * 3u + gx, QuantW12(saturate(v), ASTC_QUANT_4));
            }
        }
    }
    return pr;
}

float DotM7_7_12(uint g, float4 v03, float3 v46)
{
    float4 w0; float3 w1;
    if (g == 0u)      { w0 = float4(+1.39130, -0.47100, +0.09757, -0.02104); w1 = float3(+0.00344, -0.00027, +0.00000); }
    else if (g == 1u) { w0 = float4(+0.00000, +1.20365, -0.24934, +0.05378); w1 = float3(-0.00879, +0.00069, +0.00000); }
    else if (g == 2u) { w0 = float4(+0.00000, -0.09973, +1.34641, -0.29039); w1 = float3(+0.04746, -0.00375, +0.00000); }
    else if (g == 3u) { w0 = float4(+0.00000, +0.01721, -0.23231, +1.43044); w1 = float3(-0.23379, +0.01846, +0.00000); }
    else if (g == 4u) { w0 = float4(+0.00000, -0.00352, +0.04746, -0.29224); w1 = float3(+1.35529, -0.10700, +0.00000); }
    else if (g == 5u) { w0 = float4(+0.00000, +0.00093, -0.01249, +0.07691); w1 = float3(-0.35666, +1.29131, +0.00000); }
    else              { w0 = float4(+0.00000, -0.00036, +0.00489, -0.03009); w1 = float3(+0.13956, -0.50530, +1.39130); }
    return dot(v03, w0) + dot(v46, w1);
}

#if defined(ASTC12_SRGB) && defined(ASTC12_FAST_ONLY)
uint4 QuantGridBilin76_Q4_12(
    uint2 origin, float2 invSz, float2 maxCoord,
    float3 meanC, float3 axis, float dlLo, float invSpanDL, uint horizDom)
{
    // 6-side is outer r=0..5 (coords {1,3,5,7,9,11}); 7-side is inner c=0..6 (coords linspace(1,11,7))
    // Pack 7 columns x 6 rows (16-bit mapped [-0.5, 1.5] -> [0, 65535]) into 7x3 = 21 uints (ZERO dcl_indexableTemp!)
    uint4 b0 = 0u, b1 = 0u, b2 = 0u, b3 = 0u, b4 = 0u; uint b5 = 0u;
    [loop] for (uint r = 0u; r < 6u; ++r)
    {
        float c6 = BilinCoord6_12(r);
        float4 v03 = 0.0; float3 v46 = 0.0;
        [unroll] for (uint c = 0u; c < 7u; ++c)
        {
            float c7 = 1.0 + (float)c * (10.0 / 6.0);
            float2 off = (horizDom != 0u) ? float2(c7, c6) : float2(c6, c7);
            float2 tc = min(float2(origin) + off, maxCoord);
            float3 raw = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, tc * invSz, _AstcMipLevel).rgb);
            float t = (dot(FastSrgb01_Tile12(raw) * 255.0 - meanC, axis) - dlLo) * invSpanDL;
            if (c < 4u) SetF4_12(v03, c, t);
            else        SetF3_12(v46, c - 4u, t);
        }
        uint sh = (r & 1u) * 16u;
        [unroll] for (uint gc = 0u; gc < 7u; ++gc)
        {
            uint q16 = (uint)clamp(floor(saturate((DotM7_7_12(gc, v03, v46) + 0.5) * 0.5) * 65535.0 + 0.5), 0.0, 65535.0) << sh;
            uint slot = gc * 3u + (r >> 1u);
            if (slot < 4u)       { if (slot == 0u) b0.x |= q16; else if (slot == 1u) b0.y |= q16; else if (slot == 2u) b0.z |= q16; else b0.w |= q16; }
            else if (slot < 8u)  { if (slot == 4u) b1.x |= q16; else if (slot == 5u) b1.y |= q16; else if (slot == 6u) b1.z |= q16; else b1.w |= q16; }
            else if (slot < 12u) { if (slot == 8u) b2.x |= q16; else if (slot == 9u) b2.y |= q16; else if (slot == 10u) b2.z |= q16; else b2.w |= q16; }
            else if (slot < 16u) { if (slot == 12u) b3.x |= q16; else if (slot == 13u) b3.y |= q16; else if (slot == 14u) b3.z |= q16; else b3.w |= q16; }
            else if (slot < 20u) { if (slot == 16u) b4.x |= q16; else if (slot == 17u) b4.y |= q16; else if (slot == 18u) b4.z |= q16; else b4.w |= q16; }
            else                 { b5 |= q16; }
        }
    }
    uint4 pr = 0u;
    [loop] for (uint gc = 0u; gc < 7u; ++gc)
    {
        uint w01, w23, w45;
        if (gc == 0u)      { w01 = b0.x; w23 = b0.y; w45 = b0.z; }
        else if (gc == 1u) { w01 = b0.w; w23 = b1.x; w45 = b1.y; }
        else if (gc == 2u) { w01 = b1.z; w23 = b1.w; w45 = b2.x; }
        else if (gc == 3u) { w01 = b2.y; w23 = b2.z; w45 = b2.w; }
        else if (gc == 4u) { w01 = b3.x; w23 = b3.y; w45 = b3.z; }
        else if (gc == 5u) { w01 = b3.w; w23 = b4.x; w45 = b4.y; }
        else               { w01 = b4.z; w23 = b4.w; w45 = b5;   }
        float4 col03 = float4((float)(w01 & 0xFFFFu), (float)(w01 >> 16u), (float)(w23 & 0xFFFFu), (float)(w23 >> 16u)) * (2.0 / 65535.0) - 0.5;
        float2 col45 = float2((float)(w45 & 0xFFFFu), (float)(w45 >> 16u)) * (2.0 / 65535.0) - 0.5;
        [loop] for (uint gr = 0u; gr < 6u; ++gr)
        {
            uint qw = QuantW12(saturate(DotM6_6_12(gr, col03, col45)), ASTC_QUANT_4);
            uint idx = (horizDom != 0u) ? (gr * 7u + gc) : (gc * 6u + gr);
            WriteBits4_Even2_12(pr, idx, qw);
        }
    }
    return pr;
}
#endif

void ProjectRefit1P_Norm12(
    uint2 origin, uint2 last, uint gw, uint gh, uint q, uint bpr,
    float2 e0, float2 e1,
    out uint4 pr, out float2 ne0, out float2 ne1, out LsStatsNorm12 st)
{
    float2 dv = e1 - e0;
    float dd = dot(dv, dv);
    float2 proj = (dd > 1e-4) ? (dv / dd) : float2(0.0, 0.0);

    uint4 t0 = 0u, t1 = 0u, t2 = 0u, t3 = 0u, t4 = 0u, t5 = 0u;
    [loop] for (uint py = 0u; py < 12u; ++py)
    {
        uint lo = 0u, hi = 0u;
        [unroll] for (uint px = 0u; px < 12u; ++px)
        {
            float2 c = (float2)LoadPxNorm12(origin, last, px, py);
            uint b5 = (uint)clamp(floor(saturate(dot(c - e0, proj)) * 31.0 + 0.5), 0.0, 31.0);
            if (px < 6u) lo |= b5 << (px * 5u); else hi |= b5 << ((px - 6u) * 5u);
        }
        SetRow12_5bit(t0, t1, t2, t3, t4, t5, py, lo, hi);
    }
    if (gw == 7u && gh == 7u) pr = QuantGridPinv7_12(t0, t1, t2, t3, t4, t5, q, bpr, 0.0, 1.0);
    else                      pr = QuantGridFast56_12(t0, t1, t2, t3, t4, t5, gw, gh, q, bpr, 0.0, 1.0);

    uint isMed = (_AstcQuality == 1u) ? 1u : 0u;
    uint xiCnt = (isMed != 0u) ? 6u : 12u;
    float nPx = (isMed != 0u) ? 72.0 : 144.0;
    float invNPx = (isMed != 0u) ? (1.0 / 72.0) : (1.0 / 144.0);
    float sw = 0.0, sw2 = 0.0;
    float2 sp = 0.0, swp = 0.0, sp2 = 0.0;
    [loop] for (uint y = 0u; y < 12u; ++y)
    {
        uint gt = (gh == 12u) ? (y << 4u) : GsCoord12(y, gh);
        uint jt = gt >> 4u, ft = gt & 15u, jt1 = min(jt + 1u, gh - 1u);
        uint r0Base = jt * gw, r1Base = jt1 * gw;
        uint xOff = y & 1u;
        [loop] for (uint xi = 0u; xi < xiCnt; ++xi)
        {
            uint x = (isMed != 0u) ? ((xi << 1u) | xOff) : xi;
            float wf = (float)EvalUpsample1P_Row12(pr, bpr, q, gw, x, r0Base, r1Base, ft) * (1.0 / 64.0);
            float2 dp = (float2)LoadPxNorm12(origin, last, x, y) - e0;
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

#ifndef ASTC_GPU_FIVE_TILE_HLSL
#define ASTC_GPU_FIVE_TILE_HLSL

#define BLOCK_X 5
#define BLOCK_Y 5
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK
#include "AstcGpuBise.hlsl"

// Zero-LDS L1-cached 5x5 LDR helpers + GLES3-safe bit packing (idx = 0, no bool across loops).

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

#define ENQUEUE_FIVE_TILE(Q, TILE) \
    { \
        uint _qSlot; \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, (TILE).x | ((TILE).y << 16u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }

// Fast-only packed queue entry: bits[7:0]=tile.x, bits[15:8]=tile.y, bits[31:16]=min((sse + 3)>>2, 65535)
#define ENQUEUE_FIVE_FAST_ERR(Q, TILE, SSE) \
    { \
        uint _qSlot; \
        uint _qErr16 = min(((SSE) + 3u) >> 2u, 65535u); \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, ((TILE).x & 255u) | (((TILE).y & 255u) << 8u) | (_qErr16 << 16u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }

// Fast/Seed 10-bit tile + 1-bit 3C tag + 11-bit floor-error queue entry (supports up to 1023x1023 blocks = 5115x5115 px)
#define ENQUEUE_FIVE_FAST_ERR11(Q, TILE, SSE) \
    { \
        uint _qSlot; \
        uint _qErr11 = min((SSE) >> 4u, 2046u); \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, ((TILE).x & 0x3FFu) | (((TILE).y & 0x3FFu) << 10u) | (_qErr11 << 21u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }

#define ENQUEUE_FIVE_FAST_TAG3C(Q, TILE) \
    { \
        uint _qSlot; \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, ((TILE).x & 0x3FFu) | (((TILE).y & 0x3FFu) << 10u) | (1u << 20u) | (2047u << 21u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }

uint PopCount25_5(uint v)
{
    v &= 0x1FFFFFFu;
    v = v - ((v >> 1u) & 0x55555555u);
    v = (v & 0x33333333u) + ((v >> 2u) & 0x33333333u);
    return (((v + (v >> 4u)) & 0x0F0F0F0Fu) * 0x01010101u) >> 24u;
}

uint PackU4Bytes5(uint4 v) { return (v.r & 255u) | ((v.g & 255u) << 8u) | ((v.b & 255u) << 16u) | ((v.a & 255u) << 24u); }
uint4 UnpackU4Bytes5(uint p) { return uint4(p & 255u, (p >> 8u) & 255u, (p >> 16u) & 255u, p >> 24u); }

uint _AstcSrcWidth, _AstcSrcHeight, _AstcMipLevel;
uint _AstcBlockCountX, _AstcBlockCountY, _AstcMode, _AstcIsSRGB, _AstcUseAlphaWeight, _AstcQuality, _AstcPassParam;

#if defined(ASTC5_SRGB)
float3 ToSrgbBytesTile5(float3 input)
{
    float3 sq = sqrt(max(input, 0.0));
    float3 q  = sqrt(sq);
    float3 nl = (-0.12917134 * q + 0.93648667) * sq + 0.26622543 * q - 0.07379132;
    float3 s  = (input <= 0.0031308) ? (input * 12.92) : nl;
    return floor(saturate(s) * 255.0 + 0.5);
}

float3 ToSrgbFloat255Tile5(float3 input)
{
    float3 sq = sqrt(max(input, 0.0));
    float3 q  = sqrt(sq);
    float3 nl = (-0.12917134 * q + 0.93648667) * sq + 0.26622543 * q - 0.07379132;
    float3 s  = (input <= 0.0031308) ? (input * 12.92) : nl;
    return saturate(s) * 255.0;
}
#endif

uint3 LoadPxRgb5(uint2 origin, uint2 last, uint x, uint y)
{
    float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rgb);
#if defined(ASTC5_SRGB)
    return (uint3)ToSrgbBytesTile5(raw);
#else
    return (uint3)floor(raw * 255.0 + 0.5);
#endif
}

uint4 LoadPxRgba5(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)));
#if defined(ASTC5_SRGB)
    uint3 rgb = (uint3)ToSrgbBytesTile5(raw.rgb);
#else
    uint3 rgb = (uint3)floor(raw.rgb * 255.0 + 0.5);
#endif
    uint a = (uint)floor(raw.a * 255.0 + 0.5);
    return uint4(rgb, a);
}

uint2 LoadPxNorm5(uint2 origin, uint2 last, uint x, uint y)
{
    float2 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), (int)_AstcMipLevel)).rg);
    uint2 rg = (uint2)floor(raw * 255.0 + 0.5);
    return uint2(rg.y, rg.x); // .x = L (G), .y = A (R)
}

uint2 UnpackNormPx5(uint pk)
{
    return uint2(pk & 255u, (pk >> 8u) & 255u);
}

float PickF3_5(float3 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : v.z); }
float PickF4_5(float4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
uint PickU4_5(uint4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
void SetF4_5(inout float4 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else if (i == 2u) v.z = val; else v.w = val; }

// ---------- Analytical Post-Refit LS SSE Evaluators ----------

struct LsStatsRgb5  { float sp2; float3 sp; float3 swp; float sw; float sw2; };
struct LsStatsRgba5 { float4 sp2; float4 sp; float4 swp; float sw; float sw2; };
struct LsStatsNorm5 { float2 sp2; float2 sp; float2 swp; float sw; float sw2; };

uint EvalLsSseRgb5(LsStatsRgb5 st, float nTot, float3 e0, uint3 u0, uint3 u1, uint fl)
{
    uint3 a0 = (fl != 0u) ? u1 : u0;
    uint3 a1 = (fl != 0u) ? u0 : u1;
    float3 da = (float3)a0 - e0;
    float3 dd = (float3)a1 - (float3)a0;
    float sseF = st.sp2 - 2.0 * (dot(da, st.sp) + dot(dd, st.swp))
               + nTot * dot(da, da) + 2.0 * dot(da, dd) * st.sw + dot(dd, dd) * st.sw2;
    return (uint)max(0.0, floor(sseF + 0.5));
}

uint EvalLsSseRgba5_W(LsStatsRgba5 st, float nTot, float4 e0, uint4 u0, uint4 u1, uint fl, float alphaW)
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

uint EvalLsSseRgba5(LsStatsRgba5 st, float nTot, float4 e0, uint4 u0, uint4 u1, uint fl)
{
    return EvalLsSseRgba5_W(st, nTot, e0, u0, u1, fl, 1.0);
}

uint EvalLsSseNorm5(LsStatsNorm5 st, float nTot, float2 e0, uint2 u0, uint2 u1)
{
    float2 da = (float2)u0 - e0;
    float2 dd = (float2)u1 - (float2)u0;
    float2 ch = st.sp2 - 2.0 * (da * st.sp + dd * st.swp)
              + nTot * da * da + 2.0 * da * dd * st.sw + dd * dd * st.sw2;
    return (uint)max(0.0, floor(ch.x + ch.y + 0.5));
}

uint EvalLsSseDpRgb5(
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

uint EvalLsSseDpRgba5_W(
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

uint EvalLsSseDpNorm5(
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

// ---------- Bitstream Packing Helpers (128 bits in uint4) ----------

uint ReadBits4_5(uint4 buf, uint bitPos, uint numBits)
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

void WriteBits4_5(inout uint4 buf, uint bitPos, uint numBits, uint val)
{
    uint wIdx = bitPos >> 5u;
    uint bitOff = bitPos & 31u;
    uint loBits = min(numBits, 32u - bitOff);
    uint loMask = (loBits >= 32u) ? 0xFFFFFFFFu : ((1u << loBits) - 1u);
    uint lo = (val & loMask) << bitOff;
    if (wIdx == 0u) buf.x |= lo;
    else if (wIdx == 1u) buf.y |= lo;
    else if (wIdx == 2u) buf.z |= lo;
    else buf.w |= lo;
    if (numBits > loBits)
    {
        uint spillBits = numBits - loBits;
        uint hiMask = (1u << spillBits) - 1u;
        uint hi = (val >> loBits) & hiMask;
        if (wIdx == 0u) buf.y |= hi;
        else if (wIdx == 1u) buf.z |= hi;
        else if (wIdx == 2u) buf.w |= hi;
    }
}

uint4 InvertBits4_5(uint4 v, uint totalBits)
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

uint4 PackW_Pow2_5(uint4 pr, uint totalBits, uint flip)
{
    return (flip != 0u) ? InvertBits4_5(pr, totalBits) : pr;
}

uint MapBiseWeightRankToCode5(uint rk, uint Q, uint wB, uint isTrit)
{
    if (wB == 0u) return rk;
    uint halfQ = Q >> 1u;
    uint odd = (rk < halfQ) ? 0u : 1u;
    uint val = (rk < halfQ) ? rk : ((Q - 1u) - rk);
    uint m = (isTrit != 0u) ? ((val * 0xAAABu) >> 17u) : ((val * 0xCCCDu) >> 18u);
    uint d = val - m * ((isTrit != 0u) ? 3u : 5u);
    return (d << wB) | (m << 1u) | odd;
}

uint4 PackW_Trits_5(uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    uint maxK = Q - 1u;
    uint lowMask = (wB > 0u) ? ((1u << wB) - 1u) : 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint k0 = ReadBits4_5(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_5(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_5(pr, (i + 2u) * bpr, bpr) : 0u;
        uint k3 = (i + 3u < total) ? ReadBits4_5(pr, (i + 3u) * bpr, bpr) : 0u;
        uint k4 = (i + 4u < total) ? ReadBits4_5(pr, (i + 4u) * bpr, bpr) : 0u;
        if (flip != 0u)
        {
            k0 = maxK - k0;
            if (i + 1u < total) k1 = maxK - k1;
            if (i + 2u < total) k2 = maxK - k2;
            if (i + 3u < total) k3 = maxK - k3;
            if (i + 4u < total) k4 = maxK - k4;
        }
        if (wB > 0u)
        {
            k0 = MapBiseWeightRankToCode5(k0, Q, wB, 1u);
            if (i + 1u < total) k1 = MapBiseWeightRankToCode5(k1, Q, wB, 1u);
            if (i + 2u < total) k2 = MapBiseWeightRankToCode5(k2, Q, wB, 1u);
            if (i + 3u < total) k3 = MapBiseWeightRankToCode5(k3, Q, wB, 1u);
            if (i + 4u < total) k4 = MapBiseWeightRankToCode5(k4, Q, wB, 1u);
        }
        uint T = AstcPack5Trits(k0 >> wB, k1 >> wB, k2 >> wB, k3 >> wB, k4 >> wB);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= total) break;
            uint kj = (j == 0u) ? k0 : ((j == 1u) ? k1 : ((j == 2u) ? k2 : ((j == 3u) ? k3 : k4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            if (wB > 0u) { WriteBits4_5(outW, bitPos, wB, kj & lowMask); bitPos += wB; }
            WriteBits4_5(outW, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
    return outW;
}

uint4 PackW_Quints_5(uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 outW = 0u;
    uint bitPos = 0u;
    uint maxK = Q - 1u;
    uint lowMask = (wB > 0u) ? ((1u << wB) - 1u) : 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint k0 = ReadBits4_5(pr, i * bpr, bpr);
        uint k1 = (i + 1u < total) ? ReadBits4_5(pr, (i + 1u) * bpr, bpr) : 0u;
        uint k2 = (i + 2u < total) ? ReadBits4_5(pr, (i + 2u) * bpr, bpr) : 0u;
        if (flip != 0u)
        {
            k0 = maxK - k0;
            if (i + 1u < total) k1 = maxK - k1;
            if (i + 2u < total) k2 = maxK - k2;
        }
        if (wB > 0u)
        {
            k0 = MapBiseWeightRankToCode5(k0, Q, wB, 0u);
            if (i + 1u < total) k1 = MapBiseWeightRankToCode5(k1, Q, wB, 0u);
            if (i + 2u < total) k2 = MapBiseWeightRankToCode5(k2, Q, wB, 0u);
        }
        uint Qp = AstcPack3Quints(k0 >> wB, k1 >> wB, k2 >> wB);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= total) break;
            uint kj = (j == 0u) ? k0 : ((j == 1u) ? k1 : k2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            if (wB > 0u) { WriteBits4_5(outW, bitPos, wB, kj & lowMask); bitPos += wB; }
            WriteBits4_5(outW, bitPos, qBits, (Qp >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
    return outW;
}

// ---------- Endpoint Quantizers and BISE Endpoint Packers ----------

uint PickEpByte5(uint4 ep0, uint2 ep1, uint idx)
{
    uint w = (idx < 4u) ? ep0.x : ((idx < 8u) ? ep0.y : ((idx < 12u) ? ep0.z : ((idx < 16u) ? ep0.w : ((idx < 20u) ? ep1.x : ep1.y))));
    return (w >> ((idx & 3u) * 8u)) & 255u;
}

void StoreEpByte5(inout uint4 ep0, inout uint2 ep1, uint idx, uint val)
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

void WriteEpBits128_5(inout uint4 dst, uint bitPos, uint numBits, uint val)
{
    uint wIdx = bitPos >> 5u;
    uint bitOff = bitPos & 31u;
    uint loBits = min(numBits, 32u - bitOff);
    uint loMask = (loBits >= 32u) ? 0xFFFFFFFFu : ((1u << loBits) - 1u);
    uint lo = (val & loMask) << bitOff;
    if (wIdx == 0u) dst.x |= lo;
    else if (wIdx == 1u) dst.y |= lo;
    else if (wIdx == 2u) dst.z |= lo;
    else dst.w |= lo;
    if (numBits > loBits)
    {
        uint spillBits = numBits - loBits;
        uint hiMask = (1u << spillBits) - 1u;
        uint hi = (val >> loBits) & hiMask;
        if (wIdx == 0u) dst.y |= hi;
        else if (wIdx == 1u) dst.z |= hi;
        else if (wIdx == 2u) dst.w |= hi;
    }
}

void PackEpPow2_5(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (b == 8u) ? 255u : ((1u << b) - 1u);
    [loop] for (uint i = 0u; i < epCnt; ++i)
    {
        WriteEpBits128_5(hdr, bitPos, b, PickEpByte5(ep0, ep1, i) & lowMask);
        bitPos += b;
    }
}

void PackEpTrit_5(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 5u)
    {
        uint s0 = PickEpByte5(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte5(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte5(ep0, ep1, i + 2u) : 0u;
        uint s3 = (i + 3u < epCnt) ? PickEpByte5(ep0, ep1, i + 3u) : 0u;
        uint s4 = (i + 4u < epCnt) ? PickEpByte5(ep0, ep1, i + 4u) : 0u;
        uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, s4 >> b);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : ((j == 2u) ? s2 : ((j == 3u) ? s3 : s4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            WriteEpBits128_5(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteEpBits128_5(hdr, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
}

void PackEpQuint_5(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 3u)
    {
        uint s0 = PickEpByte5(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte5(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte5(ep0, ep1, i + 2u) : 0u;
        uint Qp = AstcPack3Quints(s0 >> b, s1 >> b, s2 >> b);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : s2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            WriteEpBits128_5(hdr, bitPos, b, sj & lowMask); bitPos += b;
            WriteEpBits128_5(hdr, bitPos, qBits, (Qp >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
}

uint QuantPow2Byte5(float c, uint b, out uint uq)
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

uint QuantCodeFast5(uint inp, uint R, uint b, uint isTrit, out uint uq)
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
        C = (b == 3u) ? 44u : ((b == 4u) ? 22u : ((b == 5u) ? 11u : 5u));
        B = (b == 3u) ? ((m << 7u) | (m << 2u) | m)
          : (b == 4u) ? ((m << 6u) | m)
          : (b == 5u) ? ((m << 5u) | (m >> 2u))
                      : ((m << 4u) | (m >> 4u));
    }
    else
    {
        C = (b == 3u) ? 26u : ((b == 4u) ? 13u : 6u);
        B = (b == 3u) ? ((m << 7u) | (m << 1u) | (m >> 1u))
          : (b == 4u) ? ((m << 6u) | (m >> 1u))
                      : ((m << 5u) | (m >> 3u));
    }
    uint T = (d * C + B) ^ A;
    uq = (A & 0x80u) | (T >> 2u);
    return v;
}

uint QuantCodeAny_5(uint inp, uint q, out uint uq)
{
    uint res = 0u;
    uq = 0u;
    if (q == ASTC_QUANT_256)      { res = inp; uq = inp; }
    else if (q == ASTC_QUANT_128) { res = QuantPow2Byte5((float)inp, 7u, uq); }
    else if (q == ASTC_QUANT_64)  { res = QuantPow2Byte5((float)inp, 6u, uq); }
    else if (q == ASTC_QUANT_32)  { res = QuantPow2Byte5((float)inp, 5u, uq); }
    else if (q == ASTC_QUANT_16)  { res = QuantPow2Byte5((float)inp, 4u, uq); }
    else if (q == ASTC_QUANT_8)   { res = QuantPow2Byte5((float)inp, 3u, uq); }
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
    else if (q == ASTC_QUANT_24)  { res = QuantCodeFast5(inp, 24u, 3u, 1u, uq); }
    else if (q == ASTC_QUANT_40)  { res = QuantCodeFast5(inp, 40u, 3u, 0u, uq); }
    else if (q == ASTC_QUANT_48)  { res = QuantCodeFast5(inp, 48u, 4u, 1u, uq); }
    else if (q == ASTC_QUANT_80)  { res = QuantCodeFast5(inp, 80u, 4u, 0u, uq); }
    else if (q == ASTC_QUANT_96)  { res = QuantCodeFast5(inp, 96u, 5u, 1u, uq); }
    else if (q == ASTC_QUANT_160) { res = QuantCodeFast5(inp, 160u, 5u, 0u, uq); }
    else                          { res = QuantCodeFast5(inp, 192u, 6u, 1u, uq); }
    return res;
}

void QuantRgbPow2_5(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 c0, c1;
    c0.r = QuantPow2Byte5(e0.r, b, u0.r); c0.g = QuantPow2Byte5(e0.g, b, u0.g); c0.b = QuantPow2Byte5(e0.b, b, u0.b);
    c1.r = QuantPow2Byte5(e1.r, b, u1.r); c1.g = QuantPow2Byte5(e1.g, b, u1.g); c1.b = QuantPow2Byte5(e1.b, b, u1.b);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint3 tc = c0; c0 = c1; c1 = tc;
        uint3 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte5(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbLut_5(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 6u; ++k)
    {
        uint inp = (k == 0u) ? b0.r : ((k == 1u) ? b0.g : ((k == 2u) ? b0.b : ((k == 3u) ? b1.r : ((k == 4u) ? b1.g : b1.b))));
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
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
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte5(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbLut_5_NoSwap(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint3 b0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 6u; ++k)
    {
        uint inp = (k == 0u) ? b0.r : ((k == 1u) ? b0.g : ((k == 2u) ? b0.b : ((k == 3u) ? b1.r : ((k == 4u) ? b1.g : b1.b))));
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
        if (k == 0u)      { c0.r = cq; u0.r = uq; }
        else if (k == 1u) { c0.g = cq; u0.g = uq; }
        else if (k == 2u) { c0.b = cq; u0.b = uq; }
        else if (k == 3u) { c1.r = cq; u1.r = uq; }
        else if (k == 4u) { c1.g = cq; u1.g = uq; }
        else              { c1.b = cq; u1.b = uq; }
    }
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte5(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantRgbaPow2_5(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 c0, c1;
    c0.r = QuantPow2Byte5(e0.r, b, u0.r); c0.g = QuantPow2Byte5(e0.g, b, u0.g);
    c0.b = QuantPow2Byte5(e0.b, b, u0.b); c0.a = QuantPow2Byte5(e0.a, b, u0.a);
    c1.r = QuantPow2Byte5(e1.r, b, u1.r); c1.g = QuantPow2Byte5(e1.g, b, u1.g);
    c1.b = QuantPow2Byte5(e1.b, b, u1.b); c1.a = QuantPow2Byte5(e1.a, b, u1.a);
    flip = 0u;
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b)
    {
        uint4 tc = c0; c0 = c1; c1 = tc;
        uint4 tu = u0; u0 = u1; u1 = tu;
        flip = 1u;
    }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte5(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte5(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte5(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantRgbaLut_5(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 8u; ++k)
    {
        uint inp = (k < 4u) ? PickU4_5(b0, k) : PickU4_5(b1, k - 4u);
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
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
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte5(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte5(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte5(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantRgbaLut_5_NoSwap(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    uint4 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    uint4 b0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 b1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    [loop] for (uint k = 0u; k < 8u; ++k)
    {
        uint inp = (k < 4u) ? PickU4_5(b0, k) : PickU4_5(b1, k - 4u);
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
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
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte5(ep0, ep1, baseIdx + 5u, c1.b);
    StoreEpByte5(ep0, ep1, baseIdx + 6u, c0.a); StoreEpByte5(ep0, ep1, baseIdx + 7u, c1.a);
}

void QuantRgbPow2_5_NoSwap(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    uint3 c0, c1;
    c0.r = QuantPow2Byte5(e0.r, b, u0.r); c0.g = QuantPow2Byte5(e0.g, b, u0.g); c0.b = QuantPow2Byte5(e0.b, b, u0.b);
    c1.r = QuantPow2Byte5(e1.r, b, u1.r); c1.g = QuantPow2Byte5(e1.g, b, u1.g); c1.b = QuantPow2Byte5(e1.b, b, u1.b);
    if (u0.r + u0.g + u0.b > u1.r + u1.g + u1.b) { u0 = u1; c0 = c1; }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.r); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.r);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.g); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.g);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, c0.b); StoreEpByte5(ep0, ep1, baseIdx + 5u, c1.b);
}

void QuantCem6Pow2_5(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint cr = QuantPow2Byte5(e1.r, b, u1.r);
    uint cg = QuantPow2Byte5(e1.g, b, u1.g);
    uint cb = QuantPow2Byte5(e1.b, b, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte5(sf, b, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
}

void QuantCem6Pow2_5_NoSwap(float3 e0, float3 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b) e0 = e1;
    uint cr = QuantPow2Byte5(e1.r, b, u1.r);
    uint cg = QuantPow2Byte5(e1.g, b, u1.g);
    uint cb = QuantPow2Byte5(e1.b, b, u1.b);
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte5(sf, b, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
}

void QuantCem10Pow2_5(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float4 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint cr = QuantPow2Byte5(e1.r, b, u1.r);
    uint cg = QuantPow2Byte5(e1.g, b, u1.g);
    uint cb = QuantPow2Byte5(e1.b, b, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte5(sf, b, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantPow2Byte5(e0.a, b, u0.a);
    uint ca1 = QuantPow2Byte5(e1.a, b, u1.a);
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte5(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem10Pow2_5_NoSwap(float4 e0, float4 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b) e0.rgb = e1.rgb;
    uint cr = QuantPow2Byte5(e1.r, b, u1.r);
    uint cg = QuantPow2Byte5(e1.g, b, u1.g);
    uint cb = QuantPow2Byte5(e1.b, b, u1.b);
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantPow2Byte5(sf, b, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ca0 = QuantPow2Byte5(e0.a, b, u0.a);
    uint ca1 = QuantPow2Byte5(e1.a, b, u1.a);
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte5(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem6Lut_5(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint cr = 0u, cg = 0u, cb = 0u; u1 = 0u; u0 = 0u;
    [loop] for (uint k = 0u; k < 3u; ++k)
    {
        uint inp = (k == 0u) ? b1.r : ((k == 1u) ? b1.g : b1.b);
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
        if (k == 0u)      { cr = cq; u1.r = uq; }
        else if (k == 1u) { cg = cq; u1.g = uq; }
        else              { cb = cq; u1.b = uq; }
    }
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeAny_5((uint)floor(sf + 0.5), q, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
}

void QuantCem6Lut_5_NoSwap(float3 e0, float3 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1)
{
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b) e0 = e1;
    uint3 b1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint cr = 0u, cg = 0u, cb = 0u; u1 = 0u; u0 = 0u;
    [loop] for (uint k = 0u; k < 3u; ++k)
    {
        uint inp = (k == 0u) ? b1.r : ((k == 1u) ? b1.g : b1.b);
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
        if (k == 0u)      { cr = cq; u1.r = uq; }
        else if (k == 1u) { cg = cq; u1.g = uq; }
        else              { cb = cq; u1.b = uq; }
    }
    float3 fu1 = (float3)u1;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeAny_5((uint)floor(sf + 0.5), q, us);
    u0 = (u1 * us) >> 8u;
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
}

void QuantCem10Lut_5(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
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
        uint cq = QuantCodeAny_5(inp, q, uq);
        if (k == 0u)      { cr = cq; u1.r = uq; }
        else if (k == 1u) { cg = cq; u1.g = uq; }
        else              { cb = cq; u1.b = uq; }
    }
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeAny_5((uint)floor(sf + 0.5), q, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ba0 = (uint)clamp(floor(e0.a + 0.5), 0.0, 255.0);
    uint ba1 = (uint)clamp(floor(e1.a + 0.5), 0.0, 255.0);
    uint ca0 = 0u, ca1 = 0u;
    [loop] for (uint ka = 0u; ka < 2u; ++ka)
    {
        uint uq = 0u;
        uint cq = QuantCodeAny_5((ka == 0u) ? ba0 : ba1, q, uq);
        if (ka == 0u) { ca0 = cq; u0.a = uq; }
        else          { ca1 = cq; u1.a = uq; }
    }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte5(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem10Lut_5_NoSwap(float4 e0, float4 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1)
{
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b) e0.rgb = e1.rgb;
    uint3 b1 = (uint3)clamp(floor(e1.rgb + 0.5), 0.0, 255.0);
    uint cr = 0u, cg = 0u, cb = 0u; u1 = 0u; u0 = 0u;
    [loop] for (uint k = 0u; k < 3u; ++k)
    {
        uint inp = (k == 0u) ? b1.r : ((k == 1u) ? b1.g : b1.b);
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
        if (k == 0u)      { cr = cq; u1.r = uq; }
        else if (k == 1u) { cg = cq; u1.g = uq; }
        else              { cb = cq; u1.b = uq; }
    }
    float3 fu1 = (float3)u1.rgb;
    float denom = dot(fu1, fu1);
    float sf = (denom > 1.0) ? clamp(dot(e0.rgb, fu1) / denom * 256.0, 0.0, 255.0) : 0.0;
    uint us = 0u;
    uint cs = QuantCodeAny_5((uint)floor(sf + 0.5), q, us);
    u0.rgb = (u1.rgb * us) >> 8u;
    uint ba0 = (uint)clamp(floor(e0.a + 0.5), 0.0, 255.0);
    uint ba1 = (uint)clamp(floor(e1.a + 0.5), 0.0, 255.0);
    uint ca0 = 0u, ca1 = 0u;
    [loop] for (uint ka = 0u; ka < 2u; ++ka)
    {
        uint uq = 0u;
        uint cq = QuantCodeAny_5((ka == 0u) ? ba0 : ba1, q, uq);
        if (ka == 0u) { ca0 = cq; u0.a = uq; }
        else          { ca1 = cq; u1.a = uq; }
    }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, cr);
    StoreEpByte5(ep0, ep1, baseIdx + 1u, cg);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, cb);
    StoreEpByte5(ep0, ep1, baseIdx + 3u, cs);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, ca0);
    StoreEpByte5(ep0, ep1, baseIdx + 5u, ca1);
}

void QuantCem9Pow2_6_5(float3 e0, float3 e1, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    flip = 0u;
    if (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b)
    {
        float3 tmp = e0; e0 = e1; e1 = tmp;
        flip = 1u;
    }
    int3 t0 = (int3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    int3 t1 = (int3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    int3 msb = (t0 >= 128) ? int3(1, 1, 1) : int3(0, 0, 0);
    int3 k0 = (int3)clamp(floor((float3)(t0 - 128 * msb) * (63.0 / 127.0) + 0.5), 0.0, 63.0);
    int3 baseV = ((k0 << 1) | (k0 >> 5)) | (msb << 7);
    int3 rem = t1 - baseV;
    int3 m5Pos = clamp((rem + 1) >> 1, 0, 15);
    int3 m5Neg = clamp(rem >> 1, -16, -1) & 31;
    int3 m5 = (rem >= 0) ? m5Pos : m5Neg;
    uint3 uk0 = (uint3)k0;
    uint3 uk1 = ((uint3)msb << 5u) | (uint3)m5;
    uint3 uq0 = (uk0 << 2u) | (uk0 >> 4u);
    uint3 uq1 = (uk1 << 2u) | (uk1 >> 4u);
    int3 bDec = (int3)((uq0 >> 1u) | (uq1 & 0x80u));
    int3 ov = (int3)((uq1 >> 1u) & 0x3Fu);
    ov = (ov >= 32) ? (ov - 64) : ov;
    int3 s = bDec + ov;
    if (ov.x + ov.y + ov.z < 0)
    {
        u0 = (uint3)clamp(int3((s.x + s.z) >> 1, (s.y + s.z) >> 1, s.z), 0, 255);
        u1 = (uint3)clamp(int3((bDec.x + bDec.z) >> 1, (bDec.y + bDec.z) >> 1, bDec.z), 0, 255);
    }
    else
    {
        u0 = (uint3)clamp(bDec, 0, 255);
        u1 = (uint3)clamp(s, 0, 255);
    }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, uk0.x); StoreEpByte5(ep0, ep1, baseIdx + 1u, uk1.x);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, uk0.y); StoreEpByte5(ep0, ep1, baseIdx + 3u, uk1.y);
    StoreEpByte5(ep0, ep1, baseIdx + 4u, uk0.z); StoreEpByte5(ep0, ep1, baseIdx + 5u, uk1.z);
}

void QuantNormPow2_5(float2 e0, float2 e1, uint b, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint2 u0, out uint2 u1)
{
    uint2 c0, c1;
    c0.x = QuantPow2Byte5(e0.x, b, u0.x); c0.y = QuantPow2Byte5(e0.y, b, u0.y);
    c1.x = QuantPow2Byte5(e1.x, b, u1.x); c1.y = QuantPow2Byte5(e1.y, b, u1.y);
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.x); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.x);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.y); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.y);
}

void QuantNormLut_5(float2 e0, float2 e1, uint q, uint baseIdx, inout uint4 ep0, inout uint2 ep1, out uint2 u0, out uint2 u1)
{
    uint2 b0 = (uint2)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint2 b1 = (uint2)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint2 c0 = 0u, c1 = 0u; u0 = 0u; u1 = 0u;
    [loop] for (uint k = 0u; k < 4u; ++k)
    {
        uint inp = (k == 0u) ? b0.x : ((k == 1u) ? b1.x : ((k == 2u) ? b0.y : b1.y));
        uint uq = 0u;
        uint cq = QuantCodeAny_5(inp, q, uq);
        if (k == 0u)      { c0.x = cq; u0.x = uq; }
        else if (k == 1u) { c1.x = cq; u1.x = uq; }
        else if (k == 2u) { c0.y = cq; u0.y = uq; }
        else              { c1.y = cq; u1.y = uq; }
    }
    StoreEpByte5(ep0, ep1, baseIdx + 0u, c0.x); StoreEpByte5(ep0, ep1, baseIdx + 1u, c1.x);
    StoreEpByte5(ep0, ep1, baseIdx + 2u, c0.y); StoreEpByte5(ep0, ep1, baseIdx + 3u, c1.y);
}

void QuantConstAlphaPow2_5(float3 e0, float3 e1, uint minA, uint isZeroA, uint b, out uint4 ep0, out uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    QuantRgbPow2_5(e0, e1, b, 0u, ep0, ep1, u0, u1, flip);
    if (isZeroA != 0u)
    {
        uint uqA = 0u;
        uint cqA = QuantPow2Byte5((float)minA, b, uqA);
        StoreEpByte5(ep0, ep1, 6u, cqA);
        StoreEpByte5(ep0, ep1, 7u, cqA);
    }
}

void QuantConstAlphaLut_5(float3 e0, float3 e1, uint minA, uint isZeroA, uint q, out uint4 ep0, out uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    ep0 = 0u; ep1 = 0u;
    QuantRgbLut_5(e0, e1, q, 0u, ep0, ep1, u0, u1, flip);
    if (isZeroA != 0u)
    {
        uint uqA = 0u;
        uint cqA = QuantCodeAny_5(minA, q, uqA);
        StoreEpByte5(ep0, ep1, 6u, cqA);
        StoreEpByte5(ep0, ep1, 7u, cqA);
    }
}

// ---------- Block Finalizers (pack & reverse weights BEFORE PackEp*_5!) ----------

uint4 Finalize1P_Pow2_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_5(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_Pow2Ep_TritW_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_5(pr, bpr, total, Q, wB, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_Pow2Ep_QuintW_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Quints_5(pr, bpr, total, Q, wB, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_Pow2W_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_5(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_TritW_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_5(pr, bpr, total, Q, wB, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_TritEp_QuintW_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Quints_5(pr, bpr, total, Q, wB, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_Pow2W_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint wBits, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Pow2_5(pr, wBits, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_TritW_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Trits_5(pr, bpr, total, Q, wB, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_QuintEp_QuintW_5(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 pr, uint bpr, uint total, uint Q, uint wB, uint flip)
{
    uint4 wRev = AstcReverse128(PackW_Quints_5(pr, bpr, total, Q, wB, flip));
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_5(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize1P_DP_Pow2_5(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_5(hdr, 17u, epB, epCnt, ep0, ep1);
    WriteEpBits128_5(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_DP_TritEp_5(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_5(hdr, 17u, epB, epCnt, ep0, ep1);
    WriteEpBits128_5(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize1P_DP_QuintEp_5(uint bm, uint cem, uint ccs, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked, uint wBits)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_5(hdr, 17u, epB, epCnt, ep0, ep1);
    WriteEpBits128_5(hdr, 126u - wBits, 2u, ccs);
    return hdr | wRev;
}

uint4 Finalize2P_Pow2_5(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpPow2_5(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_TritEp_5(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpTrit_5(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_QuintEp_5(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint4 wPacked)
{
    uint4 wRev = AstcReverse128(wPacked);
    uint4 hdr = uint4(bm | (1u << 11u) | ((seed & 1023u) << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpQuint_5(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | wRev;
}

uint4 Finalize2P_MultiCem6_8_E128_5(uint seed, uint pIso, uint3 kIso7, uint3 kA7, uint3 kB7, uint wMask25)
{
    uint4 wRev = AstcReverse128(uint4(wMask25 & 0x1FFFFFFu, 0u, 0u, 0u));
    uint cem6 = (pIso == 0u) ? 0x2au : 0x06u;
    uint4 hdr = uint4(0x0e1u | (1u << 11u) | ((seed & 1023u) << 13u) | (cem6 << 23u), 0u, 0u, 0u);
    uint4 ep0 = 0u; uint2 ep1 = 0u;
    if (pIso == 0u)
    {
        StoreEpByte5(ep0, ep1, 0u, kIso7.r); StoreEpByte5(ep0, ep1, 1u, kIso7.g);
        StoreEpByte5(ep0, ep1, 2u, kIso7.b); StoreEpByte5(ep0, ep1, 3u, 127u);
        StoreEpByte5(ep0, ep1, 4u, kA7.r);   StoreEpByte5(ep0, ep1, 5u, kB7.r);
        StoreEpByte5(ep0, ep1, 6u, kA7.g);   StoreEpByte5(ep0, ep1, 7u, kB7.g);
        StoreEpByte5(ep0, ep1, 8u, kA7.b);   StoreEpByte5(ep0, ep1, 9u, kB7.b);
    }
    else
    {
        StoreEpByte5(ep0, ep1, 0u, kA7.r);   StoreEpByte5(ep0, ep1, 1u, kB7.r);
        StoreEpByte5(ep0, ep1, 2u, kA7.g);   StoreEpByte5(ep0, ep1, 3u, kB7.g);
        StoreEpByte5(ep0, ep1, 4u, kA7.b);   StoreEpByte5(ep0, ep1, 5u, kB7.b);
        StoreEpByte5(ep0, ep1, 6u, kIso7.r); StoreEpByte5(ep0, ep1, 7u, kIso7.g);
        StoreEpByte5(ep0, ep1, 8u, kIso7.b); StoreEpByte5(ep0, ep1, 9u, 127u);
    }
    PackEpPow2_5(hdr, 29u, 7u, 10u, ep0, ep1);
    if (pIso != 0u) WriteEpBits128_5(hdr, 102u, 1u, 1u);
    return hdr | wRev;
}

// ---------- BlockMeta5 Pack / Unpack ----------

uint4 PackBlockMeta5(float4 e0, float4 e1, float4 meanAll, uint bestCcs, uint minA, uint maxA, uint flags)
{
    uint mx = PackU4Bytes5((uint4)clamp(floor(e0 + 0.5), 0.0, 255.0));
    uint my = PackU4Bytes5((uint4)clamp(floor(e1 + 0.5), 0.0, 255.0));
    uint3 mu = (uint3)clamp(floor(meanAll.rgb + 0.5), 0.0, 255.0);
    uint mz = mu.r | (mu.g << 8u) | (mu.b << 16u) | ((bestCcs & 3u) << 24u);
    uint mw = (minA & 255u) | ((maxA & 255u) << 8u) | ((flags & 255u) << 24u);
    return uint4(mx, my, mz, mw);
}

void UnpackBlockMeta5(uint4 meta, out float4 e0, out float4 e1, out float4 meanAll, out uint bestCcs, out uint minA, out uint maxA, out uint flags)
{
    e0 = (float4)UnpackU4Bytes5(meta.x);
    e1 = (float4)UnpackU4Bytes5(meta.y);
    bestCcs = (meta.z >> 24u) & 3u;
    minA = meta.w & 255u;
    maxA = (meta.w >> 8u) & 255u;
    flags = meta.w >> 24u;
    meanAll = float4((float)(meta.z & 255u), (float)((meta.z >> 8u) & 255u), (float)((meta.z >> 16u) & 255u),
                     ((flags & 1u) != 0u) ? 0.5 * (float)(minA + maxA) : 255.0);
}

// ---------- Exact ASTC 5x5 Weight Quantization / Unquantization (Q2..Q32) ----------

uint UnquantW5(uint rk, uint q)
{
    if (q == ASTC_QUANT_2)  return rk << 6u;
    if (q == ASTC_QUANT_3)  return rk << 5u;
    if (q == ASTC_QUANT_4)  return rk * 21u + (rk >> 1u);
    if (q == ASTC_QUANT_5)  return rk << 4u;
    if (q == ASTC_QUANT_8)  { uint w = (rk << 3u) | rk; return w + (w >> 5u); }
    if (q == ASTC_QUANT_16) { uint w = (rk << 2u) | (rk >> 2u); return w + (w >> 5u); }
    if (q == ASTC_QUANT_32) { uint w = (rk << 1u) | (rk >> 4u); return w + (w >> 5u); }
    // Scrambled BISE weights: Q6, Q10, Q12, Q20, Q24 (verified bit-exact vs astcenc 5.7.1)
    uint isTrit = (q == ASTC_QUANT_6 || q == ASTC_QUANT_12 || q == ASTC_QUANT_24) ? 1u : 0u;
    uint Q = (q == ASTC_QUANT_6) ? 6u : ((q == ASTC_QUANT_10) ? 10u : ((q == ASTC_QUANT_12) ? 12u : ((q == ASTC_QUANT_20) ? 20u : 24u)));
    uint halfQ = Q >> 1u;
    uint odd = (rk < halfQ) ? 0u : 1u;
    uint val = (rk < halfQ) ? rk : ((Q - 1u) - rk);
    uint m = (isTrit != 0u) ? ((val * 0xAAABu) >> 17u) : ((val * 0xCCCDu) >> 18u);
    uint d = val - m * ((isTrit != 0u) ? 3u : 5u);
    uint A = (odd != 0u) ? 0x7Fu : 0u;
    uint B = (q == ASTC_QUANT_12) ? ((m << 6u) | (m << 2u) | m)
           : (q == ASTC_QUANT_20) ? ((m << 6u) | (m << 1u))
           : (q == ASTC_QUANT_24) ? ((m << 5u) | m) : 0u;
    uint C = (q == ASTC_QUANT_6) ? 50u : ((q == ASTC_QUANT_10) ? 28u : ((q == ASTC_QUANT_12) ? 23u : ((q == ASTC_QUANT_20) ? 13u : 11u)));
    uint uq = (((d * C + B) ^ A) >> 2u) | (A & 0x20u);
    return uq + (uq >> 5u);
}

uint QuantW5(float t01, uint q)
{
    float w64 = clamp(t01, 0.0, 1.0) * 64.0;
    if (q == ASTC_QUANT_2)  return (w64 >= 32.0) ? 1u : 0u;
    if (q == ASTC_QUANT_3)  return (w64 < 16.0) ? 0u : ((w64 < 48.0) ? 1u : 2u);
    if (q == ASTC_QUANT_4)  return (w64 < 10.5) ? 0u : ((w64 < 32.0) ? 1u : ((w64 < 53.5) ? 2u : 3u));
    if (q == ASTC_QUANT_5)  return (uint)clamp(floor(w64 * (4.0 / 64.0) + 0.5), 0.0, 4.0);
    if (q == ASTC_QUANT_6)  return (w64 < 6.0) ? 0u : ((w64 < 18.5) ? 1u : ((w64 < 32.0) ? 2u : ((w64 < 45.5) ? 3u : ((w64 < 58.0) ? 4u : 5u))));
    if (q == ASTC_QUANT_8)  return (w64 < 32.0) ? min((uint)((w64 + 4.5) * (1.0 / 9.0)), 3u) : min((uint)((w64 + 3.5) * (1.0 / 9.0)), 7u);
    if (q == ASTC_QUANT_10) return (w64 < 32.0) ? min((uint)((w64 + 3.5) * (1.0 / 7.0)), 4u) : (9u - min((uint)((64.0 - w64 + 3.5) * (1.0 / 7.0)), 4u));
    if (q == ASTC_QUANT_12) return (uint)clamp(floor(w64 * (11.0 / 64.0) + 0.5), 0.0, 11.0);
    if (q == ASTC_QUANT_16) return (w64 < 32.0) ? min((uint)((w64 + 2.0) * 0.25), 7u) : min((uint)((w64 + 1.0) * 0.25), 15u);
    if (q == ASTC_QUANT_20) return (uint)clamp(floor(w64 * (19.0 / 64.0) + 0.5), 0.0, 19.0);
    if (q == ASTC_QUANT_24) return (uint)clamp(floor(w64 * (23.0 / 64.0) + 0.5), 0.0, 23.0);
    return (w64 < 32.0) ? min((uint)((w64 + 1.0) * 0.5), 15u) : min((uint)(w64 * 0.5), 31u);
}

// ---------- ASTC 5x5 Hardware Bilinear Weight Upsampling (Ds = 256) ----------

uint GsCoord5(uint p, uint N)
{
    return 4u * p * (N - 1u);
}

uint EvalUpsample1P_Row5(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 5u) ? (x << 4u) : GsCoord5(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = UnquantW5(ReadBits4_5(pr, (r0Base + js) * bpr, bpr), q);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = UnquantW5(ReadBits4_5(pr, (r0Base + min(js + 1u, gw - 1u)) * bpr, bpr), q);
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = UnquantW5(ReadBits4_5(pr, (r1Base + js) * bpr, bpr), q);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = UnquantW5(ReadBits4_5(pr, (r0Base + js1) * bpr, bpr), q);
        uint p01 = UnquantW5(ReadBits4_5(pr, (r1Base + js ) * bpr, bpr), q);
        uint p11 = UnquantW5(ReadBits4_5(pr, (r1Base + js1) * bpr, bpr), q);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

uint EvalUpsample1P_5(uint4 pr, uint bpr, uint q, uint gw, uint gh, uint x, uint y)
{
    uint gt = (gh == 5u) ? (y << 4u) : GsCoord5(y, gh);
    uint jt = gt >> 4u, ft = gt & 15u;
    uint jt1 = min(jt + 1u, gh - 1u);
    return EvalUpsample1P_Row5(pr, bpr, q, gw, x, jt * gw, jt1 * gw, ft);
}

void EvalUpsampleDP_RowPair5(uint4 pr, uint bpr, uint q, uint gw, uint x, uint r0Base, uint r1Base, uint ft, out uint w0, out uint w1)
{
    uint gs = (gw == 5u) ? (x << 4u) : GsCoord5(x, gw);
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
    uint a00 = UnquantW5(ReadBits4_5(pr, i00 * bpr, bpr), q);
    uint a10 = UnquantW5(ReadBits4_5(pr, i10 * bpr, bpr), q);
    uint a01 = UnquantW5(ReadBits4_5(pr, i01 * bpr, bpr), q);
    uint a11 = UnquantW5(ReadBits4_5(pr, i11 * bpr, bpr), q);
    w0 = (a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11 + 8u) >> 4u;
    uint b00 = UnquantW5(ReadBits4_5(pr, (i00 + 1u) * bpr, bpr), q);
    uint b10 = UnquantW5(ReadBits4_5(pr, (i10 + 1u) * bpr, bpr), q);
    uint b01 = UnquantW5(ReadBits4_5(pr, (i01 + 1u) * bpr, bpr), q);
    uint b11 = UnquantW5(ReadBits4_5(pr, (i11 + 1u) * bpr, bpr), q);
    w1 = (b00 * w00 + b10 * w10 + b01 * w01 + b11 * w11 + 8u) >> 4u;
}

// ---------- Exact 1D Separable Pseudoinverse for 5x5 (Ds = 256, ZERO dcl_indexableTemp) ----------

float4 UnpackBytes4_5(uint w)
{
    return float4((float)(w & 255u), (float)((w >> 8u) & 255u), (float)((w >> 16u) & 255u), (float)(w >> 24u)) * (1.0 / 255.0);
}

void PinvWeights5(uint N, uint g, out float4 w0, out float w1)
{
    if (N == 4u)
    {
        if (g == 0u)      { w0 = float4(+0.985714, +0.057143, -0.085714, +0.057143); w1 = -0.014286; }
        else if (g == 1u) { w0 = float4(-0.252381, +1.009524, +0.485714, -0.323810); w1 = +0.080952; }
        else if (g == 2u) { w0 = float4(+0.080952, -0.323810, +0.485714, +1.009524); w1 = -0.252381; }
        else              { w0 = float4(-0.014286, +0.057143, -0.085714, +0.057143); w1 = +0.985714; }
    }
    else if (N == 3u)
    {
        if (g == 0u)      { w0 = float4(+0.828571, +0.342857, -0.142857, -0.057143); w1 = +0.028571; }
        else if (g == 1u) { w0 = float4(-0.142857, +0.285714, +0.714286, +0.285714); w1 = -0.142857; }
        else              { w0 = float4(+0.028571, -0.057143, -0.142857, +0.342857); w1 = +0.828571; }
    }
    else
    {
        if (g == 0u)      { w0 = float4(+0.600000, +0.400000, +0.200000,  0.000000); w1 = -0.200000; }
        else              { w0 = float4(-0.200000,  0.000000, +0.200000, +0.400000); w1 = +0.600000; }
    }
}

// 25 1-byte normalized projections packed into 7 uints:
// rowLo.x..w = rows 0..3 cols 0..3, row4Lo = row 4 cols 0..3, col4Pk.x = rows 0..3 col 4, col4Pk.y = row 4 col 4.
struct GridProj5
{
    uint4 rowLo;
    uint  row4Lo;
    uint2 col4Pk;
};

void SetGridRow5(inout GridProj5 gp, uint y, uint glo, uint g4)
{
    if (y == 0u)      { gp.rowLo.x = glo; gp.col4Pk.x |= g4; }
    else if (y == 1u) { gp.rowLo.y = glo; gp.col4Pk.x |= g4 << 8u; }
    else if (y == 2u) { gp.rowLo.z = glo; gp.col4Pk.x |= g4 << 16u; }
    else if (y == 3u) { gp.rowLo.w = glo; gp.col4Pk.x |= g4 << 24u; }
    else              { gp.row4Lo  = glo; gp.col4Pk.y  = g4; }
}

void GetGridRow5(GridProj5 gp, uint y, out uint rlo, out uint r4)
{
    rlo = (y < 4u) ? PickU4_5(gp.rowLo, y) : gp.row4Lo;
    r4  = (y < 4u) ? ((gp.col4Pk.x >> (y * 8u)) & 255u) : (gp.col4Pk.y & 255u);
}

uint ExtractRowByte5(uint rlo, uint r4, uint x)
{
    return (x < 4u) ? ((rlo >> (x * 8u)) & 255u) : r4;
}

float3 GetCachedRgbRowPx5(uint rloR, uint r4R, uint rloG, uint r4G, uint rloB, uint r4B, uint x)
{
    return float3(
        (float)ExtractRowByte5(rloR, r4R, x),
        (float)ExtractRowByte5(rloG, r4G, x),
        (float)ExtractRowByte5(rloB, r4B, x));
}

float4 GetCachedRgbaRowPx5(uint rloR, uint r4R, uint rloG, uint r4G, uint rloB, uint r4B, uint rloA, uint r4A, uint x)
{
    return float4(
        (float)ExtractRowByte5(rloR, r4R, x),
        (float)ExtractRowByte5(rloG, r4G, x),
        (float)ExtractRowByte5(rloB, r4B, x),
        (float)ExtractRowByte5(rloA, r4A, x));
}

float EvalPinv1D_Row5(uint rlo, uint r4, float4 w0, float w1)
{
    float4 v0 = float4((float)(rlo & 255u), (float)((rlo >> 8u) & 255u), (float)((rlo >> 16u) & 255u), (float)(rlo >> 24u));
    return dot(v0, w0) + (float)r4 * w1;
}

uint4 QuantGridPinv_5(GridProj5 gp, uint gw, uint gh, uint q, uint bpr)
{
    uint4 pr = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0;
        float  col4 = 0.0;
        if (gw == 5u)
        {
            if (gx < 4u)
            {
                uint sh = gx * 8u;
                col0 = float4((gp.rowLo.x >> sh) & 255u, (gp.rowLo.y >> sh) & 255u,
                              (gp.rowLo.z >> sh) & 255u, (gp.rowLo.w >> sh) & 255u) * (1.0 / 255.0);
                col4 = (float)((gp.row4Lo >> sh) & 255u) * (1.0 / 255.0);
            }
            else
            {
                col0 = UnpackBytes4_5(gp.col4Pk.x);
                col4 = (float)(gp.col4Pk.y & 255u) * (1.0 / 255.0);
            }
        }
        else
        {
            float4 wx0; float wx1;
            PinvWeights5(gw, gx, wx0, wx1);
            [loop] for (uint y = 0u; y < 5u; ++y)
            {
                uint rlo = (y < 4u) ? PickU4_5(gp.rowLo, y) : gp.row4Lo;
                uint r4  = (y < 4u) ? ((gp.col4Pk.x >> (y * 8u)) & 255u) : (gp.col4Pk.y & 255u);
                float rv = dot(UnpackBytes4_5(rlo), wx0) + (float)r4 * (1.0 / 255.0) * wx1;
                if (y < 4u) SetF4_5(col0, y, rv); else col4 = rv;
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 5u)
            {
                v = (gy < 4u) ? PickF4_5(col0, gy) : col4;
            }
            else
            {
                float4 wy0; float wy1;
                PinvWeights5(gh, gy, wy0, wy1);
                v = dot(col0, wy0) + col4 * wy1;
            }
            WriteBits4_5(pr, (gy * gw + gx) * bpr, bpr, QuantW5(saturate(v), q));
        }
    }
    return pr;
}

uint UnquantW5_Q8(uint rk) { return rk * 9u + (rk >> 2u); }
uint UnquantW5_Q4(uint rk) { return rk * 21u + (rk >> 1u); }
uint UnquantW5_Q10(uint rk) { return rk * 7u + ((rk >= 5u) ? 1u : 0u); }

uint UnquantW5_Pow2(uint rk, uint q)
{
    if (q == ASTC_QUANT_2)  return rk << 6u;
    if (q == ASTC_QUANT_4)  return rk * 21u + (rk >> 1u);
    if (q == ASTC_QUANT_8)  return rk * 9u + (rk >> 2u);
    if (q == ASTC_QUANT_16) { uint w = (rk << 2u) | (rk >> 2u); return w + (w >> 5u); }
    uint w = (rk << 1u) | (rk >> 4u);
    return w + (w >> 5u);
}

uint QuantW5_Pow2(float t01, uint q)
{
    float w64 = clamp(t01, 0.0, 1.0) * 64.0;
    if (q == ASTC_QUANT_2)  return (w64 >= 32.0) ? 1u : 0u;
    if (q == ASTC_QUANT_4)  return (w64 < 10.5) ? 0u : ((w64 < 32.0) ? 1u : ((w64 < 53.5) ? 2u : 3u));
    if (q == ASTC_QUANT_8)  return (w64 < 32.0) ? min((uint)((w64 + 4.5) * (1.0 / 9.0)), 3u) : min((uint)((w64 + 3.5) * (1.0 / 9.0)), 7u);
    if (q == ASTC_QUANT_16) return (w64 < 32.0) ? min((uint)((w64 + 2.0) * 0.25), 7u) : min((uint)((w64 + 1.0) * 0.25), 15u);
    return (w64 < 32.0) ? min((uint)((w64 + 1.0) * 0.5), 15u) : min((uint)(w64 * 0.5), 31u);
}

uint4 PackRows5x5_3b_5(uint r0, uint r1, uint r2, uint r3, uint r4)
{
    return uint4(
        r0 | (r1 << 15u) | (r2 << 30u),
        (r2 >> 2u) | (r3 << 13u) | (r4 << 28u),
        r4 >> 4u,
        0u);
}

uint4 PackRows5x5_2b_5(uint r0, uint r1, uint r2, uint r3, uint r4)
{
    return uint4(
        r0 | (r1 << 10u) | (r2 << 20u) | (r3 << 30u),
        (r3 >> 2u) | (r4 << 8u),
        0u,
        0u);
}

uint4 PackRows5x5_4b_5(uint r0, uint r1, uint r2, uint r3, uint r4)
{
    return uint4(
        r0 | (r1 << 20u),
        (r1 >> 12u) | (r2 << 8u) | (r3 << 28u),
        (r3 >> 4u) | (r4 << 16u),
        r4 >> 16u);
}

uint4 PackDp3x3_Pow2_5(uint3 a0, uint3 a1, uint3 a2, uint3 b0, uint3 b1, uint3 b2, uint useQ8)
{
    if (useQ8 != 0u)
    {
        uint p0 = a0.x | (b0.x << 3u) | (a0.y << 6u) | (b0.y << 9u) | (a0.z << 12u) | (b0.z << 15u);
        uint p1 = a1.x | (b1.x << 3u) | (a1.y << 6u) | (b1.y << 9u) | (a1.z << 12u) | (b1.z << 15u);
        uint p2 = a2.x | (b2.x << 3u) | (a2.y << 6u) | (b2.y << 9u) | (a2.z << 12u) | (b2.z << 15u);
        return uint4(p0 | (p1 << 18u), (p1 >> 14u) | (p2 << 4u), 0u, 0u);
    }
    uint p0 = a0.x | (b0.x << 4u) | (a0.y << 8u) | (b0.y << 12u) | (a0.z << 16u) | (b0.z << 20u);
    uint p1 = a1.x | (b1.x << 4u) | (a1.y << 8u) | (b1.y << 12u) | (a1.z << 16u) | (b1.z << 20u);
    uint p2 = a2.x | (b2.x << 4u) | (a2.y << 8u) | (b2.y << 12u) | (a2.z << 16u) | (b2.z << 20u);
    return uint4(p0 | (p1 << 24u), (p1 >> 8u) | (p2 << 16u), p2 >> 16u, 0u);
}

uint Upsample1D_3To5_5(uint3 r, uint x)
{
    return (x == 0u) ? r.x : ((x == 1u) ? ((r.x + r.y + 1u) >> 1u) : ((x == 2u) ? r.y : ((x == 3u) ? ((r.y + r.z + 1u) >> 1u) : r.z)));
}

uint PickUpsample3x3_5(uint3 r0, uint3 r1, uint3 r2, uint x, uint y)
{
    if ((y & 1u) == 0u)
    {
        return Upsample1D_3To5_5((y == 0u) ? r0 : ((y == 2u) ? r1 : r2), x);
    }
    uint3 ra = (y == 1u) ? r0 : r1;
    uint3 rb = (y == 1u) ? r1 : r2;
    if ((x & 1u) == 0u)
    {
        uint va = (x == 0u) ? ra.x : ((x == 2u) ? ra.y : ra.z);
        uint vb = (x == 0u) ? rb.x : ((x == 2u) ? rb.y : rb.z);
        return (va + vb + 1u) >> 1u;
    }
    uint s = (x == 1u) ? (ra.x + ra.y + rb.x + rb.y) : (ra.y + ra.z + rb.y + rb.z);
    return (s + 2u) >> 2u;
}

uint4 PackGrid3x3_5b_5(uint3 a0, uint3 a1, uint3 a2)
{
    uint p0 = a0.x | (a0.y << 5u) | (a0.z << 10u);
    uint p1 = a1.x | (a1.y << 5u) | (a1.z << 10u);
    uint p2 = a2.x | (a2.y << 5u) | (a2.z << 10u);
    return uint4(p0 | (p1 << 15u) | (p2 << 30u), p2 >> 2u, 0u, 0u);
}

uint3 FilterRow3_5(uint rlo, uint r4)
{
    uint p0 = rlo & 255u;
    uint p1 = (rlo >> 8u) & 255u;
    uint p2 = (rlo >> 16u) & 255u;
    uint p3 = rlo >> 24u;
    return uint3((3u * p0 + p1 + 2u) >> 2u, (p1 + 2u * p2 + p3 + 2u) >> 2u, (p3 + 3u * r4 + 2u) >> 2u);
}

void FilterGrid3x3_5(GridProj5 gp, out uint3 k0, out uint3 k1, out uint3 k2)
{
    uint rlo0, r40, rlo1, r41, rlo2, r42, rlo3, r43, rlo4, r44;
    GetGridRow5(gp, 0u, rlo0, r40);
    GetGridRow5(gp, 1u, rlo1, r41);
    GetGridRow5(gp, 2u, rlo2, r42);
    GetGridRow5(gp, 3u, rlo3, r43);
    GetGridRow5(gp, 4u, rlo4, r44);
    uint3 f0 = FilterRow3_5(rlo0, r40);
    uint3 f1 = FilterRow3_5(rlo1, r41);
    uint3 f2 = FilterRow3_5(rlo2, r42);
    uint3 f3 = FilterRow3_5(rlo3, r43);
    uint3 f4 = FilterRow3_5(rlo4, r44);
    k0 = (3u * f0 + f1 + 2u) >> 2u;
    k1 = (f1 + 2u * f2 + f3 + 2u) >> 2u;
    k2 = (f3 + 3u * f4 + 2u) >> 2u;
}

float3 MulM1D_3To5_5(float3 v)
{
    return float3(1.25 * v.x + 0.25 * v.y, 0.25 * v.x + 1.50 * v.y + 0.25 * v.z, 0.25 * v.y + 1.25 * v.z);
}

float EvalSw2_3x3_5(float3 w0, float3 w1, float3 w2)
{
    float3 m0 = MulM1D_3To5_5(w0);
    float3 m1 = MulM1D_3To5_5(w1);
    float3 m2 = MulM1D_3To5_5(w2);
    return dot(w0, 1.25 * m0 + 0.25 * m1)
         + dot(w1, 0.25 * m0 + 1.50 * m1 + 0.25 * m2)
         + dot(w2, 0.25 * m1 + 1.25 * m2);
}

float3 TransposeRow3_5(uint rlo, uint r4)
{
    float p0 = (float)(rlo & 255u);
    float p1 = (float)((rlo >> 8u) & 255u);
    float p2 = (float)((rlo >> 16u) & 255u);
    float p3 = (float)(rlo >> 24u);
    float p4 = (float)r4;
    return float3(p0 + 0.5 * p1, 0.5 * p1 + p2 + 0.5 * p3, 0.5 * p3 + p4);
}

void TransposeSum3x3_5(GridProj5 gp, out float3 q0, out float3 q1, out float3 q2)
{
    uint rlo0, r40, rlo1, r41, rlo2, r42, rlo3, r43, rlo4, r44;
    GetGridRow5(gp, 0u, rlo0, r40);
    GetGridRow5(gp, 1u, rlo1, r41);
    GetGridRow5(gp, 2u, rlo2, r42);
    GetGridRow5(gp, 3u, rlo3, r43);
    GetGridRow5(gp, 4u, rlo4, r44);
    float3 t0 = TransposeRow3_5(rlo0, r40);
    float3 t1 = TransposeRow3_5(rlo1, r41);
    float3 t2 = TransposeRow3_5(rlo2, r42);
    float3 t3 = TransposeRow3_5(rlo3, r43);
    float3 t4 = TransposeRow3_5(rlo4, r44);
    q0 = t0 + 0.5 * t1;
    q1 = 0.5 * t1 + t2 + 0.5 * t3;
    q2 = 0.5 * t3 + t4;
}

float3 TransposeCol3_AtX_5(GridProj5 gp, uint x)
{
    uint rlo0, r40, rlo1, r41, rlo2, r42, rlo3, r43, rlo4, r44;
    GetGridRow5(gp, 0u, rlo0, r40);
    GetGridRow5(gp, 1u, rlo1, r41);
    GetGridRow5(gp, 2u, rlo2, r42);
    GetGridRow5(gp, 3u, rlo3, r43);
    GetGridRow5(gp, 4u, rlo4, r44);
    float p0 = (float)ExtractRowByte5(rlo0, r40, x);
    float p1 = (float)ExtractRowByte5(rlo1, r41, x);
    float p2 = (float)ExtractRowByte5(rlo2, r42, x);
    float p3 = (float)ExtractRowByte5(rlo3, r43, x);
    float p4 = (float)ExtractRowByte5(rlo4, r44, x);
    return float3(p0 + 0.5 * p1, 0.5 * p1 + p2 + 0.5 * p3, 0.5 * p3 + p4);
}

uint3 FilterCol3_AtX_5(GridProj5 gp, uint x)
{
    uint rlo0, r40, rlo1, r41, rlo2, r42, rlo3, r43, rlo4, r44;
    GetGridRow5(gp, 0u, rlo0, r40);
    GetGridRow5(gp, 1u, rlo1, r41);
    GetGridRow5(gp, 2u, rlo2, r42);
    GetGridRow5(gp, 3u, rlo3, r43);
    GetGridRow5(gp, 4u, rlo4, r44);
    uint p0 = ExtractRowByte5(rlo0, r40, x);
    uint p1 = ExtractRowByte5(rlo1, r41, x);
    uint p2 = ExtractRowByte5(rlo2, r42, x);
    uint p3 = ExtractRowByte5(rlo3, r43, x);
    uint p4 = ExtractRowByte5(rlo4, r44, x);
    return uint3((3u * p0 + p1 + 2u) >> 2u, (p1 + 2u * p2 + p3 + 2u) >> 2u, (p3 + 3u * p4 + 2u) >> 2u);
}

void StoreKnotByte5(inout uint4 uqLo, inout uint uqHi, uint idx, uint val)
{
    uint sh = (idx & 3u) * 8u;
    uint v = (val & 255u) << sh;
    if (idx < 4u) uqLo.x |= v;
    else if (idx < 8u) uqLo.y |= v;
    else if (idx < 12u) uqLo.z |= v;
    else if (idx < 16u) uqLo.w |= v;
    else uqHi |= v;
}

uint PickKnotByte5(uint4 uqLo, uint uqHi, uint idx)
{
    uint w = (idx < 4u) ? uqLo.x : ((idx < 8u) ? uqLo.y : ((idx < 12u) ? uqLo.z : ((idx < 16u) ? uqLo.w : uqHi)));
    return (w >> ((idx & 3u) * 8u)) & 255u;
}

uint4 QuantGridPinv_Unquant5(GridProj5 gp, uint gw, uint gh, uint q, uint bpr, out uint4 uqLo, out uint uqHi)
{
    uint4 pr = 0u;
    uqLo = 0u;
    uqHi = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0;
        float  col4 = 0.0;
        if (gw == 5u)
        {
            if (gx < 4u)
            {
                uint sh = gx * 8u;
                col0 = float4((gp.rowLo.x >> sh) & 255u, (gp.rowLo.y >> sh) & 255u,
                              (gp.rowLo.z >> sh) & 255u, (gp.rowLo.w >> sh) & 255u) * (1.0 / 255.0);
                col4 = (float)((gp.row4Lo >> sh) & 255u) * (1.0 / 255.0);
            }
            else
            {
                col0 = UnpackBytes4_5(gp.col4Pk.x);
                col4 = (float)(gp.col4Pk.y & 255u) * (1.0 / 255.0);
            }
        }
        else
        {
            float4 wx0; float wx1;
            PinvWeights5(gw, gx, wx0, wx1);
            [loop] for (uint y = 0u; y < 5u; ++y)
            {
                uint rlo = (y < 4u) ? PickU4_5(gp.rowLo, y) : gp.row4Lo;
                uint r4  = (y < 4u) ? ((gp.col4Pk.x >> (y * 8u)) & 255u) : (gp.col4Pk.y & 255u);
                float rv = dot(UnpackBytes4_5(rlo), wx0) + (float)r4 * (1.0 / 255.0) * wx1;
                if (y < 4u) SetF4_5(col0, y, rv); else col4 = rv;
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 5u)
            {
                v = (gy < 4u) ? PickF4_5(col0, gy) : col4;
            }
            else
            {
                float4 wy0; float wy1;
                PinvWeights5(gh, gy, wy0, wy1);
                v = dot(col0, wy0) + col4 * wy1;
            }
            uint gi = gy * gw + gx;
            uint rk = QuantW5(saturate(v), q);
            WriteBits4_5(pr, gi * bpr, bpr, rk);
            if (gi < 20u) StoreKnotByte5(uqLo, uqHi, gi, UnquantW5(rk, q));
        }
    }
    return pr;
}

uint4 QuantGridPinv_Pow2_Unquant5(GridProj5 gp, uint gw, uint gh, uint q, uint bpr, out uint4 uqLo, out uint uqHi)
{
    uint4 pr = 0u;
    uqLo = 0u;
    uqHi = 0u;
    [loop] for (uint gx = 0u; gx < gw; ++gx)
    {
        float4 col0 = 0.0;
        float  col4 = 0.0;
        if (gw == 5u)
        {
            if (gx < 4u)
            {
                uint sh = gx * 8u;
                col0 = float4((gp.rowLo.x >> sh) & 255u, (gp.rowLo.y >> sh) & 255u,
                              (gp.rowLo.z >> sh) & 255u, (gp.rowLo.w >> sh) & 255u) * (1.0 / 255.0);
                col4 = (float)((gp.row4Lo >> sh) & 255u) * (1.0 / 255.0);
            }
            else
            {
                col0 = UnpackBytes4_5(gp.col4Pk.x);
                col4 = (float)(gp.col4Pk.y & 255u) * (1.0 / 255.0);
            }
        }
        else
        {
            float4 wx0; float wx1;
            PinvWeights5(gw, gx, wx0, wx1);
            [loop] for (uint y = 0u; y < 5u; ++y)
            {
                uint rlo = (y < 4u) ? PickU4_5(gp.rowLo, y) : gp.row4Lo;
                uint r4  = (y < 4u) ? ((gp.col4Pk.x >> (y * 8u)) & 255u) : (gp.col4Pk.y & 255u);
                float rv = dot(UnpackBytes4_5(rlo), wx0) + (float)r4 * (1.0 / 255.0) * wx1;
                if (y < 4u) SetF4_5(col0, y, rv); else col4 = rv;
            }
        }
        [loop] for (uint gy = 0u; gy < gh; ++gy)
        {
            float v;
            if (gh == 5u)
            {
                v = (gy < 4u) ? PickF4_5(col0, gy) : col4;
            }
            else
            {
                float4 wy0; float wy1;
                PinvWeights5(gh, gy, wy0, wy1);
                v = dot(col0, wy0) + col4 * wy1;
            }
            uint gi = gy * gw + gx;
            uint rk = QuantW5_Pow2(saturate(v), q);
            WriteBits4_5(pr, gi * bpr, bpr, rk);
            if (gi < 20u) StoreKnotByte5(uqLo, uqHi, gi, UnquantW5_Pow2(rk, q));
        }
    }
    return pr;
}

uint EvalUpsample1P_CachedRow5(uint4 uqLo, uint uqHi, uint gw, uint x, uint r0Base, uint r1Base, uint ft)
{
    uint gs = (gw == 5u) ? (x << 4u) : GsCoord5(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint p00 = PickKnotByte5(uqLo, uqHi, r0Base + js);
    uint res = p00;
    if (ft == 0u)
    {
        if (fs != 0u)
        {
            uint p10 = PickKnotByte5(uqLo, uqHi, r0Base + min(js + 1u, gw - 1u));
            res = (p00 * (16u - fs) + p10 * fs + 8u) >> 4u;
        }
    }
    else if (fs == 0u)
    {
        uint p01 = PickKnotByte5(uqLo, uqHi, r1Base + js);
        res = (p00 * (16u - ft) + p01 * ft + 8u) >> 4u;
    }
    else
    {
        uint w11 = (fs * ft + 8u) >> 4u;
        uint w10 = fs - w11;
        uint w01 = ft - w11;
        uint w00 = 16u - fs - ft + w11;
        uint js1 = min(js + 1u, gw - 1u);
        uint p10 = PickKnotByte5(uqLo, uqHi, r0Base + js1);
        uint p01 = PickKnotByte5(uqLo, uqHi, r1Base + js);
        uint p11 = PickKnotByte5(uqLo, uqHi, r1Base + js1);
        res = (p00 * w00 + p10 * w10 + p01 * w01 + p11 * w11 + 8u) >> 4u;
    }
    return res;
}

void EvalUpsampleDP_CachedRowPair5(
    uint4 uq0Lo, uint uq0Hi, uint4 uq1Lo, uint uq1Hi,
    uint gw, uint x, uint r0Base, uint r1Base, uint ft, out uint w0, out uint w1)
{
    uint gs = (gw == 5u) ? (x << 4u) : GsCoord5(x, gw);
    uint js = gs >> 4u, fs = gs & 15u;
    uint w11 = (fs * ft + 8u) >> 4u;
    uint w10 = fs - w11;
    uint w01 = ft - w11;
    uint w00 = 16u - fs - ft + w11;
    uint js1 = min(js + 1u, gw - 1u);
    uint i00 = r0Base + js;
    uint i10 = r0Base + js1;
    uint i01 = r1Base + js;
    uint i11 = r1Base + js1;
    uint a00 = PickKnotByte5(uq0Lo, uq0Hi, i00);
    uint a10 = PickKnotByte5(uq0Lo, uq0Hi, i10);
    uint a01 = PickKnotByte5(uq0Lo, uq0Hi, i01);
    uint a11 = PickKnotByte5(uq0Lo, uq0Hi, i11);
    w0 = (a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11 + 8u) >> 4u;
    uint b00 = PickKnotByte5(uq1Lo, uq1Hi, i00);
    uint b10 = PickKnotByte5(uq1Lo, uq1Hi, i10);
    uint b01 = PickKnotByte5(uq1Lo, uq1Hi, i01);
    uint b11 = PickKnotByte5(uq1Lo, uq1Hi, i11);
    w1 = (b00 * w00 + b10 * w10 + b01 * w01 + b11 * w11 + 8u) >> 4u;
}

uint4 InterleaveDpRanks5(uint4 pr0, uint4 pr1, uint nGrid, uint bpr)
{
    uint4 pr = 0u;
    [loop] for (uint gi = 0u; gi < nGrid; ++gi)
    {
        WriteBits4_5(pr, (gi * 2u) * bpr, bpr, ReadBits4_5(pr0, gi * bpr, bpr));
        WriteBits4_5(pr, (gi * 2u + 1u) * bpr, bpr, ReadBits4_5(pr1, gi * bpr, bpr));
    }
    return pr;
}

// ---------- Arm-Verified 25-Bit 5x5 2-Partition Table (64 canonical masks, binary tree -> 0 ImmCB in GLES3) ----------

uint2 GetPart2SeedMask64_5(uint i)
{
    if (i < 32u)
    {
        if (i < 16u)
        {
            if (i < 8u)
            {
                if (i < 4u)
                {
                    if (i < 2u) return (i == 0u) ? uint2(120u, 0x000001fu) : uint2(256u, 0x00003ffu);
                    return (i == 2u) ? uint2( 60u, 0x1ff8000u) : uint2( 81u, 0x00fffffu);
                }
                if (i < 6u) return (i == 4u) ? uint2( 16u, 0x0108421u) : uint2( 28u, 0x1ce739cu);
                return (i == 6u) ? uint2( 31u, 0x18c6318u) : uint2(145u, 0x0f7bdefu);
            }
            if (i < 12u)
            {
                if (i < 10u) return (i == 8u) ? uint2(986u, 0x18e7bffu) : uint2(156u, 0x000431cu);
                return (i == 10u) ? uint2(275u, 0x0f38c20u) : uint2(261u, 0x0000218u);
            }
            if (i < 14u) return (i == 12u) ? uint2( 43u, 0x008639eu) : uint2(188u, 0x077ffffu);
            return (i == 14u) ? uint2(697u, 0x00073ffu) : uint2(198u, 0x00873ffu);
        }
        if (i < 24u)
        {
            if (i < 20u)
            {
                if (i < 18u) return (i == 16u) ? uint2( 10u, 0x1ce73deu) : uint2(580u, 0x1cc4000u);
                return (i == 18u) ? uint2(283u, 0x1ffffdcu) : uint2( 72u, 0x0008cefu);
            }
            if (i < 22u) return (i == 20u) ? uint2(217u, 0x0000467u) : uint2(782u, 0x0108000u);
            return (i == 22u) ? uint2(280u, 0x1fe0000u) : uint2(593u, 0x000439eu);
        }
        if (i < 28u)
        {
            if (i < 26u) return (i == 24u) ? uint2(534u, 0x18c739cu) : uint2(240u, 0x0f79c61u);
            return (i == 26u) ? uint2( 17u, 0x00001ffu) : uint2(993u, 0x00003dfu);
        }
        if (i < 30u) return (i == 28u) ? uint2(476u, 0x0738c61u) : uint2(601u, 0x000031fu);
        return (i == 30u) ? uint2(684u, 0x18e7bdfu) : uint2( 73u, 0x00c73deu);
    }
    if (i < 48u)
    {
        if (i < 40u)
        {
            if (i < 36u)
            {
                if (i < 34u) return (i == 32u) ? uint2( 13u, 0x073bfffu) : uint2(361u, 0x1ffff98u);
                return (i == 34u) ? uint2(  9u, 0x1fffbdcu) : uint2(410u, 0x0004218u);
            }
            if (i < 38u) return (i == 36u) ? uint2(596u, 0x1ffffd8u) : uint2(814u, 0x077bfffu);
            return (i == 38u) ? uint2(289u, 0x1ce7318u) : uint2(559u, 0x1cc6318u);
        }
        if (i < 44u)
        {
            if (i < 42u) return (i == 40u) ? uint2(281u, 0x1ce739eu) : uint2(561u, 0x01fffffu);
            return (i == 42u) ? uint2(996u, 0x0f7bdffu) : uint2(492u, 0x0739defu);
        }
        if (i < 46u) return (i == 44u) ? uint2(799u, 0x0108c63u) : uint2(692u, 0x0f7bce7u);
        return (i == 46u) ? uint2(792u, 0x18c4210u) : uint2(  2u, 0x0008463u);
    }
    if (i < 56u)
    {
        if (i < 52u)
        {
            if (i < 50u) return (i == 48u) ? uint2(324u, 0x000006fu) : uint2(961u, 0x0084318u);
            return (i == 50u) ? uint2(415u, 0x1000023u) : uint2(444u, 0x077bdefu);
        }
        if (i < 54u) return (i == 52u) ? uint2(  8u, 0x0118ce7u) : uint2( 91u, 0x0319cefu);
        return (i == 54u) ? uint2(389u, 0x1fff200u) : uint2(473u, 0x1ff6000u);
    }
    if (i < 60u)
    {
        if (i < 58u) return (i == 56u) ? uint2(149u, 0x1fe6000u) : uint2(153u, 0x10c631cu);
        return (i == 58u) ? uint2(224u, 0x0000cffu) : uint2(443u, 0x000bfffu);
    }
    if (i < 62u) return (i == 60u) ? uint2(200u, 0x0339dffu) : uint2(182u, 0x01003ffu);
    return (i == 62u) ? uint2(209u, 0x0ce739cu) : uint2(502u, 0x0007fefu);
}

uint2 GetPart2SeedMask5(uint i)
{
    return GetPart2SeedMask64_5(min(i, 31u));
}

uint TryEncodeThreeColorMask5(
    uint firstPk, uint secondPk, uint thirdPk,
    uint maskSecond25, uint maskThird25,
    out uint4 outBlk, out uint outErr)
{
    outBlk = 0u;
    outErr = 0xFFFFFFFFu;
    uint maskFirst25 = (~(maskSecond25 | maskThird25)) & 0x1FFFFFFu;
    uint found = 0u, bestSeed = 0u, bestPIso = 0u, bestWhich = 0u;
    [loop] for (uint si = 0u; si < 64u; ++si)
    {
        uint2 sm = GetPart2SeedMask64_5(si);
        uint m = sm.y;
        uint invM = m ^ 0x1FFFFFFu;
        if      (invM == maskFirst25)  { found = 1u; bestSeed = sm.x; bestPIso = 0u; bestWhich = 0u; break; }
        else if (m    == maskFirst25)  { found = 1u; bestSeed = sm.x; bestPIso = 1u; bestWhich = 0u; break; }
        else if (invM == maskSecond25) { found = 1u; bestSeed = sm.x; bestPIso = 0u; bestWhich = 1u; break; }
        else if (m    == maskSecond25) { found = 1u; bestSeed = sm.x; bestPIso = 1u; bestWhich = 1u; break; }
        else if (invM == maskThird25)  { found = 1u; bestSeed = sm.x; bestPIso = 0u; bestWhich = 2u; break; }
        else if (m    == maskThird25)  { found = 1u; bestSeed = sm.x; bestPIso = 1u; bestWhich = 2u; break; }
    }
    if (found == 0u) return 0u;

    uint pkIso = (bestWhich == 0u) ? firstPk  : ((bestWhich == 1u) ? secondPk : thirdPk);
    uint mIso  = (bestWhich == 0u) ? maskFirst25 : ((bestWhich == 1u) ? maskSecond25 : maskThird25);
    uint pkA   = (bestWhich == 0u) ? secondPk : firstPk;
    uint mA    = (bestWhich == 0u) ? maskSecond25 : maskFirst25;
    uint pkB   = (bestWhich == 2u) ? secondPk : thirdPk;
    uint mB    = (bestWhich == 2u) ? maskSecond25 : maskThird25;

    uint3 cIso = uint3(pkIso & 255u, (pkIso >> 8u) & 255u, (pkIso >> 16u) & 255u);
    uint3 cA   = uint3(pkA   & 255u, (pkA   >> 8u) & 255u, (pkA   >> 16u) & 255u);
    uint3 cB   = uint3(pkB   & 255u, (pkB   >> 8u) & 255u, (pkB   >> 16u) & 255u);

    uint3 kIso, uIso, kA, uA, kB, uB;
    kIso.r = QuantPow2Byte5((float)cIso.r, 7u, uIso.r);
    kIso.g = QuantPow2Byte5((float)cIso.g, 7u, uIso.g);
    kIso.b = QuantPow2Byte5((float)cIso.b, 7u, uIso.b);
    kA.r   = QuantPow2Byte5((float)cA.r,   7u, uA.r);
    kA.g   = QuantPow2Byte5((float)cA.g,   7u, uA.g);
    kA.b   = QuantPow2Byte5((float)cA.b,   7u, uA.b);
    kB.r   = QuantPow2Byte5((float)cB.r,   7u, uB.r);
    kB.g   = QuantPow2Byte5((float)cB.g,   7u, uB.g);
    kB.b   = QuantPow2Byte5((float)cB.b,   7u, uB.b);

    uint wMask25 = mB;
    if (uA.r + uA.g + uA.b > uB.r + uB.g + uB.b)
    {
        uint3 tk = kA; kA = kB; kB = tk;
        wMask25 = mA;
    }
    wMask25 |= mIso;
    int3 dIso = (int3)cIso - (int3)uIso;
    int3 dA   = (int3)cA   - (int3)uA;
    int3 dB   = (int3)cB   - (int3)uB;
    outErr = (uint)(dIso.x * dIso.x + dIso.y * dIso.y + dIso.z * dIso.z) * PopCount25_5(mIso)
           + (uint)(dA.x   * dA.x   + dA.y   * dA.y   + dA.z   * dA.z)   * PopCount25_5(mA)
           + (uint)(dB.x   * dB.x   + dB.y   * dB.y   + dB.z   * dB.z)   * PopCount25_5(mB);
    outBlk = Finalize2P_MultiCem6_8_E128_5(bestSeed, bestPIso, kIso, kA, kB, wMask25);
    return 1u;
}

// ---------- Zero-VGPR Analytical Covariance PCA & Zero-Reload Seed Screener ----------

void PcaAxis3_5(float3 varC, float c01, float c02, float c12, float3 spanF, float3 maskCh, out float3 ax, out float3 perpV)
{
    float3 dDiag = max(varC, 0.0) * maskCh;
    float s01 = c01 * maskCh.x * maskCh.y;
    float s02 = c02 * maskCh.x * maskCh.z;
    float s12 = c12 * maskCh.y * maskCh.z;
    float3 cR = float3(dDiag.x, s01, s02);
    float3 cG = float3(s01, dDiag.y, s12);
    float3 cB = float3(s02, s12, dDiag.z);
    float3 d = (dDiag.x >= dDiag.y && dDiag.x >= dDiag.z) ? cR : ((dDiag.y >= dDiag.z) ? cG : cB);
    float3 fallback = (dDiag.x >= dDiag.y && dDiag.x >= dDiag.z) ? float3(1.0, 0.0, 0.0)
                    : ((dDiag.y >= dDiag.z) ? float3(0.0, 1.0, 0.0) : float3(0.0, 0.0, 1.0));
    float dLen2 = dot(d, d);
    ax = (dLen2 > 1e-12) ? (d * rsqrt(dLen2)) : fallback;
    [loop] for (uint it = 0u; it < 3u; ++it)
    {
        float3 nv = float3(dot(cR, ax), dot(cG, ax), dot(cB, ax));
        float lq = dot(nv, nv);
        if (lq > 1e-12) ax = nv * rsqrt(lq);
    }
    if (dot(ax, maskCh) < 0.0) ax = -ax;
    float3 projC = float3(dot(cR, ax), dot(cG, ax), dot(cB, ax));
    float lam = max(dot(ax, projC), 1e-4);
    perpV = max(0.0, dDiag - (projC * projC) / lam);
}

void EndpointsFromAxis3_5(float3 meanC, float3 minCf, float3 maxCf, float3 ax, float3 maskCh, out float3 e0, out float3 e1)
{
    float3 blo = (ax >= 0.0) ? minCf : maxCf;
    float3 bhi = (ax >= 0.0) ? maxCf : minCf;
    e0 = clamp(meanC + ax * dot((blo - meanC) * maskCh, ax), 0.0, 255.0) * maskCh;
    e1 = clamp(meanC + ax * dot((bhi - meanC) * maskCh, ax), 0.0, 255.0) * maskCh;
    if (dot(e1 - e0, e1 - e0) < 1.0) { e0 = minCf * maskCh; e1 = maxCf * maskCh; }
}

void PcaAxis4_5(float4 varC, float3 cRGB, float3 cA, float4 spanF, float4 maskCh, out float4 ax, out float4 perpV)
{
    float4 dDiag = max(varC, 0.0) * maskCh;
    float s01 = cRGB.x * maskCh.x * maskCh.y;
    float s02 = cRGB.y * maskCh.x * maskCh.z;
    float s12 = cRGB.z * maskCh.y * maskCh.z;
    float s03 = cA.x   * maskCh.x * maskCh.w;
    float s13 = cA.y   * maskCh.y * maskCh.w;
    float s23 = cA.z   * maskCh.z * maskCh.w;
    float4 r0 = float4(dDiag.x, s01, s02, s03);
    float4 r1 = float4(s01, dDiag.y, s12, s13);
    float4 r2 = float4(s02, s12, dDiag.z, s23);
    float4 r3 = float4(s03, s13, s23, dDiag.w);
    float4 d;
    float4 fallback;
    if (dDiag.x >= dDiag.y && dDiag.x >= dDiag.z && dDiag.x >= dDiag.w)      { d = r0; fallback = float4(1.0, 0.0, 0.0, 0.0); }
    else if (dDiag.y >= dDiag.z && dDiag.y >= dDiag.w)                        { d = r1; fallback = float4(0.0, 1.0, 0.0, 0.0); }
    else if (dDiag.z >= dDiag.w)                                              { d = r2; fallback = float4(0.0, 0.0, 1.0, 0.0); }
    else                                                                      { d = r3; fallback = float4(0.0, 0.0, 0.0, 1.0); }
    float dLen2 = dot(d, d);
    ax = (dLen2 > 1e-12) ? (d * rsqrt(dLen2)) : fallback;
    [loop] for (uint it = 0u; it < 3u; ++it)
    {
        float4 nv = float4(dot(r0, ax), dot(r1, ax), dot(r2, ax), dot(r3, ax));
        float lq = dot(nv, nv);
        if (lq > 1e-12) ax = nv * rsqrt(lq);
    }
    if (dot(ax.xyz, maskCh.xyz) < 0.0 || (dot(maskCh.xyz, maskCh.xyz) < 0.5 && ax.w < 0.0)) ax = -ax;
    float4 projC = float4(dot(r0, ax), dot(r1, ax), dot(r2, ax), dot(r3, ax));
    float lam = max(dot(ax, projC), 1e-4);
    perpV = max(0.0, dDiag - (projC * projC) / lam);
}

void EndpointsFromAxis4_5(float4 meanC, float4 minCf, float4 maxCf, float4 ax, float4 maskCh, out float4 e0, out float4 e1)
{
    float4 blo = (ax >= 0.0) ? minCf : maxCf;
    float4 bhi = (ax >= 0.0) ? maxCf : minCf;
    e0 = clamp(meanC + ax * dot((blo - meanC) * maskCh, ax), 0.0, 255.0) * maskCh;
    e1 = clamp(meanC + ax * dot((bhi - meanC) * maskCh, ax), 0.0, 255.0) * maskCh;
    if (dot(e1 - e0, e1 - e0) < 1.0) { e0 = minCf * maskCh; e1 = maxCf * maskCh; }
}

void ScreenSeeds64_Bits5(
    uint sR, uint sG, uint sB, uint sA, uint sL,
    uint4 spanU, uint hasAlpha, uint count,
    out uint idx0, out uint idx1, out uint minDist)
{
    uint actR = (spanU.r >= 8u) ? 1u : 0u;
    uint actG = (spanU.g >= 8u) ? 1u : 0u;
    uint actB = (spanU.b >= 8u) ? 1u : 0u;
    uint actA = (hasAlpha != 0u && spanU.a >= 8u) ? 1u : 0u;

    idx0 = 0u; idx1 = 1u;
    uint d0 = 99u, d1 = 99u;
    [loop] for (uint si = 0u; si < count; ++si)
    {
        uint m25 = GetPart2SeedMask64_5(si).y;
        uint dfL = PopCount25_5(m25 ^ sL);
        uint dist = min(dfL, 25u - dfL);
        if (actR != 0u) { uint df = PopCount25_5(m25 ^ sR); dist = min(dist, min(df, 25u - df)); }
        if (actG != 0u) { uint df = PopCount25_5(m25 ^ sG); dist = min(dist, min(df, 25u - df)); }
        if (actB != 0u) { uint df = PopCount25_5(m25 ^ sB); dist = min(dist, min(df, 25u - df)); }
        if (actA != 0u) { uint df = PopCount25_5(m25 ^ sA); dist = min(dist, min(df, 25u - df)); }
        if (dist < d0)      { d1 = d0; idx1 = idx0; d0 = dist; idx0 = si; }
        else if (dist < d1) { d1 = dist; idx1 = si; }
    }
    minDist = d0;
}

// Pure constant-shift 5x3 / 3x5 bit-packers (zero WriteBits4_5, zero dynamic uint4 indexing — 100% VK == GLES3)
uint4 PackGrid15_3b_3x5_5(uint p0, uint p1, uint p2, uint p3, uint p4)
{
    return uint4(p0 | (p1 << 9u) | (p2 << 18u) | ((p3 & 31u) << 27u), (p3 >> 5u) | (p4 << 4u), 0u, 0u);
}

uint4 PackGrid15_4b_3x5_5(uint p0, uint p1, uint p2, uint p3, uint p4)
{
    return uint4(p0 | (p1 << 12u) | ((p2 & 255u) << 24u), (p2 >> 8u) | (p3 << 4u) | (p4 << 16u), 0u, 0u);
}

uint4 PackGrid15_3b_5x3_5(uint row0, uint row1, uint row2)
{
    return uint4(row0 | (row1 << 15u) | ((row2 & 3u) << 30u), row2 >> 2u, 0u, 0u);
}

uint4 PackGrid15_4b_5x3_5(uint row0, uint row1, uint row2)
{
    return uint4(row0 | ((row1 & 0xFFFu) << 20u), (row1 >> 12u) | (row2 << 8u), 0u, 0u);
}

uint PickScalar5_5(uint u0, uint u1, uint u2, uint u3, uint u4, uint idx)
{
    return (idx == 0u) ? u0 : ((idx == 1u) ? u1 : ((idx == 2u) ? u2 : ((idx == 3u) ? u3 : u4)));
}

#endif // ASTC_GPU_FIVE_TILE_HLSL

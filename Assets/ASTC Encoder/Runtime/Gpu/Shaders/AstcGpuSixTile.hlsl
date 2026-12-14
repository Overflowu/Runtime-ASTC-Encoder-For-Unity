#ifndef ASTC_GPU_SIX_TILE_HLSL
#define ASTC_GPU_SIX_TILE_HLSL

#define BLOCK_X 6
#define BLOCK_Y 6
#define ASTC_FAST_ONLY
#define ASTC_DIRECT_ENDPOINT_RANK
#include "AstcGpuBise.hlsl"

// Zero-LDS L1-cached 6x6 LDR helpers + GLES3-safe bit packing (dcl_temps <= 34, idx = 0).

Texture2D<float4> _AstcSourceTex;
SamplerState sampler_LinearClamp;
RWTexture2D<uint4> _AstcDestTex;
RWTexture2D<uint> _AstcErrorTex;
RWTexture2D<uint4> _AstcBlockMeta;
RWByteAddressBuffer _AstcQueueA;
RWByteAddressBuffer _AstcQueueB;
RWByteAddressBuffer _AstcQueueC;
ByteAddressBuffer _AstcQueueRead;

#define ENQUEUE_SIX_TILE(Q, TILE) \
    { \
        uint _qSlot; \
        Q.InterlockedAdd(12u, 1u, _qSlot); \
        Q.Store(16u + _qSlot * 4u, (TILE).x | ((TILE).y << 16u)); \
        if ((_qSlot & 63u) == 0u) { uint _qIgn; Q.InterlockedMax(0u, (_qSlot >> 6u) + 1u, _qIgn); } \
    }
uint _AstcSrcWidth, _AstcSrcHeight, _AstcMipLevel;
uint _AstcBlockCountX, _AstcBlockCountY, _AstcMode, _AstcIsSRGB, _AstcUseAlphaWeight, _AstcQuality, _AstcPassParam;

#if defined(ASTC6_SRGB)
float3 ToSrgb01Tile6(float3 input)
{
    float3 nl = 1.055 * pow(max(input, 1e-8), 5.0 / 12.0) - 0.055;
    return saturate((input <= 0.0031308) ? (input * 12.92) : nl);
}

float3 ToSrgbBytesTile6(float3 input)
{
    float3 nl = 1.055 * pow(max(input, 1e-8), 5.0 / 12.0) - 0.055;
    float3 s = (input <= 0.0031308) ? (input * 12.92) : nl;
    return floor(saturate(s) * 255.0 + 0.5);
}

float3 ToSrgbFast255Tile6(float3 input)
{
    return max(269.025 * pow(max(input, 1e-8), 5.0 / 12.0) - 14.025, 0.0);
}
#endif

uint3 LoadPxRgb(uint2 origin, uint2 last, uint x, uint y)
{
    float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), _AstcMipLevel)).rgb);
#if defined(ASTC6_SRGB)
    return (uint3)ToSrgbBytesTile6(raw);
#else
    return (uint3)floor(raw * 255.0 + 0.5);
#endif
}

uint4 LoadPxRgba(uint2 origin, uint2 last, uint x, uint y)
{
    float4 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), _AstcMipLevel)));
#if defined(ASTC6_SRGB)
    uint3 rgb = (uint3)ToSrgbBytesTile6(raw.rgb);
#else
    uint3 rgb = (uint3)floor(raw.rgb * 255.0 + 0.5);
#endif
    uint a = (uint)floor(raw.a * 255.0 + 0.5);
    return uint4(rgb, a);
}

uint2 LoadPxNorm(uint2 origin, uint2 last, uint x, uint y)
{
    float2 raw = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), _AstcMipLevel)).rg);
    uint2 rg = (uint2)floor(raw * 255.0 + 0.5);
    return uint2(rg.y, rg.x); // .x = L (G), .y = A (R)
}

uint ScoreTileRgb(uint3 src, uint3 rec)
{
    int3 d = (int3)src - (int3)rec;
    return (uint)(d.x * d.x + d.y * d.y + d.z * d.z);
}

uint ScoreTileRgba(uint4 src, uint4 rec, bool hasAlpha)
{
    int4 d = (int4)src - (int4)rec;
    uint4 sq = (uint4)(d * d);
    if (!hasAlpha) return sq.r + sq.g + sq.b;
    return (_AstcUseAlphaWeight != 0u) ? (sq.r + sq.g + sq.b + sq.a) : ((sq.r + sq.g + sq.b) * 2u + sq.a);
}

uint ScoreTileNorm(uint2 src, uint2 rec)
{
    int2 d = (int2)src - (int2)rec;
    return (uint)(d.x * d.x + d.y * d.y);
}

float PickF3(float3 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : v.z); }
float PickF4(float4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
uint PickU4(uint4 v, uint i) { return (i == 0u) ? v.x : ((i == 1u) ? v.y : ((i == 2u) ? v.z : v.w)); }
void SetF4(inout float4 v, uint i, float val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else if (i == 2u) v.z = val; else v.w = val; }
void SetU4(inout uint4 v, uint i, uint val) { if (i == 0u) v.x = val; else if (i == 1u) v.y = val; else if (i == 2u) v.z = val; else v.w = val; }

struct LsStatsRgb { float sp2; float3 sp; float3 swp; float sw; float sw2; };
struct LsStatsRgba { float4 sp2; float4 sp; float4 swp; float sw; float sw2; };

uint EvalLsSseRgb(LsStatsRgb st, float nTot, float3 e0, uint3 u0, uint3 u1)
{
    float3 da = (float3)u0 - e0;
    float3 dd = (float3)u1 - (float3)u0;
    float sseF = st.sp2 - 2.0 * (dot(da, st.sp) + dot(dd, st.swp))
               + nTot * dot(da, da) + 2.0 * dot(da, dd) * st.sw + dot(dd, dd) * st.sw2;
    return (uint)max(0.0, floor(sseF + 0.5));
}

uint EvalLsSseRgba(LsStatsRgba st, float nTot, float4 e0, uint4 u0, uint4 u1)
{
    float4 da = (float4)u0 - e0;
    float4 dd = (float4)u1 - (float4)u0;
    float4 cw = (_AstcUseAlphaWeight != 0u) ? float4(1, 1, 1, 1) : float4(2, 2, 2, 1);
    float4 ch = st.sp2 - 2.0 * (da * st.sp + dd * st.swp)
              + nTot * da * da + 2.0 * da * dd * st.sw + dd * dd * st.sw2;
    return (uint)max(0.0, floor(dot(cw, ch) + 0.5));
}

uint EvalLsSseDpRgb(
    float3 sp2, float3 sp, float3 swp0, float sw0, float sw20,
    float swp1C, float sw1, float sw21, float nTot,
    float3 e0, float3 mask0, uint ccs, uint3 u0, uint3 u1)
{
    float3 da = (float3)u0 - e0;
    float3 dd = (float3)u1 - (float3)u0;
    float3 ch0 = (sp2 - 2.0 * (da * sp + dd * swp0) + nTot * da * da + 2.0 * da * dd * sw0 + dd * dd * sw20) * mask0;
    float daC = PickF3(da, ccs), ddC = PickF3(dd, ccs);
    float ch1 = PickF3(sp2, ccs) - 2.0 * (daC * PickF3(sp, ccs) + ddC * swp1C)
              + nTot * daC * daC + 2.0 * daC * ddC * sw1 + ddC * ddC * sw21;
    return (uint)max(0.0, floor(ch0.x + ch0.y + ch0.z + ch1 + 0.5));
}

uint EvalLsSseDpRgba(
    float4 sp2, float4 sp, float4 swp0, float sw0, float sw20,
    float swp1C, float sw1, float sw21, float nTot,
    float4 e0, float4 mask0, uint ccs, uint4 u0, uint4 u1)
{
    float4 da = (float4)u0 - e0;
    float4 dd = (float4)u1 - (float4)u0;
    float4 cw = (_AstcUseAlphaWeight != 0u) ? float4(1, 1, 1, 1) : float4(2, 2, 2, 1);
    float4 ch0 = (sp2 - 2.0 * (da * sp + dd * swp0) + nTot * da * da + 2.0 * da * dd * sw0 + dd * dd * sw20) * mask0;
    float daC = PickF4(da, ccs), ddC = PickF4(dd, ccs);
    float ch1 = PickF4(sp2, ccs) - 2.0 * (daC * PickF4(sp, ccs) + ddC * swp1C)
              + nTot * daC * daC + 2.0 * daC * ddC * sw1 + ddC * ddC * sw21;
    return (uint)max(0.0, floor(dot(cw, ch0) + PickF4(cw, ccs) * ch1 + 0.5));
}

uint PackU4Bytes(uint4 v) { return (v.r & 255u) | ((v.g & 255u) << 8u) | ((v.b & 255u) << 16u) | ((v.a & 255u) << 24u); }
uint4 UnpackU4Bytes(uint p) { return uint4(p & 255u, (p >> 8u) & 255u, (p >> 16u) & 255u, p >> 24u); }
uint3 UnpackU3Bytes(uint p) { return uint3(p & 255u, (p >> 8u) & 255u, (p >> 16u) & 255u); }
uint2 UnpackU2Bytes(uint p) { return uint2(p & 255u, (p >> 8u) & 255u); }

uint4 PackBlockMeta6(
    float4 e0, float4 e1, float4 meanAll, uint minCcs, uint maxCcs, uint minA, uint maxA,
    bool hasAlpha, bool is65, uint bestCcs, bool dpLikely, bool ambigOrient, bool initCem6,
    bool isP2Sharp = false)
{
    uint flags = (hasAlpha ? 1u : 0u) | (is65 ? 2u : 0u) | ((bestCcs & 3u) << 2u)
               | (dpLikely ? 16u : 0u) | (ambigOrient ? 32u : 0u) | (initCem6 ? 64u : 0u)
               | (isP2Sharp ? 128u : 0u);
    uint mx = PackU4Bytes((uint4)clamp(floor(e0 + 0.5), 0.0, 255.0));
    uint my = PackU4Bytes((uint4)clamp(floor(e1 + 0.5), 0.0, 255.0));
    uint mz = (minCcs & 255u) | ((maxCcs & 255u) << 8u) | ((minA & 255u) << 16u) | ((maxA & 255u) << 24u);
    uint3 mu = (uint3)clamp(floor(meanAll.rgb + 0.5), 0.0, 255.0);
    uint mw = mu.r | (mu.g << 8u) | (mu.b << 16u) | ((flags & 255u) << 24u);
    return uint4(mx, my, mz, mw);
}

void UnpackBlockMeta6(
    uint4 meta, out float4 e0, out float4 e1, out float4 meanAll,
    out uint minCcs, out uint maxCcs, out uint minA, out uint maxA,
    out uint bestCcs, out uint metaFlags)
{
    e0 = (float4)UnpackU4Bytes(meta.x);
    e1 = (float4)UnpackU4Bytes(meta.y);
    minCcs = meta.z & 255u;
    maxCcs = (meta.z >> 8u) & 255u;
    minA = (meta.z >> 16u) & 255u;
    maxA = meta.z >> 24u;
    metaFlags = meta.w >> 24u;
    bestCcs = (metaFlags >> 2u) & 3u;
    bool hasAlpha = ((metaFlags & 1u) != 0u);
    meanAll = float4(
        (float)(meta.w & 255u),
        (float)((meta.w >> 8u) & 255u),
        (float)((meta.w >> 16u) & 255u),
        hasAlpha ? 0.5 * (float)(minA + maxA) : 255.0);
}

uint4 PackNormMeta6(float2 e0, float2 e1, float2 meanAll, uint2 minLA, uint2 maxLA, bool isVert)
{
    uint2 ue0 = (uint2)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint2 ue1 = (uint2)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint2 um = (uint2)clamp(floor(meanAll + 0.5), 0.0, 255.0);
    return uint4(
        ue0.x | (ue0.y << 8u) | ((minLA.x & 255u) << 16u) | ((maxLA.x & 255u) << 24u),
        ue1.x | (ue1.y << 8u) | ((minLA.y & 255u) << 16u) | ((maxLA.y & 255u) << 24u),
        um.x | (um.y << 8u) | ((isVert ? 1u : 0u) << 16u),
        0u);
}

void UnpackNormMeta6(
    uint4 meta, out float2 e0, out float2 e1, out float2 meanAll,
    out uint2 minLA, out uint2 maxLA, out bool isVert)
{
    e0 = float2((float)(meta.x & 255u), (float)((meta.x >> 8u) & 255u));
    e1 = float2((float)(meta.y & 255u), (float)((meta.y >> 8u) & 255u));
    minLA = uint2((meta.x >> 16u) & 255u, (meta.y >> 16u) & 255u);
    maxLA = uint2(meta.x >> 24u, meta.y >> 24u);
    meanAll = float2((float)(meta.z & 255u), (float)((meta.z >> 8u) & 255u));
    isVert = (((meta.z >> 16u) & 1u) != 0u);
}

// Separable 1D pseudoinverse tables (3x6, 4x6 and 5x6).
static const float2 kFastP2_6[6] = {
    float2( 0.51075269, -0.17741935),
    float2( 0.38172043, -0.04838710),
    float2( 0.25268817,  0.08064516),
    float2( 0.08064516,  0.25268817),
    float2(-0.04838710,  0.38172043),
    float2(-0.17741935,  0.51075269)
};
static const float3 kFastP3_6[6] = {
    float3( 0.75422824, -0.19488189,  0.05285838),
    float3( 0.39831194,  0.14763780, -0.04004422),
    float3(-0.01692374,  0.54724409, -0.14843059),
    float3(-0.14843059,  0.54724409, -0.01692374),
    float3(-0.04004422,  0.14763780,  0.39831194),
    float3( 0.05285838, -0.19488189,  0.75422824)
};
static const float4 kFastP4_6[6] = {
    float4( 0.92123492, -0.21667660,  0.06361537, -0.01307165),
    float4( 0.21004022,  0.57780426, -0.16964100,  0.03485774),
    float4(-0.16412185,  0.79872635, -0.05382839,  0.01106063),
    float4( 0.01106063, -0.05382839,  0.79872635, -0.16412185),
    float4( 0.03485774, -0.16964100,  0.57780426,  0.21004022),
    float4(-0.01307165,  0.06361537, -0.21667660,  0.92123492)
};

static const float4 kFastP5_6Lo[6] = {
    float4( 0.99693205, -0.20992291,  0.06923077, -0.02084632),
    float4( 0.01636240,  1.11958884, -0.36923077,  0.11118039),
    float4(-0.03545186,  0.24089084,  0.80000000, -0.24089084),
    float4( 0.03545186, -0.24089084,  0.80000000,  0.24089084),
    float4(-0.01636240,  0.11118039, -0.36923077,  1.11958884),
    float4( 0.00306795, -0.02084632,  0.06923077, -0.20992291)
};

static const float kFastP5_6Hi[6] = {
     0.00306795, -0.01636240,  0.03545186, -0.03545186,  0.01636240,  0.99693205
};

uint FastQuantRank(float w01, uint wq)
{
    float w = saturate(w01) * 64.0;
    uint res = 0u;
    if      (wq == ASTC_QUANT_2) res = (w >= 32.0) ? 1u : 0u;
    else if (wq == ASTC_QUANT_3) res = (w < 16.0) ? 0u : ((w < 48.0) ? 1u : 2u);
    else if (wq == ASTC_QUANT_4) res = uint(w >= 10.5) + uint(w >= 32.0) + uint(w >= 53.5);
    else if (wq == ASTC_QUANT_5) res = min((uint)(w * (1.0 / 16.0) + 0.5), 4u);
    else if (wq == ASTC_QUANT_6) res = uint(w >= 6.0) + uint(w >= 18.5) + uint(w >= 32.0) + uint(w >= 45.5) + uint(w >= 58.0);
    else if (wq == ASTC_QUANT_8)  res = (w < 32.0) ? min((uint)(w * (1.0 / 9.0) + 0.5), 3u) : min((uint)((w - 1.0) * (1.0 / 9.0) + 0.5), 7u);
    else if (wq == ASTC_QUANT_10) res = (w < 32.0) ? min((uint)(w * (1.0 / 7.0) + 0.5), 4u) : min((uint)((w - 1.0) * (1.0 / 7.0) + 0.5), 9u);
    else if (wq == ASTC_QUANT_16) res = min((uint)(w * (15.0 / 64.0) + 0.5), 15u);
    else                          res = (w < 32.0) ? min((uint)((w + 1.0) * 0.5), 15u) : min((uint)(w * 0.5), 31u);
    return res;
}

uint FastUnquant(uint rk, uint wq)
{
    uint res = 0u;
    if      (wq == ASTC_QUANT_2)  res = rk * 64u;
    else if (wq == ASTC_QUANT_3)  res = rk * 32u;
    else if (wq == ASTC_QUANT_4)  res = 21u * rk + (rk >> 1u);
    else if (wq == ASTC_QUANT_5)  res = rk * 16u;
    else if (wq == ASTC_QUANT_6)  res = ((rk < 4u ? 0x27190c00u : 0x00004034u) >> ((rk & 3u) * 8u)) & 127u;
    else if (wq == ASTC_QUANT_8)  res = 9u * rk + (rk >> 2u);
    else if (wq == ASTC_QUANT_10) res = (rk <= 4u) ? (rk * 7u) : ((rk == 9u) ? 64u : (rk * 7u + 1u));
    else if (wq == ASTC_QUANT_16) { res = (rk << 2u) | (rk >> 2u); if (rk >= 8u) res += 1u; }
    else                          { res = (rk << 1u) | (rk >> 4u); if (rk >= 16u) res += 1u; }
    return res;
}

void FastCoord6(uint s, uint gridN, out uint j0, out uint j1, out uint f)
{
    if (gridN == 6u) { j0 = s; j1 = s; f = 0u; }
    else if (gridN == 5u)
    {
        uint ds = (s == 0u) ? 0u : ((s == 5u) ? 64u : (s * 13u));
        j0 = ds >> 4u; j1 = min(j0 + 1u, 4u); f = ds & 15u;
    }
    else if (gridN == 4u)
    {
        j0 = (s <= 1u) ? 0u : ((s <= 3u) ? 1u : ((s == 4u) ? 2u : 3u));
        j1 = min(j0 + 1u, 3u);
        f = (s == 1u) ? 10u : ((s == 2u) ? 3u : ((s == 3u) ? 13u : ((s == 4u) ? 6u : 0u)));
    }
    else if (gridN == 3u)
    {
        j0 = (s <= 2u) ? 0u : ((s <= 4u) ? 1u : 2u);
        j1 = min(j0 + 1u, 2u);
        f = (s == 1u) ? 6u : ((s == 2u) ? 13u : ((s == 3u) ? 3u : ((s == 4u) ? 10u : 0u)));
    }
    else
    {
        j0 = (s == 5u) ? 1u : 0u;
        j1 = 1u;
        f = (s == 1u) ? 3u : ((s == 2u) ? 6u : ((s == 3u) ? 10u : ((s == 4u) ? 13u : 0u)));
    }
}

// Branchless GLES3-safe bit-packing (boolean predicates only, safe carryShift).
void StoreBits3(inout uint3 dst, uint bitPos, uint numBits, uint val)
{
    uint w = bitPos >> 5u;
    uint off = bitPos & 31u;
    uint lo = val << off;
    uint carryShift = (32u - off) & 31u;
    uint hi = (off > 0u && (off + numBits > 32u)) ? (val >> carryShift) : 0u;
    dst.x |= (w == 0u) ? lo : 0u;
    dst.y |= ((w == 1u) ? lo : 0u) | ((w == 0u) ? hi : 0u);
    dst.z |= ((w == 2u) ? lo : 0u) | ((w == 1u) ? hi : 0u);
}

uint ReadBits3(uint3 src, uint bitPos, uint numBits)
{
    uint mask = (1u << numBits) - 1u;
    uint w = bitPos >> 5u;
    uint off = bitPos & 31u;
    uint lo = (w == 0u) ? src.x : ((w == 1u) ? src.y : src.z);
    uint v = lo >> off;
    uint carryShift = (32u - off) & 31u;
    if (off > 0u && (off + numBits > 32u))
    {
        uint hi = (w == 0u) ? src.y : src.z;
        v |= hi << carryShift;
    }
    return v & mask;
}

void StoreBits4(inout uint4 dst, uint bitPos, uint numBits, uint val)
{
    uint w = bitPos >> 5u;
    uint off = bitPos & 31u;
    uint lo = val << off;
    uint carryShift = (32u - off) & 31u;
    uint hi = (off > 0u && (off + numBits > 32u)) ? (val >> carryShift) : 0u;
    dst.x |= (w == 0u) ? lo : 0u;
    dst.y |= ((w == 1u) ? lo : 0u) | ((w == 0u) ? hi : 0u);
    dst.z |= ((w == 2u) ? lo : 0u) | ((w == 1u) ? hi : 0u);
    dst.w |= ((w == 3u) ? lo : 0u) | ((w == 2u) ? hi : 0u);
}

uint ReadBits4(uint4 src, uint bitPos, uint numBits)
{
    uint mask = (1u << numBits) - 1u;
    uint w = bitPos >> 5u;
    uint off = bitPos & 31u;
    uint lo = (w == 0u) ? src.x : ((w == 1u) ? src.y : ((w == 2u) ? src.z : src.w));
    uint v = lo >> off;
    uint carryShift = (32u - off) & 31u;
    if (off > 0u && (off + numBits > 32u))
    {
        uint hi = (w == 0u) ? src.y : ((w == 1u) ? src.z : src.w);
        v |= hi << carryShift;
    }
    return v & mask;
}

void StoreBit36(inout uint2 pr, uint idx, uint bit)
{
    uint b = bit & 1u;
    if (idx < 32u) pr.x |= (b << idx);
    else           pr.y |= (b << (idx - 32u));
}

uint ReadBit36(uint2 pr, uint idx)
{
    return (idx < 32u) ? ((pr.x >> idx) & 1u) : ((pr.y >> (idx - 32u)) & 1u);
}

uint3 InvertBits3(uint3 src, uint totalBits)
{
    uint4 m = uint4(0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0u);
    if (totalBits < 32u) m.x = (1u << totalBits) - 1u;
    if (totalBits <= 32u) m.y = 0u;
    else if (totalBits < 64u) m.y = (1u << (totalBits - 32u)) - 1u;
    if (totalBits <= 64u) m.z = 0u;
    else if (totalBits < 96u) m.z = (1u << (totalBits - 64u)) - 1u;
    return src ^ m.xyz;
}

// ---------- Single-purpose BISE endpoint and weight packers ----------

uint PickEpByte6(uint4 ep0, uint2 ep1, uint idx)
{
    uint word = (idx < 16u) ? PickU4(ep0, idx >> 2u) : (((idx - 16u) < 4u) ? ep1.x : ep1.y);
    return (word >> ((idx & 3u) * 8u)) & 255u;
}

void SetEpByte6(inout uint4 ep0, inout uint2 ep1, uint idx, uint val)
{
    uint sh = (idx & 3u) * 8u;
    uint mask = ~(255u << sh);
    uint pv = (val & 255u) << sh;
    if (idx < 16u)
    {
        uint lane = idx >> 2u;
        SetU4(ep0, lane, (PickU4(ep0, lane) & mask) | pv);
    }
    else if (idx < 20u) ep1.x = (ep1.x & mask) | pv;
    else                ep1.y = (ep1.y & mask) | pv;
}

uint PackEp4Bytes6(uint b0, uint b1, uint b2, uint b3)
{
    return (b0 & 255u) + (b1 & 255u) * 256u + (b2 & 255u) * 65536u + (b3 & 255u) * 16777216u;
}

uint PackEp2Bytes6(uint b0, uint b1)
{
    return (b0 & 255u) + (b1 & 255u) * 256u;
}

void WriteEpWord6(inout uint4 ep0, inout uint2 ep1, uint wordIdx, uint val)
{
    if      (wordIdx == 0u) ep0.x = val;
    else if (wordIdx == 1u) ep0.y = val;
    else if (wordIdx == 2u) ep0.z = val;
    else if (wordIdx == 3u) ep0.w = val;
    else if (wordIdx == 4u) ep1.x = val;
    else                    ep1.y = val;
}

void WriteEp6Bytes6(inout uint4 ep0, inout uint2 ep1, uint symOff, uint c0, uint c1, uint c2, uint c3, uint c4, uint c5)
{
    if (symOff == 0u)
    {
        ep0.x = PackEp4Bytes6(c0, c1, c2, c3);
        ep0.y = PackEp2Bytes6(c4, c5);
    }
    else if (symOff == 6u)
    {
        ep0.y = (ep0.y & 0xFFFFu) + PackEp2Bytes6(c0, c1) * 65536u;
        ep0.z = PackEp4Bytes6(c2, c3, c4, c5);
    }
    else if (symOff == 12u)
    {
        ep0.w = PackEp4Bytes6(c0, c1, c2, c3);
        ep1.x = PackEp2Bytes6(c4, c5);
    }
    else
    {
        SetEpByte6(ep0, ep1, symOff + 0u, c0); SetEpByte6(ep0, ep1, symOff + 1u, c1);
        SetEpByte6(ep0, ep1, symOff + 2u, c2); SetEpByte6(ep0, ep1, symOff + 3u, c3);
        SetEpByte6(ep0, ep1, symOff + 4u, c4); SetEpByte6(ep0, ep1, symOff + 5u, c5);
    }
}

void PackEpPow2_6(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (b == 8u) ? 255u : ((1u << b) - 1u);
    [loop] for (uint i = 0u; i < epCnt; ++i)
    {
        AstcWriteBits128(hdr, bitPos, b, PickEpByte6(ep0, ep1, i) & lowMask);
        bitPos += b;
    }
}

void PackEpTrit_6(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 5u)
    {
        uint s0 = PickEpByte6(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte6(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte6(ep0, ep1, i + 2u) : 0u;
        uint s3 = (i + 3u < epCnt) ? PickEpByte6(ep0, ep1, i + 3u) : 0u;
        uint s4 = (i + 4u < epCnt) ? PickEpByte6(ep0, ep1, i + 4u) : 0u;
        uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, s4 >> b);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : ((j == 2u) ? s2 : ((j == 3u) ? s3 : s4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            AstcWriteBits128(hdr, bitPos, b, sj & lowMask); bitPos += b;
            AstcWriteBits128(hdr, bitPos, tBits, (T >> tOff) & tMask); bitPos += tBits;
            tOff += tBits;
        }
    }
}

void PackEpTrit4_6(inout uint4 hdr, uint startBit, uint b, uint4 ep0)
{
    uint lowMask = (1u << b) - 1u;
    uint s0 = ep0.x & 255u;
    uint s1 = (ep0.x >> 8u) & 255u;
    uint s2 = (ep0.x >> 16u) & 255u;
    uint s3 = ep0.x >> 24u;
    uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, 0u);
    uint bitPos = startBit;
    AstcWriteBits128(hdr, bitPos, b, s0 & lowMask); bitPos += b;
    AstcWriteBits128(hdr, bitPos, 2u, T & 3u);      bitPos += 2u;
    AstcWriteBits128(hdr, bitPos, b, s1 & lowMask); bitPos += b;
    AstcWriteBits128(hdr, bitPos, 2u, (T >> 2u) & 3u); bitPos += 2u;
    AstcWriteBits128(hdr, bitPos, b, s2 & lowMask); bitPos += b;
    AstcWriteBits128(hdr, bitPos, 1u, (T >> 4u) & 1u); bitPos += 1u;
    AstcWriteBits128(hdr, bitPos, b, s3 & lowMask); bitPos += b;
    AstcWriteBits128(hdr, bitPos, 2u, (T >> 5u) & 3u);
}

void PackEpQuint_6(inout uint4 hdr, uint startBit, uint b, uint epCnt, uint4 ep0, uint2 ep1)
{
    uint bitPos = startBit;
    uint lowMask = (1u << b) - 1u;
    [loop] for (uint i = 0u; i < epCnt; i += 3u)
    {
        uint s0 = PickEpByte6(ep0, ep1, i);
        uint s1 = (i + 1u < epCnt) ? PickEpByte6(ep0, ep1, i + 1u) : 0u;
        uint s2 = (i + 2u < epCnt) ? PickEpByte6(ep0, ep1, i + 2u) : 0u;
        uint Q = AstcPack3Quints(s0 >> b, s1 >> b, s2 >> b);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= epCnt) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : s2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            AstcWriteBits128(hdr, bitPos, b, sj & lowMask); bitPos += b;
            AstcWriteBits128(hdr, bitPos, qBits, (Q >> qOff) & qMask); bitPos += qBits;
            qOff += qBits;
        }
    }
}

void PackEpQuint6_Direct(inout uint4 hdr, uint startBit, uint b, uint4 c03, uint2 c45)
{
    uint lowMask = (1u << b) - 1u;
    uint bitPos = startBit;
    uint Q0 = AstcPack3Quints(c03.x >> b, c03.y >> b, c03.z >> b);
    AstcWriteBits128(hdr, bitPos, b, c03.x & lowMask);  bitPos += b;
    AstcWriteBits128(hdr, bitPos, 3u, Q0 & 7u);         bitPos += 3u;
    AstcWriteBits128(hdr, bitPos, b, c03.y & lowMask);  bitPos += b;
    AstcWriteBits128(hdr, bitPos, 2u, (Q0 >> 3u) & 3u); bitPos += 2u;
    AstcWriteBits128(hdr, bitPos, b, c03.z & lowMask);  bitPos += b;
    AstcWriteBits128(hdr, bitPos, 2u, (Q0 >> 5u) & 3u); bitPos += 2u;
    uint Q1 = AstcPack3Quints(c03.w >> b, c45.x >> b, c45.y >> b);
    AstcWriteBits128(hdr, bitPos, b, c03.w & lowMask);  bitPos += b;
    AstcWriteBits128(hdr, bitPos, 3u, Q1 & 7u);         bitPos += 3u;
    AstcWriteBits128(hdr, bitPos, b, c45.x & lowMask);  bitPos += b;
    AstcWriteBits128(hdr, bitPos, 2u, (Q1 >> 3u) & 3u); bitPos += 2u;
    AstcWriteBits128(hdr, bitPos, b, c45.y & lowMask);  bitPos += b;
    AstcWriteBits128(hdr, bitPos, 2u, (Q1 >> 5u) & 3u);
}

uint4 PackW_Pow2_6(uint3 pr, uint totalBits, uint flip)
{
    return uint4((flip != 0u) ? InvertBits3(pr, totalBits) : pr, 0u);
}

uint4 PackW_Bit36_6(uint2 pr, uint flip)
{
    uint2 p = (flip != 0u) ? uint2(pr.x ^ 0xFFFFFFFFu, pr.y ^ 0xFu) : pr;
    return uint4(p.x, p.y & 0xFu, 0u, 0u);
}

uint4 PackW_Trits_6(uint3 pr, uint bpr, uint total, bool isQ6, uint flip)
{
    uint4 ws = 0u;
    uint b = isQ6 ? 1u : 0u;
    uint maxRk = isQ6 ? 5u : 2u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = ReadBits3(pr, i * bpr, bpr);
        uint s1 = (i + 1u < total) ? ReadBits3(pr, (i + 1u) * bpr, bpr) : 0u;
        uint s2 = (i + 2u < total) ? ReadBits3(pr, (i + 2u) * bpr, bpr) : 0u;
        uint s3 = (i + 3u < total) ? ReadBits3(pr, (i + 3u) * bpr, bpr) : 0u;
        uint s4 = (i + 4u < total) ? ReadBits3(pr, (i + 4u) * bpr, bpr) : 0u;
        if (flip != 0u)
        {
            s0 = maxRk - s0;
            if (i + 1u < total) s1 = maxRk - s1;
            if (i + 2u < total) s2 = maxRk - s2;
            if (i + 3u < total) s3 = maxRk - s3;
            if (i + 4u < total) s4 = maxRk - s4;
        }
        if (isQ6)
        {
            s0 = (s0 < 3u) ? (s0 * 2u) : (11u - s0 * 2u);
            s1 = (i + 1u < total) ? ((s1 < 3u) ? (s1 * 2u) : (11u - s1 * 2u)) : 0u;
            s2 = (i + 2u < total) ? ((s2 < 3u) ? (s2 * 2u) : (11u - s2 * 2u)) : 0u;
            s3 = (i + 3u < total) ? ((s3 < 3u) ? (s3 * 2u) : (11u - s3 * 2u)) : 0u;
            s4 = (i + 4u < total) ? ((s4 < 3u) ? (s4 * 2u) : (11u - s4 * 2u)) : 0u;
        }
        uint T = AstcPack5Trits(s0 >> b, s1 >> b, s2 >> b, s3 >> b, s4 >> b);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= total) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : ((j == 2u) ? s2 : ((j == 3u) ? s3 : s4)));
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            if (isQ6) { AstcWriteBits128(ws, bitPos, 1u, sj & 1u); bitPos += 1u; }
            AstcWriteBits128(ws, bitPos, tBits, (T >> tOff) & tMask);
            bitPos += tBits; tOff += tBits;
        }
    }
    return ws;
}

uint4 PackW_Quints_6(uint3 pr, uint bpr, uint total, bool isQ10, uint flip)
{
    uint4 ws = 0u;
    uint b = isQ10 ? 1u : 0u;
    uint maxRk = isQ10 ? 9u : 4u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint s0 = ReadBits3(pr, i * bpr, bpr);
        uint s1 = (i + 1u < total) ? ReadBits3(pr, (i + 1u) * bpr, bpr) : 0u;
        uint s2 = (i + 2u < total) ? ReadBits3(pr, (i + 2u) * bpr, bpr) : 0u;
        if (flip != 0u)
        {
            s0 = maxRk - s0;
            if (i + 1u < total) s1 = maxRk - s1;
            if (i + 2u < total) s2 = maxRk - s2;
        }
        if (isQ10)
        {
            s0 = (s0 < 5u) ? (s0 * 2u) : (19u - s0 * 2u);
            s1 = (i + 1u < total) ? ((s1 < 5u) ? (s1 * 2u) : (19u - s1 * 2u)) : 0u;
            s2 = (i + 2u < total) ? ((s2 < 5u) ? (s2 * 2u) : (19u - s2 * 2u)) : 0u;
        }
        uint Q = AstcPack3Quints(s0 >> b, s1 >> b, s2 >> b);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= total) break;
            uint sj = (j == 0u) ? s0 : ((j == 1u) ? s1 : s2);
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            if (isQ10) { AstcWriteBits128(ws, bitPos, 1u, sj & 1u); bitPos += 1u; }
            AstcWriteBits128(ws, bitPos, qBits, (Q >> qOff) & qMask);
            bitPos += qBits; qOff += qBits;
        }
    }
    return ws;
}

uint4 PackW_Quints36_6(uint4 pr, uint flip)
{
    uint4 ws = 0u;
    uint bitPos = 0u;
    [loop] for (uint i = 0u; i < 36u; i += 3u)
    {
        uint s0 = ReadBits4(pr, (i + 0u) * 3u, 3u);
        uint s1 = ReadBits4(pr, (i + 1u) * 3u, 3u);
        uint s2 = ReadBits4(pr, (i + 2u) * 3u, 3u);
        if (flip != 0u) { s0 = 4u - s0; s1 = 4u - s1; s2 = 4u - s2; }
        uint Q = AstcPack3Quints(s0, s1, s2);
        AstcWriteBits128(ws, bitPos, 7u, Q);
        bitPos += 7u;
    }
    return ws;
}

void PackW_DualPow2_6(
    uint3 pr0, uint3 pr1, uint bpr, uint gridCount, uint b, uint flip0, uint flip1,
    out uint4 ws, out uint wBits)
{
    ws = 0u;
    uint bitPos = 0u;
    uint maxRk = (1u << b) - 1u;
    uint fm0 = (flip0 != 0u) ? maxRk : 0u;
    uint fm1 = (flip1 != 0u) ? maxRk : 0u;
    [loop] for (uint i = 0u; i < gridCount; ++i)
    {
        uint r0 = ReadBits3(pr0, i * bpr, bpr) ^ fm0;
        uint r1 = ReadBits3(pr1, i * bpr, bpr) ^ fm1;
        AstcWriteBits128(ws, bitPos, b, r0); bitPos += b;
        AstcWriteBits128(ws, bitPos, b, r1); bitPos += b;
    }
    wBits = bitPos;
}

void PackW_DualTrits_6(
    uint3 pr0, uint3 pr1, uint bpr, uint gridCount, uint flip0, uint flip1,
    out uint4 ws, out uint wBits)
{
    ws = 0u;
    uint bitPos = 0u;
    uint total = gridCount * 2u;
    [loop] for (uint i = 0u; i < total; i += 5u)
    {
        uint s0 = ReadBits3(((i & 1u) == 0u) ? pr0 : pr1, (i >> 1u) * bpr, bpr);
        uint s1 = (i + 1u < total) ? ReadBits3((((i + 1u) & 1u) == 0u) ? pr0 : pr1, ((i + 1u) >> 1u) * bpr, bpr) : 0u;
        uint s2 = (i + 2u < total) ? ReadBits3((((i + 2u) & 1u) == 0u) ? pr0 : pr1, ((i + 2u) >> 1u) * bpr, bpr) : 0u;
        uint s3 = (i + 3u < total) ? ReadBits3((((i + 3u) & 1u) == 0u) ? pr0 : pr1, ((i + 3u) >> 1u) * bpr, bpr) : 0u;
        uint s4 = (i + 4u < total) ? ReadBits3((((i + 4u) & 1u) == 0u) ? pr0 : pr1, ((i + 4u) >> 1u) * bpr, bpr) : 0u;
        if (((i & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u)) s0 = 2u - s0;
        if (i + 1u < total && ((((i + 1u) & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u))) s1 = 2u - s1;
        if (i + 2u < total && ((((i + 2u) & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u))) s2 = 2u - s2;
        if (i + 3u < total && ((((i + 3u) & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u))) s3 = 2u - s3;
        if (i + 4u < total && ((((i + 4u) & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u))) s4 = 2u - s4;
        uint T = AstcPack5Trits(s0, s1, s2, s3, s4);
        uint tOff = 0u;
        [loop] for (uint j = 0u; j < 5u; ++j)
        {
            if (i + j >= total) break;
            uint tBits = (j == 2u || j == 4u) ? 1u : 2u;
            uint tMask = (tBits == 1u) ? 1u : 3u;
            AstcWriteBits128(ws, bitPos, tBits, (T >> tOff) & tMask);
            bitPos += tBits; tOff += tBits;
        }
    }
    wBits = bitPos;
}

void PackW_DualQuints_6(
    uint3 pr0, uint3 pr1, uint bpr, uint gridCount, uint flip0, uint flip1,
    out uint4 ws, out uint wBits)
{
    ws = 0u;
    uint bitPos = 0u;
    uint total = gridCount * 2u;
    [loop] for (uint i = 0u; i < total; i += 3u)
    {
        uint s0 = ReadBits3(((i & 1u) == 0u) ? pr0 : pr1, (i >> 1u) * bpr, bpr);
        uint s1 = (i + 1u < total) ? ReadBits3((((i + 1u) & 1u) == 0u) ? pr0 : pr1, ((i + 1u) >> 1u) * bpr, bpr) : 0u;
        uint s2 = (i + 2u < total) ? ReadBits3((((i + 2u) & 1u) == 0u) ? pr0 : pr1, ((i + 2u) >> 1u) * bpr, bpr) : 0u;
        if (((i & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u)) s0 = 4u - s0;
        if (i + 1u < total && ((((i + 1u) & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u))) s1 = 4u - s1;
        if (i + 2u < total && ((((i + 2u) & 1u) == 0u) ? (flip0 != 0u) : (flip1 != 0u))) s2 = 4u - s2;
        uint Q = AstcPack3Quints(s0, s1, s2);
        uint qOff = 0u;
        [loop] for (uint j = 0u; j < 3u; ++j)
        {
            if (i + j >= total) break;
            uint qBits = (j == 0u) ? 3u : 2u;
            uint qMask = (qBits == 3u) ? 7u : 3u;
            AstcWriteBits128(ws, bitPos, qBits, (Q >> qOff) & qMask);
            bitPos += qBits; qOff += qBits;
        }
    }
    wBits = bitPos;
}

// ---------- Single-purpose subset endpoint quantizers ----------

uint QuantEpPow2_6(uint c8, uint b, out uint uq)
{
    uint code = c8;
    uq = c8;
    if (b < 8u)
    {
        uint maxK = (1u << b) - 1u;
        code = min((uint)floor((float)c8 * ((float)maxK / 255.0) + 0.5), maxK);
        uq = ((code << (8u - b)) | (code >> (2u * b - 8u))) & 255u;
    }
    return code;
}

void QuantRgbPow2_6(
    float3 e0, float3 e1, uint b, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 q0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 q1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint ur0, ur1, ug0, ug1, ub0, ub1;
    uint cr0 = QuantEpPow2_6(q0.r, b, ur0), cr1 = QuantEpPow2_6(q1.r, b, ur1);
    uint cg0 = QuantEpPow2_6(q0.g, b, ug0), cg1 = QuantEpPow2_6(q1.g, b, ug1);
    uint cb0 = QuantEpPow2_6(q0.b, b, ub0), cb1 = QuantEpPow2_6(q1.b, b, ub1);
    uint sw = (ur0 + ug0 + ub0 > ur1 + ug1 + ub1) ? 1u : 0u;
    flip = sw;
    u0 = uint3(ur0, ug0, ub0);
    u1 = uint3(ur1, ug1, ub1);
    if (sw != 0u) { uint t; t = cr0; cr0 = cr1; cr1 = t; t = cg0; cg0 = cg1; cg1 = t; t = cb0; cb0 = cb1; cb1 = t; }
    WriteEp6Bytes6(ep0, ep1, symOff, cr0, cr1, cg0, cg1, cb0, cb1);
}

void QuantRgbLut_6(
    float3 e0, float3 e1, uint epQ, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 q0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 q1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint ur0, ur1, ug0, ug1, ub0, ub1;
    uint cr0 = AstcQuantizeColor(q0.r, epQ, ur0), cr1 = AstcQuantizeColor(q1.r, epQ, ur1);
    uint cg0 = AstcQuantizeColor(q0.g, epQ, ug0), cg1 = AstcQuantizeColor(q1.g, epQ, ug1);
    uint cb0 = AstcQuantizeColor(q0.b, epQ, ub0), cb1 = AstcQuantizeColor(q1.b, epQ, ub1);
    uint sw = (ur0 + ug0 + ub0 > ur1 + ug1 + ub1) ? 1u : 0u;
    flip = sw;
    u0 = uint3(ur0, ug0, ub0);
    u1 = uint3(ur1, ug1, ub1);
    if (sw != 0u) { uint t; t = cr0; cr0 = cr1; cr1 = t; t = cg0; cg0 = cg1; cg1 = t; t = cb0; cb0 = cb1; cb1 = t; }
    WriteEp6Bytes6(ep0, ep1, symOff, cr0, cr1, cg0, cg1, cb0, cb1);
}

void QuantRgbLut_6_Direct(
    float3 e0, float3 e1, uint epQ,
    out uint4 c03, out uint2 c45, out uint3 u0, out uint3 u1, out uint flip)
{
    uint3 q0 = (uint3)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint3 q1 = (uint3)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint ur0, ur1, ug0, ug1, ub0, ub1;
    uint cr0 = AstcQuantizeColor(q0.r, epQ, ur0), cr1 = AstcQuantizeColor(q1.r, epQ, ur1);
    uint cg0 = AstcQuantizeColor(q0.g, epQ, ug0), cg1 = AstcQuantizeColor(q1.g, epQ, ug1);
    uint cb0 = AstcQuantizeColor(q0.b, epQ, ub0), cb1 = AstcQuantizeColor(q1.b, epQ, ub1);
    uint sw = (ur0 + ug0 + ub0 > ur1 + ug1 + ub1) ? 1u : 0u;
    flip = sw;
    u0 = uint3(ur0, ug0, ub0);
    u1 = uint3(ur1, ug1, ub1);
    if (sw != 0u) { uint t; t = cr0; cr0 = cr1; cr1 = t; t = cg0; cg0 = cg1; cg1 = t; t = cb0; cb0 = cb1; cb1 = t; }
    c03 = uint4(cr0, cr1, cg0, cg1);
    c45 = uint2(cb0, cb1);
}

void QuantCem6Pow2_6(
    float3 e0, float3 e1, uint b, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint sw = (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b) ? 1u : 0u;
    flip = sw;
    float3 baseF = (sw != 0u) ? e0 : e1;
    float3 loF   = (sw != 0u) ? e1 : e0;
    float bb = dot(baseF, baseF);
    float sc256 = (bb > 1e-4) ? clamp(dot(loF, baseF) / bb * 256.0, 0.0, 255.0) : 255.0;
    uint3 ub; uint uBs;
    uint c0 = QuantEpPow2_6((uint)clamp(floor(baseF.r + 0.5), 0.0, 255.0), b, ub.r);
    uint c1 = QuantEpPow2_6((uint)clamp(floor(baseF.g + 0.5), 0.0, 255.0), b, ub.g);
    uint c2 = QuantEpPow2_6((uint)clamp(floor(baseF.b + 0.5), 0.0, 255.0), b, ub.b);
    uint c3 = QuantEpPow2_6((uint)clamp(floor(sc256 + 0.5), 0.0, 255.0), b, uBs);
    WriteEpWord6(ep0, ep1, symOff >> 2u, PackEp4Bytes6(c0, c1, c2, c3));
    uint3 loU = (ub * uBs) >> 8u;
    u0 = (sw != 0u) ? ub : loU;
    u1 = (sw != 0u) ? loU : ub;
}

void QuantCem6Lut_6(
    float3 e0, float3 e1, uint epQ, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint3 u0, out uint3 u1, out uint flip)
{
    uint sw = (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b) ? 1u : 0u;
    flip = sw;
    float3 baseF = (sw != 0u) ? e0 : e1;
    float3 loF   = (sw != 0u) ? e1 : e0;
    float bb = dot(baseF, baseF);
    float sc256 = (bb > 1e-4) ? clamp(dot(loF, baseF) / bb * 256.0, 0.0, 255.0) : 255.0;
    uint3 ub; uint uBs;
    uint c0 = AstcQuantizeColor((uint)clamp(floor(baseF.r + 0.5), 0.0, 255.0), epQ, ub.r);
    uint c1 = AstcQuantizeColor((uint)clamp(floor(baseF.g + 0.5), 0.0, 255.0), epQ, ub.g);
    uint c2 = AstcQuantizeColor((uint)clamp(floor(baseF.b + 0.5), 0.0, 255.0), epQ, ub.b);
    uint c3 = AstcQuantizeColor((uint)clamp(floor(sc256 + 0.5), 0.0, 255.0), epQ, uBs);
    WriteEpWord6(ep0, ep1, symOff >> 2u, PackEp4Bytes6(c0, c1, c2, c3));
    uint3 loU = (ub * uBs) >> 8u;
    u0 = (sw != 0u) ? ub : loU;
    u1 = (sw != 0u) ? loU : ub;
}

void QuantRgbaPow2_6(
    float4 e0, float4 e1, uint b, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 q0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 q1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint ur0, ur1, ug0, ug1, ub0, ub1, ua0, ua1;
    uint cr0 = QuantEpPow2_6(q0.r, b, ur0), cr1 = QuantEpPow2_6(q1.r, b, ur1);
    uint cg0 = QuantEpPow2_6(q0.g, b, ug0), cg1 = QuantEpPow2_6(q1.g, b, ug1);
    uint cb0 = QuantEpPow2_6(q0.b, b, ub0), cb1 = QuantEpPow2_6(q1.b, b, ub1);
    uint ca0 = QuantEpPow2_6(q0.a, b, ua0), ca1 = QuantEpPow2_6(q1.a, b, ua1);
    uint sw = (ur0 + ug0 + ub0 > ur1 + ug1 + ub1) ? 1u : 0u;
    flip = sw;
    u0 = uint4(ur0, ug0, ub0, ua0);
    u1 = uint4(ur1, ug1, ub1, ua1);
    if (sw != 0u) { uint t; t = cr0; cr0 = cr1; cr1 = t; t = cg0; cg0 = cg1; cg1 = t; t = cb0; cb0 = cb1; cb1 = t; t = ca0; ca0 = ca1; ca1 = t; }
    uint wBase = symOff >> 2u;
    WriteEpWord6(ep0, ep1, wBase,      PackEp4Bytes6(cr0, cr1, cg0, cg1));
    WriteEpWord6(ep0, ep1, wBase + 1u, PackEp4Bytes6(cb0, cb1, ca0, ca1));
}

void QuantRgbaLut_6(
    float4 e0, float4 e1, uint epQ, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint4 q0 = (uint4)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint4 q1 = (uint4)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint ur0, ur1, ug0, ug1, ub0, ub1, ua0, ua1;
    uint cr0 = AstcQuantizeColor(q0.r, epQ, ur0), cr1 = AstcQuantizeColor(q1.r, epQ, ur1);
    uint cg0 = AstcQuantizeColor(q0.g, epQ, ug0), cg1 = AstcQuantizeColor(q1.g, epQ, ug1);
    uint cb0 = AstcQuantizeColor(q0.b, epQ, ub0), cb1 = AstcQuantizeColor(q1.b, epQ, ub1);
    uint ca0 = AstcQuantizeColor(q0.a, epQ, ua0), ca1 = AstcQuantizeColor(q1.a, epQ, ua1);
    uint sw = (ur0 + ug0 + ub0 > ur1 + ug1 + ub1) ? 1u : 0u;
    flip = sw;
    u0 = uint4(ur0, ug0, ub0, ua0);
    u1 = uint4(ur1, ug1, ub1, ua1);
    if (sw != 0u) { uint t; t = cr0; cr0 = cr1; cr1 = t; t = cg0; cg0 = cg1; cg1 = t; t = cb0; cb0 = cb1; cb1 = t; t = ca0; ca0 = ca1; ca1 = t; }
    uint wBase = symOff >> 2u;
    WriteEpWord6(ep0, ep1, wBase,      PackEp4Bytes6(cr0, cr1, cg0, cg1));
    WriteEpWord6(ep0, ep1, wBase + 1u, PackEp4Bytes6(cb0, cb1, ca0, ca1));
}

void QuantCem10Pow2_6(
    float4 e0, float4 e1, uint b, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint3 u30, u31;
    QuantCem6Pow2_6(e0.rgb, e1.rgb, b, symOff, ep0, ep1, u30, u31, flip);
    uint qA0 = (uint)clamp(floor(e0.a + 0.5), 0.0, 255.0);
    uint qA1 = (uint)clamp(floor(e1.a + 0.5), 0.0, 255.0);
    uint ua0, ua1;
    uint ca0 = QuantEpPow2_6((flip != 0u) ? qA1 : qA0, b, ua0);
    uint ca1 = QuantEpPow2_6((flip != 0u) ? qA0 : qA1, b, ua1);
    WriteEpWord6(ep0, ep1, (symOff >> 2u) + 1u, PackEp2Bytes6(ca0, ca1));
    u0 = uint4(u30, (flip != 0u) ? ua1 : ua0);
    u1 = uint4(u31, (flip != 0u) ? ua0 : ua1);
}

void QuantCem10Lut_6(
    float4 e0, float4 e1, uint epQ, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint4 u0, out uint4 u1, out uint flip)
{
    uint3 u30, u31;
    QuantCem6Lut_6(e0.rgb, e1.rgb, epQ, symOff, ep0, ep1, u30, u31, flip);
    uint qA0 = (uint)clamp(floor(e0.a + 0.5), 0.0, 255.0);
    uint qA1 = (uint)clamp(floor(e1.a + 0.5), 0.0, 255.0);
    uint ua0, ua1;
    uint ca0 = AstcQuantizeColor((flip != 0u) ? qA1 : qA0, epQ, ua0);
    uint ca1 = AstcQuantizeColor((flip != 0u) ? qA0 : qA1, epQ, ua1);
    WriteEpWord6(ep0, ep1, (symOff >> 2u) + 1u, PackEp2Bytes6(ca0, ca1));
    u0 = uint4(u30, (flip != 0u) ? ua1 : ua0);
    u1 = uint4(u31, (flip != 0u) ? ua0 : ua1);
}

void QuantCem10Lut_6_Direct(
    float4 e0, float4 e1, uint epQ,
    out uint4 c03, out uint2 c45, out uint4 u0, out uint4 u1, out uint flip)
{
    uint sw = (e0.r + e0.g + e0.b > e1.r + e1.g + e1.b) ? 1u : 0u;
    flip = sw;
    float3 baseF = (sw != 0u) ? e0.rgb : e1.rgb;
    float3 loF   = (sw != 0u) ? e1.rgb : e0.rgb;
    float bb = dot(baseF, baseF);
    float sc256 = (bb > 1e-4) ? clamp(dot(loF, baseF) / bb * 256.0, 0.0, 255.0) : 255.0;
    uint3 ub; uint uBs;
    c03.x = AstcQuantizeColor((uint)clamp(floor(baseF.r + 0.5), 0.0, 255.0), epQ, ub.r);
    c03.y = AstcQuantizeColor((uint)clamp(floor(baseF.g + 0.5), 0.0, 255.0), epQ, ub.g);
    c03.z = AstcQuantizeColor((uint)clamp(floor(baseF.b + 0.5), 0.0, 255.0), epQ, ub.b);
    c03.w = AstcQuantizeColor((uint)clamp(floor(sc256   + 0.5), 0.0, 255.0), epQ, uBs);
    uint3 loU = (ub * uBs) >> 8u;
    uint3 u30 = (sw != 0u) ? ub : loU;
    uint3 u31 = (sw != 0u) ? loU : ub;
    uint qA0 = (uint)clamp(floor(e0.a + 0.5), 0.0, 255.0);
    uint qA1 = (uint)clamp(floor(e1.a + 0.5), 0.0, 255.0);
    uint ua0, ua1;
    c45.x = AstcQuantizeColor((sw != 0u) ? qA1 : qA0, epQ, ua0);
    c45.y = AstcQuantizeColor((sw != 0u) ? qA0 : qA1, epQ, ua1);
    u0 = uint4(u30, (sw != 0u) ? ua1 : ua0);
    u1 = uint4(u31, (sw != 0u) ? ua0 : ua1);
}

void QuantNormPow2_6(
    float2 e0, float2 e1, uint b, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint2 u0, out uint2 u1)
{
    uint2 q0 = (uint2)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint2 q1 = (uint2)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint cx0 = QuantEpPow2_6(q0.x, b, u0.x);
    uint cx1 = QuantEpPow2_6(q1.x, b, u1.x);
    uint cy0 = QuantEpPow2_6(q0.y, b, u0.y);
    uint cy1 = QuantEpPow2_6(q1.y, b, u1.y);
    WriteEpWord6(ep0, ep1, symOff >> 2u, PackEp4Bytes6(cx0, cx1, cy0, cy1));
}

void QuantNormLut_6(
    float2 e0, float2 e1, uint epQ, uint symOff,
    inout uint4 ep0, inout uint2 ep1, out uint2 u0, out uint2 u1)
{
    uint2 q0 = (uint2)clamp(floor(e0 + 0.5), 0.0, 255.0);
    uint2 q1 = (uint2)clamp(floor(e1 + 0.5), 0.0, 255.0);
    uint cx0 = AstcQuantizeColor(q0.x, epQ, u0.x);
    uint cx1 = AstcQuantizeColor(q1.x, epQ, u1.x);
    uint cy0 = AstcQuantizeColor(q0.y, epQ, u0.y);
    uint cy1 = AstcQuantizeColor(q1.y, epQ, u1.y);
    WriteEpWord6(ep0, ep1, symOff >> 2u, PackEp4Bytes6(cx0, cx1, cy0, cy1));
}

// ---------- Specialized grid row evaluators ----------

void EvalGridRow_6x6(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint base = y * 6u;
    w03.x = FastUnquant(ReadBits3(pr, (base + 0u) * bpr, bpr), wq);
    w03.y = FastUnquant(ReadBits3(pr, (base + 1u) * bpr, bpr), wq);
    w03.z = FastUnquant(ReadBits3(pr, (base + 2u) * bpr, bpr), wq);
    w03.w = FastUnquant(ReadBits3(pr, (base + 3u) * bpr, bpr), wq);
    w45.x = FastUnquant(ReadBits3(pr, (base + 4u) * bpr, bpr), wq);
    w45.y = FastUnquant(ReadBits3(pr, (base + 5u) * bpr, bpr), wq);
}

void EvalGridRow_4x4(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y, j1y, fy;
    FastCoord6(y, 4u, j0y, j1y, fy);
    uint b0 = j0y * 4u, b1 = j1y * 4u;
    uint4 r0 = uint4(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 3u) * bpr, bpr), wq));
    uint4 r1 = uint4(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 3u) * bpr, bpr), wq));
    uint4 vy = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w03.x = vy.x;
    w03.y = (vy.x * 6u  + vy.y * 10u + 8u) >> 4u;
    w03.z = (vy.y * 13u + vy.z * 3u  + 8u) >> 4u;
    w03.w = (vy.y * 3u  + vy.z * 13u + 8u) >> 4u;
    w45.x = (vy.z * 10u + vy.w * 6u  + 8u) >> 4u;
    w45.y = vy.w;
}

void EvalGridRow_5x5(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y, j1y, fy;
    FastCoord6(y, 5u, j0y, j1y, fy);
    uint b0 = j0y * 5u, b1 = j1y * 5u;
    uint4 r0 = uint4(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 3u) * bpr, bpr), wq));
    uint r0_4 = FastUnquant(ReadBits3(pr, (b0 + 4u) * bpr, bpr), wq);
    uint4 r1 = uint4(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 3u) * bpr, bpr), wq));
    uint r1_4 = FastUnquant(ReadBits3(pr, (b1 + 4u) * bpr, bpr), wq);
    uint4 vy = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    uint vy4 = (r0_4 * (16u - fy) + r1_4 * fy + 8u) >> 4u;
    w03.x = vy.x;
    w03.y = (vy.x * 3u  + vy.y * 13u + 8u) >> 4u;
    w03.z = (vy.y * 6u  + vy.z * 10u + 8u) >> 4u;
    w03.w = (vy.z * 9u  + vy.w * 7u  + 8u) >> 4u;
    w45.x = (vy.w * 12u + vy4  * 4u  + 8u) >> 4u;
    w45.y = vy4;
}

void EvalGridRow_X6(uint3 pr, uint bpr, uint gx, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint base = y * gx;
    uint4 r0 = uint4(
        FastUnquant(ReadBits3(pr, (base + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (base + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (base + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (base + 3u) * bpr, bpr), wq));
    if (gx == 4u)
    {
        w03.x = r0.x;
        w03.y = (r0.x * 6u  + r0.y * 10u + 8u) >> 4u;
        w03.z = (r0.y * 13u + r0.z * 3u  + 8u) >> 4u;
        w03.w = (r0.y * 3u  + r0.z * 13u + 8u) >> 4u;
        w45.x = (r0.z * 10u + r0.w * 6u  + 8u) >> 4u;
        w45.y = r0.w;
    }
    else
    {
        uint r4 = FastUnquant(ReadBits3(pr, (base + 4u) * bpr, bpr), wq);
        w03.x = r0.x;
        w03.y = (r0.x * 3u  + r0.y * 13u + 8u) >> 4u;
        w03.z = (r0.y * 6u  + r0.z * 10u + 8u) >> 4u;
        w03.w = (r0.z * 9u  + r0.w * 7u  + 8u) >> 4u;
        w45.x = (r0.w * 12u + r4   * 4u  + 8u) >> 4u;
        w45.y = r4;
    }
}

void EvalGridRow_6Y(uint3 pr, uint bpr, uint gy, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y, j1y, fy;
    FastCoord6(y, gy, j0y, j1y, fy);
    uint b0 = j0y * 6u, b1 = j1y * 6u;
    uint4 r0 = uint4(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 3u) * bpr, bpr), wq));
    uint2 r0h = uint2(
        FastUnquant(ReadBits3(pr, (b0 + 4u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 5u) * bpr, bpr), wq));
    uint4 r1 = uint4(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 3u) * bpr, bpr), wq));
    uint2 r1h = uint2(
        FastUnquant(ReadBits3(pr, (b1 + 4u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 5u) * bpr, bpr), wq));
    w03 = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w45 = (r0h * (16u - fy) + r1h * fy + 8u) >> 4u;
}

void EvalGridRow_3x6(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint base = y * 3u;
    uint r0 = FastUnquant(ReadBits3(pr, (base + 0u) * bpr, bpr), wq);
    uint r1 = FastUnquant(ReadBits3(pr, (base + 1u) * bpr, bpr), wq);
    uint r2 = FastUnquant(ReadBits3(pr, (base + 2u) * bpr, bpr), wq);
    w03.x = r0;
    w03.y = (r0 * 10u + r1 * 6u  + 8u) >> 4u;
    w03.z = (r0 * 3u  + r1 * 13u + 8u) >> 4u;
    w03.w = (r1 * 13u + r2 * 3u  + 8u) >> 4u;
    w45.x = (r1 * 6u  + r2 * 10u + 8u) >> 4u;
    w45.y = r2;
}

void EvalGridRow_6x3(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint fy  = (y == 1u) ? 6u : ((y == 2u) ? 13u : ((y == 3u) ? 3u : ((y == 4u) ? 10u : 0u)));
    uint row0, row1, row2;
    if (bpr == 4u)
    {
        row0 = pr.x & 0x00FFFFFFu;
        row1 = (pr.x >> 24u) | ((pr.y & 0xFFFFu) << 8u);
        row2 = (pr.y >> 16u) | ((pr.z & 0xFFu) << 16u);
    }
    else
    {
        row0 = pr.x & 0x3FFFFu;
        row1 = (pr.x >> 18u) | ((pr.y & 0xFu) << 14u);
        row2 = (pr.y >> 4u) & 0x3FFFFu;
    }
    uint rA = (y <= 2u) ? row0 : ((y <= 4u) ? row1 : row2);
    uint rB = (y <= 2u) ? row1 : row2;
    uint4 r0, r1; uint2 r0h, r1h;
    if (bpr == 4u)
    {
        r0  = uint4(FastUnquant((rA >>  0u) & 15u, wq), FastUnquant((rA >>  4u) & 15u, wq),
                    FastUnquant((rA >>  8u) & 15u, wq), FastUnquant((rA >> 12u) & 15u, wq));
        r0h = uint2(FastUnquant((rA >> 16u) & 15u, wq), FastUnquant((rA >> 20u) & 15u, wq));
        r1  = uint4(FastUnquant((rB >>  0u) & 15u, wq), FastUnquant((rB >>  4u) & 15u, wq),
                    FastUnquant((rB >>  8u) & 15u, wq), FastUnquant((rB >> 12u) & 15u, wq));
        r1h = uint2(FastUnquant((rB >> 16u) & 15u, wq), FastUnquant((rB >> 20u) & 15u, wq));
    }
    else
    {
        r0  = uint4(FastUnquant((rA >>  0u) & 7u, wq), FastUnquant((rA >>  3u) & 7u, wq),
                    FastUnquant((rA >>  6u) & 7u, wq), FastUnquant((rA >>  9u) & 7u, wq));
        r0h = uint2(FastUnquant((rA >> 12u) & 7u, wq), FastUnquant((rA >> 15u) & 7u, wq));
        r1  = uint4(FastUnquant((rB >>  0u) & 7u, wq), FastUnquant((rB >>  3u) & 7u, wq),
                    FastUnquant((rB >>  6u) & 7u, wq), FastUnquant((rB >>  9u) & 7u, wq));
        r1h = uint2(FastUnquant((rB >> 12u) & 7u, wq), FastUnquant((rB >> 15u) & 7u, wq));
    }
    w03 = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w45 = (r0h * (16u - fy) + r1h * fy + 8u) >> 4u;
}

void EvalGridRow_3x3(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y = (y <= 2u) ? 0u : ((y <= 4u) ? 1u : 2u);
    uint j1y = min(j0y + 1u, 2u);
    uint fy  = (y == 1u) ? 6u : ((y == 2u) ? 13u : ((y == 3u) ? 3u : ((y == 4u) ? 10u : 0u)));
    uint b0 = j0y * 3u, b1 = j1y * 3u;
    uint3 r0 = uint3(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq));
    uint3 r1 = uint3(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq));
    uint3 vy = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w03.x = vy.x;
    w03.y = (vy.x * 10u + vy.y * 6u  + 8u) >> 4u;
    w03.z = (vy.x * 3u  + vy.y * 13u + 8u) >> 4u;
    w03.w = (vy.y * 13u + vy.z * 3u  + 8u) >> 4u;
    w45.x = (vy.y * 6u  + vy.z * 10u + 8u) >> 4u;
    w45.y = vy.z;
}

void EvalGridRow_5x4(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y, j1y, fy;
    FastCoord6(y, 4u, j0y, j1y, fy);
    uint b0 = j0y * 5u, b1 = j1y * 5u;
    uint4 r0 = uint4(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 3u) * bpr, bpr), wq));
    uint r04 = FastUnquant(ReadBits3(pr, (b0 + 4u) * bpr, bpr), wq);
    uint4 r1 = uint4(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 3u) * bpr, bpr), wq));
    uint r14 = FastUnquant(ReadBits3(pr, (b1 + 4u) * bpr, bpr), wq);
    uint4 vy = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    uint vy4 = (r04 * (16u - fy) + r14 * fy + 8u) >> 4u;
    w03.x = vy.x;
    w03.y = (vy.x * 3u  + vy.y * 13u + 8u) >> 4u;
    w03.z = (vy.y * 6u  + vy.z * 10u + 8u) >> 4u;
    w03.w = (vy.z * 9u  + vy.w * 7u  + 8u) >> 4u;
    w45.x = (vy.w * 12u + vy4  * 4u  + 8u) >> 4u;
    w45.y = vy4;
}

void EvalGridRow_4x5(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y, j1y, fy;
    FastCoord6(y, 5u, j0y, j1y, fy);
    uint b0 = j0y * 4u, b1 = j1y * 4u;
    uint4 r0 = uint4(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 3u) * bpr, bpr), wq));
    uint4 r1 = uint4(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 3u) * bpr, bpr), wq));
    uint4 vy = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w03.x = vy.x;
    w03.y = (vy.x * 6u  + vy.y * 10u + 8u) >> 4u;
    w03.z = (vy.y * 13u + vy.z * 3u  + 8u) >> 4u;
    w03.w = (vy.y * 3u  + vy.z * 13u + 8u) >> 4u;
    w45.x = (vy.z * 10u + vy.w * 6u  + 8u) >> 4u;
    w45.y = vy.w;
}

void EvalGridRow_4x3(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y, j1y, fy;
    FastCoord6(y, 3u, j0y, j1y, fy);
    uint b0 = j0y * 4u, b1 = j1y * 4u;
    uint4 r0 = uint4(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 3u) * bpr, bpr), wq));
    uint4 r1 = uint4(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 3u) * bpr, bpr), wq));
    uint4 vy = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w03.x = vy.x;
    w03.y = (vy.x * 6u  + vy.y * 10u + 8u) >> 4u;
    w03.z = (vy.y * 13u + vy.z * 3u  + 8u) >> 4u;
    w03.w = (vy.y * 3u  + vy.z * 13u + 8u) >> 4u;
    w45.x = (vy.z * 10u + vy.w * 6u  + 8u) >> 4u;
    w45.y = vy.w;
}

void EvalGridRow_3x4(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint j0y, j1y, fy;
    FastCoord6(y, 4u, j0y, j1y, fy);
    uint b0 = j0y * 3u, b1 = j1y * 3u;
    uint3 r0 = uint3(
        FastUnquant(ReadBits3(pr, (b0 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b0 + 2u) * bpr, bpr), wq));
    uint3 r1 = uint3(
        FastUnquant(ReadBits3(pr, (b1 + 0u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 1u) * bpr, bpr), wq),
        FastUnquant(ReadBits3(pr, (b1 + 2u) * bpr, bpr), wq));
    uint3 vy = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w03.x = vy.x;
    w03.y = (vy.x * 10u + vy.y * 6u  + 8u) >> 4u;
    w03.z = (vy.x * 3u  + vy.y * 13u + 8u) >> 4u;
    w03.w = (vy.y * 13u + vy.z * 3u  + 8u) >> 4u;
    w45.x = (vy.y * 6u  + vy.z * 10u + 8u) >> 4u;
    w45.y = vy.z;
}

void EvalGridRow_6x2(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint fy  = (y == 1u) ? 3u : ((y == 2u) ? 6u : ((y == 3u) ? 10u : ((y == 4u) ? 13u : 0u)));
    uint row0 = pr.x & 0x3FFFFFFFu;
    uint row1 = (pr.x >> 30u) | ((pr.y & 0xFFFFFFFu) << 2u);
    uint rA = (y == 5u) ? row1 : row0;
    uint rB = row1;
    uint4 r0 = uint4(
        FastUnquant((rA >>  0u) & 31u, wq), FastUnquant((rA >>  5u) & 31u, wq),
        FastUnquant((rA >> 10u) & 31u, wq), FastUnquant((rA >> 15u) & 31u, wq));
    uint2 r0h = uint2(FastUnquant((rA >> 20u) & 31u, wq), FastUnquant((rA >> 25u) & 31u, wq));
    uint4 r1 = uint4(
        FastUnquant((rB >>  0u) & 31u, wq), FastUnquant((rB >>  5u) & 31u, wq),
        FastUnquant((rB >> 10u) & 31u, wq), FastUnquant((rB >> 15u) & 31u, wq));
    uint2 r1h = uint2(FastUnquant((rB >> 20u) & 31u, wq), FastUnquant((rB >> 25u) & 31u, wq));
    w03 = (r0 * (16u - fy) + r1 * fy + 8u) >> 4u;
    w45 = (r0h * (16u - fy) + r1h * fy + 8u) >> 4u;
}

void EvalGridRow_2x6(uint3 pr, uint bpr, uint wq, uint y, out uint4 w03, out uint2 w45)
{
    uint base = y * 2u;
    uint r0 = FastUnquant(ReadBits3(pr, (base + 0u) * bpr, bpr), wq);
    uint r1 = FastUnquant(ReadBits3(pr, (base + 1u) * bpr, bpr), wq);
    w03.x = r0;
    w03.y = (r0 * 13u + r1 * 3u  + 8u) >> 4u;
    w03.z = (r0 * 10u + r1 * 6u  + 8u) >> 4u;
    w03.w = (r0 * 6u  + r1 * 10u + 8u) >> 4u;
    w45.x = (r0 * 3u  + r1 * 13u + 8u) >> 4u;
    w45.y = r1;
}

uint PickFastRowW6(uint4 wX03, uint2 wX45, uint x)
{
    return (x < 4u) ? PickU4(wX03, x) : ((x == 4u) ? wX45.x : wX45.y);
}

// ---------- Single-pass Statistics & Bbox-PCA ----------

void StatsPcaRgbBbox6(
    uint2 origin, uint2 last, out uint3 minC, out uint3 maxC,
    out float3 e0, out float3 e1, out float3 ax, out float3 meanAll,
    out float gxE, out float gyE, out uint bestCcs, out float3 chRes, out float traceVar)
{
    minC = 255u; maxC = 0u; gxE = 0.0; gyE = 0.0;
    float3 sumAll = 0.0, prevRow = 0.0;
    float3 sumSq = 0.0; float c01 = 0, c02 = 0, c12 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float3 prevCol = 0.0, rowSum = 0.0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint3 pu = LoadPxRgb(origin, last, x, y);
            minC = min(minC, pu); maxC = max(maxC, pu);
            float3 fp = (float3)pu;
            sumAll += fp; rowSum += fp;
            sumSq += fp * fp;
            c01 += fp.x * fp.y; c02 += fp.x * fp.z; c12 += fp.y * fp.z;
            if (x > 0u) gxE += dot(abs(fp - prevCol), 1.0);
            prevCol = fp;
        }
        if (y > 0u) gyE += dot(abs(rowSum - prevRow), 1.0);
        prevRow = rowSum;
    }
    meanAll = sumAll * (1.0 / 36.0);
    e0 = (float3)minC; e1 = (float3)maxC; ax = float3(1.0, 0.0, 0.0); bestCcs = 0u; chRes = 0.0; traceVar = 0.0;
    if (!all(minC == maxC))
    {
        float3 dDiag = max(0.0, sumSq - sumAll * meanAll);
        float s00 = dDiag.x, s11 = dDiag.y, s22 = dDiag.z;
        float s01 = c01 - sumAll.x * meanAll.y;
        float s02 = c02 - sumAll.x * meanAll.z;
        float s12 = c12 - sumAll.y * meanAll.z;
        traceVar = s00 + s11 + s22;
        float3 cR = float3(s00, s01, s02), cG = float3(s01, s11, s12), cB = float3(s02, s12, s22);
        ax = (float3)(maxC - minC) + 1e-4;
        ax *= rsqrt(max(dot(ax, ax), 1e-12));
        [loop] for (uint it = 0u; it < 4u; ++it)
        {
            float3 nv = float3(dot(cR, ax), dot(cG, ax), dot(cB, ax));
            float lq = dot(nv, nv);
            if (lq > 1e-12) ax = nv * rsqrt(lq);
        }
        float3 projC = float3(dot(cR, ax), dot(cG, ax), dot(cB, ax));
        float lam = max(dot(ax, projC), 1e-4);
        chRes = max(0.0, dDiag - (projC * projC) / lam);
        bestCcs = (chRes.g > chRes.r && chRes.g >= chRes.b) ? 1u : ((chRes.b > chRes.r) ? 2u : 0u);

        float3 bmin = (float3)minC, bmax = (float3)maxC;
        float3 blo = (ax >= 0.0) ? bmin : bmax, bhi = (ax >= 0.0) ? bmax : bmin;
        e0 = clamp(meanAll + ax * dot(blo - meanAll, ax), 0.0, 255.0);
        e1 = clamp(meanAll + ax * dot(bhi - meanAll, ax), 0.0, 255.0);
    }
}

void StatsPcaRgbaBbox6(
    uint2 origin, uint2 last, out uint4 minC, out uint4 maxC,
    out float4 e0, out float4 e1, out float4 ax, out float4 meanAll,
    out float gxE, out float gyE, out uint bestCcs, out float4 chRes, out float traceVar,
    out float lam2, out float maxStep)
{
    minC = 255u; maxC = 0u; gxE = 0.0; gyE = 0.0; maxStep = 0.0;
    float4 sumAll = 0.0, prevRow = 0.0, sumSq = 0.0;
#if !defined(ASTC6_FAST_ONLY)
    uint2 prevRowLum = 0u; uint prevColLum = 0u;
#endif
    float c01=0, c02=0, c03=0, c12=0, c13=0, c23=0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 prevCol = 0.0, rowSum = 0.0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint4 pu = LoadPxRgba(origin, last, x, y);
            minC = min(minC, pu); maxC = max(maxC, pu);
#if !defined(ASTC6_FAST_ONLY)
            uint lum = (pu.r + pu.g + pu.b + pu.a) >> 2u;
#endif
            float4 fp = (float4)pu;
            sumAll += fp; rowSum += fp;
            sumSq += fp * fp;
            c01 += fp.x * fp.y; c02 += fp.x * fp.z; c03 += fp.x * fp.w;
            c12 += fp.y * fp.z; c13 += fp.y * fp.w; c23 += fp.z * fp.w;
            if (x > 0u)
            {
#if !defined(ASTC6_FAST_ONLY)
                gxE += (float)abs((int)lum - (int)prevColLum);
#endif
                float4 df = abs(fp - prevCol);
                maxStep = max(maxStep, max(max(df.x, df.y), max(df.z, df.w)));
            }
#if !defined(ASTC6_FAST_ONLY)
            if (y > 0u)
            {
                uint upLum = (x < 4u) ? ((prevRowLum.x >> (x * 8u)) & 255u) : ((prevRowLum.y >> ((x - 4u) * 8u)) & 255u);
                gyE += (float)abs((int)lum - (int)upLum);
            }
            uint sh = (x & 3u) * 8u;
            uint msk = ~(255u << sh);
            if (x < 4u) prevRowLum.x = (prevRowLum.x & msk) | (lum << sh);
            else        prevRowLum.y = (prevRowLum.y & msk) | (lum << sh);
            prevColLum = lum;
#endif
            prevCol = fp;
        }
        if (y > 0u)
        {
            float4 rm = abs(rowSum - prevRow) * (1.0 / 6.0);
            maxStep = max(maxStep, max(max(rm.x, rm.y), max(rm.z, rm.w)));
        }
        prevRow = rowSum;
    }
    meanAll = sumAll * (1.0 / 36.0);
    e0 = (float4)minC; e1 = (float4)maxC; ax = float4(1.0, 0.0, 0.0, 0.0); bestCcs = 0u; chRes = 0.0; traceVar = 0.0; lam2 = 0.0;
    bool hasAlpha = (minC.a < 255u);
    float4 mask = hasAlpha ? float4(1, 1, 1, 1) : float4(1, 1, 1, 0);
    if (!all(minC == maxC))
    {
        float4 dDiag = max(0.0, sumSq - sumAll * meanAll) * mask;
        float s01 = (c01 - sumAll.x * meanAll.y), s02 = (c02 - sumAll.x * meanAll.z), s03 = (c03 - sumAll.x * meanAll.w) * mask.w;
        float s12 = (c12 - sumAll.y * meanAll.z), s13 = (c13 - sumAll.y * meanAll.w) * mask.w, s23 = (c23 - sumAll.z * meanAll.w) * mask.w;
        traceVar = dDiag.x + dDiag.y + dDiag.z + dDiag.w;
        float4 cR = float4(dDiag.x, s01, s02, s03), cG = float4(s01, dDiag.y, s12, s13);
        float4 cB = float4(s02, s12, dDiag.z, s23), cA = float4(s03, s13, s23, dDiag.w);
        ax = ((float4)(maxC - minC) + 1e-4) * mask;
        ax *= rsqrt(max(dot(ax, ax), 1e-12));
#if defined(ASTC6_FAST_ONLY)
        const uint pcaIters = 2u;
#else
        const uint pcaIters = 4u;
#endif
        [loop] for (uint it = 0u; it < pcaIters; ++it)
        {
            float4 nv = float4(dot(cR, ax), dot(cG, ax), dot(cB, ax), dot(cA, ax));
            float lq = dot(nv, nv);
            if (lq > 1e-12) ax = nv * rsqrt(lq);
        }
        ax *= mask;
        float4 projC = float4(dot(cR, ax), dot(cG, ax), dot(cB, ax), dot(cA, ax));
        float lam = max(dot(ax, projC), 1e-4);
        lam2 = max(0.0, traceVar - lam);
        chRes = max(0.0, dDiag - (projC * projC) / lam);
        if (!hasAlpha) chRes.a = -1.0;
        bestCcs = 0u;
        if (chRes.g > chRes.r) bestCcs = 1u;
        if (chRes.b > PickF4(chRes, bestCcs)) bestCcs = 2u;
        if (hasAlpha && chRes.a > PickF4(chRes, bestCcs)) bestCcs = 3u;

        float4 bmin = (float4)minC, bmax = (float4)maxC;
        float4 blo = (ax >= 0.0) ? bmin : bmax, bhi = (ax >= 0.0) ? bmax : bmin;
        e0 = clamp(meanAll + ax * dot((blo - meanAll) * mask, ax), 0.0, 255.0);
        e1 = clamp(meanAll + ax * dot((bhi - meanAll) * mask, ax), 0.0, 255.0);
        if (!hasAlpha) { e0.a = 255.0; e1.a = 255.0; }
    }
}

void StatsPcaRgbaBbox6_Fast16(
    uint2 origin, uint2 last, out uint4 minC, out uint4 maxC,
    out float4 ax, out float4 meanAll,
    out uint bestCcs, out float4 chRes, out float traceVar,
    out float lam2, out float maxStep, out bool is63, out bool isNear2C)
{
    minC = 255u; maxC = 0u; maxStep = 0.0; is63 = true;
    float4 sumAll = 0.0, sumSq = 0.0;
    float c01 = 0, c02 = 0, c03 = 0, c12 = 0, c13 = 0, c23 = 0;
    uint4 prevRowPk = 0u;
    float gxE = 0.0, gyE = 0.0;
    uint c0Pk = 0u, c1Pk = 0u, nCl16 = 0u;
    [loop] for (uint yi = 0u; yi < 4u; ++yi)
    {
        uint y = (yi == 0u) ? 0u : ((yi == 3u) ? 5u : (yi + 1u));
        float4 prevCol = 0.0;
        [loop] for (uint xi = 0u; xi < 4u; ++xi)
        {
            uint x = (xi == 0u) ? 0u : ((xi == 3u) ? 5u : (xi + 1u));
            uint4 pu = LoadPxRgba(origin, last, x, y);
            minC = min(minC, pu); maxC = max(maxC, pu);
            float4 fp = (float4)pu;
            sumAll += fp;
            sumSq += fp * fp;
            c01 += fp.x * fp.y; c02 += fp.x * fp.z; c03 += fp.x * fp.w;
            c12 += fp.y * fp.z; c13 += fp.y * fp.w; c23 += fp.z * fp.w;
            if (xi > 0u)
            {
                float4 df = abs(fp - prevCol);
                float dMax = max(max(df.x, df.y), max(df.z, df.w));
                maxStep = max(maxStep, dMax);
                gxE += df.x + df.y + df.z + df.w;
            }
            if (yi > 0u)
            {
                float4 up = (float4)UnpackU4Bytes(PickU4(prevRowPk, xi));
                float4 dv = abs(fp - up);
                float dMax = max(max(dv.x, dv.y), max(dv.z, dv.w));
                maxStep = max(maxStep, dMax);
                gyE += dv.x + dv.y + dv.z + dv.w;
            }
            uint pk = PackU4Bytes(pu);
            if (nCl16 == 0u) { c0Pk = pk; nCl16 = 1u; }
            else if (nCl16 <= 2u)
            {
                int4 dc0 = abs((int4)pu - (int4)UnpackU4Bytes(c0Pk));
                if (max(max(dc0.x, dc0.y), max(dc0.z, dc0.w)) > 16)
                {
                    if (nCl16 == 1u) { c1Pk = pk; nCl16 = 2u; }
                    else
                    {
                        int4 dc1 = abs((int4)pu - (int4)UnpackU4Bytes(c1Pk));
                        if (max(max(dc1.x, dc1.y), max(dc1.z, dc1.w)) > 16) nCl16 = 3u;
                    }
                }
            }
            if (xi == 0u) prevRowPk.x = pk;
            else if (xi == 1u) prevRowPk.y = pk;
            else if (xi == 2u) prevRowPk.z = pk;
            else prevRowPk.w = pk;
            prevCol = fp;
        }
    }
    is63 = (gxE >= gyE);
    isNear2C = (nCl16 <= 2u);
    meanAll = sumAll * (1.0 / 16.0);
    ax = float4(1.0, 0.0, 0.0, 0.0);
    bestCcs = 0u; chRes = 0.0; traceVar = 0.0; lam2 = 0.0;
    if (!all(minC == maxC))
    {
        float4 dDiag = max(0.0, sumSq - sumAll * meanAll);
        float s01 = (c01 - sumAll.x * meanAll.y), s02 = (c02 - sumAll.x * meanAll.z), s03 = (c03 - sumAll.x * meanAll.w);
        float s12 = (c12 - sumAll.y * meanAll.z), s13 = (c13 - sumAll.y * meanAll.w), s23 = (c23 - sumAll.z * meanAll.w);
        traceVar = dDiag.x + dDiag.y + dDiag.z + dDiag.w;
        float4 cR = float4(dDiag.x, s01, s02, s03), cG = float4(s01, dDiag.y, s12, s13);
        float4 cB = float4(s02, s12, dDiag.z, s23), cA4 = float4(s03, s13, s23, dDiag.w);
        ax = (float4)(maxC - minC) + 1e-4;
        ax *= rsqrt(max(dot(ax, ax), 1e-12));
        float4 nv = float4(dot(cR, ax), dot(cG, ax), dot(cB, ax), dot(cA4, ax));
        float lq = dot(nv, nv);
        if (lq > 1e-12) ax = nv * rsqrt(lq);
        float4 projC = float4(dot(cR, ax), dot(cG, ax), dot(cB, ax), dot(cA4, ax));
        float lam = max(dot(ax, projC), 1e-4);
        lam2 = max(0.0, traceVar - lam) * (36.0 / 16.0);
        chRes = max(0.0, dDiag - (projC * projC) / lam);
        bestCcs = 0u;
        if (chRes.g > chRes.r) bestCcs = 1u;
        if (chRes.b > PickF4(chRes, bestCcs)) bestCcs = 2u;
        if (chRes.a > PickF4(chRes, bestCcs)) bestCcs = 3u;
    }
}

void StatsPcaRgbaBbox6_FastOnly(
    uint2 origin, uint2 last, out uint4 minC, out uint4 maxC,
    out float4 ax, out float4 meanAll, out float lam2, out float maxStep,
    out bool is63, out bool isNear2C, out bool use65)
{
    minC = 255u; maxC = 0u; maxStep = 0.0; is63 = true; use65 = false;
    float4 sumAll = 0.0, sumSq = 0.0;
    float c01 = 0, c02 = 0, c03 = 0, c12 = 0, c13 = 0, c23 = 0;
    uint4 prevRowPk = 0u;
    float gxE = 0.0, gyE = 0.0;
    float4 prevCol = 0.0;
    uint pkA = 0u, pkB = 0u, st2C = 0u, nExtA = 0u;
    [loop] for (uint k = 0u; k < 16u; ++k)
    {
        uint xi = k & 3u;
        uint yi = k >> 2u;
        uint x = (xi == 0u) ? 0u : ((xi == 3u) ? 5u : (xi + 1u));
        uint y = (yi == 0u) ? 0u : ((yi == 3u) ? 5u : (yi + 1u));
        float4 raw = _AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), _AstcMipLevel));
#if defined(ASTC6_SRGB)
        float4 fp = float4(ToSrgbFast255Tile6(raw.rgb), raw.a * 255.0);
#else
        float4 fp = raw * 255.0;
#endif
        uint4 pu = (uint4)floor(fp + 0.5);
        if (pu.a <= 8u || pu.a >= 247u) ++nExtA;
        minC = min(minC, pu); maxC = max(maxC, pu);
        sumAll += fp;
        sumSq += fp * fp;
        c01 += fp.x * fp.y; c02 += fp.x * fp.z; c03 += fp.x * fp.w;
        c12 += fp.y * fp.z; c13 += fp.y * fp.w; c23 += fp.z * fp.w;
        if (xi > 0u)
        {
            float4 df = abs(fp - prevCol);
            float dMax = max(max(df.x, df.y), max(df.z, df.w));
            maxStep = max(maxStep, dMax);
            gxE += df.x + df.y + df.z + df.w;
        }
        if (yi > 0u)
        {
            float4 up = (float4)UnpackU4Bytes(PickU4(prevRowPk, xi));
            float4 dv = abs(fp - up);
            float dMax = max(max(dv.x, dv.y), max(dv.z, dv.w));
            maxStep = max(maxStep, dMax);
            gyE += dv.x + dv.y + dv.z + dv.w;
        }
        uint pk = PackU4Bytes(pu);
        if (k == 0u)
        {
            pkA = pk;
        }
        else if (st2C < 2u)
        {
            int4 dA = abs((int4)pu - (int4)UnpackU4Bytes(pkA));
            if (max(max(dA.r, dA.g), max(dA.b, dA.a)) > 12)
            {
                if (st2C == 0u) { pkB = pk; st2C = 1u; }
                else
                {
                    int4 dB = abs((int4)pu - (int4)UnpackU4Bytes(pkB));
                    if (max(max(dB.r, dB.g), max(dB.b, dB.a)) > 12) st2C = 2u;
                }
            }
        }
        if (xi == 0u) prevRowPk.x = pk;
        else if (xi == 1u) prevRowPk.y = pk;
        else if (xi == 2u) prevRowPk.z = pk;
        else prevRowPk.w = pk;
        prevCol = fp;
    }
    isNear2C = (st2C < 2u);
    is63 = (gxE >= gyE);
    use65 = (nExtA >= 11u) && (minC.a <= 8u) && (maxC.a >= 247u) && (min(gxE, gyE) > 0.35 * max(max(gxE, gyE), 1e-4));
    meanAll = sumAll * (1.0 / 16.0);
    ax = float4(1.0, 0.0, 0.0, 0.0);
    lam2 = 0.0;
    if (!all(minC == maxC))
    {
        float4 dDiag = max(0.0, sumSq - sumAll * meanAll);
        float s01 = (c01 - sumAll.x * meanAll.y), s02 = (c02 - sumAll.x * meanAll.z), s03 = (c03 - sumAll.x * meanAll.w);
        float s12 = (c12 - sumAll.y * meanAll.z), s13 = (c13 - sumAll.y * meanAll.w), s23 = (c23 - sumAll.z * meanAll.w);
        float traceVar = dDiag.x + dDiag.y + dDiag.z + dDiag.w;
        float4 cR = float4(dDiag.x, s01, s02, s03), cG = float4(s01, dDiag.y, s12, s13);
        float4 cB = float4(s02, s12, dDiag.z, s23), cA4 = float4(s03, s13, s23, dDiag.w);
        ax = (float4)(maxC - minC) + 1e-4;
        ax *= rsqrt(max(dot(ax, ax), 1e-12));
        float4 nv = float4(dot(cR, ax), dot(cG, ax), dot(cB, ax), dot(cA4, ax));
        float lq = dot(nv, nv);
        if (lq > 1e-12) ax = nv * rsqrt(lq);
        float4 projC = float4(dot(cR, ax), dot(cG, ax), dot(cB, ax), dot(cA4, ax));
        float lam = max(dot(ax, projC), 1e-4);
        lam2 = max(0.0, traceVar - lam) * (36.0 / 16.0);
    }
}

void StatsPcaNormBbox6_Fast(
    uint2 origin, uint2 last, out uint2 minLA, out uint2 maxLA,
    out float2 ax, out float2 meanAll, out float lam2, out float maxStep,
    out uint is2ColorU, out uint firstPk, out uint secondPk, out uint2 m2)
{
    float2 minF = 1.0, maxF = 0.0;
    float2 sumAll = 0.0;
    float c00 = 0.0, c01 = 0.0, c11 = 0.0;
    float maxStepF = 0.0, prevLum0 = 0.0, prevLum3 = 0.0;
    firstPk = 0u; secondPk = 0u; uint hasSecond = 0u; is2ColorU = 1u; m2 = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float2 prevCol = 0.0;
        [unroll] for (uint x = 0u; x < 6u; ++x)
        {
            float2 fp = saturate(_AstcSourceTex.Load(int3(min(origin + uint2(x, y), last), _AstcMipLevel)).rg).yx;
            minF = min(minF, fp); maxF = max(maxF, fp);
            sumAll += fp;
            c00 += fp.x * fp.x; c01 += fp.x * fp.y; c11 += fp.y * fp.y;
            uint2 pu = (uint2)floor(fp * 255.0 + 0.5);
            uint pk = pu.x | (pu.y << 8u);
            uint idx = y * 6u + x;
            if (idx == 0u)
            {
                firstPk = pk;
            }
            else if (pk != firstPk)
            {
                if (hasSecond == 0u) { secondPk = pk; hasSecond = 1u; }
                if (pk == secondPk) { if (idx < 32u) m2.x |= (1u << idx); else m2.y |= (1u << (idx - 32u)); }
                else { is2ColorU = 0u; }
            }
            if (x > 0u)
            {
                float2 df = abs(fp - prevCol);
                maxStepF = max(maxStepF, max(df.x, df.y));
            }
            if (x == 1u) { if (y > 0u) maxStepF = max(maxStepF, abs(fp.x - prevLum0)); prevLum0 = fp.x; }
            if (x == 4u) { if (y > 0u) maxStepF = max(maxStepF, abs(fp.y - prevLum3)); prevLum3 = fp.y; }
            prevCol = fp;
        }
    }
    minLA = (uint2)floor(minF * 255.0 + 0.5);
    maxLA = (uint2)floor(maxF * 255.0 + 0.5);
    sumAll *= 255.0;
    c00 *= (255.0 * 255.0); c01 *= (255.0 * 255.0); c11 *= (255.0 * 255.0);
    maxStep = maxStepF * 255.0;
    meanAll = sumAll * (1.0 / 36.0);
    float s00 = max(0.0, c00 - sumAll.x * meanAll.x);
    float s01 = c01 - sumAll.x * meanAll.y;
    float s11 = max(0.0, c11 - sumAll.y * meanAll.y);
    float disc = sqrt(max(0.0, (s00 - s11) * (s00 - s11) + 4.0 * s01 * s01));
    lam2 = max(0.0, 0.5 * ((s00 + s11) - disc));
    if (s00 >= s11) { float d = s00 - s11; ax = (abs(s01) > 1e-6) ? float2(d + disc, 2.0 * s01) : float2(1.0, 0.0); }
    else            { float d = s11 - s00; ax = (abs(s01) > 1e-6) ? float2(2.0 * s01, d + disc) : float2(0.0, 1.0); }
    ax *= rsqrt(max(dot(ax, ax), 1e-12));
}

void StatsPcaNormBbox6(
    uint2 origin, uint2 last, out uint2 minLA, out uint2 maxLA,
    out float2 e0, out float2 e1, out float2 ax, out float2 meanAll,
    out float gxE, out float gyE, out float lam2, out float maxStep,
    out bool is2Color, out uint firstPk, out uint secondPk, out uint2 m2)
{
    minLA = 255u; maxLA = 0u; gxE = 0.0; gyE = 0.0; maxStep = 0.0;
    firstPk = 0u; secondPk = 0u; bool hasSecond = false; is2Color = true; m2 = 0u;
    float2 sumAll = 0.0, prevRow = 0.0;
    float c00 = 0.0, c01 = 0.0, c11 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float2 prevCol = 0.0, rowSum = 0.0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint2 pu = LoadPxNorm(origin, last, x, y);
            minLA = min(minLA, pu); maxLA = max(maxLA, pu);
            uint pk = (pu.x & 255u) | ((pu.y & 255u) << 8u);
            uint idx = y * 6u + x;
            if (idx == 0u) { firstPk = pk; }
            else if (pk != firstPk)
            {
                if (!hasSecond) { secondPk = pk; hasSecond = true; }
                if (pk == secondPk) { if (idx < 32u) m2.x |= (1u << idx); else m2.y |= (1u << (idx - 32u)); }
                else { is2Color = false; }
            }
            float2 fp = (float2)pu;
            sumAll += fp; rowSum += fp;
            c00 += fp.x * fp.x; c01 += fp.x * fp.y; c11 += fp.y * fp.y;
            if (x > 0u)
            {
                float2 df = abs(fp - prevCol);
                gxE += dot(df, 1.0);
                maxStep = max(maxStep, max(df.x, df.y));
            }
            prevCol = fp;
        }
        if (y > 0u)
        {
            float2 dr = abs(rowSum - prevRow);
            gyE += dot(dr, 1.0);
            float2 rm = dr * (1.0 / 6.0);
            maxStep = max(maxStep, max(rm.x, rm.y));
        }
        prevRow = rowSum;
    }
    meanAll = sumAll * (1.0 / 36.0);
    float s00 = max(0.0, c00 - sumAll.x * meanAll.x);
    float s01 = c01 - sumAll.x * meanAll.y;
    float s11 = max(0.0, c11 - sumAll.y * meanAll.y);
    float disc = sqrt(max(0.0, (s00 - s11) * (s00 - s11) + 4.0 * s01 * s01));
    lam2 = max(0.0, 0.5 * ((s00 + s11) - disc));
    if (s00 >= s11) { float d = s00 - s11; ax = (abs(s01) > 1e-6) ? float2(d + disc, 2.0 * s01) : float2(1.0, 0.0); }
    else            { float d = s11 - s00; ax = (abs(s01) > 1e-6) ? float2(2.0 * s01, d + disc) : float2(0.0, 1.0); }
    ax *= rsqrt(max(dot(ax, ax), 1e-12));
    float2 c0 = float2(minLA), c1 = float2(maxLA);
    float2 boxLo = (ax.x * ax.y >= 0.0) ? c0 : float2(c0.x, c1.y);
    float2 boxHi = (ax.x * ax.y >= 0.0) ? c1 : float2(c1.x, c0.y);
    e0 = clamp(meanAll + ax * dot(boxLo - meanAll, ax), 0.0, 255.0);
    e1 = clamp(meanAll + ax * dot(boxHi - meanAll, ax), 0.0, 255.0);
}

// ---------- Partition tables & screening ----------

#if defined(ASTC6_USE_HV2P)
static const uint3 kPart2HV6[10] = {
    uint3(  16u, 0x41041041u, 0x0u), uint3(  62u, 0xffffffc0u, 0xfu), uint3(  19u, 0x3cf3cf3cu, 0xfu), uint3(  78u, 0xfffff000u, 0xfu),
    uint3(  67u, 0x38e38e38u, 0xeu), uint3( 132u, 0x0003ffffu, 0x0u), uint3(  28u, 0x30c30c30u, 0xcu), uint3( 136u, 0xff000000u, 0xfu),
    uint3(  51u, 0x20820820u, 0x8u), uint3(  60u, 0xc0000000u, 0xfu)
};
#endif

#if defined(ASTC6_USE_P2)
static const uint3 kPart2Table6[64] = {
    uint3( 136u, 0xff000000u, 0xfu), uint3( 132u, 0x0003ffffu, 0x0u), uint3(  19u, 0x3cf3cf3cu, 0xfu), uint3(  67u, 0x38e38e38u, 0xeu),
    uint3(  78u, 0xfffff000u, 0xfu), uint3(  62u, 0xffffffc0u, 0xfu), uint3(  28u, 0x30c30c30u, 0xcu), uint3(  60u, 0xc0000000u, 0xfu),
    uint3( 993u, 0x0083efffu, 0x0u), uint3(  51u, 0x20820820u, 0x8u), uint3(  16u, 0x41041041u, 0x0u), uint3(  17u, 0x001fffffu, 0x0u),
    uint3( 697u, 0x30fbffffu, 0x0u), uint3( 684u, 0x3cf3efffu, 0xeu), uint3( 475u, 0x00001fffu, 0x0u), uint3( 758u, 0x0001ffffu, 0x0u),
    uint3( 593u, 0x00030e3cu, 0x0u), uint3( 198u, 0x38fbffffu, 0x8u), uint3(  10u, 0x38f3cf3eu, 0xeu), uint3( 232u, 0xfffff0c1u, 0xfu),
    uint3(1006u, 0xffff0000u, 0xfu), uint3( 116u, 0xcf1c3040u, 0x7u), uint3( 191u, 0x30e38f3cu, 0xcu), uint3( 533u, 0x30e3cf3eu, 0xcu),
    uint3( 220u, 0xf8000000u, 0xfu), uint3(  43u, 0x20c38f3eu, 0x0u), uint3( 470u, 0x00000f3fu, 0x0u), uint3( 534u, 0x30c38e38u, 0xcu),
    uint3( 578u, 0xc1000fffu, 0x0u), uint3(1016u, 0xffc00000u, 0xfu), uint3( 639u, 0xc30c30c7u, 0x0u), uint3( 374u, 0x007fffffu, 0x0u),
    uint3( 601u, 0x00020f3fu, 0x0u), uint3( 178u, 0x00000fbfu, 0x0u), uint3( 499u, 0xc71c70c3u, 0x1u), uint3( 572u, 0x00830f3eu, 0x0u),
    uint3( 210u, 0x3cfbffffu, 0xeu), uint3( 999u, 0xc3041000u, 0x0u), uint3( 281u, 0x38e38e3cu, 0xeu), uint3(  50u, 0xfce20000u, 0xfu),
    uint3( 596u, 0xffffcc00u, 0xfu), uint3( 240u, 0xff7cf1c3u, 0xfu), uint3( 476u, 0xcf3c71c3u, 0x7u), uint3( 207u, 0x00ffffdfu, 0x0u),
    uint3( 799u, 0xc71c71cfu, 0x1u), uint3( 583u, 0xcf3cf3dfu, 0x3u), uint3( 363u, 0x0c30c30cu, 0x3u), uint3( 402u, 0x0000083fu, 0x0u),
    uint3( 726u, 0x433fffffu, 0x0u), uint3( 646u, 0x000001ffu, 0x0u), uint3( 740u, 0xfff30000u, 0xfu), uint3( 625u, 0x00020c30u, 0x0u),
    uint3(   2u, 0xc31c73cfu, 0x0u), uint3( 273u, 0x00820c38u, 0x0u), uint3( 842u, 0x007fffcfu, 0x0u), uint3( 594u, 0xfff20000u, 0xfu),
    uint3( 876u, 0x00fbfffcu, 0x0u), uint3( 361u, 0xfffb8c00u, 0xfu), uint3( 103u, 0x18618618u, 0x6u), uint3( 129u, 0xcf3df7dfu, 0x3u),
    uint3(  69u, 0xc77fffffu, 0x0u), uint3(  24u, 0xdf7cf3cfu, 0x7u), uint3(  73u, 0x30e3effcu, 0x8u), uint3(  66u, 0xdf7df3cfu, 0x7u)
};
#endif

#if defined(ASTC6_USE_P3)
static const uint4 kPart3Table6[16] = {
    uint4( 358u, 0x05005005u, 0xa0aa02a0u, 0xaau), uint4( 288u, 0x00555555u, 0xaaaa0000u, 0xaau),
    uint4( 396u, 0x00aaa555u, 0x00000000u, 0x00u), uint4( 482u, 0xaaaaaaaau, 0x0000555au, 0x00u),
    uint4( 474u, 0x2aaa5555u, 0x00000000u, 0x00u), uint4( 922u, 0x55555555u, 0xaaaaa000u, 0xaau),
    uint4( 247u, 0x55aaaaaau, 0x50550550u, 0x05u), uint4( 156u, 0xaa955555u, 0x0000aaaau, 0x00u),
    uint4( 276u, 0x55555555u, 0xa00a0055u, 0x00u), uint4(  19u, 0x2a52a52au, 0xa52a52a5u, 0x52u),
    uint4( 460u, 0x15015055u, 0xa02a0050u, 0x0au), uint4(  15u, 0x50950950u, 0x09509509u, 0x95u),
    uint4( 293u, 0x00000000u, 0x5aa5a950u, 0xaau), uint4( 166u, 0x55555000u, 0xaaaa5555u, 0xaau),
    uint4( 825u, 0x29055555u, 0xa02a02a0u, 0x02u), uint4( 365u, 0x5a55a000u, 0xa55a55a5u, 0x55u)
};
uint GetPart3Bit6(uint4 p3e, uint idx)
{
    uint w = (idx < 16u) ? p3e.y : ((idx < 32u) ? p3e.z : p3e.w);
    return (w >> ((idx & 15u) * 2u)) & 3u;
}
#endif

uint GetPart2Bit6(uint3 p2e, uint idx)
{
    return (idx < 32u) ? ((p2e.y >> idx) & 1u) : ((p2e.z >> (idx - 32u)) & 1u);
}

#if defined(ASTC6_USE_HV2P) || defined(ASTC6_USE_P2)
uint2 ComputePcaSignMaskTile6(uint2 origin, uint2 last, float4 meanAll, float4 axis)
{
    float mp = dot(meanAll, axis);
    uint lo = 0u, hi = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_NORM)
            float v = dot((float2)LoadPxNorm(origin, last, x, y), axis.xy);
#elif defined(ASTC6_RGBA)
            float v = dot((float4)LoadPxRgba(origin, last, x, y), axis);
#else
            float v = dot((float3)LoadPxRgb(origin, last, x, y), axis.rgb);
#endif
            if (v >= mp)
            {
                uint idx = y * 6u + x;
                if (idx < 32u) lo |= (1u << idx); else hi |= (1u << (idx - 32u));
            }
        }
    }
    return uint2(lo, hi);
}
#endif

#if defined(ASTC6_USE_HV2P)
uint ScreenPart2HVExact6(uint2 origin, uint2 last, float4 meanAll, float4 mask)
{
#if defined(ASTC6_NORM)
    float2 tot = meanAll.xy * 36.0;
    float bestSc = -1.0;
    uint bestK = 0u;
    float2 accH = 0.0;
    float4 col01 = 0.0, col23 = 0.0;
    float2 col4 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float2 rowS = 0.0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float2 p = (float2)LoadPxNorm(origin, last, x, y);
            rowS += p;
            if      (x == 0u) col01.xy += p;
            else if (x == 1u) col01.zw += p;
            else if (x == 2u) col23.xy += p;
            else if (x == 3u) col23.zw += p;
            else if (x == 4u) col4     += p;
        }
        if (y < 5u)
        {
            accH += rowS;
            float2 remH = tot - accH;
            float n0 = (float)(6u * (y + 1u));
            float sc = dot(accH, accH) / n0 + dot(remH, remH) / (36.0 - n0);
            if (sc > bestSc) { bestSc = sc; bestK = 2u * y + 1u; }
        }
    }
    float2 accV = 0.0;
    [loop] for (uint x2 = 0u; x2 < 5u; ++x2)
    {
        float2 cs = (x2 == 0u) ? col01.xy : ((x2 == 1u) ? col01.zw : ((x2 == 2u) ? col23.xy : ((x2 == 3u) ? col23.zw : col4)));
        accV += cs;
        float2 remV = tot - accV;
        float n0 = (float)(6u * (x2 + 1u));
        float sc = dot(accV, accV) / n0 + dot(remV, remV) / (36.0 - n0);
        if (sc > bestSc) { bestSc = sc; bestK = 2u * x2; }
    }
    return bestK;
#else
    float4 tot = meanAll * 36.0 * mask;
    float bestSc = -1.0;
    uint bestK = 0u;
    float4 accH = 0.0;
    float4 c0 = 0.0, c1 = 0.0, c2 = 0.0, c3 = 0.0, c4 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rowS = 0.0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_RGBA)
            float4 p = (float4)LoadPxRgba(origin, last, x, y) * mask;
#else
            float4 p = float4((float3)LoadPxRgb(origin, last, x, y), 0.0);
#endif
            rowS += p;
            if      (x == 0u) c0 += p;
            else if (x == 1u) c1 += p;
            else if (x == 2u) c2 += p;
            else if (x == 3u) c3 += p;
            else if (x == 4u) c4 += p;
        }
        if (y < 5u)
        {
            accH += rowS;
            float4 remH = tot - accH;
            float n0 = (float)(6u * (y + 1u));
            float sc = dot(accH, accH) / n0 + dot(remH, remH) / (36.0 - n0);
            if (sc > bestSc) { bestSc = sc; bestK = 2u * y + 1u; }
        }
    }
    float4 accV = 0.0;
    [loop] for (uint x2 = 0u; x2 < 5u; ++x2)
    {
        float4 cs = (x2 == 0u) ? c0 : ((x2 == 1u) ? c1 : ((x2 == 2u) ? c2 : ((x2 == 3u) ? c3 : c4)));
        accV += cs;
        float4 remV = tot - accV;
        float n0 = (float)(6u * (x2 + 1u));
        float sc = dot(accV, accV) / n0 + dot(remV, remV) / (36.0 - n0);
        if (sc > bestSc) { bestSc = sc; bestK = 2u * x2; }
    }
    return bestK;
#endif
}

float HVBboxCost6(uint3 lo, uint3 hi, float n)
{
    float3 sp = (float3)(hi - lo);
    float mx = max(sp.r, max(sp.g, sp.b));
    float sq = dot(sp, sp);
    return (sq - mx * mx) * n + (mx * mx) * (n * 0.002);
}

uint ScreenPart2HVBbox6(uint2 origin, uint2 last)
{
    uint4 rLo03 = 0xFFFFFFu, rHi03 = 0u;
    uint2 rLo45 = 0xFFFFFFu, rHi45 = 0u;
    uint4 cLo03 = 0xFFFFFFu, cHi03 = 0u;
    uint2 cLo45 = 0xFFFFFFu, cHi45 = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint3 rowMin = 255u, rowMax = 0u;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint3 px = LoadPxRgb(origin, last, x, y);
            rowMin = min(rowMin, px);
            rowMax = max(rowMax, px);
            uint cLoPk = (x < 4u) ? PickU4(cLo03, x) : ((x == 4u) ? cLo45.x : cLo45.y);
            uint cHiPk = (x < 4u) ? PickU4(cHi03, x) : ((x == 4u) ? cHi45.x : cHi45.y);
            uint3 cMin = min(UnpackU3Bytes(cLoPk), px);
            uint3 cMax = max(UnpackU3Bytes(cHiPk), px);
            uint newLo = cMin.r | (cMin.g << 8u) | (cMin.b << 16u);
            uint newHi = cMax.r | (cMax.g << 8u) | (cMax.b << 16u);
            if (x < 4u) { SetU4(cLo03, x, newLo); SetU4(cHi03, x, newHi); }
            else if (x == 4u) { cLo45.x = newLo; cHi45.x = newHi; }
            else { cLo45.y = newLo; cHi45.y = newHi; }
        }
        uint rNewLo = rowMin.r | (rowMin.g << 8u) | (rowMin.b << 16u);
        uint rNewHi = rowMax.r | (rowMax.g << 8u) | (rowMax.b << 16u);
        if (y < 4u) { SetU4(rLo03, y, rNewLo); SetU4(rHi03, y, rNewHi); }
        else if (y == 4u) { rLo45.x = rNewLo; rHi45.x = rNewHi; }
        else { rLo45.y = rNewLo; rHi45.y = rNewHi; }
    }
    uint bestK = 0u;
    float bestCost = 1e30;
    [loop] for (uint cut = 0u; cut < 5u; ++cut)
    {
        uint3 rhLo0 = 255u, rhHi0 = 0u, rhLo1 = 255u, rhHi1 = 0u;
        uint3 cvLo0 = 255u, cvHi0 = 0u, cvLo1 = 255u, cvHi1 = 0u;
        [loop] for (uint j = 0u; j < 6u; ++j)
        {
            uint rPkLo = (j < 4u) ? PickU4(rLo03, j) : ((j == 4u) ? rLo45.x : rLo45.y);
            uint rPkHi = (j < 4u) ? PickU4(rHi03, j) : ((j == 4u) ? rHi45.x : rHi45.y);
            uint3 rLo = UnpackU3Bytes(rPkLo), rHi = UnpackU3Bytes(rPkHi);
            if (j <= cut) { rhLo0 = min(rhLo0, rLo); rhHi0 = max(rhHi0, rHi); }
            else          { rhLo1 = min(rhLo1, rLo); rhHi1 = max(rhHi1, rHi); }

            uint cPkLo = (j < 4u) ? PickU4(cLo03, j) : ((j == 4u) ? cLo45.x : cLo45.y);
            uint cPkHi = (j < 4u) ? PickU4(cHi03, j) : ((j == 4u) ? cHi45.x : cHi45.y);
            uint3 cLo = UnpackU3Bytes(cPkLo), cHi = UnpackU3Bytes(cPkHi);
            if (j <= cut) { cvLo0 = min(cvLo0, cLo); cvHi0 = max(cvHi0, cHi); }
            else          { cvLo1 = min(cvLo1, cLo); cvHi1 = max(cvHi1, cHi); }
        }
        float n0 = (float)(6u * (cut + 1u));
        float n1 = 36.0 - n0;
        float scH = HVBboxCost6(rhLo0, rhHi0, n0) + HVBboxCost6(rhLo1, rhHi1, n1);
        if (scH < bestCost) { bestCost = scH; bestK = 2u * cut + 1u; }
        float scV = HVBboxCost6(cvLo0, cvHi0, n0) + HVBboxCost6(cvLo1, cvHi1, n1);
        if (scV < bestCost) { bestCost = scV; bestK = 2u * cut; }
    }
    return bestK;
}

float HVBboxCostRgba6(uint4 lo, uint4 hi)
{
    uint4 sp = hi - lo;
    uint mx = max(max(sp.r, sp.g), max(sp.b, sp.a));
    uint sumOthers = (sp.r + sp.g + sp.b + sp.a) - mx;
    return (float)(sumOthers * sumOthers);
}

uint ScreenPart2HVBboxRgba6(uint2 origin, uint2 last)
{
    uint4 rLo03 = 0xFFFFFFFFu, rHi03 = 0u;
    uint2 rLo45 = 0xFFFFFFFFu, rHi45 = 0u;
    uint4 cLo03 = 0xFFFFFFFFu, cHi03 = 0u;
    uint2 cLo45 = 0xFFFFFFFFu, cHi45 = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint4 rowMin = 255u, rowMax = 0u;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint4 px = LoadPxRgba(origin, last, x, y);
            rowMin = min(rowMin, px);
            rowMax = max(rowMax, px);
            uint cLoPk = (x < 4u) ? PickU4(cLo03, x) : ((x == 4u) ? cLo45.x : cLo45.y);
            uint cHiPk = (x < 4u) ? PickU4(cHi03, x) : ((x == 4u) ? cHi45.x : cHi45.y);
            uint4 cMin = min(UnpackU4Bytes(cLoPk), px);
            uint4 cMax = max(UnpackU4Bytes(cHiPk), px);
            uint newLo = PackU4Bytes(cMin);
            uint newHi = PackU4Bytes(cMax);
            if (x < 4u) { SetU4(cLo03, x, newLo); SetU4(cHi03, x, newHi); }
            else if (x == 4u) { cLo45.x = newLo; cHi45.x = newHi; }
            else { cLo45.y = newLo; cHi45.y = newHi; }
        }
        uint rNewLo = PackU4Bytes(rowMin);
        uint rNewHi = PackU4Bytes(rowMax);
        if (y < 4u) { SetU4(rLo03, y, rNewLo); SetU4(rHi03, y, rNewHi); }
        else if (y == 4u) { rLo45.x = rNewLo; rHi45.x = rNewHi; }
        else { rLo45.y = rNewLo; rHi45.y = rNewHi; }
    }
    uint bestK = 0u;
    float bestCost = 1e30;
    [loop] for (uint cut = 0u; cut < 5u; ++cut)
    {
        uint4 rhLo0 = 255u, rhHi0 = 0u, rhLo1 = 255u, rhHi1 = 0u;
        uint4 cvLo0 = 255u, cvHi0 = 0u, cvLo1 = 255u, cvHi1 = 0u;
        [loop] for (uint j = 0u; j < 6u; ++j)
        {
            uint rPkLo = (j < 4u) ? PickU4(rLo03, j) : ((j == 4u) ? rLo45.x : rLo45.y);
            uint rPkHi = (j < 4u) ? PickU4(rHi03, j) : ((j == 4u) ? rHi45.x : rHi45.y);
            uint4 rLo = UnpackU4Bytes(rPkLo), rHi = UnpackU4Bytes(rPkHi);
            if (j <= cut) { rhLo0 = min(rhLo0, rLo); rhHi0 = max(rhHi0, rHi); }
            else          { rhLo1 = min(rhLo1, rLo); rhHi1 = max(rhHi1, rHi); }

            uint cPkLo = (j < 4u) ? PickU4(cLo03, j) : ((j == 4u) ? cLo45.x : cLo45.y);
            uint cPkHi = (j < 4u) ? PickU4(cHi03, j) : ((j == 4u) ? cHi45.x : cHi45.y);
            uint4 cLo = UnpackU4Bytes(cPkLo), cHi = UnpackU4Bytes(cPkHi);
            if (j <= cut) { cvLo0 = min(cvLo0, cLo); cvHi0 = max(cvHi0, cHi); }
            else          { cvLo1 = min(cvLo1, cLo); cvHi1 = max(cvHi1, cHi); }
        }
        float n0 = (float)(6u * (cut + 1u));
        float n1 = 36.0 - n0;
        float scH = n0 * HVBboxCostRgba6(rhLo0, rhHi0) + n1 * HVBboxCostRgba6(rhLo1, rhHi1);
        if (scH < bestCost) { bestCost = scH; bestK = 2u * cut + 1u; }
        float scV = n0 * HVBboxCostRgba6(cvLo0, cvHi0) + n1 * HVBboxCostRgba6(cvLo1, cvHi1);
        if (scV < bestCost) { bestCost = scV; bestK = 2u * cut; }
    }
    return bestK;
}
#endif

#if defined(ASTC6_USE_P2)
uint4 ScreenPart2TableTile6(uint2 origin, uint2 last, float4 meanAll, float4 axis, uint searchCnt)
{
    uint2 pcaMask = ComputePcaSignMaskTile6(origin, last, meanAll, axis);
    uint4 idx4 = uint4(0u, 1u, 2u, 3u);
    uint4 sc4 = 0u;
    [loop] for (uint i = 0u; i < searchCnt; ++i)
    {
        uint3 pe = kPart2Table6[i];
        uint diff = countbits(pe.y ^ pcaMask.x) + countbits((pe.z ^ pcaMask.y) & 0xFu);
        uint sc = max(diff, 36u - diff);
        if      (sc > sc4.x) { sc4 = uint4(sc, sc4.x, sc4.y, sc4.z); idx4 = uint4(i, idx4.x, idx4.y, idx4.z); }
        else if (sc > sc4.y) { sc4.yzw = uint3(sc, sc4.y, sc4.z);    idx4.yzw = uint3(i, idx4.y, idx4.z); }
        else if (sc > sc4.z) { sc4.zw = uint2(sc, sc4.z);            idx4.zw = uint2(i, idx4.z); }
        else if (sc > sc4.w) { sc4.w = sc;                           idx4.w = i; }
    }
    return idx4;
}
#endif

// ---------- Fused single-pass 1P directional & 6x6 projectors + LS refit ----------

void AccumLineRefit6Rgb(uint p0, uint p1, uint p2, uint p3, uint p4, uint p5,
                        uint4 w03, uint2 w45, uint validS,
                        inout float sw, inout float sw2, inout float3 sp, inout float3 swp)
{
    uint pk[6] = { p0, p1, p2, p3, p4, p5 };
    [loop] for (uint s = 0u; s < validS; ++s)
    {
        float wf = (float)PickFastRowW6(w03, w45, s) * (1.0 / 64.0);
        float3 fp = (float3)UnpackU3Bytes(pk[s]);
        sw += wf; sw2 += wf * wf; sp += fp; swp += fp * wf;
    }
}

void Project1P_Dir65Rgb(
    uint2 origin, uint2 last, bool is65, float3 e0, float3 proj, uint wq, uint bpr, out uint3 pr)
{
    pr = 0u;
    uint step = is65 ? 6u : 1u;
    [loop] for (uint lineIdx = 0u; lineIdx < 6u; ++lineIdx)
    {
        float4 g03 = 0.0; float g4 = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is65 ? lineIdx : s;
            uint sy = is65 ? s : lineIdx;
            float t = clamp(dot((float3)LoadPxRgb(origin, last, sx, sy) - e0, proj), -0.15, 1.15);
            g03 += t * kFastP5_6Lo[s];
            g4  += t * kFastP5_6Hi[s];
        }
        uint base = is65 ? lineIdx : (lineIdx * 5u);
        StoreBits3(pr, (base + 0u * step) * bpr, bpr, FastQuantRank(g03.x, wq));
        StoreBits3(pr, (base + 1u * step) * bpr, bpr, FastQuantRank(g03.y, wq));
        StoreBits3(pr, (base + 2u * step) * bpr, bpr, FastQuantRank(g03.z, wq));
        StoreBits3(pr, (base + 3u * step) * bpr, bpr, FastQuantRank(g03.w, wq));
        StoreBits3(pr, (base + 4u * step) * bpr, bpr, FastQuantRank(g4,    wq));
    }
}

void Project1P_Dir65Rgb_Fast(
    uint2 origin, uint2 last, bool is65, float3 e0, float3 proj, bool isQ8, out uint3 pr)
{
    pr = 0u;
    uint step = is65 ? 6u : 1u;
    uint bpr = isQ8 ? 3u : 2u;
    float scale = isQ8 ? 7.0 : 3.0;
    uint maxRk = isQ8 ? 7u : 3u;
    [loop] for (uint lineIdx = 0u; lineIdx < 6u; ++lineIdx)
    {
        float4 g03 = 0.0; float g4 = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is65 ? lineIdx : s;
            uint sy = is65 ? s : lineIdx;
            float t = clamp(dot((float3)LoadPxRgb(origin, last, sx, sy) - e0, proj), -0.15, 1.15);
            g03 += t * kFastP5_6Lo[s];
            g4  += t * kFastP5_6Hi[s];
        }
        uint base = is65 ? lineIdx : (lineIdx * 5u);
        StoreBits3(pr, (base + 0u * step) * bpr, bpr, min((uint)(saturate(g03.x) * scale + 0.5), maxRk));
        StoreBits3(pr, (base + 1u * step) * bpr, bpr, min((uint)(saturate(g03.y) * scale + 0.5), maxRk));
        StoreBits3(pr, (base + 2u * step) * bpr, bpr, min((uint)(saturate(g03.z) * scale + 0.5), maxRk));
        StoreBits3(pr, (base + 3u * step) * bpr, bpr, min((uint)(saturate(g03.w) * scale + 0.5), maxRk));
        StoreBits3(pr, (base + 4u * step) * bpr, bpr, min((uint)(saturate(g4)    * scale + 0.5), maxRk));
    }
}

void ProjectRefitDir65Rgb(
    uint2 origin, uint2 last, uint validW, uint validH, bool is65, uint wq, uint bpr,
    float3 e0, float3 e1, out uint3 pr, out float3 ne0, out float3 ne1, out LsStatsRgb st)
{
    float3 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, sp2 = 0.0, nTot = (float)(validW * validH);
    float3 sp = 0.0, swp = 0.0;
    uint validLine = is65 ? validW : validH;
    uint validS    = is65 ? validH : validW;
    uint step      = is65 ? 6u : 1u;
    [loop] for (uint lineIdx = 0u; lineIdx < 6u; ++lineIdx)
    {
        uint4 p03 = 0u; uint2 p45 = 0u;
        float4 g = 0.0; float g4 = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is65 ? lineIdx : s;
            uint sy = is65 ? s : lineIdx;
            uint3 px = LoadPxRgb(origin, last, sx, sy);
            uint pk = px.r | (px.g << 8u) | (px.b << 16u);
            if      (s == 0u) p03.x = pk;
            else if (s == 1u) p03.y = pk;
            else if (s == 2u) p03.z = pk;
            else if (s == 3u) p03.w = pk;
            else if (s == 4u) p45.x = pk;
            else              p45.y = pk;
            float t = clamp(dot((float3)px - e0, proj), -0.15, 1.15);
            g  += t * kFastP5_6Lo[s];
            g4 += t * kFastP5_6Hi[s];
        }
        uint4 r03 = uint4(FastQuantRank(g.x, wq), FastQuantRank(g.y, wq), FastQuantRank(g.z, wq), FastQuantRank(g.w, wq));
        uint  r4  = FastQuantRank(g4, wq);
        uint base = is65 ? lineIdx : (lineIdx * 5u);
        StoreBits3(pr, (base + 0u * step) * bpr, bpr, r03.x);
        StoreBits3(pr, (base + 1u * step) * bpr, bpr, r03.y);
        StoreBits3(pr, (base + 2u * step) * bpr, bpr, r03.z);
        StoreBits3(pr, (base + 3u * step) * bpr, bpr, r03.w);
        StoreBits3(pr, (base + 4u * step) * bpr, bpr, r4);
        if (lineIdx < validLine)
        {
            uint4 uq03 = uint4(FastUnquant(r03.x, wq), FastUnquant(r03.y, wq), FastUnquant(r03.z, wq), FastUnquant(r03.w, wq));
            uint  uq4  = FastUnquant(r4, wq);
            uint4 w03 = uint4(uq03.x, (uq03.x*3u+uq03.y*13u+8u)>>4u, (uq03.y*6u+uq03.z*10u+8u)>>4u, (uq03.z*9u+uq03.w*7u+8u)>>4u);
            uint2 w45 = uint2((uq03.w*12u+uq4*4u+8u)>>4u, uq4);
            [loop] for (uint s2 = 0u; s2 < validS; ++s2)
            {
                float wf = (float)PickFastRowW6(w03, w45, s2) * (1.0 / 64.0);
                uint pk = (s2 == 0u) ? p03.x : ((s2 == 1u) ? p03.y : ((s2 == 2u) ? p03.z : ((s2 == 3u) ? p03.w : ((s2 == 4u) ? p45.x : p45.y))));
                float3 dp = (float3)UnpackU3Bytes(pk) - e0;
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dot(dp, dp);
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit6x6Rgba(
    uint2 origin, uint2 last, uint validW, uint validH, bool hasAlpha, uint wq, uint bpr,
    float4 e0, float4 e1, out uint3 pr, out float4 ne0, out float4 ne1, out LsStatsRgba st)
{
    float4 mask = hasAlpha ? float4(1, 1, 1, 1) : float4(1, 1, 1, 0);
    float4 dv = (e1 - e0) * mask, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, nTot = (float)(validW * validH);
    float4 sp = 0.0, swp = 0.0, sp2 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float4 fp = (float4)LoadPxRgba(origin, last, x, y);
            float4 dp = fp - e0;
            uint rk = FastQuantRank(saturate(dot(dp * mask, proj)), wq);
            StoreBits3(pr, (y * 6u + x) * bpr, bpr, rk);
            if (x < validW && y < validH)
            {
                float wf = (float)FastUnquant(rk, wq) * (1.0 / 64.0);
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    if (!hasAlpha) { ne0.a = 255.0; ne1.a = 255.0; }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit6x6Norm(
    uint2 origin, uint2 last, uint validW, uint validH, uint wq, uint bpr,
    float2 e0, float2 e1, out uint3 pr, out float2 ne0, out float2 ne1)
{
    float2 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, nTot = (float)(validW * validH);
    float2 sp = 0.0, swp = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float2 fp = (float2)LoadPxNorm(origin, last, x, y);
            uint rk = FastQuantRank(saturate(dot(fp - e0, proj)), wq);
            StoreBits3(pr, (y * 6u + x) * bpr, bpr, rk);
            if (x < validW && y < validH)
            {
                float wf = (float)FastUnquant(rk, wq) * (1.0 / 64.0);
                sw += wf; sw2 += wf * wf; sp += fp; swp += fp * wf;
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float2 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp((sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

void ProjectRefit6x6Q2Rgb(
    uint2 origin, uint2 last, uint validW, uint validH,
    float3 e0, float3 e1, out uint2 pr, out float3 ne0, out float3 ne1, out LsStatsRgb st)
{
    float3 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float3 s0 = 0.0, s1 = 0.0; float n0 = 0.0, n1 = 0.0, sp2 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float3 dp = (float3)LoadPxRgb(origin, last, x, y) - e0;
            uint b = (dot(dp, proj) >= 0.5) ? 1u : 0u;
            StoreBit36(pr, y * 6u + x, b);
            if (x < validW && y < validH)
            {
                sp2 += dot(dp, dp);
                if (b == 0u) { s0 += dp; n0 += 1.0; }
                else         { s1 += dp; n1 += 1.0; }
            }
        }
    }
    ne0 = (n0 > 0.5) ? clamp(e0 + s0 / n0, 0.0, 255.0) : e0;
    ne1 = (n1 > 0.5) ? clamp(e0 + s1 / n1, 0.0, 255.0) : e1;
    st.sp2 = sp2; st.sp = s0 + s1; st.swp = s1; st.sw = n1; st.sw2 = n1;
}

void Project6x6Q4Rgb_FastRefit2C(
    uint2 origin, uint2 last, uint validW, uint validH, bool maybe2C,
    float3 e0, float3 e1, out uint3 pr, out float3 ne0, out float3 ne1,
    out uint is2Color, out uint firstPk, out uint secondPk, out uint2 m2)
{
    float3 dv = e1 - e0, prj = dv / max(dot(dv, dv), 1e-6);
    float3 prj3 = prj * 3.0;
    float bias3 = 0.5 - dot(e0, prj3);
    pr = 0u;
    m2 = 0u;
    float sw = 0.0, sw2 = 0.0, nTot = (float)(validW * validH);
    float3 sp = 0.0, swp = 0.0;
    firstPk = 0u; secondPk = 0u; uint nUniq = maybe2C ? 0u : 3u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint rowBits = 0u;
        uint row2C = 0u;
        uint py = min(origin.y + y, last.y);
        bool rowValid = (y < validH);
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float3 raw = saturate(_AstcSourceTex.Load(int3(min(origin.x + x, last.x), py, _AstcMipLevel)).rgb);
#if defined(ASTC6_SRGB)
            float3 fp = clamp((raw <= 0.0031308) ? (raw * 3294.6) : (269.025 * pow(max(raw, 1e-8), 5.0 / 12.0) - 14.025), 0.0, 255.0);
#else
            float3 fp = raw * 255.0;
#endif
            if (nUniq < 3u)
            {
                uint3 pu = (uint3)floor(fp + 0.5);
                fp = (float3)pu;
                uint pk = pu.r | (pu.g << 8u) | (pu.b << 16u);
                if (nUniq == 0u) { firstPk = pk; nUniq = 1u; }
                else if (pk != firstPk)
                {
                    if (nUniq == 1u) { secondPk = pk; nUniq = 2u; row2C |= 1u << x; }
                    else if (pk == secondPk) { row2C |= 1u << x; }
                    else { nUniq = 3u; }
                }
            }
            uint r = (uint)clamp(dot(fp, prj3) + bias3, 0.0, 3.0);
            rowBits |= r << (x * 2u);
            if (x < validW && rowValid)
            {
                float wf = (float)r;
                sw += wf; sw2 += wf * wf; sp += fp; swp += fp * wf;
            }
        }
        if      (y == 0u) pr.x |= rowBits;
        else if (y == 1u) pr.x |= rowBits << 12u;
        else if (y == 2u) { pr.x |= rowBits << 24u; pr.y |= rowBits >> 8u; }
        else if (y == 3u) pr.y |= rowBits << 4u;
        else if (y == 4u) pr.y |= rowBits << 16u;
        else              { pr.y |= rowBits << 28u; pr.z |= rowBits >> 4u; }
        uint sh2 = y * 6u;
        if (sh2 < 27u) m2.x |= row2C << sh2;
        else if (sh2 == 30u) { m2.x |= row2C << 30u; m2.y |= row2C >> 2u; }
    }
    is2Color = (nUniq == 2u) ? 1u : 0u;
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp((sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d * 3.0, 0.0, 255.0);
    }
}

void Project6x6Q4Rgb_FastRefitNo2C(
    uint2 origin, uint2 last,
    float3 e0, float3 e1, out uint3 pr, out float3 ne0, out float3 ne1)
{
    float3 dv = e1 - e0, prj = dv / max(dot(dv, dv), 1e-6);
    float3 prj3 = prj * 3.0;
    float bias3 = 0.5 - dot(e0, prj3);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0;
    float3 sp = 0.0, swp = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint rowBits = 0u;
        uint py = min(origin.y + y, last.y);
        [unroll] for (uint x = 0u; x < 6u; ++x)
        {
            float3 raw = _AstcSourceTex.Load(int3(min(origin.x + x, last.x), py, _AstcMipLevel)).rgb;
#if defined(ASTC6_SRGB)
            float3 fp = ToSrgbFast255Tile6(raw);
#else
            float3 fp = raw * 255.0;
#endif
            uint r = (uint)clamp(dot(fp, prj3) + bias3, 0.0, 3.0);
            rowBits |= r << (x * 2u);
            float wf = (float)r;
            sw += wf; sw2 += wf * wf; sp += fp; swp += fp * wf;
        }
        if      (y == 0u) pr.x |= rowBits;
        else if (y == 1u) pr.x |= rowBits << 12u;
        else if (y == 2u) { pr.x |= rowBits << 24u; pr.y |= rowBits >> 8u; }
        else if (y == 3u) pr.y |= rowBits << 4u;
        else if (y == 4u) pr.y |= rowBits << 16u;
        else              { pr.y |= rowBits << 28u; pr.z |= rowBits >> 4u; }
    }
    ne0 = e0; ne1 = e1;
    float dt = 36.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (36.0 * swp - sw * sp) / dt;
        ne0 = clamp((sp - d * sw) * (1.0 / 36.0), 0.0, 255.0);
        ne1 = clamp(ne0 + d * 3.0, 0.0, 255.0);
    }
}

void ProjectRefit6x6Q4Rgb(
    uint2 origin, uint2 last, uint validW, uint validH,
    float3 e0, float3 e1, out uint3 pr, out float3 ne0, out float3 ne1, out LsStatsRgb st)
{
    float3 dv = e1 - e0, prj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, sp2 = 0.0, nTot = (float)(validW * validH);
    float3 sp = 0.0, swp = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float3 dp = (float3)LoadPxRgb(origin, last, x, y) - e0;
            uint r = min((uint)(saturate(dot(dp, prj)) * 3.0 + 0.5), 3u);
            StoreBits3(pr, (y * 6u + x) * 2u, 2u, r);
            if (x < validW && y < validH)
            {
                float wf = (float)(21u * r + (r >> 1u)) * (1.0 / 64.0);
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dot(dp, dp);
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit6x6Q5Rgb(
    uint2 origin, uint2 last, uint validW, uint validH,
    float3 e0, float3 e1, out uint4 pr, out float3 ne0, out float3 ne1, out LsStatsRgb st)
{
    float3 dv = e1 - e0, prj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, sp2 = 0.0, nTot = (float)(validW * validH);
    float3 sp = 0.0, swp = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float3 dp = (float3)LoadPxRgb(origin, last, x, y) - e0;
            uint r = min((uint)(saturate(dot(dp, prj)) * 4.0 + 0.5), 4u);
            StoreBits4(pr, (y * 6u + x) * 3u, 3u, r);
            if (x < validW && y < validH)
            {
                float wf = (float)(r * 16u) * (1.0 / 64.0);
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dot(dp, dp);
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit6x6UnifiedRgb(
    uint2 origin, uint2 last, uint validW, uint validH, uint qMode,
    float3 e0, float3 e1, out uint4 pr, out float3 ne0, out float3 ne1, out LsStatsRgb st)
{
    float3 dv = e1 - e0, prj = dv / max(dot(dv, dv), 1e-6);
    float bias = -dot(e0, prj);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, sp2 = 0.0, nTot = (float)(validW * validH);
    float3 sp = 0.0, swp = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        bool rowValid = (y < validH);
        uint rowBits = 0u;
        [unroll] for (uint x = 0u; x < 6u; ++x)
        {
            float3 raw = _AstcSourceTex.Load(int3(min(origin.x + x, last.x), py, _AstcMipLevel)).rgb;
#if defined(ASTC6_SRGB)
            float3 fp = ToSrgbFast255Tile6(raw);
#else
            float3 fp = raw * 255.0;
#endif
            float3 dp = fp - e0;
            float t = dot(fp, prj) + bias;
            float wf;
            if (qMode == 0u)
            {
                uint r = (t >= 0.5) ? 1u : 0u;
                rowBits |= r << x;
                wf = (float)r;
            }
            else if (qMode == 2u)
            {
                uint r = min((uint)(saturate(t) * 4.0 + 0.5), 4u);
                rowBits |= r << (x * 3u);
                wf = (float)r * 0.25;
            }
            else
            {
                uint r = min((uint)(saturate(t) * 3.0 + 0.5), 3u);
                rowBits |= r << (x * 2u);
                wf = (float)(21u * r + (r >> 1u)) * (1.0 / 64.0);
            }
            if (x < validW && rowValid)
            {
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dot(dp, dp);
            }
        }
        if (qMode == 0u)
        {
            uint sh = y * 6u;
            if (sh < 27u) pr.x |= rowBits << sh;
            else { pr.x |= rowBits << 30u; pr.y |= rowBits >> 2u; }
        }
        else if (qMode == 2u)
        {
            if      (y == 0u) pr.x |= rowBits;
            else if (y == 1u) { pr.x |= rowBits << 18u; pr.y |= rowBits >> 14u; }
            else if (y == 2u) pr.y |= rowBits << 4u;
            else if (y == 3u) { pr.y |= rowBits << 22u; pr.z |= rowBits >> 10u; }
            else if (y == 4u) pr.z |= rowBits << 8u;
            else              { pr.z |= rowBits << 26u; pr.w |= rowBits >> 6u; }
        }
        else
        {
            if      (y == 0u) pr.x |= rowBits;
            else if (y == 1u) pr.x |= rowBits << 12u;
            else if (y == 2u) { pr.x |= rowBits << 24u; pr.y |= rowBits >> 8u; }
            else if (y == 3u) pr.y |= rowBits << 4u;
            else if (y == 4u) pr.y |= rowBits << 16u;
            else              { pr.y |= rowBits << 28u; pr.z |= rowBits >> 4u; }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit_6x3_3x6_Rgba(
    uint2 origin, uint2 last, uint validW, uint validH, bool is63, uint wq, uint bpr,
    float4 e0, float4 e1, out uint3 pr, out float4 ne0, out float4 ne1, out LsStatsRgba st)
{
    float4 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, nTot = (float)(validW * validH);
    float4 sp = 0.0, swp = 0.0, sp2 = 0.0;
    uint validLine = is63 ? validW : validH;
    uint validS    = is63 ? validH : validW;
    uint step      = is63 ? 6u : 1u;
    [loop] for (uint ln = 0u; ln < 6u; ++ln)
    {
        uint4 p03 = 0u; uint2 p45 = 0u;
        float3 g = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is63 ? ln : s;
            uint sy = is63 ? s : ln;
            uint4 px = LoadPxRgba(origin, last, sx, sy);
            uint pk = PackU4Bytes(px);
            if      (s == 0u) p03.x = pk;
            else if (s == 1u) p03.y = pk;
            else if (s == 2u) p03.z = pk;
            else if (s == 3u) p03.w = pk;
            else if (s == 4u) p45.x = pk;
            else              p45.y = pk;
            g += clamp(dot((float4)px - e0, proj), -0.15, 1.15) * kFastP3_6[s];
        }
        uint3 rk = uint3(FastQuantRank(g.x, wq), FastQuantRank(g.y, wq), FastQuantRank(g.z, wq));
        uint base = is63 ? ln : (ln * 3u);
        StoreBits3(pr, (base + 0u * step) * bpr, bpr, rk.x);
        StoreBits3(pr, (base + 1u * step) * bpr, bpr, rk.y);
        StoreBits3(pr, (base + 2u * step) * bpr, bpr, rk.z);
        if (ln < validLine)
        {
            uint3 uq = uint3(FastUnquant(rk.x, wq), FastUnquant(rk.y, wq), FastUnquant(rk.z, wq));
            uint4 w03 = uint4(uq.x, (uq.x * 10u + uq.y * 6u + 8u) >> 4u, (uq.x * 3u + uq.y * 13u + 8u) >> 4u, (uq.y * 13u + uq.z * 3u + 8u) >> 4u);
            uint2 w45 = uint2((uq.y * 6u + uq.z * 10u + 8u) >> 4u, uq.z);
            [loop] for (uint s2 = 0u; s2 < validS; ++s2)
            {
                float wf = (float)PickFastRowW6(w03, w45, s2) * (1.0 / 64.0);
                uint pk = (s2 == 0u) ? p03.x : ((s2 == 1u) ? p03.y : ((s2 == 2u) ? p03.z : ((s2 == 3u) ? p03.w : ((s2 == 4u) ? p45.x : p45.y))));
                float4 dp = (float4)UnpackU4Bytes(pk) - e0;
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit_6x2_2x6_Rgb(
    uint2 origin, uint2 last, uint validW, uint validH, bool is62,
    float3 e0, float3 e1, out uint3 pr, out float3 ne0, out float3 ne1, out LsStatsRgb st)
{
    float3 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, sp2 = 0.0, nTot = (float)(validW * validH);
    float3 sp = 0.0, swp = 0.0;
    uint validLine = is62 ? validW : validH;
    uint validS    = is62 ? validH : validW;
    uint step      = is62 ? 6u : 1u;
    [loop] for (uint ln = 0u; ln < 6u; ++ln)
    {
        uint4 p03 = 0u; uint2 p45 = 0u;
        float2 g = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is62 ? ln : s;
            uint sy = is62 ? s : ln;
            uint3 px = LoadPxRgb(origin, last, sx, sy);
            uint pk = px.r | (px.g << 8u) | (px.b << 16u);
            if      (s == 0u) p03.x = pk;
            else if (s == 1u) p03.y = pk;
            else if (s == 2u) p03.z = pk;
            else if (s == 3u) p03.w = pk;
            else if (s == 4u) p45.x = pk;
            else              p45.y = pk;
            g += clamp(dot((float3)px - e0, proj), -0.15, 1.15) * kFastP2_6[s];
        }
        uint2 rk = uint2(FastQuantRank(g.x, ASTC_QUANT_32), FastQuantRank(g.y, ASTC_QUANT_32));
        uint base = is62 ? ln : (ln * 2u);
        StoreBits3(pr, (base + 0u * step) * 5u, 5u, rk.x);
        StoreBits3(pr, (base + 1u * step) * 5u, 5u, rk.y);
        if (ln < validLine)
        {
            uint2 uq = uint2(FastUnquant(rk.x, ASTC_QUANT_32), FastUnquant(rk.y, ASTC_QUANT_32));
            uint4 w03 = uint4(uq.x, (uq.x * 13u + uq.y * 3u + 8u) >> 4u, (uq.x * 10u + uq.y * 6u + 8u) >> 4u, (uq.x * 6u + uq.y * 10u + 8u) >> 4u);
            uint2 w45 = uint2((uq.x * 3u + uq.y * 13u + 8u) >> 4u, uq.y);
            [loop] for (uint s2 = 0u; s2 < validS; ++s2)
            {
                float wf = (float)PickFastRowW6(w03, w45, s2) * (1.0 / 64.0);
                uint pk = (s2 == 0u) ? p03.x : ((s2 == 1u) ? p03.y : ((s2 == 2u) ? p03.z : ((s2 == 3u) ? p03.w : ((s2 == 4u) ? p45.x : p45.y))));
                float3 dp = (float3)UnpackU3Bytes(pk) - e0;
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dot(dp, dp);
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float3 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit_6x2_2x6_Rgba(
    uint2 origin, uint2 last, uint validW, uint validH, bool is62, uint wq, uint bpr,
    float4 e0, float4 e1, out uint3 pr, out float4 ne0, out float4 ne1, out LsStatsRgba st)
{
    float4 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, nTot = (float)(validW * validH);
    float4 sp = 0.0, swp = 0.0, sp2 = 0.0;
    uint validLine = is62 ? validW : validH;
    uint validS    = is62 ? validH : validW;
    uint step      = is62 ? 6u : 1u;
    [loop] for (uint ln = 0u; ln < 6u; ++ln)
    {
        uint4 p03 = 0u; uint2 p45 = 0u;
        float2 g = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is62 ? ln : s;
            uint sy = is62 ? s : ln;
            uint4 px = LoadPxRgba(origin, last, sx, sy);
            uint pk = PackU4Bytes(px);
            if      (s == 0u) p03.x = pk;
            else if (s == 1u) p03.y = pk;
            else if (s == 2u) p03.z = pk;
            else if (s == 3u) p03.w = pk;
            else if (s == 4u) p45.x = pk;
            else              p45.y = pk;
            g += clamp(dot((float4)px - e0, proj), -0.15, 1.15) * kFastP2_6[s];
        }
        uint2 rk = uint2(FastQuantRank(g.x, wq), FastQuantRank(g.y, wq));
        uint base = is62 ? ln : (ln * 2u);
        StoreBits3(pr, (base + 0u * step) * bpr, bpr, rk.x);
        StoreBits3(pr, (base + 1u * step) * bpr, bpr, rk.y);
        if (ln < validLine)
        {
            uint2 uq = uint2(FastUnquant(rk.x, wq), FastUnquant(rk.y, wq));
            uint4 w03 = uint4(uq.x, (uq.x * 13u + uq.y * 3u + 8u) >> 4u, (uq.x * 10u + uq.y * 6u + 8u) >> 4u, (uq.x * 6u + uq.y * 10u + 8u) >> 4u);
            uint2 w45 = uint2((uq.x * 3u + uq.y * 13u + 8u) >> 4u, uq.y);
            [loop] for (uint s2 = 0u; s2 < validS; ++s2)
            {
                float wf = (float)PickFastRowW6(w03, w45, s2) * (1.0 / 64.0);
                uint pk = (s2 == 0u) ? p03.x : ((s2 == 1u) ? p03.y : ((s2 == 2u) ? p03.z : ((s2 == 3u) ? p03.w : ((s2 == 4u) ? p45.x : p45.y))));
                float4 dp = (float4)UnpackU4Bytes(pk) - e0;
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit_6x4_4x6_Rgba(
    uint2 origin, uint2 last, uint validW, uint validH, bool is64, uint wq, uint bpr,
    float4 e0, float4 e1, out uint3 pr, out float4 ne0, out float4 ne1, out LsStatsRgba st)
{
    float4 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, nTot = (float)(validW * validH);
    float4 sp = 0.0, swp = 0.0, sp2 = 0.0;
    uint validLine = is64 ? validW : validH;
    uint validS    = is64 ? validH : validW;
    uint step      = is64 ? 6u : 1u;
    [loop] for (uint ln = 0u; ln < 6u; ++ln)
    {
        uint4 p03 = 0u; uint2 p45 = 0u;
        float4 g = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is64 ? ln : s;
            uint sy = is64 ? s : ln;
            uint4 px = LoadPxRgba(origin, last, sx, sy);
            uint pk = PackU4Bytes(px);
            if      (s == 0u) p03.x = pk;
            else if (s == 1u) p03.y = pk;
            else if (s == 2u) p03.z = pk;
            else if (s == 3u) p03.w = pk;
            else if (s == 4u) p45.x = pk;
            else              p45.y = pk;
            g += clamp(dot((float4)px - e0, proj), -0.15, 1.15) * kFastP4_6[s];
        }
        uint4 rk = uint4(FastQuantRank(g.x, wq), FastQuantRank(g.y, wq), FastQuantRank(g.z, wq), FastQuantRank(g.w, wq));
        uint base = is64 ? ln : (ln * 4u);
        StoreBits3(pr, (base + 0u * step) * bpr, bpr, rk.x);
        StoreBits3(pr, (base + 1u * step) * bpr, bpr, rk.y);
        StoreBits3(pr, (base + 2u * step) * bpr, bpr, rk.z);
        StoreBits3(pr, (base + 3u * step) * bpr, bpr, rk.w);
        if (ln < validLine)
        {
            uint4 uq = uint4(FastUnquant(rk.x, wq), FastUnquant(rk.y, wq), FastUnquant(rk.z, wq), FastUnquant(rk.w, wq));
            uint4 w03 = uint4(uq.x, (uq.x * 6u + uq.y * 10u + 8u) >> 4u, (uq.y * 13u + uq.z * 3u + 8u) >> 4u, (uq.y * 3u + uq.z * 13u + 8u) >> 4u);
            uint2 w45 = uint2((uq.z * 10u + uq.w * 6u + 8u) >> 4u, uq.w);
            [loop] for (uint s2 = 0u; s2 < validS; ++s2)
            {
                float wf = (float)PickFastRowW6(w03, w45, s2) * (1.0 / 64.0);
                uint pk = (s2 == 0u) ? p03.x : ((s2 == 1u) ? p03.y : ((s2 == 2u) ? p03.z : ((s2 == 3u) ? p03.w : ((s2 == 4u) ? p45.x : p45.y))));
                float4 dp = (float4)UnpackU4Bytes(pk) - e0;
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

void ProjectRefit6x6Q2Rgba(
    uint2 origin, uint2 last, uint validW, uint validH,
    float4 e0, float4 e1, out uint2 pr, out float4 ne0, out float4 ne1, out LsStatsRgba st)
{
    float4 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float4 s0 = 0.0, s1 = 0.0, sp2 = 0.0; float n0 = 0.0, n1 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float4 dp = (float4)LoadPxRgba(origin, last, x, y) - e0;
            uint b = (dot(dp, proj) >= 0.5) ? 1u : 0u;
            StoreBit36(pr, y * 6u + x, b);
            if (x < validW && y < validH)
            {
                sp2 += dp * dp;
                if (b == 0u) { s0 += dp; n0 += 1.0; }
                else         { s1 += dp; n1 += 1.0; }
            }
        }
    }
    ne0 = (n0 > 0.5) ? clamp(e0 + s0 / n0, 0.0, 255.0) : e0;
    ne1 = (n1 > 0.5) ? clamp(e0 + s1 / n1, 0.0, 255.0) : e1;
    st.sp2 = sp2; st.sp = s0 + s1; st.swp = s1; st.sw = n1; st.sw2 = n1;
}

void ProjectRefitDir65Rgba(
    uint2 origin, uint2 last, uint validW, uint validH, bool is65, uint wq, uint bpr,
    float4 e0, float4 e1, out uint3 pr, out float4 ne0, out float4 ne1, out LsStatsRgba st)
{
    float4 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    pr = 0u;
    float sw = 0.0, sw2 = 0.0, nTot = (float)(validW * validH);
    float4 sp = 0.0, swp = 0.0, sp2 = 0.0;
    uint validLine = is65 ? validW : validH;
    uint validS    = is65 ? validH : validW;
    uint step      = is65 ? 6u : 1u;
    [loop] for (uint lineIdx = 0u; lineIdx < 6u; ++lineIdx)
    {
        uint4 p03 = 0u; uint2 p45 = 0u;
        float4 g = 0.0; float g4 = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = is65 ? lineIdx : s;
            uint sy = is65 ? s : lineIdx;
            uint4 px = LoadPxRgba(origin, last, sx, sy);
            uint pk = PackU4Bytes(px);
            if      (s == 0u) p03.x = pk;
            else if (s == 1u) p03.y = pk;
            else if (s == 2u) p03.z = pk;
            else if (s == 3u) p03.w = pk;
            else if (s == 4u) p45.x = pk;
            else              p45.y = pk;
            float t = clamp(dot((float4)px - e0, proj), -0.15, 1.15);
            g  += t * kFastP5_6Lo[s];
            g4 += t * kFastP5_6Hi[s];
        }
        uint4 r03 = uint4(FastQuantRank(g.x, wq), FastQuantRank(g.y, wq), FastQuantRank(g.z, wq), FastQuantRank(g.w, wq));
        uint  r4  = FastQuantRank(g4, wq);
        uint base = is65 ? lineIdx : (lineIdx * 5u);
        StoreBits3(pr, (base + 0u * step) * bpr, bpr, r03.x);
        StoreBits3(pr, (base + 1u * step) * bpr, bpr, r03.y);
        StoreBits3(pr, (base + 2u * step) * bpr, bpr, r03.z);
        StoreBits3(pr, (base + 3u * step) * bpr, bpr, r03.w);
        StoreBits3(pr, (base + 4u * step) * bpr, bpr, r4);
        if (lineIdx < validLine)
        {
            uint4 uq03 = uint4(FastUnquant(r03.x, wq), FastUnquant(r03.y, wq), FastUnquant(r03.z, wq), FastUnquant(r03.w, wq));
            uint  uq4  = FastUnquant(r4, wq);
            uint4 w03 = uint4(uq03.x, (uq03.x*3u+uq03.y*13u+8u)>>4u, (uq03.y*6u+uq03.z*10u+8u)>>4u, (uq03.z*9u+uq03.w*7u+8u)>>4u);
            uint2 w45 = uint2((uq03.w*12u+uq4*4u+8u)>>4u, uq4);
            [loop] for (uint s2 = 0u; s2 < validS; ++s2)
            {
                float wf = (float)PickFastRowW6(w03, w45, s2) * (1.0 / 64.0);
                uint pk = (s2 == 0u) ? p03.x : ((s2 == 1u) ? p03.y : ((s2 == 2u) ? p03.z : ((s2 == 3u) ? p03.w : ((s2 == 4u) ? p45.x : p45.y))));
                float4 dp = (float4)UnpackU4Bytes(pk) - e0;
                sw += wf; sw2 += wf * wf; sp += dp; swp += dp * wf; sp2 += dp * dp;
            }
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = nTot * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (nTot * swp - sw * sp) / dt;
        ne0 = clamp(e0 + (sp - d * sw) / nTot, 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
    st.sp2 = sp2; st.sp = sp; st.swp = swp; st.sw = sw; st.sw2 = sw2;
}

#if defined(ASTC6_RGBA)
void Project6x6Q2Rgba_NoRefit(uint2 origin, uint2 last, float4 e0, float4 e1, out uint2 pr2)
{
    float4 dv = e1 - e0, prj = dv / max(dot(dv, dv), 1e-6);
    pr2 = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float4 fp = (float4)LoadPxRgba(origin, last, x, y);
            uint b = (dot(fp - e0, prj) >= 0.5) ? 1u : 0u;
            StoreBit36(pr2, y * 6u + x, b);
        }
    }
}

void ProjectAlpha_44orDP33(
    uint2 origin, uint2 last, bool useDp, uint dpQuant,
    float4 mask0, float4 e0, float4 prj0,
    uint ccs, float e0c, float invC,
    out uint3 pr0, out uint3 pr1)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0;
    float3 c4 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx0 = 0;
        float3 rx1 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float4 fp = (float4)LoadPxRgba(origin, last, x, y);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            if (useDp)
            {
                float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
                float3 px3 = kFastP3_6[x];
                rx0.xyz += t0 * px3;
                rx1 += t1 * px3;
            }
            else
            {
                rx0 += t0 * kFastP4_6[x];
            }
        }
        if (useDp)
        {
            float3 py3 = kFastP3_6[y];
            r0.xyz += rx0.xyz * py3.x;
            r1.xyz += rx0.xyz * py3.y;
            r2.xyz += rx0.xyz * py3.z;
            r3.xyz += rx1 * py3.x;
            c4 += rx1 * py3.y;
            r0.w += rx1.x * py3.z;
            r1.w += rx1.y * py3.z;
            r2.w += rx1.z * py3.z;
        }
        else
        {
            float4 py4 = kFastP4_6[y];
            r0 += rx0 * py4.x; r1 += rx0 * py4.y; r2 += rx0 * py4.z; r3 += rx0 * py4.w;
        }
    }
    pr0 = 0u; pr1 = 0u;
    if (useDp)
    {
        StoreBits3(pr0, 0u,  3u, FastQuantRank(r0.x, dpQuant));
        StoreBits3(pr0, 3u,  3u, FastQuantRank(r0.y, dpQuant));
        StoreBits3(pr0, 6u,  3u, FastQuantRank(r0.z, dpQuant));
        StoreBits3(pr0, 9u,  3u, FastQuantRank(r1.x, dpQuant));
        StoreBits3(pr0, 12u, 3u, FastQuantRank(r1.y, dpQuant));
        StoreBits3(pr0, 15u, 3u, FastQuantRank(r1.z, dpQuant));
        StoreBits3(pr0, 18u, 3u, FastQuantRank(r2.x, dpQuant));
        StoreBits3(pr0, 21u, 3u, FastQuantRank(r2.y, dpQuant));
        StoreBits3(pr0, 24u, 3u, FastQuantRank(r2.z, dpQuant));

        StoreBits3(pr1, 0u,  3u, FastQuantRank(r3.x, dpQuant));
        StoreBits3(pr1, 3u,  3u, FastQuantRank(r3.y, dpQuant));
        StoreBits3(pr1, 6u,  3u, FastQuantRank(r3.z, dpQuant));
        StoreBits3(pr1, 9u,  3u, FastQuantRank(c4.x, dpQuant));
        StoreBits3(pr1, 12u, 3u, FastQuantRank(c4.y, dpQuant));
        StoreBits3(pr1, 15u, 3u, FastQuantRank(c4.z, dpQuant));
        StoreBits3(pr1, 18u, 3u, FastQuantRank(r0.w, dpQuant));
        StoreBits3(pr1, 21u, 3u, FastQuantRank(r1.w, dpQuant));
        StoreBits3(pr1, 24u, 3u, FastQuantRank(r2.w, dpQuant));
    }
    else
    {
        uint wbits = 0u;
        [loop] for (uint j = 0u; j < 4u; ++j)
        {
            float4 rowV = (j == 0u) ? r0 : ((j == 1u) ? r1 : ((j == 2u) ? r2 : r3));
            uint sh = j * 8u;
            wbits |= FastQuantRank(rowV.x, ASTC_QUANT_4) << sh;
            wbits |= FastQuantRank(rowV.y, ASTC_QUANT_4) << (sh + 2u);
            wbits |= FastQuantRank(rowV.z, ASTC_QUANT_4) << (sh + 4u);
            wbits |= FastQuantRank(rowV.w, ASTC_QUANT_4) << (sh + 6u);
        }
        pr0 = uint3(wbits, 0u, 0u);
    }
}

void ProjectAlpha_Unified_Affine(
    uint2 origin, uint2 last, uint modeSel, bool is63, uint wq,
    float4 meanAll, float4 ax0, uint ccs,
    out uint4 minC36, out uint4 maxC36,
    out float4 e0Out, out float4 e1Out,
    out uint3 pr0, out uint3 pr1)
{
    // modeSel: 0 = 4x4_Q4, 1 = 6x3/3x6 (Q16/Q8 per wq), 2 = 3x3_Q5_DP, 3 = 5x4/4x5_Q4
    minC36 = 255u; maxC36 = 0u;
    float sMin = 1e9, sMax = -1e9, cMin = 1e9, cMax = -1e9;
    float meanDot = dot(meanAll, ax0);
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0, c44 = 0;
    float3 r4 = 0, r5 = 0;
    float3 c4 = 0;
    [loop] for (uint p6 = 0u; p6 < 6u; ++p6)
    {
        float4 rx0 = 0;
        float3 rx1 = 0;
        float rx4 = 0.0;
        [loop] for (uint s = 0u; s < 6u; ++s)
        {
            uint sx = (modeSel == 1u && is63) ? p6 : ((modeSel == 3u) ? (is63 ? s : p6) : s);
            uint sy = (modeSel == 1u && is63) ? s : ((modeSel == 3u) ? (is63 ? p6 : s) : p6);
            uint4 pu = LoadPxRgba(origin, last, sx, sy);
            minC36 = min(minC36, pu);
            maxC36 = max(maxC36, pu);
            float4 fp = (float4)pu;
            float s0 = dot(fp, ax0) - meanDot;
            sMin = min(sMin, s0);
            sMax = max(sMax, s0);
            if (modeSel == 2u)
            {
                float s1 = PickF4(fp, ccs);
                cMin = min(cMin, s1);
                cMax = max(cMax, s1);
                float3 px3 = kFastP3_6[sx];
                rx0.xyz += s0 * px3;
                rx1 += s1 * px3;
            }
            else if (modeSel == 1u)
            {
                rx0.xyz += s0 * kFastP3_6[s];
            }
            else if (modeSel == 3u)
            {
                rx0 += s0 * kFastP5_6Lo[s];
                rx4 += s0 * kFastP5_6Hi[s];
            }
            else
            {
                rx0 += s0 * kFastP4_6[s];
            }
        }
        if (modeSel == 2u)
        {
            float3 py3 = kFastP3_6[p6];
            r0.xyz += rx0.xyz * py3.x;
            r1.xyz += rx0.xyz * py3.y;
            r2.xyz += rx0.xyz * py3.z;
            r3.xyz += rx1 * py3.x;
            c4 += rx1 * py3.y;
            r0.w += rx1.x * py3.z;
            r1.w += rx1.y * py3.z;
            r2.w += rx1.z * py3.z;
        }
        else if (modeSel == 1u)
        {
            if      (p6 == 0u) r0.xyz = rx0.xyz;
            else if (p6 == 1u) r1.xyz = rx0.xyz;
            else if (p6 == 2u) r2.xyz = rx0.xyz;
            else if (p6 == 3u) r3.xyz = rx0.xyz;
            else if (p6 == 4u) r4     = rx0.xyz;
            else               r5     = rx0.xyz;
        }
        else if (modeSel == 3u)
        {
            float4 py4 = kFastP4_6[p6];
            r0 += rx0 * py4.x; r1 += rx0 * py4.y; r2 += rx0 * py4.z; r3 += rx0 * py4.w;
            c44 += rx4 * py4;
        }
        else
        {
            float4 py4 = kFastP4_6[p6];
            r0 += rx0 * py4.x; r1 += rx0 * py4.y; r2 += rx0 * py4.z; r3 += rx0 * py4.w;
        }
    }

    e0Out = clamp(meanAll + ax0 * sMin, 0.0, 255.0);
    e1Out = clamp(meanAll + ax0 * sMax, 0.0, 255.0);
    if (modeSel == 2u)
    {
        SetF4(e0Out, ccs, cMin);
        SetF4(e1Out, ccs, cMax);
    }

    float invS0 = (sMax - sMin > 1e-4) ? (1.0 / (sMax - sMin)) : 0.0;
    pr0 = 0u; pr1 = 0u;
    if (modeSel == 2u)
    {
        float invS1 = (cMax - cMin > 1e-4) ? (1.0 / (cMax - cMin)) : 0.0;
        StoreBits3(pr0, 0u,  3u, min((uint)(saturate((r0.x - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 3u,  3u, min((uint)(saturate((r0.y - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 6u,  3u, min((uint)(saturate((r0.z - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 9u,  3u, min((uint)(saturate((r1.x - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 12u, 3u, min((uint)(saturate((r1.y - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 15u, 3u, min((uint)(saturate((r1.z - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 18u, 3u, min((uint)(saturate((r2.x - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 21u, 3u, min((uint)(saturate((r2.y - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 24u, 3u, min((uint)(saturate((r2.z - sMin) * invS0) * 4.0 + 0.5), 4u));

        StoreBits3(pr1, 0u,  3u, min((uint)(saturate((r3.x - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 3u,  3u, min((uint)(saturate((r3.y - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 6u,  3u, min((uint)(saturate((r3.z - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 9u,  3u, min((uint)(saturate((c4.x - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 12u, 3u, min((uint)(saturate((c4.y - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 15u, 3u, min((uint)(saturate((c4.z - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 18u, 3u, min((uint)(saturate((r0.w - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 21u, 3u, min((uint)(saturate((r1.w - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 24u, 3u, min((uint)(saturate((r2.w - cMin) * invS1) * 4.0 + 0.5), 4u));
    }
    else if (modeSel == 1u)
    {
        uint bpr = (wq == ASTC_QUANT_16) ? 4u : 3u;
        float sc = (wq == ASTC_QUANT_16) ? 15.0 : 7.0;
        uint mxR = (wq == ASTC_QUANT_16) ? 15u : 7u;
        uint step = is63 ? 6u : 1u;
        [loop] for (uint ln = 0u; ln < 6u; ++ln)
        {
            float3 rv = (ln == 0u) ? r0.xyz : ((ln == 1u) ? r1.xyz : ((ln == 2u) ? r2.xyz : ((ln == 3u) ? r3.xyz : ((ln == 4u) ? r4 : r5))));
            rv = (rv - sMin) * invS0;
            uint base = is63 ? ln : (ln * 3u);
            StoreBits3(pr0, (base + 0u * step) * bpr, bpr, min((uint)(saturate(rv.x) * sc + 0.5), mxR));
            StoreBits3(pr0, (base + 1u * step) * bpr, bpr, min((uint)(saturate(rv.y) * sc + 0.5), mxR));
            StoreBits3(pr0, (base + 2u * step) * bpr, bpr, min((uint)(saturate(rv.z) * sc + 0.5), mxR));
        }
    }
    else if (modeSel == 3u)
    {
        [loop] for (uint j = 0u; j < 4u; ++j)
        {
            float4 rowV = (j == 0u) ? r0 : ((j == 1u) ? r1 : ((j == 2u) ? r2 : r3));
            float tail = PickF4(c44, j);
            [loop] for (uint k = 0u; k < 5u; ++k)
            {
                float v = (k < 4u) ? PickF4(rowV, k) : tail;
                uint idx = is63 ? (j * 5u + k) : (k * 4u + j);
                uint rk = min((uint)(saturate((v - sMin) * invS0) * 3.0 + 0.5), 3u);
                StoreBits3(pr0, idx * 2u, 2u, rk);
            }
        }
    }
    else
    {
        uint wbits = 0u;
        [loop] for (uint j = 0u; j < 4u; ++j)
        {
            float4 rowV = (((j == 0u) ? r0 : ((j == 1u) ? r1 : ((j == 2u) ? r2 : r3))) - sMin) * invS0;
            uint sh = j * 8u;
            wbits |= min((uint)(saturate(rowV.x) * 3.0 + 0.5), 3u) << sh;
            wbits |= min((uint)(saturate(rowV.y) * 3.0 + 0.5), 3u) << (sh + 2u);
            wbits |= min((uint)(saturate(rowV.z) * 3.0 + 0.5), 3u) << (sh + 4u);
            wbits |= min((uint)(saturate(rowV.w) * 3.0 + 0.5), 3u) << (sh + 6u);
        }
        pr0 = uint3(wbits, 0u, 0u);
    }
}

void ProjectAlpha_4x4_Bilin16(uint2 origin, float4 e0, float4 proj, out uint3 pr0)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    uint wbits = 0u;
    [loop] for (uint gy = 0u; gy < 4u; ++gy)
    {
        float py = min(basePos.y + (float)gy * (5.0 / 3.0), maxPos.y) * invSize.y;
        uint rowBits = 0u;
        [unroll] for (uint gx = 0u; gx < 4u; ++gx)
        {
            float px = min(basePos.x + (float)gx * (5.0 / 3.0), maxPos.x) * invSize.x;
            float4 raw = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel));
#if defined(ASTC6_SRGB)
            float4 fp = float4(ToSrgbBytesTile6(raw.rgb), raw.a * 255.0);
#else
            float4 fp = raw * 255.0;
#endif
            float t = clamp(dot(fp - e0, proj), -0.15, 1.15);
            rowBits |= FastQuantRank(t, ASTC_QUANT_4) << (gx * 2u);
        }
        wbits |= rowBits << (gy * 8u);
    }
    pr0 = uint3(wbits, 0u, 0u);
}

void ProjectAlpha_DP33_Bilin9(
    uint2 origin, float4 mask0, float4 e0, float4 prj0,
    uint ccs, float e0c, float invC,
    out uint3 pr0, out uint3 pr1)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    uint b0 = 0u, b1 = 0u;
    [loop] for (uint gy = 0u; gy < 3u; ++gy)
    {
        float py = min(basePos.y + (float)gy * 2.5, maxPos.y) * invSize.y;
        [unroll] for (uint gx = 0u; gx < 3u; ++gx)
        {
            float px = min(basePos.x + (float)gx * 2.5, maxPos.x) * invSize.x;
            float4 raw = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel));
#if defined(ASTC6_SRGB)
            float4 fp = float4(ToSrgbBytesTile6(raw.rgb), raw.a * 255.0);
#else
            float4 fp = raw * 255.0;
#endif
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
            uint sh = (gy * 3u + gx) * 3u;
            b0 |= min((uint)(saturate(t0) * 4.0 + 0.5), 4u) << sh;
            b1 |= min((uint)(saturate(t1) * 4.0 + 0.5), 4u) << sh;
        }
    }
    pr0 = uint3(b0, 0u, 0u);
    pr1 = uint3(b1, 0u, 0u);
}

void ProjectAlpha_6x3_3x6_Bilin18(
    uint2 origin, bool is63, float4 e0, float4 e1, float4 proj, uint wq, uint bpr,
    out uint3 pr0, out float4 ne0, out float4 ne1)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    uint gw = is63 ? 6u : 3u;
    uint gh = is63 ? 3u : 6u;
    float stepX = is63 ? 1.0 : 2.5;
    float stepY = is63 ? 2.5 : 1.0;
    pr0 = 0u;
    float sw = 0.0, sw2 = 0.0;
    float4 sp = 0.0, swp = 0.0;
    [loop] for (uint gy = 0u; gy < gh; ++gy)
    {
        float py = min(basePos.y + (float)gy * stepY, maxPos.y) * invSize.y;
        [loop] for (uint gx = 0u; gx < gw; ++gx)
        {
            float px = min(basePos.x + (float)gx * stepX, maxPos.x) * invSize.x;
            float4 raw = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel));
#if defined(ASTC6_SRGB)
            float4 fp = float4(ToSrgbBytesTile6(raw.rgb), raw.a * 255.0);
#else
            float4 fp = raw * 255.0;
#endif
            float t = clamp(dot(fp - e0, proj), -0.15, 1.15);
            uint rk = FastQuantRank(t, wq);
            StoreBits3(pr0, (gy * gw + gx) * bpr, bpr, rk);
            float wf = (float)FastUnquant(rk, wq) * (1.0 / 64.0);
            sw += wf; sw2 += wf * wf; sp += fp; swp += fp * wf;
        }
    }
    ne0 = e0; ne1 = e1;
    float dt = 18.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (18.0 * swp - sw * sp) / dt;
        ne0 = clamp((sp - d * sw) * (1.0 / 18.0), 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

void Project6x6Q2Rgba_FastRefit(
    uint2 origin, uint2 last,
    float4 e0, float4 e1, out uint2 pr2, out float4 ne0, out float4 ne1)
{
    float4 dv = e1 - e0, prj = dv / max(dot(dv, dv), 1e-6);
    float bias = dot(e0, prj) + 0.5;
    pr2 = 0u;
    float4 s0 = 0.0, s1 = 0.0; float n0 = 0.0, n1 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint rowBits = 0u;
        uint py = min(origin.y + y, last.y);
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float4 raw = _AstcSourceTex.Load(int3(min(origin.x + x, last.x), py, _AstcMipLevel));
#if defined(ASTC6_SRGB)
            float4 fp = float4(ToSrgbFast255Tile6(raw.rgb), raw.a * 255.0);
#else
            float4 fp = raw * 255.0;
#endif
            uint b = (dot(fp, prj) >= bias) ? 1u : 0u;
            rowBits |= b << x;
            if (b == 0u) { s0 += fp; n0 += 1.0; }
            else         { s1 += fp; n1 += 1.0; }
        }
        uint sh = y * 6u;
        if (sh < 27u) pr2.x |= rowBits << sh;
        else if (sh == 30u) { pr2.x |= rowBits << 30u; pr2.y |= rowBits >> 2u; }
    }
    ne0 = (n0 > 0.5) ? clamp(s0 / n0, 0.0, 255.0) : e0;
    ne1 = (n1 > 0.5) ? clamp(s1 / n1, 0.0, 255.0) : e1;
}

void ProjectAlpha_6x3_3x6_M3_Bilin18(
    uint2 origin, bool is63, float4 e0, float4 e1,
    out uint3 pr0, out float4 ne0, out float4 ne1)
{
    float4 dv = e1 - e0, proj = dv / max(dot(dv, dv), 1e-6);
    float bias = -dot(e0, proj);
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    pr0 = 0u;
    float sw = 0.0, sw2 = 0.0;
    float4 sp = 0.0, swp = 0.0;
    uint step = is63 ? 6u : 1u;
    [loop] for (uint ln = 0u; ln < 6u; ++ln)
    {
        float coordL = min((is63 ? (float)origin.x : (float)origin.y) + (float)ln + 0.5, is63 ? maxPos.x : maxPos.y) * (is63 ? invSize.x : invSize.y);
        float baseS = is63 ? (float)origin.y : (float)origin.x;
        float maxS  = is63 ? maxPos.y : maxPos.x;
        float invS  = is63 ? invSize.y : invSize.x;
        float t0, t1, t2;
        uint pk0, pk1, pk2;
        {
            float s0 = min(baseS + 1.0, maxS) * invS;
            float4 r0 = _AstcSourceTex.SampleLevel(sampler_LinearClamp, is63 ? float2(coordL, s0) : float2(s0, coordL), (float)_AstcMipLevel);
#if defined(ASTC6_SRGB)
            float4 p0 = float4(ToSrgbFast255Tile6(r0.rgb), r0.a * 255.0);
#else
            float4 p0 = r0 * 255.0;
#endif
            t0 = clamp(dot(p0, proj) + bias, -0.15, 1.15);
            pk0 = PackU4Bytes((uint4)floor(p0 + 0.5));
        }
        {
            float s1 = min(baseS + 3.0, maxS) * invS;
            float4 r1 = _AstcSourceTex.SampleLevel(sampler_LinearClamp, is63 ? float2(coordL, s1) : float2(s1, coordL), (float)_AstcMipLevel);
#if defined(ASTC6_SRGB)
            float4 p1 = float4(ToSrgbFast255Tile6(r1.rgb), r1.a * 255.0);
#else
            float4 p1 = r1 * 255.0;
#endif
            t1 = clamp(dot(p1, proj) + bias, -0.15, 1.15);
            pk1 = PackU4Bytes((uint4)floor(p1 + 0.5));
        }
        {
            float s2 = min(baseS + 5.0, maxS) * invS;
            float4 r2 = _AstcSourceTex.SampleLevel(sampler_LinearClamp, is63 ? float2(coordL, s2) : float2(s2, coordL), (float)_AstcMipLevel);
#if defined(ASTC6_SRGB)
            float4 p2 = float4(ToSrgbFast255Tile6(r2.rgb), r2.a * 255.0);
#else
            float4 p2 = r2 * 255.0;
#endif
            t2 = clamp(dot(p2, proj) + bias, -0.15, 1.15);
            pk2 = PackU4Bytes((uint4)floor(p2 + 0.5));
        }
        float g0 =  1.2653847 * t0 - 0.3000000 * t1 + 0.0346154 * t2;
        float g1 = -0.1500000 * t0 + 1.3000000 * t1 - 0.1500000 * t2;
        float g2 =  0.0346154 * t0 - 0.3000000 * t1 + 1.2653847 * t2;
        uint k0 = min((uint)(saturate(g0) * 15.0 + 0.5), 15u);
        uint k1 = min((uint)(saturate(g1) * 15.0 + 0.5), 15u);
        uint k2 = min((uint)(saturate(g2) * 15.0 + 0.5), 15u);
        uint base = is63 ? ln : (ln * 3u);
        StoreBits3(pr0, (base + 0u * step) * 4u, 4u, k0);
        StoreBits3(pr0, (base + 1u * step) * 4u, 4u, k1);
        StoreBits3(pr0, (base + 2u * step) * 4u, 4u, k2);
        float q0 = (float)k0 * (1.0 / 15.0);
        float q1 = (float)k1 * (1.0 / 15.0);
        float q2 = (float)k2 * (1.0 / 15.0);
        float w0 = 0.8125 * q0 + 0.1875 * q1;
        float w1 = 0.09375 * q0 + 0.8125 * q1 + 0.09375 * q2;
        float w2 = 0.1875 * q1 + 0.8125 * q2;
        sw  += w0 + w1 + w2;
        sw2 += w0 * w0 + w1 * w1 + w2 * w2;
        { float4 u = (float4)UnpackU4Bytes(pk0); sp += u; swp += u * w0; }
        { float4 u = (float4)UnpackU4Bytes(pk1); sp += u; swp += u * w1; }
        { float4 u = (float4)UnpackU4Bytes(pk2); sp += u; swp += u * w2; }
    }
    ne0 = e0; ne1 = e1;
    float dt = 18.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (18.0 * swp - sw * sp) / dt;
        ne0 = clamp((sp - d * sw) * (1.0 / 18.0), 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

void ProjectAlpha_6x5_5x6_M5_Bilin30_AlphaInit(
    uint2 origin, bool is65,
    out uint3 pr0, out float4 ne0, out float4 ne1)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    pr0 = 0u;
    float sw = 0.0, sw2 = 0.0;
    float4 sp = 0.0, swp = 0.0;
    uint step = is65 ? 6u : 1u;
    [loop] for (uint ln = 0u; ln < 6u; ++ln)
    {
        float coordL = min((is65 ? (float)origin.x : (float)origin.y) + (float)ln + 0.5, is65 ? maxPos.x : maxPos.y) * (is65 ? invSize.x : invSize.y);
        float baseS = is65 ? (float)origin.y : (float)origin.x;
        float maxS  = is65 ? maxPos.y : maxPos.x;
        float invS  = is65 ? invSize.y : invSize.x;
        uint4 pk03 = 0u; uint pk4 = 0u;
        float4 t03 = 0.0; float t4 = 0.0;
        [loop] for (uint s = 0u; s < 5u; ++s)
        {
            float offS = 0.5 + (float)s * 1.25;
            float sc = min(baseS + offS, maxS) * invS;
            float4 r = _AstcSourceTex.SampleLevel(sampler_LinearClamp, is65 ? float2(coordL, sc) : float2(sc, coordL), (float)_AstcMipLevel);
#if defined(ASTC6_SRGB)
            uint4 pu = (uint4)floor(float4(ToSrgbFast255Tile6(r.rgb), r.a * 255.0) + 0.5);
#else
            uint4 pu = (uint4)floor(r * 255.0 + 0.5);
#endif
            uint pk = PackU4Bytes(pu);
            if      (s == 0u) { pk03.x = pk; t03.x = r.a; }
            else if (s == 1u) { pk03.y = pk; t03.y = r.a; }
            else if (s == 2u) { pk03.z = pk; t03.z = r.a; }
            else if (s == 3u) { pk03.w = pk; t03.w = r.a; }
            else              { pk4    = pk; t4    = r.a; }
        }
        float g1 = -0.216459 * t03.x + 1.539266 * t03.y - 0.438915 * t03.z + 0.142903 * t03.w - 0.026794 * t4;
        float g2 =  0.074067 * t03.x - 0.526699 * t03.y + 1.975120 * t03.z - 0.643062 * t03.w + 0.120574 * t4;
        float g3 = -0.015502 * t03.x + 0.110239 * t03.y - 0.413397 * t03.z + 1.622966 * t03.w - 0.304306 * t4;
        uint k0 = min((uint)(saturate(t03.x) * 5.0 + 0.5), 5u);
        uint k1 = min((uint)(saturate(g1)    * 5.0 + 0.5), 5u);
        uint k2 = min((uint)(saturate(g2)    * 5.0 + 0.5), 5u);
        uint k3 = min((uint)(saturate(g3)    * 5.0 + 0.5), 5u);
        uint k4 = min((uint)(saturate(t4)    * 5.0 + 0.5), 5u);
        uint base = is65 ? ln : (ln * 5u);
        StoreBits3(pr0, (base + 0u * step) * 3u, 3u, k0);
        StoreBits3(pr0, (base + 1u * step) * 3u, 3u, k1);
        StoreBits3(pr0, (base + 2u * step) * 3u, 3u, k2);
        StoreBits3(pr0, (base + 3u * step) * 3u, 3u, k3);
        StoreBits3(pr0, (base + 4u * step) * 3u, 3u, k4);
        float q0 = (float)k0 * 0.2, q1 = (float)k1 * 0.2, q2 = (float)k2 * 0.2, q3 = (float)k3 * 0.2, q4 = (float)k4 * 0.2;
        float w0 = q0;
        float w1 = 0.140625 * q0 + 0.703125 * q1 + 0.15625 * q2;
        float w2 = 0.1875 * q1 + 0.59375 * q2 + 0.21875 * q3;
        float w3 = 0.140625 * q2 + 0.671875 * q3 + 0.1875 * q4;
        float w4 = q4;
        sw  += w0 + w1 + w2 + w3 + w4;
        sw2 += w0 * w0 + w1 * w1 + w2 * w2 + w3 * w3 + w4 * w4;
        { float4 u = (float4)UnpackU4Bytes(pk03.x); sp += u; swp += u * w0; }
        { float4 u = (float4)UnpackU4Bytes(pk03.y); sp += u; swp += u * w1; }
        { float4 u = (float4)UnpackU4Bytes(pk03.z); sp += u; swp += u * w2; }
        { float4 u = (float4)UnpackU4Bytes(pk03.w); sp += u; swp += u * w3; }
        { float4 u = (float4)UnpackU4Bytes(pk4);    sp += u; swp += u * w4; }
    }
    ne0 = float4(0.0, 0.0, 0.0, 0.0);
    ne1 = float4(255.0, 255.0, 255.0, 255.0);
    float dt = 30.0 * sw2 - sw * sw;
    if (dt > 1e-4)
    {
        float4 d = (30.0 * swp - sw * sp) / dt;
        ne0 = clamp((sp - d * sw) * (1.0 / 30.0), 0.0, 255.0);
        ne1 = clamp(ne0 + d, 0.0, 255.0);
    }
}

void ProjectAlpha_44orDP33_Affine(
    uint2 origin, uint2 last, bool useDp,
    float4 meanAll, float4 ax0, uint ccs,
    out uint4 minC36, out uint4 maxC36,
    out float4 e0Out, out float4 e1Out,
    out uint3 pr0, out uint3 pr1)
{
    minC36 = 255u; maxC36 = 0u;
    float sMin = 1e9, sMax = -1e9, cMin = 1e9, cMax = -1e9;
    float meanDot = dot(meanAll, ax0);
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0;
    float3 c4 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx0 = 0;
        float3 rx1 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint4 pu = LoadPxRgba(origin, last, x, y);
            minC36 = min(minC36, pu);
            maxC36 = max(maxC36, pu);
            float4 fp = (float4)pu;
            float s0 = dot(fp, ax0) - meanDot;
            sMin = min(sMin, s0);
            sMax = max(sMax, s0);
            if (useDp)
            {
                float s1 = PickF4(fp, ccs);
                cMin = min(cMin, s1);
                cMax = max(cMax, s1);
                float3 px3 = kFastP3_6[x];
                rx0.xyz += s0 * px3;
                rx1 += s1 * px3;
            }
            else
            {
                rx0 += s0 * kFastP4_6[x];
            }
        }
        if (useDp)
        {
            float3 py3 = kFastP3_6[y];
            r0.xyz += rx0.xyz * py3.x;
            r1.xyz += rx0.xyz * py3.y;
            r2.xyz += rx0.xyz * py3.z;
            r3.xyz += rx1 * py3.x;
            c4 += rx1 * py3.y;
            r0.w += rx1.x * py3.z;
            r1.w += rx1.y * py3.z;
            r2.w += rx1.z * py3.z;
        }
        else
        {
            float4 py4 = kFastP4_6[y];
            r0 += rx0 * py4.x; r1 += rx0 * py4.y; r2 += rx0 * py4.z; r3 += rx0 * py4.w;
        }
    }

    e0Out = clamp(meanAll + ax0 * sMin, 0.0, 255.0);
    e1Out = clamp(meanAll + ax0 * sMax, 0.0, 255.0);
    if (useDp)
    {
        SetF4(e0Out, ccs, cMin);
        SetF4(e1Out, ccs, cMax);
    }

    float invS0 = (sMax - sMin > 1e-4) ? (1.0 / (sMax - sMin)) : 0.0;
    pr0 = 0u; pr1 = 0u;
    if (useDp)
    {
        float invS1 = (cMax - cMin > 1e-4) ? (1.0 / (cMax - cMin)) : 0.0;
        StoreBits3(pr0, 0u,  3u, min((uint)(saturate((r0.x - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 3u,  3u, min((uint)(saturate((r0.y - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 6u,  3u, min((uint)(saturate((r0.z - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 9u,  3u, min((uint)(saturate((r1.x - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 12u, 3u, min((uint)(saturate((r1.y - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 15u, 3u, min((uint)(saturate((r1.z - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 18u, 3u, min((uint)(saturate((r2.x - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 21u, 3u, min((uint)(saturate((r2.y - sMin) * invS0) * 4.0 + 0.5), 4u));
        StoreBits3(pr0, 24u, 3u, min((uint)(saturate((r2.z - sMin) * invS0) * 4.0 + 0.5), 4u));

        StoreBits3(pr1, 0u,  3u, min((uint)(saturate((r3.x - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 3u,  3u, min((uint)(saturate((r3.y - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 6u,  3u, min((uint)(saturate((r3.z - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 9u,  3u, min((uint)(saturate((c4.x - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 12u, 3u, min((uint)(saturate((c4.y - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 15u, 3u, min((uint)(saturate((c4.z - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 18u, 3u, min((uint)(saturate((r0.w - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 21u, 3u, min((uint)(saturate((r1.w - cMin) * invS1) * 4.0 + 0.5), 4u));
        StoreBits3(pr1, 24u, 3u, min((uint)(saturate((r2.w - cMin) * invS1) * 4.0 + 0.5), 4u));
    }
    else
    {
        uint wbits = 0u;
        [loop] for (uint j = 0u; j < 4u; ++j)
        {
            float4 rowV = (((j == 0u) ? r0 : ((j == 1u) ? r1 : ((j == 2u) ? r2 : r3))) - sMin) * invS0;
            uint sh = j * 8u;
            wbits |= min((uint)(saturate(rowV.x) * 3.0 + 0.5), 3u) << sh;
            wbits |= min((uint)(saturate(rowV.y) * 3.0 + 0.5), 3u) << (sh + 2u);
            wbits |= min((uint)(saturate(rowV.z) * 3.0 + 0.5), 3u) << (sh + 4u);
            wbits |= min((uint)(saturate(rowV.w) * 3.0 + 0.5), 3u) << (sh + 6u);
        }
        pr0 = uint3(wbits, 0u, 0u);
    }
}

void ProjectAlpha_54orDP33(
    uint2 origin, uint2 last, bool useDp, bool is65,
    float4 mask0, float4 e0, float4 prj0,
    uint ccs, float e0c, float invC,
    out uint3 pr0, out uint3 pr1)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0, c4 = 0;
    [loop] for (uint p4 = 0u; p4 < 6u; ++p4)
    {
        float4 rx0 = 0, rx1 = 0; float rx4 = 0;
        [loop] for (uint p5 = 0u; p5 < 6u; ++p5)
        {
            uint sx = (useDp || is65) ? p5 : p4;
            uint sy = (useDp || is65) ? p4 : p5;
            float4 fp = (float4)LoadPxRgba(origin, last, sx, sy);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            if (useDp)
            {
                float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
                float3 px3 = kFastP3_6[p5];
                rx0.xyz += t0 * px3;
                rx1.xyz += t1 * px3;
            }
            else
            {
                rx0 += t0 * kFastP5_6Lo[p5];
                rx4 += t0 * kFastP5_6Hi[p5];
            }
        }
        if (useDp)
        {
            float3 py3 = kFastP3_6[p4];
            r0.xyz += rx0.xyz * py3.x;
            r1.xyz += rx0.xyz * py3.y;
            r2.xyz += rx0.xyz * py3.z;
            r3.xyz += rx1.xyz * py3.x;
            c4.xyz += rx1.xyz * py3.y;
            r0.w += rx1.x * py3.z;
            r1.w += rx1.y * py3.z;
            r2.w += rx1.z * py3.z;
        }
        else
        {
            float4 py4 = kFastP4_6[p4];
            r0 += rx0 * py4.x; r1 += rx0 * py4.y; r2 += rx0 * py4.z; r3 += rx0 * py4.w; c4 += rx4 * py4;
        }
    }
    pr0 = 0u; pr1 = 0u;
    if (useDp)
    {
        StoreBits3(pr0, 0u,  3u, FastQuantRank(r0.x, ASTC_QUANT_5));
        StoreBits3(pr0, 3u,  3u, FastQuantRank(r0.y, ASTC_QUANT_5));
        StoreBits3(pr0, 6u,  3u, FastQuantRank(r0.z, ASTC_QUANT_5));
        StoreBits3(pr0, 9u,  3u, FastQuantRank(r1.x, ASTC_QUANT_5));
        StoreBits3(pr0, 12u, 3u, FastQuantRank(r1.y, ASTC_QUANT_5));
        StoreBits3(pr0, 15u, 3u, FastQuantRank(r1.z, ASTC_QUANT_5));
        StoreBits3(pr0, 18u, 3u, FastQuantRank(r2.x, ASTC_QUANT_5));
        StoreBits3(pr0, 21u, 3u, FastQuantRank(r2.y, ASTC_QUANT_5));
        StoreBits3(pr0, 24u, 3u, FastQuantRank(r2.z, ASTC_QUANT_5));

        StoreBits3(pr1, 0u,  3u, FastQuantRank(r3.x, ASTC_QUANT_5));
        StoreBits3(pr1, 3u,  3u, FastQuantRank(r3.y, ASTC_QUANT_5));
        StoreBits3(pr1, 6u,  3u, FastQuantRank(r3.z, ASTC_QUANT_5));
        StoreBits3(pr1, 9u,  3u, FastQuantRank(c4.x, ASTC_QUANT_5));
        StoreBits3(pr1, 12u, 3u, FastQuantRank(c4.y, ASTC_QUANT_5));
        StoreBits3(pr1, 15u, 3u, FastQuantRank(c4.z, ASTC_QUANT_5));
        StoreBits3(pr1, 18u, 3u, FastQuantRank(r0.w, ASTC_QUANT_5));
        StoreBits3(pr1, 21u, 3u, FastQuantRank(r1.w, ASTC_QUANT_5));
        StoreBits3(pr1, 24u, 3u, FastQuantRank(r2.w, ASTC_QUANT_5));
    }
    else
    {
        [loop] for (uint j = 0u; j < 4u; ++j)
        {
            float4 rowV = (j == 0u) ? r0 : ((j == 1u) ? r1 : ((j == 2u) ? r2 : r3));
            float tail = PickF4(c4, j);
            [loop] for (uint k = 0u; k < 5u; ++k)
            {
                float v = (k < 4u) ? PickF4(rowV, k) : tail;
                uint idx = is65 ? (j * 5u + k) : (k * 4u + j);
                StoreBits3(pr0, idx * 3u, 3u, FastQuantRank(v, ASTC_QUANT_5));
            }
        }
    }
}
#endif

// ---------- Direct weight-grid projectors (L1-cached, 0 LDS) ----------

void Project1P_4x4(uint2 origin, uint2 last, float4 mask, float4 e0, float4 proj, uint wq, uint bpr, out uint3 pr)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_NORM)
            float t = clamp(dot((float2)LoadPxNorm(origin, last, x, y) - e0.xy, proj.xy), -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float t = clamp(dot(((float4)LoadPxRgba(origin, last, x, y) - e0) * mask, proj), -0.15, 1.15);
#else
            float t = clamp(dot((float3)LoadPxRgb(origin, last, x, y) - e0.rgb, proj.rgb), -0.15, 1.15);
#endif
            rx += t * kFastP4_6[x];
        }
        float4 py = kFastP4_6[y];
        r0 += rx * py.x; r1 += rx * py.y; r2 += rx * py.z; r3 += rx * py.w;
    }
    pr = 0u;
    [loop] for (uint gyi = 0u; gyi < 4u; ++gyi)
    {
        float4 rowV = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : ((gyi == 2u) ? r2 : r3));
        StoreBits3(pr, (gyi * 4u + 0u) * bpr, bpr, FastQuantRank(rowV.x, wq));
        StoreBits3(pr, (gyi * 4u + 1u) * bpr, bpr, FastQuantRank(rowV.y, wq));
        StoreBits3(pr, (gyi * 4u + 2u) * bpr, bpr, FastQuantRank(rowV.z, wq));
        StoreBits3(pr, (gyi * 4u + 3u) * bpr, bpr, FastQuantRank(rowV.w, wq));
    }
}

void Project1P_4x4_Bilin16(uint2 origin, float3 e0, float3 proj, uint wq, uint bpr, out uint3 pr)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    pr = 0u;
    [loop] for (uint gy = 0u; gy < 4u; ++gy)
    {
        float py = min(basePos.y + (float)gy * (5.0 / 3.0), maxPos.y) * invSize.y;
        uint rowBits = 0u;
        [unroll] for (uint gx = 0u; gx < 4u; ++gx)
        {
            float px = min(basePos.x + (float)gx * (5.0 / 3.0), maxPos.x) * invSize.x;
            float3 rawRgb = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel).rgb);
#if defined(ASTC6_SRGB)
            float3 fp = ToSrgbBytesTile6(rawRgb);
#else
            float3 fp = rawRgb * 255.0;
#endif
            float t = clamp(dot(fp - e0, proj), -0.15, 1.15);
            rowBits |= FastQuantRank(t, wq) << (gx * bpr);
        }
        StoreBits3(pr, gy * 4u * bpr, 4u * bpr, rowBits);
    }
}

void Project1P_3x3_Bilin9_Q8(uint2 origin, float3 e0, float3 proj, out uint3 pr)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    pr = 0u;
    [loop] for (uint gy = 0u; gy < 3u; ++gy)
    {
        float py = min(basePos.y + (float)gy * 2.5, maxPos.y) * invSize.y;
        uint rowBits = 0u;
        [unroll] for (uint gx = 0u; gx < 3u; ++gx)
        {
            float px = min(basePos.x + (float)gx * 2.5, maxPos.x) * invSize.x;
            float3 rawRgb = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel).rgb);
#if defined(ASTC6_SRGB)
            float3 fp = ToSrgbBytesTile6(rawRgb);
#else
            float3 fp = rawRgb * 255.0;
#endif
            rowBits |= FastQuantRank(clamp(dot(fp - e0, proj), -0.15, 1.15), ASTC_QUANT_8) << (gx * 3u);
        }
        StoreBits3(pr, gy * 9u, 9u, rowBits);
    }
}

void Project1P_3x3_From4Corners_Q8(uint2 origin, uint2 last, float3 e0, float3 proj, out uint3 pr)
{
    uint x0 = origin.x, x1 = min(origin.x + 5u, last.x);
    uint y0 = origin.y, y1 = min(origin.y + 5u, last.y);
    float bias = -dot(e0, proj);
    float3 r00 = _AstcSourceTex.Load(int3(x0, y0, _AstcMipLevel)).rgb;
    float3 r10 = _AstcSourceTex.Load(int3(x1, y0, _AstcMipLevel)).rgb;
    float3 r01 = _AstcSourceTex.Load(int3(x0, y1, _AstcMipLevel)).rgb;
    float3 r11 = _AstcSourceTex.Load(int3(x1, y1, _AstcMipLevel)).rgb;
#if defined(ASTC6_SRGB)
    float3 p00 = ToSrgbFast255Tile6(r00), p10 = ToSrgbFast255Tile6(r10);
    float3 p01 = ToSrgbFast255Tile6(r01), p11 = ToSrgbFast255Tile6(r11);
#else
    float3 p00 = r00 * 255.0, p10 = r10 * 255.0;
    float3 p01 = r01 * 255.0, p11 = r11 * 255.0;
#endif
    float w00 = saturate(dot(p00, proj) + bias);
    float w10 = saturate(dot(p10, proj) + bias);
    float w01 = saturate(dot(p01, proj) + bias);
    float w11 = saturate(dot(p11, proj) + bias);
    float w10m = 0.5 * (w00 + w10);
    float w01m = 0.5 * (w00 + w01);
    float w11m = 0.25 * (w00 + w10 + w01 + w11);
    float w21m = 0.5 * (w10 + w11);
    float w12m = 0.5 * (w01 + w11);
    uint pk = (min((uint)(w00  * 7.0 + 0.5), 7u) <<  0u)
            | (min((uint)(w10m * 7.0 + 0.5), 7u) <<  3u)
            | (min((uint)(w10  * 7.0 + 0.5), 7u) <<  6u)
            | (min((uint)(w01m * 7.0 + 0.5), 7u) <<  9u)
            | (min((uint)(w11m * 7.0 + 0.5), 7u) << 12u)
            | (min((uint)(w21m * 7.0 + 0.5), 7u) << 15u)
            | (min((uint)(w01  * 7.0 + 0.5), 7u) << 18u)
            | (min((uint)(w12m * 7.0 + 0.5), 7u) << 21u)
            | (min((uint)(w11  * 7.0 + 0.5), 7u) << 24u);
    pr = uint3(pk, 0u, 0u);
}

void Project1P_4x4_Bilin16_Q8(uint2 origin, float3 e0, float3 proj, out uint3 pr)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    float3 prj7 = proj * 7.0;
    float bias7 = 0.5 - dot(e0, prj7);
    pr = 0u;
    [loop] for (uint gy = 0u; gy < 4u; ++gy)
    {
        float py = min(basePos.y + (float)gy * (5.0 / 3.0), maxPos.y) * invSize.y;
        uint rowBits = 0u;
        [unroll] for (uint gx = 0u; gx < 4u; ++gx)
        {
            float px = min(basePos.x + (float)gx * (5.0 / 3.0), maxPos.x) * invSize.x;
            float3 rawRgb = _AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel).rgb;
#if defined(ASTC6_SRGB)
            float3 fp = ToSrgbFast255Tile6(rawRgb);
#else
            float3 fp = rawRgb * 255.0;
#endif
            rowBits |= (uint)clamp(dot(fp, prj7) + bias7, 0.0, 7.0) << (gx * 3u);
        }
        StoreBits3(pr, gy * 12u, 12u, rowBits);
    }
}

void Project1P_6x2_2x6_Bilin12(uint2 origin, bool is62, float3 e0, float3 proj, out uint3 pr)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    pr = 0u;
    if (is62)
    {
        [loop] for (uint gy = 0u; gy < 2u; ++gy)
        {
            float py = min(basePos.y + (float)gy * 5.0, maxPos.y) * invSize.y;
            uint rowBits = 0u;
            [unroll] for (uint gx = 0u; gx < 6u; ++gx)
            {
                float px = min(basePos.x + (float)gx, maxPos.x) * invSize.x;
                float3 rawRgb = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel).rgb);
#if defined(ASTC6_SRGB)
                float3 fp = ToSrgbBytesTile6(rawRgb);
#else
                float3 fp = rawRgb * 255.0;
#endif
                float t = clamp(dot(fp - e0, proj), -0.15, 1.15);
                rowBits |= FastQuantRank(t, ASTC_QUANT_32) << (gx * 5u);
            }
            if (gy == 0u) pr.x = rowBits;
            else { pr.x |= rowBits << 30u; pr.y = rowBits >> 2u; }
        }
    }
    else
    {
        [loop] for (uint gy = 0u; gy < 6u; ++gy)
        {
            float py = min(basePos.y + (float)gy, maxPos.y) * invSize.y;
            uint pairBits = 0u;
            [unroll] for (uint gx = 0u; gx < 2u; ++gx)
            {
                float px = min(basePos.x + (float)gx * 5.0, maxPos.x) * invSize.x;
                float3 rawRgb = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel).rgb);
#if defined(ASTC6_SRGB)
                float3 fp = ToSrgbBytesTile6(rawRgb);
#else
                float3 fp = rawRgb * 255.0;
#endif
                float t = clamp(dot(fp - e0, proj), -0.15, 1.15);
                pairBits |= FastQuantRank(t, ASTC_QUANT_32) << (gx * 5u);
            }
            StoreBits3(pr, gy * 10u, 10u, pairBits);
        }
    }
}

void ProjectDP_3x3_Bilin9(
    uint2 origin, float3 mask0, float3 e0, float3 prj0,
    uint ccs, float e0c, float invC, uint wq, uint bpr,
    out uint3 pr0, out uint3 pr1)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint gy = 0u; gy < 3u; ++gy)
    {
        float py = min(basePos.y + (float)gy * 2.5, maxPos.y) * invSize.y;
        [loop] for (uint gx = 0u; gx < 3u; ++gx)
        {
            float px = min(basePos.x + (float)gx * 2.5, maxPos.x) * invSize.x;
            float3 rawRgb = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel).rgb);
#if defined(ASTC6_SRGB)
            float3 fp = ToSrgbBytesTile6(rawRgb);
#else
            float3 fp = rawRgb * 255.0;
#endif
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF3(fp, ccs) - e0c) * invC, -0.15, 1.15);
            uint idx = gy * 3u + gx;
            StoreBits3(pr0, idx * bpr, bpr, FastQuantRank(t0, wq));
            StoreBits3(pr1, idx * bpr, bpr, FastQuantRank(t1, wq));
        }
    }
}

void Project1P_5x5(uint2 origin, uint2 last, float4 mask, float4 e0, float4 proj, uint wq, uint bpr, out uint3 pr)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0, r4 = 0, c4 = 0; float c4_4 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx = 0; float rx4 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_NORM)
            float t = clamp(dot((float2)LoadPxNorm(origin, last, x, y) - e0.xy, proj.xy), -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float t = clamp(dot(((float4)LoadPxRgba(origin, last, x, y) - e0) * mask, proj), -0.15, 1.15);
#else
            float t = clamp(dot((float3)LoadPxRgb(origin, last, x, y) - e0.rgb, proj.rgb), -0.15, 1.15);
#endif
            rx += t * kFastP5_6Lo[x]; rx4 += t * kFastP5_6Hi[x];
        }
        float4 py = kFastP5_6Lo[y]; float py4 = kFastP5_6Hi[y];
        r0 += rx * py.x; r1 += rx * py.y; r2 += rx * py.z; r3 += rx * py.w; r4 += rx * py4;
        c4 += rx4 * py; c4_4 += rx4 * py4;
    }
    pr = 0u;
    [loop] for (uint gyi = 0u; gyi < 5u; ++gyi)
    {
        float4 rowV = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : ((gyi == 2u) ? r2 : ((gyi == 3u) ? r3 : r4)));
        float tail = (gyi < 4u) ? PickF4(c4, gyi) : c4_4;
        StoreBits3(pr, (gyi * 5u + 0u) * bpr, bpr, FastQuantRank(rowV.x, wq));
        StoreBits3(pr, (gyi * 5u + 1u) * bpr, bpr, FastQuantRank(rowV.y, wq));
        StoreBits3(pr, (gyi * 5u + 2u) * bpr, bpr, FastQuantRank(rowV.z, wq));
        StoreBits3(pr, (gyi * 5u + 3u) * bpr, bpr, FastQuantRank(rowV.w, wq));
        StoreBits3(pr, (gyi * 5u + 4u) * bpr, bpr, FastQuantRank(tail,   wq));
    }
}

void Project1P_6x3(uint2 origin, uint2 last, float4 mask, float4 e0, float4 proj, uint wq, uint bpr, out uint3 pr)
{
    pr = 0u;
    [loop] for (uint x = 0u; x < 6u; ++x)
    {
        float3 g = 0.0;
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
#if defined(ASTC6_NORM)
            float t = clamp(dot((float2)LoadPxNorm(origin, last, x, y) - e0.xy, proj.xy), -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float t = clamp(dot(((float4)LoadPxRgba(origin, last, x, y) - e0) * mask, proj), -0.15, 1.15);
#else
            float t = clamp(dot((float3)LoadPxRgb(origin, last, x, y) - e0.rgb, proj.rgb), -0.15, 1.15);
#endif
            g += t * kFastP3_6[y];
        }
        StoreBits3(pr, (0u * 6u + x) * bpr, bpr, FastQuantRank(g.x, wq));
        StoreBits3(pr, (1u * 6u + x) * bpr, bpr, FastQuantRank(g.y, wq));
        StoreBits3(pr, (2u * 6u + x) * bpr, bpr, FastQuantRank(g.z, wq));
    }
}

void Project1P_3x6(uint2 origin, uint2 last, float4 mask, float4 e0, float4 proj, uint wq, uint bpr, out uint3 pr)
{
    pr = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float3 g = 0.0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_NORM)
            float t = clamp(dot((float2)LoadPxNorm(origin, last, x, y) - e0.xy, proj.xy), -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float t = clamp(dot(((float4)LoadPxRgba(origin, last, x, y) - e0) * mask, proj), -0.15, 1.15);
#else
            float t = clamp(dot((float3)LoadPxRgb(origin, last, x, y) - e0.rgb, proj.rgb), -0.15, 1.15);
#endif
            g += t * kFastP3_6[x];
        }
        uint base = y * 3u;
        StoreBits3(pr, (base + 0u) * bpr, bpr, FastQuantRank(g.x, wq));
        StoreBits3(pr, (base + 1u) * bpr, bpr, FastQuantRank(g.y, wq));
        StoreBits3(pr, (base + 2u) * bpr, bpr, FastQuantRank(g.z, wq));
    }
}

void Project1P_X6(uint2 origin, uint2 last, uint gx, float4 mask, float4 e0, float4 proj, uint wq, uint bpr, out uint3 pr)
{
    pr = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 g03 = 0.0; float g4 = 0.0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_NORM)
            float t = clamp(dot((float2)LoadPxNorm(origin, last, x, y) - e0.xy, proj.xy), -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float t = clamp(dot(((float4)LoadPxRgba(origin, last, x, y) - e0) * mask, proj), -0.15, 1.15);
#else
            float t = clamp(dot((float3)LoadPxRgb(origin, last, x, y) - e0.rgb, proj.rgb), -0.15, 1.15);
#endif
            if (gx == 4u) { g03 += t * kFastP4_6[x]; }
            else          { g03 += t * kFastP5_6Lo[x]; g4 += t * kFastP5_6Hi[x]; }
        }
        uint base = y * gx;
        StoreBits3(pr, (base + 0u) * bpr, bpr, FastQuantRank(g03.x, wq));
        StoreBits3(pr, (base + 1u) * bpr, bpr, FastQuantRank(g03.y, wq));
        StoreBits3(pr, (base + 2u) * bpr, bpr, FastQuantRank(g03.z, wq));
        StoreBits3(pr, (base + 3u) * bpr, bpr, FastQuantRank(g03.w, wq));
        if (gx == 5u) StoreBits3(pr, (base + 4u) * bpr, bpr, FastQuantRank(g4, wq));
    }
}

void Project1P_6Y(uint2 origin, uint2 last, uint gy, float4 mask, float4 e0, float4 proj, uint wq, uint bpr, out uint3 pr)
{
    pr = 0u;
    [loop] for (uint x = 0u; x < 6u; ++x)
    {
        float4 g03 = 0.0; float g4 = 0.0;
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
#if defined(ASTC6_NORM)
            float t = clamp(dot((float2)LoadPxNorm(origin, last, x, y) - e0.xy, proj.xy), -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float t = clamp(dot(((float4)LoadPxRgba(origin, last, x, y) - e0) * mask, proj), -0.15, 1.15);
#else
            float t = clamp(dot((float3)LoadPxRgb(origin, last, x, y) - e0.rgb, proj.rgb), -0.15, 1.15);
#endif
            if (gy == 4u) { g03 += t * kFastP4_6[y]; }
            else          { g03 += t * kFastP5_6Lo[y]; g4 += t * kFastP5_6Hi[y]; }
        }
        StoreBits3(pr, (0u * 6u + x) * bpr, bpr, FastQuantRank(g03.x, wq));
        StoreBits3(pr, (1u * 6u + x) * bpr, bpr, FastQuantRank(g03.y, wq));
        StoreBits3(pr, (2u * 6u + x) * bpr, bpr, FastQuantRank(g03.z, wq));
        StoreBits3(pr, (3u * 6u + x) * bpr, bpr, FastQuantRank(g03.w, wq));
        if (gy == 5u) StoreBits3(pr, (4u * 6u + x) * bpr, bpr, FastQuantRank(g4, wq));
    }
}

void Project1P_54(uint2 origin, uint2 last, bool is54, float4 mask, float4 e0, float4 proj, uint wq, uint bpr, out uint3 pr)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0, c4 = 0;
    [loop] for (uint p4 = 0u; p4 < 6u; ++p4)
    {
        float4 rx = 0; float rx4 = 0;
        [loop] for (uint p5 = 0u; p5 < 6u; ++p5)
        {
            uint sx = is54 ? p5 : p4;
            uint sy = is54 ? p4 : p5;
#if defined(ASTC6_RGBA)
            float t = clamp(dot(((float4)LoadPxRgba(origin, last, sx, sy) - e0) * mask, proj), -0.15, 1.15);
#elif defined(ASTC6_NORM)
            float t = clamp(dot((float2)LoadPxNorm(origin, last, sx, sy) - e0.xy, proj.xy), -0.15, 1.15);
#else
            float t = clamp(dot((float3)LoadPxRgb(origin, last, sx, sy) - e0.rgb, proj.rgb), -0.15, 1.15);
#endif
            rx += t * kFastP5_6Lo[p5]; rx4 += t * kFastP5_6Hi[p5];
        }
        float4 py = kFastP4_6[p4];
        r0 += rx * py.x; r1 += rx * py.y; r2 += rx * py.z; r3 += rx * py.w; c4 += rx4 * py;
    }
    pr = 0u;
    [loop] for (uint j = 0u; j < 4u; ++j)
    {
        float4 rowV = (j == 0u) ? r0 : ((j == 1u) ? r1 : ((j == 2u) ? r2 : r3));
        float tail = PickF4(c4, j);
        [loop] for (uint k = 0u; k < 5u; ++k)
        {
            float v = (k < 4u) ? PickF4(rowV, k) : tail;
            uint idx = is54 ? (j * 5u + k) : (k * 4u + j);
            StoreBits3(pr, idx * bpr, bpr, FastQuantRank(v, wq));
        }
    }
}

void ProjectDP_4x4(
    uint2 origin, uint2 last, float4 mask0, float4 e0, float4 prj0,
    uint ccs, float e0c, float invC, uint wq, uint bpr,
    out uint3 pr0, out uint3 pr1)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0;
    float4 q0 = 0, q1 = 0, q2 = 0, q3 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        uint py = min(origin.y + y, last.y);
        float4 rx0 = 0, rx1 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_NORM)
            float4 fp = float4((float2)LoadPxNorm(origin, last, x, y), 0.0, 0.0);
            float t0 = clamp((fp.x - e0.x) * prj0.x, -0.15, 1.15);
            float t1 = clamp((fp.y - e0c) * invC, -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float4 raw = _AstcSourceTex.Load(int3(min(origin.x + x, last.x), py, _AstcMipLevel));
#if defined(ASTC6_SRGB)
            float4 fp = float4(ToSrgbFast255Tile6(raw.rgb), raw.a * 255.0);
#else
            float4 fp = raw * 255.0;
#endif
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#else
            float3 raw = _AstcSourceTex.Load(int3(min(origin.x + x, last.x), py, _AstcMipLevel)).rgb;
#if defined(ASTC6_SRGB)
            float4 fp = float4(ToSrgbFast255Tile6(raw), 0.0);
#else
            float4 fp = float4(raw * 255.0, 0.0);
#endif
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#endif
            float4 pxw = kFastP4_6[x];
            rx0 += t0 * pxw;
            rx1 += t1 * pxw;
        }
        float4 pyw = kFastP4_6[y];
        r0 += rx0 * pyw.x; r1 += rx0 * pyw.y; r2 += rx0 * pyw.z; r3 += rx0 * pyw.w;
        q0 += rx1 * pyw.x; q1 += rx1 * pyw.y; q2 += rx1 * pyw.z; q3 += rx1 * pyw.w;
    }
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < 4u; ++gyi)
    {
        float4 rv0 = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : ((gyi == 2u) ? r2 : r3));
        float4 rv1 = (gyi == 0u) ? q0 : ((gyi == 1u) ? q1 : ((gyi == 2u) ? q2 : q3));
        uint base = gyi * 4u;
        StoreBits3(pr0, (base + 0u) * bpr, bpr, FastQuantRank(rv0.x, wq));
        StoreBits3(pr0, (base + 1u) * bpr, bpr, FastQuantRank(rv0.y, wq));
        StoreBits3(pr0, (base + 2u) * bpr, bpr, FastQuantRank(rv0.z, wq));
        StoreBits3(pr0, (base + 3u) * bpr, bpr, FastQuantRank(rv0.w, wq));
        StoreBits3(pr1, (base + 0u) * bpr, bpr, FastQuantRank(rv1.x, wq));
        StoreBits3(pr1, (base + 1u) * bpr, bpr, FastQuantRank(rv1.y, wq));
        StoreBits3(pr1, (base + 2u) * bpr, bpr, FastQuantRank(rv1.z, wq));
        StoreBits3(pr1, (base + 3u) * bpr, bpr, FastQuantRank(rv1.w, wq));
    }
}

void ProjectDP_3x3(
    uint2 origin, uint2 last, float4 mask0, float4 e0, float4 prj0,
    uint ccs, float e0c, float invC, uint wq, uint bpr,
    out uint3 pr0, out uint3 pr1)
{
    float3 r0 = 0, r1 = 0, r2 = 0;
    float3 q0 = 0, q1 = 0, q2 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float3 rx0 = 0, rx1 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_RGBA)
            float4 fp = (float4)LoadPxRgba(origin, last, x, y);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#else
            float4 fp = float4((float3)LoadPxRgb(origin, last, x, y), 0.0);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#endif
            float3 pxw = kFastP3_6[x];
            rx0 += t0 * pxw;
            rx1 += t1 * pxw;
        }
        float3 py = kFastP3_6[y];
        r0 += rx0 * py.x; r1 += rx0 * py.y; r2 += rx0 * py.z;
        q0 += rx1 * py.x; q1 += rx1 * py.y; q2 += rx1 * py.z;
    }
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < 3u; ++gyi)
    {
        float3 rv0 = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : r2);
        float3 rv1 = (gyi == 0u) ? q0 : ((gyi == 1u) ? q1 : q2);
        uint base = gyi * 3u;
        StoreBits3(pr0, (base + 0u) * bpr, bpr, FastQuantRank(rv0.x, wq));
        StoreBits3(pr0, (base + 1u) * bpr, bpr, FastQuantRank(rv0.y, wq));
        StoreBits3(pr0, (base + 2u) * bpr, bpr, FastQuantRank(rv0.z, wq));
        StoreBits3(pr1, (base + 0u) * bpr, bpr, FastQuantRank(rv1.x, wq));
        StoreBits3(pr1, (base + 1u) * bpr, bpr, FastQuantRank(rv1.y, wq));
        StoreBits3(pr1, (base + 2u) * bpr, bpr, FastQuantRank(rv1.z, wq));
    }
}

void ProjectDP_4x3_3x4_Norm(
    uint2 origin, uint2 last, uint validW, uint validH, bool is43,
    uint2 minLA, uint2 maxLA,
    out uint3 pr0, out uint3 pr1, out float2 ne0, out float2 ne1)
{
    float2 dE0 = (float2)minLA, dE1 = (float2)maxLA;
    float invL = (dE1.x > dE0.x) ? (1.0 / (dE1.x - dE0.x)) : 0.0;
    float invA = (dE1.y > dE0.y) ? (1.0 / (dE1.y - dE0.y)) : 0.0;
    float4 r0 = 0, r1 = 0, r2 = 0;
    float4 q0 = 0, q1 = 0, q2 = 0;
    [loop] for (uint p3 = 0u; p3 < 6u; ++p3)
    {
        float4 rx0 = 0, rx1 = 0;
        [loop] for (uint p4 = 0u; p4 < 6u; ++p4)
        {
            uint sx = is43 ? p4 : p3;
            uint sy = is43 ? p3 : p4;
            float2 fp = (float2)LoadPxNorm(origin, last, sx, sy);
            float t0 = clamp((fp.x - dE0.x) * invL, -0.15, 1.15);
            float t1 = clamp((fp.y - dE0.y) * invA, -0.15, 1.15);
            float4 pw = kFastP4_6[p4];
            rx0 += t0 * pw;
            rx1 += t1 * pw;
        }
        float3 py = kFastP3_6[p3];
        r0 += rx0 * py.x; r1 += rx0 * py.y; r2 += rx0 * py.z;
        q0 += rx1 * py.x; q1 += rx1 * py.y; q2 += rx1 * py.z;
    }
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint j = 0u; j < 3u; ++j)
    {
        float4 rv0 = (j == 0u) ? r0 : ((j == 1u) ? r1 : r2);
        float4 rv1 = (j == 0u) ? q0 : ((j == 1u) ? q1 : q2);
        [loop] for (uint k = 0u; k < 4u; ++k)
        {
            uint idx = is43 ? (j * 4u + k) : (k * 3u + j);
            StoreBits3(pr0, idx * 3u, 3u, FastQuantRank(PickF4(rv0, k), ASTC_QUANT_8));
            StoreBits3(pr1, idx * 3u, 3u, FastQuantRank(PickF4(rv1, k), ASTC_QUANT_8));
        }
    }
    float sw0 = 0, sw20 = 0, sw1 = 0, sw21 = 0, nTot = (float)(validW * validH);
    float2 sp = 0, swp0 = 0, swp1 = 0;
    [loop] for (uint yr = 0u; yr < validH; ++yr)
    {
        uint4 wa03, wb03; uint2 wa45, wb45;
        if (is43) { EvalGridRow_4x3(pr0, 3u, ASTC_QUANT_8, yr, wa03, wa45); EvalGridRow_4x3(pr1, 3u, ASTC_QUANT_8, yr, wb03, wb45); }
        else      { EvalGridRow_3x4(pr0, 3u, ASTC_QUANT_8, yr, wa03, wa45); EvalGridRow_3x4(pr1, 3u, ASTC_QUANT_8, yr, wb03, wb45); }
        [loop] for (uint xr = 0u; xr < validW; ++xr)
        {
            float wf0 = (float)PickFastRowW6(wa03, wa45, xr) * (1.0 / 64.0);
            float wf1 = (float)PickFastRowW6(wb03, wb45, xr) * (1.0 / 64.0);
            float2 fp = (float2)LoadPxNorm(origin, last, xr, yr);
            sp += fp; sw0 += wf0; sw20 += wf0 * wf0; swp0 += fp * wf0;
            sw1 += wf1; sw21 += wf1 * wf1; swp1 += fp * wf1;
        }
    }
    ne0 = dE0; ne1 = dE1;
    float dt0 = nTot * sw20 - sw0 * sw0;
    if (dt0 > 1e-4) { float d0 = (nTot * swp0.x - sw0 * sp.x) / dt0; ne0.x = clamp((sp.x - d0 * sw0) / nTot, 0.0, 255.0); ne1.x = clamp(ne0.x + d0, 0.0, 255.0); }
    float dt1 = nTot * sw21 - sw1 * sw1;
    if (dt1 > 1e-4) { float d1 = (nTot * swp1.y - sw1 * sp.y) / dt1; ne0.y = clamp((sp.y - d1 * sw1) / nTot, 0.0, 255.0); ne1.y = clamp(ne0.y + d1, 0.0, 255.0); }
}

void ProjectDP_3x3_Norm_Bilin9(
    uint2 origin, uint2 minLA, uint2 maxLA, out uint3 pr0, out uint3 pr1)
{
    float2 sz = float2(_AstcSrcWidth, _AstcSrcHeight);
    float2 invSize = rcp(sz);
    float2 maxPos = sz - 0.5;
    float2 basePos = (float2)origin + 0.5;
    float2 dE0 = (float2)minLA;
    float2 sp = (float2)(maxLA - minLA);
    float2 invSpan = float2((sp.x > 0.0) ? rcp(sp.x) : 0.0, (sp.y > 0.0) ? rcp(sp.y) : 0.0);
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint gy = 0u; gy < 3u; ++gy)
    {
        float py = min(basePos.y + (float)gy * 2.5, maxPos.y) * invSize.y;
        uint row0 = 0u, row1 = 0u;
        [unroll] for (uint gx = 0u; gx < 3u; ++gx)
        {
            float px = min(basePos.x + (float)gx * 2.5, maxPos.x) * invSize.x;
            float2 fp = saturate(_AstcSourceTex.SampleLevel(sampler_LinearClamp, float2(px, py), (float)_AstcMipLevel).rg).yx * 255.0;
            float2 t = saturate((fp - dE0) * invSpan);
            row0 |= FastQuantRank(t.x, ASTC_QUANT_16) << (gx * 4u);
            row1 |= FastQuantRank(t.y, ASTC_QUANT_16) << (gx * 4u);
        }
        StoreBits3(pr0, gy * 12u, 12u, row0);
        StoreBits3(pr1, gy * 12u, 12u, row1);
    }
}

void ProjectDP_3x3_NormRefit(
    uint2 origin, uint2 last, uint validW, uint validH, bool doRefit,
    uint2 minLA, uint2 maxLA,
    out uint3 pr0, out uint3 pr1, out float2 ne0, out float2 ne1)
{
    float2 dE0 = (float2)minLA, dE1 = (float2)maxLA;
    float invL = (dE1.x > dE0.x) ? (1.0 / (dE1.x - dE0.x)) : 0.0;
    float invA = (dE1.y > dE0.y) ? (1.0 / (dE1.y - dE0.y)) : 0.0;
    float3 r0 = 0, r1 = 0, r2 = 0;
    float3 q0 = 0, q1 = 0, q2 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float3 rx0 = 0, rx1 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float2 fp = (float2)LoadPxNorm(origin, last, x, y);
            float t0 = clamp((fp.x - dE0.x) * invL, -0.15, 1.15);
            float t1 = clamp((fp.y - dE0.y) * invA, -0.15, 1.15);
            float3 pxw = kFastP3_6[x];
            rx0 += t0 * pxw;
            rx1 += t1 * pxw;
        }
        float3 py = kFastP3_6[y];
        r0 += rx0 * py.x; r1 += rx0 * py.y; r2 += rx0 * py.z;
        q0 += rx1 * py.x; q1 += rx1 * py.y; q2 += rx1 * py.z;
    }
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < 3u; ++gyi)
    {
        float3 rv0 = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : r2);
        float3 rv1 = (gyi == 0u) ? q0 : ((gyi == 1u) ? q1 : q2);
        uint base = gyi * 3u;
        StoreBits3(pr0, (base + 0u) * 4u, 4u, FastQuantRank(rv0.x, ASTC_QUANT_16));
        StoreBits3(pr0, (base + 1u) * 4u, 4u, FastQuantRank(rv0.y, ASTC_QUANT_16));
        StoreBits3(pr0, (base + 2u) * 4u, 4u, FastQuantRank(rv0.z, ASTC_QUANT_16));
        StoreBits3(pr1, (base + 0u) * 4u, 4u, FastQuantRank(rv1.x, ASTC_QUANT_16));
        StoreBits3(pr1, (base + 1u) * 4u, 4u, FastQuantRank(rv1.y, ASTC_QUANT_16));
        StoreBits3(pr1, (base + 2u) * 4u, 4u, FastQuantRank(rv1.z, ASTC_QUANT_16));
    }
    ne0 = dE0; ne1 = dE1;
    if (doRefit)
    {
        float sw0 = 0, sw20 = 0, sw1 = 0, sw21 = 0, nTot = (float)(validW * validH);
        float2 sp = 0, swp0 = 0, swp1 = 0;
        [loop] for (uint yr = 0u; yr < validH; ++yr)
        {
            uint4 wa03, wb03; uint2 wa45, wb45;
            EvalGridRow_3x3(pr0, 4u, ASTC_QUANT_16, yr, wa03, wa45);
            EvalGridRow_3x3(pr1, 4u, ASTC_QUANT_16, yr, wb03, wb45);
            [loop] for (uint xr = 0u; xr < validW; ++xr)
            {
                float wf0 = (float)PickFastRowW6(wa03, wa45, xr) * (1.0 / 64.0);
                float wf1 = (float)PickFastRowW6(wb03, wb45, xr) * (1.0 / 64.0);
                float2 fp = (float2)LoadPxNorm(origin, last, xr, yr);
                sp += fp; sw0 += wf0; sw20 += wf0 * wf0; swp0 += fp * wf0;
                sw1 += wf1; sw21 += wf1 * wf1; swp1 += fp * wf1;
            }
        }
        float dt0 = nTot * sw20 - sw0 * sw0;
        if (dt0 > 1e-4) { float d0 = (nTot * swp0.x - sw0 * sp.x) / dt0; ne0.x = clamp((sp.x - d0 * sw0) / nTot, 0.0, 255.0); ne1.x = clamp(ne0.x + d0, 0.0, 255.0); }
        float dt1 = nTot * sw21 - sw1 * sw1;
        if (dt1 > 1e-4) { float d1 = (nTot * swp1.y - sw1 * sp.y) / dt1; ne0.y = clamp((sp.y - d1 * sw1) / nTot, 0.0, 255.0); ne1.y = clamp(ne0.y + d1, 0.0, 255.0); }
    }
}

void ProjectDP_55(
    uint2 origin, uint2 last, float4 mask0, float4 e0, float4 prj0,
    uint ccs, float e0c, float invC, uint wq, uint bpr,
    out uint3 pr0, out uint3 pr1)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0, r4 = 0, rc4 = 0; float rc44 = 0.0;
    float4 q0 = 0, q1 = 0, q2 = 0, q3 = 0, q4 = 0, qc4 = 0; float qc44 = 0.0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx0 = 0, rx1 = 0; float rx0_4 = 0, rx1_4 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_NORM)
            float4 fp = float4((float2)LoadPxNorm(origin, last, x, y), 0.0, 0.0);
            float t0 = clamp((fp.x - e0.x) * prj0.x, -0.15, 1.15);
            float t1 = clamp((fp.y - e0c) * invC, -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float4 fp = (float4)LoadPxRgba(origin, last, x, y);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#else
            float4 fp = float4((float3)LoadPxRgb(origin, last, x, y), 0.0);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#endif
            float4 pxLo = kFastP5_6Lo[x]; float pxHi = kFastP5_6Hi[x];
            rx0 += t0 * pxLo; rx0_4 += t0 * pxHi;
            rx1 += t1 * pxLo; rx1_4 += t1 * pxHi;
        }
        float4 pyLo = kFastP5_6Lo[y]; float pyHi = kFastP5_6Hi[y];
        r0 += rx0 * pyLo.x; r1 += rx0 * pyLo.y; r2 += rx0 * pyLo.z; r3 += rx0 * pyLo.w; r4 += rx0 * pyHi;
        rc4 += rx0_4 * pyLo; rc44 += rx0_4 * pyHi;
        q0 += rx1 * pyLo.x; q1 += rx1 * pyLo.y; q2 += rx1 * pyLo.z; q3 += rx1 * pyLo.w; q4 += rx1 * pyHi;
        qc4 += rx1_4 * pyLo; qc44 += rx1_4 * pyHi;
    }
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < 5u; ++gyi)
    {
        float4 rv0 = (gyi==0u)?r0:((gyi==1u)?r1:((gyi==2u)?r2:((gyi==3u)?r3:r4)));
        float4 rv1 = (gyi==0u)?q0:((gyi==1u)?q1:((gyi==2u)?q2:((gyi==3u)?q3:q4)));
        float tail0 = (gyi < 4u) ? PickF4(rc4, gyi) : rc44;
        float tail1 = (gyi < 4u) ? PickF4(qc4, gyi) : qc44;
        uint base = gyi * 5u;
        StoreBits3(pr0, (base + 0u) * bpr, bpr, FastQuantRank(rv0.x, wq));
        StoreBits3(pr0, (base + 1u) * bpr, bpr, FastQuantRank(rv0.y, wq));
        StoreBits3(pr0, (base + 2u) * bpr, bpr, FastQuantRank(rv0.z, wq));
        StoreBits3(pr0, (base + 3u) * bpr, bpr, FastQuantRank(rv0.w, wq));
        StoreBits3(pr0, (base + 4u) * bpr, bpr, FastQuantRank(tail0, wq));
        StoreBits3(pr1, (base + 0u) * bpr, bpr, FastQuantRank(rv1.x, wq));
        StoreBits3(pr1, (base + 1u) * bpr, bpr, FastQuantRank(rv1.y, wq));
        StoreBits3(pr1, (base + 2u) * bpr, bpr, FastQuantRank(rv1.z, wq));
        StoreBits3(pr1, (base + 3u) * bpr, bpr, FastQuantRank(rv1.w, wq));
        StoreBits3(pr1, (base + 4u) * bpr, bpr, FastQuantRank(tail1, wq));
    }
}

void ProjectDP_54(
    uint2 origin, uint2 last, bool is54, float4 mask0, float4 e0, float4 prj0,
    uint ccs, float e0c, float invC, uint wq, uint bpr,
    out uint3 pr0, out uint3 pr1)
{
    float4 r0 = 0, r1 = 0, r2 = 0, r3 = 0, c4 = 0;
    float4 q0 = 0, q1 = 0, q2 = 0, q3 = 0, d4 = 0;
    [loop] for (uint p4 = 0u; p4 < 6u; ++p4)
    {
        float4 rx0 = 0, rx1 = 0; float rx0_4 = 0, rx1_4 = 0;
        [loop] for (uint p5 = 0u; p5 < 6u; ++p5)
        {
            uint sx = is54 ? p5 : p4;
            uint sy = is54 ? p4 : p5;
#if defined(ASTC6_NORM)
            float4 fp = float4((float2)LoadPxNorm(origin, last, sx, sy), 0.0, 0.0);
            float t0 = clamp((fp.x - e0.x) * prj0.x, -0.15, 1.15);
            float t1 = clamp((fp.y - e0c) * invC, -0.15, 1.15);
#elif defined(ASTC6_RGBA)
            float4 fp = (float4)LoadPxRgba(origin, last, sx, sy);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#else
            float4 fp = float4((float3)LoadPxRgb(origin, last, sx, sy), 0.0);
            float t0 = clamp(dot((fp - e0) * mask0, prj0), -0.15, 1.15);
            float t1 = clamp((PickF4(fp, ccs) - e0c) * invC, -0.15, 1.15);
#endif
            float4 pxLo = kFastP5_6Lo[p5]; float pxHi = kFastP5_6Hi[p5];
            rx0 += t0 * pxLo; rx0_4 += t0 * pxHi;
            rx1 += t1 * pxLo; rx1_4 += t1 * pxHi;
        }
        float4 py = kFastP4_6[p4];
        r0 += rx0 * py.x; r1 += rx0 * py.y; r2 += rx0 * py.z; r3 += rx0 * py.w; c4 += rx0_4 * py;
        q0 += rx1 * py.x; q1 += rx1 * py.y; q2 += rx1 * py.z; q3 += rx1 * py.w; d4 += rx1_4 * py;
    }
    pr0 = 0u; pr1 = 0u;
    [loop] for (uint j = 0u; j < 4u; ++j)
    {
        float4 rv0 = (j == 0u) ? r0 : ((j == 1u) ? r1 : ((j == 2u) ? r2 : r3));
        float4 rv1 = (j == 0u) ? q0 : ((j == 1u) ? q1 : ((j == 2u) ? q2 : q3));
        float tail0 = PickF4(c4, j);
        float tail1 = PickF4(d4, j);
        [loop] for (uint k = 0u; k < 5u; ++k)
        {
            float v0 = (k < 4u) ? PickF4(rv0, k) : tail0;
            float v1 = (k < 4u) ? PickF4(rv1, k) : tail1;
            uint idx = is54 ? (j * 5u + k) : (k * 4u + j);
            StoreBits3(pr0, idx * bpr, bpr, FastQuantRank(v0, wq));
            StoreBits3(pr1, idx * bpr, bpr, FastQuantRank(v1, wq));
        }
    }
}

// ---------- Single-channel plane-1 weight grid projectors ----------

float ReadChanTile6(uint2 origin, uint2 last, uint x, uint y, uint ccs)
{
    float val = 0.0;
#if defined(ASTC6_NORM)
    val = (float)LoadPxNorm(origin, last, x, y).y;
#elif defined(ASTC6_RGBA)
    val = PickF4((float4)LoadPxRgba(origin, last, x, y), ccs);
#else
    val = PickF3((float3)LoadPxRgb(origin, last, x, y), ccs);
#endif
    return val;
}

void ProjectChan_4x4(uint2 origin, uint2 last, uint ccs, float e0c, float invC, uint wq, uint bpr, out uint3 pr1)
{
    float4 b0 = 0, b1 = 0, b2 = 0, b3 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 xb = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float t1 = clamp((ReadChanTile6(origin, last, x, y, ccs) - e0c) * invC, -0.15, 1.15);
            xb += t1 * kFastP4_6[x];
        }
        float4 py = kFastP4_6[y];
        b0 += xb * py.x; b1 += xb * py.y; b2 += xb * py.z; b3 += xb * py.w;
    }
    pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < 4u; ++gyi)
    {
        float4 vb = (gyi == 0u) ? b0 : ((gyi == 1u) ? b1 : ((gyi == 2u) ? b2 : b3));
        StoreBits3(pr1, (gyi * 4u + 0u) * bpr, bpr, FastQuantRank(vb.x, wq));
        StoreBits3(pr1, (gyi * 4u + 1u) * bpr, bpr, FastQuantRank(vb.y, wq));
        StoreBits3(pr1, (gyi * 4u + 2u) * bpr, bpr, FastQuantRank(vb.z, wq));
        StoreBits3(pr1, (gyi * 4u + 3u) * bpr, bpr, FastQuantRank(vb.w, wq));
    }
}

void ProjectChan_X6(uint2 origin, uint2 last, uint gx, uint ccs, float e0c, float invC, uint wq, uint bpr, out uint3 pr1)
{
    pr1 = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 gb = 0; float gb4 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float t1 = clamp((ReadChanTile6(origin, last, x, y, ccs) - e0c) * invC, -0.15, 1.15);
            if (gx == 4u) gb += t1 * kFastP4_6[x];
            else          { gb += t1 * kFastP5_6Lo[x]; gb4 += t1 * kFastP5_6Hi[x]; }
        }
        uint base = y * gx;
        StoreBits3(pr1, (base + 0u) * bpr, bpr, FastQuantRank(gb.x, wq));
        StoreBits3(pr1, (base + 1u) * bpr, bpr, FastQuantRank(gb.y, wq));
        StoreBits3(pr1, (base + 2u) * bpr, bpr, FastQuantRank(gb.z, wq));
        StoreBits3(pr1, (base + 3u) * bpr, bpr, FastQuantRank(gb.w, wq));
        if (gx == 5u) StoreBits3(pr1, (base + 4u) * bpr, bpr, FastQuantRank(gb4, wq));
    }
}

void ProjectChan_6Y(uint2 origin, uint2 last, uint gy, uint ccs, float e0c, float invC, uint wq, uint bpr, out uint3 pr1)
{
    pr1 = 0u;
    [loop] for (uint x = 0u; x < 6u; ++x)
    {
        float4 gb = 0; float gb4 = 0;
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
            float t1 = clamp((ReadChanTile6(origin, last, x, y, ccs) - e0c) * invC, -0.15, 1.15);
            if (gy == 4u) gb += t1 * kFastP4_6[y];
            else          { gb += t1 * kFastP5_6Lo[y]; gb4 += t1 * kFastP5_6Hi[y]; }
        }
        StoreBits3(pr1, (0u * 6u + x) * bpr, bpr, FastQuantRank(gb.x, wq));
        StoreBits3(pr1, (1u * 6u + x) * bpr, bpr, FastQuantRank(gb.y, wq));
        StoreBits3(pr1, (2u * 6u + x) * bpr, bpr, FastQuantRank(gb.z, wq));
        StoreBits3(pr1, (3u * 6u + x) * bpr, bpr, FastQuantRank(gb.w, wq));
        if (gy == 5u) StoreBits3(pr1, (4u * 6u + x) * bpr, bpr, FastQuantRank(gb4, wq));
    }
}

void ProjectChan_5x4(uint2 origin, uint2 last, uint ccs, float e0c, float invC, uint wq, uint bpr, out uint3 pr1)
{
    float4 b0 = 0, b1 = 0, b2 = 0, b3 = 0, bc4 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 xb = 0; float xb4 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float t1 = clamp((ReadChanTile6(origin, last, x, y, ccs) - e0c) * invC, -0.15, 1.15);
            xb += t1 * kFastP5_6Lo[x]; xb4 += t1 * kFastP5_6Hi[x];
        }
        float4 py = kFastP4_6[y];
        b0 += xb * py.x; b1 += xb * py.y; b2 += xb * py.z; b3 += xb * py.w; bc4 += xb4 * py;
    }
    pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < 4u; ++gyi)
    {
        float4 vb = (gyi==0u)?b0:((gyi==1u)?b1:((gyi==2u)?b2:b3));
        StoreBits3(pr1, (gyi * 5u + 0u) * bpr, bpr, FastQuantRank(vb.x, wq));
        StoreBits3(pr1, (gyi * 5u + 1u) * bpr, bpr, FastQuantRank(vb.y, wq));
        StoreBits3(pr1, (gyi * 5u + 2u) * bpr, bpr, FastQuantRank(vb.z, wq));
        StoreBits3(pr1, (gyi * 5u + 3u) * bpr, bpr, FastQuantRank(vb.w, wq));
        StoreBits3(pr1, (gyi * 5u + 4u) * bpr, bpr, FastQuantRank(PickF4(bc4, gyi), wq));
    }
}

void ProjectChan_4x5(uint2 origin, uint2 last, uint ccs, float e0c, float invC, uint wq, uint bpr, out uint3 pr1)
{
    float4 b0 = 0, b1 = 0, b2 = 0, b3 = 0, b4 = 0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 xb = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float t1 = clamp((ReadChanTile6(origin, last, x, y, ccs) - e0c) * invC, -0.15, 1.15);
            xb += t1 * kFastP4_6[x];
        }
        float4 py = kFastP5_6Lo[y]; float py4 = kFastP5_6Hi[y];
        b0 += xb * py.x; b1 += xb * py.y; b2 += xb * py.z; b3 += xb * py.w; b4 += xb * py4;
    }
    pr1 = 0u;
    [loop] for (uint gyi = 0u; gyi < 5u; ++gyi)
    {
        float4 vb = (gyi==0u)?b0:((gyi==1u)?b1:((gyi==2u)?b2:((gyi==3u)?b3:b4)));
        StoreBits3(pr1, (gyi * 4u + 0u) * bpr, bpr, FastQuantRank(vb.x, wq));
        StoreBits3(pr1, (gyi * 4u + 1u) * bpr, bpr, FastQuantRank(vb.y, wq));
        StoreBits3(pr1, (gyi * 4u + 2u) * bpr, bpr, FastQuantRank(vb.z, wq));
        StoreBits3(pr1, (gyi * 4u + 3u) * bpr, bpr, FastQuantRank(vb.w, wq));
    }
}

// ---------- Partitioned (2P / 3P) endpoint-init and projection helpers ----------

#if defined(ASTC6_USE_HV2P) || defined(ASTC6_USE_P2)
void Init2PEndpointsRgb(uint2 origin, uint2 last, uint3 p2e, out float3 e0_0, out float3 e1_0, out float3 e0_1, out float3 e1_1)
{
    e0_0 = 0; e1_0 = 0; e0_1 = 0; e1_1 = 0;
    [loop] for (uint pt = 0u; pt < 2u; ++pt)
    {
        float3 s = 0, lo = 255.0, hi = 0.0; float n = 0;
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
            [loop] for (uint x = 0u; x < 6u; ++x)
            {
                if (GetPart2Bit6(p2e, y * 6u + x) != pt) continue;
                float3 p = (float3)LoadPxRgb(origin, last, x, y);
                s += p; lo = min(lo, p); hi = max(hi, p); n += 1.0;
            }
        }
        float3 mu = s / max(n, 1.0), span = hi - lo;
        uint axC = (span.g > span.r && span.g >= span.b) ? 1u : ((span.b > span.r) ? 2u : 0u);
        float3 cov = 0;
        [loop] for (uint y2 = 0u; y2 < 6u; ++y2)
        {
            [loop] for (uint x2 = 0u; x2 < 6u; ++x2)
            {
                if (GetPart2Bit6(p2e, y2 * 6u + x2) != pt) continue;
                float3 d = (float3)LoadPxRgb(origin, last, x2, y2) - mu;
                cov += d * PickF3(d, axC);
            }
        }
        float covAx = PickF3(cov, axC);
        float3 slope = (covAx > 1e-4) ? (cov / covAx) : (span / max(PickF3(span, axC), 1.0));
        float muAx = PickF3(mu, axC);
        float3 aE = clamp(mu + slope * (PickF3(lo, axC) - muAx), 0.0, 255.0);
        float3 bE = clamp(mu + slope * (PickF3(hi, axC) - muAx), 0.0, 255.0);
        if (pt == 0u) { e0_0 = aE; e1_0 = bE; } else { e0_1 = aE; e1_1 = bE; }
    }
}

void Project2P_6x6_Q2_Bit36_Rgb(uint2 origin, uint2 last, uint3 p2e, float3 q0_0, float3 p0, float3 q0_1, float3 p1, out uint2 pr)
{
    pr = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint idx = y * 6u + x;
            uint pt = GetPart2Bit6(p2e, idx);
            float3 px = (float3)LoadPxRgb(origin, last, x, y);
            float t = saturate((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1));
            StoreBit36(pr, idx, (t >= 0.5) ? 1u : 0u);
        }
    }
}

void Project2P_6x6_Q3_Rgb(uint2 origin, uint2 last, uint3 p2e, float3 q0_0, float3 p0, float3 q0_1, float3 p1, out uint3 pr)
{
    pr = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint idx = y * 6u + x;
            uint pt = GetPart2Bit6(p2e, idx);
            float3 px = (float3)LoadPxRgb(origin, last, x, y);
            float t = saturate((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1));
            StoreBits3(pr, idx * 2u, 2u, FastQuantRank(t, ASTC_QUANT_3));
        }
    }
}

void Project2P_5x5_Q4_Rgb(uint2 origin, uint2 last, uint3 p2e, float3 q0_0, float3 p0, float3 q0_1, float3 p1, out uint3 pr)
{
    float4 r0=0, r1=0, r2=0, r3=0, r4=0, c4=0; float c4_4=0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx = 0; float rx4 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint pt = GetPart2Bit6(p2e, y * 6u + x);
            float3 px = (float3)LoadPxRgb(origin, last, x, y);
            float t = clamp((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1), -0.15, 1.15);
            rx += t * kFastP5_6Lo[x]; rx4 += t * kFastP5_6Hi[x];
        }
        float4 py = kFastP5_6Lo[y]; float py4 = kFastP5_6Hi[y];
        r0 += rx * py.x; r1 += rx * py.y; r2 += rx * py.z; r3 += rx * py.w; r4 += rx * py4;
        c4 += rx4 * py; c4_4 += rx4 * py4;
    }
    pr = 0u;
    [loop] for (uint gyi = 0u; gyi < 5u; ++gyi)
    {
        float4 rowV = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : ((gyi == 2u) ? r2 : ((gyi == 3u) ? r3 : r4)));
        float tail = (gyi < 4u) ? PickF4(c4, gyi) : c4_4;
        StoreBits3(pr, (gyi * 5u + 0u) * 2u, 2u, FastQuantRank(rowV.x, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 1u) * 2u, 2u, FastQuantRank(rowV.y, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 2u) * 2u, 2u, FastQuantRank(rowV.z, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 3u) * 2u, 2u, FastQuantRank(rowV.w, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 4u) * 2u, 2u, FastQuantRank(tail,   ASTC_QUANT_4));
    }
}

void Project2P_Dir_Rgb(uint2 origin, uint2 last, uint3 p2e, bool is65, uint wq, uint bpr, float3 q0_0, float3 p0, float3 q0_1, float3 p1, out uint3 pr)
{
    pr = 0u;
    if (is65)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float4 g = 0; float g4 = 0;
            [loop] for (uint y = 0u; y < 6u; ++y)
            {
                uint pt = GetPart2Bit6(p2e, y * 6u + x);
                float3 px = (float3)LoadPxRgb(origin, last, x, y);
                float t = clamp((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1), -0.15, 1.15);
                g += t * kFastP5_6Lo[y]; g4 += t * kFastP5_6Hi[y];
            }
            StoreBits3(pr, (0u * 6u + x) * bpr, bpr, FastQuantRank(g.x, wq));
            StoreBits3(pr, (1u * 6u + x) * bpr, bpr, FastQuantRank(g.y, wq));
            StoreBits3(pr, (2u * 6u + x) * bpr, bpr, FastQuantRank(g.z, wq));
            StoreBits3(pr, (3u * 6u + x) * bpr, bpr, FastQuantRank(g.w, wq));
            StoreBits3(pr, (4u * 6u + x) * bpr, bpr, FastQuantRank(g4,  wq));
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
            float4 g = 0; float g4 = 0;
            [loop] for (uint x = 0u; x < 6u; ++x)
            {
                uint pt = GetPart2Bit6(p2e, y * 6u + x);
                float3 px = (float3)LoadPxRgb(origin, last, x, y);
                float t = clamp((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1), -0.15, 1.15);
                g += t * kFastP5_6Lo[x]; g4 += t * kFastP5_6Hi[x];
            }
            uint base = y * 5u;
            StoreBits3(pr, (base + 0u) * bpr, bpr, FastQuantRank(g.x, wq));
            StoreBits3(pr, (base + 1u) * bpr, bpr, FastQuantRank(g.y, wq));
            StoreBits3(pr, (base + 2u) * bpr, bpr, FastQuantRank(g.z, wq));
            StoreBits3(pr, (base + 3u) * bpr, bpr, FastQuantRank(g.w, wq));
            StoreBits3(pr, (base + 4u) * bpr, bpr, FastQuantRank(g4,  wq));
        }
    }
}

void Init2PEndpointsRgba(uint2 origin, uint2 last, uint3 p2e, bool hasAlpha, out float4 e0_0, out float4 e1_0, out float4 e0_1, out float4 e1_1)
{
    e0_0 = 0; e1_0 = 0; e0_1 = 0; e1_1 = 0;
    float4 mask = hasAlpha ? float4(1, 1, 1, 1) : float4(1, 1, 1, 0);
    [loop] for (uint pt = 0u; pt < 2u; ++pt)
    {
        float4 s = 0, lo = 255.0, hi = 0.0; float n = 0;
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
            [loop] for (uint x = 0u; x < 6u; ++x)
            {
                if (GetPart2Bit6(p2e, y * 6u + x) != pt) continue;
                float4 p = (float4)LoadPxRgba(origin, last, x, y);
                s += p; lo = min(lo, p); hi = max(hi, p); n += 1.0;
            }
        }
        float4 mu = s / max(n, 1.0), span = hi - lo;
        uint axC = 0u;
        if (span.g > span.r) axC = 1u;
        if (span.b > PickF4(span, axC)) axC = 2u;
        if (hasAlpha && span.a > PickF4(span, axC)) axC = 3u;
        float4 cov = 0;
        [loop] for (uint y2 = 0u; y2 < 6u; ++y2)
        {
            [loop] for (uint x2 = 0u; x2 < 6u; ++x2)
            {
                if (GetPart2Bit6(p2e, y2 * 6u + x2) != pt) continue;
                float4 d = ((float4)LoadPxRgba(origin, last, x2, y2) - mu) * mask;
                cov += d * PickF4(d, axC);
            }
        }
        float covAx = PickF4(cov, axC);
        float4 slope = (covAx > 1e-4) ? (cov / covAx) : (span * mask / max(PickF4(span, axC), 1.0));
        float muAx = PickF4(mu, axC);
        float4 aE = clamp(mu + slope * (PickF4(lo, axC) - muAx), 0.0, 255.0);
        float4 bE = clamp(mu + slope * (PickF4(hi, axC) - muAx), 0.0, 255.0);
        if (!hasAlpha) { aE.a = 255.0; bE.a = 255.0; }
        if (pt == 0u) { e0_0 = aE; e1_0 = bE; } else { e0_1 = aE; e1_1 = bE; }
    }
}

void Project2P_6x6_Q2_Bit36_Rgba(uint2 origin, uint2 last, uint3 p2e, float4 mask, float4 q0_0, float4 p0, float4 q0_1, float4 p1, out uint2 pr)
{
    pr = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint idx = y * 6u + x;
            uint pt = GetPart2Bit6(p2e, idx);
            float4 px = (float4)LoadPxRgba(origin, last, x, y);
            float t = saturate((pt == 0u) ? dot((px - q0_0) * mask, p0) : dot((px - q0_1) * mask, p1));
            StoreBit36(pr, idx, (t >= 0.5) ? 1u : 0u);
        }
    }
}

void Project2P_4x4_Q4_Rgba(uint2 origin, uint2 last, uint3 p2e, float4 mask, float4 q0_0, float4 p0, float4 q0_1, float4 p1, out uint3 pr)
{
    float4 r0=0, r1=0, r2=0, r3=0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint pt = GetPart2Bit6(p2e, y * 6u + x);
            float4 px = (float4)LoadPxRgba(origin, last, x, y);
            float t = clamp((pt == 0u) ? dot((px - q0_0) * mask, p0) : dot((px - q0_1) * mask, p1), -0.15, 1.15);
            rx += t * kFastP4_6[x];
        }
        float4 py = kFastP4_6[y];
        r0 += rx * py.x; r1 += rx * py.y; r2 += rx * py.z; r3 += rx * py.w;
    }
    pr = 0u;
    [loop] for (uint gyi = 0u; gyi < 4u; ++gyi)
    {
        float4 rowV = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : ((gyi == 2u) ? r2 : r3));
        StoreBits3(pr, (gyi * 4u + 0u) * 2u, 2u, FastQuantRank(rowV.x, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 4u + 1u) * 2u, 2u, FastQuantRank(rowV.y, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 4u + 2u) * 2u, 2u, FastQuantRank(rowV.z, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 4u + 3u) * 2u, 2u, FastQuantRank(rowV.w, ASTC_QUANT_4));
    }
}

void Project2P_5x5_Q4_Rgba(uint2 origin, uint2 last, uint3 p2e, float4 mask, float4 q0_0, float4 p0, float4 q0_1, float4 p1, out uint3 pr)
{
    float4 r0=0, r1=0, r2=0, r3=0, r4=0, c4=0; float c4_4=0;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        float4 rx = 0; float rx4 = 0;
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint pt = GetPart2Bit6(p2e, y * 6u + x);
            float4 px = (float4)LoadPxRgba(origin, last, x, y);
            float t = clamp((pt == 0u) ? dot((px - q0_0) * mask, p0) : dot((px - q0_1) * mask, p1), -0.15, 1.15);
            rx += t * kFastP5_6Lo[x]; rx4 += t * kFastP5_6Hi[x];
        }
        float4 py = kFastP5_6Lo[y]; float py4 = kFastP5_6Hi[y];
        r0 += rx * py.x; r1 += rx * py.y; r2 += rx * py.z; r3 += rx * py.w; r4 += rx * py4;
        c4 += rx4 * py; c4_4 += rx4 * py4;
    }
    pr = 0u;
    [loop] for (uint gyi = 0u; gyi < 5u; ++gyi)
    {
        float4 rowV = (gyi == 0u) ? r0 : ((gyi == 1u) ? r1 : ((gyi == 2u) ? r2 : ((gyi == 3u) ? r3 : r4)));
        float tail = (gyi < 4u) ? PickF4(c4, gyi) : c4_4;
        StoreBits3(pr, (gyi * 5u + 0u) * 2u, 2u, FastQuantRank(rowV.x, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 1u) * 2u, 2u, FastQuantRank(rowV.y, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 2u) * 2u, 2u, FastQuantRank(rowV.z, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 3u) * 2u, 2u, FastQuantRank(rowV.w, ASTC_QUANT_4));
        StoreBits3(pr, (gyi * 5u + 4u) * 2u, 2u, FastQuantRank(tail,   ASTC_QUANT_4));
    }
}

void Init2PMinMax1Pass(
    uint2 origin, uint2 last, uint3 p2e, bool hasAlpha,
    out float4 e0_0, out float4 e1_0, out float4 e0_1, out float4 e1_1)
{
    float4 pLo0 = 0.0, pHi0 = 0.0, pLo1 = 0.0, pHi1 = 0.0;
    float sLo0 = 1e9, sHi0 = -1e9, sLo1 = 1e9, sHi1 = -1e9;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
#if defined(ASTC6_RGBA)
            float4 p = (float4)LoadPxRgba(origin, last, x, y);
            if (!hasAlpha) p.a = 255.0;
            float sc = hasAlpha ? (p.r + p.g + p.b + p.a) : (p.r + p.g + p.b);
#else
            float4 p = float4((float3)LoadPxRgb(origin, last, x, y), 255.0);
            float sc = p.r + p.g + p.b;
#endif
            if (GetPart2Bit6(p2e, y * 6u + x) == 0u)
            {
                if (sc < sLo0) { sLo0 = sc; pLo0 = p; }
                if (sc > sHi0) { sHi0 = sc; pHi0 = p; }
            }
            else
            {
                if (sc < sLo1) { sLo1 = sc; pLo1 = p; }
                if (sc > sHi1) { sHi1 = sc; pHi1 = p; }
            }
        }
    }
    e0_0 = pLo0; e1_0 = pHi0; e0_1 = pLo1; e1_1 = pHi1;
}

void Init2PNorm1Pass(
    uint2 origin, uint2 last, uint3 p2e,
    out float2 e0_0, out float2 e1_0, out float2 e0_1, out float2 e1_1)
{
    float2 pLo0 = 0.0, pHi0 = 0.0, pLo1 = 0.0, pHi1 = 0.0;
    float sLo0 = 1e9, sHi0 = -1e9, sLo1 = 1e9, sHi1 = -1e9;
    float2 dLo0 = 0.0, dHi0 = 0.0, dLo1 = 0.0, dHi1 = 0.0;
    float tLo0 = 1e9, tHi0 = -1e9, tLo1 = 1e9, tHi1 = -1e9;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float2 p = (float2)LoadPxNorm(origin, last, x, y);
            float sc = p.x + p.y;
            float tc = p.x - p.y;
            if (GetPart2Bit6(p2e, y * 6u + x) == 0u)
            {
                if (sc < sLo0) { sLo0 = sc; pLo0 = p; }
                if (sc > sHi0) { sHi0 = sc; pHi0 = p; }
                if (tc < tLo0) { tLo0 = tc; dLo0 = p; }
                if (tc > tHi0) { tHi0 = tc; dHi0 = p; }
            }
            else
            {
                if (sc < sLo1) { sLo1 = sc; pLo1 = p; }
                if (sc > sHi1) { sHi1 = sc; pHi1 = p; }
                if (tc < tLo1) { tLo1 = tc; dLo1 = p; }
                if (tc > tHi1) { tHi1 = tc; dHi1 = p; }
            }
        }
    }
    bool useDiff0 = (dot(dHi0 - dLo0, dHi0 - dLo0) > dot(pHi0 - pLo0, pHi0 - pLo0));
    bool useDiff1 = (dot(dHi1 - dLo1, dHi1 - dLo1) > dot(pHi1 - pLo1, pHi1 - pLo1));
    e0_0 = useDiff0 ? dLo0 : pLo0; e1_0 = useDiff0 ? dHi0 : pHi0;
    e0_1 = useDiff1 ? dLo1 : pLo1; e1_1 = useDiff1 ? dHi1 : pHi1;
}

void Init2PEndpointsNorm(uint2 origin, uint2 last, uint3 p2e, out float2 e0_0, out float2 e1_0, out float2 e0_1, out float2 e1_1)
{
    e0_0 = 0; e1_0 = 0; e0_1 = 0; e1_1 = 0;
    [loop] for (uint pt = 0u; pt < 2u; ++pt)
    {
        float2 s = 0, lo = 255.0, hi = 0.0; float n = 0;
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
            [loop] for (uint x = 0u; x < 6u; ++x)
            {
                if (GetPart2Bit6(p2e, y * 6u + x) != pt) continue;
                float2 p = (float2)LoadPxNorm(origin, last, x, y);
                s += p; lo = min(lo, p); hi = max(hi, p); n += 1.0;
            }
        }
        float2 mu = s / max(n, 1.0), span = hi - lo;
        bool useY = (span.y > span.x);
        float2 cov = 0;
        [loop] for (uint y2 = 0u; y2 < 6u; ++y2)
        {
            [loop] for (uint x2 = 0u; x2 < 6u; ++x2)
            {
                if (GetPart2Bit6(p2e, y2 * 6u + x2) != pt) continue;
                float2 d = (float2)LoadPxNorm(origin, last, x2, y2) - mu;
                cov += d * (useY ? d.y : d.x);
            }
        }
        float covAx = useY ? cov.y : cov.x;
        float2 slope = (covAx > 1e-4) ? (cov / covAx) : (span / max(useY ? span.y : span.x, 1.0));
        float muAx = useY ? mu.y : mu.x;
        float2 aE = clamp(mu + slope * ((useY ? lo.y : lo.x) - muAx), 0.0, 255.0);
        float2 bE = clamp(mu + slope * ((useY ? hi.y : hi.x) - muAx), 0.0, 255.0);
        if (pt == 0u) { e0_0 = aE; e1_0 = bE; } else { e0_1 = aE; e1_1 = bE; }
    }
}

void Project2P_6x6_Q2_Bit36_Norm(uint2 origin, uint2 last, uint3 p2e, float2 q0_0, float2 p0, float2 q0_1, float2 p1, out uint2 pr)
{
    pr = 0u;
    [loop] for (uint y = 0u; y < 6u; ++y)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            uint idx = y * 6u + x;
            uint pt = GetPart2Bit6(p2e, idx);
            float2 px = (float2)LoadPxNorm(origin, last, x, y);
            float t = saturate((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1));
            StoreBit36(pr, idx, (t >= 0.5) ? 1u : 0u);
        }
    }
}

void Project2P_HV_Norm(uint2 origin, uint2 last, uint3 p2e, bool isVert, float2 q0_0, float2 p0, float2 q0_1, float2 p1, out uint3 pr)
{
    pr = 0u;
    if (isVert)
    {
        [loop] for (uint x = 0u; x < 6u; ++x)
        {
            float4 g = 0; float g4 = 0;
            [loop] for (uint y = 0u; y < 6u; ++y)
            {
                uint pt = GetPart2Bit6(p2e, y * 6u + x);
                float2 px = (float2)LoadPxNorm(origin, last, x, y);
                float t = clamp((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1), -0.15, 1.15);
                g += t * kFastP5_6Lo[y]; g4 += t * kFastP5_6Hi[y];
            }
            StoreBits3(pr, 0u * 6u + x, 1u, (g.x >= 0.5) ? 1u : 0u);
            StoreBits3(pr, 1u * 6u + x, 1u, (g.y >= 0.5) ? 1u : 0u);
            StoreBits3(pr, 2u * 6u + x, 1u, (g.z >= 0.5) ? 1u : 0u);
            StoreBits3(pr, 3u * 6u + x, 1u, (g.w >= 0.5) ? 1u : 0u);
            StoreBits3(pr, 4u * 6u + x, 1u, (g4  >= 0.5) ? 1u : 0u);
        }
    }
    else
    {
        [loop] for (uint y = 0u; y < 6u; ++y)
        {
            float4 g = 0; float g4 = 0;
            [loop] for (uint x = 0u; x < 6u; ++x)
            {
                uint pt = GetPart2Bit6(p2e, y * 6u + x);
                float2 px = (float2)LoadPxNorm(origin, last, x, y);
                float t = clamp((pt == 0u) ? dot(px - q0_0, p0) : dot(px - q0_1, p1), -0.15, 1.15);
                g += t * kFastP5_6Lo[x]; g4 += t * kFastP5_6Hi[x];
            }
            uint base = y * 5u;
            StoreBits3(pr, base + 0u, 1u, (g.x >= 0.5) ? 1u : 0u);
            StoreBits3(pr, base + 1u, 1u, (g.y >= 0.5) ? 1u : 0u);
            StoreBits3(pr, base + 2u, 1u, (g.z >= 0.5) ? 1u : 0u);
            StoreBits3(pr, base + 3u, 1u, (g.w >= 0.5) ? 1u : 0u);
            StoreBits3(pr, base + 4u, 1u, (g4  >= 0.5) ? 1u : 0u);
        }
    }
}
#endif

// ---------- Pack final 128-bit blocks ----------

uint4 Finalize1P_Pow2_6(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint3 pr, uint wBits, uint flip)
{
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpPow2_6(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | AstcReverse128(PackW_Pow2_6(pr, wBits, flip));
}

uint4 Finalize1P_TritEp_Pow2W_6(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint3 pr, uint wBits, uint flip)
{
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpTrit_6(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | AstcReverse128(PackW_Pow2_6(pr, wBits, flip));
}

uint4 Finalize1P_QuintEp_Pow2W_6(uint bm, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint3 pr, uint wBits, uint flip)
{
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint_6(hdr, 17u, epB, epCnt, ep0, ep1);
    return hdr | AstcReverse128(PackW_Pow2_6(pr, wBits, flip));
}

uint4 Finalize1P_QuintEp6_Direct_Pow2W_6(uint bm, uint cem, uint epB, uint4 c03, uint2 c45, uint3 pr, uint wBits, uint flip)
{
    uint4 hdr = uint4(bm | (cem << 13u), 0u, 0u, 0u);
    PackEpQuint6_Direct(hdr, 17u, epB, c03, c45);
    return hdr | AstcReverse128(PackW_Pow2_6(pr, wBits, flip));
}

uint4 Finalize2P_Pow2_6(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint3 pr, uint wBits)
{
    uint4 hdr = uint4(bm | (1u << 11u) | (seed << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpPow2_6(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | AstcReverse128(PackW_Pow2_6(pr, wBits, 0u));
}

uint4 Finalize2P_Bit36_Pow2_6(uint bm, uint seed, uint cem, uint epB, uint epCnt, uint4 ep0, uint2 ep1, uint2 pr)
{
    uint4 hdr = uint4(bm | (1u << 11u) | (seed << 13u) | (cem << 25u), 0u, 0u, 0u);
    PackEpPow2_6(hdr, 29u, epB, epCnt, ep0, ep1);
    return hdr | AstcReverse128(PackW_Bit36_6(pr, 0u));
}

#endif

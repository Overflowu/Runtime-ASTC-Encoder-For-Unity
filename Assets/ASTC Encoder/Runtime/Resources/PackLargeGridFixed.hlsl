#ifndef ASTC_PACK_LARGE_GRID_FIXED_HLSL
#define ASTC_PACK_LARGE_GRID_FIXED_HLSL

#if FOOTPRINT == 10
// Mode 0x242 leaves 47 endpoint bits below the 64 Q16 weight bits.
// Encode the 46-bit RGB Q192 or 45-bit RGBA Q48 sequence directly.
uint4 PackLargeGridEndpoints(bool alpha, uint4 lo, uint4 hi)
{
    if (alpha)
    {
        uint trits0 = AstcPack5Trits(lo.r >> 4u, hi.r >> 4u, lo.g >> 4u, hi.g >> 4u, lo.b >> 4u);
        uint trits1 = AstcPack5Trits(hi.b >> 4u, lo.a >> 4u, hi.a >> 4u, 0u, 0u);
        uint c0 = (lo.r & 15u) | ((trits0 & 3u) << 4u);
        uint c1 = (hi.r & 15u) | (((trits0 >> 2u) & 3u) << 4u);
        uint c2 = (lo.g & 15u) | (((trits0 >> 4u) & 1u) << 4u);
        uint c3 = (hi.g & 15u) | (((trits0 >> 5u) & 3u) << 4u);
        uint c4 = (lo.b & 15u) | ((trits0 >> 7u) << 4u);
        uint c5 = (hi.b & 15u) | ((trits1 & 3u) << 4u);
        uint c6 = (lo.a & 15u) | (((trits1 >> 2u) & 3u) << 4u);
        uint c7 = (hi.a & 15u) | (((trits1 >> 4u) & 1u) << 4u);
        return uint4(PHYSICAL_MODE | (12u << 13u) | (c0 << 17u) | (c1 << 23u) | (c2 << 29u),
                     (c2 >> 3u) | (c3 << 2u) | (c4 << 8u) | (c5 << 13u) | (c6 << 19u) | (c7 << 25u),
                     0u, 0u);
    }

    uint trits0 = AstcPack5Trits(lo.r >> 6u, hi.r >> 6u, lo.g >> 6u, hi.g >> 6u, lo.b >> 6u);
    uint trits1 = AstcPack5Trits(hi.b >> 6u, 0u, 0u, 0u, 0u);
    uint c0 = (lo.r & 63u) | ((trits0 & 3u) << 6u);
    uint c1 = (hi.r & 63u) | (((trits0 >> 2u) & 3u) << 6u);
    uint c2 = (lo.g & 63u) | (((trits0 >> 4u) & 1u) << 6u);
    uint c3 = (hi.g & 63u) | (((trits0 >> 5u) & 3u) << 6u);
    uint c4 = (lo.b & 63u) | ((trits0 >> 7u) << 6u);
    uint c5 = (hi.b & 63u) | ((trits1 & 3u) << 6u);
    return uint4(PHYSICAL_MODE | (8u << 13u) | (c0 << 17u) | (c1 << 25u),
                 (c1 >> 7u) | (c2 << 1u) | (c3 << 8u) | (c4 << 16u) | (c5 << 23u), 0u, 0u);
}

uint PackLargeGridWeightRow(float4 row)
{
    uint unused;
    uint a = AstcQuantizePow2Weight(row.x, 15u, 4u, unused);
    uint b = AstcQuantizePow2Weight(row.y, 15u, 4u, unused);
    uint c = AstcQuantizePow2Weight(row.z, 15u, 4u, unused);
    uint d = AstcQuantizePow2Weight(row.w, 15u, 4u, unused);
    return a | (b << 4u) | (c << 8u) | (d << 12u);
}

uint2 PackLargeGridWeights(float4 row0, float4 row1, float4 row2, float4 row3)
{
    return uint2(PackLargeGridWeightRow(row0) | (PackLargeGridWeightRow(row1) << 16u),
                 PackLargeGridWeightRow(row2) | (PackLargeGridWeightRow(row3) << 16u));
}
#elif FOOTPRINT == 12
// Mode 0x3df leaves 51 endpoint bits below the 60 Q32 weight bits.
// Encode 48 bits of literal RGB or the complete 51-bit RGBA Q80 sequence.
uint4 PackLargeGridEndpoints(bool alpha, uint4 lo, uint4 hi)
{
    if (alpha)
    {
        uint quint0 = AstcPack3Quints(lo.r >> 4u, hi.r >> 4u, lo.g >> 4u);
        uint quint1 = AstcPack3Quints(hi.g >> 4u, lo.b >> 4u, hi.b >> 4u);
        uint quint2 = AstcPack3Quints(lo.a >> 4u, hi.a >> 4u, 0u);
        uint c0 = (lo.r & 15u) | ((quint0 & 7u) << 4u);
        uint c1 = (hi.r & 15u) | (((quint0 >> 3u) & 3u) << 4u);
        uint c2 = (lo.g & 15u) | ((quint0 >> 5u) << 4u);
        uint c3 = (hi.g & 15u) | ((quint1 & 7u) << 4u);
        uint c4 = (lo.b & 15u) | (((quint1 >> 3u) & 3u) << 4u);
        uint c5 = (hi.b & 15u) | ((quint1 >> 5u) << 4u);
        uint c6 = (lo.a & 15u) | ((quint2 & 7u) << 4u);
        uint c7 = (hi.a & 15u) | (((quint2 >> 3u) & 3u) << 4u);
        return uint4(PHYSICAL_MODE | (12u << 13u) | (c0 << 17u) | (c1 << 24u) | (c2 << 30u),
                     (c2 >> 2u) | (c3 << 4u) | (c4 << 11u) | (c5 << 17u) | (c6 << 23u) | (c7 << 30u),
                     c7 >> 2u, 0u);
    }

    return uint4(PHYSICAL_MODE | (8u << 13u) | (lo.r << 17u) | (hi.r << 25u),
                 (hi.r >> 7u) | (lo.g << 1u) | (hi.g << 9u) | (lo.b << 17u) | (hi.b << 25u),
                 hi.b >> 7u, 0u);
}

uint PackLargeGridWeightRow(float4 row)
{
    uint unused;
    uint a = AstcQuantizePow2Weight(row.x, 31u, 5u, unused);
    uint b = AstcQuantizePow2Weight(row.y, 31u, 5u, unused);
    uint c = AstcQuantizePow2Weight(row.z, 31u, 5u, unused);
    return a | (b << 5u) | (c << 10u);
}

uint2 PackLargeGridWeights(float4 row0, float4 row1, float4 row2, float4 row3)
{
    uint a = PackLargeGridWeightRow(row0);
    uint b = PackLargeGridWeightRow(row1);
    uint c = PackLargeGridWeightRow(row2);
    uint d = PackLargeGridWeightRow(row3);
    return uint2(a | (b << 15u) | (c << 30u), (c >> 2u) | (d << 13u));
}
#endif

#endif

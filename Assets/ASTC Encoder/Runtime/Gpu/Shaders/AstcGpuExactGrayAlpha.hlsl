#ifndef ASTC_GPU_EXACT_GRAY_ALPHA_HLSL
#define ASTC_GPU_EXACT_GRAY_ALPHA_HLSL

// Four direct luminance/alpha endpoints fit at Q256 with a 4x4 Q4 or Q16 weight grid.
// Only return a block when the palette reconstructs every source byte.
#if BLOCK_X == 4 && BLOCK_Y == 4 && !defined(ASTC_HDR_VARIANT)
uint AstcDecodeQ16Alpha(uint alpha0, uint alpha1, uint rank)
{
    uint weight = (rank << 2u) + (rank >> 2u) + (rank >> 3u);
    return ((64u * alpha0 + (alpha1 - alpha0) * weight) * 257u + 32u) >> 14u;
}

bool AstcTryExactGrayAlpha(uint gray, uint alpha0, uint alpha1, uint packedPixels[16], out uint4 block)
{
    uint middle0 = ((43u * alpha0 + 21u * alpha1) * 257u + 32u) >> 14u;
    uint middle1 = ((21u * alpha0 + 43u * alpha1) * 257u + 32u) >> 14u;
    uint weights = 0u;
    block = 0u;
    bool fitsQ4 = true;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        uint alpha = packedPixels[i] >> 24u;
        uint rank;
        if (alpha == alpha0) rank = 0u;
        else if (alpha == alpha1) rank = 3u;
        else if (alpha == middle0) rank = 1u;
        else if (alpha == middle1) rank = 2u;
        else { fitsQ4 = false; break; }
        weights |= rank << (2u * i);
    }
    if (fitsQ4)
    {
        block.x = 0x8042u;
        block.w = AstcReverseBits32(weights);
    }
    else
    {
        // A Q16 rank's decoded byte can be reached at the linear estimate or
        // its immediate neighbor. Check the integer decode before accepting.
        float rankScale = 15.0 / (float)(alpha1 - alpha0);
        uint2 weightWords = 0u;
        [loop] for (uint j = 0u; j < 16u; ++j)
        {
            uint alpha = packedPixels[j] >> 24u;
            uint rank = min(15u, (uint)floor((float)(alpha - alpha0) * rankScale + 0.5));
            uint decoded = AstcDecodeQ16Alpha(alpha0, alpha1, rank);
            if (decoded != alpha)
            {
                rank = decoded < alpha ? min(rank + 1u, 15u) : max(rank, 1u) - 1u;
                if (AstcDecodeQ16Alpha(alpha0, alpha1, rank) != alpha)
                    return false;
            }
            uint packed = rank << (4u * (j & 7u));
            if (j < 8u) weightWords.x |= packed;
            else weightWords.y |= packed;
        }
        block.x = 0x8242u;
        block.z = AstcReverseBits32(weightWords.y);
        block.w = AstcReverseBits32(weightWords.x);
    }
    AstcWriteBits128(block, 17u, 8u, gray);
    AstcWriteBits128(block, 25u, 8u, gray);
    AstcWriteBits128(block, 33u, 8u, alpha0);
    AstcWriteBits128(block, 41u, 8u, alpha1);
    return true;
}
#endif


#endif

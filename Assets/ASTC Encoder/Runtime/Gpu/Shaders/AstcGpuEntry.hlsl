// Shared compute shader entry points included by per-block AstcGpuEncoder_*.compute files.
// Each .compute file defines BLOCK_X, BLOCK_Y, ASTC_THREADS_Y (8 or 4), and optionally ASTC_HDR_VARIANT.
#ifndef ASTC_GPU_ENTRY_HLSL
#define ASTC_GPU_ENTRY_HLSL

Texture2D<float4> _AstcSourceTex;
RWTexture2D<uint4> _AstcDestTex;

uint _AstcSrcWidth;
uint _AstcSrcHeight;
uint _AstcMipLevel;
uint _AstcBlockCountX;
uint _AstcBlockCountY;
uint _AstcMode;
uint _AstcIsSRGB;
uint _AstcUseAlphaWeight;
uint _AstcQuality;

#include "AstcGpuCore.hlsl"

void AstcDispatchToTexture(uint3 id)
{
    if (id.x >= _AstcBlockCountX || id.y >= _AstcBlockCountY)
        return;
    _AstcDestTex[id.xy] = AstcEncodeBlock(id.x, id.y);
}

#if defined(SHADER_API_GLES3) && (BLOCK_X == 8) && (BLOCK_Y == 8) && !defined(ASTC_HDR_VARIANT)
[numthreads(32, 1, 1)]
void EncodeFull(uint3 id : SV_DispatchThreadID)
{
    // The matching dispatch uses up to 32,768 workgroups per row.
    uint blockIndex = id.x + id.y * (32768u * 32u);
    if (blockIndex >= _AstcBlockCountX * _AstcBlockCountY)
        return;

    uint row = blockIndex / _AstcBlockCountX;
    uint column = blockIndex - row * _AstcBlockCountX;
    uint4 encoded = AstcEncodeBlock(column, row);
    _AstcDestTex[uint2(blockIndex % _AstcBlockCountX, blockIndex / _AstcBlockCountX)] = encoded;
}
#else
[numthreads(8, ASTC_THREADS_Y, 1)]
void EncodeFull(uint3 id : SV_DispatchThreadID) { AstcDispatchToTexture(id); }
#endif

[numthreads(8, ASTC_THREADS_Y, 1)]
void EncodeMed(uint3 id : SV_DispatchThreadID) { AstcDispatchToTexture(id); }

#if !defined(ASTC_CUSTOM_FAST_ENTRY)
[numthreads(8, ASTC_THREADS_Y, 1)]
void EncodeFast(uint3 id : SV_DispatchThreadID) { AstcDispatchToTexture(id); }
#endif

#endif // ASTC_GPU_ENTRY_HLSL

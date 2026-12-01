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

[numthreads(8, ASTC_THREADS_Y, 1)]
void EncodeFull(uint3 id : SV_DispatchThreadID) { AstcDispatchToTexture(id); }

[numthreads(8, ASTC_THREADS_Y, 1)]
void EncodeMed(uint3 id : SV_DispatchThreadID) { AstcDispatchToTexture(id); }

[numthreads(8, ASTC_THREADS_Y, 1)]
void EncodeFast(uint3 id : SV_DispatchThreadID) { AstcDispatchToTexture(id); }

#endif // ASTC_GPU_ENTRY_HLSL

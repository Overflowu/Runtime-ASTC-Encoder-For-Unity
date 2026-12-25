#if defined(ASTC_ALPHA_FAST_AXIS)
#include "AstcGpuAlphaFastAxis4x4.hlsl"
#if defined(ASTC_FAST_GRADIENT_INDIRECT)
[numthreads(16, 8, 1)]
void EncodeFastAlphaAxis(uint2 tile : SV_DispatchThreadID, uint lane : SV_GroupIndex)
{
    bool needsFallback = false;
    if (all(tile < uint2(_AstcBlockCountX, _AstcBlockCountY)))
    {
        uint4 block;
        if (AstcTryFastAlphaAxisRampStreaming(tile, block))
            _AstcDestTex[tile] = block;
        else
            needsFallback = true;
    }
    QueueGradientFallbackCompact(needsFallback, tile, lane);
}
#else
RWByteAddressBuffer _FastAlphaAxisArgs;
RWTexture2D<uint4> _AstcFastGradientWork;

[numthreads(8, 8, 1)]
void EncodeFastAlphaAxis(uint2 tile : SV_DispatchThreadID)
{
    if (any(tile >= uint2(_AstcBlockCountX, _AstcBlockCountY)))
        return;
    float4 pixels[16];
    [unroll] for (uint i = 0u; i < 16u; ++i)
        pixels[i] = _AstcSourceTex.Load(int3(4u * tile + uint2(i & 3u, i >> 2u), 0));
    uint4 block;
    if (AstcTryFastAlphaAxisRamp(pixels, block))
    {
        _AstcDestTex[tile] = block;
        return;
    }
    uint slot;
    _FastAlphaAxisArgs.InterlockedAdd(12u, 1u, slot);
    _AstcFastGradientWork[uint2(slot % _AstcBlockCountX, slot / _AstcBlockCountX)] = uint4(tile, 0u, 0u);
    if ((slot & 31u) == 0u)
    {
        uint previous;
        _FastAlphaAxisArgs.InterlockedMax(0u, 1u + (slot >> 5u), previous);
    }
}
#endif
#elif defined(ASTC_ALPHA_FAST_Q6) || defined(ASTC_ALPHA_FAST_TEXTURE)
#include "AstcGpuAlphaFastScalar4x4.hlsl"
#if defined(ASTC_ALPHA_FAST_TEXTURE)
#include "AstcGpuAlphaFastAxis4x4.hlsl"
#endif

#if defined(ASTC_ALPHA_FAST_Q6)
#if defined(ASTC_FAST_GRADIENT_INDIRECT)
[numthreads(16, 8, 1)]
void EncodeFastAlphaQ6(uint2 tile : SV_DispatchThreadID)
{
    if (any(tile >= uint2(_AstcBlockCountX, _AstcBlockCountY)))
        return;
    uint4 block;
    if (AstcTryEncodeAlphaQ6Streaming(tile, block))
        _AstcDestTex[tile] = block;
    else
        QueueGradientFallback(tile);
}
#else
uint4 AstcEncodeFastAlphaQ6(uint2 origin)
{
    float4 pixels[16], low = 1.0, high = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float4 value = saturate(_AstcSourceTex.Load(int3(origin + uint2(i & 3u, i >> 2u), 0)));
        pixels[i] = value;
        low = min(low, value);
        high = max(high, value);
    }
    uint4 block;
    if (TryPackLoadedExact(pixels, low, high, block))
    {
        return block;
    }
    if (!TryScalarFirstPass(pixels, low, high, block))
    {
        float4 sum;
        ConvertLoadedFast(pixels, low, high, sum);
        uint2 error;
        block = AstcFitFast4x4(pixels, low, high, sum, 4u, error);
    }
    return block;
}

[numthreads(8, 8, 1)]
void EncodeFastAlphaQ6(uint2 tile : SV_DispatchThreadID)
{
    if (all(tile < uint2(_AstcBlockCountX, _AstcBlockCountY)))
        _AstcDestTex[tile] = AstcEncodeFastAlphaQ6(4u * tile);
}
#endif
#else
uint4 AstcEncodeFastAlphaQ6(uint2 origin)
{
    float4 pixels[16], low = 1.0, high = 0.0;
    [unroll] for (uint i = 0u; i < 16u; ++i)
    {
        float4 value = saturate(_AstcSourceTex.Load(int3(origin + uint2(i & 3u, i >> 2u), 0)));
        pixels[i] = value;
        low = min(low, value);
        high = max(high, value);
    }
    uint4 block;
    if (TryPackLoadedExact(pixels, low, high, block))
    {
        return block;
    }
    if (!TryScalarFirstPass(pixels, low, high, block))
    {
        float4 sum;
        ConvertLoadedFast(pixels, low, high, sum);
        uint2 error;
        block = AstcFitFast4x4(pixels, low, high, sum, 4u, error);
    }
    return block;
}

Texture2D<uint> _GradientGateRead;

[numthreads(8, 8, 1)]
#if defined(ASTC_FIT_STRIP) && defined(ASTC_FIT_ALWAYS_SRGB)
void EncodeFastAlphaTextureStripSrgb(uint2 tile : SV_DispatchThreadID)
#elif defined(ASTC_FIT_STRIP)
void EncodeFastAlphaTextureStrip(uint2 tile : SV_DispatchThreadID)
#elif defined(ASTC_FIT_ALWAYS_SRGB)
void EncodeFastAlphaTextureSrgb(uint2 tile : SV_DispatchThreadID)
#else
void EncodeFastAlphaTexture(uint2 tile : SV_DispatchThreadID)
#endif
{
    uint route = _GradientGateRead.Load(int3(0, 0, 0));
    if (route < k_FastRouteAlphaAxis || route > k_FastRouteAlphaScalar ||
        any(tile >= uint2(_AstcBlockCountX, _AstcBlockCountY)))
        return;

    uint2 origin = 4u * tile + uint2(0u, _AstcSrcYOffset);
    uint4 block;
    if (route == k_FastRouteAlphaScalar)
        block = AstcEncodeFastAlphaQ6(origin);
    else
    {
        float4 pixels[16];
        [unroll] for (uint i = 0u; i < 16u; ++i)
            pixels[i] = _AstcSourceTex.Load(int3(origin + uint2(i & 3u, i >> 2u), 0));
        if (!AstcTryFastAlphaAxisRamp(pixels, block))
        {
            float4 low, high, sum;
            if (!AstcLoadFit4x4(tile, true, pixels, low, high, sum, block))
            {
                uint2 error;
                block = AstcFitFast4x4(pixels, low, high, sum, 4u, error);
            }
        }
    }
    _AstcDestTex[tile] = block;
}
#endif
#else
ByteAddressBuffer _FastAlphaAxisArgsRead;
Texture2D<uint4> _AstcFastGradientWork;

[numthreads(32, 1, 1)]
#if defined(ASTC_FIT_ALWAYS_SRGB)
void ResolveFastAlphaAxisSrgb(uint index : SV_DispatchThreadID)
#else
void ResolveFastAlphaAxis(uint index : SV_DispatchThreadID)
#endif
{
    if (index >= _FastAlphaAxisArgsRead.Load(12u))
        return;
    uint2 tile = _AstcFastGradientWork.Load(int3(index % _AstcBlockCountX, index / _AstcBlockCountX, 0)).xy;
    float4 pixels[16], low, high, sum;
    uint4 block;
    if (!AstcLoadFit4x4(tile, true, pixels, low, high, sum, block))
    {
        uint2 error;
        block = AstcFitFast4x4(pixels, low, high, sum, 4u, error);
    }
    _AstcDestTex[tile] = block;
}
#endif

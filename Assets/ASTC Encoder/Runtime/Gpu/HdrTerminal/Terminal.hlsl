Texture2D<float4> _AstcSourceTex;
RWTexture2D<uint4> _Terminal8, _Terminal4;
#if defined(SHADER_API_GLES3) && !defined(ASTC_TERMINAL_DESKTOP)
RWStructuredBuffer<uint4> _TerminalTail;
#else
RWTexture2D<uint4> _Terminal2, _Terminal1;
#endif
uint _AstcMode, _AstcQuality, _AstcIsSRGB, _AstcUseAlphaWeight;
static uint g_TerminalSide, g_TerminalOffset;
groupshared uint2 g_TerminalPixels[85];

float4 TerminalSanitize(float4 color)
{
    return color > 0.0 ? min(color, 65504.0) : 0.0;
}

uint2 TerminalPack(float4 value)
{
    uint4 bits = asuint(value);
    uint4 normal = (bits - 0x38000000u) >> 13u;
    uint4 small = (uint4)(min(value, 1.0 / 16384.0) * 16777216.0);
    uint4 codes = bits >= 0x38800000u ? normal : small;
    return codes.xz | (codes.yw << 16u);
}

float4 TerminalUnpack(uint2 packed)
{
    return f16tof32(uint4(packed.x & 65535u, packed.x >> 16u, packed.y & 65535u, packed.y >> 16u));
}

float4 ReadTerminalPixel(uint2 pos)
{
    return TerminalUnpack(g_TerminalPixels[g_TerminalOffset + pos.y * g_TerminalSide + pos.x]);
}

uint2 TerminalReduce(uint start, uint offset, uint stride)
{
    uint first = start + offset;
    precise float4 sum = TerminalUnpack(g_TerminalPixels[first]);
    sum += TerminalUnpack(g_TerminalPixels[first + 1u]);
    sum += TerminalUnpack(g_TerminalPixels[first + stride]);
    sum += TerminalUnpack(g_TerminalPixels[first + stride + 1u]);
    return TerminalPack(sum * 0.25);
}

void GenerateTerminal(uint lane)
{
    uint2 p = uint2(lane & 7u, lane >> 3u) * 2u;
    precise float4 sum = TerminalSanitize(_AstcSourceTex.Load(int3(p, 0)));
    sum += TerminalSanitize(_AstcSourceTex.Load(int3(p + uint2(1, 0), 0)));
    sum += TerminalSanitize(_AstcSourceTex.Load(int3(p + uint2(0, 1), 0)));
    sum += TerminalSanitize(_AstcSourceTex.Load(int3(p + uint2(1, 1), 0)));
    g_TerminalPixels[lane] = TerminalPack(sum * 0.25);
    GroupMemoryBarrierWithGroupSync();
    if (lane < 16u)
        g_TerminalPixels[64u + lane] = TerminalReduce(0u, (lane & 3u) * 2u + (lane >> 2u) * 16u, 8u);
    GroupMemoryBarrierWithGroupSync();
    if (lane < 4u)
        g_TerminalPixels[80u + lane] = TerminalReduce(64u, (lane & 1u) * 2u + (lane >> 1u) * 8u, 4u);
    GroupMemoryBarrierWithGroupSync();
    if (lane == 0u)
        g_TerminalPixels[84] = TerminalReduce(80u, 0u, 2u);
    GroupMemoryBarrierWithGroupSync();
}

void WriteTerminal(uint lane, uint4 block)
{
    if (lane < 4u)
        _Terminal8[uint2(lane & 1u, lane >> 1u)] = block;
    else if (lane == 4u)
        _Terminal4[uint2(0, 0)] = block;
#if defined(SHADER_API_GLES3) && !defined(ASTC_TERMINAL_DESKTOP)
    else
        _TerminalTail[lane - 5u] = block;
#else
    else if (lane == 5u)
        _Terminal2[uint2(0, 0)] = block;
    else
        _Terminal1[uint2(0, 0)] = block;
#endif
}

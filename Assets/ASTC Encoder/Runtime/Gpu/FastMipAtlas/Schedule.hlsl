static uint g_Side, g_SourceY;
static const uint k_Start[5] = {0u, 16384u, 20480u, 21504u, 21760u};
static const uint k_Row[4] = {0u, 512u, 768u, 896u};

void SelectLevel(uint level)
{
    g_Side = 512u >> level;
    g_SourceY = k_Row[level];
}

uint2 ResolvePosition(uint ordinal, out uint level)
{
    level = ordinal < k_Start[1] ? 0u : ordinal < k_Start[2] ? 1u : ordinal < k_Start[3] ? 2u : 3u;
    SelectLevel(level);
    uint local = ordinal - k_Start[level];
    uint bits = 7u - level;
    return uint2(local & ((1u << bits) - 1u), local >> bits);
}

float4 ReadFastAtlas(uint2 pos)
{
    return _AstcSourceTex.Load(int3(pos + uint2(0u, g_SourceY), 0));
}

uint2 BlockAddress(uint2 pos) { return pos + uint2(0u, g_SourceY >> 2u); }
uint _MipFirst, _MipCount;


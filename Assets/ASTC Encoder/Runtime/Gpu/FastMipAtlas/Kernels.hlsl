#if defined(FAST_ATLAS_CLASSIFY)
RWByteAddressBuffer _Schedule, _Rejected;
groupshared uint g_Votes[64];

[numthreads(8, 8, 1)]
void Classify(uint3 group : SV_GroupID, uint3 lane : SV_GroupThreadID, uint index : SV_GroupIndex)
{
    uint level = _MipFirst + group.x;
    SelectLevel(level);
    uint edge = g_Side - 1u;
    uint count = 0u;
    [unroll] for (uint i = 0u; i < 4u; ++i)
    {
        uint2 tap = lane.xy + 8u * uint2(i & 1u, i >> 1u);
        uint2 pixel = (tap * edge + edge / 2u) / 16u;
        float4 texel = ReadFastAtlas(pixel);
        count += texel.a >= 0.999 && texel.a <= 1.001 && max(texel.r, max(texel.g, texel.b)) >= 8.0 ? 1u : 0u;
    }
    g_Votes[index] = count;
    GroupMemoryBarrierWithGroupSync();
    if (index < 8u)
    {
        uint sum = 0u;
        [unroll] for (uint row = 0u; row < 8u; ++row)
            sum += g_Votes[index + row * 8u];
        g_Votes[index] = sum;
    }
    GroupMemoryBarrierWithGroupSync();
    if (index == 0u)
    {
        uint sum = 0u;
        [unroll] for (uint col = 0u; col < 8u; ++col)
            sum += g_Votes[col];
        _Schedule.Store(16u + 4u * level, (uint)(sum >= 32u));
        if (group.x == 0u)
        {
            _Schedule.Store4(0u, uint4(0u, 1u, 1u, 0u));
            _Rejected.Store4(0u, uint4(0u, 1u, 1u, 0u));
        }
    }
}
#endif

#if defined(FAST_ATLAS_ENV) || defined(FAST_ATLAS_RESOLVE)
RWByteAddressBuffer _Schedule;

void WriteEnvironment(uint ordinal, uint2 pos)
{
    g_AstcDualChannel = 0u;
    uint4 block = AstcEncodeHdrFast4x4(pos * 4u);
    if (g_AstcDualChannel == 0u)
    {
        _AstcDestTex[BlockAddress(pos)] = block;
        return;
    }
    uint slot, previous;
    _Schedule.InterlockedAdd(12u, 1u, slot);
    _Schedule.Store(32u + slot * 4u, ordinal * 4u + g_AstcDualChannel - 1u);
    if ((slot & 63u) == 0u)
        _Schedule.InterlockedMax(0u, (slot >> 6u) + 1u, previous);
}
#endif

#if defined(FAST_ATLAS_ENV)
[numthreads(64, 1, 1)]
void Environment(uint3 id : SV_DispatchThreadID)
{
    uint ordinal = id.x + k_Start[_MipFirst];
    if (ordinal >= k_Start[_MipFirst + _MipCount])
        return;
    uint level;
    uint2 pos = ResolvePosition(ordinal, level);
    if (_Schedule.Load(16u + 4u * level) == 0u)
        WriteEnvironment(ordinal, pos);
}
#elif defined(FAST_ATLAS_LIGHTMAP)
ByteAddressBuffer _ScheduleRead;
RWByteAddressBuffer _Rejected;

[numthreads(64, 1, 1)]
void Lightmap(uint3 id : SV_DispatchThreadID)
{
    uint ordinal = id.x + k_Start[_MipFirst];
    if (ordinal >= k_Start[_MipFirst + _MipCount])
        return;
    uint level;
    uint2 pos = ResolvePosition(ordinal, level);
    if (_ScheduleRead.Load(16u + 4u * level) == 0u)
        return;
    uint4 block = AstcEncodeHdrFastLightmap(pos * 4u);
    if (block.x != 0u)
    {
        _AstcDestTex[BlockAddress(pos)] = block;
        return;
    }
    uint slot, previous;
    _Rejected.InterlockedAdd(12u, 1u, slot);
    _Rejected.Store(16u + slot * 4u, ordinal);
    if ((slot & 63u) == 0u)
        _Rejected.InterlockedMax(0u, (slot >> 6u) + 1u, previous);
}
#elif defined(FAST_ATLAS_RESOLVE)
ByteAddressBuffer _RejectedRead;

[numthreads(64, 1, 1)]
void Resolve(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= _RejectedRead.Load(12u))
        return;
    uint ordinal = _RejectedRead.Load(16u + id.x * 4u);
    uint level;
    uint2 pos = ResolvePosition(ordinal, level);
    WriteEnvironment(ordinal, pos);
}
#elif defined(FAST_ATLAS_DUAL)
ByteAddressBuffer _ScheduleRead;

[numthreads(64, 1, 1)]
void Dual(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= _ScheduleRead.Load(12u))
        return;
    uint entry = _ScheduleRead.Load(32u + id.x * 4u);
    uint level;
    uint2 pos = ResolvePosition(entry >> 2u, level);
    _AstcDestTex[BlockAddress(pos)] = AstcReloadAndPackDual(pos * 4u, entry & 3u);
}
#endif

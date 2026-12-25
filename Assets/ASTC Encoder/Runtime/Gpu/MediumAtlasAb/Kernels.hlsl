#if defined(ATLAS_CLASSIFY)
groupshared uint votes[64];

[numthreads(8, 8, 1)]
void Classify(uint3 group : SV_GroupID, uint3 local : SV_GroupThreadID, uint lane : SV_GroupIndex)
{
    SetLevel(_MipFirst + group.x);
    uint hit = 0u;
    [unroll] for (uint part = 0u; part < 4u; ++part)
    {
        uint2 sampleIndex = local.xy + 8u * uint2(part & 1u, part >> 1u);
        uint2 pos = (sampleIndex * (g_Side - 1u) + (g_Side - 1u) / 2u) / 16u;
        float4 texel = ReadSource(pos);
        hit += texel.a >= 0.999 && texel.a <= 1.001 && max(texel.r, max(texel.g, texel.b)) >= 8.0 ? 1u : 0u;
    }
    votes[lane] = hit;
    GroupMemoryBarrierWithGroupSync();
    [unroll] for (uint i = 32u; i > 0u; i >>= 1u)
    {
        if (lane < i)
            votes[lane] += votes[lane + i];
        GroupMemoryBarrierWithGroupSync();
    }
    if (lane == 0u)
        _Schedule.Store(k_ProfileOffset + 4u * g_Level, (uint)(votes[0] >= 32u));
    if (group.x == 0u && lane < 3u)
        _Schedule.Store4(16u * lane, uint4(0u, 1u, 1u, 0u));
}
#elif defined(ATLAS_SEED)
bool NeedsAlpha(uint4 block)
{
    bool isVoid = (block.x & 0x1ffu) == 0x1fcu;
    return isVoid ? (block.w >> 16u) != 0x3c00u : ((block.x >> 13u) & 15u) >= 14u;
}

[numthreads(64, 1, 1)]
void Seed(uint3 id : SV_DispatchThreadID)
{
    const uint first = k_First[_MipFirst];
    const uint last = k_First[_MipFirst + _MipCount];
    uint ordinal = id.x + first;
    if (ordinal >= last)
        return;
    uint2 pos = ResolveBlock(ordinal);
    g_AstcDualChannel = 0u;
    uint4 seed = AstcEncodeHdrFast4x4(pos * 4u);
    if (g_AstcDualChannel != 0u)
    {
        Append(k_Dual, (ordinal << 2u) + g_AstcDualChannel - 1u);
        return;
    }
    if (NeedsAlpha(seed))
        Append(k_Alpha, ordinal);
    bool lightmap = IsLightmap();
    if (lightmap)
    {
        seed = FitBlock(seed, pos);
    }
    else
    {
        float3 low, high;
        uint4 weights;
        if (DecodeHdrCorners(seed, low, high, weights))
        {
            float error = 0.0;
            [unroll] for (uint corner = 0u; corner < 4u; ++corner)
            {
                uint index = ((corner & 1u) * 3u) + ((corner >> 1u) * 12u);
                float3 delta = LoadColor(pos * 4u, index) - DecodeTexel(low, high, weights[corner]);
                error += dot(delta, delta);
            }
            if (error > 0.0625)
                Append(k_Opaque, ordinal);
        }
    }
    _AstcDestTex[AtlasBlock(pos)] = seed;
}
#elif defined(ATLAS_DUAL)
[numthreads(64, 1, 1)]
void Dual(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= _ScheduleRead.Load(16u * k_Dual + 12u))
        return;
    uint entry = _ScheduleRead.Load(ListAddr(k_Dual, id.x));
    uint2 pos = ResolveBlock(entry >> 2u);
    // The refit and corner selector accept only the single-plane CEM11 modes.
    _AstcDestTex[AtlasBlock(pos)] = AstcReloadAndPackDual(pos * 4u, entry & 3u);
}
#elif defined(ATLAS_OPAQUE)
RWTexture2D<uint4> _Bright;

static uint4 g_BrightHeader;
static uint4 g_BrightCodes;

void AppendBrightTail(uint2 pos, HdrFit fit, float3 mean)
{
    uint mode = fit.separateChannel < 3u ? 2u + fit.separateChannel : (fit.weightQuant == ASTC_QUANT_12 ? 0u : 1u);
    g_BrightHeader = uint4(mode + 1u, asuint(mean));
    g_BrightCodes = uint4(fit.weights, fit.endpoints);
}

[numthreads(64, 1, 1)]
void Opaque(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= _ScheduleRead.Load(16u * k_Opaque + 12u))
        return;
    uint ordinal = _ScheduleRead.Load(ListAddr(k_Opaque, id.x));
    uint2 pos = ResolveBlock(ordinal);
    uint2 packet = uint2((ordinal << 1u) & 255u, ordinal >> 7u);
    g_BrightHeader = 0u;
    g_BrightCodes = 0u;
    uint4 candidate = EncodeOpaqueHdr(pos, false);
    _Bright[packet] = g_BrightHeader;
    if (g_BrightHeader.x != 0u)
        _Bright[packet + uint2(1u, 0u)] = g_BrightCodes;
    if (candidate.x != 0u)
        _AstcDestTex[AtlasBlock(pos)] = candidate;
}
#elif defined(ATLAS_BRIGHT)
Texture2D<uint4> _BrightRead;

[numthreads(64, 1, 1)]
void Bright(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= _ScheduleRead.Load(16u * k_Opaque + 12u))
        return;
    uint ordinal = _ScheduleRead.Load(ListAddr(k_Opaque, id.x));
    uint2 pos = ResolveBlock(ordinal);
    uint2 packet = uint2((ordinal << 1u) & 255u, ordinal >> 7u);
    uint4 header = _BrightRead.Load(int3(packet, 0));
    if (header.x == 0u)
        return;
    uint4 codes = _BrightRead.Load(int3(packet + uint2(1u, 0u), 0));
    uint mode = header.x - 1u;
    HdrFit incumbent = (HdrFit)0;
    incumbent.weights = codes.xy;
    incumbent.endpoints = codes.zw;
    incumbent.weightQuant = mode == 0u ? ASTC_QUANT_12 : mode == 1u ? ASTC_QUANT_16 : ASTC_QUANT_4;
    incumbent.endpointQuant = mode == 0u ? ASTC_QUANT_256 : mode == 1u ? ASTC_QUANT_192 : ASTC_QUANT_160;
    incumbent.separateChannel = mode < 2u ? 3u : mode - 2u;
    uint4 candidate;
    if (TryBrightTail(incumbent, pos * 4u, asfloat(header.yzw), candidate))
        _AstcDestTex[AtlasBlock(pos)] = candidate;
}
#elif defined(ATLAS_ALPHA)
[numthreads(64, 1, 1)]
void Alpha(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= _ScheduleRead.Load(16u * k_Alpha + 12u))
        return;
    uint2 pos = ResolveBlock(_ScheduleRead.Load(ListAddr(k_Alpha, id.x)));
    _AstcDestTex[AtlasBlock(pos)] = AstcEncodeBlock(pos.x, pos.y);
}
#elif defined(ATLAS_CAPTURE)
Texture2D<uint4> _AtlasBlocks;
RWStructuredBuffer<uint4> _CaptureBlocks;

[numthreads(64, 1, 1)]
void Capture(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= k_First[4])
        return;
    uint2 pos = ResolveBlock(id.x);
    _CaptureBlocks[65536u + id.x] = _AtlasBlocks.Load(int3(AtlasBlock(pos), 0));
}
#endif

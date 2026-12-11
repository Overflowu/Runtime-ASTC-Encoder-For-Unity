void ResetNaturalQueues(uint2 grid, uint route)
{
    uint2 groups = (grid + 7u) / 8u;
    _ProfileWrite.Store3(12u, uint3(route == 0u ? 0u : groups.x, groups.y, 1u));
    _ProfileWrite.Store(24u, route);
    _SparseWrite.Store4(0u, uint4(0u, 1u, 1u, 0u));
    _FallbackWrite.Store4(0u, uint4(0u, 1u, 1u, 0u));
}

[numthreads(1, 1, 1)]
void ResetNaturalStrip()
{
    uint route = _ProfileWrite.Load(24u);
    ResetNaturalQueues(uint2(_AstcBlockCountX, _AstcBlockCountY), route);
}

groupshared uint4 profileVotes[64];
groupshared uint2 colorVotes[64];

[numthreads(8, 8, 1)]
void SelectNaturalProfile(uint2 probe : SV_DispatchThreadID, uint lane : SV_GroupIndex)
{
    uint2 grid = uint2(_AstcBlockCountX, _AstcBlockCountY);
    bool stock = _ScalarCounter[uint2(1u, 0u)] == 0u;
    uint2 fullGrid = uint2(grid.x, _NaturalFullHeight / 4u);
    uint2 tile = ((2u * probe + 1u) * fullGrid) >> 4u;
    if (stock)
    {
        float3 sum = 0.0, square = 0.0, products = 0.0;
        float3 low = 255.0, high = 0.0;
        bool opaque = true;
        [unroll] for (uint i = 0u; i < 16u; ++i)
        {
            float4 raw = _AstcSourceTex.Load(int3(tile * 4u + uint2(i & 3u, i >> 2u), 0));
            float3 rgb = AstcFitSourceToBytes(raw).rgb;
            sum += rgb;
            square += rgb * rgb;
            products += rgb.yzx * rgb.zxy;
            low = min(low, rgb);
            high = max(high, rgb);
            opaque = opaque && raw.a == 1.0;
        }
        float3 variance = max(0.0, square - sum * sum / 16.0);
        float3 covariance = products - sum.yzx * sum.zxy / 16.0;
        bool correlated = all(covariance > 0.0) &&
            all(covariance * covariance >= 0.7225 * variance.yzx * variance.zxy);
        float3 span = high - low;
        uint totalSpan = (uint)dot(span, 1.0);
        profileVotes[lane] = uint4(opaque, any(span >= 16.0), correlated, sum.g > sum.r);
        colorVotes[lane] = uint2(totalSpan, totalSpan < 160u);
    }
    else
    {
        profileVotes[lane] = 0u;
        colorVotes[lane] = 0u;
    }
    GroupMemoryBarrierWithGroupSync();
    if (lane < 8u)
    {
        uint4 statistics = 0u;
        uint2 ranges = 0u;
        [unroll] for (uint j = 0u; j < 8u; ++j)
        {
            statistics += profileVotes[lane + 8u * j];
            ranges += colorVotes[lane + 8u * j];
        }
        profileVotes[lane] = statistics;
        colorVotes[lane] = ranges;
    }
    GroupMemoryBarrierWithGroupSync();
    if (lane == 0u)
    {
        uint4 statistics = 0u;
        uint2 ranges = 0u;
        [unroll] for (uint j = 0u; j < 8u; ++j)
        {
            statistics += profileVotes[j];
            ranges += colorVotes[j];
        }
        bool natural = statistics.x == 64u && statistics.y >= 36u && statistics.z >= 24u &&
            all((uint2(_AstcSrcWidth, _AstcSrcHeight) & 3u) == 0u);
        bool seed = (statistics.z >= 48u && statistics.w >= 48u) ||
            (statistics.z >= 32u && ranges.x <= 64u * 310u && ranges.y >= 22u);
        if (natural)
            _ScalarCounter[uint2(1u, 0u)] = kNaturalThoroughRoute;
        ResetNaturalQueues(grid, natural ? (seed ? 1u : 2u) : 0u);
    }
}

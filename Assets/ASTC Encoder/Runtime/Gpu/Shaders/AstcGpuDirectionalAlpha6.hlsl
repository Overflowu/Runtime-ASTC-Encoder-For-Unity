// Direct Q64 endpoints with interleaved Q10 weights, one 3x3 grid per plane.
// Project a full texel field onto the 3x3 grid with a separable least squares fit.
static const float3 kDualFit[6] = {
    float3(.75422824, -.19488189, .05285838),  float3(.39831194, .14763780, -.04004422),
    float3(-.01692374, .54724409, -.14843059), float3(-.14843059, .54724409, -.01692374),
    float3(-.04004422, .14763780, .39831194),  float3(.05285838, -.19488189, .75422824)};
static const uint kDualCoord[6] = {0, 6, 13, 19, 26, 32};
static const uint kDualLevel[10] = {0, 7, 14, 21, 28, 36, 43, 50, 57, 64};
static const uint kDualCode[10] = {0, 2, 4, 6, 8, 9, 7, 5, 3, 1};

uint4 DualBytes(uint p)
{
    return uint4(p, p >> 8u, p >> 16u, p >> 24u) & 255u;
}

uint DualRank(float w)
{
    return (uint)(w > 3.5) + (uint)(w > 10.5) + (uint)(w > 17.5) + (uint)(w > 24.5) + (uint)(w > 32) +
           (uint)(w > 39.5) + (uint)(w > 46.5) + (uint)(w > 53.5) + (uint)(w > 60.5);
}

uint4 PackDualAlpha(uint4 a, uint4 b, uint2 ranks[9])
{
    uint4 block = uint4(0x187adu, 0u, 12u, 0u);
    [unroll] for (uint c = 0; c < 4; ++c)
    {
        AstcWriteBits128(block, 17u + 12u * c, 6u, a[c]);
        AstcWriteBits128(block, 23u + 12u * c, 6u, b[c]);
    }
    uint4 stream = 0u;
    [unroll] for (uint group = 0; group < 6; ++group)
    {
        uint i = group * 3u;
        uint x = kDualCode[ranks[i >> 1u][i & 1u]];
        uint y = kDualCode[ranks[(i + 1u) >> 1u][(i + 1u) & 1u]];
        uint z = kDualCode[ranks[(i + 2u) >> 1u][(i + 2u) & 1u]];
        uint q = AstcPack3Quints(x >> 1u, y >> 1u, z >> 1u);
        uint bits = (x & 1u) | ((q & 7u) << 1u) | ((y & 1u) << 4u) | (((q >> 3u) & 3u) << 5u) |
                    ((z & 1u) << 7u) | ((q >> 5u) << 8u);
        AstcWriteBits128(stream, group * 10u, 10u, bits);
    }
    block.z |= reversebits(stream.y);
    block.w = reversebits(stream.x);
    return block;
}

uint4 FitSixDualAlpha(uint pixels[36], uint2 origin, uint2 extent)
{
    uint4 lo = 255u, hi = 0u, sum = 0u;
    [loop] for (uint i = 0; i < 36; ++i)
    {
        uint4 c = DualBytes(pixels[i]);
        lo = min(lo, c);
        hi = max(hi, c);
        sum += c;
    }
    if (all(lo == hi))
        return _IncumbentBlocks.Load(int3(origin / 6u, 0));
    uint3 span = hi.rgb - lo.rgb;
    uint axis = span.g > span.r ? 1u : 0u;
    if (span.b > span[axis])
        axis = 2u;
    float4 mean = float4(sum) / 36.0;
    float3 cov = 0.0;
    [loop] for (uint i = 0; i < 36; ++i)
    {
        float3 diff = float3(UnpackRgb(pixels[i])) - mean.rgb;
        cov += diff * diff[axis];
    }
    float3 slope = cov / max(1.0, cov[axis]);
    float4 low = float4(floor(mean.rgb + slope * (lo[axis] - mean[axis]) + .5), lo.a);
    float4 high = float4(floor(mean.rgb + slope * (hi[axis] - mean[axis]) + .5), hi.a);
    uint2 bestError = ~0u;
    uint4 best = 0u;
    [loop] for (uint attempt = 0; attempt < 3; ++attempt)
    {
        uint4 c0 = ((uint4)clamp(low, 0, 255) * 63u + 127u) / 255u;
        uint4 c1 = ((uint4)clamp(high, 0, 255) * 63u + 127u) / 255u;
        int4 a = int4((c0 << 2u) | (c0 >> 4u)), b = int4((c1 << 2u) | (c1 >> 4u));
        if (dot(a.rgb, int3(1, 1, 1)) > dot(b.rgb, int3(1, 1, 1)))
        {
            uint4 code = c0;
            c0 = c1;
            c1 = code;
            int4 previous = a;
            a = b;
            b = previous;
        }
        int4 dir = b - a;
        float3 rgbProj = (float3)dir.rgb * (64.0 / max(dot(dir.rgb, dir.rgb), 1));
        float alphaProj = (float)dir.a * (64.0 / max(dir.a * dir.a, 1));
        float2 fit[9];
        [unroll] for (uint i = 0; i < 9; ++i) fit[i] = 0.0;
        [loop] for (uint y = 0; y < 6; ++y)
        {
            float2 row[3];
            row[0] = 0.0;
            row[1] = 0.0;
            row[2] = 0.0;
            [unroll] for (uint x = 0; x < 6; ++x)
            {
                float4 offset = float4(DualBytes(pixels[y * 6 + x])) - (float4)a;
                float2 proj = float2(dot(offset.rgb, rgbProj), offset.a * alphaProj);
                [unroll] for (uint k = 0; k < 3; ++k) row[k] += proj * kDualFit[x][k];
            }
            [unroll] for (uint v = 0; v < 3; ++v)[unroll] for (uint u = 0; u < 3; ++u) fit[v * 3 + u] +=
                row[u] * kDualFit[y][v];
        }
        uint2 ranks[9], level[9];
        [unroll] for (uint k = 0; k < 9; ++k)
        {
            uint2 r = uint2(DualRank(fit[k].x), DualRank(fit[k].y));
            ranks[k] = r;
            level[k] = uint2(kDualLevel[r.x], kDualLevel[r.y]);
        }
        uint2 error = 0u, sw = 0u, sww = 0u;
        uint4 spw = 0u;
        [loop] for (uint y = 0; y < 6; ++y)[unroll] for (uint x = 0; x < 6; ++x)
        {
            uint2 xy = uint2(kDualCoord[x], kDualCoord[y]);
            uint2 grid = xy >> 4u, frac = xy & 15u;
            uint2 next = min(grid + 1u, 2u);
            uint w11 = (frac.x * frac.y + 8u) >> 4u;
            uint2 w =
                (level[grid.y * 3u + grid.x] * (16u - frac.x - frac.y + w11) +
                 level[grid.y * 3u + next.x] * (frac.x - w11) + level[next.y * 3u + grid.x] * (frac.y - w11) +
                 level[next.y * 3u + next.x] * w11 + 8u) >>
                4u;
            uint4 pixel = DualBytes(pixels[y * 6 + x]);
            sw += w;
            sww += w * w;
            spw += pixel * w.xxxy;
            if (all(origin + uint2(x, y) < extent))
            {
                int4 pred = ((64 * a + dir * int4(w.xxxy)) * 257 + 32) >> 14;
                int4 d = pred - int4(pixel);
                uint4 sq = uint4(d * d);
                uint rgb = sq.r + sq.g + sq.b;
                error += uint2(rgb, sq.a);
            }
        }
        if (all(error <= bestError) && any(error < bestError))
        {
            bestError = error;
            best = PackDualAlpha(c0, c1, ranks);
        }
        if (attempt < 2)
        {
            uint2 denom = 36u * sww - sw * sw;
            float4 dr = (36.0 * (float4)spw - (float4)sum * sw.xxxy) / max(1.0, float4(denom.xxxy));
            float4 e0 = mean - dr * float4(sw.xxxy) / 36.0;
            [unroll] for (uint c = 0; c < 4; ++c)
            {
                low[c] = denom[c == 3u ? 1u : 0u] > 0u ? floor(e0[c] + 0.5) : a[c];
                high[c] = denom[c == 3u ? 1u : 0u] > 0u ? floor(e0[c] + 64.0 * dr[c] + 0.5) : b[c];
            }
        }
    }
    return best;
}

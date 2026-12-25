#ifndef ASTC_GPU_FULL_GRID_REFINE_HLSL
#define ASTC_GPU_FULL_GRID_REFINE_HLSL

#include "AstcGpuBise.hlsl"

// Decode the three BISE quint digits from their shared 7-bit codeword.
uint3 AstcRefineUnpackQuints(uint code)
{
    uint a = code & 7u;
    uint b = (code >> 3u) & 3u;
    uint c = code >> 5u;
    if (a < 5u) return uint3(a, b, c);
    if (a == 5u) return uint3(b, 4u, c);
    if (c == 0u) return a == 6u ? uint3(4u, 4u, b) : uint3(4u, 4u, 4u);
    if (c == 1u) return a == 6u ? uint3(4u, b, 4u) : uint3(b, 4u, 4u);
    return uint3((3u - c) * 2u + (a & 1u), b, 4u);
}

// For these two formats every read is at most 19 bits in the lower 96 bits.
uint AstcRefineReadBits(uint4 stream, uint start, uint width)
{
    uint word = start >> 5u;
    uint shift = start & 31u;
    uint bits = stream[word] >> shift;
    if (shift + width > 32u)
        bits |= stream[word + 1u] << (32u - shift);
    return bits & ((1u << width) - 1u);
}

void AstcRefineDirectEndpoints(uint4 block, bool alpha, out uint4 ep0, out uint4 ep1)
{
    // Both layouts encode endpoints at Q80. A group of three endpoint
    // values interleaves four low bits per value with 3, 2, 2 quint bits.
    uint endpoints[9];
    [unroll] for (uint group = 0u; group < 3u; ++group)
    {
        uint bits = AstcRefineReadBits(block, 17u + 19u * group, group == 2u ? 13u : 19u);
        uint q = ((bits >> 4u) & 7u) | ((bits >> 8u) & 24u) | ((bits >> 12u) & 96u);
        uint3 quint = AstcRefineUnpackQuints(q);
        uint3 low = uint3(bits, bits >> 7u, bits >> 13u) & 15u;
        [unroll] for (uint i = 0u; i < 3u; ++i)
            endpoints[3u * group + i] = AstcUnquantizeColor((quint[i] << 4u) | low[i], ASTC_QUANT_80);
    }
    ep0 = uint4(endpoints[0], endpoints[2], endpoints[4], alpha ? endpoints[6] : 255u);
    ep1 = uint4(endpoints[1], endpoints[3], endpoints[5], alpha ? endpoints[7] : 255u);
    if (ep0.r + ep0.g + ep0.b > ep1.r + ep1.g + ep1.b)
    {
        // Direct endpoints in reversed RGB order signal blue contraction.
        ep0.rg = (ep0.rg + ep0.b) >> 1u;
        ep1.rg = (ep1.rg + ep1.b) >> 1u;
        uint4 swap = ep0;
        ep0 = ep1;
        ep1 = swap;
    }
}

uint2 AstcRefineError(uint4 pixel, uint4 decoded)
{
    int4 delta = (int4)pixel - (int4)decoded;
    uint4 squared = (uint4)(delta * delta);
    uint rgb = squared.r + squared.g + squared.b;
    return uint2(rgb, squared.a);
}

// The caller supplies AstcRefineLoadPixel(uint2) in the encoder's RGBA8 domain.
// Only one-plane, one-partition, direct endpoint blocks with one weight per
// texel qualify. The existing rank wins ties on both quality metrics.
uint4 AstcRefineFullGridWeights(uint4 block, uint footprint, uint2 origin, uint2 extent)
{
    bool five = footprint == 5u;
    uint header = block.x & 0x1ffffu;
    if (!(five && header == 0x180f2u) && !(footprint == 6u && header == 0x10108u))
        return block;

    uint4 ep0, ep1;
    AstcRefineDirectEndpoints(block, five, ep0, ep1);
    uint4 palette[5];
    uint maxRank = five ? 4u : 3u;
    [unroll] for (uint rank = 0u; rank < 5u; ++rank)
    {
        uint weight = five ? rank * 16u : min(rank * 21u + (rank >= 2u ? 1u : 0u), 64u);
        palette[rank] = ((ep0 * (64u - weight) + ep1 * weight) * 257u + 32u) >> 14u;
    }

    uint4 original = AstcReverse128(block);
    // Q5 has a partial ninth group; its single quint uses three bits.
    if (five) original.y &= 0x07ffffffu;
    uint4 outBits = 0u;
    uint3 quints = 0u;
    uint lane = 0u;
    bool changed = false;
    [loop] for (uint i = 0u; i < footprint * footprint; ++i)
    {
        uint old;
        if (five)
        {
            if (lane == 0u)
                quints = AstcRefineUnpackQuints(AstcRefineReadBits(original, (i / 3u) * 7u, 7u));
            old = quints[lane];
        }
        else old = AstcRefineReadBits(original, i * 2u, 2u);

        uint4 pixel = AstcRefineLoadPixel(min(origin + uint2(i % footprint, i / footprint), extent - 1u));
        uint best = old;
        uint2 err = AstcRefineError(pixel, palette[old]);
        [unroll] for (int step = -1; step <= 1; step += 2)
        {
            uint trial = (uint)clamp((int)old + step, 0, (int)maxRank);
            uint2 next = AstcRefineError(pixel, palette[trial]);
            if (all(next <= err) && any(next < err))
            {
                best = trial;
                err = next;
            }
        }
        changed = changed || best != old;
        if (five)
        {
            if (lane == 0u) quints.x = best;
            else if (lane == 1u) quints.y = best;
            else quints.z = best;
            if (lane == 2u || i == 24u)
            {
                // The truncated final group has only one digit. A noncanonical
                // input can decode to nonzero padding digits; never repack those.
                uint code = i == 24u ? quints.x : AstcPack3Quints(quints.x, quints.y, quints.z);
                AstcWriteBits128(outBits, (i / 3u) * 7u, i == 24u ? 3u : 7u, code);
            }
            lane = lane == 2u ? 0u : lane + 1u;
        }
        else AstcWriteBits128(outBits, i * 2u, 2u, best);
    }
    if (!changed) return block;
    uint4 keep = five ? uint4(0xffffffffu, 0xffffffffu, 0x1fu, 0u)
                      : uint4(0xffffffffu, 0x00ffffffu, 0u, 0u);
    return (block & keep) | AstcReverse128(outBits);
}

#endif

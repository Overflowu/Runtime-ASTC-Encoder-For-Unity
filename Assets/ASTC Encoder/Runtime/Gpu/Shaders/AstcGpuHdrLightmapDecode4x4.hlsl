uint UnpackCanonicalTrits(uint packed)
{
    uint firstThree = packed & 31u;
    uint fourth = (packed >> 5u) & 3u;
    uint fifth = packed >> 7u;
    if ((packed & 28u) == 28u)
    {
        firstThree = ((packed >> 5u) << 2u) | (packed & 3u);
        fourth = 2u;
        fifth = 2u;
    }
    else if (fourth == 3u)
    {
        fourth = packed >> 7u;
        fifth = 2u;
    }

    uint first = firstThree & 3u;
    uint second = (firstThree >> 2u) & 3u;
    uint third = firstThree >> 4u;
    if (first == 3u)
    {
        first = second;
        second = third;
        third = 2u;
    }
    else if (second == 3u)
    {
        second = 2u;
        third = 2u;
    }
    return first | (second << 2u) | (third << 4u) | (fourth << 6u) | (fifth << 8u);
}

void ReadFiveTritSymbols(uint4 block, uint start, uint bits, out uint4 values, out uint last)
{
    uint packed = ReadBits(block, start + bits, 2u);
    packed |= ReadBits(block, start + 2u * bits + 2u, 2u) << 2u;
    packed |= ReadBits(block, start + 3u * bits + 4u, 1u) << 4u;
    packed |= ReadBits(block, start + 4u * bits + 5u, 2u) << 5u;
    packed |= ReadBits(block, start + 5u * bits + 7u, 1u) << 7u;
    uint trits = UnpackCanonicalTrits(packed);
    values = uint4(ReadBits(block, start, bits), ReadBits(block, start + bits + 2u, bits),
        ReadBits(block, start + 2u * bits + 4u, bits), ReadBits(block, start + 3u * bits + 5u, bits));
    values |= (((trits >> uint4(0u, 2u, 4u, 6u)) & 3u) << bits);
    last = ReadBits(block, start + 4u * bits + 7u, bits) | (((trits >> 8u) & 3u) << bits);
}

uint ReadSingleTritSymbol(uint4 block, uint start, uint bits)
{
    return ReadBits(block, start, bits) | (ReadBits(block, start + bits, 2u) << bits);
}

uint4 UnquantizeTailEndpoint192(uint4 code)
{
    return ((((code >> 1u) & 31u) << 2u) | (code >> 6u)) ^ ((code & 1u) * 255u);
}

uint UnquantizeTailWeight12(uint code)
{
    uint rank = 3u * ((code >> 1u) & 1u) + (code >> 2u);
    uint weight = rank * 6u - (uint)(rank != 0u) - (uint)(rank == 5u);
    return (code & 1u) != 0u ? 64u - weight : weight;
}

bool DecodeTailIncumbent(uint4 block, out float3 low, out float3 high, out uint4 weights)
{
    low = 0.0;
    high = 0.0;
    weights = 0u;
    if ((block.x & 0x1f800u) != (11u << 13u))
        return false;
    uint mode = block.x & 2047u;
    bool sparse = mode == 0x233u || mode == 0x3dfu;
    if (!sparse && mode != 0x251u && mode != 0x242u)
        return false;

    if (mode == 0x242u)
    {
        uint4 codes;
        uint last;
        ReadFiveTritSymbols(block, 17u, 6u, codes, last);
        uint4 bytes = UnquantizeTailEndpoint192(codes);
        uint4 tail = UnquantizeTailEndpoint192(uint4(last, ReadSingleTritSymbol(block, 55u, 6u), 0u, 0u));
        g_AstcHdrWork[0].w = bytes.x;
        g_AstcHdrWork[1].w = bytes.y;
        g_AstcHdrWork[2].w = bytes.z;
        g_AstcHdrWork[3].w = bytes.w;
        g_AstcHdrWork[4].w = tail.x;
        g_AstcHdrWork[5].w = tail.y;
    }
    else
    {
        [unroll] for (uint i = 0u; i < 6u; ++i)
            g_AstcHdrWork[i].w = ReadBits(block, 17u + 8u * i, 8u);
    }
    AstcUnpackHdrRgb(low, high);

    uint4 symbols = AstcReverse128(block);
    if (mode == 0x251u)
    {
        [unroll] for (uint group = 0u; group < 3u; ++group)
        {
            uint4 codes;
            uint last;
            ReadFiveTritSymbols(symbols, group * 18u, 2u, codes, last);
            [unroll] for (uint i = 0u; i < 5u; ++i)
            {
                uint index = group * 5u + i;
                uint code = i == 4u ? last : codes[i & 3u];
                weights[index >> 2u] |= UnquantizeTailWeight12(code) << ((index & 3u) * 8u);
            }
        }
        weights.w |= UnquantizeTailWeight12(ReadSingleTritSymbol(symbols, 54u, 2u)) << 24u;
    }
    else if (mode == 0x242u)
    {
        [unroll] for (uint i = 0u; i < 16u; ++i)
        {
            uint weight = AstcUnquantizePow2Weight(ReadBits(symbols, 4u * i, 4u), 4u);
            weights[i >> 2u] |= weight << ((i & 3u) * 8u);
        }
    }
    else
    {
        bool vertical = mode == 0x233u;
        uint4 lines = 0u;
        [unroll] for (uint i = 0u; i < 4u; ++i)
        {
            if (vertical)
                lines[i] = ReadBits(symbols, 5u * i, 5u) |
                    (ReadBits(symbols, 5u * i + 20u, 5u) << 5u) |
                    (ReadBits(symbols, 5u * i + 40u, 5u) << 10u);
            else
                lines[i] = ReadBits(symbols, 15u * i, 15u);
        }
        [unroll] for (uint i = 0u; i < 16u; ++i)
        {
            uint x = i & 3u;
            uint y = i >> 2u;
            uint weight = vertical ? Infill(lines[x], y) : Infill(lines[y], x);
            weights[y] |= weight << (8u * x);
        }
    }
    return true;
}

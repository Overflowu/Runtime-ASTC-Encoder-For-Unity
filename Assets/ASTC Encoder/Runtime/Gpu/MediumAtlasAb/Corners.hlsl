bool DecodeHdrCorners(uint4 block, out float3 low, out float3 high, out uint4 weights)
{
    low = 0.0;
    high = 0.0;
    weights = 0u;
    if ((block.x & 0x1f800u) != (11u << 13u))
        return false;

    uint mode = block.x & 2047u;
    if (mode != 0x233u && mode != 0x3dfu && mode != 0x251u && mode != 0x242u)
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
        uint4 first, third;
        uint unused;
        ReadFiveTritSymbols(symbols, 0u, 2u, first, unused);
        ReadFiveTritSymbols(symbols, 36u, 2u, third, unused);
        weights = uint4(UnquantizeTailWeight12(first.x), UnquantizeTailWeight12(first.w),
            UnquantizeTailWeight12(third.z), UnquantizeTailWeight12(ReadSingleTritSymbol(symbols, 54u, 2u)));
    }
    else if (mode == 0x242u)
    {
        weights = uint4(AstcUnquantizePow2Weight(ReadBits(symbols, 0u, 4u), 4u),
            AstcUnquantizePow2Weight(ReadBits(symbols, 12u, 4u), 4u),
            AstcUnquantizePow2Weight(ReadBits(symbols, 48u, 4u), 4u),
            AstcUnquantizePow2Weight(ReadBits(symbols, 60u, 4u), 4u));
    }
    else
    {
        bool vertical = mode == 0x233u;
        weights = uint4(AstcUnquantizePow2Weight(ReadBits(symbols, 0u, 5u), 5u),
            AstcUnquantizePow2Weight(ReadBits(symbols, vertical ? 15u : 10u, 5u), 5u),
            AstcUnquantizePow2Weight(ReadBits(symbols, vertical ? 40u : 45u, 5u), 5u),
            AstcUnquantizePow2Weight(ReadBits(symbols, 55u, 5u), 5u));
    }
    return true;
}


#ifndef ASTC_GPU_GRADIENT_GATE_4X4_HLSL
#define ASTC_GPU_GRADIENT_GATE_4X4_HLSL

Texture2D<uint> _GradientGateRead;

static const uint kAstcLdrRouteStock = 0u;
static const uint kAstcLdrRouteAlpha = 1u;
static const uint kAstcLdrRouteGradient = 2u;
static const uint kAstcLdrRouteNatural = 4u;

bool AstcGradientCoverageEnough(uint narrow, uint nonbinary)
{
    return narrow >= 56u && nonbinary >= 4u;
}

bool GradientGateOn()
{
#if defined(ASTC_GRADIENT_JOINT)
    return _GradientGateRead.Load(int3(1, 0, 0)) == kAstcLdrRouteGradient;
#else
    // The low byte counts opaque narrow tiles. The next byte counts
    // the subset with more than two colors in each sampled tile.
    uint counts = _GradientGateRead.Load(int3(0, 0, 0));
    return AstcGradientCoverageEnough(counts & 255u, counts >> 8u);
#endif
}

#endif

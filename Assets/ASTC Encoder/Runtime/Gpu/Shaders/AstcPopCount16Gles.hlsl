#ifndef ASTC_POPCOUNT16_GLES_HLSL
#define ASTC_POPCOUNT16_GLES_HLSL

// HLSLcc can assign the signed GLSL bitCount result to unsigned temporaries.
// The encoder's masks contain one bit per texel in a 4x4 ASTC block.
uint AstcPopCount16(uint mask)
{
#if defined(SHADER_API_GLES3)
    mask -= (mask >> 1u) & 0x5555u;
    mask = (mask & 0x3333u) + ((mask >> 2u) & 0x3333u);
    mask = (mask + (mask >> 4u)) & 0x0f0fu;
    return (mask + (mask >> 8u)) & 0x1fu;
#else
    return countbits(mask);
#endif
}

#endif

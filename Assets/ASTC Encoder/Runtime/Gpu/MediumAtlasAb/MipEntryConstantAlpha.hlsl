Texture2D<float4> _AstcSourceTex;
RWTexture2D<uint4> _AstcDestTex;

uint _AstcSrcWidth;
uint _AstcSrcHeight;
uint _AstcMipLevel;
uint _AstcBlockCountX;
uint _AstcBlockCountY;
uint _AstcMode;
uint _AstcIsSRGB;
uint _AstcUseAlphaWeight;
uint _AstcQuality;

#include "Schedule.hlsl"
#include "MipCoreConstantAlpha.hlsl"

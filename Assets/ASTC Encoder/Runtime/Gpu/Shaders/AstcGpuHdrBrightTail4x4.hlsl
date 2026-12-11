struct HdrScaleFit
{
    uint4 endpoints;
    float3 low;
    float3 high;
    float linearError;
    float perceptual;
    uint4 symbols;
};

float3 TailDecodeLns(float3 value)
{
    uint3 bits = (uint3)value;
    uint3 fraction = bits & 2047u;
    uint3 mapped = (fraction < 512u) ? fraction * 3u :
        ((fraction < 1536u) ? fraction * 4u - 512u : fraction * 5u - 2048u);
    return f16tof32(min(((bits >> 11u) << 10u) + (mapped >> 3u), 0x7bffu));
}

float3 TailExposureScale(float3 value)
{
    // The derivative of the exposure metric decays on channels that saturate.
    return rcp(sqrt(max(value, 0.015625)) * max(1.0, value));
}

void TailScaleEndpoints(float3 low, float3 high, out uint4 codes, out float3 decodedLow, out float3 decodedHigh)
{
    const int3 rgbBits[6] = {
        int3(11, 5, 7), int3(11, 6, 5), int3(10, 5, 8),
        int3(9, 6, 7), int3(8, 7, 6), int3(7, 7, 7)
    };
    const int quantStep[6] = { 32, 32, 64, 128, 256, 512 };
    float span = max(0.0, dot(high - low, 1.0 / 3.0));
    float bestError = 1e30;
    codes = 0u;
    decodedLow = 0.0;
    decodedHigh = 0.0;
    [loop] for (uint mode = 0u; mode < 6u; ++mode)
    {
        int3 limits = (1 << rgbBits[mode]) - 1;
        int step = quantStep[mode];
        int3 rgb = (int3)clamp(floor(high / (float)step + 0.5), 0.0, (float)limits.r);
        uint major = mode == 5u || (rgb.r >= rgb.g && rgb.r >= rgb.b) ? 0u :
            rgb.g >= rgb.b ? 1u : 2u;
        int3 reordered = major == 0u ? rgb : major == 1u ? rgb.grb : rgb.bgr;
        int r = reordered.r;
        int g = mode == 5u ? reordered.g : r - reordered.g;
        int b = mode == 5u ? reordered.b : r - reordered.b;
        if (max(g, b) > limits.g)
            continue;
        int scale = (int)clamp(floor(span / (float)step + 0.5), 0.0, (float)limits.b);
        float3 upper = (float3)(rgb * step);
        float3 lower = max(0.0, upper - (float)(scale * step));
        float3 diffLow = lower - low;
        float3 diffHigh = upper - high;
        float error = dot(diffLow, diffLow) + dot(diffHigh, diffHigh);
        if (error >= bestError)
            continue;
        bestError = error;
        decodedLow = lower;
        decodedHigh = upper;
        uint format = mode < 4u ? (mode | (major << 2u)) : mode == 4u ? (12u | major) : 15u;
        uint bit0 = (mode == 0u || mode == 2u) ? r >> 9u : (mode == 1u || mode == 3u) ? r >> 8u : g >> 6u;
        uint bit1 = (mode == 0u || mode == 2u) ? r >> 8u : g >> 5u;
        uint bit2 = mode <= 3u ? r >> 7u : b >> 6u;
        uint bit3 = mode == 0u ? r >> 10u : mode == 2u ? r >> 6u : b >> 5u;
        uint bit4 = mode == 2u ? scale >> 7u : r >> 6u;
        uint bit5 = mode == 1u ? r >> 10u : mode == 4u ? r >> 7u : scale >> 6u;
        uint bit6 = mode == 1u ? r >> 9u : scale >> 5u;
        codes = uint4((r & 63u) | ((format & 3u) << 6u),
                      (g & 31u) | ((bit0 & 1u) << 6u) | ((bit1 & 1u) << 5u) | ((format & 4u) << 5u),
                      (b & 31u) | ((bit2 & 1u) << 6u) | ((bit3 & 1u) << 5u) | ((format & 8u) << 4u),
                      (scale & 31u) | ((bit4 & 1u) << 7u) | ((bit5 & 1u) << 6u) | ((bit6 & 1u) << 5u));
    }
}

uint TailQ24Weight(uint rank)
{
    uint folded = min(rank, 23u-rank);
    uint level = (folded*11u) >> 2u;
    return rank == folded ? level : 64u-level;
}

uint TailQ24Rank(float projection, out uint level)
{
    uint rank = (uint)floor(23.0*saturate(projection) + 0.5);
    float target = saturate(projection)*64.0;
    level = TailQ24Weight(rank);
    float error = target - (float)level;
    uint neighbor = AstcWeightNeighbor(rank, 23u, error);
    uint neighborLevel = TailQ24Weight(neighbor);
    if (abs(target - (float)neighborLevel) < abs(error))
    {
        level = neighborLevel;
        rank = neighbor;
    }
    uint foldedRank = min(rank, 23u-rank);
    uint radixGroup = foldedRank / 3u;
    return radixGroup*2u + (foldedRank - radixGroup*3u)*8u + (uint)(rank > foldedRank);
}

uint4 TailPackScaleQ24(HdrScaleFit fit)
{
    uint4 block = 0u;
    [unroll] for (uint i = 0u; i < 16u; ++i)
        AstcSetBiseVal(i, (fit.symbols[i >> 2u] >> ((i & 3u) * 5u)) & 31u);
    AstcEncodeBise(block, 0u, ASTC_QUANT_24, 16u);
    block = AstcReverse128(block);
    block.x |= 0xe243u | (fit.endpoints.x << 17u) | (fit.endpoints.y << 25u);
    block.y |= (fit.endpoints.y >> 7u) | (fit.endpoints.z << 1u) | (fit.endpoints.w << 9u);
    return block;
}

void TailGetIncumbentEndpoints(HdrFit incumbent, out float3 lo, out float3 hi)
{
    [unroll] for (uint q = 0u; q < 6u; ++q)
    {
        uint symbol = (incumbent.endpoints[q / 3u] >> ((q % 3u) * 8u)) & 255u;
        g_AstcHdrWork[q].w = AstcUnquantizeColor(symbol, incumbent.endpointQuant);
    }
    AstcUnpackHdrRgb(lo, hi);
}

float3 TailDecodeIncumbent(HdrFit incumbent, float3 lo, float3 hi, uint texel)
{
    uint symbol = (incumbent.weights[texel >> 3u] >> (4u * (texel & 7u))) & 15u;
    float3 weights;
    if (incumbent.separateChannel < 3u)
    {
        uint sharedLevel = AstcUnquantizePow2Weight(symbol & 3u, 2u);
        uint separatedLevel = AstcUnquantizePow2Weight(symbol >> 2u, 2u);
        uint index = incumbent.separateChannel;
        weights = lerp(float3(sharedLevel, sharedLevel, sharedLevel), (float)separatedLevel,
            float3(index == 0u, index == 1u, index == 2u));
    }
    else
        weights = (float)AstcUnquantizeWeight(symbol, incumbent.weightQuant);
    return TailDecodeLns(floor(lo + (hi - lo)*(weights * (1.0 / 64.0)) + 0.5));
}

#if defined(ASTC_HDR_BRIGHT_TAIL_DIRECT)
bool TryBrightTail(HdrFit incumbent, uint2 basePixel, float3 mean, out uint4 result)
{
    uint4 cache[16];
    float3 sourceSum = 0.0;
    float peak = 0.0;
    float3 baseLinear = 0.0;
    float3 basePerceptual = 0.0;
    float lower = 1e20, upper = -1e20;
    float3 baseLo, baseHi;
    TailGetIncumbentEndpoints(incumbent, baseLo, baseHi);
    uint2 viewportEnd = uint2(_AstcSrcWidth, _AstcSrcHeight) - 1u;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 position = min(basePixel + uint2(i & 3u, i >> 2u), viewportEnd);
        float3 color = max(0.0, min(_AstcSourceTex.Load(int3(position, _AstcMipLevel)).rgb, 65504.0));
        peak = max(peak, max(color.r, max(color.g, color.b)));
        float3 reconstructed = TailDecodeIncumbent(incumbent, baseLo, baseHi, i);
        float3 pixelDelta = color - reconstructed;
        float3 exposureDelta = TailExposureScale(color) * pixelDelta;
        baseLinear += pixelDelta * pixelDelta;
        basePerceptual += exposureDelta * exposureDelta;
        float3 sanitized = float3(color.r > 0.0 ? color.r : 0.0,
            color.g > 0.0 ? color.g : 0.0, color.b > 0.0 ? color.b : 0.0);
        float4 rounded = clamp(floor(AstcFloatToLns4(float4(sanitized, 1.0)) + 0.5), 0.0, 65535.0);
        float3 lns = rounded.rgb;
        uint3 halfColor = f32tof16(color);
        uint3 lnsBits = (uint3)lns;
        cache[i].xyz = halfColor | (lnsBits << 16u);
        sourceSum += lns;
        float value = dot(lns-mean, 1.0 / 3.0);
        lower = min(lower, value);
        upper = max(upper, value);
    }
    float linearLimit = dot(baseLinear, 1.0);
    float perceptualLimit = dot(basePerceptual, 1.0);
    float3 trialLow = mean + lower;
    float3 trialHigh = mean + upper;
    HdrScaleFit winner = (HdrScaleFit)0;
    winner.linearError = linearLimit;
    bool permitRawGain = linearLimit > 0.026 * peak;
    // CEM7 moves all active RGB channels by a common distance. Initialize that
    // direction directly from the source range and spend the exact score on the
    // refitted endpoints only.
    float previousSpan = max(1.0, upper - lower);
    float sumW = 0.0, sumW2 = 0.0;
    float3 sumXW = 0.0;
    [unroll] for (uint index = 0u; index < 16u; ++index)
    {
        float3 lns = (float3)(cache[index].xyz >> 16u);
        float position = dot(lns - mean, 1.0 / 3.0);
        float fraction = (position - lower) / previousSpan;
        uint level;
        TailQ24Rank(fraction, level);
        float weight = (float)level / 64.0;
        sumW += weight;
        sumW2 += weight * weight;
        sumXW += lns * weight;
    }
    float determinant = 16.0 * sumW2 - sumW * sumW;
    if (determinant > 1e-6)
    {
        float3 slope = (16.0 * sumXW - sourceSum * sumW) / determinant;
        float width = max(0.0, dot(slope, 1.0 / 3.0));
        trialLow = (sourceSum - width * sumW) / 16.0;
        trialHigh = trialLow + width;
    }

    HdrScaleFit trial = (HdrScaleFit)0;
    TailScaleEndpoints(trialLow, trialHigh, trial.endpoints, trial.low, trial.high);
    float3 direction = trial.high - trial.low;
    float3 projection = direction / max(1.0, dot(direction, direction));
    [unroll] for (uint index = 0u; index < 16u; ++index)
    {
        uint3 packed = cache[index].xyz;
        float3 sourceLns = (float3)(packed >> 16u);
        float3 color = f16tof32(packed & 65535u);
        float fraction = dot(sourceLns - trial.low, projection);
        uint level;
        uint code = TailQ24Rank(fraction, level);
        trial.symbols[index >> 2u] |= code << ((index & 3u) * 5u);
        float weight = (float)level / 64.0;
        float3 decoded = TailDecodeLns(floor(trial.low + direction * weight + 0.5));
        float3 delta = color - decoded;
        trial.linearError += dot(delta, delta);
        if (!permitRawGain)
        {
            float3 exposure = TailExposureScale(color) * delta;
            trial.perceptual += dot(exposure, exposure);
        }
    }
    if (trial.linearError < linearLimit && (permitRawGain || trial.perceptual <= perceptualLimit))
        winner = trial;
    if (winner.linearError >= linearLimit)
    {
        result = 0u;
        return false;
    }
    result = TailPackScaleQ24(winner);
    return true;
}
#else
bool TryBrightTail(HdrFit incumbent, uint2 basePixel, float3 mean, out uint4 result)
{
    float3 raw[16];
    float3 sourceLnsPixels[16];
    float3 sourceSum = 0.0;
    float peak = 0.0;
    float3 baseLinear = 0.0;
    float3 basePerceptual = 0.0;
    float lower = 1e20, upper = -1e20;
    float3 baseLo, baseHi;
    TailGetIncumbentEndpoints(incumbent, baseLo, baseHi);
    uint2 viewportEnd = uint2(_AstcSrcWidth, _AstcSrcHeight) - 1u;
    [loop] for (uint i = 0u; i < 16u; ++i)
    {
        uint2 position = min(basePixel + uint2(i & 3u, i >> 2u), viewportEnd);
        raw[i] = max(0.0, min(_AstcSourceTex.Load(int3(position, _AstcMipLevel)).rgb, 65504.0));
        peak = max(peak, max(raw[i].r, max(raw[i].g, raw[i].b)));
        float3 reconstructed = TailDecodeIncumbent(incumbent, baseLo, baseHi, i);
        float3 pixelDelta = raw[i] - reconstructed;
        float3 exposureDelta = TailExposureScale(raw[i]) * pixelDelta;
        baseLinear += pixelDelta * pixelDelta;
        basePerceptual += exposureDelta * exposureDelta;
        float3 sanitized = float3(raw[i].r > 0.0 ? raw[i].r : 0.0,
            raw[i].g > 0.0 ? raw[i].g : 0.0, raw[i].b > 0.0 ? raw[i].b : 0.0);
        float4 rounded = clamp(floor(AstcFloatToLns4(float4(sanitized, 1.0)) + 0.5), 0.0, 65535.0);
        float3 lns = rounded.rgb;
        sourceLnsPixels[i] = lns;
        sourceSum += lns;
        float value = dot(lns-mean, 1.0 / 3.0);
        lower = min(lower, value);
        upper = max(upper, value);
    }
    float linearLimit = dot(baseLinear, 1.0);
    float perceptualLimit = dot(basePerceptual, 1.0);
    float3 trialLow = mean + lower;
    float3 trialHigh = mean + upper;
    HdrScaleFit winner = (HdrScaleFit)0;
    winner.linearError = linearLimit;
    [loop] for (uint refinement = 0u; refinement < 2u; ++refinement)
    {
        HdrScaleFit trial = (HdrScaleFit)0;
        TailScaleEndpoints(trialLow, trialHigh, trial.endpoints, trial.low, trial.high);
        float3 direction = trial.high - trial.low;
        float3 projection = direction / max(1.0, dot(direction, direction));
        float sw = 0.0, sw2 = 0.0;
        float3 swp = 0.0;
        [unroll] for (uint i = 0u; i < 16u; ++i)
        {
            float3 sourceLns = sourceLnsPixels[i];
            float fraction = dot(sourceLns - trial.low, projection);
            uint level;
            uint code = TailQ24Rank(fraction, level);
            trial.symbols[i >> 2u] |= code << ((i & 3u)*5u);
            float w = (float)level * (1.0 / 64.0);
            sw += w;
            sw2 += w*w;
            swp += sourceLns*w;
            float3 reconstructed = TailDecodeLns(floor(trial.low + direction*w + 0.5));
            float3 delta = raw[i] - reconstructed;
            trial.linearError += dot(delta, delta);
            float3 perceptual = TailExposureScale(raw[i]) * delta;
            trial.perceptual += dot(perceptual, perceptual);
        }
        if (trial.linearError < winner.linearError && (trial.perceptual <= perceptualLimit ||
            linearLimit > 0.026 * peak))
            winner = trial;
        float determinant = 16.0 * sw2 - sw * sw;
        float3 slope = (16.0 * swp - sourceSum * sw) / max(determinant, 1e-6);
        float width = max(0.0, dot(slope, 1.0 / 3.0));
        trialLow = (sourceSum - width * sw) / 16.0;
        trialHigh = trialLow + width;
    }
    if (winner.linearError >= linearLimit)
    {
        result = 0u;
        return false;
    }
    result = TailPackScaleQ24(winner);
    return true;
}
#endif

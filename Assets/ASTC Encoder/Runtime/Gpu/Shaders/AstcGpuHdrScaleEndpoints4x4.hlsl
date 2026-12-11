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


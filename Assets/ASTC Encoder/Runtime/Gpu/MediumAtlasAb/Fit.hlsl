struct HdrFit
{
    uint2 weights;
    uint2 endpoints;
    uint blockMode;
    uint weightQuant;
    uint endpointQuant;
    uint separateChannel;
    float3 channelError;
    float3 refitLow;
    float3 refitHigh;
};


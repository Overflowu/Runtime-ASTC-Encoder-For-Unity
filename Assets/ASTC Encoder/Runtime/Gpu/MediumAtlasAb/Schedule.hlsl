static uint g_Level;
static uint g_Side;
static uint g_SourceY;

static const uint k_First[5] = {0u, 16384u, 20480u, 21504u, 21760u};
static const uint k_SourceY[4] = {0u, 512u, 768u, 896u};

void SetLevel(uint level)
{
    g_Level = level;
    g_Side = 512u >> level;
    g_SourceY = k_SourceY[level];
}

uint2 ResolveBlock(uint ordinal)
{
    SetLevel(ordinal < k_First[1] ? 0u : ordinal < k_First[2] ? 1u : ordinal < k_First[3] ? 2u : 3u);
    uint local = ordinal - k_First[g_Level];
    uint logWidth = 7u - g_Level;
    return uint2(local & ((1u << logWidth) - 1u), local >> logWidth);
}

uint2 AtlasBlock(uint2 block)
{
    return block + uint2(0u, g_SourceY >> 2u);
}

float4 ReadSource(uint2 texel)
{
    return _AstcSourceTex.Load(int3(texel + uint2(0u, g_SourceY), 0));
}

uint _MipFirst;
uint _MipCount;
uint _QueueStride;

static const uint k_Dual = 0u;
static const uint k_Opaque = 1u;
static const uint k_Alpha = 2u;
static const uint k_ProfileOffset = 48u;
static const uint k_HeaderSize = 64u;
static const uint k_BrightHeaderSize = 16u;

uint ListAddr(uint queue, uint slot)
{
    return k_HeaderSize + 4u * (_QueueStride * queue + slot);
}

#if defined(SCHEDULE_READ_ONLY)
ByteAddressBuffer _ScheduleRead;
#endif
#if defined(SCHEDULE_WRITE)
RWByteAddressBuffer _Schedule;

uint Append(uint queue, uint value)
{
    uint slot;
    _Schedule.InterlockedAdd(16u * queue + 12u, 1u, slot);
    _Schedule.Store(ListAddr(queue, slot), value);
    if ((slot & 63u) == 0)
    {
        uint previous;
        _Schedule.InterlockedMax(16u * queue, (slot >> 6u) + 1u, previous);
    }
    return slot;
}
#endif

#if defined(ATLAS_CLASSIFY) || defined(ATLAS_OPAQUE)
RWByteAddressBuffer _BrightSchedule;
#endif

#if defined(ATLAS_BRIGHT)
ByteAddressBuffer _BrightScheduleRead;
#endif

#if defined(SCHEDULE_READ_ONLY)
#define READ_SCHEDULE _ScheduleRead
#else
#define READ_SCHEDULE _Schedule
#endif

bool IsLightmap()
{
    return READ_SCHEDULE.Load(k_ProfileOffset + 4u * g_Level) != 0u;
}

#include <array>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <vector>

#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include "IUnityGraphics.h"
#include "IUnityGraphicsVulkan.h"

namespace {
enum Marker { Start, BeforeCopy, End, MarkerCount };
enum Status {
    Pending = 0,
    Ready = 1,
    Unsupported = -1,
    UnexpectedMarker = -2,
    Disjoint = -3,
    InvalidCommandBuffer = -4,
    InvalidSample = -5,
};

IUnityGraphics* graphics;
IUnityGraphicsVulkan* vulkan;
int eventBase = -1;
std::mutex mutex;
UnityGfxRenderer renderer;
int activeId;
Status status;
bool hasCopySplit;

VkDevice device;
VkQueryPool pool;
double nsPerTick;
unsigned vkValidBits;
PFN_vkDestroyQueryPool destroyPool;
PFN_vkCmdResetQueryPool resetQueries;
PFN_vkCmdWriteTimestamp writeTimestamp;
PFN_vkGetQueryPoolResults getResults;

EGLContext glContext = EGL_NO_CONTEXT;
std::array<GLuint, MarkerCount> glQueries{};
std::array<GLuint64, MarkerCount> glTicks{};
unsigned glValidBits;
PFNGLQUERYCOUNTEREXTPROC glStamp;
PFNGLGETQUERYOBJECTUI64VEXTPROC glResult;
PFNGLDELETEQUERIESEXTPROC deleteGlQueries;

bool InitVulkan()
{
    const UnityVulkanInstance instance = vulkan->Instance();
    if (!instance.device || !instance.getInstanceProcAddr)
        return false;

    auto properties = reinterpret_cast<PFN_vkGetPhysicalDeviceProperties>(
        instance.getInstanceProcAddr(instance.instance, "vkGetPhysicalDeviceProperties"));
    auto queueProperties = reinterpret_cast<PFN_vkGetPhysicalDeviceQueueFamilyProperties>(
        instance.getInstanceProcAddr(instance.instance, "vkGetPhysicalDeviceQueueFamilyProperties"));
    auto deviceProc = reinterpret_cast<PFN_vkGetDeviceProcAddr>(
        instance.getInstanceProcAddr(instance.instance, "vkGetDeviceProcAddr"));
    if (!properties || !queueProperties || !deviceProc)
        return false;

    uint32_t queueCount = 0;
    queueProperties(instance.physicalDevice, &queueCount, nullptr);
    if (instance.queueFamilyIndex >= queueCount)
        return false;
    std::vector<VkQueueFamilyProperties> queues(queueCount);
    queueProperties(instance.physicalDevice, &queueCount, queues.data());
    vkValidBits = queues[instance.queueFamilyIndex].timestampValidBits;
    VkPhysicalDeviceProperties limits{};
    properties(instance.physicalDevice, &limits);
    nsPerTick = limits.limits.timestampPeriod;
    if (!vkValidBits || nsPerTick <= 0)
        return false;

    device = instance.device;
    auto createPool = reinterpret_cast<PFN_vkCreateQueryPool>(deviceProc(device, "vkCreateQueryPool"));
    destroyPool = reinterpret_cast<PFN_vkDestroyQueryPool>(deviceProc(device, "vkDestroyQueryPool"));
    resetQueries = reinterpret_cast<PFN_vkCmdResetQueryPool>(deviceProc(device, "vkCmdResetQueryPool"));
    writeTimestamp = reinterpret_cast<PFN_vkCmdWriteTimestamp>(deviceProc(device, "vkCmdWriteTimestamp"));
    getResults = reinterpret_cast<PFN_vkGetQueryPoolResults>(deviceProc(device, "vkGetQueryPoolResults"));
    if (!createPool || !destroyPool || !resetQueries || !writeTimestamp || !getResults)
        return false;

    VkQueryPoolCreateInfo info{};
    info.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO;
    info.queryType = VK_QUERY_TYPE_TIMESTAMP;
    info.queryCount = MarkerCount;
    return createPool(device, &info, nullptr, &pool) == VK_SUCCESS;
}

bool InitGl()
{
    const EGLContext context = eglGetCurrentContext();
    if (context == EGL_NO_CONTEXT)
        return false;
    if (context == glContext)
        return true;

    GLint extensionCount = 0;
    glGetIntegerv(GL_NUM_EXTENSIONS, &extensionCount);
    bool foundExtension = false;
    for (GLint i = 0; i < extensionCount; i++) {
        const auto* extension = reinterpret_cast<const char*>(glGetStringi(GL_EXTENSIONS, i));
        if (extension && std::strcmp(extension, "GL_EXT_disjoint_timer_query") == 0) {
            foundExtension = true;
            break;
        }
    }
    if (!foundExtension)
        return false;

    auto generate = reinterpret_cast<PFNGLGENQUERIESEXTPROC>(eglGetProcAddress("glGenQueriesEXT"));
    auto bits = reinterpret_cast<PFNGLGETQUERYIVEXTPROC>(eglGetProcAddress("glGetQueryivEXT"));
    glStamp = reinterpret_cast<PFNGLQUERYCOUNTEREXTPROC>(eglGetProcAddress("glQueryCounterEXT"));
    glResult = reinterpret_cast<PFNGLGETQUERYOBJECTUI64VEXTPROC>(eglGetProcAddress("glGetQueryObjectui64vEXT"));
    deleteGlQueries = reinterpret_cast<PFNGLDELETEQUERIESEXTPROC>(eglGetProcAddress("glDeleteQueriesEXT"));
    if (!generate || !bits || !glStamp || !glResult || !deleteGlQueries)
        return false;

    GLint width = 0;
    bits(GL_TIMESTAMP_EXT, GL_QUERY_COUNTER_BITS_EXT, &width);
    if (width <= 0)
        return false;
    glValidBits = static_cast<unsigned>(width);
    glQueries.fill(0);
    generate(MarkerCount, glQueries.data());
    if (!glQueries[Start] || !glQueries[BeforeCopy] || !glQueries[End]) {
        deleteGlQueries(MarkerCount, glQueries.data());
        return false;
    }
    glContext = context;
    return true;
}

void RecordVulkan(Marker marker)
{
    UnityVulkanRecordingState recording{};
    if (!vulkan->CommandRecordingState(&recording, kUnityVulkanGraphicsQueueAccess_DontCare) ||
        !recording.commandBuffer || recording.renderPass) {
        status = InvalidCommandBuffer;
        return;
    }
    if (marker == Start)
        resetQueries(recording.commandBuffer, pool, 0, MarkerCount);
    const auto stage = marker == Start ? VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT : VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT;
    writeTimestamp(recording.commandBuffer, stage, pool, marker);
    if (marker == End)
        status = Ready;
}

void RecordGl(Marker marker)
{
    if (eglGetCurrentContext() != glContext) {
        status = InvalidCommandBuffer;
        return;
    }

    GLint disjoint = GL_FALSE;
    if (marker == Start) {
        // Clear the disjoint flag for the interval ending at this sample's query read.
        glGetIntegerv(GL_GPU_DISJOINT_EXT, &disjoint);
    } else {
        // Adreno 750 can insert timestamp queries ahead of queued work. Flush
        // immediately before the query, as tested by ANGLE (angleproject:454646311).
        glFlush();
    }
    glStamp(glQueries[marker], GL_TIMESTAMP_EXT);
    if (marker != End)
        return;

    // Blocking reads happen after the end timestamp has been queued.
    glTicks.fill(0);
    glResult(glQueries[End], GL_QUERY_RESULT_EXT, &glTicks[End]);
    glResult(glQueries[Start], GL_QUERY_RESULT_EXT, &glTicks[Start]);
    if (hasCopySplit)
        glResult(glQueries[BeforeCopy], GL_QUERY_RESULT_EXT, &glTicks[BeforeCopy]);
    glGetIntegerv(GL_GPU_DISJOINT_EXT, &disjoint);
    status = disjoint ? Disjoint : Ready;
}

void UNITY_INTERFACE_API Record(int eventId, void* data)
{
    const int offset = eventId - eventBase;
    if (offset < 0 || offset >= MarkerCount)
        return;
    const auto marker = static_cast<Marker>(offset);
    const int id = static_cast<int>(reinterpret_cast<intptr_t>(data));
    std::lock_guard<std::mutex> lock(mutex);
    if (marker == Start) {
        activeId = id;
        renderer = graphics->GetRenderer();
        hasCopySplit = false;
        bool supported = renderer == kUnityGfxRendererVulkan ? vulkan && (pool || InitVulkan())
            : renderer == kUnityGfxRendererOpenGLES30 && InitGl();
        status = supported ? Pending : Unsupported;
    } else if (id != activeId || status != Pending) {
        if (status >= Pending)
            status = UnexpectedMarker;
        return;
    }
    if (status != Pending)
        return;
    if (marker == BeforeCopy)
        hasCopySplit = true;
    if (renderer == kUnityGfxRendererVulkan)
        RecordVulkan(marker);
    else
        RecordGl(marker);
}

void UNITY_INTERFACE_API DeviceEvent(UnityGfxDeviceEventType eventType)
{
    std::lock_guard<std::mutex> lock(mutex);
    if (eventType == kUnityGfxDeviceEventInitialize && vulkan &&
        graphics->GetRenderer() == kUnityGfxRendererVulkan) {
        UnityVulkanPluginEventConfig config{};
        config.renderPassPrecondition = kUnityVulkanRenderPass_EnsureOutside;
        config.graphicsQueueAccess = kUnityVulkanGraphicsQueueAccess_DontCare;
        config.flags = kUnityVulkanEventConfigFlag_SyncWorkerThreads;
        for (int id = eventBase; id < eventBase + MarkerCount; id++)
            vulkan->ConfigureEvent(id, &config);
    } else if (eventType == kUnityGfxDeviceEventShutdown) {
        if (pool) {
            destroyPool(device, pool, nullptr);
            pool = VK_NULL_HANDLE;
        }
        if (glContext != EGL_NO_CONTEXT && eglGetCurrentContext() == glContext)
            deleteGlQueries(MarkerCount, glQueries.data());
        glContext = EGL_NO_CONTEXT;
        status = InvalidSample;
    }
}

uint64_t Delta(uint64_t start, uint64_t end, unsigned width)
{
    const uint64_t mask = width >= 64 ? UINT64_MAX : (uint64_t(1) << width) - 1;
    return (end - start) & mask;
}
}

extern "C" UNITY_INTERFACE_EXPORT void UNITY_INTERFACE_API UnityPluginLoad(IUnityInterfaces* api)
{
    graphics = api->Get<IUnityGraphics>();
    vulkan = api->Get<IUnityGraphicsVulkan>();
    if (!graphics)
        return;
    eventBase = graphics->ReserveEventIDRange(MarkerCount);
    if (eventBase < 0)
        return;
    graphics->RegisterDeviceEventCallback(DeviceEvent);
    DeviceEvent(kUnityGfxDeviceEventInitialize);
}

extern "C" UNITY_INTERFACE_EXPORT void UNITY_INTERFACE_API UnityPluginUnload()
{
    if (graphics && eventBase >= 0)
        graphics->UnregisterDeviceEventCallback(DeviceEvent);
}

extern "C" UNITY_INTERFACE_EXPORT UnityRenderingEventAndData AstcGpuTimestampGetCallback(int* firstEvent)
{
    *firstEvent = eventBase;
    return eventBase < 0 ? nullptr : Record;
}

extern "C" UNITY_INTERFACE_EXPORT int AstcGpuTimestampRead(int id, double* total, double* encode, double* copy)
{
    std::lock_guard<std::mutex> lock(mutex);
    if (id != activeId)
        return InvalidSample;
    if (status != Ready)
        return status;

    std::array<uint64_t, MarkerCount> ticks{};
    double msPerTick = 1e-6;
    unsigned bits = glValidBits;
    if (renderer == kUnityGfxRendererVulkan) {
        if (hasCopySplit) {
            VkResult result = getResults(device, pool, Start, MarkerCount, sizeof(ticks), ticks.data(),
                sizeof(uint64_t), VK_QUERY_RESULT_64_BIT);
            if (result != VK_SUCCESS)
                return -100 - static_cast<int>(result);
        } else {
            for (const auto marker : {Start, End}) {
                VkResult result = getResults(device, pool, marker, 1, sizeof(uint64_t), &ticks[marker],
                    sizeof(uint64_t), VK_QUERY_RESULT_64_BIT);
                if (result != VK_SUCCESS)
                    return -100 - static_cast<int>(result);
            }
        }
        msPerTick *= nsPerTick;
        bits = vkValidBits;
    } else {
        for (int marker = 0; marker < MarkerCount; marker++)
            ticks[marker] = glTicks[marker];
    }
    const uint64_t elapsed = Delta(ticks[Start], ticks[End], bits);
    *total = elapsed * msPerTick;
    *encode = 0.0;
    *copy = 0.0;
    if (hasCopySplit) {
        const uint64_t encoding = Delta(ticks[Start], ticks[BeforeCopy], bits);
        if (encoding > elapsed)
            return InvalidSample;
        *encode = encoding * msPerTick;
        *copy = (elapsed - encoding) * msPerTick;
    }
    return Ready;
}

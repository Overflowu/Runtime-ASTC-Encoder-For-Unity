#include <cstdint>
#include <mutex>
#include <unordered_map>
#include <EGL/egl.h>
#include <GLES3/gl32.h>
#include "IUnityGraphics.h"

namespace
{
struct Upload
{
    GLuint texture;
    GLuint buffer;
    GLenum format;
    GLint firstMip;
    GLsizei firstSize;
    GLsizei count;
    EGLContext context = EGL_NO_CONTEXT;
    GLsync fence = nullptr;
    int status = 0;
    int copyError = 0;
    bool flushed = false;
};

struct FenceTicket
{
    EGLContext context = EGL_NO_CONTEXT;
    GLsync fence = nullptr;
    int status = 0;
    bool flushed = false;
    bool released = false;
};

std::mutex mutex;
std::unordered_map<std::uint32_t, Upload> uploads;
std::unordered_map<std::uint32_t, FenceTicket> fenceTickets;
std::uint32_t nextId;
bool gles;
IUnityGraphics* graphics;
EGLContext stagingContext = EGL_NO_CONTEXT;
PFNGLCOPYIMAGESUBDATAPROC copyImage;
GLuint stagingTexture;
GLenum stagingFormat;
EGLContext gpuScratchContext = EGL_NO_CONTEXT;
int gpuScratchState = 0;
GLuint scratchProgram = 0;
GLuint scratchRgba32ui = 0;
GLuint scratchAstcLinear = 0;
GLuint scratchAstcSrgb = 0;

void ResetGpuScratchState()
{
    gpuScratchContext = EGL_NO_CONTEXT;
    gpuScratchState = 0;
    scratchProgram = 0;
    scratchRgba32ui = 0;
    scratchAstcLinear = 0;
    scratchAstcSrgb = 0;
}

void DeleteGpuScratchObjects()
{
    if (scratchProgram)
    {
        glDeleteProgram(scratchProgram);
        scratchProgram = 0;
    }
    if (scratchRgba32ui)
    {
        glDeleteTextures(1, &scratchRgba32ui);
        scratchRgba32ui = 0;
    }
    if (scratchAstcLinear)
    {
        glDeleteTextures(1, &scratchAstcLinear);
        scratchAstcLinear = 0;
    }
    if (scratchAstcSrgb)
    {
        glDeleteTextures(1, &scratchAstcSrgb);
        scratchAstcSrgb = 0;
    }
}

void ClearGlErrors()
{
    for (int i = 0; i < 8; ++i)
    {
        const GLenum error = glGetError();
        if (error == GL_NO_ERROR || error == GL_CONTEXT_LOST)
            break;
    }
}

void UNITY_INTERFACE_API DeviceEvent(UnityGfxDeviceEventType event)
{
    std::lock_guard<std::mutex> lock(mutex);
    if (event == kUnityGfxDeviceEventInitialize)
        gles = graphics->GetRenderer() == kUnityGfxRendererOpenGLES30;
    else if (event == kUnityGfxDeviceEventShutdown)
    {
        gles = false;
        stagingContext = EGL_NO_CONTEXT;
        copyImage = nullptr;
        stagingTexture = 0;
        stagingFormat = 0;
        ResetGpuScratchState();
        uploads.clear(); // EGL destroys all sync objects with the device context.
        fenceTickets.clear();
    }
}

void EnsureCopyImageProc(EGLContext context)
{
    if (stagingContext != context)
    {
        stagingContext = context;
        copyImage = nullptr;
        stagingTexture = 0;
        stagingFormat = 0;
        GLint major = 0;
        GLint minor = 0;
        glGetIntegerv(GL_MAJOR_VERSION, &major);
        glGetIntegerv(GL_MINOR_VERSION, &minor);
        if (major > 3 || (major == 3 && minor >= 2))
            copyImage = reinterpret_cast<PFNGLCOPYIMAGESUBDATAPROC>(eglGetProcAddress("glCopyImageSubData"));
    }
}

bool CompileScratchProgram()
{
    static const char* kSource = R"(#version 310 es
layout(local_size_x = 1) in;
layout(std430, binding = 0) readonly buffer TailSrc { uvec4 blocks[]; };
layout(binding = 0, rgba32ui) writeonly uniform highp uimage2D dstImage;
void main()
{
    uint i = gl_WorkGroupID.x;
    imageStore(dstImage, ivec2(i, 0), blocks[i]);
})";
    GLuint shader = glCreateShader(GL_COMPUTE_SHADER);
    if (!shader)
        return false;
    glShaderSource(shader, 1, &kSource, nullptr);
    glCompileShader(shader);
    GLint compiled = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (!compiled)
    {
        glDeleteShader(shader);
        return false;
    }
    GLuint program = glCreateProgram();
    if (!program)
    {
        glDeleteShader(shader);
        return false;
    }
    glAttachShader(program, shader);
    glDeleteShader(shader);
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked)
    {
        glDeleteProgram(program);
        return false;
    }
    scratchProgram = program;
    return true;
}

bool CopyThroughGpuScratch(const Upload& upload)
{
    if (gpuScratchContext != upload.context)
    {
        ResetGpuScratchState();
        gpuScratchContext = upload.context;
    }
    if (gpuScratchState < 0)
        return false;
    EnsureCopyImageProc(upload.context);
    if (!copyImage)
    {
        gpuScratchState = -1;
        return false;
    }

    GLint prevProgram = 0;
    GLint prevTex2D = 0;
    GLint prevSsboGeneric = 0;
    GLint prevSsbo0 = 0;
    GLint64 prevSsboStart0 = 0;
    GLint64 prevSsboSize0 = 0;
    GLint prevImgName = 0;
    GLint prevImgLevel = 0;
    GLint prevImgLayered = 0;
    GLint prevImgLayer = 0;
    GLint prevImgAccess = 0;
    GLint prevImgFormat = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &prevProgram);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prevTex2D);
    glGetIntegerv(GL_SHADER_STORAGE_BUFFER_BINDING, &prevSsboGeneric);
    glGetIntegeri_v(GL_SHADER_STORAGE_BUFFER_BINDING, 0, &prevSsbo0);
    glGetInteger64i_v(GL_SHADER_STORAGE_BUFFER_START, 0, &prevSsboStart0);
    glGetInteger64i_v(GL_SHADER_STORAGE_BUFFER_SIZE, 0, &prevSsboSize0);
    glGetIntegeri_v(GL_IMAGE_BINDING_NAME, 0, &prevImgName);
    glGetIntegeri_v(GL_IMAGE_BINDING_LEVEL, 0, &prevImgLevel);
    glGetIntegeri_v(GL_IMAGE_BINDING_LAYERED, 0, &prevImgLayered);
    glGetIntegeri_v(GL_IMAGE_BINDING_LAYER, 0, &prevImgLayer);
    glGetIntegeri_v(GL_IMAGE_BINDING_ACCESS, 0, &prevImgAccess);
    glGetIntegeri_v(GL_IMAGE_BINDING_FORMAT, 0, &prevImgFormat);

    bool checkErrors = (gpuScratchState == 0);
    if (!scratchProgram && !CompileScratchProgram())
    {
        gpuScratchState = -1;
        ClearGlErrors();
        return false;
    }
    if (!scratchRgba32ui)
    {
        glGenTextures(1, &scratchRgba32ui);
        if (!scratchRgba32ui)
        {
            DeleteGpuScratchObjects();
            gpuScratchState = -1;
            ClearGlErrors();
            return false;
        }
        glBindTexture(GL_TEXTURE_2D, scratchRgba32ui);
        glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA32UI, 2, 1);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    }
    GLuint& scratchAstc = (upload.format == 0x93D0u) ? scratchAstcSrgb : scratchAstcLinear;
    if (!scratchAstc)
    {
        glGenTextures(1, &scratchAstc);
        if (!scratchAstc)
        {
            glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(prevTex2D));
            DeleteGpuScratchObjects();
            gpuScratchState = -1;
            ClearGlErrors();
            return false;
        }
        glBindTexture(GL_TEXTURE_2D, scratchAstc);
        glTexStorage2D(GL_TEXTURE_2D, 1, upload.format, 4, 4);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        checkErrors = true;
    }

    glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
    glUseProgram(scratchProgram);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, upload.buffer);
    glBindImageTexture(0, scratchRgba32ui, 0, GL_FALSE, 0, GL_WRITE_ONLY, GL_RGBA32UI);
    glDispatchCompute(static_cast<GLuint>(upload.count), 1, 1);
    glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT | GL_TEXTURE_UPDATE_BARRIER_BIT);
    for (int i = 0; i < upload.count; ++i)
    {
        const GLsizei size = upload.firstSize >> i;
        copyImage(scratchRgba32ui, GL_TEXTURE_2D, 0, i, 0, 0,
            scratchAstc, GL_TEXTURE_2D, 0, 0, 0, 0, 1, 1, 1);
        copyImage(scratchAstc, GL_TEXTURE_2D, 0, 0, 0, 0,
            upload.texture, GL_TEXTURE_2D, upload.firstMip + i, 0, 0, 0, size, size, 1);
    }

    glBindImageTexture(0, static_cast<GLuint>(prevImgName), prevImgLevel,
        prevImgLayered ? GL_TRUE : GL_FALSE, prevImgLayer,
        prevImgAccess ? static_cast<GLenum>(prevImgAccess) : GL_READ_ONLY,
        prevImgFormat ? static_cast<GLenum>(prevImgFormat) : GL_RGBA8);
    if (prevSsbo0 != 0 && prevSsboSize0 > 0)
        glBindBufferRange(GL_SHADER_STORAGE_BUFFER, 0, static_cast<GLuint>(prevSsbo0),
            static_cast<GLintptr>(prevSsboStart0), static_cast<GLsizeiptr>(prevSsboSize0));
    else
        glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, static_cast<GLuint>(prevSsbo0));
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, static_cast<GLuint>(prevSsboGeneric));
    glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(prevTex2D));
    glUseProgram(static_cast<GLuint>(prevProgram));

    if (checkErrors)
    {
        if (glGetError() == GL_NO_ERROR)
        {
            gpuScratchState = 1;
            return true;
        }
        DeleteGpuScratchObjects();
        gpuScratchState = -1;
        ClearGlErrors();
        return false;
    }
    return true;
}

void UploadLevels(const Upload& upload, GLuint texture, GLint firstMip)
{
    glBindTexture(GL_TEXTURE_2D, texture);
    for (int i = 0; i < upload.count; ++i)
    {
        const GLsizei size = upload.firstSize >> i;
        glCompressedTexSubImage2D(GL_TEXTURE_2D, firstMip + i, 0, 0, size, size,
            upload.format, 16, reinterpret_cast<const void*>(static_cast<std::uintptr_t>(i * 16)));
    }
}

bool CopyThroughStaging(const Upload& upload)
{
    EnsureCopyImageProc(upload.context);
    if (!copyImage)
        return false;

    if (stagingTexture && stagingFormat != upload.format)
    {
        glDeleteTextures(1, &stagingTexture);
        stagingTexture = 0;
    }
    if (!stagingTexture)
    {
        glGenTextures(1, &stagingTexture);
        if (!stagingTexture)
        {
            copyImage = nullptr;
            return false;
        }
        glBindTexture(GL_TEXTURE_2D, stagingTexture);
        glTexStorage2D(GL_TEXTURE_2D, 2, upload.format, 2, 2);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST_MIPMAP_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        stagingFormat = upload.format;
    }

    const GLint firstMip = upload.firstSize == 2 ? 0 : 1;
    UploadLevels(upload, stagingTexture, firstMip);
    for (int i = 0; i < upload.count; ++i)
    {
        const GLsizei size = upload.firstSize >> i;
        copyImage(stagingTexture, GL_TEXTURE_2D, firstMip + i, 0, 0, 0,
            upload.texture, GL_TEXTURE_2D, upload.firstMip + i, 0, 0, 0, size, size, 1);
    }
    if (glGetError() == GL_NO_ERROR)
        return true;

    glDeleteTextures(1, &stagingTexture);
    stagingTexture = 0;
    copyImage = nullptr;
    // The direct upload owns its result. Clear errors left by the staged attempt.
    for (int i = 0; i < 8; ++i)
    {
        const GLenum error = glGetError();
        if (error == GL_NO_ERROR || error == GL_CONTEXT_LOST)
            break;
    }
    return false;
}

void UNITY_INTERFACE_API Copy(int, void* data)
{
    std::lock_guard<std::mutex> lock(mutex);
    const auto found = uploads.find(static_cast<std::uint32_t>(reinterpret_cast<std::uintptr_t>(data)));
    if (found == uploads.end())
        return;
    auto& upload = found->second;
    if (upload.fence || upload.status != 0)
        return;
    upload.context = eglGetCurrentContext();
    if (upload.context == EGL_NO_CONTEXT)
    {
        upload.status = -1;
        return;
    }
    if (CopyThroughGpuScratch(upload))
    {
        upload.copyError = 0;
    }
    else
    {
        GLint previousTexture = 0;
        GLint previousBuffer = 0;
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &previousTexture);
        glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &previousBuffer);
        glMemoryBarrier(GL_PIXEL_BUFFER_BARRIER_BIT);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, upload.buffer);
        if (!CopyThroughStaging(upload))
            UploadLevels(upload, upload.texture, upload.firstMip);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, static_cast<GLuint>(previousBuffer));
        glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(previousTexture));
        const GLenum error = glGetError();
        upload.copyError = error == GL_NO_ERROR ? 0 : -static_cast<int>(error);
    }
    upload.fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (!upload.fence)
    {
        // This recovery path keeps the source buffer alive if the driver cannot allocate a fence.
        glFinish();
        upload.status = -2;
    }
}

void PollFenceTickets(EGLContext context)
{
    for (auto it = fenceTickets.begin(); it != fenceTickets.end();)
    {
        auto& ticket = it->second;
        if (!ticket.fence || ticket.context != context)
        {
            ++it;
            continue;
        }

        const GLenum result = glClientWaitSync(ticket.fence, ticket.flushed ? 0 : GL_SYNC_FLUSH_COMMANDS_BIT, 0);
        ticket.flushed = true;
        if (result == GL_TIMEOUT_EXPIRED)
        {
            ++it;
            continue;
        }

        const bool signaled = result == GL_ALREADY_SIGNALED || result == GL_CONDITION_SATISFIED;
        glDeleteSync(ticket.fence);
        ticket.fence = nullptr;
        ticket.status = signaled ? 1 : -1;
        if (ticket.released)
            it = fenceTickets.erase(it);
        else
            ++it;
    }
}

void UNITY_INTERFACE_API InsertFence(int, void* data)
{
    std::lock_guard<std::mutex> lock(mutex);
    const auto id = static_cast<std::uint32_t>(reinterpret_cast<std::uintptr_t>(data));
    const auto found = fenceTickets.find(id);
    if (!gles || found == fenceTickets.end())
        return;

    auto& ticket = found->second;
    if (ticket.fence || ticket.status != 0)
        return;

    ticket.context = eglGetCurrentContext();
    if (ticket.context != EGL_NO_CONTEXT)
    {
        // Advance older submissions even when multiple command buffers execute in one frame.
        PollFenceTickets(ticket.context);
        ticket.fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    }
    if (!ticket.fence)
        ticket.status = -1;
}

void UNITY_INTERFACE_API Poll(int)
{
    std::lock_guard<std::mutex> lock(mutex);
    const EGLContext context = eglGetCurrentContext();
    if (context == EGL_NO_CONTEXT)
        return;
    for (auto& entry : uploads)
    {
        auto& upload = entry.second;
        if (!upload.fence || upload.context != context)
            continue;
        const GLenum status = glClientWaitSync(upload.fence, upload.flushed ? 0 : GL_SYNC_FLUSH_COMMANDS_BIT, 0);
        upload.flushed = true;
        if (status == GL_TIMEOUT_EXPIRED)
            continue;
        glDeleteSync(upload.fence);
        upload.fence = nullptr;
        upload.status = status == GL_ALREADY_SIGNALED || status == GL_CONDITION_SATISFIED
            ? (upload.copyError == 0 ? 1 : upload.copyError) : -3;
    }
    PollFenceTickets(context);
}
}

extern "C" UNITY_INTERFACE_EXPORT void UNITY_INTERFACE_API UnityPluginLoad(IUnityInterfaces* api)
{
    graphics = api->Get<IUnityGraphics>();
    graphics->RegisterDeviceEventCallback(DeviceEvent);
    DeviceEvent(kUnityGfxDeviceEventInitialize);
}

extern "C" UNITY_INTERFACE_EXPORT void UNITY_INTERFACE_API UnityPluginUnload()
{
    graphics->UnregisterDeviceEventCallback(DeviceEvent);
    DeviceEvent(kUnityGfxDeviceEventShutdown);
}

extern "C" UNITY_INTERFACE_EXPORT bool UNITY_INTERFACE_API AstcGlesMipTailCallbacks(
    UnityRenderingEventAndData* copy, UnityRenderingEvent* poll)
{
    std::lock_guard<std::mutex> lock(mutex);
    if (!gles)
        return false;
    *copy = Copy;
    *poll = Poll;
    return true;
}

extern "C" UNITY_INTERFACE_EXPORT std::uint32_t UNITY_INTERFACE_API AstcGlesMipTailCreate(
    GLuint texture, GLuint buffer, GLenum format, GLint firstMip, GLsizei firstSize, GLsizei count)
{
    std::lock_guard<std::mutex> lock(mutex);
    if (!gles || !texture || !buffer || (format != 0x93B0 && format != 0x93D0) ||
        firstMip < 0 || (firstSize != 1 && firstSize != 2) ||
        count < 1 || count > firstSize)
        return 0;
    do { ++nextId; } while (!nextId || uploads.count(nextId));
    uploads.emplace(nextId, Upload{texture, buffer, format, firstMip, firstSize, count});
    return nextId;
}

extern "C" UNITY_INTERFACE_EXPORT int UNITY_INTERFACE_API AstcGlesMipTailStatus(std::uint32_t id)
{
    std::lock_guard<std::mutex> lock(mutex);
    const auto found = uploads.find(id);
    return found == uploads.end() ? -4 : found->second.status;
}

extern "C" UNITY_INTERFACE_EXPORT int UNITY_INTERFACE_API AstcGlesMipTailSubmissionStatus(std::uint32_t id)
{
    std::lock_guard<std::mutex> lock(mutex);
    const auto found = uploads.find(id);
    if (found == uploads.end())
        return -4;
    const auto& upload = found->second;
    if (upload.status < 0 || upload.status == 1)
        return upload.status;
    if (!upload.fence)
        return 0;
    return upload.copyError == 0 ? 1 : upload.copyError;
}

extern "C" UNITY_INTERFACE_EXPORT void UNITY_INTERFACE_API AstcGlesMipTailRelease(std::uint32_t id)
{
    std::lock_guard<std::mutex> lock(mutex);
    const auto found = uploads.find(id);
    if (found != uploads.end() && !found->second.fence)
        uploads.erase(found);
}

extern "C" UNITY_INTERFACE_EXPORT bool UNITY_INTERFACE_API AstcGlesFenceCallbacks(
    UnityRenderingEventAndData* insert, UnityRenderingEvent* poll)
{
    std::lock_guard<std::mutex> lock(mutex);
    if (!gles)
        return false;
    *insert = InsertFence;
    *poll = Poll;
    return true;
}

extern "C" UNITY_INTERFACE_EXPORT std::uint32_t UNITY_INTERFACE_API AstcGlesFenceCreate()
{
    std::lock_guard<std::mutex> lock(mutex);
    if (!gles)
        return 0;
    do { ++nextId; } while (!nextId || fenceTickets.count(nextId));
    fenceTickets.emplace(nextId, FenceTicket{});
    return nextId;
}

extern "C" UNITY_INTERFACE_EXPORT int UNITY_INTERFACE_API AstcGlesFenceStatus(std::uint32_t id)
{
    std::lock_guard<std::mutex> lock(mutex);
    const auto found = fenceTickets.find(id);
    return found == fenceTickets.end() ? -1 : found->second.status;
}

extern "C" UNITY_INTERFACE_EXPORT void UNITY_INTERFACE_API AstcGlesFenceRelease(std::uint32_t id)
{
    std::lock_guard<std::mutex> lock(mutex);
    const auto found = fenceTickets.find(id);
    if (found == fenceTickets.end())
        return;
    if (found->second.fence)
        found->second.released = true;
    else
        fenceTickets.erase(found);
}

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
        uploads.clear(); // EGL destroys all sync objects with the device context.
        fenceTickets.clear();
    }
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
    if (stagingContext == EGL_NO_CONTEXT)
    {
        stagingContext = upload.context;
        GLint major = 0;
        GLint minor = 0;
        glGetIntegerv(GL_MAJOR_VERSION, &major);
        glGetIntegerv(GL_MINOR_VERSION, &minor);
        if (major > 3 || (major == 3 && minor >= 2))
            copyImage = reinterpret_cast<PFNGLCOPYIMAGESUBDATAPROC>(eglGetProcAddress("glCopyImageSubData"));
    }
    if (stagingContext != upload.context || !copyImage)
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

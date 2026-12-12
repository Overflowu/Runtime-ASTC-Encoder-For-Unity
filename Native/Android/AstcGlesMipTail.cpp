#include <algorithm>
#include <cstdint>
#include <mutex>
#include <unordered_map>
#include <vector>
#include <EGL/egl.h>
#include <GLES3/gl32.h>
#include "IUnityGraphics.h"

namespace
{
struct Upload
{
    GLuint texture = 0;
    GLuint buffer = 0;
    GLenum format = 0;
    GLint firstMip = 0;
    GLsizei firstSize = 0;
    GLsizei count = 0;
    GLsizei blockWidth = 4;
    GLsizei blockHeight = 4;
    GLsizei texWidth = 0;
    GLsizei texHeight = 0;
    GLint mipCount = 0;
    bool generalMode = false;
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

struct ScratchAstcPair
{
    GLuint astcV = 0;
    GLsizei astcVRows = 0;
    GLuint astcH = 0;
    GLsizei astcHCols = 0;
};

struct MipEdgePlan
{
    GLint mip = 0;
    GLsizei fullCols = 0;
    GLsizei fullRows = 0;
    GLsizei remW = 0;
    GLsizei remH = 0;
    GLsizei rightCount = 0;
    GLsizei bottomCount = 0;
    GLsizei cornerCount = 0;
    GLuint srcOffset = 0;
    GLuint vOffset = 0;
    GLuint hOffset = 0;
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
GLint uOffsetLoc = -1;
GLint uRightLoc = -1;
GLint uBottomLoc = -1;
GLint uCornerLoc = -1;
GLint uDstVOffsetLoc = -1;
GLint uDstHOffsetLoc = -1;
GLuint scratchRgbaV = 0;
GLsizei scratchRgbaVHeight = 0;
GLuint scratchRgbaH = 0;
GLsizei scratchRgbaHWidth = 0;
std::unordered_map<GLenum, ScratchAstcPair> scratchAstcByFormat;

void ResetGpuScratchState()
{
    gpuScratchContext = EGL_NO_CONTEXT;
    gpuScratchState = 0;
    scratchProgram = 0;
    uOffsetLoc = uRightLoc = uBottomLoc = uCornerLoc = uDstVOffsetLoc = uDstHOffsetLoc = -1;
    scratchRgbaV = 0;
    scratchRgbaVHeight = 0;
    scratchRgbaH = 0;
    scratchRgbaHWidth = 0;
    scratchAstcByFormat.clear();
}

void DeleteGpuScratchObjects()
{
    if (scratchProgram)
    {
        glDeleteProgram(scratchProgram);
        scratchProgram = 0;
    }
    uOffsetLoc = uRightLoc = uBottomLoc = uCornerLoc = uDstVOffsetLoc = uDstHOffsetLoc = -1;
    if (scratchRgbaV)
    {
        glDeleteTextures(1, &scratchRgbaV);
        scratchRgbaV = 0;
    }
    scratchRgbaVHeight = 0;
    if (scratchRgbaH)
    {
        glDeleteTextures(1, &scratchRgbaH);
        scratchRgbaH = 0;
    }
    scratchRgbaHWidth = 0;
    for (auto& kv : scratchAstcByFormat)
    {
        if (kv.second.astcV)
            glDeleteTextures(1, &kv.second.astcV);
        if (kv.second.astcH)
            glDeleteTextures(1, &kv.second.astcH);
    }
    scratchAstcByFormat.clear();
}

void ClearGlErrors()
{
    for (int i = 0; i < 16; ++i)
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
layout(local_size_x = 64) in;
layout(std430, binding = 0) readonly buffer EdgeSrc { uvec4 blocks[]; };
layout(binding = 0, rgba32ui) writeonly uniform highp uimage2D dstV;
layout(binding = 1, rgba32ui) writeonly uniform highp uimage2D dstH;
uniform uint uOffset;
uniform uint uRight;
uniform uint uBottom;
uniform uint uCorner;
uniform uint uDstVOffset;
uniform uint uDstHOffset;
void main()
{
    uint i = gl_GlobalInvocationID.x;
    uint total = uRight + uBottom + uCorner;
    if (i >= total)
        return;
    uvec4 v = blocks[uOffset + i];
    if (i < uRight)
        imageStore(dstV, ivec2(0, int(uDstVOffset + i)), v);
    else if (i < uRight + uBottom)
        imageStore(dstH, ivec2(int(uDstHOffset + (i - uRight)), 0), v);
    else
        imageStore(dstV, ivec2(0, int(uDstVOffset + uRight)), v);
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
    uOffsetLoc = glGetUniformLocation(program, "uOffset");
    uRightLoc = glGetUniformLocation(program, "uRight");
    uBottomLoc = glGetUniformLocation(program, "uBottom");
    uCornerLoc = glGetUniformLocation(program, "uCorner");
    uDstVOffsetLoc = glGetUniformLocation(program, "uDstVOffset");
    uDstHOffsetLoc = glGetUniformLocation(program, "uDstHOffset");
    return true;
}

bool EnsureRgba32uiTexture(GLuint& tex, GLsizei& currentDim, GLsizei neededDim, bool vertical)
{
    if (tex && currentDim >= neededDim)
        return true;
    if (tex)
    {
        glDeleteTextures(1, &tex);
        tex = 0;
        currentDim = 0;
    }
    glGenTextures(1, &tex);
    if (!tex)
        return false;
    glBindTexture(GL_TEXTURE_2D, tex);
    const GLsizei w = vertical ? 1 : neededDim;
    const GLsizei h = vertical ? neededDim : 1;
    glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA32UI, w, h);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    currentDim = neededDim;
    return true;
}

bool EnsureAstcScratchTexture(GLuint& tex, GLsizei& currentCount, GLsizei neededCount,
    GLenum format, GLsizei wBlocks, GLsizei hBlocks, bool& allocated)
{
    if (tex && currentCount >= neededCount)
        return true;
    if (tex)
    {
        glDeleteTextures(1, &tex);
        tex = 0;
        currentCount = 0;
    }
    glGenTextures(1, &tex);
    if (!tex)
        return false;
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexStorage2D(GL_TEXTURE_2D, 1, format, wBlocks, hBlocks);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    currentCount = neededCount;
    allocated = true;
    return true;
}

void BuildMipEdgePlans(const Upload& upload, std::vector<MipEdgePlan>& plans,
    GLsizei& totalV, GLsizei& totalH, GLsizei& maxRight, GLsizei& maxBottom)
{
    plans.clear();
    totalV = 0;
    totalH = 0;
    maxRight = 1;
    maxBottom = 0;

    if (!upload.generalMode)
    {
        plans.reserve(static_cast<size_t>(upload.count));
        for (int i = 0; i < upload.count; ++i)
        {
            const GLsizei size = upload.firstSize >> i;
            MipEdgePlan p{};
            p.mip = upload.firstMip + i;
            p.remW = size;
            p.remH = size;
            p.cornerCount = 1;
            p.srcOffset = static_cast<GLuint>(i);
            p.vOffset = static_cast<GLuint>(totalV);
            plans.push_back(p);
            totalV += 1;
        }
        return;
    }

    GLuint srcCursor = 0;
    for (GLint mip = 0; mip < upload.mipCount; ++mip)
    {
        const GLsizei w = std::max(1, upload.texWidth >> mip);
        const GLsizei h = std::max(1, upload.texHeight >> mip);
        const GLsizei fullCols = w / upload.blockWidth;
        const GLsizei fullRows = h / upload.blockHeight;
        const GLsizei remW = w - fullCols * upload.blockWidth;
        const GLsizei remH = h - fullRows * upload.blockHeight;
        if (remW == 0 && remH == 0)
            continue;

        MipEdgePlan p{};
        p.mip = mip;
        p.fullCols = fullCols;
        p.fullRows = fullRows;
        p.remW = remW;
        p.remH = remH;
        p.rightCount = (remW > 0 && fullRows > 0) ? fullRows : 0;
        p.bottomCount = (remH > 0 && fullCols > 0) ? fullCols : 0;
        p.cornerCount = (remW > 0 && remH > 0) ? 1 : 0;
        p.srcOffset = srcCursor;
        p.vOffset = static_cast<GLuint>(totalV);
        p.hOffset = static_cast<GLuint>(totalH);
        plans.push_back(p);

        const GLsizei totalForMip = p.rightCount + p.bottomCount + p.cornerCount;
        srcCursor += static_cast<GLuint>(totalForMip);
        totalV += p.rightCount + p.cornerCount;
        totalH += p.bottomCount;
        if (p.rightCount > maxRight)
            maxRight = p.rightCount;
        if (p.bottomCount > maxBottom)
            maxBottom = p.bottomCount;
    }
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

    std::vector<MipEdgePlan> plans;
    GLsizei totalV = 0, totalH = 0, maxRight = 1, maxBottom = 0;
    BuildMipEdgePlans(upload, plans, totalV, totalH, maxRight, maxBottom);
    if (plans.empty())
        return true;

    const GLsizei bx = upload.generalMode ? upload.blockWidth : 4;
    const GLsizei by = upload.generalMode ? upload.blockHeight : 4;
    GLint maxTexSize = 2048;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &maxTexSize);
    if (totalV > maxTexSize || totalH > maxTexSize ||
        maxRight * by > maxTexSize || maxBottom * bx > maxTexSize)
        return false;

    GLint prevProgram = 0;
    GLint prevTex2D = 0;
    GLint prevSsboGeneric = 0;
    GLint prevSsbo0 = 0;
    GLint64 prevSsboStart0 = 0;
    GLint64 prevSsboSize0 = 0;
    GLint prevImgName[2]{};
    GLint prevImgLevel[2]{};
    GLint prevImgLayered[2]{};
    GLint prevImgLayer[2]{};
    GLint prevImgAccess[2]{};
    GLint prevImgFormat[2]{};
    glGetIntegerv(GL_CURRENT_PROGRAM, &prevProgram);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &prevTex2D);
    glGetIntegerv(GL_SHADER_STORAGE_BUFFER_BINDING, &prevSsboGeneric);
    glGetIntegeri_v(GL_SHADER_STORAGE_BUFFER_BINDING, 0, &prevSsbo0);
    glGetInteger64i_v(GL_SHADER_STORAGE_BUFFER_START, 0, &prevSsboStart0);
    glGetInteger64i_v(GL_SHADER_STORAGE_BUFFER_SIZE, 0, &prevSsboSize0);
    for (int u = 0; u < 2; ++u)
    {
        glGetIntegeri_v(GL_IMAGE_BINDING_NAME, u, &prevImgName[u]);
        glGetIntegeri_v(GL_IMAGE_BINDING_LEVEL, u, &prevImgLevel[u]);
        glGetIntegeri_v(GL_IMAGE_BINDING_LAYERED, u, &prevImgLayered[u]);
        glGetIntegeri_v(GL_IMAGE_BINDING_LAYER, u, &prevImgLayer[u]);
        glGetIntegeri_v(GL_IMAGE_BINDING_ACCESS, u, &prevImgAccess[u]);
        glGetIntegeri_v(GL_IMAGE_BINDING_FORMAT, u, &prevImgFormat[u]);
    }

    auto restoreState = [&]() {
        for (int u = 0; u < 2; ++u)
        {
            glBindImageTexture(static_cast<GLuint>(u), static_cast<GLuint>(prevImgName[u]), prevImgLevel[u],
                prevImgLayered[u] ? GL_TRUE : GL_FALSE, prevImgLayer[u],
                prevImgAccess[u] ? static_cast<GLenum>(prevImgAccess[u]) : GL_READ_ONLY,
                prevImgFormat[u] ? static_cast<GLenum>(prevImgFormat[u]) : GL_RGBA8);
        }
        if (prevSsbo0 != 0 && prevSsboSize0 > 0)
            glBindBufferRange(GL_SHADER_STORAGE_BUFFER, 0, static_cast<GLuint>(prevSsbo0),
                static_cast<GLintptr>(prevSsboStart0), static_cast<GLsizeiptr>(prevSsboSize0));
        else
            glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, static_cast<GLuint>(prevSsbo0));
        glBindBuffer(GL_SHADER_STORAGE_BUFFER, static_cast<GLuint>(prevSsboGeneric));
        glBindTexture(GL_TEXTURE_2D, static_cast<GLuint>(prevTex2D));
        glUseProgram(static_cast<GLuint>(prevProgram));
    };

    bool checkErrors = (gpuScratchState == 0);
    if (!scratchProgram && !CompileScratchProgram())
    {
        restoreState();
        gpuScratchState = -1;
        ClearGlErrors();
        return false;
    }
    if (!EnsureRgba32uiTexture(scratchRgbaV, scratchRgbaVHeight, std::max<GLsizei>(2, totalV), true) ||
        !EnsureRgba32uiTexture(scratchRgbaH, scratchRgbaHWidth, std::max<GLsizei>(1, totalH), false))
    {
        restoreState();
        DeleteGpuScratchObjects();
        gpuScratchState = -1;
        ClearGlErrors();
        return false;
    }

    ScratchAstcPair& pair = scratchAstcByFormat[upload.format];
    if (!EnsureAstcScratchTexture(pair.astcV, pair.astcVRows, maxRight, upload.format,
            bx, maxRight * by, checkErrors) ||
        (maxBottom > 0 && !EnsureAstcScratchTexture(pair.astcH, pair.astcHCols, maxBottom, upload.format,
            maxBottom * bx, by, checkErrors)))
    {
        restoreState();
        DeleteGpuScratchObjects();
        gpuScratchState = -1;
        ClearGlErrors();
        return false;
    }

    glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
    glUseProgram(scratchProgram);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, upload.buffer);
    glBindImageTexture(0, scratchRgbaV, 0, GL_FALSE, 0, GL_WRITE_ONLY, GL_RGBA32UI);
    glBindImageTexture(1, scratchRgbaH, 0, GL_FALSE, 0, GL_WRITE_ONLY, GL_RGBA32UI);
    for (const auto& p : plans)
    {
        const GLuint totalForMip = static_cast<GLuint>(p.rightCount + p.bottomCount + p.cornerCount);
        glUniform1ui(uOffsetLoc, p.srcOffset);
        glUniform1ui(uRightLoc, static_cast<GLuint>(p.rightCount));
        glUniform1ui(uBottomLoc, static_cast<GLuint>(p.bottomCount));
        glUniform1ui(uCornerLoc, static_cast<GLuint>(p.cornerCount));
        glUniform1ui(uDstVOffsetLoc, p.vOffset);
        glUniform1ui(uDstHOffsetLoc, p.hOffset);
        glDispatchCompute((totalForMip + 63u) >> 6u, 1, 1);
    }

    glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT | GL_TEXTURE_UPDATE_BARRIER_BIT);
    for (const auto& p : plans)
    {
        const GLsizei fullW = p.fullCols * bx;
        const GLsizei fullH = p.fullRows * by;
        if (p.rightCount > 0)
        {
            copyImage(scratchRgbaV, GL_TEXTURE_2D, 0, 0, static_cast<GLint>(p.vOffset), 0,
                pair.astcV, GL_TEXTURE_2D, 0, 0, 0, 0, 1, p.rightCount, 1);
            copyImage(pair.astcV, GL_TEXTURE_2D, 0, 0, 0, 0,
                upload.texture, GL_TEXTURE_2D, p.mip, fullW, 0, 0, p.remW, fullH, 1);
        }
        if (p.bottomCount > 0)
        {
            copyImage(scratchRgbaH, GL_TEXTURE_2D, 0, static_cast<GLint>(p.hOffset), 0, 0,
                pair.astcH, GL_TEXTURE_2D, 0, 0, 0, 0, p.bottomCount, 1, 1);
            copyImage(pair.astcH, GL_TEXTURE_2D, 0, 0, 0, 0,
                upload.texture, GL_TEXTURE_2D, p.mip, 0, fullH, 0, fullW, p.remH, 1);
        }
        if (p.cornerCount > 0)
        {
            copyImage(scratchRgbaV, GL_TEXTURE_2D, 0, 0, static_cast<GLint>(p.vOffset) + p.rightCount, 0,
                pair.astcV, GL_TEXTURE_2D, 0, 0, 0, 0, 1, 1, 1);
            copyImage(pair.astcV, GL_TEXTURE_2D, 0, 0, 0, 0,
                upload.texture, GL_TEXTURE_2D, p.mip, fullW, fullH, 0, p.remW, p.remH, 1);
        }
    }

    restoreState();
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
    if (!upload.generalMode)
    {
        for (int i = 0; i < upload.count; ++i)
        {
            const GLsizei size = upload.firstSize >> i;
            glCompressedTexSubImage2D(GL_TEXTURE_2D, firstMip + i, 0, 0, size, size,
                upload.format, 16, reinterpret_cast<const void*>(static_cast<std::uintptr_t>(i * 16)));
        }
        return;
    }

    std::vector<MipEdgePlan> plans;
    GLsizei totalV = 0, totalH = 0, maxRight = 0, maxBottom = 0;
    BuildMipEdgePlans(upload, plans, totalV, totalH, maxRight, maxBottom);
    const GLsizei bx = upload.blockWidth;
    const GLsizei by = upload.blockHeight;
    for (const auto& p : plans)
    {
        const GLsizei fullW = p.fullCols * bx;
        const GLsizei fullH = p.fullRows * by;
        std::uintptr_t byteOffset = static_cast<std::uintptr_t>(p.srcOffset) * 16u;
        if (p.rightCount > 0)
        {
            const GLsizei bytes = p.rightCount * 16;
            glCompressedTexSubImage2D(GL_TEXTURE_2D, p.mip, fullW, 0, p.remW, fullH,
                upload.format, bytes, reinterpret_cast<const void*>(byteOffset));
            byteOffset += static_cast<std::uintptr_t>(bytes);
        }
        if (p.bottomCount > 0)
        {
            const GLsizei bytes = p.bottomCount * 16;
            glCompressedTexSubImage2D(GL_TEXTURE_2D, p.mip, 0, fullH, fullW, p.remH,
                upload.format, bytes, reinterpret_cast<const void*>(byteOffset));
            byteOffset += static_cast<std::uintptr_t>(bytes);
        }
        if (p.cornerCount > 0)
        {
            glCompressedTexSubImage2D(GL_TEXTURE_2D, p.mip, fullW, fullH, p.remW, p.remH,
                upload.format, 16, reinterpret_cast<const void*>(byteOffset));
        }
    }
}

bool CopyThroughStaging(const Upload& upload)
{
    if (upload.generalMode)
        return false;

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
    ClearGlErrors();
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

bool IsValidAstcFormat(GLenum format)
{
    return (format >= 0x93B0u && format <= 0x93BDu) || (format >= 0x93D0u && format <= 0x93DDu);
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
    Upload upload{};
    upload.texture = texture;
    upload.buffer = buffer;
    upload.format = format;
    upload.firstMip = firstMip;
    upload.firstSize = firstSize;
    upload.count = count;
    uploads.emplace(nextId, upload);
    return nextId;
}

extern "C" UNITY_INTERFACE_EXPORT std::uint32_t UNITY_INTERFACE_API AstcGlesMipTailCreateGeneral(
    GLuint texture, GLuint buffer, GLenum format,
    std::int32_t blockWidth, std::int32_t blockHeight,
    std::int32_t texWidth, std::int32_t texHeight, std::int32_t mipCount)
{
    std::lock_guard<std::mutex> lock(mutex);
    if (!gles || !texture || !buffer || !IsValidAstcFormat(format) ||
        blockWidth <= 0 || blockHeight <= 0 || texWidth <= 0 || texHeight <= 0 || mipCount <= 0)
        return 0;
    do { ++nextId; } while (!nextId || uploads.count(nextId));
    Upload upload{};
    upload.texture = texture;
    upload.buffer = buffer;
    upload.format = format;
    upload.blockWidth = blockWidth;
    upload.blockHeight = blockHeight;
    upload.texWidth = texWidth;
    upload.texHeight = texHeight;
    upload.mipCount = mipCount;
    upload.generalMode = true;
    uploads.emplace(nextId, upload);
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

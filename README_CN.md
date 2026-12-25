# Runtime ASTC Encoder for Unity

[English](README.md) | **简体中文**

[![GitHub Release](https://img.shields.io/github/v/release/Overflowu/Runtime-ASTC-Encoder-For-Unity?label=Release)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/releases)
[![Verify Shaders & Metadata](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml)
[![Unity Multi-Platform E2E](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml)
[![Build Native Plugins](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml)
![Unity 2022.3+ / Unity 6](https://img.shields.io/badge/Unity-2022.3%2B%20%7C%20Unity%206-black?logo=unity)
![UPM v2.4.0](https://img.shields.io/badge/UPM-v2.4.0-blue)
![astc-encoder v5.7.1](https://img.shields.io/badge/astc--encoder-v5.7.1-informational)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](Assets/ASTC%20Encoder/LICENSE.md)

面向 Unity 的**生产级运行时 ASTC 纹理压缩包**（`com.aperture.astcenc`）。在统一的 `Encoder` API 下整合**实时 GPU 编码器**（移动端/桌面端/Unity 6 WebGPU Compute Shader + **WebGL 2.0 零回读 Fragment + FBO + PBO 管线**）与**原生 / WebAssembly SIMD128 CPU 编码器**（ARM [astc-encoder](https://github.com/ARM-software/astc-encoder) `v5.7.1`）。

| 核心指标 | 真机实测结果 / 覆盖能力 |
| :--- | :--- |
| **运行时显存节省** | 较 RGBA8 节省 **75.0%–97.2%** · 较 RGBA16F 节省 **87.5%–98.6%**（`4×4`–`12×12`） |
| **`1024×1024` 实时 GPU 编码** | Vulkan **`0.49–1.19 ms`**（`883–2,130 MP/s`） · GLES3 **`0.72–1.48 ms`**（`709–1,458 MP/s`）（`Fast`） |
| **全程零 CPU 回读交付** | 原生 `CopyTexture`、Android/OpenHarmony GLES3 纯 GPU ASTC Scratch（`0.08–0.20 ms`）与 WebGL 2.0 双绑 PBO |
| **全平台覆盖** | **iOS · Android · OpenHarmony · macOS · Windows x64 · Linux x64 · WebGL 2.0 · Unity 6 WebGPU** |

[架构与路由](#架构与后端路由) · [安装](#安装) · [快速上手](#快速上手) · [块尺寸选型](#块尺寸与质量档位选型) · [支持平台](#平台支持矩阵) · [真机基准](#真机性能基准测试) · [裁剪与包体](#包体优化与-shader-裁剪) · [进阶文档](#进阶文档)

---

## 核心特性

- **全 6 种正方形 ASTC 块尺寸（`4×4`–`12×12`），全面覆盖 LDR 与 HDR**：支持 sRGB、Linear、切线空间法线（`GGGR`）、Alpha 加权透明贴图、ORM/PBR 与 HDR（`CEM 7/11/14/15`），兼容 `Texture2D`、`RenderTexture`、`Cubemap`、`Texture2DArray` 及原始像素缓冲。
- **跨移动端、桌面端与 WebGL 2.0 的 GPU 零回读管线**：
  - **移动端与桌面端（含 Android & OpenHarmony Vulkan / GLES3）**：单条 `CommandBuffer` 完成 GPU Mipmap 生成 + ASTC 编码 + 硬件纹理直拷，全面支持非整除分辨率、Android / OpenHarmony Vulkan & OpenGLES3 完整 11 级 Mip 链（GLES3 两步 `glCopyImageSubData` ASTC Scratch 拷贝）及自动 Maleoon Vulkan SPIR-V 兼容钩子（`AstcOpenHarmonyShaderCompat`）。
  - **WebGL 2.0（100% MIT，无需 Compute Shader）**：通过自动转译的 `#version 300 es` 全屏三角形片元着色器 → `GL_RGBA32UI` FBO → 双绑 `PIXEL_PACK_BUFFER` / `PIXEL_UNPACK_BUFFER` → `compressedTexSubImage2D/3D` 零回读直出，并支持 `fenceSync` 非阻塞字节导出。
  - **Unity 6 WebGPU 与 Emscripten WASM SIMD128**：WGSL 兼容加固的异步 Compute + `AsyncGPUReadback` 管线，配合免 ABI 冲突的源码级 Emscripten C++ CPU 插件（`-msimd128` 128-bit 向量化 + 标量回退），以及无硬件 ASTC 桌面浏览器的 `FallbackToSoftwareDecompress` 自动软解预览开关。
- **开箱即用的生产配套**：帧预算优先级调度队列（`AstcCompressionQueue`）与流式分块编码（`GpuStripHeight`）、标准 KTX v1 容器（`AstcKtxContainer`）、磁盘 / IndexedDB 原子缓存（`AstcDiskCache`）、零分配原始像素直压（`CompressRawPixelsInto`）、统一构建期裁剪（`ASTC_STRIP_*`）及 Editor 质检窗口。

---

## 架构与后端路由

默认模式 `EncodeBackend.Auto` 会按当前设备、贴图格式与调用方式自动选择最优路径：

```mermaid
flowchart LR
    Src["Texture2D / RenderTexture / Cubemap / Texture2DArray / Raw Pixels"] --> Entry["Encoder / AstcCompressionQueue"]

    Entry -->|"原生 & Unity 6 WebGPU Compute"| Gpu["AstcGpuBackend (HLSL / WGSL)"]
    Gpu -->|"原生硬件 ASTC"| Direct["CommandBuffer.CopyTexture / GLES3 Scratch (零回读)"]
    Gpu -->|"WebGPU / 字节导出"| Raw["AstcRaw (非托管内存)"]

    Entry -->|"WebGL 2.0 GPU"| WebGL["AstcWebGLGpuBackend (#version 300 es Fragment + RGBA32UI FBO)"]
    WebGL -->|"双绑 PBO"| WebGLTex["compressedTexSubImage2D/3D (零回读)"]
    WebGL -->|"PBO + fenceSync"| Raw

    Entry -->|"原生 & WASM SIMD128 CPU"| Cpu["AstcCpuBackend + AstcContextPool (astc-encoder v5.7.1)"]
    Cpu --> Raw

    Raw --> Tex["ASTC Texture2D / KTX v1 / .astc / AstcDiskCache (磁盘 & IndexedDB)"]
    Raw -->|"FallbackToSoftwareDecompress"| Sw["CPU/WASM 软解 -> RGBA8 / RGBA16F"]
```

### GPU 与 CPU 后端对比

| 维度 | GPU 后端（`EncodeBackend.Gpu`） | CPU 后端（`EncodeBackend.Cpu`） |
| :--- | :--- | :--- |
| **最适用场景** | 实时 `RenderTexture`、虚拟纹理、动态图集更新、非可读贴图 | 离线级高画质压缩、后台 UGC 压缩、CPU/WASM 软件解码 |
| **输入要求** | 任意 2D `Texture2D`（无需 `isReadable`）或非 MSAA `RenderTexture` | 可读 `Texture2D`（`isReadable == true`）或 `NativeArray<byte>` / `byte[]` |
| **块尺寸与格式** | 全部 6 种（`4×4`–`12×12`），LDR / sRGB / Normal（`GGGR`）/ HDR（`CEM 7/11/14/15`）；全 6 种正方形块均配备专用微核管线与融合 Mip Atlas | 全部 6 种（`4×4`–`12×12`），24 种 `GraphicsFormat`（8/16-bit LDR、16/32-bit HDR、法线） |
| **画质档位** | `Fast` → `Medium`（Dual-Plane + 端点重拟合）→ `Thorough`（2-Partition）；0 非法块、严格单调 | 完整 ARM `astc-encoder v5.7.1` 档位（`Fastest` ~ `Exhaustive`） |
| **回读与并发** | 原生、Android/OpenHarmony GLES3 Scratch 与 WebGL 2.0 PBO **全程零回读**；WebGPU 或导出字节流走非阻塞 `AsyncGPUReadback` / `fenceSync` | 原生走后台线程池 / Unity Job System；Web 端单线程 `Task.Yield` 帧间让出 |

---

## 安装

> **环境要求**：Unity **2022.3+**（含 **Unity 6**）。通过 Git URL 安装需提前启用 **Git LFS**（预编译原生库由 LFS 管理）；从 GitHub Releases 下载发行包则无需 Git LFS。

### 方式一：Unity Package Manager（Git URL，推荐）

在 Unity 中打开 **Window → Package Manager → `+` → Add package from git URL...**：

```text
https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git?path=/Assets/ASTC%20Encoder#v2.4.0
```

*（去掉 `#v2.4.0` 可直接跟踪 `master` 分支最新提交。）*

### 方式二：GitHub Releases 离线包（无需 Git LFS）

前往 [GitHub Releases](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/releases) 下载：
- **UPM Tarball**：下载 `com.aperture.astcenc-2.4.0.tgz` → **Package Manager → `+` → Add package from tarball...**
- **Assets 直拷包**：下载 `Runtime-ASTC-Encoder-For-Unity-v2.4.0.zip`，将 `ASTC Encoder/` 解压至工程 `Assets/` 目录。

### 方式三：本地克隆

```bash
git lfs install
git clone --recurse-submodules https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git
```

在 UPM 中选择 **Add package from disk...** 指向 `Assets/ASTC Encoder/package.json`。包内 `Aperture.Astcenc.Runtime.asmdef` 独立启用 `allowUnsafeCode`，不影响宿主工程。

---

## 快速上手

所有公开 API 均位于 `Aperture.Astcenc.Runtime` 命名空间。

### 1. 非阻塞异步压缩（移动端与 Web 推荐）

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> CompressAsync(Texture source)
{
    if (!Encoder.IsSupport(source))
        return null;

    // EncodeBackend.Auto 优先走零回读 GPU，设备不支持时无缝回退至原生 / WASM CPU。
    return await source.CompressToTextureAsync(
        textureType: TextureType.Default,
        blockSize: BlockSize.ASTC_6x6,
        quality: CompressQuality.Fast,
        includeMipmaps: true);
}
```

### 2. GPU 零回读全 Mip 链压缩与 `CommandBuffer` 图集局部更新

```csharp
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Rendering;

public Texture2D CompressRenderTextureWithMips(RenderTexture rt)
{
    // 单条 CommandBuffer 完成 GPU Mipmap 生成 + 全级 ASTC 编码，全程零 CPU 回读
    // （覆盖 Android & OpenHarmony Vulkan、OpenGLES3 纯 GPU ASTC Scratch 及 WebGL 2.0 双绑 PBO）。
    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    options.Quality = CompressQuality.Fast;
    options.GenerateMipmaps = true;
    options.Backend = EncodeBackend.Gpu;

    return rt.CompressToTexture(options);
}

public void UpdateAtlasTile(CommandBuffer cmd, Texture tileSrc, Texture2D astcAtlas, int destX, int destY)
{
    Encoder.Encode(cmd, tileSrc, astcAtlas, TextureType.Default, BlockSize.ASTC_4x4, CompressQuality.Fast,
        sourceMip: 0, destMip: 0, destX: destX, destY: destY);
}
```

### 3. 帧预算流式压缩队列（`AstcCompressionQueue`）

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public sealed class TextureStreamingManager : MonoBehaviour
{
    private readonly AstcCompressionQueue _queue = new AstcCompressionQueue
    {
        MaxGpuTexelsPerFrame = 512 * 512, // 限制每帧 GPU 像素预算
        GpuStripHeight = 32,              // 增量分条流式编码（单帧 P95 仅 0.18-1.30 ms）
    };

    public Task<Texture2D> Enqueue(Texture src, AstcTaskPriority priority = AstcTaskPriority.Normal) =>
        _queue.EnqueueToTexture(src, AstcCompressOptions.Default, priority);

    private void Update() => _queue.ProcessFrame();
    private void OnDestroy() => _queue.Dispose();
}
```

### 4. KTX v1 磁盘 / IndexedDB 持久化缓存与无 ASTC 桌面浏览器预览

```csharp
using System.IO;
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> LoadOrCompressUgcAsync(string assetId, System.Func<Task<Texture>> downloadAsync)
{
    string cachePath = Path.Combine(Application.persistentDataPath, "astc-cache", $"{assetId}.ktx");

    var options = AstcCompressOptions.Default;
    options.BlockSize = BlockSize.ASTC_6x6;
    options.GenerateMipmaps = true;
    options.FallbackToSoftwareDecompress = true; // 在不支持硬件 ASTC 采样的桌面显卡/浏览器上自动软解预览

    // 首次压缩并原子落盘 KTX v1（WebGL 自动触发 IndexedDB 同步），后续启动直接毫秒级加载。
    return await AstcDiskCache.LoadOrCompressAsync(cachePath, downloadAsync, options, destroySourceAfterCompress: true);
}
```

---

## 块尺寸与质量档位选型

| 块尺寸 | 码率 | 显存节省（相对 RGBA8 / RGBA16F） | 推荐适用场景 |
| :--- | ---: | ---: | :--- |
| **`ASTC_4x4`** | 8.00 bpp | `-75.0%` / `-87.5%` | 精细 UI / 字体图集、主角法线贴图、高对比贴花、高精度 HDR 光照贴图 |
| **`ASTC_5x5`** | 5.12 bpp | `-84.0%` / `-92.0%` | 高品质角色反照率、细节丰富的 PBR/ORM 贴图、要求法线误差 `< 0.8°` 的法线图 |
| **`ASTC_6x6`** | 3.56 bpp | `-88.8%` / `-94.4%` | **移动端默认甜点档** — UGC 图片、捏脸头像、场景 Albedo/ORM、通用 `RenderTexture` 截图 |
| **`ASTC_8x8`** | 2.00 bpp | `-93.8%` / `-96.9%` | 环境贴图、植被、地形混合贴图、大型虚拟纹理页、HDR 天空盒 |
| **`ASTC_10x10`** | 1.28 bpp | `-96.0%` / `-98.0%` | 远景道具、背景全景、低频光照贴图 / 反射探针 |
| **`ASTC_12x12`** | 0.89 bpp | `-97.2%` / `-98.6%` | 极致显存受限场景、遮罩图、渐变背景、移动端 WebGL 贴图预算 |

- **GPU 质量档位**：`Fast`（亚毫秒级实时截图）→ `Medium`（各向异性网格 + 动态 CCS Dual-Plane + 端点重拟合）→ `Thorough`（增加 2-Partition 搜索，画质逼近 `astcenc -medium`）。

---

## 平台支持矩阵

| 平台 | CPU 后端（`astc-encoder v5.7.1`） | GPU 后端 | 平台特性说明 |
| :--- | :--- | :--- | :--- |
| **iOS**（12.0+） | ARM64 NEON 静态库（`__Internal`） | Metal Compute | 内置 `libastcenc-neon-static.a`；CI 同步产出真机+模拟器 `astcenc.xcframework` |
| **Android**（API 21+） | `arm64-v8a`（NEON）与 `armeabi-v7a`（NONE） | Vulkan / GLES 3.1+ Compute | `c++_static`、16 KB 页对齐、32/64 位自动分派；`4×4`–`12×12` 全块尺寸零回读直拷（含 GLES3 纯 GPU ASTC Scratch） |
| **OpenHarmony / 鸿蒙 NEXT**（API 12+，团结引擎 1.x） | `arm64-v8a`（NEON）与 `x86_64`（SSE4.1） | Vulkan / GLES 3.2 Compute | 已内置预编译 musl `.so`（`Plugins/OpenHarmony/{arm64-v8a,x86_64}/`，`c++_static`、16 KB 页对齐，按 `ProcessArchitecture` 自动分派）；完整支持 Vulkan/GLES3 GPU 零回读直拷、GLES3 纯 GPU Mip Tail（`libastc-gles-mip-tail.so`）、硬件时间戳（`libastc-gpu-timestamp.so`）及自动 Maleoon Vulkan SPIR-V 兼容钩子（`AstcOpenHarmonyShaderCompat`）；已在**华为 Mate X5（麒麟 9000S / Maleoon 910，HarmonyOS 6.1）**真机实测通过；商用真机安装需通过 DevEco Studio 自动签名或命令行传入自定义证书 |
| **macOS**（11.0+） | Universal（`arm64` NEON + `x86_64` SSE4.1 + `x86_64h` AVX2） | Metal Compute | Editor & Standalone |
| **Windows x64** | **AVX2** + **SSE4.1**（运行时自动分派） | D3D11 / D3D12 Compute | `Plugins/x64/` 内置静态 `/MT` 双 DLL |
| **Linux x64** | SSE4.1（CI 产物 / 本地构建脚本） | Vulkan / OpenGL Compute | 由 GitHub Actions 或 `.github/scripts/build-linux-astcenc.sh` 构建 |
| **WebGL 2.0**（Unity 2022.3+） | 源码级 C++ → Emscripten **WASM SIMD128** / Scalar（`__Internal`） | **Fragment + `GL_RGBA32UI` FBO + 双绑 PBO**（`#version 300 es`） | 全 Mip 直至 `1×1` 零回读 `compressedTexSubImage2D/3D`；`fenceSync` 异步字节流；IndexedDB 缓存；自动 100% 剥离 Compute 变体 |
| **WebGPU**（Unity 6+） | 源码级 C++ → Emscripten **WASM SIMD128** / Scalar（`__Internal`） | **WebGPU Compute**（WGSL + `AsyncGPUReadback`） | 非阻塞异步 Compute → `LoadRawTextureData` / `AstcRaw`；同步 `Auto` 自动无缝回退 WASM CPU |

---

## 真机性能基准测试

> **真机测试原则**：本仓库所有性能与画质基准均以**物理真机实测为准**，不使用虚拟化 CI Runner 作为性能基线。

以下数据在 **小米 14（`Snapdragon 8 Gen 3` / `Adreno 750`，Android 15）** 上通过硬件 GPU Timestamp（Vulkan）与 `GL_EXT_disjoint_timer_query`（OpenGLES3）直接实测，覆盖冻结版 21 张 `1024×1024` 标准语料（18 张 LDR + 3 张 HDR，预热后 21 轮采样，`astcenc v5.7.1` 软解审计）：

- **严格正确性不变量**：**0 非法块**、**0 非有限 HDR 值**、**100% 零回读交付**、严格满足 `Fast ≤ Medium ≤ Thorough` 档位单调与 `4×4 > 5×5 > 6×6 > 8×8 > 10×10 > 12×12` 跨块码率单调，且 **`max |Vulkan - OpenGLES3| < 0.005 dB`**。
- **帧预算分条流式编码（`4×4`，`GpuStripHeight = 32`）**：三档单帧 GPU 耗时稳定在 **`0.18–1.30 ms`（P95）**，与整图编码逐字节一致。
- **GLES3 纯 GPU Mip 尾级传输（`5×5`–`12×12`）**：两步 `glCopyImageSubData` ASTC Scratch 直拷将非整除全 11 级 Mip 传输从 `2.24–2.62 ms`（PBO 上传）降至 **`0.08–0.20 ms`**（提速 **13–28×**）。

### 实时 `Fast` 档位真机速览（`1024×1024`，小米 14 / Adreno 750）

| 块尺寸 | LDR Vulkan `Mip 0` / 全 Mip | LDR GLES3 `Mip 0` / 全 Mip | LDR 画质均值 | HDR Vulkan `Mip 0` / 全 Mip | HDR GLES3 `Mip 0` / 全 Mip | HDR mPSNR |
| :--- | ---: | ---: | :--- | ---: | ---: | ---: |
| **ASTC 4×4** | `0.65` / `1.08 ms`（`1,603 MP/s`） | `0.72` / `1.10 ms`（`1,458 MP/s`） | `54.6 dB` · `0.9966` SSIM · `0.25°` | `0.86` / `1.46 ms`（`1,223 MP/s`） | `1.48` / `2.00 ms` | `52.7 dB` |
| **ASTC 5×5** | `0.89` / `1.16 ms`（`1,172 MP/s`） | `0.94` / `1.49 ms`（`1,111 MP/s`） | `48.3 dB` · `0.9922` SSIM · `0.74°` | `0.69` / `0.96 ms`（`1,513 MP/s`） | `1.34` / `2.03 ms` | `49.3 dB` |
| **ASTC 6×6** | `0.90` / `1.19 ms`（`1,161 MP/s`） | `0.88` / `1.46 ms`（`1,186 MP/s`） | `45.9 dB` · `0.9806` SSIM · `0.91°` | `0.73` / `1.01 ms`（`1,439 MP/s`） | `1.40` / `2.00 ms` | `46.9 dB` |
| **ASTC 8×8** | `1.19` / `1.58 ms`（`883 MP/s`） | `1.38` / `1.71 ms`（`760 MP/s`） | `42.5 dB` · `0.9629` SSIM · `1.70°` | `0.65` / `0.85 ms`（`1,625 MP/s`） | `1.24` / `1.83 ms` | `43.9 dB` |
| **ASTC 10×10** | `1.00` / `1.34 ms`（`1,046 MP/s`） | `1.01` / `1.54 ms`（`1,043 MP/s`） | `36.0 dB` · `0.9430` SSIM · `2.04°` | `0.55` / `0.65 ms`（`1,917 MP/s`） | `1.22` / `1.58 ms` | `42.8 dB` |
| **ASTC 12×12** | `0.93` / `1.26 ms`（`1,122 MP/s`） | `0.84` / `1.37 ms`（`1,241 MP/s`） | `34.2 dB` · `0.9266` SSIM · `2.31°` | `0.49` / `0.61 ms`（`2,130 MP/s`） | `0.96` / `1.46 ms` | `41.3 dB` |

<details>
<summary><strong>展开完整三档真机实测矩阵（Fast / Medium / Thorough — LDR &amp; HDR）</strong></summary>

#### LDR 真机实测（`1024×1024` RGBA8，18 张语料）

| 块尺寸 | 质量档位 | Vulkan `Mip 0` / 全 Mip | Vulkan 吞吐 | GLES3 `Mip 0` / 全 Mip | GLES3 吞吐 | 实测画质（语料均值） | 显存节省 |
| :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** | `Fast` | `0.65` / `1.08 ms` | **`1,603 MP/s`** | `0.72` / `1.10 ms` | **`1,458 MP/s`** | `54.6 dB` PSNR · `0.9966` SSIM · `0.25°` 法线 | -75.0% |
| **ASTC 4×4** | `Medium` | `1.63` / `5.18 ms` | `644 MP/s` | `1.60` / `2.81 ms` | `655 MP/s` | `56.3 dB` PSNR · `0.9971` SSIM · `0.22°` 法线 | -75.0% |
| **ASTC 4×4** | `Thorough` | `4.35` / `16.75 ms` | `241 MP/s` | `3.74` / `15.79 ms` | `280 MP/s` | `56.6 dB` PSNR · `0.9974` SSIM · `0.20°` 法线 | -75.0% |
| **ASTC 5×5** | `Fast` | `0.89` / `1.16 ms` | **`1,172 MP/s`** | `0.94` / `1.49 ms` | **`1,111 MP/s`** | `48.3 dB` PSNR · `0.9922` SSIM · `0.74°` 法线 | -84.0% |
| **ASTC 5×5** | `Medium` | `2.63` / `2.90 ms` | `399 MP/s` | `2.69` / `3.24 ms` | `390 MP/s` | `51.5 dB` PSNR · `0.9937` SSIM · `0.55°` 法线 | -84.0% |
| **ASTC 5×5** | `Thorough` | `7.55` / `7.84 ms` | `139 MP/s` | `8.20` / `8.76 ms` | `128 MP/s` | `52.0 dB` PSNR · `0.9947` SSIM · `0.52°` 法线 | -84.0% |
| **ASTC 6×6** | `Fast` | `0.90` / `1.19 ms` | **`1,161 MP/s`** | `0.88` / `1.46 ms` | **`1,186 MP/s`** | `45.9 dB` PSNR · `0.9806` SSIM · `0.91°` 法线 | -88.8% |
| **ASTC 6×6** | `Medium` | `2.81` / `3.12 ms` | `373 MP/s` | `2.81` / `3.38 ms` | `373 MP/s` | `48.0 dB` PSNR · `0.9868` SSIM · `0.64°` 法线 | -88.8% |
| **ASTC 6×6** | `Thorough` | `5.82` / `6.11 ms` | `180 MP/s` | `5.55` / `6.10 ms` | `189 MP/s` | `48.7 dB` PSNR · `0.9896` SSIM · `0.62°` 法线 | -88.8% |
| **ASTC 8×8** | `Fast` | `1.19` / `1.58 ms` | `883 MP/s` | `1.38` / `1.71 ms` | `760 MP/s` | `42.5 dB` PSNR · `0.9629` SSIM · `1.70°` 法线 | -93.8% |
| **ASTC 8×8** | `Medium` | `4.87` / `5.21 ms` | `215 MP/s` | `4.81` / `5.15 ms` | `218 MP/s` | `44.0 dB` PSNR · `0.9696` SSIM · `1.26°` 法线 | -93.8% |
| **ASTC 8×8** | `Thorough` | `12.48` / `11.70 ms` | `84 MP/s` | `13.62` / `13.98 ms` | `77 MP/s` | `44.7 dB` PSNR · `0.9737` SSIM · `1.19°` 法线 | -93.8% |
| **ASTC 10×10** | `Fast` | `1.00` / `1.34 ms` | **`1,046 MP/s`** | `1.01` / `1.54 ms` | **`1,043 MP/s`** | `36.0 dB` PSNR · `0.9430` SSIM · `2.04°` 法线 | -96.0% |
| **ASTC 10×10** | `Medium` | `3.31` / `3.64 ms` | `316 MP/s` | `3.20` / `3.74 ms` | `328 MP/s` | `37.9 dB` PSNR · `0.9538` SSIM · `1.68°` 法线 | -96.0% |
| **ASTC 10×10** | `Thorough` | `9.30` / `9.64 ms` | `113 MP/s` | `10.85` / `11.52 ms` | `97 MP/s` | `38.5 dB` PSNR · `0.9590` SSIM · `1.65°` 法线 | -96.0% |
| **ASTC 12×12** | `Fast` | `0.93` / `1.26 ms` | **`1,122 MP/s`** | `0.84` / `1.37 ms` | **`1,241 MP/s`** | `34.2 dB` PSNR · `0.9266` SSIM · `2.31°` 法线 | -97.2% |
| **ASTC 12×12** | `Medium` | `3.21` / `3.53 ms` | `326 MP/s` | `3.28` / `3.79 ms` | `319 MP/s` | `36.1 dB` PSNR · `0.9378` SSIM · `2.07°` 法线 | -97.2% |
| **ASTC 12×12** | `Thorough` | `9.56` / `9.92 ms` | `110 MP/s` | `10.65` / `11.14 ms` | `98 MP/s` | `36.7 dB` PSNR · `0.9440` SSIM · `2.03°` 法线 | -97.2% |

#### HDR 真机实测（`1024×1024` RGBA16F，3 张语料）

| 块尺寸 | 质量档位 | Vulkan `Mip 0` / 全 Mip | Vulkan 吞吐 | GLES3 `Mip 0` / 全 Mip | GLES3 吞吐 | 实测 HDR mPSNR | 显存节省 |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4×4** | `Fast` | `0.86` / `1.46 ms` | **`1,223 MP/s`** | `1.48` / `2.00 ms` | `709 MP/s` | `52.7 dB` | -87.5% |
| **ASTC 4×4** | `Medium` | `2.21` / `2.63 ms` | `474 MP/s` | `3.76` / `4.56 ms` | `279 MP/s` | `53.5 dB` | -87.5% |
| **ASTC 4×4** | `Thorough` | `15.32` / `21.49 ms` | `68 MP/s` | `16.43` / `24.31 ms` | `64 MP/s` | `54.1 dB` | -87.5% |
| **ASTC 5×5** | `Fast` | `0.69` / `0.96 ms` | **`1,513 MP/s`** | `1.34` / `2.03 ms` | `785 MP/s` | `49.3 dB` | -92.0% |
| **ASTC 5×5** | `Medium` | `3.66` / `3.73 ms` | `287 MP/s` | `4.13` / `4.83 ms` | `254 MP/s` | `50.3 dB` | -92.0% |
| **ASTC 5×5** | `Thorough` | `11.88` / `12.02 ms` | `88 MP/s` | `13.20` / `13.72 ms` | `79 MP/s` | `51.1 dB` | -92.0% |
| **ASTC 6×6** | `Fast` | `0.73` / `1.01 ms` | **`1,439 MP/s`** | `1.40` / `2.00 ms` | `751 MP/s` | `46.9 dB` | -94.4% |
| **ASTC 6×6** | `Medium` | `4.17` / `4.34 ms` | `252 MP/s` | `4.78` / `5.59 ms` | `219 MP/s` | `47.9 dB` | -94.4% |
| **ASTC 6×6** | `Thorough` | `15.14` / `15.44 ms` | `69 MP/s` | `14.93` / `15.65 ms` | `70 MP/s` | `48.5 dB` | -94.4% |
| **ASTC 8×8** | `Fast` | `0.65` / `0.85 ms` | **`1,625 MP/s`** | `1.24` / `1.83 ms` | `842 MP/s` | `43.9 dB` | -96.9% |
| **ASTC 8×8** | `Medium` | `2.93` / `3.03 ms` | `358 MP/s` | `3.57` / `3.74 ms` | `294 MP/s` | `44.9 dB` | -96.9% |
| **ASTC 8×8** | `Thorough` | `13.85` / `13.98 ms` | `76 MP/s` | `15.13` / `15.30 ms` | `69 MP/s` | `45.6 dB` | -96.9% |
| **ASTC 10×10** | `Fast` | `0.55` / `0.65 ms` | **`1,917 MP/s`** | `1.22` / `1.58 ms` | `857 MP/s` | `42.8 dB` | -98.0% |
| **ASTC 10×10** | `Medium` | `2.42` / `2.55 ms` | `433 MP/s` | `3.25` / `3.61 ms` | `322 MP/s` | `43.1 dB` | -98.0% |
| **ASTC 10×10** | `Thorough` | `12.78` / `12.84 ms` | `82 MP/s` | `14.71` / `15.04 ms` | `71 MP/s` | `43.8 dB` | -98.0% |
| **ASTC 12×12** | `Fast` | `0.49` / `0.61 ms` | **`2,130 MP/s`** | `0.96` / `1.46 ms` | **`1,089 MP/s`** | `41.3 dB` | -98.6% |
| **ASTC 12×12** | `Medium` | `3.02` / `3.03 ms` | `347 MP/s` | `3.54` / `4.00 ms` | `297 MP/s` | `42.4 dB` | -98.6% |
| **ASTC 12×12** | `Thorough` | `15.60` / `15.52 ms` | `67 MP/s` | `15.39` / `15.78 ms` | `68 MP/s` | `42.7 dB` | -98.6% |

</details>

> 全部 6 种块尺寸（`4×4`–`12×12`）耗时均为语料各图 `P50` GPU 时间戳均值。`4×4`、`5×5` 与 `6×6` LDR PSNR 均值按 16 张有限值图像统计（另有 2 张 UI 图像实现无损 `∞ dB` 重建）。完整数据与自有设备测速方法见 [docs/Benchmarks.md](docs/Benchmarks.md)。

### 鸿蒙真机实测（OpenHarmony — 华为 Mate X5 / 麒麟 9000S / Maleoon 910）

以下数据在 **华为 Mate X5（`ALT-AL10`，麒麟 9000S 12 核 ARM64 NEON / Maleoon 910 GPU，HarmonyOS 6.1 / OpenHarmony API 24）** 上使用 **团结引擎 1.6.3（`2022.3.61t4`，Release IL2CPP `arm64-v8a`，提交 `2bada2e`）** 直接实测，涵盖硬件 Vulkan GPU 时间戳（`libastc-gpu-timestamp.so`，`public-direct-encode-and-texture-copy`，预热后 21 轮采样）与完整 80 项 Standalone 基准套件（**Vulkan 1.1** 与 **OpenGLES3**）：

- **亚毫秒至 3.6 ms 硬件 GPU 时间戳（`1024×1024`，零回读）**：HDR `Fast` 在 `4×4`/`6×6`/`8×8`/`12×12` 下仅需 **`0.49–1.49 ms`**（`704–2,126 MP/s`），较同机麒麟 9000S 4 线程 CPU NEON（`astcenc -medium`）加速 **514×–577×**，且 mPSNR **反超 ARM `-medium` `+0.44～+1.48 dB`**；`6×6` LDR `Fast` 覆盖全部 6 类场景均值 **`2.52 ms`**（`416 MP/s`，区间 `1.56–3.61 ms`），全量 **0 非法块**、**0 非有限 HDR 值**且 **`MaxArmByteDifference = 0`**。
- **自动 Maleoon 910 Vulkan SPIR-V 兼容（`AstcOpenHarmonyShaderCompat`）**：在 OpenHarmony Vulkan 构建期自动移除 `#pragma use_dxc` 着色器对 `SPV_GOOGLE_user_type` 扩展的依赖并在构建后还原，完整激活全部 51 个专用 Compute Shader（**0 条 `SPV01` 报错 / 0 次 GPU 重置**），将 `4×4`/`6×6` HDR 编码提速 **2.3×–15.0×**（`6×6` HDR mPSNR 同步提升 `+4.6–10.2 dB`）。
- **双 API 80/80 基准与 78/78 严格 Mip 校验全通（Vulkan & OpenGLES3）**：Vulkan 与 OpenGLES3（`libastc-gles-mip-tail.so`）均 100% 通过 `4×4`–`12×12` 共 78 个硬件采样 Mip 校验（`maxDiff ≤ 1`）；`1024×1024` 端到端 GPU 编码（含回读）相对麒麟 9000S CPU NEON 实现 **94×–231×**（`Fast`）与 **44×–169×**（`Medium`）加速，零回读 `CompressToTexture` 主线程提交仅需 **`0.30–0.83 ms`**（Mip 0）/ **`0.56–0.92 ms`**（全 11 级 Mip 链，`0 KB` GC 分配）。

#### Maleoon 910 Vulkan 硬件 GPU 时间戳实测（`1024×1024`，`libastc-gpu-timestamp.so`）

| 块尺寸 | 代表性语料 | 格式 | `Fast` P50 (ms) | `Fast` 吞吐 | `Medium` P50 (ms) | `Thorough` P50 (ms) | 实测画质（`Fast` / `Med` / `Tho`） | 相对麒麟 CPU `-medium` (4T) 加速 |
| :--- | :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** | `hdr-lightmap` | `RGBA16F` | **1.49** | `704 MP/s` | 9.95 | 39.19 | `68.58` / `69.00` / `69.21 dB` mPSNR | **514×**（CPU `766 ms`） |
| **ASTC 6×6** | `hdr-lightmap` | `RGBA16F` | **1.14** | **`923 MP/s`** | 6.73 | 19.76 | `67.30` / `68.60` / `69.04 dB` mPSNR | **577×**（CPU `656 ms`） |
| **ASTC 6×6** | `gradient-sky` | `RGBA8 sRGB` | **1.56** | `670 MP/s` | 4.23 | 4.46 | `60.74` / `60.42` / `60.42 dB` PSNR | **471×**（CPU `736 ms`） |
| **ASTC 6×6** | `orm-plates` | `RGBA8 UNorm` | **2.28** | `460 MP/s` | 6.50 | 8.10 | `50.60` / `51.45` / `52.92 dB` PSNR | **350×**（CPU `798 ms`） |
| **ASTC 6×6** | `ui-icons` | `RGBA8 sRGB` | **2.47** | `425 MP/s` | 3.35 | 4.59 | 无损 **`∞ dB`**（`SSIM 1.0000`） | **60×**（CPU `147 ms`） |
| **ASTC 6×6** | `normal-organic` | `RGBA8 UNorm` | **2.73** | `384 MP/s` | 7.36 | 8.15 | `0.46°` / `0.44°` / `0.42°` 法线 | **631×**（CPU `1,723 ms`） |
| **ASTC 8×8** | `hdr-lightmap` | `RGBA16F` | **0.72** | **`1,455 MP/s`** | 4.48 | 18.29 | `65.42` / `67.44` / `67.96 dB` mPSNR | — |
| **ASTC 8×8** | `normal-organic` | `RGBA8 UNorm` | **4.78** | `220 MP/s` | 13.62 | 16.70 | `1.38°` / `1.04°` / `0.99°` 法线 | — |
| **ASTC 12×12** | `hdr-lightmap` | `RGBA16F` | **0.49** | **`2,126 MP/s`** | 3.39 | 27.01 | `64.47` / `65.72` / `66.23 dB` mPSNR | — |
| **ASTC 12×12** | `normal-organic` | `RGBA8 UNorm` | **5.63** | `186 MP/s` | 12.16 | 15.24 | `1.60°` / `1.48°` / `1.41°` 法线 | — |

> 完整华为 Mate X5 实测矩阵（含 `6×6` 全 6 类 LDR 场景、Maleoon 910 Vulkan `SPV_GOOGLE_user_type` 修复前后对比、`1024×1024` 与 `512×512` Vulkan / OpenGLES3 / CPU NEON 全量对比、零回读提交耗时、Normal / sRGB / HDR16F、CPU 软解与 KTX 磁盘缓存）请见 [docs/Benchmarks.md](docs/Benchmarks.md#4-real-device-openharmony-benchmarks-huawei-mate-x5--kirin-9000s--maleoon-910)。

---

## 包体优化与 Shader 裁剪

仅保留项目实际用到的块尺寸与画质档位，可显著缩短构建期 Shader 编译时间并减小安装包体积。打开 **Window → ASTC Encoder → Shader & Feature Stripping**，或在 Player Settings 中配置 `ASTC_STRIP_*` 宏：

| 裁剪维度 | Scripting Define Symbols | 生效效果 |
| :--- | :--- | :--- |
| **块尺寸** | `ASTC_STRIP_4X4`、`ASTC_STRIP_5X5`、`ASTC_STRIP_6X6`、`ASTC_STRIP_8X8`、`ASTC_STRIP_10X10`、`ASTC_STRIP_12X12` | 编译期 `CS0619` 枚举检查 + 运行时 `AstcStripConfig` 守卫 + 构建期 Compute / WebGL2 Shader 裁剪 |
| **动态范围** | `ASTC_STRIP_HDR` | 裁剪全部 HDR Compute / WebGL2 Shader 并关闭 `ASTCENC_PRF_HDR` |
| **画质档位** | `ASTC_STRIP_FAST`、`ASTC_STRIP_MED`、`ASTC_STRIP_FULL` | 精确裁剪未启用的 Fast / Medium / Thorough 核，同时保留高档依赖的共用种子核 |
| **纯 WebGL 2.0 构建** | *（自动生效）* | 未启用 WebGPU 时，`AstcComputeShaderStripper` 自动 **100% 剔除全部 `.compute` 变体** |

---

## Editor 工具与示例

- **可视化对比与质检窗口**（**Window → ASTC Encoder → Benchmark & Inspector**）：同屏对比 CPU 与 GPU 解码结果、放大误差热力图、PSNR / RMSE / 法线角度误差与显存节省率，并支持导出 `.ktx` / `.astc`。
- **真机 / 本地基准套件**（**Window → ASTC Encoder → Run Performance Benchmark Suite**）：自动导出 JSON / CSV / Markdown 报告至 `Logs/AstcBenchmarks/`；也支持 Test Runner（`AstcPerformanceBenchmarks`）或真机 Player 启动参数 `-astc-benchmark -astc-bench-out report.json`。
- **EditMode 单元测试**（`Aperture.Astcenc.Tests`）：包含 CPU/GPU 交叉解码黄金测试、KTX/磁盘缓存测试、裁剪守卫与 WebGL/WebGPU 回退测试。
- **示例场景**：打开 `Assets/Scenes/SampleScene.unity`（`Assets/Scripts/Sample.cs`），或在 UPM 导入 `Basic Usage` 示例直接体验 `Auto` / `Gpu` / `Cpu` 切换。

---

## 生产实践建议

- **非托管内存释放**：`AstcRaw` 与手动创建的 `AstcContext` 请务必配合 `using` 或 `Dispose()` 释放；静态 CPU 接口自动通过 `AstcContextPool` 复用原生上下文（如需立刻回收可调用 `Encoder.ReleaseCpuContextPool()`）。
- **GPU Shader 预热**：建议在加载界面调用 `Encoder.PreloadGpu(blockSize)` 预热 Compute 管线（WebGL 2.0 下触发 `KHR_parallel_shader_compile` 非阻塞编译），空闲时调用 `Encoder.ReleaseGpuCache()` 释放缓存。
- **Alpha 权重开关**：仅对透明 UI / 精灵 / 植被开启 `UseAlphaWeight = true`；ORM / MRAO / 遮罩等通道打包贴图请保持默认 `false`。
- **WebGL 2.0 与 Unity 6 WebGPU**：
  - Web 端优先使用异步接口（`CompressToTextureAsync`、`CompressTextureAsync`、`EncodeToKTXAsync`、`AstcCompressionQueue`）；Unity 6 WebGPU 受浏览器事件循环限制禁止同步 GPU 回读，同步 `Auto` 调用会自动回退至 WASM CPU。
  - 在 WebGL Player Settings 中启用 **WebAssembly 2023**（或 `-msimd128`），可自动启用 `__wasm_simd128__` 128-bit 向量化加速（较标量 WASM 提速 3–4×）。
  - 面向无硬件 ASTC 采样的桌面浏览器或桌面独显时，开启 `FallbackToSoftwareDecompress = true` 即可自动软解预览。
- **Y 轴方向约定**：双后端均按 Unity `Texture2D` 自底向上（`y = 0` 在底部）直接编码，相机渲染或 `Graphics.Blit` 得到的 `RenderTexture` 无需额外翻转。

---

## 进阶文档

| 文档 | 内容说明 |
| :--- | :--- |
| [完整 API 参考（docs/API.md）](docs/API.md) | `Encoder`、`AstcContext`、`AstcCompressionQueue`、`AstcKtxContainer`、`AstcDiskCache`、`AstcRaw`、24 种格式映射表与高级代码范例 |
| [架构与实现细节（docs/Architecture.md）](docs/Architecture.md) | 数据流架构、无表 HLSL/WGSL Compute 内核、WebGL 2.0 Fragment+PBO 管线、Emscripten WASM SIMD128、OpenHarmony musl/Maleoon 适配与 CI 流水线 |
| [真机性能基准报告（docs/Benchmarks.md）](docs/Benchmarks.md) | 小米 14（Android）与华为 Mate X5（OpenHarmony）Vulkan / OpenGLES3 全块尺寸（`4×4`–`12×12`）LDR & HDR 完整真机实测矩阵 |
| [GPU 质量与性能验收标准](docs/benchmarks/ASTC_GPU_Quality_Performance_Standard.md) | 验收门禁、21 张标准冻结语料规范与硬件 GPU 时间戳测量规程 |
| [GPU 压缩贴图优化实践总结](docs/GPU-Compressed-Texture-Optimization-CN.md) | 全 6 种正方形块分阶段移动 GPU 优化手段与真机验收全记录 |
| [优化工程复盘](docs/Runtime-ASTC-Optimization-Retrospective-CN.md) | 移动 GPU 寄存器压力、Wave 占用率调优与真机测量方法深度复盘 |
| [多平台 CI 与端到端测试指南](docs/CI_E2E_GUIDE.md) | GameCI EditMode 单元测试、6 平台（含 WebGL 2.0）端到端构建与 OpenHarmony（`hdc`）自动化验收指南 |
| [OpenHarmony 平台支持技术方案](docs/OpenHarmony-Support-Plan-CN.md) | 鸿蒙 NEXT musl 工具链交叉编译、双引擎预编译宏隔离与麒麟 Maleoon GPU 验证规划 |
| [更新日志（CHANGELOG.md）](Assets/ASTC%20Encoder/CHANGELOG.md) | `com.aperture.astcenc` 完整版本变更历史 |

---

## 开源协议与致谢

- 本项目采用 **MIT License** — 详见 [LICENSE.md](Assets/ASTC%20Encoder/LICENSE.md)。
- CPU 后端基于 [ARM-software/astc-encoder](https://github.com/ARM-software/astc-encoder)（**Apache License 2.0**）— 详见 [Third Party Notices.md](Assets/ASTC%20Encoder/Third%20Party%20Notices.md)。

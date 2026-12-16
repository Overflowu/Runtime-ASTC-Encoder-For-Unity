# Runtime ASTC Encoder for Unity

[English](README.md) | **简体中文**

[![Verify Shaders & Metadata](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/verify-shaders-and-code.yml)
[![Unity Multi-Platform E2E](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/unity-multiplatform-e2e.yml)
[![Build Native Plugins](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml/badge.svg)](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/workflows/build-native-plugins.yml)
![Unity 2021.3+](https://img.shields.io/badge/Unity-2021.3%2B-black?logo=unity)
![UPM v2.3.2](https://img.shields.io/badge/UPM-v2.3.2-blue)
![astc-encoder v5.7.1](https://img.shields.io/badge/astc--encoder-v5.7.1-informational)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](Assets/ASTC%20Encoder/LICENSE.md)

面向 Unity 的**生产级运行时 ASTC 纹理压缩包**（`com.aperture.astcenc`），在统一的 `Encoder` API 下同时集成**实时 GPU Compute Shader 编码器**与**原生 CPU 编码器**（ARM [astc-encoder](https://github.com/ARM-software/astc-encoder) `v5.7.1`）。

---

## 为什么选择 Runtime ASTC Encoder？

- **运行时显存直降 75%–97%**：在端侧将下载的 UGC 图片、程序化贴图、捏脸头像或 `RenderTexture` 截图实时压为 ASTC（`4x4`–`12x12`），告别未压缩 RGBA32 显存膨胀。
- **全块尺寸 GPU 零回读管线（含 Android Vulkan & GLES3）**：支持非可读 `Texture2D` 与 `RenderTexture`，覆盖**全部 6 种块尺寸（`4x4`–`12x12`）**直接通过 `CommandBuffer.CopyTexture` 交付至硬件 ASTC 纹理；包括非整除分辨率（如 `5x5`/`6x6` 编码 `1024×1024`）及 Android Vulkan / OpenGLES3 完整 11 级 Mip 链（GLES3 采用纯 GPU 两步 `glCopyImageSubData` ASTC Scratch 拷贝，彻底消除 PBO 停顿与 CPU 回读）。
- **双后端统一切换（`Auto` / `Gpu` / `Cpu`）**：默认 `EncodeBackend.Auto`，设备支持时优先走 GPU，不支持时无缝回退至带上下文池化的原生 CPU 编码器。
- **开箱即用的生产配套**：内置帧预算优先级调度队列（`AstcCompressionQueue`）与流式分块编码（`GpuStripHeight`）、CPU/GPU 统一 Shader 与特性裁剪（`ASTC_STRIP_*`）、标准 KTX v1 容器与原子磁盘缓存（`AstcKtxContainer` / `AstcDiskCache`）、零分配原始像素直压（`CompressRawPixelsInto`）以及 Editor 质检窗口。

---

## CPU 与 GPU 后端选型

| 维度 | GPU 后端（`EncodeBackend.Gpu`） | CPU 后端（`EncodeBackend.Cpu`） |
| :--- | :--- | :--- |
| **最适用场景** | 实时 `RenderTexture`、虚拟纹理、动态图集更新、非可读贴图 | 离线级高画质压缩、后台线程 UGC 压缩、CPU 软件解码 |
| **输入要求** | 任意 2D `Texture2D`（无需 `isReadable`）或非 MSAA `RenderTexture` | 可读 `Texture2D`（`isReadable == true`）或原始 `NativeArray<byte>` / `byte[]` |
| **块尺寸与格式** | 全部 6 种（`4x4`–`12x12`），LDR / sRGB / Normal（`GGGR`）/ HDR（`CEM 7/11/14/15`）；`4x4`、`6x6`、`8x8`（LDR & HDR）配备专用微核管线与融合 Mip Atlas | 全部 6 种（`4x4`–`12x12`），24 种 `GraphicsFormat`（8/16-bit LDR、16/32-bit HDR、法线） |
| **画质档位** | 实时 `Fast` → `Medium`（Dual-Plane + 端点重拟合）→ `Thorough`（2-Partition）；0 非法块、严格档位单调、Vulkan/GLES3 跨 API 一致 | 完整 ARM `astc-encoder v5.7.1` 档位（`Fastest` ~ `Exhaustive`） |
| **CPU 回读与并发** | `CopyTexture` + Android GLES3 纯 GPU ASTC Scratch **全程零回读**（仅在显式请求字节数据时走非阻塞 `AsyncGPUReadback`） | 后台线程池 / Unity Job System，静态接口自动池化复用 `AstcContext` |
| **GPU 依赖** | Compute Shader + `R32G32B32A32_UInt` UAV | 无（凡提供原生库的平台均可运行） |

---

## 安装

> **环境要求**：Unity **2021.3+**，且需启用 **Git LFS**（预编译原生库由 LFS 管理）。

### 方式一：Unity Package Manager（推荐）

在 Unity 中打开 **Window → Package Manager → `+` → Add package from git URL...**：

```text
https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git?path=/Assets/ASTC%20Encoder#v2.3.2
```

*（去掉 `#v2.3.2` 可直接跟踪 `master` 分支最新提交。）*

### 方式二：本地克隆 / 直接拷贝

```bash
git lfs install
git clone --recurse-submodules https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity.git
```

在 UPM 中选择 **Add package from disk...** 指向 `Assets/ASTC Encoder/package.json`，或直接将 `Assets/ASTC Encoder/` 拷贝到工程的 `Assets/` 目录。包内 `Aperture.Astcenc.Runtime.asmdef` 独立启用 `allowUnsafeCode`，不影响宿主工程配置。

---

## 快速上手

所有公开 API 位于 `Aperture.Astcenc.Runtime` 命名空间。

### 1. 一行代码压缩（默认 Auto：优先 GPU，自动回退 CPU）

```csharp
using Aperture.Astcenc.Runtime;
using UnityEngine;

public Texture2D CompressTexture(Texture source)
{
    if (!Encoder.IsSupport(source))
        return null;

    // 默认 EncodeBackend.Auto（设备及 Mip 尺寸允许时走 GPU 零回读 CopyTexture）
    return source.CompressToTexture(
        textureType: TextureType.Default,
        blockSize: BlockSize.ASTC_6x6,
        quality: CompressQuality.Fast,
        includeMipmaps: true);
}
```

### 2. 非阻塞异步压缩（移动端推荐）

```csharp
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public async Task<Texture2D> CompressAsync(Texture source)
{
    return await source.CompressToTextureAsync(
        textureType: TextureType.Default,
        blockSize: BlockSize.ASTC_6x6,
        quality: CompressQuality.Fast,
        includeMipmaps: true);
}
```

> 若存在大批量运行时流式加载，推荐使用 `AstcCompressionQueue`，支持 `MaxGpuTexelsPerFrame` 每帧像素预算、`GpuStripHeight` 分条流式编码、`MaxConcurrentCpuTasks` 并发上限、优先级调度与单帧单条 `CommandBuffer` GPU 合批。

### 3. GPU 零回读压缩 + Mipmap 生成 / `CommandBuffer` 图集更新

```csharp
using Aperture.Astcenc.Runtime;
using UnityEngine;
using UnityEngine.Rendering;

public Texture2D CompressRenderTextureWithMips(RenderTexture rt)
{
    // 单条 CommandBuffer 内完成 GPU Mipmap 生成 + 全级 ASTC 编码（含 Android Vulkan / GLES3 完整 Mip 链，全程零 CPU 回读）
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

---

## 平台支持矩阵

| 平台 | CPU 原生后端（`astc-encoder v5.7.1`） | GPU Compute 后端 | 说明 |
| :--- | :--- | :--- | :--- |
| **iOS**（12.0+） | ARM64 NEON 静态库（`__Internal`） | Metal | 已内置 `Plugins/iOS/libastcenc-neon-static.a`；CI 同步产出真机+模拟器 `astcenc.xcframework` |
| **Android**（API 21+） | `arm64-v8a`（NEON）与 `armeabi-v7a`（NONE） | Vulkan / GLES 3.1+ | `c++_static`、16 KB 页对齐、运行时自动 32/64 位分派；`4x4`–`12x12` 全块尺寸 GPU 零回读直拷（含 GLES3 纯 GPU ASTC Scratch 边缘/尾级传输） |
| **macOS**（11.0+） | Universal（`arm64` NEON + `x86_64` SSE4.1 + `x86_64h` AVX2） | Metal | Editor & Standalone |
| **Windows x64** | **AVX2** + **SSE4.1**（运行时自动分派） | D3D11 / D3D12 | 双 DLL 已内置于 `Plugins/x64/`，静态 `/MT` 运行时 |
| **Linux x64** | SSE4.1（CI 产物 / 本地构建脚本） | Vulkan / OpenGL | 由 GitHub Actions 或 `.github/scripts/build-linux-astcenc.sh` 构建 |
| **WebGL / 其他** | 平滑降级（`IsCpuSupported == false`） | 支持 Compute 时可用 | 无需原生库即可正常编译 |

---

## 性能基准测试

### 移动端真机实测（Android — 小米 14 / Adreno 750）

以下数据在 **小米 14（Snapdragon 8 Gen 3 / Adreno 750，Android 15）** 上通过硬件 GPU Timestamp（Vulkan）与 `GL_EXT_disjoint_timer_query`（OpenGLES3）直接实测，覆盖 21 张 `1024×1024` 多场景语料（18 张 LDR：UI、渐变、半透明、法线、ORM/PBR、自然图像 + 3 张 HDR，预热后 21 轮采样）：

- **亚毫秒级 `1024×1024` 实时编码**：`Fast` 档位下 Vulkan 耗时 **`0.65–1.19 ms`**（`883–1,625 MP/s`），OpenGLES3 耗时 **`0.88–1.49 ms`**（`703–1,186 MP/s`）。
- **1–2 ms 完成完整 11 级 Mip 链（零 CPU 回读）**：GPU Mipmap 生成 + 全 11 级 ASTC 编码 + 硬件纹理直拷，`Fast` 档位总耗时 `0.85–1.60 ms`（Vulkan）/ `0.86–2.01 ms`（OpenGLES3）。
- **严格正确性与跨 API 一致性**：全量实测 **0 非法块**、严格满足 `Fast ≤ Medium ≤ Thorough` 档位单调、**100% 零回读交付**，且 **`max |Vulkan - OpenGLES3| ≤ 0.0001 dB`**。

| 块尺寸与格式（`1024×1024`） | 质量档位 | Vulkan `Mip 0` / 全 Mip | Vulkan 吞吐 | GLES3 `Mip 0` / 全 Mip | GLES3 吞吐 | 实测画质（语料均值） | 显存节省 |
| :--- | :--- | ---: | ---: | ---: | ---: | :--- | ---: |
| **ASTC 4×4** LDR（18 图） | `Fast` | 全 Mip `0.88–1.60 ms` | — | 全 Mip `0.86–2.01 ms` | — | 完整 11 级 Mip 零回读 | -75.0% |
| **ASTC 4×4** LDR（18 图） | `Medium` / `Thorough` | 全 Mip `2.92–6.14` / `6.18–23.10 ms` | — | 全 Mip `0.99–4.86` / `4.62–26.11 ms` | — | 完整 11 级 Mip 零回读 | -75.0% |
| **ASTC 4×4** HDR（3 图） | `Fast` | `0.49–0.99 ms` | `1,059–2,119 MP/s` | `1.47–1.49 ms` | `703–714 MP/s` | 0 非有限值、0 非法块 | -75.0% |
| **ASTC 6×6** LDR（18 图） | `Fast` | `0.90` / `1.19 ms` | **`1,161 MP/s`** | `0.88` / `1.46 ms` | **`1,186 MP/s`** | `45.9 dB` PSNR · `0.9806` SSIM · `0.91°` 法线 | -88.8% |
| **ASTC 6×6** LDR（18 图） | `Medium` | `2.81` / `3.12 ms` | `373 MP/s` | `2.81` / `3.38 ms` | `373 MP/s` | `48.0 dB` PSNR · `0.9868` SSIM · `0.64°` 法线 | -88.8% |
| **ASTC 6×6** LDR（18 图） | `Thorough` | `5.82` / `6.11 ms` | `180 MP/s` | `5.55` / `6.10 ms` | `189 MP/s` | `48.7 dB` PSNR · `0.9896` SSIM · `0.62°` 法线 | -88.8% |
| **ASTC 6×6** HDR（3 图） | `Fast` | `0.73` / `1.01 ms` | **`1,439 MP/s`** | `1.40` / `2.00 ms` | `751 MP/s` | `46.9 dB` mPSNR | -88.8% |
| **ASTC 6×6** HDR（3 图） | `Medium` | `4.17` / `4.34 ms` | `252 MP/s` | `4.78` / `5.59 ms` | `219 MP/s` | `47.9 dB` mPSNR | -88.8% |
| **ASTC 6×6** HDR（3 图） | `Thorough` | `15.14` / `15.44 ms` | `69 MP/s` | `14.93` / `15.65 ms` | `70 MP/s` | `48.5 dB` mPSNR | -88.8% |
| **ASTC 8×8** LDR（18 图） | `Fast` | `1.19` / `1.58 ms` | `883 MP/s` | `1.38` / `1.71 ms` | `760 MP/s` | `42.5 dB` PSNR · `0.9629` SSIM · `1.70°` 法线 | -93.8% |
| **ASTC 8×8** LDR（18 图） | `Medium` | `4.87` / `5.21 ms` | `215 MP/s` | `4.81` / `5.15 ms` | `218 MP/s` | `44.0 dB` PSNR · `0.9696` SSIM · `1.26°` 法线 | -93.8% |
| **ASTC 8×8** LDR（18 图） | `Thorough` | `12.48` / `11.70 ms` | `84 MP/s` | `13.62` / `13.98 ms` | `77 MP/s` | `44.7 dB` PSNR · `0.9737` SSIM · `1.19°` 法线 | -93.8% |
| **ASTC 8×8** HDR（3 图） | `Fast` | `0.65` / `0.85 ms` | **`1,625 MP/s`** | `1.24` / `1.83 ms` | `842 MP/s` | `43.9 dB` mPSNR | -93.8% |
| **ASTC 8×8** HDR（3 图） | `Medium` | `2.93` / `3.03 ms` | `358 MP/s` | `3.57` / `3.74 ms` | `294 MP/s` | `44.9 dB` mPSNR | -93.8% |
| **ASTC 8×8** HDR（3 图） | `Thorough` | `13.85` / `13.98 ms` | `76 MP/s` | `15.13` / `15.30 ms` | `69 MP/s` | `45.6 dB` mPSNR | -93.8% |

**其他真机管线实测指标**：
- **帧预算分条流式编码（`4×4`，`GpuStripHeight = 32`）**：Vulkan 与 OpenGLES3 下 Fast / Medium / Thorough 单帧 GPU 耗时稳定控制在 **`0.18–1.30 ms`（P95）**，与整图编码结果逐字节一致。
- **GLES3 纯 GPU Mip 尾级传输（`5×5`–`12×12`）**：通过两步 `glCopyImageSubData` ASTC Scratch 直拷，非整除分辨率全 11 级 Mip 边缘与尾级传输耗时仅 **`0.08–0.20 ms`**（较传统 PBO 上传 `2.24–2.62 ms` 提速 **13–28×**）。

> `6×6` 与 `8×8` 耗时为语料各图 `P50` GPU 时间戳的均值；`4×4` 展示全语料 `P50` 最小–最大区间。`6×6` LDR PSNR 均值按 16 张有限值图像统计（另有 2 张 UI 图像实现无损 `∞ dB` 重建）。

### CI 自动化基准测试（macOS Metal 与跨平台 CPU）

<!-- BENCHMARK_START -->
以下数据由 GitHub Actions 在 **`Apple Paravirtual device`（Metal）+ `Apple M1 (Virtual)`（3 核） / Unity `2021.3.6f1`** 上自动实测生成（无 Editor 开销的 Standalone Player，预热 + 多次采样中位数）：

#### GPU Compute vs. CPU 编码对比（`1024×1024` RGBA8）

| 块尺寸 | 质量 | GPU 耗时 (ms) | CPU 耗时 (ms) | GPU 加速比 | GPU / CPU PSNR | 显存节省 |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| **ASTC 4x4** | `Fast` | 6.38 | 430.25 | **67.5×** | 48.9 / 49.0 dB | -75.0% |
| **ASTC 4x4** | `Medium` | 20.71 | 920.31 | **44.4×** | 48.7 / 50.2 dB | -75.0% |
| **ASTC 6x6** | `Fast` | 10.74 | 399.55 | **37.2×** | 34.7 / 41.7 dB | -88.8% |
| **ASTC 6x6** | `Medium` | 33.44 | 987.35 | **29.5×** | 39.4 / 43.2 dB | -88.8% |
| **ASTC 8x8** | `Fast` | 12.37 | 882.08 | **71.3×** | 43.4 / 46.0 dB | -93.8% |
| **ASTC 8x8** | `Medium` | 35.11 | 1705.45 | **48.6×** | 44.3 / 47.9 dB | -93.8% |
| **ASTC 12x12** | `Fast` | 10.86 | 677.65 | **62.4×** | 24.7 / 27.8 dB | -97.2% |
| **ASTC 12x12** | `Medium` | 20.88 | 1003.46 | **48.0×** | 25.5 / 30.1 dB | -97.2% |

#### 关键运行时特性实测

| 场景 | 中位数耗时 / 吞吐 | GC 分配 | 说明 |
| :--- | :--- | ---: | :--- |
| GPU 零回读 `CompressToTexture` (`1024×1024 6x6 Fast`) | **2.98 ms** (352.2 MP/s) | 0.0 KB | 直拷硬件 ASTC 纹理，无 CPU 回读 |
| GPU 单 CommandBuffer MipGen + 编码 (`1024×1024+Mips`) | **3.84 ms** (363.6 MP/s) | 0.0 KB | 11 级 Mip 生成与编码一体化完成 |
| 法线贴图 GGGR 编码 (`512×512 6x6 Medium`) | GPU **11.46 ms** vs CPU 568.57 ms | 0.0 KB | 平均角度误差：GPU 0.27° vs CPU 0.15° |
| 原始像素直压 `CompressRawPixelsInto` (`512×512 6x6 Fast`) | **260.94 ms** (1.0 MP/s) | **5734 B** | 复用 NativeArray + `AstcContextPool` |
| KTX 磁盘缓存秒开 `AstcDiskCache.TryLoad` (`512×512+Mips`) | **0.87 ms** | 156.8 KB | 一次压缩，后续启动直传 GPU |

#### 跨平台原生 CPU 指令集实测（`astc-encoder v5.7.1`，`512×512` RGBA8 `ASTC_6x6`）

| 平台 / CPU | 指令集（ISA） | 线程 | `Fast` (ms) | `Medium` (ms) | `Fast` 吞吐 | CPU 软解 (ms) |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| Windows AMD64 (`AMD EPYC 7763 64-Core Processor`) | `AVX2` | 4 | 52.70 | 233.61 | 4.97 | 3.16 |
| Windows AMD64 (`AMD EPYC 7763 64-Core Processor`) | `SSE4.1` | 4 | 71.97 | 241.71 | 3.64 | 2.51 |
| Darwin arm64 (`Apple M1 (Virtual)`) | `ARM64_NEON` | 3 | 67.29 | 211.06 | 3.90 | 2.99 |
| Linux x86_64 (`AMD EPYC 7763 64-Core Processor`) | `SSE4.1` | 4 | 50.51 | 197.62 | 5.19 | 2.17 |

> 基准溯源：Commit `44492de` · 2026-12-01 · [查看完整全矩阵与基线对比（docs/Benchmarks.md）](docs/Benchmarks.md) · [Actions Run](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/actions/runs/46594790776)
<!-- BENCHMARK_END -->

**本地在 Unity 中运行完整基准套件**（自动导出 JSON / CSV / Markdown 至 `Logs/AstcBenchmarks/`）：
- **Editor 菜单**：**Window → ASTC Encoder → Run Performance Benchmark Suite**（或在 Benchmark & Inspector 窗口点击 **Run Full Suite**）
- **Test Runner**：运行 EditMode `Performance` 分类（`AstcPerformanceBenchmarks`）
- **CLI / Player**：`Unity -batchmode -projectPath . -executeMethod Aperture.Astcenc.Editor.AstcPerformanceBenchmarkRunner.RunAllFromCli -quit`，或对编译出的 Player 传入 `-astc-benchmark -astc-bench-out report.json`

---

## Editor 工具与示例

- **可视化对比与质检窗口**：打开 **Window → ASTC Encoder → Benchmark & Inspector**，同屏对比 CPU 与 GPU 解码结果、放大误差热力图、PSNR / RMSE / 法线角度误差与显存节省率，并支持导出 `.ktx` / `.astc`。
- **Shader 与特性裁剪窗口**：打开 **Window → ASTC Encoder → Shader & Feature Stripping**，可视化管理 `ASTC_STRIP_*` 宏定义（覆盖块尺寸 `4x4`–`12x12`、HDR 与画质档位 `Fast` / `Medium` / `Thorough`），统一控制 C# 编译期枚举检查、运行时校验（`AstcStripConfig`）与构建期 `IPreprocessComputeShaders` 变体裁剪。
- **单元测试**：内置 EditMode 交叉解码黄金测试套件（`Aperture.Astcenc.Tests`）。
- **示例场景**：打开 `Assets/Scenes/SampleScene.unity`（`Assets/Scripts/Sample.cs`），可直接在 Inspector 中切换 `EncodeBackend`（`Auto` / `Gpu` / `Cpu`）。

---

## 进阶文档

- **[完整 API 参考（docs/API.md）](docs/API.md)** — `Encoder`、`AstcContext`、`AstcCompressionQueue`、`AstcKtxContainer`、`AstcDiskCache`、`AstcRaw`、24 种输入格式映射表，以及零分配原始像素直压、KTX 磁盘缓存、`.astc` 导出示例。
- **[架构与实现细节（docs/Architecture.md）](docs/Architecture.md)** — 数据流架构图、GPU Compute Shader 算法与寄存器优化、CPU 上下文池化与指令集分派，以及 GitHub Actions CI 流水线。
- **[完整性能基准报告（docs/Benchmarks.md）](docs/Benchmarks.md)** — 全矩阵 GPU/CPU 硬件实测数据与 CI 基准历史。
- **[GPU 质量与性能验收标准（docs/benchmarks/ASTC_GPU_Quality_Performance_Standard.md）](docs/benchmarks/ASTC_GPU_Quality_Performance_Standard.md)** — 21 张标准测试语料定义、质量与性能指标及 GPU 时间戳测量规程。
- **[优化工程复盘（docs/Runtime-ASTC-Optimization-Retrospective-CN.md）](docs/Runtime-ASTC-Optimization-Retrospective-CN.md)** — 移动 GPU ASTC 编码器优化方法、寄存器/占用率调优与真机测量实践。
- **[多平台 CI 与端到端测试指南（docs/CI_E2E_GUIDE.md）](docs/CI_E2E_GUIDE.md)** — GameCI EditMode 单元测试与 5 平台端到端构建配置说明。
- **[更新日志（CHANGELOG.md）](Assets/ASTC%20Encoder/CHANGELOG.md)** — `com.aperture.astcenc` 版本变更记录。

---

## 使用注意事项

- **非托管资源释放**：`AstcRaw` 与手动创建的 `AstcContext` 请务必配合 `using` 或 `Dispose()` 释放；静态 CPU 接口已自动通过 `AstcContextPool` 复用原生上下文（如需立即回收池内存可调用 `Encoder.ReleaseCpuContextPool()`）。
- **GPU Shader 预热**：建议在加载界面调用 `Encoder.PreloadGpu(blockSize)` 避免首帧编译卡顿，空闲时可调用 `Encoder.ReleaseGpuCache()` 释放引用。
- **Alpha 权重开关**：透明 UI / 精灵 / 植被贴图建议传 `useAlphaWeight: true`；通道打包贴图（ORM / MRAO / Mask）请保持默认 `false`。
- **桌面非 ASTC 显卡行为**：Windows D3D11/D3D12 等不支持硬件 ASTC 采样的显卡仍可通过 GPU 后端导出原始字节 / `.astc` / `.ktx`；在 Unity Editor 下 `CompressToTexture` 会自动走软解预览回退。
- **Y 轴方向约定**：双后端均按 Unity `Texture2D` 自底向上（`y = 0` 在底部）直接编码，相机渲染或 `Graphics.Blit` 得到的 `RenderTexture` 无需额外翻转。

---

## 开源协议与致谢

- 本项目采用 **MIT License** — 详见 [LICENSE.md](Assets/ASTC%20Encoder/LICENSE.md)。
- CPU 后端基于 [ARM-software/astc-encoder](https://github.com/ARM-software/astc-encoder)（**Apache License 2.0**）— 详见 [Third Party Notices.md](Assets/ASTC%20Encoder/Third%20Party%20Notices.md)。

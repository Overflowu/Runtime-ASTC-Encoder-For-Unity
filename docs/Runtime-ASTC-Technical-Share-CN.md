# 在 Unity 运行时把动态纹理压成 ASTC

一张下载来的 1024×1024 头像可能只有几百 KB。Unity 把它解码并以 RGBA32 上传后，光 Mip 0 的纹理数据就有 4 MiB。玩家自定义贴图、程序化生成的材质和相机写出的 `RenderTexture` 也会遇到同样的问题。这些纹理产生于游戏运行期间，赶不上资源导入阶段的纹理压缩。

Runtime ASTC Encoder for Unity（`com.aperture.astcenc`）把这一步放到了客户端。输入已经在 GPU 上时，Compute Shader 可以直接读取它。输入是 CPU 上的原始像素时，插件可以调用原生 Arm `astcenc`。业务最终可以得到一张可采样的 ASTC 纹理，也可以拿到压缩块，留给文件导出和磁盘缓存。 [插件与安装说明](../README_CN.md) · [v2.3.2 发布记录](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/releases/tag/v2.3.2)

## 块尺寸决定纹理有多大

ASTC 的每个压缩块固定占 **128 bit（16 字节）**。`4×4` 表示这 16 字节描述 16 个纹素，`6×6` 表示它们描述 36 个纹素。对单级 `W×H` 的二维纹理，若块尺寸是 `Bx×By`，数据量就是 `ceil(W / Bx) × ceil(H / By) × 16` 字节。图像边缘即使只剩一列有效纹素，也要占一个完整块。 [Khronos ASTC 规范，第 23 章](https://registry.khronos.org/DataFormat/specs/1.4/dataformat.1.4.pdf#page=276)

| 插件支持的块尺寸 | 理论 bit/纹素 | 1024×1024 的 Mip 0 | 相对 RGBA32 减少 |
| --- | ---: | ---: | ---: |
| 4×4 | 8.00 | 1024.00 KiB | 75.0% |
| 5×5 | 5.12 | 656.64 KiB | 84.0% |
| 6×6 | 3.56 | 456.89 KiB | 88.8% |
| 8×8 | 2.00 | 256.00 KiB | 93.8% |
| 10×10 | 1.28 | 165.77 KiB | 96.0% |
| 12×12 | 0.89 | 115.56 KiB | 97.2% |

同一块尺寸下，`Fast` 和 `Thorough` 生成的数据一样大。质量档位改变的是编码时搜索多少种表示，以及最后每个块能还原出多少细节。表格里的数据量也只对应目标纹理。转换期间如果原图、临时 RenderTexture 和目标纹理同时存活，峰值内存要把它们一起算进去。

## 同一个入口怎样交付两种结果

```mermaid
flowchart TD
    Source["Texture2D / RenderTexture"] --> Encoder["Encoder"]
    Encoder -->|GPU| Gpu["Compute Shader 写出压缩块纹理"]
    Encoder -->|CPU| Cpu["原生 Arm astcenc"]
    Pixels["CPU 原始像素"] --> Cpu
    Gpu -->|GPU 内直拷| Texture["可采样的 ASTC Texture2D"]
    Gpu -->|回读压缩块| Raw["AstcRaw"]
    Cpu --> Raw
    Raw -->|上传压缩块| Texture
    Raw -->|封装| File[".astc / KTX v1"]
```

`Encoder` 的 `Auto` 在设备和输入满足条件时优先走 Compute Shader。GPU 路径可以读取关闭 Read/Write 的 `Texture2D` 和非 MSAA 的 `RenderTexture`，因此相机输出可以留在 GPU 上直接编码。CPU 回退需要格式受支持且可读的 `Texture2D`。业务也可以调用独立的 CPU 入口，直接传入原始像素。 [Encoder.cs](../Assets/ASTC%20Encoder/Runtime/Encoder.cs) · [CPU 后端](../Assets/ASTC%20Encoder/Runtime/Cpu/AstcCpuBackend.cs)

CPU 侧用 P/Invoke 接入 Arm `astcenc` 5.7.1。上下文池复用压缩配置和工作内存，并通过 `parentContext` 共享只读查找表。同步压缩可以直接使用受支持的四通道像素缓冲区。异步压缩则在主线程保存一份紧凑的像素快照，再让后台线程逐级处理。对相机帧或原生模块已准备好的像素缓冲区，`CompressRawPixelsInto` 还能把结果写进调用方预分配的 `NativeArray<byte>`。 [AstcContextPool.cs](../Assets/ASTC%20Encoder/Runtime/Cpu/AstcContextPool.cs) · [Arm astcenc 5.7.1](https://github.com/ARM-software/astc-encoder/releases/tag/5.7.1)

## Compute Shader 怎样花掉 128 bit

通用 GPU 核按块并行。一个线程读取本块纹素，再用一对颜色端点和一张插值权重网格拟合块内变化。解码时，权重网格先插值到纹素位置，再用每个纹素的权重在端点之间插值。纯色块可以直接编码成常量色。遇到同一块里有两组明显不同的颜色，编码器可以搜索合适的分区图案，让两组纹素各用一对端点。遇到 RGB 与 Alpha 变化不同步的块，双权重平面可以让 Alpha 使用独立的一套权重。 [ASTC 块编码](https://registry.khronos.org/DataFormat/specs/1.4/dataformat.1.4.pdf#page=279) · [AstcGpuCore.hlsl](../Assets/ASTC%20Encoder/Runtime/Gpu/Shaders/AstcGpuCore.hlsl)

以开发中的 4×4 LDR 核里的一个 RGBA 候选为例。它使用单分区、4×4 的单权重网格和直接 RGBA 端点模式（CEM 12）。头字段占 **17 bit**，16 个 Q12 权重经有界整数序列编码（BISE）打包占 **58 bit**，余下 **53 bit** 给两个端点的 8 个 RGBA 分量。每个分量用 Q96 量化，即 96 个可用值。Q96 可以写成 `3 × 2⁵`，于是每个值用 5 个二进制位和 1 个三进制位表示。8 个分量的二进制部分占 40 bit，三进制部分合并占 13 bit，恰好用完 53 bit。 [4×4 核的端点打包](../Assets/ASTC%20Encoder/Runtime/Gpu/Shaders/AstcGpuFitTiers4x4.hlsl) · [Khronos BISE 编码规则](https://registry.khronos.org/DataFormat/specs/1.4/dataformat.1.4.pdf#page=289)

加密权重网格、提高权重精度、提高端点精度，都会花掉同一笔 128 bit 预算。编码器在合法模式中评估量化后的重建误差，质量档位决定候选数量与重拟合开销。通用 Shader 按块尺寸、LDR/HDR 和搜索档位拆分，打包 LDR 像素并限制临时数组大小，控制线程的寄存器占用。项目还可以通过 `Shader & Feature Stripping` 按块尺寸、HDR 和质量档位裁剪构建内容。 [GPU 架构与构建说明](Architecture.md) · [裁剪器实现](../Assets/ASTC%20Encoder/Editor/AstcComputeShaderStripper.cs)

## GPU 零回读要跨过哪些条件

ASTC 块在 Compute Shader 中写成 `uint4`，由一张 `R32G32B32A32_UInt` 临时纹理承接。临时纹理里的一个纹素正好是 16 字节，对应目标 ASTC 纹理里的一个压缩块。插件在条件允许时把块数据通过 `CommandBuffer.CopyTexture` 拷进目标 `Texture2D`。这条路径依次依赖 Compute 与整数格式写入、目标 ASTC 格式的硬件采样，以及图形 API 对本次纹理拷贝的支持。能用 Compute Shader 导出 ASTC 文件的设备，仍可能无法在材质中采样该格式。HDR ASTC 也有单独的格式能力检查。 [AstcGpuBackend.cs](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuBackend.cs) · [Unity CopyTexture](https://docs.unity3d.com/2021.3/Documentation/ScriptReference/Graphics.CopyTexture.html)

`GenerateMipmaps` 可以为单级输入补出 Mip 链。在直传路径上，插件把下采样、逐级压缩和输出录进同一个 `CommandBuffer`。颜色在线性空间下采样。启用 Alpha 权重时，透明边缘的 RGB 按 Alpha 加权，减少低透明度纹素向边缘渗色。法线走向量平均与归一化，编码结果用线性 ASTC 的 GGGR 排布，其中 A 存 X，RGB 存 Y。ORM 这类材质通道各有独立含义，使用默认关闭的 Alpha 权重。 [Mip 生成 Shader](../Assets/ASTC%20Encoder/Runtime/Resources/AstcGpuMipGenerator.compute) · [纹理类型与选项](../Assets/ASTC%20Encoder/Runtime/AstcCompressOptions.cs)

Android 的 Mip 尾级能看出这些条件如何叠加。一张 `1024×1024` 的 ASTC 4×4 纹理，前几级都整块对齐，到了 `2×2` 和 `1×1` 仍各要用一个 16 字节块。区域拷贝要检查对齐后的范围能否放进目标 Mip 的逻辑尺寸。开发分支在 Vulkan 上为这种 4×4 方形尾级使用整级拷贝。在符合条件的 ARM64 OpenGL ES 路径上，尾级块经由 GPU 缓冲区交给原生渲染回调，用 `glCompressedTexSubImage2D` 上传。对于逐级检查后无法走 GPU 内传输的 2D 输出，插件回读压缩块，再用 `LoadRawTextureData` 和 `Apply` 上传。GPU 异步回读可用时，这一步走 `AsyncGPUReadback`。 [Android GLES 尾级传输](../Native/Android/AstcGlesMipTail.cpp) · [Unity AsyncGPUReadback](https://docs.unity3d.com/2021.3/Documentation/ScriptReference/Rendering.AsyncGPUReadback.html)

## 业务侧怎样使用这张纹理

以透明 UI 头像为例。示例使用 4×4、Fast 和透明纹理预设，只创建 Mip 0。调用从 Unity 主线程发起，业务持有源纹理直到压缩交付。拿到有效的新纹理后再替换材质引用，按原有资源所有权释放不用的纹理。 [API 参考](API.md)

```csharp
using System.Threading;
using System.Threading.Tasks;
using Aperture.Astcenc.Runtime;
using UnityEngine;

public static class RuntimeAvatarTexture
{
    public static Task<Texture2D> CompressAsync(
        Texture source, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (source == null || !Encoder.IsSupport(source))
            return Task.FromResult<Texture2D>(null);

        var options = AstcCompressOptions.Transparent;
        options.BlockSize = BlockSize.ASTC_4x4;
        options.Quality = CompressQuality.Fast;
        options.IncludeMipmaps = false;
        return source.CompressToTextureAsync(options, cancellationToken);
    }
}
```

要在滚动列表里同时处理一批图片，可以把任务交给 `AstcCompressionQueue`，由主线程每帧调用 `ProcessFrame`。队列按优先级取任务，限制 CPU 并发，将可直拷的 GPU 任务合到一条 `CommandBuffer`。`MaxGpuTexelsPerFrame` 按纹素数控制提交量，单个大任务仍可能超过这份预算。开发分支为符合条件的 4×4 单级大图提供了按条带跨帧提交的路径，减小一次提交的工作量，代价是完整纹理要跨多帧才能交付。更新已有图集时，`Encoder.Encode` 可以向已有 ASTC 纹理的块对齐位置录制局部更新。 [压缩队列](../Assets/ASTC%20Encoder/Runtime/AstcCompressionQueue.cs) · [条带提交](../Assets/ASTC%20Encoder/Runtime/AstcCompressionQueue.Strips.cs)

需要跨启动复用时，`AstcDiskCache.LoadOrCompressAsync` 先读缓存，命中后直接加载压缩块，未命中才取源纹理并编码。缓存用临时文件写完再移动或替换。这里用 KTX v1 保存完整 Mip 链和格式信息，例如 sRGB、线性或 HDR。用于单图交换的 `.astc` 导出只保存 Mip 0。缓存路径由调用方传入，因此同一张图用不同的块尺寸或纹理语义时可以各自拥有缓存条目。没有对应 ASTC 采样能力时，KTX 加载器可在原生库可用的设备上软件解码并上传普通纹理。 [AstcDiskCache.cs](../Assets/ASTC%20Encoder/Runtime/AstcDiskCache.cs) · [KTX v1 规范](https://registry.khronos.org/KTX/specs/1.0/ktxspec.v1.html)

## 真机上一次压缩要花多久

在小米 14（Adreno 750、Vulkan、团结引擎 2022.3.61t4）上，开发版基准用固定的 `natural-wood` sRGB 样本、`1024×1024`、ASTC 4×4、Mip 0 做过一轮对比。预热 5 次后采样 21 次，GPU 时间戳覆盖编码和纹理直拷，画质由同一版 `astcenc` 软解后与源图比较。 [基准播放器](../Assets/Scripts/AstcStandardPlayer.cs) · [质量与性能测量规程](benchmarks/ASTC_GPU_Quality_Performance_Standard.md)

| 档位 | GPU P50 | GPU P95 | RGB PSNR |
| --- | ---: | ---: | ---: |
| Fast | 1.37 ms | 1.41 ms | 38.45 dB |
| Medium | 6.73 ms | 7.15 ms | 40.33 dB |
| Thorough | 32.20 ms | 33.73 ms | 40.53 dB |
| Arm `astcenc -medium` 画质参考 | — | — | 42.15 dB |

在这张图上，从 Medium 加到 Thorough 取得了约 0.20 dB 的收益，同时多用了约 25 ms GPU 时间。Fast 的完整 Mip 链测得 GPU P50 为 2.94 ms。需要把单级压缩块交到 CPU 时，从提交到回读完成的 P50 为 6.10 ms。这些数值来自该开发版的单张样本，本地归档为 `Build/Standard4x4-r166-current-root-matrix-phone/audit.json`。公开 Metal CI 采用了 API 调用计时，零回读条目的 `Stopwatch` 覆盖了纹理创建、命令提交和测试侧销毁。 [公开 CI 历史基准](Benchmarks.md) · [该轮 CI 的计时代码](https://github.com/Overflowu/Runtime-ASTC-Encoder-For-Unity/blob/f1a9e0e/Assets/Scripts/AstcPlayerBenchmarkRunner.cs)

画质回归还要看误差落在哪里。自然图可比较 RGB PSNR，透明 UI 和材质打包图还应检查最差通道与局部坏块，法线用方向角误差，HDR 按多档曝光检查。仓库的 `Benchmark & Inspector` 可以同屏查看 CPU/GPU 解码图和误差热力图，EditMode 测试覆盖 ASTC 交叉解码、非对齐尺寸、法线误差以及 KTX 往返。 [质检窗口](../Assets/ASTC%20Encoder/Editor/AstcBenchmarkWindow.cs) · [EditMode 测试](../Assets/ASTC%20Encoder/Tests/Editor/AstcEncoderTests.cs)

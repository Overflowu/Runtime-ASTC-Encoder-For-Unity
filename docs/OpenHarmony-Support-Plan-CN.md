# OpenHarmony 平台支持技术调研与实施规划

本文档针对工作区 `Runtime-ASTC-Encoder-For-Unity-feature-openharmony-support`（分支 `feature/openharmony-support`，基线 `b800048`），给出支持 **OpenHarmony / HarmonyOS NEXT** 平台的完整技术调研结论、架构适配方案与分阶段实施路线图。

---

## 1. 核心调研结论总览

> [!IMPORTANT]
> **两大关键工程前提**：
> 1. **不可直接复用 Android `.so` 二进制**：Android 原生库基于 **Bionic libc**（`aarch64-linux-android`），而 OpenHarmony 基于 **musl libc**（`ld-musl-aarch64.so.1` / `aarch64-linux-ohos`），必须使用 OpenHarmony NDK（`ohos.toolchain.cmake`）独立交叉编译全部 3 类原生动态库。
> 2. **必须做双引擎预编译宏隔离**：本仓库 CI（GameCI）同时运行国际版 Unity `2022.3.61f1`，其中**不存在** `RuntimePlatform.OpenHarmony`、`BuildTarget.OpenHarmony` 及 `PlayerSettings.OpenHarmony`。所有新增 OpenHarmony 枚举与编辑器 API 引用必须包裹在 `UNITY_OPENHARMONY` 或 `TUANJIE_1_0_OR_NEWER` 宏内，确保国际版 Unity 零编译回归。

| 维度 | OpenHarmony 平台实况（基于团结引擎 1.x / OpenHarmony 5.0+ 核查） | 对本项目的适配影响 |
| :--- | :--- | :--- |
| **宿主引擎与宏** | 团结引擎（Tuanjie 1.0–1.10+）原生提供 `BuildTarget.OpenHarmony = 48`、`BuildTargetGroup.OpenHarmony = 37`、`NamedBuildTarget.OpenHarmony`、`RuntimePlatform.OpenHarmony`；编辑器与各端常驻宏 `TUANJIE_1_0_OR_NEWER`，目标端宏 `UNITY_OPENHARMONY` | 运行时用 `#if UNITY_OPENHARMONY \|\| TUANJIE_1_0_OR_NEWER` 访问 `RuntimePlatform.OpenHarmony`；编辑器用 `#if TUANJIE_1_0_OR_NEWER \|\| UNITY_OPENHARMONY` 隔离构建 API |
| **脚本后端** | **仅支持 IL2CPP**（引擎构建层已禁用 Mono） | P/Invoke 由 `libil2cpp.so` + 引擎 `FindPluginExecutable` 解析，自动补全 `lib` 前缀与 `.so` 后缀 |
| **CPU 架构（ABI）** | `arm64-v8a`（商用鸿蒙 NEXT 手机/平板及 Apple Silicon 模拟器，64 位 NEON）、`x86_64`（PC 端 DevEco 模拟器，SSE4.1）、`armeabi-v7a`（旧 32 位开发板） | 首期推荐提供 **`arm64-v8a`（NEON）+ `x86_64`（SSE4.1）**；`astcenc_api.cs` 需按 `RuntimeInformation.ProcessArchitecture` 分发，不能仅靠 `IntPtr.Size == 8` |
| **图形渲染 API** | **Vulkan**（`kGfxRendererVulkan`）与 **OpenGL ES 3.x**（`kGfxRendererOpenGLES3x`，EGL + GLES 3.2） | 与 Android 图形栈高度同构；`IUnityGraphics` 与 `IUnityGraphicsVulkan` 在团结引擎 `OpenHarmonyGfxDeviceVK` 中均已完整实现 |
| **GPU 硬件特征** | 商用主力为华为麒麟 + **Maleoon 910 / 920** 自研 GPU（非 Adreno / Mali） | 通用移动端 Vulkan/GLES3 Compute 管线可直接启用；原锁定骁龙 Adreno 750 驱动指纹的 3 处微特化保持原锁定，避免跨 GPU 假设风险 |
| **真机调试与沙箱** | 使用 `hdc` 工具链；默认 Ability 名为 **`TuanjiePlayerAbility`**；商用未 root 真机无 `/sdcard` 且禁止 `hdc file send` 直写应用 `el2` 沙箱 | E2E 与内置基准走 `Resources` + `hilog`；21 资产验收工具链采用 `hdc fport/rport` 本地回环 HTTP 传输数据，无需 root 即可跑通全套真机验收 |

```mermaid
flowchart TD
    subgraph App["Runtime ASTC Encoder Public API (Encoder.cs)"]
        API["Compress / CompressToTexture / Encode / CompressRawPixels"]
    end

    subgraph PlatformGate["Cross-Engine Platform Gate (AstcPlatform.cs)"]
        Gate["IsMobileRuntime: Android || OpenHarmony (guarded by TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY)"]
    end

    subgraph GPU["GPU Compute Backend (Vulkan & OpenGL ES 3.2)"]
        CS["Compute Shaders (4x4..12x12 LDR/HDR & MipAtlas)"]
        VKCopy["Vulkan: Whole-Subresource Direct CopyTexture"]
        GLCopy["GLES3: Aligned CopyTexture + libastc-gles-mip-tail.so"]
        Timer["Benchmark Timer: libastc-gpu-timestamp.so (VkQueryPool / GL_EXT_disjoint_timer_query)"]
    end

    subgraph CPU["Native CPU Backend (ARM astc-encoder 5.7.1, musl libc)"]
        Dispatch["ProcessArchitecture Dispatch (astcenc_api.cs)"]
        ARM64["arm64-v8a: libastcenc-neon-shared.so (NEON)"]
        X64["x86_64: libastcenc-sse4.1-shared.so (SSE4.1 Emulator)"]
    end

    API --> Gate
    Gate --> CS
    CS --> VKCopy
    CS --> GLCopy
    CS -.-> Timer
    API --> Dispatch
    Dispatch --> ARM64
    Dispatch --> X64
```

---

## 2. 模块级详细适配分析

### 2.1 CPU 原生库交叉编译与 P/Invoke 绑定

1. **`ThirdParty/astc-encoder`（v5.7.1）对 OpenHarmony musl 工具链的兼容性**
   - 核查 [`ThirdParty/astc-encoder/CMakeLists.txt`](../ThirdParty/astc-encoder/CMakeLists.txt) 与 [`cmake_core.cmake`](../ThirdParty/astc-encoder/Source/cmake_core.cmake)：在 `-DASTCENC_CLI=OFF -DASTCENC_SHAREDLIB=ON` 配置下，核心编码库仅依赖标准 C++14、`<atomic>` 与 POSIX `posix_memalign`，**无需修改子模块任何源码**即可通过 OpenHarmony NDK 的 `ohos.toolchain.cmake` 编译。
   - 关键 CMake 参数：
     - `-DCMAKE_TOOLCHAIN_FILE="$OHOS_SDK_NATIVE/build/cmake/ohos.toolchain.cmake"`
     - `-DOHOS_PLATFORM=OHOS`
     - `-DOHOS_STL=c++_static`（静态链接 C++ 运行时，避免与引擎打包的 `libc++_shared.so` 发生符号版本冲突）
     - `-DCMAKE_SHARED_LINKER_FLAGS="-Wl,-z,max-page-size=16384"`（保持 16 KB 页对齐良好实践）
     - `arm64-v8a`：`-DOHOS_ARCH=arm64-v8a -DASTCENC_ISA_NEON=ON` -> 产出 `libastcenc-neon-shared.so`
     - `x86_64`：`-DOHOS_ARCH=x86_64 -DASTCENC_ISA_SSE41=ON` -> 产出 `libastcenc-sse4.1-shared.so`
     - （可选 `armeabi-v7a`）：`-DOHOS_ARCH=armeabi-v7a -DASTCENC_ISA_NONE=ON` -> 产出 `libastcenc-none-shared.so`

2. **`astcenc_api.cs` P/Invoke 架构分发修正**
   - 现有 [`astcenc_api.cs`](../Assets/ASTC%20Encoder/Runtime/NativeAPI/astcenc_api.cs#L8-L322) 的 `#if UNITY_ANDROID && !UNITY_EDITOR` 分支通过 `IntPtr.Size == 8` 区分 `libastcenc-neon-shared` 与 `libastcenc-none-shared`。
   - 在 OpenHarmony 平台，`arm64-v8a` 真机与 `x86_64` PC 模拟器的 `IntPtr.Size` **同为 `8`**，若直接复用 `UNITY_ANDROID` 分支会导致 `x86_64` 模拟器去加载 ARM64 的 `libastcenc-neon-shared` 而抛出 `DllNotFoundException`。
   - **适配方案**：新增 `#elif UNITY_OPENHARMONY && !UNITY_EDITOR` 分支，使用 `RuntimeInformation.ProcessArchitecture` 在静态初始化时一次性锁定路由：
     - `Architecture.Arm64` -> `libastcenc-neon-shared`
     - `Architecture.X64` -> `libastcenc-sse4.1-shared`
     - 其他（如 32 位 `Architecture.Arm`）-> `libastcenc-none-shared`

3. **Unity `PluginImporter` 目录与 `.meta` 规范**
   - 目录布局：
     - `Assets/ASTC Encoder/Plugins/OpenHarmony/arm64-v8a/`
     - `Assets/ASTC Encoder/Plugins/OpenHarmony/x86_64/`
   - **显式 `.meta` 配置必要性**：团结引擎 `PluginImporter.cpp` 仅对根目录 `Assets/Plugins/OpenHarmony` 自动识别平台，而本包位于 `Assets/ASTC Encoder/Plugins/...`（且支持 UPM `Packages/com.aperture.astcenc/...` 安装），因此必须提交显式 `.meta` 文件：
     - `platformData` 中配置 `OpenHarmony: OpenHarmony` 为 `enabled: 1`、`CPU: ARM64`（或 `X86_64`）、`OpenHarmonySharedLibraryType: Executable`，其余平台全部 `enabled: 0`。
     - 同步检查现有 `Plugins/Android/**`、`Plugins/x64/**`、`Plugins/Mac/**`、`Plugins/iOS/**` 的 `.meta`，确保 `Any` 为 `enabled: 0` 且不会在 OpenHarmony 构建时被误收集，防止非 OHOS `.so` 混入 `.hap` 的 `entry/libs/`。
   - **跨引擎 `.meta` 兼容性**：国际版 Unity 的 `PluginImporter` 将 `platformData` 反序列化为字符串键值字典，未注册的 `OpenHarmony` 平台条目会被安全忽略，不影响国际版 Unity 导入。
   - **Git LFS**：[`.gitattributes`](../.gitattributes#L57) 已配置 `*.so filter=lfs diff=lfs merge=lfs`，新 `.so` 自动受 LFS 管理。

---

### 2.2 GPU 原生图形辅助插件移植（GLES Mip Tail & GPU Timestamp）

核查 [`AstcGlesMipTail.cpp`](../Native/Android/AstcGlesMipTail.cpp) 与 [`AstcGpuTimestamp.cpp`](../Native/Android/AstcGpuTimestamp.cpp)：
- **零 Android 私有 API 依赖**：两份源码仅使用标准 `<EGL/egl.h>`、`<GLES3/gl32.h>`、`<GLES2/gl2ext.h>` 以及 Unity 插件头文件 `"IUnityGraphics.h"`、`"IUnityGraphicsVulkan.h"`。
- **OpenHarmony NDK Sysroot 完备性**：OpenHarmony NDK `native/sysroot/usr/lib/{aarch64,x86_64}-linux-ohos/` 原生内置 `libEGL.so` 与 `libGLESv3.so`（Vulkan 函数则通过 `IUnityGraphicsVulkan::Instance().getInstanceProcAddr` 动态加载，无需链接 `libvulkan.so`）。
- **构建规划**：
  - 复用 `Native/Android/` 源码，通过新增构建脚本 `Native/OpenHarmony/Build-OpenHarmonyPlugins.ps1` 与 `.github/scripts/build-openharmony-plugins.sh` 调用 OpenHarmony NDK `clang++`（`--target=aarch64-linux-ohos` / `--target=x86_64-linux-ohos` + `--sysroot`）编译产出：
    - `Plugins/OpenHarmony/<abi>/libastc-gles-mip-tail.so`
    - `Plugins/OpenHarmony/<abi>/libastc-gpu-timestamp.so`

---

### 2.3 GPU Compute 后端 40+ 处 `RuntimePlatform.Android` 门控分类治理

对 [`Assets/ASTC Encoder/Runtime/Gpu/`](../Assets/ASTC%20Encoder/Runtime/Gpu) 全量检索后，所有 `Application.platform == RuntimePlatform.Android` 检查严格划分为以下三类：

> [!WARNING]
> 若漏改**类别 A** 中的 `RequiresAlignedDirectCopy`，在 OpenHarmony OpenGL ES 3 下对带 Mipmap 或非块对齐尺寸纹理调用 `CompressToTexture` 时，会跳过块对齐检查与 `AstcGlesMipTailTransfer`，直接触发 Unity `CopyTexture` 越界报错或 Mip Tail 黑块！

#### 新增内部统一平台辅助属性 `AstcPlatform.cs`
```csharp
internal static class AstcPlatform
{
    internal static bool IsMobileVulkanOrGlesPlatform
    {
        get
        {
            RuntimePlatform p = Application.platform;
            if (p == RuntimePlatform.Android)
                return true;
#if UNITY_OPENHARMONY || TUANJIE_1_0_OR_NEWER
            if (p == RuntimePlatform.OpenHarmony)
                return true;
#endif
            return false;
        }
    }
}
```

#### 三类门控处置清单

| 类别 | 涉及文件与位置 | 代码职责 | OpenHarmony 适配策略 |
| :--- | :--- | :--- | :--- |
| **类别 A：正确性与原生辅助插件门控（必改）** | [`AstcGpuBackend.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuBackend.cs#L314) (`RequiresAlignedDirectCopy`)、[`AstcGlesMipTailTransfer.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGlesMipTailTransfer.cs#L46)、[`AstcGlesFenceTicket.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGlesFenceTicket.cs#L28)、[`AstcGpuTimestamp.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuTimestamp.cs#L51) | 控制非块对齐 Mip 直拷约束、GLES3 Mip Tail 原生桥接插件、GLES3 异步围栏、Vulkan/GLES3 硬件时间戳插件 | 全部切换至 `AstcPlatform.IsMobileVulkanOrGlesPlatform`（保持 `IntPtr.Size == 8` 与 `Vulkan`/`OpenGLES3` 检查） |
| **类别 B：通用移动端 Vulkan / GLES3 Compute 快速管线（必改 + 真机审计）** | [`AstcGpuBackend.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuBackend.cs#L537)（4x4 Normal/Linear/Mip2x2）、[`AstcGpuAlphaEndpoint4x4.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuAlphaEndpoint4x4.cs#L20)、[`AstcGpuAlphaFour.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuAlphaFour.cs#L29)、[`AstcGpuAlphaMediumIndirect.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuAlphaMediumIndirect.cs#L176)、[`AstcGpuFastGradient4x4.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuFastGradient4x4.cs#L43)、[`AstcGpuGeneratedFourTrials.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuGeneratedFourTrials.cs#L24)、[`AstcGpuGradientFour.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuGradientFour.cs#L21)、[`AstcGpuHdrFastCaller.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuHdrFastCaller.cs#L68)、[`AstcGpuHdrFastMipAtlas.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuHdrFastMipAtlas.cs#L33)、[`AstcGpuHdrFourTiers.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuHdrFourTiers.cs#L30)、[`AstcGpuHdrLightmap4x4.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuHdrLightmap4x4.cs#L62)、[`AstcGpuHdrMediumAtlas.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuHdrMediumAtlas.cs#L30)、[`AstcGpuHdrMediumStrip.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuHdrMediumStrip.cs#L39)、[`AstcGpuLdrFastMipAtlas.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuLdrFastMipAtlas.cs#L48)、[`AstcGpuLinearFastMipAtlas.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuLinearFastMipAtlas.cs#L42)、[`AstcGpuNaturalGeneratedMips.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuNaturalGeneratedMips.cs#L74)、[`AstcGpuNaturalThorough4x4.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuNaturalThorough4x4.cs#L33)、[`AstcGpuNormal4x4.Terminal.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuNormal4x4.Terminal.cs#L23)、[`AstcGpuOrmFour.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuOrmFour.cs#L23)、[`AstcGpuOrmWeathered4x4.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuOrmWeathered4x4.cs#L77) | 针对移动端 Vulkan/GLES3 设计的 4x4 专用压缩与全 Mip Atlas 快速通道（使用标准整数 UAV 与 `groupshared`） | 切换至 `AstcPlatform.IsMobileVulkanOrGlesPlatform`，并在麒麟 Maleoon GPU 真机上跑 21 资产 PSNR 验收确认无驱动差异 |
| **类别 C：特定骁龙驱动指纹微特化（保持不变）** | [`AstcGpuBackend.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuBackend.cs#L983) (`CanBatchHdrMipPair`)、[`AstcGpuHdrCommandLocal.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuHdrCommandLocal.cs#L41) (`SupportsGuardedMediumEnvironment`)、[`AstcGpuUiPaletteThoroughLocal.cs`](../Assets/ASTC%20Encoder/Runtime/Gpu/AstcGpuUiPaletteThoroughLocal.cs#L32) | 依赖 `Xiaomi 23127PN0CC`（Adreno `512.762.30`）特定硬件 FP16 UAV 向零舍入等已验证驱动特性的专属分支 | **维持原设备与驱动指纹锁定**；OpenHarmony 自动走其标准可移植回退分支，确保数值 100% 安全 |

---

### 2.4 编辑器变体裁剪与命令行构建脚本适配

1. **Compute Shader 变体裁剪器（[`AstcComputeShaderStripper.cs`](../Assets/ASTC%20Encoder/Editor/AstcComputeShaderStripper.cs) & [`AstcStrippingSettingsWindow.cs`](../Assets/ASTC%20Encoder/Editor/AstcStrippingSettingsWindow.cs)）**
   - 团结引擎 `NamedBuildTarget.FromBuildTargetGroup(BuildTargetGroup.OpenHarmony)` 原生返回 `NamedBuildTarget.OpenHarmony`，且 Shader 编译平台同样为 `Vulkan` 与 `GLES3Plus`，因此现有 `ASTC_STRIP_4X4`~`ASTC_STRIP_12X12`、`ASTC_STRIP_HDR`、`ASTC_STRIP_FAST/MED/FULL` 变体裁剪逻辑与设置窗口对 OpenHarmony **天然兼容**。
   - 仅需将 [`AstcComputeShaderStripper.cs`](../Assets/ASTC%20Encoder/Editor/AstcComputeShaderStripper.cs#L58) 中 `if (group == BuildTargetGroup.Android)` 扩展为同时覆盖 `#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY` 下的 `BuildTargetGroup.OpenHarmony`，使 `-astcAcceptanceBlock` 单块裁剪同样支持 OpenHarmony 验收构建。

2. **命令行与菜单构建入口（[`CIBuildScript.cs`](../Assets/Editor/CIBuildScript.cs)）**
   - 在 `#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY` 宏保护下扩展：
     - 新增编辑器菜单：`Build/CI/OpenHarmony (ARM64 IL2CPP HAP)` 与 `Build/CI/OpenHarmony (Export DevEco Project)`。
     - `TryParseBuildTarget`：支持 `-buildTarget OpenHarmony` / `ohos`。
     - `ConfigurePlatformSettings`：配置 `BuildTargetGroup.OpenHarmony` 为 `ScriptingImplementation.IL2CPP`，默认 `PlayerSettings.OpenHarmony.targetArchitectures = OpenHarmonyArchitecture.ARM64`（支持命令行参数 `-ohosArch arm64|x86_64|all` 及 `-exportProject` 切换 `EditorUserBuildSettings.exportAsOpenHarmonyProject`）。
     - `NormalizeOutputPath` & `EnsureParentDirectory`：直接构建模式下输出路径自动补齐 `.hap`（团结引擎在不勾选自定义 Keystore 时会使用内置开发证书签名产出可直接 `hdc install` 的 `.hap`）；导出工程模式下创建目标目录。
     - 放开 `ExecuteBuild` 中 `astcAcceptance` 仅限 `BuildTarget.Android` 的校验，允许 `BuildTarget.OpenHarmony`。

---

### 2.5 CI/CD 自动化构建、UPM 发布与 `hdc` 真机/模拟器验收体系

1. **GitHub Actions 原生插件免登录交叉编译（[`build-native-plugins.yml`](../.github/workflows/build-native-plugins.yml)）**
   - 在 `ubuntu-latest` 新增 `build-openharmony` 矩阵任务（`arm64-v8a`、`x86_64`），采用开源社区维护且直连 OpenHarmony 官方公开镜像的 `openharmony-rs/setup-ohos-sdk@v1`（指定 `version: '5.0.0'` API 12，`components: 'native'`，`cache: true`，**无需华为开发者账号登录**）：
     - 编译并 `llvm-strip --strip-unneeded`：`libastcenc-neon-shared.so` / `libastcenc-sse4.1-shared.so`、`libastc-gles-mip-tail.so`、`libastc-gpu-timestamp.so`。
   - 更新 `package-plugins` 任务与 [`verify-native-plugins.sh`](../.github/scripts/verify-native-plugins.sh)：
     - 校验 ELF 机器架构（`ARM aarch64` / `x86-64`）、导出符号表（8 个 `astcenc_*` C API + `UnityPluginLoad` 等）以及 `readelf -d` 动态依赖（确认无 Android `liblog.so` / Bionic 专有符号依赖）。
   - **UPM 打包自动继承**：[`release-package.yml`](../.github/workflows/release-package.yml) 直接归档 `Assets/ASTC Encoder/` 全目录，新增的 `Plugins/OpenHarmony/` 会自动随 `.tgz` 与 `.zip` 发布包分发。

2. **真机与模拟器测试方案（适配未 root 商用 HarmonyOS NEXT 真机）**

> [!TIP]
> **商用 HarmonyOS NEXT 真机沙箱限制与突破方案**：
> 未 root 的商用华为鸿蒙 NEXT 手机不存在 `/sdcard`，且 `hdc file send/recv` 无法直接读写应用私有沙箱 `/data/app/el2/100/base/<bundle>/...`，但原生支持 `hdc shell hilog` 与 `hdc fport` / `hdc rport` 端口转发！

   - **E2E 冒烟测试（[`AstcE2ESmokeRunner.cs`](../Assets/Scripts/AstcE2ESmokeRunner.cs)）与独立基准套件（[`AstcPlayerBenchmarkRunner.cs`](../Assets/Scripts/AstcPlayerBenchmarkRunner.cs)）**：
     - 将 [`AstcPlayerBenchmarkRunner.cs`](../Assets/Scripts/AstcPlayerBenchmarkRunner.cs#L155) 中的 `Application.platform == RuntimePlatform.Android` 扩展为同时支持 OpenHarmony。
     - 测试纹理来自包内 `Resources/`，测试结果通过 `Debug.Log` 输出至 `hilog`。
     - 新增自动化执行脚本 `.github/scripts/run-openharmony-e2e.ps1`：
       1. `hdc -t <utid> install -r build/OpenHarmony/ASTCEncoder.hap`
       2. `hdc -t <utid> shell hilog -r`
       3. `hdc -t <utid> shell "aa start -a TuanjiePlayerAbility -b <bundleName>"`（注意团结引擎默认 Ability 为 `TuanjiePlayerAbility`）
       4. 轮询 `hdc -t <utid> shell "hilog -x -T Tuanjie"` 捕获 `ASTC_E2E_PASSED` / `ASTC_E2E_FAILED` 或 Benchmark JSON。
   - **21 资产全块尺寸（4x4~12x12 LDR/HDR）质量与耗时验收（[`AstcAcceptancePlayer.cs`](../Assets/Scripts/AstcAcceptancePlayer.cs)、[`AstcStandardPlayer.cs`](../Assets/Scripts/AstcStandardPlayer.cs) 等）**：
     - 将顶层条件编译 `#if UNITY_ANDROID && !UNITY_EDITOR && ASTC_GPU_ACCEPTANCE` 扩展为 `#if (UNITY_ANDROID || UNITY_OPENHARMONY) && !UNITY_EDITOR && ASTC_GPU_ACCEPTANCE`（以及 [`Sample.cs`](../Assets/Scripts/Sample.cs#L20)）。
     - 新增 `hdc rport tcp:18765 tcp:18765` 本地回环 HTTP 文件交换支持（当本地沙箱文件不存在时，Player 自动从 `http://127.0.0.1:18765/` 拉取 `case.json` + `input.rgba` 并将输出压缩块与 `summary.json` POST 回宿主机脚本），无需 root 即可在商用麒麟 Maleoon 真机上复刻与 Android 完全一致的 21 资产 PSNR + 硬件时间戳审计矩阵！

---

## 3. 麒麟 Maleoon GPU 重点风险清单与缓解措施

| 风险项 | 触发场景 | 预期现象 | 验证与缓解措施 |
| :--- | :--- | :--- | :--- |
| **Maleoon SPIR-V / ESSL Compute 编译兼容性** | 复杂多阶段 Shader（4x4 HDR Thorough、`10x10`/`12x12` 大块搜索、`groupshared` 归约） | 首次加载变体卡顿、个别 Kernel `FindKernel` 失败或数值偏差 | 通过 `PreloadGpu` 实测各块尺寸编译耗时；跑 21 资产 PSNR 对比 CPU `astc-encoder` 黄金参考，若特定快速 Kernel 在 Maleoon 存在驱动 bug，按 `SystemInfo.graphicsDeviceVendor` / `graphicsDeviceName` 做精准降级 |
| **非块对齐 Mip 直拷行为差异** | `5x5`/`6x6`/`8x8`/`10x10`/`12x12` 或 `2x2`/`1x1` Mip Tail 的 `CopyTexture` | Vulkan 驱动对压缩纹理区域/子资源拷贝宽高处理异常，或 GLES3 `glCopyImageSubData` 报错 | 用 [`AstcStandardMipCopyProbe.cs`](../Assets/Scripts/AstcStandardMipCopyProbe.cs) 在 Vulkan 与 GLES3 下逐级探测全 Mip 链；`AstcGlesMipTail.cpp` 已内置 `CopyThroughGpuScratch` -> `CopyThroughStaging` -> `glCompressedTexSubImage2D` PBO 三级自动回退 |
| **GPU 硬件时间戳扩展支持度** | Maleoon OpenGL ES 驱动可能未暴露 `GL_EXT_disjoint_timer_query` | `AstcGpuTimestamp` 在 GLES3 下返回 `Unsupported (-1)` | `AstcGpuTimestamp.cpp` 已动态检测扩展与 `timestampValidBits`；基准脚本在硬件时间戳不可用时自动回退至 `AstcGlesFenceTicket` / `AsyncGPUReadback` 完成边界计时 |
| **HAP 签名在真机上的安装校验** | 商用 HarmonyOS NEXT 真机要求含设备 UDID 的调试 Profile（`.p7b`）签名，内置通用自签证书仅能在模拟器/开源开发板安装 | 商用真机 `hdc install` 报签名校验错误（`9568289` 等） | `CIBuildScript` 同时支持：① 导出 DevEco 工程（使用 DevEco Studio 一键自动申请真机调试签名）与 ② 通过命令行环境变量传入真机调试 `.p12`/`.p7b`/`.cer` 直接打出已签名 `.hap` |

---

## 4. 分阶段实施路线图（Roadmap）

### Phase 1：OpenHarmony 原生插件构建体系与 CI 落地
- 新增跨平台构建脚本 `.github/scripts/build-openharmony-plugins.sh` 与 Windows 本地构建脚本 `Native/OpenHarmony/Build-OpenHarmonyPlugins.ps1`，支持一键交叉编译 `arm64-v8a` 与 `x86_64` 下的：
  - `libastcenc-neon-shared.so` / `libastcenc-sse4.1-shared.so`
  - `libastc-gles-mip-tail.so`
  - `libastc-gpu-timestamp.so`
- 生成并提交 `Assets/ASTC Encoder/Plugins/OpenHarmony/` 目录结构与全部 `.meta` 文件，核查现有其他平台 `.meta` 隔离设置。
- 扩展 [`build-native-plugins.yml`](../.github/workflows/build-native-plugins.yml) 与 [`verify-native-plugins.sh`](../.github/scripts/verify-native-plugins.sh)，打通云端自动编译、ELF 符号校验与二进制回写。

### Phase 2：CPU 后端 P/Invoke 与双引擎宏隔离适配
- 在 [`astcenc_api.cs`](../Assets/ASTC%20Encoder/Runtime/NativeAPI/astcenc_api.cs) 新增 `#elif UNITY_OPENHARMONY && !UNITY_EDITOR` 分支，按 `RuntimeInformation.ProcessArchitecture` 路由 `Arm64`（NEON）与 `X64`（SSE4.1）。
- 验证所有 C# 程序集在**团结引擎（OpenHarmony / Android / Windows）**与**国际版 Unity `2022.3.61f1`** 下均零警告、零错误编译通过。

### Phase 3：GPU 后端门控重构与编辑器裁剪/构建脚本扩展
- 新增 `Assets/ASTC Encoder/Runtime/AstcPlatform.cs`，完成类别 A（4 处）与类别 B（约 25 处）移动端 Vulkan/GLES3 门控统一迁移，保留类别 C（3 处骁龙驱动指纹特化）不动。
- 扩展 [`AstcComputeShaderStripper.cs`](../Assets/ASTC%20Encoder/Editor/AstcComputeShaderStripper.cs) 与 [`CIBuildScript.cs`](../Assets/Editor/CIBuildScript.cs)，支持团结引擎命令行与菜单构建 OpenHarmony `.hap` 及导出 DevEco 工程。

### Phase 4：`hdc` 自动化测试、模拟器冒烟与真机质量/性能验收
- 适配 [`AstcE2ESmokeRunner.cs`](../Assets/Scripts/AstcE2ESmokeRunner.cs)、[`AstcPlayerBenchmarkRunner.cs`](../Assets/Scripts/AstcPlayerBenchmarkRunner.cs) 及 Acceptance 测试组件（支持 `UNITY_OPENHARMONY` + `hdc rport` 回环 HTTP 数据收发）。
- 新增 `.github/scripts/build-openharmony-acceptance.ps1` 与 `.github/scripts/run-openharmony-e2e.ps1`。
- 在 OpenHarmony 模拟器 / 鸿蒙真机（Vulkan & OpenGL ES 3.2）上执行 E2E 冒烟与 21 资产 `4x4`~`12x12` LDR/HDR 验收与性能基准采集。

### Phase 5：文档、示例与 UPM 包发布准备
- 更新 [`README.md`](../README.md)、[`README_CN.md`](../README_CN.md)、[`docs/Architecture.md`](Architecture.md)、[`docs/CI_E2E_GUIDE.md`](CI_E2E_GUIDE.md)、[`Assets/ASTC Encoder/package.json`](../Assets/ASTC%20Encoder/package.json) 与 [`CHANGELOG.md`](../Assets/ASTC%20Encoder/CHANGELOG.md)，补充 OpenHarmony 平台支持矩阵、团结引擎最低推荐版本、DevEco 签名注意事项与实测性能数据。

---

## 5. 待确认决策项

在开始执行代码改动前，请确认以下 3 个细节：
1. **目标 CPU 架构范围**：首期预编译插件采用 **`arm64-v8a`（真机必选）+ `x86_64`（PC 模拟器必选）** 是否满足需求？（是否需要额外包含 32 位开源开发板的 `armeabi-v7a`？）
2. **本地工具链与测试设备**：本地是否已安装带 OpenHarmony 模块的**团结引擎编辑器 / OpenHarmony SDK** 以及可用于实测的 **HarmonyOS NEXT 真机或 DevEco 模拟器**？（若本地暂未安装 OHOS NDK，原生 `.so` 可先由脚本通过公开 OHOS SDK 或 GitHub Actions 编译产出。）
3. **推进节奏**：确认方案后，是否直接从 **Phase 1 ~ Phase 3** 开始在新工作区 `Runtime-ASTC-Encoder-For-Unity-feature-openharmony-support` 中落地代码与构建脚本？

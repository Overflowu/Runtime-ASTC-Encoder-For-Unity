# 多平台 Unity 构建与端到端测试指南（GitHub Actions + GameCI）

本项目在 `master` 与 `develop` 分支配置了基于 **GitHub Actions + GameCI** 的自动化测试与多平台端到端构建流水线（[`.github/workflows/unity-multiplatform-e2e.yml`](../.github/workflows/unity-multiplatform-e2e.yml)），覆盖：

| 阶段 / 平台 | 运行环境 | 验证内容 |
| :--- | :--- | :--- |
| **Native Plugins & Linux `.so` Build** | `ubuntu-latest` | 校验 Git LFS 全部预编译原生库（含 Windows AVX2/SSE4.1、macOS Universal、iOS、Android、OpenHarmony musl）完整性、架构与导出符号；从 `ThirdParty/astc-encoder` 子模块编译并校验 Linux x86_64 `libastcenc-sse4.1-shared.so` |
| **Unity Test Runner (EditMode)** | `ubuntu-latest` (GameCI) | 运行 `Aperture.Astcenc.Tests` 黄金验证套件（ASTC/KTX 容器、磁盘缓存、队列调度、CPU 压缩/解压缩精度、WebGL 2.0 / WebGPU 裁剪与软解回退） |
| **Linux x64 Standalone** | `ubuntu-latest` | 构建 Linux Player 并以 `-batchmode -nographics -astc-e2e` 实际运行端到端压缩测试 |
| **Windows x64 Standalone** | `ubuntu-latest` 构建 → `windows-latest` 运行 | 跨平台构建 `.exe`，在真实 Windows Runner 上加载 AVX2/SSE4.1 DLL 执行端到端压缩测试 |
| **macOS Universal Standalone** | `ubuntu-latest` 构建 → `macos-latest` 运行 | 跨平台构建 `.app`，在真实 Apple Silicon macOS Runner 上加载通用二进制 `libastcenc-shared.dylib` 执行端到端压缩测试 |
| **Android ARM64 (IL2CPP)** | `ubuntu-latest` 构建 → `ubuntu-latest` 模拟器运行 | 构建 ARM64 `.apk`，校验 `lib/arm64-v8a/libastcenc-neon-shared.so` 打包，并在 Android Emulator 上安装启动校验 `adb logcat` 输出 `ASTC_E2E_PASSED` |
| **iOS ARM64 (IL2CPP)** | `ubuntu-latest` 导出 → `macos-latest` Xcode 编译 | 导出 Xcode 工程，并在 macOS Runner 上执行无签名 `xcodebuild -sdk iphoneos build`，验证 IL2CPP 编译与静态库 `libastcenc-neon-static.a` 链接 |
| **WebGL 2.0 (IL2CPP + WASM SIMD128)** | `ubuntu-latest` 构建 → Headless Chromium 运行 | 构建 WebGL 2.0 Player 并通过 Playwright Headless Chromium（`.github/scripts/run-web-e2e.mjs`）验证 WebGL 2.0 Fragment+PBO GPU 与 WASM SIMD128 CPU 端到端冒烟测试 |

---

## 一、配置 Unity License Secrets

在 GitHub 仓库 **Settings → Secrets and variables → Actions** 中配置：

- **Unity Personal（个人免费版）**：
  - `UNITY_LICENSE`：`Unity_lic.ulf` 完整 XML 内容（注意新版 Unity Hub 需在 *Preferences → Licenses* 手动点击 *Add → Get a free personal license* 才会写入 `Unity_lic.ulf`，不要填入 `UnityEntitlementLicense.xml`）
  - `UNITY_EMAIL`：Unity 账号邮箱
  - `UNITY_PASSWORD`：Unity 账号密码
- **Unity Pro / Plus（序列号版）**：`UNITY_SERIAL` + `UNITY_EMAIL` + `UNITY_PASSWORD`

---

## 二、触发方式

- **手动触发（默认）**：为节省 CI 额度，本流水线不再随 `push` / `pull_request` 自动触发。开发完成需要验证时，在 GitHub 仓库 **Actions → Unity Multi-Platform Build & E2E Tests → Run workflow** 中选择目标分支手动触发，可自定义 `unity_version`（默认 `2022.3.61f1`）和 `run_android_emulator`。

---

## 三、OpenHarmony / HarmonyOS NEXT 原生插件构建与 `hdc` 真机/模拟器验收

OpenHarmony（基于 musl libc）要求独立交叉编译原生 `.so`，并需使用**团结引擎（Tuanjie 1.x，推荐 OpenHarmony API 12+）**构建 `.hap` 或导出 DevEco 工程：

1. **云端或本地交叉编译原生库（`arm64-v8a` + `x86_64`）**：
   - **GitHub Actions（免华为账号登录）**：手动运行 **Actions → Build Native ASTC Encoder Plugins**（勾选 `commit_binaries: true` 可自动回写 `Assets/ASTC Encoder/Plugins/OpenHarmony/` 及确定性 `.meta` 文件）。
   - **Windows 本地**：
     ```powershell
     .\Native\OpenHarmony\Build-OpenHarmonyPlugins.ps1 `
       -OhosSdkNative "<OHOS_SDK>\native" `
       -UnityPluginHeaders "<TuanjieEditor>\Data\PluginAPI"
     ```
   - **Linux / macOS 本地**：
     ```bash
     ./.github/scripts/build-openharmony-plugins.sh \
       --sdk-native "$OHOS_SDK_NATIVE" \
       --unity-headers "$UNITY_PLUGIN_HEADERS"
     ```

2. **使用团结引擎构建 `.hap` 或导出 DevEco 工程**：
   - **直接出包（模拟器 / 开源开发板，或通过环境变量传入真机签名）**：
     ```powershell
     Tuanjie.exe -batchmode -nographics -quit -projectPath . `
       -buildTarget OpenHarmony -ohosArch arm64 -enableE2ESmoke `
       -executeMethod Aperture.Astcenc.Editor.CIBuildScript.Build `
       -customBuildPath build/OpenHarmony/ASTCEncoder.hap
     ```
   - **导出 DevEco 工程（推荐用于商用未 root 鸿蒙 NEXT 真机自动签名）**：附加 `-exportProject -customBuildPath build/OpenHarmonyProject`，用 DevEco Studio 打开后配置自动签名安装。
   - 命令行真机签名也支持传入 `-ohosKeystoreName` / `-ohosKeystorePass` / `-ohosKeyaliasName` / `-ohosKeyaliasPass` / `-ohosProfile` / `-ohosCertificate`（或对应 `OHOS_KEYSTORE_PATH` 等环境变量）。

3. **通过 `hdc` 执行 E2E 冒烟与 21 资产标准验收**：
   - **E2E 冒烟 / 独立基准**：
     ```powershell
     .\.github\scripts\run-openharmony-e2e.ps1 -Hap build\OpenHarmony\ASTCEncoder.hap -BundleName com.DefaultCompany.ASTCEncoder
     ```
   - **21 资产质量与性能验收（无需 root，基于 `hdc rport` 回环 HTTP 传输）**：
     ```powershell
     .\.github\scripts\build-openharmony-acceptance.ps1 -Editor "<Tuanjie.exe>" -SparkCheckout "<SparkRepo>" -Stage "<StageDir>" -BenchmarkBlock 6x6
     .\.github\scripts\run-openharmony-standard.ps1 -Block 6x6 -Api vulkan,gles -Hap "<StageDir>\Evidence\astc-acceptance.hap" -Output "<OutDir>" -IncludeMips
     ```

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using UnityEditor;
using UnityEditor.Build;
using UnityEditor.Build.Reporting;
using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Editor
{
    /// <summary>
    /// Command-line and Editor build entry points for multi-platform CI builds (GameCI / Tuanjie batchmode).
    /// </summary>
    public static class CIBuildScript
    {
        private const string E2EDefineSymbol = "ASTC_CI_E2E";
        private const string BenchmarkDefineSymbol = "ASTC_CI_BENCHMARK";

        /// <summary>
        /// Main entry point invoked by GameCI (<c>buildMethod: Aperture.Astcenc.Editor.CIBuildScript.Build</c>)
        /// or via <c>Unity/Tuanjie -batchmode -quit -executeMethod Aperture.Astcenc.Editor.CIBuildScript.Build</c>.
        /// </summary>
        public static void Build()
        {
            Dictionary<string, string> args = ParseCommandLineArgs();

            string targetName = GetArg(args, "customBuildTarget", GetArg(args, "buildTarget", EditorUserBuildSettings.activeBuildTarget.ToString()));
            if (!TryParseBuildTarget(targetName, out BuildTarget buildTarget, out string impliedWebGraphicsApi))
            {
                Fail($"Unsupported buildTarget: '{targetName}'.");
                return;
            }

            string buildName = GetArg(args, "customBuildName", PlayerSettings.productName);
            string defaultDirName = !string.IsNullOrEmpty(impliedWebGraphicsApi) && string.Equals(impliedWebGraphicsApi, "WebGPU", StringComparison.OrdinalIgnoreCase)
                ? "WebGPU"
                : buildTarget.ToString();
            string outputPath = GetArg(args, "customBuildPath", Path.Combine("build", defaultDirName, buildName));
            string scriptingBackendArg = GetArg(args, "scriptingBackend", string.Empty);
            string webGraphicsApi = GetArg(args, "webGraphicsApi", impliedWebGraphicsApi);
            string webCompression = GetArg(args, "webCompression", string.Empty);
            bool? wasmSimd = args.ContainsKey("wasmSimd") ? HasFlag(args, "wasmSimd") : (bool?)null;
            bool enableE2ESmoke = HasFlag(args, "enableE2ESmoke");
            bool enableBenchmark = HasFlag(args, "enableBenchmark");
            bool isDevelopment = HasFlag(args, "development");
            bool astcAcceptance = HasFlag(args, "astcAcceptance");
            bool exportProject = HasFlag(args, "exportProject");
            string ohosArchArg = GetArg(args, "ohosArch", "arm64");

            ExecuteBuild(
                buildTarget,
                outputPath,
                buildName,
                scriptingBackendArg,
                enableE2ESmoke,
                isDevelopment,
                astcAcceptance,
                webGraphicsApi: webGraphicsApi,
                webCompression: webCompression,
                wasmSimd: wasmSimd,
                exportProject: exportProject,
                ohosArchArg: ohosArchArg,
                cliArgs: args,
                enableBenchmark: enableBenchmark);
        }

        /// <summary>
        /// Batchmode CLI entry point for pure WebGL 2.0 (OpenGLES3 + WASM SIMD128) builds:
        /// <c>-executeMethod Aperture.Astcenc.Editor.CIBuildScript.BuildWebGL2</c>.
        /// </summary>
        public static void BuildWebGL2()
        {
            Dictionary<string, string> args = ParseCommandLineArgs();
            string buildName = GetArg(args, "customBuildName", "ASTCEncoder");
            string outputPath = GetArg(args, "customBuildPath", Path.Combine("build", "WebGL", buildName));
            string webCompression = GetArg(args, "webCompression", "None");
            bool wasmSimd = !args.ContainsKey("wasmSimd") || HasFlag(args, "wasmSimd");
            bool enableE2ESmoke = !args.ContainsKey("enableE2ESmoke") || HasFlag(args, "enableE2ESmoke");
            bool isDevelopment = HasFlag(args, "development");

            ExecuteBuild(
                BuildTarget.WebGL,
                outputPath,
                buildName,
                "IL2CPP",
                enableE2ESmoke,
                isDevelopment,
                astcAcceptance: false,
                webGraphicsApi: "WebGL2",
                webCompression: webCompression,
                wasmSimd: wasmSimd);
        }

        /// <summary>
        /// Batchmode CLI entry point for Unity 6+ WebGPU builds:
        /// <c>-executeMethod Aperture.Astcenc.Editor.CIBuildScript.BuildWebGPU</c>.
        /// </summary>
        public static void BuildWebGPU()
        {
#if !UNITY_6000_0_OR_NEWER
            Fail("WebGPU builds require Unity 6000.0 or newer.");
#else
            Dictionary<string, string> args = ParseCommandLineArgs();
            string buildName = GetArg(args, "customBuildName", "ASTCEncoder");
            string outputPath = GetArg(args, "customBuildPath", Path.Combine("build", "WebGPU", buildName));
            string webCompression = GetArg(args, "webCompression", "None");
            bool wasmSimd = !args.ContainsKey("wasmSimd") || HasFlag(args, "wasmSimd");
            bool enableE2ESmoke = !args.ContainsKey("enableE2ESmoke") || HasFlag(args, "enableE2ESmoke");
            bool isDevelopment = HasFlag(args, "development");

            ExecuteBuild(
                BuildTarget.WebGL,
                outputPath,
                buildName,
                "IL2CPP",
                enableE2ESmoke,
                isDevelopment,
                astcAcceptance: false,
                webGraphicsApi: "WebGPU",
                webCompression: webCompression,
                wasmSimd: wasmSimd);
#endif
        }

        [MenuItem("Build/CI/Android (ARM64 IL2CPP)")]
        public static void BuildAndroidLocal()
        {
            ExecuteBuild(BuildTarget.Android, "build/Android/ASTCEncoder.apk", "ASTCEncoder", "IL2CPP", enableE2ESmoke: false, isDevelopment: false);
        }

#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
        [MenuItem("Build/CI/OpenHarmony (ARM64 IL2CPP HAP)")]
        public static void BuildOpenHarmonyLocal()
        {
            ExecuteBuild(BuildTarget.OpenHarmony, "build/OpenHarmony/ASTCEncoder.hap", "ASTCEncoder", "IL2CPP", enableE2ESmoke: false, isDevelopment: false, exportProject: false, ohosArchArg: "arm64");
        }

        [MenuItem("Build/CI/OpenHarmony (Export DevEco Project)")]
        public static void BuildOpenHarmonyExportProjectLocal()
        {
            ExecuteBuild(BuildTarget.OpenHarmony, "build/OpenHarmonyProject", "ASTCEncoder", "IL2CPP", enableE2ESmoke: false, isDevelopment: false, exportProject: true, ohosArchArg: "arm64");
        }
#endif

        [MenuItem("Build/CI/iOS (Xcode Project)")]
        public static void BuildiOSLocal()
        {
            ExecuteBuild(BuildTarget.iOS, "build/iOS", "ASTCEncoder", "IL2CPP", enableE2ESmoke: false, isDevelopment: false);
        }

        [MenuItem("Build/CI/Windows x64 (Mono)")]
        public static void BuildWindows64Local()
        {
            ExecuteBuild(BuildTarget.StandaloneWindows64, "build/StandaloneWindows64/ASTCEncoder.exe", "ASTCEncoder", "Mono", enableE2ESmoke: false, isDevelopment: false);
        }

        [MenuItem("Build/CI/macOS Universal (Mono)")]
        public static void BuildOSXLocal()
        {
            ExecuteBuild(BuildTarget.StandaloneOSX, "build/StandaloneOSX/ASTCEncoder.app", "ASTCEncoder", "Mono", enableE2ESmoke: false, isDevelopment: false);
        }

        [MenuItem("Build/CI/Linux x64 (Mono)")]
        public static void BuildLinux64Local()
        {
            ExecuteBuild(BuildTarget.StandaloneLinux64, "build/StandaloneLinux64/ASTCEncoder.x86_64", "ASTCEncoder", "Mono", enableE2ESmoke: false, isDevelopment: false);
        }

        [MenuItem("Build/CI/WebGL 2.0 (WASM)")]
        public static void BuildWebGL2Local()
        {
            ExecuteBuild(
                BuildTarget.WebGL,
                "build/WebGL/ASTCEncoder",
                "ASTCEncoder",
                "IL2CPP",
                enableE2ESmoke: false,
                isDevelopment: false,
                webGraphicsApi: "WebGL2",
                webCompression: "None",
                wasmSimd: true);
        }

#if UNITY_6000_0_OR_NEWER
        [MenuItem("Build/CI/WebGPU (Unity 6+)")]
        public static void BuildWebGPULocal()
        {
            ExecuteBuild(
                BuildTarget.WebGL,
                "build/WebGPU/ASTCEncoder",
                "ASTCEncoder",
                "IL2CPP",
                enableE2ESmoke: false,
                isDevelopment: false,
                webGraphicsApi: "WebGPU",
                webCompression: "None",
                wasmSimd: true);
        }
#endif

        private sealed class WebGLSettingsSnapshot
        {
            public bool UseDefaultGraphicsApis;
            public GraphicsDeviceType[] GraphicsApis;
            public WebGLCompressionFormat CompressionFormat;
            public string EmscriptenArgs;
#if UNITY_2023_2_OR_NEWER
            public bool Wasm2023;
#endif
        }

        private static void ExecuteBuild(
            BuildTarget buildTarget,
            string outputPath,
            string buildName,
            string scriptingBackendArg,
            bool enableE2ESmoke,
            bool isDevelopment,
            bool astcAcceptance = false,
            string webGraphicsApi = null,
            string webCompression = null,
            bool? wasmSimd = null,
            bool exportProject = false,
            string ohosArchArg = "arm64",
            Dictionary<string, string> cliArgs = null,
            bool enableBenchmark = false)
        {
            bool acceptanceSupported = buildTarget == BuildTarget.Android;
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
            acceptanceSupported |= buildTarget == BuildTarget.OpenHarmony;
#endif
            if (astcAcceptance && !acceptanceSupported)
            {
                Fail("GPU ASTC acceptance requires an Android or OpenHarmony Player.");
                return;
            }

            BuildTargetGroup targetGroup = BuildPipeline.GetBuildTargetGroup(buildTarget);
            string[] scenes = EditorBuildSettings.scenes
                .Where(s => s.enabled && !string.IsNullOrEmpty(s.path))
                .Select(s => s.path)
                .ToArray();

            if (scenes.Length == 0)
            {
                Fail("No enabled scenes found in EditorBuildSettings.");
                return;
            }

            bool originalAutoGraphics = PlayerSettings.GetUseDefaultGraphicsAPIs(buildTarget);
            GraphicsDeviceType[] originalGraphicsApis = PlayerSettings.GetGraphicsAPIs(buildTarget);
            string graphicsApiArg = GetArg(cliArgs, "graphicsApi", string.Empty);
            bool changedGraphicsApis = buildTarget != BuildTarget.WebGL && TryApplyGraphicsApiOverride(buildTarget, graphicsApiArg);
            WebGLSettingsSnapshot webSnapshot = null;

#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
            bool originalExportOhos = EditorUserBuildSettings.exportAsOpenHarmonyProject;
            bool originalOhosInternet = PlayerSettings.OpenHarmony.forceInternetPermission;
            string originalOhosBundleId = PlayerSettings.GetApplicationIdentifier(NamedBuildTarget.OpenHarmony);
            bool changedOhosBundleId = false;
            if (buildTarget == BuildTarget.OpenHarmony)
            {
                string ohosBundleName = GetArg(cliArgs, "ohosBundleName", string.Empty);
                if (!string.IsNullOrEmpty(ohosBundleName))
                {
                    PlayerSettings.SetApplicationIdentifier(NamedBuildTarget.OpenHarmony, ohosBundleName);
                    changedOhosBundleId = true;
                }
            }
#endif

            ConfigurePlatformSettings(buildTarget, targetGroup, scriptingBackendArg, exportProject, ohosArchArg, astcAcceptance || enableBenchmark, cliArgs);
            if (buildTarget == BuildTarget.WebGL)
            {
                webSnapshot = CaptureAndConfigureWebSettings(webGraphicsApi, webCompression, wasmSimd, enableE2ESmoke);
            }

            string[] originalDefines = GetScriptingDefines(targetGroup);
            bool modifiedDefines = false;
            if (enableE2ESmoke)
            {
                AddDefineSymbol(targetGroup, E2EDefineSymbol);
                modifiedDefines = true;
            }
            if (enableBenchmark)
            {
                AddDefineSymbol(targetGroup, BenchmarkDefineSymbol);
                modifiedDefines = true;
            }

            string locationPath = NormalizeOutputPath(buildTarget, outputPath, buildName, exportProject);
            EnsureParentDirectory(buildTarget, locationPath, exportProject);

            Debug.Log($"[CIBuildScript] Building target={buildTarget}, group={targetGroup}, backend={GetScriptingBackend(targetGroup)}, webApi={webGraphicsApi ?? "default"}, e2e={enableE2ESmoke}, benchmark={enableBenchmark}, exportProject={exportProject}, graphicsApi='{graphicsApiArg}', output='{locationPath}'");

            BuildPlayerOptions options = new BuildPlayerOptions
            {
                scenes = scenes,
                locationPathName = locationPath,
                target = buildTarget,
                targetGroup = targetGroup,
                options = isDevelopment ? BuildOptions.Development : BuildOptions.None,
                extraScriptingDefines = astcAcceptance ? new[] { "ASTC_GPU_ACCEPTANCE" } : Array.Empty<string>(),
            };

            try
            {
                BuildReport report = BuildPipeline.BuildPlayer(options);
                BuildSummary summary = report.summary;

                Debug.Log($"[CIBuildScript] Build finished: result={summary.result}, errors={summary.totalErrors}, warnings={summary.totalWarnings}, size={summary.totalSize} bytes, time={summary.totalTime}");

                if (summary.result != BuildResult.Succeeded)
                {
                    Fail($"Build failed for {buildTarget} with result {summary.result} ({summary.totalErrors} errors).");
                }
            }
            finally
            {
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
                AstcOpenHarmonyShaderCompat.RestoreIfNeeded();
#endif
                if (modifiedDefines)
                {
                    SetScriptingDefines(targetGroup, originalDefines);
                }
                if (webSnapshot != null)
                {
                    RestoreWebSettings(webSnapshot);
                }
                if (changedGraphicsApis)
                {
                    PlayerSettings.SetUseDefaultGraphicsAPIs(buildTarget, originalAutoGraphics);
                    if (!originalAutoGraphics && originalGraphicsApis != null && originalGraphicsApis.Length > 0)
                    {
                        PlayerSettings.SetGraphicsAPIs(buildTarget, originalGraphicsApis);
                    }
                }
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
                if (buildTarget == BuildTarget.OpenHarmony)
                {
                    EditorUserBuildSettings.exportAsOpenHarmonyProject = originalExportOhos;
                    PlayerSettings.OpenHarmony.forceInternetPermission = originalOhosInternet;
                    if (changedOhosBundleId)
                    {
                        PlayerSettings.SetApplicationIdentifier(NamedBuildTarget.OpenHarmony, originalOhosBundleId);
                    }
                }
#endif
            }
        }

        private static void ConfigurePlatformSettings(
            BuildTarget buildTarget,
            BuildTargetGroup targetGroup,
            string scriptingBackendArg,
            bool exportProject,
            string ohosArchArg,
            bool astcAcceptance,
            Dictionary<string, string> cliArgs)
        {
            if (string.Equals(scriptingBackendArg, "Mono", StringComparison.OrdinalIgnoreCase))
            {
                SetScriptingBackend(targetGroup, ScriptingImplementation.Mono2x);
            }
            else if (string.Equals(scriptingBackendArg, "IL2CPP", StringComparison.OrdinalIgnoreCase))
            {
                SetScriptingBackend(targetGroup, ScriptingImplementation.IL2CPP);
            }
            else if (buildTarget == BuildTarget.StandaloneWindows64 || buildTarget == BuildTarget.StandaloneOSX)
            {
#if UNITY_EDITOR_LINUX
                SetScriptingBackend(targetGroup, ScriptingImplementation.Mono2x);
#endif
            }

            switch (buildTarget)
            {
                case BuildTarget.Android:
                    SetScriptingBackend(BuildTargetGroup.Android, ScriptingImplementation.IL2CPP);
                    PlayerSettings.Android.targetArchitectures = AndroidArchitecture.ARM64;
                    EditorUserBuildSettings.buildAppBundle = false;
                    break;

#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
                case BuildTarget.OpenHarmony:
                    SetScriptingBackend(BuildTargetGroup.OpenHarmony, ScriptingImplementation.IL2CPP);
                    PlayerSettings.OpenHarmony.targetArchitectures = ParseOpenHarmonyArchitectures(ohosArchArg);
                    EditorUserBuildSettings.exportAsOpenHarmonyProject = exportProject;
                    if (astcAcceptance)
                    {
                        // Acceptance & benchmark harnesses exchange data over hdc rport loopback HTTP (127.0.0.1).
                        PlayerSettings.OpenHarmony.forceInternetPermission = true;
                    }
                    ConfigureOpenHarmonyExternalToolsIfProvided(cliArgs);
                    ConfigureOpenHarmonySigningIfProvided(cliArgs);
                    break;
#endif

                case BuildTarget.iOS:
                    SetScriptingBackend(BuildTargetGroup.iOS, ScriptingImplementation.IL2CPP);
                    PlayerSettings.iOS.sdkVersion = iOSSdkVersion.DeviceSDK;
                    break;

                case BuildTarget.WebGL:
                    SetScriptingBackend(BuildTargetGroup.WebGL, ScriptingImplementation.IL2CPP);
                    break;
            }
        }

        private static WebGLSettingsSnapshot CaptureAndConfigureWebSettings(
            string webGraphicsApi,
            string webCompression,
            bool? wasmSimd,
            bool enableE2ESmoke)
        {
            var snapshot = new WebGLSettingsSnapshot
            {
                UseDefaultGraphicsApis = PlayerSettings.GetUseDefaultGraphicsAPIs(BuildTarget.WebGL),
                GraphicsApis = PlayerSettings.GetGraphicsAPIs(BuildTarget.WebGL),
                CompressionFormat = PlayerSettings.WebGL.compressionFormat,
                EmscriptenArgs = PlayerSettings.WebGL.emscriptenArgs,
#if UNITY_2023_2_OR_NEWER
                Wasm2023 = PlayerSettings.WebGL.wasm2023,
#endif
            };

            if (!string.IsNullOrEmpty(webGraphicsApi))
            {
                if (string.Equals(webGraphicsApi, "WebGL2", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(webGraphicsApi, "OpenGLES3", StringComparison.OrdinalIgnoreCase))
                {
                    PlayerSettings.SetUseDefaultGraphicsAPIs(BuildTarget.WebGL, false);
                    PlayerSettings.SetGraphicsAPIs(BuildTarget.WebGL, new[] { GraphicsDeviceType.OpenGLES3 });
                }
                else if (string.Equals(webGraphicsApi, "WebGPU", StringComparison.OrdinalIgnoreCase))
                {
#if UNITY_6000_0_OR_NEWER
                    PlayerSettings.SetUseDefaultGraphicsAPIs(BuildTarget.WebGL, false);
                    PlayerSettings.SetGraphicsAPIs(BuildTarget.WebGL, new[] { GraphicsDeviceType.WebGPU });
#else
                    RestoreWebSettings(snapshot);
                    Fail("WebGPU graphics API requires Unity 6000.0 or newer.");
#endif
                }
                else if (string.Equals(webGraphicsApi, "Both", StringComparison.OrdinalIgnoreCase) ||
                         string.Equals(webGraphicsApi, "WebGPU+WebGL2", StringComparison.OrdinalIgnoreCase))
                {
#if UNITY_6000_0_OR_NEWER
                    PlayerSettings.SetUseDefaultGraphicsAPIs(BuildTarget.WebGL, false);
                    PlayerSettings.SetGraphicsAPIs(BuildTarget.WebGL, new[] { GraphicsDeviceType.WebGPU, GraphicsDeviceType.OpenGLES3 });
#else
                    PlayerSettings.SetUseDefaultGraphicsAPIs(BuildTarget.WebGL, false);
                    PlayerSettings.SetGraphicsAPIs(BuildTarget.WebGL, new[] { GraphicsDeviceType.OpenGLES3 });
#endif
                }
            }

            if (!string.IsNullOrEmpty(webCompression))
            {
                if (string.Equals(webCompression, "None", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(webCompression, "Disabled", StringComparison.OrdinalIgnoreCase))
                {
                    PlayerSettings.WebGL.compressionFormat = WebGLCompressionFormat.Disabled;
                }
                else if (string.Equals(webCompression, "Gzip", StringComparison.OrdinalIgnoreCase))
                {
                    PlayerSettings.WebGL.compressionFormat = WebGLCompressionFormat.Gzip;
                }
                else if (string.Equals(webCompression, "Brotli", StringComparison.OrdinalIgnoreCase))
                {
                    PlayerSettings.WebGL.compressionFormat = WebGLCompressionFormat.Brotli;
                }
            }
            else if (enableE2ESmoke)
            {
                PlayerSettings.WebGL.compressionFormat = WebGLCompressionFormat.Disabled;
            }

            if (wasmSimd.HasValue)
            {
#if UNITY_2023_2_OR_NEWER
                PlayerSettings.WebGL.wasm2023 = wasmSimd.Value;
#endif
                string emArgs = snapshot.EmscriptenArgs ?? string.Empty;
                if (wasmSimd.Value)
                {
                    if (emArgs.IndexOf("-msimd128", StringComparison.Ordinal) < 0)
                    {
                        PlayerSettings.WebGL.emscriptenArgs = string.IsNullOrWhiteSpace(emArgs)
                            ? "-msimd128"
                            : (emArgs.Trim() + " -msimd128");
                    }
                }
                else
                {
                    PlayerSettings.WebGL.emscriptenArgs = emArgs.Replace("-msimd128", string.Empty).Trim();
                }
            }

            return snapshot;
        }

        private static void RestoreWebSettings(WebGLSettingsSnapshot snapshot)
        {
            PlayerSettings.SetUseDefaultGraphicsAPIs(BuildTarget.WebGL, snapshot.UseDefaultGraphicsApis);
            if (!snapshot.UseDefaultGraphicsApis && snapshot.GraphicsApis != null)
            {
                PlayerSettings.SetGraphicsAPIs(BuildTarget.WebGL, snapshot.GraphicsApis);
            }
            PlayerSettings.WebGL.compressionFormat = snapshot.CompressionFormat;
            PlayerSettings.WebGL.emscriptenArgs = snapshot.EmscriptenArgs;
#if UNITY_2023_2_OR_NEWER
            PlayerSettings.WebGL.wasm2023 = snapshot.Wasm2023;
#endif
        }

        private static bool TryApplyGraphicsApiOverride(BuildTarget buildTarget, string graphicsApiArg)
        {
            if (string.IsNullOrWhiteSpace(graphicsApiArg))
                return false;

            GraphicsDeviceType[] apis;
            switch (graphicsApiArg.Trim().ToLowerInvariant())
            {
                case "vulkan":
                    apis = new[] { GraphicsDeviceType.Vulkan };
                    break;
                case "gles":
                case "gles3":
                case "opengles3":
                    apis = new[] { GraphicsDeviceType.OpenGLES3 };
                    break;
                case "both":
                case "vulkan,gles":
                case "vulkan,opengles3":
                    apis = new[] { GraphicsDeviceType.Vulkan, GraphicsDeviceType.OpenGLES3 };
                    break;
                case "gles,vulkan":
                case "opengles3,vulkan":
                    apis = new[] { GraphicsDeviceType.OpenGLES3, GraphicsDeviceType.Vulkan };
                    break;
                default:
                    throw new ArgumentException($"Unsupported -graphicsApi value '{graphicsApiArg}'. Expected Vulkan, OpenGLES3, or Both.");
            }

            PlayerSettings.SetUseDefaultGraphicsAPIs(buildTarget, false);
            PlayerSettings.SetGraphicsAPIs(buildTarget, apis);
            return true;
        }

#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
        private static void ConfigureOpenHarmonyExternalToolsIfProvided(Dictionary<string, string> cliArgs)
        {
            string sdkRoot = GetArgOrEnv(cliArgs, "ohosSdkRoot", "HOS_SDK_HOME");
            if (string.IsNullOrEmpty(sdkRoot))
                sdkRoot = Environment.GetEnvironmentVariable("OPENHARMONY_HOME") ?? string.Empty;
            string jdkRoot = GetArgOrEnv(cliArgs, "ohosJdkRoot", "JAVA_HOME");
            string nodeRoot = GetArgOrEnv(cliArgs, "ohosNodejsRoot", "NODE_HOME");

            if (string.IsNullOrEmpty(sdkRoot) && string.IsNullOrEmpty(jdkRoot) && string.IsNullOrEmpty(nodeRoot))
                return;

            Type settingsType = Type.GetType("UnityEditor.OpenHarmony.OpenHarmonyExternalToolsSettings, UnityEditor.OpenHarmony.Extensions");
            if (settingsType == null)
                return;

            void TrySet(string propName, string value)
            {
                if (string.IsNullOrEmpty(value))
                    return;
                var prop = settingsType.GetProperty(propName, System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Static);
                if (prop != null && prop.CanWrite)
                {
                    prop.SetValue(null, value);
                    Debug.Log($"[CIBuildScript] OpenHarmonyExternalToolsSettings.{propName} = '{value}'");
                }
            }

            TrySet("sdkRootPath", sdkRoot);
            TrySet("jdkRootPath", jdkRoot);
            TrySet("nodejsRootPath", nodeRoot);
        }

        private static OpenHarmonyArchitecture ParseOpenHarmonyArchitectures(string ohosArchArg)
        {
            if (string.IsNullOrWhiteSpace(ohosArchArg))
                return OpenHarmonyArchitecture.ARM64;

            OpenHarmonyArchitecture result = OpenHarmonyArchitecture.None;
            string[] tokens = ohosArchArg.Split(new[] { ',', ';', '|' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < tokens.Length; i++)
            {
                switch (tokens[i].Trim().ToLowerInvariant())
                {
                    case "arm64":
                    case "arm64-v8a":
                        result |= OpenHarmonyArchitecture.ARM64;
                        break;
                    case "x86_64":
                    case "x64":
                        result |= OpenHarmonyArchitecture.X86_64;
                        break;
                    case "armv7":
                    case "armeabi-v7a":
                        result |= OpenHarmonyArchitecture.ARMv7;
                        break;
                    case "all":
                        result |= OpenHarmonyArchitecture.ARM64 | OpenHarmonyArchitecture.X86_64;
                        break;
                    default:
                        throw new ArgumentException($"Unsupported -ohosArch value '{tokens[i]}'. Expected arm64, x86_64, armv7, or all.");
                }
            }

            return result == OpenHarmonyArchitecture.None ? OpenHarmonyArchitecture.ARM64 : result;
        }

        private static void ConfigureOpenHarmonySigningIfProvided(Dictionary<string, string> cliArgs)
        {
            string keystoreName = GetArgOrEnv(cliArgs, "ohosKeystoreName", "OHOS_KEYSTORE_PATH");
            string keystorePass = GetArgOrEnv(cliArgs, "ohosKeystorePass", "OHOS_KEYSTORE_PASS");
            string keyaliasName = GetArgOrEnv(cliArgs, "ohosKeyaliasName", "OHOS_KEYALIAS_NAME");
            string keyaliasPass = GetArgOrEnv(cliArgs, "ohosKeyaliasPass", "OHOS_KEYALIAS_PASS");
            string profilePath = GetArgOrEnv(cliArgs, "ohosProfile", "OHOS_PROFILE_PATH");
            string certPath = GetArgOrEnv(cliArgs, "ohosCertificate", "OHOS_CERTIFICATE_PATH");

            bool hasCustomSigning =
                !string.IsNullOrEmpty(keystoreName) ||
                !string.IsNullOrEmpty(profilePath) ||
                !string.IsNullOrEmpty(certPath);

            if (!hasCustomSigning)
                return;

            PlayerSettings.OpenHarmony.useCustomKeystore = true;
            if (!string.IsNullOrEmpty(keystoreName))
                PlayerSettings.OpenHarmony.keystoreName = keystoreName;
            if (!string.IsNullOrEmpty(keystorePass))
                PlayerSettings.OpenHarmony.keystorePass = keystorePass;
            if (!string.IsNullOrEmpty(keyaliasName))
                PlayerSettings.OpenHarmony.keyaliasName = keyaliasName;
            if (!string.IsNullOrEmpty(keyaliasPass))
                PlayerSettings.OpenHarmony.keyaliasPass = keyaliasPass;
            if (!string.IsNullOrEmpty(profilePath))
                PlayerSettings.OpenHarmony.openHarmonyProfile = profilePath;
            if (!string.IsNullOrEmpty(certPath))
                PlayerSettings.OpenHarmony.openHarmonyCertificate = certPath;
        }
#endif

        private static string NormalizeOutputPath(BuildTarget buildTarget, string outputPath, string buildName, bool exportProject)
        {
            string normalized = outputPath.TrimEnd('/', '\\');
            switch (buildTarget)
            {
                case BuildTarget.Android:
                    if (!normalized.EndsWith(".apk", StringComparison.OrdinalIgnoreCase) &&
                        !normalized.EndsWith(".aab", StringComparison.OrdinalIgnoreCase))
                    {
                        normalized = Path.Combine(normalized, buildName + ".apk");
                    }
                    break;

#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
                case BuildTarget.OpenHarmony:
                    if (!exportProject && !normalized.EndsWith(".hap", StringComparison.OrdinalIgnoreCase))
                    {
                        normalized = Path.Combine(normalized, buildName + ".hap");
                    }
                    break;
#endif

                case BuildTarget.StandaloneWindows64:
                    if (!normalized.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                    {
                        normalized = Path.Combine(normalized, buildName + ".exe");
                    }
                    break;

                case BuildTarget.StandaloneOSX:
                    if (!normalized.EndsWith(".app", StringComparison.OrdinalIgnoreCase))
                    {
                        normalized = Path.Combine(normalized, buildName + ".app");
                    }
                    break;

                case BuildTarget.StandaloneLinux64:
                    if (Directory.Exists(normalized) || !Path.HasExtension(normalized))
                    {
                        if (!normalized.EndsWith(buildName, StringComparison.OrdinalIgnoreCase))
                        {
                            normalized = Path.Combine(normalized, buildName + ".x86_64");
                        }
                    }
                    break;
            }

            return normalized;
        }

        private static void EnsureParentDirectory(BuildTarget buildTarget, string locationPath, bool exportProject)
        {
            bool isDirectoryOutput = buildTarget == BuildTarget.iOS || buildTarget == BuildTarget.WebGL;
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
            isDirectoryOutput |= buildTarget == BuildTarget.OpenHarmony && exportProject;
#endif
            if (isDirectoryOutput)
            {
                Directory.CreateDirectory(locationPath);
            }
            else
            {
                string dir = Path.GetDirectoryName(locationPath);
                if (!string.IsNullOrEmpty(dir))
                {
                    Directory.CreateDirectory(dir);
                }
            }
        }

        private static ScriptingImplementation GetScriptingBackend(BuildTargetGroup targetGroup)
        {
#if UNITY_2021_2_OR_NEWER
            return PlayerSettings.GetScriptingBackend(NamedBuildTarget.FromBuildTargetGroup(targetGroup));
#else
            return PlayerSettings.GetScriptingBackend(targetGroup);
#endif
        }

        private static void SetScriptingBackend(BuildTargetGroup targetGroup, ScriptingImplementation backend)
        {
#if UNITY_2021_2_OR_NEWER
            PlayerSettings.SetScriptingBackend(NamedBuildTarget.FromBuildTargetGroup(targetGroup), backend);
#else
            PlayerSettings.SetScriptingBackend(targetGroup, backend);
#endif
        }

        private static string[] GetScriptingDefines(BuildTargetGroup targetGroup)
        {
#if UNITY_2021_2_OR_NEWER
            PlayerSettings.GetScriptingDefineSymbols(NamedBuildTarget.FromBuildTargetGroup(targetGroup), out string[] defines);
            return defines ?? Array.Empty<string>();
#else
            string existing = PlayerSettings.GetScriptingDefineSymbolsForGroup(targetGroup);
            return string.IsNullOrEmpty(existing)
                ? Array.Empty<string>()
                : existing.Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries);
#endif
        }

        private static void SetScriptingDefines(BuildTargetGroup targetGroup, string[] defines)
        {
#if UNITY_2021_2_OR_NEWER
            PlayerSettings.SetScriptingDefineSymbols(NamedBuildTarget.FromBuildTargetGroup(targetGroup), defines ?? Array.Empty<string>());
#else
            PlayerSettings.SetScriptingDefineSymbolsForGroup(targetGroup, string.Join(";", defines ?? Array.Empty<string>()));
#endif
        }

        private static void AddDefineSymbol(BuildTargetGroup targetGroup, string symbol)
        {
            List<string> symbols = GetScriptingDefines(targetGroup)
                .Select(s => s.Trim())
                .Where(s => !string.IsNullOrEmpty(s))
                .ToList();

            if (!symbols.Contains(symbol))
            {
                symbols.Add(symbol);
                SetScriptingDefines(targetGroup, symbols.ToArray());
            }
        }

        private static bool TryParseBuildTarget(string targetName, out BuildTarget buildTarget, out string impliedWebGraphicsApi)
        {
            impliedWebGraphicsApi = null;
            if (string.Equals(targetName, "webgpu", StringComparison.OrdinalIgnoreCase))
            {
                buildTarget = BuildTarget.WebGL;
                impliedWebGraphicsApi = "WebGPU";
                return true;
            }
            if (string.Equals(targetName, "webgl2", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(targetName, "webgl", StringComparison.OrdinalIgnoreCase))
            {
                buildTarget = BuildTarget.WebGL;
                impliedWebGraphicsApi = "WebGL2";
                return true;
            }

            if (Enum.TryParse(targetName, ignoreCase: true, out buildTarget))
            {
                return true;
            }

            switch (targetName.ToLowerInvariant())
            {
                case "win64":
                case "windows":
                case "windows64":
                    buildTarget = BuildTarget.StandaloneWindows64;
                    return true;
                case "osx":
                case "macos":
                case "osxuniversal":
                    buildTarget = BuildTarget.StandaloneOSX;
                    return true;
                case "linux":
                case "linux64":
                    buildTarget = BuildTarget.StandaloneLinux64;
                    return true;
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
                case "openharmony":
                case "ohos":
                    buildTarget = BuildTarget.OpenHarmony;
                    return true;
#endif
                default:
                    return false;
            }
        }

        private static Dictionary<string, string> ParseCommandLineArgs()
        {
            Dictionary<string, string> result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            string[] args = Environment.GetCommandLineArgs();
            for (int i = 0; i < args.Length; i++)
            {
                string arg = args[i];
                if (!arg.StartsWith("-", StringComparison.Ordinal))
                {
                    continue;
                }

                string key = arg.TrimStart('-');
                if (i + 1 < args.Length && !args[i + 1].StartsWith("-", StringComparison.Ordinal))
                {
                    result[key] = args[i + 1];
                    i++;
                }
                else
                {
                    result[key] = "true";
                }
            }
            return result;
        }

        private static string GetArg(Dictionary<string, string> args, string key, string defaultValue)
        {
            return args != null && args.TryGetValue(key, out string value) && !string.IsNullOrEmpty(value)
                ? value
                : defaultValue;
        }

        private static string GetArgOrEnv(Dictionary<string, string> args, string key, string envName)
        {
            string value = GetArg(args, key, string.Empty);
            if (!string.IsNullOrEmpty(value))
                return value;
            return Environment.GetEnvironmentVariable(envName) ?? string.Empty;
        }

        private static bool HasFlag(Dictionary<string, string> args, string key)
        {
            return args != null &&
                   args.TryGetValue(key, out string value) &&
                   !string.Equals(value, "false", StringComparison.OrdinalIgnoreCase) &&
                   !string.Equals(value, "0", StringComparison.OrdinalIgnoreCase);
        }

        private static void Fail(string message)
        {
            Debug.LogError($"[CIBuildScript] {message}");
            if (Application.isBatchMode)
            {
                EditorApplication.Exit(1);
            }
            else
            {
                throw new Exception(message);
            }
        }
    }
}

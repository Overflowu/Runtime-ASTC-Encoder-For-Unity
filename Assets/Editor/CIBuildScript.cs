using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using UnityEditor;
using UnityEditor.Build.Reporting;
using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Editor
{
    /// <summary>
    /// Command-line and Editor build entry points for multi-platform CI builds (GameCI / batchmode).
    /// </summary>
    public static class CIBuildScript
    {
        private const string E2EDefineSymbol = "ASTC_CI_E2E";

        /// <summary>
        /// Main entry point invoked by GameCI (<c>buildMethod: Aperture.Astcenc.Editor.CIBuildScript.Build</c>)
        /// or via <c>Unity -batchmode -quit -executeMethod Aperture.Astcenc.Editor.CIBuildScript.Build</c>.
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
            bool isDevelopment = HasFlag(args, "development");
            bool astcAcceptance = HasFlag(args, "astcAcceptance");

            ExecuteBuild(
                buildTarget,
                outputPath,
                buildName,
                scriptingBackendArg,
                enableE2ESmoke,
                isDevelopment,
                astcAcceptance,
                webGraphicsApi,
                webCompression,
                wasmSimd);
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
            bool? wasmSimd = null)
        {
            if (astcAcceptance && buildTarget != BuildTarget.Android)
            {
                Fail("GPU ASTC acceptance requires an Android Player.");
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

            ConfigurePlatformSettings(buildTarget, targetGroup, scriptingBackendArg);
            WebGLSettingsSnapshot webSnapshot = null;
            if (buildTarget == BuildTarget.WebGL)
            {
                webSnapshot = CaptureAndConfigureWebSettings(webGraphicsApi, webCompression, wasmSimd, enableE2ESmoke);
            }

            string originalDefines = PlayerSettings.GetScriptingDefineSymbolsForGroup(targetGroup);
            if (enableE2ESmoke)
            {
                AddDefineSymbol(targetGroup, E2EDefineSymbol);
            }

            string locationPath = NormalizeOutputPath(buildTarget, outputPath, buildName);
            EnsureParentDirectory(buildTarget, locationPath);

            Debug.Log($"[CIBuildScript] Building target={buildTarget}, group={targetGroup}, backend={PlayerSettings.GetScriptingBackend(targetGroup)}, webApi={webGraphicsApi ?? "default"}, e2e={enableE2ESmoke}, output='{locationPath}'");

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
                if (enableE2ESmoke)
                {
                    PlayerSettings.SetScriptingDefineSymbolsForGroup(targetGroup, originalDefines);
                }
                if (webSnapshot != null)
                {
                    RestoreWebSettings(webSnapshot);
                }
            }
        }

        private static void ConfigurePlatformSettings(BuildTarget buildTarget, BuildTargetGroup targetGroup, string scriptingBackendArg)
        {
            if (string.Equals(scriptingBackendArg, "Mono", StringComparison.OrdinalIgnoreCase))
            {
                PlayerSettings.SetScriptingBackend(targetGroup, ScriptingImplementation.Mono2x);
            }
            else if (string.Equals(scriptingBackendArg, "IL2CPP", StringComparison.OrdinalIgnoreCase))
            {
                PlayerSettings.SetScriptingBackend(targetGroup, ScriptingImplementation.IL2CPP);
            }
            else if (buildTarget == BuildTarget.StandaloneWindows64 || buildTarget == BuildTarget.StandaloneOSX)
            {
#if UNITY_EDITOR_LINUX
                PlayerSettings.SetScriptingBackend(targetGroup, ScriptingImplementation.Mono2x);
#endif
            }

            switch (buildTarget)
            {
                case BuildTarget.Android:
                    PlayerSettings.SetScriptingBackend(BuildTargetGroup.Android, ScriptingImplementation.IL2CPP);
                    PlayerSettings.Android.targetArchitectures = AndroidArchitecture.ARM64;
                    EditorUserBuildSettings.buildAppBundle = false;
                    break;

                case BuildTarget.iOS:
                    PlayerSettings.SetScriptingBackend(BuildTargetGroup.iOS, ScriptingImplementation.IL2CPP);
                    PlayerSettings.iOS.sdkVersion = iOSSdkVersion.DeviceSDK;
                    break;

                case BuildTarget.WebGL:
                    PlayerSettings.SetScriptingBackend(BuildTargetGroup.WebGL, ScriptingImplementation.IL2CPP);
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

        private static string NormalizeOutputPath(BuildTarget buildTarget, string outputPath, string buildName)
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

        private static void EnsureParentDirectory(BuildTarget buildTarget, string locationPath)
        {
            if (buildTarget == BuildTarget.iOS || buildTarget == BuildTarget.WebGL)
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

        private static void AddDefineSymbol(BuildTargetGroup targetGroup, string symbol)
        {
            string existing = PlayerSettings.GetScriptingDefineSymbolsForGroup(targetGroup);
            List<string> symbols = existing
                .Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries)
                .Select(s => s.Trim())
                .ToList();

            if (!symbols.Contains(symbol))
            {
                symbols.Add(symbol);
                PlayerSettings.SetScriptingDefineSymbolsForGroup(targetGroup, string.Join(";", symbols));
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
            return args.TryGetValue(key, out string value) && !string.IsNullOrEmpty(value)
                ? value
                : defaultValue;
        }

        private static bool HasFlag(Dictionary<string, string> args, string key)
        {
            return args.TryGetValue(key, out string value) &&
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

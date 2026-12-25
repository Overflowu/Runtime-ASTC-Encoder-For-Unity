using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using UnityEditor;
using UnityEditor.Build;
using UnityEditor.Build.Reporting;
using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Editor
{
    /// <summary>
    /// Ensures OpenHarmony Vulkan compute shaders compile without the <c>SPV_GOOGLE_user_type</c> SPIR-V extension.
    /// Tuanjie 1.6 / Unity 2022.3's DXC backend emits <c>OpExtension "SPV_GOOGLE_user_type"</c> when
    /// <c>#pragma use_dxc</c> is enabled for Vulkan, which Huawei Maleoon 910's Vulkan SPIR-V validator rejects
    /// (<c>SPV01: Extension 'SPV_GOOGLE_user_type' not supported</c>).
    ///
    /// During OpenHarmony builds that target Vulkan, this build processor temporarily redirects ASTC compute shaders
    /// from <c>#pragma use_dxc</c> to <c>#pragma use_dxc gles3</c> + <c>#pragma never_use_dxc vulkan</c> (compiling
    /// Vulkan via FXC + HLSLcc with zero <c>SPV_GOOGLE_user_type</c> while keeping DXC for OpenGLES3), and
    /// unconditionally restores the exact original file bytes after the build completes or recovers after any failure.
    /// Non-OpenHarmony targets (Android, iOS, Desktop) and OpenGLES3-only OpenHarmony builds are untouched.
    /// </summary>
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
    [InitializeOnLoad]
#endif
    public sealed class AstcOpenHarmonyShaderCompat : IPreprocessBuildWithReport, IPostprocessBuildWithReport
    {
        private const string k_BackupDirRelative = "Temp/AstcOpenHarmonyDxcBackup";
        private const string k_ManifestFileName = "manifest.json";

        private static readonly Regex s_UseDxcLineRegex = new Regex(
            @"(?m)^#pragma[ \t]+use_dxc(?:[ \t]+vulkan)?[ \t]*(\r?)$",
            RegexOptions.Compiled);

        [Serializable]
        private sealed class BackupEntry
        {
            public string AssetPath = string.Empty;
            public string FullPath = string.Empty;
            public string BackupFile = string.Empty;
        }

        [Serializable]
        private sealed class BackupManifest
        {
            public List<BackupEntry> Entries = new List<BackupEntry>();
        }

        public int callbackOrder => -100;

#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
        static AstcOpenHarmonyShaderCompat()
        {
            EditorApplication.delayCall += RestoreIfNotBuilding;
            EditorApplication.quitting += RestoreIfNeeded;
        }

        private static void RestoreIfNotBuilding()
        {
            if (!BuildPipeline.isBuildingPlayer)
                RestoreIfNeeded();
        }
#endif

        public void OnPreprocessBuild(BuildReport report)
        {
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
            if (report == null || report.summary.platform != BuildTarget.OpenHarmony)
                return;

            if (!TargetUsesVulkan())
                return;

            // Recover any stale backup from a prior aborted build before patching.
            RestoreIfNeeded();

            string backupDir = Path.GetFullPath(k_BackupDirRelative);
            var manifest = new BackupManifest();
            var modifiedAssets = new List<string>();

            string[] guids = AssetDatabase.FindAssets("t:ComputeShader");
            for (int i = 0; i < guids.Length; i++)
            {
                string assetPath = AssetDatabase.GUIDToAssetPath(guids[i]);
                if (string.IsNullOrEmpty(assetPath) || !assetPath.EndsWith(".compute", StringComparison.OrdinalIgnoreCase))
                    continue;

                string shaderName = Path.GetFileNameWithoutExtension(assetPath);
                if (!AstcComputeShaderStripper.IsManagedAstcShader(shaderName))
                    continue;

                string fullPath = Path.GetFullPath(assetPath);
                if (!File.Exists(fullPath))
                    continue;

                byte[] originalBytes = File.ReadAllBytes(fullPath);
                string originalText = Encoding.UTF8.GetString(originalBytes);
                if (originalText.IndexOf("never_use_dxc", StringComparison.Ordinal) >= 0)
                    continue;

                string patchedText = s_UseDxcLineRegex.Replace(
                    originalText,
                    "#pragma use_dxc gles3$1\n#pragma never_use_dxc vulkan$1");

                if (string.Equals(patchedText, originalText, StringComparison.Ordinal))
                    continue;

                if (manifest.Entries.Count == 0)
                    Directory.CreateDirectory(backupDir);

                string backupFile = Path.Combine(backupDir, $"{manifest.Entries.Count:D4}_{shaderName}.bak");
                File.WriteAllBytes(backupFile, originalBytes);
                manifest.Entries.Add(new BackupEntry
                {
                    AssetPath = assetPath,
                    FullPath = fullPath,
                    BackupFile = backupFile,
                });

                // Preserve UTF-8 BOM only if the original file had one.
                bool hasBom = originalBytes.Length >= 3
                    && originalBytes[0] == 0xEF
                    && originalBytes[1] == 0xBB
                    && originalBytes[2] == 0xBF;
                File.WriteAllText(fullPath, patchedText, new UTF8Encoding(hasBom));
                modifiedAssets.Add(assetPath);
            }

            if (manifest.Entries.Count == 0)
                return;

            File.WriteAllText(
                Path.Combine(backupDir, k_ManifestFileName),
                JsonUtility.ToJson(manifest, true),
                new UTF8Encoding(false));

            AssetDatabase.StartAssetEditing();
            try
            {
                for (int i = 0; i < modifiedAssets.Count; i++)
                {
                    AssetDatabase.ImportAsset(modifiedAssets[i], ImportAssetOptions.ForceSynchronousImport);
                }
            }
            finally
            {
                AssetDatabase.StopAssetEditing();
            }

            Debug.Log($"[ASTC Encoder] Applied OpenHarmony Vulkan FXC/HLSLcc compatibility to {modifiedAssets.Count} DXC compute shader(s) (avoids SPV_GOOGLE_user_type on Maleoon GPUs).");
#endif
        }

        public void OnPostprocessBuild(BuildReport report)
        {
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
            RestoreIfNeeded();
#endif
        }

        public static void RestoreIfNeeded()
        {
            string backupDir = Path.GetFullPath(k_BackupDirRelative);
            string manifestPath = Path.Combine(backupDir, k_ManifestFileName);
            if (!File.Exists(manifestPath))
                return;

            BackupManifest manifest;
            try
            {
                manifest = JsonUtility.FromJson<BackupManifest>(File.ReadAllText(manifestPath, Encoding.UTF8));
            }
            catch (Exception ex)
            {
                Debug.LogError($"[ASTC Encoder] Failed to read OpenHarmony shader backup manifest '{manifestPath}': {ex.Message}");
                return;
            }

            var restoredAssets = new List<string>();
            if (manifest?.Entries != null)
            {
                for (int i = 0; i < manifest.Entries.Count; i++)
                {
                    BackupEntry entry = manifest.Entries[i];
                    if (entry == null || string.IsNullOrEmpty(entry.FullPath) || string.IsNullOrEmpty(entry.BackupFile))
                        continue;
                    if (!File.Exists(entry.BackupFile))
                        continue;

                    File.WriteAllBytes(entry.FullPath, File.ReadAllBytes(entry.BackupFile));
                    if (!string.IsNullOrEmpty(entry.AssetPath))
                        restoredAssets.Add(entry.AssetPath);
                }
            }

            try
            {
                Directory.Delete(backupDir, true);
            }
            catch (Exception ex)
            {
                Debug.LogWarning($"[ASTC Encoder] Could not remove temporary backup directory '{backupDir}': {ex.Message}");
            }

            if (restoredAssets.Count > 0)
            {
                AssetDatabase.StartAssetEditing();
                try
                {
                    for (int i = 0; i < restoredAssets.Count; i++)
                    {
                        AssetDatabase.ImportAsset(restoredAssets[i], ImportAssetOptions.ForceSynchronousImport);
                    }
                }
                finally
                {
                    AssetDatabase.StopAssetEditing();
                }

                Debug.Log($"[ASTC Encoder] Restored {restoredAssets.Count} ASTC compute shader(s) after OpenHarmony Vulkan build.");
            }
        }

#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
        private static bool TargetUsesVulkan()
        {
            if (PlayerSettings.GetUseDefaultGraphicsAPIs(BuildTarget.OpenHarmony))
                return true;

            GraphicsDeviceType[] apis = PlayerSettings.GetGraphicsAPIs(BuildTarget.OpenHarmony);
            if (apis == null || apis.Length == 0)
                return true;

            for (int i = 0; i < apis.Length; i++)
            {
                if (apis[i] == GraphicsDeviceType.Vulkan)
                    return true;
            }
            return false;
        }
#endif
    }
}

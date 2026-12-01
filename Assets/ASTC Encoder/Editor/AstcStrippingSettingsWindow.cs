using System;
using System.Collections.Generic;
using Aperture.Astcenc.Runtime;
using UnityEditor;
using UnityEngine;

namespace Aperture.Astcenc.Editor
{
    /// <summary>
    /// Editor window for configuring unified CPU + GPU ASTC feature and compute shader variant stripping
    /// via PlayerSettings Scripting Define Symbols (<c>ASTC_STRIP_*</c>).
    /// </summary>
    public sealed class AstcStrippingSettingsWindow : EditorWindow
    {
        private static readonly (string Label, string Define)[] s_BlockSizeOptions =
        {
            ("ASTC 4x4 (8.00 bpp)", AstcStripConfig.DefineStrip4x4),
            ("ASTC 5x5 (5.12 bpp)", AstcStripConfig.DefineStrip5x5),
            ("ASTC 6x6 (3.56 bpp)", AstcStripConfig.DefineStrip6x6),
            ("ASTC 8x8 (2.00 bpp)", AstcStripConfig.DefineStrip8x8),
            ("ASTC 10x10 (1.28 bpp)", AstcStripConfig.DefineStrip10x10),
            ("ASTC 12x12 (0.89 bpp)", AstcStripConfig.DefineStrip12x12),
        };

        private static readonly (string Label, string Define)[] s_QualityOptions =
        {
            ("Fast (Fastest / Fast — EncodeFast)", AstcStripConfig.DefineStripFast),
            ("Medium (Medium — EncodeMed)", AstcStripConfig.DefineStripMed),
            ("Full (Thorough / VeryThorough / Exhaustive — EncodeFull)", AstcStripConfig.DefineStripFull),
        };

        private BuildTargetGroup m_TargetGroup;
        private readonly HashSet<string> m_PendingStripDefines = new HashSet<string>(StringComparer.Ordinal);
        private readonly HashSet<string> m_AppliedStripDefines = new HashSet<string>(StringComparer.Ordinal);
        private Vector2 m_ScrollPos;

        [MenuItem("Window/ASTC Encoder/Shader & Feature Stripping")]
        public static void OpenWindow()
        {
            var window = GetWindow<AstcStrippingSettingsWindow>("ASTC Stripping");
            window.minSize = new Vector2(460f, 480f);
            window.Show();
        }

        private void OnEnable()
        {
            ReloadFromPlayerSettings();
        }

        private void ReloadFromPlayerSettings()
        {
            m_TargetGroup = EditorUserBuildSettings.selectedBuildTargetGroup;
            if (m_TargetGroup == BuildTargetGroup.Unknown)
                m_TargetGroup = BuildPipeline.GetBuildTargetGroup(EditorUserBuildSettings.activeBuildTarget);

            HashSet<string> active = AstcComputeShaderStripper.GetActiveStripDefines(m_TargetGroup);
            m_AppliedStripDefines.Clear();
            m_PendingStripDefines.Clear();
            foreach (string def in active)
            {
                m_AppliedStripDefines.Add(def);
                m_PendingStripDefines.Add(def);
            }
        }

        private bool HasUnsavedChanges()
        {
            return !m_PendingStripDefines.SetEquals(m_AppliedStripDefines);
        }

        private void OnGUI()
        {
            BuildTargetGroup currentGroup = EditorUserBuildSettings.selectedBuildTargetGroup;
            if (currentGroup == BuildTargetGroup.Unknown)
                currentGroup = BuildPipeline.GetBuildTargetGroup(EditorUserBuildSettings.activeBuildTarget);
            if (currentGroup != m_TargetGroup)
            {
                ReloadFromPlayerSettings();
            }

            m_ScrollPos = EditorGUILayout.BeginScrollView(m_ScrollPos);

            EditorGUILayout.LabelField("ASTC Encoder — Unified CPU + GPU Feature & Shader Stripping", EditorStyles.boldLabel);
            EditorGUILayout.HelpBox(
                "Controls Scripting Define Symbols (ASTC_STRIP_*) for the active build target.\n" +
                "• C# Compile Time: Stripped BlockSize / CompressQuality enum values become compile errors (CS0619).\n" +
                "• Runtime (CPU & GPU): Both AstcContext (CPU) and AstcGpuBackend (GPU) enforce the exact same rules.\n" +
                "• Build Time (GPU): Stripped compute shader files and kernels are excluded via IPreprocessComputeShaders.",
                MessageType.Info);

            EditorGUILayout.Space(4f);
            EditorGUILayout.LabelField("Active Build Target Group", m_TargetGroup.ToString(), EditorStyles.boldLabel);

            int enabledBlocks = 0;
            for (int i = 0; i < s_BlockSizeOptions.Length; i++)
            {
                if (!m_PendingStripDefines.Contains(s_BlockSizeOptions[i].Define))
                    enabledBlocks++;
            }

            int enabledRanges = m_PendingStripDefines.Contains(AstcStripConfig.DefineStripHdr) ? 1 : 2;

            int enabledQualities = 0;
            for (int i = 0; i < s_QualityOptions.Length; i++)
            {
                if (!m_PendingStripDefines.Contains(s_QualityOptions[i].Define))
                    enabledQualities++;
            }

            int activeVariants = enabledBlocks * enabledRanges * enabledQualities;
            int totalVariants = 6 * 2 * 3;
            int strippedVariants = totalVariants - activeVariants;
            float reductionPct = (strippedVariants * 100f) / totalVariants;

            using (new EditorGUILayout.VerticalScope("box"))
            {
                EditorGUILayout.LabelField(
                    $"GPU Compute Shader Variants: {activeVariants} / {totalVariants} enabled ({strippedVariants} stripped, -{reductionPct:F0}%)",
                    EditorStyles.boldLabel);
            }

            EditorGUILayout.Space(4f);

            // Quick Presets
            using (new EditorGUILayout.HorizontalScope())
            {
                if (GUILayout.Button("Enable All (36/36)"))
                {
                    m_PendingStripDefines.Clear();
                }

                if (GUILayout.Button("Mobile Common (6/36)"))
                {
                    m_PendingStripDefines.Clear();
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip5x5);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip10x10);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip12x12);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStripHdr);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStripFull);
                }

                if (GUILayout.Button("6x6 LDR Fast Only (1/36)"))
                {
                    m_PendingStripDefines.Clear();
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip4x4);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip5x5);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip8x8);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip10x10);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStrip12x12);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStripHdr);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStripMed);
                    m_PendingStripDefines.Add(AstcStripConfig.DefineStripFull);
                }
            }

            EditorGUILayout.Space(6f);

            // 1. Block Sizes
            using (new EditorGUILayout.VerticalScope("box"))
            {
                EditorGUILayout.LabelField("Block Sizes (CPU + GPU)", EditorStyles.boldLabel);
                for (int i = 0; i < s_BlockSizeOptions.Length; i++)
                {
                    DrawFeatureToggle(s_BlockSizeOptions[i].Label, s_BlockSizeOptions[i].Define);
                }
            }

            EditorGUILayout.Space(4f);

            // 2. Dynamic Range
            using (new EditorGUILayout.VerticalScope("box"))
            {
                EditorGUILayout.LabelField("Dynamic Range (CPU + GPU)", EditorStyles.boldLabel);
                EditorGUI.BeginDisabledGroup(true);
                EditorGUILayout.ToggleLeft("LDR (sRGB / UNorm — always enabled)", true);
                EditorGUI.EndDisabledGroup();
                DrawFeatureToggle("HDR (Half / Float — *_Hdr shaders & ASTCENC_PRF_HDR)", AstcStripConfig.DefineStripHdr);
            }

            EditorGUILayout.Space(4f);

            // 3. Quality Tiers
            using (new EditorGUILayout.VerticalScope("box"))
            {
                EditorGUILayout.LabelField("Quality Tiers (CPU + GPU)", EditorStyles.boldLabel);
                for (int i = 0; i < s_QualityOptions.Length; i++)
                {
                    DrawFeatureToggle(s_QualityOptions[i].Label, s_QualityOptions[i].Define);
                }
            }

            if (enabledBlocks == 0 || enabledQualities == 0)
            {
                EditorGUILayout.HelpBox(
                    "Warning: At least one Block Size and one Quality Tier must remain enabled for ASTC encoding to work.",
                    MessageType.Warning);
            }

            EditorGUILayout.Space(6f);

            // Preview active defines
            var activeList = new List<string>();
            for (int i = 0; i < AstcComputeShaderStripper.AllStripDefines.Length; i++)
            {
                string def = AstcComputeShaderStripper.AllStripDefines[i];
                if (m_PendingStripDefines.Contains(def))
                    activeList.Add(def);
            }

            EditorGUILayout.LabelField("Scripting Define Symbols to Apply", EditorStyles.miniBoldLabel);
            using (new EditorGUI.DisabledScope(true))
            {
                EditorGUILayout.TextArea(activeList.Count > 0 ? string.Join(";", activeList) : "(none — all features enabled)");
            }

            EditorGUILayout.Space(6f);

            bool dirty = HasUnsavedChanges();
            using (new EditorGUILayout.HorizontalScope())
            {
                using (new EditorGUI.DisabledScope(!dirty))
                {
                    if (GUILayout.Button("Apply to Scripting Define Symbols", GUILayout.Height(28f)))
                    {
                        AstcComputeShaderStripper.SetStripDefines(m_TargetGroup, m_PendingStripDefines);
                        ReloadFromPlayerSettings();
                        Debug.Log($"[ASTC Encoder] Updated stripping defines for {m_TargetGroup}: {(activeList.Count > 0 ? string.Join(", ", activeList) : "none")}");
                    }

                    if (GUILayout.Button("Revert", GUILayout.Width(80f), GUILayout.Height(28f)))
                    {
                        ReloadFromPlayerSettings();
                    }
                }
            }

            EditorGUILayout.EndScrollView();
        }

        private void DrawFeatureToggle(string label, string stripDefine)
        {
            bool currentlyEnabled = !m_PendingStripDefines.Contains(stripDefine);
            using (new EditorGUILayout.HorizontalScope())
            {
                bool nextEnabled = EditorGUILayout.ToggleLeft(label, currentlyEnabled);
                GUILayout.FlexibleSpace();
                EditorGUILayout.LabelField(nextEnabled ? "" : stripDefine, EditorStyles.miniLabel, GUILayout.Width(130f));

                if (nextEnabled != currentlyEnabled)
                {
                    if (nextEnabled)
                        m_PendingStripDefines.Remove(stripDefine);
                    else
                        m_PendingStripDefines.Add(stripDefine);
                }
            }
        }
    }
}

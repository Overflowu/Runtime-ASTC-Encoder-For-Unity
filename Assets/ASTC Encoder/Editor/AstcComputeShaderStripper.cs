using System;
using System.Collections.Generic;
using System.Linq;
using Aperture.Astcenc.Runtime;
using UnityEditor;
using UnityEditor.Build;
using UnityEditor.Build.Reporting;
using UnityEditor.Rendering;
using UnityEngine;
using UnityEngine.Rendering;

namespace Aperture.Astcenc.Editor
{
    /// <summary>
    /// Build-time ComputeShader variant stripper driven by the same Scripting Define Symbols
    /// (<c>ASTC_STRIP_4X4</c>.. <c>ASTC_STRIP_12X12</c>, <c>ASTC_STRIP_HDR</c>,
    /// <c>ASTC_STRIP_FAST</c>, <c>ASTC_STRIP_MED</c>, <c>ASTC_STRIP_FULL</c>)
    /// that enforce C# compile-time enum checks and runtime CPU/GPU validation.
    /// </summary>
    public sealed class AstcComputeShaderStripper : IPreprocessComputeShaders, IPreprocessBuildWithReport, IPostprocessBuildWithReport
    {
        private const string k_EncoderShaderPrefix = "AstcGpuEncoder_";
        private const string k_HdrSuffix = "_Hdr";
        private const string k_OrmWeatheredShaderPrefix = "AstcGpuOrmWeathered";

        internal static readonly string[] AllStripDefines =
        {
            AstcStripConfig.DefineStrip4x4,
            AstcStripConfig.DefineStrip5x5,
            AstcStripConfig.DefineStrip6x6,
            AstcStripConfig.DefineStrip8x8,
            AstcStripConfig.DefineStrip10x10,
            AstcStripConfig.DefineStrip12x12,
            AstcStripConfig.DefineStripHdr,
            AstcStripConfig.DefineStripFast,
            AstcStripConfig.DefineStripMed,
            AstcStripConfig.DefineStripFull,
        };

        private static HashSet<string> s_ActiveStripDefines;
        private static bool s_IsAcceptanceBuild;
        private static BuildTarget s_ActiveBuildTarget;
        private static bool s_HasActiveBuildTarget;
        private static bool s_IsPureWebGL2Build;
        private static int s_StrippedVariantCount;
        private static int s_KeptVariantCount;

        public int callbackOrder => 0;

        public void OnPreprocessBuild(BuildReport report)
        {
            BuildTarget target = report != null
                ? report.summary.platform
                : EditorUserBuildSettings.activeBuildTarget;
            BuildTargetGroup group = report != null
                ? report.summary.platformGroup
                : EditorUserBuildSettings.selectedBuildTargetGroup;

            s_ActiveBuildTarget = target;
            s_HasActiveBuildTarget = true;
            s_IsPureWebGL2Build = IsPureWebGL2Build(target);

            string[] args = Environment.GetCommandLineArgs();
            string[] rawDefines = GetScriptingDefines(group);
            s_IsAcceptanceBuild = Array.IndexOf(args, "-astcAcceptance") >= 0 ||
                Array.IndexOf(rawDefines, "ASTC_GPU_ACCEPTANCE") >= 0;

            s_ActiveStripDefines = GetActiveStripDefines(group);
            bool isAcceptanceGroup = group == BuildTargetGroup.Android;
#if TUANJIE_1_0_OR_NEWER || UNITY_OPENHARMONY
            isAcceptanceGroup |= group == BuildTargetGroup.OpenHarmony;
#endif
            if (isAcceptanceGroup)
                AddAcceptanceBlockStripping(s_ActiveStripDefines, args, group);
            s_StrippedVariantCount = 0;
            s_KeptVariantCount = 0;
        }

        private static void AddAcceptanceBlockStripping(HashSet<string> defines, string[] args, BuildTargetGroup group)
        {
            if (Array.IndexOf(args, "-astcAcceptance") < 0)
                return;
            int index = Array.IndexOf(args, "-astcAcceptanceBlock");
            if (index < 0)
                return;

            string block = index + 1 < args.Length ? args[index + 1] : string.Empty;
            string keep = "ASTC_STRIP_" + block.ToUpperInvariant();
            var blockDefines = new[]
            {
                AstcStripConfig.DefineStrip4x4,
                AstcStripConfig.DefineStrip5x5,
                AstcStripConfig.DefineStrip6x6,
                AstcStripConfig.DefineStrip8x8,
                AstcStripConfig.DefineStrip10x10,
                AstcStripConfig.DefineStrip12x12,
            };
            if (Array.IndexOf(blockDefines, keep) < 0)
                throw new BuildFailedException($"Unsupported acceptance ASTC block size '{block}'.");
            if (defines.Contains(keep))
                throw new BuildFailedException($"The {group} project disables the requested acceptance block size {block}.");
            foreach (string define in blockDefines)
            {
                if (define != keep)
                    defines.Add(define);
            }
        }

        public void OnProcessComputeShader(ComputeShader shader, string kernelName, IList<ShaderCompilerData> data)
        {
            if (shader == null || data == null || data.Count == 0)
                return;

            string shaderName = shader.name;
            if (!IsAstcComputeShader(shaderName))
                return;

            BuildTarget activeTarget = s_HasActiveBuildTarget
                ? s_ActiveBuildTarget
                : EditorUserBuildSettings.activeBuildTarget;
            bool isPureWebGL2 = s_HasActiveBuildTarget
                ? s_IsPureWebGL2Build
                : IsPureWebGL2Build(activeTarget);

            if (isPureWebGL2)
            {
                s_StrippedVariantCount += data.Count;
                data.Clear();
                return;
            }

            if (activeTarget == BuildTarget.WebGL)
            {
                for (int i = data.Count - 1; i >= 0; i--)
                {
                    if (data[i].shaderCompilerPlatform == ShaderCompilerPlatform.GLES3x)
                    {
                        data.RemoveAt(i);
                        s_StrippedVariantCount++;
                    }
                }

                if (data.Count == 0)
                    return;
            }

            if (!IsManagedAstcShader(shaderName))
            {
                s_KeptVariantCount += data.Count;
                return;
            }

            if (shaderName == "AstcStandardChainEvidence" && !s_IsAcceptanceBuild)
            {
                s_StrippedVariantCount += data.Count;
                data.Clear();
                return;
            }

            HashSet<string> defines = s_ActiveStripDefines ?? GetActiveStripDefines(EditorUserBuildSettings.selectedBuildTargetGroup);
            if (ShouldStrip(shaderName, kernelName, defines))
            {
                s_StrippedVariantCount += data.Count;
                data.Clear();
            }
            else
            {
                s_KeptVariantCount += data.Count;
            }
        }

        public void OnPostprocessBuild(BuildReport report)
        {
            if (s_StrippedVariantCount > 0)
            {
                string activeList = s_ActiveStripDefines != null && s_ActiveStripDefines.Count > 0
                    ? string.Join(", ", s_ActiveStripDefines.OrderBy(d => d, StringComparer.Ordinal))
                    : "none";
                string modeNote = s_IsPureWebGL2Build ? ", pureWebGL2: true" : string.Empty;
                Debug.Log($"[ASTC Encoder] Stripped {s_StrippedVariantCount} compute shader variant(s), kept {s_KeptVariantCount} (defines: {activeList}{modeNote}).");
            }

            s_ActiveStripDefines = null;
            s_IsAcceptanceBuild = false;
            s_HasActiveBuildTarget = false;
            s_IsPureWebGL2Build = false;
            s_StrippedVariantCount = 0;
            s_KeptVariantCount = 0;
        }

        /// <summary>
        /// Returns true when <c>GraphicsDeviceType.WebGPU</c> is included in <paramref name="graphicsApis"/>
        /// (Unity 6000.0+); always returns false on Unity 2022.3.
        /// </summary>
        internal static bool HasWebGpuGraphicsApi(GraphicsDeviceType[] graphicsApis)
        {
#if UNITY_6000_0_OR_NEWER
            if (graphicsApis == null)
                return false;

            for (int i = 0; i < graphicsApis.Length; i++)
            {
                if (graphicsApis[i] == GraphicsDeviceType.WebGPU)
                    return true;
            }
#endif
            return false;
        }

        /// <summary>
        /// Returns true when building for <see cref="BuildTarget.WebGL"/> without the WebGPU Graphics API enabled
        /// (pure WebGL 2.0 build, including all Unity 2022.3 WebGL builds), where 100% of ASTC compute shaders must be stripped.
        /// </summary>
        internal static bool IsPureWebGL2Build(BuildTarget target, GraphicsDeviceType[] webglGraphicsApis)
        {
            if (target != BuildTarget.WebGL)
                return false;

            return !HasWebGpuGraphicsApi(webglGraphicsApis);
        }

        internal static bool IsPureWebGL2Build(BuildTarget target)
        {
            if (target != BuildTarget.WebGL)
                return false;

#if UNITY_6000_0_OR_NEWER
            return !HasWebGpuGraphicsApi(PlayerSettings.GetGraphicsAPIs(BuildTarget.WebGL));
#else
            return true;
#endif
        }

        /// <summary>
        /// Determines whether a given ASTC compute shader + kernel should be stripped under the provided
        /// Scripting Define Symbols and target build mode (stripping 100% of ASTC compute shaders on pure WebGL 2.0 builds).
        /// </summary>
        public static bool ShouldStrip(
            string shaderName,
            string kernelName,
            ICollection<string> activeDefines,
            bool isPureWebGL2Build)
        {
            if (isPureWebGL2Build)
                return IsAstcComputeShader(shaderName);

            return ShouldStrip(shaderName, kernelName, activeDefines);
        }

        /// <summary>
        /// Determines whether a given ASTC encoder compute shader + kernel should be stripped
        /// under the provided set of Scripting Define Symbols.
        /// </summary>
        public static bool ShouldStrip(string shaderName, string kernelName, ICollection<string> activeDefines)
        {
            if (activeDefines == null || activeDefines.Count == 0)
                return false;

            if (!IsManagedAstcShader(shaderName))
                return false;

            if (shaderName == "AstcGpuHdrMipPair")
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr);

            if (shaderName == "AstcStandardChainEvidence")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4);

            if (shaderName == "AstcNormalFastMipSuffix")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripFast);

            if (shaderName == "AstcHdrFastJoinedAtlas")
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    (activeDefines.Contains(AstcStripConfig.DefineStripFast) &&
                     activeDefines.Contains(AstcStripConfig.DefineStripMed));

            if (shaderName == "AstcLdrFastJoinedAtlas")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    (activeDefines.Contains(AstcStripConfig.DefineStripFast) &&
                     activeDefines.Contains(AstcStripConfig.DefineStripMed));

            if (shaderName is "AstcLdr4GeneratedFourTrials" or "AstcLdr4GeneratedTrialRoutes")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripFull);

            if (TryParseDedicatedBlockShader(shaderName, out bool dedicatedHdr, out string dedicatedBlockDefine, out string dedicatedVariant))
                return ShouldStripDedicatedBlockShader(shaderName, dedicatedHdr, dedicatedBlockDefine, dedicatedVariant, kernelName, activeDefines);

            if (shaderName == "AstcGpuEncoder_LdrMediumSuffix4x4")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripMed);

            if (IsLdrFastMipAtlasShader(shaderName))
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripFast);

            if (shaderName == "AstcGpuEncoder_FastGradient4x4")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripFast);

            if (shaderName.StartsWith(k_OrmWeatheredShaderPrefix, StringComparison.Ordinal))
            {
                if (activeDefines.Contains(AstcStripConfig.DefineStrip4x4))
                    return true;

                bool stripMedium = activeDefines.Contains(AstcStripConfig.DefineStripMed);
                bool stripThorough = activeDefines.Contains(AstcStripConfig.DefineStripFull);
                return shaderName switch
                {
                    "AstcGpuOrmWeatheredMedium4x4" or "AstcGpuOrmWeatheredNarrow4x4" => stripMedium && stripThorough,
                    "AstcGpuOrmWeatheredThorough4x4" => stripThorough,
                    _ => activeDefines.Contains(AstcStripConfig.DefineStripFast) && stripMedium && stripThorough
                };
            }

            if (IsGradientFourShader(shaderName))
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    (activeDefines.Contains(AstcStripConfig.DefineStripMed) &&
                     activeDefines.Contains(AstcStripConfig.DefineStripFull));

            if (shaderName.StartsWith("AstcHdrFastAtlas", StringComparison.Ordinal))
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4) || activeDefines.Contains(AstcStripConfig.DefineStripFast);

            if (shaderName == "AstcHdrTerminal")
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    (activeDefines.Contains(AstcStripConfig.DefineStripFast) && kernelName == "EncodeTerminalFast") ||
                    (activeDefines.Contains(AstcStripConfig.DefineStripMed) &&
                        (kernelName == "EncodeTerminalMedium" || kernelName == "ResolveTerminalMedium"));

            if (shaderName.StartsWith("AstcHdrFastCaller", StringComparison.Ordinal))
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4) || activeDefines.Contains(AstcStripConfig.DefineStripFast);

            if (shaderName == "AstcHdr4FixedThoroughTrials" || shaderName == "AstcHdrCommandThoroughTrials")
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4) || activeDefines.Contains(AstcStripConfig.DefineStripFull);

            if (shaderName == "AstcHdrMediumStripReset")
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4) || activeDefines.Contains(AstcStripConfig.DefineStripMed);

            if (shaderName.StartsWith("AstcHdrMediumAtlas", StringComparison.Ordinal))
                return activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripMed);

            if (IsHdrFourTiersShader(shaderName))
            {
                if (activeDefines.Contains(AstcStripConfig.DefineStripHdr) ||
                    activeDefines.Contains(AstcStripConfig.DefineStrip4x4))
                    return true;
                if (IsHdrCommandLocalShader(shaderName))
                {
                    if (shaderName == "AstcHdrCommandRoute" && kernelName == "ClassifyHdrRoute")
                        return activeDefines.Contains(AstcStripConfig.DefineStripFull) &&
                            activeDefines.Contains(AstcStripConfig.DefineStripMed);
                    if (shaderName == "AstcHdrCommandFast" || shaderName == "AstcHdrCommandMedium" ||
                        shaderName == "AstcHdrCommandMediumBounded" || shaderName == "AstcHdrCommandMediumDeliver" ||
                        shaderName == "AstcHdrCommandMediumGuardedQ16" || shaderName == "AstcHdrCommandMediumStatic" ||
                        shaderName == "AstcHdrCommandMediumFixedQ4")
                        return activeDefines.Contains(AstcStripConfig.DefineStripMed);
                    return activeDefines.Contains(AstcStripConfig.DefineStripFull);
                }
                if (IsHdrFastPhasesShader(shaderName))
                    return activeDefines.Contains(AstcStripConfig.DefineStripFast) ||
                        (shaderName == "AstcHdrFastLightmapClassify" && kernelName != "ClassifyAnalyticHdrFastRoute");
                return kernelName switch
                {
                    "ClassifyHdrRoute" => activeDefines.Contains(AstcStripConfig.DefineStripFull) &&
                        activeDefines.Contains(AstcStripConfig.DefineStripFast),
                    "EncodeSparseMetadataTail" or "EncodeSparseMetadataQ12" or "RefineSparseQ32" or
                        "RefineLightmapBlockDecode" or "ClassifyHdrEnvironment" or
                        "RefitThoroughEnvironmentFast" or "RefitThoroughLightmapStable" or
                        "RefitHdrLightmapThorough" or "CopyRefinedHdrLightmap" =>
                        activeDefines.Contains(AstcStripConfig.DefineStripFull),
                    "EncodeOpaqueFast" or "ResolveAlphaFast" or "ClassifyFastLightmap" or
                        "EncodeFastLightmap" or "ResolveFastLightmap" =>
                        activeDefines.Contains(AstcStripConfig.DefineStripFast),
                    "EncodeHdrFastQueue" or "ApplyHdrFastDual" or "ResetHdrFastQueue" =>
                        activeDefines.Contains(AstcStripConfig.DefineStripFast) && activeDefines.Contains(AstcStripConfig.DefineStripMed),
                    "EncodeAlphaMedium" or "EncodeFixedWeightMedium" or "RefineSelectiveAlphaMedium" or
                        "SelectHdrRoute" or "SelectHdrEnvironment" or "RefitHdrLightmap" or "EncodeSelectiveRefinement" =>
                        activeDefines.Contains(AstcStripConfig.DefineStripMed),
                    "EncodeAlphaThorough" => activeDefines.Contains(AstcStripConfig.DefineStripFull),
                    "EncodeTextureBrightTail" or "ApplyTextureBrightTail" =>
                        activeDefines.Contains(AstcStripConfig.DefineStripFull),
                    "ResetTextureBrightTail" or "ApplyDirectBrightTail" =>
                        activeDefines.Contains(AstcStripConfig.DefineStripFull) && activeDefines.Contains(AstcStripConfig.DefineStripMed),
                    "EncodeBoundedMedium" => activeDefines.Contains(AstcStripConfig.DefineStripMed) &&
                        activeDefines.Contains(AstcStripConfig.DefineStripFull),
                    _ => false
                };
            }

            if (shaderName == "AstcGpuEncoder_FullGridWeights")
                return activeDefines.Contains(AstcStripConfig.DefineStripFull) ||
                       (kernelName == "RefineFive" && activeDefines.Contains(AstcStripConfig.DefineStrip5x5)) ||
                       (kernelName == "RefineSix" && activeDefines.Contains(AstcStripConfig.DefineStrip6x6));

            if (shaderName == "AstcGpuEncoder_GridCandidates")
            {
                if (activeDefines.Contains(AstcStripConfig.DefineStripMed) && activeDefines.Contains(AstcStripConfig.DefineStripFull))
                    return true;
                string footprintDefine = kernelName switch
                {
                    "EncodeSmallGrid5" => AstcStripConfig.DefineStrip5x5,
                    "EncodeSmallGrid6" => AstcStripConfig.DefineStrip6x6,
                    "EncodeSmallGrid8" or "EncodeBinaryGrid8" => AstcStripConfig.DefineStrip8x8,
                    "EncodeSmallGrid10" => AstcStripConfig.DefineStrip10x10,
                    "EncodeSmallGrid12" => AstcStripConfig.DefineStrip12x12,
                    _ => null
                };
                return footprintDefine != null && activeDefines.Contains(footprintDefine);
            }

            if (shaderName == "AstcGpuEncoder_Directional5" || shaderName == "AstcGpuEncoder_Directional6")
            {
                string footprint = shaderName == "AstcGpuEncoder_Directional5"
                    ? AstcStripConfig.DefineStrip5x5 : AstcStripConfig.DefineStrip6x6;
                return activeDefines.Contains(footprint) ||
                    (activeDefines.Contains(AstcStripConfig.DefineStripMed) && activeDefines.Contains(AstcStripConfig.DefineStripFull));
            }
            if (shaderName == "AstcGpuEncoder_BlockSelection")
                return activeDefines.Contains(AstcStripConfig.DefineStrip5x5) &&
                       activeDefines.Contains(AstcStripConfig.DefineStrip6x6) &&
                       activeDefines.Contains(AstcStripConfig.DefineStrip8x8) &&
                       activeDefines.Contains(AstcStripConfig.DefineStrip10x10) &&
                       activeDefines.Contains(AstcStripConfig.DefineStrip12x12);

            string specializedFastBlock = shaderName switch
            {
                "AstcGpuEncoder_ShortFullGrid" => kernelName switch
                {
                    "EncodeFixedPacked5" or "EncodeFixedRefit5" => AstcStripConfig.DefineStrip5x5,
                    "EncodeFixedPacked6" or "EncodeFixedRefit6" => AstcStripConfig.DefineStrip6x6,
                    _ => null
                },
                "AstcGpuEncoder_SampledEight" => AstcStripConfig.DefineStrip8x8,
                "AstcGpuEncoder_Trial10packed" => AstcStripConfig.DefineStrip10x10,
                "AstcGpuEncoder_Trial12packed" => AstcStripConfig.DefineStrip12x12,
                _ => null
            };
            if (specializedFastBlock != null)
                return activeDefines.Contains(specializedFastBlock) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripFast);

            bool isHdr = shaderName.EndsWith(k_HdrSuffix, StringComparison.Ordinal);
            if (isHdr && activeDefines.Contains(AstcStripConfig.DefineStripHdr))
                return true;

            int suffixStart = k_EncoderShaderPrefix.Length;
            int suffixLen = shaderName.Length - suffixStart - (isHdr ? k_HdrSuffix.Length : 0);
            if (suffixLen <= 0)
                return false;

            string blockTag = shaderName.Substring(suffixStart, suffixLen);
            string blockDefine = blockTag switch
            {
                "4x4" => AstcStripConfig.DefineStrip4x4,
                "4x4Ldr" or "4x4Normal" or "4x4NormalTerminal" or "4x4NormalFusedLoads" or "Natural4x4" or "NaturalThorough4x4" => AstcStripConfig.DefineStrip4x4,
                "5x5" => AstcStripConfig.DefineStrip5x5,
                "6x6" => AstcStripConfig.DefineStrip6x6,
                "8x8" => AstcStripConfig.DefineStrip8x8,
                "10x10" => AstcStripConfig.DefineStrip10x10,
                "12x12" => AstcStripConfig.DefineStrip12x12,
                _ => null,
            };

            if (blockDefine != null && activeDefines.Contains(blockDefine))
                return true;

            if (shaderName is "AstcGpuEncoder_NaturalGeneratedRoute4x4" or "AstcGpuEncoder_NaturalGeneratedFit4x4")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripMed);

            if (shaderName == "AstcGpuEncoder_NaturalThorough4x4")
                return activeDefines.Contains(AstcStripConfig.DefineStripFull);

            if (shaderName == "AstcGpuEncoder_Orm4x4")
            {
                if (activeDefines.Contains(AstcStripConfig.DefineStrip4x4))
                    return true;
                bool stripMedium = activeDefines.Contains(AstcStripConfig.DefineStripMed);
                bool stripFull = activeDefines.Contains(AstcStripConfig.DefineStripFull);
                return kernelName switch
                {
                    "RouteThoroughTexture" or "CompleteThoroughTexture" or "EncodeDenseThorough" or
                    "RouteThoroughTextureStrip" or "CompleteThoroughTextureStrip" or "EncodeDenseThoroughStrip" or
                    "RouteNarrowOrmThorough" or "RouteNarrowOrmThoroughStrip" => stripFull,
                    "ClearWorkCounter" => stripMedium && stripFull,
                    _ => stripMedium,
                };
            }

            if (IsUiPaletteThoroughShader(shaderName))
            {
                if (activeDefines.Contains(AstcStripConfig.DefineStrip4x4))
                    return true;
                bool stripMedium = activeDefines.Contains(AstcStripConfig.DefineStripMed);
                bool stripFull = activeDefines.Contains(AstcStripConfig.DefineStripFull);
                return kernelName switch
                {
                    "FinishPaletteLocalMed" => stripMedium,
                    "SelectAlphaUiPaletteLocal" or "EncodePaletteLocal" => stripMedium && stripFull,
                    _ => stripFull,
                };
            }

            if (shaderName == "AstcGpuEncoder_AlphaEndpoint4x4")
                return activeDefines.Contains(AstcStripConfig.DefineStrip4x4) ||
                    activeDefines.Contains(AstcStripConfig.DefineStripFull);

            if (shaderName == "AstcGpuEncoder_Alpha4x4")
            {
                if (activeDefines.Contains(AstcStripConfig.DefineStrip4x4))
                    return true;
                bool stripMedium = activeDefines.Contains(AstcStripConfig.DefineStripMed);
                bool stripFull = activeDefines.Contains(AstcStripConfig.DefineStripFull);
                return kernelName switch
                {
                    "CompleteScalarMed" or "ResolveAlphaGradientMed" or "ResolveAlphaUiPaletteMed" or "CompleteAlphaCompactMed" or
                        "ResolveAlphaGradientMedStrip" or "CompleteAlphaCompactMedStrip" or
                        "ResetAlphaMediumIndirectStrip" or "RouteScalarIndirectStrip" or "RouteSeparableIndirectStrip" or
                        "CompleteAlphaMediumIndirect" or "CompleteAlphaMediumIndirectStrip" => stripMedium,
                    "SelectAlphaMediumAndGenerated" => stripMedium,
                    "SelectAlphaMediumIndirect" or "RouteScalarIndirect" or "RouteSeparableIndirect" =>
                        stripMedium && stripFull,
                    "SelectAlphaUiPalette" or "SelectAlphaUiPaletteIndirect" or "ResolveAlphaUiPaletteFull" or
                    "CompleteScalarFull" or "ResolveAlphaGradientFull" or "CompleteAlphaCompactFull" or
                        "ResolveAlphaGradientFullStrip" or "CompleteAlphaCompactFullStrip" or "CompleteAlphaThoroughIndirect" => stripFull,
                    _ => stripMedium && stripFull,
                };
            }

            string qualityDefine = kernelName switch
            {
                "EncodeFast" or "EncodeFastSrgb" or "EncodeFastLinear" or "EncodeFastLinearStrip" or "EncodeFastQ5" or "EncodeTerminalNormal" or "EncodeAndDownsampleFastNormal" => AstcStripConfig.DefineStripFast,
                "EncodeMed" or "EncodeMedAligned" or "EncodeMedGather" or "EncodeMedGradient" or
                    "EncodeNaturalMedium" or "ResolveNaturalMedium" or "EncodeNaturalMediumStrip" or
                    "ResolveNaturalMediumStrip" => AstcStripConfig.DefineStripMed,
                "EncodeFull" or "EncodeFullStrip" or "EncodeFullAligned" or "EncodeFullGradient" or
                    "EncodeFullGenerated" or "EncodeFullGeneratedAligned" or "EncodeFullAlignedMoments" => AstcStripConfig.DefineStripFull,
                _ => null,
            };

            return qualityDefine != null && activeDefines.Contains(qualityDefine);
        }

        internal static bool IsAstcComputeShader(string shaderName) =>
            shaderName is "AstcGpuBufferCopy" or "AstcGpuMipGenerator" ||
            IsManagedAstcShader(shaderName);

        internal static bool IsManagedAstcShader(string shaderName) =>
            !string.IsNullOrEmpty(shaderName) && (
                shaderName.StartsWith(k_EncoderShaderPrefix, StringComparison.Ordinal) ||
                shaderName is "AstcGpuHdrMipPair" or "AstcStandardChainEvidence" or "AstcNormalFastMipSuffix"
                    or "AstcHdrFastJoinedAtlas" or "AstcLdrFastJoinedAtlas"
                    or "AstcLdr4GeneratedFourTrials" or "AstcLdr4GeneratedTrialRoutes" ||
                IsHdrFourTiersShader(shaderName) ||
                IsGradientFourShader(shaderName) ||
                IsLdrFastMipAtlasShader(shaderName) ||
                IsUiPaletteThoroughShader(shaderName) ||
                shaderName.StartsWith(k_OrmWeatheredShaderPrefix, StringComparison.Ordinal) ||
                TryParseDedicatedBlockShader(shaderName, out _, out _, out _));

        private static bool TryParseDedicatedBlockShader(
            string shaderName, out bool isHdr, out string blockDefine, out string variant)
        {
            isHdr = false;
            blockDefine = null;
            variant = null;

            int prefixLen;
            if (shaderName.StartsWith("AstcLdr", StringComparison.Ordinal))
            {
                prefixLen = 7;
            }
            else if (shaderName.StartsWith("AstcHdr", StringComparison.Ordinal))
            {
                isHdr = true;
                prefixLen = 7;
            }
            else
            {
                return false;
            }

            if (shaderName.Length <= prefixLen)
                return false;

            int digitsEnd = prefixLen;
            while (digitsEnd < shaderName.Length && char.IsDigit(shaderName[digitsEnd]))
                digitsEnd++;
            if (digitsEnd == prefixLen || digitsEnd >= shaderName.Length)
                return false;

            string blockDigits = shaderName.Substring(prefixLen, digitsEnd - prefixLen);
            blockDefine = blockDigits switch
            {
                "5" => AstcStripConfig.DefineStrip5x5,
                "6" => AstcStripConfig.DefineStrip6x6,
                "8" => AstcStripConfig.DefineStrip8x8,
                "10" => AstcStripConfig.DefineStrip10x10,
                "12" => AstcStripConfig.DefineStrip12x12,
                _ => null,
            };
            if (blockDefine == null)
                return false;

            variant = shaderName.Substring(digitsEnd);
            return variant is "Fast" or "FastOnly" or "Medium" or "Thorough" or "MipAtlas";
        }

        private static bool ShouldStripDedicatedBlockShader(
            string shaderName, bool isHdr, string blockDefine, string variant,
            string kernelName, ICollection<string> activeDefines)
        {
            if (activeDefines.Contains(blockDefine))
                return true;
            if (isHdr && activeDefines.Contains(AstcStripConfig.DefineStripHdr))
                return true;

            bool stripFast = activeDefines.Contains(AstcStripConfig.DefineStripFast);
            bool stripMed = activeDefines.Contains(AstcStripConfig.DefineStripMed);
            bool stripFull = activeDefines.Contains(AstcStripConfig.DefineStripFull);
            if (stripFast && stripMed && stripFull)
                return true;

            string kernel = kernelName ?? string.Empty;
            if (isHdr)
            {
                return variant switch
                {
                    "FastOnly" => stripFast,
                    "MipAtlas" => kernel == "FiveHdrMipEncode1To4_TailFast" && stripFast,
                    "Fast" => (stripMed && stripFull) ||
                        (kernel.EndsWith("CompactQueue", StringComparison.Ordinal)
                            ? stripFull
                            : kernel.EndsWith("ResetQueues", StringComparison.Ordinal)
                                ? false
                                : kernel.Contains("_Med_")
                                    ? stripMed
                                    : shaderName != "AstcHdr5Fast" && stripFull),
                    "Medium" => (stripMed && stripFull) ||
                        (kernel.EndsWith("_Med", StringComparison.Ordinal) ? stripMed : stripFull),
                    _ => false,
                };
            }

            return variant switch
            {
                "MipAtlas" => false,
                "Thorough" => stripFull,
                "Medium" => (stripMed && stripFull) ||
                    (kernel.Contains("_86_Med_") && stripMed),
                "Fast" => kernel.EndsWith("ResetQueues", StringComparison.Ordinal)
                    ? false
                    : (kernel.Contains("_Only") || kernel.Contains("Ex2_2D_"))
                        ? stripFast
                        : (kernel.Contains("_Refit_Med_") || kernel.Contains("Alpha_Med_"))
                            ? stripMed
                            : (stripMed && stripFull),
                _ => false,
            };
        }

        private static bool IsUiPaletteThoroughShader(string shaderName) =>
            shaderName is "AstcGpuUiPaletteThorough" or "AstcGpuUiPaletteSelectLocal" or "AstcGpuUiPaletteThoroughLocal";

        private static bool IsLdrFastMipAtlasShader(string shaderName) =>
            shaderName is "AstcLdrFastMipAtlasGenerate" or "AstcLdrFastMipAtlasEncode" or
                "AstcR400TileGenerate" or "AstcR400TileEncode" or
                "AstcCompactMip4Large" or "AstcCompactMip4Small" or "AstcCompactMip4Encode" or "AstcOrmFastJoinedAtlas" or "AstcOrmFastJoinedAtlasByte";

        private static bool IsHdrFourTiersShader(string shaderName) =>
            shaderName.StartsWith("AstcHdrFastAtlas", StringComparison.Ordinal) ||
            shaderName == "AstcHdrTerminal" ||
            shaderName.StartsWith("AstcHdrFastCaller", StringComparison.Ordinal) ||
            shaderName == "AstcHdrMediumStripReset" ||
            shaderName == "AstcHdr4FixedThoroughTrials" || shaderName == "AstcHdrCommandThoroughTrials" ||
            IsHdrCommandLocalShader(shaderName) ||
                shaderName.StartsWith("AstcHdrMediumAtlas", StringComparison.Ordinal) ||
                IsHdrFastPhasesShader(shaderName) ||
                shaderName == "AstcHdr4TexturePrimary" || shaderName == "AstcHdr4TextureFallback" ||
                shaderName == "AstcHdr4TextureFast" || shaderName == "AstcHdr4LightmapRoute" ||
                shaderName == "AstcHdr4LightmapSparse" || shaderName == "AstcHdr4LightmapTail" ||
                shaderName == "AstcHdr4FastQueue" || shaderName == "AstcHdr4SelectiveMedium" ||
                shaderName == "AstcHdr4FastLightmap" || shaderName == "AstcHdr4ThoroughRefit";

        private static bool IsHdrCommandLocalShader(string shaderName) =>
            shaderName == "AstcHdrCommandRoute" || shaderName == "AstcHdrCommandPrimary" ||
                shaderName == "AstcHdrCommandSparse" || shaderName == "AstcHdrCommandTail" ||
                shaderName == "AstcHdrCommandRefit" || shaderName == "AstcHdrCommandFast" ||
                shaderName == "AstcHdrCommandMedium" || shaderName == "AstcHdrCommandMediumBounded" ||
                shaderName == "AstcHdrCommandMediumDeliver" || shaderName == "AstcHdrCommandMediumGuardedQ16" ||
                shaderName == "AstcHdrCommandMediumStatic" || shaderName == "AstcHdrCommandMediumFixedQ4";

        private static bool IsHdrFastPhasesShader(string shaderName) =>
            shaderName == "AstcHdrFastLightmapClassify" || shaderName == "AstcHdrFastPhaseSplit" ||
                shaderName == "AstcHdrFastPhaseDual" || shaderName == "AstcHdrFastPhaseAlpha";

        private static bool IsGradientFourShader(string shaderName) =>
            shaderName == "AstcLdr4GradientGate" || shaderName == "AstcLdr4GradientLean";

        internal static HashSet<string> GetActiveStripDefines(BuildTargetGroup group)
        {
            if (group == BuildTargetGroup.Unknown)
                group = BuildPipeline.GetBuildTargetGroup(EditorUserBuildSettings.activeBuildTarget);

            string[] rawDefines = GetScriptingDefines(group);
            var result = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i < rawDefines.Length; i++)
            {
                string sym = rawDefines[i]?.Trim();
                if (!string.IsNullOrEmpty(sym) && Array.IndexOf(AllStripDefines, sym) >= 0)
                {
                    result.Add(sym);
                }
            }
            return result;
        }

        internal static void SetStripDefines(BuildTargetGroup group, HashSet<string> stripDefinesToEnable)
        {
            if (group == BuildTargetGroup.Unknown)
                group = BuildPipeline.GetBuildTargetGroup(EditorUserBuildSettings.activeBuildTarget);

            var allDefines = new List<string>();
            string[] existing = GetScriptingDefines(group);
            for (int i = 0; i < existing.Length; i++)
            {
                string sym = existing[i]?.Trim();
                if (string.IsNullOrEmpty(sym))
                    continue;
                if (Array.IndexOf(AllStripDefines, sym) >= 0)
                    continue;
                if (!allDefines.Contains(sym))
                    allDefines.Add(sym);
            }

            for (int i = 0; i < AllStripDefines.Length; i++)
            {
                string sym = AllStripDefines[i];
                if (stripDefinesToEnable != null && stripDefinesToEnable.Contains(sym))
                {
                    allDefines.Add(sym);
                }
            }

            SetScriptingDefines(group, allDefines.ToArray());
        }

        private static string[] GetScriptingDefines(BuildTargetGroup group)
        {
#if UNITY_2021_2_OR_NEWER
            NamedBuildTarget namedTarget = NamedBuildTarget.FromBuildTargetGroup(group);
            PlayerSettings.GetScriptingDefineSymbols(namedTarget, out string[] defines);
            return defines ?? Array.Empty<string>();
#else
            string raw = PlayerSettings.GetScriptingDefineSymbolsForGroup(group);
            return string.IsNullOrEmpty(raw)
                ? Array.Empty<string>()
                : raw.Split(new[] { ';' }, StringSplitOptions.RemoveEmptyEntries);
#endif
        }

        private static void SetScriptingDefines(BuildTargetGroup group, string[] defines)
        {
#if UNITY_2021_2_OR_NEWER
            NamedBuildTarget namedTarget = NamedBuildTarget.FromBuildTargetGroup(group);
            PlayerSettings.SetScriptingDefineSymbols(namedTarget, defines);
#else
            PlayerSettings.SetScriptingDefineSymbolsForGroup(group, string.Join(";", defines));
#endif
        }
    }
}

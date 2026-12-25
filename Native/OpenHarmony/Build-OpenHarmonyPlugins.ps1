param(
    [string]$OhosSdkNative = $env:OHOS_SDK_NATIVE,
    [string]$UnityPluginHeaders = $env:UNITY_PLUGIN_HEADERS,
    [ValidateSet('arm64-v8a', 'x86_64', 'armeabi-v7a')]
    [string[]]$Abis = @('arm64-v8a', 'x86_64'),
    [string]$OutputDir,
    [switch]$CpuOnly,
    [switch]$MetaOnly
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
if (-not $OutputDir) {
    $OutputDir = Join-Path $repoRoot 'Assets/ASTC Encoder/Plugins/OpenHarmony'
}
$outputRoot = [IO.Path]::GetFullPath($OutputDir)

$guidMap = @{
    'OpenHarmony'                            = '9a34092541b043e88a839750a13c716b'
    'arm64-v8a'                              = '72f99aa839df4151aaa0a583a14f8d63'
    'x86_64'                                 = '1b5abda36ff94d31be5ed8cbc6d38145'
    'armeabi-v7a'                            = 'aebf44e830af4b27ac6115389ee00abb'
    'arm64-v8a/libastcenc-neon-shared.so'    = 'eb11c6cced8e456fb0acec41624fbe07'
    'arm64-v8a/libastc-gles-mip-tail.so'     = 'f814c81a76364c3584d0fb075796e0b6'
    'arm64-v8a/libastc-gpu-timestamp.so'     = 'db2a767c3c89493988a27821fd89ed30'
    'x86_64/libastcenc-sse4.1-shared.so'     = '838d2ea9f6b94547869aa423ccb6f86f'
    'x86_64/libastc-gles-mip-tail.so'        = '8e4f886db7e44a79902355c24a8dc0ec'
    'x86_64/libastc-gpu-timestamp.so'        = 'd03711ee909943d092fea7a65e881ae6'
    'armeabi-v7a/libastcenc-none-shared.so'  = '80ed77ee83154fc090ffaa36a44b0403'
}

$cpuMetaMap = @{
    'arm64-v8a'   = 'ARM64'
    'x86_64'      = 'X86_64'
    'armeabi-v7a' = 'ARMv7'
}

function Write-Utf8NoBom([string]$Path, [string]$Content) {
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $normalized = $Content.Replace("`r`n", "`n")
    if (-not $normalized.EndsWith("`n")) {
        $normalized += "`n"
    }
    [IO.File]::WriteAllText($Path, $normalized, $utf8)
}

function Write-FolderMeta([string]$FolderPath, [string]$Guid) {
    $content = @"
fileFormatVersion: 2
guid: $Guid
folderAsset: yes
DefaultImporter:
  externalObjects: {}
  userData: 
  assetBundleName: 
  assetBundleVariant: 
"@
    Write-Utf8NoBom ($FolderPath + '.meta') $content
}

function Write-PluginMeta([string]$SoPath, [string]$Guid, [string]$Cpu, [int]$IsPreloaded) {
    $content = @"
fileFormatVersion: 2
guid: $Guid
PluginImporter:
  externalObjects: {}
  serializedVersion: 2
  iconMap: {}
  executionOrder: {}
  defineConstraints: []
  isPreloaded: $IsPreloaded
  isOverridable: 0
  isExplicitlyReferenced: 0
  validateReferences: 1
  platformData:
  - first:
      : Any
    second:
      enabled: 0
      settings:
        Exclude Android: 1
        Exclude Editor: 1
        Exclude Linux64: 1
        Exclude OSXUniversal: 1
        Exclude OpenHarmony: 0
        Exclude Win: 1
        Exclude Win64: 1
        Exclude iOS: 1
  - first:
      Any: 
    second:
      enabled: 0
      settings: {}
  - first:
      Editor: Editor
    second:
      enabled: 0
      settings:
        CPU: AnyCPU
        DefaultValueInitialized: true
        OS: AnyOS
  - first:
      OpenHarmony: OpenHarmony
    second:
      enabled: 1
      settings:
        CPU: $Cpu
        OpenHarmonySharedLibraryType: Executable
  userData: 
  assetBundleName: 
  assetBundleVariant: 
"@
    Write-Utf8NoBom ($SoPath + '.meta') $content
}

function Sync-OpenHarmonyMetadata([string]$RootDir) {
    if (-not (Test-Path -LiteralPath $RootDir)) {
        return
    }
    Write-FolderMeta $RootDir $guidMap['OpenHarmony']
    foreach ($abi in @('arm64-v8a', 'x86_64', 'armeabi-v7a')) {
        $abiDir = Join-Path $RootDir $abi
        if (-not (Test-Path -LiteralPath $abiDir)) {
            continue
        }
        Write-FolderMeta $abiDir $guidMap[$abi]
        $cpu = $cpuMetaMap[$abi]
        foreach ($soFile in Get-ChildItem -LiteralPath $abiDir -Filter '*.so' -File) {
            $key = "$abi/$($soFile.Name)"
            if (-not $guidMap.ContainsKey($key)) {
                throw "No deterministic GUID registered for OpenHarmony plugin '$key'."
            }
            $preloaded = if ($soFile.Name -like 'libastcenc-*') { 0 } else { 1 }
            Write-PluginMeta $soFile.FullName $guidMap[$key] $cpu $preloaded
        }
    }
}

if ($MetaOnly) {
    Sync-OpenHarmonyMetadata $outputRoot
    Write-Host "[Build-OpenHarmonyPlugins] Synchronized Unity .meta files under $outputRoot"
    return
}

if (-not $OhosSdkNative) {
    throw 'OhosSdkNative is required (pass -OhosSdkNative <path> or set $env:OHOS_SDK_NATIVE).'
}
$sdkNative = (Resolve-Path -LiteralPath $OhosSdkNative).Path
$toolchain = Join-Path $sdkNative 'build/cmake/ohos.toolchain.cmake'
if (-not (Test-Path -LiteralPath $toolchain)) {
    throw "OpenHarmony CMake toolchain not found at $toolchain"
}

$cmakeCandidates = @(
    (Join-Path $sdkNative 'build-tools/cmake/bin/cmake.exe'),
    'cmake'
)
$cmake = $null
foreach ($candidate in $cmakeCandidates) {
    if (Test-Path -LiteralPath $candidate) { $cmake = $candidate; break }
    $cmd = Get-Command $candidate -ErrorAction SilentlyContinue
    if ($cmd) { $cmake = $cmd.Source; break }
}
if (-not $cmake) { throw 'cmake.exe not found in OpenHarmony SDK or PATH.' }

$ninja = $null
$sdkNinja = Join-Path $sdkNative 'build-tools/cmake/bin/ninja.exe'
if (Test-Path -LiteralPath $sdkNinja) {
    $ninja = $sdkNinja
} else {
    $ninjaCmd = Get-Command 'ninja' -ErrorAction SilentlyContinue
    if ($ninjaCmd) { $ninja = $ninjaCmd.Source }
}

$llvmBin = Join-Path $sdkNative 'llvm/bin'
$llvmStrip = Join-Path $llvmBin 'llvm-strip.exe'
$llvmReadelf = Join-Path $llvmBin 'llvm-readelf.exe'
if (-not (Test-Path -LiteralPath $llvmStrip)) {
    throw "llvm-strip.exe not found at $llvmStrip"
}

$buildGpuHelpers = (-not $CpuOnly) -and [bool]$UnityPluginHeaders
if (-not $CpuOnly -and -not $UnityPluginHeaders) {
    Write-Warning 'UnityPluginHeaders was not provided; building CPU astc-encoder libraries only. Pass -UnityPluginHeaders <Editor/Data/PluginAPI> to also build GPU helper plugins.'
}
$resolvedHeaders = $null
if ($buildGpuHelpers) {
    $resolvedHeaders = (Resolve-Path -LiteralPath $UnityPluginHeaders).Path
    if (-not (Test-Path -LiteralPath (Join-Path $resolvedHeaders 'IUnityGraphics.h')) -or
        -not (Test-Path -LiteralPath (Join-Path $resolvedHeaders 'IUnityGraphicsVulkan.h'))) {
        throw "UnityPluginHeaders ($resolvedHeaders) must contain IUnityGraphics.h and IUnityGraphicsVulkan.h."
    }
}

$submoduleDir = Join-Path $repoRoot 'ThirdParty/astc-encoder'
if (-not (Test-Path -LiteralPath (Join-Path $submoduleDir 'CMakeLists.txt'))) {
    throw "ThirdParty/astc-encoder submodule is not initialized at $submoduleDir."
}

$workDir = Join-Path ([IO.Path]::GetTempPath()) ("astc-ohos-build-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null

function Invoke-Checked([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Command failed with exit code $LASTEXITCODE : $Exe $($Arguments -join ' ')"
    }
}

function Assert-NoAndroidBionicDeps([string]$SoPath) {
    if (-not (Test-Path -LiteralPath $llvmReadelf)) { return }
    $dyn = (& $llvmReadelf -d $SoPath) -join "`n"
    if ($dyn -match 'NEEDED.*\[(liblog\.so|libandroid\.so|libc\+\+_shared\.so)\]') {
        throw "Unexpected non-OHOS or shared-STL dependency detected in $SoPath : $($Matches[0])"
    }
}

try {
    foreach ($abi in ($Abis | Select-Object -Unique)) {
        $abiOutDir = Join-Path $outputRoot $abi
        New-Item -ItemType Directory -Path $abiOutDir -Force | Out-Null

        switch ($abi) {
            'arm64-v8a' {
                $isaFlag = '-DASTCENC_ISA_NEON=ON'
                $target = 'astcenc-neon-shared'
                $soName = 'libastcenc-neon-shared.so'
            }
            'x86_64' {
                $isaFlag = '-DASTCENC_ISA_SSE41=ON'
                $target = 'astcenc-sse4.1-shared'
                $soName = 'libastcenc-sse4.1-shared.so'
            }
            'armeabi-v7a' {
                $isaFlag = '-DASTCENC_ISA_NONE=ON'
                $target = 'astcenc-none-shared'
                $soName = 'libastcenc-none-shared.so'
            }
        }

        Write-Host "[Build-OpenHarmonyPlugins] Building CPU $soName ($abi)..."
        $cpuBuildDir = Join-Path $workDir "astcenc-$abi"
        $cmakeArgs = @(
            '-S', $submoduleDir,
            '-B', $cpuBuildDir,
            "-DCMAKE_TOOLCHAIN_FILE=$toolchain",
            '-DOHOS_PLATFORM=OHOS',
            "-DOHOS_ARCH=$abi",
            '-DOHOS_STL=c++_static',
            '-DCMAKE_BUILD_TYPE=Release',
            '-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,max-page-size=16384',
            '-DASTCENC_CLI=OFF',
            '-DASTCENC_SHAREDLIB=ON',
            $isaFlag,
            '-DASTCENC_WERROR=OFF'
        )
        if ($ninja) {
            $cmakeArgs += @('-G', 'Ninja', "-DCMAKE_MAKE_PROGRAM=$ninja")
        }
        Invoke-Checked $cmake $cmakeArgs
        Invoke-Checked $cmake @('--build', $cpuBuildDir, '--target', $target, '--parallel')

        $builtCpu = Get-ChildItem -LiteralPath $cpuBuildDir -Filter $soName -Recurse -File | Select-Object -First 1
        if (-not $builtCpu) { throw "Expected CPU plugin $soName was not produced for $abi." }
        $dstCpu = Join-Path $abiOutDir $soName
        Copy-Item -LiteralPath $builtCpu.FullName -Destination $dstCpu -Force
        Invoke-Checked $llvmStrip @('--strip-unneeded', $dstCpu)
        Assert-NoAndroidBionicDeps $dstCpu

        if ($buildGpuHelpers -and ($abi -eq 'arm64-v8a' -or $abi -eq 'x86_64')) {
            Write-Host "[Build-OpenHarmonyPlugins] Building GPU helper plugins ($abi)..."
            $gpuBuildDir = Join-Path $workDir "gpu-$abi"
            $gpuArgs = @(
                '-S', $PSScriptRoot,
                '-B', $gpuBuildDir,
                "-DCMAKE_TOOLCHAIN_FILE=$toolchain",
                '-DOHOS_PLATFORM=OHOS',
                "-DOHOS_ARCH=$abi",
                '-DOHOS_STL=c++_static',
                '-DCMAKE_BUILD_TYPE=Release',
                "-DUNITY_PLUGIN_HEADERS=$resolvedHeaders"
            )
            if ($ninja) {
                $gpuArgs += @('-G', 'Ninja', "-DCMAKE_MAKE_PROGRAM=$ninja")
            }
            Invoke-Checked $cmake $gpuArgs
            Invoke-Checked $cmake @('--build', $gpuBuildDir, '--parallel')

            foreach ($helper in @('libastc-gles-mip-tail.so', 'libastc-gpu-timestamp.so')) {
                $builtHelper = Get-ChildItem -LiteralPath $gpuBuildDir -Filter $helper -Recurse -File | Select-Object -First 1
                if (-not $builtHelper) { throw "Expected GPU helper plugin $helper was not produced for $abi." }
                $dstHelper = Join-Path $abiOutDir $helper
                Copy-Item -LiteralPath $builtHelper.FullName -Destination $dstHelper -Force
                Invoke-Checked $llvmStrip @('--strip-unneeded', $dstHelper)
                Assert-NoAndroidBionicDeps $dstHelper
            }
        }
    }

    Sync-OpenHarmonyMetadata $outputRoot
    Write-Host "[Build-OpenHarmonyPlugins] Built and installed OpenHarmony plugins under $outputRoot"
    Get-ChildItem -LiteralPath $outputRoot -Recurse -Filter '*.so' -File | Select-Object FullName, Length
}
finally {
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

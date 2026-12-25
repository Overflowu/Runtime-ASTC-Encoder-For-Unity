param(
    [Parameter(Mandatory)][string]$Editor,
    [Parameter(Mandatory)][string]$SparkCheckout,
    [Parameter(Mandatory)][string]$Stage,
    [string]$ApplicationId = 'com.aperture.astc.standard',
    [string]$GradleJava,
    [string]$GradleLauncher,
    [string]$Aapt2,
    [string]$Manifest = "$PSScriptRoot/../../docs/benchmarks/astc-standard-corpus-v1.json",
    [string]$ShaderCache,
    [string]$SeedShaderCache,
    [string]$AssetOverlay,
    [ValidateSet('4x4', '5x5', '6x6', '8x8', '10x10', '12x12')][string]$BenchmarkBlock
)

$ErrorActionPreference = 'Stop'
if ($GradleJava -and (Test-Path -LiteralPath $GradleJava -PathType Container)) {
    $GradleJava = Join-Path $GradleJava 'bin/java.exe'
}
if ($GradleJava) {
    $GradleJava = (Get-Command $GradleJava -CommandType Application -ErrorAction Stop).Source
}
$root = (Resolve-Path "$PSScriptRoot/../..").Path
$pin = '2631cc8b73b6b2566e78bcf2246a4135c6d22cca'
$sparkPath = 'Packages/com.ludicon.spark'
$timerPath = 'Assets/ASTC Encoder/Plugins/Android/arm64-v8a/libastc-gpu-timestamp.so'
$timerEntry = 'lib/arm64-v8a/libastc-gpu-timestamp.so'
$manifestSha = (Get-FileHash -LiteralPath $Manifest).Hash.ToLowerInvariant()
$sparkHead = & git -C $SparkCheckout rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $sparkHead -ne $pin) { throw "Check out Spark $pin before building." }
$sparkStatus = & git -C $SparkCheckout status --porcelain --untracked-files=all -- $sparkPath
if ($LASTEXITCODE -ne 0 -or $sparkStatus) { throw 'The pinned Spark package has local changes.' }
if (Test-Path -LiteralPath $Stage) { throw 'Use a new staging directory.' }
if ($ApplicationId -notmatch '^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$') {
    throw 'Invalid Android application ID.'
}

$overlayPath = $null
if ($AssetOverlay) {
    $overlayPath = (Resolve-Path -LiteralPath $AssetOverlay).Path
    foreach ($metaFile in Get-ChildItem -LiteralPath $overlayPath -Filter '*.meta' -File -Recurse) {
        if ([IO.File]::ReadAllText($metaFile.FullName) -notmatch '(?m)^guid: [0-9a-f]{32}\r?$') {
            throw "Invalid Unity asset GUID in $($metaFile.FullName)"
        }
    }
}
$project = [IO.Directory]::CreateDirectory(([IO.Path]::GetFullPath($Stage))).FullName
function Copy-Tree($source, $destination) {
    & robocopy $source $destination /E /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "Could not copy $source." }
}
foreach ($part in 'Assets', 'Packages', 'ProjectSettings') {
    Copy-Tree (Join-Path $root $part) (Join-Path $project $part)
}
if ($overlayPath) { Copy-Tree $overlayPath (Join-Path $project 'Assets') }
Copy-Tree (Join-Path $SparkCheckout $sparkPath) (Join-Path $project $sparkPath)
# Spark uses a renamed enum in Unity 2023.2. The compatibility branch does not touch the encoder.
$sparkSource = Join-Path $project "$sparkPath/Runtime/Spark.cs"
$sparkText = [IO.File]::ReadAllText($sparkSource)
$formatCheck = '        return SystemInfo.IsFormatSupported(GetCompressedFormat(format, false), GraphicsFormatUsage.Sample);'
if (!$sparkText.Contains($formatCheck)) { throw 'Pinned Spark compatibility branch could not be applied.' }
$compatibleCheck = @"
#if UNITY_2023_2_OR_NEWER
$formatCheck
#else
        return SystemInfo.IsFormatSupported(GetCompressedFormat(format, false), FormatUsage.Sample);
#endif
"@
[IO.File]::WriteAllText($sparkSource, $sparkText.Replace($formatCheck, $compatibleCheck))

$settings = Join-Path $project 'ProjectSettings/ProjectSettings.asset'
$projectSettings = [IO.File]::ReadAllText($settings)
$projectSettings = [regex]::Replace($projectSettings, '(?m)(^  applicationIdentifier:\r?\n    Android: )\S+', ('${1}' + $ApplicationId))
$projectSettings = [regex]::Replace($projectSettings, '(?m)^  overrideDefaultApplicationIdentifier: 0', '  overrideDefaultApplicationIdentifier: 1')
[IO.File]::WriteAllText($settings, $projectSettings)

$evidence = [IO.Directory]::CreateDirectory("$project/Evidence").FullName
function Write-Fingerprints($base, $directories, $output) {
    $files = [ordered]@{}
    foreach ($directory in $directories) {
        Get-ChildItem -LiteralPath (Join-Path $base $directory) -Recurse -File | Sort-Object FullName | ForEach-Object {
            $relative = $_.FullName.Substring($base.Length + 1).Replace('\', '/')
            $files[$relative] = (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant()
        }
    }
    $files | ConvertTo-Json | Set-Content -LiteralPath $output -Encoding UTF8
    (Get-FileHash -LiteralPath $output).Hash.ToLowerInvariant()
}
$encoderSha = Write-Fingerprints $project @('Assets', 'ProjectSettings', 'Packages') "$evidence/source-files.json"
$sparkSha = Write-Fingerprints $project @($sparkPath) "$evidence/spark-files.json"
$timerSha = (Get-FileHash -LiteralPath (Join-Path $project $timerPath)).Hash.ToLowerInvariant()

function Get-ShaderSourceFingerprints($manifestPath) {
    (Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json).PSObject.Properties |
        Where-Object Name -Match '\.(compute|shader|hlsl|cginc|glsl|metal)(\.meta)?$' |
        Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Value)" }
}

$reusedShaderCache = $false
if ($ShaderCache) {
    $resolvedCache = (Resolve-Path -LiteralPath $ShaderCache).Path
    $previousProject = Split-Path (Split-Path $resolvedCache -Parent) -Parent
    $previousSources = Join-Path $previousProject 'Evidence/source-files.json'
    $previousIdentity = Join-Path $previousProject 'Evidence/build-identity.json'
    $currentSources = @(Get-ShaderSourceFingerprints "$evidence/source-files.json")
    $cacheIdentity = if (Test-Path -LiteralPath $previousIdentity) {
        Get-Content -Raw -LiteralPath $previousIdentity | ConvertFrom-Json
    }
    $hasVerifiedCache = $cacheIdentity.PSObject.Properties['ReusedShaderCache'] -and
        [string]$cacheIdentity.BenchmarkBlock -eq [string]$BenchmarkBlock
    if ($hasVerifiedCache -and (Test-Path -LiteralPath $previousSources) -and $currentSources.Count -gt 0) {
        $cachedSources = @(Get-ShaderSourceFingerprints $previousSources)
        if ($cachedSources.Count -gt 0 -and !(Compare-Object $cachedSources $currentSources -CaseSensitive)) {
            foreach ($part in 'compute', 'shader') {
                Copy-Tree (Join-Path $resolvedCache $part) (Join-Path $project "Library/ShaderCache/$part")
            }
            $reusedShaderCache = $true
        }
    }
    if (!$reusedShaderCache) {
        Write-Host 'Shader sources differ or cache provenance is unavailable. Compiling with a fresh shader cache.'
    }
}
if (!$reusedShaderCache -and $SeedShaderCache) {
    $resolvedSeed = (Resolve-Path -LiteralPath $SeedShaderCache).Path
    foreach ($part in 'compute', 'shader') {
        $partPath = Join-Path $resolvedSeed $part
        if (Test-Path -LiteralPath $partPath) {
            Copy-Tree $partPath (Join-Path $project "Library/ShaderCache/$part")
        }
    }
}

$apk = Join-Path $evidence 'astc-acceptance.apk'
$log = Join-Path $evidence 'editor.log'
$options = @('-batchmode', '-nographics', '-quit', '-projectPath', ('"' + $project + '"'),
    '-buildTarget', 'Android', '-executeMethod', 'Aperture.Astcenc.Editor.CIBuildScript.Build',
    '-astcAcceptance', '-customBuildPath', ('"' + $apk + '"'), '-customBuildName', 'AstcAcceptance', '-logFile', ('"' + $log + '"'))
if ($BenchmarkBlock) { $options += @('-astcAcceptanceBlock', $BenchmarkBlock) }
$process = Start-Process $Editor -ArgumentList $options -Wait -PassThru -WindowStyle Hidden
if (Select-String -LiteralPath $log -Pattern '^Shader error in ' -Quiet) {
    throw "Shader compilation failed. See $log."
}
if (!(Test-Path -LiteralPath $apk)) {
    $gradle = "$project/Library/Bee/Android/Prj/IL2CPP/Gradle"
    $packagingFailure = Select-String -LiteralPath $log -SimpleMatch -Quiet -Pattern @(
        'Minimum supported Gradle version is 7.5',
        'Gradle build daemon has been stopped: stop command received'
    )
    if (!$GradleJava -or !$GradleLauncher -or !$Aapt2 -or !$packagingFailure -or
        !(Test-Path -LiteralPath "$gradle/settings.gradle")) {
        throw "Editor build failed (exit $($process.ExitCode)). See $log."
    }
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $GradleJava -classpath $GradleLauncher org.gradle.launcher.GradleMain --offline --no-daemon -p $gradle `
            '-Dorg.gradle.jvmargs=-Xmx4096m' "-Pandroid.aapt2FromMavenOverride=$Aapt2" assembleRelease *> "$evidence/gradle.log"
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($LASTEXITCODE -ne 0) { throw 'Gradle fallback failed.' }
    Copy-Item -LiteralPath "$gradle/launcher/build/outputs/apk/release/launcher-release.apk" -Destination $apk
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead($apk)
$computeAssets = [ordered]@{}
try {
    $entry = $zip.GetEntry($timerEntry)
    if (!$entry) { throw 'The acceptance APK is missing the ARM64 timestamp plugin.' }
    $stream = $entry.Open()
    try { $packagedSha = (Get-FileHash -InputStream $stream).Hash.ToLowerInvariant() }
    finally { $stream.Dispose() }
    if ($packagedSha -ne $timerSha) { throw 'The packaged timestamp plugin differs from the staged build input.' }
    $resources = Join-Path $project 'Assets/ASTC Encoder/Runtime/Resources'
    foreach ($meta in Get-ChildItem -LiteralPath $resources -Filter '*.compute.meta' -File | Sort-Object Name) {
        $guid = Select-String -LiteralPath $meta.FullName -Pattern '^guid: ([0-9a-f]{32})$'
        if (!$guid) { continue }
        $shaderEntry = $zip.GetEntry("assets/bin/Data/$($guid.Matches[0].Groups[1].Value)")
        if (!$shaderEntry) { continue }
        $stream = $shaderEntry.Open()
        try { $computeAssets[$meta.BaseName] = (Get-FileHash -InputStream $stream).Hash.ToLowerInvariant() }
        finally { $stream.Dispose() }
    }
}
finally { $zip.Dispose() }

$identity = [ordered]@{
    ApplicationId = $ApplicationId
    BenchmarkBlock = $BenchmarkBlock
    ApkSha256 = (Get-FileHash -LiteralPath $apk).Hash.ToLowerInvariant()
    EncoderSourceSha256 = $encoderSha
    SparkRevision = $pin
    SparkPackageSha256 = $sparkSha
    TimerPluginSha256 = $timerSha
    ManifestSha256 = $manifestSha
    ReusedShaderCache = $reusedShaderCache
    PackagedComputeShaderSha256 = $computeAssets
}
$identity | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath "$evidence/build-identity.json" -Encoding UTF8
Get-Item -LiteralPath $apk

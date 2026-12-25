param(
    [ValidateSet('calibration', 'development', 'holdout')][string]$Suite = 'development',
    [ValidateSet('vulkan', 'gles')][string[]]$Api = @('vulkan', 'gles'),
    [string]$Serial,
    [string]$Apk,
    [string]$Output,
    [string]$BuildIdentity,
    [string]$FreezeRecord,
    [string]$PreflightReport,
    [string]$Package = 'com.aperture.astc.public221',
    [string]$Python = 'python',
    [switch]$ListOnly
)

$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $PSScriptRoot '../../docs/benchmarks/general-corpus-v1.json'
$manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
$split = if ($Suite -eq 'holdout') { 'holdout' } else { 'development' }

$inputs = @(
    if ($Suite -ne 'calibration') {
        foreach ($asset in $manifest.assets | Where-Object split -eq $split) {
            foreach ($size in $asset.sizes) {
                [pscustomobject]@{ Asset = $asset.id; Size = $size }
            }
        }
    }
    if ($split -eq 'development') {
        foreach ($asset in $manifest.quality.frequency_regression.inputs) {
            [pscustomobject]@{ Asset = $asset; Size = $manifest.quality.frequency_regression.size }
        }
    }
)
$forward = $inputs
$reverse = $inputs.Clone()
[array]::Reverse($reverse)
$schedule = @(
    foreach ($graphicsApi in $Api | Select-Object -Unique) {
        foreach ($order in 'AB', 'BA') {
            $cases = if ($order -eq 'AB') { $forward } else { $reverse }
            foreach ($case in $cases) {
                [pscustomobject]@{ Api = $graphicsApi; Order = $order; Asset = $case.Asset; Size = $case.Size }
            }
        }
    }
)
if ($ListOnly) {
    $schedule
    return
}
if (!$Serial -or !$Apk -or !$Output) {
    throw 'Serial, Apk and Output are required when running the matrix.'
}
if ($Suite -eq 'holdout' -and (!$BuildIdentity -or !$FreezeRecord -or !$PreflightReport)) {
    throw 'Holdout requires the frozen build identity, its freeze record and the M0 preflight report.'
}

$apkPath = (Resolve-Path -LiteralPath $Apk).Path
$apkHash = (Get-FileHash -LiteralPath $apkPath).Hash.ToLowerInvariant()
$manifestHash = (Get-FileHash -LiteralPath $manifestPath).Hash.ToLowerInvariant()
$binding = [ordered]@{
    Suite = $Suite
    Serial = $Serial
    ApplicationId = $Package
    ApkSha256 = $apkHash
    ManifestSha256 = $manifestHash
    Schedule = $schedule
}
if ($Suite -eq 'holdout') {
    $preflight = Get-Content -Raw -LiteralPath $PreflightReport | ConvertFrom-Json
    if ($preflight.m0_pass -ne $true -or $preflight.build.ApkSha256 -ne $apkHash -or
        $preflight.manifest_sha256 -ne $manifestHash -or $preflight.serial -ne $Serial) {
        throw 'M0 preflight must pass for the same APK, manifest and device.'
    }
    foreach ($field in 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkPackageSha256') {
        $binding[$field] = $preflight.build.$field
    }
    $identity = Get-Content -Raw -LiteralPath $BuildIdentity | ConvertFrom-Json
    $freeze = Get-Content -Raw -LiteralPath $FreezeRecord | ConvertFrom-Json
    foreach ($field in 'ApkSha256', 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkPackageSha256') {
        if ($identity.$field -ne $binding[$field] -or $freeze.$field -ne $binding[$field]) {
            throw 'M0 preflight, build identity and freeze fingerprints differ.'
        }
    }
}
$bindingJson = $binding | ConvertTo-Json -Depth 6 -Compress
New-Item -ItemType Directory -Path $Output -Force | Out-Null
$directory = (Resolve-Path -LiteralPath $Output).Path
$planPath = Join-Path $directory 'plan.json'
if (Test-Path -LiteralPath $planPath) {
    if ((Get-Content -Raw -LiteralPath $planPath).Trim() -cne $bindingJson) {
        throw 'The requested matrix differs from the existing plan.'
    }
} else {
    Set-Content -LiteralPath $planPath -Value $bindingJson -Encoding UTF8
}

$runCase = Join-Path $PSScriptRoot 'run-astc-acceptance-case.ps1'
$index = 0
foreach ($case in $schedule) {
    $index++
    $name = '{0:d3}-{1}-{2}-{3}-{4}' -f $index, $case.Api, $case.Order, $case.Asset, $case.Size
    $completion = Join-Path $directory "$name.completed.json"
    if (Test-Path -LiteralPath $completion) {
        $completed = Get-Content -Raw -LiteralPath $completion | ConvertFrom-Json
        $reportPath = Join-Path $completed.Capture 'report.json'
        if (!(Test-Path -LiteralPath $reportPath) -or (Get-FileHash -LiteralPath $reportPath).Hash -ne $completed.ReportSha256) {
            throw "Previously measured capture changed ($reportPath)."
        }
        continue
    }
    $attempt = @(Get-ChildItem -LiteralPath $directory -Directory -Filter "$name-attempt-*").Count + 1
    $capture = Join-Path $directory "$name-attempt-$attempt"
    $params = @{
        Serial = $Serial
        Api = $case.Api
        Asset = $case.Asset
        Size = $case.Size
        Output = $capture
        Apk = $apkPath
        Split = $split
        ReverseOrder = $case.Order -eq 'BA'
        Calibration = $Suite -eq 'calibration'
        Package = $Package
        Python = $Python
    }
    if ($BuildIdentity) { $params.BuildIdentity = $BuildIdentity }
    if ($FreezeRecord) { $params.FreezeRecord = $FreezeRecord }
    & $runCase @params | Out-Host
    $reportPath = Join-Path $capture 'report.json'
    $report = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json
    if ($report.Cases | Where-Object { $_.ThermalStart -ne 0 -or $_.ThermalMax -ge 2 }) {
        throw "Thermal status invalidated $capture. Resume the same plan after the device cools."
    }
    $completed = [ordered]@{ Capture = $capture; ReportSha256 = (Get-FileHash -LiteralPath $reportPath).Hash }
    $completed | ConvertTo-Json | Set-Content -LiteralPath "$completion.pending" -Encoding UTF8
    Move-Item -LiteralPath "$completion.pending" -Destination $completion -Force
}

$captures = @(Get-ChildItem -LiteralPath $directory -File -Filter '*.completed.json' | Sort-Object Name | ForEach-Object {
    (Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json).Capture
})
ConvertTo-Json -InputObject $captures | Set-Content -LiteralPath (Join-Path $directory 'captures.json') -Encoding UTF8
$captures

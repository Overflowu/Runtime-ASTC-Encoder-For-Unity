param(
    [Parameter(Mandatory)][string]$Serial,
    [Parameter(Mandatory)][ValidateSet('vulkan', 'gles')][string]$Api,
    [Parameter(Mandatory)][string]$Asset,
    [Parameter(Mandatory)][int]$Size,
    [Parameter(Mandatory)][string]$Output,
    [Parameter(Mandatory)][string]$Apk,
    [ValidateSet('development', 'holdout')][string]$Split = 'development',
    [ValidateSet('', 'Fast', 'Medium', 'Thorough')][string]$DirectTier = '',
    [switch]$ReverseOrder,
    [switch]$Calibration,
    [switch]$ProbeGpuTimer,
    [string]$BuildIdentity,
    [string]$FreezeRecord,
    [string]$Package = 'com.aperture.astc.public221',
    [string]$Python = 'python',
    [int]$TimeoutSeconds = 420
)

$ErrorActionPreference = 'Stop'
$apkPath = (Resolve-Path -LiteralPath $Apk).Path
$apkSha = (Get-FileHash -LiteralPath $apkPath).Hash.ToLowerInvariant()
$manifest = Join-Path $PSScriptRoot '../../docs/benchmarks/general-corpus-v1.json'
$manifestSha = (Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant()
$expectedApi = if ($Api -eq 'vulkan') { 'Vulkan' } else { 'OpenGLES3' }
$sparkRevision = '2631cc8b73b6b2566e78bcf2246a4135c6d22cca'
$boundary = 'public-direct-encode-and-texture-copy'

function Invoke-Device {
    $result = & adb -s $Serial @args
    if ($LASTEXITCODE -ne 0) { throw "ADB failed (exit $LASTEXITCODE)." }
    $result
}

if ($Split -eq 'holdout' -and (!$BuildIdentity -or !$FreezeRecord -or $Calibration -or $ProbeGpuTimer -or $DirectTier)) {
    throw 'Holdout captures require the frozen build identity and the complete matrix.'
}
if (Test-Path -LiteralPath $Output) { throw "Capture path already exists ($Output)." }
if ($BuildIdentity) {
    $identity = Get-Content -LiteralPath $BuildIdentity -Raw | ConvertFrom-Json
    if ($identity.ApkSha256 -ne $apkSha -or $identity.ManifestSha256 -ne $manifestSha -or
        $identity.ApplicationId -ne $Package -or $identity.SparkRevision -ne $sparkRevision) {
        throw 'The APK, manifest or Spark revision does not match the build identity.'
    }
}

$prepare = @($Asset, $Size, $Output, '--split', $Split)
if ($ReverseOrder) { $prepare += '--reverse' }
& $Python (Join-Path $PSScriptRoot 'prepare-astc-acceptance-input.py') @prepare
if ($LASTEXITCODE -ne 0) { throw 'Acceptance input preparation failed.' }
$folder = (Resolve-Path -LiteralPath $Output).Path
$configPath = Join-Path $folder 'case.json'
$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
$config | Add-Member ExpectedApi $expectedApi
$config | Add-Member DirectTier $DirectTier
$config | Add-Member Calibration ([bool]$Calibration)
$config | Add-Member ProbeGpuTimer ([bool]$ProbeGpuTimer)
$config | ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8

function Get-InstalledApkSha {
    $paths = @(& adb -s $Serial shell pm path $Package)
    if ($LASTEXITCODE -ne 0) { return }
    $path = $paths | Where-Object { $_ -like 'package:*/base.apk' } | Select-Object -First 1
    if ($path) { return ((Invoke-Device shell sha256sum $path.Substring(8)) -split '\s+')[0] }
}

if ((Get-InstalledApkSha) -ne $apkSha) {
    Invoke-Device install -r $apkPath
    if ((Get-InstalledApkSha) -ne $apkSha) { throw 'Installed APK hash mismatch.' }
}

$remote = "/sdcard/Android/data/$Package/files"
Invoke-Device shell am force-stop $Package
Invoke-Device shell mkdir -p $remote
Invoke-Device push (Join-Path $folder 'input.rgba') "$remote/input.rgba"
Invoke-Device push $configPath "$remote/astc-acceptance-case.json"

$battery = (Invoke-Device shell dumpsys battery) -join "`n"
$thermal = (Invoke-Device shell dumpsys thermalservice) -join "`n"
$brightnessMode = (Invoke-Device shell settings get system screen_brightness_mode).Trim()
$brightness = if ($brightnessMode -eq '0') { (Invoke-Device shell settings get system screen_brightness).Trim() }
$batteryPercent = if ($battery -match '(?m)^\s*level:\s*(\d+)') { [int]$Matches[1] }
$charging = if ($battery -match '(?m)^\s*status:\s*(\d+)') { $Matches[1] -in '2', '5' -and $battery -match '(?m)powered:\s*true' }
$battery | Set-Content -LiteralPath "$folder/battery-before.txt"
$thermal | Set-Content -LiteralPath "$folder/thermal-before.txt"
if ($Split -eq 'holdout' -and ($batteryPercent -lt 50 -or $charging -ne $false -or !$brightness -or
    $thermal -notmatch '(?m)^Thermal Status:\s*0\s*$')) {
    Invoke-Device shell rm "$remote/astc-acceptance-case.json"
    throw 'Current battery, charging, brightness or thermal state violates the acceptance protocol.'
}

$started = [DateTimeOffset]::UtcNow
$metadata = [ordered]@{
    StartedUtc = $started.ToString('o')
    Serial = $Serial
    ApkSha256 = $apkSha
    ManifestSha256 = $manifestSha
    SparkRevision = $sparkRevision
    TimingBoundary = $boundary
    BatteryPercent = $batteryPercent
    Charging = $charging
    Brightness = $brightness
}
if ($BuildIdentity) {
    foreach ($field in 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkPackageSha256') {
        $metadata[$field] = $identity.$field
    }
}
if ($Split -eq 'holdout') {
    $freezePath = (Resolve-Path -LiteralPath $FreezeRecord).Path
    $freeze = Get-Content -LiteralPath $freezePath -Raw | ConvertFrom-Json
    foreach ($field in 'ApkSha256', 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkPackageSha256') {
        if ($freeze.$field -ne $metadata[$field]) { throw 'Frozen build fingerprints differ from the capture.' }
    }
    if ([DateTimeOffset]::Parse($freeze.FrozenUtc) -ge $started) {
        throw 'Freeze the build before starting a holdout capture.'
    }
    $exposure = [ordered]@{
        RunId = $config.RunId
        StartedUtc = $metadata.StartedUtc
        AssetId = $Asset
        Size = $Size
        Api = $expectedApi
        Order = if ($ReverseOrder) { 'BA' } else { 'AB' }
    }
    $exposure | ConvertTo-Json | Set-Content -LiteralPath "$folder/holdout-exposure.json" -Encoding UTF8
    $freeze.Exposures = @($freeze.Exposures) + @($exposure)
    $freeze | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath "$freezePath.pending" -Encoding UTF8
    Move-Item -LiteralPath "$freezePath.pending" -Destination $freezePath -Force
}
$deviceStart = (Invoke-Device shell date '+%m-%d\ %H:%M:%S.000').Trim()
Invoke-Device shell "am start -W -n $Package/com.unity3d.player.UnityPlayerActivity --es unity '-force-$Api'"
$deadline = $started.AddSeconds($TimeoutSeconds)
$done = "\[ASTC_ACCEPTANCE_DONE\] $($config.RunId)"
do {
    Start-Sleep -Seconds 2
    $log = Invoke-Device logcat -d -T $deviceStart -v threadtime 'Tuanjie:V' 'Unity:V' 'AndroidRuntime:E' '*:S'
    if ($log -match "$done|\[ASTC_ACCEPTANCE_FAILED\]|FATAL EXCEPTION") { break }
} while ([DateTimeOffset]::UtcNow -lt $deadline)
$log | Set-Content -LiteralPath "$folder/logcat.txt"
Invoke-Device shell dumpsys thermalservice | Set-Content -LiteralPath "$folder/thermal-after.txt"
if (!($log -match $done)) { throw "Acceptance case incomplete. See $folder/logcat.txt." }
Invoke-Device pull "$remote/$($config.RunId)/." $folder
$reportPath = Join-Path $folder 'report.json'
$report = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json
if ($report.Api -ne $expectedApi -or $report.RunId -ne $config.RunId -or $report.DeviceModel -ne 'Xiaomi 23127PN0CC') {
    throw 'Unexpected device, graphics API or run identity.'
}
$metadata.ReportSha256 = (Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant()
$metadata | ConvertTo-Json | Set-Content -LiteralPath "$folder/direct-run.json" -Encoding UTF8

foreach ($row in $report.Cases) {
    $samples = @($row.DeviceMs | Sort-Object)
    [PSCustomObject]@{
        Mode = $row.ArtifactId
        Samples = $samples.Count
        P50Ms = if ($samples.Count -eq 60) { ($samples[29] + $samples[30]) / 2 }
        P95Ms = if ($samples.Count -eq 60) { $samples[56] }
        MaxArmByteDifference = $row.MaxArmByteDifference
        Failure = $row.Failure
    }
}

param(
    [Parameter(Mandatory)]
    [ValidateSet('4x4', '5x4', '5x5', '6x5', '6x6', '8x5', '8x6', '8x8', '10x5', '10x6', '10x8', '10x10', '12x10', '12x12')]
    [string]$Block,
    [ValidateSet('vulkan', 'gles')][string[]]$Api = @('vulkan', 'gles'),
    [string[]]$Asset,
    [string]$Serial,
    [string]$Apk,
    [string]$Output,
    [string]$BuildIdentity,
    [string]$ExpectedSuite,
    [string]$Package = 'com.aperture.astc.standard',
    [string]$Python = 'python',
    [ValidateRange(15, 1800)][int]$TimeoutSeconds = 420,
    [switch]$IncludeMips,
    [switch]$ProbeMipCopy,
    [ValidateSet(0, 8, 16, 32)][int]$TiledStreamingStripHeight = 0,
    [ValidateSet('Fast', 'Medium', 'Thorough')][string]$TiledStreamingTier,
    [switch]$ListOnly
)

$ErrorActionPreference = 'Stop'
if (($TiledStreamingStripHeight -and ($Block -cne '4x4' -or $ProbeMipCopy)) -or
    ($TiledStreamingTier -and !$TiledStreamingStripHeight)) {
    throw 'Opt-in tiled streaming requires ASTC 4x4, a strip height of 8, 16 or 32, and regular standard fixtures.'
}
$manifestPath = Join-Path $PSScriptRoot '../../docs/benchmarks/astc-standard-corpus-v1.json'
$manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
$cases = @($manifest.assets)
if ($Asset) {
    $unknown = @($Asset | Where-Object { $_ -cnotin $cases.id })
    if ($unknown.Count) { throw "Unknown corpus asset IDs ($($unknown -join ', '))." }
    $cases = @($cases | Where-Object { $_.id -cin $Asset })
}
$schedule = @(
    foreach ($graphicsApi in $Api | Select-Object -Unique) {
        foreach ($case in $cases) {
            [pscustomobject]@{ Api = $graphicsApi; Asset = $case.id; Category = $case.category }
        }
    }
)
if ($ListOnly) {
    $schedule
    return
}
if (!$Serial -or !$Apk -or !$Output) { throw 'Serial, Apk and Output are required.' }
if ($Package -notmatch '^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$') {
    throw 'Invalid Android application ID.'
}

$apkPath = (Resolve-Path -LiteralPath $Apk).Path
$apkHash = (Get-FileHash -LiteralPath $apkPath).Hash.ToLowerInvariant()
$manifestHash = (Get-FileHash -LiteralPath $manifestPath).Hash.ToLowerInvariant()
$binding = [ordered]@{
    Block = $Block
    IncludeMips = [bool]$IncludeMips
    Serial = $Serial
    ApplicationId = $Package
    ApkSha256 = $apkHash
    ManifestSha256 = $manifestHash
    Schedule = $schedule
}
if ($ProbeMipCopy) { $binding['ProbeMipCopy'] = $true }
if ($TiledStreamingStripHeight) { $binding['TiledStreamingStripHeight'] = $TiledStreamingStripHeight }
if ($TiledStreamingTier) { $binding['TiledStreamingTier'] = $TiledStreamingTier }
if ($ExpectedSuite) { $binding['ExpectedSuite'] = $ExpectedSuite }
if ($BuildIdentity) {
    $identity = Get-Content -Raw -LiteralPath $BuildIdentity | ConvertFrom-Json
    if ($identity.ApkSha256 -ne $apkHash -or $identity.ApplicationId -ne $Package -or
        $identity.ManifestSha256 -ne $manifestHash) {
        throw 'The APK, application ID or corpus does not match the build identity.'
    }
    if ($identity.BenchmarkBlock -and $identity.BenchmarkBlock -ne $Block) {
        throw "This APK was built for the $($identity.BenchmarkBlock) benchmark."
    }
    foreach ($field in 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkRevision', 'SparkPackageSha256') {
        $binding[$field] = $identity.$field
    }
}

function Write-Json($Value, [string]$Path) {
    $json = ConvertTo-Json -InputObject $Value -Depth 8 -Compress
    [IO.File]::WriteAllText("$Path.pending", $json + [Environment]::NewLine)
    Move-Item -LiteralPath "$Path.pending" -Destination $Path -Force
}

$directory = [IO.Directory]::CreateDirectory(([IO.Path]::GetFullPath($Output))).FullName

function Invoke-Device {
    $retryTransport = $args[0] -in @('pull', 'push', 'logcat') -or
        ($args[0] -eq 'shell' -and ($args[1] -in @('pm', 'sha256sum', 'dumpsys', 'date', 'mkdir') -or
            ($args[1] -eq 'am' -and $args[2] -eq 'force-stop')))
    for ($attempt = 1; ; $attempt++) {
        $result = @(& adb -s $Serial @args 2>&1)
        $exit = $LASTEXITCODE
        $errors = @($result | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        if ($exit -eq 1 -and $result.Count -eq 0 -and $args[0] -eq 'shell' -and
            $args[1] -eq 'pm' -and $args[2] -eq 'path') {
            return
        }
        if ($exit -eq 0) {
            $errors | ForEach-Object { Write-Host $_ }
            $result | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }
            return
        }

        $detail = ($result | ForEach-Object { [string]$_ }) -join "`n"
        $transportInterrupted = $detail -match 'protocol fault|connection reset|device offline|device .+ not found|no devices/emulators found|daemon still not running|cannot connect to daemon' -or
            ($args[0] -eq 'pull' -and $detail.Trim() -eq 'pull: building file list...')
        if (!$retryTransport -or !$transportInterrupted -or $attempt -eq 3) {
            throw "ADB $($args[0]) failed (exit $exit). $detail"
        }

        Write-Warning "ADB $($args[0]) transport interrupted. Retrying ($attempt/2)."
        Start-Sleep -Seconds $attempt
    }
}

function Get-InstalledApkHash {
    $packagePaths = Invoke-Device shell pm path $Package
    $installed = $packagePaths | Where-Object { $_ -like 'package:*/base.apk' } | Select-Object -First 1
    if ($installed) {
        ((Invoke-Device shell sha256sum $installed.Substring(8)) -split '\s+')[0]
    }
}

$prepare = Join-Path $PSScriptRoot 'prepare-astc-standard-input.py'
$remote = "/sdcard/Android/data/$Package/files"
function Invoke-AcceptanceCase($item, [string]$capture) {
    if ((Get-InstalledApkHash) -ne $apkHash) {
        throw 'The device APK changed before the case started.'
    }
    $expectedApi = if ($item.Api -eq 'vulkan') { 'Vulkan' } else { 'OpenGLES3' }
    $inputArguments = @($item.Asset, $capture, '--block', $Block, '--api', $expectedApi)
    if ($IncludeMips) { $inputArguments += '--include-mips' }
    & $Python $prepare @inputArguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Input preparation failed.' }

    $configPath = Join-Path $capture 'case.json'
    $config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
    if ($ProbeMipCopy) {
        $config | Add-Member ProbeMipCopy $true
        $config | ConvertTo-Json | Set-Content -LiteralPath $configPath -Encoding UTF8
    }
    Invoke-Device shell am force-stop $Package | Out-Null
    Invoke-Device shell mkdir -p $remote | Out-Null
    Invoke-Device push (Join-Path $capture 'input.rgba') "$remote/input.rgba" | Out-Host
    if ($TiledStreamingStripHeight) {
        $config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
        $config | Add-Member TiledStreamingStripHeight $TiledStreamingStripHeight
        if ($TiledStreamingTier) { $config | Add-Member TiledStreamingTier $TiledStreamingTier }
        $config | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $configPath -Encoding utf8
    }
    Invoke-Device push $configPath "$remote/astc-acceptance-case.json" | Out-Host
    Invoke-Device shell dumpsys thermalservice | Set-Content -LiteralPath "$capture/thermal-before.txt"
    Invoke-Device shell dumpsys battery | Set-Content -LiteralPath "$capture/battery-before.txt"
    $started = [DateTimeOffset]::UtcNow
    $deviceStart = (Invoke-Device shell date '+%m-%d\ %H:%M:%S.000').Trim()
    Invoke-Device shell "am start -W -n $Package/com.unity3d.player.UnityPlayerActivity --es unity '-force-$($item.Api)'" | Out-Host
    $deadline = $started.AddSeconds($TimeoutSeconds)
    $done = "\[ASTC_ACCEPTANCE_DONE\] $($config.RunId)"
    do {
        Start-Sleep -Seconds 2
        $log = Invoke-Device logcat -d -T $deviceStart -v threadtime 'Tuanjie:V' 'Unity:V' 'AndroidRuntime:E' '*:S'
        if ($log -match "$done|\[ASTC_ACCEPTANCE_FAILED\]|FATAL EXCEPTION") { break }
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    $log | Set-Content -LiteralPath "$capture/logcat.txt"
    Invoke-Device shell dumpsys thermalservice | Set-Content -LiteralPath "$capture/thermal-after.txt"
    $deviceReportHash = $null
    $completionEvidence = 'logcat'
    if (!($log -match $done)) {
        if ($log -match 'Repeated direct encode changed|returned an empty ASTC block') {
            & adb -s $Serial pull "$remote/$($config.RunId)/." $capture 2>&1 | Out-Host
        }
        if ($log -match '\[ASTC_ACCEPTANCE_FAILED\]|FATAL EXCEPTION') {
            throw "Acceptance case incomplete. See $capture/logcat.txt."
        }

        # The player writes the report after it finishes the case and all artifact writes.
        # A completed report can still be on the device if Android drops the log marker.
        try {
            $deviceReportHash = ((Invoke-Device shell sha256sum "$remote/$($config.RunId)/report.json") -split '\s+')[0]
        } catch {
            throw "Acceptance case incomplete. See $capture/logcat.txt."
        }
        if ($deviceReportHash -cnotmatch '^[0-9a-f]{64}$') {
            throw "Acceptance case has no valid device report hash. See $capture/logcat.txt."
        }
        $completionEvidence = 'device-report-sha256'
    }

    Invoke-Device pull "$remote/$($config.RunId)/." $capture | Out-Host
    $reportPath = Join-Path $capture 'report.json'
    $report = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json
    if ($report.RunId -ne $config.RunId -or $report.Api -ne $expectedApi -or
        $report.AssetId -ne $config.AssetId -or $report.DeviceModel -ne 'Xiaomi 23127PN0CC') {
        throw "Unexpected Xiaomi model, graphics API or case identity ($reportPath)."
    }
    if ($ExpectedSuite -and $report.Suite -cne $ExpectedSuite) {
        throw "Unexpected suite '$($report.Suite)' in $reportPath."
    }
    if ((Get-InstalledApkHash) -ne $apkHash) {
        throw 'The device APK changed during the case.'
    }
    $reportHash = (Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant()
    if ($deviceReportHash -and $reportHash -cne $deviceReportHash) {
        throw "The completed device report changed during collection ($reportPath)."
    }
    $metadata = [ordered]@{
        StartedUtc = $started.ToString('o')
        Serial = $Serial
        ApplicationId = $Package
        ApkSha256 = $apkHash
        ManifestSha256 = $manifestHash
        ReportSha256 = $reportHash
        CompletionEvidence = $completionEvidence
    }
    foreach ($field in 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkRevision', 'SparkPackageSha256') {
        if ($binding[$field]) { $metadata[$field] = $binding[$field] }
    }
    Write-Json $metadata (Join-Path $capture 'direct-run.json')
    return $reportHash
}

function Invoke-AcceptanceMatrix {
    $plan = Join-Path $directory 'plan.json'
    if (Test-Path -LiteralPath $plan) {
        if ((Get-Content -Raw -LiteralPath $plan).Trim() -cne ($binding | ConvertTo-Json -Depth 8 -Compress)) {
            throw 'The requested run differs from the existing plan.'
        }
    } else {
        Write-Json $binding $plan
    }
    if ((Get-InstalledApkHash) -ne $apkHash) {
        Invoke-Device install -r $apkPath | Out-Host
        if ((Get-InstalledApkHash) -ne $apkHash) { throw 'Installed APK hash mismatch.' }
    }

    $captures = [System.Collections.Generic.List[string]]::new()
    $failures = [System.Collections.Generic.List[object]]::new()
    $captureList = Join-Path $directory 'captures.json'
    foreach ($item in $schedule) {
        $name = "$($item.Api)-$($item.Asset)"
        $completion = Join-Path $directory "$name.completed.json"
        if (Test-Path -LiteralPath $completion) {
            $completed = Get-Content -Raw -LiteralPath $completion | ConvertFrom-Json
            $capture = Join-Path $directory $completed.Directory
            $reportPath = Join-Path $capture 'report.json'
            if ((Get-FileHash -LiteralPath $reportPath).Hash -ne $completed.ReportSha256) {
                throw "Completed report hash mismatch ($reportPath)."
            }
            if ($ExpectedSuite -and (Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json).Suite -cne $ExpectedSuite) {
                throw "Completed report has an unexpected suite ($reportPath)."
            }
            $captures.Add($capture)
            continue
        }

        $attempt = @(Get-ChildItem -LiteralPath $directory -Directory -Filter "$name-attempt-*").Count + 1
        $captureName = "$name-attempt-$attempt"
        $capture = Join-Path $directory $captureName
        try {
            $reportHash = Invoke-AcceptanceCase $item $capture
            Write-Json ([ordered]@{ Directory = $captureName; ReportSha256 = $reportHash }) $completion
            $captures.Add($capture)
            Write-Json ($captures.ToArray()) $captureList
            Write-Host "$Block $name => $capture"
        } catch {
            $failure = [ordered]@{ Api = $item.Api; Asset = $item.Asset; Directory = $capture; Message = $_.Exception.Message }
            $failures.Add($failure)
            [IO.Directory]::CreateDirectory($capture) | Out-Null
            Write-Json $failure (Join-Path $capture 'failure.json')
            Write-Warning "$name failed. See $capture/failure.json."
        }
    }

    Write-Json ($captures.ToArray()) $captureList
    Write-Json ($failures.ToArray()) (Join-Path $directory 'failures.json')
    Get-Item -LiteralPath $captureList
    if ($failures.Count) {
        throw "$($failures.Count) of $($schedule.Count) cases failed. See $directory/failures.json."
    }
}

$lockName = 'AstcAcceptanceDevice-' + ($Serial -replace '[^a-zA-Z0-9_.-]', '_')
$deviceLock = [System.Threading.Mutex]::new($false, $lockName)
$deviceLocked = $false
try {
    try {
        $deviceLocked = $deviceLock.WaitOne([TimeSpan]::FromMinutes(30))
    } catch [System.Threading.AbandonedMutexException] {
        $deviceLocked = $true
    }
    if (!$deviceLocked) { throw "Timed out waiting for phone $Serial." }
    Invoke-AcceptanceMatrix
} finally {
    if ($deviceLocked) { $deviceLock.ReleaseMutex() }
    $deviceLock.Dispose()
}

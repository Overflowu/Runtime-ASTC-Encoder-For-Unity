param(
    [Parameter(Mandatory)]
    [ValidateSet('4x4', '5x5', '6x6', '8x8', '10x10', '12x12')]
    [string]$Block,
    [ValidateSet('vulkan', 'gles')][string[]]$Api = @('vulkan'),
    [string[]]$Asset,
    [string]$Target,
    [string]$Hap,
    [string]$Output,
    [string]$BuildIdentity,
    [string]$ExpectedSuite,
    [string]$BundleName = 'com.aperture.astc.standard',
    [string]$AbilityName = 'TuanjiePlayerAbility',
    [string]$Hdc = 'hdc',
    [string]$Python = 'python',
    [ValidateRange(1024, 65535)][int]$BridgePort = 18765,
    [ValidateRange(15, 1800)][int]$TimeoutSeconds = 420,
    [switch]$IncludeMips,
    [switch]$ProbeMipCopy,
    [ValidateSet(0, 8, 16, 32)][int]$TiledStreamingStripHeight = 0,
    [ValidateSet('Fast', 'Medium', 'Thorough')][string]$TiledStreamingTier,
    [switch]$SkipInstall,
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
if (!$Output) { throw 'Output is required.' }
if (!$SkipInstall -and !$Hap) { throw 'Hap is required unless -SkipInstall is specified.' }
if ($BundleName -notmatch '^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$') {
    throw 'Invalid OpenHarmony bundle name.'
}

if (-not $Target) {
    $targets = @(& $Hdc list targets 2>&1 | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_ -ne '[Empty]' })
    if ($LASTEXITCODE -ne 0 -or $targets.Count -eq 0) {
        throw "No OpenHarmony target detected by '$Hdc list targets'. Pass -Target <utid>."
    }
    if ($targets.Count -gt 1) {
        throw "Multiple OpenHarmony targets detected ($($targets -join ', ')). Pass -Target <utid>."
    }
    $Target = $targets[0]
}

$hapPath = if ($Hap) { (Resolve-Path -LiteralPath $Hap).Path } else { '' }
$hapHash = if ($hapPath) { (Get-FileHash -LiteralPath $hapPath).Hash.ToLowerInvariant() } else { '' }
$manifestHash = (Get-FileHash -LiteralPath $manifestPath).Hash.ToLowerInvariant()

$binding = [ordered]@{
    Platform = 'OpenHarmony'
    Block = $Block
    IncludeMips = [bool]$IncludeMips
    Target = $Target
    BundleName = $BundleName
    HapSha256 = $hapHash
    ManifestSha256 = $manifestHash
    BridgePort = $BridgePort
    Schedule = $schedule
}
if ($ProbeMipCopy) { $binding['ProbeMipCopy'] = $true }
if ($TiledStreamingStripHeight) { $binding['TiledStreamingStripHeight'] = $TiledStreamingStripHeight }
if ($TiledStreamingTier) { $binding['TiledStreamingTier'] = $TiledStreamingTier }
if ($ExpectedSuite) { $binding['ExpectedSuite'] = $ExpectedSuite }
if ($BuildIdentity) {
    $identity = Get-Content -Raw -LiteralPath $BuildIdentity | ConvertFrom-Json
    if ($hapHash -and $identity.HapSha256 -and $identity.HapSha256 -ne $hapHash) {
        throw 'The HAP SHA-256 does not match the build identity.'
    }
    if ($identity.BundleName -ne $BundleName -or $identity.ManifestSha256 -ne $manifestHash) {
        throw 'The bundle name or corpus manifest does not match the build identity.'
    }
    if ($identity.BenchmarkBlock -and $identity.BenchmarkBlock -ne $Block) {
        throw "This HAP was built for the $($identity.BenchmarkBlock) benchmark."
    }
    foreach ($field in 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkRevision', 'SparkPackageSha256') {
        if ($identity.PSObject.Properties[$field]) {
            $binding[$field] = $identity.$field
        }
    }
}

function Write-Json($Value, [string]$Path) {
    $json = ConvertTo-Json -InputObject $Value -Depth 8 -Compress
    [IO.File]::WriteAllText("$Path.pending", $json + [Environment]::NewLine)
    Move-Item -LiteralPath "$Path.pending" -Destination $Path -Force
}

function Invoke-Hdc {
    param([string[]]$Arguments, [switch]$AllowFailure)
    $fullArgs = @('-t', $Target) + $Arguments
    $res = @(& $Hdc @fullArgs 2>&1)
    $exit = $LASTEXITCODE
    if (-not $AllowFailure -and $exit -ne 0) {
        $detail = ($res | ForEach-Object { [string]$_ }) -join "`n"
        throw "hdc $($Arguments -join ' ') failed (exit $exit): $detail"
    }
    return $res
}

$directory = [IO.Directory]::CreateDirectory(([IO.Path]::GetFullPath($Output))).FullName
$prepare = Join-Path $PSScriptRoot 'prepare-astc-standard-input.py'

function Invoke-OpenHarmonyAcceptanceCase($item, [string]$capture) {
    $expectedApi = if ($item.Api -eq 'vulkan') { 'Vulkan' } else { 'OpenGLES3' }
    $inputArguments = @($item.Asset, $capture, '--block', $Block, '--api', $expectedApi)
    if ($IncludeMips) { $inputArguments += '--include-mips' }
    & $Python $prepare @inputArguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'Input preparation failed.' }

    $configPath = Join-Path $capture 'case.json'
    $config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
    if ($ProbeMipCopy) {
        $config | Add-Member ProbeMipCopy $true
    }
    if ($TiledStreamingStripHeight) {
        $config | Add-Member TiledStreamingStripHeight $TiledStreamingStripHeight
        if ($TiledStreamingTier) { $config | Add-Member TiledStreamingTier $TiledStreamingTier }
    }
    $configJson = $config | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($configPath, $configJson, (New-Object System.Text.UTF8Encoding($false)))
    $caseBytes = [Text.Encoding]::UTF8.GetBytes($configJson)
    $inputBytes = [IO.File]::ReadAllBytes((Join-Path $capture 'input.rgba'))

    Invoke-Hdc -Arguments @('shell', "aa force-stop $BundleName") -AllowFailure | Out-Null
    Invoke-Hdc -Arguments @('shell', 'hilog -r') -AllowFailure | Out-Null

    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$BridgePort/")
    $rportEstablished = $false
    $doneRunId = $null
    $failedMessage = $null
    $started = [DateTimeOffset]::UtcNow

    try {
        $listener.Start()
        Invoke-Hdc -Arguments @('rport', "tcp:$BridgePort", "tcp:$BridgePort") | Out-Null
        $rportEstablished = $true

        $apiFlag = if ($item.Api -eq 'vulkan') { '-force-vulkan' } else { '-force-gles' }
        Write-Host "[run-openharmony-standard] Launching $BundleName/$AbilityName for $($item.Asset) ($expectedApi) via hdc rport :$BridgePort..."
        Invoke-Hdc -Arguments @('shell', "aa start -a $AbilityName -b $BundleName --ps unity ' $apiFlag'") | Out-Host

        $deadline = $started.AddSeconds($TimeoutSeconds)
        $pendingContext = $listener.BeginGetContext($null, $null)

        while ([DateTimeOffset]::UtcNow -lt $deadline) {
            if ($pendingContext.AsyncWaitHandle.WaitOne(500)) {
                $ctx = $listener.EndGetContext($pendingContext)
                $req = $ctx.Request
                $resp = $ctx.Response
                try {
                    $path = $req.Url.AbsolutePath
                    if ($req.HttpMethod -eq 'GET' -and $path -eq '/case.json') {
                        $resp.StatusCode = 200
                        $resp.ContentType = 'application/json'
                        $resp.ContentLength64 = $caseBytes.Length
                        $resp.OutputStream.Write($caseBytes, 0, $caseBytes.Length)
                    }
                    elseif ($req.HttpMethod -eq 'GET' -and $path -eq '/input.rgba') {
                        $resp.StatusCode = 200
                        $resp.ContentType = 'application/octet-stream'
                        $resp.ContentLength64 = $inputBytes.Length
                        $resp.OutputStream.Write($inputBytes, 0, $inputBytes.Length)
                    }
                    elseif ($req.HttpMethod -eq 'POST' -and $path -match '^/artifact/([^/]+)/([^/]+)$') {
                        $reqRunId = [Uri]::UnescapeDataString($Matches[1])
                        $fileName = [IO.Path]::GetFileName([Uri]::UnescapeDataString($Matches[2]))
                        if ($reqRunId -ne $config.RunId) {
                            $resp.StatusCode = 400
                        } else {
                            $destPath = Join-Path $capture $fileName
                            $fs = [IO.File]::Create($destPath)
                            try { $req.InputStream.CopyTo($fs) } finally { $fs.Dispose() }
                            $resp.StatusCode = 200
                        }
                    }
                    elseif ($req.HttpMethod -eq 'POST' -and $path -match '^/done/([^/]+)$') {
                        $doneRunId = [Uri]::UnescapeDataString($Matches[1])
                        $resp.StatusCode = 200
                    }
                    elseif ($req.HttpMethod -eq 'POST' -and $path -match '^/failed(?:/[^/]*)?$') {
                        $reader = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
                        try { $failedMessage = $reader.ReadToEnd() } finally { $reader.Dispose() }
                        $resp.StatusCode = 200
                    }
                    else {
                        $resp.StatusCode = 404
                    }
                }
                finally {
                    $resp.Close()
                }

                if ($doneRunId -or $failedMessage) {
                    break
                }
                $pendingContext = $listener.BeginGetContext($null, $null)
            }
        }
    }
    finally {
        try { $listener.Stop() } catch {}
        try { $listener.Close() } catch {}
        if ($rportEstablished) {
            Invoke-Hdc -Arguments @('fport', 'rm', "tcp:$BridgePort", "tcp:$BridgePort") -AllowFailure | Out-Null
        }
        $hilogLines = Invoke-Hdc -Arguments @('shell', 'hilog -x -T Tuanjie') -AllowFailure
        $hilogText = ($hilogLines | ForEach-Object { [string]$_ }) -join "`n"
        Set-Content -LiteralPath (Join-Path $capture 'hilog.txt') -Value $hilogText -Encoding UTF8
        Invoke-Hdc -Arguments @('shell', "aa force-stop $BundleName") -AllowFailure | Out-Null
    }

    if ($failedMessage) {
        throw "OpenHarmony acceptance failed: $failedMessage"
    }
    if ($doneRunId -ne $config.RunId) {
        throw "OpenHarmony acceptance case timed out or did not finish cleanly. See $capture/hilog.txt."
    }

    $reportPath = Join-Path $capture 'report.json'
    if (-not (Test-Path -LiteralPath $reportPath)) {
        throw "report.json was not uploaded by the OpenHarmony player. See $capture/hilog.txt."
    }
    $report = Get-Content -Raw -LiteralPath $reportPath | ConvertFrom-Json
    if ($report.RunId -ne $config.RunId -or $report.Api -ne $expectedApi -or $report.AssetId -ne $config.AssetId) {
        throw "Unexpected graphics API or case identity in $reportPath (expected Api=$expectedApi, got $($report.Api))."
    }
    if ($ExpectedSuite -and $report.Suite -cne $ExpectedSuite) {
        throw "Unexpected suite '$($report.Suite)' in $reportPath."
    }

    $reportHash = (Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant()
    $metadata = [ordered]@{
        Platform = 'OpenHarmony'
        StartedUtc = $started.ToString('o')
        Target = $Target
        BundleName = $BundleName
        HapSha256 = $hapHash
        ManifestSha256 = $manifestHash
        ReportSha256 = $reportHash
        CompletionEvidence = 'hdc-rport-loopback-http'
    }
    foreach ($field in 'EncoderSourceSha256', 'TimerPluginSha256', 'SparkRevision', 'SparkPackageSha256') {
        if ($binding[$field]) { $metadata[$field] = $binding[$field] }
    }
    Write-Json $metadata (Join-Path $capture 'direct-run.json')
    return $reportHash
}

$plan = Join-Path $directory 'plan.json'
if (Test-Path -LiteralPath $plan) {
    if ((Get-Content -Raw -LiteralPath $plan).Trim() -cne ($binding | ConvertTo-Json -Depth 8 -Compress)) {
        throw 'The requested run differs from the existing plan.'
    }
} else {
    Write-Json $binding $plan
}

if (-not $SkipInstall) {
    Write-Host "[run-openharmony-standard] Installing $hapPath..."
    $installOut = Invoke-Hdc -Arguments @('install', '-r', $hapPath)
    $installText = ($installOut | ForEach-Object { [string]$_ }) -join "`n"
    Write-Host $installText
    if ($installText -match 'error:\s*failed to install|code:\d+\s+error:') {
        throw "OpenHarmony HAP installation failed: $installText"
    }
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
        if ((Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant() -ne $completed.ReportSha256) {
            throw "Completed report hash mismatch ($reportPath)."
        }
        $captures.Add($capture)
        continue
    }

    $attempt = @(Get-ChildItem -LiteralPath $directory -Directory -Filter "$name-attempt-*").Count + 1
    $captureName = "$name-attempt-$attempt"
    $capture = Join-Path $directory $captureName
    try {
        $reportHash = Invoke-OpenHarmonyAcceptanceCase $item $capture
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
    throw "$($failures.Count) of $($schedule.Count) OpenHarmony acceptance cases failed. See $directory/failures.json."
}

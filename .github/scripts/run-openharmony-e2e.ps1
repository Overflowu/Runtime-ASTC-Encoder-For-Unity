param(
    [string]$Hap,
    [string]$Target,
    [string]$BundleName = 'com.DefaultCompany.ASTCEncoder',
    [string]$AbilityName = 'TuanjiePlayerAbility',
    [ValidateSet('e2e', 'benchmark')][string]$Mode = 'e2e',
    [ValidateSet('auto', 'vulkan', 'gles')][string]$GraphicsApi = 'auto',
    [ValidateRange(15, 1800)][int]$TimeoutSeconds = 180,
    [ValidateRange(1024, 65535)][int]$BridgePort = 18765,
    [string]$Hdc = 'hdc',
    [string]$OutputLog,
    [string]$ReportOut,
    [switch]$SkipInstall
)

$ErrorActionPreference = 'Stop'

function Invoke-Hdc {
    param([string[]]$Arguments, [switch]$AllowFailure)
    $fullArgs = @()
    if ($Target) { $fullArgs += @('-t', $Target) }
    $fullArgs += $Arguments
    $output = @(& $Hdc @fullArgs 2>&1)
    $exitCode = $LASTEXITCODE
    if (-not $AllowFailure -and $exitCode -ne 0) {
        $text = ($output | ForEach-Object { [string]$_ }) -join "`n"
        throw "hdc $($Arguments -join ' ') failed (exit $exitCode): $text"
    }
    return $output
}

if (-not $Target) {
    $targets = @(& $Hdc list targets 2>&1 | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_ -ne '[Empty]' })
    if ($LASTEXITCODE -ne 0 -or $targets.Count -eq 0) {
        throw "No OpenHarmony target detected by '$Hdc list targets'. Connect a device/emulator or pass -Target <utid>."
    }
    if ($targets.Count -gt 1) {
        throw "Multiple OpenHarmony targets detected ($($targets -join ', ')). Pass -Target <utid> explicitly."
    }
    $Target = $targets[0]
}

Write-Host "[run-openharmony-e2e] Target=$Target Bundle=$BundleName Ability=$AbilityName Mode=$Mode"

if (-not $SkipInstall) {
    if (-not $Hap) {
        throw 'Pass -Hap <path/to/app.hap> or specify -SkipInstall when the HAP is already installed.'
    }
    $hapPath = (Resolve-Path -LiteralPath $Hap).Path
    Write-Host "[run-openharmony-e2e] Installing $hapPath..."
    $installOut = Invoke-Hdc -Arguments @('install', '-r', $hapPath)
    $installText = ($installOut | ForEach-Object { [string]$_ }) -join "`n"
    Write-Host $installText
    if ($installText -match 'error:\s*failed to install|code:\d+\s+error:') {
        throw "OpenHarmony HAP installation failed: $installText"
    }
}

Invoke-Hdc -Arguments @('shell', "aa force-stop $BundleName") -AllowFailure | Out-Null
Invoke-Hdc -Arguments @('shell', 'hilog -r') -AllowFailure | Out-Null

$passMarker = if ($Mode -eq 'benchmark') { 'ASTC_BENCH_PASSED' } else { 'ASTC_E2E_PASSED' }
$failMarker = if ($Mode -eq 'benchmark') { 'ASTC_BENCH_FAILED' } else { 'ASTC_E2E_FAILED' }

$listener = $null
$pendingContext = $null
$rportEstablished = $false
$reportReceived = $false
if ($ReportOut) {
    $reportDir = Split-Path -Parent ([IO.Path]::GetFullPath($ReportOut))
    if ($reportDir) { [IO.Directory]::CreateDirectory($reportDir) | Out-Null }
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$BridgePort/")
    $listener.Start()
    Invoke-Hdc -Arguments @('rport', "tcp:$BridgePort", "tcp:$BridgePort") | Out-Null
    $rportEstablished = $true
    $pendingContext = $listener.BeginGetContext($null, $null)
}

$unityArgs = @()
if ($GraphicsApi -eq 'vulkan') { $unityArgs += '-force-vulkan' }
elseif ($GraphicsApi -eq 'gles') { $unityArgs += '-force-gles' }
if ($Mode -eq 'benchmark') {
    $unityArgs += '-astc-benchmark'
    if ($ReportOut) {
        $unityArgs += @('-astc-bench-upload-url', "http://127.0.0.1:$BridgePort/benchmark.json")
    }
}

$startCmd = "aa start -a $AbilityName -b $BundleName"
if ($unityArgs.Count -gt 0) {
    $joined = $unityArgs -join ' '
    $startCmd += " --ps unity ' $joined'"
}

$deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
$capturedLog = ''
$passed = $false
$failed = $false

try {
    Write-Host "[run-openharmony-e2e] Launching $startCmd..."
    Invoke-Hdc -Arguments @('shell', $startCmd) | Out-Host

    while ([DateTimeOffset]::UtcNow -lt $deadline) {
        if ($listener -and $pendingContext -and $pendingContext.AsyncWaitHandle.WaitOne(2000)) {
            $ctx = $listener.EndGetContext($pendingContext)
            try {
                if ($ctx.Request.HttpMethod -eq 'POST' -and $ctx.Request.Url.AbsolutePath -eq '/benchmark.json') {
                    $fs = [IO.File]::Create([IO.Path]::GetFullPath($ReportOut))
                    try { $ctx.Request.InputStream.CopyTo($fs) } finally { $fs.Dispose() }
                    $reportReceived = $true
                    $ctx.Response.StatusCode = 200
                } else {
                    $ctx.Response.StatusCode = 404
                }
            }
            finally {
                $ctx.Response.Close()
            }
            $pendingContext = $listener.BeginGetContext($null, $null)
        } elseif (-not $listener) {
            Start-Sleep -Seconds 2
        }

        $lines = Invoke-Hdc -Arguments @('shell', 'hilog -x -T Tuanjie') -AllowFailure
        $text = ($lines | ForEach-Object { [string]$_ }) -join "`n"
        if ($text -notmatch "$passMarker|$failMarker") {
            $allLines = Invoke-Hdc -Arguments @('shell', 'hilog -x') -AllowFailure
            $allText = ($allLines | ForEach-Object { [string]$_ }) -join "`n"
            if ($allText -match "$passMarker|$failMarker|ASTC_E2E|ASTC_BENCH") {
                $text = $allText
            }
        }
        $capturedLog = $text
        if ($text -match $failMarker) {
            $failed = $true
            break
        }
        if ($text -match $passMarker) {
            $passed = $true
            break
        }
    }
}
finally {
    if ($listener) {
        try { $listener.Stop() } catch {}
        try { $listener.Close() } catch {}
    }
    if ($rportEstablished) {
        Invoke-Hdc -Arguments @('fport', 'rm', "tcp:$BridgePort", "tcp:$BridgePort") -AllowFailure | Out-Null
    }
    Invoke-Hdc -Arguments @('shell', "aa force-stop $BundleName") -AllowFailure | Out-Null
}

if ($OutputLog) {
    $logDir = Split-Path -Parent ([IO.Path]::GetFullPath($OutputLog))
    if ($logDir) { [IO.Directory]::CreateDirectory($logDir) | Out-Null }
    Set-Content -LiteralPath $OutputLog -Value $capturedLog -Encoding UTF8
}

if ($failed) {
    Write-Host $capturedLog
    throw "OpenHarmony $Mode failed ($failMarker detected)."
}
if (-not $passed) {
    Write-Host $capturedLog
    throw "Timed out after ${TimeoutSeconds}s waiting for $passMarker in hilog."
}

if ($ReportOut -and $reportReceived) {
    Write-Host "[run-openharmony-e2e] Saved uploaded benchmark report to $ReportOut"
}
Write-Host "[run-openharmony-e2e] OpenHarmony $Mode passed ($passMarker)."

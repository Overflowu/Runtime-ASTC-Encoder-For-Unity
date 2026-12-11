param(
    [Parameter(Mandatory)][string]$NdkPath,
    [Parameter(Mandatory)][string]$UnityPluginHeaders
)

$ErrorActionPreference = 'Stop'
$ndk = (Resolve-Path -LiteralPath $NdkPath).Path
$headers = (Resolve-Path -LiteralPath $UnityPluginHeaders).Path
$pluginPath = Join-Path $PSScriptRoot '../../Assets/ASTC Encoder/Plugins/Android/arm64-v8a'
$output = Join-Path (Resolve-Path -LiteralPath $pluginPath).Path 'libastc-gpu-timestamp.so'
$toolchain = Join-Path $ndk 'toolchains/llvm/prebuilt/windows-x86_64/bin'
$clang = Join-Path $toolchain 'clang++.exe'
$source = Join-Path $PSScriptRoot 'AstcGpuTimestamp.cpp'
$options = @(
    '--target=aarch64-linux-android23', '-std=c++17', '-O2', '-shared', '-fPIC',
    '-fvisibility=hidden', '-fno-exceptions', '-fno-rtti', '-static-libstdc++',
    '-ffunction-sections', '-fdata-sections', '-Wl,--gc-sections', '-Wl,--exclude-libs,ALL',
    '-Wall', '-Wextra', '-Werror', '-Wl,-z,defs', '-Wl,-z,max-page-size=16384',
    '-Wl,-soname,libastc-gpu-timestamp.so', '-isystem', $headers, $source,
    '-lEGL', '-lGLESv3', '-o', $output
)
& $clang @options
if ($LASTEXITCODE -ne 0) {
    throw "ASTC GPU timestamp native build failed with exit code $LASTEXITCODE."
}
& (Join-Path $toolchain 'llvm-strip.exe') --strip-unneeded $output
if ($LASTEXITCODE -ne 0) {
    throw "Could not strip the ASTC GPU timestamp native plugin. Exit code $LASTEXITCODE."
}

param(
    [string]$AndroidSdk = $env:ANDROID_HOME,
    [switch]$Offline
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (!$AndroidSdk) { throw 'Set ANDROID_HOME or pass -AndroidSdk.' }
$ndk = Join-Path $AndroidSdk 'ndk/28.2.13676358/toolchains/llvm/prebuilt/windows-x86_64/bin'
$cmake = Join-Path $AndroidSdk 'cmake/3.22.1/bin'
if (!(Test-Path -LiteralPath (Join-Path $ndk 'clang.exe'))) {
    throw 'Install Android NDK 28.2.13676358 in the Android SDK.'
}
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (!$vs) {
    $vs = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/2022/BuildTools'
}
$versionFile = Join-Path $vs 'VC/Auxiliary/Build/Microsoft.VCToolsVersion.default.txt'
if (!(Test-Path $versionFile)) {
    throw 'Visual Studio C++ Build Tools are required for Rust host tools.'
}
$vc = Join-Path $vs "VC/Tools/MSVC/$((Get-Content -Raw $versionFile).Trim())"
$kits = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots' -Name KitsRoot10).KitsRoot10
$sdk = Get-ChildItem (Join-Path $kits 'Lib') -Directory |
    Where-Object { Test-Path (Join-Path $_.FullName 'um/x64/kernel32.lib') } |
    Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1 -ExpandProperty Name
if (!$sdk) { throw 'The Windows SDK is required for Rust host tools.' }

$env:CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER = Join-Path $ndk 'clang.exe'
$env:CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS = '-C link-arg=--target=aarch64-linux-android24'
$env:CC_aarch64_linux_android = Join-Path $ndk 'aarch64-linux-android24-clang.cmd'
$env:AR_aarch64_linux_android = Join-Path $ndk 'llvm-ar.exe'
$env:CARGO_TARGET_DIR = Join-Path $root 'build/rust-android'
$cargoBin = if ($env:CARGO_HOME) { Join-Path $env:CARGO_HOME 'bin' } else { Join-Path $env:USERPROFILE '.cargo/bin' }
$env:Path = "$cargoBin;$ndk;$cmake;$vc/bin/Hostx64/x64;$kits/bin/$sdk/x64;$env:Path"
$env:LIB = "$vc/lib/x64;$kits/Lib/$sdk/ucrt/x64;$kits/Lib/$sdk/um/x64"
$env:INCLUDE = "$vc/include;$kits/Include/$sdk/ucrt;$kits/Include/$sdk/shared;$kits/Include/$sdk/um"

$installedTargets = & rustup.exe target list --installed
if ($LASTEXITCODE -or 'aarch64-linux-android' -notin $installedTargets) {
    throw 'Install the Rust target with rustup target add aarch64-linux-android.'
}
$cargoArgs = @('build', '--manifest-path', (Join-Path $root 'rust-http-engine/Cargo.toml'),
    '--locked', '--release', '--target', 'aarch64-linux-android')
if ($Offline) { $cargoArgs += '--offline' }
& cargo.exe @cargoArgs
if ($LASTEXITCODE) { throw 'Rust Android engine build failed.' }

$destination = Join-Path $root 'build/android-engine/arm64-v8a'
New-Item -ItemType Directory -Force -Path $destination | Out-Null
Copy-Item -LiteralPath (Join-Path $env:CARGO_TARGET_DIR 'aarch64-linux-android/release/clear_http_engine') `
    -Destination (Join-Path $destination 'libclear_http_engine.so') -Force

param(
    [string]$Flutter = 'flutter.bat',
    [string]$AndroidSdk = $env:ANDROID_HOME,
    [switch]$Release,
    [switch]$SkipEngine
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if ($Release -and !(Test-Path -LiteralPath (Join-Path $root 'android/key.properties'))) {
    throw 'Create android/key.properties with the publication signing key before building a release bundle.'
}
if (!$SkipEngine) {
    & (Join-Path $PSScriptRoot 'build-android-engine.ps1') -AndroidSdk $AndroidSdk
}
$engine = Join-Path $root 'build/android-engine/arm64-v8a/libclear_http_engine.so'
if (!(Test-Path -LiteralPath $engine)) { throw 'Build the Android download engine first.' }

Push-Location -LiteralPath $root
$previousAndroidSdk = $env:ANDROID_HOME
try {
    if ($AndroidSdk) { $env:ANDROID_HOME = $AndroidSdk }
    & $Flutter pub get
    if ($LASTEXITCODE) { throw 'Resolving Flutter dependencies failed.' }
    if ($Release) {
        & $Flutter build appbundle --release --target-platform android-arm64 --no-pub
        if ($LASTEXITCODE) { throw 'Building the release bundle failed.' }
        Get-Item -LiteralPath 'build/app/outputs/bundle/release/app-release.aab'
    } else {
        & $Flutter build apk --debug --target-platform android-arm64 --no-pub
        if ($LASTEXITCODE) { throw 'Building the test APK failed.' }
        Get-Item -LiteralPath 'build/app/outputs/flutter-apk/app-debug.apk'
    }
} finally {
    $env:ANDROID_HOME = $previousAndroidSdk
    Pop-Location
}

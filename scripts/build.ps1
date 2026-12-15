param(
    [string]$Flutter = 'flutter.bat',
    [string]$AndroidSdk = $env:ANDROID_HOME,
    [switch]$Release,
    [switch]$ReleaseApk,
    [switch]$SkipEngine
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if ($Release -and $ReleaseApk) { throw 'Choose either -Release or -ReleaseApk.' }
if ($Release -or $ReleaseApk) {
    $signingConfig = Join-Path $root 'android/key.properties'
    if (!(Test-Path -LiteralPath $signingConfig -PathType Leaf)) {
        throw 'Create android/key.properties with the publication signing key.'
    }
    $store = Select-String -LiteralPath $signingConfig -Pattern '^\s*storeFile\s*=\s*(.+)$' |
        Select-Object -Last 1
    if (!$store) { throw 'Set storeFile in android/key.properties.' }
    $storePath = $store.Matches[0].Groups[1].Value.Trim().Replace('\\', '\')
    if (![IO.Path]::IsPathRooted($storePath)) {
        $storePath = Join-Path (Join-Path $root 'android') $storePath
    }
    if (!(Test-Path -LiteralPath $storePath -PathType Leaf)) {
        throw 'The keystore referenced by android/key.properties was not found. Use forward slashes in storeFile.'
    }
    $ffmpeg = Join-Path $root 'build/android-engine/arm64-v8a/liblightly_ffmpeg.so'
    $ffmpegLicense = Join-Path $root 'build/ffmpeg-assets/licenses/ffmpeg-LGPL-2.1.txt'
    foreach ($asset in @($ffmpeg, $ffmpegLicense)) {
        if (!(Test-Path -LiteralPath $asset -PathType Leaf) -or (Get-Item -LiteralPath $asset).Length -eq 0) {
            throw 'Build the Android FFmpeg binary and license first with scripts/build-android-video.sh.'
        }
    }
}
if ($ReleaseApk) {
    if (!$AndroidSdk) { throw 'Set ANDROID_HOME or pass -AndroidSdk.' }
    $buildTools = Get-ChildItem (Join-Path $AndroidSdk 'build-tools') -Directory |
        Where-Object { (Test-Path (Join-Path $_.FullName 'apksigner.bat')) -and (Test-Path (Join-Path $_.FullName 'aapt.exe')) } |
        Sort-Object Name -Descending | Select-Object -First 1
    if (!$buildTools) { throw 'Install Android SDK Build-Tools to verify the release APK.' }
    $version = Select-String -LiteralPath (Join-Path $root 'pubspec.yaml') -Pattern '^version:\s*(?<quote>["'']?)(?<name>[^\s+"''#]+)\+(?<code>\d+)\k<quote>\s*(?:#.*)?$'
    if (!$version) { throw 'Expected versionName+versionCode in pubspec.yaml.' }
    $versionName = $version.Matches[0].Groups['name'].Value
    $versionCode = $version.Matches[0].Groups['code'].Value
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
    if ($ReleaseApk) {
        & $Flutter build apk --release --target-platform android-arm64 --no-pub
        if ($LASTEXITCODE) { throw 'Building the release APK failed.' }
        $apk = 'build/app/outputs/flutter-apk/app-release.apk'
        $cert = & (Join-Path $buildTools.FullName 'apksigner.bat') verify --print-certs $apk
        $officialFingerprint = 'ffbc1e9bcb869d42b4935561541cda5b5b4ebb3c1f358dbd8b72a3c1be4f47fd'
        if ($LASTEXITCODE -ne 0 -or !($cert -match "^Signer #1 certificate SHA-256 digest: $officialFingerprint$")) {
            throw 'The APK does not verify with the Lightly Android release certificate.'
        }
        $metadata = & (Join-Path $buildTools.FullName 'aapt.exe') dump badging $apk
        if ($LASTEXITCODE -ne 0 -or !($metadata -match "^package: name='io.lightlyapp.browser' versionCode='$versionCode' versionName='$([regex]::Escape($versionName))'") -or !($metadata -match "^native-code: 'arm64-v8a'\s*$")) {
            throw 'The release APK has an unexpected package, version, or architecture.'
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $apk).Path)
        try {
            foreach ($asset in @(
                'lib/arm64-v8a/libclear_http_engine.so',
                'lib/arm64-v8a/liblightly_ffmpeg.so',
                'assets/licenses/ffmpeg-LGPL-2.1.txt'
            )) {
                $entry = $archive.GetEntry($asset)
                if (!$entry -or $entry.Length -eq 0) {
                    throw "The release APK is missing a required asset: $asset"
                }
            }
        } finally {
            $archive.Dispose()
        }
        Get-Item -LiteralPath $apk
    } elseif ($Release) {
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

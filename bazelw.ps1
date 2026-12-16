#Requires -Version 7.3
# SPDX-License-Identifier: Apache-2.0
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Use ./bazelw on Linux or macOS.' }
$forwarded = $args
$version = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '.bazelversion') -Raw).Trim()
if ($version -cne '9.3.2') { throw 'Unexpected .bazelversion: update pinned hashes.' }
switch ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()) {
    'X64' {
        $platform = 'windows-x86_64'
        $sha = 'f395acbf1e6ffa714ef2da9e65403b0633f7cab8db2df90fe3a1ac89bab6ba2e'
    }
    'Arm64' {
        $platform = 'windows-arm64'
        $sha = '5b497632a6fbbe749fe548941f847ad60fa4b2f3861f7961ee286f9db8b58f76'
    }
    default { throw 'bazelw.ps1 supports Windows x64 and arm64.' }
}
$localAppData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
if (-not $localAppData) { throw 'Cannot locate the Windows per-user cache.' }
$cache = [IO.Path]::Combine($localAppData, 'weaver', 'bazel', $version)
$filename = "bazel-$version-$platform.exe"
$bazel = Join-Path $cache $filename
if (-not (Test-Path -LiteralPath $bazel -PathType Leaf)) {
    [void][IO.Directory]::CreateDirectory($cache)
    $download = Join-Path $cache ('.bazel.' + [Guid]::NewGuid().ToString('N'))
    try {
        Invoke-WebRequest -Uri "https://releases.bazel.build/$version/release/$filename" `
            -OutFile $download -MaximumRedirection 0 -MaximumRetryCount 2 -TimeoutSec 120
        if ((Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash -ine $sha) {
            throw 'Downloaded Bazel checksum mismatch.'
        }
        try { [IO.File]::Move($download, $bazel) }
        catch [IO.IOException] {
            if (-not (Test-Path -LiteralPath $bazel -PathType Leaf)) { throw }
        }
    } finally { [IO.File]::Delete($download) }
}
if ((Get-FileHash -LiteralPath $bazel -Algorithm SHA256).Hash -ine $sha) {
    throw "Cached Bazel checksum mismatch: $bazel"
}
$old = $env:DO_NOT_TRACK
Push-Location -LiteralPath $PSScriptRoot
try {
    $env:DO_NOT_TRACK = '1'
    $PSNativeCommandArgumentPassing = 'Standard'
    $PSNativeCommandUseErrorActionPreference = $false
    if ($forwarded.Count -eq 1 -and $forwarded[0] -ceq '--version') { & $bazel '--version' }
    else { & $bazel '--nosystem_rc' '--nohome_rc' @forwarded }
    $exitCode = $LASTEXITCODE
} finally {
    $env:DO_NOT_TRACK = $old
    Pop-Location
}
exit $exitCode

# Package Windows x64 inbox.exe + inboxctl.exe + web/dist + Inter fonts + Inbox.ico
# into Crypt-windows-x64.zip and per-user Crypt-windows-x64-setup.exe (scripts/win-installer.rs).
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$BinDir,
    [Parameter(Mandatory=$true)][string]$WebDir,
    [Parameter(Mandatory=$true)][string]$OutDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).ProviderPath
$BinDir = (Resolve-Path -LiteralPath $BinDir).ProviderPath
$WebDir = (Resolve-Path -LiteralPath $WebDir).ProviderPath
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path -LiteralPath $OutDir).ProviderPath

$gui = Join-Path $BinDir 'inbox.exe'
$ctl = Join-Path $BinDir 'inboxctl.exe'
$ico = Join-Path $root 'assets\Crypt.ico'
foreach ($f in @($gui, $ctl, $ico, (Join-Path $WebDir 'index.html'))) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { throw "Missing required input: $f" }
}

$version = if ($env:CRYPT_RELEASE_VERSION) { $env:CRYPT_RELEASE_VERSION } else { (Get-Content -LiteralPath (Join-Path $root 'VERSION') -Raw).Trim() }
$commit = if ($env:GITHUB_SHA) { $env:GITHUB_SHA } else { 'unknown' }

function Find-VcRuntimeDll([string]$Arch) {
    $roots = @()
    if ($env:VCToolsRedistDir -and (Test-Path -LiteralPath $env:VCToolsRedistDir -PathType Container)) {
        $roots += $env:VCToolsRedistDir
    }
    $pf86 = ${env:ProgramFiles(x86)}
    if ($pf86) {
        $vswhere = Join-Path $pf86 'Microsoft Visual Studio\Installer\vswhere.exe'
        if (Test-Path -LiteralPath $vswhere -PathType Leaf) {
            $global:LASTEXITCODE = 0
            $vsOut = @(& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath)
            if ($LASTEXITCODE -eq 0 -and $vsOut.Count -gt 0) {
                $vsPath = ([string]$vsOut[0]).Trim()
                if ($vsPath) {
                    $redistBase = Join-Path $vsPath 'VC\Redist\MSVC'
                    if (Test-Path -LiteralPath $redistBase -PathType Container) {
                        $verDirs = @(Get-ChildItem -LiteralPath $redistBase -Directory |
                            Where-Object { $_.Name -match '^\d+\.\d+\.\d+(\.\d+)?$' } |
                            Sort-Object { [version]$_.Name } -Descending)
                        foreach ($d in $verDirs) { $roots += $d.FullName }
                        $tagDirs = @(Get-ChildItem -LiteralPath $redistBase -Directory -Filter 'v14*' | Sort-Object Name -Descending)
                        foreach ($d in $tagDirs) { $roots += $d.FullName }
                    }
                }
            }
        }
    }
    foreach ($r in $roots) {
        $archDir = Join-Path $r $Arch
        if (-not (Test-Path -LiteralPath $archDir -PathType Container)) { continue }
        $crtDirs = @(Get-ChildItem -LiteralPath $archDir -Directory -Filter 'Microsoft.VC14*.CRT' | Sort-Object Name -Descending)
        foreach ($c in $crtDirs) {
            $cand = Join-Path $c.FullName 'vcruntime140.dll'
            if (Test-Path -LiteralPath $cand -PathType Leaf) { return $cand }
        }
    }
    return $null
}

$vcrt = Find-VcRuntimeDll 'x64'
if (-not $vcrt) { throw 'Could not locate MSVC redistributable vcruntime140.dll (x64).' }
$vcrtSig = Get-AuthenticodeSignature -LiteralPath $vcrt
if ($vcrtSig.Status -ne 'Valid' -or -not $vcrtSig.SignerCertificate -or $vcrtSig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation\b') {
    throw "vcruntime140.dll failed Microsoft Authenticode check ($($vcrtSig.Status)): $vcrt"
}

$tmpBase = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$stage = Join-Path $tmpBase ('crypt-win-pkg-' + [Guid]::NewGuid().ToString('N'))
$pkgDir = Join-Path $stage 'package'
New-Item -ItemType Directory -Force -Path $pkgDir | Out-Null
try {
    Copy-Item -LiteralPath $gui -Destination (Join-Path $pkgDir 'inbox.exe')
    Copy-Item -LiteralPath $ctl -Destination (Join-Path $pkgDir 'inboxctl.exe')
    Copy-Item -LiteralPath $vcrt -Destination (Join-Path $pkgDir 'vcruntime140.dll')
    Copy-Item -LiteralPath $ico -Destination (Join-Path $pkgDir 'Inbox.ico')
    @("Crypt $version", $commit) | Set-Content -LiteralPath (Join-Path $pkgDir 'README.txt') -Encoding ASCII

    $fontsSrc = Join-Path $root 'assets\fonts'
    if (Test-Path -LiteralPath $fontsSrc -PathType Container) {
        $fontsDst = Join-Path $pkgDir 'fonts'
        New-Item -ItemType Directory -Force -Path $fontsDst | Out-Null
        Copy-Item -Path (Join-Path $fontsSrc '*.ttf') -Destination $fontsDst
        $lic = Join-Path $fontsSrc 'LICENSE.txt'
        if (Test-Path -LiteralPath $lic -PathType Leaf) { Copy-Item -LiteralPath $lic -Destination $fontsDst }
    }
    $webDst = Join-Path $pkgDir 'web'
    New-Item -ItemType Directory -Force -Path $webDst | Out-Null
    Copy-Item -Path (Join-Path $WebDir '*') -Destination $webDst -Recurse -Force

    $zip = Join-Path $OutDir 'Crypt-windows-x64.zip'
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
    $global:LASTEXITCODE = 0
    & "$env:SystemRoot\System32\tar.exe" -a -c -f $zip -C $pkgDir .
    if ($LASTEXITCODE -ne 0) { throw "tar.exe zip creation failed ($LASTEXITCODE)" }

    $setup = Join-Path $OutDir 'Crypt-windows-x64-setup.exe'
    $env:INBOX_PAYLOAD_ZIP = $zip
    $env:INBOX_VERSION = $version
    $env:INBOX_APP_ID = 'ly.anoma.inbox'
    # Link the installer CRT statically so setup.exe runs on clean Windows without VC++ Redist.
    $global:LASTEXITCODE = 0
    & rustc --edition 2024 -O -C target-feature=+crt-static (Join-Path $PSScriptRoot 'win-installer.rs') -o $setup
    if ($LASTEXITCODE -ne 0) { throw "rustc failed for win-installer.rs ($LASTEXITCODE)" }

    $readobj = Get-Command llvm-readobj.exe -ErrorAction SilentlyContinue
    if ($readobj) {
        $global:LASTEXITCODE = 0
        $setupImp = @(& $readobj.Source --coff-imports $setup)
        if ($LASTEXITCODE -ne 0) { throw "llvm-readobj failed on $setup ($LASTEXITCODE)" }
        $setupDlls = @($setupImp |
            Select-String -Pattern '^\s*Name:\s*(.+)$' |
            ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() } |
            Sort-Object -Unique)
        if ($setupDlls -match '(?i)^vcruntime140(_1)?\.dll$') {
            throw "setup.exe must not depend on dynamic VCRUNTIME: $($setupDlls -join ', ')"
        }
    }

    foreach ($file in @($zip, $setup)) {
        $h = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-Host ("{0}: {1} bytes, sha256 {2}" -f (Split-Path -Leaf $file), (Get-Item -LiteralPath $file).Length, $h)
    }
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
}

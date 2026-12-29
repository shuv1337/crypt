# Build out\blood-crypt.exe on Windows with the pinned Blood 0.0.26 SDK.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'This build requires Windows.' }

function Find-MissingPkgFile([string]$Base, [string[]]$Names) {
    foreach ($name in $Names) {
        $rel = Join-Path $name 'package.blood'
        if (-not (Test-Path -LiteralPath (Join-Path $Base $rel) -PathType Leaf)) {
            return $rel
        }
    }
    $fetchRel = 'http\h1\fetch.blood'
    if (-not (Test-Path -LiteralPath (Join-Path $Base $fetchRel) -PathType Leaf)) {
        return $fetchRel
    }
    return $null
}

function Get-PkgManifestDigest([string]$Base, [string[]]$Names) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $ms = [IO.MemoryStream]::new()
    try {
        foreach ($name in $Names) {
            $label = [Text.Encoding]::UTF8.GetBytes($name + "`n")
            $ms.Write($label, 0, $label.Length)
            $bytes = [IO.File]::ReadAllBytes((Join-Path $Base (Join-Path $name 'package.blood')))
            $ms.Write($bytes, 0, $bytes.Length)
        }
        $ms.Position = 0
        $hash = $sha.ComputeHash($ms)
        return [BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()
    } finally {
        $ms.Dispose()
        $sha.Dispose()
    }
}

function Copy-Staged([string]$Source, [string]$Destination, [string]$Stamp = '') {
    # Use an absolute .blood path because .NET [IO.File] ignores PowerShell's Push-Location.
    $workRoot = Join-Path (Split-Path -Parent $Destination) '.blood'
    $staging = Join-Path $workRoot ('stage.' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $staging | Out-Null
    try {
        Copy-Item -LiteralPath $Source -Destination $staging -Recurse
        $staged = Join-Path $staging (Split-Path -Leaf $Source)
        Ensure-HttpReaderPatch $staged
        if ($Stamp) {
            [IO.File]::WriteAllText((Join-Path $staged '.stamp'), ($Stamp + "`n"), [Text.UTF8Encoding]::new($false))
        }
        $backup = $null
        if (Test-Path -LiteralPath $Destination) {
            $backup = Join-Path $workRoot ('old.' + [Guid]::NewGuid().ToString('N'))
            Move-Item -LiteralPath $Destination -Destination $backup
        }
        try {
            Move-Item -LiteralPath $staged -Destination $Destination
        } catch {
            if ($backup -and (Test-Path -LiteralPath $backup)) { Move-Item -LiteralPath $backup -Destination $Destination -ErrorAction SilentlyContinue }
            throw
        }
        if ($backup -and (Test-Path -LiteralPath $backup)) { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue }
    } finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Ensure-HttpReaderPatch([string]$PkgRoot) {
    $fetch = Join-Path $PkgRoot 'http\h1\fetch.blood'
    if (-not (Test-Path -LiteralPath $fetch -PathType Leaf)) { throw "Missing $fetch" }
    $src = [IO.File]::ReadAllText($fetch).Replace("`r`n", "`n")
    if ($src.Contains('pub fn http.Reader.head_cloned(')) { return }
    $anchor = 'pub fn http.Reader.consumed(r: http.Reader) -> u64 {'
    if (-not $src.Contains($anchor)) { throw "Unexpected pkg/http/h1/fetch.blood layout (anchor missing)" }
    $helpers = @(
        'pub fn http.Reader.push_bytes(mut r: http.Reader, bytes: [u8]) { r.plain.push_bytes(bytes) }',
        'pub fn http.Reader.plain_len(r: http.Reader) -> u64 { r.plain.len() }',
        'pub fn http.Reader.plain_view(r: http.Reader) -> [u8] from { r } { r.plain.view_of() }',
        'pub fn http.Reader.reserve_plain(mut r: http.Reader, cap: u64) { r.plain.reserve(cap) }',
        'pub fn http.Reader.zeroize_plain(mut r: http.Reader) { r.plain.zeroize() }',
        'pub fn http.Reader.reserve_body(mut r: http.Reader, cap: u64) { r.body.reserve(cap) }',
        'pub fn http.Reader.zeroize_body(mut r: http.Reader) { r.body.zeroize() }',
        'pub fn http.Reader.head_cloned(r: http.Reader) -> Option<http.ReplyHead> { r.head.clone() }',
        ''
    ) -join "`n"
    $idx = $src.IndexOf($anchor, [StringComparison]::Ordinal)
    $updated = $src.Substring(0, $idx) + $helpers + $src.Substring($idx)
    [IO.File]::WriteAllText($fetch, $updated, [Text.UTF8Encoding]::new($false))
}

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).ProviderPath
Push-Location -LiteralPath $root
try {
    $sdk = if ($env:BLOOD_SDK) { $env:BLOOD_SDK } else { Join-Path $root '.toolchain\blood-0.0.26' }
    if (Test-Path -LiteralPath $sdk -PathType Container) {
        $sdk = (Resolve-Path -LiteralPath $sdk).ProviderPath
    }
    $blood = Join-Path $sdk 'bin\blood.exe'
    # Official Windows release zips place std-store under share\blood\std-store; also accept bin\std-store.
    $stdStore = Join-Path $sdk 'share\blood\std-store'
    if (-not (Test-Path -LiteralPath $stdStore -PathType Container)) {
        $stdStore = Join-Path $sdk 'bin\std-store'
    }
    if (-not (Test-Path -LiteralPath $blood -PathType Leaf) -or -not (Test-Path -LiteralPath $stdStore -PathType Container)) {
        throw 'Set BLOOD_SDK to the Blood 0.0.26 SDK for Windows (bin\blood.exe, share\blood\std-store, and pkg).'
    }
    $global:LASTEXITCODE = 0
    $verOut = @(& $blood --version)
    $verLine = if ($verOut.Count -gt 0) { ([string]$verOut[0]).Trim() } else { '' }
    if ($LASTEXITCODE -ne 0 -or -not $verLine.StartsWith('blood 0.0.26 (#2be6ca2d,')) {
        throw 'Crypt requires Blood 0.0.26 for Windows (#2be6ca2d).'
    }

    # Every pkg/* workspace member declared in workspace.blood.
    $reqPkgs = @(
        'abi', 'color', 'gpu', 'html', 'motion',
        'tls', 'tls\io', 'diff', 'verify', 'schedule', 'http',
        'ui\authority', 'ui\doc', 'ui\handoff', 'ui\render_plan', 'ui\tokens',
        'ui', 'image'
    )
    $sdkPkg = Join-Path $sdk 'pkg'
    $pkgRoot = Join-Path $root 'pkg'
    New-Item -ItemType Directory -Force -Path (Join-Path $root '.blood'), (Join-Path $root 'out') | Out-Null
    $sdkStamp = Join-Path $sdkPkg '.stamp'
    $pkgStamp = Join-Path $pkgRoot '.stamp'
    $writeStamp = ''
    if (Test-Path -LiteralPath $sdkStamp -PathType Leaf) {
        $wantStamp = [IO.File]::ReadAllText($sdkStamp).Trim()
        if (-not $wantStamp.StartsWith('0.0.26-', [StringComparison]::Ordinal)) {
            throw "The Blood SDK pkg\.stamp does not match Blood 0.0.26: $wantStamp"
        }
    } else {
        # Unstamped SDK (e.g. Windows release ZIP + source archive pkg/): validate manifests and
        # derive a version/path/manifest stamp so an older staged pkg/ (such as 0.0.21) is replaced.
        if (-not (Test-Path -LiteralPath $sdkPkg -PathType Container)) {
            throw 'The Blood SDK is missing pkg.'
        }
        $missing = Find-MissingPkgFile $sdkPkg $reqPkgs
        if ($null -ne $missing) {
            throw "The Blood SDK is missing pkg\$missing."
        }
        $sig = Get-PkgManifestDigest $sdkPkg $reqPkgs
        $wantStamp = 'unstamped:{0}:{1}:{2}' -f $verLine, $sdkPkg, $sig
        $writeStamp = $wantStamp
    }

    $needPkg = (-not (Test-Path -LiteralPath $pkgStamp -PathType Leaf)) -or
        ([IO.File]::ReadAllText($pkgStamp).Trim() -ne $wantStamp) -or
        ($null -ne (Find-MissingPkgFile $pkgRoot $reqPkgs))
    if ($needPkg) {
        $missing = Find-MissingPkgFile $sdkPkg $reqPkgs
        if ($null -ne $missing) {
            throw "The Blood SDK is missing pkg\$missing."
        }
        Copy-Staged $sdkPkg $pkgRoot $writeStamp
    }
    Ensure-HttpReaderPatch $pkgRoot

    $db = if ($env:BLOOD_DB) { $env:BLOOD_DB } else { Join-Path $root '.blood\store' }
    $global:LASTEXITCODE = 0
    & $blood --db $db --all-errors build crypt.main -o 'out\blood-crypt.exe' @args
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}
exit $code

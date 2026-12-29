# Compile and link a cross-emitted x86_64-pc-windows-msvc Blood IR bundle into
# inbox.exe (GUI subsystem) and inboxctl.exe (console subsystem) using clang + lld-link.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$IrDir,
    [Parameter(Mandatory=$true)][string]$OutDir
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$IrDir = (Resolve-Path -LiteralPath $IrDir).ProviderPath
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path -LiteralPath $OutDir).ProviderPath

$manifest = Join-Path $IrDir 'MANIFEST.txt'
if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { throw "Missing $manifest" }
$manifestLines = @(Get-Content -LiteralPath $manifest)

# Switch sqlite shim.c off winsqlite3.h (which lacks localtime/utc); POSIX staging guards live in libs/sqlite/shim.c.
$shim = Join-Path $IrDir 'native\p0002\shim.c'
if (-not (Test-Path -LiteralPath $shim -PathType Leaf)) { throw "Missing expected sqlite shim: $shim" }
$origSrc = [IO.File]::ReadAllText($shim).Replace("`r`n", "`n")
$src = $origSrc
$hadWinHdr = $src -match '#include <winsqlite/winsqlite3\.h>'
if ($hadWinHdr) {
    $src = $src -replace '#include <winsqlite/winsqlite3\.h>', '#include <sqlite3.h>'
} elseif ($src -notmatch '#include <sqlite3\.h>') {
    throw "Unexpected SQLite header in $shim (neither winsqlite3.h nor sqlite3.h found)"
}
if ($src -ne $origSrc) {
    [IO.File]::WriteAllText($shim, $src, [Text.UTF8Encoding]::new($false))
    Write-Host 'Patched native/p0002/shim.c for _WIN32 amalgamation'
}

$tmpBase = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$objDir = Join-Path $tmpBase ('crypt-win-obj-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $objDir | Out-Null
try {
    $llFiles = @()
    foreach ($line in $manifestLines) {
        if ($line -match '^([0-9]{4}-[^ ]+\.ll) [0-9]') { $llFiles += $Matches[1] }
    }
    Write-Host "Compiling $($llFiles.Count) LLVM IR shards..."
    $llFiles | ForEach-Object -Parallel {
        $in = Join-Path $using:IrDir $_
        $out = Join-Path $using:objDir "$_.obj"
        & clang.exe -c -O2 -march=x86-64-v3 -ffp-contract=off -Wno-override-module `
            -ffunction-sections -fdata-sections -faddrsig -fms-runtime-lib=dll `
            --target=x86_64-pc-windows-msvc $in -o $out
        if ($LASTEXITCODE -ne 0) { throw "clang failed on $_ ($LASTEXITCODE)" }
    } -ThrottleLimit ([Environment]::ProcessorCount)

    $rVer = if ($env:CRYPT_RELEASE_VERSION) { $env:CRYPT_RELEASE_VERSION } else { '0.3.3' }
    $rBld = if ($env:CRYPT_BUILD_NUMBER) { $env:CRYPT_BUILD_NUMBER } else { '0' }
    $rPk  = if ($env:CRYPT_UPDATE_PUBLIC_KEY) { $env:CRYPT_UPDATE_PUBLIC_KEY } else { '' }
    function Esc-C([string]$s) {
        if ($s.Contains("`r") -or $s.Contains("`n")) { throw 'Build metadata variable must not contain newlines.' }
        return ($s -replace '\\', '\\' -replace '"', '\"')
    }
    $eVer = Esc-C $rVer
    $eBld = Esc-C $rBld
    $ePk  = Esc-C $rPk

    $nativeSrcs = @()
    foreach ($line in $manifestLines) {
        if ($line -match '^native-src: ([^ ]+) [0-9]') { $nativeSrcs += $Matches[1] }
    }
    # Download (inside $objDir so finally cleans up) and compile the pinned SQLite 3.54.0 amalgamation.
    $sqliteVer = '3540000'
    $sqliteZipName = "sqlite-amalgamation-$sqliteVer.zip"
    $sqliteSha = '68e913b0fe8ec6b4e5f391c594a28872884e80d6cd042a1e50c957be46b5aa4d'
    $sqliteZip = Join-Path $objDir $sqliteZipName
    Write-Host "Downloading $sqliteZipName..."
    & curl.exe --proto '=https' -fsSL --retry 3 --retry-delay 5 --connect-timeout 15 --max-time 180 `
        -o $sqliteZip "https://sqlite.org/2026/$sqliteZipName"
    if ($LASTEXITCODE -ne 0) { throw "curl failed downloading $sqliteZipName ($LASTEXITCODE)" }
    $gotSha = (Get-FileHash -LiteralPath $sqliteZip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($gotSha -ne $sqliteSha) { throw "SQLite amalgamation SHA-256 mismatch: got $gotSha, expected $sqliteSha" }
    Expand-Archive -LiteralPath $sqliteZip -DestinationPath $objDir -Force
    $sqliteDir = Join-Path $objDir "sqlite-amalgamation-$sqliteVer"
    if (-not (Test-Path -LiteralPath (Join-Path $sqliteDir 'sqlite3.c') -PathType Leaf)) {
        throw "Extracted SQLite archive missing sqlite3.c under $sqliteDir"
    }
    Write-Host 'Compiling sqlite3.c amalgamation (FTS5, JSON, threadsafe)...'
    & clang.exe -c -O2 -Wno-everything -ffunction-sections -fdata-sections -march=x86-64-v3 `
        -fms-runtime-lib=dll --target=x86_64-pc-windows-msvc `
        -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_FTS5 -DSQLITE_DQS=0 -DSQLITE_DEFAULT_MEMSTATUS=0 `
        -DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_USE_URI=1 `
        (Join-Path $sqliteDir 'sqlite3.c') -o (Join-Path $objDir 'sqlite3.obj')
    if ($LASTEXITCODE -ne 0) { throw "clang failed on sqlite3.c ($LASTEXITCODE)" }

    $incFlags = @(
        ('-I' + $sqliteDir),
        ('-I' + (Join-Path $IrDir 'native\p0001')),
        ('-I' + (Join-Path $IrDir 'native\p0001\win')),
        ('-I' + (Join-Path $IrDir 'native\p0001\mac')),
        ('-I' + (Join-Path $IrDir 'native\p0002')),
        ('-I' + (Join-Path $IrDir 'native\p0003\native'))
    )
    Write-Host "Compiling $($nativeSrcs.Count) native C files..."
    foreach ($rel in $nativeSrcs) {
        $in = Join-Path $IrDir ($rel.Replace('/', '\'))
        $out = Join-Path $objDir (($rel -replace '[/\\]', '__') + '.obj')
        $defs = @()
        if ($rel -like '*oauth_bundle.c') {
            $defs = @(
                '-DCRYPT_GOOGLE_CLIENT_ID=""',
                '-DCRYPT_GOOGLE_CLIENT_SECRET=""',
                '-DINBOX_MICROSOFT_APP_ID=""',
                '-DINBOX_MICROSOFT_TENANT=""',
                "-DCRYPT_RELEASE_VERSION=`"$eVer`"",
                "-DCRYPT_BUILD_NUMBER=`"$eBld`"",
                "-DCRYPT_UPDATE_PUBLIC_KEY=`"$ePk`""
            )
        }
        & clang.exe -c -O2 -std=c23 -Wno-macro-redefined -D_CRT_SECURE_NO_WARNINGS -DWIN32_LEAN_AND_MEAN -DNOMINMAX -DUNICODE -D_UNICODE -DCOBJMACROS `
            -march=x86-64-v3 -fms-runtime-lib=dll --target=x86_64-pc-windows-msvc `
            @incFlags @defs $in -o $out
        if ($LASTEXITCODE -ne 0) { throw "clang failed on native source $rel ($LASTEXITCODE)" }
    }

    $objs = @(Get-ChildItem -LiteralPath $objDir -Filter '*.obj' | Sort-Object Name | ForEach-Object { $_.FullName })
    $rsp = Join-Path $objDir 'link.rsp'
    $rspLines = @($objs | ForEach-Object { '"' + ($_.Replace('\', '/').Replace('"', '\"')) + '"' })
    [IO.File]::WriteAllText($rsp, (($rspLines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))

    $winLibs = @(
        'kernel32.lib', 'synchronization.lib', 'bcrypt.lib', 'ws2_32.lib', 'secur32.lib', 'crypt32.lib',
        'comdlg32.lib', 'shell32.lib', 'user32.lib', 'gdi32.lib', 'ole32.lib', 'oleaut32.lib',
        'advapi32.lib', 'd3d12.lib', 'dxgi.lib', 'dwrite.lib', 'dcomp.lib', 'dwmapi.lib',
        'imm32.lib', 'dxguid.lib',
        'legacy_stdio_definitions.lib', 'msvcrt.lib', 'ucrt.lib', 'vcruntime.lib'
    )

    $guiExe = Join-Path $OutDir 'inbox.exe'
    & lld-link.exe /NOLOGO /Brepro /SUBSYSTEM:WINDOWS /ENTRY:mainCRTStartup /STACK:8388608 `
        /NODEFAULTLIB:libcmt /OPT:REF /OPT:SAFEICF /DEBUG:NONE "/OUT:$guiExe" "@$rsp" @winLibs
    if ($LASTEXITCODE -ne 0) { throw "lld-link failed for inbox.exe ($LASTEXITCODE)" }

    $ctlExe = Join-Path $OutDir 'inboxctl.exe'
    & lld-link.exe /NOLOGO /Brepro /SUBSYSTEM:CONSOLE /STACK:8388608 `
        /NODEFAULTLIB:libcmt /OPT:REF /OPT:SAFEICF /DEBUG:NONE "/OUT:$ctlExe" "@$rsp" @winLibs
    if ($LASTEXITCODE -ne 0) { throw "lld-link failed for inboxctl.exe ($LASTEXITCODE)" }

    foreach ($spec in @(
        @{ Path = $guiExe; Subsystem = 2; Label = 'IMAGE_SUBSYSTEM_WINDOWS_GUI' },
        @{ Path = $ctlExe; Subsystem = 3; Label = 'IMAGE_SUBSYSTEM_WINDOWS_CUI' }
    )) {
        $exe = $spec.Path
        $b = [IO.File]::ReadAllBytes($exe)
        $peOff = [BitConverter]::ToInt32($b, 0x3C)
        $machine = [BitConverter]::ToUInt16($b, $peOff + 4)
        $magic = [BitConverter]::ToUInt16($b, $peOff + 24)
        $subsystem = [BitConverter]::ToUInt16($b, $peOff + 24 + 68)
        if ($b[0] -ne 0x4D -or $b[1] -ne 0x5A -or $machine -ne 0x8664 -or $magic -ne 0x020B) {
            throw "Invalid PE32+ x64 image ($exe)"
        }
        if ($subsystem -ne $spec.Subsystem) {
            throw "Unexpected PE subsystem $subsystem for $exe (expected $($spec.Subsystem) / $($spec.Label))"
        }
        $global:LASTEXITCODE = 0
        $impOut = @(& llvm-readobj.exe --coff-imports $exe)
        if ($LASTEXITCODE -ne 0) { throw "llvm-readobj failed for $exe ($LASTEXITCODE)" }
        $dlls = @($impOut |
            Select-String -Pattern '^\s*Name:\s*(.+)$' |
            ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() } |
            Sort-Object -Unique)
        if ($dlls.Count -eq 0) { throw "llvm-readobj returned no DLL imports for $exe" }
        $mingw = @($dlls | Where-Object { $_ -match '(?i)^(libgcc|libstdc|libwinpthread|msys|mingwm|zlib1|libssp|libc\+\+)' })
        if ($mingw.Count -gt 0) { throw "Zero-MinGW gate failed for $($exe): $($mingw -join ', ')" }
        if ($dlls -match '(?i)^winsqlite3\.dll$') { throw "winsqlite3.dll import forbidden for $($exe)" }
        Write-Host ("Verified {0} ({1}): {2} bytes, {3} DLLs: {4}" -f (Split-Path -Leaf $exe), $spec.Label, $b.Length, $dlls.Count, ($dlls -join ', '))
    }

    # Smoke-test --version & --help in isolated sandbox
    $sandbox = Join-Path $objDir 'sandbox'
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    function Run-Iso([string]$Exe, [string[]]$ArgList) {
        $joined = ($ArgList -join ' ')
        Write-Host ("Smoke: {0} {1}" -f (Split-Path -Leaf $Exe), $joined)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        foreach ($a in $ArgList) { [void]$psi.ArgumentList.Add($a) }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['USERPROFILE'] = $sandbox
        $psi.EnvironmentVariables['APPDATA'] = $sandbox
        $psi.EnvironmentVariables['LOCALAPPDATA'] = $sandbox
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(15000)) {
            try { $p.Kill($true) } catch {}
            throw "Timed out after 15s running $(Split-Path -Leaf $Exe) $joined"
        }
        $o = ($outTask.GetAwaiter().GetResult() + $errTask.GetAwaiter().GetResult()).Trim()
        return @{ Code = $p.ExitCode; Out = $o }
    }
    $wantVer = "Crypt $rVer ($rBld)"
    $rv = Run-Iso $guiExe @('--version')
    if ($rv.Code -ne 0 -or $rv.Out -ne $wantVer) { throw "inbox.exe --version got '$($rv.Out)' (rc=$($rv.Code)), expected '$wantVer'" }
    $rc = Run-Iso $ctlExe @('--version')
    if ($rc.Code -ne 0 -or -not $rc.Out.StartsWith('inboxctl ')) { throw "inboxctl.exe --version failed: '$($rc.Out)' (rc=$($rc.Code))" }
    $rh = Run-Iso $ctlExe @('--help')
    if ($rh.Code -ne 0) { throw "inboxctl.exe --help failed (rc=$($rh.Code))" }
    $rInj1 = Run-Iso $guiExe @('mailto:alice@example.com', '--demo')
    if ($rInj1.Code -ne 2) { throw "Expected mailto: flag injection to exit 2, got $($rInj1.Code)" }
    $rInj2 = Run-Iso $guiExe @('inbox://mail/YQ/Yg', '--demo')
    if ($rInj2.Code -ne 2) { throw "Expected inbox:// flag injection to exit 2, got $($rInj2.Code)" }
    if (@(Get-ChildItem -LiteralPath $sandbox -Force).Count -ne 0) { throw 'Smoke test wrote into sandbox' }
    # Verify download marking (Zone.Identifier) and open-type allowlist natively on Windows NTFS.
    $probeC = Join-Path $objDir 'att_probe.c'
    $probeObj = Join-Path $objDir 'att_probe.obj'
    $probeExe = Join-Path $objDir 'att_probe.exe'
    $oauthObj = Join-Path $objDir 'native__p0000__oauth_bundle.c.obj'
    @'
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <aclapi.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int blood_crypt_open_allowed_path(const uint8_t *p, uint64_t n, int html);
extern uint8_t blood_crypt_mark_downloaded(const uint8_t *p, uint64_t n);
extern uint8_t blood_crypt_prepare_open(const uint8_t *p, uint64_t n, int html);
extern uint64_t blood_crypt_kc_file_read(const uint8_t *p, uint64_t n, uint8_t *out, uint64_t cap, uint32_t *status);
extern uint32_t blood_crypt_kc_file_write(const uint8_t *p, uint64_t n, const uint8_t *d, uint64_t dn);

static int chk(int cond, const char *msg) {
    if (!cond) { fprintf(stderr, "FAIL: %s\n", msg); return 0; }
    return 1;
}
static int allow(const char *s, int h) { return blood_crypt_open_allowed_path((const uint8_t *)s, strlen(s), h); }
static int mark(const char *s) { return blood_crypt_mark_downloaded((const uint8_t *)s, strlen(s)); }
static int write_file(const char *p, const char *data) {
    HANDLE h = CreateFileA(p, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    DWORD w = 0, n = (DWORD)strlen(data);
    BOOL ok = WriteFile(h, data, n, &w, NULL) && w == n;
    CloseHandle(h);
    return ok ? 1 : 0;
}
static int has_zone3(const char *p) {
    char ads[MAX_PATH * 2];
    snprintf(ads, sizeof ads, "%s:Zone.Identifier", p);
    HANDLE h = CreateFileA(ads, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (h == INVALID_HANDLE_VALUE) return 0;
    char buf[128];
    DWORD r = 0;
    BOOL ok = ReadFile(h, buf, sizeof(buf) - 1, &r, NULL);
    CloseHandle(h);
    if (!ok) return 0;
    buf[r] = '\0';
    return strstr(buf, "ZoneId=3") != NULL;
}
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    const char *dir = argv[1];
    int ok = 1;
    ok &= chk(allow("C:\\t\\Invoice.pdf.cmd", 0) == 0, "reject .pdf.cmd");
    ok &= chk(allow("C:\\t\\x.cmd.", 0) == 0, "reject trailing dot .cmd.");
    ok &= chk(allow("C:\\t\\x.cmd  ", 0) == 0, "reject trailing space .cmd");
    ok &= chk(allow("C:\\t\\ok.pdf:evil", 0) == 0, "reject ADS colon");
    ok &= chk(allow("C:\\t\\a.js", 0) == 0, "reject .js");
    ok &= chk(allow("C:\\t\\a.hta", 0) == 0, "reject .hta");
    ok &= chk(allow("C:\\t\\a.lnk", 0) == 0, "reject .lnk");
    ok &= chk(allow("C:\\t\\a.exe", 0) == 0, "reject .exe");
    ok &= chk(allow("C:\\t\\a.zip", 0) == 0, "reject .zip");
    ok &= chk(allow("C:\\t\\a.svg", 0) == 0, "reject .svg");
    ok &= chk(allow("C:\\t\\a.docm", 0) == 0, "reject .docm");
    ok &= chk(allow("C:\\t\\abc-message.html", 0) == 0, "reject html in open_file");
    ok &= chk(allow("C:\\t\\evil.html", 1) == 0, "reject arbitrary html in open_html");
    ok &= chk(allow("C:\\t\\a.pdf.", 0) == 0, "reject trailing dot a.pdf.");
    ok &= chk(allow("C:\\t\\a.pdf ", 0) == 0, "reject trailing space a.pdf");
    ok &= chk(allow("C:\\t\\a.pdf\t", 0) == 0, "reject trailing tab a.pdf");
    ok &= chk(allow("C:\\t.\\a.pdf", 0) == 0, "reject trailing dot dir");
    ok &= chk(allow("C:\\t\\CON .txt", 0) == 0, "reject CON .txt");
    ok &= chk(allow("C:\\t\\NUL.pdf", 0) == 0, "reject NUL.pdf");
    ok &= chk(allow("C:\\t\\COM0.txt", 0) == 0, "reject COM0.txt");
    ok &= chk(allow("C:\\t\\COM1.txt", 0) == 0, "reject COM1.txt");
    ok &= chk(allow("C:\\t\\LPT0.txt", 0) == 0, "reject LPT0.txt");
    ok &= chk(allow("C:rel.pdf", 0) == 0, "reject drive-relative path");
    ok &= chk(allow("\\\\127.0.0.1\\share\\a.pdf", 0) == 0, "reject UNC backslash");
    ok &= chk(allow("//127.0.0.1/share/a.pdf", 0) == 0, "reject UNC slash");
    ok &= chk(allow("/\?\?/UNC/127.0.0.1/s/a.pdf", 0) == 0, "reject /\?\?/ NT namespace");
    ok &= chk(allow("\\??\\C:\\t\\a.pdf", 0) == 0, "reject \\??\\ NT namespace");
    ok &= chk(mark("\\\\127.0.0.1\\share\\a.pdf") == 0, "mark rejects UNC");
    ok &= chk(mark("/\?\?/UNC/127.0.0.1/s/a.pdf") == 0, "mark rejects /\?\?/");
    ok &= chk(allow("C:\\t\\abc-report.pdf", 0) == 1, "allow .pdf");
    ok &= chk(allow("C:\\t\\abc-message.html", 1) == 1, "allow -message.html");

    char pdf[MAX_PATH], cmd[MAX_PATH], cmddot[MAX_PATH], cand[MAX_PATH];
    snprintf(pdf, sizeof pdf, "%s\\abc-report.pdf", dir);
    snprintf(cmd, sizeof cmd, "%s\\Invoice.pdf.cmd", dir);
    snprintf(cmddot, sizeof cmddot, "%s\\Invoice.pdf.cmd.", dir);
    ok &= chk(write_file(pdf, "%PDF-1.4\n"), "create pdf");
    ok &= chk(write_file(cmd, "echo hi\r\n"), "create cmd");

    // Verify reserved device and trailing-dot/space/tab rejection inside an existing directory.
    static const char *const bad_leaves[] = {
        "CON .txt", "NUL.pdf", "COM0.txt", "LPT0.txt",
        "abc-report.pdf.", "abc-report.pdf ", "abc-report.pdf\t",
        NULL
    };
    for (size_t i = 0; bad_leaves[i] != NULL; i++) {
        snprintf(cand, sizeof cand, "%s\\%s", dir, bad_leaves[i]);
        ok &= chk(mark(cand) == 0, "mark rejects device/trailing leaf in existing dir");
    }
    ok &= chk(!has_zone3(pdf), "pdf untouched after trailing-dot/space mark attempts");

    ok &= chk(blood_crypt_prepare_open((const uint8_t *)cmd, strlen(cmd), 0) == 0, "prepare_open blocks .cmd");
    ok &= chk(blood_crypt_prepare_open((const uint8_t *)cmddot, strlen(cmddot), 0) == 0, "prepare_open blocks .cmd.");
    ok &= chk(!has_zone3(cmd), "blocked cmd untouched before mark");
    ok &= chk(blood_crypt_mark_downloaded((const uint8_t *)cmd, strlen(cmd)) == 1, "mark_downloaded cmd");
    ok &= chk(has_zone3(cmd), "saved cmd has Zone.Identifier ZoneId=3");
    ok &= chk(blood_crypt_prepare_open((const uint8_t *)pdf, strlen(pdf), 0) == 1, "prepare_open allows pdf");
    ok &= chk(has_zone3(pdf), "opened pdf has Zone.Identifier ZoneId=3");
    char sec[MAX_PATH];
    snprintf(sec, sizeof sec, "%s\\secret.json", dir);
    ok &= chk(blood_crypt_kc_file_write((const uint8_t *)sec, strlen(sec), (const uint8_t *)"{}", 2) == 0, "kc_file_write");
    {
        uint8_t rbuf[16] = {0};
        uint32_t st = 99;
        uint64_t rn = blood_crypt_kc_file_read((const uint8_t *)sec, strlen(sec), rbuf, sizeof rbuf, &st);
        ok &= chk(st == 0 && rn == 2 && memcmp(rbuf, "{}", 2) == 0, "kc_file_read valid");
        static const char *const bad_kc_leaves[] = {
            "CON .txt", "NUL.pdf", "COM0.txt", "LPT0.txt",
            "secret.json.", "secret.json ", "secret.json\t", "secret.json:ads",
            NULL
        };
        for (size_t i = 0; bad_kc_leaves[i] != NULL; i++) {
            snprintf(cand, sizeof cand, "%s\\%s", dir, bad_kc_leaves[i]);
            st = 0;
            // Status 3 is BLOOD_CRYPT_KC_DENIED (proves pre-Win32 guard rejected, not MISSING).
            ok &= chk(blood_crypt_kc_file_read((const uint8_t *)cand, strlen(cand), rbuf, sizeof rbuf, &st) == 0 && st == 3,
                      "kc_file_read denies unsafe leaf");
            ok &= chk(blood_crypt_kc_file_write((const uint8_t *)cand, strlen(cand), (const uint8_t *)"{}", 2) == 3,
                      "kc_file_write denies unsafe leaf");
        }
        static const char *const bad_kc_paths[] = {
            "C:secret.json", "\\\\127.0.0.1\\share\\secret.json", "/\?\?/UNC/127.0.0.1/s/secret.json", NULL
        };
        for (size_t i = 0; bad_kc_paths[i] != NULL; i++) {
            st = 0;
            ok &= chk(blood_crypt_kc_file_read((const uint8_t *)bad_kc_paths[i], strlen(bad_kc_paths[i]), rbuf, sizeof rbuf, &st) == 0 && st == 3,
                      "kc_file_read denies remote/drive-rel");
            ok &= chk(blood_crypt_kc_file_write((const uint8_t *)bad_kc_paths[i], strlen(bad_kc_paths[i]), (const uint8_t *)"{}", 2) == 3,
                      "kc_file_write denies remote/drive-rel");
        }
    }
    {
        PSECURITY_DESCRIPTOR sd = NULL;
        PACL dacl = NULL;
        DWORD sr = GetNamedSecurityInfoA(sec, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, NULL, NULL, &dacl, NULL, &sd);
        SECURITY_DESCRIPTOR_CONTROL ctrl = 0;
        DWORD rev = 0;
        ok &= chk(sr == ERROR_SUCCESS && dacl != NULL && dacl->AceCount == 1 &&
                  GetSecurityDescriptorControl(sd, &ctrl, &rev) && (ctrl & SE_DACL_PROTECTED) != 0,
                  "kc_file_write sets protected single-ACE owner-only DACL");
        if (sd) LocalFree(sd);
    }
    if (!ok) return 1;
    printf("WIN_MOTW_PROBE_OK\n");
    return 0;
}
'@ | Set-Content -LiteralPath $probeC -Encoding ascii
    & clang.exe -c -O2 -std=c23 -D_CRT_SECURE_NO_WARNINGS --target=x86_64-pc-windows-msvc -fms-runtime-lib=dll $probeC -o $probeObj
    if ($LASTEXITCODE -ne 0) { throw "clang failed on att_probe.c ($LASTEXITCODE)" }
    & lld-link.exe /NOLOGO /SUBSYSTEM:CONSOLE /NODEFAULTLIB:libcmt "/OUT:$probeExe" $probeObj $oauthObj kernel32.lib advapi32.lib legacy_stdio_definitions.lib msvcrt.lib ucrt.lib vcruntime.lib
    if ($LASTEXITCODE -ne 0) { throw "lld-link failed on att_probe.exe ($LASTEXITCODE)" }
    $probeDir = Join-Path $objDir 'probe-files'
    New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
    $rp = Run-Iso $probeExe @($probeDir)
    if ($rp.Code -ne 0 -or $rp.Out -ne 'WIN_MOTW_PROBE_OK') { throw "att_probe.exe failed (rc=$($rp.Code)): $($rp.Out)" }

    # Also verify live SaveAttachment via inbox.exe writes Zone.Identifier ZoneId=3
    # Use a nested, not-yet-created backslash path to verify host-flavor parent creation.
    $demoProf = Join-Path $objDir 'demo-nested\sub\prof'
    $demoOut = Join-Path $objDir 'demo-saved.csv'
    $ri = Run-Iso $ctlExe @('--profile', $demoProf, 'demo', 'init')
    if ($ri.Code -ne 0) { throw "demo init failed (rc=$($ri.Code)): $($ri.Out)" }
    # Verify SQLite localtime/utc modifiers work (regression test for winsqlite3.dll returning NULL).
    $rvSplit = Run-Iso $ctlExe @('--profile', $demoProf, 'view', '--preset', 'splits', '--limit', '5')
    if ($rvSplit.Code -ne 0) { throw "demo view --preset splits failed (rc=$($rvSplit.Code)): $($rvSplit.Out)" }
    $parsedSplit = $rvSplit.Out | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $parsedSplit.View -or [int]$parsedSplit.View.rows_total -le 0) {
        throw "demo view --preset splits returned empty/invalid View: $($rvSplit.Out)"
    }
    Write-Host 'Live demo view --preset splits (SQLite localtime) OK'
    $saveJson = '{"SaveAttachment":{"key":{"account":"studio","id":"demo:studio:1"},"message":"demo:studio:1:5","part":"1","to":"' + ($demoOut.Replace('\', '\\')) + '","overwrite":true}}'
    $psiS = New-Object System.Diagnostics.ProcessStartInfo
    $psiS.FileName = $guiExe
    $psiS.Arguments = "--profile `"$demoProf`" --command"
    $psiS.UseShellExecute = $false
    $psiS.CreateNoWindow = $true
    $psiS.RedirectStandardInput = $true
    $psiS.RedirectStandardOutput = $true
    $psiS.RedirectStandardError = $true
    $psiS.EnvironmentVariables['USERPROFILE'] = $sandbox
    $psiS.EnvironmentVariables['APPDATA'] = $sandbox
    $psiS.EnvironmentVariables['LOCALAPPDATA'] = $sandbox
    $ps = [System.Diagnostics.Process]::Start($psiS)
    $ps.StandardInput.Write($saveJson)
    $ps.StandardInput.Close()
    $so = $ps.StandardOutput.ReadToEndAsync()
    $se = $ps.StandardError.ReadToEndAsync()
    if (-not $ps.WaitForExit(15000)) { try { $ps.Kill($true) } catch {}; throw 'SaveAttachment smoke timed out' }
    if ($ps.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $demoOut -PathType Leaf)) {
        throw "SaveAttachment smoke failed (rc=$($ps.ExitCode)): $($so.GetAwaiter().GetResult()) $($se.GetAwaiter().GetResult())"
    }
    $zone = Get-Content -LiteralPath $demoOut -Stream Zone.Identifier -Raw -ErrorAction Stop
    if ($zone -notmatch 'ZoneId=3') { throw "SaveAttachment output missing ZoneId=3: $zone" }
    Write-Host 'Live SaveAttachment Zone.Identifier ZoneId=3 OK'
    Write-Host "Smoke OK: $($rv.Out) / $($rc.Out)"
} finally {
    Remove-Item -LiteralPath $objDir -Recurse -Force -ErrorAction SilentlyContinue
}
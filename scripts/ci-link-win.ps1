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

# Guard POSIX-only VACUUM INTO cleanup in SDK 3e3a92ed sqlite shim.c (matches scripts/build-win.ps1).
$shim = Join-Path $IrDir 'native\p0002\shim.c'
if (Test-Path -LiteralPath $shim -PathType Leaf) {
    $src = [IO.File]::ReadAllText($shim).Replace("`r`n", "`n")
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $dig = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($src))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
    if ($dig -eq 'e9368f53b188f62f129f4dd0adc7938f3e8745b748fd953774535f56c4ef6976') {
        $src = $src -replace '(?ms)^( +)if \(staging != NULL\) \{\n.*?\n\1\}', "#ifndef _WIN32`n`$0`n#endif"
        [IO.File]::WriteAllText($shim, $src, [Text.UTF8Encoding]::new($false))
        Write-Host 'Patched native/p0002/shim.c for _WIN32'
    }
}

$objDir = Join-Path $env:RUNNER_TEMP ('crypt-win-obj-' + [Guid]::NewGuid().ToString('N'))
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

    $rVer = if ($env:CRYPT_RELEASE_VERSION) { $env:CRYPT_RELEASE_VERSION } else { '0.3.1' }
    $rBld = if ($env:CRYPT_BUILD_NUMBER) { $env:CRYPT_BUILD_NUMBER } else { '0' }
    $rPk  = if ($env:CRYPT_UPDATE_PUBLIC_KEY) { $env:CRYPT_UPDATE_PUBLIC_KEY } else { '' }
    function Esc-C([string]$s) { return ($s -replace '\\', '\\' -replace '"', '\"') }
    $eVer = Esc-C $rVer
    $eBld = Esc-C $rBld
    $ePk  = Esc-C $rPk

    $nativeSrcs = @()
    foreach ($line in $manifestLines) {
        if ($line -match '^native-src: ([^ ]+) [0-9]') { $nativeSrcs += $Matches[1] }
    }
    $incFlags = @(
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
        'kernel32.lib', 'synchronization.lib', 'bcrypt.lib', 'ws2_32.lib', 'secur32.lib',
        'comdlg32.lib', 'shell32.lib', 'user32.lib', 'gdi32.lib', 'ole32.lib', 'oleaut32.lib',
        'advapi32.lib', 'd3d12.lib', 'dxgi.lib', 'dwrite.lib', 'dcomp.lib', 'dwmapi.lib',
        'imm32.lib', 'dxguid.lib', 'winsqlite3.lib',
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

    foreach ($exe in @($guiExe, $ctlExe)) {
        $b = [IO.File]::ReadAllBytes($exe)
        $peOff = [BitConverter]::ToInt32($b, 0x3C)
        $machine = [BitConverter]::ToUInt16($b, $peOff + 4)
        $magic = [BitConverter]::ToUInt16($b, $peOff + 24)
        if ($b[0] -ne 0x4D -or $b[1] -ne 0x5A -or $machine -ne 0x8664 -or $magic -ne 0x020B) {
            throw "Invalid PE32+ x64 image ($exe)"
        }
        $dlls = @(& llvm-readobj.exe --coff-imports $exe |
            Select-String -Pattern 'Name: (.*)' |
            ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() } |
            Sort-Object -Unique)
        $mingw = @($dlls | Where-Object { $_ -match '(?i)^(libgcc|libstdc|libwinpthread|msys|mingwm|zlib1|libssp|libc\+\+)' })
        if ($mingw.Count -gt 0) { throw "Zero-MinGW gate failed for $($exe): $($mingw -join ', ')" }
        Write-Host ("Verified {0}: {1} bytes, {2} DLLs: {3}" -f (Split-Path -Leaf $exe), $b.Length, $dlls.Count, ($dlls -join ', '))
    }

    # Smoke-test --version & --help in isolated sandbox
    $sandbox = Join-Path $objDir 'sandbox'
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    function Run-Iso([string]$Exe, [string[]]$ArgList) {
        $joined = ($ArgList -join ' ')
        Write-Host ("Smoke: {0} {1}" -f (Split-Path -Leaf $Exe), $joined)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        $psi.Arguments = $joined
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
    if (@(Get-ChildItem -LiteralPath $sandbox -Force).Count -ne 0) { throw 'Smoke test wrote into sandbox' }
    # Verify download marking (Zone.Identifier) and open-type allowlist natively on Windows NTFS.
    $probeC = Join-Path $objDir 'att_probe.c'
    $probeObj = Join-Path $objDir 'att_probe.obj'
    $probeExe = Join-Path $objDir 'att_probe.exe'
    $oauthObj = Join-Path $objDir 'native__p0000__oauth_bundle.c.obj'
    @'
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int blood_crypt_open_allowed_path(const uint8_t *p, uint64_t n, int html);
extern uint8_t blood_crypt_mark_downloaded(const uint8_t *p, uint64_t n);
extern uint8_t blood_crypt_prepare_open(const uint8_t *p, uint64_t n, int html);

static int chk(int cond, const char *msg) {
    if (!cond) { fprintf(stderr, "FAIL: %s\n", msg); return 0; }
    return 1;
}
static int allow(const char *s, int h) { return blood_crypt_open_allowed_path((const uint8_t *)s, strlen(s), h); }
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
    ok &= chk(allow("C:\\t\\abc-report.pdf", 0) == 1, "allow .pdf");
    ok &= chk(allow("C:\\t\\abc-message.html", 1) == 1, "allow -message.html");

    char pdf[MAX_PATH], cmd[MAX_PATH], cmddot[MAX_PATH];
    snprintf(pdf, sizeof pdf, "%s\\abc-report.pdf", dir);
    snprintf(cmd, sizeof cmd, "%s\\Invoice.pdf.cmd", dir);
    snprintf(cmddot, sizeof cmddot, "%s\\Invoice.pdf.cmd.", dir);
    ok &= chk(write_file(pdf, "%PDF-1.4\n"), "create pdf");
    ok &= chk(write_file(cmd, "echo hi\r\n"), "create cmd");

    ok &= chk(blood_crypt_prepare_open((const uint8_t *)cmd, strlen(cmd), 0) == 0, "prepare_open blocks .cmd");
    ok &= chk(blood_crypt_prepare_open((const uint8_t *)cmddot, strlen(cmddot), 0) == 0, "prepare_open blocks .cmd.");
    ok &= chk(!has_zone3(cmd), "blocked cmd untouched before mark");
    ok &= chk(blood_crypt_mark_downloaded((const uint8_t *)cmd, strlen(cmd)) == 1, "mark_downloaded cmd");
    ok &= chk(has_zone3(cmd), "saved cmd has Zone.Identifier ZoneId=3");
    ok &= chk(blood_crypt_prepare_open((const uint8_t *)pdf, strlen(pdf), 0) == 1, "prepare_open allows pdf");
    ok &= chk(has_zone3(pdf), "opened pdf has Zone.Identifier ZoneId=3");
    if (!ok) return 1;
    printf("WIN_MOTW_PROBE_OK\n");
    return 0;
}
'@ | Set-Content -LiteralPath $probeC -Encoding ascii
    & clang.exe -c -O2 -std=c23 -D_CRT_SECURE_NO_WARNINGS --target=x86_64-pc-windows-msvc -fms-runtime-lib=dll $probeC -o $probeObj
    if ($LASTEXITCODE -ne 0) { throw "clang failed on att_probe.c ($LASTEXITCODE)" }
    & lld-link.exe /NOLOGO /SUBSYSTEM:CONSOLE /NODEFAULTLIB:libcmt "/OUT:$probeExe" $probeObj $oauthObj kernel32.lib legacy_stdio_definitions.lib msvcrt.lib ucrt.lib vcruntime.lib
    if ($LASTEXITCODE -ne 0) { throw "lld-link failed on att_probe.exe ($LASTEXITCODE)" }
    $probeDir = Join-Path $objDir 'probe-files'
    New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
    $rp = Run-Iso $probeExe @($probeDir)
    if ($rp.Code -ne 0 -or $rp.Out -ne 'WIN_MOTW_PROBE_OK') { throw "att_probe.exe failed (rc=$($rp.Code)): $($rp.Out)" }

    # Also verify live SaveAttachment via inbox.exe writes Zone.Identifier ZoneId=3
    $demoProf = Join-Path $objDir 'demo-prof'
    $demoOut = Join-Path $objDir 'demo-saved.csv'
    New-Item -ItemType Directory -Force -Path $demoProf | Out-Null
    $ri = Run-Iso $ctlExe @('--profile', $demoProf, 'demo', 'init')
    if ($ri.Code -ne 0) { throw "demo init failed (rc=$($ri.Code)): $($ri.Out)" }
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
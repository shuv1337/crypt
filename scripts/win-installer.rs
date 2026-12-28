//! A per-user installer for Inbox's portable Windows build. scripts/bundle-win.ps1 compiles it
//! with rustc into setup.exe, the portable zip embedded, and it needs no administrator: the
//! program goes under %LOCALAPPDATA%\Programs\Inbox and every registry key it writes is under
//! HKCU. It never touches the person's mail in %APPDATA%\ly.anoma.inbox or logs in
//! %LOCALAPPDATA%\ly.anoma.inbox.
//!
//!   setup.exe [--install-dir DIR] [--reg-root HKCU-SUBKEY] [--no-start-menu] [--no-start]
//!   setup.exe --uninstall [--install-dir DIR] [--reg-root HKCU-SUBKEY] [--no-start-menu]
//!   setup.exe --help
//!
//! --reg-root Software\Inbox-test puts every key under HKCU\Software\Inbox-test, so a test never
//! touches the real ones.
//!
//! It also runs Inbox's background service (`inbox.exe --serve`, no window) from now on: started
//! now and at every sign-in (the Run key's "Inbox service" value). Running it again upgrades: the
//! service is stopped as the app stops it (`inboxctl service stop` for the default profile,
//! %APPDATA%\ly.anoma.inbox\profile), the files replaced, the service started again. --no-start
//! registers it without starting it (a check that must not open a profile). The app window is
//! closed gracefully before its executable is replaced or removed.

use std::{
    env, fs, io,
    path::{Path, PathBuf},
    process::{Command, ExitCode, Output, Stdio},
};

const APP_ID: &str = env!("INBOX_APP_ID");
const VERSION: &str = env!("INBOX_VERSION");
const PAYLOAD: &[u8] = include_bytes!(env!("INBOX_PAYLOAD_ZIP"));
const NAME: &str = "Inbox";
/// The name a person sees; `NAME` is the install folder's and the registry values'.
const TITLE: &str = "Crypt";
/// The Run key's value that starts the background service at sign-in (the app's own "open at
/// login" is the value `Inbox`).
const SERVICE: &str = "Inbox service";
/// The installed program still holds its executable after the shutdown request.
const STILL_RUNNING: &str = "Crypt's background service didn't stop, so nothing was changed. Restart this computer, then run this again.";
/// Windows' error for a file another process holds open: a running program, for writing.
const SHARING_VIOLATION: i32 = 32;
const ACCESS_DENIED: i32 = 5;
const USAGE: &str = "usage: setup.exe [--install-dir DIR] [--reg-root HKCU-SUBKEY] [--no-start-menu] [--no-start]
       setup.exe --uninstall [--install-dir DIR] [--reg-root HKCU-SUBKEY] [--no-start-menu]
       setup.exe --help";

type Result<T> = std::result::Result<T, String>;

struct Options {
    uninstall: bool,
    install_dir: Option<PathBuf>,
    reg_root: String,
    start_menu: bool,
    start: bool,
}

fn main() -> ExitCode {
    let code = match parse() {
        Ok(Some(options)) => match run(&options) {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => failed(&error),
        },
        Ok(None) => {
            println!("{USAGE}");
            ExitCode::SUCCESS
        }
        Err(error) => failed(&error),
    };
    hold_own_console();
    code
}

/// Double-clicked in Explorer (or run from Settings › Apps), setup gets a console of its own that
/// closes the moment it exits, before its lines can be read: then it waits for Enter. Only a person
/// can press it, so it waits only where one can see the question and answer it: the console is
/// setup's alone and its window is visible, and setup reads from it and writes to it. A run from a
/// terminal shares that terminal's console; a script's hidden start (Start-Process -WindowStyle
/// Hidden) owns one no one sees, and a piped run reads or writes elsewhere.
fn hold_own_console() {
    #[cfg(windows)]
    {
        use std::io::IsTerminal as _;
        #[link(name = "kernel32")]
        unsafe extern "system" {
            fn GetConsoleProcessList(list: *mut u32, count: u32) -> u32;
            fn GetConsoleWindow() -> *mut std::ffi::c_void;
        }
        #[link(name = "user32")]
        unsafe extern "system" {
            fn IsWindowVisible(window: *mut std::ffi::c_void) -> i32;
        }
        let mut list = [0u32; 2];
        // SAFETY: `list` has room for two process ids and the call writes at most that many; it
        // returns how many processes share this console (0 with none).
        let sharing = unsafe { GetConsoleProcessList(list.as_mut_ptr(), list.len() as u32) };
        // SAFETY: GetConsoleWindow takes nothing and returns this console's window or null, and
        // IsWindowVisible answers 0 for null or for a window that is gone.
        let seen = unsafe { IsWindowVisible(GetConsoleWindow()) } != 0;
        if sharing == 1 && seen && io::stdin().is_terminal() && io::stdout().is_terminal() {
            println!("Press Enter to close.");
            let _ = io::stdin().read_line(&mut String::new());
        }
    }
}

fn failed(error: &str) -> ExitCode {
    eprintln!("setup: {error}");
    ExitCode::FAILURE
}

fn parse() -> Result<Option<Options>> {
    let mut options = Options { uninstall: false, install_dir: None, reg_root: "Software".to_owned(), start_menu: true, start: true };
    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--help" | "-h" => return Ok(None),
            "--uninstall" => options.uninstall = true,
            "--no-start-menu" => options.start_menu = false,
            "--no-start" => options.start = false,
            "--install-dir" => {
                let value = args.next().ok_or_else(|| usage("--install-dir needs a folder"))?;
                options.install_dir = Some(PathBuf::from(value));
            }
            "--reg-root" => {
                let value = args.next().ok_or_else(|| usage("--reg-root needs a subkey"))?;
                let value = value.trim_matches('\\');
                if value.is_empty() {
                    return Err(usage("--reg-root needs a subkey"));
                }
                options.reg_root = value.to_owned();
            }
            _ => return Err(usage(&format!("unknown option {arg:?}"))),
        }
    }
    Ok(Some(options))
}

fn usage(error: &str) -> String {
    format!("{error}\n{USAGE}")
}

fn run(options: &Options) -> Result<()> {
    if options.uninstall { uninstall(options) } else { install(options) }
}

fn install(options: &Options) -> Result<()> {
    let dir = install_dir(options)?;
    make_way(&dir)?;
    let zip = env::temp_dir().join(format!("inbox-setup-{}.zip", std::process::id()));
    fs::create_dir_all(&dir).map_err(|e| format!("cannot make {}: {e}", dir.display()))?;
    fs::write(&zip, PAYLOAD).map_err(|e| format!("cannot write {}: {e}", zip.display()))?;
    let unpacked = unpack(&zip, &dir);
    let _ = fs::remove_file(&zip);
    unpacked?;
    let setup = env::current_exe().map_err(|e| format!("cannot find this program: {e}"))?;
    let uninstaller = dir.join("uninstall.exe");
    fs::copy(&setup, &uninstaller)
        .map_err(|e| format!("cannot copy {} to {}: {e}", setup.display(), uninstaller.display()))?;
    write_registry(&dir, &options.reg_root)?;
    if options.start_menu {
        create_shortcut(&dir)?;
    }
    println!("Crypt {VERSION} is installed in {}.", dir.display());
    if !options.start {
        println!("Its background service starts each time you sign in (not now: --no-start).");
    } else if start_service(&dir)? {
        println!("Its background service is running now and starts each time you sign in.");
    } else {
        println!("Its background service was started but hasn't answered yet; it also starts each time you sign in.");
    }
    println!("No administrator was needed.");
    Ok(())
}

fn uninstall(options: &Options) -> Result<()> {
    let setup = env::current_exe().map_err(|e| format!("cannot find this program: {e}"))?;
    let dir = match &options.install_dir {
        Some(dir) => dir.clone(),
        None => setup.parent().ok_or_else(|| format!("{} has no folder", setup.display()))?.to_path_buf(),
    };
    make_way(&dir)?;
    remove_registry(&options.reg_root);
    if options.start_menu {
        remove_file(&start_menu_shortcut()?)?;
    }
    for name in ["inbox.exe", "inboxctl.exe", "vcruntime140.dll", "Inbox.ico", "README.txt"] {
        remove_file(&dir.join(name))?;
    }
    for sub in ["web", "fonts"] {
        let path = dir.join(sub);
        if path.exists() { let _ = fs::remove_dir_all(&path); }
    }
    if setup.parent().is_some_and(|parent| same_dir(parent, &dir)) {
        schedule_removal(&setup, &dir)?;
        println!("Crypt is uninstalled: its background service is stopped and no longer starts at sign-in.");
        println!("The uninstaller will remove itself and {} when it exits.", dir.display());
    } else {
        remove_file(&dir.join("uninstall.exe"))?;
        let _ = fs::remove_dir(&dir);
        println!("Crypt is uninstalled: its background service is stopped and no longer starts at sign-in.");
    }
    println!("Your mail and logs in {} were left untouched.", data_dir("LOCALAPPDATA"));
    if roaming_app_data().ok().is_some_and(|base| base.join(APP_ID).exists()) {
        println!("Your earlier mail in {} was left untouched.", data_dir("APPDATA"));
    }
    Ok(())
}

fn install_dir(options: &Options) -> Result<PathBuf> {
    match &options.install_dir {
        Some(dir) => Ok(dir.clone()),
        None => Ok(local_app_data()?.join("Programs").join(NAME)),
    }
}

fn local_app_data() -> Result<PathBuf> {
    env::var_os("LOCALAPPDATA")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| "LOCALAPPDATA is not set".to_owned())
}

fn roaming_app_data() -> Result<PathBuf> {
    env::var_os("APPDATA")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| "APPDATA is not set".to_owned())
}

/// The profile Crypt 0.2+ opens by default: %LOCALAPPDATA%\ly.anoma.inbox\profile.
fn default_profile() -> Result<PathBuf> {
    Ok(local_app_data()?.join(APP_ID).join("profile"))
}

/// Legacy 0.1.x profile location: %APPDATA%\ly.anoma.inbox\profile.
fn legacy_profile() -> Result<PathBuf> {
    Ok(roaming_app_data()?.join(APP_ID).join("profile"))
}

/// Close the installed GUI through Restart Manager (runs its draft-saving quit
/// hook even when hidden to the tray), then stop the service through its own CLI.
fn make_way(dir: &Path) -> Result<()> {
    let exe = dir.join("inbox.exe");
    if !exe.exists() {
        return Ok(());
    }
    if in_use(&exe) {
        if stop_app(&exe)? { stop_service(dir); }
    }
    // Its port closes a moment before its process (and the program file) is let go.
    for _ in 0..100 {
        if !in_use(&exe) {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    if in_use(&exe) {
        return Err(STILL_RUNNING.to_owned());
    }
    if in_use(&dir.join("inboxctl.exe")) {
        return Err("Close what is using inboxctl.exe (an agent's Crypt tools), then run this again.".to_owned());
    }
    Ok(())
}

fn powershell(script: &str) -> Result<String> {
    let script = format!("$ErrorActionPreference='Stop'; [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); {script}");
    let output = quiet(system_tool(r"WindowsPowerShell\v1.0\powershell.exe")?).args(["-NoProfile", "-NonInteractive", "-Command", &script])
        .stdin(Stdio::null()).output().map_err(|e| format!("cannot start PowerShell: {e}"))?;
    if !output.status.success() { return Err(message(&output)); }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

#[cfg(windows)]
fn stop_app(exe: &Path) -> Result<bool> {
    // Only stop the profile service if this installation is actually running it.
    // Restart Manager identifies each process by PID *and creation time*. Register
    // just these GUI instances, never other applications or a different install.
    let script = format!(r#"$exe=[IO.Path]::GetFullPath({})
Get-CimInstance Win32_Process -Filter "Name='inbox.exe'" | Where-Object {{ $_.ExecutablePath -eq $exe }} | ForEach-Object {{
    if ($_.CommandLine -match '(?:^|\s)--serve(?:\s|$)') {{ 'service' }}
    else {{
        $p=Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
        if ($p -and $p.Path -eq $exe) {{ '{{0}} {{1}}' -f $p.Id,$p.StartTime.ToFileTimeUtc() }}
    }}
}}"#, ps_path(exe));
    #[repr(C)]
    struct Process { pid: u32, time_low: u32, time_high: u32 }
    let mut processes = Vec::new();
    let mut service = false;
    for line in powershell(&script)?.lines() {
        if line == "service" { service = true; continue; }
        let (pid, time) = line.split_once(' ').ok_or("missing process identity")?;
        let time: u64 = time.trim().parse().map_err(|_| "invalid process start time")?;
        processes.push(Process { pid: pid.parse().map_err(|_| "invalid process ID")?, time_low: time as u32, time_high: (time >> 32) as u32 });
    }
    if processes.is_empty() { return Ok(service); }
    #[link(name = "rstrtmgr")]
    unsafe extern "system" {
        fn RmStartSession(handle: *mut u32, flags: u32, key: *mut u16) -> u32;
        fn RmRegisterResources(handle: u32, nfiles: u32, files: usize, nprocs: u32, procs: *const Process, nsvc: u32, services: usize) -> u32;
        fn RmShutdown(handle: u32, flags: u32, callback: usize) -> u32;
        fn RmEndSession(handle: u32) -> u32;
    }
    let mut session = 0;
    let mut key = [0u16; 33]; // CCH_RM_SESSION_KEY + terminating NUL
    // SAFETY: buffers have the documented layout and length. No forced shutdown
    // and no automatic restart; setup restarts the background service itself.
    unsafe {
        let result = RmStartSession(&mut session, 0, key.as_mut_ptr());
        if result != 0 { return Err(format!("cannot start Restart Manager: {result}")); }
        let mut result = RmRegisterResources(session, 0, 0, processes.len() as u32, processes.as_ptr(), 0, 0);
        if result == 0 { result = RmShutdown(session, 0, 0); }
        RmEndSession(session);
        if result != 0 { return Err(format!("could not close Crypt: Restart Manager error {result}")); }
    }
    Ok(service)
}

#[cfg(not(windows))]
fn stop_app(_: &Path) -> Result<bool> { Ok(false) }

/// Stops the background service the way the app does: `inboxctl service stop` for the default
/// profile, which waits until it has let the profile go. One that isn't running is already stopped.
fn stop_service(dir: &Path) {
    let ctl = dir.join("inboxctl.exe");
    if !ctl.exists() {
        return;
    }
    let current = default_profile().ok();
    let legacy = legacy_profile().ok().filter(|p| current.as_ref() != Some(p));
    for profile in current.into_iter().chain(legacy) {
        if !profile.exists() {
            continue;
        }
        let _ = quiet(&ctl)
            .arg("--profile")
            .arg(&profile)
            .args(["service", "stop"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

/// Whether a program file is held by a running process (Windows won't open one for writing).
fn in_use(path: &Path) -> bool {
    fs::OpenOptions::new().write(true).open(path).is_err_and(|error| matches!(error.raw_os_error(), Some(SHARING_VIOLATION | ACCESS_DENIED)))
}

/// Starts the background service now, as the Run key does at sign-in: `inbox.exe --serve`, hidden
/// (a GUI program, given no console) in a folder that is no one's install or profile. It goes
/// through Start-Process (ShellExecute, as the app reopens itself), which hands it none of this
/// setup's handles: a child started here would inherit every inheritable one, the pipe a caller
/// reads this setup's output from among them, and that caller would wait until the service ends.
/// True once it answers (`inboxctl service status`), within 20 seconds.
fn start_service(dir: &Path) -> Result<bool> {
    let exe = dir.join("inbox.exe");
    let script = format!(
        "Start-Process -FilePath {} -ArgumentList '--serve' -WorkingDirectory {} -WindowStyle Hidden",
        ps_path(&exe),
        ps_path(&env::temp_dir()),
    );
    let output = quiet(system_tool(r"WindowsPowerShell\v1.0\powershell.exe")?)
        .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", &script])
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("cannot run powershell.exe: {e}"))?;
    if !output.status.success() {
        return Err(format!("cannot start {}: {}", exe.display(), message(&output)));
    }
    let ctl = dir.join("inboxctl.exe");
    let profile = default_profile()?;
    for _ in 0..80 {
        let status = quiet(&ctl).arg("--profile").arg(&profile).args(["service", "status"]).stdin(Stdio::null()).stderr(Stdio::null()).output();
        if status.is_ok_and(|status| status.status.success() && status.stdout.starts_with(b"running")) {
            return Ok(true);
        }
        std::thread::sleep(std::time::Duration::from_millis(250));
    }
    Ok(false)
}

/// Resolves a built-in Windows tool via GetSystemDirectoryW so running setup.exe from an
/// untrusted folder such as Downloads or with a tampered SystemRoot cannot execute a
/// different binary of the same name.
fn system_tool(relative: &str) -> Result<PathBuf> {
    #[cfg(windows)]
    {
        use std::ffi::OsString;
        use std::os::windows::ffi::OsStringExt;
        use std::path::{Component, Prefix};
        #[link(name = "kernel32")]
        unsafe extern "system" {
            fn GetSystemDirectoryW(buffer: *mut u16, size: u32) -> u32;
        }
        let mut buf = vec![0u16; 32768];
        // SAFETY: `buf` is writable for `buf.len()` UTF-16 code units; GetSystemDirectoryW
        // writes at most that many units and returns the length excluding NUL when it fits
        // (0 on failure, or >= size when the buffer is too small).
        let len = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), buf.len() as u32) } as usize;
        if len == 0 || len >= buf.len() || buf[..len].contains(&0) {
            return Err("cannot locate the Windows system directory".to_owned());
        }
        let dir = PathBuf::from(OsString::from_wide(&buf[..len]));
        let mut parts = dir.components();
        let disk = matches!(parts.next(), Some(Component::Prefix(p)) if matches!(p.kind(), Prefix::Disk(_)));
        let rooted = matches!(parts.next(), Some(Component::RootDir));
        let clean = parts.all(|c| matches!(c, Component::Normal(_)));
        if !disk || !rooted || !clean {
            return Err("Windows system directory is not a drive-absolute path".to_owned());
        }
        Ok(dir.join(relative))
    }
    #[cfg(not(windows))]
    {
        let _ = relative;
        Err("Windows system tools are only available on Windows".to_owned())
    }
}

/// A child command that makes no console window of its own: a flash from reg.exe or tar.exe
/// would look like a fault.
fn quiet(program: impl AsRef<std::ffi::OsStr>) -> Command {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let mut command = Command::new(program);
        command.creation_flags(CREATE_NO_WINDOW);
        command
    }
    #[cfg(not(windows))]
    {
        Command::new(program)
    }
}

fn unpack(zip: &Path, dir: &Path) -> Result<()> {
    let output = quiet(system_tool("tar.exe")?)
        .arg("-xf")
        .arg(zip)
        .arg("-C")
        .arg(dir)
        .output()
        .map_err(|e| format!("cannot run tar.exe: {e} (Windows 10 1803 or later has it)"))?;
    if !output.status.success() {
        return Err(format!("tar.exe could not unpack {}: {}", zip.display(), message(&output)));
    }
    Ok(())
}

fn message(output: &Output) -> String {
    let stderr = String::from_utf8_lossy(&output.stderr);
    let stderr = stderr.trim();
    if stderr.is_empty() { format!("{}", output.status) } else { format!("{}: {stderr}", output.status) }
}

fn key(root: &str, path: &str) -> String {
    format!("HKCU\\{root}\\{path}")
}

fn reg_add(key: &str, name: Option<&str>, value: &str) -> Result<()> {
    let mut args = vec!["add", key];
    match name {
        Some(name) => args.extend(["/v", name]),
        None => args.push("/ve"),
    }
    args.extend(["/t", "REG_SZ", "/d", value, "/f"]);
    reg(&args)
}

fn reg_add_dword(key: &str, name: &str, value: u32) -> Result<()> {
    let value = value.to_string();
    reg(&["add", key, "/v", name, "/t", "REG_DWORD", "/d", value.as_str(), "/f"])
}

fn reg(args: &[&str]) -> Result<()> {
    let output = quiet(system_tool("reg.exe")?).args(args).output().map_err(|e| format!("cannot run reg.exe: {e}"))?;
    if !output.status.success() {
        return Err(format!("reg.exe {} {} failed: {}", args[0], args[1], message(&output)));
    }
    Ok(())
}

fn reg_delete_key(key: &str) {
    let Ok(tool) = system_tool("reg.exe") else { return };
    let _ = quiet(tool).args(["delete", key, "/f"]).stdout(Stdio::null()).stderr(Stdio::null()).status();
}

fn reg_delete_value(key: &str, name: &str) {
    let Ok(tool) = system_tool("reg.exe") else { return };
    let _ = quiet(tool)
        .args(["delete", key, "/v", name, "/f"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

fn write_registry(dir: &Path, root: &str) -> Result<()> {
    let dir = dir.to_string_lossy();
    let icon = format!("{dir}\\Inbox.ico");
    let exe = format!("{dir}\\inbox.exe");
    let open = format!("\"{exe}\" \"%1\"");

    let app = key(root, &format!("Classes\\AppUserModelId\\{APP_ID}"));
    reg_add(&app, Some("DisplayName"), TITLE)?;
    reg_add(&app, Some("IconUri"), &icon)?;

    for (path, title) in [("Classes\\inbox", "URL:Crypt"), ("Classes\\Inbox.Mailto", "Crypt Email Link")] {
        let key = key(root, path);
        reg_add(&key, None, title)?;
        reg_add(&key, Some("URL Protocol"), "")?;
        reg_add(&key, Some("DefaultIcon"), &icon)?;
        reg_add(&format!("{key}\\shell\\open\\command"), None, &open)?;
    }

    let capabilities = key(root, "Inbox\\Capabilities");
    reg_add(&capabilities, Some("ApplicationName"), TITLE)?;
    reg_add(&capabilities, Some("ApplicationDescription"), "Crypt desktop email client")?;
    reg_add(&format!("{capabilities}\\URLAssociations"), Some("mailto"), "Inbox.Mailto")?;

    let registered = key(root, "RegisteredApplications");
    reg_add(&registered, Some(NAME), &format!("{root}\\Inbox\\Capabilities"))?;

    let run = key(root, "Microsoft\\Windows\\CurrentVersion\\Run");
    reg_add(&run, Some(SERVICE), &format!("\"{exe}\" --serve"))?;

    let uninstall = key(root, &format!("Microsoft\\Windows\\CurrentVersion\\Uninstall\\{APP_ID}"));
    reg_add(&uninstall, Some("DisplayName"), TITLE)?;
    reg_add(&uninstall, Some("DisplayVersion"), VERSION)?;
    reg_add(&uninstall, Some("Publisher"), "Anomaly")?;
    reg_add(&uninstall, Some("InstallLocation"), &dir)?;
    reg_add(&uninstall, Some("DisplayIcon"), &icon)?;
    let command = format!("\"{dir}\\uninstall.exe\" --uninstall --install-dir \"{dir}\" --reg-root \"{root}\"");
    reg_add(&uninstall, Some("UninstallString"), &command)?;
    reg_add_dword(&uninstall, "NoModify", 1)?;
    reg_add_dword(&uninstall, "NoRepair", 1)?;
    Ok(())
}

fn remove_registry(root: &str) {
    for path in [
        format!("Classes\\AppUserModelId\\{APP_ID}"),
        "Classes\\inbox".to_owned(),
        "Classes\\Inbox.Mailto".to_owned(),
        "Inbox\\Capabilities".to_owned(),
        format!("Microsoft\\Windows\\CurrentVersion\\Uninstall\\{APP_ID}"),
    ] {
        reg_delete_key(&key(root, &path));
    }
    reg_delete_value(&key(root, "RegisteredApplications"), NAME);
    reg_delete_value(&key(root, "Microsoft\\Windows\\CurrentVersion\\Run"), NAME);
    reg_delete_value(&key(root, "Microsoft\\Windows\\CurrentVersion\\Run"), SERVICE);
}

fn start_menu_shortcut() -> Result<PathBuf> {
    Ok(roaming_app_data()?
        .join("Microsoft")
        .join("Windows")
        .join("Start Menu")
        .join("Programs")
        .join("Crypt.lnk"))
}

fn create_shortcut(dir: &Path) -> Result<()> {
    let link = start_menu_shortcut()?;
    if let Some(parent) = link.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("cannot make {}: {e}", parent.display()))?;
    }
    let script = format!(
        "$shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut({}); $shortcut.TargetPath = {}; $shortcut.WorkingDirectory = {}; $shortcut.IconLocation = {}; $shortcut.Save()",
        ps_path(&link),
        ps_path(&dir.join("inbox.exe")),
        ps_path(dir),
        ps_path(&dir.join("Inbox.ico")),
    );
    let output = quiet(system_tool(r"WindowsPowerShell\v1.0\powershell.exe")?)
        .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", &script])
        .output()
        .map_err(|e| format!("cannot run powershell.exe: {e}"))?;
    if !output.status.success() {
        return Err(format!("could not make the Start Menu shortcut: {}", message(&output)));
    }
    Ok(())
}

fn ps_path(path: &Path) -> String {
    format!("'{}'", path.to_string_lossy().replace('\'', "''"))
}

/// A command that waits for this process to exit, then removes it and the folder it leaves
/// empty. A running executable cannot delete itself, and it may wait for Enter first
/// (`hold_own_console`), so the wait is for the process, not a fixed time.
fn schedule_removal(setup: &Path, dir: &Path) -> Result<()> {
    let script = format!(
        "Wait-Process -Id {} -ErrorAction SilentlyContinue; Start-Sleep -Milliseconds 500; Remove-Item -LiteralPath {} -Force -ErrorAction SilentlyContinue; Remove-Item -LiteralPath {} -Force -ErrorAction SilentlyContinue",
        std::process::id(),
        ps_path(setup),
        ps_path(dir),
    );
    quiet(system_tool(r"WindowsPowerShell\v1.0\powershell.exe")?)
        .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", &script])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("cannot schedule this uninstaller's removal: {e}"))?;
    Ok(())
}

fn remove_file(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!("cannot remove {}: {error}", path.display())),
    }
}

fn same_dir(left: &Path, right: &Path) -> bool {
    match (fs::canonicalize(left), fs::canonicalize(right)) {
        (Ok(left), Ok(right)) => left == right,
        _ => false,
    }
}

fn data_dir(variable: &str) -> String {
    match env::var_os(variable).filter(|value| !value.is_empty()) {
        Some(base) => PathBuf::from(base).join(APP_ID).display().to_string(),
        None => format!("%{variable}%\\{APP_ID}"),
    }
}
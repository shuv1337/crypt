//! Only released helpers get an implicit profile. Never follow a test override or a copied database.
use std::path::{Component, PathBuf};
use crate::Result;

/// The Linux service-only install can have prefs left from the desktop install of this profile.
#[cfg(target_os = "linux")]
pub fn desktop_prefs(profile: &std::path::Path) -> Option<PathBuf> {
    if own().ok()?.as_path() != profile {
        return None;
    }
    let base = std::env::var_os("RUNE_PREFS_DIR").filter(|p| !p.is_empty()).map(PathBuf::from)
        .or_else(|| std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).filter(|p| p.is_absolute()))
        .or_else(|| std::env::home_dir().map(|home| home.join(".config")))?;
    Some(base.join("ly.anoma.inbox/prefs.json"))
}

pub fn own() -> Result<PathBuf> {
    if inbox_engine::LAB || cfg!(target_os = "macos") && !inbox_engine::signed_release_helper() {
        return Err("only a released inboxctl can use your profile by default; pass --profile PATH".into());
    }
    if ["INBOX_PROFILE", "RUNE_DIRS_ROOT"].iter().any(|k| std::env::var_os(k).is_some()) {
        return Err("an isolated profile requires --profile PATH".into());
    }
    #[cfg(windows)]
    let data = inbox_platform::roaming_app_data()?;
    #[cfg(unix)]
    let data = {
        use std::os::unix::fs::MetadataExt;
        let home = std::env::home_dir().ok_or("no home directory; pass --profile PATH")?;
        if !home.is_absolute() || std::fs::metadata(&home)?.uid() != rustix::process::geteuid().as_raw() {
            return Err("the home directory does not belong to this user".into());
        }
        #[cfg(target_os = "macos")]
        let data = home.join("Library/Application Support");
        #[cfg(not(target_os = "macos"))]
        let data = std::env::var_os("XDG_DATA_HOME").map(PathBuf::from)
            .filter(|p| p.is_absolute()).unwrap_or_else(|| home.join(".local/share"));
        data
    };
    let path = data.join("ly.anoma.inbox/profile");
    if path.components().any(|c| c == Component::ParentDir) { return Err("unsafe profile path".into()); }
    for parent in path.ancestors() {
        let m = match std::fs::symlink_metadata(parent) {
            Ok(m) => m,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e.into()),
        };
        if !m.is_dir() { return Err("the profile path must contain only directories".into()); }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let own = m.uid() == rustix::process::geteuid().as_raw();
            if !own && (m.uid() != 0 || parent.starts_with(&data)) || m.mode() & 0o002 != 0 {
                return Err("the profile path is not private to this user; pass --profile PATH".into());
            }
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            if m.file_attributes() & 0x400 != 0 { return Err("the profile path contains a reparse point".into()); }
        }
    }
    #[cfg(unix)]
    for file in ["inbox.sqlite", "inbox.sqlite-wal", "inbox.sqlite-shm", "service.json"] {
        use std::os::unix::fs::MetadataExt;
        match std::fs::symlink_metadata(path.join(file)) {
            Ok(m) if !m.is_file() || m.uid() != rustix::process::geteuid().as_raw() =>
                return Err("profile files must belong to this user and must not be links".into()),
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
    }
    if path.join("inbox.sqlite").try_exists()? && inbox_store::plan::is_test_profile(&path)? {
        return Err("a test profile requires --profile PATH".into());
    }
    Ok(path)
}

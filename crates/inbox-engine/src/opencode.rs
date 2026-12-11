//! Local OpenCode V2 service discovery, shared by the worker and server-side actions.

use std::path::{Path, PathBuf};
use zeroize::Zeroizing;

/// A Crypt-only chat model for builds whose service default is unsuitable for mail.
/// Sorting still uses the decision model chosen in Settings.
pub fn chat_model() -> Option<serde_json::Value> {
    let (provider, id) = option_env!("CRYPT_CHAT_MODEL")?.split_once('/')?;
    Some(serde_json::json!({"providerID": provider, "id": id}))
}

/// A server address that can carry credentials: HTTPS, or HTTP on loopback or the tailnet.
pub fn allowed(url: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(url.trim()) else {
        return false;
    };
    if !url.username().is_empty() || url.password().is_some() {
        return false;
    }
    let Some(host) = url.host_str() else {
        return false;
    };
    match url.scheme() {
        "https" => true,
        "http" => match host.trim_matches(['[', ']']).parse::<std::net::IpAddr>() {
            Ok(std::net::IpAddr::V4(ip)) => {
                let [a, b, ..] = ip.octets();
                ip.is_loopback() || (a == 100 && (64..128).contains(&b))
            }
            Ok(std::net::IpAddr::V6(ip)) => ip.is_loopback(),
            Err(_) => host == "localhost" || host.ends_with(".ts.net"),
        },
        _ => false,
    }
}

/// Read the current registration each time, preferring Shuvcode to the upstream state directory.
pub fn local() -> Option<(String, Zeroizing<String>)> {
    fn folder(name: &str) -> Option<PathBuf> {
        std::env::var_os(name)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
    }

    #[cfg(not(target_os = "windows"))]
    let roots = folder("XDG_STATE_HOME")
        .or_else(|| folder("HOME").map(|home| home.join(".local/state")))
        .into_iter();
    #[cfg(target_os = "windows")]
    let roots = [
        folder("XDG_STATE_HOME"),
        folder("USERPROFILE")
            .or_else(|| folder("HOME"))
            .map(|home| home.join(".local/state")),
    ]
    .into_iter()
    .flatten();

    for root in roots {
        for app in ["shuvcode", "opencode"] {
            if let Some(service) = registered(&root.join(app)) {
                return Some(service);
            }
        }
    }
    #[cfg(target_os = "windows")]
    if let Some(root) = folder("LOCALAPPDATA") {
        for app in ["shuvcode", "opencode"] {
            let dir = root.join(app);
            if let Some(service) = registered(&dir.join("state")).or_else(|| registered(&dir)) {
                return Some(service);
            }
        }
    }
    None
}

fn registered(dir: &Path) -> Option<(String, Zeroizing<String>)> {
    #[derive(serde::Deserialize)]
    struct Registration {
        url: String,
        #[serde(default)]
        password: String,
    }
    let mut paths: Vec<_> = std::fs::read_dir(dir)
        .ok()?
        .filter_map(|entry| entry.ok().map(|entry| entry.path()))
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| {
                    name == "service.json"
                        || (name.starts_with("service-") && name.ends_with(".json"))
                })
        })
        .collect();
    paths.sort_by(|a, b| {
        let priority = |path: &Path| path.file_name().is_some_and(|name| name != "service.json");
        priority(a).cmp(&priority(b)).then_with(|| a.cmp(b))
    });
    paths.into_iter().find_map(|path| {
        let text = Zeroizing::new(std::fs::read_to_string(path).ok()?);
        let registration: Registration = serde_json::from_str(&text).ok()?;
        let password = Zeroizing::new(registration.password);
        Some((registration_base(&registration.url)?, password))
    })
}

fn registration_base(address: &str) -> Option<String> {
    let mut url = reqwest::Url::parse(address.trim()).ok()?;
    // A service listening on all interfaces is still contacted over loopback by local clients.
    // This is only for discovered registrations, never for typed URLs.
    let host = match url.host_str() {
        Some("0.0.0.0") => Some("127.0.0.1"),
        Some("[::]") => Some("[::1]"),
        _ => None,
    };
    if let Some(host) = host {
        url.set_host(Some(host)).ok()?;
    }
    allowed(url.as_str()).then(|| url.as_str().trim_end_matches('/').to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wildcard_registrations_use_loopback() {
        assert_eq!(
            registration_base("http://0.0.0.0:4919").as_deref(),
            Some("http://127.0.0.1:4919"),
        );
        assert_eq!(
            registration_base("http://[::]:4919").as_deref(),
            Some("http://[::1]:4919"),
        );
        assert!(!allowed("http://0.0.0.0:4919"));
        assert_eq!(registration_base("http://example.com:4919"), None);
    }
}

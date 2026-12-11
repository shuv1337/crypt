//! `inbox --serve`: this program as the background service of a profile, with no interface: no
//! AppKit application, no window, no Dock icon. It is the app's own binary, so its code
//! signature and its access to the keychain are the app's. guard.rs has already decided whether
//! it may open this profile, by the rules the app itself is held to.

use crate::backend::{Profile, options};

/// Runs the service until it is told to stop; the program's exit code.
pub fn run() -> i32 {
    let profile = Profile::choose(crate::app::APP_ID, false);
    if let Err(e) = inbox_engine::private_folder(&profile.path) {
        eprintln!("inbox: the profile's folder can't be made: {e}");
        return 73;
    }
    crate::native::log_panics();
    // The engine's notes in service.log too, where Help › Send Feedback… reads them.
    inbox_engine::mirror_to_stderr();
    // While no copy of the app runs, the service tells of new mail itself (`native::away`).
    crate::native::away::start(profile.path.clone());
    // The service words the day headings: in this system's zone, clock and week, as the app does.
    let _clock = crate::clock::Ticker::start(true);
    let config = inbox_server::service::Config {
        options: options(&profile, false),
        version: crate::mailer::version(),
        desktop_prefs: crate::store::legacy_prefs(&profile.path),
    };
    // A test build's service can be given the port it asks for first (INBOX_TEST_SERVICE_PORT), so
    // several run side by side and none takes the person's own.
    match inbox_api::lab_var!("INBOX_TEST_SERVICE_PORT").ok().and_then(|p| p.parse().ok()).filter(|_| crate::mailer::LAB) {
        Some(port) => inbox_server::service::run_at(config, port),
        None => inbox_server::service::run(config),
    }
}

/// `inbox --serve --profile-check`: what it would open, opening nothing.
pub fn check() -> i32 {
    let profile = Profile::choose(crate::app::APP_ID, false);
    println!("{}: {:?}", profile.path.display(), inbox_engine::check_profile(&profile.path));
    0
}

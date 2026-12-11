//! Running the service: the profile, the engine, the listener, and stopping.

use std::fs::File;
use std::io;
use std::net::{Ipv4Addr, SocketAddr};
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use tokio::net::TcpListener;
use tokio::runtime::{Builder, Handle};
#[cfg(unix)]
use tokio::signal::unix::{Signal, SignalKind};
use tokio::sync::watch;
use tokio::task::JoinSet;
use tokio::time::timeout;

use crate::auth::Auth;
use crate::connections::{self, Places};
use crate::guard::{Guard, Via};
use crate::http::{self, Served};
use crate::hub::Hub;
use crate::image;
use crate::mesh::{self, Mesh};
use crate::pairing::Pairing;
use crate::registration::{self, Registration};
use crate::tunnel;
use crate::web;

/// The profile's service lock: a second service for the same profile must not start.
pub(crate) const LOCK: &str = "service.lock";
/// The exit code when another process has the profile (EX_TEMPFAIL), as inboxctl answers it: the
/// profile is not broken, and the caller may try again once the other program has quit.
pub const BUSY: i32 = 75;
/// The exit code when another service holds the service lock: one that is stopping, or one just
/// started. Whoever started this one looks again.
pub const HELD: i32 = 76;
/// How often the registration is read to see whether this service is still the one it names.
const CHECK: Duration = Duration::from_secs(5);
/// The engine's limit for stopping: its network work ends and its profile lock is released.
const STOP: Duration = Duration::from_secs(10);
/// How long a service whose engine couldn't start waits for a client to hear why.
const LINGER: Duration = Duration::from_secs(20);
/// How long the listener may drain open sockets once stopping has begun. It runs beside the
/// engine's own limit, so stopping takes at most ten seconds.
const DRAIN: Duration = Duration::from_secs(2);
/// How long the tunnel may take to let go before the listeners close.
const TUNNEL: Duration = Duration::from_secs(2);

/// What the service runs with: the engine's options (the profile and its network settings) and
/// the build's version, reported by the registration and the serving line.
pub struct Config {
    pub options: inbox_engine::Options,
    pub version: String,
    /// The matching desktop's legacy Rune preferences, if this service owns that profile.
    pub desktop_prefs: Option<PathBuf>,
}

/// Runs the service for the profile in `config` until something stops it. The exit code: 0 after a
/// stop, 75 when another process has the profile, 1 when the service could not start.
pub fn run(config: Config) -> i32 {
    run_at(config, crate::PORT)
}

/// The same, with the port asked for first.
pub fn run_at(config: Config, port: u16) -> i32 {
    let profile = config.options.profile.clone();
    if let Err(error) = inbox_engine::private_folder(&profile) {
        eprintln!("inbox: the profile folder could not be made: {error}");
        return 1;
    }
    // Held for the whole run: two services for one profile would fight over the mail.
    let _lock = match service_lock(&profile) {
        Ok(Some(lock)) => lock,
        Ok(None) => {
            eprintln!("inbox: another service has this profile");
            return HELD;
        }
        Err(error) => {
            eprintln!("inbox: the service lock could not be taken: {error}");
            return 1;
        }
    };
    // Left by a service that was killed: nobody must be sent to its port.
    if let Err(error) = registration::remove_left(&profile) {
        eprintln!("inbox: the last registration could not be removed: {error}");
        return 1;
    }
    let files = connections::raise_files();
    let runtime = match Builder::new_multi_thread().worker_threads(2).enable_all().build() {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("inbox: the runtime could not start: {error}");
            return 1;
        }
    };
    runtime.block_on(start(config, profile, files, port, runtime.handle().clone()))
}

/// Opens the profile, starts the engine, binds and registers, then serves until something stops
/// it.
async fn start(config: Config, profile: PathBuf, files: u64, first: u16, handle: Handle) -> i32 {
    let Config { options, version, desktop_prefs } = config;
    let auth = match Auth::open(&profile) {
        Ok(auth) => Arc::new(auth),
        Err(error) => {
            eprintln!("inbox: the service's password file could not be opened: {error}");
            return 1;
        }
    };
    // This server's key and the list of the others, before the engine that asks them. (The engine
    // writes down where the profile was opened: a copy is told before that.)
    let others = mesh::Core::open(&profile, &version, options.this_is_the_profile, mesh::reach::Place::find(), handle.clone()).await;
    let mut options = options;
    if others.engine_may_ask() {
        options.peers = Some(Arc::new(mesh::peers::Handle(others.clone())));
    }
    let hub = match Hub::start(options, handle.clone()) {
        Ok(hub) => hub,
        Err(inbox_engine::Fault::Busy) => return BUSY,
        Err(fault) => {
            eprintln!("inbox: the engine could not start: {fault}");
            return 1;
        }
    };
    // The engine's hello carries the build's version, not this crate's own.
    hub.set_version(version.clone());
    let (stop, stopped) = watch::channel(false);
    let Listening { listener, port, tunnel_listener, tunnel_port } = match listen(first).await {
        Ok(listening) => listening,
        Err(error) => {
            eprintln!("inbox: the service could not listen: {error}");
            hub.stop(STOP).await;
            return 1;
        }
    };
    let registration = match registration::register(&profile, &version, &format!("http://127.0.0.1:{port}")) {
        Ok(registration) => registration,
        Err(error) => {
            eprintln!("inbox: the registration could not be written: {error}");
            hub.stop(STOP).await;
            return 1;
        }
    };
    let remote = tunnel::Remote::new(handle, tunnel_port, profile.clone());
    let guard = match Guard::new(auth.clone(), registration.secret.clone(), port, remote.status()) {
        Ok(guard) => Arc::new(guard.with_mesh(others.clone())),
        Err(error) => {
            eprintln!("inbox: the service's guard could not be made: {error}");
            unregister(&profile, &registration);
            hub.stop(STOP).await;
            return 1;
        }
    };
    let served = Arc::new(Served {
        hub,
        auth,
        pairing: Pairing::new(),
        remote,
        guard,
        mesh: others,
        streams: Arc::default(),
        site: web::Site::find(),
        images: image::client().ok(),
        port,
        version,
        stop,
    });
    if served.auth.remote() {
        served.remote.enable();
    }
    eprintln!("inbox: serving on 127.0.0.1:{port}, version {}", served.version);
    let places = Arc::new(Places::new(files, served.guard.clone()));
    serve(&served, (listener, tunnel_listener), places, stopped, &profile, &registration, desktop_prefs.as_deref()).await
}

/// Serves until a reason to stop appears. Then, in order: the tunnel lets go and the registration is
/// removed, so nobody is led to a port that is about to be free for another program to take; the
/// listeners close; and the engine stops while what is open drains.
async fn serve(
    served: &Arc<Served>,
    (listener, tunnel_listener): (TcpListener, TcpListener),
    places: Arc<Places>,
    stopped: watch::Receiver<bool>,
    profile: &Path,
    registration: &Registration,
    desktop_prefs: Option<&Path>,
) -> i32 {
    let mesh = Mesh::start(served, &places);
    crate::agents::start(served, profile, desktop_prefs).await;
    let app = http::router(served.clone());
    let (close, closing) = watch::channel(false);
    let mut serving = JoinSet::new();
    serving.spawn(connections::serve(listener, Via::Loopback, app.clone(), places.clone(), closing.clone()));
    serving.spawn(connections::serve(tunnel_listener, Via::Tunnel, app, places, closing));
    let cause = wait_for_reason(served, stopped, profile, registration).await;
    let code = match cause {
        Cause::Busy => BUSY,
        Cause::Failed(_) => 1,
        Cause::Asked | Cause::Signal(_) | Cause::Engine | Cause::Registration => 0,
    };
    eprintln!("inbox: stopping ({})", cause.words());
    // The other servers are told first, while this one still answers them.
    let (_let_go, ()) = tokio::join!(served.remote.stop(TUNNEL), mesh.leave());
    unregister(profile, registration);
    close.send_replace(true);
    // The engine stops while the connections drain, so a client holding a socket costs no more than
    // the engine's own limit.
    let drained = async { while serving.join_next().await.is_some() {} };
    let (stopped, _drained) = tokio::join!(served.hub.stop(STOP), timeout(DRAIN, drained));
    mesh.stop(TUNNEL, stopped).await;
    code
}

/// Waits for the first reason to stop: a client's request, a signal, the engine stopping by itself,
/// the registration ceasing to name this service, or another process taking the profile.
async fn wait_for_reason(
    served: &Served,
    mut stop: watch::Receiver<bool>,
    profile: &Path,
    registration: &Registration,
) -> Cause {
    // A single wait, kept across the checks below: pinned so every check can await it again.
    #[cfg(unix)]
    let mut terminate = tokio::signal::unix::signal(SignalKind::terminate()).ok();
    #[cfg(unix)]
    let mut interrupt = tokio::signal::unix::signal(SignalKind::interrupt()).ok();
    #[cfg(unix)]
    let stopped_by = signalled(&mut terminate, &mut interrupt);
    #[cfg(windows)]
    let stopped_by = signalled_windows();
    tokio::pin!(stopped_by);
    let mut check = tokio::time::interval(CHECK);
    let mut failed = None;
    loop {
        tokio::select! {
            _stopped = stop.wait_for(|running| *running) => {
                return Cause::Asked;
            }
            name = &mut stopped_by => return Cause::Signal(name),
            _ = served.hub.stopped(), if failed.is_none() => match served.hub.failed() {
                // A profile another process owns: nothing to serve.
                Some(inbox_engine::Fault::Busy) => return Cause::Busy,
                // Served until a client has heard why the mail can't be opened.
                Some(fault) => failed = Some((fault, tokio::time::Instant::now() + LINGER)),
                None => return Cause::Engine,
            },
            fault = heard(served, failed), if failed.is_some() => return Cause::Failed(fault),
            _ = check.tick() => {
                served.auth.save_again();
                if !registration::still_ours(profile, registration) {
                    return Cause::Registration;
                }
            }
        }
    }
}

/// Waits until a client has had a moment to read why the engine couldn't start, or the time for
/// it is up.
async fn heard(served: &Served, failed: Option<(inbox_engine::Fault, tokio::time::Instant)>) -> inbox_engine::Fault {
    let Some((fault, until)) = failed else { return std::future::pending().await };
    while !served.hub.attached() && tokio::time::Instant::now() < until {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    fault
}

/// Waits for SIGTERM or SIGINT, named for the stopping line; never, when neither could be watched.
#[cfg(unix)]
async fn signalled(terminate: &mut Option<Signal>, interrupt: &mut Option<Signal>) -> &'static str {
    match (terminate.as_mut(), interrupt.as_mut()) {
        (Some(terminate), Some(interrupt)) => tokio::select! {
            _ = terminate.recv() => "SIGTERM",
            _ = interrupt.recv() => "SIGINT",
        },
        (Some(terminate), None) => {
            let _received = terminate.recv().await;
            "SIGTERM"
        }
        (None, Some(interrupt)) => {
            let _received = interrupt.recv().await;
            "SIGINT"
        }
        (None, None) => std::future::pending::<&'static str>().await,
    }
}

/// Waits for Ctrl+C, Ctrl+Break, Ctrl+Close or Ctrl+Shutdown, named for the stopping line; never,
/// when none could be watched.
#[cfg(windows)]
async fn signalled_windows() -> &'static str {
    let mut break_signal = tokio::signal::windows::ctrl_break().ok();
    let mut close = tokio::signal::windows::ctrl_close().ok();
    let mut shutdown = tokio::signal::windows::ctrl_shutdown().ok();
    // A Ctrl+C that couldn't be watched never stops the service.
    let ctrl_c = async {
        if tokio::signal::ctrl_c().await.is_err() {
            std::future::pending::<()>().await;
        }
    };
    tokio::select! {
        _ = ctrl_c => "CTRL_C",
        _ = received(break_signal.as_mut().map(|signal| signal.recv())) => "CTRL_BREAK",
        _ = received(close.as_mut().map(|signal| signal.recv())) => "CTRL_CLOSE",
        _ = received(shutdown.as_mut().map(|signal| signal.recv())) => "CTRL_SHUTDOWN",
    }
}

/// Waits for a console event to arrive; never, when it couldn't be watched.
#[cfg(windows)]
async fn received<F: std::future::Future<Output = Option<()>>>(signal: Option<F>) {
    match signal {
        Some(signal) => {
            let _received = signal.await;
        }
        None => std::future::pending().await,
    }
}

/// The service's two loopback listeners: its own, at the usual port, the next twenty, or one the
/// system picks; and the one the tunnel's route leads to, at whatever port.
struct Listening {
    listener: TcpListener,
    port: u16,
    tunnel_listener: TcpListener,
    tunnel_port: u16,
}

async fn listen(first: u16) -> io::Result<Listening> {
    let listener = listen_own(first).await?;
    let tunnel_listener = TcpListener::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0))).await?;
    let (port, tunnel_port) = (listener.local_addr()?.port(), tunnel_listener.local_addr()?.port());
    Ok(Listening { listener, port, tunnel_listener, tunnel_port })
}

async fn listen_own(first: u16) -> io::Result<TcpListener> {
    for offset in 0..=20 {
        let port = first.saturating_add(offset);
        let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
        match TcpListener::bind(address).await {
            Ok(listener) => return Ok(listener),
            Err(error) if error.kind() == io::ErrorKind::AddrInUse => {}
            Err(error) => return Err(error),
        }
    }
    TcpListener::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0))).await
}

/// The profile's service lock, held for this process's run; None when another process has it.
fn service_lock(profile: &Path) -> io::Result<Option<File>> {
    let lock_path = profile.join(LOCK);
    // Windows opens the extended-length form, so a profile near the path limit still opens.
    #[cfg(windows)]
    let lock_path = inbox_platform::long_path(&lock_path);
    let mut options = File::options();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    options.mode(0o600);
    let file = options.open(&lock_path)?;
    // Readable by its owner alone, as the mode makes it on Unix.
    #[cfg(windows)]
    let _ignored = inbox_platform::restrict_owner_file(&lock_path);
    // A service just asked to stop still holds it while its engine lets the profile go, and a
    // program looking for the service for a moment (registration::held).
    let until = std::time::Instant::now() + STOP;
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(Some(file)),
            Err(std::fs::TryLockError::WouldBlock) if std::time::Instant::now() < until => std::thread::sleep(Duration::from_millis(20)),
            Err(std::fs::TryLockError::WouldBlock) => return Ok(None),
            Err(std::fs::TryLockError::Error(error)) => return Err(error),
        }
    }
}

/// Removes this service's registration so no client is sent to a port that is closing.
fn unregister(profile: &Path, registration: &Registration) {
    if let Err(error) = registration::remove_if_ours(profile, registration) {
        eprintln!("inbox: the registration could not be removed: {error}");
    }
}

/// Why the service is stopping, as the stopping line says it.
enum Cause {
    /// A local client asked (POST /api/service/stop).
    Asked,
    /// The system's signal, by name.
    Signal(&'static str),
    /// The engine stopped by itself.
    Engine,
    /// The engine couldn't open the profile.
    Failed(inbox_engine::Fault),
    /// The registration now names another service, or none.
    Registration,
    /// The profile is open in another process: not this service's to serve.
    Busy,
}

impl Cause {
    /// The words after "stopping": why the service is ending.
    fn words(&self) -> String {
        match self {
            Self::Asked => "stop requested".to_owned(),
            Self::Signal(name) => (*name).to_owned(),
            Self::Engine => "the engine stopped".to_owned(),
            Self::Failed(fault) => format!("the engine could not start: {fault}"),
            Self::Registration => "the registration is no longer ours".to_owned(),
            Self::Busy => "the profile is open in another writer".to_owned(),
        }
    }
}

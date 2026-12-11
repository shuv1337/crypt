//! Gate (a) command client. Released clients default to their user's profile; only sync constructs sources.
mod agents;
mod engine;
mod keychain;
mod plan;
mod scale;
mod service;
mod profile;
mod imap;
use inbox_source::{self as src, PartSink, Source};
use inbox_store::{Demo, Row, Store};
use jiff::Timestamp;
use std::{
    error::Error,
    future::Future,
    path::Path,
    process::ExitCode,
    sync::Arc,
    task::{Context, Poll, Wake, Waker},
    thread,
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;
const USAGE: &str = "usage: inboxctl [--profile PATH] [--fixture] COMMAND
  view --preset column|runway|editorial|shelf [--scope inboxes|starred|BOX] [--rows] [--page-size N --pages N] [--stack ID | --open-bundle ID | --tab ID | --all | --more]
  perf [--preset LAYOUT] [--samples N] [--sync ACCOUNT] (warm store latency and process RSS on POSIX)\n  read-timing NAME [--uncached [--pair]] [--during-backfill | --offline] [--diagnose-http] (counts, timings and optional redacted part structure)\n  preview-timing IMAP_ID [--cancel] | read-close-check GOOGLE_ID THREAD\n  directory | open ACCOUNT THREAD [--preset editorial] | reader ACCOUNT THREAD [--hydrate] | action ACCOUNT THREAD read|unread|star|unstar|archive|delete | action --stack ID archive | undo-local ID
  watch --events projection,account [--poll-ms N] [--duration-ms N] [--stall-ms N]
  account add|test|test-add|test-discard imap --name NAME --host HOST --port N --tls implicit|starttls --user USER --read-only [--address EMAIL --identity-name NAME] [--smtp HOST:PORT [--smtp-starttls]] [--fixture --test-ca CA --fixture-secret-file]
  account add|test|cancel-check google --name NAME --oauth-config PATH [--api-base LOOPBACK_URL] --access read-only [--paste]\n  account list | account identity NAME [--address EMAIL --identity-name NAME] | account password NAME | account remove NAME --confirm | stack-preview STACK [--preset LAYOUT] [--scope SCOPE] [--limit N] | labels NAME --safe | capabilities NAME [--expect FIELD=VALUE]
  provider-facts ACCOUNT (how an IMAP or Microsoft account's servers behave; read only, addresses redacted)
  mail rights ACCOUNT | mail policy ACCOUNT [--archive ID] [--trash ID] | mail act ACCOUNT THREAD SCOPE read|unread|star|unstar|archive|trash|spam|not-spam|label-add|label-remove|move [BOX] [--offline]
  people ACCOUNT|--all QUERY [--samples N] | account rename ACCOUNT DISPLAY_NAME
  rich-body ACCOUNT THREAD MESSAGE [--hydrate] [--text] | watch --events outgoing
  mail outgoing-list ACCOUNT | mail draft-show ID --parts | mail draft-undo-discard ID REV
  mail send-check FROM_ACCOUNT TO_ACCOUNT [--reply] | mail smtp ACCOUNT --host HOST --port N --tls implicit|starttls --filing server|append [--sent BOX] [--user LOGIN --password-stdin]
  mail identities ACCOUNT | mail compose ACCOUNT [new|reply ENTRY|reply-all ENTRY|forward ENTRY] [--from ADDRESS] | mail draft-save ID REV [--to ADDRESS] [--cc ADDRESS] [--bcc ADDRESS] [--subject SUBJECT] [--body-stdin]
  mail draft-show ID | mail draft-list ACCOUNT | mail draft-discard ID REV --confirm | mail outgoing OP | mail undo-send OP | mail submit ID REV (fixture only) | mail retry-send OP (fixture only)
  mail star-check GOOGLE_ACCOUNT MESSAGE_ID | mail receipt OP | mail undo OP [--offline] | account authorize NAME --access modify --paste | account read-only NAME
  credentials file (Linux: allow owner-only password files when no Secret Service is available)\n  help [GROUP [--json]] | control NAME [JSON|-] | mcp [--client ID] (MCP over stdio for an agent) | tool NAME [JSON|-] (one of its tools, as the client inboxctl) | agents | agents allow|stop CLIENT send|manage (allow: typed at a terminal) | agents scope CLIENT [JSON|all|-] (which mail it may see; widening is typed at a terminal) | agents forget CLIENT --confirm
  serve (run the Linux headless service)\n  service status|stop | service hosts [add|remove NAME] (the names a proxy serves it at, over https) | pair | remote [on|off] | password [--show] [--new] (the background service; a new password signs every device out)\n  sync NAME --once [--pages N] [--timing] | sync NAME --until-caught-up [--timing] | sync --all [--measure-view] | sync --once
  list NAME --scope BOX [--offline] [--counts-only | --ids-only --limit N] | show THREAD --hydrate [--safe] [--limit N] [--diagnose-http] | probe THREAD --direct --expect unread=true|starred=true
  demo init --seed N --at TIMESTAMP --scale N | stats [--expect accounts=N,conversations=N]
  search TEXT --offline | list --scope BOX [--expect-contains ID] | act archive ID --offline | op show ID [--expect STATE] | undo ID --offline";

// No runtime is needed for the in-process fixture. A real wake (not a busy loop) also handles Pending.
struct WakeThread(thread::Thread);
impl Wake for WakeThread {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}
fn wait<F: Future>(f: F) -> F::Output {
    let mut f = std::pin::pin!(f);
    let waker = Waker::from(Arc::new(WakeThread(thread::current())));
    let mut cx = Context::from_waker(&waker);
    loop {
        match f.as_mut().poll(&mut cx) {
            Poll::Ready(value) => return value,
            Poll::Pending => thread::park(),
        }
    }
}
const BODY_LIMIT: usize = 8 * 1024 * 1024;
struct BodyBytes(Vec<u8>);
impl PartSink for BodyBytes {
    fn write<'a>(&'a mut self, bytes: &'a [u8]) -> src::Call<'a, ()> {
        Box::pin(async move {
            if bytes.len() > BODY_LIMIT - self.0.len() {
                return Err(src::SourceError::Limit);
            }
            self.0.extend_from_slice(bytes);
            Ok(())
        })
    }
}

fn sync(store: &mut Store) -> Result<()> {
    store.init_credentials()?;
    let cfg = store.demo()?;
    let sources = source_synthetic::accounts(cfg.seed, cfg.epoch_ms, cfg.offset_s, cfg.scale);
    let mut records = 0;
    let mut warmed = 0;
    let mut applied = 0;
    for s in &sources {
        let source: &dyn Source = s;
        let directory = wait(source.discover())?;
        store.register(&directory)?;
        let a = &directory.account;
        let stream = &directory.stream;
        loop {
            let page = wait(source.pull(src::PullRequest {
                stream: stream.clone(),
                progress: store.progress(a, stream)?,
                page_size: 32,
                new_only: false,
            }))?;
            records += page.changes.len();
            if store.ingest(a, stream, page)? {
                break;
            }
        }
        while let Some((id, op)) = store.next_op(a)? {
            store.settle(a, id, wait(source.apply(op))?)?;
            applied += 1;
        }
        for (entry, part) in store.warm_parts(a, cfg.epoch_ms - 30 * 86_400_000)? {
            let mut bytes = BodyBytes(Vec::new());
            let receipt = wait(source.hydrate(
                src::PartRequest {
                    entry: entry.clone(),
                    part: part.clone(),
                    max_bytes: BODY_LIMIT,
                },
                &mut bytes,
            ))?;
            if receipt.bytes != bytes.0.len() {
                return Err("incomplete content receipt".into());
            }
            warmed += usize::from(store.cache_body(
                a,
                &entry,
                &part,
                &bytes.0,
                receipt.readable_text.as_deref(),
            )?);
        }
        store.record_sync_time(&directory.account, jiff::Timestamp::now().as_millisecond())?;
    }
    println!(
        "accounts={} changes={records} bodies_cached={warmed} ops_applied={applied}",
        sources.len()
    );
    Ok(())
}
fn print_row(row: &Row) -> Result<()> {
    println!(
        "{}\t{}\t{}\t{}",
        row.id,
        row.account,
        Timestamp::from_millisecond(row.last_ms)?,
        row.title
    );
    Ok(())
}
fn run(args: &[&str]) -> Result<()> {
    if matches!(args, ["help"] | ["help", _] | ["help", _, "--json"]) {
        return agents::run(Path::new("."), args);
    }
    #[cfg(target_os = "linux")]
    match args {
        ["service", "check-host", host] => {
            println!("{}", inbox_server::auth::host_name(host).ok_or("--host needs a DNS hostname, without a scheme or port")?);
            return Ok(());
        }
        ["service", "tailnet-host"] => {
            if let Ok(status) = std::process::Command::new("tailscale").args(["status", "--json"]).output()
                && status.status.success() && let Ok(v) = serde_json::from_slice::<serde_json::Value>(&status.stdout)
                && v["BackendState"] == "Running" && let Some(name) = v["Self"]["DNSName"].as_str()
                && let Some(name) = inbox_server::auth::host_name(name.trim_end_matches('.')) { println!("{name}"); }
            return Ok(());
        }
        _ => {}
    }
    let default;
    let (path, command) = match args {
        ["--profile", "", ..] | ["--profile"] | [] => return Err(USAGE.into()),
        ["--profile", path, rest @ ..] => (Path::new(path), rest),
        rest => {
            default = profile::own()?;
            (default.as_path(), rest)
        }
    };
    #[cfg(target_os = "linux")]
    match command {
        ["serve"] => {
            let mut options = inbox_engine::Options::new(path);
            options.demo = false;
            let version = option_env!("CRYPT_RELEASE_VERSION").unwrap_or(env!("CARGO_PKG_VERSION")).to_owned();
            std::process::exit(inbox_server::service::run(inbox_server::service::Config {
                options, version, desktop_prefs: profile::desktop_prefs(path),
            }));
        }
        ["credentials", "backend"] => {
            println!("{}", if inbox_engine::has_secret_service()? { "keyring" } else { "files" });
            return Ok(());
        }
        _ => {}
    }
    // Round 11: --this-is-the-profile (anywhere) claims a copy of a profile as the profile.
    let owned: Vec<&str> = command.iter().copied().filter(|a| *a != "--this-is-the-profile").collect();
    let this_is = owned.len() != command.len();
    let command = &owned[..];
    engine::THIS_IS_THE_PROFILE.store(this_is, std::sync::atomic::Ordering::Relaxed);
    // Test profiles, stand-in servers and file credentials exist only in a build with the test
    // mode (the `lab` feature, on in development builds; the release is built without it).
    if !inbox_engine::LAB && command.iter().any(|a| matches!(*a, "--fixture" | "--api-base" | "--test-ca" | "--fixture-secret-file")) {
        return Err("this inboxctl has no test mode: --fixture, --api-base, --test-ca and --fixture-secret-file exist only in a development build".into());
    }
    let (fixture, command) = if let ["--fixture", rest @ ..] = command {
        (true, rest)
    } else {
        (false, command)
    };
    // Test: the network path the engine is told (a fixture only): metered or constrained.
    let command = match command {
        ["--path", v @ ("metered" | "constrained" | "unmetered" | "offline"), rest @ ..] if fixture => {
            let _ = engine::TEST_PATH.set(v.to_string());
            rest
        }
        c => c,
    };
    let command = match command {
        ["--download-anyway", rest @ ..] => {
            engine::DOWNLOAD_ANYWAY.store(true, std::sync::atomic::Ordering::Relaxed);
            rest
        }
        c => c,
    };
    // Legacy owner commands that discard data take the same explicit intent as a named control.
    let destructive = matches!(command,
        ["account", "remove", ..] | ["google-client", "remove", ..] | ["label", "delete", ..]
        | ["mail", "draft-discard" | "discard-send" | "draft-cleanup" | "detach", ..]
        | ["account", "old-grant", _, "revoke", ..] | ["remote","off", ..]
        | ["action", _, _, "delete", ..] | ["mail", "act", _, _, _, "trash", ..]
        | ["service","hosts","remove", ..]) || (command.first() == Some(&"password") && command.contains(&"--new"));
    let command = if destructive {
        command.strip_suffix(&["--confirm"]).ok_or("Add --confirm to confirm this destructive command. Nothing was changed.")?
    } else { command };
    // Round 11: every command says what it may do with the credential store, and this process
    // keeps to it (source_imap::secrets: no call, read, or write). A copy of a profile (last
    // started from another folder) runs only what makes no call and contacts no server.
    let policy = credential_policy(command);
    inbox_engine::set_credential_policy(policy);
    if policy != inbox_engine::CredentialPolicy::None && !fixture && !this_is && path.join("inbox.sqlite").exists()
        && let Some(was) = inbox_store::plan::copy_of(path)
    {
        return Err(format!("this is a copy of a profile (last started from {}): this command would use its credentials or a server. Pass --this-is-the-profile if it is the profile itself.", was.display()).into());
    }
    #[cfg(target_os = "linux")]
    if command == ["credentials", "file"] {
        inbox_engine::enable_file_credentials(path)?;
        println!("Private credential files enabled for this profile when no Secret Service is available.");
        return Ok(());
    }
    if service::handles(command) {
        return service::run(path, command);
    }
    if let ["mcp", "--client", client] = command {
        std::process::exit(inbox_server::agents::stdio::run_as(path, Some(client)));
    }
    if agents::handles(command) {
        return agents::run(path, command);
    }
    if engine::handles(command) {
        return engine::run(path, command, fixture);
    }
    // (Facts about a profile read nothing that could change it, and must answer for one that won't
    // open: no fixture check first.)
    if fixture && !matches!(command, ["profile-facts"] | ["start-failure"]) && path.join("inbox.sqlite").exists() && !Store::open(path, false)?.fixture()? {
        return Err("not a fixture profile".into());
    }
    match command {
        // The profile's shape, read-only: version, oldest reader, each table's kind and rows.
        // --derived: the names of the tables the engine may shrink (one a line), for scripts.
        // D: VACUUM now (the engine runs it once a launch after a minute idle).
        // Round 11: keychain items no table of this profile names (the released helper only).
        ["keychain-orphans", rest @ ..] => keychain::orphans(path, rest)?,
        #[cfg(all(target_os = "macos", not(debug_assertions), not(feature = "lab")))]
        ["keychain-transition", mode @ ("--check" | "--allow")] => {
            keychain::transition(path, *mode == "--allow")?;
        }
        // Round 10: Google answers read by the engine's own parsers, one case a line:
        // KIND<TAB>STATUS<TAB>MODIFY(0|1)<TAB>REFRESH(0|1)<TAB>BODY-AS-HEX; prints N<TAB>verdict.
        ["parse-check", file] => {
            for (n, line) in std::fs::read_to_string(file)?.lines().enumerate() {
                let f: Vec<&str> = line.split('\t').collect();
                let [kind, status, modify, refresh, hex] = f.as_slice() else { return Err(format!("line {n}: five fields").into()) };
                let body: Vec<u8> = (0..hex.len() / 2).filter_map(|i| u8::from_str_radix(&hex[2 * i..2 * i + 2], 16).ok()).collect();
                println!("{n}\t{}", inbox_engine::parse_check(kind, status.parse().unwrap_or(0), *modify == "1", *refresh == "1", &body));
            }
        }
        // Round 10: may one-click unsubscribe post to URL (nothing is posted)? --test: as for a
        // test profile (honoured only by debug builds).
        ["one-click-check", url, rest @ ..] => println!("{}", inbox_engine::one_click_check(url, rest.contains(&"--test"))),
        // Round 10: what the next start does to this profile, read only (no keychain).
        ["first-launch-plan"] => plan::print(path)?,
        ["compact"] => {
            let t = std::time::Instant::now();
            Store::open(path, true)?.compact()?;
            println!("compacted ms={}", t.elapsed().as_millis());
        }
        // D: check and repair now, as a start after a crash would (no engine running).
        ["db-repair"] => {
            std::fs::write(path.join(inbox_store::salvage::CHECK_MARKER), b"")?;
            match Store::open(path, true) {
                Ok(s) => println!("opened repaired={:?}", s.last_repair()?),
                Err(e) => println!("error={e} unrepairable={:?}", inbox_store::salvage::failed(path)),
            }
        }
        // D: the database read whole without changing it (no owner lock).
        // D9: the Public Suffix List's own test vectors (tests/test_psl.txt of publicsuffix/list):
        // checkPublicSuffix('host', 'registrable' | null) per line, both compared in ASCII.
        ["psl-check", file] => {
            let (version, commit) = inbox_source::domain::psl_version();
            println!("snapshot version={version} commit={commit}");
            let text = std::fs::read_to_string(file)?;
            let (mut pass, mut fail) = (0, 0);
            for line in text.lines().map(str::trim).filter(|l| l.starts_with("checkPublicSuffix(")) {
                let inner = line.trim_start_matches("checkPublicSuffix(").trim_end_matches(");");
                let arg = |s: &str| -> Option<String> { let s = s.trim(); (s != "null").then(|| s.trim_matches('\'').to_owned()) };
                let Some((a, b)) = inner.split_once(", ") else { continue };
                let (host, want) = (arg(a), arg(b));
                let got = host.as_deref().and_then(inbox_source::domain::registrable);
                let want = want.as_deref().map(|w| inbox_source::domain::ascii_host(w).unwrap_or_else(|| w.to_ascii_lowercase()));
                if got == want {
                    pass += 1;
                } else {
                    fail += 1;
                    println!("FAIL host={host:?} want={want:?} got={got:?}");
                }
            }
            println!("vectors pass={pass} fail={fail}");
        }
        // C: the schema.org pass over HTML already here (as the engine's idle pass, all at once).
        ["markup-pass"] => {
            let mut s = Store::open(path, true)?;
            let t = std::time::Instant::now();
            let (mut read, mut found) = (0, 0);
            loop {
                let (n, f) = s.markup_pass(500)?;
                if n == 0 {
                    break;
                }
                read += n;
                found += f;
            }
            println!("read={read} facts={found} ms={}", t.elapsed().as_millis());
        }
        // C: counts only (structure): facts by type, kind of sender and domain match.
        ["markup-count"] => {
            let (read, with, rows) = Store::open(path, false)?.markup_counts()?;
            println!("messages_read={read} with_markup={with}");
            for (kind, sender, matched, n) in rows {
                println!("kind={kind} sender={sender} target_is_authenticated_domain={matched} n={n}");
            }
        }
        ["markup", account, message] => {
            let s = Store::open(path, false)?;
            println!("authenticated_domain={:?}", s.authenticated_domain(account, message)?);
            for f in s.markup(account, message)? {
                println!("kind={} name={:?} target={:?} domain={:?}", f.kind, f.name, f.target, f.domain);
            }
        }
        // What the app reads before it shows anything: accounts on disk, a failed sign-in.
        ["profile-facts"] => {
            let f = inbox_engine::profile_facts(path);
            println!("accounts={} failed_sign_in={}", f.accounts, f.failed_sign_in.as_ref().map_or("none".into(), |s| format!("{} {} at_ms={} words={:?}", s.kind, s.fault, s.at_ms, s.words)));
        }
        // Why the engine couldn't open this profile (read after StartupFailed).
        ["start-failure"] => println!("start_failure={:?}", inbox_engine::start_failure(path)),
        ["integrity"] => {
            let h = inbox_store::salvage::health(path)?;
            println!("ok={} integrity={:?} unreadable={:?} foreign_key_violations={}", h.ok(), h.integrity, h.unreadable.iter().map(|(t, k)| format!("{t}:{}", k.map_or("unknown", |k| k.name()))).collect::<Vec<_>>(), h.foreign_key_violations);
            let files: Vec<String> = std::fs::read_dir(path)?.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.starts_with("inbox.sqlite.damaged-") || n == inbox_store::salvage::CHECK_MARKER).collect();
            println!("kept={files:?}");
        }
        ["schema", rest @ ..] if rest.is_empty() || rest == ["--derived"] => {
            let Some((v, min, tables)) = inbox_store::schema_report(path)? else { return Err("no profile".into()) };
            if rest == ["--derived"] {
                for (n, k, _) in &tables {
                    if *k == Some(inbox_store::TableKind::Derived) {
                        println!("{n}");
                    }
                }
            } else {
                println!("schema={v} min_reader={} this_build={}", min.map_or("none".into(), |m| m.to_string()), inbox_store::SCHEMA);
                for (n, k, rows) in &tables {
                    println!("table={n} kind={} rows={rows}", k.map_or("unknown", |k| k.name()));
                }
                // Tables older versions made that this build drops: named, so a migration check
                // knows them (derived).
                for n in inbox_store::RETIRED.iter().filter(|n| !tables.iter().any(|(t, _, _)| t == *n)) {
                    println!("table={n} kind=derived rows=gone");
                }
            }
        }
        ["scale-build", "--conversations", c, "--messages", m, "--labels", l, "--seed", seed] => {
            scale::build(path, c.parse()?, m.parse()?, l.parse()?, seed.parse()?)?;
        }
        ["demo", "init", "--seed", seed, "--at", at, "--scale", scale] => {
            let timestamp: Timestamp = at.parse()?;
            let offset = jiff::fmt::temporal::Pieces::parse(*at)?
                .to_numeric_offset()
                .ok_or("explicit UTC offset required")?;
            let cfg = Demo {
                seed: seed.parse()?,
                epoch_ms: timestamp.as_millisecond(),
                offset_s: offset.seconds(),
                scale: scale.parse()?,
            };
            Store::create(path, Some(&cfg), fixture)?;
            println!(
                "initialized seed={} at={} scale={}",
                cfg.seed, at, cfg.scale
            );
        }
        ["sync", "--once"] => sync(&mut Store::open(path, true)?)?,
        ["stats"] | ["stats", "--expect", _] => {
            let (accounts, conversations) = Store::open(path, false)?.stats()?;
            let out = format!("accounts={accounts},conversations={conversations}");
            println!("{out}");
            if let ["stats", "--expect", wanted] = command
                && *wanted != out
            {
                return Err(format!("expected {wanted}, got {out}").into());
            }
        }
        ["search", text, "--offline"] => {
            for row in Store::open(path, false)?.search(text, 100)? {
                print_row(&row)?;
            }
        }
        ["list", "--scope", scope] | ["list", "--scope", scope, "--expect-contains", _] => {
            let store = Store::open(path, false)?;
            let mut after = None;
            loop {
                let page = store.list(scope, after.as_ref(), 100)?;
                if let ["list", "--scope", _, "--expect-contains", wanted] = command {
                    if let Some(row) = page.iter().find(|r| r.id == *wanted) {
                        print_row(row)?;
                        break;
                    }
                    if page.len() < 100 {
                        return Err(format!("scope {scope} does not contain {wanted}").into());
                    }
                    after = page.into_iter().last();
                } else {
                    for row in page {
                        print_row(&row)?;
                    }
                    break;
                }
            }
        }
        ["act", "archive", id, "--offline"] => {
            println!("{}", Store::open(path, true)?.archive(id)?)
        }
        ["op", "show", id] | ["op", "show", id, "--expect", _] => {
            let state = Store::open(path, false)?.op_state(id.parse()?)?;
            println!("op={id} state={state}");
            if let ["op", "show", _, "--expect", wanted] = command
                && *wanted != state
            {
                return Err(format!("expected {wanted}, got {state}").into());
            }
        }
        ["undo", id, "--offline"] => match Store::open(path, true)?.undo(id.parse()?)? {
            None => println!("op={id} state=canceled"),
            Some(inverse) => println!("op={inverse} state=queued inverse_of={id}"),
        },
        c if matches!(
            c.first(),
            Some(&"account" | &"capabilities" | &"probe" | &"show" | &"list" | &"sync")
        ) =>
        {
            imap::run(path, c)?;
        }
        _ => return Err(USAGE.into()),
    }
    Ok(())
}
fn main() -> ExitCode {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args == ["--version"] {
        println!("Crypt {}", inbox_platform::build_version(env!("CARGO_PKG_VERSION")));
        return ExitCode::SUCCESS;
    }
    if matches!(args.as_slice(),[arg] if arg=="--help"||arg=="-h") {
        println!("{USAGE}");
        #[cfg(all(target_os = "macos", not(debug_assertions), not(feature = "lab")))]
        println!("  keychain-transition --check|--allow (verify mail access or ask macOS to remember the Anomaly-signed build)");
        return ExitCode::SUCCESS;
    }
    match run(&args.iter().map(String::as_str).collect::<Vec<_>>()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            // The profile held by another process (almost always Inbox itself): say what to do,
            // not the lock's name (Mac round 14, for the send check run from Terminal).
            let busy = matches!(e.to_string().as_str(), "This profile is open in another writer." | "profile already has a writer");
            if busy {
                // The service has it: quitting the app doesn't let it go.
                if let ["--profile", path, ..] = args.iter().map(String::as_str).collect::<Vec<_>>().as_slice()
                    && let Some(pid) = service::owner(Path::new(path))
                {
                    eprintln!("inboxctl: Crypt's service has this profile open (process {pid}). Stop it with \"inboxctl --profile PATH service stop\" (and quit Crypt, which starts it again), then run this again. Nothing was done.");
                    return ExitCode::from(75);
                }
                eprintln!("inboxctl: Crypt (or another inboxctl) has this profile open. Quit Crypt (⌘Q), then run this again. Nothing was done.");
                return ExitCode::from(75);
            }
            eprintln!("inboxctl: {e}");
            ExitCode::FAILURE
        }
    }
}
/// What a command may do with the credential store (round 11). Write: adding and signing in,
/// passwords, removals, adoption, orphans. None: what reads only this profile (no call at all,
/// and so no server either). Everything else may read secrets (a sync, a send) and never write.
fn credential_policy(c: &[&str]) -> inbox_engine::CredentialPolicy {
    use inbox_engine::CredentialPolicy::{None, Read, Write};
    match c {
        ["account", "add" | "test" | "test-add" | "test-discard" | "authorize" | "move-client" | "password" | "remove" | "adopt" | "adopt-now" | "old-grant" | "cancel-check", ..]
        | ["mail", "smtp", ..]
        | ["google-client", "add" | "remove", ..]
        | ["keychain-orphans", ..] => Write,
        #[cfg(all(target_os = "macos", not(debug_assertions), not(feature = "lab")))]
        ["keychain-transition", "--allow"] => Write,
        #[cfg(all(target_os = "macos", not(debug_assertions), not(feature = "lab")))]
        ["keychain-transition", "--check"] => Read,
        // The service makes its own credential calls; asking it makes none here.
        c if service::handles(c) => None,
        ["mcp", "--client", _] => None,
        c if agents::handles(c) => None,
        // Round 12: reading Gmail's send-as list now needs the account's sign-in.
        ["mail", "identities", _, "--refresh"] => Read,
        ["directory"]
        | ["schema", ..]
        | ["first-launch-plan"]
        | ["profile-facts"]
        | ["start-failure"]
        | ["parse-check", ..]
        | ["one-click-check", ..]
        | ["compact"]
        | ["db-repair"]
        | ["integrity", ..]
        | ["psl-check", ..]
        | ["stats", ..]
        | ["view", ..]
        | ["stack-preview", ..]
        | ["months", ..]
        | ["summaries", ..]
        | ["changes", ..]
        | ["find-in", ..]
        | ["search", ..]
        | ["people", ..]
        | ["markup-count", ..]
        | ["images", ..]
        | ["account", "list" | "rename" | "identity", ..]
        | ["mail", "draft-list" | "draft-rows" | "draft-show" | "outgoing-list" | "receipt" | "rights" | "summary" | "sent-counts" | "identities" | "snoozed" | "unreadable", ..]
        | ["op", "show", ..]
        | ["label", "impact", ..]
        | ["repair-dismiss", ..] => None,
        _ => Read,
    }
}

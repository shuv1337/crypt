//! The person's own agents (OpenCode, Claude Code and the rest) on this Mac: an MCP server at
//! `POST /mcp` on the loopback listener, for this computer's programs alone (the registration
//! secret as a Bearer), and `inboxctl mcp`, which carries MCP over stdio to it. Everything goes
//! through the engine's own commands, as the app's do: a send through the hold and the send
//! check, an action through undo.
//!
//! What a client may do is its tier (`Tier`): reading and organizing are always open; sending, and
//! changing the setup (accounts, other Macs, remote access), stay off for each client until the
//! person allows them in Settings › Agents, or with `inboxctl agents allow` on this Mac. No MCP
//! client can allow itself: the routes that change it aren't tools. No tool answers a secret.
//!
//! Several Macs: each Mac's agents are its own (its clients and what each may do are in its
//! profile); what they change goes to the engine here, which hands it on as the app's changes are,
//! and a send goes from this Mac (A1).
//!
//! The state is one per process, made by `start` (the service's run calls it once): the in-process
//! servers of the two-server tests never start it, and have no /mcp.

mod actions;
mod account_controls;
mod catalog;
mod compose;
mod desktop_preferences;
mod mail_controls;
mod messages;
mod native_controls;
mod preference_controls;
mod setup_controls;
mod theme_controls;
pub mod clients;
mod hooks;
pub mod mcp;
pub mod run;
mod scope;
mod setup;
mod signin;
pub mod stdio;
mod tiers;
mod tools;
mod writes;

use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use axum::Router;
use axum::body::Body;
use axum::extract::{Extension, Path as UrlPath, State};
use axum::http::{HeaderMap, Method, StatusCode};
use axum::response::Response;
use axum::routing::{get, post, put};
use inbox_api::wire::ClientMessage;
use inbox_api::{Answer, Command, Fault};
use serde::Deserialize;

use crate::guard::Principal;
use crate::http::{self, Arrival, Served, empty, json};
use crate::hub::Asking;

/// What a tool does, and so who may run it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Tier {
    /// Lists, search, reading, status: always open.
    Read,
    /// Changes undo takes back, and drafts: always open.
    Organize,
    /// Sending mail: off until allowed.
    Send,
    /// The setup: accounts, other Macs, remote access, what runs by itself. Off until allowed.
    Manage,
}

/// The agents' state in this process.
pub struct Agents {
    pub profile: PathBuf,
    pub clients: clients::Clients,
    pub sessions: mcp::Sessions,
    pub(crate) desktop: native_controls::Desktop,
    pub(crate) preferences: desktop_preferences::Preferences,
    /// What each client with a data scope wrote and did since the service started (`scope`).
    pub(crate) owned: scope::Owned,
    /// The hooks' log and the runs under way (`hooks`).
    pub(crate) hooks: hooks::Shared,
}

static AGENTS: OnceLock<Arc<Agents>> = OnceLock::new();

/// Opens the agents' state for the profile and starts watching for mail the hooks want; once per
/// process (a second call keeps the first).
pub async fn start(served: &Arc<Served>, profile: &Path, desktop_prefs: Option<&Path>) {
    let agents = Arc::new(Agents {
        profile: profile.to_path_buf(),
        clients: clients::Clients::open(profile),
        sessions: mcp::Sessions::default(),
        desktop: native_controls::Desktop::default(),
        preferences: desktop_preferences::Preferences::open(profile),
        owned: scope::Owned::default(),
        hooks: hooks::Shared::open(profile),
    });
    if let Some(file) = desktop_prefs {
        agents.preferences.seed_splits(file).await;
    }
    if AGENTS.set(agents.clone()).is_ok() {
        hooks::start(served.clone(), agents);
    }
}

/// The state, once `start` has run.
pub(crate) fn agents() -> Option<Arc<Agents>> {
    AGENTS.get().cloned()
}

/// /mcp, shared saved splits, and the person's local controls for what each agent may do.
pub fn routes() -> Router<Arc<Served>> {
    Router::new()
        .route("/api/desktop/next", get(native_controls::next))
        .route("/api/desktop/reply", post(native_controls::reply))
        .route("/api/desktop/preferences", get(desktop_preferences::get).put(desktop_preferences::put))
        .route("/api/preferences/splits", get(desktop_preferences::splits_get).put(desktop_preferences::splits_put))
        .route("/mcp", post(mcp::post).get(mcp::other).delete(mcp::delete))
        .route("/api/agents", get(agents_get))
        .route("/api/agents/clients/{id}", put(client_put).delete(client_delete))
        .route("/api/agents/actions", get(actions::list_route))
        .route("/api/agents/actions/{id}/run", post(actions::run_route))
}

/// One command to the engine as this computer's own program, as the app asks.
pub(crate) async fn ask(served: &Served, command: Command) -> Result<Answer, Fault> {
    let asking = Asking { who: Principal::Local, may: Arc::new(|| true) };
    served.hub.command(asking, ClientMessage::new(0, command), 0).await
}

#[derive(serde::Serialize)]
struct AgentsView {
    clients: Vec<clients::Client>,
    /// The hooks and their recent firings (`hooks::view`).
    hooks: serde_json::Value,
}

/// GET /api/agents: the clients that have connected here and what each may do.
async fn agents_get(State(served): State<Arc<Served>>, method: Method, headers: HeaderMap, Extension(at): Extension<Arrival>) -> Response {
    if let Err(response) = http::allow_local(&served, &method, &headers, &at).await {
        return response;
    }
    let Some(agents) = agents() else { return empty(StatusCode::NOT_FOUND) };
    json(StatusCode::OK, &AgentsView { clients: agents.clients.list(), hooks: hooks::view(&agents, None) })
}

#[derive(Deserialize)]
struct Allow {
    #[serde(default)]
    send: Option<bool>,
    #[serde(default)]
    manage: Option<bool>,
    /// The client's whole data scope, in place of the one it has; {} is all mail.
    #[serde(default)]
    scope: Option<inbox_core::scope::Scope>,
}

/// PUT /api/agents/clients/{id} `{"send":bool,"manage":bool,"scope":{…}}` (any may be left out):
/// the row. The person's own route (Settings › Agents, `inboxctl agents`), never a tool: here a
/// scope may be widened as well as narrowed.
async fn client_put(State(served): State<Arc<Served>>, method: Method, headers: HeaderMap, Extension(at): Extension<Arrival>, UrlPath(id): UrlPath<String>, body: Body) -> Response {
    if let Err(response) = http::allow_local(&served, &method, &headers, &at).await {
        return response;
    }
    let Some(agents) = agents() else { return empty(StatusCode::NOT_FOUND) };
    let bytes = match http::read(body, 8 * 1024, std::time::Duration::from_secs(10)).await {
        Ok(bytes) => bytes,
        Err(response) => return response,
    };
    let Ok(allow) = serde_json::from_slice::<Allow>(&bytes) else { return empty(StatusCode::BAD_REQUEST) };
    let mut row = None;
    if let Some(scope) = allow.scope {
        if !agents.clients.list().iter().any(|c| c.id == id) {
            return empty(StatusCode::NOT_FOUND);
        }
        // Checked whole before anything is kept: a mistyped account would hide all mail.
        let scope = match scope.normalized() {
            Ok(scope) => scope,
            Err(why) => return json(StatusCode::BAD_REQUEST, &serde_json::json!({ "error": why })),
        };
        if let Err(why) = scope::known(&served, &agents, &scope).await {
            return json(StatusCode::BAD_REQUEST, &serde_json::json!({ "error": why }));
        }
        row = agents.clients.set_scope(&id, scope);
        if row.is_none() {
            return json(StatusCode::INTERNAL_SERVER_ERROR, &serde_json::json!({ "error": "The agent's access couldn't be saved on this Mac." }));
        }
    }
    if let Some(send) = allow.send {
        row = agents.clients.set(&id, Tier::Send, send);
    }
    if let Some(manage) = allow.manage {
        row = agents.clients.set(&id, Tier::Manage, manage);
    }
    match row.or_else(|| agents.clients.list().into_iter().find(|c| c.id == id)) {
        Some(row) => json(StatusCode::OK, &row),
        None => empty(StatusCode::NOT_FOUND),
    }
}

/// DELETE /api/agents/clients/{id}: forget a client (it's listed again, with nothing allowed, the
/// next time it connects).
async fn client_delete(State(served): State<Arc<Served>>, method: Method, headers: HeaderMap, Extension(at): Extension<Arrival>, UrlPath(id): UrlPath<String>) -> Response {
    if let Err(response) = http::allow_local(&served, &method, &headers, &at).await {
        return response;
    }
    let Some(agents) = agents() else { return empty(StatusCode::NOT_FOUND) };
    if agents.clients.forget(&id) { empty(StatusCode::NO_CONTENT) } else { empty(StatusCode::NOT_FOUND) }
}

/// The same command definitions returned by MCP tools/list, also used for CLI help.
pub fn command_catalog() -> Vec<serde_json::Value> {
    tools::list()
}

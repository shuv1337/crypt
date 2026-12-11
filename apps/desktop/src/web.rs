//! What a browser gives the app in place of a Mac: the page's storage, downloads, file picking,
//! tabs and the service's HTTP. Everything here runs on the page's one thread.

use std::cell::RefCell;

use wasm_bindgen::closure::Closure;
use wasm_bindgen::convert::FromWasmAbi;
use wasm_bindgen::prelude::*;
use wasm_bindgen::{JsCast, JsValue};
use wasm_bindgen_futures::JsFuture;

/// The faces the page ships (apps/web/fonts): the app's own type and mail's.
pub const SANS: &str = "fonts/InterVariable.ttf";
pub const MONO: &str = "fonts/IBMPlexMono-Regular.ttf";

/// The page's entry: the faces mail is set in, then the app.
#[wasm_bindgen(start)]
pub fn start() {
    wasm_bindgen_futures::spawn_local(async {
        let (sans, mono) = (get(SANS).await, get(MONO).await);
        let faces: Vec<&'static [u8]> = [sans, mono].into_iter().flatten().map(|f| &*Box::leak(f.into_boxed_slice())).collect();
        inbox_html::set_fonts(&faces);
        take_drops();
        crate::native::run();
    });
}

/// The service's socket, on the page's own origin.
pub fn socket() -> String {
    let location = window().location();
    let (protocol, host) = (location.protocol().unwrap_or_default(), location.host().unwrap_or_default());
    format!("{}://{host}/api/connect", if protocol == "https:" { "wss" } else { "ws" })
}

fn window() -> web_sys::Window {
    web_sys::window().unwrap_throw()
}

/// The sign-in page, where a session is made.
pub fn sign_in() {
    let _gone = window().location().set_href("/login");
}

/// A random number no message's sender can know.
pub fn random() -> u64 {
    let mut b = [0u8; 8];
    let ok = window().crypto().is_ok_and(|c| c.get_random_values_with_u8_array(&mut b).is_ok());
    if ok { u64::from_le_bytes(b) } else { (js_sys::Math::random() * u64::MAX as f64) as u64 }
}

pub fn encode(part: &str) -> String {
    js_sys::encode_uri_component(part).into()
}

thread_local! {
    /// The session is ending: nothing more is kept here.
    static LEAVING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    static SIGN_OUT_FAILED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Ends this browser's session and forgets what the page kept (recent searches, settings), then
/// the sign-in page. A service that can't be reached leaves it all as it was
/// ([`take_sign_out_failed`]).
pub fn sign_out() {
    if LEAVING.replace(true) {
        return;
    }
    wasm_bindgen_futures::spawn_local(async {
        match answer("POST", "/auth/logout", None).await {
            // Already out (401), or out and not written down yet (500: the service's disk is full).
            Some((200..=299 | 401 | 500, _)) => {
                for kept in [window().local_storage(), window().session_storage()].into_iter().flatten().flatten() {
                    let _cleared = kept.clear();
                }
                sign_in();
            }
            _ => {
                LEAVING.set(false);
                SIGN_OUT_FAILED.set(true);
                wake();
            }
        }
    });
}

pub fn take_sign_out_failed() -> bool {
    SIGN_OUT_FAILED.take()
}

/// Loads the page again, for the service's new version `to`: once for each.
pub fn reload_once(to: &str) -> bool {
    const FOR: &str = "inbox.updated";
    let Ok(Some(kept)) = window().session_storage() else { return false };
    if kept.get_item(FOR).ok().flatten().as_deref() == Some(to) || kept.set_item(FOR, to).is_err() {
        return false;
    }
    window().location().reload().is_ok()
}

thread_local! {
    static LINK_OPEN: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Whether what's written reaches the service.
pub fn set_link_open(open: bool) {
    LINK_OPEN.set(open);
}

pub fn link_open() -> bool {
    LINK_OPEN.get()
}

/// A phone's keyboard covers the page's foot: what's seen of the page is much shorter than it.
pub fn keyboard_up() -> bool {
    let inner = window().inner_height().ok().and_then(|h| h.as_f64()).unwrap_or_default();
    window().visual_viewport().is_some_and(|v| v.scale() < 1.01 && inner - v.height() > 120.0)
}

/// The app's first frame is on screen: the page's own words go.
pub fn shown() {
    if let Some(status) = window().document().and_then(|d| d.get_element_by_id("status")) {
        status.remove();
    }
}

/// A call to the service with this browser's session; what it answered (null for nothing), or why
/// not.
pub async fn call(method: &str, path: &str) -> Result<serde_json::Value, String> {
    call_json(method, path, None).await
}

pub async fn call_json(method: &str, path: &str, body: Option<&serde_json::Value>) -> Result<serde_json::Value, String> {
    let unreached = || "Crypt can't reach your Mac.".to_owned();
    match answer(method, path, body).await.ok_or_else(unreached)? {
        (200..=299, said) => Ok(said),
        (401, _) => {
            sign_in();
            Err(String::new())
        }
        // The service's own sentence, where it has one.
        (n, said) => Err(said["error"].as_str().filter(|s| s.contains(' ')).map_or_else(|| format!("Crypt's service refused that ({n})."), str::to_owned)),
    }
}

/// What the service answered, its status first; None when it couldn't be reached.
async fn answer(method: &str, path: &str, body: Option<&serde_json::Value>) -> Option<(u16, serde_json::Value)> {
    let options = web_sys::RequestInit::new();
    options.set_method(method);
    if let Some(body) = body {
        options.set_body(&JsValue::from_str(&body.to_string()));
    } else if method == "POST" {
        options.set_body(&JsValue::from_str("{}"));
    }
    let request = web_sys::Request::new_with_str_and_init(path, &options).ok()?;
    let headers = request.headers();
    let _set = headers.set("accept", "application/json");
    let _set = headers.set("content-type", "application/json");
    let response: web_sys::Response = JsFuture::from(window().fetch_with_request(&request)).await.ok()?.dyn_into().ok()?;
    let text = match response.text() {
        Ok(text) => JsFuture::from(text).await.ok().and_then(|t| t.as_string()).unwrap_or_default(),
        Err(_) => String::new(),
    };
    Some((response.status(), serde_json::from_str(&text).unwrap_or_default()))
}

/// Kept in the page's storage by this name.
pub fn stored(name: &str) -> Option<String> {
    window().local_storage().ok()??.get_item(name).ok()?
}

pub fn store(name: &str, value: &str) {
    if LEAVING.get() {
        return;
    }
    if let Ok(Some(s)) = window().local_storage() {
        let _full = s.set_item(name, value);
    }
}

/// A GET of the service's, its bytes; None for anything but a success.
pub async fn get(path: &str) -> Option<Vec<u8>> {
    let response = JsFuture::from(window().fetch_with_str(path)).await.ok()?.dyn_into::<web_sys::Response>().ok()?;
    if !response.ok() {
        return None;
    }
    let buffer = JsFuture::from(response.array_buffer().ok()?).await.ok()?;
    Some(js_sys::Uint8Array::new(&buffer).to_vec())
}

/// Has the browser save what an answer pointed at (`/api/files/…`) under a name.
pub fn download(path: &str, name: &str) {
    let Some(document) = window().document() else { return };
    let Ok(a) = document.create_element("a") else { return };
    let a: web_sys::HtmlAnchorElement = a.unchecked_into();
    a.set_href(path);
    a.set_download(name);
    a.click();
}

/// A file the person picked or dropped.
pub struct Picked {
    pub name: String,
    pub mime: String,
    pub bytes: Vec<u8>,
}

thread_local! {
    /// Files picked, dropped or pasted, waiting for the app's next poll, and its wake.
    static FILES: RefCell<Vec<Picked>> = const { RefCell::new(Vec::new()) };
    static WAKE: RefCell<Option<rune::Waker>> = const { RefCell::new(None) };
    /// A tab opened by a press, waiting for a sign-in page's address.
    static TAB: RefCell<Option<web_sys::Window>> = const { RefCell::new(None) };
}

/// The app's wake, for what the page hands it.
pub fn set_waker(wake: rune::Waker) {
    WAKE.with_borrow_mut(|w| *w = Some(wake));
}

fn wake() {
    if let Some(wake) = WAKE.with_borrow(Clone::clone) {
        wake();
    }
}

pub fn take_files() -> Vec<Picked> {
    FILES.take()
}

fn give(files: web_sys::FileList) {
    for file in (0..files.length()).filter_map(|i| files.get(i)) {
        wasm_bindgen_futures::spawn_local(async move {
            let Ok(buffer) = JsFuture::from(file.array_buffer()).await else { return };
            FILES.with_borrow_mut(|f| f.push(Picked { name: file.name(), mime: file.type_(), bytes: js_sys::Uint8Array::new(&buffer).to_vec() }));
            wake();
        });
    }
}

/// The browser's file chooser. Call it from an input handler.
pub fn pick() {
    let Some(document) = window().document() else { return };
    let Ok(input) = document.create_element("input") else { return };
    let input: web_sys::HtmlInputElement = input.unchecked_into();
    input.set_type("file");
    input.set_multiple(true);
    let chosen = input.clone();
    let change = Closure::once_into_js(move || {
        if let Some(files) = chosen.files() {
            give(files);
        }
    });
    input.set_onchange(Some(change.unchecked_ref()));
    input.click();
}

/// Files dropped on the page or pasted into it are the open draft's (or a new one's).
fn take_drops() {
    fn listen<E: FromWasmAbi + 'static>(target: &web_sys::EventTarget, name: &str, f: impl FnMut(E) + 'static) {
        let f = Closure::<dyn FnMut(E)>::new(f);
        let _added = target.add_event_listener_with_callback_and_bool(name, f.as_ref().unchecked_ref(), true);
        // The page's, for as long as it is open.
        f.forget();
    }
    let target: web_sys::EventTarget = window().into();
    let files = |t: Option<web_sys::DataTransfer>| t.and_then(|t| t.files()).filter(|f| f.length() > 0);
    listen(&target, "dragover", |e: web_sys::DragEvent| e.prevent_default());
    listen(&target, "drop", move |e: web_sys::DragEvent| {
        e.prevent_default();
        if let Some(f) = files(e.data_transfer()) {
            give(f);
        }
    });
    listen(&target, "paste", move |e: web_sys::ClipboardEvent| {
        if let Some(f) = files(e.clipboard_data()) {
            e.prevent_default();
            e.stop_propagation();
            give(f);
        }
    });
}

/// Whether this browser is on the service's own computer: its address is a loopback one.
pub fn same_machine() -> bool {
    matches!(window().location().hostname().unwrap_or_default().as_str(), "localhost" | "127.0.0.1" | "[::1]")
}

/// Opens a tab now, inside the press that asked, for an address that comes later.
pub fn hold_tab() {
    drop_tab();
    if let Ok(Some(tab)) = window().open_with_url_and_target("", "_blank") {
        let _set = tab.set_opener(&JsValue::NULL);
        TAB.with_borrow_mut(|t| *t = Some(tab));
    }
}

/// Sends the held tab to its address. False when there is none (the browser blocked it).
pub fn fill_tab(url: &str) -> bool {
    let Some(tab) = TAB.with_borrow_mut(Option::take) else { return false };
    tab.location().set_href(url).is_ok()
}

/// Closes a held tab nothing came for.
pub fn drop_tab() {
    if let Some(tab) = TAB.with_borrow_mut(Option::take) {
        let _closed = tab.close();
    }
}

/// An HTML page of the app's own making, by an address this page alone can use.
fn page_url(html: &str) -> Option<String> {
    let parts = js_sys::Array::of1(&JsValue::from_str(html));
    let options = web_sys::BlobPropertyBag::new();
    options.set_type("text/html;charset=utf-8");
    let blob = web_sys::Blob::new_with_str_sequence_and_options(&parts, &options).ok()?;
    web_sys::Url::create_object_url_with_blob(&blob).ok()
}

/// A message as a page, in a new tab.
pub fn open_page(html: &str) {
    if let Some(url) = page_url(html) {
        let _opened = window().open_with_url_and_target_and_features(&url, "_blank", "noopener");
    }
}

/// A conversation as a page, to the browser's print dialog: in a frame of its own, off the screen.
pub fn print(html: &str) {
    let (Some(url), Some(document)) = (page_url(html), window().document()) else { return };
    let (Ok(frame), Some(body)) = (document.create_element("iframe"), document.body()) else { return };
    let frame: web_sys::HtmlIFrameElement = frame.unchecked_into();
    let _set = frame.set_attribute("style", "position:fixed;right:0;bottom:0;width:0;height:0;border:0;visibility:hidden");
    let (shown, src) = (frame.clone(), url.clone());
    let load = Closure::once_into_js(move || {
        if let Some(w) = shown.content_window() {
            let _printed = w.print();
        }
        web_sys::Url::revoke_object_url(&url).ok();
        // The dialog may still be up: the frame goes when it has had time to be read.
        let gone = shown.clone();
        let later = Closure::once_into_js(move || gone.remove());
        let _timer = window().set_timeout_with_callback_and_timeout_and_arguments_0(later.unchecked_ref(), 60_000);
    });
    // No scripts in it, whatever the mail had: the page's own call prints it.
    let _set = frame.set_attribute("sandbox", "allow-same-origin allow-modals");
    frame.set_onload(Some(load.unchecked_ref()));
    frame.set_src(&src);
    let _added = body.append_child(&frame);
}

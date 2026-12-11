# Crypt's service API

Crypt runs one background service per profile. The desktop app, the web UI and any other client talk to the same engine over loopback HTTP and WebSocket. This is the reference for building another client, such as a phone app. It describes protocol 1; a client that sees another number must refuse the connection.

The service speaks JSON. Requests and answers use the engine's own types (`inbox-api`), serialised as Rust's serde writes them: an enum is an object with one key, and a variant with no fields is just its name. Bytes travel as standard padded base64. Times ending `_ms` are Unix milliseconds; `expires` and `expires_s` are Unix seconds.

## Where it listens

The service's own listener binds `127.0.0.1` only (the person's other Macs have one of theirs: "Several Macs"): first port 49731, then the next twenty, else one the system picks. One profile has one service; a second exits with 76. The profile's `service.json` (0600) names it:

    {"id":"c98f9c5b…","version":"0.1.0 · development","protocol":1,
     "url":"http://127.0.0.1:49732","pid":60724,"secret":"…"}

`secret` is the local client's Bearer secret. It is not a session, it cannot be used elsewhere, and it gives no mail access through the tunnel. `service.log` beside it holds the service's output.

Remote access is an OpenTunnel route kept in the profile. `PUT /api/remote` turns it on; `GET /api/remote` says what it is doing:

| `state` | Meaning |
| --- | --- |
| `off` | Not on. |
| `setting_up` | Creating the device's tunnel and certificate; this can take minutes the first time. |
| `connecting` | Attaching the route. |
| `on` | Reachable at `url`, always `https://<route>.<tunnel-host>`. |
| `failed` | `reason` says why; enabling again tries once more. |

When remote access is on, `GET /api/info` also carries its URL.

### Names the service answers to

Every request must carry exactly one `Host` header, and it must name one of these:

| Arrived on | `Host` | Notes |
| --- | --- | --- |
| Loopback listener | `127.0.0.1:<service port>` | `localhost` and `[::1]` are refused. |
| Tunnel listener | the current tunnel host, with port 443 or none | Nothing else, ever. |
| The other Macs' listener | the address it is at, with its port (`100.101.4.2:49741`) | No name, no IPv6. |
| Loopback listener | a host in the profile's allowed-hosts list | For a proxy in front of the service; up to 32 names. A proxy that rewrites `Host` to 127.0.0.1 is known by one `X-Forwarded-Host` naming the host. |

Anything else is `421 Misdirected Request` with an empty body. An absolute-form request target must name the same authority as `Host`. Allowed hosts are valid DNS names, lowercased, with at least two labels; `localhost` and `*.localhost` are refused. `GET` and `PUT /api/hosts` read and replace the list (local only).

## Signing in

There are two ways in: the service password, and a one-use pairing code made on a signed-in client. Both end in one of three session kinds.

### Password

`POST /auth/login` (also `/login`) takes JSON:

    {"username":"inbox","password":"…","device":"Night Docs CLI"}

The username is always `inbox`. `device` is optional; when empty a browser's User-Agent gives "Safari on iPhone", "Chrome on Mac" and so on, and anything else becomes "Browser". Names are cleaned, cut to 80 characters, and "Unnamed device" when nothing is left.

A JSON request gets `200` and:

    {"token":"026c10fd93a074cd.1798517755.UCQuz3h0…","expires":1798517755,
     "device":{"id":"026c10fd93a074cd","name":"Night Docs CLI","created_ms":1795925755401,
               "seen_ms":1795925755401,"expires_s":1798517755,"kind":"token"}}

A browser form post (`Accept: text/html`) gets a `303` to `/` and a session cookie instead. A wrong password is `401`, `{"error":"unauthorized"}` for JSON, or the sign-in page again for a browser. `Basic` with the same username and password is accepted as an alternative on any route; it makes a `Password` principal, never a local one.

The service refuses a body over 8 KiB, and one that takes over 10 s. After three consecutive failures in the process, each further wrong password waits 250 ms, doubling to 5 s; a right one is answered at once. Failures are forgotten after a minute, and no more than 32 wrong attempts wait together.

### Pairing

`POST /api/pair` (authenticated, body ignored) makes a code that signs another device in once, within five minutes. A browser's session on loopback may not (`403`, with a sentence in `error`): use the app's own window. The new session ends no later than that of the device that asked; one the app or the password asked for lasts its full time.

    {"code":"Z97Bvx…","path":"/auth/connect/Z97Bvx…",
     "urls":["http://127.0.0.1:49732/auth/connect/Z97Bvx…"],"expires_in":300}

`urls` is ordered: the tunnel's `https` URL first, then each allowed host's, and only a loopback URL when there is neither. The code is 22 base64url characters (16 random bytes). Up to 100 codes are live; the oldest goes.

On the device, open the URL. `GET /auth/connect/<code>` is an HTML page with one Connect button; opening it spends nothing, so a link preview is harmless. Spend the code with `POST` to the same path, either the page's form (which needs the service's own Origin) or JSON:

    {"device":"Night Docs phone","key":"BASE64URL(65 bytes)","signature":"BASE64URL(DER ECDSA)"}

`key` is optional: an app's P-256 public key, with which it signs in to any of the person's Macs ("A device's key"). With it, `signature` shows the device holds it: P-256, SHA-256, over the UTF-8 bytes of `inbox-device-pair-v1`, the server's id, the code and the `Host` as sent, a line each, joined by `\n` with none at the end (`inbox_mesh::pairing_proof`). A key with no signature, or one that doesn't hold, is `401 {"error":"signature"}` and spends nothing; so is any key on a Mac without the mesh. A browser's form takes none; what isn't a key is `400` and spends nothing. JSON succeeds with `200` and the same `{token,expires,device}` as a password sign-in. A browser gets a `303` and a cookie. A code that is unknown, spent or expired is `410` with an HTML page saying so; so is a live code whose password or asking device changed since it was made. A valid POST spends the code; a malformed body or a foreign form post is refused before it is spent.

The server never draws a QR code. The desktop app renders `urls[0]` (it only draws one when that URL is `https`) with the `qrcode` crate; any client can do the same. A loopback URL is useless to a phone, so either remote access or an allowed host must be set up before a phone can pair.

### Sessions

| `kind` | Sent as | Accepted at | Lifetime |
| --- | --- | --- | --- |
| `token` | `Authorization: Bearer <token>` | anywhere | 30 days, or as long as the device that paired it |
| `loopback_cookie` | a cookie | the loopback listener only | 1 day |
| `remote_cookie` | a cookie | the tunnel or an allowed host | 30 days, or as long as the device that paired it |

A token is only accepted as a Bearer, and a cookie only as a cookie; a token captured one way is no use the other. Cookie names carry the port (`inbox_session_49732`) and are `HttpOnly`, `SameSite=Strict` on loopback, `SameSite=Lax` elsewhere, and `Secure` over TLS. A cookie is bound to the host kind that issued it.

Lifetimes are fixed; using a session updates `seen_ms` but never extends `expires_s`. There is no refresh token.

`GET /api/devices` lists every device, oldest first:

    [{"id":"d22997ff8f241b8c","name":"Night Docs phone","created_ms":1795925747652,
      "seen_ms":1795925747671,"expires_s":1798517747,"kind":"token","current":false}, …]

`current` marks the device that asked; `by` is the id of the device that paired it, left out for one the app paired or that gave the password. A profile keeps 100 devices; one more sign-in drops the least recently seen and what it paired, but never a device the new one is paired through.

### Ending a session

- `DELETE /api/devices/<id>` forgets one device now, and its key on every Mac, for good; `204`, or `404` when it was not listed (here, or by its key). A device may end its own session. Ending another's takes this computer's own program, the password (`Basic`), or a session made with the password: one that came from a pairing link or a device's key is answered `403`.
- `POST /auth/logout` revokes the calling device and clears its cookie: `204`, or a `303` to `/login` for a browser.
- `POST /api/password` (local only; body empty or `{}`) makes a new password, answers `{"password":"…"}` once, and ends every device and every pairing code; the keys of the devices this Mac connected go from every Mac.
- Signing a device out signs out every device it paired, and those they paired: `by` in the list says which that is.
- A revoked device's token stops working at once, and so does what it had begun: the rest of a body is refused with `401`, and a command still waiting for its turn never begins. An open WebSocket is dropped within a second, with no close frame, whatever it was waiting for; an open event stream just ends. Reconnecting is then `401`. The same goes for a host taken off the list, and for the tunnel's when remote access is turned off.
- When the profile can't be written (a full disk), a sign-out, a new password, remote access turned off or a host taken away is in force all the same, and answered `500` with `{"error":"Done, but not saved: Crypt's folder can't be written to."}` (`"Not saved: …"` for hosts, where one added is not there). The service writes it as soon as it can; until then a restart would undo it.

### Who a request is from

| Principal | How | May use local-only routes and commands |
| --- | --- | --- |
| `Local` | the `service.json` secret as a Bearer, on the loopback listener, with no `X-Forwarded-For`, `X-Forwarded-Host`, `Forwarded` or `Via` header | yes |
| `Password` | `Basic inbox:<password>` | no |
| `Device(id)` | a session token or cookie; on the other Macs' listener a token alone | no |
| `Peer(id)` | another of the person's Macs, by the key its TLS connection proved, on `/mesh/v1/*` alone | no, and no command at all |

An `Authorization` header is the whole credential: a token that fails never falls through to a cookie. If a request carries a cookie, or no `Authorization` at all, then anything that changes state (every method but `GET` and `HEAD`) and every WebSocket upgrade must also carry exactly one `Origin` naming the scheme and authority it arrived at. An app sending a Bearer with no cookie needs no Origin.

### Account credentials from a client

Use the connected service's authenticated client API for IMAP, SMTP and provider sign-in.
The service stores the credential in its own store. Only direct loopback, an allowed HTTPS
proxy on loopback, the HTTPS tunnel or the existing TLS device connection on the tailnet
(or explicitly enabled LAN) qualifies. A forwarded request with no allowed proxy name,
no TLS assertion or conflicting protocol headers is refused before the body or socket
upgrade. Proxies must overwrite forwarding headers. Peers replicating mail cannot submit
account commands or receive credentials.

For OAuth, keep the WebSocket that started the request. Request paste mode when the browser
is on another computer. The service sends the authorization URL to that connection; it
keeps state and the PKCE verifier. A remote web page takes the full loopback return address
immediately. A desktop client can receive it on its own loopback; if that port is unavailable,
paste the address. Submit `GoogleRedirect { request, url }` on the **same live socket** for
either provider. The service checks the returned address and state, consumes the hand-over
once, exchanges the code and stores the grant. Reconnecting requires starting sign-in again.
A future phone client needs the same socket hand-over plus an OS-supported redirect for the
registration it uses; no refresh token is sent to it. Redirects to a customer's HTTPS domain
for web-application Google registrations aren't supported; register the documented loopback
URI or use a Desktop app client. Gmail's app-password path uses IMAP/SMTP and requires an
app password issued by Google (2-Step Verification and account policy permitting it).
Clients offer Google's sign-in for new accounts only with `CRYPT_GOOGLE_SIGN_IN=1`
(`inbox_api::google_sign_in_offered`); without it new Gmail and Workspace accounts are added
with `Add(Imap)` and an app password. The engine's Google commands are unchanged, and accounts
already signed in with Google keep signing in again with them.

## The socket

`GET /api/connect` upgrades to a WebSocket. `Authorization: Bearer <token>` is the usual credential; a browser sends its cookie instead. A refused credential is answered before the upgrade with `401` or `403` (a browser asking for HTML is sent to `/login`). Text frames only, one JSON message each.

The first frame is always `hello`:

    {"type":"hello","protocol":1,"version":"0.1.0 · development","local":false,"account_count":2,
     "server":"s_4f2a9c1e0b7d6a33","mesh_revision":14}

`local` says whether this connection may use commands that name a path on the service's computer; a phone gets `false`. `account_count` is the number of accounts in the last `Directory` answer, 0 before one. `server` is which Mac this is and `mesh_revision` its list's revision; both are `null` on one that has no id. If the engine cannot start, the next frame is `startup_failed` with the cause; there will be no `ready`, and the service stops after a moment. Otherwise `ready` follows when the engine is ready.

A client sends a request with its own id:

    {"id":1,"command":"Directory"}

The id is chosen by the client and echoed. Use a new id for each request and keep it until the reply. The service answers:

    {"type":"reply","id":1,"result":{"ok":{"Directory":{…}}}}
    {"type":"reply","id":2,"result":{"err":"Invalid"}}

A request may be any `Command`; the ids in its progress frames are translated back to this client's ids. Up to 16 requests may wait on one connection; one more is answered `{"err":"Full"}` rather than closing. So is one that would make the waiting requests of non-local clients weigh more than 64 MiB together, or one device's more than 32 MiB. A connection gets at most eight engine slots while another connection has work waiting, and all non-local connections together get 12 of the 16 slots, so this computer's clients are never starved.

Unreadable or oversized frames:

| Frame | Result |
| --- | --- |
| Binary | close `1003` |
| Text that is not JSON | close `1003` |
| JSON with an `id` but no valid `command` | reply `{"type":"reply","id":n,"result":{"err":"Invalid"}}` |
| Over 32 MiB | closed by the frame limit |

### Frames the service sends by itself

| `type` | Payload | Who gets it |
| --- | --- | --- |
| `notice` | `{"notice":{"Changed":{…}}}` or `{"notice":{"Account":{…}}}` | every connection |
| `refresh_required` | `{"missed":n}` | one whose queued broadcasts were dropped |
| `outgoing` | `{"change":{…}}` | every connection |
| `draft` | `{"change":{…}}` | every connection |
| `authorization` | `{"authorization":{"request":n,"url":"…","mode":"loopback"}}` | the connection that asked to sign an account in |
| `check` | `{"progress":{"request":n,"action_id":…,"state":"…"}}` | the connection whose request it is |
| `transfer` | `{"progress":{"request":n,"received":…,"total":…,"stage":"Fetching"}}` | the same |
| `sign_in` | `{"progress":{"request":n,"stage":"Finishing"}}` | the same |
| `repair` | `{"progress":"Repairing"}` or `{"progress":{"Repaired":{…}}}` | every connection |
| `mesh` | `{"mesh":{…}}`, as `GET /api/mesh` | a connection that asked with the command `"Mesh"`, at most once a second |
| `stopped` | none | every connection; every waiting request is answered `Closed` |

A `Changed` notice carries `revision`, the `accounts` and `threads` affected, and the booleans `directory`, `list`, `reader` and `whole_account`. An `Account` notice carries `account`, `state` and a `delta` of counts.

Broadcasts are dropped when a client's queue of 4,096 frames is full. The drops are counted, and the client then receives `refresh_required` with that count instead; it should reload what it shows. A client library usually also turns a reconnection's second `ready` into `refresh_required` with `missed: 0`, because it cannot know what it missed while disconnected.

### Keeping the socket alive

The service pings every 20 s. Answer with a pong, or send any frame; 60 s without a frame from the client closes the socket with `1001`. Most WebSocket libraries answer pings themselves. A client that doesn't read what it is sent for 10 s (a second more for each 64 KiB of a large message) is let go. The service also rechecks the credential every second, and before each command: a revoked device, a changed password or a host no longer allowed drops the socket without a close frame.

A socket that drops is not the service stopping. A client should reconnect with a short backoff (the bundled client starts at 100 ms, doubles to 5 s, and gives up a connect attempt after 5 s), then read `Directory`, the current `View` and any open `Reader` again. A `401` or `403` on the upgrade is final for that credential; do not retry it in a loop. A `hello` with a different `protocol` is also final.

At most 64 WebSockets and event streams together are open: 8 for one device, 48 for all devices, the rest for this computer's own programs. One more is `503`. The service also limits the HTTP connections themselves. One that is not signed in is closed after 30 s. A device keeps 24; more are answered, and then closed as one that is not signed in is.

## The event stream

`GET /api/events` is the same feed as the socket, without the request side: one `data: <json>` line per frame, a blank line after each, and a keep-alive comment every 15 s. The first frames are `hello` and `ready`; the rest are notices, `outgoing`, `draft`, `repair`, `refresh_required`, and finally `stopped`. The credential is checked again every second; a revoked one ends the stream. It has no `id:`, `retry:` or `Last-Event-ID`, so a client that reconnects must read the current state again itself. It takes one of the same 64 places and answers `503` when they are full.

## One command at a time

`POST /api/command` is for scripts and clients that will not hold a socket. The body is:

    {"command":{"View":{…}}}

The status is `200` for either kind of answer:

    {"answer":{"View":{…}}}
    {"fault":"Invalid"}

A malformed body is `400` with an empty body; a declared body over 32 MiB is `413`; no free place among the eight large bodies is `503`; a body that pauses 15 s or takes over 600 s is `408`. There is no request id, so progress frames cannot be correlated with a one-shot request; commands that report progress only answer at the end.

## Routes

`any` means any signed-in principal; `local` means `Local` only; `open` means no credential (the `Host` rule still applies). Every route also answers `421` for a wrong `Host`; the lists mention it where that is the likely refusal.

| Method | Path | Who | Body | Answer | Statuses |
| --- | --- | --- | --- | --- | --- |
| GET | `/api/health` | open | – | `{"healthy":true}` | 200, 421 |
| GET | `/api/info` | any | – | `{version,protocol,remote,local}` | 200, 401, 421 |
| POST | `/api/pair` | any | – | `{code,path,urls,expires_in}` | 200, 401, 403, 421 |
| GET | `/api/devices` | any | – | an array of device rows | 200, 401, 421 |
| DELETE | `/api/devices/{id}` | any | – | – | 204, 401, 403, 404, 500 |
| GET | `/api/remote` | any | – | `{enabled,state,url,reason}` | 200, 401, 421 |
| PUT | `/api/remote` | local | `{"enabled":bool}` | the same | 200, 400, 401, 403, 500 |
| GET | `/api/password` | local | – | `{username,password}` | 200, 401, 403 |
| POST | `/api/password` | local | empty or `{}` | `{password}` | 200, 400, 401, 403, 500 |
| GET | `/api/hosts` | local | – | `{hosts:[…]}` | 200, 401, 403 |
| PUT | `/api/hosts` | local | `{hosts:[…]}` | `{hosts:[…]}` | 200, 400, 401, 403, 500 |
| POST | `/api/service/stop` | local | – | empty | 200, 401, 403 |
| GET | `/api/connect` | any | – | WebSocket frames | 101, 401, 403, 421, 503 |
| GET | `/api/events` | any | – | SSE frames | 200, 401, 421, 503 |
| POST | `/api/command` | any | `{command}` | `{answer}` or `{fault}` | 200, 400, 401, 403, 408, 413, 421, 503 |
| GET | `/api/image?url=` | any | – | image bytes | 200, 401, 404, 421 |
| POST | `/api/files?name=&mime=` | any | bytes | `{id}` | 200, 400, 401, 403, 408, 413, 503 |
| GET | `/api/files/{id}` | any | – | bytes | 200, 401, 404, 405, 421 |
| GET | `/login`, `/auth/login` | open | – | the page, or `303` to `/` | 200, 303, 421 |
| POST | `/login`, `/auth/login` | open | form or JSON | a token, or the page | 200, 303, 400, 401, 403, 408, 413 |
| POST | `/auth/logout` | any | – | – | 204, 303, 401, 403 |
| GET | `/auth/connect/{code}` | open | – | the page | 200, 421 |
| POST | `/auth/connect/{code}` | a live code | form or `{"device":…,"key":…}` | a token, or `303` | 200, 303, 400, 403, 410 |
| GET | `/api/mesh` | any | – | the Macs, accounts and devices | 200, 401, 409 |
| POST | `/api/mesh/invite` | local | – | `{invite,expires_in}` | 200, 401, 403, 409 |
| POST | `/api/mesh/join/preview` | local | `{invite}` | `{server,plan}` | 200, 400, 401, 403, 409, 410, 502 |
| POST | `/api/mesh/join` | local | `{invite,use_theirs}` | as `GET /api/mesh` | 200, 400, 401, 403, 409, 410, 500, 502 |
| DELETE | `/api/mesh/servers/{id}` | local | none or `{keep}` | – | 204, 400, 401, 403, 404, 500 |
| PUT | `/api/mesh/name` | local | `{name}` | `{name}` | 200, 400, 401, 403, 409, 500 |
| GET | `/api/mesh/reach` | local | – | `{tailnet,lan,listening}` | 200, 401, 403, 409 |
| PUT | `/api/mesh/reach` | local | `{tailnet,lan}` | `{tailnet,lan,listening}` | 200, 400, 401, 403, 409, 500 |
| PUT | `/api/mesh/accounts/{id}/prefer` | local | `{server}` | – | 204, 400, 401, 403, 404, 409, 500 |
| PUT | `/api/mesh/offering` | local | `{open}` | `{open,expires_in}` | 200, 400, 401, 403, 409 |
| PUT | `/api/mesh/offer` | local | `{open}` | `{open,expires_in}` | 200, 400, 401, 403, 409 |
| GET | `/api/mesh/offers` | local | – | `{offers,pairings}` | 200, 401, 403 |
| POST | `/api/mesh/offers/{id}/connect` | local | – | a pairing | 200, 401, 403, 404, 409, 502, 503 |
| GET | `/api/mesh/pairings/{id}` | local | – | a pairing | 200, 401, 403, 404 |
| POST | `/api/mesh/pairings/{id}` | local | `{confirm}` | a pairing | 200, 400, 401, 403, 404, 409 |
| DELETE | `/api/mesh/pairings/{id}` | local | – | – | 204, 401, 403, 404 |
| POST | `/api/devices/key` | a device's token | `{key,signature}` | a token | 200, 400, 401, 403, 409, 429 |
| POST | `/auth/key/challenge` | open | `{device}` | `{nonce,server,expires_in}` | 200, 400, 401, 408, 413 |
| POST | `/auth/key/session` | open | `{device,nonce,signature}` | a token | 200, 400, 401, 408, 409, 413 |

Anything else is the web UI's static files, if this build has them: `GET` and `HEAD` only, signed in, `index.html` for a path whose last part has no dot, `404` when missing, `405` otherwise, `304` for a matching `ETag`. `/api/*` and `/auth/*` never fall through; an unknown one is `404`. Every answer carries a restrictive CSP, `X-Content-Type-Options: nosniff`, a same-origin referrer policy, and `Cache-Control: no-store` unless the answer sets its own.

`GET /api/info` is the one to read first:

    {"version":"0.1.0 · development","protocol":1,
     "remote":{"enabled":false,"url":null},"local":false}

`GET /api/remote` answers:

    {"enabled":false,"state":"off","url":null,"reason":null}

When remote access is on, `state` is `on` and `url` is `https://<route>.<tunnel-host>`. `PUT /api/remote` takes the same `{"enabled":bool}` and answers the new state. Only a local client may expose this computer.

### Files and pictures

`POST /api/files?name=<name>&mime=<type>` stores bytes for one download. Both query parameters are required. The body may be 64 MiB; the answer is `{"id":"<32 hex>"}`, and the offer lasts five minutes. `GET /api/files/{id}` returns the bytes once, with `Content-Disposition: attachment`, `X-Content-Type-Options: nosniff` and a sandbox CSP. Only a short list of types is sent as itself (PNG, JPEG, GIF, WebP, AVIF, PDF, plain text); everything else is `application/octet-stream`. A second GET, an expired id or an unknown one is `404`; a `HEAD` is `405` and spends nothing. At most 256 MiB is held in all.

For a client that is not local, an answer that would carry a path of this computer instead carries a one-time `/api/files/<id>`:

- `Attachment`'s `path` is replaced.

The path is relative to the service; prefix the base URL and send the Bearer header. If the file cannot be offered (over 64 MiB, no room), that command's whole answer becomes `Fault::Invalid`. This is also how a phone downloads an attachment: `Attachment {key,message,part}` answers `{"name":"…","mime":"…","detected":null,"bytes":1234,"path":"/api/files/<id>","saved_to":null}`, and `header.attachments[].id` is the `part`. The other way, `AttachBytes {draft,name,mime,bytes}` adds base64 bytes to a draft; no command takes a `/api/files` id.

`GET /api/image?url=<https URL>` fetches a remote picture for the web UI. It accepts only `https` on port 443, a public name that resolves to public addresses, no userinfo, at most three redirects under the same rules, at most 5 MB, and only bytes that are a picture; SVG is refused because it can carry script. Any failure is an empty `404`. A picture is cached for a day. A native client can use its own image loader instead; it should not load remote images from mail without the same care.

### Sign-in pages

`GET /login` and `GET /auth/login` show the form; a signed-in browser is sent to `/`. `POST` accepts a form (`username`, `password`, `device`) or JSON. A form post must come from a page this service served (`Origin`, and `Sec-Fetch-Site` when present); a JSON post need not. A JSON success is `200` with the token; a form success is `303` with `Set-Cookie`. A failed browser sign-in is `401` with the page again.

`POST /auth/logout` revokes the calling device and clears its cookie. It is a `204` for an app and a `303` to `/login` for a browser.

## Several Macs

A person's Macs can hold the same mail. Each is a server with an id (`s_` and 16 hex) made from its own P-256 key, and each knows the others and the devices by one signed list.

`GET /api/mesh`, the command `"Mesh"` and the `mesh` frame all say:

    {"mesh":"m_9f2c41d07a6b3e55","revision":14,"self":"s_4f2a9c1e0b7d6a33",
     "servers":[
      {"id":"s_4f2a9c1e0b7d6a33","name":"MacBook Air","kind":"portable","key":"BASE64URL(65 bytes)",
       "version":"0.2.0","protocol":1,"state":"here","seen_ms":1795925755410,
       "addresses":[{"via":"loopback","url":"ws://127.0.0.1:49731","trust":"local"},
                    {"via":"tailnet","url":"wss://100.101.4.2:49741","trust":"key"}]},
      {"id":"s_b81c22d49e0f7751","name":"Mac Studio","kind":"desktop","key":"…","version":"0.2.0",
       "protocol":1,"state":"connected","seen_ms":1795925754000,
       "addresses":[{"via":"tailnet","url":"wss://100.90.7.1:49741","trust":"key"}]}],
     "accounts":[{"id":"work","kind":"google","address":"jordan@example.com","lead":"s_b81c22d49e0f7751",
                  "term":7,"servers":[{"server":"s_b81c22d49e0f7751","role":"lead","signed_in":true,
                                       "seq":88213,"behind_ms":0,"copying":null}]}],
     "devices":[{"id":"026c10fd93a074cd","name":"iPhone","key":"…","added_by":"s_b81c22d49e0f7751",
                 "added_ms":1795000000000,"removed_ms":null}]}

`state` is `here`, `connected`, `unreachable` or `removed`. `addresses` are in the order to try; `trust` says what to hold the server there to: `local` is plain `ws` on this computer, `key` is a certificate whose key is the server's `key` (its names and dates mean nothing), `web` is the ordinary certificate check. Loopback is listed only to a client on the server's own computer. A Mac that another removed has `state` `removed` for itself, and `removed_by`, the other's name, when that is known. A single Mac answers the same shape.

`409` says why there is none here: `copied` (the profile is a copy of another folder's), `other_computer` (it was made on another computer), `unreadable` (its key or list can't be read). In the last two the Mac has to join again: `invite`, `join` and `connect` give it a new key.

### Adding a Mac

On the Mac that has the mail, `POST /api/mesh/invite` makes an invitation, good once and for five minutes:

    {"invite":"inbox://join/…","expires_in":300}

On the other, `POST /api/mesh/join/preview {"invite"}` says what joining would do and spends nothing:

    {"server":{…as above…},
     "plan":[{"account":"work","address":"jordan@example.com","action":"copy_here","problem":null,"there":"Work"}]}

`action` is `copy_here`, `copy_there` or `same`; `there` is the account's name on the other Mac. `problem` is `null`, `other_name` (one mailbox, under another name there), `name_taken` (one name, for another mailbox there) or `unsent_work` (`other_name`, and drafts, unsent mail or pending changes here are in the way). Mailboxes are told apart by kind and address, never by name.

`POST /api/mesh/join {"invite","use_theirs":["workspace"]}` joins and answers as `GET /api/mesh`. `use_theirs` names the accounts with `other_name` that are to be as the other Mac has them: each is removed here once the join is made on both Macs. Any other problem refuses it (`409 problem`), and so does unsent work in one of them (`409 unsent_work`). A join that fails anywhere leaves every account as it was. One that gets unsent work at the last moment, or can't be removed, stays here under its own name; the join stands.

| Error | Status | Meaning |
| --- | --- | --- |
| `wrong` | 400, 410, 409 | not an invitation, a code that isn't one, or a pairing that can't be answered here |
| `expired` | 410, 404, 409 | its time is over, or the offer is gone |
| `used` | 410, 409 | it was used |
| `declined` | 409 | the person there said no, or is busy with another |
| `unreachable` | 502 | the other Mac isn't reached |
| `answer` | 502 | it answered something else |
| `already`, `in_another` | 409 | it is one of them already; this Mac has others of its own |
| `problem`, `unsent_work` | 409 | see above |
| `unconfirmed` | 409 | an invitation that came by a connection asked from this Mac, whose code this Mac's own person hasn't confirmed |
| `not_reachable` | 409 | this Mac has no address the others reach (an invitation) |
| `not_saved` | 500 | the profile can't be written: not joined |

### Macs that offer themselves

A Mac whose person pressed Add a Mac… offers itself to the others of one tailnet user that have Settings › Servers open. `PUT /api/mesh/offering {"open":true}` says the page is open here (it looks for the others' offers), and `PUT /api/mesh/offer {"open":true}` that the Add a Mac… sheet is up (this Mac offers itself), each for `expires_in` seconds; say it again before, and `{"open":false}` when it closes. A Mac with no other Macs (and no device's key) listens for the others only while it offers itself or an invitation of its lives, and answers there nothing but joining it; once the offer ends, so do the connections asked of it. `GET /api/mesh/offers` lists the others' offers (a name, and an id of this Mac's own for it) and the connections under way:

    {"offers":[{"id":"…","name":"Mac Studio"}],
     "pairings":[{"id":"…","name":"Mac Studio","incoming":false,"code":"482913","state":"waiting",
                  "expires_in":117,"invite":null}]}

`POST /api/mesh/offers/<id>/connect` asks that Mac. Both show the same six digits, and both people compare them: each answers on its own Mac with `POST /api/mesh/pairings/<id> {"confirm":true}` (or `false`, which ends it on both). `state` goes to `confirmed` (the Mac that was asked said yes), `refused` or `expired`. Once both said yes, the Mac that asked has an `invite`, which only its own key can use: preview and join as above. Its service joins one that came by a connection only after its own person's yes (else `409 unconfirmed`). `DELETE` takes a connection back.

### Names, reach, removal

- `PUT /api/mesh/name {"name"}` is what this Mac is called on the others; at most 64 characters, control characters dropped.
- `PUT /api/mesh/reach {"tailnet":true,"lan":false}` says where it listens for them (the default); `listening` is where it does now.
- `PUT /api/mesh/accounts/<id>/prefer {"server":"s_…"}` is the Mac that is to fetch an account; `null` for none in particular.
- `DELETE /api/mesh/servers/<id>` removes another Mac, with the devices it connected, and every Mac its cascade takes: those no Mac outside it vouches for (it invited them, or they vouch only for each other). None of those can be kept. `{"keep":["s_…"]}` names the Macs outside the cascade the person keeps; without a body every one of them stays. Its connections end at once, whatever it was being sent; it keeps the mail it has, and joins again only as another server. As soon as a removed Mac knows, it signs out every device that came to it by a key or that another Mac added, with what they paired there: only devices paired on that Mac itself, and its own programs, are still let in.

### A device's key

A device registers its P-256 key as it pairs (`key`), or once signed in with a token: `POST /api/devices/key {"key","signature"}`, where `signature` is made with that key (P-256, SHA-256, base64url of DER) over the UTF-8 bytes of `inbox-device-key-v1`, the server's id, the calling session's device id and the `Host` as sent, a line each, joined by `\n` with none at the end (`inbox_mesh::key_claim_proof`). Without one that holds it is `401 {"error":"signature"}` and nothing changes. From then on its id is its key's, the same on every Mac: the first 16 hex of the SHA-256 of the key. `POST /api/devices/key` answers a new token under that id (as `/auth/key/session` does), and the one it had ends; a device that came to this Mac by its key, paired on another, gets `403`. A key is never replaced: `409 key`, as is one that is a Mac's or was signed out. At most 16 are taken an hour (`429`). The same device paired on several Macs is one device, kept while any Mac that paired it is one of the Macs; signed out on any, it is out on all, for good. From then on it signs in to any of the Macs:

    POST /auth/key/challenge {"device":"026c10fd93a074cd"}
    {"nonce":"BASE64URL(32 bytes)","server":"s_b81c22d49e0f7751","expires_in":60}

    POST /auth/key/session {"device":"026c10fd93a074cd","nonce":"…","signature":"BASE64URL(DER ECDSA)"}
    {"token":"…","expires":…,"device":{…}}

The signature (P-256, SHA-256) is over the UTF-8 bytes of `inbox-device-session-v1`, the server's id, the nonce as answered and the `Host` as sent, a line each, joined by `\n` with none at the end. A nonce is good once. The token is that Mac's own `token` session, for a day at most. `401` is an unknown or removed device, a wrong signature or a spent nonce. `409 {"error":"stale_list"}`: that Mac has compared lists with no other for a day, so it can't say the device wasn't removed; its sessions end with that day too. Signing a device out on any Mac, or removing the Mac that connected it, ends its sessions on every Mac as soon as each hears of it.

### The other Macs' listener

It is there only while there is another Mac in the list, a device with a key, a live invitation, or an offer; TLS 1.3 alone, at port 49741 or the next twenty, on the tailnet's address (a tunnel's in 100.64.0.0/10) and, with `lan`, on private addresses. It never binds every address, and takes a connection at a tailnet address only from the tailnet. Its certificate is a key and nothing else: check that it is the server's.

| Path | Who | What |
| --- | --- | --- |
| `POST /auth/key/challenge`, `/auth/key/session` | open | as above |
| `/api/*` | one Bearer token and no cookie | as everywhere; never local, no password |
| `POST /mesh/v1/join/preview`, `/mesh/v1/join` | a live invitation's code; joining also proves a key | 8 KiB |
| `GET /mesh/v1/offer`, `/mesh/v1/pair…` | the same tailnet user's computers, while it is offered | its name; a pairing |
| `POST /mesh/v1/list` | a Mac in the list, by its key | both lists, merged |
| `POST /mesh/v1/claim` | the same | how each stands for its accounts |
| `GET /mesh/v1/changes?account=&after=&seed=&wait=` | the same | a page of the feed; waits up to 25 s |
| `GET /mesh/v1/body?account=&entry=&part=&opened=` | the same | a part's bytes |
| `POST /mesh/v1/jobs` | the same | changes to make: the verbs and fields `SubmitMail` makes |
| `POST /mesh/v1/send` | the same | a frozen message to send |
| anything else | | 404 |

Before it stops, and before the computer sleeps, a Mac that fetches an account says it lets go of it, with the last of its feed; it serves the others until each that copies the account from it has all of that, two seconds at most, and one that can fetch takes over at once. A Mac that isn't in the list is `401`, a removed one that says which it was (`X-Inbox-Server`) `403 removed`, an account this Mac doesn't fetch `409 not_lead` with `lead` and `term`. None of these runs a command or takes a path, and each id must be in the account it is given for. A connection that proves nothing has ten seconds for its handshake and 30 to sign in, and one address keeps sixteen of them.

## Commands

Every command and answer is one of the engine's enums. A unit variant is a string (`"Directory"`, `"Undone"`, `"Hydrated"`); a variant with data is an object with one key (`{"View":{…}}`, `{"Action":3}`). A `Key` is `{"account":"alpha","id":"alpha:g:t:…"}`.

### What a client that is not local cannot do

The service's own computer is the only place that may name a path or touch its settings. A non-local client gets `Fault::Invalid` for a command that is local-only, and `403` for a local-only route.

Local-only commands:

- `AttachFile`, `SaveAttachment`, `ExportMessages` (each names a path here).
- `NetworkChanged`, `AdoptClientNow`, `ProviderFacts`.
- `TestSmtp` when its `password` is `None` (it would use a password kept here).
- `PrepareImap` when its connection names a path (`test_ca` or `fixture_secret_file`).
- `Test` and `Add` when their `AccountInput` names a path (a Google config, a certificate, a credential file).

Local-only routes: `PUT /api/remote`, `GET` and `POST /api/password`, `GET` and `PUT /api/hosts`, `POST /api/service/stop`, and everything under `/api/mesh/` (not `GET /api/mesh` itself).

The `service.json` secret is not a way around this: on the tunnel or an allowed host it is refused as a credential, and any forwarded request (`X-Forwarded-For`, `X-Forwarded-Host`, `Forwarded` or `Via`) is refused it too.

### Faults

A fault is a string for the plain kinds: `Busy`, `Offline`, `AuthRequired`, `Certificate`, `ServerRefused`, `Credentials`, `ReadOnly`, `Stale`, `Invalid`, `Storage`, `Full`, `Closed`. Two carry data:

    {"RateLimited":30}
    {"Provider":{"kind":"InvalidRequest","status":400,"reason":"pendingMailActions",
                 "domain":"client","retry_after":null}}

`kind` is one of `RateLimited`, `Permission`, `NotFound`, `InvalidRequest`, `Refused`, `Unavailable`, `InvalidResponse`, `Limit`. `Stale` means the view, draft or other revision you named is no longer current; read it again. `Full` means too much is already waiting; retry later.

## A first client

The flow a mail client needs is small: read the directory, list a mailbox, open a conversation, act on it, write and send, and look for new mail. The examples below are real answers from a fixture service, shortened with `…`; field names are exact. Each is the body of `POST /api/command`, and each answer is the value under `answer` or a fault.

### 1. Directory

    {"command":"Directory"}

    {"answer":{"Directory":{
      "repairing":false,"network":"Unknown","download_anyway":false,"disk_full":false,
      "damaged":false,"repaired":null,"failed_sign_in":null,"revision":30,
      "accounts":[{"info":{"id":"alpha","name":"alpha","kind":"google","owner":"alpha",
        "address":"alpha@inbox-fixture.invalid","hue":220.0,"filing":"labels"},
        "inventory":{"messages":5,"of_about":5,"eta":null,"paused":null},
        "rights":{"can_send":true,"open":true,"mark":"Remote","remote_writes":true,"server":[…]},"…":"…"}, …],
      "boxes":[{"account":"alpha","id":"alpha:g:l:INBOX","name":"Inbox","role":"inbox",
        "count":{"total":3,"unread":3},"parent":null,"leaf":"Inbox","depth":0,"…":"…"}, …],
      "unified":[{"account":"","id":"@inboxes","name":"Inbox","role":"inbox",
        "count":{"total":4,"unread":4},"parent":null,"leaf":"Inbox","depth":0,"…":"…"}, …],
      "inbox":{"total":4,"unread":4},"provider_inbox":null,"provider_starred":null,"starred":{"total":0,"unread":0}
    }}}

`boxes` is every mailbox of every account, in sidebar order, with `parent`, `leaf` and `depth` for nesting. `unified` is the cross-account scopes: `@inboxes`, `@starred`, `@drafts`, `@sent`, `@live` (everything but spam and trash), `@junk`, `@trash`. `revision` is the store version used by `View` and every action.

### 2. View

    {"command":{"View":{
      "preset":"runway",
      "route":{"scope":{"Mailbox":"alpha:g:l:INBOX"},"stack":null,"all":false,
               "tab":null,"more":false,"open":[]},
      "epoch":0,"after":null,"limit":20,"at_revision":null}}}

`preset` is `column`, `runway`, `editorial` or `shelf`. `route.scope` is `"Inboxes"`, `"Starred"` or `{"Mailbox":"<box id>"}`; a unified id works there too. `epoch` is the client's own navigation counter, and `limit` is clamped to 1–100. `after` is the previous page's `next`; `at_revision` demands an exact revision or answers `Stale`.

    {"answer":{"View":{
      "first_ordinal":0,"first_conversation":0,"revision":30,"epoch":0,
      "clock":{"now_ms":1795925755410,"offset_s":-18000,"zone":"System","hour12":false},
      "title":"alpha inbox","rows_total":3,"count":{"total":3,"unread":3},
      "rows":[{"Thread":{
        "key":{"account":"alpha","id":"alpha:g:t:1a2258345d000013"},
        "facts":{"account":"alpha","id":"alpha:g:t:1a2258345d000013",
          "subject":"Fixture letter 3","date":1795925689808,"category":"People",
          "unread":true,"starred":false,"attachment":false,"invite":false,
          "messages":1,"sender":"beta Alias","preview":"Body of letter 3, sent by the stand-in.",
          "sender_address":"beta@fixture-alias.invalid","unread_count":1,
          "draft":false,"basis":"no sign it was sent in bulk",
          "arrived_at":"alpha@inbox-fixture.invalid","…":"…"},
        "participants":"beta Alias","people":[{"name":"beta Alias","address":"beta@fixture-alias.invalid","me":false,"sender":true}],
        "lead":"beta Alias","mailboxes":["alpha:g:l:INBOX","alpha:g:l:UNREAD"],"fresh":true}}],
      "next":null,
      "sections":[{"id":"important","name":"Important","count":{"total":3,"unread":3}}, …],
      "tabs":[{"id":"important","name":"Important","unread":3}, …],"active_tab":"important"
    }}}

`rows` also holds headings, stacks and "more" rows; only `{"Thread":…}` is a conversation. `count` is the whole mailbox, not the page; `rows_total` is the number of rows in the whole list, and `next` is set when this page ends before it. `first_conversation` is how many conversations are above the first row, for "3 of 401". Pass `next` back as `after` with the same `epoch`; a cursor from another revision is `Stale`.

### 3. ReaderWithBodies

The message text is not always here. The reader says so:

    {"text":{"NotFetched":{"parts_known":false}},"content":"NotLoaded"}

Fetch it for one message first (`message` is a message id from a reader's `header.id`, never the conversation id):

    {"command":{"Hydrate":{"key":{"account":"alpha","id":"alpha:g:t:1a2258345d000013"},
                           "message":"alpha:g:m:1a2258345d000013"}}}
    {"answer":"Hydrated"}

Then open:

    {"command":{"ReaderWithBodies":{
      "key":{"account":"alpha","id":"alpha:g:t:1a2258345d000013"},
      "after":null,"bodies":null}}}

    {"answer":{"ReaderWithBodies":{
      "page":{"earlier":null,"failure":null,"failed":0,"ready":1,"start":null,"focus":null,
        "key":{"account":"alpha","id":"alpha:g:t:1a2258345d000013"},
        "title":"Fixture letter 3","revision":37,"total":1,
        "messages":[{"text_cut":null,"from_raw":"beta Alias","text":"Here","from_me":false,
          "header":{"automated":null,"images_allowed":false,"unsubscribe":null,
            "problem":null,"arrived_at":"alpha@inbox-fixture.invalid","starred":false,
            "size_estimate":385,"unread":true,"parts":[{"id":"gpart:","mime":"text/plain",
            "bytes":43,"attachment":false,"cached":true}],"mailboxes":["alpha:g:l:INBOX","alpha:g:l:UNREAD"],
            "id":"alpha:g:m:1a2258345d000013","date":1795925689808,
            "from":{"name":"beta Alias","address":"beta@fixture-alias.invalid"},
            "to":[{"name":"alpha@inbox-fixture.invalid","address":"alpha@inbox-fixture.invalid"}],
            "cc":[],"preview":"Body of letter 3, sent by the stand-in.","quoted":null,"invite":null,
            "attachments":[],"mime":"text/plain","fetchable":true,
            "text":"Body of letter 3, sent by the stand-in.\r\n\r\n","clipped":false},
          "content":"Loaded","markup":[],"authenticated_domain":null}],
        "next":null},"bodies":[["alpha:g:m:1a2258345d000013",null]]
    }}}

`text` is `"Here"` when the text is here, `{"NotFetched":{"parts_known":bool}}` when not, and `"NoText"` when the message has none. `bodies` has one pair per message asked (or, with `bodies: null`, the unread and newest messages): the message id and its `HtmlBody` (`{"html":"…","inline_images":[…],"legacy_metadata":false}`) or `null` when the message has no HTML part or its text is not here. Call `RichBody` for one message's HTML later. `header.attachments` are the files, each with the `id` to pass to `Attachment`.

### 4. Mark done

"Done" is `Archive`:

    {"command":{"SubmitMail":{"key":{"account":"alpha","id":"alpha:g:t:1a2258345d000013"},
      "scope":"alpha:g:l:INBOX","revision":30,"action":"Archive"}}}

    {"answer":{"Action":3}}

`scope` is the list the conversation was shown in (a mailbox id or a unified id); it says which of the conversation's messages the action takes. `revision` must be the current store version or the answer is `Stale`. `action` is `{"Read":true}`, `"Archive"`, `"Trash"`, `{"Star":true}`, `{"Spam":false}`, `{"Label":{"collection":"…","apply":true}}`, or `{"Move":{"collection":"…"}}`. The answer's `3` is the operation id for the undo.

### 5. Undo

    {"command":{"UndoMail":3}}
    {"answer":"Undone"}

The operation's real outcome arrives as a `notice` and later as mail receipts; `MailReceipt(3)` and `MailSummary(3)` answer with the details.

### 6. Begin a draft

    {"command":{"BeginDraft":{"from":null,"account":"alpha","mode":"New","parent":null}}}

`parent` is a message id for a reply, reply-all or forward; `null` for a new message. `from` is one of the account's addresses, or `null` for its default.

    {"answer":{"Draft":{
      "server":"Local","other_version":null,"quote":"",
      "from":"alpha@inbox-fixture.invalid","id":"9fd59d86-5c8a-4cc6-8d0a-27dd5f834dd5",
      "account":"alpha","revision":1,"mode":"New",
      "fields":{"to":[],"cc":[],"bcc":[],"subject":"","body":""},"thread":null,"parent_id":null,"refs":[],"attachments":[]
    }}}

`server` says where the draft is saved: `"Local"`, `"Pending"`, `"Saving"`, `{"Saved":{"revision":n,"at_ms":…}}`, `{"Waiting":{"reason":"offline","next_try_ms":null}}`, `{"Off":{"why":"readOnly"}}`, `{"Conflict":{"remote_at_ms":…}}`, `"DeletedElsewhere"` or `"SentElsewhere"`.

### 7. Save a draft

    {"command":{"SaveDraft":{
      "from":null,"id":"9fd59d86-5c8a-4cc6-8d0a-27dd5f834dd5","revision":1,
      "fields":{"to":["beta@inbox-fixture.invalid"],"cc":[],"bcc":[],
                "subject":"From the phone",
                "body":"Sent from the Night Docs phone against the stand-in.\n"}}}}

    {"answer":{"Draft":{
      "server":"Pending","other_version":null,"quote":"","from":"alpha@inbox-fixture.invalid",
      "id":"9fd59d86-5c8a-4cc6-8d0a-27dd5f834dd5","account":"alpha","revision":2,
      "mode":"New","fields":{"to":["beta@inbox-fixture.invalid"],"cc":[],"bcc":[],
        "subject":"From the phone","body":"Sent from the Night Docs phone against the stand-in.\n"},
      "thread":null,"parent_id":null,"refs":[],"attachments":[]
    }}}

`fields` replaces all of them. A save with an old `revision` is `Stale`. Files are added separately with `AttachBytes` (base64 in the command), `AttachPart` (a message's own file) and taken off with `RemoveAttachment`.

### 8. Send it

    {"command":{"SendDraft":{"id":"9fd59d86-5c8a-4cc6-8d0a-27dd5f834dd5","revision":2}}}

    {"answer":{"Submission":{
      "waiting":{"reason":"held","next_try_ms":1795925765427},"progress":null,
      "scheduled_ms":null,"released_ms":null,"remote_entry":null,"failure":null,
      "conversation":null,
      "draft":{"server":"Local","other_version":null,"quote":"","from":"alpha@inbox-fixture.invalid",
        "id":"9fd59d86-5c8a-4cc6-8d0a-27dd5f834dd5","account":"alpha","revision":2,"mode":"New",
        "fields":{"to":["beta@inbox-fixture.invalid"],"cc":[],"bcc":[],"subject":"From the phone",
          "body":"Sent from the Night Docs phone against the stand-in.\n"},"…":"…"},
      "sender":"alpha@inbox-fixture.invalid","id":6,"account":"alpha","state":"held",
      "due_ms":1795925765427,
      "mid":"278e2353-d74a-4e87-b47c-fea1506479a7@inbox-fixture.invalid",
      "filing":"none","check_to":null,"reply":false,"confirmed":false
    }}}

The message is held about ten seconds, then sent by itself. `state` goes `held` → `accepted` (or `rejected` or `canceled`); `Outgoing(6)` reads it again, and `outgoing` frames announce changes. `UndoSend(6)` during the hold turns it back into a draft; `SendLater` schedules it; `CancelSend` stops a large upload.

### 9. NewMail

Ask once for a baseline, keep `last`, then ask again with it. Only unread messages in an inbox, arrived after the account's first catch-up, and not the person's own, are reported; `after` is the last `seq` you have seen.

    {"command":{"NewMail":{"after":15,"limit":100}}}

    {"answer":{"Arrivals":{
      "items":[{"seq":18,"key":{"account":"beta","id":"beta:g:t:1a225846d37001c6"},
        "message":"beta:g:m:1a225846d37001c6","from":"alpha Primary","address":"alpha@inbox-fixture.invalid",
        "subject":"From the phone","preview":"Sent from the Night Docs phone against the stand-in.",
        "arrived_ms":1795925765909,"date_ms":1795925765431}],
      "last":18
    }}}

### 10. SearchMail

    {"command":{"SearchMail":{"text":"fixture","scope":"@live","limit":10,"after":null}}}

`scope` is a list scope or `"@everywhere"`. The text may use `from:`, `to:`, `subject:`, `has:attachment`, `is:unread`, `in:NAME`, `before:` and `after:YYYY-MM-DD`, and `older_than:N(d|w|m|y)` and `newer_than:N(d|w|m|y)`.

    {"answer":{"SearchPage":{
      "revision":39,"top":2,
      "hits":[{"row":{"key":{"account":"beta","id":"beta:g:t:1a225846d37001c6"},
        "facts":{"account":"beta","id":"beta:g:t:1a225846d37001c6","subject":"From the phone",
          "date":1795925765431,"category":"People","unread":true,"starred":false,
          "attachment":false,"invite":false,"messages":1,"sender":"alpha Primary",
          "preview":"Sent from the Night Docs phone against the stand-in.",
          "sender_address":"alpha@inbox-fixture.invalid","unread_count":1,"draft":false,
          "basis":"you have written to them","arrived_at":"beta@inbox-fixture.invalid","…":"…"},
        "participants":"alpha Primary","people":[{"name":"alpha Primary","address":"alpha@inbox-fixture.invalid","me":false,"sender":true}],
        "lead":"alpha Primary","mailboxes":["beta:g:l:INBOX","beta:g:l:UNREAD"],"fresh":true},
        "matches":{"subject":[],"sender":[],"participants":[],"preview":[],"addresses":[
          {"name":"alpha Primary","address":"alpha@inbox-fixture.invalid","ranges":[[12,19]]}],"body":null},
        "server":false}, …],
      "total":10,"more":false,"next":null,"indexing":0,"changed":false,"rejected":[]
    }}}

`top` is how many of the first hits are also listed again in date order. `total` is every matching conversation in the scope, counted up to 1,000 (`more` says there were more); `next` is the cursor for the next page. `indexing` is messages not yet in the index, so results can be incomplete. `SearchServer` runs the same search on IMAP and Microsoft servers for mail not downloaded here; Gmail is not asked.

## What a phone cannot do, and what is awkward

These are limits and rough edges in the service as it stands, not instructions to change it.

- **A phone's first connection is through the tunnel or a proxy.** The service binds `127.0.0.1` and refuses `localhost`; the other Macs' listener has no pairing page, so it serves a phone only once its key is known. Either remote access or an allowed host must be set up by a local client first; pairing then returns an `https` URL. If neither is, `urls` is a loopback URL a phone cannot open.
- **Onboarding needs the Mac app (or another local client).** Turning remote access on is local-only, so a phone cannot set itself up; the app, or a client signed in remotely, makes the pairing code (not a page open on loopback). A pairing code lives five minutes in memory and dies with a service restart. A session the app paired lives 30 days; one a device paired ends with that device's, and is signed out with it. So does a device's key paired through another device's session: once that session is signed out, revoked or over, the key is gone from every Mac and no key session for it is given anywhere. Either then needs another code or the password. There is no refresh token: an app with a key signs itself in again.
- **No push.** The service has no APNs, webhook or long-poll. A backgrounded app cannot rely on keeping a WebSocket open, so the only catch-up is `NewMail {after}` (plus re-reading `Directory` and `View`); that only reports unread inbox arrivals, not label or read changes.
- **Files go up only inside a command.** `POST /api/files` stores bytes and returns an id, but no command accepts that id: it is a download endpoint for the web UI. A phone must put an attachment's bytes in `AttachBytes` as base64, inside the 32 MiB frame. Base64 costs a third, so the practical attachment ceiling is about 24 MiB, well under the engine's 64 MiB. There is no chunked upload for a draft.
- **Downloaded paths are URLs in a path field.** For a non-local client, `Attachment.path` becomes a relative `/api/files/<id>` in a field typed as a filesystem path. A client has to know to prefix the base URL and send the Bearer header; the `/api/files` offer is one download and five minutes, so a failed transfer needs the `Attachment` command again.
- **Opening a conversation can take two round trips.** `ReaderWithBodies` returns `"bodies":[[id,null]]` until the message's text is fetched; `Hydrate` fetches one message and answers `"Hydrated"`, then the reader must be asked again (or `RichBody` called). There is no bulk hydrate. The reader's `text` field is `"Here"` or `{"NotFetched":{"parts_known":false}}`, which is easy to mistake for text.
- **Conversation ids and message ids look alike.** A row's `facts.id` is the conversation id, the same as its `Key.id`; message ids appear only as `header.id` (`…:m:…`). Passing a conversation id where a message id is wanted does not work; `Hydrate` answers `Invalid`.
- **A fault is HTTP 200.** `POST /api/command` answers `200` with `{"fault":…}`; sign-in and pairing use real status codes. A client must inspect the body, not only the status.
- **SSE has no resume.** `GET /api/events` sends no event ids, `retry:` or `Last-Event-ID`; `refresh_required` carries only a count. Any reconnect means reading `Directory`, the `View` and the `Reader` again. The bundled client turns a reconnection's second `ready` into a signal for its app; a custom client must re-read itself.
- **Only a password session signs out another device.** A phone paired by a link can sign out itself alone; a lost one is signed out from the Mac, or after signing in with the password. Signed out anywhere, a device is out on every Mac and for good: it has to pair again. There is no per-device permission or "this device only" rule.

## Agents (MCP)

The person's own agents (OpenCode, Claude Code, any MCP client) reach the mail on this Mac through an MCP server in the service. It speaks the 2026-07-28 revision (stateless, every request carrying its `_meta`) and the earlier ones that begin with `initialize` (2025-11-25, 2025-06-18, 2025-03-26, with an `Mcp-Session-Id`).

Set it up once, with the paths this Mac has (Settings › Agents copies the line with them filled in):

    opencode mcp add inbox --global -- '/Applications/Crypt.app/Contents/Helpers/inboxctl' --profile '<profile>' mcp --client opencode
    claude mcp add --scope user inbox -- '/Applications/Crypt.app/Contents/Helpers/inboxctl' --profile '<profile>' mcp --client claude-code

`inboxctl mcp` carries MCP over stdio to the running service: one JSON-RPC message a line, each posted to `POST /mcp` with the registration's secret (read again for every message, so a restarted service is found). When the service isn't running a request is answered `-31000` ("Crypt isn't running on this Mac."). `POST /mcp` itself is this computer's programs' alone (the `Local` principal); a request with an `Origin` is `403`, so no page reaches it. `GET /mcp` is `405`; `DELETE /mcp` ends an earlier revision's session.

### What each agent may do

The owner binds a stable ID in the bridge launch command (`mcp --client opencode`, for example). The MCP request’s `clientInfo.name` cannot choose its grants. A bare `mcp` remains usable for reading and organizing, without elevated grants; update an older launch command to select its existing client ID. Reading and organizing are open to every client; sending, and changing the setup, are off for each until the person allows them:

| Tier | What | Who allows it |
| --- | --- | --- |
| read | lists, search, reading, status, the hooks | always |
| organize | what undo takes back, drafts, labels and reminders | always |
| send | sending, scheduling, unsubscribing, answering invitations | Settings › Agents, or `inboxctl agents allow CLIENT send` typed at a terminal |
| manage | accounts, other Macs, remote access, devices, desktop settings and views, hooks (which can run a command as the person), narrowing an agent's data scope | the same, with `manage` |

No tool changes a tier, reads the service's password, or confirms another Mac's pairing code (the person compares it on both Macs). No answer carries a secret: keys named like a password, secret or token are hidden. A send goes through the hold and the engine's never-twice rule, as the app's does. The tiers shape what an agent's tools will do; a program that already runs as the person can read the registration secret itself.

`GET /api/agents` (local) lists the clients that have connected, `{"clients":[{"id","name","send","manage","scope","first_ms","seen_ms"}],"hooks":{…}}` (the hooks as `list_hooks` answers them); `PUT /api/agents/clients/{id}` with `{"send":bool}`, `{"manage":bool}` or `{"scope":{…}}` (the whole scope, wider or narrower) changes one; `DELETE` forgets it. These routes are never tools.

#### Data scopes: which mail an agent may see

A tier says what a client may do; its scope says to which mail. It is kept with the client in `agent-clients.json` and is empty (all mail) until the person sets one in Settings › Agents, or with `inboxctl agents scope CLIENT '<json>'`:

    {"allowed_accounts":["work"],"allowed_splits":["feed"],"blocked_senders":["hr@example.com","@bank.example"],"exclude_queries":["subject:payroll"]}

`allowed_accounts` and `allowed_splits` (important, feed, other, or a saved split's id) name what it may see; with splits named, mail outside the inbox is hidden too. A conversation with a message from a blocked sender, or that an exclude query finds, is hidden. A client with a scope is held to it before and after every tool (`agents/scope.rs`): only tools placed there run at all (`run_command`, `service`, the Drafts list, rules, files across mailboxes and anything added later are refused); list and search tools answer only visible rows, without totals, and say `"scoped":true`; a tool that names a hidden conversation is refused in the same words as for one that doesn't exist; `update_conversations` takes explicit ids only; drafts, sends and undo work on what the client itself made since the service started. When a limit can't be worked out, nothing is answered. `get_agent_scope` (read) answers a client's scope; `set_agent_scope` (manage) can only narrow one. A scope binds a client id: a program that runs as the person and launches the bridge under another id has that id's access.

### Desktop settings and views

The native app seeds missing desktop preferences from the person's existing settings. The service keeps them in the profile's `desktop-preferences.json`. Its local authenticated `PUT /api/desktop/preferences` accepts either `{"seed":{…}}` (fill missing values only) or `{"changes":{…}}` (replace just these keys). Both return `{"revision":N,"values":{…}}`. A local `GET /api/desktop/preferences?after=N` waits for a change or the poll timeout. Agent tools validate their published schema and tier before reading or changing this state. Folder roles, account state and mail continue to use the engine store. Foreground operations (such as opening a mailbox) require the native app to be running.

Saved splits are shared with signed-in browsers through `GET /api/preferences/splits` (also accepts `?after=N`) and `PUT /api/preferences/splits` with the ordered array of `{id,name,query}` objects. These return `{"revision":N,"splits":[…]}`. On a read, `null` means no collection has been stored yet; `[]` is an explicitly empty collection. The service imports nonempty legacy splits from the matching desktop profile on startup when this preference is unset. Opening a browser does not seed or clear it.

### Tools

MCP `tools/list` and `inboxctl help GROUP --json` are projections of the same registry. Each tool includes `inputSchema`, `description`, `x-crypt-group` and `x-crypt-tier`. Confirmed mutations require the literal JSON boolean `confirm: true`. See the [grouped command index](inboxctl.md#desktop-controls) for the catalog. The legacy tools below are also present.

| Tool | Tier | What |
| --- | --- | --- |
| `list_mailboxes` | read | accounts and every mailbox, unified scopes first |
| `list_conversations` | read | a mailbox’s conversations (default `@inboxes`); 30 per page by default, up to 200, with a matching total and next cursor |
| `search_mail` | read | the app’s search words (`from:`, `subject:`, `newer_than:`…); same page sizes and triage fields as `list_conversations` |
| `read_conversation` | read | the newest messages of a conversation as text; fetches text not here yet, marks nothing read |
| `new_mail` | read | arrivals since a seq (`last` back as `after`) |
| `update_conversations` | organize | done, inbox, read, unread, star, unstar, trash, spam, not_spam, add_label, remove_label, move; 1–200 ids or a local search query (optional split and account or mailbox, limit 1–500). Preview a query with `dry_run:true` for count and up to ten rows. A write returns the changed count and one `undo_id` for the whole batch (`undo.operation`; null if nothing changed) |
| `undo` | organize | takes a change back |
| `write_draft` | organize | a new message, reply, reply all or forward, saved in Drafts |
| `send_email`, `reply`, `forward` | send | Create and queue in one call. Reply and forward quote the latest non-draft in the conversation; `reply_all:true` includes other recipients. Each returns `undo_id` for `undo_send.operation`, `state` and the hold deadline. Each supports an attachments array of local paths or base64. |
| `send_draft` | send | sends a draft: held about ten seconds first |
| `undo_send` | organize | takes a held send back to a draft |
| `status` | read | each account's state, OpenCode, the Macs, and what this agent may do |
| `run_command` | by command | any engine command, in this document's shape; each needs the tier of what it does |
| `service` | by route | the routes Settings uses for Macs, remote access and devices; never `/api/password` or `/api/agents` |
| `add_account` | manage | Microsoft, and Google with `CRYPT_GOOGLE_SIGN_IN=1` or for an account already signed in with Google: answers the sign-in link for the person to open, at once. Otherwise Google answers the app-password route (`add_imap_account` with Gmail's servers) |
| `sign_in_status` | read | how that sign-in went |
| `list_hooks`, `hook_runs` | read | the hooks, and their last 50 runs: state, exit code or HTTP status, duration, output (below) |
| `upsert_hook`, `remove_hook`, `test_hook`, `set_hooks` | manage | add or replace one hook, remove one, fire a sample event at one, clear them all |
| `get_agent_scope`, `set_agent_scope` | read, manage | which mail an agent may see; narrowing it (above) |
| `list_actions`, `set_actions` | read, manage | the person's own buttons in the app (below) |

Conversation rows include `message_count` and four booleans: `last_sender_is_me` recognizes configured addresses and aliases; `has_unsubscribe` checks the latest message’s List-Unsubscribe header; `is_automated` also considers the reader’s machine-mail classifier; `awaiting_my_reply` marks recent unanswered questions in the inbox, excluding automated mail.

For an outgoing attachment, supply `{"path":"/absolute/path","name":"optional.pdf"}` or `{"bytes":"<base64>","name":"file.pdf","mime":"application/pdf"}`. `attach_file` takes the path form; `attach_bytes` and the one-call send tools take either. Inline base64 is limited to 2 MiB per file. Paths use the engine’s normal file and provider limits. Use ordinary files in the user’s home or temporary directories, outside hidden configuration, application data and the Crypt profile. `save_attachments.directory` chooses an absolute destination directory (created if needed); without it each export gets a new private temporary directory. Existing files are never overwritten.

From a shell, `inboxctl --profile P tool NAME '{"…":…}'` runs any of these as the client "inboxctl", held to its tier like any other.

Several Macs: each Mac's agents, and what each may do, are that Mac's own. What an agent changes goes through this Mac's engine, which hands it on as the app's changes are; a send goes from this Mac.

### Hooks: when something happens to mail

A hook runs something once for each event it matches: a command on this Mac, a POST to a URL, or a prompt to an OpenCode session on this Mac. There are none by default. They are kept in the profile's `hooks.json` (0600), written by the person, or one at a time by a Manage client with `upsert_hook` (`set_hooks` only clears them):

    {"hooks":[
      {"name":"Ana to my session","on":["mail.arrived"],"when":{"from":"ana@example.com"},
       "run":{"opencode":{"session":"ses_…","prompt":"Ana wrote; summarise it for me."}}},
      {"name":"Done in Feed","on":["mail.archived"],"when":{"split":"feed"},"run":{"command":["/usr/local/bin/log-done"]}},
      {"name":"Everything","on":["mail.starred","mail.labeled"],"run":{"url":"http://127.0.0.1:8123/mail"},"off":false}],
     "allow_urls":["https://hooks.example.com/crypt/"]}

`on` names the events (`mail.arrived` alone when left out): `mail.arrived`, `mail.opened`, `mail.archived`, `mail.deleted`, `mail.replied`, `mail.sent`, `mail.starred`, `mail.labeled`, `mail.snoozed`. `when` matches on every key it has: `account`, `split` (important, feed, other), `from_contains`, `subject_contains`, `unread_only`, `from` (an address, or `@domain`), and for a hook on `mail.arrived` alone `label`, `search` and `important`; none matches every event. `by` is the client that wrote a hook with `upsert_hook`: it hears only of mail that client's scope lets it see, and a client with a scope lists and changes only its own hooks.

Where events come from: `mail.arrived` is the engine's arrivals (unread, in an inbox, after the account first caught up, never the person's own), so it fires on the Mac that fetched the message, once in the whole set of Macs. `mail.sent` and `mail.replied` are sends the account's server accepted (a reply fires both). The rest are what a command through this service did (`inbox_engine::hooks`), whoever asked: the app, a device or an agent; a selection signals its first 50 conversations, and "select all" in a mailbox none. Nothing fires for what happened before a hook existed.

A command gets the event on stdin, a URL as a POST body:

    {"event":"mail.archived","hook":"Done in Feed","id":"mail.archived:1797003667862:1","at":"2026-12-11T15:41:07Z","test":false,
     "message":{"account":"work","conversation":"…","message":null,"from":"Ada Example","address":"ada@example.com",
                "subject":"…","preview":"…","unread":false,"split":"feed"}}

`mail.arrived` adds `message.arrived` (and `message.message`, also its `id`); `mail.labeled` adds `label` and `label_id`; `mail.snoozed` adds `until`; `mail.sent` and `mail.replied` add `to`. There is never a message body or a credential in it. A command also has `INBOX_RUN_KEY` and `CRYPT_HOOK_EVENT` in its environment; a URL an `Idempotency-Key` that is the same on a retry, and `X-Crypt-Event`. A URL is http on this Mac (127.0.0.1 or [::1]), or one under an `allow_urls` entry, which only the person writes (https anywhere, or http on the tailnet). An OpenCode session is told the hook's `prompt`, then what happened, who wrote, the subject, the start of the message and its conversation id; `"session":"new"` starts one each time, and it is only used once the person has pressed Connect in Settings › OpenCode (until then the firing waits, for up to a day).

Hooks never hold up the app or sync: the hub drops a signal when the worker is behind, at most four run at once, and each is stopped after 15 seconds. What provably didn't arrive (nothing listening, the program couldn't start, OpenCode not running) is tried again after 30 s, 2 min, 10 min, 1 h and 6 h; what may have run is never run again by itself. `test_hook` fires one synthetic event (`"test":true`) at a hook and answers its state, exit code or HTTP status, duration, output and the exact JSON sent. The last 200 firings are in `hooks-log.json`; `hook_runs` answers the newest 50, and `list_hooks` and Settings › Agents each hook's last.

### Actions: the person's own buttons

Actions show in the app as if built in: ⌘K, a conversation's right-click menu and the open conversation's More. They are declared in the profile's `actions.json` in the providers' declared-actions vocabulary (docs/adapters-design.md §6), by the person; a Manage client can clear the collection with confirmation:

    {"actions":[
      {"id":"me.summarize","version":1,"name":"Summarize in OpenCode","target":"entry","effect":"read",
       "show":["menu","row","reader"],"run":{"opencode":{"session":"new","prompt":"Summarize this for me."}}},
      {"id":"me.file","name":"File in my tracker","target":"selection","effect":"desired_set",
       "run":{"command":["/usr/local/bin/file-mail"]}}]}

`id` is namespaced (`inbox.` is the built-ins'), `target` is `entry` (one conversation) or `selection` (one or more), `show` is any of `menu`, `row`, `reader` (all by default), `run` is a hook's (a command, a loopback URL, an OpenCode session). `key` (optional) runs it on the row under the pointer, or the picks: a letter or digit, alone, with `shift+`, or with `cmd+shift+` (⌘ alone is the Mac's menus'); Crypt's own keys and another action's are refused with a sentence. `hover: true` puts it under the pointer beside Done and Remind me (the first two that ask; the rest stay in the menus), saying `label` (14 characters at most) when its name is longer. Only `read` and `desired_set` effects run from a file for now. Built in, always first: `inbox.send-to-opencode` (Send to OpenCode: a new session gets the conversations; offered, under the pointer too, once Settings › OpenCode is connected) and `inbox.copy-markdown` (Copy as Markdown).

`GET /api/agents/actions` (local) lists them with `kind` and `available` (and `why` when not); `POST /api/agents/actions/{id}/run` with `{"conversations":[ids]}` runs one once and answers `{"ok","result"}` (and `copy` for Copy as Markdown). A command gets `{"action","version","conversations":[…]}` on stdin, each conversation as `read_conversation` answers it; a URL gets it as a POST; an OpenCode session is told the prompt and the conversations as Markdown. A press is the person's consent and runs once; it is never tried again by itself.


# Inbox's style

> Historical visual design spec retained as the reference cited by `client/`. Any Rust, Rune, or `apps/web` wasm pointers predate the Blood rewrite.

One app, one frame. The core's older view specs (Runway, Editorial, Shelf and the rest) stay for settings saved by earlier builds and for the engine's bundles; nothing offers them.

## Shared

- **Colours**: one palette per appearance (below), greys on the page tone and one accent used only for the unread dot, keyboard focus and text selection. Light and dark are the same design. Overlays sit on a raised colour that's lighter than the page in dark mode too, with a hairline edge and the kit's overlay shadow, over a scrim one clear step darker than the page in both modes (14% ink light, 42% black dark).
- **Type**: the platform UI face (`System Font`: SF on macOS, Segoe UI on Windows), Inter where none is installed. Shared roles live in `theme::ty`.
- **Cursor**: there's always one. A list that comes up with none puts it on the first row, so the first key acts and the right column has someone to show.
- **Unread** shows twice everywhere: a dot and heavier type. Never colour alone, so it holds with any accent, Ink included.
- **Undo notice**: while it shows, the list and the reader end above it, so it never covers a row. It centres left of the right column; its countdown bar shows only beside Undo. A sentence with nothing to undo wraps to two lines.
- **Label colours are deliberately not shown.** The engine gives Gmail's own (`BoxInfo.color`, round 6), and the app leaves them out: the palette is neutral greys and one sparing accent, and a sidebar of coloured dots (or coloured chips on rows) breaks it. Don't add them.
- **Notices, one at a time**: there is one notice, and every kind uses it (what was done and its Undo, what didn't happen, news from elsewhere, a problem that lasts). It sits 16 pt above the window's foot at the left of the pane it's about (a draft's or a sent message's over the conversation, the rest over the list), on the rows' edge, never at the right: the row under the pointer shows its buttons at its right end and the scroll bar runs there. It is up to 400 pt wide and always ends 210 pt short of the pane's right edge (the whole pane less its margins under a finger). It floats over the list and moves nothing: the list keeps the same room at its foot whether a notice is up or not. One short sentence, at most one button (Undo, Next, Allow changes, Try again, Sign in again), its glyph's colour the only sign of how serious it is (muted; amber for a problem that lasts; red for what didn't happen or only the person can fix). It is a status, so VoiceOver reads it as it appears. It comes in and goes with a short fade and 6 pt of travel up from the foot (a fade alone with Reduce Motion), and one taking another's place changes in a frame. A 2 pt bar along its foot empties linearly over the time it stays, and stands still while the pointer is over the notice or the keys are on its button: four seconds for a notice with nothing to undo, five with Undo, a message's hold for as long as the hold (that one never stands still: it's when the message goes), six for a problem that lasts. Esc takes it down when nothing else has Esc; F6 takes the keys to its button and back. Each notice has a class: what the person did, what came back later or from elsewhere, a problem that lasts. A newer notice takes the place of one of its class; the person's own always shows at once (one of another class it displaces waits to come back); one of another class waits for its turn, one of each class at a time, and the notice up shows how many wait ("+2"). Anything the person didn't just cause never replaces a notice whose Undo is up. Z still reaches every earlier action from the history, newest first: an undo that lives only in its notice (a message in its hold, a discarded draft) moves into that history when it's replaced, good until its time was up. Under a sheet (Settings, Add account, "Delete label?", the shortcuts), the drawer or the command menu every notice waits for it to close. Each bulk action keeps its own count of what didn't change, and its "3 of 5 couldn't be" carries Undo only while that action is still the newest. A problem that lasts (an account not syncing, or needing to sign in; the Mac offline) is a notice once as it starts, again when the person does something that needs that account (at most once a minute) or a Try again they asked for ends with it still there, and goes the moment it's over; while it lasts its account's own line says it with its action (the drawer's foot, the right column's foot as a dot after the name, Settings), and where the window has no right column a dot on the folders glyph points to the drawer. Nothing sits over or above the list for as long as it lasts. An error from a control the person just used (a field, a sheet's button) is said at that control, not as a notice.

## Detent × Strata

One design system, in two halves that never overlap. **Strata** (`theme::depth`) is where a surface stands: four flat tonal tiers. **Detent** (`theme::craft`) is what a control on any tier is made of: a well, a key, and the give of a press. Nothing paints a tier or a control by hand, and nothing has a gradient, a glow or a bar down an edge. The frame is the same in a Mac's window and a browser's tab (`apps/web` draws this same code as wasm).

### The four tiers

| Tier | What | Dark | Light | Edge | Shadow |
|---|---|---|---|---|---|
| 0 Canvas (`Ink::canvas`) | The window's own ground. The band's one row of controls sits on it | L 0.138 `#090909` | L 0.951 `#efefef` | none | none |
| 1 Tray (`Ink::page`) | The mail's page: the list, a conversation, a new message and the first run all live in it, so it never moves | L 0.20 `#161616` | L 0.992 `#fcfcfc` | `tray_edge`: white 7% / ink 7.5%, one even hairline all the way round | dark: none; light: 1 pt of contact (y 1, blur 2, 5%) |
| 2 Float (`Ink::float`) | What stands over the tray and takes no keys: the bar at the foot, a notice | L 0.245 `#202020` | `#ffffff` | `edge`: white 13% / ink 9% | 10/28 at 42% + 2/5 at 36% (light: 8/24 at 10% + 1/3 at 9%), and the top edge's light |
| 3 Sheet (`Ink::raised`) | What takes the keys: the command menu, the folders, Settings, menus, the shortcuts | L 0.265 `#252525` | `#ffffff` | `edge` | 28/72 at 56% + 4/12 at 40% (light: 24/64 at 17% + 3/10 at 8%), the top edge's light, and `depth::scrim` over the tiers below (black 36% / ink 12%) |

### What controls are made of

| | Where | Dark | Light | Made of |
|---|---|---|---|---|
| Well (`craft::well`, `Ink::well`) | What slides or is typed: the splits' track, segmented controls, search's field, the bar's field, the closed reply, every text field and select | black 36% over its ground (`#060606` in the canvas, `#0e0e0e` in the tray, `#181818` in a sheet) | ink 5% over its ground (`#e3e3e3`, `#f0f0f0`, `#f3f3f3`) | the floor, a hairline rim (`well_edge`: white 7.5% / ink 8%), a shade under the top lip (inset y 1, blur 3 at 50% / blur 2 at 8%), and on a light ground the light on its lower lip (1 pt white) |
| Key (`craft::key`, `Ink::chosen`) | What's pressed: the band's and the bar's buttons, a strong button, the notice's button | L 0.305 `#2f2f2f` (capped at 0.37 on a lighter page) | `#ffffff` | its face, a hairline edge (`chosen_edge`: white 10% / ink 13%), one point of light along its top edge on a dark ground (`specular`, white 10%), and two soft shadows: 1/1.5 at 50% + 3/8 at 26% (light: 11% + 6%) |
| Cell (`craft::cell`) | A key in a well: the chosen split, a segmented control's chosen segment | as a key | as a key | the same face, edge and light with the tight shadow alone (1/2.5), so nothing spills over the well's rim |
| Keycap (`craft::keycap`) | "⌘", "K", "Esc" | as a key | as a key | a key at a letter's size, its shadow one hard point |
| Primary (`craft::primary`, `Ink::primary`) | A surface's one solid action: Send, Continue, Open link | L 0.382 `#434343`, full-ink words | ink `#161616`, the page's colour on it | a key's edge, light and shadows on the primary fill |
| Row under the hand (`craft::lift`) | The list's cursor row, a sheet's row under the keys | white 11% over the tray (`#303030`), 8.5% over a sheet (`#383838`) | ink 11% (`#e2e2e2`), 9% (`#e9e9e9`) | its fill and, on a dark ground, the top edge's light at half strength: lifted a hair, never outlined |
| Picked row | Rows picked with X | white 7.5% (`#272727`) | ink 7.5% (`#eaeaea`) | latched flat into the tray; rows that meet join into one band |
| Pressed (`Ink::pressed`) | Anything under a press | black 20% over its hover: it sinks | ink 8.5% | with `craft::TRAVEL`: a press gives 4% and comes back on Rune's press spring |

Words: text `#f3f3f3` / `#161616`, body `#e8e8e8` / `#161616`, muted `#b7b7b7` / `#5b5b5b`, faint `#a4a4a4` / `#626262`.

### Accent

OpenCode Blue is the default (`#a2bcff` dark, `#2f5ae8` light: the OpenCode theme's own). Settings › Appearance › Accent offers eight more, Detent's warm **Vermilion** (oklch 0.74 0.16 45 dark and 0.53 0.175 38 light on the OpenCode theme: about `#fb864d` and `#ba3800`) among them. The accent marks unread, keyboard focus, links and text selection and nothing else: it is never a surface's fill, a bar or a glow.

### Corners and measures

- **One measure of air** (`depth::GUTTER`, 8 pt; 4 on a phone's width): between the window's edge and the tray on three sides, and over and under the band's controls. The band (`theme::BAND`, 50) is a control (34 pt at its tallest, the splits' well) and a gutter either side of it.
- **Concentric corners** (`depth::inner`: a shape set `d` inside another takes its radius less `d`): the tray is 12 and its rows stand 6 in and turn at 6; a sheet is 16 and its rows stand 6 in and turn at 10; a float is 14 and its keys stand 6 in and turn at 8; a well that holds keys is 10 and its cells stand 3 in and turn at 7. A lone key or field is 8, a keycap 5.
- **Nothing in the tray paints over its hairline**: what it holds is clipped one point inside it (`tray-held`), so a day's heading held at the top and a designed message's own ground stop short of the edge.

### The top of the frame

- The band is one row on the canvas in a Mac's window, a browser's tab, full screen, Windows and Linux alike. Its controls are centred in it with 8 pt over and under the splits' well, the same 8 pt the tray keeps from the window's sides and foot.
- A Mac's traffic lights stand 18 pt from the window's top and its side alike, on the controls' own centre line. The band's first words follow them 18 pt on (the lights' own inset again), and a well there (search's field) 10 pt on, as one group; where there are no lights the same words stand on the rows' text column, and nothing else in the frame differs.
- The tray's edge is one even hairline. A light along its top edge alone thinned out through the 12 pt corners and read as the rounding going wrong, so the tray takes none; the top edge's light is for keys, floats and sheets.
- Whatever is first in the tray keeps a row's inset (6 pt) from its top as from its sides, so its corners turn about the tray's own. The sign-ins strip is one quiet tonal row there (`Ink::tray`, no edge of its own): an edged card flush against the tray's top put two hairlines through the corner a hair apart.

### Motion

Every motion is 80 to 200 ms, interruptible from where it is, and runs at the display's own rate (60 or 120 Hz). Nothing moves the frame: a conversation takes the list's place inside the tray; the tray, the band and the canvas stay still, and no change shifts a neighbour's layout.

- A press gives 4% (`craft::TRAVEL`) and returns on Rune's press spring.
- The chosen split's key slides in its well on one 180 ms spring with no bounce (`craft::DETENT`) and stops dead where it lands; a segmented control's cell does the same. Nothing in the app overshoots (the polish gate fails a move that passes its final value). The unread count beside the splits rolls digit by digit.
- The command menu swoops 14 pt into place from 0.97 over 200 ms while the tiers under it dim on the same curve (`depth::scrim`), and goes back in 160 ms.
- The folders come out of the leading edge as a floating sheet, a gutter in from the window, sliding and fading on one 200 ms curve.
- A notice rises 4 pt as it fades in (120 ms) and fades out where it stands; the bar at the foot fades in 200 ms.
- Reduce Motion: travel, scale and the press's give become cuts; short fades stay.

### Contrast

WCAG, measured in sRGB on every fill words sit on (each tier, a well in each tier, a key, every row fill, and each under hover and under a press), for both built-in themes in both looks. The least of each, dark then light:

| | OpenCode | Slate |
|---|---|---|
| Text | 10.5:1, 13.7:1 | 7.5:1, 12.6:1 |
| Body | 9.5:1, 13.7:1 | 6.9:1, 12.3:1 |
| Muted | 5.8:1, 5.1:1 | 5.4:1, 5.5:1 |
| Faint | 4.7:1, 4.6:1 | 4.7:1, 4.7:1 |
| The default accent as text | 7.1:1, 4.9:1 | 5.7:1, 4.9:1 |
| Any accent as text | 5.5:1, 4.9:1 | 4.9:1, 4.9:1 |
| Any accent as the unread dot | 4.8:1, 4.2:1 | 4.0:1, 4.3:1 |
| The solid button's words; its key hint | 9.0:1, 17.7:1; 5.6:1, 9.5:1 | 7.8:1, 16.1:1; 4.9:1, 8.9:1 |

Faint's least is on a key under the pointer or a sheet's row under the keys (dark) and on the open conversation's row (light). A theme file is checked against the same grounds as it loads (`themes::warning`).## Appearance

Settings › Appearance applies to every layout, live, and persists; "Reset appearance" puts mode, accent, page, text size and the layout's density back. A small preview in the sheet shows the look on the page tone: an unread row under the cursor, a read row, a focused button and selected text. No free-form colour picker (a follow-up).

- **Mode**: System, Light, Dark.
- **Accent**: eight hues plus a neutral Ink, each tuned separately for light (deep enough to read as text on every page tone) and dark (lighter, a touch less chroma). Swatches sit in 32 pt targets, the current one ringed with a check and named after the row.
- **Page**: four tones, each with its own dark variant; the greys, the right column, avatars and overlays take their hue from the tone. Each is its colour and its name, since the light pages differ by a breath.
- **Keys**: Settings opens on its body (nothing armed; arrows scroll); Tab walks the controls in order; every choice, the swatch rows included, is one Tab stop whose arrows pick; Escape closes.
- **The system's settings**: Increase Contrast takes a stronger step for every grey, hairline, fill and accent (`Look::contrast`); Reduce Motion is Rune's (travel snaps, fades stay short). Headless: `RUNE_INCREASE_CONTRAST=1`, and `INBOX_REDUCE_MOTION=1` because Rune has no capture switch for motion.
- **Dates**: every instant is read in the person's zone with that instant's rules (daylight saving), times follow the system's 12- or 24-hour setting, and at each minute the app checks the day, the zone and that setting, asking the list again when one changed (day headings, "Today", weekday names). Headless: `TZ`, `INBOX_NOW` (an RFC 3339 instant that moves on with the run) and `INBOX_HOUR12`.
- **Density**: compact, default, roomy: one-line rows of 36, 40 and 46 pt.
- **Text size**: 90, 100, 110, 125%. It's Rune's UI zoom (`cx.zoom`), so type, rows, controls and the band scale together; the frame is laid out in the zoomed points.

| Accent (OKLCH) | Light | Dark |
|---|---|---|
| Indigo (default) | 0.515 0.15 268 | 0.72 0.12 268 |
| Blue | 0.51 0.134 247 | 0.73 0.13 245 |
| Teal | 0.50 0.085 196 | 0.75 0.10 192 |
| Green | 0.495 0.125 150 | 0.75 0.14 150 |
| Amber | 0.515 0.115 62 | 0.80 0.135 74 |
| Vermilion | 0.53 0.18 36 | 0.72 0.16 40 |
| Rose | 0.53 0.178 8 | 0.73 0.14 5 |
| Violet | 0.525 0.17 302 | 0.73 0.14 302 |
| Ink | 0.30 0.005 285 | 0.88 0.004 285 |

| Page (OKLCH) | Light | Dark |
|---|---|---|
| Paper (default) | 0.988 0.0015 95 | 0.178 0.003 285 |
| White | 1.0 0 0 | 0.150 0 0 |
| Mist | 0.976 0.006 245 | 0.188 0.011 255 |
| Sand | 0.972 0.009 82 | 0.182 0.008 65 |

The kit is `Kit::from_palette_focus` seeded with the page, text and accent, with the app's tokens laid over it, so rune-kit's own controls follow the look. The view sets the look once per run (`theme::set`); memos that cache drawn parts key on it.

## Accounts

Settings, in order: Accounts, Snippets, General (new mail notifications, the Dock badge, open at login, email links), Appearance, Inbox, Rules, the senders whose images always show, blocked senders, then Advanced, closed each time Settings opens (OpenCode, Agents, Servers, Google clients). Optional providers get a group of their own above Advanced, which shows only when there is something in it. One sentence per group at most, and only where it prevents a surprise; no sentence says what a control already shows.

With only the demo mail Accounts is one line ("The mail here is a demo.") and Add account. Otherwise each account is a row: its provider's logo in the company's own colours (Google, Apple for iCloud, Microsoft, Yahoo, Fastmail, Proton Mail; `logos.rs` names each one's source) on a neutral rounded tile, Yahoo's on its own purple, any other server a filled envelope in the account's own colour, where the initial chip was, centred on the row's first line; its address, and one line: where its mail stands (up to date at a time, syncing with a count, offline), or what's wrong in the danger red with the one action that fixes it on the row (Sign in again, Choose another client, Allow changes…). No kind words ("Google", "IMAP"): the logo says it. Who it's with comes from how it signs in (Google's or Microsoft's sign-in, whatever the domain), else its IMAP server ("imap.gmail.com" is Google's), else its address's domain. The same logo sits beside the address while it's being added, once Crypt knows who it's with, and Google's G or Microsoft's squares on a white tile in the sign-in button. Agents show OpenCode's, Claude's and OpenAI's (Codex) logos on their rows and Copy setup buttons. The account's letter and colour stay where the mail list uses them. The row opens the account's own page in the sheet (Back, or Escape, returns to the list): the mark and that line, its name (pressed, renamed in place), what it signs in with, its folders, the addresses it sends from with their signatures, then Check for new mail and Remove. Remove grows into its confirm in place, tinted a dim red: one line says what goes and what stays, Cancel and a red Remove.

Advanced › OpenCode: its name and whether it's connected (to which server), one button, one sentence ("While it's connected, parts of your mail go through OpenCode to its models."), and the model new mail is sorted with as one menu. Advanced › Agents: what agents may do in one sentence, both setups copied from one row, and one row per agent that has connected: when it was last used and its two permissions ("Can send mail", "Can change setup") as boxes on that row.

Adding an account is one idea: the person types the address, Inbox takes the easiest way that works, any other way is one press away, and nothing is a dead end. With no account it's the page itself (the app's name, which stays where it is from step to step, then the step; its address step says first, under the name, that the person's mail and sign-ins stay on this Mac and there's no Crypt account, with Privacy among its links); after that it takes the Settings sheet's place, and Escape goes back to Settings. Every step has the same shape: the address with Change, at most one sentence, the fields (their names as placeholders), one solid button the form's whole width, and the other ways as plain text links under it. Return continues, and the keys start in the field that needs typing (or on the button, where there's none).

As the address is typed the sheet becomes its provider's, from `inbox_api::providers` by the id discovery gives (no code per provider): a provider's own domain as the last letter lands, a domain of its own by its MX once the typing pauses (0.35 s; "Looking up example.com…" in the help line after 0.3 s, nothing blocks, Continue takes the answer or waits for it). The logo grows in at the field's end (its room is always kept), the surface takes a tenth of the brand's colour and its edge a third (mixed in OKLab, so it reads alike on both themes), the button's changed words roll ("Continue" to "Continue with Microsoft", which then opens Microsoft's sign-in at once), and the one line of help (its room kept) rolls to that provider's sentence, in that order, 50 and 80 ms apart. Another provider swaps them in place. While the part after the "@" is being edited, the provider shown stays until another is recognised (or the engine's answer for the address names none), so one provider changes straight to the next; with no "@" left (the field cleared too), the sheet is no one's. The line says what that provider's way in asks: for Gmail and Google Workspace, an app password, with the next step showing where (Google's own sign-in is off for new accounts, below), Microsoft's consent (or, where the build carries no registration for the address, that it can't sign in yet: for a personal address the button is "Use another address", which clears the field, Return there goes nowhere, and "Use your own app registration" is a link after it, straight to that form; for a work address plain "Continue" to the registration its IT gives), an app password, with the next step showing where to make one ("your password (an app password if two-step is on)" where the record says only then), IMAP turned on first, or the record's note for a bridge or no IMAP at all (with no IMAP, the button is "Use another address" and Return goes nowhere, as for a personal Microsoft address with no registration). The line is one line that ends in "…" where it doesn't fit (VoiceOver hears it whole from Continue), so Crypt's own sentences there stay within about 64 characters. A provider with a colour and no drawn logo shows the envelope on a tile of its colour; any other server stays neutral, with the envelope in a new account's colour on the next steps. The logo stays at the field's end (flying to the next step's address line, it crossed the address) and shows in place on that line; an account added from Settings flies it from there to its row, scrolled to, where it stays 1.6 s, and the first account's arrives with its mail (no flight across the empty window). Every step keeps the tint, a failure included. All of it on springs without bounce (0.18 to 0.45 s), never on the person's own typing (the sheet follows a frame after it); under Reduce Motion it fades.

- **Address**: one field and Continue. An address that's already here goes to its mail.
- **Gmail and Google Workspace**: an app password, with IMAP and SMTP (Google's policies on mail apps that sign in with Google are strict, so Crypt doesn't offer Google's sign-in for new accounts). The step says why in one sentence ("Google doesn't let mail apps use your Google password, so Crypt uses an app password you make for it."), "Make an app password" (Google's App passwords page) with "Name it Crypt, then paste the 16 letters here." under it, that making one needs 2-Step Verification, and for a Workspace address that if Google says it isn't available the admin may have turned app passwords off, and to ask them to allow app passwords and IMAP; then the App password field, which has the keys (a paste lands at once; VoiceOver's hint says the link to make one is just before it). Once the link has been pressed the first line is "Make one at Google, then paste it here." (not that Google's page is open: it may have been closed). The spaces Google shows between the four groups are left out as the password is used, here and when a Gmail account's password is entered again. The servers are Gmail's, from the catalog, and stay folded. No Google button, and nothing about Google's warning page. Accounts already signed in with Google keep it: signing in again, allowing changes and their clients are as they were.
- **Google's own sign-in** (only with `CRYPT_GOOGLE_SIGN_IN=1` in Crypt's environment, a hidden switch kept so nothing is deleted): "Other ways to connect" under Continue on the address step; then "Google will ask to let Crypt read, organize and send your mail.", "Continue with Google", and "Other ways to connect" (an app password, the person's own Google client), which are listed at once after backing out or a refusal. A build with no sign-in of its own, and no client of the person's, opens on the app password.
- **App password** (Gmail and Workspace, and the providers that take nothing else): what an app password is (a separate password the provider makes for mail apps), "Make an app password", one field. The link opens the provider's page and leaves the keys in the field, and the sentence then says to make one there and paste it here. A provider that takes the usual password unless two-step sign-in is on says both, and its field is "Password". Gmail's servers come from the engine's discovery.
- **Proton Mail**: its Bridge, part of Proton's paid plans, and what to copy from it, with "Get Proton Mail Bridge"; the server fields stay open and empty.
- **Own Google client**: what to make, "Open Google Cloud", the file dropped or chosen, or its ID and secret pasted.
- **Microsoft**: "Continue with Microsoft" where the build carries a registration for the address. Where it doesn't, one sentence first (a personal address can't sign in yet in this beta; a work or school one needs its organization's registration) and "Use your own app registration", which opens the registration's ID field.
- **Password**: the password alone; Continue connects and adds (no separate test). Server settings (the incoming and the outgoing server) are a link, open by themselves only when they couldn't be found, when the outgoing server is missing or on another domain, or when a problem names one of them; where the provider is known there's no link. Continue tries the outgoing server too; left blank, the account only receives. "IMAP", "SMTP" and "TLS" only in there.
- **In the browser** (Google with the switch on, Microsoft): what's left there ("Finish in your browser: on Google's warning, choose Advanced, then Go to Crypt." with Crypt's own client; "Finish signing in to Microsoft in your browser." otherwise), Open again, Use an app password (Google), and Cancel; after half a minute, or where the browser can't hand the sign-in back, its address can be pasted. While the Mac is offline (the system's network path, as the engine is told it), the line is "You're offline." from the start, with Use an app password first.
- **A problem** is one sentence in the danger red, under the field it names or over the button, never a banner, with the button to try again and the next ways to connect under it.
- **Added**: the sheet closes on the newest mail at once, while the rest downloads. Nothing more is asked: the account is named by its address, a folder account's unnamed folders take the engine's suggestions, and Inbox changes its mail on the server as the person acts (refused, its row in Settings says so, with Allow changes).

**The first minutes' coach**: once the first account added from the first-run page has its mail listed, a bar at the list's foot (the notice's look, centred, above a notice while one is up) teaches the basic keys one lesson at a time on the person's own mail ("Try the keys: J moves down your mail, K moves up."): J and K, Return, Esc, E then Z, ⌘K. Each lesson is one sentence and a keycap per press, filled as it's pressed (only the press the lesson asks for next counts; everything else acts as always); a finished lesson stays 0.2 s with all its keys filled, then its sentence and keys roll to the next together; Hide tips ends it. After the last, "That's the basics. ? shows every key." with a check, for four seconds. Where another app opens email links, a last card follows once: "Email links can open in Crypt." with Use Crypt (the system asks to confirm, as Settings › General's button does) and Not now. It shows once (finished or skipped), never for an account added later, and never over a sheet or the command menu (the closing line's time starts when it can be seen). The sentence rolls to the next; the bar comes and goes as the notice does.

While the mail is the demo's, Add account sits in sight, one press from the form (the right column's foot, the band where there's no column, the drawer's foot); it goes once an account is added.

An empty list whose accounts are still on their first sync or first download says so in its empty line ("Syncing Work, 12 messages so far…" with one account, "Waiting for Work to be reachable.", "Work needs to be signed in again.") instead of "Nothing here". A first inbox lands whole: the empty list gathers the download's first rows (1.5 s after the first came, or until the sync ends if that's sooner) and shows them at once, newest first with the cursor on it, its name and count arriving in the band in the same frame (older pages that come later grow below it); when the download ends before the list has read it, the line still says it's syncing, so Inbox zero is never said while mail is arriving, and its count ("12 messages so far") covers every round of the download, so it never steps back.

Read-only shows quietly where the account is named: the reader's byline, the drawer and Settings. Refused actions aren't offered (rows' hover actions, toolbars, keys, the command menu).

A message's text shows as the engine has it, each message on its own as it arrives: quiet bars at the body's line height while it loads (as many as its text part's size suggests, three when unknown), the text, or "Couldn't load this message." with the reason and Try again. The newest message, the one the engine reads first (the newest unread) and any the person unfolds show in full; the rest stay folded to a line. When six or more messages come before the one the engine reads first, the conversation opens on it, with the folded message before it just under the action line. Earlier messages that arrive while a conversation is open (a conversation still being indexed) appear above without moving what's on screen. Until the conversation's headers arrive (a local read) the reader shows nothing in their place, so a conversation fetched ahead opens with no loading state at all; the reader anchors its scroll so text arriving above doesn't move what's on screen. A row not yet sent holds its place at the row's height.

A message with sender HTML shows it in place of its text, laid out at the reader's measure in the app's font and colours where the mail sets none (and where it only colours or picks fonts for its text: those replies follow the app). In dark mode, mail designed for a light page sits on a square band of the light page's own tone that reaches the reader column's edges, dimmed a touch; mail designed for dark, or aware of it, sits on the dark page. No cards. Remote images stay blocked; the message's header line says "Images hidden · Show", and Show loads the rest of that message's images (https only). A hovered link's address shows small at the reader's lower left. The command menu has "Show plain text" (and back) and "Open in browser" for the open conversation's HTML message. When the renderer would show a message worse than its text, the text shows.

While a Google account downloads older mail after a new-mail check confirmed the newest is in, its line says "Up to date · downloading older mail"; Sync now stays available then and reads "Checking…" until the check answers. No progress bar for what's fetched ahead.

## The frame

One window, one place at a time. The list, a conversation, a new message and search each take the whole window left of the right column and swap in one frame (`shell/zen.rs`; what else the list's place can hold is in `shell/places.rs`).

Split view (`shell/split.rs`, Settings › Appearance › View, the `\` key, ⌘K, the band's last button) is the other arrangement: the list keeps a column at the window's start (300 to 480 pt, the divider drags, 360 as it comes) with two lines a conversation (`parts/rows/split_row.rs`), and the conversation reads beside it in the same tray, one hairline (`Ink::tray_edge`) between the two columns, under the same band, whose end carries that conversation's actions as keys. Its rows are the tray's own: the cursor's lifted (`craft::lift`), the one being read a step further (`Ink::selection`), picks latched flat, all on the tray's concentric corners. The bar at the foot and a notice float over the list's column. The list keeps the keys: J and K move the cursor and its conversation shows beside the list in the key's frame, read once the keys rest on it; a click shows and reads a row's; the pointer moves the cursor and never what's being read; Return takes the keys into the conversation, Escape brings them back, and Escape again puts it away (`mail/splitview.rs`). A window narrower than 960 pt lays out as Zen and comes back to Split when it's wide again. Search, the attachment browser, cleanup, the screener, Drafts and Scheduled take the whole window in either.

- **Band** (`theme::BAND`, 50): one row of controls on the canvas, a Mac's traffic lights in it at its start; all of it drags the window (Detent × Strata, above). Under 520 pt of window height it carries an open conversation's subject. The folders' glyph stands over the rows' unread dots and the first word over their senders. Search and New message end the list's band, and Settings where there's no right column.
- **Tabs**: an inbox shows its splits, Important (mail from people), Feed (the newsletters not read yet, one calm list to read: an issue read stays while the person is on the Feed and is in Other the next time they come to it; nothing moves on the server) and Other (the rest, by the engine's bulk evidence: `PresetId::Splits`), then the pinned labels. An issue opened from the Feed is set to be read: type a size up on a wider measure, and no reply box at its end (R still replies). Then the person's own splits, each a saved search over that inbox in the order made (⌘K's "New split: “from:github.com”" under "Search mail for …", or "Make this search a split"), named from their words ("Github", "Invoice"), its count the unread that match, never hidden; one shows its conversations newest first under the tabs, the band unchanged; "Rename this split" and "Remove this split" (with Undo) are in ⌘K on it. The current tab is stronger text only; counts are unread, quiet, and shown only when they're true: none during a first download (nor its "3 of 206"; they come the moment it's whole), and none beside the splits while a pinned label is on screen. A split with nothing in it hides unless it's the one on screen. The count of the split on screen moves in the frame a conversation is done with or read. Anywhere else the place's name takes the tabs' room. An account chosen in the drawer keeps its splits. Labels pin from the command menu or the drawer's right-click. Each split keeps its cursor when Tab leaves it, and Tab steps on from one that's been emptied. Mark all as read in a split is the split's; a place's, in the drawer, is all of it.
- **List**: the full width; one 36 pt line a conversation (32 compact, 42 roomy; Superhuman's rhythm): the unread dot, who it's from in about a fifth of the list (21%, 132 to 320 pt; with how many messages), the subject and the message's start in the same type a tone back, 14 pt apart, marks only when true (attachment, star, a draft or a message on its way), no account letter (Superhuman's rows have none: where several accounts' mail is listed the sender's tooltip and the row's label name the account, and the reader does), then (from 1,000 pt of list, where an account has several addresses) which of them it came to in one 116 pt column, its domain or the part before the @ where two share one, the time right-aligned in tabular figures in a 68 pt column on every row (one-line and two-line), the message's start's tone. Sender and subject 13.5/18; the sender is the row's strongest words, 560, and 650 while unread (with the dot). No rules between rows. Days are small heavy quiet words (12.5/16 at 620, faint) with 22 pt over them. A row's fill is the one sign of the cursor: ink at 11%, radius 8, no bar, no ring (it carries what Superhuman's bar does, so it's a clear step, not a hint). The pointer moves the cursor as a key does; a row moving under a still pointer doesn't. Under the pointer Done and Remind me take the time's place, and up to two of the person's own actions join them (Send to OpenCode, once OpenCode is connected; the first two that ask), in the same style; nothing else moves, and a right-click has the rest. Where nothing can hover (a touch screen) none is there.
- **Edges** (`theme::frame`), from the tray's edge: fills 6 pt in, the dot's centre at 31, text at 48, the last character 22 from the edge; narrower under 760; the band, headings, search and the lines over the list share them.
- **Right column** (280 pt, from 1,080 pt of window; hidden with ⌘\ and kept so): a step of neutral ground (`Ink::sidebar`), the person the conversation is with, never the person themself under any of their addresses (someone else in it, else no one), their address, and up to six of the latest conversations with them, one a subject, from the engine's index (asked once the cursor rests, never while searching); then the accounts by name and Settings at its foot. It stays in place in a conversation; in a new message it's the first recipient. Nothing shows while it's being found. A conversation opened from it goes back to the row it was opened from.
- **Conversation**: over the list, which stays as it was underneath, out of reach of the keys, the pointer and assistive technology; Esc is back on the same row. A centred column (720, designed mail up to 800; in a window only too narrow for the right column it stays where that would leave it): the subject at 26, its account and how many messages, then the messages. Space parts them, never a rule: folded ones are one 36 pt line, "New" is a quiet word. A message's own reply, forward and more show under the pointer, the keys or the cursor. The band has Back, Done, Remind me (where the account can), More and "4 of 29" with its steps. J and K go on reading; Done, Delete and a move out of the place open the next conversation; Z brings back what went, and opens it again while reading.
- **Reply**: "Reply to Ana" is a line of the page; it opens as the next message in the same column, with no box, and fills what the conversation leaves so Send sits at the page's foot.
- **New message**: a page in the same place. To and From are rows with a 48 pt label and no rules, recipients are names in the line (their fill and mark come under the pointer or the keys; a bad address is red), the subject is in the heading's type, the message fills the page, Send at its foot. ⌘↩ sends, ⇧⌘↩ sends a reply and marks its conversation done: one notice for as long as it's held, and Z takes back both and opens the reply.
- **Folders**: a drawer over the list from the left, opened by the glyph or ← and closed by Esc or → or a press outside: the places with the pair of keys that goes to each, the accounts, the labels or folders, then the account's state and Settings. No account tiles. An open account's labels come after every account, under its name; G L opens it on the first label, every account's where none is in view. J, K and the arrows move over the rows, which scroll to them, Return goes. Rows being dragged open it, undimmed, to drop on.
- **Command menu** (⌘K): Superhuman's command palette in Crypt's colours: a tier-3 sheet in the window's own look (light in a light window, dark in a dark one, as the bar at the foot it rises from is; neither is ever the dark look's in a light window), 680 pt wide, its top at the window's middle less 199 pt (never over the band), the tiers under it dimmed one step, as tall as its results; what's typed in 20 pt type; 52 pt rows, the one under the keys in the text's ink and the rest a tone back; every action with its keys at the right as keycaps, found by other words too ("archive" finds Mark done, "snooze" Remind me, "preferences" Settings) and by initials ("ks", Keyboard shortcuts); Tab and ⌃N ⌃P step as the arrows do, Page Down and Page Up go eight rows. The commands come first whatever is typed and hold their place from letter to letter; mail joins below them, Search mail for and New split with the words, a name's four latest conversations and all their mail last, as the engine answers, so nothing already shown moves. Results name whoever else the conversation is with, never the person.
- **What's seen is what's acted on**: a menu or the command menu acts on the conversation it was opened on; when that has left, "That conversation isn't here any more." and nothing is done. A key never acts on a row scrolled out of sight: it brings it back, and the next press acts. Mail arriving never pushes the cursor's row out of sight. A field that isn't on screen never takes the keys: a reply whose conversation goes is put away, saved.
- **A new message covers the list**: the command menu and the letters do nothing to the row behind it.
- **Search** (/): the band holds the field; under it one line of words, where to look and the filters, the chosen ones stronger, folding to Filters where they don't fit. Above the results, "People": up to three people and organisations the words name (Down from the field highlights one, Enter or Tab scopes the search to it as from:). Results are the list's own rows, matched words tinted: best first under "Best matches" when the words are worth ranking, else (filters alone, as ⇧U's; one or two letters; from: someone) newest first under their days. Enter takes the keys to the results, the first under the cursor, and Enter there opens, as in Superhuman. While the field has the keys the right column holds Tips (what the field takes, each an example and what it finds); with the keys on the results it's the person's again. from:me and to:me are the person's own addresses; a word with a minus before it is said not to be searched (the engine can't leave words out). / in a conversation opened from the results goes back to the field, its words selected.
- **Drafts and Scheduled**: the list's own one-line rows ("To Ana"), with what stopped a draft from going in red. From a conversation opened there J and K go to the next draft's, and the keys act on the conversation shown.
- **Reminders** (H): the conversation leaves the inbox until a time (the engine's snooze) and comes back unread at the top. The time is a preset (its words, and when it is at the row's end) or typed ("in 3 hours", "fri", "f", "fri 3p", "dec 5 14:00", "tomorrow 9"; the empty field says "Try: 8 am, fri 3pm, in 2 days"; Send later reads the same), and words that aren't a time ahead say so in a row's height. With conversations picked it's set on each. In Reminders, Done, Delete and Move back to inbox let the reminder go and H changes its time. A folder account needs a folder named "Snoozed by Inbox".
- **Rules** (Settings › Rules, ⌘K "New rule", or a sentence typed in ⌘K: "when a receipt arrives, label it Receipts and mark it done" offers "New rule: A receipt → Label Receipts, mark done"): a sheet like Add account's, the sentence at its top read again at every change into When rows (From, To, Subject has, Mentions, Is a kind of mail, Mailing list, Has a file) and Then rows (Label, Mark done, Star, Mark as read, Remind me), each editable by hand; under them what it matches in the inbox now, with five of them, and "Also do this to these 14 now". A rule only does what Undo takes back. It acts on new mail as it arrives, on this Mac, by plain matching (no model per message); Settings › Rules lists the rules with On | Off and Edit, and "Recently" what they did with Undo for a day. Words not understood are named under the sentence ("Not understood: “delete it”").
- **Trash and Spam**: only what's true there is offered, in menus, hover, the picks' band and drops, as the engine does it: ⇧E moves it to the inbox, out of Trash or Spam; a move to a label or folder takes it out too; Delete in Spam is to Trash. On Gmail there's no Done in either, nor Delete in Trash anywhere; the key says where the mail is ("It's in Trash. ⇧E moves it to Inbox.").
- **A message that didn't go** is in Drafts ("Not sent", with why) and in a notice that names it; it never takes the window or the keys. Opened, the draft says why.
- **Empty places**: one quiet line on the pane's optical centre, nothing else. The inbox's first split (or the whole inbox) emptied is Inbox zero: "Inbox zero" at 24 with the day under it, there.
- **Narrow**: usable to 640. Under 520 (a phone's browser) rows take two lines, controls are 40 pt, keys aren't shown, and Settings is at the drawer's foot.
- **Accounts in trouble**: one line under the band with its one action; the drawer's foot has the rest.
- **Picking**: X, Shift-J/K, Shift-click, ⌘-click, ⌘A; a range adds to the rows picked one by one; a check takes the dot's place, picked rows that touch are one band, and a line under the band has the count and the actions. In a split, "Select all" is that split's conversations (one by one, `SubmitMailKeys`), never the engine's whole-mailbox action.
- **Motion**: none between places, the drawer and the command menu included (what a pane holds lands with it); a notice takes another's place in a frame; no text fades through text.

### Keys

| Key | Does |
| --- | --- |
| J K, ↓ ↑ | Next, previous |
| ↩ O | Open; in a conversation ↩ replies to all and O opens or folds a message |
| E, ⇧E | Mark done, back to the inbox |
| H, B | Remind me (B as in Gmail) |
| R A F C | Reply, reply all, forward, new message |
| S, U | Star, read or unread |
| #, ! | Delete, mark as spam (in Spam: not spam, as ⇧E is) |
| X, ⌘A or ⌘⇧A | Select, select all |
| L V, Y | Label, move; Y takes off the label in view (as in Superhuman) |
| ⇧M | Mute (as in Superhuman) |
| ⇧U, ⇧S | Unread, Starred: search's filter on the place in view, the keys on its results (again, back to the list) |
| Z, ⇧Z | Undo, redo |
| / , ⌘K | Search, command menu |
| Tab, ⇧Tab | Next, previous tab (the list has the keys) |
| F6, ⇧F6 | The next, previous pane: the list, the morning brief (its links, then Hide, by Tab), a notice's button, the right column; back to the list where it was. ⌘K has "Hide the morning brief until tomorrow" too |
| ← | Folders |
| G then I O S D T E ! # H ; L | Inbox, its Other tab, Starred, Drafts, Sent, All mail or Done, Spam, Trash, reminders, Settings › Snippets, labels (G A too, for All mail, as in Gmail and Superhuman) |
| ⌘↑ ⌘↓ | The list's first, last conversation |
| Space | Page; on to the next conversation at the end |
| ⌘↩, ⇧⌘↩ | Send, send and mark done |
| Y M D | Answer an invitation, only with the keys on its answers |
| An action's own key | That action, on the row under the pointer or the picks (never one of the keys above) |
| ? | Keyboard shortcuts: every key, grouped as Superhuman's sheet is, read from the same table, as keycaps ("G then I", "H or B"; Escape or ? closes) |

## Words for states

One set of words for an account that isn't syncing and a message that's waiting, wherever they show (the drawer's foot, Settings' account rows, Sent's strip, a conversation's sent block). They're written once, in `apps/desktop/src/words.rs`: call `words::trouble`, `words::trouble_acts` and `words::waiting` rather than wording them again, and change them there.

- **An account's trouble** (`Account.trouble`), then " · trying again at 9:52 PM" when the engine has a next try:
  - Offline: "Offline since 9:40 PM" (a weekday or date once it isn't today, as list rows show).
  - The server can't be reached (the engine's `serverUnreachable`): "Can't reach Gmail since 9:40 PM", the server named as the account knows it.
  - Sign-in: "Needs to be signed in again" (red; Sign in again beside it).
  - Certificate: "The server's certificate isn't trusted" (red).
  - Server refusing: "The server has refused Inbox since 9:40 PM".
  - Rate limited: "The server asked Inbox to slow down".
  - Unavailable: "The server has been unavailable since 9:40 PM".
  - Storage: "Mail couldn't be saved on this Mac" (red).
  - Other: "Not syncing since 9:40 PM".
- **Offline and not syncing are two states, each with one wording.**
  - Offline is the Mac without a network: "Offline" as the short form (the drawer's foot, an account's row), `trouble`'s "Offline since 9:40 PM" with a time, and `OFFLINE_LINE`, "You're offline. Mail comes in when you're back online.", where a line says why mail isn't here (the band's line below the sidebar's width, a conversation not downloaded yet, once). Never the server's fault while offline.
  - Not syncing is the network up and the account's server refusing, unavailable or not answering: `trouble`'s sentence with its time everywhere it's said in full (Settings' account row too: never "Couldn't sync. Trying again soon"), "Not syncing" only as the foot's short form when the sentence doesn't fit.
- **A message past its hold that hasn't gone** (`Outgoing.waiting`), with Try now and Edit:
  - It goes by itself when it can: "Waiting to send · offline"; "Waiting to send · the server isn't answering · trying again at 9:52 PM"; "Waiting to send · the server refused it · trying again at 9:52 PM"; "Waiting to send · the server asked Inbox to slow down"; "Waiting to send · trying again at 9:52 PM" when there's no reason, "Waiting to send" when there's neither.
  - Only when the person must fix something, "Couldn't send" and what to fix, in red: "Couldn't send · sign in to this account again in Settings › Accounts"; "Couldn't send · there's no space left on this Mac to keep it".
  - Automatic sending off ("manual"): "Waiting to send · it won't go by itself", with Try now beside it.
  - The engine looking in Sent: "Checking whether it went".
  - In the hold it's "Sending…" with Undo, as before.

## Words

One voice, a copy editor's: plain sentences, sentence case, no blame, nothing that explains the interface, and every error says what happened and what to do. Native menus (the menu bar, pop-up and context menus) and native alert buttons follow macOS's title case; everything the app draws is sentence case. US spelling ("organize", "labeled"). One name for each thing:

| Thing | Say | Not |
| --- | --- | --- |
| The app | Inbox | the app |
| This computer | this Mac | this computer |
| The account's server | the server, or its name where it's known ("Can't reach Gmail") | the mail server, the request, the provider |
| A thread | conversation | thread |
| Gmail's labels / IMAP's folders | label on Gmail, folder elsewhere | |
| Gmail's every-message box | All mail | All Mail |
| Junk | Spam (the mailbox and the folder that holds it) | Junk |
| Removing mail | Delete (it goes to Trash) | Bin |
| Signing in again | "Needs to be signed in again"; the button "Sign in again" | Sign-in needed |
| A changed certificate | "The server's certificate isn't trusted" | Certificate problem |
| Getting new mail now | Check for new mail | Sync now |
| Writing a new one | New message | Compose |
| Done with a conversation | Mark done; Done on a button; "Marked done"; a folder account's Archive place is Done, Gmail's All mail keeps its name | Archive (the command menu still finds it by that word) |
| Unwanted mail | Mark as spam; "Marked as spam"; Not spam, "Moved to Inbox"; Spam | Junk |
| Out of the inbox until a time | Remind me; Reminders | Snooze |
| A password made for Inbox | app password | app-specific password |
| An address missing a part | not a complete address | not a whole address |
| Done on the phone or the web | elsewhere | on another device |
| A send that may not have gone | Not sure it was sent | Not sent?, Not sure this was sent |
| A message without one | (No subject) | (no subject) |
| The mail Inbox keeps on this Mac | the mail on this Mac; your mail | mail store, store, database |
| Google's OAuth client of the person's own | your own Google client | a Desktop app client with the Gmail API enabled (that's the how-to, on its own step) |
| No longer | anymore | any more |
| Microsoft's app of the person's own | your own Microsoft app registration; its "Application (client) ID" | Azure app, client |
| The addresses an account sends from (Gmail's send-as) | addresses you send from; the one new mail goes from is "Default" | identities, aliases, send-as |

### Which of your addresses

One rule for "me", across accounts and their send-as addresses (the frame owns rows, the reader agent owns the header; both follow it):

- **"me"** is the conversation's own account at its default address, and any address of an account that has only one. Nothing more is said then: "to me" stays short.
- **Another address of the same account** (one of six send-as addresses, not the default) is the address alone in the header: "to jordan@postbox.example", "cc sales@…" (never "me · " before it: the lead's round-17 rule). Rows have its telling part in their own column, and the whole of it for a screen reader.
- **The person as the author** is "Me", the address it's from beside it, quiet as anyone's is, where they have several.
- **Another of the person's accounts** is "me · <account>", the account by its name, or by its address when two accounts share a name.
- Settings › Addresses you send from lists every address with "Default" on one; an address Gmail hasn't verified (or no longer lists) is shown with why it can't be used, and never offered in From.

Engine reason codes ("serverUnreachable"), raw system errors and server reply codes never reach the screen; "IMAP", "SMTP" and port numbers appear only in an account's server settings.

## Light and dark

Dark is the same design in the other key: the same hierarchy, the same ideas of chosen, primary and raised, with only the lightness turned round. Anything that is a different idea in dark (a sunken cell where light raises one, a white slab where light uses ink) is a bug. The tokens are in theme.rs (`Ink`).

- **Raised** (menus, sheets, the switcher, the notice): one step off the page. Light floats it on a shadow; dark sets it a step lighter than the scrimmed page with an edge (`raised`, `edge`). No glow.
- **Chosen** (every segmented control, search's scope): a track a step below the page (`track`); the chosen cell a step above it with an edge (`chosen`, `chosen_edge`), its words full ink at 600, the others the secondary tone. With Increase Contrast the edge is 3:1 or more against the track.
- **Primary** (the one solid action of a surface: Send, Add your mail): ink with the page's colour on it in light; in dark a raised surface with full-ink words and an edge (`primary`, `on_primary`, `primary_edge`), never the brightest thing on screen. Strong secondary actions (Continue, Done, Add account) are the chip in both.
- **Increase Contrast** moves every pair the same way in both themes (`v(base, more)`): text 4.5:1, faint 3:1 or more, edges stronger.
- **The sender's colours** in formatted mail stay theirs; the HTML adaptation keeps them readable.

## Dates and times

Every date or time the app shows comes from `inbox_core::time::LocalClock` (`mail.clock()`), in one of these named forms. They are in the region's order, with English names and Latin digits, on the person's 12- or 24-hour clock, and the patterns come from the system's formatter (`time::Formats`). Nothing else formats a date itself; a new place picks one of these.

| Form | Says | Used for |
|---|---|---|
| `time` | "9:41 AM", "21:41" | Rows dated today and yesterday under their heading; a sent message's time; "trying again at …"; "Up to date at …"; the drawer's foot today |
| `list_date` | today's time, a weekday this week, "25 Nov" this year, "25 Nov 2025" before | Rows in every layout, bundles, search's "… to …", "since …", a message's date in a narrow reader |
| `full_date` | "Tue 25 Nov, 14:05", with the year outside this year | A message's header, Settings' "Last synced …", the drawer's foot on other days, a file's "from … · date", an invitation's start and end |
| `long_date` | "25 November 2026" | An all-day invitation; the demo's newsletters |
| `day_month` | "25 Nov" | The demo's attributions |
| `month_heading` | "November", "November 2025" | List day headings past this week, the date bubble |
| `span` | "Wednesday 26 November, 14:00–15:00" | An invitation within one day |
| `print_date` | "Wednesday 25 November 2026 at 9:24 PM" | Printing and exports: one form for every printed header (82); a message's exact time (its tooltip) |
| `mail_date` | "Wed, 25 Nov 2026 at 14:05" | Text that goes out in mail: a reply's attribution, a forward's header. Fixed and English, since others read it |

The words around them ("Today", "Yesterday", "Earlier this week", "since", "at") are in `inbox_core::list` and `words.rs`. A sender's own unparsed Date line is never shown as a date: an attached message whose Date can't be read says "Date unreadable" in its row's secondary line, with the line as written in the row's tooltip and spoken description.

## Keys not acted on

A key the person pressed does nothing only at these moments, each for the reason given. Anything else that drops a key is a bug. State ends each moment, never a clock, except the two marked timed.

1. **A field just asked for hasn't got the keys yet** (R, A, F, C, /, ⌘K, a click on Compose). Typing goes into that field, not to letter commands. The moment ends when the field has the keys, when its surface closes, or after two frames without it.
2. **The letter that opened a field, pressed again.** Its auto-repeat, or a second press before it came back up or before its field has the keys, is the same keystroke doubled. It does nothing, and any other key ends this.
3. **A held key's repeats,** except the moving keys (J, K, the arrows, N, P, Shift-J and Shift-K extending a range). Done, delete, star, mark, send and the other commands act once per press. The reader's Space pages on repeats but doesn't cross into the next conversation.
4. **Letters within 0.8 s of a refused field-opening command** (L, V, R, A, F, C or / that couldn't open, its line saying why). The person is mid-word, so only letters are dropped. The pause is the only signal here, so this one stays timed.
5. **The composer holds the keys:** its controls, its empty space, or the conversation behind it while it holds the person's words. Letters go into the message, and only Escape and ⌘ chords act otherwise.
6. **An input method's composition is open:** every key is the input method's.
7. **A sheet is over the mailbox** (Settings, add account), or search has found nothing: the mailbox behind takes no letter commands. On the search place's own controls (its scope, Close, the filter chips) letters go into its field, and other keys act only as Escape and ⌘ chords.
8. **Letters typed on a sheet's control, not a field.** On the add account form they go into its first field, and a Space or Return before that field has the keys is typing too. Elsewhere on a sheet (Settings' accounts, Google's step) the letters go nowhere, and the first Space or Return after them ends the word without pressing; the next one presses. The moment ends when the keys leave that control or another key is pressed (`accounts::Typing`).
9. **Space at a conversation's end while the reader is still moving** (a page's glide, or the conversation just opened, under 0.3 s ago): it neither pages nor crosses into the next one, so Return then Space never skips a conversation. Timed: being at rest is the only signal (`parts/thread.rs`, `SPACE_REST`).

## Key numbers

On the Paper tone (other tones keep the same lightness steps from their own page):

| Colour (OKLCH) | Light | Dark |
|---|---|---|
| Page | 0.988 0.0015 95 | 0.178 0.003 285 |
| The right column's ground | page − 0.016 | page + 0.025 |
| Raised (menus, notice) | 1.0 0 0 | page + 0.044 |
| Text | 0.235 0.004 285 | 0.94 0.003 285 |
| Muted | 0.455 0.004 285 | 0.75 0.004 285 |
| Faint | 0.565 0.004 285 | 0.615 0.004 285 |
| Hairline | ink at 8.5% | white at 8% |
| Hover / cursor (menus) | ink at 4% / 9% | white at 4.5% / 9.5% |
| A cursor's row in the drawer, Cleanup, the sidebar (`selected`) | ink at 7.5% | white at 7.5% |
| The mail list's cursor row (`list_cursor`) | ink at 11% | white at 11% |

Contrast targets, met on all four tones in light and dark and on every fill text sits on (measured from the app's element trees across the tester's matrix): text and body at least 7:1, muted and faint 4.5:1 (faint's lightness is the least that holds it on the cursor's row), an accent 4.5:1 as text and 3:1 as the unread dot on any row fill. Faint is for what a person never needs to read to act (counts, times beside a heading); form labels and anything actionable take muted or text.
| Accent | the chosen accent | the chosen accent |

- Radii: the tray 12 and its rows 6; sheets 16 and their rows 10; floats (the bar at the foot, a notice) 14 and their keys 8; a well of keys 10 and its cells 7; keys, fields and drop targets 8; keycaps 5 (Detent × Strata: corners are concentric).
- Type (`theme::ty`): UI 13.5/19, controls 14/20, headings 13/18, meta 13/17 tabular, navigation 14/20 (600 current), tabs 15/20 at 450 (620 the current one), list rows 13.5/18 (the sender 560, 650 unread), previews in lists 13.5/18 a tone back.
- Notice: 420 by 46 pt, centred over the list 28 pt above the foot; its 2 pt bar empties over five seconds.
- A tab's count sits on its name's baseline (2 pt down from centred).
- A row is spoken once: its label is who, subject, date, then its state (unread, starred, draft, with attachments); the preview is its description, read after a pause; its parts and hover actions are out of the accessibility tree.

## Decisions noted

- Rune notes: a flex row sizes its children by their content, so rows give their columns fixed widths to keep one text edge; `memo::layout_size` is one frame late; sticky lines use `sticky_top` with `stuck_reveal`; hover swaps use `hover_group` with `group_opacity`.

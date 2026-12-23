import type { Actions } from "../actions"
import { el, keycaps } from "../dom"
import { isAccountGoogle } from "../format"
import { icon } from "../icons"
import { UI_SKINS } from "../skins"
import { troubleLabel } from "../skins/shared"
import {
  ACCENTS,
  DENSITIES,
  MODES,
  TEXT_SIZES,
  THEMES,
  accentHex,
  isDefaultPrefs,
  resolveDark,
} from "../theme"
import type { AppState } from "../types"

function segmented<T extends string | number>(
  options: Array<{ id: T; name: string }>,
  current: T,
  label: string,
  onPick: (id: T) => void,
): HTMLElement {
  return el(
    "div",
    { class: "seg-well", role: "radiogroup", "aria-label": label },
    ...options.map((opt) =>
      el(
        "button",
        {
          class: `seg-btn${opt.id === current ? " is-active" : ""}`,
          type: "button",
          role: "radio",
          "aria-checked": opt.id === current ? "true" : "false",
          onClick: () => onPick(opt.id),
        },
        opt.name,
      ),
    ),
  )
}

export function renderSettings(state: AppState, actions: Actions): HTMLElement {
  const p = state.prefs
  const dark = resolveDark(p.mode)
  const accentLabel = ACCENTS.find((a) => a.id === p.accent)?.name ?? "Blue"

  const swatches = el(
    "div",
    { class: "swatches", role: "radiogroup", "aria-label": "Accent" },
    ...ACCENTS.map((a) => {
      const hex = accentHex(p.theme, a.id, dark)
      const active = a.id === p.accent
      const btn = el("button", {
        class: `swatch${active ? " is-active" : ""}`,
        type: "button",
        role: "radio",
        title: a.name,
        "aria-label": a.name,
        "aria-checked": active ? "true" : "false",
        style: `background-color: ${hex}`,
        onClick: () => actions.setAccent(a.id),
      })
      if (active) {
        const chk = icon("check", 12)
        chk.setAttribute("stroke", dark ? "#090909" : "#ffffff")
        chk.setAttribute("stroke-width", "2.6")
        btn.appendChild(chk)
      }
      return btn
    }),
  )

  const accounts = state.dir?.accounts ?? []
  const accountsSection = el("div", null)
  if (accounts.length > 0) {
    accountsSection.appendChild(el("div", { class: "settings-divider" }))
    accountsSection.appendChild(el("div", { class: "settings-section" }, "Accounts"))
    for (const acct of accounts) {
      const nonGoogle = !isAccountGoogle(acct.info.kind)
      const canChooseDefault = acct.identities.filter((i) => i.verified).length > 1 || acct.sender_aliases.length > 0
      const aliasCount = acct.sender_aliases.length
      accountsSection.appendChild(
        el(
          "div",
          { class: "account-card" },
          el(
            "div",
            { class: "account-info" },
            el("div", { class: "account-name" }, acct.info.name || acct.info.address || ""),
            el(
              "div",
              { class: "account-addr" },
              (acct.info.address || "") + (acct.trouble ? ` · ${troubleLabel(acct.trouble)}` : ""),
            ),
          ),
          el(
            "div",
            { class: "account-actions" },
            canChooseDefault
              ? el(
                  "button",
                  {
                    class: "key-btn is-sm",
                    type: "button",
                    onClick: () => {
                      actions.closeSettings()
                      actions.openPalette({ kind: "fromDefault", account: acct.info.id })
                    },
                  },
                  "Default sender",
                )
              : null,
            nonGoogle
              ? el(
                  "button",
                  {
                    class: "key-btn is-sm",
                    type: "button",
                    onClick: () => {
                      actions.closeSettings()
                      actions.openPalette({ kind: "aliases", account: acct.info.id })
                    },
                  },
                  aliasCount > 0 ? `Sender aliases (${aliasCount})` : "Sender aliases",
                )
              : null,
          ),
        ),
      )
    }
  }

  const body = el(
    "div",
    { class: "settings-body" },
    el("div", { class: "settings-section" }, "Appearance"),
    el(
      "div",
      { class: "settings-row" },
      el("div", { class: "settings-row-label" }, "Mode"),
      segmented(MODES, p.mode, "Mode", (m) => actions.setMode(m)),
    ),
    el(
      "div",
      { class: "settings-row" },
      el("div", { class: "settings-row-label" }, "Theme"),
      segmented(THEMES, p.theme, "Theme", (t) => actions.setTheme(t)),
    ),
    el(
      "div",
      { class: "settings-row" },
      el("div", { class: "settings-row-label" }, "Accent"),
      el(
        "div",
        { class: "settings-row-right" },
        el("span", { class: "settings-accent-name" }, accentLabel),
        swatches,
      ),
    ),
    el(
      "div",
      { class: "settings-row" },
      el("div", { class: "settings-row-label" }, "Density"),
      segmented(
        DENSITIES.map((d) => ({ id: d.id, name: d.name })),
        p.density,
        "Density",
        (d) => actions.setDensity(d),
      ),
    ),
    el(
      "div",
      { class: "settings-row" },
      el("div", { class: "settings-row-label" }, "Text size"),
      segmented(
        TEXT_SIZES.map((s) => ({ id: s, name: `${s}%` })),
        p.textSize,
        "Text size",
        (s) => actions.setTextSize(s),
      ),
    ),
    !isDefaultPrefs(p)
      ? el(
          "div",
          { class: "settings-reset" },
          el(
            "button",
            { class: "key-btn is-sm", type: "button", onClick: () => actions.resetPrefs() },
            "Reset appearance",
          ),
        )
      : null,
    el("div", { class: "settings-divider" }),
    el("div", { class: "settings-section" }, "View"),
    el(
      "div",
      { class: "settings-row" },
      el("div", { class: "settings-row-label" }, "Layout"),
      segmented(
        UI_SKINS.map((s) => ({ id: s.id, name: s.name })),
        p.layout,
        "Layout",
        (layout) => actions.setLayout(layout),
      ),
    ),
    accountsSection,
    el("div", { class: "settings-divider" }),
    el(
      "div",
      { class: "settings-footer" },
      el("span", { class: "settings-version" }, `Crypt ${state.info?.version ?? "0.3.1"}`),
      el(
        "button",
        {
          class: "key-btn is-sm is-danger",
          type: "button",
          onClick: () => {
            actions.closeSettings()
            void actions.logout()
          },
        },
        icon("logOut", 14),
        el("span", null, "Sign out"),
      ),
    ),
  )

  const sheet = el(
    "div",
    { class: "settings-sheet", role: "dialog", "aria-modal": "true", "aria-label": "Settings" },
    el(
      "div",
      { class: "settings-head" },
      el("h2", { class: "settings-title" }, "Settings"),
      el(
        "button",
        { type: "button", title: "Close", "aria-label": "Close", onClick: () => actions.closeSettings() },
        keycaps(["Esc"]),
      ),
    ),
    body,
  )

  const scrim = el(
    "div",
    {
      class: "scrim is-center",
      onMouseDown: (ev: MouseEvent) => {
        if (ev.target === scrim) actions.closeSettings()
      },
    },
    sheet,
  )

  return scrim
}

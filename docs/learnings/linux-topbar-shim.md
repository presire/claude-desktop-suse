# Linux desktop topbar — design and history

How claude.ai's in-app topbar (hamburger / sidebar / search / nav /
Cowork ghost) is wired up on Linux, and why the default is **hybrid
mode** (system frame + in-app topbar shim) instead of the upstream
frameless Window Controls Overlay (WCO) config.

## Modes

`CLAUDE_TITLEBAR_STYLE` selects the mode for the main window. Popups
(Quick Entry, About) are always frameless.

| mode | frame | shim | layout | notes |
|---|---|---|---|---|
| `hybrid` (default) | system | active | stacked: OS bar + in-app bar | clickable ✓ |
| `native` | system | inactive | OS bar only | no in-app topbar |
| `hidden` | frameless | active | Windows-style single bar | **clicks broken on Linux** — kept for future investigation |

## How the topbar gets to render

The topbar is **not bundled in `app.asar`**. claude.ai's web app renders
it inside the BrowserView, behind these gates:

1. **Server-delivered markup.** The desktop shell sends
   `anthropic-desktop-topbar: 1`, `anthropic-client-platform: desktop_app`
   and `anthropic-client-os-platform: linux`. The markup is delivered to
   Linux clients, so this gate is not load-bearing.
2. **Electron-shell boot features.** The main process passes
   `--desktop-features=<JSON>` to the BrowserView, and `mainView.js`
   exposes it as `window.desktopBootFeatures`. `desktopTopBar.status` is
   `"supported"` on Linux, so this gate is not load-bearing either.
3. **The `isWindows()` user-agent check — load-bearing.** The React bundle
   on `assets-proxy.anthropic.com` renders the topbar only when
   `navigator.userAgent` matches `/(win32|win64|windows|wince)/i` (note
   the `topbar-windows-menu` test ID). A Linux UA fails it. The shim
   appends `" Windows"` page-side; the HTTP request UA is unchanged, so
   analytics, anti-bot fingerprints and the
   `anthropic-client-os-platform` header stay honest.
4. **`-webkit-app-region: drag` on the topbar parent.** Relevant only to
   frameless windows; see below.

## The shim: what each part does

`patch_wco_shim` inlines `scripts/wco-shim.js` at the top of
`mainView.js`. It is skipped in `native` mode.

| component | role | load-bearing? |
|---|---|---|
| `navigator.windowControlsOverlay` shim | Returns `visible: true` and a synthesized rect. | No (defensive) |
| `matchMedia` shim | Returns `matches: true` for `(display-mode: window-controls-overlay)` queries. | No (defensive) |
| **`navigator.userAgent` shim** | Appends `" Windows"` so gate 3 passes. | **Yes** |
| className intercept | Strips `'draggable'` from class assignments (`Element.prototype.className`, `setAttribute`, `DOMTokenList.prototype.add`). | Defensive |
| Event nudge | Dispatches `geometrychange` + `resize` for code that rendered before the shim arrived. | No (defensive) |

## Why hybrid

In a `frame: false` window on Linux, the top of the window behaves as a
drag region: the window manager takes the mouse events before the page
sees them, so the topbar buttons never fire. On Windows, Chromium
hit-tests per pixel and `no-drag` children stay clickable.

The source is `frame: false` itself. None of these restored the clicks:
overriding `.draggable` to `no-drag`, stripping the class before or after
attach (even with no element left carrying it), resizing or hide/show
after first paint, omitting `titleBarOverlay`, and also omitting
`titleBarStyle: 'hidden'`. It happens on native Wayland too
(`CLAUDE_USE_WAYLAND=1 CLAUDE_TITLEBAR_STYLE=hidden`). `frame: true`
works, at the cost of a stacked layout.

Two further Chromium gaps were seen with Electron 41: the
`display-mode: window-controls-overlay` media query stayed `false` while
the other WCO APIs were active, and a BrowserView saw no WCO state from
its parent window.

## Files

- `scripts/wco-shim.js` — shim source
- `scripts/patches/wco-shim.sh` — inlines the shim into `mainView.js`
- `scripts/frame-fix-wrapper.js` — main-process BrowserWindow patching and
  mode resolution
- `scripts/launcher-common.sh` — `WindowControlsOverlay` feature flag for
  `hidden`
- `scripts/doctor.sh` — reports the titlebar style (`PASS` for
  `hybrid` / `native`, `WARN` for `hidden` and unknown values)
- `docs/CONFIGURATION.md` — user-facing env-var docs

Mode resolution in the wrapper and the shim's runtime behavior are not
unit-tested; check the topbar buttons by clicking them.

## Diagnostic recipes

### Bundle probe — re-discover gates if claude.ai changes the bundle

```js
(async () => {
  const reactBundle = [...document.scripts]
    .map(s => s.src).filter(Boolean)
    .find(s => /index-[A-Za-z0-9]+\.js/.test(s));
  const text = await (await fetch(reactBundle)).text();
  const ctx = (term, len = 200) => {
    const i = text.indexOf(term);
    return i < 0 ? null : text.slice(Math.max(0, i - len), i + term.length + len);
  };
  return {
    bundleSize: text.length,
    ctx_topbar_windows: ctx('topbar-windows'),
    ctx_isWindows_regex: ctx('win32|win64'),
    ctx_desktopTopBar: ctx('desktopTopBar'),
    ctx_windowControlsOverlay: ctx('windowControlsOverlay'),
  };
})();
```

Check the regex pattern, the gate variable names and any new condition.
The shim probably needs an update if any of them moved.

### Pitfalls

- DOM probes for `[class*="topbar" i]` or `header[role="banner"]` do not
  find the topbar. Search by `data-testid="topbar-windows-menu"` first.
- A relative `require('./wco-shim.js')` from the sandboxed preload
  **aborts the entire preload**, because sandboxed preloads can only
  require an allowlist (`electron`, `ipcRenderer`, `contextBridge`,
  `webFrame`, ...). The shim must be inlined.
- `webFrame.executeJavaScript` may run before `document.documentElement`
  exists; defer DOM reads to `DOMContentLoaded`.

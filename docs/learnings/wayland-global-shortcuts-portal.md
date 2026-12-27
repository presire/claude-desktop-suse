[< Back to learnings](./)

# Wayland global shortcuts via the XDG GlobalShortcuts portal

Quick Entry's global hotkey (`Ctrl+Alt+Space`) is focus-bound on modern
GNOME Wayland when the app runs on XWayland. The native-Wayland path
routes it through the XDG GlobalShortcuts portal and is opt-in on GNOME
via `CLAUDE_USE_WAYLAND=1`. The portal also needs an installed
`<app-id>.desktop`: the RPM ships it and the AppImage launcher writes a
hidden one ([§ The desktop-id gate](#the-desktop-id-gate)). Neither has
been tested on an openSUSE GNOME 50 session.

## The problem (#404)

Upstream registers the hotkey with a raw `globalShortcut.register()` and
has no portal fallback. On X11 that is an X11 key grab, so the launcher
defaults every Wayland session to XWayland (`--ozone-platform=x11`).
mutter (GNOME ≥ 49) no longer honors XWayland-side global key grabs, so
there the grab fires only when the Claude window already has focus. The
symptom can be intermittent.

## The launcher behavior

On the native Wayland ozone platform, Chromium's `GlobalShortcutsPortal`
feature routes `globalShortcut.register()` through the
`org.freedesktop.portal.GlobalShortcuts` D-Bus interface.
`build_electron_args` adds the feature there.

`detect_display_backend` auto-forces native Wayland only on Niri (which
has no XWayland). GNOME is not auto-flipped: moving its default session
off mature XWayland is a rendering / IME / HiDPI / fractional-scaling
risk. KDE, Sway and Hyprland also stay on XWayland by default.

## Two traps that bite

- **`GlobalShortcutsPortal` is inert under XWayland.** The flag and
  `--ozone-platform=wayland` are a package deal.
- **Chromium honors only the last `--enable-features=` switch.**
  `build_electron_args` can need two features (`WindowControlsOverlay`
  for hidden titlebars, `GlobalShortcutsPortal` for native Wayland), so it
  collects them and emits one comma-joined switch.

## Portal requirements

xdg-desktop-portal ≥ 1.20 expects non-sandboxed apps to call
`org.freedesktop.host.portal.Registry.Register(app_id)`, and ≥ 1.21
rejects GlobalShortcuts `CreateSession` with an empty app id. Chromium
made that call reliably only from Chromium 152 / Electron 44
([electron/electron#51875](https://github.com/electron/electron/issues/51875),
[crbug 520262204](https://issues.chromium.org/issues/520262204)); this
build installs Electron 45 ([D-004](../DECISIONS.md)). On GNOME ≤ 49 the
portal derives the id from the systemd scope, so no registration is
needed.

## The desktop-id gate

xdg-desktop-portal ≥ 1.20 resolves the id through `GDesktopAppInfo` and
accepts it only when `<id>.desktop` is installed in a data dir it sees
([claude-desktop-debian#805](https://github.com/aaddrick/claude-desktop-debian/issues/805)).
Without it, `Register` fails with `App info not found`, `CreateSession`
fails with `An app id is required`, and the shortcut is never bound.
`gdbus call … org.freedesktop.host.portal.Registry.Register <id> '{}'`
reproduces this without the app.

The id is the asar `desktopName` minus `.desktop`, which
`scripts/patches/app-asar.sh` sets per format; the launcher must pass the
same id.

| Format | `desktopName` | Registered app id | Installed entry |
|---|---|---|---|
| RPM | `claude-desktop.desktop` | `claude-desktop` | `/usr/share/applications/claude-desktop.desktop` |
| AppImage | `io.github.presire.claude-desktop-suse.desktop` | `io.github.presire.claude-desktop-suse` | none until the launcher writes one |

The RPM id has no dot (the name is kept for KDE Plasma window grouping,
#562); whether GNOME 50's backend accepts it is untested.

`ensure_portal_app_id_entry` (`scripts/launcher-common.sh`) runs after
`detect_display_backend` in both launchers and:

- writes `$XDG_DATA_HOME/applications/<id>.desktop` (`NoDisplay=true`,
  `Exec=<launcher> %u`, `MimeType=x-scheme-handler/claude;`, marker
  `X-Claude-Desktop-Suse-Portal-Alias=true`) only on native Wayland and
  only when no `<id>.desktop` exists in `XDG_DATA_DIRS`. On the RPM the
  system entry exists, so nothing is written;
- keeps an existing marked entry current on any backend. The app calls
  `setAsDefaultProtocolClient('claude')` on every start, which points
  `x-scheme-handler/claude` at `<id>.desktop` in
  `~/.config/mimeapps.list`, so the entry stays the `claude://` handler.
  Without `%u`, GIO launches drop the URL and sign-in never finishes
  (upstream #916); check with `gio mime x-scheme-handler/claude`, not
  `xdg-mime query default`;
- deletes its own marked entry once a system entry for the id appears, so
  it stops shadowing it;
- leaves any other entry in place and logs `Left portal app-id entry … in
  place`.

## Side effect: the Secret portal `app_id` (#913)

Chromium calls `Registry.Register` on every launch, XWayland included, and
`os_crypt` then calls `org.freedesktop.portal.Secret.RetrieveSecret` on
the same connection. So the desktop-id gate also decides which key
gnome-keyring hands out (derived from upstream measurements and the
launcher logic, not measured on openSUSE):

| Launch | `<id>.desktop` | Secret portal `app_id` |
|---|---|---|
| RPM, any backend | system entry | `claude-desktop` |
| AppImage, XWayland, never on native Wayland | absent | `""` |
| AppImage, after a native-Wayland launch (any backend) | written alias | `io.github.presire.claude-desktop-suse` |

Each value gets its own keyring item with a different random secret; the
empty one is shared by every unregistered host app. The RPM and the
AppImage share `~/.config/Claude` but register different ids.

Upstream measured the switch as harmless on Electron 44.4.3: cookies and
`safeStorage` still use the libsecret `Claude Safe Storage` key (`v11`
cookies), not the portal key.

**Re-check on Electron bumps.** If Chromium starts encrypting with the
portal key (`v12` cookies), an `app_id` change costs one re-login. With
the app closed, this printing only `v11` means the portal key is still
unused:

```bash
sqlite3 ~/.config/Claude/Cookies "SELECT DISTINCT substr(encrypted_value, 1, 3) FROM cookies"
```

## First-run UX and escape hatch

GNOME shows a **one-time permission dialog** the first time the shortcut
is registered. A dismissed or denied dialog persists in the permission
store and later `register()` calls fail silently;
`flatpak permission-reset <app-id>` should bring the dialog back
(untested here).

`CLAUDE_USE_WAYLAND` is tri-state: `1` forces native Wayland, `0` forces
XWayland (skipping auto-detect), unset auto-detects. `0` is the escape
hatch for a native-Wayland rendering regression.

## wlroots caveat (Niri / Sway / Hyprland)

`xdg-desktop-portal-wlr` has no GlobalShortcuts implementation, so the
flag is harmless but useless there; on Niri `BindShortcuts` fails with
`error code 5`.

## Tests

- `tests/launcher-common.bats` — `detect_display_backend`,
  `build_electron_args` native-Wayland cases and
  `ensure_portal_app_id_entry`.
- `tests/packaging-launchers.bats` — both launchers make every pre-launch
  call, including this one, once and before Electron starts. No test pins
  the id against `desktopName`.

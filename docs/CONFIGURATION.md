[< Back to README](../README.md)

# Configuration

## MCP Configuration

Model Context Protocol settings are stored in:
```
~/.config/Claude/claude_desktop_config.json
```

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `CLAUDE_USE_WAYLAND` | unset (auto-detect) | Tri-state: `1` forces native Wayland (Quick Entry hotkey routed via XDG GlobalShortcuts portal), `0` forces XWayland, unset auto-detects. See [Wayland Support](#wayland-support) below. |
| `CLAUDE_MENU_BAR` | unset (`auto`) | Controls menu bar behavior: `auto` (hidden, Alt toggles on keyup only), `visible` / `1` (always shown), `hidden` / `0` (always hidden, Alt disabled). See [Menu Bar](#menu-bar) below. |
| `CLAUDE_TITLEBAR_STYLE` | unset (`hybrid`) | Controls window decoration style: `hybrid` (system frame + in-app topbar), `native` (system frame, no in-app topbar), `hidden` (frameless WCO — broken on X11, kept for diagnostics). See [Titlebar Style](#titlebar-style) below. |
| `COWORK_VM_BACKEND` | unset (auto-detect) | Force a specific Cowork isolation backend: `kvm` (full VM), `bwrap` (bubblewrap namespace sandbox), or `host` (no isolation). See [Cowork Backend](#cowork-backend) below. |
| `CLAUDE_DISABLE_GPU` | unset (auto) | `1` passes `--disable-gpu` (software rendering through SwiftShader; the software rasterizer stays enabled so the window still paints). Unset: the launcher adds `--disable-gpu` automatically after a GPU FATAL is detected in the launcher log (#583) and on XRDP sessions. `0` suppresses both automatic triggers. |
| `CLAUDE_FORCE_SANDBOX` | unset | Set to `1` to keep the Chromium sandbox enabled where the launcher would otherwise pass `--no-sandbox`: RPM on Wayland, and the AppImage when unprivileged user namespaces are unavailable. The AppImage cannot use the setuid `chrome-sandbox` helper (nosuid FUSE mount) and relies on the user-namespace sandbox; the launcher probes namespace creation and adds `--no-sandbox` only when that probe fails. `--doctor` reports whether the sandbox is engaged at runtime. |
| `CLAUDE_PASSWORD_STORE` | unset (auto-detect) | Override Chromium's `--password-store` backend. When unset, the launcher probes D-Bus for `kwallet6` (KDE Plasma 6) or `gnome-libsecret` (GNOME Keyring) and selects the working keyring automatically. The probe uses `dbus-send`, or `busctl` / `gdbus` when it is missing. A host without `dbus-send` used to fall back to `basic` and now uses the keyring: data stored before stays readable, but data stored afterwards needs the keyring, so an older package or a start without the session bus cannot read it and may ask you to sign in again. A locked keyring may ask to be unlocked at start. Fixes session persistence on desktops where Electron's `safeStorage` reports encryption unavailable (#593). |
| `CLAUDE_QUIT_ON_CLOSE` | unset | Set to `1` to make window close actively quit the app via `app.quit()` instead of hiding to tray. Rides upstream's own quit-in-progress guard. |
| `CLAUDE_KEEP_AWAKE` | unset | Set to `0` to suppress the `powerSaveBlocker` sleep inhibitor that upstream holds indefinitely on Linux (no lifecycle management). Useful on laptops where Claude Desktop prevents sleep. |
| `CLAUDE_GTK_IM_MODULE` | unset | Override `GTK_IM_MODULE` for Electron only. Useful when IBus integration breaks input (#549). |
| `CLAUDE_TRAY_USE_DARK_ICON` | unset (auto on Cinnamon) | `1` = use upstream's light `TrayIconLinux-Dark.png` (for dark panels); `0` = force the black `TrayIconLinux.png` (not honored on a post-failure tray rebuild). Unset lets the launcher auto-detect Cinnamon dark-panel themes. See [Tray Icon](#tray-icon-claude_tray_use_dark_icon) below. |

### Persistent Launcher Environment

GUI launches can read the supported launcher variables from:

```text
${XDG_CONFIG_HOME:-$HOME/.config}/claude-desktop-suse/environment
```

Use one `KEY=value` entry per line. Blank lines and lines beginning with `#` are ignored; values already present in the environment take precedence, and keys outside the launcher allowlist are ignored. The supported keys are `CLAUDE_USE_WAYLAND`, `CLAUDE_PASSWORD_STORE`, `CLAUDE_GTK_IM_MODULE`, `CLAUDE_DISABLE_GPU`, `CLAUDE_TITLEBAR_STYLE`, `CLAUDE_MENU_BAR`, `CLAUDE_KEEP_AWAKE`, `CLAUDE_FORCE_SANDBOX`, `CLAUDE_TRAY_USE_DARK_ICON`, and `COWORK_VM_BACKEND`.

Each applied key is recorded in the launcher log as `Config: KEY=value (from <file>)`, and each ignored key as `Config: ignoring unrecognized key 'KEY' in <file>`, so a misspelled key is visible. `claude-desktop --doctor` reads the same file, so its checks see the settings a GUI launch uses.

```text
# Persistent launcher settings
CLAUDE_TITLEBAR_STYLE=native
CLAUDE_MENU_BAR=visible
```

### Wayland Support

By default, Claude Desktop uses X11 mode (via XWayland) on Wayland sessions to ensure the global hotkey (Ctrl+Alt+Space) works through a standard X11 key grab. If you prefer native Wayland rendering:

```bash
# One-time launch
CLAUDE_USE_WAYLAND=1 claude-desktop

# Or add to your environment permanently
export CLAUDE_USE_WAYLAND=1
```

With `CLAUDE_USE_WAYLAND=1`, the Quick Entry hotkey is routed through the XDG GlobalShortcuts portal instead of an X11 grab, so it works on native Wayland compositors whose portal implements GlobalShortcuts (KDE Plasma Wayland). The Gtk/wlroots portals on Sway and Hyprland do not, so the hotkey stays unavailable there. The GNOME path depends on the compositor and portal version: the Electron-side gap reported as electron/electron#51875 on GNOME 50 was fixed in Electron 44 (this build ships Electron 45), but the portal also refuses app ids without an installed `<id>.desktop` (see the note below), and the combination has not been retested on an openSUSE GNOME 50 session. The default therefore stays XWayland; `CLAUDE_USE_WAYLAND=1` is the opt-in.

**`CLAUDE_USE_WAYLAND` is tri-state:**

- `1` — force native Wayland (portal-routed Quick Entry, native IME, `GDK_BACKEND=wayland` exported to fix XWayland blur on HiDPI)
- `0` — force XWayland (X11 key grab, classic Electron behavior)
- unset — auto-detect (XWayland by default for the safest rendering/IME path)

**Note:** xdg-desktop-portal ≥ 1.20 (GNOME 50 and newer KDE) only serves apps that register an app id through the host `Registry.Register` call, and refuses ids without an installed `<id>.desktop`. The build ships Electron 45; since Electron 44 it registers the asar `desktopName` minus `.desktop` (electron/electron#51875): `claude-desktop` for the RPM (covered by `/usr/share/applications/claude-desktop.desktop`) and `io.github.presire.claude-desktop-suse` for the AppImage. On native Wayland the AppImage launcher writes a hidden alias `~/.local/share/applications/io.github.presire.claude-desktop-suse.desktop` (`NoDisplay=true`, Exec pointing at the AppImage, `x-scheme-handler/claude`). An alias the launcher wrote is kept current on later starts, removed again once a system entry with the same id exists, and a file the launcher did not write is never touched.


### Menu Bar

By default, the menu bar is hidden but can be toggled with the Alt key (`auto` mode). On KDE Plasma and other DEs where Alt is heavily used, this can cause layout shifts. Use `CLAUDE_MENU_BAR` to control the behavior:

| Value | Menu visible | Alt toggles | Use case |
|-------|-------------|-------------|----------|
| unset / `auto` | No | Yes | Default — hidden, Alt toggles |
| `visible` / `1` / `true` / `yes` / `on` | Yes | No | Stable layout, no shift on Alt |
| `hidden` / `0` / `false` / `no` / `off` | No | No | Menu fully disabled, Alt free |

```bash
# Always show the menu bar (no layout shift on Alt)
CLAUDE_MENU_BAR=visible claude-desktop

# Or add to your environment permanently
export CLAUDE_MENU_BAR=visible
```

### Titlebar Style

Claude Desktop's web UI includes a custom topbar (hamburger menu, sidebar toggle, search, back/forward, Cowork ghost). On Windows / macOS the bundle gates rendering on `display-mode: window-controls-overlay`; on Linux a shim convinces the bundle to render anyway. Use `CLAUDE_TITLEBAR_STYLE` to choose the layout:

| Value | Frame | In-app topbar | Window controls drawn by | Notes |
|-------|-------|--------------|--------------------------|-------|
| unset / `hybrid` | system | Yes | Desktop environment | **Default.** Stacked layout — DE-drawn titlebar on top, in-app topbar below. Topbar buttons clickable. |
| `native` | system | No | Desktop environment | When the stacked layout looks wrong on your DE, or you don't need the in-app topbar. |
| `hidden` | frameless | Yes | Chromium (WCO region) | Matches Windows / macOS upstream config. **Broken on Linux X11** — topbar buttons unresponsive due to a Chromium-level implicit drag region for `frame:false` windows. Kept for diagnostic / Wayland investigation. |

```bash
# Switch to the bare native experience (no in-app topbar)
CLAUDE_TITLEBAR_STYLE=native claude-desktop

# Or add to your environment permanently
export CLAUDE_TITLEBAR_STYLE=native
```

Run `claude-desktop --doctor` to confirm the resolved titlebar style. The doctor output also flags `hidden` mode as broken on Linux and unrecognized values as fallbacks to `hybrid`.

### Tray Icon (CLAUDE_TRAY_USE_DARK_ICON)

Upstream ships two Linux tray PNGs and picks between them from the GTK dark-mode state plus a GNOME check, so on Cinnamon a dark panel paired with a light GTK colour scheme gets the black `TrayIconLinux.png`. When the variable is unset, the launcher reads `org.cinnamon.theme name` through `gsettings` on Cinnamon sessions and sets `CLAUDE_TRAY_USE_DARK_ICON=1` when the theme name contains `dark` (for example `Mint-Y-Dark-Aqua`). The build's `patch_tray_icon_env_override` asar patch threads the value into upstream's own selector:

| Value | Icon |
|-------|------|
| `1` | `TrayIconLinux-Dark.png` (white glyph, dark panels) |
| `0` | `TrayIconLinux.png` (black glyph), overriding upstream's GNOME / dark-scheme choice |
| unset | Upstream's choice, or `1` from the Cinnamon auto-detect |

`0` has one exception: when the app rebuilds the tray after a failed tray creation, upstream's retry forces `TrayIconLinux-Dark.png` until the next launch. Any other non-empty value is ignored by the app but still disables the auto-detect; the launcher logs this and `--doctor` warns about it. `--doctor` reports which mode is in effect. Unlike `--dark`, which swaps icon files at build time, this variable selects at runtime.

## Cowork Backend

Cowork mode auto-detects the best available isolation backend:

| Priority | Backend | Isolation | Detection |
|----------|---------|-----------|-----------|
| 1 | bubblewrap | Namespace sandbox | `bwrap` installed and functional |
| 2 | KVM | Full QEMU/KVM VM | `/dev/kvm` (r/w) + `qemu-system-x86_64` + `/dev/vhost-vsock`; also needs `virtiofsd` and VM images to start |
| 3 | host | None (direct execution) | Always available |

To override auto-detection:

```bash
# Force bubblewrap (recommended if KVM times out)
COWORK_VM_BACKEND=bwrap claude-desktop

# Force host mode (no isolation)
COWORK_VM_BACKEND=host claude-desktop

# Make permanent via desktop entry override
mkdir -p ~/.local/share/applications/
cat > ~/.local/share/applications/claude-desktop.desktop << 'EOF'
[Desktop Entry]
Name=Claude
Exec=env COWORK_VM_BACKEND=bwrap /usr/bin/claude-desktop %u
Icon=claude-desktop
Type=Application
Terminal=false
Categories=Office;Utility;
MimeType=x-scheme-handler/claude;
StartupWMClass=claude-desktop
EOF
```

Run `claude-desktop --doctor` to see which backend is selected and which dependencies are available.

## Cowork Sandbox Mounts

When using Cowork mode with the BubbleWrap (bwrap) backend, you can customize
the sandbox mount points via `~/.config/Claude/claude_desktop_linux_config.json`
(a dedicated config for the Linux port, separate from the official
`claude_desktop_config.json`):

```json
{
  "preferences": {
    "coworkBwrapMounts": {
      "additionalROBinds": ["/opt/my-tools", "/nix/store"],
      "additionalBinds": ["/home/user/shared-data"],
      "disabledDefaultBinds": ["/etc"]
    }
  }
}
```

| Key | Type | Description |
|-----|------|-------------|
| `additionalROBinds` | `(string \| {src, dst})[]` | Extra paths mounted read-only inside the sandbox. Accepts any absolute path except `/`, `/proc`, `/dev`, `/sys`. |
| `additionalBinds` | `(string \| {src, dst})[]` | Extra paths mounted read-write inside the sandbox. **`src` is restricted to paths under `$HOME`** for security; `dst` is unconstrained. |
| `disabledDefaultBinds` | `string[]` | Default mounts to skip. Cannot disable critical mounts (`/`, `/dev`, `/proc`). Use with caution: disabling `/usr` or `/etc` may break tools inside the sandbox. |

### Distinct host/sandbox paths (`{src, dst}` form)

By default a string entry like `"/opt/tools"` mounts the host path at the
*same* path inside the sandbox. To map a host directory to a different path
inside the sandbox, use the object form `{ "src": "...", "dst": "..." }`.

The most common use case is making `/tmp` persistent across Bash tool calls.
Each Bash invocation spawns a fresh `bwrap` with `--tmpfs /tmp` and
`--die-with-parent`, so the default `/tmp` is wiped between calls. Mapping a
host cache directory onto `/tmp` keeps state across calls without exposing the
host's real `/tmp`:

```json
{
  "preferences": {
    "coworkBwrapMounts": {
      "additionalBinds": [
        { "src": "/home/user/.cache/claude-tmp", "dst": "/tmp" }
      ],
      "disabledDefaultBinds": ["/tmp"]
    }
  }
}
```

`disabledDefaultBinds: ["/tmp"]` is required to remove the default
`--tmpfs /tmp` so the bind takes effect.

The string and object forms can be mixed freely in the same array.

> **Caution:** Mapping `dst` onto a default RO mount (`/usr`, `/etc`, `/bin`,
> `/sbin`, `/lib`, `/lib64`) silently replaces it inside the sandbox; you
> almost never want this, and `--doctor` will warn if you do.

### Security notes

- Paths `/`, `/proc`, `/dev`, `/sys` (and their subpaths) are always rejected
  for both `src` and `dst`
- For read-write mounts (`additionalBinds`), `src` must be under your home
  directory. `dst` has no `$HOME` constraint — that is the entire purpose of
  the object form (e.g. mapping onto `/tmp`)
- The core sandbox structure (`--tmpfs /`, `--unshare-pid`, `--die-with-parent`,
  `--new-session`) cannot be modified
- Mount order is enforced: user mounts cannot override security-critical
  read-only mounts
- Paths containing `..` segments are rejected. Symlinks are resolved the way
  the kernel will resolve them before the forbidden-path and `$HOME` checks,
  so a link under `$HOME` that points at `/etc` is rejected for read-write
  mounts
- The daemon never creates missing host directories outside `$HOME`; such a
  mount is skipped and logged instead

### Folders connected in the app

Folders you connect in the Cowork UI need no entry in this file. The bwrap,
host and KVM backends treat them the same way:

- A folder under `$HOME` is used at its own path.
- A folder outside `$HOME` (for example `/mnt/data/project`) is used at its own
  path when it already exists as a directory. A missing one is refused, never
  created, and never replaced by a path under `$HOME`.
- `/`, `/proc`, `/dev`, `/sys`, paths with `..` segments, and symlinks that lead
  to any of these are refused.

Access outside `$HOME` still follows the file permissions of your user account.

With the KVM backend, the VM receives the host's `/` as one shared directory,
like Anthropic's own Linux build, and a session sees only the folders connected
to it. That limit is enforced inside the VM: code that gains root there could
reach every file your user account can. Use bwrap if you do not want that.

### Applying changes

The daemon reads the configuration at startup. After editing the config file,
restart the daemon:

```bash
pkill -f cowork-vm-service
```

The daemon will be automatically relaunched on the next Cowork session.

### Diagnostics

Run `claude-desktop --doctor` to see your custom mount configuration and any
warnings about potentially dangerous settings.

## File Manager Integration

Claude Desktop can add "Send to Claude" actions to Nautilus and "Open in
Claude Code" / "Send to Claude" actions to Dolphin's context menu. The SUSE
build enables Anthropic's Linux file-manager entry generator, which upstream
leaves disabled on Linux. The app owns these files and marks them with
`X-Claude-Generated=true`.

The build patches Anthropic's generator so the values it writes are already
valid on Linux: `Exec=` uses the two-level escaping required by the Desktop
Entry specification, and `TryExec=` is string-escaped separately. Paths
containing quotes, dollar signs, backslashes, or tabs therefore parse
correctly the first time, without waiting for a launcher repair pass.

Build-only Acorn parsing establishes the actual function and array-entry
boundaries before anchored replacements run. Comments and string contents
cannot stand in for executable functions or an applied helper. Decoded
percent arguments and Desktop Entry keys must be unambiguous; unknown or
partly applied forms stop the build without writing the chunk. The complete
input and output are parsed even when the build host's Node cannot compile
the bundle's `using` declarations. Reapplying the patch preserves its bytes.

The launcher still repairs generated entries as a backstop on every start and
again after Electron exits, because the app rewrites them with its raw
`process.execPath`:

- **RPM:** `<prefix>/claude-desktop/node_modules/electron/dist/electron`
  is rewritten to `/usr/bin/claude-desktop` (or the configured launcher).
- **AppImage:** `/tmp/.mount_*/usr/lib/node_modules/electron/dist/electron`
  is rewritten to the persistent `$APPIMAGE` path.

Ownership is resolved from the installation tree next to
`launcher-common.sh`, not from a fixed `/usr/lib` path. An entry whose target
still exists is repaired only when it belongs to this installation's tree, so
an RPM installed with `--prefix /usr/lib64` is handled correctly and another
live RPM or AppImage installation is left untouched. Entries whose target no
longer exists (removed RPM, unmounted AppImage) are repaired regardless of
origin. A "Send to Claude" service menu keeps pointing at its
Nautilus script; the launcher repairs that script's launcher path instead of
replacing the script reference. Only files
carrying the marker are modified. Other files in
`~/.local/share/nautilus/scripts`, `~/.local/share/kio/servicemenus`, and
`~/.local/share/kservices5/ServiceMenus` are never touched. Repairs are
logged as `Healed file-manager entry ... (FM-1)`.

When a service menu exists, the launcher installs the icon named by that
menu's `Icon=` entry (normally `electron.png`) under
`~/.local/share/icons/hicolor/256x256/apps/`. An icon already provided by
the user is kept. The launcher removes its own copy once a system icon with
the same name appears.

`claude-desktop --doctor` reports the generated entries and warns when a
launcher target or SendTo Nautilus script is missing, an entry cannot be
parsed, or the menu icon is not installed in either the user or system
theme.

## Organization Plugins

Claude Desktop 18.35363.2 and later read organization-managed plugins
(org-plugins marketplace) on Linux from:

```
/etc/claude-desktop/org-plugins
```

Upstream ships this Linux path itself, so the SUSE build no longer patches
it. Builds based on 7.37095.0 and earlier injected `/etc/claude/org-plugins`
instead; that directory is **no longer read**. The RPM does not own either
directory and does not move existing files. If the new directory does not
exist yet, administrators who used the old location must move it once:

```bash
sudo mkdir -p /etc/claude-desktop
sudo mv /etc/claude/org-plugins /etc/claude-desktop/org-plugins
```

If both directories already exist, do not `mv` the directory: `mv` would
place the old directory inside the new one
(`/etc/claude-desktop/org-plugins/org-plugins`) and the plugins would still
not load. Copy the contents without overwriting entries that are already
present instead, then remove the old directory once the plugins load:

```bash
sudo cp -an -- /etc/claude/org-plugins/. /etc/claude-desktop/org-plugins/
```

`claude-desktop --doctor` compares everything inside the old directory
(including subfolders, dotfiles and dangling symlinks) with the new directory:

- If only the old directory exists, it prints a `[WARN]` with the move
  command.
- If both exist and something is missing from the new directory, it prints a
  `[WARN]` naming only those paths and the non-overwriting `cp -an` command.
- If a path exists on both sides with different content, it prints a `[WARN]`
  naming it and a `diff -r` command. `cp -an` does not replace these: decide
  which version to keep.
- If everything in the old directory exists unchanged in the new one (or the
  old directory is empty), it reports that the old directory can be removed.
- If any part of the old directory cannot be read or compared, it prints a
  `[WARN]` instead of calling it removable.

These warnings do not count as a doctor failure.

The Windows bundle also mentions `/etc/claude-desktop/managed-settings.json`,
but in the Windows build the managed-settings source is fixed at build time
to the Windows registry. The SUSE package is built from that bundle, so do
not rely on that file for policy on SUSE.

## Build Options

### Dark-mode Tray Icons (`--dark`)

By default, the tray icon is selected at runtime based on your desktop theme (`nativeTheme.shouldUseDarkColors`). If automatic detection does not work correctly for your environment, you can bake dark-mode icons (white, for dark panels) into the build:

```bash
./build.sh --dark
```

This replaces `TrayIconTemplate.png` (and `@2x`, `@3x` variants) with their `TrayIconTemplate-Dark.png` counterparts at build time, so the tray icon is always visible on dark system panels regardless of runtime theme detection.

To pick the glyph at runtime without rebuilding, use [`CLAUDE_TRAY_USE_DARK_ICON`](#tray-icon-claude_tray_use_dark_icon) instead.

## Application Logs

Runtime logs are available at:
```
~/.cache/claude-desktop-suse/launcher.log
```

Electron's stdout/stderr pass through a filter before reaching the log:
consecutive identical lines are collapsed into
`[launcher] last line repeated N more times`, and a single session stops
writing after `ELECTRON_LOG_CAP_BYTES` bytes (default 20 MiB) with a
`[launcher] output cap ... reached` marker, so a renderer stuck in an error
loop cannot fill the disk. The launcher's own lines are not capped.

Sign-in and email magic links carry tokens in the URL, so the launcher hides
the query and fragment of every `claude://` URL it logs (matched without
regard to case, GHSA-v8w2-684j-rjqh): `claude://claude.ai/magic-link?anon_id=…#…`
is recorded as `claude://claude.ai/magic-link?<redacted>`, while the scheme,
host and path stay readable. The Cowork daemon log
(`~/.config/Claude/logs/cowork_vm_daemon.log`, request lines only with
`COWORK_VM_DEBUG=1` or `CLAUDE_LINUX_DEBUG=1`) likewise writes
`[redacted]` for request parameters whose key names a credential (`token`,
`oauthToken`, `apiKey`, `password`, `secret`, `authorization`, `cookie`, …)
and omits the `env` block. Logs written by older builds are not rewritten;
delete them if they may contain such links.

> **Note:** Quit Claude Desktop (tray menu, **Quit**) before hand-editing
> `~/.config/Claude/claude_desktop_config.json`. The running app rewrites the
> file from its in-memory state, so edits made while it runs can be lost. The
> launcher keeps rotated backups of it in
> `~/.cache/claude-desktop-suse/config-backups/`.

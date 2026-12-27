[< Back to README](../README.md)

# Decision Log

This log captures direction-level decisions that shape what this project does and — just as importantly — what it explicitly does not do. Each entry records the decision, the rationale at the time it was made, and the trade-offs accepted.

Decisions are not deleted. If a decision is revisited, the entry is marked `Superseded` and a new entry links back to it. This preserves the reasoning so future contributors don't have to relitigate settled questions without context.

**Format.** Each decision has a stable ID (`D-NNN`), a status, a decision date, an owner, and a short list of affected stakeholders. Decisions do not need to be long — they need to be clear about what was chosen and what was refused.

**Adding a new decision.** Append a new H2 section with the next `D-NNN` ID, add a row to the index, and keep the entry tightly scoped to one direction call. If a decision touches multiple areas, split it.

**Revisiting a decision.** Open an issue that cites the decision ID and describes what's materially changed since the original call. Don't open a PR that violates a recorded decision without first getting the decision reopened.

## Index

| ID | Date | Status | Title |
| --- | --- | --- | --- |
| [D-001](#d-001--auto-update-stays-in-the-package-manager-lane) | 2026-05-10 | Accepted | Auto-update stays in the package-manager lane |
| [D-002](#d-002--scope-limited-to-opensusesle-on-rpm-and-appimage) | 2026-05-10 | Accepted | Scope limited to openSUSE/SLE on RPM and AppImage |
| [D-003](#d-003--electron-zip-extraction-uses-the-electron-maintained-hardened-extractor) | 2026-09-17 | Accepted | Electron zip extraction uses the Electron-maintained hardened extractor |
| [D-004](#d-004--the-build-tracks-the-electron-major-shipped-in-the-windows-nupkg) | 2026-10-14 | Accepted | The build tracks the Electron major shipped in the Windows nupkg |
| [D-005](#d-005--builds-default-to-a-verified-claude-release) | 2026-10-14 | Accepted | Builds default to a verified Claude release |
| [D-006](#d-006--patches-that-change-nothing-fail-the-build) | 2026-10-23 | Accepted | Patches that change nothing fail the build |
| [D-007](#d-007--debian-features-are-ported-only-when-the-windows-bundle-needs-them) | 2026-11-15 | Accepted | Debian features are ported only when the Windows bundle needs them |

---

## D-001 — Auto-update stays in the package-manager lane

- **Status:** Accepted
- **Decided:** 2026-05-10
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM; AppImage users; external contributors proposing auto-update features

### Context

This decision is inherited (with adaptations) from the upstream `claude-desktop-debian` project's [D-001](https://github.com/aaddrick/claude-desktop-debian/blob/main/docs/DECISIONS.md). The reasoning applies equally to the SUSE fork.

A contributor submitted a proposal that added nightly cron-driven update scripts covering both Claude Desktop (rebuild-and-reinstall from source) and the Claude Code CLI (via `claude update`). The same PR contained an unrelated fix for GPU compositing on XRDP sessions. The XRDP portion was salvaged and merged. This entry records why the auto-update portion was declined at the direction level.

### Decision

**This project does not ship an in-tree auto-updater.** Updates are delivered exclusively through:

1. The user's **zypper** workflow on openSUSE/SLE (when installing the published `.rpm`)
2. **AppImageUpdate / embedded zsync info** as the sanctioned direction if and when AppImage auto-update is prioritized

No cron-driven, systemd-timer-driven, or in-app rebuild-and-reinstall flows will be merged.

### Rationale

- **The platform that matters already has the right answer.** openSUSE / SLE users get updates through `zypper`, the OS's update stack — the thing users configure, audit, and trust. Standing up a parallel path inside this project fragments the experience and duplicates machinery that already works.
- **The DE-neutral answer for AppImage is AppImageUpdate, not a bespoke updater.** A parallel AppImage update path would mean owning process detection, session-aware safety checks, and sudo escalation across every desktop environment, session manager, notification system, and sandboxing model (Flatpak, Snap, Wayland, X11, systemd-inhibit, screen locks). AppImage already has a sanctioned update mechanism; if we ever close that gap, we close it by embedding zsync info in the release artifact.
- **Security surface.** An unattended updater running from cron with broad `zypper install` privileges in a user's git clone is a large ambient capability for the project to own. RPM `%post` scripts mean that `NOPASSWD: /usr/bin/zypper install *` is effectively passwordless root for anyone who can place a file on disk — a surface that does not exist when the user runs `zypper up` through the OS's package manager directly.
- **Upstream parity.** The Windows and Mac builds of Claude Desktop do not auto-update via cron. They use platform-native mechanisms. A Linux-specific cron updater would make this project's update behavior diverge from the expectations users carry in from the upstream product.
- **Maintenance tail.** Every session manager, notification system, sandboxing runtime, and "is the user actively using the app" heuristic becomes this project's problem to keep working across distros, indefinitely. The blast radius of a broken updater is "the app stops working cleanly for a fraction of users until they figure out how to intervene" — and we would own that 24/7.

### Consequences

- **Accepted trade-off.** AppImage users have no first-party auto-update path. Their options are: re-download the AppImage manually, use Gear Lever, or switch to the RPM package format.
- **Future work.** If AppImage auto-update becomes a priority, the sanctioned path is integrating zsync metadata into the release artifact and documenting `AppImageUpdate` usage — not a new cron script.
- **Contributor guidance.** PRs proposing in-tree auto-update mechanisms should reference this decision and are expected to be declined by default. Requests to reopen should be filed as issues that cite `D-001` and describe what's materially changed.
- **In-place upgrade detection.** The frame-fix wrapper does watch for `app.asar` replacement on disk (typical of `zypper up` on a running app) and surfaces a "click to restart" notification. That is detection, not an update mechanism — `zypper` still drives the actual upgrade.

### Alternatives Considered

- **Cron-driven auto-updater.** Rejected — rationale above.
- **Systemd-timer variant.** Same concerns; the scheduling mechanism is not the hard part.
- **Watch-mode "update when idle" daemon.** Worse on balance — owning an always-on daemon that decides when the user is "idle enough" for an update is a larger maintenance surface than the cron approach and carries the same security footprint.
- **AppImageUpdate / zsync integration.** Accepted as the sanctioned direction if AppImage auto-update is ever prioritized. Not implemented today; recorded here so future contributors know which direction is open.

---

## D-002 — Scope limited to openSUSE/SLE on RPM and AppImage

- **Status:** Accepted
- **Decided:** 2026-05-10
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users; users of other RPM-based distros; contributors

### Context

This fork was created to repackage Claude Desktop for the openSUSE / SLE ecosystem after the upstream `claude-desktop-debian` project diverged toward Debian/Ubuntu specifics (APT repository, AUR package, Nix flake) that don't apply on SUSE.

When porting features from upstream we have to decide which non-SUSE-specific machinery to carry over.

### Decision

**This project's supported output formats are `.rpm` (zypper-installable) and `.AppImage` only.** Specifically excluded:

- `.deb` packaging
- APT repository hosting
- AUR (Arch) packaging
- Nix flake / NixOS module
- Cloudflare Worker / `gh-pages` distribution infrastructure

Imported upstream patches are SUSE-adapted: package-manager hints reference `zypper`, the package-status check uses `rpm -q`, log paths use `claude-desktop-suse`, and the desktop-file naming follows the SUSE convention.

### Rationale

- **Build surface vs. user surface.** Supporting every distribution doubles or triples the maintenance surface for a single-maintainer fork. The upstream project covers Debian/Ubuntu/Fedora/Arch/NixOS; users on those platforms should use upstream.
- **No duplication of upstream effort.** Where the upstream project supports a distro, the right answer is to route users there rather than maintain a second packaging path here.
- **Cleaner patch porting.** Stripping non-SUSE branches out of imported scripts (e.g. `doctor.sh`'s package-manager dispatcher) makes future upstream merges cheaper, not more expensive — the diff is smaller and the SUSE-specific assumptions are explicit.

### Consequences

- **Accepted trade-off.** Fedora/RHEL users on `dnf` are not first-class targets of this fork even though their package format is the same as ours. They can install the `.rpm` manually but the build defaults assume openSUSE/SLE.
- **Imported docs.** Upstream learning docs (`docs/learnings/*.md`) are imported as-is for the patch-engineering content. References to `apt`, `gh-pages`, AUR, Nix etc. inside them are left intact when they're contextual; they're rewritten only when they describe something we actually use (e.g. log paths, build invocations).
- **Tests.** Test fixtures and harnesses are imported when the patch they exercise is also imported.

### Alternatives Considered

- **Mirror upstream's full distro matrix.** Rejected — too large a maintenance surface for a single-maintainer fork; route users to upstream for non-SUSE distros instead.
- **Strip imported docs of all non-SUSE references.** Rejected — many upstream issue numbers and architectural notes are still relevant context. We rewrite only the lines that drive runtime behavior on SUSE.

### References

- Upstream project: <https://github.com/aaddrick/claude-desktop-debian>
- Upstream `D-001` (auto-update): <https://github.com/aaddrick/claude-desktop-debian/blob/main/docs/DECISIONS.md>

---

## D-003 — Electron zip extraction uses the Electron-maintained hardened extractor

- **Status:** Accepted
- **Decided:** 2026-09-17
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors touching `scripts/setup/`

### Context

`setup_electron_asar()` installs `electron@^41` into the build work directory. npm 12 blocks lifecycle scripts by default, so that install no longer runs Electron's own `postinstall` (`node install.js`); `node_modules/electron/dist/` stays empty and the build falls back to `scripts/setup/fetch-electron-binary.js`. That script downloads the release archive with `@electron/get` and must then extract it itself.

The obvious extractor is the npm `extract-zip` package, and the build used to install it explicitly. It is unmaintained — the last release is `2.0.1` from 2020-06-10 — and it carries two advisories with no patched release, so "upgrade" is not available as a remedy: `GHSA-jmr9-qjv8-65gv` / `CVE-2026-56876` (unvalidated symlink target from archive entries) and `GHSA-7pqw-9j4j-h8q3` / `CVE-2026-19693` (arbitrary file write through symlink entries).

### Decision

**`scripts/setup/fetch-electron-binary.js` extracts the Electron archive with `@electron-internal/extract-zip`, pinned exactly to `1.0.5`.** The `extract-zip` dependency is dropped from `scripts/setup/dependencies.sh`.

- `@electron/get` stays — it performs the download and the checksum verification.
- The extractor is pinned by exact version, not a `^` range.
- Extraction always targets a freshly created, empty directory.

### Rationale

- **The threat model matches the use case exactly.** The extractor's `SECURITY.md` puts "extracting checksum-verified Electron distribution archives" in scope, and explicitly excludes untrusted archives and reused destinations pre-seeded with attacker-controlled content. That is how this build uses it, and nothing else.
- **The vulnerable pattern is removed, not merely patched.** The fork resolves symlink targets in a deferred pass with a bounded walk over both the archive and the on-disk tree, and re-checks containment afterwards (fail-closed). It has no published advisories.
- **It is already in the dependency tree.** `electron@41.10.7` depends on it (`^1.0.1`) and its own `install.js` calls the same `extract(zipPath, { dir })` API. Adopting it removes `extract-zip` and its transitive subtree while adding nothing new.
- **The exact pin is deliberate even though `^` is available.** The fork documents its API as internal to the Electron project and warns that the API may change. Pinning stops a future release from silently changing behaviour underneath us; correctness within the pin is backed by the `electron@41` range this project already tracks.
- **It is the extraction path the app's own installer uses.** Staying on the same path as Electron's supported installer keeps the build closer to the supported surface.

### Consequences

- **Do not relax the pin or "modernise" it to `^`.** The `@electron-internal/*` namespace is a fork of a package this decision deliberately rejected; a floating range reintroduces exactly the risk recorded here. Upgrading Electron is the trigger to re-evaluate the pin — not a routine dependency bump.
- **Do not reuse extraction destinations.** The threat model excludes destinations that already contain attacker-controlled entries. Extract into a fresh directory every time, which the build already does.
- **The fork itself would load on Node 20.** The fork declares `engines.node >= 22.12.0` because it is normally `require`d as ESM. The build loads it through a dynamic `import()` resolved with `createRequire(...).resolve()`, which is verified working on Node 20.18.1 and Node 22.23.1. The build now enforces Node 22.12.0 anyway (`NODE_MIN_VERSION` in `scripts/setup/dependencies.sh`, required by `@electron/asar` 4.x), and `setup_nodejs()` downloads Node 22.23.2 on an older host.
- **Accepted trade-off.** A build-time dependency on a package documented as "internal to Electron". The mitigations are the exact pin and the fact that `electron@41` constrains it too.

### Alternatives Considered

- **System `unzip`** (the build already has a cache-only fallback in `scripts/setup/dependencies.sh`). Produces byte-identical output for this archive and adds no npm dependency, but it is not a security improvement: openSUSE ships Info-ZIP `UnZip 6.00 of 20 April 2009`, whose path containment is implicit rather than contractual, which honours `$UNZIP` / `$UNZIPOPT` from the environment, and which returns non-zero on benign warnings that a build script checking exit status must then special-case. The existing fallback also only reads an already-populated `~/.cache/electron`, so it is not a drop-in primary path. Rejected as the primary extractor.
- **Keep `extract-zip` and accept the advisories.** Rejected — our input is a checksum-verified archive, but the extractor is the last component to touch it and neither advisory has a fix.
- **`yauzl`, `unzipper`, `fflate`, `adm-zip`.** Rejected — none of them creates symlinks for the caller, so the traversal-sensitive part would become ours to write and maintain, or (`fflate`) they target in-memory use and do not fit an on-disk extraction.

### References

- Hardened extractor: <https://github.com/electron/extract-zip>
- Unpatched advisories on upstream `extract-zip`: `GHSA-jmr9-qjv8-65gv`, `GHSA-7pqw-9j4j-h8q3`
- Electron's own installer path: `node_modules/electron/install.js` (`extract(zipPath, { dir })`)

---

## D-004 — The build tracks the Electron major shipped in the Windows nupkg

- **Status:** Accepted
- **Decided:** 2026-10-14
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors touching `scripts/setup/` and the launcher

### Context

`setup_electron_asar()` pinned `electron@^41` because `electron@42.0.0` dropped the `postinstall` that populates `node_modules/electron/dist/` (#584). D-003 moved that job to `scripts/setup/fetch-electron-binary.js`, so the original reason for the pin no longer holds. Meanwhile the Windows nupkg moved ahead: `1.44121.4` bundles Electron 42.10.0 and `2.37337.1` bundles Electron 44.7.0 (Chromium 152).

Chromium 152 / Electron 44 registers the app id with the `xdg-desktop-portal` host Registry (`org.freedesktop.host.portal.Registry.Register`). Portal 1.20+ needs that registration for the GlobalShortcuts and Secret portals on native Wayland, and it rejects ids that have no installed `<id>.desktop` file.

### Decision

**The build installs `electron@^45`, the major that the current Windows nupkg ships.** When Anthropic moves the nupkg to a new Electron major, the pin in `scripts/setup/dependencies.sh` moves with it.

- `setup_electron_asar()` compares the major in `node_modules/electron/dist/version` with the pin and reinstalls on mismatch, so `--clean no` never reuses an older Electron.
- The launcher writes a hidden `<desktopName>.desktop` entry under `$XDG_DATA_HOME/applications/` on native Wayland when no system entry with that id exists, so the portal accepts the registration.

### Rationale

- **The app code is built for the Electron it ships with.** Running a newer `app.asar` on an older Electron is the riskier direction; matching the major keeps the main-process APIs the bundle calls available.
- **Portal registration only exists from Electron 44.** Without it, native Wayland sessions cannot use the GlobalShortcuts portal through the registered id.
- **D-003 re-evaluated.** `electron@44.7.2` depends on `@electron/get ^5.0.0` and `@electron-internal/extract-zip ^1.0.1`, exactly like `electron@41.10.7`; `1.0.5` is still the newest release. The exact extractor pin stays.

### Consequences

- **Electron 42–45 breaking changes reviewed for the shims.** Unity APIs (`app.isUnityRunning`, Linux badge count and progress bar), rounded frameless corners, and WCO following the native title-bar layout do not touch `frame-fix-wrapper.js`, `frame-fix-menu.js`, `wco-shim.js` or `claude-native-stub.js`. Electron 45 (sandboxed preload lost the `Buffer`, `setImmediate`, `events`, `timers` and `url` polyfills, `ipcRenderer` is a native `EventEmitter`, `window.open` children are sandboxed, synchronous `safeStorage` is deprecated) needs no shim change either: `scripts/wco-shim.js` only requires `electron`, and `frame-fix-*.js` and `claude-native-stub.js` run in the main process.
- **node-pty is unaffected.** It is built with the host Node through node-gyp against N-API, not against the Electron ABI.
- **A new nupkg major is a manual bump.** The pin is not derived from the nupkg at build time; a mismatch shows up as a review item when a new upstream version is adopted.

## D-005 — Builds default to a verified Claude release

- **Status:** Accepted
- **Decided:** 2026-10-14
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors touching `scripts/setup/`, `scripts/patches/` and `.github/workflows/release.yml`

### Context

Without `--claude-version`, `resolve_latest_url()` used to download whatever Anthropic's `RELEASES` file listed as newest. The patch scripts anchor on strings in the minified bundle, and those strings move between releases: `2.37337.1` arrived with a fatal `--add-dir` anchor miss and six patches that skipped with a warning. An unpinned build therefore either failed or produced a package that was missing fixes.

`RELEASES` lists only the newest release, so its SHA-1 disappears as soon as a release is superseded. A pinned `--claude-version` without `--claude-sha256` then downloaded unverified. CI pinned version and SHA-256 by hand in `release.yml`, separately from local builds.

### Decision

**A build without `--claude-version` downloads `CLAUDE_PINNED_VERSION` and verifies it against the SHA-256 pinned for the target architecture** (`CLAUDE_PINNED_SHA256_AMD64` / `_ARM64` in `scripts/setup/detect-host.sh`).

- `--claude-version latest` keeps the old behavior: the newest `RELEASES` entry, SHA-1 verified, no SHA-256 pin.
- `--claude-version X.Y.Z` uses the pinned SHA-256 only when X.Y.Z is the pin; otherwise only `--claude-sha256` (or a `RELEASES` SHA-1) verifies it.
- `--claude-sha256` always replaces the pinned hash; `--exe` never uses the pin.
- The arm64 feed serves `AnthropicClaude-X.Y.Z-full.nupkg` under `/win32/arm64/`, not an `-arm64-full` name, which returns 404.
- `release.yml` builds the default pin and fails when a tag's `+claudeX.Y.Z` names a different version.

### Rationale

- **Reproducible, verified input.** The same commit always builds from the same verified nupkg, after `RELEASES` has moved on.
- **One pin for local and CI builds.** The version and both SHA-256 values live next to the code that consumes them. The build workflows (`test-artifacts.yml`, `release.yml`) also name the version as `CLAUDE_DESKTOP_VERSION` and pass it with `--claude-version`, so CI never builds anything else; a step fails the job when it differs from `CLAUDE_PINNED_VERSION`, and `tests/claude-version-pin.bats` checks the same. The hashes stay only in `detect-host.sh`.
- **Updates stay a reviewed step.** New releases need patch re-anchoring anyway; adopting one means bumping the version and both hashes after every patch applies cleanly.

### Consequences

- **Upstream fixes arrive only with a pin bump.** Use `--claude-version latest` to try a new release before bumping.
- **A withdrawn nupkg breaks the default build.** Anthropic still serves superseded nupkgs (`1.44121.4`, `2.110.0` checked); if one is withdrawn, the pin has to move.
- **Upstream drift is reported, not applied.** `.github/workflows/check-claude-version.yml` runs daily, compares Anthropic's Windows `RELEASES` feeds (x64 and arm64) with `CLAUDE_PINNED_VERSION`, and opens or updates one issue when a newer release appears; the pin, both SHA-256 values and the workflows' `CLAUDE_DESKTOP_VERSION` still move only through the manual, patch-verified bump above.

### Pin history

- **2026-12-27: `19.39161.7` → `20.3155.1`.** Both Windows nupkgs were downloaded and verified against the official `RELEASES` SHA-1 and size (x64 283,370,939 B, SHA-256 `cec37fc1a0f04aceb1aac0ca12b67e6a170f056ad1718b35850cea5b35736b12`; arm64 270,816,706 B, SHA-256 `81b695b7db97a6c33684864b6ecfbce62ff83419436a8735e84f395f867e19d4`), and both are pinned in `scripts/setup/detect-host.sh`. The bundle reports Electron 45.8.2, inside D-004's `electron@^45`, and still declares node-pty `1.2.0-beta.18`. The x64 and arm64 `.vite/build` trees are identical. Four things forced tree changes. (a) **Cowork Patch 1c-A:** the log `[downloadVM] Download already in progress` is gone. The patch and the `vm-download-blocked-linux` marker now also accept `[downloadVM] The download`, which the new download function contains once. (b) **Cowork Patch 9:** the log `[VM:start] Copying smol-bin.` is gone, and the copy moved into a helper whose result is logged. When the old log is missing, the patch finds the win32 block by its `"copy_smol_bin"` step name and rewrites the result log to `[VM:start] Copying smol-bin.${…}.vhdx to bundle (Linux): …`, which the `smol-bin-linux-copy` marker requires. If that log cannot be produced, the patch inserts nothing and the build fails. (c) **GitHub sidecar guard:** `exports.connectGithubBuiltinMcp` is now an inline `async function(…){…}` instead of a reference to a named function. `scripts/patches/pe-sidecar.sh` accepts exactly one of the two forms. (d) **Native stub:** `scripts/claude-native-stub.js` gained `enumRegistryValuesAsync`, `lockScreen`, `isSpeakerMuted`, `watchPlayingSound` and `getDisplayUuid`. `lockScreen` returns `false`, so the app never believes that the screen was locked. The other values were chosen by reading the callers in the bundle, not by driving the app's UI. The updater audit (D-001) found no new update path. `_PATCH_EFFECT_ALLOWLIST` keeps its nine entries, re-worded for `20.3155.1`. **Verified** in openSUSE Leap 16.1 containers from a copy of the tree: the x86_64 `.rpm` and the amd64 `.AppImage` built with `COWORK_STRICT=1` and `PATCH_STAGE_RERUN=1`, 13 Cowork patches applied, the second patch pass changed nothing, and all 15 markers are present. `tests/test-artifact-rpm.sh` passed 54 and `tests/test-artifact-appimage.sh` passed 50 checks with nothing skipped. The external harness passed 9 of 9 probes with the AppImage on a real X11 desktop. With the RPM installed in a container under Xvfb and openbox it passed 8 and skipped `tray_sni`, because there is no StatusNotifierWatcher. All 1,008 Bats tests ran on the host without a failure; the one that skipped, the offline extractor test, passed separately in the build tree with a cached Electron zip. For arm64 only the patch stage and the markers (15 of 15) were checked; no arm64 package was built or run. Signing in, a Cowork session and native Wayland were not exercised.
- **2026-12-22: `18.35363.2` → `19.39161.7`.** Both Windows nupkgs were downloaded and verified against the official `RELEASES` SHA-1 and size (x64 296,891,379 B, SHA-256 `5b307ea8b5f694ce0bcd0e323b6dbce01af5b709a826f2e7c0538167b733283a`; arm64 284,565,195 B, SHA-256 `023d59757dbb1d7cc325c3228380c082ee0150c0ea4fe202d6453db3166633dc`), and both are pinned in `scripts/setup/detect-host.sh`. The bundle reports Electron 45.7.0, inside D-004's `electron@^45`. The main entry is still `.vite/build/launcher.js`, and the x64 and arm64 `.vite/build` trees are identical. Of the 23 patch functions, 20 applied unchanged. Five things forced tree changes. (a) **Quick Entry:** the functions are no longer module getters. They are registered as `mWa({…,requestQuickWindowDismissWithPayload:vYl,showMainWindowForSend:cYl,…})` and read back by `=hWa()`. `scripts/patches/quick-window.sh` accepts both shapes, with exactly one registration, and still proves that sending shows the main window without a focus condition. (b) **Updater:** the metadata fetch gained a second argument, `u.net.fetch(Par(e,"msix"),{cache:"no-store"})`. `scripts/patches/updater.sh` accepts exactly that object or no second argument. The D-001 audit was repeated, and every update path is still reachable on Linux only through the three guarded functions. (c) **Cowork Patch 1c-A:** upstream inverted the guard of the VM image download to `if(await EU(),kU().status!=="supported")return!1;`. The patch and the `vm-download-blocked-linux` marker accept both forms. (d) **node-pty:** the nupkg now ships `OpenConsole.exe` and `conpty.dll` under `app.asar.unpacked`, which tripped the repack invariance check. `install_node_pty` removes the upstream Windows node-pty tree when it stages the Linux one; the check itself is unchanged. The node-pty pin moved to `1.2.0-beta.18`, the version the bundle declares. (e) **Native stub:** `scripts/claude-native-stub.js` gained the four methods `19.39161.7` newly calls: `exitWithin`, `leaveTypeScriptOutOfSearch`, `setNextPrintLandscape` and `symlinkBeneath`. Without `exitWithin`, the `quit` handler would throw on every exit. It also gained `verifyLeafBeneath`, `linkBeneath` and `renameBeneathOntoFreeName`, which `18.35363.2` already called, and `readTrustedRoots`. These call paths were established by reading the bundle, not by driving the app's UI. `_PATCH_EFFECT_ALLOWLIST` keeps its nine entries. **Verified** in an openSUSE Leap 16.1 container from a copy of the tree: both the x86_64 `.rpm` and the amd64 `.AppImage` built with `COWORK_STRICT=1` and `PATCH_STAGE_RERUN=1` (the second patch pass changed nothing), `tests/test-artifact-rpm.sh` passed 54 and `tests/test-artifact-appimage.sh` passed 50 checks with nothing skipped, and all 982 Bats tests passed. Nine of them were skipped there: eight need python3 `gi`, which the container lacks and which ran on the host, and the offline extractor test needs a cached Electron zip. The external harness passed 9 of 9 probes with the AppImage on a real X11 desktop. With the RPM installed in the container it passed 8 and skipped `tray_sni`, because Xvfb has no StatusNotifierWatcher. For arm64 only the patch stage and the markers (15 of 15) were checked; no arm64 package was built or run. Signing in, a Cowork session and native Wayland were not exercised.
- **2026-12-08: `7.37095.0` → `18.35363.2`.** Both Windows nupkgs were downloaded and verified against the official `RELEASES` SHA-1 and size (x64 288,368,921 B, SHA-256 `556774f78febad97d694274d14ac13b7368d3ac9d92eb69596bef8dadde6708e`; arm64 277,013,349 B, SHA-256 `5bd60f19ecc6114100c51eec651c622f586f7feed8d5ece867cf8d6d09fde17d`), and both are pinned in `scripts/setup/detect-host.sh`. The bundle reports Electron 45.6.1, inside D-004's `electron@^45`, so the dependency pins stay as they are. The main entry is still `.vite/build/launcher.js`; the main-process code is now split over about 920 `index.chunk-*.js` files, and the x64 and arm64 `.vite/build` trees are identical. Seven things forced tree changes. (a) **Tray menu:** the click handler moved into a helper called as `HELPER(TRAY,(()=>{…}))` right before `TRAY.on("right-click",…)`. `patch_tray_linux_context_menu` (`scripts/patches/tray.sh`) now resolves that helper from the adjacency and injects the Linux `interaction` record at the start of the helper's click body, because the callback is skipped when the default-true branch runs. The patch writes through a temporary copy so it no longer half-applies when the click anchor is missing. (b) **Updater:** `gki` became a two-argument builder call, `async function Hoa(e){return u.net.fetch(Roa(e,"msix"))}`. `patch_disable_auto_updater` accepts both the two-argument `B(param,"msix")` form and the old three-argument `B(base,"msix",param)` form, in the Acorn path and in the token fallback, with exactly one match. The D-001 audit of `18.35363.2` found one network path (`Vz` → `Uoa` → `Hoa`). It also found that `setFeedURL`, `checkForUpdates`, `quitAndInstall`, the staged rollback and `reportModernInstallerMove` are reachable on Linux only through `Wz()` / `vsa()` / `Hoa`, which are guarded. `scripts/frame-fix-wrapper.js` still makes `autoUpdater` a no-op as a second layer. (c) **Cowork Patch 6b (#408):** the reinstall delete list gained a trailing `process.platform==="win32"&&e.push({file:…})` entry next to an upstream `efivars.fd` entry for darwin/linux. The list regex accepts an optional platform guard, so `sessiondata.img` and `rootfs.img.zst` are still added; `COWORK_STRICT=1` would otherwise fail the whole Cowork stage. (d) **Cowork Patch 9:** the log text became `.vhdx to bundle if it differs:`. The patch now extracts the `if`/`else` body by brace balance instead of a fixed-length window, which in `18.35363.2` would have produced `await C,}`, and it logs `.vhdx to bundle (Linux):`. (e) **org-plugins:** upstream now ships `case"linux":return"/etc/claude-desktop/org-plugins"`. `scripts/patches/org-plugins.sh` would have left the bundle byte-identical, so it was retired (D-006). `_check_org_plugins_tripwire` (ORG-1, `scripts/patches/_common.sh`) fails the build if that case disappears, and `claude-desktop --doctor` warns when only the old `/etc/claude/org-plugins` exists (see `docs/CONFIGURATION.md`). (f) **`scripts/verify-patches.sh`:** given a stub `index.js`, the script now searches the sibling `index.chunk-*.js` files, so markers that live in split chunks (for example `asar-adddir-filter`) are found. `18.35363.2` also calls `S.configure` on Linux, which the daemon's `configure()` already answers synchronously. The new `getCpuInfo` RPC is unimplemented, and upstream maps the resulting `unknown method` error to "refused". `_PATCH_EFFECT_ALLOWLIST` keeps nine entries, re-worded for `18.35363.2`. (g) **External harness:** upstream now delays tray creation until about 15 s after `ready` (`lNl=15e3`), so the single `tray_sni` query right after the window appeared found no item and SKIPped. `scripts/external-harness.sh` now polls the StatusNotifierWatcher once a second for up to `HARNESS_TRAY_TIMEOUT` seconds (default 30). It still SKIPs at once when the watcher itself does not answer. The new case in `tests/external-harness.bats` fails against the old harness. A second review hardened four checks, each with a Bats case that fails against the earlier code. The tray patch counts click registrations only inside the helper body and replaces the file by an atomic rename that keeps its mode. Patch 6b and its strict check count only unguarded pushes inside the reinstall-list function, so a win32-only push is not taken for the Linux entry. ORG-1 requires the case inside a `switch(process.platform){…}` body, across line breaks, so the same text in a comment does not satisfy it. Every harness D-Bus query waits at most the remaining `HARNESS_TRAY_TIMEOUT` (`dbus-send --reply-timeout`). Verification: fresh x64 and arm64 RPM and AppImage builds with `PATCH_STAGE_RERUN=1 COWORK_STRICT=1` all exited 0. Each build applied 13 Cowork patches, and the second pass left the bundle unchanged. The JS parse check passed for every patched file, and `scripts/verify-patches.sh` reported 15/15 markers on all four builds. In a rootless podman `opensuse/leap:16.1` container with `ARTIFACT_FAIL_ON_SKIP=1`, the x64 RPM artifact suite passed 54/54 with 0 SKIP, and the x64 AppImage suite passed 50/50 with 0 SKIP. The external harness passed 9/9 probes on the x64 AppImage, including window and tray. On the RPM, the 4 file probes passed and the 5 launch probes SKIPped with exit 77 because the package is not installed on the host. The final serial Bats run covered 1,022 cases. All passed except one SKIP, the offline extractor case, which needs a build tree. The real-bundle GitHub sidecar check no longer SKIPs. It used to look for the 7.37095.0 chunk name, and it now finds the chunk by `github-mcp-server.exe` and passes against `18.35363.2`. The guard is effective in all four builds. The builds and the artifact suites above were re-run after the final review fixes. arm64 artifacts were cross-built and checked statically only, because the host has no qemu-user binfmt.
- **2026-11-25: `5.11492.5` → `7.37095.0`.** Both Windows nupkgs were downloaded and verified against the official `RELEASES` SHA-1 and size (x64 280,957,382 B, SHA-256 `024c7210d281362d6cb5c0b6c08537c5579615d334bad23ea12f346adaf410f3`; arm64 273,588,550 B, SHA-256 `646d8947b22e262379e7bd22e284cb7b99db2fd5ef4e6f7315b497fd2842ac80`), and both are pinned in `scripts/setup/detect-host.sh`. The bundle reports Electron 45.3.3 (Chromium 156.0.8078.100), inside D-004's `electron@^45`, so `scripts/setup/dependencies.sh` keeps its existing pins: `electron@^45`, `@electron-internal/extract-zip@1.0.5`, `acorn@8.19.0`, node-pty `1.2.0-beta.14` (matching the bundle's own `node_modules/node-pty`), and `NODE_MIN_VERSION=22.12.0`. Five bundle changes forced tree changes. (a) The asar now uses `"main": ".vite/build/launcher.js"` and ships a V8 `compile-cache/` at its root with build-machine `.x64.jsc` files, so `scripts/staging/electron.sh` deletes it before repack and fails the stage when the repacked archive still contains it. (b) The tray code moved to the `Y9` / `Okc` shapes tracked by `#987`; `patch_tray_menu_handler` and `patch_tray_inplace_update` now reach their reviewed no-op branches because the bundle updates the Tray in place. (c) The config write function `el()` refuses writes after a degraded load and re-merges on-disk `mcpServers` before logging `"Config file written"`, so `patch_config_write_merge` is a documented no-op and `_PATCH_EFFECT_ALLOWLIST` grows from seven to nine entries (adding `patch_config_write_merge` and `patch_pe_sidecar_linux_guard`), all re-worded for `7.37095.0`. (d) `patch_pe_sidecar_linux_guard` (`scripts/patches/pe-sidecar.sh`) blocks Linux attempts to spawn the bundled Windows `github-mcp-server.exe` with an explicit error (honoring `CLAUDE_DESKTOP_GITHUB_MCP_BINARY` only in unpackaged development builds (`!app.isPackaged`); packaged RPM/AppImage builds ignore it). (e) `7.37095.0` calls Windows-only `hookWindowMessage` unconditionally: on `BrowserWindow.prototype` during `browser-window-created`, and directly on `new BaseWindow()` while WebContentsView owners are reassigned; both threw `TypeError: e.hookWindowMessage is not a function` on Linux. `scripts/frame-fix-wrapper.js` now defines Linux-only `typeof`-guarded no-ops for `hookWindowMessage`, `isWindowMessageHooked`, `unhookWindowMessage`, and `unhookAllWindowMessages` on both `OriginalBrowserWindow.prototype` and `BaseWindow.prototype`. The Quick Entry handler chain moved to `j2s` (`requestQuickWindowDismissWithPayload`), `x2s` (`showMainWindowForSend`) and `b2s` (show + focus); the patch anchors on the export names rather than on those identifiers. The updater entry points are now `Oz()`, `Hki()` and `gki()`, with `Oz()`'s non-Windows branch returning `app.isPackaged`, so `scripts/patches/updater.sh` (`patch_disable_auto_updater`) closes all Linux auto-update and metadata `net.fetch` paths (D-001). Cowork's client asks the daemon for `getHostMemory`; upstream's `oDr()` maps a thrown RPC to `null`, and the daemon answers `unknown method: getHostMemory` instead of reporting host memory as guest memory.
- **2026-11-11: `4.23118.0` → `5.1231.2`.** Both Windows nupkgs were downloaded; their SHA-1 and size matched the official `RELEASES` entries (x64 264,890,967 B; arm64 258,384,413 B) and the SHA-256 values were computed locally (x64 `2efd25c2ae8cd7150c2a4759b29877365d4c854a1b81f9934d71aba0ccb1ee87`; arm64 `0ace6e0b61f1ed3b6abeb4002ff1208a5244348d23b7eb4f9bf7cfa19a1642bc`). The nupkg moves from Electron 44.9.3 to 45.2.1 (Chromium 156), so per D-004 the pin in `scripts/setup/dependencies.sh` moved to `electron@^45`; these builds resolved 45.3.0. Two cowork patches stopped matching and were fixed. (a) Patch 4b, the auto-navigation suppression (#341): upstream `getDownloadStatus` became `async getDownloadStatus(){let e=await ...;return e!==X.NotDownloaded||...}`, so the patch now also injects `if(process.platform==="linux")return X.NotDownloaded;` at the start of the async form (idempotent; the legacy sync form is still handled), and the marker regex in `scripts/cowork-patch-markers.tsv` accepts both forms. (b) The `wvm-` tmpdir bundle-local proof: its call-site regex counted the staging helper's own `function name(e,t){` definition as a call site, and in the new bundle another async function using `.origin` sits right before it, so the proof failed; a lookbehind now excludes `function\s+`, and every other helper call except a file-name-only `basename(H(...))` must carry the origin proof or the result is a WARNING. The async regex is whitespace tolerant and its replacement is a callback, so only the matched method is rewritten and `$` in the enum name is kept verbatim; both defects were found by an independent review and are covered by regressions that fail on the earlier patch. New fixtures in `tests/cowork-latest-patches.bats` cover the `5.1231.2` shapes and a byte-idempotent replay, and the `tests/node-floor.bats` fixture now declares Electron 45.2.1. `_PATCH_EFFECT_ALLOWLIST` is unchanged at the same seven entries, and they still no-op on `5.1231.2`. The external harness needed a change too: Electron 45 registers the tray StatusNotifierItem under its unique bus name (for example `:1.4007/StatusNotifierItem`) instead of `org.kde.StatusNotifierItem-<pid>-<n>`, so `tray_sni` now falls back to the owner PID from `org.freedesktop.DBus.GetConnectionUnixProcessID` and checks that PID is in the launch process group; the new case in `tests/external-harness.bats` failed against the old harness and passes now. Final Bats: 787 cases, 786 passed and 1 SKIP (the offline extractor case needs a build tree; it passed in the x64 RPM build copy). Fresh x64 RPM, x64 AppImage and arm64 AppImage builds all exited 0 with no WARNING, applied 13 cowork patches and reported 15/15 markers each; Electron's Node 24.22.2 parsed all 609 `.vite/build/*.js` files for both architectures. The x64 AppImage artifact suite with `ARTIFACT_FAIL_ON_SKIP=1` passed 44 checks with 0 failures and one SKIP (launch smoke: `xvfb-run` is not installed on this host), so strict mode exited 1 only because of that SKIP. The RPM artifact suite's header and payload checks passed, but `rpm -ivh` failed with permission denied on `/usr/lib/sysimage/rpm/.rpm.lock` (no root), so its install-dependent checks failed for environment reasons and installation was not retried through another path. The external harness on the AppImage passed 9/9 probes, including window and tray; on the RPM, the 4 file probes passed and the 5 launch probes SKIPped with exit 77 because the RPM is not installed. arm64 evidence is a cross build, parsing and static checks only (arm64 ELF `electron` 45.3.0, node-pty `aarch64`); `unsquashfs` exited 2 only because it cannot restore xattrs without privilege. See [the verification record](PORTING-VERIFICATION.md) for commands, hashes, logs and limitations.
- **2026-11-06: `4.4212.0` → `4.23118.0`.** Both Windows nupkgs were downloaded and their SHA-256 values matched `detect-host.sh` (x64 261,350,107 B; arm64 255,277,532 B); the builds also checked the official `RELEASES` metadata. The nupkg bundles Electron 44.9.3, within D-004's `electron@^44`; these builds resolved 44.10.2. The file-manager port now uses build-only `acorn@8.19.0` to distinguish executable code from comments and strings and to parse both input and output, including `using` syntax. Final Bats: 782 passed, no SKIP; the bounded independent Oracle review found no remaining issue. Fresh x64 RPM, x64 AppImage and arm64 AppImage builds all exited 0, with whole-stage byte-identical replay and 15/15 markers each. Electron's Node 24.22.2 parsed both architectures' final main chunks. After the user installed `xvfb-run`, the final x64 AppImage passed all 45 artifact checks with `ARTIFACT_FAIL_ON_SKIP=1`, no SKIP and exit 0, including Xvfb launch readiness; its separate isolated external harness passed all nine probes, including the window and tray. Automated RPM checks covered its header and extracted payload (21 passes); installation was not retried after the prior permission denial, and automated RPM L2 was skipped. The user confirmed normal RPM installation and startup manually. The user also removed physical-disk `/tmp` builds and arm64 hardware execution from the required scope: the builds used tmpfs `/tmp`, and arm64 evidence consists of cross building, parsing and static payload checks. Earlier artifact counts from before the file-manager fixes are not evidence for this code. See [the verification record](PORTING-VERIFICATION.md) for commands, hashes, logs, scope decisions and limitations.
- **2026-10-30: `3.6556.1` → `4.4212.0`.** Both architectures' nupkgs were downloaded from `downloads.claude.ai`; their size and SHA-1 matched the `RELEASES` entries (x64 249,184,945 B, arm64 243,249,411 B) and the SHA-256 values were computed locally. `4.4212.0` still bundles Electron 44.9.3, inside D-004's `electron@^44`. The release moves resources into archives: the 43 locale JSON files no longer sit next to `app.asar` but ship inside it at `resources/i18n` (where the main process reads them), `claude-browser-shim.js` moved into `app.asar/resources`, and the bundled web pages are now `ion-dist.asar`, which the packaged app reads as a regular file from `process.resourcesPath`. Locale staging now accepts the in-asar layout and `copy_cowork_resources` stages `ion-dist.asar`; the 3.x layout still works. Every patch stage applied on x64 and on an arm64 cross build with no anchor misses and the same seven allowlisted no-ops, `scripts/verify-patches.sh` reported 15/15 markers for both bundles, the repack invariance check passed, and a `PATCH_STAGE_RERUN=1` pass on arm64 left the bundle unchanged. The x64 `.rpm` (48 passed) and `.AppImage` (45 passed) artifact suites ran with `ARTIFACT_FAIL_ON_SKIP=1` and no SKIP; the AppImage launch needs a font installed (Chromium aborts in `SkFontMgr_FontConfigInterface` without one), so the CI AppImage job now installs `dejavu-fonts`.
- **2026-10-23: `2.42304.2` → `3.6556.1`.** The major jump is an upstream renumbering (`2.42304.2` on 2026-10-19, `3.1623.0` on 2026-10-20), not a new application. Both architectures' nupkgs were downloaded from `downloads.claude.ai`; their size and SHA-1 matched the `RELEASES` entries (x64 250,490,503 B, arm64 244,773,984 B) and the SHA-256 values were computed locally. Every patch stage applied on x64 and on an arm64 cross build with no anchor misses, `scripts/verify-patches.sh` reported 15/15 markers for both bundles the repack invariance check passed, and a `PATCH_STAGE_RERUN=1` pass left both bundles unchanged. `3.6556.1` bundles Electron 44.9.3, inside D-004's `electron@^44`. The bump also fixed locale staging (the release ships 43 locale JSON files, 30 of them without a region suffix) and pins node-pty to `1.2.0-beta.14`, the version the app declares, which ships Linux N-API prebuilds (npm's `latest` 1.1.0 does not, and npm 12 blocks its build script).
- **2026-10-19: `2.42304.0` → `2.42304.2`.** Both architectures' nupkgs were downloaded from `downloads.claude.ai`; their SHA-1 and size matched the `RELEASES` entries and the SHA-256 values were computed locally. Every patch stage ran against both bundles with no anchor misses (`scripts/verify-patches.sh`: 15/15 markers, `PATCH_STAGE_RERUN=1` left the bundle unchanged), identical to the `2.42304.0` result. `2.42304.2` still bundles Electron 44.7.2, so D-004 needs no change. Unlike `2.42304.0`, it is the release `RELEASES` lists, so a SHA-1 cross-check exists until it is superseded.
- **2026-10-19: `2.37337.1` → `2.42304.0`.** Both architectures' nupkgs were downloaded from `downloads.claude.ai`, the SHA-256 values were computed locally (the size and MD5 matched the storage ETag), and every patch stage was run against both bundles: no anchor misses, `scripts/verify-patches.sh` reported all markers present, and a `PATCH_STAGE_RERUN=1` pass left the bundle unchanged. `2.42304.0` still bundles Electron 44.7.2, so D-004 needs no change. `RELEASES` no longer lists `2.42304.0` (it lists a newer `2.42304.2`), so the pinned SHA-256 is the only checksum for this release.

---

## D-006 — Patches that change nothing fail the build

- **Status:** Accepted
- **Decided:** 2026-10-23
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors editing `scripts/patches/`

### Context

The patch stage rewrites minified JavaScript inside the Windows `.nupkg` bundle with anchored regexes and small Node/sed edits. When an anchor is missing, most patch functions print a diagnostic. A function that finds its anchor but produces no byte change is harder to see: it can mean the upstream release already contains the fix, or that the anchor matched the wrong shape and the patch was silently a no-op. `scripts/verify-patches.sh` checks 15 markers after the stage, but not every function has a marker, and a marker can be satisfied by another patch, so it cannot catch every regression.

Debian's build has the same problem and solves it with a "G10" patch-effect check plus a patch-zero / patch-retirement contract tied to the official Linux `.deb` patch series. SUSE does not consume that series: the build input is Anthropic's Windows `.nupkg`, and the patch functions are applied directly to the extracted `app.asar`. There is no `debian/patches` numbering, no patch-zero artifact, and nothing to retire, so that contract does not transfer.

### Decision

**Every function in `_run_suse_patch_stage` runs with a digest of `app.asar.contents/.vite/build` taken before and after it. An unchanged digest fails the stage unless the function is listed in `_PATCH_EFFECT_ALLOWLIST` with a one-line reason and, in that run, reached its reviewed no-op branch (`_declare_patch_noop`). A patch function that returns non-zero fails the stage.**

- The digest reuses `_patch_bundle_digest`. Every stage patch writes under `.vite/build`; `install_node_pty` writes outside it but runs after the stage, so the narrower scope is exact and cheap.
- Patch functions run in the current shell. The tray patches publish `electron_var` / `electron_var_re` globals that later patches read; capturing output in a subshell would drop them.
- `_PATCH_EFFECT_ALLOWLIST` in `scripts/patches/_common.sh` holds only documented no-ops, each with its reason. On `20.3155.1` the list holds nine entries, the same as on `19.39161.7`: `extract_electron_variable` (writes no file), six functions whose own early-return branch detects that the upstream bundle already provides the behaviour (`fix_native_theme_references`, `patch_tray_menu_handler`, `patch_tray_inplace_update`, `patch_menu_bar_default`, `patch_linux_claude_code`, `patch_virtiofsd_probe`), plus two entries added for `7.37095.0`: `patch_config_write_merge` (upstream refuses degraded-load writes and re-merges on-disk `mcpServers` before saving) and `patch_pe_sidecar_linux_guard` (allows an intentional no-op only if a release omits the GitHub built-in MCP `.exe` sidecar).
- Allowlisting alone is not enough: each listed function calls `_declare_patch_noop` only in the branch that proves the no-op (upstream already has the behaviour, or the function never writes). A listed function whose anchor drifted reaches no such branch and fails with `... is allowlisted but did not reach its reviewed no-op branch`.
- The `PATCH_STAGE_RERUN=1` replay passes `no-check`: every patch is expected to be a no-op on an already-patched tree. The existing whole-stage `_check_patch_stage_idempotent` check is unchanged.
- **Debian's patch-zero / patch_retirement contract is not adopted.** SUSE patches the Windows nupkg bundle, not the official Linux `.deb`; there is no patch series to zero out or retire. The per-patch digest plus a small reviewed allowlist is the SUSE equivalent of G10.

### Rationale

- **The failure lands on the patch that caused it.** The message names the function, so a pin bump that breaks one anchor no longer ships a partially patched bundle or relies on a later marker check.
- **Intentional no-ops stay visible.** An allowlist entry is a reviewed claim about the pinned release, with its reason in the same line, instead of a silent `return` buried in a patch file.
- **No new artifact or format.** The check is two digests around each function and reuses the existing helper; it adds no file to the package and no state to the build.

### Consequences

- Adding a patch function forces an allowlist decision when it intentionally writes nothing; adding a new no-op without a reason fails the build.
- A pin bump can now fail with `Patch effect: '<function>' left ... byte-identical`. The fix is to re-anchor the patch; allowlisting is only for a proven intentional no-op on that release.
- The digest adds one SHA-256 pass over `.vite/build` on each side of each patch, which is small compared with `asar extract` and the patch itself.
- Debian's G10 remains a reference for the idea only; its patch-zero machinery must not be ported.

### Alternatives Considered

- **Rely on `scripts/verify-patches.sh` alone.** Rejected: it checks markers after the whole stage, covers only 15 markers, and cannot attribute a missing change to a function.
- **Fail every no-op with no allowlist.** Rejected: some functions never write by design (`extract_electron_variable`), and a patch that correctly finds upstream already fixed should not fail the build.
- **Adopt Debian's patch-zero / patch_retirement contract.** Rejected: the build input is the Windows nupkg, not the official Linux `.deb`, so there is no Debian patch series to zero or retire.

---

## D-007 — Debian features are ported only when the Windows bundle needs them

- **Status:** Accepted
- **Decided:** 2026-11-15
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors comparing this tree with `claude-desktop-debian`

### Context

`claude-desktop-debian` moved to the official Linux `.deb` (patch-zero) and keeps adding launcher, doctor, patch and CI features. This tree still patches the Windows `.nupkg` bundle and ships only `.rpm` and `.AppImage` (D-002). A review of the Debian tree (launcher, doctor, patches, cowork fallback daemon, packaging, tests, workflows and CHANGELOG v3.3.11 to v3.3.17) found about forty differences. Many of them depend on bytes that exist only in the official `.deb`, so copying them would add code that never runs or checks that can never fail.

### Decision

**A Debian feature is ported only when its anchor or precondition is confirmed in the pinned Windows bundle (or the feature does not depend on bundle bytes at all), and only in the SUSE shape.** For the `5.11492.5` pin this selected:

- **Cowork daemon RPCs** in `scripts/cowork-vm-service.js`: the client in this bundle calls `sendGuestResponse`, `getSessionsDiskInfo`, `deleteSessionDirs`, `pruneSessionCaches`, `getNetworkDrives`, `getMemoryInfo`, `refreshGuestProxy` and `runEdrExtension`, which the daemon did not answer. Requests on one connection are dispatched concurrently as in Debian. The host/bwrap backends answer the disk RPCs locally. KVM returns an explicit `handler not registered: <method> (unsupported on KVM backend: guest wire protocol unverified)` error for `sendGuestResponse` and the three disk RPCs: no guest image or independent capture confirms the guest `sdk-daemon` frame shape. The leading marker keeps the client's `unsupported` classification; the suffix keeps the reason visible. `startVM` and `stopVM` share a per-VM FIFO so two pipelined starts cannot each create an overlay and overwrite `sessionDir`; status reads bypass the queue. A stop aborts the active or queued start via a startup token (`VM stop requested`) and runs after the aborted start settles. QMP negotiation retries a closed socket and always ends at `qmpConnectTimeout`, including a peer that never answers; guest readiness is cancelled with the same token. `shutdown` latches rejection of new/queued starts, closes the server, then calls the backend stop directly (or reuses an active stop), bounded by a 30s deadline; on expiry it force-cleans the owned QEMU, helpers and session directory before exit. Every startup step checks the token after each wait and before each resource it creates, so a cancelled start never spawns QEMU.
- **Build tripwire FM-1** (`_check_file_manager_tripwire`): the bundle writes the same file-manager entries that `heal_file_manager_entries` repairs, so the build fails when that writer changes shape.
- **Patch-stage JavaScript parse check** (`scripts/patches/js-parse-check.cjs`): every `.vite/build` file changed or added by the patch stage is parsed with the pinned `acorn@8.19.0` before repack. It is the production-stage form of Debian's `test-patch-stage.sh` check and does not need to run Electron, so it also covers arm64 cross builds.
- **Repack unpacked-set invariant** in `scripts/staging/electron.sh`: the upstream non-native `app.asar.unpacked` files must stay unpacked after the repack.
- **doctor**: a file-manager entry check, and a virtiofsd check that uses the same candidate list as the daemon.
- **Artifact tests and CI**: direct Xvfb with a mapped-window probe, the replaced-UI cleanup test, SHA-pinned actions, a fixed runner image, actionlint, a `--test-flags` workflow and shellcheck over every tracked `*.sh`.

### Rationale

- **A check needs something to fail on.** The tripwire, parse check and RPCs each have a matching anchor or caller in the pinned bundle; they were confirmed in the extracted `.vite/build` before porting.
- **The Windows-bundle features stay.** D-006, the titlebar and menu-bar shims, the password-store detection and the bwrap-first Cowork backend exist because of the Windows input; aligning them with Debian would remove behaviour this tree still needs.

### Consequences

- These Debian features were not ported. Each has the reason below; revisit one only when its reason stops holding.
  - OVMF/AAVMF firmware probe patch, doctor probe and RPM `%post` links: the bundle has no firmware path (0 hits for `OVMF_CODE`), and the SUSE KVM backend boots with `-kernel` / `-initrd`.
  - virtiofsd client un-gating and the EL `qemu-kvm` shim: no client probe exists in the bundle; the daemon owns the lookup.
  - TPM / `tss` device-key doctor check: the native binding is replaced by a stub, so there is no hardware key to diagnose.
  - Opt-in `cowork-bwrap` patches: this tree already selects bwrap, KVM or host itself (`COWORK_VM_BACKEND`).
  - `cleanup_stale_vm_bundle_images`: it keys on `rootfs.img`, which the SUSE KVM backend does not produce (it converts to `rootfs.qcow2`).
  - AU-1, `patch_retirement`, `patch-necessity-audit.sh`, the generic `_resolve_anchor_file`: they belong to the patch-zero contract rejected by D-006.
  - Parked `config.sh` guards, legacy-environment warnings and the password-store passthrough: they reverse SUSE features that are still live.
  - AppArmor profile, apport blacklist, DEB/APT/DNF repositories, Nix, AUR, Cloudflare Worker and triage workflows: outside D-002.
  - The Playwright test harness: it drives the app through the inspector, which the SUSE harness rules forbid.
  - SingletonLock removal of recycled locks, a download retry loop, the own-tree autostart heal and `cleanup-runs.yml`: the SUSE behaviour is deliberate or already covered (`wget` retries; the autostart writer never uses the raw Electron path; run history is kept as evidence).
- Equivalent features already present were left as they are: terminal DA reply, GPU-crash recovery, AppImage userns sandbox, autostart #949 guard, FM-1 healer, the asar pin, Wayland and the portal alias, config backups, XRDP detection, the `productName` guard and the log filter.

### Alternatives Considered

- **Port everything that Debian added since the last sync.** Rejected: most firmware, updater and patch-zero items have no anchor in the Windows bundle and would ship dead code.
- **Rebase on the official Linux `.deb`.** Rejected by D-002: the build input stays the Windows `.nupkg`.

### Addendum — 2026-11-25 (Debian v3.3.18–v3.3.20)

The same rule was applied to Debian's `v3.3.18`–`v3.3.20` while this tree moved to the `7.37095.0` pin (D-005). Each item was checked against the extracted Windows bundle before it was ported.

**Ported:**

- **`#987` tray icon selection.** `patch_tray_icon_env_override` now reads the theme through the `n.shouldUseDarkColors` dot-chain that `7.37095.0` passes as a parameter, instead of assuming the minified `electron` variable, and keeps upstream's `safeIcon` force ahead of the environment override. The Cinnamon dark-panel auto-detect in the launcher feeds it.
- **`#965` Cowork fail-closed.** `scripts/patches/cowork.sh` checks every required Cowork sub-patch in `COWORK_STRICT=1` builds and fails the stage when one is missing: a partially patched Cowork module leaves the device shell offline while the rest of the bundle looks healthy.
- **`#780` / `#976` keyless device registry.** `_doctor_check_device_registry` now mirrors upstream `bYa()`: only a top-level `keyless:<uuid>` key whose value is exactly `kl1:<uuid>` counts, behind `pk1:` and ahead of `pku1:`/`none:`, and corrupt JSON is ignored instead of reported. Debian's `grep -qE '"(keyless|kl1):'` would have accepted either half on its own, so the SUSE shape validates the pair and still prints no account id, UUID or key.
- **`1a703a6` real-export path suite.** `tests/cowork-path-translation.bats` now requires the real `scripts/cowork-vm-service.js` exports instead of a copied `NODE_PREAMBLE`, under a sandboxed `HOME`, so drift between a test copy and the daemon fails the suite.

**Not ported:**

- **The official Linux `.deb` lane, patch-zero and `patch_retirement`.** D-002 and D-006: this tree consumes the Windows nupkg and has no Debian patch series to zero out or retire.
- **DEP-11 / AppStream metadata and APT repository polling.** The output boundary is `.rpm` / `.AppImage` (D-002) and the package manager is `zypper`.
- **The metainfo rewrite `#993`.** It rewrites Debian's `metainfo.xml` for the APT catalog; the RPM here installs its own metainfo file, written by `scripts/packaging/rpm.sh`.
- **The `coredumpctl` unit rename.** The SUSE doctor keeps `coredumpctl list electron`, the process name Electron reports here.
- **OVMF / TPM / `rootfs.img` probes.** The KVM backend boots with `-kernel` / `-initrd` and produces none of those artifacts (see the D-007 consequences).
- **The CDP / Playwright test harness.** The SUSE harness rules forbid inspector, CDP, DevTools and remote-debugging bypasses.

### Addendum — 2026-11-26 (Debian #980 line coverage)

`#980` (`32ca198`, v3.3.20) was ported as `.github/workflows/coverage.yml` and `tools/coverage-summary.sh`. It is informational: no coverage threshold gates pass/fail, every measuring step is `continue-on-error: true`, and it is not a required check, so `tests.yml` stays the pass/fail signal. kcov v43 is pinned to `a39874f938ce13f7a65f253120d1ec946b349ffe`, built from source and cached; each `tests/*.bats` runs once, then `kcov --merge` combines them over `scripts/`, `build.sh` and `tools/`. c8 `10.1.3` measures `scripts/cowork-vm-service.js`. Tests: `tests/coverage-summary.bats`, `tests/cowork-rpc-smoke.bats`.

**SUSE adaptations:**

- **Least privilege.** The workflow has `permissions: contents: read` only. Debian's `issues: read` and `GH_TOKEN` are dropped because no step reads issues. Actions are SHA-pinned like the other SUSE workflows and the runner is `ubuntu-24.04`.
- **`acorn@8.19.0` is installed exactly as in `tests.yml`.** `scripts/patches/quick-window.sh`, `updater.sh` and `tests/patch-anchors.bats` need it, so without it those suites would fail only under coverage.
- **A synthetic RPC smoke replaces `scripts/cowork-fallback/`.** This tree has no such directory; the daemon is the single `scripts/cowork-vm-service.js`. `tools/cowork-rpc-smoke.js` drives it with the host backend in a throwaway HOME/XDG/socket sandbox and stops it with SIGTERM (bounded wait; a SIGKILL fallback counts as failure) so `process.exit(0)` flushes `NODE_V8_COVERAGE`. `tests/cowork-rpc-dispatch.bats` keeps SIGKILL because it does not measure coverage.
- **Misreport prevention.** The workflow writes `coverage/bats-status` and `coverage/c8-status`, and the summary tells apart setup failure (including a failed Node.js, dependency or kcov build step), interrupted runs (including a step that hit its deadline before writing status), inconsistent status (duplicate keys or suites, counts that do not add up), partial runs (passed/total and the failed suite names), missing or corrupt reports, and zero instrumented lines (`n/a`, never `0.0%`). Numbers are shown only when the status and the report agree: `coverage.json` is parsed as JSON and its totals must equal the per-file sums, and exactly one LCOV record whose path is the daemon's and whose `DA` lines agree with `LF`/`LH` is counted. Outputs are recreated on every run, each step has its own deadline inside the job's and checks its own exit statuses (the shell template omits `-e`), and only a cleanly installed kcov is cached. Debian printed a percentage whenever a report existed.

### Addendum — 2026-12-08 (Debian v3.3.21–v3.3.22)

The same rule was applied to Debian's `v3.3.21` and `v3.3.22` while this tree moved to the `18.35363.2` pin (D-005). Each item was checked against the extracted `18.35363.2` Windows bundle before it was ported.

**Ported:**

- **`GHSA-v8w2-684j-rjqh` launcher log redaction (`1eee5bf`, `7a7e1bc`).** `log_message` in `scripts/launcher-common.sh` now replaces the query and the fragment of every `claude://` URL with `<redacted>`, matched case-insensitively, instead of only the query of `claude://login`. Magic-link URLs carry their token in the fragment, so the old rule wrote it to `launcher.log`. A URL without a query or fragment is left as it is. Tests: `tests/launcher-common.bats`.
- **SUSE extension of the same fix.** `scripts/cowork-vm-service.js` logs RPC requests only when `COWORK_VM_DEBUG=1` or `CLAUDE_LINUX_DEBUG=1`, but those lines could still carry OAuth tokens in request parameters. `redactSecrets()` now replaces the values of credential-like keys (`token`, `secret`, `password`, `apiKey`, `authorization`, `credential`, `cookie`) with `[redacted]`. Request lines still omit the `env` block, as before, and the `Configured:` log of `configure()` records only the applied `memoryMB` / `cpuCount`, never the raw parameters. Tests: `tests/cowork-log-redaction.bats`.
- **`#1003` org-plugins patch retired.** `18.35363.2` ships its own `case"linux":return"/etc/claude-desktop/org-plugins"`, so `scripts/patches/org-plugins.sh` was removed instead of re-anchored, and the ORG-1 tripwire guards the upstream case (D-005). The path moves from `/etc/claude/org-plugins` to `/etc/claude-desktop/org-plugins`. The RPM never owned the old directory, so it does not move it; `claude-desktop --doctor` warns, and `docs/CONFIGURATION.md` gives the manual move. Tests: `tests/org-plugins-tripwire.bats`, `tests/doctor.bats`.

**Not ported:**

- **`#999` openSUSE OVMF firmware path.** It extends Debian's firmware asar patch and doctor probe, which this tree never ported (D-007 consequences). `18.35363.2` still has no OVMF firmware lookup to patch (0 hits for `OVMF`), and the SUSE KVM backend boots with `-kernel` / `-initrd`.
- **`#995` doctor Homebrew desktop entry and `#996` README Homebrew tap.** Homebrew is not an install channel for this tree (D-002).
- **DEP-11 / AppStream catalog work (`#990`–`#993`).** The output boundary is `.rpm` / `.AppImage` (D-002), and there is no APT repository to publish a catalog to.

### Addendum — 2026-12-22 (Debian v3.3.23–Unreleased)

The same rule was applied to Debian's `v3.3.23` to `v3.3.26` and its Unreleased section while this tree moved to the `19.39161.7` pin (D-005). Each item was checked against the extracted Windows bundle or the matching SUSE script before it was ported.

**Ported:**

- **Doctor compares org-plugins entry by entry (`93ea852`, `0c29cb3`).** `claude-desktop --doctor` said the old `/etc/claude/org-plugins` could be removed whenever the new directory existed, even if plugins remained only in the old one. It now lists what was not moved. Unlike Debian, it compares subfolders and file contents too, so the old directory is called removable only when everything in it exists unchanged on the new side. Tests: `tests/doctor.bats`.
- **ASCII-only lowercase (`5f1bab4`).** `${var,,}` follows the locale, so under `tr_TR` an uppercase `I` became a dotless `ı` and values such as `NIRI` or `HIDDEN` were not recognized. The launcher and doctor use `_ascii_lower`, the build scripts `ascii_lower`. Tests: `tests/launcher-common.bats`, `tests/doctor.bats`.
- **Launcher works without `cmp` (`65dcf79`, `509e310`, `4da0836`, `fe02118`).** Text files are compared in bash when `cmp` is missing, so config backups no longer rotate on every launch. The RPM now declares `Requires: diffutils`. Tests: `tests/launcher-common.bats`.
- **Cowork OAuth token on bwrap and host.** The daemon dropped the token sent with `spawn` and `addApprovedOauthToken`. It now reaches the child process through its environment only, never through argv or a log. Unlike Debian, it replaces an older token inherited from the daemon's own environment. The KVM forwarding log, which could print the token, is redacted. Tests: `tests/cowork-oauth-token.bats`.
- **Cowork folders outside `$HOME`.** The app sends subpaths relative to `/`, and the daemon resolved them below `$HOME`. They now resolve from `/` and go through the same mount validation on bwrap and host; rules are in `docs/CONFIGURATION.md`. Tests: `tests/cowork-path-translation.bats`.
- **Versioned Node on openSUSE (not from Debian).** `/usr/bin/node` re-executes `/usr/bin/node24`, so leftover Cowork daemons and extension servers started with it were not recognized by the launcher's cleanup. The launcher now accepts `node` followed by a one- or two-digit version. The Leap container run of the Bats suite found this. Tests: `tests/launcher-common.bats`.
- **Test isolation (`ad9666b`).** Launcher and doctor suites clear the user-facing `CLAUDE_*` and `COWORK_*` variables, so a developer's own settings do not change the result.
- **Test tools.** `tools/coverage-diff.py`, `tools/mutation-test.py` and `tools/flaky-check.sh` with their workflows, including the `#997` follow-up fixes. They are informational and gate nothing. `flaky-check.sh` has no container mode here, because that mode tests `.deb` and DNF installs.
- **Turkish locale in name checks (not from Debian, found by `flaky-check.sh`).** Bash `[[ $x =~ [A-Za-z] ]]` does not match `i` under `tr_TR`, so the build rejected valid chunk names and the launcher rejected valid menu icon names. `_resolve_main_js`, `_file_manager_entry_icon` and `coverage-summary.sh` now match in the C locale. Tests: `tests/resolve-main-js.bats`, `tests/launcher-common.bats`, `tests/coverage-summary.bats`.
- **Cowork folders on KVM (not from Debian).** Running the daemon against the real `19.39161.7` guest image showed that the guest joins the app's `/`-relative subpaths to the root of the share. With only `$HOME` shared, a connected folder was not visible, and writes landed in a stray directory below `$HOME`. The daemon now shares `/` with `--sandbox=none --cache=auto`, the arguments the official Linux helper uses, and validates each folder with the same rules as bwrap before the guest sees it. The trade-off is that root inside the guest could reach everything the user can. The virtio-9p fallback is gone because the guest cannot mount it, and `startVM` fails with a reason when `virtiofsd` or `smol-bin` is missing. Guest errors and exit codes, which were dropped, now reach the app, and `startVM` waits until the guest accepts sessions and fails if it does not within 90 seconds. Checked with home, off-home, read-only and symlinked folders in a container; the app itself did not drive it, and the `smol-bin` image came from the official Linux package for that test only (D-002 still holds for builds). Tests: `tests/cowork-rpc-dispatch.bats`.
- **Launcher log with `mawk` (not from Debian).** `mawk`, the default awk on Ubuntu, holds pipe input until EOF, so Electron's output reached `launcher.log` late, and its last lines were lost when a helper process kept the pipe open. The launcher now filters in bash when awk is `mawk` or missing. openSUSE uses `gawk` and keeps the awk filter, because the bash one is much slower. Tests: `tests/launcher-common.bats`.
- **`coverage-diff.py` skips what it says it skips (not from Debian).** c8 and kcov report blank and comment lines of JavaScript and heredoc bodies as uncovered, so the figure for changed lines was too low. Tests: `tests/coverage-diff.bats`.
- **`verify-patches.sh` keeps the caller's EXIT trap (not from Debian).** Sourcing it replaced the trap of Bats, so a failing test lost its name and reason. Tests: `tests/verify-patches.bats`.

**Not ported:**

- **`anchor-fuzz`.** Only four of its six oracles match patches this tree has, and its harness would need a large rewrite for the Windows bundle.
- **Retiring the Quick Entry show check (`52796a2`).** This tree keeps the check, because it fails the build if upstream puts a focus condition back in front of showing the main window.
- **Debian's `Unknown method:` wording.** Upstream matches the lowercase `unknown method` text exactly, so the daemon keeps it.
- **`growSessionsDisk`.** This Cowork RPC is new in `19.39161.7`. Upstream only logs a warning when it is missing, and the bwrap and host backends have no session disk to grow.

### Addendum — 2026-12-27 (Debian v3.3.27)

The same rule was applied to Debian's `v3.3.27` while this tree moved to the `20.3155.1` pin (D-005). The rest of the Debian tree was compared again, which is where the two doctor items come from; they are older than `v3.3.27`.

**Ported:**

- **Cowork download guard anchor (`933ed0c`, `#1025`).** Upstream dropped the `Download already in progress` log. The patch and the `vm-download-blocked-linux` marker now also accept `[downloadVM] The download`. Tests: `tests/cowork-latest-patches.bats`.
- **Doctor recognizes more user-namespace denials.** `claude-desktop --doctor` did not recognize bwrap's `setting up uid map: Permission denied`, which the Cowork daemon already did. It now also matches `setting up uid map` and `setting up gid map`, so both name the same cause. Tests: `tests/doctor.bats`.
- **`vhost_vsock` after a reboot.** The doctor's `modprobe` hint now also shows the `/etc/modules-load.d/` line that keeps the module loaded. Tests: `tests/doctor.bats`.
- **Doctor tests.** The keyring and disk-space checks had no tests here. Seven existing checks read `_doctor_failures` after `run`, where it is always 0, and now check the output instead.

**SUSE fixes found during the comparison (not from Debian):**

- **Cowork on bwrap and host.** A child that closed its stdin made the next write raise `EPIPE`, which ended the whole daemon. A character split across two reads arrived broken, a process that failed to start never reported an exit, and running out of file descriptors ended the daemon. All four are fixed in `scripts/cowork-vm-service.js`. Tests: `tests/cowork-local-process.bats`.
- **Keyring detection without `dbus-send`.** The launcher chose `basic` when `dbus-send` was missing, although the doctor reported a working keyring. It now falls back to `busctl` and `gdbus`. Tests: `tests/launcher-common.bats`.
- **Doctor looks where the daemon looks.** The VM image check read only one of the two directories and never mentioned `smol-bin`. The GTK check now prefers `gtk-query-immodules-3.0-64`, the name openSUSE uses. Tests: `tests/doctor.bats`.
- **Node.js tarball checksum.** A build stopped verifying when `SHASUMS256.txt` had no entry for the tarball. It now fails. Tests: `tests/node-floor.bats`.
- **Release tags.** `release.yml` skipped its checks for a tag without `+claudeX.Y.Z`, and the package then lost its wrapper version. Only `vX.Y.Z+claudeA.B.C` is accepted. Tests: `tests/claude-version-pin.bats`.

**Not ported:** the `#997` fixes to `coverage-diff.py`, `mutation-test.py` and `flaky-check.sh` are already here, and `anchor-fuzz.sh` is not part of this tree (see the 2026-12-22 addendum).

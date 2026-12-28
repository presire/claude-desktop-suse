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
| [D-008](#d-008--only-the-current-pin-is-supported-and-what-upstream-handles-is-not-patched) | 2026-12-27 | Accepted | Only the current pin is supported, and what upstream handles is not patched |
| [D-009](#d-009--hidden-device-checks-block-the-build-and-the-apps-own-reports-are-off) | 2026-12-28 | Accepted | Hidden device checks block the build, and the app's own reports are off |
| [D-010](#d-010--cowork-refuses-to-run-without-isolation) | 2026-12-28 | Accepted | Cowork refuses to run without isolation |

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

- **Accepted trade-off.** AppImage users have no first-party auto-update path. Their options are: rebuild the AppImage manually or switch to the RPM package format.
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
- **Imported docs.** Upstream learning docs (`docs/learnings/*.md`) are imported for their patch-engineering content and kept only while they describe code in this tree. Contextual references to `apt`, AUR, Nix etc. may stay; lines that describe something we actually use (e.g. log paths, build invocations) are rewritten.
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
- **Node floor.** The fork declares `engines.node >= 22.12.0`. The build enforces the same floor (`NODE_MIN_VERSION` in `scripts/setup/dependencies.sh`, also required by `@electron/asar` 4.x), and `setup_nodejs()` downloads Node 22.23.2 on an older host.
- **Accepted trade-off.** A build-time dependency on a package documented as "internal to Electron". The mitigations are the exact pin and the fact that Electron depends on the same package.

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

- Every build recreates the work directory and installs Electron again, so `--clean no` never reuses an older Electron.
- The launcher writes a hidden `<desktopName>.desktop` entry under `$XDG_DATA_HOME/applications/` on native Wayland when no system entry with that id exists, so the portal accepts the registration ([details](learnings/wayland-global-shortcuts-portal.md)).

### Rationale

- **The app code is built for the Electron it ships with.** Running a newer `app.asar` on an older Electron is the riskier direction; matching the major keeps the main-process APIs the bundle calls available.
- **Portal registration only exists from Electron 44.** Without it, native Wayland sessions cannot use the GlobalShortcuts portal through the registered id.
- **D-003 re-evaluated.** `electron@44.7.2` depends on `@electron/get ^5.0.0` and `@electron-internal/extract-zip ^1.0.1`, exactly like `electron@41.10.7`; `1.0.5` is still the newest release. The exact extractor pin stays.

### Consequences

- **Electron 42–45 breaking changes reviewed for the shims.** Unity APIs (`app.isUnityRunning`, Linux badge count and progress bar), rounded frameless corners, and WCO following the native title-bar layout do not touch `frame-fix-wrapper.js`, `wco-shim.js` or `claude-native-stub.js`. Electron 45 (sandboxed preload lost the `Buffer`, `setImmediate`, `events`, `timers` and `url` polyfills, `ipcRenderer` is a native `EventEmitter`, `window.open` children are sandboxed, synchronous `safeStorage` is deprecated) needs no shim change either: `scripts/wco-shim.js` only requires `electron`, and `frame-fix-wrapper.js` and `claude-native-stub.js` run in the main process.
- **node-pty is unaffected.** It uses the package's N-API prebuild, which does not depend on the Electron ABI.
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
- **One pin for local and CI builds.** The version and both SHA-256 values live only in `scripts/setup/detect-host.sh`, next to the code that consumes them. The build workflows pass no version of their own.
- **Updates stay a reviewed step.** New releases need patch re-anchoring anyway; adopting one means bumping the version and both hashes after every patch applies cleanly.

### Consequences

- **Upstream fixes arrive only with a pin bump.** Use `--claude-version latest` to try a new release before bumping.
- **A withdrawn nupkg breaks the default build.** Anthropic still serves superseded nupkgs (`1.44121.4`, `2.110.0` checked); if one is withdrawn, the pin has to move.
- **Upstream drift is reported, not applied.** `.github/workflows/check-claude-version.yml` runs daily, compares Anthropic's Windows `RELEASES` feeds (x64 and arm64) with `CLAUDE_PINNED_VERSION`, and opens or updates one issue when a newer release appears; the pin and both SHA-256 values still move only through the manual, patch-verified bump above.

### Pin history

Only the latest bump is recorded; earlier records are in the git history.

- **2026-12-28: `20.3155.1` → `20.3155.2`.** The reason is D-009: `20.3155.1` contains the Umber Finch module and `20.3155.2` does not. The `RELEASES` feeds name `19.39161.8` as the newest, but that is a lower version with an older Electron (45.7.0), so it was not chosen. Because the feeds do not list `20.3155.2`, there is no official SHA-1 to compare with: both hashes were computed from the nupkgs downloaded over HTTPS from `downloads.claude.ai` (x64 282,959,956 B, SHA-256 `4fbb8721cbdf2ee3e05b87f328a7b0d20fb38cb6cf547e14127f8648a5ac4965`; arm64 270,438,399 B, SHA-256 `3da6a81f5ba1563c40e5e77f1d7b095541b2f2df85febfcca46cb558fd31c770`). The bundle still reports Electron 45.8.2 and declares node-pty `1.2.0-beta.18`, and the x64 and arm64 `.vite/build` trees are identical. No existing patch needed a new anchor. **Verified** in openSUSE Leap 16.1 containers from a copy of the tree: the x86_64 `.rpm` and the amd64 `.AppImage` built with `PATCH_STAGE_RERUN=1`, the second patch pass changed nothing, and all 14 markers are present. `tests/test-artifact-rpm.sh` passed 44 and `tests/test-artifact-appimage.sh` passed 45 checks with nothing skipped. All 202 Bats tests passed on the host. For D-009, the unpacked AppImage was started under Xvfb next to a copy with the two guards disabled: the copy ran a crashpad handler and wrote Sentry files, the shipped version did neither. No arm64 package was built or run. Signing in, a Cowork session, network traffic and the external harness were not exercised.

---

## D-006 — Patches that change nothing fail the build

- **Status:** Accepted
- **Decided:** 2026-10-23
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors editing `scripts/patches/`

### Context

The patch stage rewrites minified JavaScript inside the Windows `.nupkg` bundle with anchored regexes and small Node/sed edits. When an anchor is missing, most patch functions print a diagnostic. A function that finds its anchor but produces no byte change is harder to see: it can mean the upstream release already contains the fix, or that the anchor matched the wrong shape and the patch was silently a no-op. `scripts/verify-patches.sh` checks the Cowork markers after the stage, but not every function has a marker, and a marker can be satisfied by another patch, so it cannot catch every regression.

Debian's build has the same problem and solves it with a "G10" patch-effect check plus a patch-zero / patch-retirement contract tied to the official Linux `.deb` patch series. SUSE does not consume that series: the build input is Anthropic's Windows `.nupkg`, and the patch functions are applied directly to the extracted `app.asar`. There is no `debian/patches` numbering, no patch-zero artifact, and nothing to retire, so that contract does not transfer.

### Decision

**Every function in `_run_suse_patch_stage` runs with a digest of `app.asar.contents/.vite/build` taken before and after it. An unchanged digest fails the stage unless the function is listed in `_PATCH_EFFECT_ALLOWLIST` with a one-line reason and, in that run, reached its reviewed no-op branch (`_declare_patch_noop`). A patch function that returns non-zero fails the stage.**

- The digest reuses `_patch_bundle_digest`. Every stage patch writes under `.vite/build`; `install_node_pty` writes outside it but runs after the stage, so the narrower scope is exact and cheap.
- Patch functions run in the current shell, because `_declare_patch_noop` records its declaration in a global that a subshell would drop.
- `_PATCH_EFFECT_ALLOWLIST` in `scripts/patches/_common.sh` holds only documented no-ops, each with its reason. On `20.3155.2` they are `patch_config_write_merge` (only checks that upstream still protects `mcpServers` on config writes) and `patch_pe_sidecar_linux_guard` (the bundle may omit the GitHub built-in MCP `.exe` sidecar).
- Allowlisting alone is not enough: each listed function calls `_declare_patch_noop` only in the branch that proves the no-op (upstream already has the behaviour, or the function never writes). A listed function whose anchor drifted reaches no such branch and fails with `... is allowlisted but did not reach its reviewed no-op branch`.
- The `PATCH_STAGE_RERUN=1` replay passes `no-check`: every patch is expected to be a no-op on an already-patched tree. The existing whole-stage `_check_patch_stage_idempotent` check is unchanged.
- **Debian's patch-zero / patch_retirement contract is not adopted.** SUSE patches the Windows nupkg bundle, not the official Linux `.deb`; there is no patch series to zero out or retire. The per-patch digest plus a small reviewed allowlist is the SUSE equivalent of G10.

### Rationale

- **The failure lands on the patch that caused it.** The message names the function, so a pin bump that breaks one anchor no longer ships a partially patched bundle or relies on a later marker check.
- **Intentional no-ops stay visible.** An allowlist entry is a reviewed claim about the pinned release, with its reason in the same line, instead of a silent `return` buried in a patch file.
- **No new artifact or format.** The check is two digests around each function and reuses the existing helper; it adds no file to the package and no state to the build.

### Consequences

- Adding a patch function forces an allowlist decision when it intentionally writes nothing; adding a new no-op without a reason fails the build. How to write one is in [patching-minified-js.md](learnings/patching-minified-js.md).
- A pin bump can now fail with `Patch effect: '<function>' left ... byte-identical`. The fix is to re-anchor the patch; allowlisting is only for a proven intentional no-op on that release.
- The digest adds one SHA-256 pass over `.vite/build` on each side of each patch, which is small compared with `asar extract` and the patch itself.
- Debian's G10 remains a reference for the idea only; its patch-zero machinery must not be ported.

### Alternatives Considered

- **Rely on `scripts/verify-patches.sh` alone.** Rejected: it checks markers after the whole stage, covers only the Cowork markers, and cannot attribute a missing change to a function.
- **Fail every no-op with no allowlist.** Rejected: some functions never write by design (`patch_config_write_merge`), and a patch that correctly finds upstream already fixed should not fail the build.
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

**A Debian feature is ported only when its anchor or precondition is confirmed in the pinned Windows bundle (or the feature does not depend on bundle bytes at all), and only in the SUSE shape.** The rule is applied again to each later Debian release. What was ported is in the git history.

### Rationale

- **A check needs something to fail on.** A tripwire, parse check or daemon RPC is worth porting only when the pinned bundle has a matching anchor or caller.
- **The Windows-bundle features stay.** D-006, the titlebar and menu-bar shims, the password-store detection and the bwrap-first Cowork backend exist because of the Windows input; aligning them with Debian would remove behaviour this tree still needs.

### Not ported

Revisit one only when its reason stops holding.

- **Official Linux `.deb` lane, patch-zero, `patch_retirement`, `patch-necessity-audit.sh`, `_resolve_anchor_file`:** the build input is the Windows nupkg, so there is no Debian patch series to zero or retire (D-006).
- **APT/DNF repositories, DEB, Nix, AUR, Homebrew, Cloudflare Worker, triage workflows, AppStream / DEP-11 catalog and metainfo work, AppArmor profile, apport blacklist:** outside D-002.
- **OVMF/AAVMF firmware patch, probe and `%post` links, OVMF / TPM / `rootfs.img` checks:** the bundle has no firmware lookup, and the SUSE KVM backend boots with `-kernel` / `-initrd` and converts the image to `rootfs.qcow2`.
- **virtiofsd client un-gating and the EL `qemu-kvm` shim:** there is no client probe in the bundle; the daemon owns the lookup.
- **TPM / `tss` device-key doctor check:** the native binding is a stub, so there is no hardware key.
- **Opt-in `cowork-bwrap` patches:** this tree selects bwrap, KVM or host itself (`COWORK_VM_BACKEND`).
- **Parked `config.sh` guards, legacy-environment warnings, password-store passthrough:** they reverse SUSE features that are still in use.
- **Playwright / CDP test harness and `anchor-fuzz`:** the harness rules forbid inspector access, and the fuzzer would need a large rewrite for the Windows bundle.
- **Coverage, mutation and flaky-test tools:** they gated nothing and cost more code and tests than they returned. Do not port them again.
- **SingletonLock removal of recycled locks, download retry loop, own-tree autostart heal, `cleanup-runs.yml`:** the SUSE behaviour is deliberate or already covered.
- **`coredumpctl` unit rename:** the doctor keeps `coredumpctl list electron`, the process name here.
- **Retiring the Quick Entry show check:** the check fails the build if upstream puts a focus condition back in front of showing the main window.
- **`Unknown method:` wording and `growSessionsDisk`:** the client matches the lowercase `unknown method` text, and it only logs a warning when `growSessionsDisk` is missing.

### Constraints kept from the ports and local fixes

- **Cowork guest protocol.** KVM rejects `sendGuestResponse` and the three session-disk RPCs until a captured guest protocol confirms their frame shape ([learnings](learnings/cowork-vm-daemon.md#rpc-surface)).
- **Cowork folders on KVM** share `/` (`virtiofsd --sandbox=none --cache=auto`), and each folder is validated with the same rules as bwrap. Trade-off: root inside the guest can reach everything the user can.
- **Cowork secrets.** The OAuth token reaches a child process only through its environment, never argv or a log, and the daemon log redacts credential-like keys.
- **Cowork `readFile`** reads only inside the folders connected to the session, checked after opening the file, and reports a refusal as an RPC error.
- **org-plugins** has no patch: upstream reads `/etc/claude-desktop/org-plugins` itself, and the ORG-1 tripwire fails the build if that stops.
- **Leftover podman MCP containers are documented, not killed:** nothing tells a container the app started from one the user started.
- **Tests** stay when they cover a main path, a data-loss or security boundary, a regression that stopped the app, or an anchor the current pin needs.

### Alternatives Considered

- **Port everything that Debian added since the last sync.** Rejected: most firmware, updater and patch-zero items have no anchor in the Windows bundle and would ship dead code.
- **Rebase on the official Linux `.deb`.** Rejected by D-002: the build input stays the Windows `.nupkg`.

---

## D-008 — Only the current pin is supported, and what upstream handles is not patched

- **Status:** Accepted
- **Decided:** 2026-12-27
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors editing `scripts/`

### Context

The tree had collected branches for older bundle shapes, patches for behaviour that upstream now provides, and diagnostics and packaging steps that no longer helped anyone.

### Decision

- **Only the current pin (D-005) is supported.** Branches for older bundle shapes are removed. `--claude-version` stays for trying the next pin, and an anchor that does not match fails the build instead of passing silently.
- **The KVM backend stays.**
- **`claude-desktop --doctor` no longer checks AppArmor, `NAME_MAX`, the desktop entry, log sizes or orphaned daemons.** The org-plugins check only warns when the legacy directory still exists.
- **Patches that upstream made unnecessary are removed.**
  - The terminal DA1 reply (`terminal-da-reply.sh`): upstream now answers fish, so ours would answer twice.
  - The menu injection, and the tray menu-handler and in-place-update patches. Upstream updates the live `Tray` itself, which also avoids the duplicate icon KDE Plasma showed when it was rebuilt.
  - `patch_config_write_merge` no longer rewrites anything. It fails the build if upstream drops its own protection.
- **The patch scripts have no fallback without acorn.** They load the pinned version through `scripts/patches/acorn.cjs`.
- **The AppImage carries no update information,** because no AppImage is published for it to point to. D-001 is unchanged.

### Consequences

- Building an older release with `--claude-version` is not expected to work.

---

## D-009 — Hidden device checks block the build, and the app's own reports are off

- **Status:** Accepted
- **Decided:** 2026-12-28
- **Owner:** @presire
- **Stakeholders:** openSUSE / SLE users on RPM and AppImage; contributors bumping the pin or editing `scripts/patches/`

### Context

Claude `20.3155.1` contained a module named "Umber Finch": an encrypted payload (`resources/umber-finch.bin`) that a server-side flag could unlock after sign-in. It collected device details and sent them to `/api/organizations/{org}/device_check_token`, with no switch for the user. The JavaScript had no platform check, so it could also run in this Linux build. Deleting only the payload would not have stopped it, because the caller still posts a report when the payload fails. Anthropic said it was a test against account abuse and has been turned off; `20.3155.2` and `19.39161.8` do not contain it.

Separately, the app sends error reports, memory dumps and usage statistics. Its switches for these work only in enterprise deployments.

### Decision

- **A release that contains Umber Finch is not built.** `_check_umber_finch_absent` scans the whole extracted `app.asar`, including the native binding, for the module's file name, module name, endpoint, feature flag and notice text, and stops the build on any match.
- **`patch_disable_telemetry` turns error reports, memory dumps and usage statistics off on Linux.** It makes two upstream gates return false, which is the state upstream itself uses in CI and in enterprise deployments that disable telemetry. If either anchor is missing or ambiguous, or the sender does not call the matched function, neither file is written and the build fails.
- Usage events that an enterprise administrator exports to their own OpenTelemetry collector stay on: that destination is their choice, and a normal sign-in never uses it.
- Feature flags and client headers stay as they are, because features depend on them.
- `tests/test-artifact-common.sh` checks both points again in the finished packages.

### Consequences

- Anthropic no longer receives crash data from this package, so reports have to come from users.
- The check finds known names and strings. A module that returns under entirely different names is not detected; compare the bundle contents on every pin bump.
- Code that claude.ai serves to the window at run time is not in the nupkg. It can be neither checked nor removed here. The bundled web UI still contains a "browser report" to the same endpoint; in `20.3155.2` its collectors are empty and its mount condition is always false. `ion-dist.asar` is therefore outside the scan.

### Alternatives Considered

- **Keep `20.3155.1` and patch the module out.** Rejected: a release without it exists.
- **Set `CI=1` in the launcher.** Rejected: child processes would inherit it.

---

## D-010 — Cowork refuses to run without isolation

- **Status:** Accepted
- **Decided:** 2026-12-28
- **Owner:** @presire
- **Stakeholders:** Cowork users on RPM and AppImage; contributors editing `scripts/cowork-vm-service.js`

### Context

The Cowork daemon used to run commands directly on the host when `bwrap` was missing or its probe failed and KVM was not usable. The user saw nothing: only the daemon log and `--doctor` mentioned it. Upstream runs Cowork in a VM and grants it permissions on that assumption, and parts of it can be driven from the cloud side.

### Decision

**Auto-detection never selects the `host` backend.** Without a usable `bwrap` or KVM, the daemon keeps running and answers every start with an error that names the reason and the fix. `COWORK_VM_BACKEND=host` still selects the host explicitly. `COWORK_VM_BACKEND=bwrap` must pass the same probe.

`bwrap` is started by the absolute path that was probed and with an empty environment, so variables in a start request (`PATH`, `LD_PRELOAD`) act only inside the sandbox.

### Consequences

- Cowork stops working on systems that relied on the silent fallback, until `bubblewrap` is installed or the variable is set.
- The app's network allowlist (`allowedDomains`) is still not enforced by any backend.

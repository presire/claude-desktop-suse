[< Back to learnings](./)

# Patching minified JavaScript

How to write a patch for the upstream bundle, which is re-minified on
every release. Only the pinned release is supported: anchor on the shapes
it ships, and let a shape that no longer matches fail the build.

> Imported from [aaddrick/claude-desktop-debian](https://github.com/aaddrick/claude-desktop-debian)
> and rewritten for this repository's patch stage.

## Where a patch lives

- Patches are functions in `scripts/patches/*.sh`, called in order by
  `_run_suse_patch_stage` (`scripts/patches/app-asar.sh`) through
  `_run_suse_patch_function`.
- They edit `$main_js`, the main-process chunk that `_resolve_main_js`
  (`scripts/patches/_common.sh`) finds behind the `index.js` stub. Its
  `index.chunk-<hash>.js` name changes every release.

## Capturing identifiers: `\w` doesn't match `$`

JS identifiers allow `$` and `_`, and minifiers emit names like `$e`,
`C$i`, `g$x`. `\w` is `[A-Za-z0-9_]`, so `(\w+)` against `$e` captures
`e`, a name that doesn't exist. The failure is silent and ships broken
JS. Use `[$\w]+`.

An identifier captured at run time must be escaped before it goes into
another pattern: `"${name//\$/\\$}"` in Bash, `escapeRegExp(name)` in
`cowork.sh`.

## Quotes, whitespace and newlines

- Upstream's minifier emits most string literals as backtick templates.
  Match any quote with `_ANCHOR_Q` (`_common.sh`) or the same character
  class in Node.
- `\s` matches newlines. Use `\s*` to cross a structural boundary on
  purpose and `[ \t]*` to stay on one line.
- `grep` and `sed` read line by line. Use `grep -zoP` and `sed -z` when a
  match may cross lines.

Test a regex against the shipped minified bytes. A beautified copy adds
spaces and parentheses (`new Promise(n=>…)` becomes
`new Promise((n) => …)`), so a correct pattern can test false there, and
a wrong one can test true.

## Anchor on developer strings

Minified identifiers change every release. Property names, log messages,
IPC channel names and enum keys survive. Anchor on those and derive the
minified name from the match:

- `quick-window.sh` anchors on the `QUICK_ENTRY` key and `"pop-up-menu"`
  to find the quick-window variable. The tag matters: a second pop-up
  window makes the same `setAlwaysOnTop` call.
- `cowork.sh` anchors on `[startVM] VM not supported`, then searches
  backwards for the support check.
- `tray.sh` resolves the click helper's name from the call that sits
  right before the `"right-click"` registration.

Require an exact number of matches before writing
(`_assert_single_anchor_match`, or a length check on `matchAll`). Two
matches mean the patch would guess.

When an anchor isn't unique, narrow the region first: `extractBlock()` in
`cowork.sh` returns one brace-matched body, so later searches cannot leak
into a neighbouring function.

## Splicing into an expression

A match can start in the middle of an expression. Injecting `a||b` after
`p.` or `===` produces code that parses but means something else.
`patch_tray_icon_env_override` checks that the text before the match ends
an expression (`spliceSafe`) and refuses otherwise.

## Replacement-string escaping

A regex can match and still produce corrupted output, because the
replacement string has its own metacharacters.

- **sed:** `&` is the whole match; write `\&` for a literal ampersand. In
  the search pattern a literal `$` needs `\$`.
- **JS `replace()`:** `$&`, `$1`–`$9` and `$$` are interpreted. When the
  injected snippet or a captured name can contain `$`, pass a callback or
  build the result by concatenation:

```js
code = code.replace(statRe, (whole, fn, param) => { /* ... */ });
```

## Idempotency: a re-run must be byte-identical

Every patch must recognize its own output and keep "already applied"
apart from "anchor missing".

- Test for the patched form first, keyed on text that survives renames
  (`'getDownloadStatus(){if(process.platform==="linux")return '`).
- A negative lookbehind stops a second wrap of already-wrapped text.
- With several sites, check each one; "some applied" is not "applied".

`PATCH_STAGE_RERUN=1` runs the whole stage twice and fails the build if a
single byte changes.

## Failing closed

A warning in a CI log reaches nobody, so a patch that matters returns
non-zero or exits, and nothing is written.

- `patch_tray_linux_context_menu` confirms every anchor, writes a
  temporary copy, verifies it, then renames it over the original.
- `patch_cowork_linux` collects the required sub-patches with
  `requirePatch()` and refuses to write if one is missing. Its `WARNING:`
  lines only say why.
- `_run_suse_patch_function` fails a patch that left `.vite/build`
  byte-identical, unless it is listed in `_PATCH_EFFECT_ALLOWLIST` and
  called `_declare_patch_noop`. Add an entry only for a reviewed no-op,
  never to hide a drifted anchor.
- `_check_patched_js` parses every changed or added file with a pinned
  acorn (`js-parse-check.cjs`).

Where upstream already does what a patch used to do, delete the patch and,
if Linux depends on the behaviour, add a tripwire (`_check_*_tripwire`)
that fails the build when upstream drops it.

## Verifying against the pinned bundle

```bash
pin=scripts/setup/detect-host.sh
version=$(grep -oP "^CLAUDE_PINNED_VERSION='\K[^']+" "$pin")
sha=$(grep -oP "^CLAUDE_PINNED_SHA256_AMD64='\K[^']+" "$pin")
base=https://downloads.claude.ai/releases/win32/x64
nupkg=AnthropicClaude-$version-full.nupkg

mkdir -p /tmp/verify
wget -q -O "/tmp/verify/$nupkg" "$base/$nupkg"
echo "$sha  /tmp/verify/$nupkg" | sha256sum -c -
7z x -y -o/tmp/verify/nupkg "/tmp/verify/$nupkg"
npx @electron/asar extract \
	/tmp/verify/nupkg/lib/net45/resources/app.asar /tmp/verify/app
grep -zoP '<pattern>' /tmp/verify/app/.vite/build/index*.js | tr '\0' '\n'
```

After a build (`./build.sh --build appimage --clean no`):

1. Read the patch stage output. It ends at the first failing patch.
2. `scripts/verify-patches.sh build/electron-app` checks the Cowork
   markers in `scripts/cowork-patch-markers.tsv` (the release workflow
   runs it). Pass another TSV of the same shape as the second argument
   for other patches.
3. Launch the artifact and check the behaviour. For Cowork, see
   [cowork-vm-daemon.md](cowork-vm-daemon.md).

`tests/patch-anchors.bats`, `tests/cowork-patches.bats`,
`tests/tray-patches.bats` and `tests/verify-patches.bats` cover the patch
functions against fixtures.

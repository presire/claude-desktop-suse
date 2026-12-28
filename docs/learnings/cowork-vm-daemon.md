# Cowork VM Daemon — Learnings

## Architecture Overview

Cowork mode on Linux uses a custom Node.js daemon
([`scripts/cowork-vm-service.js`](../../scripts/cowork-vm-service.js))
that replaces the Windows cowork-vm-service. The Electron app talks to
it over a Unix domain socket at
`$XDG_RUNTIME_DIR/cowork-vm-service.sock` using length-prefixed JSON,
the same wire format as the Windows named pipe. Each RPC uses its own
connection; events are pushed over a persistent `subscribeEvents`
connection.

**Patch 6** in `patch_cowork_linux()` (`scripts/patches/cowork.sh`)
injects auto-launch code into the app's connect retry loop. It runs
`app.asar.unpacked/cowork-vm-service.js` with `child_process.fork()` and
`ELECTRON_RUN_AS_NODE=1`: `process.execPath` is the Electron binary, and
a child process cannot execute a file inside `.asar`.

The daemon picks its backend in `detectBackend()`.
`COWORK_VM_BACKEND=bwrap|kvm|host` overrides the choice; `bwrap` still
has to pass the probe. Otherwise it
uses bwrap; if bwrap is installed but its probe fails, it does not fall
through to KVM (#351). KVM is auto-selected only when bwrap is absent and
`/dev/kvm`, `qemu-system-x86_64` and `/dev/vhost-vsock` are available.
When neither can be used, `UnavailableBackend` answers `startVM`, `spawn`,
`mountPath` and `installSdk` with an error that names the reason (D-010).
The daemon stays up: if it exited, the app would keep re-forking it.

`bwrap` itself runs outside the sandbox, so nothing from the spawn RPC may
influence it. Its absolute path is resolved once from the daemon's `PATH`,
it starts with an empty environment, and the variables for the sandboxed
command reach it as `--setenv` options through a pipe (`--args FD`). Do not
move them to argv: they contain the OAuth token.

## Daemon Lifecycle and Recovery (#408)

1. The app tries the socket.
2. On `ENOENT` / `ECONNREFUSED` it retries (the `ECONNREFUSED` branch is
   Linux-only, so stale sockets do not bypass the retry).
3. The injected code forks the daemon with `detached:true`, stdout and
   stderr appended to `~/.config/Claude/logs/cowork_vm_daemon.log`.
4. It re-forks only after a 10 s cooldown (`FUNC._lastSpawn`). A one-shot
   boolean is not enough: it is never cleared, so after a mid-session
   daemon death the client loops on `connect ENOENT` forever. The
   cooldown is short enough to recover promptly and long enough that a
   crash-looping daemon cannot become a fork bomb.

On quit, **Patch 10** sends the daemon SIGTERM and, after 15 s, SIGKILL,
because a normal KVM stop can take 13 s. It holds the `ChildProcess`, not
a PID, so a reused PID is never signalled.

### Preserved images block recovery (Patch 6b)

Upstream's auto-reinstall deletes the files in the version manifest but
preserves `sessiondata.img` and `rootfs.img.zst` to avoid a re-download.
On 1.2773.0 those files left the daemon unstartable across app restarts
and reboots; only wiping `~/.config/Claude/vm_bundles/claudevm.bundle/`
recovered it. Patch 6b adds both files to the delete list. The next start
downloads them again, which is acceptable because auto-reinstall only
runs after startup has already failed.

`~/.config/Claude/claude-code-vm/` is deliberately not deleted: it holds
the CLI binary, is unrelated to the daemon, and has its own version check.

## Lifecycle Log

`logLifecycle()` always writes startup, listening, SIGTERM, SIGINT,
`uncaughtException`, `unhandledRejection` and `exit`, regardless of the
debug flags. Node-level crash dumps reach the same file through the
redirected stdio.

| Last line | Diagnosis |
|-----------|-----------|
| `lifecycle startup ...` + gap + no further entries | SIGKILL'd (OOM killer, `kill -9`, etc.) — no handler fires |
| `lifecycle startup` + `lifecycle listening` + nothing else | Daemon running fine but died by signal with no handler (rare; check `dmesg`) |
| `lifecycle uncaughtException ...` | JS-level crash, stack is in the log entry |
| `lifecycle SIGTERM received` + `lifecycle exit code=0` | Clean app-initiated shutdown |
| No `startup` entry at all | `fork()` didn't complete; check launcher.log for `[cowork-autolaunch]` errors |

## Diagnostic Commands

```bash
# Is the daemon running?
pgrep -af cowork-vm-service

# Socket present?
ls -la "${XDG_RUNTIME_DIR:-/tmp}/cowork-vm-service.sock"

# Watch lifecycle events as they happen
tail -f ~/.config/Claude/logs/cowork_vm_daemon.log

# Look for the last startup / exit pair
grep -E 'lifecycle (startup|exit|SIGTERM|SIGINT|uncaughtException|unhandledRejection)' \
    ~/.config/Claude/logs/cowork_vm_daemon.log | tail -20

# Find any orphan sockets
lsof -U 2>/dev/null | grep -iE 'cowork|claude'

# Force a respawn test: kill daemon, watch client log for reconnect
pkill -9 -f cowork-vm-service.js
tail -f ~/.cache/claude-desktop-suse/launcher.log

# Find the daemon script inside a mounted AppImage
find /tmp -path '*claude*cowork-vm-service*' 2>/dev/null
```

`COWORK_VM_DEBUG=1` or `CLAUDE_LINUX_DEBUG=1` turns on verbose logging.
`claude-desktop --doctor` reports the backend it expects the daemon to
choose.

## RPC Surface

The handlers are in the `METHODS` table in
[`scripts/cowork-vm-service.js`](../../scripts/cowork-vm-service.js).
Disk and memory RPCs:

| RPC | Host / bwrap | KVM |
|-----|--------------|-----|
| `sendGuestResponse` | logs and returns `{}` (no guest) | unsupported |
| `getSessionsDiskInfo` | `statfsSync(os.homedir())`, `sessions: []` | unsupported |
| `deleteSessionDirs` | `{deleted: [], errors: {}}` | unsupported |
| `pruneSessionCaches` | empty result, `freedBytes: 0` | unsupported |
| `getNetworkDrives` | `{drives: []}` | `{drives: []}` |
| `getMemoryInfo` | `os.totalmem()` / `os.freemem()`, plus `/proc/meminfo` `MemAvailable` as `availableBytes` | same |

The KVM "unsupported" replies are
`handler not registered: <method> (unsupported on KVM backend: guest wire protocol unverified)`.
The client classifies them as `unsupported` because of the prefix, so do
not drop it when editing the message; no test checks it. The suffix keeps
the reason visible in logs.

`runEdrExtension`, `refreshGuestProxy` and `getHostMemory` are
intentionally not registered and get `unknown method: <name>`. That text
must stay lowercase: the client compares
`error.message === "unknown method: refreshGuestProxy"` exactly.

### Guest reverse requests are disabled

The daemon does not forward `type: "request"` frames from the guest; it
logs them as unhandled. No guest image or independent capture has
confirmed that protocol. Enable it only with a captured guest protocol,
and add a test that fails on the unverified shape.

## VM Lifecycle Serialization

`VMManager.startVM` and `VMManager.stopVM` share a FIFO
(`_enqueueVMLifecycle`). Without it, two pipelined `startVM` calls both
pass the `this.running` check and start two QEMU processes, leaking one
session directory. Status reads do not enter the queue.

A start is abortable, not merely queued. `KvmBackend` gives each start a
token (`_beginStartup`); every startup step checks it after each wait and
before each resource it creates, and a cancelled or failed `startVM` runs
`forceCleanup()`. `VMManager.stopVM` cancels queued and active starts
(`VM stop requested`), calls `backend.requestStop()`, then enqueues the
stop, which runs after the aborted start has settled.

A synchronous `qemu-img` conversion cannot be interrupted by the token.
Its own timeout bounds it (300 s, 60 s for `smol-bin`), it also blocks the
shutdown timer, and the check after the conversion still prevents QEMU
from being spawned.

`KvmBackend.stopVM` sends ACPI power-down over QMP and moves on as soon
as QEMU exits. After 10 s it sends QMP `quit`, and 3 s later SIGKILL.

Shutdown is not a queued stop. `VMManager.beginShutdown` rejects queued
and active starts and latches rejection of later ones. `shutdown()` calls
the backend's `stopVM` directly (or reuses a running stop) and waits at
most `shutdownTimeout` (30 s); on expiry it calls
`backend.forceCleanup()`, so `process.exit(0)` never leaves a half-started
VM behind.

## Concurrent Dispatch

The frame loop parses all complete frames synchronously and calls
`handleRequest` per frame, writing each reply when it resolves. Awaiting
each request in turn would let a `startVM` waiting on QMP block
`isRunning` on the same socket. The client matches replies by `id`, and
each frame is written in one `writeMessage` call, so out-of-order
completion is safe.

`tests/cowork-rpc-dispatch.bats` starts the real daemon and covers the
RPC replies, framing, disabled guest forwarding, concurrency (the KVM
backend with fake `qemu-img` / `qemu-system-x86_64`), the KVM guest
bridge and the lifecycle queue.

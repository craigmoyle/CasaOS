# MyCasa core: known issues and design notes

Known issues and design notes for the core service (`casaos`). The fixes in v0.4.19 are described in detail below.
Release history is in [CHANGELOG.md](../CHANGELOG.md); how to update is in [UPDATING.md](UPDATING.md).

## v0.4.28

- Release set only (the core has no code change besides its version): UI v0.4.32, which closes the dashboard progress card
  after an update, and AppManagement v1.3.10, which publishes an app's events in order. Details in those repositories'
  `release/NOTES.md`.

## v0.4.27

- Release set only (the core has no code change besides its version): AppManagement v1.3.9, which reports an app that
  starts and then crashes after an update or settings save. Details in MyCasa-AppManagement's `release/NOTES.md`.
- `backup.sh` (not in the release set, already on `main`) now creates restored apps as CasaOS does: missing devices left
  out, global env added. Installed copies are refreshed by hand, see [BACKUP.md](BACKUP.md).

## v0.4.26

- Release set only (the core has no code change besides its version): AppManagement v1.3.8, which fixes a "Check then
  update" that removed an app and could not start its replacement. Details in MyCasa-AppManagement's `release/NOTES.md`.
- `backup.sh` (not in the release set) still runs plain `docker compose up -d` when it restores an app that has no
  containers, so an app listing a device the machine lacks is created but not started. Open its Settings and press Save.

## v0.4.25

- The dashboard's feedback panel now opens issues here: `.github/ISSUE_TEMPLATE/feedback.yml` receives the description and
  system information. The IceWhale alpha-test form (with its Discord link) and the Zimaboard note are removed.
- The system information in that report says "MyCasa Version".

## Known issues

- Google Drive, OneDrive and Dropbox storage: upstream baked IceWhale's OAuth credentials into the binary from CI secrets.
  The published MyCasa build has none (no secrets are set on the repository), so these drivers are built without credentials.
  I expect adding such a drive to fail; I have not tested it. Build with your own credentials via `release/build.sh` (see its header).
  Their redirect URI also still points at IceWhale's `cloudoauth.files.casaos.app` relay, which this project does not control.
- `go test ./...` fails `TestPorts` on a bare container or CI runner, because it depends on listening sockets of the host. It also
  fails at upstream v0.4.15. The release workflow skips it (`-skip TestPorts`).
- `go vet ./...` reports copylocks warnings in `service/notify.go` (existing, not touched).
- The unsynchronised `handler.clients` map and the missing `recover` in the pump goroutines are described under 2 below.
- The in-app update (v0.4.22) trusts GitHub `main` at run time and has no signature check; see
  [the security notes](#update-from-the-web-ui-security-notes).
- The user-service ignores a `role` sent with `PUT /v1/users/current`, and the only way to create a user is the first-run
  registration, which always makes an admin. So today every account is an admin and "admin only" is a guard for the day a
  non-admin exists (e.g. a user row edited by hand); I tested that case by editing the database.
- The UI is unchanged. I did not test what it shows when the update request itself is refused (409, 502, 403): the dialog
  probably keeps its spinner until you close it, because it does not handle a failed request.

# Update from the web UI: security notes

An admin can trigger a root action from the browser. What that means:

- **Who.** `POST /v1/sys/update` needs a valid login token (401 otherwise) and the `admin` role (403 otherwise). The JWT has no role
  claim, so the core asks the local user-service for the caller's role on every request; if that fails the answer is 503, not
  "allowed". Requests that skipped authentication because they come from loopback have no token and are refused too.
  The check endpoint is read-only, needs no login (as before) and is cached, so it cannot be used to make the box hammer GitHub.
- **What runs.** `systemd-run` (root, because `casaos` runs as root) with constant arguments: a fixed script, the update URL and
  the log path. Nothing from the request (body, query, headers) is used. The URLs are compiled in; there is no setting and no
  API to change them. They are variables only so tests can point at a local server; production builds are https.
- **Trust.** `update.sh` is downloaded from GitHub `main` at run time and trusted at the same level as the release assets it then
  installs (both are only protected by my GitHub account and TLS). If that account were compromised, both the script and the assets
  would be. The `.sha256` files next to the assets only catch corruption. There is **no signature verification**: a known
  limitation. An optional future step is to sign `release-set.json`/`update.sh` and the tarballs (for example with minisign or
  cosign) and have the wrapper and `update.sh` verify against a public key shipped in the core.
- **Exposure.** Anyone who can log in as admin on the LAN can start an update; an attacker with an admin session can only make the
  box install what is published in my repositories, not choose what runs.
- **Concurrency.** One update at a time (the unit name, plus a lock in `update.sh`); a second request gets 409.
- **Fetch limits.** The version check and the changelog are fetched with TLS verification, a 10 s total timeout, a 256 KB cap and
  without following redirects. The version string must match `^v?\d+(\.\d+){1,3}$` before it reaches the UI or the logs. The
  changelog is rendered by the UI as Markdown through DOMPurify (as before).
- **Tested** on an OrbStack clone: 401/403/409, the unit surviving `systemctl restart casaos` and a full `update.sh` that stops
  all services, success and failure markers, and the UI following the log (screenshots, Playwright).

# Crash / memory-safety fixes (v0.4.19)

Fixed on `main`, released as v0.4.19 (`release/VERSION`; v0.4.18 was the dependency-uplift release).

## 1. Upstream #2581: unsafe cast of net stats (`found pointer to free object`)
`item := *(*model.IOCountersStat)(unsafe.Pointer(&n))` (route/periodical.go, route/v1/system.go x2) cast gopsutil v3
`net.IOCountersStat` (96 B on amd64) to `model.IOCountersStat` (120 B: adds `State string`, `Time int64`), reading 24 B past the
source. The periodic task runs every 5 s, so a garbage pointer could land in `item.State` where the GC can see it.
Fix: `model.IOCountersFromGopsutil` (model/net.go), field-by-field copy; JSON output unchanged. `model/net_test.go` uses
reflection over the gopsutil struct, so a field that is not copied (or added by a gopsutil bump) fails the test.
Other `unsafe` use in the repo: only `pkg/generic_sync/generic_sync.go` (a copy of `sync.Map`, atomic pointer ops on
`*interface{}`, no struct reinterpretation). No other cast between differently shaped structs.
Proven: the old pattern aborts under `-race` (checkptr, "converted pointer straddles multiple allocations") when the source
is on the heap; the new code passes the tests under `-race`; the service ran 200 s (739 requests to /v1/sys/utilization plus
the 5 s task, with a physical NIC forced to show) under `GODEBUG=clobberfree=1,gccheckmark=1 GOGC=5` with no panic/fatal.
NOT proven: the original corruption itself is not reproducible deterministically (in the real loop the source is a stack
copy, so it reads neighbouring stack bytes); absence of the crash over time cannot be demonstrated by a short run.

## 2. Upstream #2606: failed WebSocket upgrade kills the process
`ConnectWebSocket` (route/v1/file.go) logged the `Upgrade` error and carried on with a nil `conn`; the `writePump`/`readPump`
goroutines then dereferenced nil. Goroutine panics are not caught by echo's Recover, so the whole casaos process died (copy/move
jobs in memory lost). Now it returns right after a failed upgrade (the upgrader already wrote the 400), and the upgrade happens
before `service.GetName` (no DB work for non-WebSocket requests). The package-level `conn`/`err` shared by all requests
(data race) are now local. `WsSsh` (route/v1/ssh.go) ignored the upgrade error (`wsConn, _ :=`) and used a nil `wsConn`: now returns.
`NotifyWS` (notify_old.go) was already correct (local vars, returns on error). Pump goroutines got no `recover`: their deferred
`unregister` send and conn close would block or double-act, so it is not a minimal safe net.
Remaining, not touched: `handler.clients` map is accessed by the handler and the monitor goroutine without a lock.
Test: route/ws_test.go (two concurrent plain GETs, run with `-race`, must get 400).

## 3. v2 request without Content-Type panics (gateway answers 502)
route/v2.go: `c.Request().Header[echo.HeaderContentType][0]` -> `Header.Get(...)`. Test: route/ws_test.go
`TestV2RequestWithoutContentType` (panics on the old code).

## Replica check (clone of casaos-update-base, deleted afterwards)
Old official v0.4.15: `curl http://127.0.0.1:<casaos port>/v1/file/ws` -> 400, then the process panics (nil pointer) and
systemd restarts it (PID 793 -> 1123, NRestarts=1); v2 request without Content-Type through the gateway -> 502.
New build (sha256 c8b3a827...): 3 plain GETs to /v1/file/ws and /v1/sys/wsssh -> 400, same PID (3047), NRestarts=0, no panic;
v2 without Content-Type through the gateway -> 400 (the normal validator result) instead of 502.

## Tests
`go test -race ./model/... ./route/...` with Go 1.26.12 on linux/amd64 (golang:1): all pass. `go vet ./...` only reports the
existing `service/notify.go` copylocks warnings (not touched).

# Request-log secrets and the web terminal retry loop (v0.4.23)

## What was wrong (reproduced on a v0.4.22 replica with real requests)
1. **Secrets in the journal.** `route/v1.go:32` and `route/v2.go:71` installed `echo_middleware.Logger()`, whose default format prints
   `${uri}`: the whole request URI. The UI puts the login token in the URL of every WebSocket (`?token=`, container terminal, Files
   WebSocket) and the terminal's SSH `password` (and `username`, `port`) in the URL of `/v1/sys/wsssh`. After one terminal connect
   `journalctl -u casaos` held the token and the password in clear. The same default logger is in AppManagement (container terminal
   `/v1/container/<id>/terminal?token=`), UserService and LocalStorage (see "Not changed").
2. **Retry loop.** `route/v1/ssh.go` `for login != 0 { NewSshClient(...) }` retried the same credentials with no pause, no read from the
   socket and no exit when the browser had gone. With sshd down, one connect from the UI wrote 127,724 copies of
   `dial tcp 127.0.0.1:22: connect: connection refused` (3.5 MB) in 4 s, and `casaos` stayed at ~110% CPU until restarted, long after
   the browser had left. (The access-log line of that request is only written when the handler returns, i.e. never, which is why the
   token showed up only for requests that ended.) The UI does not retry by itself: it opens the socket once (`TerminalCard.vue`).
   It reaches the loop when its `ssh-login` pre-check passes and sshd then refuses; the replica has no sshd, so I let the pre-check pass in
   the browser (Playwright route) to get there. The error of `NewSshConn` was also dropped (`ssConn` would be nil).

## The fix
- `route/logger.go`: a log format with `${path}` instead of `${uri}` (same fields otherwise, same JSON shape as the MessageBus logger),
  and the writer redacts what could still carry a secret: a `?query` echoed in an error message becomes `?REDACTED`, and
  `token|access_token|refresh_token|api_key|key|password|passwd|pwd|secret|authorization=<value>` becomes `...=REDACTED`
  (e.g. a `;token=x` path parameter). Echo already JSON-escapes the fields, so a crafted path cannot forge a second log line (tested).
  Authorization headers and cookies were never in the format; the test sends them and checks.
- `route/v1/ssh.go` `WsSsh`: one login attempt. On failure (empty parameters, refused, wrong password, no shell) it sends the error
  text, then a WebSocket close frame with code 1008 (policy violation) and returns. `defer wsConn.Close()` added. The UI shows the text in
  the terminal pane (it prints whatever the socket sends).

## Tests
`route/logger_test.go`: nine hostile URLs (`password=`, `token=`, `TOKEN=`, `access_token`/`refresh_token`/`key`, fragment, percent-encoded
parameter name, `;token=` path parameter, newline/quote log forging) with Authorization/Referer/Cookie headers, an error message that
echoes the URI, and both real routers (v1 and v2). `route/v1/ssh_test.go`: a stub sshd (golang.org/x/crypto/ssh server) that rejects
every password: one connection, a clear message, close code 1008; empty parameter, refused port and bad port the same.
Written first: the SSH tests time out at the old code ("socket not closed by the server (retry loop?)"), the logger tests fail on the
default logger. `go test -race` for `./route/...` passes.

## Replica check (clone of casaos-update-seeded, deleted afterwards)
Before/after with the same requests (token and password in the query, plain GET and WebSocket upgrade, through the Gateway):
`token=ey` and the password in `journalctl -u casaos` 2/1 -> 0/0; AppManagement container terminal 1 -> 0; the log line is
`"path":"/v1/sys/wsssh"`. Terminal through the real UI: old 127,724 frames in 4 s and 113% CPU afterwards; new 1 frame
(`dial tcp 127.0.0.1:22: connect: connection refused`), socket closed by the server, CPU idle. With a real sshd installed on the clone: wrong
password -> the UI's pre-check refuses as before; right password -> a working shell (`echo hello-$((6*7))` -> `hello-42`). The real
replica's journal and `/var/log/casaos/*.log` held no `token=`/`password=` (nobody had used a WebSocket route there).

## Not changed / limits
- UserService and LocalStorage have the same `echo_middleware.Logger()` (`route/v2.go`) and still log `?token=` when a request carries one
  (a REST call from the UI uses the `Authorization` header; only WebSockets use the query). Same two-line patch, not in this change.
- The SSH password still travels in the URL of the terminal WebSocket (visible in browser history/devtools, and to anything in front of
  the Gateway). Moving it into the first WebSocket message needs a UI change (M); the log no longer records it.
- Noise (5-second `/v1/notify/system_status` lines) is unchanged.
- I did not add a client-side reconnect/backoff: the UI has none for the terminal.
- The login form's `error.response.data.data` in `TerminalCard.vue` still throws if the request fails without a response (not touched).

# File move and copy data loss (v0.4.23)

Triage item A1 (upstream #2367, #2104, #2181 are the user reports; the move path below was never fixed upstream). The Files app
"Cut" + "Paste" posts `POST /v1/batch/task` (`route/v1/file.go PostOperateFileOrDir`) with `type: move`, `to`, `style`
(`overwrite` or `skip`, the two Paste entries of the context menu) and the items; `service.FileOperate` runs the queue.

## What was wrong (all reproduced on a v0.4.22 replica with real requests, files checksummed before/after)
`service/file.go FileOperate` implemented move as `CopyDir(from, to)` and then `os.RemoveAll(from)` when `CopyDir` returned nil,
but `pkg/utils/file/file.go CopyDir`/`CopyFile` printed their errors and returned nil. So:
1. Destination folder missing, or disk full part way: error printed, source deleted. (3 MB file to a missing folder: gone; three
   files into a 1 MB tmpfs: source gone, destination holds two truncated files and an empty one.)
2. A folder moved into its own subfolder: the copy recursed until "file name too long", the errors were swallowed, `RemoveAll(from)`
   deleted the folder and with it the "copy". 4 files, 0 left.
3. `to` that is the source's own folder but written differently (`/DATA/x/`, `/DATA/x/../x`, a symlink to it): the "same folder"
   check in the route compares strings for the first item only, then `os.RemoveAll(to + "/" + name)` (run for every style except
   `skip` when the destination exists) deleted the source itself. File gone.
4. `overwrite` on an existing folder first `RemoveAll`ed the whole destination folder: unrelated files there were deleted.
5. A move on one filesystem copied the bytes instead of renaming (#2367), so it was slow and doubled the I/O.
6. Copy had the same swallowed errors, the same "into itself" recursion and the same same-folder source deletion.

## The fix (`pkg/utils/file/move.go`, `service/file.go`, `route/v1/file.go`)
- `CheckTransfer(src, dstDir)`: source must exist, destination must be an existing folder, destination (after resolving
  symlinks) must not be the source's folder, and a folder cannot go into itself or a descendant. Used by the route (HTTP 500 with
  the message, which the UI shows as a toast, before anything is queued) and again by `FileOperate` for move and copy.
- `MoveInto(src, dstDir, style)`: `os.Rename` first. Only on `EXDEV` (another filesystem) it copies into a hidden staging folder
  `.casaos-move-*` inside the destination folder, checks every file (written size == source size, `fsync`), renames the staged
  copy into place (atomic) and only then `RemoveAll`s the source. Any error removes the staging folder and leaves the source as it
  was. Symlinks are moved/copied as links (never followed); sockets, FIFOs and devices make a cross-filesystem move fail instead of
  being skipped. Mode and mtime are preserved (ownership as before: the new owner is `casaos`'s user, root).
- Conflicts: `skip` leaves the destination alone (and the source). `overwrite` replaces files; folders are **merged** (files only
  present at the destination are kept; before, the whole destination folder was deleted first). Anything else, including the empty
  style an API client may send, now fails with "destination already exists" instead of overwriting. A folder cannot replace a file
  or the other way round.
- `CopyDir` returns errors (all of them, joined) but still carries on with the other entries as before.
- Errors are surfaced: logged, stored on the item and the operation (`error` field), and sent in the existing
  `casaos:file:operate` message-bus event of the finished task as `status: "FAILED"` plus `error`. Pre-checks fail the POST itself.

## Found while verifying on the replica: skipped/failed operations wedged the queue
`CheckFileStatus` (the progress loop, every 3 s) read an operation, computed sizes and `Store`d its whole stale copy back, which
overwrote the `Finished` flag (and now `Error`) that `FileOperate` had just set. An operation that copies nothing (style `skip`
with an existing destination, or a failed one) never reaches `ProcessedSize >= TotalSize`, so it stayed in the queue for good and
every later paste silently did nothing until casaos was restarted. Seen on v0.4.22 itself (a `skip` paste followed by an
`overwrite` paste: the second never ran) and on the first fixed build. `updateFileQueue` (service/file.go) now does the update as a
read-modify-write under a lock on the current value, and does not bring back an operation that was cancelled meanwhile.

## Limits / not changed
- The UI ignores `error` and `FAILED` (it only drops the task from the "Current tasks" list and reloads): the user sees the toast
  for pre-check failures, otherwise only the log (`journalctl -u casaos`) and the event. A UI change would be needed for a toast.
- The cross-filesystem copy is verified by size and `fsync`, not by a checksum (a second read of every byte). Moves of very large files
  across disks therefore cost one read and one write; a crash in the middle leaves a `.casaos-move-*` folder in the destination.
- `MoveInto` stops at the first error inside a merged folder: entries already moved stay moved, nothing is deleted that was not moved.
- Copy still overwrites on any style other than `skip` (unchanged), follows symlinked files (copies their content) and fails on a
  symlinked folder.
- The queue itself (the unsynchronised `OpStrArr`, items processed one operation at a time, the "cancel" button not stopping a running copy)
  is unchanged.
- Tests: `pkg/utils/file/move_test.go` (each failure mode, with an injectable `rename` to simulate EXDEV), `service/file_operate_test.go`.

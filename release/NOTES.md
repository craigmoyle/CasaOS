# Crash / memory-safety fixes (v0.4.19)

Fixed on `release/craig`, released as v0.4.19 (`release/VERSION`; v0.4.18 was the dependency-uplift release).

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

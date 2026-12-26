# MyCasa

"Casa" is Spanish for "home". MyCasa is the maintainer's own take on CasaOS.

CasaOS, the personal cloud system by IceWhale, is end-of-life upstream. MyCasa is a maintained fork of the exact
versions the maintainer runs. It is not affiliated with or endorsed by IceWhale. See [Credits and licence](#credits-and-licence).

This repository is the CasaOS core service (`casaos`), the release scripts for the whole set, and `update.sh`.
The other components live in their own repositories, listed [below](#components).

## Status and scope

- One machine: Debian 12 or Ubuntu, amd64, systemd, Docker, on a LAN. That is what this is built and tested for.
- Releases are linux amd64 only. There are no arm64, armv7 or riscv64 builds.
- Not exposed to the internet. Nothing here has been checked for that use.
- Tested: `update.sh` end to end on an OrbStack Debian 12 amd64 machine cloned from a real CasaOS install (update, reboot,
  rollback, update again, no-op update, injected failures), the Go unit tests of each component, and a headless-browser
  smoke test of the UI.
- Not tested: Ubuntu, any other distribution, any non-amd64 hardware, a fresh install on a clean machine, internet exposure,
  and Google Drive, OneDrive or Dropbox storage (the published binary is built without the OAuth credentials those need,
  so I expect them not to work).

## How it differs from upstream CasaOS

Each component is the upstream tag the maintainer was running, plus these changes.

- **Security fixes.**
  - The message bus now requires an access token for WebSocket and Socket.IO connections from non-loopback callers.
    The released build let any LAN client subscribe to every event without a token. The UI sends the token.
  - Echo is raised past 4.16, which stopped trusting `X-Forwarded-For` unless an extractor is set. Every router with a
    loopback JWT exemption now sets `e.IPExtractor` and uses `echo-jwt`, with regression tests. Without that, every request
    proxied by the gateway would look like loopback and skip authentication.
  - Crash fixes in core: upstream issues #2581 (unsafe cast of network stats) and #2606 (failed WebSocket upgrade kills the
    process), and a v2 request with no `Content-Type` panicking (the gateway answered 502). Details in [release/NOTES.md](release/NOTES.md).
- **Dependency uplift.** All Go components build with Go 1.26.12 and updated modules. Advisory counts are recorded for only
  some components; see the notes of [UserService](https://github.com/craigmoyle/MyCasa-UserService/blob/main/release/NOTES.md)
  and [AppManagement](https://github.com/craigmoyle/MyCasa-AppManagement/blob/main/release/NOTES.md), which also lists what
  could not be raised.
- **Version check against this repo.** The core makes no request to IceWhale servers. It reads `release/release-set.json` on
  `main` of this repository (cached for an hour; offline it reports `need_update = false`), so the red dot and the Update
  dialog in the UI appear when a newer release set is published.
- **In-app update (admin only) runs `update.sh`.** The Update button starts `update.sh` on the machine (backup, automatic
  rollback) and the UI follows its log. See [release/UPDATING.md](release/UPDATING.md#update-from-the-web-ui) and the
  [security notes](release/NOTES.md#update-from-the-web-ui-security-notes).
- **Image update awareness.** AppManagement checks the registries of your apps (anonymous, no pulls) and tells the UI when a
  newer image exists, both for the same tag (rebuilt image) and for a newer version tag. The UI shows a badge on the app
  card, a count with a "Check now" button, and a toast. An optional webhook (ntfy or JSON) is configured in
  `app-management.conf`. Custom and non-store compose apps can now be updated from the UI too.
- **Independent app store.** The store catalogue and its images are served from GitHub Pages
  (`https://craigmoyle.github.io/MyCasa-AppStore/store/main.zip`) instead of IceWhale hosts. `update.sh` switches the
  `appstore =` line in `app-management.conf`.
- **CI.** Each repository builds its release tarball with `release/build.sh` and publishes it from a tag-triggered GitHub
  Actions workflow (actions on Node 24). Dependabot watches the Actions and dependencies.

## What keeps the CasaOS name

Binaries, systemd units, config and data paths (`/etc/casaos`, `/var/lib/casaos`, `casaos-*` units), Go module paths and
release asset file names all keep their CasaOS names. This is deliberate. The installed system, the migration scripts, the
UI and the other components expect those names, and renaming them would break existing installs and the in-place update
for no gain. Only the repositories and documentation are named MyCasa.

## Components

Versions are those in [release/release-set.json](release/release-set.json), which `update.sh` installs.

| Repository | Version | What it does |
|---|---|---|
| [MyCasa](https://github.com/craigmoyle/MyCasa) | v0.4.28 | Core service: system info, file manager, shares; also `update.sh` and the release set |
| [MyCasa-Gateway](https://github.com/craigmoyle/MyCasa-Gateway) | v0.4.18 | HTTP gateway; routes requests to the other services |
| [MyCasa-MessageBus](https://github.com/craigmoyle/MyCasa-MessageBus) | v0.4.18 | Events and actions between services and the UI |
| [MyCasa-UserService](https://github.com/craigmoyle/MyCasa-UserService) | v0.4.19 | Users, login and tokens |
| [MyCasa-LocalStorage](https://github.com/craigmoyle/MyCasa-LocalStorage) | v0.4.20 | Disks and mounts |
| [MyCasa-AppManagement](https://github.com/craigmoyle/MyCasa-AppManagement) | v1.3.10 | Docker compose apps: install, update, image update check |
| [MyCasa-CLI](https://github.com/craigmoyle/MyCasa-CLI) | v0.4.19 | `casaos-cli`, for testing and diagnosing |
| [MyCasa-UI](https://github.com/craigmoyle/MyCasa-UI) | v0.4.32 | Web UI (Vue) |
| [MyCasa-AppStore](https://github.com/craigmoyle/MyCasa-AppStore) | v0.4.5 | App catalogue (compose files) and the store on GitHub Pages |

Upstream tags each one is based on:

| Component | Upstream tag | Version it reports |
|---|---|---|
| core | v0.4.15 | 0.4.15 |
| Gateway | v0.4.9-alpha4 | 0.4.8 |
| MessageBus | v0.4.4-3-alpha2 | 0.4.4 |
| UserService | v0.4.8 | 0.4.8 |
| LocalStorage | v0.4.4 | 0.4.4 |
| AppManagement | v0.4.10-alpha2 | 0.4.5 |
| CLI | v0.4.4-3-alpha1 | 0.4.4 |
| UI | v0.4.25 | 0.4.25 |
| AppStore | v0.4.5 | content only |

## Install

`update.sh` moves an **existing** CasaOS install to this release set. It does not install CasaOS on a clean machine.

I have not written an installer. What I know: the upstream installer (`get.casaos.io`) downloads the upstream releases pinned
in its own script, which are the old versions this set was built from. The path that was tested is exactly that: a machine
installed with the upstream installer, then `update.sh`. Whether the upstream installer still works for you, I have not checked.

## Update

```bash
curl -fsSLo update.sh https://raw.githubusercontent.com/craigmoyle/MyCasa/main/update.sh
sudo bash update.sh --check     # installed vs target versions; changes nothing
sudo bash update.sh             # the update; it backs up first and rolls back on failure
```

Or use the Update button in the web UI (Settings menu, admin only); it runs the same script.

After an update, log in again and hard-refresh the browser. Everything it does, and what it keeps, is in
[release/UPDATING.md](release/UPDATING.md).

## Roll back

```bash
sudo bash update.sh --list-backups
sudo bash update.sh --rollback                    # latest backup
sudo bash update.sh --rollback 20250101T120000Z   # a specific one
```

Rollback also reverts everything changed since that backup (new users, settings, apps installed through CasaOS).
Docker containers and `/DATA` are not touched.

## Backups

[`backup.sh`](backup.sh) saves the CasaOS settings and `/DATA/AppData` to a folder on a NAS every night, and restores them.
It stops one app at a time while copying it to local disk. It does not save media or named Docker volumes.

```bash
curl -fsSLo backup.sh https://raw.githubusercontent.com/craigmoyle/MyCasa/main/backup.sh
sudo bash backup.sh install /mnt/nas/backup     # a folder on a mounted NFS/SMB share
sudo mycasa-backup plan                         # what is and is not saved
sudo systemctl start mycasa-backup              # first run
```

Restore, failure notices and security limits: [release/BACKUP.md](release/BACKUP.md).

## Build

`release/build.sh` builds `dist/linux-amd64-casaos-<version>.tar.gz` and its `.sha256`. See the header of the script for the
Docker command. A tag push (`v*`) runs `.github/workflows/release-craig.yml`, which builds the tarball and publishes it
with its checksum to the GitHub release. `release/VERSION` must match the tag.

Tests: `release/test/unit.sh` and `release/test/lint.sh` for `update.sh`, `go test ./...` for the service. The OrbStack
end-to-end test is `release/test/e2e-orbstack.sh`.

## Docs

- [release/UPDATING.md](release/UPDATING.md): update, check, rollback, what is preserved, app store source, config keys
- [release/BACKUP.md](release/BACKUP.md): nightly backup to a NAS, and restore
- [release/NOTES.md](release/NOTES.md): known issues and design notes for the core (crash fixes)
- [CHANGELOG.md](CHANGELOG.md): releases of this fork; upstream's older changelog is kept at the bottom
- [DEVELOPING.md](DEVELOPING.md): development setup (inherited from upstream, not re-checked)
- [SECURITY.md](SECURITY.md): how to report a problem
- Other repositories:
  [Gateway](https://github.com/craigmoyle/MyCasa-Gateway),
  [MessageBus notes](https://github.com/craigmoyle/MyCasa-MessageBus/blob/main/release/NOTES.md),
  [UserService notes](https://github.com/craigmoyle/MyCasa-UserService/blob/main/release/NOTES.md),
  [LocalStorage](https://github.com/craigmoyle/MyCasa-LocalStorage),
  [AppManagement notes](https://github.com/craigmoyle/MyCasa-AppManagement/blob/main/release/NOTES.md),
  [CLI](https://github.com/craigmoyle/MyCasa-CLI),
  [UI](https://github.com/craigmoyle/MyCasa-UI),
  [App store](https://github.com/craigmoyle/MyCasa-AppStore/blob/main/release/STORE.md)

## Credits and licence

CasaOS was created by IceWhale Technology and its contributors; the original work is theirs. MyCasa keeps their history in
git and their licence: Apache License 2.0, in [LICENSE](LICENSE), unchanged. Changes in this fork are under the same licence.
CasaOS and IceWhale are names of their owners; this project is not affiliated with them and is not endorsed by them.
Upstream: <https://github.com/IceWhaleTech/CasaOS>.

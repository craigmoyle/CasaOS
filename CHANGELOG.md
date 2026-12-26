# Changelog

All notable changes to MyCasa are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.0.0/). Versions follow the CasaOS numbering (the next patch above the
highest upstream tag), not a strict reading of [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

This file covers the core (`MyCasa`, the `casaos` service) and the release set `update.sh` installs. Each component has its
own version. The set at any release is in [release/release-set.json](release/release-set.json).

Upstream base versions (what the maintainer was running, and what everything here starts from): core v0.4.15, Gateway
v0.4.9-alpha4 (reports 0.4.8), MessageBus v0.4.4-3-alpha2 (0.4.4), UserService v0.4.8, LocalStorage v0.4.4,
AppManagement v0.4.10-alpha2 (0.4.5), CLI v0.4.4-3-alpha1, UI v0.4.25, AppStore v0.4.5.

## [Unreleased]

## [0.4.28] - 2026-12-26

### The "Installing" card goes away after an update

- After "Check then update", the "Installing" card stayed on the dashboard although the app had updated. It now closes
  when the update finishes or fails. Cards already on screen go away when you reload the page.
- While a new version is being watched (about a minute), the card stays and keeps its last percentage.

Release set: core v0.4.28, AppManagement v1.3.10, UI v0.4.32. Unchanged: Gateway v0.4.18, MessageBus v0.4.18, UserService
v0.4.19, LocalStorage v0.4.20, CLI v0.4.19, AppStore v0.4.5.

## [0.4.27] - 2026-12-23

### An app that crashes after an update is now reported

- After an update or a settings save, CasaOS watches the app for about a minute. If it keeps crashing or exits with an
  error, you get a red message with the reason, not a success message.
- The new version is left in place, because it may already have changed your data.
- Success messages now take about a minute to appear.
- **Backups:** restoring onto a rebuilt box now starts apps that list devices the box does not have. The installed backup
  script does not update itself; see [release/BACKUP.md](release/BACKUP.md) for the one command that refreshes it.

Release set: core v0.4.27, AppManagement v1.3.9. Unchanged: Gateway v0.4.18, MessageBus v0.4.18, UserService v0.4.19,
LocalStorage v0.4.20, CLI v0.4.19, UI v0.4.31, AppStore v0.4.5.

## [0.4.26] - 2026-12-23

### A failed update no longer takes an app down

"Check then update" could remove a running app and leave the new one unable to start. This happened to store apps that list
devices your machine does not have, such as Jellyfin.

- Updates now skip missing devices, like install and Settings do.
- If an updated app does not start, the previous version is put back and you are told.
- **If an app is already stuck after an update:** open its Settings and press Save.

Release set: core v0.4.26, AppManagement v1.3.8. Unchanged: Gateway v0.4.18, MessageBus v0.4.18, UserService v0.4.19,
LocalStorage v0.4.20, CLI v0.4.19, UI v0.4.31, AppStore v0.4.5.

### Added

- `backup.sh`: nightly backup of `/etc/casaos`, `/var/lib/casaos` and `/DATA/AppData` to a folder on a NAS, and restore
  ([release/BACKUP.md](release/BACKUP.md)). A separate script: not part of the release set, and `update.sh` is unchanged.

## [0.4.25] - 2026-12-23

### If you have saved an app's Settings before

Older versions could **remove an app's ports, volumes and command** on Settings -> Save (when the form came up blank), or
**double `$`** in its values. Nothing is repaired for you. This finds doubled `$` and broken devices (two `$` you meant
to type also match):

```bash
sudo grep -nE '\$\$\$\$|:undefined' /var/lib/casaos/apps/*/docker-compose.yml
```

It cannot find removed settings. Open the apps you have edited and check ports, volumes and command. The version before the
last save is in `docker-compose.yml.bak` next to the file.

**After updating, reload any other open MyCasa tabs**: an old tab still has the old form.

### What you will notice

- Settings -> Save, Custom Install and Import keep your values, including `$` and quotes.
- When an image cannot be downloaded or an app does not start after a save or update, you are told and the previous setup
  is put back.
- In an imported file, a variable that is not one of CasaOS's (say `${FOO}`) is now kept as that text, not left empty.
- MyCasa footer, icons and favicon. The Discord and Share buttons are gone; GitHub and feedback go to MyCasa.
- The "please sign in again" notice closes when you sign in.
- Login tokens are no longer written to the system logs by the user and storage services.

Release set: core v0.4.25, UI v0.4.31, AppManagement v1.3.7, UserService v0.4.19, LocalStorage v0.4.20. Unchanged: Gateway
v0.4.18, MessageBus v0.4.18, CLI v0.4.19, AppStore v0.4.5.

## [0.4.24] - 2026-12-22

Release set: core v0.4.24, UI v0.4.30. Unchanged: Gateway v0.4.18, MessageBus v0.4.18, UserService v0.4.18,
LocalStorage v0.4.19, AppManagement v1.3.6, CLI v0.4.19, AppStore v0.4.5. The core has no code change; its version marks the new set.

### Fixed

- UI v0.4.30: the update dialog no longer spins forever after a successful update from the web UI. It says that the system is
  restarting, then opens the sign-in page. A rolled back update is reported as not completed.
- UI v0.4.30: after one refused token refresh, the next expired token no longer makes every request hang until a reload.

**This update itself still runs the old dialog** if you start it from the web UI (the open page is the old one), so it can end on a
spinner even though it succeeded. Update from the command line with `update.sh` this once, or wait about 5 minutes, hard-refresh
and sign in. The fix applies to later updates.

## [0.4.23] - 2026-12-22

Release set: core v0.4.23, AppManagement v1.3.6, LocalStorage v0.4.19, UI v0.4.29. Unchanged: Gateway v0.4.18, MessageBus v0.4.18,
UserService v0.4.18, CLI v0.4.19, AppStore v0.4.5.

### Security

- Secrets are no longer written to the logs. The request log used Echo's `${uri}`, so every WebSocket request put its `?token=`
  (the login token) in the journal, and the web terminal put the SSH `password` there too. The core and AppManagement (v1.3.6, the
  container terminal) now log the path only and redact anything secret-looking that is left (details: [release/NOTES.md](release/NOTES.md#request-log-secrets-and-the-web-terminal-retry-loop-v0423). **Not changed:** UserService and
  LocalStorage still log a `?token=` URL when a request carries one, and the terminal's SSH password is still sent in the URL of
  its WebSocket (it just is not logged any more).
- LocalStorage v0.4.19: disk format, mount and unmount no longer build shell commands from request data. Anyone with an account
  token could run commands as root through those routes (for example a mount point like `/tmp/a;touch /tmp/x`). Device paths and
  mount points are now validated and the programs are started without a shell; formatting the system disk is refused, and a failed
  format no longer carries on to mount. Details: [LocalStorage notes](https://github.com/craigmoyle/MyCasa-LocalStorage/blob/main/release/NOTES.md).

### Fixed

- Files app, move and copy could delete your files. A move deleted the source even when the copy had failed (destination
  missing or disk full), a folder moved into its own subfolder was wiped, and a `to` that named the source's own folder
  (e.g. with a trailing slash) deleted the file. Now a move is a rename (instant on one filesystem), falls back to
  copy + verify + delete only across filesystems, never removes the source unless the destination is complete, refuses the
  unsafe targets, and reports the error (details: [release/NOTES.md](release/NOTES.md#file-move-and-copy-data-loss-v0423)).
- Files app: after a paste that copied nothing (Skip on an existing name, or a failed one) every later paste was silently ignored
  until casaos restarted, because the progress loop overwrote the operation's "finished" state.
- Web terminal: a failed SSH login was retried in a tight loop that never ended (not even when the browser went away), using a full CPU
  core and flooding the WebSocket. It now tries once, shows the error in the terminal and closes the socket.

### Changed

- UI v0.4.29: the dashboard no longer fetches the ZimaSpace news feed (the setting and the consent dialog are gone), and the
  Custom Install form no longer fills the icon from `icon.casaos.io`: the app shows the bundled default icon until you paste one.
  The browser no longer contacts IceWhale or ZimaSpace hosts on its own.
- UI v0.4.29: dependency batch for the open security alerts (axios, tiptap, dompurify 3, lodash, js-yaml, qs, validator and others).

### Added

- UI v0.4.29: Files has an eye icon that shows hidden files (names that start with a dot). It is off by default and remembered
  in the browser.

## [0.4.22] - 2026-12-22

Release set: core v0.4.22; every other component is unchanged (Gateway v0.4.18, MessageBus v0.4.18, UserService v0.4.18,
LocalStorage v0.4.18, AppManagement v1.3.5, CLI v0.4.19, UI v0.4.28, AppStore v0.4.5).

### Added

- Update from the web UI. The Update button in the UI (disabled in this fork until now) works again for this release set:
  - `GET /v1/sys/version/check` reads `release/release-set.json` from `main` on GitHub and compares the core version with the
    running one, so the red dot and the update dialog (with this changelog's section for the new version) appear when a newer
    set is published. 10 s timeout, TLS, 256 KB cap, no redirects, cached for 1 h (a failure for 5 min); the version string is
    validated strictly. When GitHub cannot be reached the endpoint still answers normally with `need_update = false` and a
    `check_error` message.
  - `POST /v1/sys/update` (admin only: 403 for other users, 401 without a token, 409 while an update runs, 200 "Already up to
    date" when there is nothing newer) downloads `update.sh` from `main` and runs it as the transient systemd unit
    `mycasa-update`, outside the `casaos` service so that the update can restart it. Progress and the final
    `CasaOS upgrade successfully` / `CasaOS upgrade failed` line go to `/var/log/casaos/upgrade.log`, which the UI polls; it
    signs you out when the update succeeded. Nothing from the request reaches the command line.
  - Details and the security notes: [release/UPDATING.md](release/UPDATING.md), [release/NOTES.md](release/NOTES.md).

### Changed

- `POST /v1/sys/update` no longer answers 501 and `GetCasaosVersion` no longer reports the running version as the latest one.
- The stub `/usr/share/casaos/shell/update.sh` ("update is disabled") is no longer shipped. An existing copy on your machine is
  left alone and unused.

## [0.4.21] - 2026-12-22

Release set: core v0.4.21, Gateway v0.4.18, MessageBus v0.4.18, UserService v0.4.18, LocalStorage v0.4.18,
AppManagement v1.3.5, CLI v0.4.19, UI v0.4.28, AppStore v0.4.5. The core binary itself is unchanged apart from its version;
this release only carries the new set.

### Fixed

- AppManagement v1.3.5: "Check then update" no longer downgrades or rewrites an image tag you set yourself. It used to reset
  the image of a store app to the tag the store pins, so if you had bumped the tag in Settings (say `app:1.2.0` while the store
  pins `app:1.0.0`) the click pulled the older image, recreated the container and rewrote the compose file. Now the store's
  tag is applied only when it is strictly newer than yours; otherwise only the images the update check flagged are pulled and
  their containers recreated, and the compose file is left alone. The "update available" flag follows the same rule, so a
  newer local tag no longer shows as an update. `force=true` never overwrites a tag that is not older either. An app that was
  in two configured stores is now resolved against the first store in the config, not a random one.
  Notes: [AppManagement notes](https://github.com/craigmoyle/MyCasa-AppManagement/blob/main/release/NOTES.md).
- UI v0.4.28: failures of an app update were invisible. A failed update now shows an error toast with the backend message
  (the handler read fields that do not exist). A compose app update no longer ends with the wrong "is the latest version!"
  toast: the app list reloads and the toast says "Updated <app>". The spinner is cleared when the update ends or fails.

Known, not changed: a failed `docker compose up` or image pull inside a store update is still reported as done by the
backend (the pull error is published as an event); see the AppManagement notes.

## [0.4.20] - 2026-12-22

Core only. The other components are unchanged from v0.4.19.

### Changed

- The in-app update message (`POST /v1/sys/update`, the 501 answer) points to the `update.sh` on the MyCasa `main` branch.
- The repository is now named MyCasa (was CasaOS). `update.sh`, the release set and the docs use the new repository names.
  Binaries, services, paths, Go module paths and release asset names keep their CasaOS names.
- README and docs rewritten for MyCasa; upstream's marketing README, screenshots and issue-template links are gone.

## [0.4.19] - 2026-12-22

Release set: core v0.4.19, Gateway v0.4.18, MessageBus v0.4.18, UserService v0.4.18, LocalStorage v0.4.18,
AppManagement v1.3.4, CLI v0.4.19, UI v0.4.27, AppStore v0.4.5.

### Added

- Image update awareness (AppManagement v1.3.4 and UI v0.4.27, see below).
- Updating custom and non-store apps from the UI (AppManagement v1.3.4, UI v0.4.27, see below).
- `update.sh` switches the app store source in `/etc/casaos/app-management.conf` to the independent store (see below).

### Fixed

- Upstream #2581: unsafe cast of network stats (`found pointer to free object`). The periodic task and two handlers now copy
  the fields one by one (`model.IOCountersFromGopsutil`).
- Upstream #2606: a failed WebSocket upgrade left a nil connection, and the goroutines that used it killed the whole `casaos`
  process. `ConnectWebSocket` and `WsSsh` now return after a failed upgrade.
- A v2 request without `Content-Type` panicked (the gateway answered 502). It now gets the normal validator answer (400).
- Details, including what was and was not proven, are in [release/NOTES.md](release/NOTES.md).

## [0.4.18] - 2026-12-21

First release of the fork (phase 1): the exact versions the maintainer runs, rebuilt with fixes. Release set:

| Component | Version | Based on upstream |
|---|---|---|
| core | v0.4.18 | v0.4.15 |
| Gateway | v0.4.18 | v0.4.9-alpha4 |
| MessageBus | v0.4.18 | v0.4.4-3-alpha2 |
| UserService | v0.4.18 | v0.4.8 |
| LocalStorage | v0.4.18 | v0.4.4 |
| AppManagement | v1.3.3 | v0.4.10-alpha2 |
| CLI | v0.4.19 | v0.4.4-3-alpha1 |
| UI | v0.4.26 | v0.4.25 |
| AppStore | v0.4.5 | v0.4.5 (content only) |

The CLI was first released as v0.4.19 and had no v0.4.18.

### Security

- MessageBus: WebSocket and Socket.IO need a valid access token from non-loopback callers. Before, any LAN client could
  open `/v2/message_bus/event/{id}` without a token and read every event. UI v0.4.26 sends the token on its Socket.IO
  connection. **An old UI with the new MessageBus loses live updates**, so install both together (`update.sh` does).
- Echo raised to 4.16.x in the Go components. Echo's `RealIP()` stopped trusting `X-Forwarded-For` unless an extractor is set,
  which would have made every request proxied by the Gateway look like loopback and skip JWT. Every router with a loopback
  exemption now sets `e.IPExtractor` and uses `echo-jwt`. Regression tests cover a forged `X-Forwarded-For` from a LAN peer.
- Advisory counts, where they are recorded: UserService went from 22 reachable, 24 package-level and 27 module-level findings
  to none ([notes](https://github.com/craigmoyle/MyCasa-UserService/blob/main/release/NOTES.md)). AppManagement went from 70
  reachable findings (132 module-level) to 17 (26 module-level); what is left is in the Docker and compose libraries and could not
  be raised ([notes](https://github.com/craigmoyle/MyCasa-AppManagement/blob/main/release/NOTES.md)). MessageBus keeps 3 findings
  with no upstream fix ([notes](https://github.com/craigmoyle/MyCasa-MessageBus/blob/main/release/NOTES.md)). No counts are recorded for core, Gateway
  and LocalStorage.

### Changed

- All Go components build with Go 1.26.12 and updated modules.
- Core: the in-app update (`POST /v1/sys/update`) answers 501 and runs nothing, and the version check makes no outbound
  request. The upstream updater would install old upstream versions over this set. The `update.sh` shipped in the tarball is a
  stub that prints the MyCasa command.
- UI: removed the dead `@icewhale/icewhale-files-openapi` dependency, pinned the IceWhale packages to the lockfile, added vitest.
- MessageBus: fixed a deadlock in `Unsubscribe` (it locked once per loop iteration).
- CLI: OpenAPI specs pinned to the service tags above; dropped the docker and compose dependencies.
- Release builds: `release/build.sh` in every repository builds the linux amd64 tarball with the same layout as the upstream
  asset (binary not UPX-packed, so larger). Upstream workflows are disabled; `release-craig.yml` builds and publishes on a
  tag push. Cloud-drive OAuth credentials are optional build inputs and empty in the published core.
- Added `update.sh`: updates an existing CasaOS install to the set, with a full backup, health checks and automatic rollback.

## Release set history after v0.4.18 (by topic)

### Image update awareness (AppManagement v1.3.4, UI v0.4.27)

AppManagement checks, without pulling, whether a newer image exists for every deployed app: store, custom and
`is_uncontrolled` compose apps and standalone containers, on `latest` or on pinned tags. It reports `update_available`
(same tag, new build) and `newer_tag_available` (a newer version tag of the same shape). New API:
`GET /v2/app_management/compose/updates` and `POST /v2/app_management/compose/updates/check`. It sends the message bus event
`app-management:app:image-update-available` once per app, image and new version. Options in `app-management.conf`:
`UpdateCheckEnabled`, `UpdateCheckInterval` (default 12h), `UpdateNotifyWebhook` and `UpdateNotifyFormat` (`ntfy` or `json`).
The UI shows a badge on the app card, a count with a "Check now" button, and a toast. Design and limits:
[AppManagement notes](https://github.com/craigmoyle/MyCasa-AppManagement/blob/main/release/NOTES.md).

### Custom app update (AppManagement v1.3.4, UI v0.4.27)

`PATCH /v2/app_management/compose/{id}` now updates custom and non-store apps: it pulls the services the checker flagged and
recreates only those containers, and leaves the compose file alone. A newer version tag only produces a message, because
pinned tags are never rewritten. Store apps keep the old flow. Store apps marked `is_uncontrolled` are now treated as custom
(before, `PATCH` rewrote their images from the store). The UI shows "Check then update" for uncontrolled apps with an update.

### Store independence (AppStore v0.4.5 content, `update.sh`)

The catalogue (183 apps in the repository) and its images are built and published to GitHub Pages by a workflow, at
`https://craigmoyle.github.io/MyCasa-AppStore/store/main.zip`. Upstream pointed at `casaos.app` and jsDelivr copies of
IceWhale's repository. `update.sh` replaces the `appstore =` line that pointed at `casaos.app`, and the interim Pages URL
used before the rename, and leaves any other store line alone. Details: [STORE.md](https://github.com/craigmoyle/MyCasa-AppStore/blob/main/release/STORE.md).
Also fixed in the catalogue: wrong-case asset URLs and a PsiTransfer port that AppManagement skipped.

### Rename and branches

- The nine forks were renamed from `CasaOS*` to `MyCasa*` (core, Gateway, MessageBus, UserService, LocalStorage,
  AppManagement, CLI, UI, AppStore). GitHub redirects old repository URLs, but GitHub Pages does not: the old store URL
  returns 404 and `update.sh` rewrites it.
- The release line used to live on a `release/craig` branch. It is now `main` in every repository, with upstream's history
  merged in for ancestry. Upstream is end-of-life and `main` does not follow it.
- GitHub Actions moved to v7 (Node 24) on ubuntu-24.04, and Dependabot was added for Actions and dependencies.

## Upstream CasaOS history

Everything below is IceWhale's changelog, unchanged. It stops at 0.4.3; later upstream releases were documented on
[IceWhale's release page](https://github.com/IceWhaleTech/CasaOS/releases).

## [0.4.3]

### Added

- [Disk] Now usb also supports merging to


### Changed

- [File] Solve the installation dependency problem, make the installation more smoothly
- [File] Change the default permissions of the sharing folder

### Fixed

- [System] Fixed  not see wlan iface ([#909](https://github.com/IceWhaleTech/CasaOS/issues/909))
- [System] Terminal font issue fix ([#929](https://github.com/IceWhaleTech/CasaOS/issues/929))
- [File] Fixed the problem of not being able to launch after mounting

### Removed


## [0.4.2]

### Added

- [App] Increase the display of progress during the installation process
- [App] Label whether the current app supports x86 or Pi devices
- [App] Support single app version upgrade
- [File] Support mounting of Google Drive and Dropbox cloud drives
- [System] Support Mint Linux

### Changed

- [File] Optimize the download speed of a single file

### Fixed

- [Share] Fix the samba permission issue 
- [Disk] Fix the problem of disk mount point plus 1 after upgrade ([#770](https://github.com/IceWhaleTech/CasaOS/issues/770))
- [File] Fix the problem of file permission change caused by modifying files in casaos ([#829](https://github.com/IceWhaleTech/CasaOS/issues/829))
- [Share] Fix the problem of files being deleted due to samba uninstallation failure ([#843](https://github.com/IceWhaleTech/CasaOS/issues/843))



## [0.4.1] - 2023-1-19


### Added
- [Disk] Added disk merging feature in storage management (beta) that allows for multiple disks to be merged into a single storage space
- [System] Added option for startpage.com search engine
- [APP] Added app cloning feature in the app's context menu.
### Changed
- [APP] Improved app installation process, including display of the installation process, checks for successful installation, and prompts
- [System] Binary sizes are 40%~60% smaller (thanks to upx)
- [App] Optimization of install and update for certain country.
- [All] Lots of bug fixes

## [0.4.0] - 2022-12-13
### Added

- [Developer] Included `casaos-cli` command tool for debugging
- [Developer] Added message bus for events and actions - Use `casaos-cli message-bus` to manage.
- [Disk] Disk notification in Dashboard
- [System] Restart/shutdown directly from CasaOS Dashboard
### Changed

- [General] CasaOS new logo!
- [App] Redesign of Featured App
- [App] Now you can choose to delete userdata along with app uninstallation

### Security

- [System] Fixed a shell injection issue for better security

### Fixed

- [System] Re-instate default zone0 for CPU Temp ([#694](https://github.com/IceWhaleTech/CasaOS/issues/694))
- [Disk] Fixed storage name with extra `-1` after rebooting ([#698](https://github.com/IceWhaleTech/CasaOS/issues/698))
- [Disk] Fixed disk check so it does not impact disk going into idle ([#704](https://github.com/IceWhaleTech/CasaOS/issues/704))

## [0.3.8] 2022-11-21

### Added
- [System] Add system announcement
- [App] Allow to turn off the display of "Existing Docker Apps" in the settings.

### Changed
- [System] Improve the feedback function, you can submit feedback in the bottom right corner of WebUI.

### Fixed
- [System] Fix CPU Temp for other platforms ([#661](https://github.com/IceWhaleTech/CasaOS/issues/661))

## [0.3.7.1] 2022-11-04

### Fixed

- Fix memory leak issue ([#658](https://github.com/IceWhaleTech/CasaOS/issues/658)[#646](https://github.com/IceWhaleTech/CasaOS/issues/646))
- Solve the problem of local application import failure ([#490](https://github.com/IceWhaleTech/CasaOS/issues/490))

## [0.3.7] 2022-10-28

### Added
- [Storage] Disk merge (Beta), you can merge multiple disks into a single storage space (currently you need to enable this feature from the command line)

### Changed
- [Files] Changed the cache file storage location, now the file upload size is not limited by the system disk capacity.
- [Scripts] Updated installation and upgrade scripts to support more Debian-based Linux distributions.
- [Engineering] Refactored Local Storage into a standalone service as part of CasaOS modularization.

### Fixed
- [Apps] App list update mechanism improved, now you can see the latest apps in App Store immediately.
- [Storage] Fixed a lot of known issues

### Added
- [Storage] Disk merge (Beta), you can merge multiple disks into a single storage space (currently you need to enable this feature from the command line)

### Changed
- [Files] Changed the cache file storage location, now the file upload size is not limited by the system disk capacity.
- [Scripts] Updated installation and upgrade scripts to support more Debian-based Linux distributions.
- [Engineering] Refactored Local Storage into a standalone service as part of CasaOS modularization.

### Fixed
- [Apps] App list update mechanism improved, now you can see the latest apps in App Store immediately.
- [Storage] Fixed a lot of known issues


## [0.3.6] - 2022-09-06

###  Added
- [System] Added power and temperature info to performance widget (Intel)
- [Apps] Custom links can be added to Apps section

### Fixed
- [Apps] Fixed the problem of not being able to modify some App settings ([#510](https://github.com/IceWhaleTech/CasaOS/issues/510))

### Changed
- [System] Architecture optimization. Improved performance.

## [0.3.5] - 2022-08-23

### Added

- [File] Mount the shared samba
- [File] File sharing via Samba
- [System] You can share casaos on Twitter, facebook, reddit

### Changed

- [Disk] Support for mounting existing data disks

### Fixed

- [App] fixed uninstalling imported docker container apps results in wiping ALL your config data from them ([#360](https://github.com/IceWhaleTech/CasaOS/issues/360))

## [0.3.4] - 2022-07-29(UTC)

### Added

- SSH adds port-side options and prompts for connection status. ([#286](https://github.com/IceWhaleTech/CasaOS/issues/286))

### Changed

- Normalize all routes
- Application names now support spaces ([#211](https://github.com/IceWhaleTech/CasaOS/issues/211))

### Removed

- Removed  casaos connect

### Security

- Adjustment of authentication method

### Fixed

- Fixed storage format and remove password error issues ([#344](https://github.com/IceWhaleTech/CasaOS/issues/344) [#357](https://github.com/IceWhaleTech/CasaOS/issues/357))

## [0.3.3] - 2022-07-08(UTC)

### Added

- [System]Add interface call log
- Adding Developing file ([#311](https://github.com/IceWhaleTech/CasaOS/pull/311))
- [App] add new tips for app section.
- [System] UI Configurable function modules: support turning off the search bar and recommended apps module in the settings.
- [System] Custom wallpapers: two new preset wallpapers, support for custom uploads, support for setting images from Files as wallpapers, Also support right click on dashboard to change wallpaper.

### Changed

- [App] Cache app store index and category data
- [System] casaos master program adapted to FHS standards
- [App] Update casaos icons.
- [System] Update translation.

### Removed

- [System] Remove upnp function module
- [System] Remove ddns function module
- [System] Remove search function module
- [System] Remove zerotier function module
- [System] Remove task function module
- [System] Remove file share function module

### Fixed

- [Disk] Fixed hard drive won't hibernate problem ([#202](https://github.com/IceWhaleTech/CasaOS/issues/202))
- [File] Fixed the backspace key that causes the folder to rewind ([#252](https://github.com/IceWhaleTech/CasaOS/issues/252))
- [App] Fixed app logo is not loading when imported. ([#320](https://github.com/IceWhaleTech/CasaOS/issues/320))

## [0.3.2.1] - 2022-06-16(UTC)

### Changed

- [System] Adjusted the display style.

### Fixed

- [System] Fixed the issue of widgets displaying wrongly on mobile devices.
- [App] Fix the problem of application opening failure on non-80 ports ([#283](https://github.com/IceWhaleTech/CasaOS/issues/283) [#280](https://github.com/IceWhaleTech/CasaOS/issues/280))
- [System] Modify port failure problem ([#282](https://github.com/IceWhaleTech/CasaOS/issues/282))
- [App]Modify environment variables disappearing problem([#284](https://github.com/IceWhaleTech/CasaOS/issues/284))
- [System]Fix no update alert([#278](https://github.com/IceWhaleTech/CasaOS/issues/278))
- [System] Fixed some bugs of application cpu usage and memory staging([#272](https://github.com/IceWhaleTech/CasaOS/issues/272))
- [App] Fixed plex and HA network mode error issues ([#299](https://github.com/IceWhaleTech/CasaOS/issues/299))
- [App] Fix application terminal not working ([#266](https://github.com/IceWhaleTech/CasaOS/issues/266))

## [0.3.2] - 2022-06-10

### Added

- [Files] Files can now be selected multiple files and downloaded, deleted, moved, etc.
- [Apps] Support to modify the application opening address.([#204](https://github.com/IceWhaleTech/CasaOS/issues/204))

### Changed

- [Apps] Hide the display of non-essential environment variables in the application.([#196](https://github.com/IceWhaleTech/CasaOS/issues/196))
- [System] Network, disk, cpu, memory, etc. information is modified to be pushed via socket.
- [System] Optimize opening speed.([#214](https://github.com/IceWhaleTech/CasaOS/issues/214))
- [Language] Update language pack [zarevskaya](https://github.com/zarevskaya) [patrickhilker](https://github.com/patrickhilker)
- [System] Interface path adjustment

### Removed

- [Files] Remove the online preview function of PDF files

### Fixed

- [System] Fixed the problem that sync data cannot submit the device ID ([#68](https://github.com/IceWhaleTech/CasaOS/issues/68))
- [Files] Fixed the code editor center alignment display problem.([#210](https://github.com/IceWhaleTech/CasaOS/issues/210))
- [Files] Fixed the problem of wrong name when downloading files.([#240](https://github.com/IceWhaleTech/CasaOS/issues/240))
- [System] Fixed the network display as a negative number problem.([#224](https://github.com/IceWhaleTech/CasaOS/issues/224))
- [System] Fixed the problem of wireless network card traffic display.([#222](https://github.com/IceWhaleTech/CasaOS/issues/222))


## [0.3.1.1] - 2022-05-17

### Fixed

- Fix the data loss problem when importing local applications

## [0.3.1] - 2022-05-16

### Added

- CasaConnect and file add image thumbnail function
- Import of docker applications
- List support custom sorting function
- CasaConnect gives priority to LAN connections
- USB auto-mount switch (Raspberry Pi is off by default)
- Application custom installation supports Docker Compose configuration import in YAML format
- You will see the new version changelog from the next version
- Added live preview for icons in custom installed applications

### Changed

- Application data is no longer saved to the database
- Optimize app store speed issues
- Optimize the way WebUI is filled in
- Image preview has been completely upgraded and now supports switching between all images in the same folder, as well as dragging, zooming, rotating and resetting.
- Added color levels to the CPU and RAM charts
- Optimized the display of the Connect friends list right-click menu
- Change the initial display directory to /DATA

### Removed

- Historical Application Data

### Fixed

- Fixed the problem that some Docker CLI commands failed to import
- Fix the problem that the application is not easily recognized in /DATA/AppData directory and docker command line after installation, it will be shown as application name
- Fix Pi-hole installation failure
- Fixed the issue that the app could not be updated using WatchTower
- Fixed the problem that the task status was lost after closing Files when there was an upload task

## [0.3.0] - 2022-04-08

### Added

- Add CasaConnect function, now you can share private files peer-to-peer with your friends.
- Add a widget for network traffic monitoring.
- 12 new popular apps added to App Center

### Changed

- Updated the sidebar of Files.
- Updated the initial directory of Files to the Root directory.
- Armbian 22.02 armhf/arm64/amd64 platform tests passed [@igorpecovnik ](https://github.com/igorpecovnik)
- Elementary OS 6.1 Jólnir amd64 platform tests passed [@alvarosamudio ](https://github.com/alvarosamudio)

### Fixed

- Fix an issue in Files where the backspace button would trigger a return to the previous level of the directory when creating a folder.
- Fix the display problem of application list in CPU widget.
- Fix the problem that the ipv6 of the application cannot be opened

### Removed

- Interfaces related to "zerotier"

## [0.2.10] - 2022-03-10

### Added

- Added CasaOS own file manager, now you can browse, upload, download files from the system, even edit code online, preview photos and videos through it. It will appear in the first position of Apps.
- Added CPU core count display and memory capacity display.

### Changed

- Optimized the rendering performance of the home page.
- Optimized the internationalization display of the time widget.
- Show the icon of the stopped application as gray.
- Unify the animation of the drop-down menu.
- Optimize the display of the application drop-down menu.
- Replaced the default font to optimize the display.

### Fixed

- Fix the problem of failed to create storage space

## [0.2.9] - 2022-02-18

### Added

- Add a simple notification function

### Changed

- Custom installation of new parameters(Capabilities,Hostname,Privileged)
- Update front-end translation [@SemVer](https://github.com/zarevskaya) [@koboldMaki](https://github.com/koboldMaki) [@sgastol](https://github.com/sgastol) [@delki8](https://github.com/delki8)

- Modify the default location and name of the usb mount

### Fixed

- Fix the problem of being indexed by search engines
- Fix some style display issues
- Solve hard drive can't be formatted, can't finish adding storage

## [0.2.8] - 2022-01-30

### Added

- Add USB disk device display

### Changed

- Update translation [@baptiste313](https://github.com/baptiste313) [@thueske](https://github.com/thueske)
- Compatible with more types of drives

### Fixed

- Fix the language initialization bug
- Fix the problem that the login page could not be displayed
- Fix missing translated content

## [0.2.7] - 2022.01.26

### Changed

- Apply multilingual support

### Security

- Fix an injectable execution bug

## [0.2.6] - 2022.01.26

### Added

- Add a bug report panel.
- App Store apps start supporting multiple languages

### Fixed

- Fix a disk that cannot be formatted under certain circumstances

## [0.2.5] - 2022.01.24

### Added

- Storage Manager

### Changed

- Update Disk widget
- Update language files [@ImOstrovskiy](https://github.com/ImOstrovskiy) [@baptiste313](https://github.com/baptiste313)

### Fixed

- File synchronization issues
- Fix the app store classification problem

## [0.2.4] - 2021.12.30

### Changed

- Brand new App Store
- Optimize request method

### Fixed

- Fix Sync panel width display error.
- Fix App panel width display error.

## [0.2.3] - 2021.12.11

### Added

- Add detailed CPU and memory statistics.
- Add the multi-language function and add Chinese translation.
- Add the function to modify the search engine.
- Add the function of modifying the WebUI port

### Changed

- Update update script
- Preprocessing usb automounting

### Fixed

- Volume path problem when customizing the installation of applications
- Fix Cpu and Ram usage display error
- Fix translation errors
- Fixed an error when importing and exporting appfile.

## [0.2.2] - 2021.12.02

### Changed

- UI adjustment

### Fixed

- Fix the problem of data display error when manually installing apps
- Fix some spelling problems
- Fix the bug of synchronization module

## [0.2.1] - 2021.11.25

### Fixed

- Fix Sync display error
- Fix Sync Downoad url error
- Fix Smart Block display error
- Fix widgets settings dispaly error
- Fix  application installation path error

## [0.2.0] - 2021.11.25

### Added

- Add sync function


## [0.1.11] - 2021.11.10

### Changed

- Adaptation of cell phone terminals
- Optimize user experience
- Replaced the default background
- Optimized the display performance and fixed some bugs

### Fixed

- Resolve application installation path errors

## [0.1.10] - 2021.11.04

### Added

- Add application terminal
- Add application logs
- Add system logs
- Add App Store for installation

## [0.1.9] - 2021.11.01 [YANKED]

## [0.1.8] - 2021.10.27

### Added

- Add system terminal
- Add the ability to modify the user name and password

### Changed

- Experience optimization
- Improve single user management function
- Fixed Disk widget display error
- Fixed Username display error after change
- Adaptation for mobile access

## [0.1.7] - 2021.10.22

### Added

- Add user authentication module, Login page and initialization page.

### Fixed

- Fix the problem that the application could not start after the system restarted.
- Home storage space data display exception
- Script override causes application loss after installation
- Fix docker network error

## [0.1.6] - 2021.10.19

### Added

- Add app icon auto-fill via docker image name.
- Add a file selector for app install.

### Changed

- Modify import reminder.
- Optimize the application installation process

### Fixed

- Fixed an issue with the app were it would disappear when the app was modified.
- Fixed device selector default dir to /dev

## [0.1.5] - 2021.10.15

### Added

- Add CPU RAM Status with widget
- Add Disk Info with widget
- Realize automatic loading of widgets

### Changed

- Enhance the Docker cli import experience and automatically fill in the folders that need to be mounted

### Removed

- Remove Weather widget.

### Fixed

- AppFile upload does not pass verification
- The setting menu of the app is displayed abnormally when the browser window is too narrow
- The port is occupied and the program cannot start
- Fix display bugs when windows size less than 1024px

## [0.1.4] - 2021.09.30

### Added

- Import and export of application configuration files
- Automatic parsing of docker commands

### Changed

- Improve the program release process
- Application installation process UX/UI optimization

### Fixed

- Authentication failure during the operation, resulting in the need to re-login

## [0.1.3] - 2021.09.29 [YANKED]

## [0.1.2] - 2021.09.28

### Fixed

- Application modification and new creation failure issues

## [0.1.1] - 2021.09.27

## [0.1.0] - 2021.09.26

### Added

- Application Center

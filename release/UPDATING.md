# Updating MyCasa (craigmoyle release set)

`update.sh` moves an **already installed** CasaOS (installed with IceWhale's official installer: amd64, Debian/Ubuntu, systemd)
to the release set in [`release-set.json`](release-set.json). It applies the release tarballs the same way the official
installer does (extract, migration scripts, copy files, setup scripts, start services), but takes a full backup first and
rolls back automatically if anything fails.

If CasaOS is not installed yet, install the official one first, then run this script.

## Update

Download the script, look at it, run it (it asks before it changes anything):

```bash
curl -fsSLo update.sh https://raw.githubusercontent.com/craigmoyle/MyCasa/main/update.sh
sudo bash update.sh --check     # installed vs target versions; changes nothing
sudo bash update.sh             # the update
```

Use `tmux`/`screen` if you are on SSH. The script ignores a dropped connection and keeps going, but you will not see the output.

The one-liner `curl -fsSL .../update.sh | sudo bash` also works (it asks for confirmation on the terminal). Add `-s -- --yes` after
`bash` to skip the question.

What happens, in order:

1. Preflight: amd64, Debian/Ubuntu, systemd, Docker **running**, free disk space, no other update running.
2. Downloads all 9 assets from `https://github.com/craigmoyle/<Repo>/releases/download/<tag>/` and verifies each against the
   `.sha256` file published next to it. Nothing on your system is touched until every asset has verified.
3. Stops the 7 CasaOS services (reverse dependency order), then backs up to `/var/backups/casaos/<UTC timestamp>/`.
4. Runs the migration scripts, copies the files, runs the setup scripts (same order as the official installer).
5. Switches the app store source (see [App store](#app-store-source)).
6. Starts the services in dependency order and checks them: `systemctl is-active`, no crash loop, and HTTP checks through the
   gateway (`/ping`, `/v1/sys/version/current`, users, message bus, app management).
7. On **any** failure after the backup started it restores the backup, starts the old version and tells you so.

Afterwards: **log in again** (the user-service signing key is regenerated, so old sessions are invalid) and **hard-refresh the
browser** (Ctrl+Shift+R) to load the new UI.

Running it again when everything is already current says so and exits 0. `--force` re-applies anyway.

## Update from the web UI

From v0.4.22 the UI's Update button works again. When a newer release set is published (the core version in
[`release-set.json`](release-set.json) on `main` is higher than the one running), the settings icon in the top bar gets a red dot,
and Settings -> Update shows the changelog section of the new version. **Upgrade Now** runs the same `update.sh` as above.

How it works:

1. The core checks `https://raw.githubusercontent.com/craigmoyle/MyCasa/main/release/release-set.json` (and `CHANGELOG.md`),
   at most once an hour. Offline it simply shows no update. The core version is the version of the set: every change to the set
   bumps it.
2. `POST /v1/sys/update` is **admin only**. It refuses (409) while another update runs and does nothing (200, "Already up to date")
   when no newer set is published.
3. Otherwise it starts the transient systemd unit `mycasa-update` (a separate cgroup, so the update can stop and restart
   `casaos.service`). The unit downloads `https://raw.githubusercontent.com/craigmoyle/MyCasa/main/update.sh` and runs
   `bash update.sh --yes`, appending everything it prints to `/var/log/casaos/upgrade.log` (reset at the start of each update).
4. The UI shows that log. While the services restart (about 2-3 minutes) it says so; the log cannot be read then. When they are
   back, the UI reloads into the sign-in page (the user-service signing key is regenerated, so old sessions are invalid). The last
   line of the log is `CasaOS upgrade successfully`.

If it fails, `update.sh` restores the backup by itself (same as on the command line) and the log ends with `CasaOS upgrade failed`.
The UI shows an error; if the services had already restarted, it says after you sign in that the update did not complete. Details
are in the same log and in `/var/log/casaos-update.log`; an interrupted update is handled as described under [Roll back](#roll-back).

This behaviour needs UI v0.4.30 (MyCasa v0.4.24) in the page that starts the update. Older UIs keep a spinner after a successful
update: wait a few minutes, hard-refresh and sign in, or update from the command line.

```bash
systemctl status mycasa-update        # only exists while an update runs
tail -f /var/log/casaos/upgrade.log   # what the UI shows
journalctl -u mycasa-update           # the wrapper's own errors
```

There is no setting to turn it off: only an admin can start it, and the UI only offers it when a newer set exists.
See the [security notes](NOTES.md#update-from-the-web-ui-security-notes) for what that means.

## Check

```bash
sudo bash update.sh --check        # works without root too
casaos -v; casaos-gateway -v; casaos-cli version
sudo bash update.sh --list-backups
tail -n 100 /var/log/casaos-update.log
```

`--check` also tells you whether each release asset is published yet (HTTP 404 = tag not pushed / workflow not finished).

## Roll back

```bash
sudo bash update.sh --list-backups
sudo bash update.sh --rollback              # latest backup
sudo bash update.sh --rollback 20250101T120000Z   # a specific one
```

Rollback restores `/etc/casaos`, `/var/lib/casaos` (databases, UI, app store), `/usr/share/casaos`, the binaries and systemd
units from the backup, restarts the services and health-checks them. Everything changed **since** that backup (new users, setting
changes, apps installed through CasaOS) is reverted too. Before restoring, a safety copy of the current state is saved as
`<timestamp>-pre-rollback`, so a rollback can itself be undone with `--rollback <that id>`.

If an update was killed halfway (power cut, `kill -9`), the next `update.sh` refuses to start and tells you to run
`sudo bash update.sh --rollback`.

The 5 newest backups are kept (`CASAOS_BACKUP_KEEP=N` to change); each is roughly 80-120 MB.

## What is preserved

- **Docker, containers, images, volumes, `/DATA`**: never touched. Containers keep running during the update (same container id,
  uptime not reset). The script refuses to run when Docker is not running rather than updating blind.
- `/etc/casaos/*.conf`, `gateway.ini` (your settings), and a customised `/etc/casaos/env` (the tarball only ships a placeholder).
  The one exception is the `appstore =` line of `app-management.conf` described below; nothing else in your conf files is edited.
- Databases and user data under `/var/lib/casaos` (users and password hashes, installed-app records, custom user config,
  downloaded app stores, storage settings).
- Samba shares and anything outside the CasaOS files.

What is replaced: the CasaOS binaries, systemd units, `/usr/share/casaos`, `/etc/casaos/*.sample` and `start.d`, the UI
(`/var/lib/casaos/www` is replaced as a whole so old JS bundles do not pile up) and the default app store
(`/var/lib/casaos/appstore/default`).

## App store source

Upstream's default store (`https://casaos.app/store/main.zip`, IceWhale's host) is replaced by this fork's copy,
`https://craigmoyle.github.io/MyCasa-AppStore/store/main.zip` (see the MyCasa-AppStore repo, `release/STORE.md`).
In `/etc/casaos/app-management.conf` the update:

- replaces an `appstore = https://casaos.app/store/main.zip` line with `appstore = https://craigmoyle.github.io/MyCasa-AppStore/store/main.zip`;
- likewise replaces the interim `https://craigmoyle.github.io/CasaOS-AppStore/store/main.zip` (the Pages URL before the repo was renamed to MyCasa-AppStore; it now returns 404);
- keeps every other `appstore =` line you (or the installer) have, e.g. the big-bear one: remove it yourself if you do not want it;
- does nothing when there is no such line (you already changed it) or the file does not exist, and never adds a duplicate, so
  running the update again is harmless;
- is part of the backup: `/etc/casaos` is saved before and restored by `--rollback` (the old store line comes back).

`--check` tells you whether the switch is pending. The app store content that is already downloaded under `/var/lib/casaos/appstore`
is kept; app-management refreshes it from the new URL (it checks every 10 minutes after start).

## New options in `app-management.conf` (image update check)

AppManagement v1.3.4 can check, without pulling anything, whether newer images exist for your apps
(`GET /v2/app_management/compose/updates`, shown in the UI). The conf **sample** that ships with it
(`/etc/casaos/app-management.conf.sample`) is refreshed by the update, but an existing `app-management.conf` is never overwritten, so
yours does not list the new keys. That is fine: **when a key is absent the compiled-in default applies** (covered by
`pkg/config` tests in MyCasa-AppManagement): `UpdateCheckEnabled = true`, `UpdateCheckInterval = 12h` (first check about 2 minutes
after start, minimum 1h), no webhook. To change them add the keys under `[app]` in `/etc/casaos/app-management.conf` (see the sample for
the comments), e.g. `UpdateCheckEnabled = false` to switch the check off, then `sudo systemctl restart casaos-app-management`.
The check only talks to the image registries your apps already use (anonymous HEAD/tag-list requests).

## Backups of your data

`update.sh` only backs up what it changes (CasaOS itself), on the same disk. For a nightly backup of your app data to a NAS,
see [BACKUP.md](BACKUP.md).

## Notes and limits

- No network access except to the release URLs above (the shipped migration scripts normally call ipconfig.io and may download
  IceWhale migration tools; the script runs them with `curl`/`wget` disabled, so a migration that would need a download fails and
  rolls back instead). No telemetry, nothing is piped into a shell at runtime.
- Checksums are published next to the assets, so they catch corruption and partial downloads, not a compromised release. Review the
  release before updating if that matters to you.
- Installs older than the 0.4 line (needing IceWhale's 0.3.x migration tools) are not supported: the update fails and rolls back.
- Test overrides: `CASAOS_LOCAL_ASSETS=/dir` (tarballs + `.sha256` in a directory instead of downloading),
  `CASAOS_RELEASE_BASE_URL=http://host:port` (default `https://github.com/craigmoyle`).
- Tests: `release/test/lint.sh`, `release/test/unit.sh` (no root needed), `release/test/e2e-orbstack.sh` (OrbStack VMs, see header).

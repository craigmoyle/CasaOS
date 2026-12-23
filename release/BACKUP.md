# Backups to a NAS

[`backup.sh`](../backup.sh) backs up a MyCasa box every night at 03:30 to a folder on a mounted NFS or SMB share, and restores
from it. It is one script, independent of `update.sh` and of the release set.

## Set up

Mount the share first (`/etc/fstab`). The backup folder must be on it; its parent must already exist.

```bash
curl -fsSLo backup.sh https://raw.githubusercontent.com/craigmoyle/MyCasa/main/backup.sh
sudo bash backup.sh install /mnt/video/backup          # optional: --notify https://ntfy.sh/your-topic
sudo mycasa-backup plan                                # what is saved, what stops, what is NOT covered
sudo systemctl start mycasa-backup                     # first backup now
journalctl -u mycasa-backup -f                         # watch it (in another terminal)
```

`install` needs `docker`, `zstd`, `python3`, `flock` and `curl`.

The installed copy does not update itself. To refresh it (keeps the folder and the `--notify` URL):

```bash
curl -fsSLo backup.sh https://raw.githubusercontent.com/craigmoyle/MyCasa/main/backup.sh &&
  sudo bash backup.sh install "$(sudo sed -n 's/^DEST=//p' /etc/mycasa-backup.conf)"
```

## Check that it works

```bash
cat /var/lib/mycasa-backup/STATUS        # last_result, last_ok_utc, message (no sudo needed)
sudo mycasa-backup list                  # runs on the NAS
systemctl list-timers 'mycasa*'
journalctl -u mycasa-backup --since yesterday
```

## When a backup fails or goes stale

A second timer runs `mycasa-backup check` daily at 12:00 and 3 minutes after boot. It reports when the last run failed, or when
there has been no good run for 36 hours.

- **Dashboard.** A card shows a row `MyCasa backup FAILED` or `Backups are STALE`. The card is headed **"Found a new drive"**:
  disk notices are the only kind the unchanged UI keeps, so the script borrows one. Closing the card also closes any real
  disk notices on it. A good run removes the row.
- **`--notify <url>`** (optional): a plain POST (ntfy style) with the box's host name and the reason. Do not put secrets in the URL.
- `systemctl status mycasa-backup` shows the failed unit, and `STATUS` has the reason.

There is no email. If the box is off or the dashboard is never opened, only `--notify` reaches you, and nothing can report a
box that is off.

## What is saved

`/etc/casaos`, `/var/lib/casaos` and every folder in `/DATA/AppData`, with numeric owners, permissions, symlinks (as links,
never followed) and extended attributes/ACLs. The CasaOS SQLite databases are copied with SQLite's online backup, so CasaOS
keeps running.

Left out, because the apps regenerate them (the folder is kept, its contents are not), relative to `/DATA/AppData`:

- `jellyfin/config/cache`
- `jellyfin/config/data/transcodes`
- `plex/config/Library/Application Support/Plex Media Server/Cache`
- `plex/config/Library/Application Support/Plex Media Server/Crash Reports`
- `tautulli/config/cache`

**Not saved:** media and anything else under `/DATA`, named Docker volumes, bind mounts outside `/DATA/AppData` (`plan` lists
both), other disks mounted inside an app folder, Docker images, `/etc/fstab`, Samba/rclone system files, the operating system
and its users.

## Downtime

Apps are stopped one folder at a time, only the running containers that can write to it, archived to `/var/tmp`, then started
again. The NAS is written after everything is running. CasaOS itself does not stop.

Downtime per app is the stop, plus the archive, plus the start. A container that ignores the stop signal is killed after 60
seconds, which adds that minute. Containers that share a folder stop together. An app spread over **two** AppData folders (say
a database in one and the web app in another) is archived one folder at a time, so the two copies are seconds apart.

## How long backups are kept

The last 7 complete runs made by this installation. A run is complete only once its manifest is written and every file has been
read back from the NAS and checksummed. A failed run deletes nothing; what it managed to copy stays as `<id>.partial` until a
later run succeeds. Runs from another installation (before a rebuild) are never deleted; remove them by hand.

Seven days is also the window for noticing damage: an app whose data was wiped or corrupted still backs up "successfully".

## Restore

```bash
sudo mycasa-backup list
sudo mycasa-backup restore <ID> plex        # one app (its AppData folder)
sudo mycasa-backup restore <ID> --core      # only CasaOS: users, settings, installed apps
sudo mycasa-backup restore <ID>             # everything
```

The archives are fetched, checked and extracted next to the targets before anything stops. Current data is **moved aside, never
deleted**, to `/DATA/AppData.pre-restore-<time>`, `/var/lib/casaos.pre-restore-<time>` and `/etc/casaos.pre-restore-<time>`.
Delete those yourself once you are happy. Containers that were not running are not started. A `--core` or full restore reverts
users, settings and installed apps to the backup; the web UI files and the installed-version record stay as they are.

### After losing the disk

1. Install Debian 12, then CasaOS with the **upstream** installer, then run [`update.sh`](UPDATING.md). This repository has no
   installer of its own, and `update.sh` cannot do a fresh install. The upstream project is end of life, so its installer may
   stop working; that is the weak point of this plan.
2. Restore your `/etc/fstab` NAS line by hand and mount the share.
3. `sudo bash backup.sh install /mnt/video/backup`, then `sudo mycasa-backup list`.
4. `sudo mycasa-backup restore <ID>` with the last good ID from **before** the loss. It asks you to type `trust`, because the new
   box has no checksum record (see below).
5. A full restore runs `docker compose up -d` for each installed app that has no containers. Images are downloaded again, so
   you may get newer versions. As CasaOS does, it leaves out devices this box does not have (it says which) and adds the
   global environment variables (`/etc/casaos/env`). The stored compose file is not changed. A missing device is left out
   even if you meant it to be there, such as an unplugged USB stick.
6. Log in with your old account and check the apps.

## Security: what this protects and what it does not

The archives contain your secrets: password hashes, API tokens, app databases. They are **not encrypted**.

- Folders are `0700` and files `0600`. With root squash (usual on a NAS) they belong to `nobody`, so anything the NAS maps to
  that user, including root on any other NFS client, can read and change them.
- File modes do not bind the NAS itself: its administrator, and SMB or other shares of the same folder, can read them
  according to the NAS's own permissions. Over NFSv4 without Kerberos the traffic is not encrypted.
- If the parent share is world-writable (`0777`), anyone with access to it can rename or delete the `backup` folder. Restrict
  the folder on the NAS, or better, use a separate share that only this box can mount.
- A restore runs as root, so a replaced archive could take over the box. Every run's checksums are also kept on the box
  (`/var/lib/mycasa-backup/sums`), and a restore **refuses** an archive that differs. Without that record (a rebuilt box) you
  must type `trust` or pass `--trust-unverified`. Archives with paths outside the expected folders are refused either way, but
  that does not make an untrusted archive safe: it can still contain anything inside them.
- A single NAS in the same house is not an off-site copy.

## Remove

```bash
sudo mycasa-backup uninstall      # timers, script and config; backups and checksum records are kept
```

## Tests

`release/test/backup.sh` (no root, Docker or NAS needed; see its header).

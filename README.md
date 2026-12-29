# Linux User Management & Automated Backup

Bash automation for two everyday sysadmin jobs:

1. **Provisioning users and groups** from a config file — idempotently,
   with least-privilege defaults (home directories `750`, sudo only when
   explicitly flagged, accounts created locked, no hardcoded passwords).
2. **Automated backups** — timestamped `tar.gz` archives with SHA-256
   checksums, retention cleanup, a verification script, and a safe
   restore script, schedulable with cron.

Every script supports `--help` and `--dry-run` (where it changes
anything), logs with timestamps, and uses `set -euo pipefail` so it
stops at the first error instead of ploughing on.

## Architecture / flow

```
config/users.conf ──► scripts/create-users.sh ──► groups + locked users
                                                  (home 750, sudo opt-in)

config/backup.conf ─► scripts/backup.sh ──► backup-YYYYMMDD-HHMMSS.tar.gz
        ▲                    │               + .sha256 checksum
        │                    └─► retention: delete own archives older
   cron/backup.cron               than N days (backup dir only)

backup-*.tar.gz ────► scripts/verify-backup.sh ──► checksum + listing OK?
backup-*.tar.gz ────► scripts/restore.sh ────────► extract to target dir
                                                  (confirm / --yes)
```

| Path | Purpose |
|---|---|
| `scripts/create-users.sh` | Create users/groups from `config/users.conf` |
| `scripts/backup.sh` | Timestamped backup + checksum + retention |
| `scripts/verify-backup.sh` | Verify checksum and archive integrity |
| `scripts/restore.sh` | Restore an archive to a target directory |
| `config/users.conf` | Example user list (**customise**) |
| `config/backup.conf` | Example backup settings (**customise**) |
| `cron/backup.cron` | Example schedules + install instructions |

## Prerequisites

- Linux with Bash 4+, GNU `tar`, `sha256sum`, `find` (standard on
  Debian/Ubuntu and RHEL-family systems)
- Root (`sudo`) only for actually creating users, and for backing up
  directories your user cannot read
- No other dependencies; nothing to install

Clone and make the scripts executable:

```bash
git clone <your-repo-url> linux-user-backup
cd linux-user-backup
chmod +x scripts/*.sh
```

## Usage

### 1. Create users

Edit `config/users.conf` (format: `username:primary_group:supplementary_groups:sudo:shell`):

```
alice:developers:-:no:/bin/bash
bob:developers:docker:no:/bin/bash
opsadmin:ops:-:yes:/bin/bash
appservice:app:-:no:/usr/sbin/nologin
```

Preview first — dry-run needs no root and changes nothing:

```bash
./scripts/create-users.sh --dry-run
```

Sample output (abridged):

```
[2026-01-01 10:00:00 +0530] [INFO] DRY-RUN mode: no users or groups will be created.
[2026-01-01 10:00:00 +0530] [INFO] + groupadd developers
[2026-01-01 10:00:00 +0530] [INFO] + useradd -m -d /home/alice -s /bin/bash -g developers alice
[2026-01-01 10:00:00 +0530] [INFO] + chmod 750 /home/alice
[2026-01-01 10:00:00 +0530] [INFO] Done. Created: 4, skipped (already existed): 0, dry-run: 1
```

Then apply for real:

```bash
sudo ./scripts/create-users.sh
```

Running it again is safe: existing users/groups are skipped
(idempotent). New accounts are **locked** — set a password manually
with `sudo passwd alice`, or install the user's SSH public key.
Sudo is granted only to users flagged `sudo=yes` (added to the
`sudo` or `wheel` group, whichever the distro uses).

### 2. Back up

Edit `config/backup.conf` — set `BACKUP_DIR`, `SOURCE_DIRS`
(comma-separated), `RETENTION_DAYS`, and `LOG_FILE`. Then:

```bash
./scripts/backup.sh --dry-run    # preview: writes/deletes nothing
./scripts/backup.sh              # real run
```

Sample output (abridged):

```
[2026-01-01 02:00:01 +0530] [INFO] Source: /etc/myapp
[2026-01-01 02:00:01 +0530] [INFO] Destination: /var/backups/myapp/backup-20260101-020001.tar.gz
[2026-01-01 02:00:02 +0530] [INFO] Backup created: /var/backups/myapp/backup-20260101-020001.tar.gz (12M)
[2026-01-01 02:00:02 +0530] [INFO] Checksum written: /var/backups/myapp/backup-20260101-020001.tar.gz.sha256
[2026-01-01 02:00:02 +0530] [INFO] Retention cleanup done. Old backups removed: 1
```

You can also run it ad-hoc without a config file:

```bash
./scripts/backup.sh --source /tmp/data --dest /tmp/backups --retention-days 7
```

Retention deletes only `backup-*.tar.gz` files (and their checksums)
directly inside `BACKUP_DIR` that are older than `RETENTION_DAYS`
(`0` = keep everything). Archives are written to a temp file and
renamed into place, so an interrupted run never leaves a
half-written backup that looks valid, and archive permissions are `600`.

### 3. Verify a backup

```bash
./scripts/verify-backup.sh /var/backups/myapp/backup-20260101-020001.tar.gz
./scripts/verify-backup.sh --list /var/backups/myapp/backup-20260101-020001.tar.gz
```

Checks the SHA-256 checksum against the `.sha256` file, proves the
archive can be listed end to end, and reports the entry count.
`--compare` additionally reports which archived files no longer exist
on disk. Exit status is non-zero on any failure, so it works in cron
and monitoring.

### 4. Restore

Always restore to a scratch directory first and inspect, rather than
extracting over live data:

```bash
# Preview what would be extracted:
./scripts/restore.sh --archive /var/backups/myapp/backup-20260101-020001.tar.gz \
    --target /tmp/restore-test --dry-run

# Real restore (prompts if the target is non-empty; --yes skips the prompt):
./scripts/restore.sh --archive /var/backups/myapp/backup-20260101-020001.tar.gz \
    --target /tmp/restore-test
```

Archives store paths relative to `/` (e.g. `etc/myapp/app.conf`), so
the tree is recreated under the target (`/tmp/restore-test/etc/myapp/...`).
Use `--strip-components N` to drop leading path components. Restore
verifies the checksum first, rejects archives containing absolute
paths or `..` traversal, never deletes anything, and refuses to
extract directly into system directories such as `/etc`.

### 5. Schedule with cron

See `cron/backup.cron` for commented daily/6-hourly/weekly examples
and install instructions (personal crontab vs `/etc/cron.d`, including
the user-column difference). Test the exact command by hand first.

## Safety notes

- **Dry-run first**, every time you change a config: all mutating
  scripts support it.
- **Test your restore.** A backup that has never been restored is a
  hope, not a backup. Verify checksums regularly (the cron file
  includes an example) and do a scratch restore after setup.
- **No passwords in config or code.** Accounts are created locked;
  set passwords manually or use SSH keys.
- **Least privilege:** sudo only where flagged, homes `750`, archives
  `600`, service accounts get `nologin` shells.
- **Retention is scoped:** cleanup only matches this tool's own
  archive names directly inside `BACKUP_DIR`, and the script refuses
  system directories as the backup destination. Still, keep
  `BACKUP_DIR` dedicated to backups.
- **Off-server copies:** a backup on the same disk dies with the disk.
  Sync `BACKUP_DIR` elsewhere (another host, object storage) for real
  protection — that step is intentionally left to your environment.

## What to customise

1. `config/users.conf` — your real users, groups, and who (if anyone)
   gets sudo.
2. `config/backup.conf` — `BACKUP_DIR`, `SOURCE_DIRS`,
   `RETENTION_DAYS`, `LOG_FILE`, archive prefix.
3. `cron/backup.cron` — project path, schedule, and user; then install
   it as described in the file.
4. Optionally: off-server sync of `BACKUP_DIR`, and alerting on
   non-zero exit codes from `backup.sh` / `verify-backup.sh`.

# backuper

Dockerized backup service. Runs on any machine (Raspberry Pi, VPS, laptop) and backs up remote projects via SSH on a configurable cron schedule.

## How it works

- **Database**: dumps Postgres directly over SSH (no temp file on the remote), saves a timestamped `.sql.gz` locally, and prunes dumps older than a configurable retention window.
- **Security reports**: pulls the daily security report and the SSH/fail2ban journal that the OVH VPS writes to `/var/log/secreport`, so there is a copy an attacker on the VPS cannot erase. The run fails (and logs the lines) if the newest report flags an unknown SSH key or a changed sensitive file, or if it is more than a day old.
- **Telegram alerts**: a message when any project backup fails, when no successful run happened for over 30 hours, and on suspicious access to the VPS (see below).
- **Uploads/files**: syncs a live mirror with `rsync --delete`, but before deleting anything locally it moves displaced files into a dated archive directory. Storage cost = one full copy of current files + N days of delta (only what changed or was deleted). On the first run it does a full download; subsequent runs transfer only differences.

## Prerequisites

- Docker and Docker Compose
- SSH key pair with access to the remote host (key-based auth, no password)
- An external partition or dedicated directory for backup storage

## Setup

**1. Clone and configure**

```bash
git clone <repo-url>
cd backuper
cp env.example .env
# Edit .env — fill in BACKUP_LOCATION, QC_REMOTE_HOST, and any other vars
```

**2. Place your SSH private key**

```bash
cp ~/.ssh/your_key ssh/id_rsa
# The file is gitignored — never committed
```

The key must grant access to the remote host as the user specified in `QC_REMOTE_USER`.

**3. Point to your backup directory**

If your external partition is already mounted at `/mnt/data`, use a dedicated subdirectory:

```
BACKUP_LOCATION=/mnt/data/backups
```

Docker only mounts this exact path into the container — it has no access to anything else under `/mnt/data`. All script operations (rsync deletes, find prunes, mkdir) are scoped to paths inside this directory.

**4. Start the service**

```bash
docker compose up -d
docker compose logs -f
```

The service waits for the cron schedule (default: 3 AM daily). To run immediately:

```bash
docker compose exec backuper /opt/backuper/run-all.sh
```

## Configuration (`.env`)

| Variable | Default | Description |
|---|---|---|
| `TZ` | — | Timezone (e.g. `Europe/Madrid`) |
| `BACKUP_CRON` | `0 3 * * *` | Cron schedule for backups |
| `BACKUP_LOCATION` | — | Host path to mount as `/backups` |
| `QC_REMOTE_HOST` | — | OVH host IP or hostname |
| `QC_REMOTE_USER` | `debian` | SSH user on the remote |
| `QC_REMOTE_BASE_PATH` | `/home/debian/quierocambiarlo` | Project root on the remote |
| `QC_DB_CONTAINER` | `quierocambiarlo-database-1` | Docker container name for Postgres |
| `QC_DB_USER` | `basic` | Postgres superuser for `pg_dumpall` |
| `QC_DB_RETENTION_DAYS` | `30` | Days to keep database dumps |
| `QC_UPLOADS_RETENTION_DAYS` | `30` | Days to keep displaced files in the uploads archive |
| `SEC_REMOTE_HOST` | — | VPS host (the same as `QC_REMOTE_HOST`) |
| `SEC_REMOTE_USER` | `debian` | SSH user on the remote |
| `SEC_REMOTE_PATH` | `/var/log/secreport` | Folder with the reports on the remote |
| `SEC_RETENTION_DAYS` | `365` | Days to keep pulled reports and journals |
| `TELEGRAM_BOT_TOKEN` / `TELEGRAM_CHAT_ID` | — | Bot and chat for alerts (both required) |
| `SEC_WATCH_CRON` | `*/10 * * * *` | Schedule of the VPS access watch (only runs when `SEC_REMOTE_HOST` is set) |
| `PF_REMOTE_HOST` | — | Pirfila host IP or hostname |
| `PF_REMOTE_USER` | `debian` | SSH user on the remote |
| `PF_DB_CONTAINER` | `pirfila-pirfila-database-1` | Docker container name for Postgres |
| `PF_DB_USER` | `pirfila` | Postgres user for `pg_dump` |
| `PF_DB_NAME` | `pirfila` | Database to dump |
| `PF_DB_RETENTION_DAYS` | `30` | Days to keep database dumps |

## VPS access watch

`scripts/watch/vps-watch.sh` runs every 10 minutes with one read-only SSH call and alerts on Telegram when:

- a login is not by key, not by `debian`, or uses a key that is not in `authorized_keys`;
- a root session opens;
- a personal key logs in from an IP it never used before (the home IP is dynamic, so this fires when it changes; the GitHub deploy key is instead checked against GitHub's published Actions IP ranges, refreshed daily, and alerts when it logs in from outside them);
- `authorized_keys`, `passwd`, `group` or the sshd config change, or a new port starts listening;
- the VPS is unreachable for 3 checks in a row, or no backup run succeeded for over 30 hours.

On its first run it learns the last 30 days and only sends "started". State is in `/backups/vps-security/.watch/` (never on the VPS). Run it by hand: `docker compose exec backuper /opt/backuper/watch/vps-watch.sh`.

## Backup layout

```
/backups/
├── quierocambiarlo/
    ├── database/
    │   ├── dump_2025-01-15_03-00-01.sql.gz
    │   └── dump_2025-01-16_03-00-02.sql.gz
    └── uploads/
        ├── current/          ← live mirror of remote .uploads/
        └── archive/
            ├── 2025-01-15/   ← files deleted or overwritten on that day
            └── 2025-01-16/
├── pirfila/
│   └── database/
│       └── dump_2025-01-15_03-00-01.sql.gz
└── vps-security/
    ├── 2025-01-15.txt        ← daily report (SSH logins by key, fail2ban, changed files)
    └── journal/
        └── 2025-01-15.log    ← SSH and fail2ban journal of that day
```

## Adding a new project

1. Add the project's env vars to `.env` (use `env.example` as reference).
2. Create `scripts/projects/<projectname>.sh` — see `quierocambiarlo.sh` as the template.
3. `run-all.sh` picks up all `scripts/projects/*.sh` automatically; no other changes needed.
4. Rebuild the image: `docker compose build && docker compose up -d`

## Manual operations

```bash
# Trigger all backups now
docker compose exec backuper /opt/backuper/run-all.sh

# Trigger a single project
docker compose exec backuper bash /opt/backuper/projects/quierocambiarlo.sh

# Dry-run uploads sync (no changes made)
docker compose exec backuper rsync --dry-run --itemize-changes -avz \
  -e "ssh -i /root/.ssh/id_rsa -o StrictHostKeyChecking=no" \
  debian@YOUR_HOST:/home/debian/quierocambiarlo/.uploads/ \
  /backups/quierocambiarlo/uploads/current/

# View logs
docker compose logs -f --tail=100
```

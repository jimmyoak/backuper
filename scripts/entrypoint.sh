#!/bin/bash
set -euo pipefail

mkdir -p /root/.ssh
chmod 700 /root/.ssh
touch /root/.ssh/known_hosts

# Copy the key from the read-only mount so we can set correct permissions
if [ -f /run/secrets/id_rsa ]; then
  cp /run/secrets/id_rsa /root/.ssh/id_rsa
  chmod 600 /root/.ssh/id_rsa
else
  echo "[WARN] No SSH key found at /run/secrets/id_rsa — backups will fail"
fi

BACKUP_CRON="${BACKUP_CRON:-0 3 * * *}"
WATCH_CRON="${SEC_WATCH_CRON:-*/10 * * * *}"
{
  echo "${BACKUP_CRON} /opt/backuper/run-all.sh >> /proc/1/fd/1 2>&1"
  # Frequent VPS access watch (alerts on Telegram). Only when the VPS is configured.
  if [ -n "${SEC_REMOTE_HOST:-}" ]; then
    echo "${WATCH_CRON} /opt/backuper/watch/vps-watch.sh >> /proc/1/fd/1 2>&1"
  fi
} | crontab -

echo "[INFO] Backup service started. Schedule: ${BACKUP_CRON}"
[ -n "${SEC_REMOTE_HOST:-}" ] && echo "[INFO] VPS access watch schedule: ${WATCH_CRON}"
exec crond -f -L /dev/stdout

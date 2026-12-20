#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"

# Off-box copy of the VPS security reports (daily report + SSH/fail2ban journal), written on the VPS by
# /usr/local/sbin/secreport (group-readable by the SSH user, so no sudo is needed here).
# Keeping a copy here means an attacker who gains root on the VPS cannot erase the evidence.
REMOTE_HOST="${SEC_REMOTE_HOST}"
REMOTE_USER="${SEC_REMOTE_USER:-debian}"
REMOTE_PATH="${SEC_REMOTE_PATH:-/var/log/secreport}"
RETENTION_DAYS="${SEC_RETENTION_DAYS:-365}"

SSH_OPTS="-i /root/.ssh/id_rsa -o StrictHostKeyChecking=no -o BatchMode=yes"

DEST="/backups/vps-security"
mkdir -p "${DEST}"

# ── Pull ──────────────────────────────────────────────────────────────────────
# No --delete: what the VPS prunes (it only keeps 14 days of journal) stays here until RETENTION_DAYS.
log "vps-security: pulling reports from ${REMOTE_HOST}..."
if rsync -az \
         -e "ssh ${SSH_OPTS}" \
         "${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_PATH}/" \
         "${DEST}/"; then
  success "vps-security: reports pulled to ${DEST}"
else
  error "vps-security: pulling reports failed"
  notify "⚠️ backuper: could not pull the security reports from the VPS ${REMOTE_HOST}"
  exit 1
fi

find "${DEST}" -type f \( -name "*.txt" -o -name "*.log" \) -mtime +"${RETENTION_DAYS}" -delete
log "vps-security: retention applied (${RETENTION_DAYS} days)"

# ── Alerts ────────────────────────────────────────────────────────────────────
# Fail the run (so it shows as an error in the logs) when the newest report flags an unknown SSH key
# or a changed sensitive file on the VPS.
LATEST="$(ls -1 "${DEST}"/*.txt 2>/dev/null | sort | tail -n 1 || true)"
if [ -z "${LATEST}" ]; then
  error "vps-security: no report found in ${DEST}"
  exit 1
fi

# The report is stale if the VPS stopped producing it (timer stopped, host down or tampered with).
if [ -n "$(find "${LATEST}" -mtime +1 2>/dev/null)" ]; then
  error "vps-security: newest report $(basename "${LATEST}") is more than a day old"
  notify "⚠️ VPS ${REMOTE_HOST}: the daily security report is more than a day old (timer stopped or host tampered with)"
  exit 1
fi

if grep -qE 'UNKNOWN KEY|\*\*CHANGED\*\*' "${LATEST}"; then
  error "vps-security: ALERT in $(basename "${LATEST}"):"
  grep -E 'UNKNOWN KEY|\*\*CHANGED\*\*' "${LATEST}" >&2
  notify "🚨 VPS ${REMOTE_HOST}: security report $(basename "${LATEST}") flags:
$(grep -E 'UNKNOWN KEY|\*\*CHANGED\*\*' "${LATEST}")"
  exit 1
fi

success "vps-security: $(basename "${LATEST}") has no alerts"

#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/common.sh"

log "=== Backup run started at $(date) ==="

EXIT_CODE=0
FAILED=""
for project_script in "${SCRIPT_DIR}/projects/"*.sh; do
  [ -f "$project_script" ] || continue
  log "Running: $(basename "$project_script")"
  if ! bash "$project_script"; then
    error "$(basename "$project_script") failed"
    FAILED="${FAILED} $(basename "$project_script" .sh)"
    EXIT_CODE=1
  fi
done

if [ $EXIT_CODE -eq 0 ]; then
  success "=== All backups completed at $(date) ==="
  # Read by scripts/watch/vps-watch.sh: it alerts when no run has succeeded for over 30 hours.
  date +%s > /backups/.last_backup_ok
else
  error "=== Backup run finished with errors at $(date) ==="
  notify "❌ Backup failed on $(hostname) for:${FAILED}. See: docker compose logs backuper"
fi

exit $EXIT_CODE

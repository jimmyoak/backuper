#!/bin/bash
# Watches the OVH VPS every few minutes (cron, see entrypoint.sh) and sends a Telegram alert on undesired access.
# Read-only on the VPS: one SSH call that reads the journal, the allowed keys and the listening ports.
# State lives on the backup volume (never on the VPS).
#
# Alerts on:
#   - an SSH login that is not publickey, not the "debian" user, or with a key that is not in authorized_keys
#   - a root session
#   - a login with a personal key from an IP never seen with that key before (your IP is dynamic: it will fire when it changes)
#   - a change to authorized_keys, passwd, group or the sshd config
#   - a new listening port
#   - the VPS unreachable for 3 runs in a row
#   - no fully successful backup run for over 30 hours (run-all.sh writes /backups/.last_backup_ok)
# The "Github actions" deploy key has no fixed IP, so it is checked against GitHub's published Actions ranges
# (api.github.com/meta, refreshed daily): a login from outside them alerts.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"

REMOTE_HOST="${SEC_REMOTE_HOST:?SEC_REMOTE_HOST is not set}"
REMOTE_USER="${SEC_REMOTE_USER:-debian}"
SSH_OPTS="-i /root/.ssh/id_rsa -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=15"

STATE="/backups/vps-security/.watch"
mkdir -p "${STATE}"
touch "${STATE}/known_logins" "${STATE}/seen_lines"

if [ -f "${STATE}/last_now" ]; then
  SEED=0
  SINCE=$(( $(cat "${STATE}/last_now") - 120 ))   # overlap; duplicates are filtered below
else
  SEED=1
  SINCE=$(( $(date +%s) - 30 * 86400 ))           # first run: learn the last 30 days, no alerts
fi

# ── One read-only SSH call ────────────────────────────────────────────────────
OUT="$(ssh ${SSH_OPTS} "${REMOTE_USER}@${REMOTE_HOST}" "bash -s -- ${SINCE}" <<'REMOTE' 2>/dev/null
echo "NOW $(date +%s)"
journalctl -u ssh --since "@$1" --no-pager -o short-iso 2>/dev/null | grep -E "Accepted |session opened for user root" | sed 's/^/LOGIN /'
ssh-keygen -lf /home/debian/.ssh/authorized_keys 2>/dev/null | sed 's/^/KEY /'
sha256sum /home/debian/.ssh/authorized_keys /etc/passwd /etc/group /etc/ssh/sshd_config /etc/ssh/sshd_config.d/* 2>/dev/null | sed 's/^/HASH /'
ss -tulnH 2>/dev/null | awk '{print "PORT",$1,$5}' | sort -u
echo END
REMOTE
)"
RC=$?

# ── Unreachable ───────────────────────────────────────────────────────────────
FAILS=0; [ -f "${STATE}/fails" ] && FAILS=$(cat "${STATE}/fails")
if [ ${RC} -ne 0 ] || ! grep -q '^END$' <<<"${OUT}"; then
  FAILS=$(( FAILS + 1 )); echo "${FAILS}" > "${STATE}/fails"
  warn "vps-watch: cannot read the VPS (${FAILS} in a row)"
  [ "${FAILS}" -eq 3 ] && notify "⚠️ VPS ${REMOTE_HOST} is unreachable by SSH since 3 checks ago (about 30 minutes). Down, firewall, or key removed?"
  exit 1
fi
[ "${FAILS}" -ge 3 ] && notify "✅ VPS ${REMOTE_HOST} is reachable again."
echo 0 > "${STATE}/fails"

NOW="$(sed -n 's/^NOW //p' <<<"${OUT}")"
[[ "${NOW}" =~ ^[0-9]+$ ]] || { error "vps-watch: bad answer from the VPS"; exit 1; }

ALERTS=""
alert() { ALERTS="${ALERTS}${1}"$'\n'; }

# ── GitHub Actions ranges (for the deploy key) ────────────────────────────────
GH_CIDRS="${STATE}/github_actions_cidrs"
if [ ! -s "${GH_CIDRS}" ] || [ -n "$(find "${GH_CIDRS}" -mmin +1440 2>/dev/null)" ]; then
  if curl -s --max-time 30 https://api.github.com/meta | jq -r '.actions[]' > "${GH_CIDRS}.tmp" 2>/dev/null \
     && [ "$(wc -l < "${GH_CIDRS}.tmp")" -gt 100 ]; then
    mv "${GH_CIDRS}.tmp" "${GH_CIDRS}"
  else
    rm -f "${GH_CIDRS}.tmp"; warn "vps-watch: could not refresh GitHub's Actions IP ranges"
  fi
fi
# 0 = inside a GitHub Actions IPv4 range, 1 = outside, 2 = cannot tell (no ranges, or IPv6)
in_github_ranges() {
  [ -s "${GH_CIDRS}" ] && [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 2
  awk -v ip="$1" 'function toint(a,p){split(a,p,".");return ((p[1]*256+p[2])*256+p[3])*256+p[4]}
    BEGIN{x=toint(ip)} /^[0-9.]+\/[0-9]+$/{split($0,c,"/");b=toint(c[1]);s=2^(32-c[2]);lo=int(b/s)*s;if(x>=lo&&x<lo+s){f=1;exit}}
    END{exit f?0:1}' "${GH_CIDRS}"
}

# ── Logins ────────────────────────────────────────────────────────────────────
KEYS="$(sed -n 's/^KEY //p' <<<"${OUT}")"          # "256 SHA256:xxx comment (ED25519)"
NEW_KNOWN=0
RE_ACCEPT='Accepted ([a-z-]+) for ([^ ]+) from ([^ ]+) port [0-9]+ ssh2(: [A-Za-z0-9-]+ (SHA256:[^ ]+))?'
while IFS= read -r line; do
  [ -n "${line}" ] || continue
  line="${line#LOGIN }"
  h="$(printf '%s' "${line}" | sha256sum | cut -d' ' -f1)"
  grep -qx "${h}" "${STATE}/seen_lines" && continue
  echo "${h}" >> "${STATE}/seen_lines"

  when="${line%% *}"
  if [[ "${line}" == *"session opened for user root"* ]]; then
    [ "${SEED}" = 1 ] || alert "root session opened (${when})"
    continue
  fi
  [[ "${line}" =~ ${RE_ACCEPT} ]] || continue
  method="${BASH_REMATCH[1]}"; user="${BASH_REMATCH[2]}"; ip="${BASH_REMATCH[3]}"; fp="${BASH_REMATCH[5]:-}"
  name="$(awk -v f="${fp}" '$2==f {print $3}' <<<"${KEYS}")"

  if [ "${SEED}" = 0 ]; then
    [ "${method}" = "publickey" ] || alert "login by ${method} (not a key) as ${user} from ${ip} (${when})"
    [ "${user}" = "${REMOTE_USER}" ] || alert "login as ${user} from ${ip} (${when})"
    [ -n "${name}" ] || alert "login with a key NOT in authorized_keys (${fp:-none}) as ${user} from ${ip} (${when})"
  fi

  # The GitHub deploy key: must come from GitHub's own ranges
  if [ "${SEED}" = 0 ] && [ -n "${name}" ] && grep -qi 'github' <<<"${name}"; then
    in_github_ranges "${ip}"; r=$?
    [ ${r} -eq 1 ] && alert "GitHub deploy key \"${name}\" logged in from ${ip}, which is NOT a GitHub Actions address (${when})"
    [ ${r} -eq 2 ] && alert "GitHub deploy key \"${name}\" logged in from ${ip}; could not verify it is a GitHub address (IPv6 or ranges unavailable) (${when})"
  fi

  # New IP for a known key (the GitHub deploy key is checked above, not here)
  if [ -n "${name}" ] && ! grep -qxF "${fp} ${ip}" "${STATE}/known_logins"; then
    echo "${fp} ${ip}" >> "${STATE}/known_logins"; NEW_KNOWN=$(( NEW_KNOWN + 1 ))
    if [ "${SEED}" = 0 ] && ! grep -qi 'github' <<<"${name}"; then
      alert "key \"${name}\" logged in from a NEW IP ${ip} (${when})"
    fi
  fi
done < <(grep '^LOGIN ' <<<"${OUT}")
tail -n 1000 "${STATE}/seen_lines" > "${STATE}/seen_lines.tmp" && mv "${STATE}/seen_lines.tmp" "${STATE}/seen_lines"

# ── Changed files and new listening ports ─────────────────────────────────────
compare() { # $1 = prefix (HASH|PORT), $2 = state file, $3 = label
  local cur; cur="$(sed -n "s/^$1 //p" <<<"${OUT}" | sort)"
  if [ ! -f "$2" ]; then printf '%s\n' "${cur}" > "$2"; return; fi
  local diff
  if [ "$1" = HASH ]; then
    diff="$(diff <(cat "$2") <(printf '%s\n' "${cur}") | grep '^[<>]' | awk '{print $3}' | sort -u | tr '\n' ' ')"
  else
    diff="$(comm -13 <(sort "$2") <(printf '%s\n' "${cur}") | tr '\n' ';')"
  fi
  [ -z "${diff// /}" ] || { [ "${SEED}" = 1 ] || alert "$3: ${diff}"; }
  printf '%s\n' "${cur}" > "$2"
}
compare HASH "${STATE}/hashes" "changed on the VPS (authorized_keys, passwd, group, sshd config)"
compare PORT "${STATE}/ports"  "NEW listening port(s)"

echo "${NOW}" > "${STATE}/last_now"

# ── Missed backups (cron not running, container stopped, run-all crashed) ─────
# run-all.sh writes /backups/.last_backup_ok after a fully successful run. Alert once a day while it is stale.
if [ -f /backups/.last_backup_ok ] && [ "${SEED}" = 0 ]; then
  AGE=$(( $(date +%s) - $(cat /backups/.last_backup_ok) ))
  if [ "${AGE}" -gt $(( 30 * 3600 )) ] && [ "$(cat "${STATE}/stale_alert_day" 2>/dev/null)" != "$(date +%F)" ]; then
    date +%F > "${STATE}/stale_alert_day"
    alert "no successful backup run for $(( AGE / 3600 )) hours"
  fi
fi

# ── Report ────────────────────────────────────────────────────────────────────
if [ "${SEED}" = 1 ]; then
  log "vps-watch: first run, learned ${NEW_KNOWN} (key, IP) pairs from the last 30 days"
  notify "✅ VPS access watch started for ${REMOTE_HOST}: it checks every 10 minutes and alerts on unknown keys or IPs, changed key/passwd/sshd files, new open ports and an unreachable host. Learned ${NEW_KNOWN} known (key, IP) pairs."
elif [ -n "${ALERTS}" ]; then
  error "vps-watch: ALERT"; printf '%s' "${ALERTS}" >&2
  notify "🚨 VPS ${REMOTE_HOST}:
${ALERTS}"
else
  log "vps-watch: no alerts"
fi

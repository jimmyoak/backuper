#!/bin/bash

BLUE='\033[1;34m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
RED='\033[1;31m'
NC='\033[0m'

log()     { echo -e "${BLUE}[INFO]${NC} $1"; }
success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }

# Sends a Telegram message (plain text). Does nothing but warn when TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID are unset.
# Never prints the URL, because it contains the bot token.
notify() {
  if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
    warn "Telegram not configured, message not sent"
    return 0
  fi
  local code
  code=$(curl -s --max-time 20 -o /dev/null -w '%{http_code}' -X POST \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=$1") || code=000
  [ "${code}" = "200" ] || warn "Telegram message failed (HTTP ${code})"
  return 0
}

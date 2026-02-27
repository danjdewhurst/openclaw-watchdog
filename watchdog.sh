#!/bin/bash
# openclaw-watchdog — AI-powered self-healing for OpenClaw
# https://github.com/danjdewhurst/openclaw-watchdog
#
# Runs on a cron schedule, checks OpenClaw gateway health, and invokes
# an AI coding agent (Claude Code) to diagnose and fix issues automatically.
# Sends Discord webhook notifications for triggered/recovered/failed events.
#
# Usage:
#   1. Copy watchdog.conf.example to watchdog.conf and fill in your values
#   2. Run: ./watchdog.sh
#   3. Or add to cron: */5 * * * * /path/to/watchdog.sh >> /path/to/logs/cron.log 2>&1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Load configuration ---
CONF_FILE="${WATCHDOG_CONF:-$SCRIPT_DIR/watchdog.conf}"
if [ ! -f "$CONF_FILE" ]; then
    echo "ERROR: Config file not found: $CONF_FILE"
    echo "Copy watchdog.conf.example to watchdog.conf and fill in your values."
    exit 1
fi
# shellcheck source=watchdog.conf.example
source "$CONF_FILE"

# Defaults for optional config
LOCKFILE="${LOCKFILE:-/tmp/openclaw-watchdog.lock}"
LOGDIR="${LOGDIR:-$HOME/technician/logs}"
MAX_LOG_AGE_DAYS="${MAX_LOG_AGE_DAYS:-30}"
OPENCLAW_PORT="${OPENCLAW_PORT:-18789}"
OPENCLAW_PROCESS="${OPENCLAW_PROCESS:-openclaw-gateway}"
OPENCLAW_SERVICE="${OPENCLAW_SERVICE:-openclaw-gateway.service}"
MIN_DISK_KB="${MIN_DISK_KB:-1048576}"       # 1GB
MIN_MEMORY_MB="${MIN_MEMORY_MB:-200}"
AGENT_SUMMARY_CHARS="${AGENT_SUMMARY_CHARS:-500}"

mkdir -p "$LOGDIR"

# --- Discord notifications ---
notify() {
    [ -z "${DISCORD_WEBHOOK:-}" ] && return 0

    local title="$1"
    local message="$2"
    local colour="${3:-16744576}"
    message="${message:0:4000}"
    message=$(echo -e "$message" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))')
    title=$(printf '%s' "$title" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))')

    curl -sf -H "Content-Type: application/json" -d "{
        \"embeds\": [{
            \"title\": $title,
            \"description\": $message,
            \"color\": $colour,
            \"timestamp\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"
        }]
    }" "$DISCORD_WEBHOOK" > /dev/null 2>&1 || true
}

# --- Prevent concurrent runs ---
if [ -f "$LOCKFILE" ]; then
    LOCK_PID=$(cat "$LOCKFILE" 2>/dev/null || echo "")
    if [ -n "$LOCK_PID" ] && kill -0 "$LOCK_PID" 2>/dev/null; then
        echo "Watchdog already running (PID $LOCK_PID), exiting."
        exit 0
    fi
    rm -f "$LOCKFILE"
fi
echo $$ > "$LOCKFILE"
trap 'rm -f "$LOCKFILE"' EXIT

LOGFILE="$LOGDIR/$(date +%Y%m%d-%H%M%S).log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOGFILE"
}

# --- Health checks ---
log "Running health check..."

HEALTHY=true
ISSUES=""

# Check 1: Is the gateway process running?
if ! pgrep -f "$OPENCLAW_PROCESS" > /dev/null 2>&1; then
    HEALTHY=false
    ISSUES+="Gateway process is NOT running."$'\n'
fi

# Check 2: Is the expected port listening?
if ! ss -tlnp 2>/dev/null | grep -q ":${OPENCLAW_PORT}"; then
    HEALTHY=false
    ISSUES+="Port ${OPENCLAW_PORT} is NOT listening."$'\n'
fi

# Check 3: Does the CLI health command succeed?
HEALTH_OUTPUT=$("$OPENCLAW_BIN" health 2>&1) || true
if echo "$HEALTH_OUTPUT" | grep -qi "error\|fail\|refused\|timeout"; then
    HEALTHY=false
    ISSUES+="Health command reported issues:"$'\n'"$HEALTH_OUTPUT"$'\n'
fi

# Check 4: Disk space
FREE_KB=$(df --output=avail / 2>/dev/null | tail -1 | tr -d ' ')
if [ -n "$FREE_KB" ] && [ "$FREE_KB" -lt "$MIN_DISK_KB" ]; then
    HEALTHY=false
    ISSUES+="Low disk space: $(df -h / | tail -1)"$'\n'
fi

# Check 5: Available memory
AVAIL_MB=$(awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo "9999")
if [ "$AVAIL_MB" -lt "$MIN_MEMORY_MB" ]; then
    HEALTHY=false
    ISSUES+="Low memory: ${AVAIL_MB}MB available"$'\n'
fi

if $HEALTHY; then
    log "All checks passed. OpenClaw is healthy."
    find "$LOGDIR" -name "*.log" -mtime +"$MAX_LOG_AGE_DAYS" -delete 2>/dev/null || true
    exit 0
fi

# --- Unhealthy — invoke the AI agent ---
log "UNHEALTHY — issues detected:"
log "$ISSUES"

notify "⚠️ OpenClaw Watchdog Triggered" "Health check failed — invoking technician agent.\n\n**Issues:**\n\`\`\`\n${ISSUES}\`\`\`" 16744576

# Gather system context
CONTEXT="ISSUES DETECTED:
$ISSUES

SYSTEM STATE:
--- Process list (openclaw) ---
$(ps aux | grep -i openclaw | grep -v grep || echo 'No openclaw processes found')

--- Listening ports ---
$(ss -tlnp 2>&1)

--- systemd service status ---
$(systemctl --user status "$OPENCLAW_SERVICE" 2>&1)

--- OpenClaw health CLI ---
$HEALTH_OUTPUT

--- Disk usage ---
$(df -h /)

--- Memory ---
$(free -h)

--- Recent openclaw logs ---
$(tail -100 ~/.openclaw/logs/*.log 2>/dev/null | tail -80 || echo 'No logs found')

--- dmesg (last 20, OOM etc) ---
$(dmesg --time-format iso 2>/dev/null | tail -20 || journalctl -k --no-pager -n 20 2>/dev/null || echo 'Cannot read kernel logs')"

PROMPT="You are a technician responsible for keeping OpenClaw running on this server.

The watchdog health check just FAILED. Your job: diagnose the root cause and fix it.

$CONTEXT

IMPORTANT CONTEXT:
- OpenClaw is managed as a systemd user service: $OPENCLAW_SERVICE
- To restart: systemctl --user start $OPENCLAW_SERVICE
- To check status: systemctl --user status $OPENCLAW_SERVICE
- Config lives in ~/.openclaw/
- The gateway listens on port $OPENCLAW_PORT

RULES:
- Be conservative. Prefer restarts over config changes.
- Do NOT modify openclaw.json unless absolutely necessary.
- Do NOT delete data or session files.
- If disk is full, clean up logs and temp files only.
- If memory is low, identify the biggest consumer and restart it.
- If you cannot fix the issue, clearly state what went wrong in your output.
- After fixing, verify the fix by running: $OPENCLAW_BIN health"

log "Invoking AI agent to diagnose and fix..."

AGENT_OUTPUT=$(echo "$PROMPT" | "$CLAUDE_BIN" -p --allowedTools "Bash" 2>&1) || true

echo "$AGENT_OUTPUT" | tee -a "$LOGFILE"

# --- Verify the fix ---
sleep 5
if pgrep -f "$OPENCLAW_PROCESS" > /dev/null 2>&1 && ss -tlnp 2>/dev/null | grep -q ":${OPENCLAW_PORT}"; then
    AGENT_TAIL=$(echo "${AGENT_OUTPUT: -$AGENT_SUMMARY_CHARS}" | sed "s/[*\`]//g")
    notify "✅ OpenClaw Recovered" "Technician agent fixed the issue.\n\n**Agent summary:**\n\`\`\`\n${AGENT_TAIL}\`\`\`" 3066993
    log "Recovery confirmed."
else
    AGENT_TAIL=$(echo "${AGENT_OUTPUT: -$AGENT_SUMMARY_CHARS}" | sed "s/[*\`]//g")
    notify "❌ OpenClaw Still Down" "Technician agent could not fix the issue. Manual intervention needed.\n\n**Agent output:**\n\`\`\`\n${AGENT_TAIL}\`\`\`" 15158332
    log "Recovery FAILED — manual intervention needed."
fi

log "Watchdog run complete."

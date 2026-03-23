#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Telegram Health Check - Periodic Ping Listener
# Monitors the Claude Code Telegram channel service and
# sends status pings to your Telegram chat.
# ============================================================

# Load config
ENV_FILE="$HOME/.claude/telegram-channel.env"
HEALTHCHECK_CONFIG="$HOME/.claude/telegram-healthcheck.conf"

if [ ! -f "$ENV_FILE" ]; then
    echo "Error: Run setup-telegram-channel.sh first"
    exit 1
fi

source "$ENV_FILE"

# -----------------------------------------------------------
# Configuration
# -----------------------------------------------------------
# Default check interval: 5 minutes
CHECK_INTERVAL="${CHECK_INTERVAL:-300}"

# Load saved chat ID if available
CHAT_ID="${TELEGRAM_CHAT_ID:-}"
if [ -f "$HEALTHCHECK_CONFIG" ]; then
    source "$HEALTHCHECK_CONFIG"
fi

# -----------------------------------------------------------
# Telegram API helpers
# -----------------------------------------------------------
TG_API="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}"

send_message() {
    local chat_id="$1"
    local text="$2"
    curl -s -X POST "$TG_API/sendMessage" \
        -d "chat_id=$chat_id" \
        -d "text=$text" \
        -d "parse_mode=Markdown" >/dev/null 2>&1
}

get_updates() {
    local offset="${1:-0}"
    curl -s "$TG_API/getUpdates?offset=$offset&timeout=10" 2>/dev/null
}

# -----------------------------------------------------------
# Auto-discover chat ID from incoming /ping or /status
# -----------------------------------------------------------
discover_chat_id() {
    echo "Waiting for a /ping or /status message from Telegram to discover your chat ID..."
    echo "Send /ping to your bot in Telegram now."

    local offset=0
    while [ -z "$CHAT_ID" ]; do
        local response
        response=$(get_updates "$offset")

        # Parse updates using bun for JSON handling
        CHAT_ID=$(echo "$response" | bun -e '
            const data = JSON.parse(await Bun.stdin.text());
            const results = data.result || [];
            for (const update of results) {
                const msg = update.message;
                if (msg && msg.text && (msg.text === "/ping" || msg.text === "/status")) {
                    console.log(msg.chat.id);
                    break;
                }
            }
        ' 2>/dev/null || echo "")

        # Advance offset
        local max_id
        max_id=$(echo "$response" | bun -e '
            const data = JSON.parse(await Bun.stdin.text());
            const results = data.result || [];
            if (results.length > 0) {
                console.log(results[results.length - 1].update_id + 1);
            }
        ' 2>/dev/null || echo "")

        if [ -n "$max_id" ]; then
            offset="$max_id"
        fi

        [ -z "$CHAT_ID" ] && sleep 2
    done

    echo "TELEGRAM_CHAT_ID=$CHAT_ID" > "$HEALTHCHECK_CONFIG"
    chmod 600 "$HEALTHCHECK_CONFIG"
    echo "Chat ID saved: $CHAT_ID"
}

# -----------------------------------------------------------
# Health check logic
# -----------------------------------------------------------
check_service_health() {
    local status="unknown"
    local details=""

    # Check if claude-telegram systemd service is running
    if systemctl --user is-active claude-telegram >/dev/null 2>&1; then
        status="healthy"
        details="Claude Code Telegram channel is running"
    else
        status="down"
        details="Claude Code Telegram channel is NOT running"

        # Attempt auto-restart
        if systemctl --user restart claude-telegram 2>/dev/null; then
            details="$details (auto-restarted)"
            status="recovered"
        fi
    fi

    # Check system resources
    local load
    load=$(uptime | awk -F'load average:' '{print $2}' | xargs)
    local mem
    mem=$(free -h 2>/dev/null | awk '/^Mem:/{print $3 "/" $2}' || echo "N/A")
    local disk
    disk=$(df -h / 2>/dev/null | awk 'NR==2{print $5}' || echo "N/A")

    echo "$status|$details|$load|$mem|$disk"
}

format_status_message() {
    local IFS='|'
    read -r status details load mem disk <<< "$1"

    local emoji="✅"
    [ "$status" = "down" ] && emoji="🔴"
    [ "$status" = "recovered" ] && emoji="🟡"

    cat <<MSG
$emoji *Reki Server Health Check*

*Status:* $status
*Details:* $details

*System:*
  Load: $load
  Memory: $mem
  Disk: $disk

_$(date '+%Y-%m-%d %H:%M:%S %Z')_
MSG
}

# -----------------------------------------------------------
# Listen for /ping and /status commands
# -----------------------------------------------------------
listen_for_pings() {
    echo "Listening for Telegram pings (interval: ${CHECK_INTERVAL}s)..."

    local offset=0

    while true; do
        local response
        response=$(get_updates "$offset")

        # Process incoming commands
        echo "$response" | bun -e '
            const data = JSON.parse(await Bun.stdin.text());
            const results = data.result || [];
            for (const update of results) {
                const msg = update.message;
                if (msg && msg.text) {
                    console.log(JSON.stringify({
                        chat_id: msg.chat.id,
                        text: msg.text,
                        update_id: update.update_id
                    }));
                }
            }
        ' 2>/dev/null | while IFS= read -r line; do
            local cmd chat_id update_id
            cmd=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.text)' 2>/dev/null || echo "")
            chat_id=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.chat_id)' 2>/dev/null || echo "")

            case "$cmd" in
                /ping)
                    send_message "$chat_id" "🏓 *Pong!* Server is alive.\n_$(date '+%Y-%m-%d %H:%M:%S %Z')_"
                    ;;
                /status)
                    local health
                    health=$(check_service_health)
                    local msg
                    msg=$(format_status_message "$health")
                    send_message "$chat_id" "$msg"
                    ;;
                /restart)
                    send_message "$chat_id" "🔄 Restarting Claude Code channel..."
                    systemctl --user restart claude-telegram 2>/dev/null && \
                        send_message "$chat_id" "✅ Restarted successfully" || \
                        send_message "$chat_id" "❌ Restart failed"
                    ;;
            esac
        done

        # Advance offset
        local max_id
        max_id=$(echo "$response" | bun -e '
            const data = JSON.parse(await Bun.stdin.text());
            const results = data.result || [];
            if (results.length > 0) {
                console.log(results[results.length - 1].update_id + 1);
            }
        ' 2>/dev/null || echo "")

        if [ -n "$max_id" ]; then
            offset="$max_id"
        fi

        sleep "$CHECK_INTERVAL"
    done
}

# -----------------------------------------------------------
# Periodic health report (sends status every N intervals)
# -----------------------------------------------------------
periodic_report() {
    echo "Sending periodic health reports every ${CHECK_INTERVAL}s to chat $CHAT_ID..."

    while true; do
        local health
        health=$(check_service_health)
        local msg
        msg=$(format_status_message "$health")
        send_message "$CHAT_ID" "$msg"
        sleep "$CHECK_INTERVAL"
    done
}

# -----------------------------------------------------------
# Main
# -----------------------------------------------------------
case "${1:-listen}" in
    setup)
        discover_chat_id
        send_message "$CHAT_ID" "✅ *Health check configured!*\nCommands: /ping, /status, /restart"
        ;;
    listen)
        if [ -z "$CHAT_ID" ]; then
            discover_chat_id
            send_message "$CHAT_ID" "✅ *Health check configured!*\nCommands: /ping, /status, /restart"
        fi
        listen_for_pings
        ;;
    report)
        if [ -z "$CHAT_ID" ]; then
            echo "Run '$0 setup' first to configure chat ID"
            exit 1
        fi
        periodic_report
        ;;
    *)
        echo "Usage: $0 {setup|listen|report}"
        echo ""
        echo "  setup   - Discover your Telegram chat ID"
        echo "  listen  - Listen for /ping, /status, /restart commands"
        echo "  report  - Send periodic health reports"
        echo ""
        echo "Environment variables:"
        echo "  CHECK_INTERVAL  - Seconds between checks (default: 300)"
        exit 1
        ;;
esac

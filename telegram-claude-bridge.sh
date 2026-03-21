#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Telegram ↔ Claude Code Bridge
# Remote control Claude Code from Telegram
# ============================================================

# -----------------------------------------------------------
# Config
# -----------------------------------------------------------
ENV_FILE="$HOME/.claude/telegram-channel.env"
BRIDGE_CONFIG="$HOME/.claude/telegram-bridge.conf"
PENDING_DIR="$HOME/.claude/telegram-pending"
WORK_DIR="${CLAUDE_WORK_DIR:-$HOME}"

if [ ! -f "$ENV_FILE" ]; then
    echo "Error: Run setup-telegram-channel.sh first"
    exit 1
fi

source "$ENV_FILE"

CHAT_ID=""
if [ -f "$BRIDGE_CONFIG" ]; then
    source "$BRIDGE_CONFIG"
fi

mkdir -p "$PENDING_DIR"

# Telegram limits
MAX_MSG_LEN=4000

# -----------------------------------------------------------
# Telegram API
# -----------------------------------------------------------
TG_API="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}"

send_message() {
    local chat_id="$1"
    local text="$2"
    local parse_mode="${3:-Markdown}"

    # Truncate if too long
    if [ ${#text} -gt $MAX_MSG_LEN ]; then
        text="${text:0:$MAX_MSG_LEN}

... (truncated)"
    fi

    curl -s -X POST "$TG_API/sendMessage" \
        -d "chat_id=$chat_id" \
        --data-urlencode "text=$text" \
        -d "parse_mode=$parse_mode" >/dev/null 2>&1 || \
    # Retry without parse mode if formatting fails
    curl -s -X POST "$TG_API/sendMessage" \
        -d "chat_id=$chat_id" \
        --data-urlencode "text=$text" >/dev/null 2>&1
}

send_long_message() {
    local chat_id="$1"
    local text="$2"
    local parse_mode="${3:-}"

    # Split into chunks if needed
    while [ ${#text} -gt $MAX_MSG_LEN ]; do
        local chunk="${text:0:$MAX_MSG_LEN}"
        if [ -n "$parse_mode" ]; then
            curl -s -X POST "$TG_API/sendMessage" \
                -d "chat_id=$chat_id" \
                --data-urlencode "text=$chunk" \
                -d "parse_mode=$parse_mode" >/dev/null 2>&1 || \
            curl -s -X POST "$TG_API/sendMessage" \
                -d "chat_id=$chat_id" \
                --data-urlencode "text=$chunk" >/dev/null 2>&1
        else
            curl -s -X POST "$TG_API/sendMessage" \
                -d "chat_id=$chat_id" \
                --data-urlencode "text=$chunk" >/dev/null 2>&1
        fi
        text="${text:$MAX_MSG_LEN}"
        sleep 0.5
    done

    if [ -n "$text" ]; then
        if [ -n "$parse_mode" ]; then
            curl -s -X POST "$TG_API/sendMessage" \
                -d "chat_id=$chat_id" \
                --data-urlencode "text=$text" \
                -d "parse_mode=$parse_mode" >/dev/null 2>&1 || \
            curl -s -X POST "$TG_API/sendMessage" \
                -d "chat_id=$chat_id" \
                --data-urlencode "text=$text" >/dev/null 2>&1
        else
            curl -s -X POST "$TG_API/sendMessage" \
                -d "chat_id=$chat_id" \
                --data-urlencode "text=$text" >/dev/null 2>&1
        fi
    fi
}

get_updates() {
    local offset="${1:-0}"
    curl -s "$TG_API/getUpdates?offset=$offset&timeout=30" 2>/dev/null
}

# -----------------------------------------------------------
# Security: verify chat ID
# -----------------------------------------------------------
check_authorized() {
    local incoming_chat="$1"
    if [ -n "$CHAT_ID" ] && [ "$incoming_chat" != "$CHAT_ID" ]; then
        send_message "$incoming_chat" "Unauthorized. Your chat ID: $incoming_chat"
        return 1
    fi
    return 0
}

# -----------------------------------------------------------
# Command: /ask - Ask Claude a question (no tools, text only)
# -----------------------------------------------------------
cmd_ask() {
    local chat_id="$1"
    local prompt="$2"

    send_message "$chat_id" "Thinking..."

    local output
    output=$(timeout 120 claude -p "$prompt" --tools "" 2>&1) || {
        send_message "$chat_id" "Error or timeout running Claude."
        return
    }

    if [ -z "$output" ]; then
        send_message "$chat_id" "Claude returned an empty response."
        return
    fi

    send_long_message "$chat_id" "$output"
}

# -----------------------------------------------------------
# Command: /task - Claude executes a task with tools
# -----------------------------------------------------------
cmd_task() {
    local chat_id="$1"
    local prompt="$2"
    local work_dir="${3:-$WORK_DIR}"

    send_message "$chat_id" "Working on it... (this may take a while)"

    local output
    output=$(cd "$work_dir" && timeout 300 claude -p "$prompt" \
        --allowedTools "Bash Edit Read Write Glob Grep" \
        --permission-mode acceptEdits \
        2>&1) || {
        send_long_message "$chat_id" "Task finished (possibly with errors):

$output"
        return
    }

    if [ -z "$output" ]; then
        send_message "$chat_id" "Claude returned an empty response."
        return
    fi

    send_long_message "$chat_id" "$output"
}

# -----------------------------------------------------------
# Command: /run - Execute a shell command (with confirmation)
# -----------------------------------------------------------
cmd_run_request() {
    local chat_id="$1"
    local command="$2"

    # Save pending command
    local pending_id
    pending_id=$(date +%s%N | md5sum | head -c 8)
    echo "$command" > "$PENDING_DIR/$pending_id"

    send_message "$chat_id" "Execute this command?

\`$command\`

Reply /yes to confirm or /no to cancel." ""
}

cmd_run_execute() {
    local chat_id="$1"

    # Find most recent pending command
    local latest
    latest=$(ls -t "$PENDING_DIR"/ 2>/dev/null | head -1)

    if [ -z "$latest" ]; then
        send_message "$chat_id" "No pending command to approve."
        return
    fi

    local command
    command=$(cat "$PENDING_DIR/$latest")
    rm -f "$PENDING_DIR/$latest"

    send_message "$chat_id" "Running: \`$command\`" ""

    local output
    output=$(timeout 120 bash -c "$command" 2>&1) || true

    if [ -z "$output" ]; then
        output="(no output)"
    fi

    send_long_message "$chat_id" "$output"
}

cmd_run_cancel() {
    local chat_id="$1"

    rm -f "$PENDING_DIR"/* 2>/dev/null
    send_message "$chat_id" "Cancelled."
}

# -----------------------------------------------------------
# Command: /yolo - Execute shell command immediately (no confirm)
# -----------------------------------------------------------
cmd_yolo() {
    local chat_id="$1"
    local command="$2"

    send_message "$chat_id" "Running: \`$command\`" ""

    local output
    output=$(timeout 120 bash -c "$command" 2>&1) || true

    if [ -z "$output" ]; then
        output="(no output)"
    fi

    send_long_message "$chat_id" "$output"
}

# -----------------------------------------------------------
# Command: /cd - Change working directory
# -----------------------------------------------------------
cmd_cd() {
    local chat_id="$1"
    local dir="$2"

    if [ -d "$dir" ]; then
        WORK_DIR="$dir"
        # Persist it
        sed -i '/^CLAUDE_WORK_DIR=/d' "$BRIDGE_CONFIG" 2>/dev/null || true
        echo "CLAUDE_WORK_DIR=$dir" >> "$BRIDGE_CONFIG"
        send_message "$chat_id" "Working directory: \`$dir\`" ""
    else
        send_message "$chat_id" "Directory not found: $dir"
    fi
}

# -----------------------------------------------------------
# Command: /ping
# -----------------------------------------------------------
cmd_ping() {
    local chat_id="$1"
    send_message "$chat_id" "Pong! $(date '+%Y-%m-%d %H:%M:%S %Z')" ""
}

# -----------------------------------------------------------
# Command: /status
# -----------------------------------------------------------
cmd_status() {
    local chat_id="$1"

    local load mem disk uptime_str
    load=$(uptime | awk -F'load average:' '{print $2}' | xargs)
    mem=$(free -h 2>/dev/null | awk '/^Mem:/{print $3 "/" $2}' || echo "N/A")
    disk=$(df -h / 2>/dev/null | awk 'NR==2{print $5}' || echo "N/A")
    uptime_str=$(uptime -p 2>/dev/null || uptime | awk '{print $3,$4}')

    send_message "$chat_id" "Server Status

Uptime: $uptime_str
Load: $load
Memory: $mem
Disk: $disk
Work dir: $WORK_DIR
Time: $(date '+%Y-%m-%d %H:%M:%S %Z')" ""
}

# -----------------------------------------------------------
# Command: /help
# -----------------------------------------------------------
cmd_help() {
    local chat_id="$1"
    send_message "$chat_id" "Commands:

/ask <question> - Ask Claude (text only, no tools)
/task <instruction> - Claude executes with tools (edit files, run commands)
/run <command> - Shell command (asks confirmation)
/yolo <command> - Shell command (no confirmation)
/cd <path> - Change working directory
/ping - Check if alive
/status - Server health
/help - This message

Current work dir: $WORK_DIR" ""
}

# -----------------------------------------------------------
# Discovery: first message sets the authorized chat ID
# -----------------------------------------------------------
discover_chat_id() {
    echo "Waiting for first message to discover chat ID..."
    echo "Send /ping to your bot in Telegram."

    local offset=0
    while [ -z "$CHAT_ID" ]; do
        local response
        response=$(get_updates "$offset")

        CHAT_ID=$(echo "$response" | bun -e '
            const data = JSON.parse(await Bun.stdin.text());
            const results = data.result || [];
            for (const update of results) {
                const msg = update.message;
                if (msg && msg.text) {
                    console.log(msg.chat.id);
                    break;
                }
            }
        ' 2>/dev/null || echo "")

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

    echo "CHAT_ID=$CHAT_ID" > "$BRIDGE_CONFIG"
    [ -n "${WORK_DIR:-}" ] && echo "CLAUDE_WORK_DIR=$WORK_DIR" >> "$BRIDGE_CONFIG"
    chmod 600 "$BRIDGE_CONFIG"
    echo "Authorized chat ID: $CHAT_ID"
}

# -----------------------------------------------------------
# Main loop: long-poll Telegram and dispatch commands
# -----------------------------------------------------------
main_loop() {
    if [ -z "$CHAT_ID" ]; then
        discover_chat_id
        send_message "$CHAT_ID" "Bridge connected! Send /help for commands."
    fi

    echo "Bridge running. Authorized chat: $CHAT_ID"
    echo "Working directory: $WORK_DIR"

    local offset=0

    while true; do
        local response
        response=$(get_updates "$offset") || {
            sleep 5
            continue
        }

        # Parse all messages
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
            local cmd text chat_id_in
            chat_id_in=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.chat_id)' 2>/dev/null || echo "")
            text=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.text)' 2>/dev/null || echo "")

            # Auth check
            check_authorized "$chat_id_in" || continue

            # Extract command and arguments
            cmd=$(echo "$text" | awk '{print $1}')
            local args="${text#"$cmd"}"
            args="${args# }"  # trim leading space

            case "$cmd" in
                /ask)
                    [ -z "$args" ] && { send_message "$chat_id_in" "Usage: /ask <question>" ""; continue; }
                    cmd_ask "$chat_id_in" "$args" &
                    ;;
                /task)
                    [ -z "$args" ] && { send_message "$chat_id_in" "Usage: /task <instruction>" ""; continue; }
                    cmd_task "$chat_id_in" "$args" &
                    ;;
                /run)
                    [ -z "$args" ] && { send_message "$chat_id_in" "Usage: /run <command>" ""; continue; }
                    cmd_run_request "$chat_id_in" "$args"
                    ;;
                /yes)
                    cmd_run_execute "$chat_id_in" &
                    ;;
                /no)
                    cmd_run_cancel "$chat_id_in"
                    ;;
                /yolo)
                    [ -z "$args" ] && { send_message "$chat_id_in" "Usage: /yolo <command>" ""; continue; }
                    cmd_yolo "$chat_id_in" "$args" &
                    ;;
                /cd)
                    [ -z "$args" ] && { send_message "$chat_id_in" "Usage: /cd <path>" ""; continue; }
                    cmd_cd "$chat_id_in" "$args"
                    ;;
                /ping)
                    cmd_ping "$chat_id_in"
                    ;;
                /status)
                    cmd_status "$chat_id_in"
                    ;;
                /help|/start)
                    cmd_help "$chat_id_in"
                    ;;
                *)
                    # Treat bare text as /ask
                    cmd_ask "$chat_id_in" "$text" &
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
    done
}

# -----------------------------------------------------------
# Entry
# -----------------------------------------------------------
case "${1:-run}" in
    run)
        main_loop
        ;;
    *)
        echo "Usage: $0 [run]"
        echo ""
        echo "Environment variables:"
        echo "  CLAUDE_WORK_DIR  - Default working directory (default: \$HOME)"
        exit 1
        ;;
esac

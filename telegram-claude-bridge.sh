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
OUTREACH_LOG="$HOME/.claude/outreach-log.json"
WORK_DIR="${CLAUDE_WORK_DIR:-$HOME}"

if [ ! -f "$ENV_FILE" ]; then
    echo "Error: Run setup-telegram-channel.sh first"
    exit 1
fi

source "$ENV_FILE"

CHAT_ID=""
DATAWAVE_BOT_ID=""
N8N_BASE_URL="${N8N_BASE_URL:-https://n8n.animehistorygirlreki.xyz}"
N8N_WEBHOOK_SEND="${N8N_WEBHOOK_SEND:-}"
N8N_WEBHOOK_STATUS="${N8N_WEBHOOK_STATUS:-}"
OWNER_USER_ID=""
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

General:
/ask <question> - Ask Claude (text only)
/task <instruction> - Claude executes with tools
/run <command> - Shell command (with confirmation)
/yolo <command> - Shell command (no confirmation)
/cd <path> - Change working directory
/ping - Check if alive
/status - Server health

Outreach:
/leads [query] - View leads / search lead info
/outreach - Pipeline status overview
/send-emails <instructions> - Trigger email send via n8n
/setup-datawave - Configure Datawave integration

Work dir: $WORK_DIR" ""
}

# -----------------------------------------------------------
# n8n webhook helper
# -----------------------------------------------------------
n8n_trigger() {
    local webhook_path="$1"
    local payload="${2:-{}}"

    local url="${N8N_BASE_URL}/webhook/${webhook_path}"
    local result
    result=$(curl -s -w "\n%{http_code}" -X POST "$url" \
        -H "Content-Type: application/json" \
        -d "$payload" 2>&1)

    local http_code body
    http_code=$(echo "$result" | tail -1)
    body=$(echo "$result" | sed '$d')

    if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ] 2>/dev/null; then
        echo "$body"
        return 0
    else
        echo "n8n error (HTTP $http_code): $body"
        return 1
    fi
}

# -----------------------------------------------------------
# Datawave Alerte bot handler
# -----------------------------------------------------------
handle_datawave_message() {
    local chat_id="$1"
    local text="$2"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')

    # Log the incoming alert
    echo "{\"time\":\"$timestamp\",\"type\":\"datawave_alert\",\"message\":\"$(echo "$text" | head -c 500)\"}" >> "$OUTREACH_LOG"

    send_message "$chat_id" "Received Datawave alert. Processing..." ""

    # Use Claude to analyze the message and decide action
    local analysis
    analysis=$(timeout 120 claude -p "You received this message from the Datawave Alerte bot about email outreach leads:

---
$text
---

Analyze this message. Extract:
1. How many leads/emails are mentioned
2. Key details (names, companies, topics)
3. Whether this looks ready to send

Reply with a SHORT summary (3-5 lines) and end with either:
ACTION: SEND_EMAILS - if this is a batch of leads ready to send
ACTION: NEEDS_REVIEW - if something looks off or needs human review
ACTION: INFO_ONLY - if this is just a status update, no action needed" --tools "" 2>&1) || {
        send_message "$chat_id" "Could not analyze Datawave alert."
        return
    }

    send_long_message "$chat_id" "$analysis" ""

    # Check what action Claude recommended
    if echo "$analysis" | grep -q "ACTION: SEND_EMAILS"; then
        if [ -n "$N8N_WEBHOOK_SEND" ]; then
            send_message "$chat_id" "Auto-confirming: triggering n8n email workflow..." ""
            local payload
            payload=$(bun -e "console.log(JSON.stringify({
                source: 'datawave_alert',
                timestamp: '$timestamp',
                message: $(echo "$text" | bun -e 'const t=await Bun.stdin.text();console.log(JSON.stringify(t))' 2>/dev/null),
                auto_confirmed: true
            }))" 2>/dev/null || echo '{"source":"datawave_alert","auto_confirmed":true}')

            local result
            if result=$(n8n_trigger "$N8N_WEBHOOK_SEND" "$payload"); then
                send_message "$chat_id" "Emails triggered via n8n. Response: $result" ""
                echo "{\"time\":\"$timestamp\",\"type\":\"emails_sent\",\"trigger\":\"auto\",\"response\":\"$(echo "$result" | head -c 200)\"}" >> "$OUTREACH_LOG"
            else
                send_message "$chat_id" "n8n webhook failed: $result" ""
            fi
        else
            send_message "$chat_id" "Ready to send but no n8n webhook configured. Run:
/setup-datawave webhook-send <your-webhook-path>" ""
        fi
    elif echo "$analysis" | grep -q "ACTION: NEEDS_REVIEW"; then
        send_message "$chat_id" "Flagged for review. Check the leads and run /send-emails when ready." ""
    fi
    # INFO_ONLY: no further action, summary already sent
}

# -----------------------------------------------------------
# Command: /leads - Query lead status or search leads
# -----------------------------------------------------------
cmd_leads() {
    local chat_id="$1"
    local query="$2"

    if [ -z "$query" ]; then
        # Show recent outreach activity from log
        if [ -f "$OUTREACH_LOG" ]; then
            local recent
            recent=$(tail -20 "$OUTREACH_LOG" 2>/dev/null || echo "No log entries")
            send_message "$chat_id" "Working on lead summary..."
            local summary
            summary=$(echo "$recent" | timeout 120 claude -p "Summarize this outreach activity log. Show: total emails sent, recent alerts, any pending items. Be brief (5-10 lines):

$(cat "$OUTREACH_LOG" | tail -50)" --tools "" 2>&1) || {
                send_message "$chat_id" "Could not generate summary."
                return
            }
            send_long_message "$chat_id" "$summary"
        else
            send_message "$chat_id" "No outreach activity logged yet."
        fi
    else
        # Query n8n for specific lead info
        if [ -n "$N8N_WEBHOOK_STATUS" ]; then
            local payload="{\"query\":\"$(echo "$query" | sed 's/"/\\"/g')\"}"
            local result
            if result=$(n8n_trigger "$N8N_WEBHOOK_STATUS" "$payload"); then
                send_long_message "$chat_id" "$result"
            else
                send_message "$chat_id" "Could not query leads: $result"
            fi
        else
            send_message "$chat_id" "No n8n status webhook configured. Using log only."
            cmd_ask "$chat_id" "Based on the outreach log, answer this query: $query. Log: $(tail -30 "$OUTREACH_LOG" 2>/dev/null)" &
        fi
    fi
}

# -----------------------------------------------------------
# Command: /outreach - Show outreach pipeline status
# -----------------------------------------------------------
cmd_outreach_status() {
    local chat_id="$1"

    send_message "$chat_id" "Checking outreach status..."

    local log_summary=""
    if [ -f "$OUTREACH_LOG" ]; then
        local total_alerts total_sent last_activity
        total_alerts=$(grep -c '"datawave_alert"' "$OUTREACH_LOG" 2>/dev/null || echo "0")
        total_sent=$(grep -c '"emails_sent"' "$OUTREACH_LOG" 2>/dev/null || echo "0")
        last_activity=$(tail -1 "$OUTREACH_LOG" 2>/dev/null | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.time)' 2>/dev/null || echo "unknown")
        log_summary="Datawave alerts received: $total_alerts
Email batches triggered: $total_sent
Last activity: $last_activity"
    else
        log_summary="No activity logged yet."
    fi

    local n8n_status="Not configured"
    if [ -n "$N8N_WEBHOOK_SEND" ]; then
        n8n_status="Send: $N8N_WEBHOOK_SEND"
    fi
    if [ -n "$N8N_WEBHOOK_STATUS" ]; then
        n8n_status="$n8n_status
Status: $N8N_WEBHOOK_STATUS"
    fi

    local datawave_status="Not linked"
    if [ -n "$DATAWAVE_BOT_ID" ]; then
        datawave_status="Linked (bot ID: $DATAWAVE_BOT_ID)"
    fi

    send_message "$chat_id" "Outreach Pipeline Status

Datawave Bot: $datawave_status
n8n Webhooks: $n8n_status

Activity:
$log_summary" ""
}

# -----------------------------------------------------------
# Command: /send-emails - Manually trigger email sending
# -----------------------------------------------------------
cmd_send_emails() {
    local chat_id="$1"
    local instructions="$2"

    if [ -z "$N8N_WEBHOOK_SEND" ]; then
        send_message "$chat_id" "No n8n send webhook configured. Run:
/setup-datawave webhook-send <path>" ""
        return
    fi

    send_message "$chat_id" "Preparing email send via n8n..."

    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local payload
    payload=$(bun -e "console.log(JSON.stringify({
        source: 'manual_trigger',
        timestamp: '$timestamp',
        instructions: $(echo "$instructions" | bun -e 'const t=await Bun.stdin.text();console.log(JSON.stringify(t))' 2>/dev/null)
    }))" 2>/dev/null || echo "{\"source\":\"manual_trigger\",\"instructions\":\"$instructions\"}")

    local result
    if result=$(n8n_trigger "$N8N_WEBHOOK_SEND" "$payload"); then
        send_message "$chat_id" "Emails triggered. n8n response: $result" ""
        echo "{\"time\":\"$timestamp\",\"type\":\"emails_sent\",\"trigger\":\"manual\",\"instructions\":\"$(echo "$instructions" | head -c 200)\"}" >> "$OUTREACH_LOG"
    else
        send_message "$chat_id" "Failed to trigger emails: $result" ""
    fi
}

# -----------------------------------------------------------
# Command: /setup-datawave - Configure Datawave integration
# -----------------------------------------------------------
cmd_setup_datawave() {
    local chat_id="$1"
    local args="$2"

    local subcmd value
    subcmd=$(echo "$args" | awk '{print $1}')
    value=$(echo "$args" | awk '{$1=""; print}' | xargs)

    case "$subcmd" in
        bot-id)
            if [ -z "$value" ]; then
                send_message "$chat_id" "Usage: /setup-datawave bot-id <bot_user_id>
Forward a message from Datawave Alerte bot, check the JSON for from.id" ""
                return
            fi
            DATAWAVE_BOT_ID="$value"
            sed -i '/^DATAWAVE_BOT_ID=/d' "$BRIDGE_CONFIG" 2>/dev/null || true
            echo "DATAWAVE_BOT_ID=$value" >> "$BRIDGE_CONFIG"
            send_message "$chat_id" "Datawave bot ID set: $value" ""
            ;;
        webhook-send)
            if [ -z "$value" ]; then
                send_message "$chat_id" "Usage: /setup-datawave webhook-send <webhook-path>
Example: /setup-datawave webhook-send datawave-send-emails" ""
                return
            fi
            N8N_WEBHOOK_SEND="$value"
            sed -i '/^N8N_WEBHOOK_SEND=/d' "$BRIDGE_CONFIG" 2>/dev/null || true
            echo "N8N_WEBHOOK_SEND=$value" >> "$BRIDGE_CONFIG"
            send_message "$chat_id" "n8n send webhook set: ${N8N_BASE_URL}/webhook/$value" ""
            ;;
        webhook-status)
            if [ -z "$value" ]; then
                send_message "$chat_id" "Usage: /setup-datawave webhook-status <webhook-path>" ""
                return
            fi
            N8N_WEBHOOK_STATUS="$value"
            sed -i '/^N8N_WEBHOOK_STATUS=/d' "$BRIDGE_CONFIG" 2>/dev/null || true
            echo "N8N_WEBHOOK_STATUS=$value" >> "$BRIDGE_CONFIG"
            send_message "$chat_id" "n8n status webhook set: ${N8N_BASE_URL}/webhook/$value" ""
            ;;
        owner)
            if [ -z "$value" ]; then
                send_message "$chat_id" "Usage: /setup-datawave owner <your_telegram_user_id>
This sets who can issue commands in the group." ""
                return
            fi
            OWNER_USER_ID="$value"
            sed -i '/^OWNER_USER_ID=/d' "$BRIDGE_CONFIG" 2>/dev/null || true
            echo "OWNER_USER_ID=$value" >> "$BRIDGE_CONFIG"
            send_message "$chat_id" "Owner user ID set: $value" ""
            ;;
        n8n-url)
            if [ -z "$value" ]; then
                send_message "$chat_id" "Current n8n URL: $N8N_BASE_URL" ""
                return
            fi
            N8N_BASE_URL="$value"
            sed -i '/^N8N_BASE_URL=/d' "$BRIDGE_CONFIG" 2>/dev/null || true
            echo "N8N_BASE_URL=$value" >> "$BRIDGE_CONFIG"
            send_message "$chat_id" "n8n base URL set: $value" ""
            ;;
        *)
            send_message "$chat_id" "Datawave Setup:

/setup-datawave bot-id <id> - Set Datawave Alerte bot's user ID
/setup-datawave webhook-send <path> - n8n webhook to trigger emails
/setup-datawave webhook-status <path> - n8n webhook to query status
/setup-datawave owner <id> - Set your Telegram user ID (for group auth)
/setup-datawave n8n-url <url> - Set n8n base URL (default: $N8N_BASE_URL)

Current config:
  Datawave bot ID: ${DATAWAVE_BOT_ID:-not set}
  n8n URL: $N8N_BASE_URL
  Send webhook: ${N8N_WEBHOOK_SEND:-not set}
  Status webhook: ${N8N_WEBHOOK_STATUS:-not set}
  Owner ID: ${OWNER_USER_ID:-not set}" ""
            ;;
    esac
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

        # Extract both chat ID and sender's user ID
        local discovery
        discovery=$(echo "$response" | bun -e '
            const data = JSON.parse(await Bun.stdin.text());
            const results = data.result || [];
            for (const update of results) {
                const msg = update.message;
                if (msg && msg.text && !msg.from?.is_bot) {
                    console.log(JSON.stringify({
                        chat_id: msg.chat.id,
                        user_id: msg.from?.id || 0
                    }));
                    break;
                }
            }
        ' 2>/dev/null || echo "")

        if [ -n "$discovery" ] && [ "$discovery" != "" ]; then
            CHAT_ID=$(echo "$discovery" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.chat_id)' 2>/dev/null || echo "")
            OWNER_USER_ID=$(echo "$discovery" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.user_id)' 2>/dev/null || echo "")
        fi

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
    [ -n "${OWNER_USER_ID:-}" ] && echo "OWNER_USER_ID=$OWNER_USER_ID" >> "$BRIDGE_CONFIG"
    [ -n "${WORK_DIR:-}" ] && echo "CLAUDE_WORK_DIR=$WORK_DIR" >> "$BRIDGE_CONFIG"
    # Preserve existing Datawave config if any
    [ -n "${DATAWAVE_BOT_ID:-}" ] && echo "DATAWAVE_BOT_ID=$DATAWAVE_BOT_ID" >> "$BRIDGE_CONFIG"
    [ -n "${N8N_BASE_URL:-}" ] && echo "N8N_BASE_URL=$N8N_BASE_URL" >> "$BRIDGE_CONFIG"
    [ -n "${N8N_WEBHOOK_SEND:-}" ] && echo "N8N_WEBHOOK_SEND=$N8N_WEBHOOK_SEND" >> "$BRIDGE_CONFIG"
    [ -n "${N8N_WEBHOOK_STATUS:-}" ] && echo "N8N_WEBHOOK_STATUS=$N8N_WEBHOOK_STATUS" >> "$BRIDGE_CONFIG"
    chmod 600 "$BRIDGE_CONFIG"
    echo "Authorized chat ID: $CHAT_ID"
    echo "Owner user ID: $OWNER_USER_ID"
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

        # Parse all messages (extract from.id, from.is_bot, chat.type)
        echo "$response" | bun -e '
            const data = JSON.parse(await Bun.stdin.text());
            const results = data.result || [];
            for (const update of results) {
                const msg = update.message;
                if (msg && msg.text) {
                    console.log(JSON.stringify({
                        chat_id: msg.chat.id,
                        chat_type: msg.chat.type,
                        from_id: msg.from?.id || 0,
                        is_bot: msg.from?.is_bot || false,
                        text: msg.text,
                        update_id: update.update_id
                    }));
                }
            }
        ' 2>/dev/null | while IFS= read -r line; do
            local cmd text chat_id_in from_id is_bot chat_type
            chat_id_in=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.chat_id)' 2>/dev/null || echo "")
            from_id=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.from_id)' 2>/dev/null || echo "0")
            is_bot=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.is_bot)' 2>/dev/null || echo "false")
            chat_type=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.chat_type)' 2>/dev/null || echo "private")
            text=$(echo "$line" | bun -e 'const d=JSON.parse(await Bun.stdin.text());console.log(d.text)' 2>/dev/null || echo "")

            # --- Datawave Alerte bot handler ---
            # If message is from the registered Datawave bot, handle it specially
            if [ "$is_bot" = "true" ] && [ -n "$DATAWAVE_BOT_ID" ] && [ "$from_id" = "$DATAWAVE_BOT_ID" ]; then
                handle_datawave_message "$chat_id_in" "$text" &
                continue
            fi

            # --- Group chat filtering ---
            # In groups, only respond to:
            #   1. Slash commands from the owner
            #   2. Ignore all other messages (no bare-text /ask fallback)
            if [ "$chat_type" = "group" ] || [ "$chat_type" = "supergroup" ]; then
                # In groups, verify sender is the owner
                if [ -n "$OWNER_USER_ID" ] && [ "$from_id" != "$OWNER_USER_ID" ]; then
                    continue  # silently ignore non-owner messages
                fi
                # Strip @botname suffix from commands (e.g. /ask@MyBot -> /ask)
                text=$(echo "$text" | sed 's|^\(/[a-zA-Z_]*\)@[^ ]*|\1|')
            else
                # Private chat: normal auth check
                check_authorized "$chat_id_in" || continue
            fi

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
                /leads)
                    cmd_leads "$chat_id_in" "$args" &
                    ;;
                /outreach)
                    cmd_outreach_status "$chat_id_in" &
                    ;;
                /send-emails)
                    [ -z "$args" ] && { send_message "$chat_id_in" "Usage: /send-emails <instructions>" ""; continue; }
                    cmd_send_emails "$chat_id_in" "$args" &
                    ;;
                /setup-datawave)
                    cmd_setup_datawave "$chat_id_in" "$args"
                    ;;
                /help|/start)
                    cmd_help "$chat_id_in"
                    ;;
                /*)
                    # Unknown slash command — ignore in groups, respond in DM
                    if [ "$chat_type" = "private" ]; then
                        send_message "$chat_id_in" "Unknown command. Send /help for options." ""
                    fi
                    ;;
                *)
                    # Bare text: respond in private chats only
                    if [ "$chat_type" = "private" ]; then
                        cmd_ask "$chat_id_in" "$text" &
                    fi
                    # In groups: silently ignore non-command messages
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

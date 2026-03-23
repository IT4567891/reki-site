#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Claude Code Telegram Channel - Setup Script
# Sets up remote control of Claude Code via Telegram
# ============================================================

BOLD='\033[1m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# -----------------------------------------------------------
# 1. Check prerequisites
# -----------------------------------------------------------
info "Checking prerequisites..."

command -v bun   >/dev/null 2>&1 || error "Bun is required. Install from https://bun.sh"
command -v claude >/dev/null 2>&1 || error "Claude Code CLI is required. Install from https://claude.ai/code"

BUN_VERSION=$(bun --version)
CLAUDE_VERSION=$(claude --version 2>/dev/null || echo "unknown")
info "Bun version:   $BUN_VERSION"
info "Claude version: $CLAUDE_VERSION"

# -----------------------------------------------------------
# 2. Get Telegram Bot Token
# -----------------------------------------------------------
echo ""
echo -e "${BOLD}=== Telegram Bot Setup ===${NC}"
echo ""
echo "If you haven't created a bot yet:"
echo "  1. Open Telegram and message @BotFather"
echo "  2. Send /newbot"
echo "  3. Give it a name (e.g., 'Reki Claude Bot')"
echo "  4. Give it a username ending in 'bot' (e.g., 'reki_claude_bot')"
echo "  5. Copy the token BotFather gives you"
echo ""

if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then
    info "Using TELEGRAM_BOT_TOKEN from environment"
    TOKEN="$TELEGRAM_BOT_TOKEN"
else
    read -rp "Paste your Telegram bot token: " TOKEN
fi

[ -z "$TOKEN" ] && error "Token cannot be empty"

# -----------------------------------------------------------
# 3. Install the official Telegram plugin
# -----------------------------------------------------------
info "Adding Anthropic plugin marketplace..."
claude --print-only 2>/dev/null || true
echo "/plugin marketplace add anthropics/claude-plugins-official" | claude --non-interactive 2>/dev/null || {
    warn "Could not add marketplace automatically. You may need to run this manually:"
    echo "  claude -> /plugin marketplace add anthropics/claude-plugins-official"
}

info "Installing Telegram plugin..."
echo "/plugin install telegram@claude-plugins-official" | claude --non-interactive 2>/dev/null || {
    warn "Could not install plugin automatically. You may need to run this manually:"
    echo "  claude -> /plugin install telegram@claude-plugins-official"
}

# -----------------------------------------------------------
# 4. Configure the token
# -----------------------------------------------------------
info "Configuring Telegram bot token..."
CHANNEL_DIR="$HOME/.claude/channels/telegram"
mkdir -p "$CHANNEL_DIR"
echo "TELEGRAM_BOT_TOKEN=$TOKEN" > "$CHANNEL_DIR/.env"
chmod 600 "$CHANNEL_DIR/.env"
info "Token saved to $CHANNEL_DIR/.env"

# -----------------------------------------------------------
# 5. Export for systemd service
# -----------------------------------------------------------
ENV_FILE="$HOME/.claude/telegram-channel.env"
cat > "$ENV_FILE" <<ENVEOF
TELEGRAM_BOT_TOKEN=$TOKEN
ENVEOF
chmod 600 "$ENV_FILE"
info "Environment file created at $ENV_FILE"

# -----------------------------------------------------------
# 6. Install systemd service
# -----------------------------------------------------------
echo ""
echo -e "${BOLD}=== Systemd Service Setup ===${NC}"
echo ""

SERVICE_DIR="$HOME/.config/systemd/user"
mkdir -p "$SERVICE_DIR"

WORKING_DIR="$(pwd)"

cat > "$SERVICE_DIR/claude-telegram.service" <<SERVICEEOF
[Unit]
Description=Claude Code Telegram Channel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$WORKING_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$(command -v claude) --channels plugin:telegram@claude-plugins-official --dangerously-skip-permissions
Restart=on-failure
RestartSec=10

[Install]
WantedBy=default.target
SERVICEEOF

info "Systemd service installed at $SERVICE_DIR/claude-telegram.service"

# Enable lingering so user services run without login
loginctl enable-linger "$(whoami)" 2>/dev/null || warn "Could not enable linger. Run: sudo loginctl enable-linger $(whoami)"

systemctl --user daemon-reload 2>/dev/null || warn "Could not reload systemd. You may need to run: systemctl --user daemon-reload"

echo ""
echo -e "${BOLD}=== Setup Complete ===${NC}"
echo ""
echo "Next steps:"
echo ""
echo "  1. Start the channel service:"
echo "     systemctl --user start claude-telegram"
echo ""
echo "  2. Open Telegram and message your bot"
echo "     It will reply with a pairing code"
echo ""
echo "  3. In Claude Code, pair your account:"
echo "     /telegram:access pair <code>"
echo ""
echo "  4. Lock down access:"
echo "     /telegram:access policy allowlist"
echo ""
echo "  5. Enable on boot:"
echo "     systemctl --user enable claude-telegram"
echo ""
echo "  6. Check status anytime:"
echo "     systemctl --user status claude-telegram"
echo ""
echo "  Manual start (without systemd):"
echo "     claude --channels plugin:telegram@claude-plugins-official"
echo ""

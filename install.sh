#!/usr/bin/env bash
# Generic idempotent setup for vix: Antigravity (agy) + Claude Code (personal + work)
# + Codex + agent-deck + verification rules & skills.
# Safe to re-run anytime; preserves existing credentials and machine-local settings.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CFG_BASE="${XDG_CONFIG_HOME:-$HOME/.config}"
CONFIG_DIR="${CFG_BASE}/vix"
LEGACY_CONFIG_DIR="${CFG_BASE}/agent-ctl"
INSTALL_PLUGINS=1
AUTO_SYNC=""
JOIN_HUB=0
JOIN_HUB_NAME=""
JOIN_HUB_TARGET=""
WORK_CONFIG_DIR_EXPLICIT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-plugins)        INSTALL_PLUGINS=0 ;;
        --plugins)           INSTALL_PLUGINS=1 ;;
        --enable-auto-sync)  AUTO_SYNC="enable" ;;
        --disable-auto-sync) AUTO_SYNC="disable" ;;
        --work-config-dir)
            WORK_CONFIG_DIR_EXPLICIT="${2:?--work-config-dir requires a path}"
            shift
            ;;
        --hub)
            JOIN_HUB_TARGET="${2:?--hub requires user@host}"
            shift
            ;;
        --join-hub)
            JOIN_HUB=1
            if [ "${2:-}" != "" ] && [[ "${2:-}" != --* ]]; then
                JOIN_HUB_NAME="$2"
                shift
            fi
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./install.sh [options]

Options:
  --no-plugins              Skip plugin and agent-deck binary installation
  --work-config-dir <path>  Claude work profile dir (default: ~/.claude-work)
  --enable-auto-sync        Install a 5-minute pull-only git sync timer (main branch)
  --disable-auto-sync       Remove the background auto-sync timer
  --join-hub [name]         Register this PC with your agent-deck cloud hub
  --hub <user@hub.ts.net>   Explicit hub SSH target for --join-hub (optional; auto-discovered)
EOF
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
    shift
done

command -v jq  >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }
command -v git >/dev/null 2>&1 || { echo "Error: git is required." >&2; exit 1; }

if [ -z "$WORK_CONFIG_DIR_EXPLICIT" ] && [ -z "${CLAUDE_WORK_CONFIG_DIR:-}" ]; then
    # shellcheck disable=SC1090,SC1091
    [ -f "${LEGACY_CONFIG_DIR}/config.env" ] && source "${LEGACY_CONFIG_DIR}/config.env"
    # shellcheck disable=SC1090,SC1091
    [ -f "${CONFIG_DIR}/config.env" ] && source "${CONFIG_DIR}/config.env"
fi
WORK_CONFIG_DIR="${WORK_CONFIG_DIR_EXPLICIT:-${CLAUDE_WORK_CONFIG_DIR:-$HOME/.claude-work}}"

link_item() {
    local src="$1" dst="$2"
    mkdir -p "$(dirname "$dst")"
    if [ -L "$dst" ]; then
        rm -f "$dst"
    elif [ -e "$dst" ]; then
        local bak
        bak="${dst}.bak.$(date +%Y%m%d%H%M%S)"
        mv "$dst" "$bak"
        echo "  backed up existing $dst -> $bak"
    fi
    ln -s "$src" "$dst"
    echo "  linked $dst -> $src"
}

merge_json() {
    local tmpl="$1" dst="$2"
    mkdir -p "$(dirname "$dst")"
    local rendered
    rendered=$(sed "s|__HOME__|$HOME|g" "$tmpl")
    local tmp
    tmp="$(umask 077 && mktemp "${dst}.tmp.XXXXXX")"
    if [ -f "$dst" ] && jq -e 'type == "object"' "$dst" >/dev/null 2>&1; then
        if ! jq -s '.[0] * .[1]' "$dst" <(printf '%s' "$rendered") > "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    else
        if ! printf '%s\n' "$rendered" | jq '.' > "$tmp"; then
            rm -f "$tmp"
            return 1
        fi
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$dst"
    echo "  merged settings -> $dst"
}

install_claude_tool_guard_hook() {
    local dst="$1"
    if ! jq -e 'type == "object"' "$dst" >/dev/null 2>&1; then
        echo "  warn: skipping PreToolUse tool-guard hook for invalid JSON in $dst" >&2
        return 0
    fi
    local guard_cmd="bash \"${HOME}/.local/bin/vix-tool-guard\""
    local tmp
    tmp="$(umask 077 && mktemp "${dst}.tmp.XXXXXX")"
    if ! jq --arg cmd "$guard_cmd" '
        .hooks = (.hooks // {})
        | .hooks.PreToolUse = (
            ((.hooks.PreToolUse // [])
              | map(.hooks = ((.hooks // []) | map(select(((.command // "") | contains("vix-tool-guard")) | not))))
              | map(select((.hooks | length) > 0)))
            + [{"matcher": "Bash", "hooks": [{"type": "command", "command": $cmd}]}]
          )
    ' "$dst" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        echo "  warn: skipping PreToolUse tool-guard hook for unexpected JSON shape in $dst" >&2
        return 0
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$dst"
    echo "  registered PreToolUse tool-guard hook -> $dst"
}

echo "==> Linking executable launchers & statuslines"
chmod +x "$REPO_DIR/bin/"* "$REPO_DIR/claude/statusline-command.sh" \
         "$REPO_DIR/install.sh" "$REPO_DIR/sync.sh" "$REPO_DIR/join-hub.sh" "$REPO_DIR/hub/deploy-gcp.sh"
[ -f "$REPO_DIR/bootstrap.sh" ] && chmod +x "$REPO_DIR/bootstrap.sh"
[ -f "$REPO_DIR/checks/run.sh" ] && chmod +x "$REPO_DIR/checks/run.sh"
for f in "$REPO_DIR/checks/rules/"*.sh "$REPO_DIR/tests/"*.sh "$REPO_DIR/.release/"*.sh "$REPO_DIR/lib/"*.sh "$REPO_DIR/hooks/"*; do
    [ -f "$f" ] && chmod +x "$f"
done

for f in "$REPO_DIR/bin/"*; do
    link_item "$f" "$HOME/.local/bin/$(basename "$f")"
done
if [ -f "$REPO_DIR/hooks/tool-guard.sh" ]; then
    link_item "$REPO_DIR/hooks/tool-guard.sh" "$HOME/.local/bin/vix-tool-guard"
fi
# Remove dangling symlinks in ~/.local/bin that pointed to renamed scripts in this repo or legacy agent-ctl
for l in "$HOME/.local/bin/"*; do
    [ -L "$l" ] || continue
    target="$(readlink "$l")"
    case "$target" in
        "$REPO_DIR/bin/"*|*/agent-ctl/bin/*) [ -e "$l" ] || rm -f "$l" ;;
    esac
done
link_item "$REPO_DIR/claude/statusline-command.sh" "$HOME/.claude/statusline-command.sh"

# Claude config dirs besides ~/.claude that get the vix rules, skills and settings:
# the work dir plus every Claude account slot agent-deck reports.
CLAUDE_EXTRA_DIRS=("$WORK_CONFIG_DIR")
AD_BIN="$(command -v agent-deck 2>/dev/null || echo "$HOME/.local/bin/agent-deck")"
if [ -x "$AD_BIN" ]; then
    if ad_json="$("$AD_BIN" accounts --harness claude --json 2>/dev/null)" \
        && ad_dirs="$(printf '%s\n' "$ad_json" | jq -r '.[].config_dir // empty' 2>/dev/null)"; then
        while IFS= read -r d; do
            d="${d%/}"
            [ -n "$d" ] && [ "$d" != "$HOME/.claude" ] && [ "$d" != "${WORK_CONFIG_DIR%/}" ] || continue
            case "$d" in /?*) ;; *) echo "  warn: skipping non-absolute agent-deck config_dir: $d" >&2; continue ;; esac
            CLAUDE_EXTRA_DIRS+=("$d")
        done <<< "$ad_dirs"
    else
        echo "  warn: agent-deck accounts failed; vix rules and skills go only to ~/.claude and $WORK_CONFIG_DIR" >&2
    fi
fi

echo "==> Linking shared rules/AGENTS.md, tmux.conf, agent-deck config & skills"
link_item "$REPO_DIR/rules/AGENTS.md" "$HOME/.claude/CLAUDE.md"
for d in "${CLAUDE_EXTRA_DIRS[@]}"; do link_item "$REPO_DIR/rules/AGENTS.md" "$d/CLAUDE.md"; done
link_item "$REPO_DIR/rules/AGENTS.md" "$HOME/.gemini/config/GEMINI.md"
link_item "$REPO_DIR/rules/AGENTS.md" "$HOME/.codex/AGENTS.md"
link_item "$REPO_DIR/tmux/tmux.conf" "$HOME/.tmux.conf"

mkdir -p "$HOME/.config/agent-deck"
chmod 700 "$HOME/.config/agent-deck"
AD_CFG="$HOME/.config/agent-deck/config.toml"
# agent-deck mutates config.toml at runtime (e.g. trusted_folders), so keep a
# machine-local copy rather than symlinking into this git repo.
if [ -L "$AD_CFG" ]; then
    tmp_cfg="$(mktemp)"
    cat "$AD_CFG" > "$tmp_cfg"
    rm -f "$AD_CFG"
    mv "$tmp_cfg" "$AD_CFG"
    chmod 600 "$AD_CFG"
    echo "  detached symlink $AD_CFG into machine-local copy"
elif [ ! -f "$AD_CFG" ]; then
    cp "$REPO_DIR/agent-deck/config.toml" "$AD_CFG"
    chmod 600 "$AD_CFG"
    echo "  installed $AD_CFG"
fi
if ! grep -q 'show_only_installed_tools' "$AD_CFG"; then
    printf '\n[ui]\nshow_only_installed_tools = true\n' >> "$AD_CFG"
    echo "  enabled show_only_installed_tools in $AD_CFG"
fi

for skill_dir in "$REPO_DIR/skills/agy/"*; do
    [ -d "$skill_dir" ] || continue
    link_item "$skill_dir" "$HOME/.gemini/config/skills/$(basename "$skill_dir")"
done
for skill_dir in "$REPO_DIR/skills/claude/"*; do
    [ -d "$skill_dir" ] || continue
    name="$(basename "$skill_dir")"
    link_item "$skill_dir" "$HOME/.claude/skills/$name"
    for d in "${CLAUDE_EXTRA_DIRS[@]}"; do link_item "$skill_dir" "$d/skills/$name"; done
done
for skill_dir in "$REPO_DIR/skills/shared/"*; do
    [ -d "$skill_dir" ] || continue
    name="$(basename "$skill_dir")"
    link_item "$skill_dir" "$HOME/.gemini/config/skills/$name"
    link_item "$skill_dir" "$HOME/.claude/skills/$name"
    for d in "${CLAUDE_EXTRA_DIRS[@]}"; do link_item "$skill_dir" "$d/skills/$name"; done
    link_item "$skill_dir" "$HOME/.agents/skills/$name"
done
# The `vix` skill was renamed to vix-workflow (vix is the CLI only): drop only our own stale links.
for d in "$HOME/.gemini/config/skills" "$HOME/.claude/skills" "${CLAUDE_EXTRA_DIRS[@]/%//skills}" "$HOME/.agents/skills"; do
    if [ -L "$d/vix" ] && [ "$(readlink "$d/vix")" = "$REPO_DIR/skills/shared/vix" ]; then
        rm -f "$d/vix"
        echo "  removed stale $d/vix"
    fi
done

echo "==> Migrating machine-local config to $CONFIG_DIR"
mkdir -p "$CONFIG_DIR"
chmod 700 "$CONFIG_DIR"
for cfg_file in hub.env config.env; do
    if [ ! -f "${CONFIG_DIR}/${cfg_file}" ] && [ -f "${LEGACY_CONFIG_DIR}/${cfg_file}" ]; then
        cp "${LEGACY_CONFIG_DIR}/${cfg_file}" "${CONFIG_DIR}/${cfg_file}"
        chmod 600 "${CONFIG_DIR}/${cfg_file}"
        echo "  migrated ${LEGACY_CONFIG_DIR}/${cfg_file} -> ${CONFIG_DIR}/${cfg_file} (legacy preserved)"
    fi
done

echo "==> Merging non-secret base settings"
merge_json "$REPO_DIR/claude/settings.base.json" "$HOME/.claude/settings.json"
install_claude_tool_guard_hook "$HOME/.claude/settings.json"
for d in "${CLAUDE_EXTRA_DIRS[@]}"; do
    slot_settings="$d/settings.json"
    # Missing or dangling -> link ours; a live link elsewhere is someone's managed settings: leave it.
    if [ ! -e "$slot_settings" ] || [ "$(readlink "$slot_settings" 2>/dev/null)" = "$HOME/.claude/settings.json" ]; then
        link_item "$HOME/.claude/settings.json" "$slot_settings"
    elif [ -L "$slot_settings" ]; then
        echo "  warn: leaving $slot_settings (links to $(readlink "$slot_settings")); add the vix tool-guard hook there yourself" >&2
    elif [ -f "$slot_settings" ]; then
        install_claude_tool_guard_hook "$slot_settings"
    fi
done
merge_json "$REPO_DIR/agy/settings.base.json" "$HOME/.gemini/antigravity-cli/settings.json"

if [ "$(uname -s)" = "Darwin" ]; then
    echo "==> Ensuring non-interactive SSH PATH in ~/.zshenv (macOS)"
    ZSENV="$HOME/.zshenv"
    touch "$ZSENV"
    if ! grep -qE '# (vix|agent-ctl) non-interactive PATH' "$ZSENV"; then
        cat >> "$ZSENV" <<'EOF'

# vix non-interactive PATH (ensures tmux and agent-deck resolve over SSH)
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
EOF
        echo "  added Homebrew + ~/.local/bin PATH to $ZSENV"
    fi
fi

if [ "$INSTALL_PLUGINS" -eq 1 ]; then
    echo "==> Installing curated plugins"
    if command -v claude >/dev/null 2>&1; then
        claude plugin marketplace add DietrichGebert/ponytail 2>/dev/null || true
        for p in \
            "superpowers@claude-plugins-official" \
            "code-review@claude-plugins-official" \
            "feature-dev@claude-plugins-official" \
            "ponytail@ponytail" \
            "agent-discussion@anthropic-plugin-directory"; do
            claude plugin install "$p" 2>/dev/null || echo "  warn: could not install $p"
        done
    else
        echo "  skip: claude CLI not found on PATH"
    fi

    if command -v agy >/dev/null 2>&1; then
        CACHE_BASE="$HOME/.claude/plugins/cache"
        for pattern in \
            "claude-plugins-official/superpowers/*" \
            "claude-plugins-official/code-review/*" \
            "claude-plugins-official/feature-dev/*" \
            "ponytail/ponytail/*" \
            "anthropic-plugin-directory/agent-discussion/*"; do
            # shellcheck disable=SC2086
            dir=$(ls -dt $CACHE_BASE/$pattern 2>/dev/null | head -1 || true)
            if [ -n "$dir" ] && [ -d "$dir" ]; then
                agy plugin install "$dir" >/dev/null 2>&1 || echo "  warn: agy plugin install failed for $dir"
            fi
        done
        if [ -d "$HOME/.gemini/config/plugins/agent-discussion/skills/agent-discussion" ]; then
            for d in "${CLAUDE_EXTRA_DIRS[@]}"; do
                link_item "$HOME/.gemini/config/plugins/agent-discussion/skills/agent-discussion" \
                          "$d/skills/agent-discussion"
            done
        fi
    else
        echo "  skip: agy CLI not found on PATH"
    fi

    echo "==> Checking agent-deck binary & user services"
    if ! command -v agent-deck >/dev/null 2>&1 && [ ! -x "$HOME/.local/bin/agent-deck" ]; then
        if command -v curl >/dev/null 2>&1; then
            tmp_ad="$(mktemp)"
            if curl -fsSL https://raw.githubusercontent.com/asheshgoplani/agent-deck/main/install.sh -o "$tmp_ad"; then
                bash "$tmp_ad" --dir "$HOME/.local/bin" --non-interactive --skip-tmux-config || echo "  warn: agent-deck install failed"
            fi
            rm -f "$tmp_ad"
        fi
    fi

    if [ -x "$HOME/.local/bin/agent-deck" ]; then
        TS_BIN="$(command -v tailscale || true)"
        if [ -z "$TS_BIN" ] && [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
            TS_BIN="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        fi
        TS_DNS=""
        if [ -n "$TS_BIN" ]; then
            TS_DNS="$("$TS_BIN" status --self --json 2>/dev/null | jq -r '.Self.DNSName // "" | rtrimstr(".")' || true)"
        fi

        if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
            mkdir -p "$HOME/.config/systemd/user"
            cat > "$HOME/.config/systemd/user/agent-deck-notify.service" <<EOF
[Unit]
Description=Agent Deck Transition & Completion Notify Daemon
After=network.target

[Service]
Type=simple
ExecStart=$HOME/.local/bin/agent-deck notify-daemon
Restart=on-failure
RestartSec=3
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
EOF
            ALLOWED_HOST_ARG=""
            [ -n "$TS_DNS" ] && ALLOWED_HOST_ARG=" --allowed-host $TS_DNS"
            cat > "$HOME/.config/systemd/user/agent-deck-web.service" <<EOF
[Unit]
Description=Agent Deck Headless Web UI (phone + remote control)
After=network.target

[Service]
Type=simple
ExecStart=$HOME/.local/bin/agent-deck web --no-tui --phone-view --push --listen 127.0.0.1:8420${ALLOWED_HOST_ARG}
Restart=on-failure
RestartSec=3
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
EOF
            systemctl --user daemon-reload
            systemctl --user enable agent-deck-notify.service agent-deck-web.service
            systemctl --user restart agent-deck-notify.service agent-deck-web.service
            echo "  enabled systemd user services: agent-deck-notify.service, agent-deck-web.service"
        elif [ "$(uname -s)" = "Darwin" ]; then
            mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
            (umask 077; touch "$HOME/Library/Logs/agent-deck-web.log" "$HOME/Library/Logs/agent-deck-notify.log")
            chmod 600 "$HOME/Library/Logs/agent-deck-web.log" "$HOME/Library/Logs/agent-deck-notify.log"
            ALLOWED_HOST_XML=""
            if [ -n "$TS_DNS" ]; then
                ALLOWED_HOST_XML="    <string>--allowed-host</string>
    <string>$TS_DNS</string>"
            fi
            cat > "$HOME/Library/LaunchAgents/com.agentdeck.web.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.agentdeck.web</string>
  <key>ProgramArguments</key>
  <array>
    <string>$HOME/.local/bin/agent-deck</string>
    <string>web</string>
    <string>--no-tui</string>
    <string>--phone-view</string>
    <string>--push</string>
    <string>--listen</string>
    <string>127.0.0.1:8420</string>
${ALLOWED_HOST_XML}
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/dev/null</string>
  <key>StandardErrorPath</key>
  <string>$HOME/Library/Logs/agent-deck-web.log</string>
</dict>
</plist>
EOF
            cat > "$HOME/Library/LaunchAgents/com.agentdeck.notify.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.agentdeck.notify</string>
  <key>ProgramArguments</key>
  <array>
    <string>$HOME/.local/bin/agent-deck</string>
    <string>notify-daemon</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/dev/null</string>
  <key>StandardErrorPath</key>
  <string>$HOME/Library/Logs/agent-deck-notify.log</string>
</dict>
</plist>
EOF
            UID_NUM="$(id -u)"
            for label in com.agentdeck.web com.agentdeck.notify; do
                plist="$HOME/Library/LaunchAgents/${label}.plist"
                launchctl bootout "gui/${UID_NUM}/${label}" 2>/dev/null || true
                launchctl bootstrap "gui/${UID_NUM}" "$plist" || \
                    echo "  warn: launchctl bootstrap failed for $label (run inside a logged-in macOS session)"
            done
            echo "  enabled macOS LaunchAgents: com.agentdeck.web, com.agentdeck.notify"
        fi

        if [ -n "$TS_BIN" ] && [ -n "$TS_DNS" ]; then
            if "$TS_BIN" serve --bg 8420 >/dev/null 2>&1; then
                echo "  exposed local web UI over Tailscale Serve: https://${TS_DNS}/ (run 'vix token' to sign in)"
            else
                echo "  note: run 'sudo tailscale serve --bg 8420' once to expose https://${TS_DNS}/ to your tailnet (keep Funnel OFF)"
            fi
        fi
    fi
fi

cleanup_legacy_sync() {
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        systemctl --user disable --now agent-ctl-sync.timer 2>/dev/null || true
        rm -f "$HOME/.config/systemd/user/agent-ctl-sync.timer" \
              "$HOME/.config/systemd/user/agent-ctl-sync.service"
    fi
    if command -v crontab >/dev/null 2>&1; then
        (crontab -l 2>/dev/null | grep -vF "# agent-ctl-sync" || true) | crontab - 2>/dev/null || true
    fi
}

install_auto_sync() {
    cleanup_legacy_sync
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        local udir="$HOME/.config/systemd/user"
        mkdir -p "$udir"
        cat > "$udir/vix-sync.service" <<EOF
[Unit]
Description=Pull-only sync for vix

[Service]
Type=oneshot
ExecStart=$REPO_DIR/sync.sh
EOF
        cat > "$udir/vix-sync.timer" <<'EOF'
[Unit]
Description=Pull-only auto-sync for vix every 5 minutes

[Timer]
OnBootSec=1m
OnUnitActiveSec=5m
Persistent=true

[Install]
WantedBy=timers.target
EOF
        systemctl --user daemon-reload
        systemctl --user enable --now vix-sync.timer
        echo "==> Enabled systemd user timer: vix-sync.timer (pull-only, every 5m)"
    elif command -v crontab >/dev/null 2>&1; then
        local marker="# vix-sync"
        local line="*/5 * * * * $REPO_DIR/sync.sh $marker"
        (crontab -l 2>/dev/null | grep -vF "$marker" || true; echo "$line") | crontab -
        echo "==> Enabled cron job: vix-sync (pull-only, every 5m)"
    else
        echo "  warn: neither systemd user daemon nor crontab available." >&2
    fi
}

disable_auto_sync() {
    cleanup_legacy_sync
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        systemctl --user disable --now vix-sync.timer 2>/dev/null || true
        rm -f "$HOME/.config/systemd/user/vix-sync.timer" \
              "$HOME/.config/systemd/user/vix-sync.service"
        systemctl --user daemon-reload 2>/dev/null || true
    fi
    if command -v crontab >/dev/null 2>&1; then
        (crontab -l 2>/dev/null | grep -vF "# vix-sync" || true) | crontab - 2>/dev/null || true
    fi
    echo "==> Disabled auto-sync timer"
}

case "$AUTO_SYNC" in
    enable)  install_auto_sync ;;
    disable) disable_auto_sync ;;
esac

if [ "$JOIN_HUB" -eq 1 ]; then
    join_args=()
    [ -n "$JOIN_HUB_TARGET" ] && join_args+=(--hub "$JOIN_HUB_TARGET")
    [ -n "$JOIN_HUB_NAME" ] && join_args+=("$JOIN_HUB_NAME")
    if [ "${#join_args[@]}" -gt 0 ]; then
        "$REPO_DIR/join-hub.sh" "${join_args[@]}"
    else
        "$REPO_DIR/join-hub.sh"
    fi
fi

echo "==> Done! Sign in once per machine with:"
echo "    agy login && claude-personal auth login && claude-work auth login"

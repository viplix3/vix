#!/usr/bin/env bash
# TDD tests for install.sh --no-plugins in an isolated temporary HOME.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# Isolate from caller environment so tests never touch real work profiles
unset CLAUDE_WORK_CONFIG_DIR CLAUDE_CONFIG_DIR VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE \
      AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
assert_link() {
    local link="$1" want="$2"
    [ -L "$link" ] || fail "expected symlink at $link"
    local got
    got="$(readlink "$link")"
    [ "$got" = "$want" ] || fail "symlink $link -> $got, want $want"
}

export HOME="$TMP/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_DATA_HOME="$HOME/.local/share"
WORK_DIR="$HOME/.claude-work"
mkdir -p "$HOME" "$XDG_CONFIG_HOME/agent-ctl"

# Pre-seed legacy ~/.config/agent-ctl/hub.env to verify non-destructive migration.
printf 'HUB_SSH=user@hub.example\n' > "$XDG_CONFIG_HOME/agent-ctl/hub.env"
chmod 600 "$XDG_CONFIG_HOME/agent-ctl/hub.env"

# Pre-seed a stale ~/.local/bin/agctl symlink pointing into REPO_DIR/bin/agctl.
mkdir -p "$HOME/.local/bin"
ln -s "$REPO_DIR/bin/agctl" "$HOME/.local/bin/agctl"

# Pre-seed an existing Claude settings.json with agent-deck PreToolUse hook to verify non-destructive merge.
mkdir -p "$HOME/.claude"
cat > "$HOME/.claude/settings.json" <<'EOF'
{
  "hooks": {
    "PreToolUse": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "/usr/local/bin/agent-deck hook-handler"
          }
        ]
      }
    ]
  }
}
EOF

# Stale links from the old `vix` skill (renamed to vix-workflow) are removed; foreign `vix` entries are kept.
mkdir -p "$HOME/.claude/skills" "$HOME/.agents/skills"
ln -s "$REPO_DIR/skills/shared/vix" "$HOME/.claude/skills/vix"
ln -s "/somewhere/else" "$HOME/.agents/skills/vix"

# Run install.sh --no-plugins twice to assert idempotency.
"$REPO_DIR/install.sh" --no-plugins --work-config-dir "$WORK_DIR" >/dev/null
"$REPO_DIR/install.sh" --no-plugins --work-config-dir "$WORK_DIR" >/dev/null

# 1. Generic global rules/AGENTS.md linked across Claude (personal + work), Gemini/agy, and Codex.
assert_link "$HOME/.claude/CLAUDE.md" "$REPO_DIR/rules/AGENTS.md"
assert_link "$WORK_DIR/CLAUDE.md" "$REPO_DIR/rules/AGENTS.md"
assert_link "$HOME/.gemini/config/GEMINI.md" "$REPO_DIR/rules/AGENTS.md"
assert_link "$HOME/.codex/AGENTS.md" "$REPO_DIR/rules/AGENTS.md"

# 2. vix CLI & wrappers linked; stale agctl symlink cleaned up.
assert_link "$HOME/.local/bin/vix" "$REPO_DIR/bin/vix"
assert_link "$HOME/.local/bin/claude-personal" "$REPO_DIR/bin/claude-personal"
assert_link "$HOME/.local/bin/claude-work" "$REPO_DIR/bin/claude-work"
[ ! -e "$HOME/.local/bin/agctl" ] && [ ! -L "$HOME/.local/bin/agctl" ] || fail "stale agctl symlink was not removed"

# 3. Shared skills (vix-workflow, vix-verify, fleet-dispatch, vixify) linked to agy, both Claude profiles, and Codex.
for skill in vix-workflow vix-verify fleet-dispatch vixify; do
    assert_link "$HOME/.gemini/config/skills/$skill" "$REPO_DIR/skills/shared/$skill"
    assert_link "$HOME/.claude/skills/$skill" "$REPO_DIR/skills/shared/$skill"
    assert_link "$WORK_DIR/skills/$skill" "$REPO_DIR/skills/shared/$skill"
    assert_link "$HOME/.agents/skills/$skill" "$REPO_DIR/skills/shared/$skill"
done

[ ! -e "$HOME/.claude/skills/vix" ] && [ ! -L "$HOME/.claude/skills/vix" ] || fail "stale vix skill link was not removed"
[ "$(readlink "$HOME/.agents/skills/vix")" = "/somewhere/else" ] || fail "install.sh must not touch a vix entry it does not own"

# 4. Tool-specific handoff skills linked properly.
assert_link "$HOME/.gemini/config/skills/handoff-claude" "$REPO_DIR/skills/agy/handoff-claude"
assert_link "$HOME/.claude/skills/handoff-agy" "$REPO_DIR/skills/claude/handoff-agy"
assert_link "$WORK_DIR/skills/handoff-agy" "$REPO_DIR/skills/claude/handoff-agy"

# 5. agent-deck config.toml installed as machine-local copy (never a symlink) with multi-TUI enabled.
[ -f "$XDG_CONFIG_HOME/agent-deck/config.toml" ] || fail "missing agent-deck/config.toml"
[ ! -L "$XDG_CONFIG_HOME/agent-deck/config.toml" ] || fail "agent-deck/config.toml must not be a symlink"
grep -qxF 'allow_multiple = true' "$XDG_CONFIG_HOME/agent-deck/config.toml" || fail "agent-deck/config.toml missing allow_multiple = true"

# 6. Legacy hub.env migrated into ~/.config/vix/hub.env without destroying legacy file.
[ -f "$XDG_CONFIG_HOME/vix/hub.env" ] || fail "expected hub.env migrated to ~/.config/vix/hub.env"
grep -qxF 'HUB_SSH=user@hub.example' "$XDG_CONFIG_HOME/vix/hub.env" || fail "migrated hub.env contents mismatch"
[ -f "$XDG_CONFIG_HOME/agent-ctl/hub.env" ] || fail "legacy hub.env must be preserved"

# 7. Merged JSON settings are valid, expand __HOME__, link vix-tool-guard, and preserve existing PreToolUse hooks without duplicates.
assert_link "$HOME/.local/bin/vix-tool-guard" "$REPO_DIR/hooks/tool-guard.sh"
jq -e --arg h "$HOME" '.statusLine.command | contains($h)' "$HOME/.gemini/antigravity-cli/settings.json" >/dev/null || fail "agy settings.json invalid"
jq -e --arg h "$HOME" '.statusLine.command | contains($h)' "$HOME/.claude/settings.json" >/dev/null || fail "claude settings.json invalid"
jq -e '([.hooks.PreToolUse[].hooks[].command] | map(select(contains("agent-deck hook-handler"))) | length) == 1' "$HOME/.claude/settings.json" >/dev/null || fail "install.sh clobbered existing agent-deck PreToolUse hook"
jq -e --arg h "$HOME" '([.hooks.PreToolUse[].hooks[].command] | map(select(. == ("bash \"" + $h + "/.local/bin/vix-tool-guard\""))) | length) == 1' "$HOME/.claude/settings.json" >/dev/null || fail "install.sh did not idempotently register quoted vix-tool-guard PreToolUse hook"

# 7b. Standalone work settings.json preserves 0600 permissions; invalid/unexpected shapes warn without aborting or leaving .tmp files
mkdir -p "$HOME/.claude-priv-work"
printf '{"model":"opus"}\n' > "$HOME/.claude-priv-work/settings.json"
chmod 600 "$HOME/.claude-priv-work/settings.json"
"$REPO_DIR/install.sh" --no-plugins --work-config-dir "$HOME/.claude-priv-work" >/dev/null
case "$(ls -l "$HOME/.claude-priv-work/settings.json")" in -rw-------*) ;; *) fail "install.sh weakened mode 0600 on standalone work settings.json" ;; esac
case "$(ls -l "$HOME/.claude/settings.json")" in -rw-------*) ;; *) fail "install.sh did not keep ~/.claude/settings.json mode 0600" ;; esac

mkdir -p "$HOME/.claude-bad-work"
printf '{not valid json' > "$HOME/.claude-bad-work/settings.json"
"$REPO_DIR/install.sh" --no-plugins --work-config-dir "$HOME/.claude-bad-work" >/dev/null 2>&1 || fail "install.sh aborted on invalid standalone work settings.json"
[ -z "$(find "$HOME/.claude-bad-work" -name 'settings.json.tmp.*')" ] || fail "install.sh left tmp file behind on invalid work settings.json"
printf '{"hooks":[]}\n' > "$HOME/.claude-bad-work/settings.json"
"$REPO_DIR/install.sh" --no-plugins --work-config-dir "$HOME/.claude-bad-work" >/dev/null 2>&1 || fail "install.sh aborted on unexpected-shape work settings.json"
[ -z "$(find "$HOME/.claude-bad-work" -name 'settings.json.tmp.*')" ] || fail "install.sh left tmp file behind on unexpected-shape work settings.json"

# 8. install.sh honors CLAUDE_WORK_CONFIG_DIR from ~/.config/vix/config.env when --work-config-dir is omitted.
printf 'CLAUDE_WORK_CONFIG_DIR="%s"\n' "$HOME/.claude-env-work" > "$XDG_CONFIG_HOME/vix/config.env"
"$REPO_DIR/install.sh" --no-plugins >/dev/null
assert_link "$HOME/.claude-env-work/CLAUDE.md" "$REPO_DIR/rules/AGENTS.md"

# 9. Every Claude account slot agent-deck reports gets the vix rules, skills and settings, not just the work dir.
ACCT_DIR="$HOME/.claude acct"   # space on purpose: paths must stay quoted
mkdir -p "$ACCT_DIR/skills" "$TMP/stubbin"
ln -s "/old/repo/CLAUDE.md" "$ACCT_DIR/CLAUDE.md"
ln -s "/old/repo/skills/fleet-dispatch" "$ACCT_DIR/skills/fleet-dispatch"
ln -s "$REPO_DIR/skills/shared/vix" "$ACCT_DIR/skills/vix"
cat > "$TMP/stubbin/agent-deck" <<STUB
#!/usr/bin/env bash
[ "\$*" = "accounts --harness claude --json" ] || exit 1
printf '[{"name":"a","config_dir":"%s"},{"name":"p","config_dir":"%s/.claude/"},{"name":"m","config_dir":"%s"}]\n' "$ACCT_DIR" "\$HOME" "$HOME/.claude-managed"
STUB
# A slot whose settings.json links to a separately managed live file keeps that link.
mkdir -p "$HOME/.claude-managed"
printf '{"model":"managed"}\n' > "$TMP/managed-settings.json"
ln -s "$TMP/managed-settings.json" "$HOME/.claude-managed/settings.json"
chmod +x "$TMP/stubbin/agent-deck"
out="$(PATH="$TMP/stubbin:$PATH" "$REPO_DIR/install.sh" --no-plugins --work-config-dir "$WORK_DIR")"
assert_link "$ACCT_DIR/CLAUDE.md" "$REPO_DIR/rules/AGENTS.md"
for s in vixify vix-workflow vix-verify fleet-dispatch; do
    assert_link "$ACCT_DIR/skills/$s" "$REPO_DIR/skills/shared/$s"
done
assert_link "$ACCT_DIR/skills/handoff-agy" "$REPO_DIR/skills/claude/handoff-agy"
assert_link "$ACCT_DIR/settings.json" "$HOME/.claude/settings.json"
[ ! -L "$ACCT_DIR/skills/vix" ] || fail "stale vix skill link left in account slot"
assert_link "$HOME/.claude-managed/settings.json" "$TMP/managed-settings.json"
grep -qF '"model":"managed"' "$TMP/managed-settings.json" || fail "install.sh rewrote a managed settings file"
assert_link "$HOME/.claude-managed/skills/vixify" "$REPO_DIR/skills/shared/vixify"
[ -f "$HOME/.claude/settings.json" ] && [ ! -L "$HOME/.claude/settings.json" ] || fail "account slot pointing at ~/.claude must not turn its settings.json into a self-link"
# The slot pointing at ~/.claude/ (trailing slash) is skipped, so ~/.claude is handled once.
[ "$(printf '%s\n' "$out" | grep -cE "tool-guard hook -> $HOME/\.claude/+settings\.json$")" = 1 ] || fail "the home Claude dir was handled twice via its agent-deck slot"

# 9b. A failing agent-deck warns but does not abort the install.
printf '#!/usr/bin/env bash\necho "parse error" >&2; exit 1\n' > "$TMP/stubbin/agent-deck"
out="$(PATH="$TMP/stubbin:$PATH" "$REPO_DIR/install.sh" --no-plugins --work-config-dir "$WORK_DIR" 2>&1)" || fail "install.sh aborted when agent-deck accounts failed"
case "$out" in *"warn: agent-deck accounts failed"*) ;; *) fail "install.sh did not warn when agent-deck accounts failed" ;; esac

# 9c. agent-deck output that is not a JSON array also warns, and non-absolute config_dirs are skipped, never created.
printf '#!/usr/bin/env bash\necho "usage: agent-deck ..."\n' > "$TMP/stubbin/agent-deck"
out="$(PATH="$TMP/stubbin:$PATH" "$REPO_DIR/install.sh" --no-plugins --work-config-dir "$WORK_DIR" 2>&1)" || fail "install.sh aborted on non-JSON agent-deck output"
case "$out" in *"warn: agent-deck accounts failed"*) ;; *) fail "install.sh did not warn on non-JSON agent-deck output" ;; esac
printf '#!/usr/bin/env bash\necho %s\n' "'[{\"config_dir\":\"~/.claude-x\"},{\"config_dir\":\"//\"}]'" > "$TMP/stubbin/agent-deck"
mkdir -p "$TMP/cwd"
out="$(cd "$TMP/cwd" && PATH="$TMP/stubbin:$PATH" "$REPO_DIR/install.sh" --no-plugins --work-config-dir "$WORK_DIR" 2>&1)" || fail "install.sh aborted on non-absolute agent-deck config_dir"
[ ! -e "$TMP/cwd/~" ] || fail "install.sh created a relative ~ tree for an unexpanded config_dir"
[ "$(printf '%s\n' "$out" | grep -c "warn: skipping non-absolute agent-deck config_dir")" = 2 ] || fail "install.sh did not warn for each non-absolute config_dir"

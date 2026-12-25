#!/usr/bin/env bash
# TDD tests for bin/vix launcher, profile isolation, token lookup, and `vix verify`.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
VIX_BIN="$REPO_DIR/bin/vix"

# Isolate from caller environment overrides
unset VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE \
      AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT \
      VIX_HUB_SSH VIX_HUB_USER AGENT_CTL_HUB_SSH HUB_SSH \
      CLAUDE_WORK_CONFIG_DIR CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR \
      ANTIGRAVITY_DATA_DIR ANTIGRAVITY_APP_DATA_DIR CODEX_HOME VIX_ALLOW_DEFAULT_TOOLS \
      VIX_MEMORY_DIR VIX_MEMORY_AUTO_INJECT XDG_STATE_HOME \
      VIX_REMOTE_CONTROL VIX_AGY_REMOTE_CONTROL VIX_CLAUDE_REMOTE_CONTROL

TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
assert_eq() {
    local got="$1" want="$2" msg="$3"
    [ "$got" = "$want" ] || fail "$msg (got: '$got', want: '$want')"
}

[ -x "$VIX_BIN" ] || fail "bin/vix must exist and be executable"

# Stub agent-deck & tailscale so tests never touch live sessions.
STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/agent-deck" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ -n "${FAKE_ACCOUNTS_TOML:-}" ] && [ "${1:-}" = accounts ]; then
    # Emulate 'agent-deck accounts --harness <h> --json': read $XDG_CONFIG_HOME/agent-deck/config.toml,
    # else the legacy ~/.agent-deck/config.toml. FAKE_ACCOUNTS_TOML=lenient models agent-deck's parser
    # accepting what strict TOML rejects (e.g. a table added to an inline one).
    h=claude; [ "${2:-}" = --harness ] && h="$3"
    [ -z "${FAKE_ACCOUNTS_DELAY:-}" ] || sleep "$FAKE_ACCOUNTS_DELAY"   # widens race windows in lock tests
    exec "$STUB_PY" -I -c '
import json, os, sys, tomllib
path = os.path.join(os.environ["XDG_CONFIG_HOME"], "agent-deck", "config.toml")
if not os.path.exists(path):
    path = os.path.join(os.environ["HOME"], ".agent-deck", "config.toml")
try:
    data = tomllib.load(open(path, "rb"))
except FileNotFoundError:
    data = {}
except Exception as exc:
    if os.environ["FAKE_ACCOUNTS_TOML"] != "lenient":
        sys.exit(f"Error: load config: config.toml parse error: {exc}")
    data = {}
rows = []
for name, slots in (data.get("profiles") or {}).items():
    slot = slots.get(sys.argv[1]) if isinstance(slots, dict) else None
    if isinstance(slot, dict) and slot.get("config_dir"):
        d = os.path.expanduser(slot["config_dir"])
        rows.append({"name": name, "config_dir": d, "exists": os.path.isdir(d)})
print(json.dumps(rows, separators=(",", ":")))
' "$h"
fi
if [ "$*" = "accounts --harness codex --json" ]; then
    [ -z "${FAKE_ACCOUNTS_RC:-}" ] || { echo "Error: load config: parse error" >&2; exit "$FAKE_ACCOUNTS_RC"; }
    printf '%s\n' "${FAKE_CODEX_ACCOUNTS:-[]}"
    exit 0
fi
if [ -n "${FAKE_SESSIONS:-}" ] && [ "$*" = "list --json" ]; then
    printf '%s\n' "$FAKE_SESSIONS"
    exit "${FAKE_LIST_RC:-0}"
fi
printf 'ENV_CLAUDE_CONFIG_DIR=%s\n' "${CLAUDE_CONFIG_DIR-<unset>}"
printf 'ENV_CLAUDE_SECURESTORAGE_CONFIG_DIR=%s\n' "${CLAUDE_SECURESTORAGE_CONFIG_DIR-<unset>}"
printf 'ENV_ANTIGRAVITY_DATA_DIR=%s\n' "${ANTIGRAVITY_DATA_DIR-<unset>}"
printf 'ENV_ANTIGRAVITY_APP_DATA_DIR=%s\n' "${ANTIGRAVITY_APP_DATA_DIR-<unset>}"
printf 'ENV_CODEX_HOME=%s\n' "${CODEX_HOME-<unset>}"
printf 'ARGS='
printf '%q ' "$@"
printf '\n'
EOF
cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo '{"Self":{"DNSName":"testbox.tailnet.ts.net."}}'
EOF
chmod +x "$STUB_BIN/agent-deck" "$STUB_BIN/tailscale"

export HOME="$TMP/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_DATA_HOME="$HOME/.local/share"
export PATH="$STUB_BIN:$PATH"
mkdir -p "$HOME/dev/work/proj" "$HOME/personal/proj"

# 1. vix agy <title> -> add --attach . -t <title> -c antigravity
out="$(cd "$HOME/personal/proj" && "$VIX_BIN" agy my-task)"
grep -qxF "ARGS=add --attach . -t my-task -c antigravity " <<<"$out" || fail "vix agy args: $out"

# 2. vix agy --bg <title> -> launch . -t <title> -c antigravity
out="$(cd "$HOME/personal/proj" && "$VIX_BIN" agy --bg bg-task -g ml)"
grep -qxF "ARGS=launch . -t bg-task -c antigravity -g ml " <<<"$out" || fail "vix agy --bg args: $out"

# 3. vix claude inside default auto-profile dir (~/dev/work) -> --account work --auto-mode
out="$(cd "$HOME/dev/work/proj" && "$VIX_BIN" claude work-task)"
grep -qxF "ARGS=add --attach . -t work-task -c claude --account work --auto-mode " <<<"$out" || fail "vix claude in work dir: $out"

# 4. vix claude outside default auto-profile dir -> unsets CLAUDE_CONFIG_DIR, default profile
out="$(cd "$HOME/personal/proj" && CLAUDE_CONFIG_DIR=/should/clear "$VIX_BIN" claude oss-task)"
grep -qxF "ENV_CLAUDE_CONFIG_DIR=<unset>" <<<"$out" || fail "vix claude outside work dir did not unset CLAUDE_CONFIG_DIR: $out"
grep -qxF "ARGS=add --attach . -t oss-task -c claude --auto-mode " <<<"$out" || fail "vix claude outside work dir args: $out"

# 4b. Sibling directory (~/dev/workshop) must NOT match ~/dev/work; symlink INTO ~/dev/work MUST match work
mkdir -p "$HOME/dev/workshop"
out="$(cd "$HOME/dev/workshop" && "$VIX_BIN" claude sibling-task)"
grep -qxF "ARGS=add --attach . -t sibling-task -c claude --auto-mode " <<<"$out" || fail "sibling dir false-matched work profile: $out"

ln -s "$HOME/dev/work/proj" "$HOME/personal/work-link"
out="$(cd "$HOME/personal/work-link" && "$VIX_BIN" claude symlink-work)"
grep -qxF "ARGS=add --attach . -t symlink-work -c claude --account work --auto-mode " <<<"$out" || fail "symlink into work dir escaped to personal profile: $out"

# 5. Legacy ~/.config/agent-ctl/config.env fallback sets custom work dir/account
mkdir -p "$XDG_CONFIG_HOME/agent-ctl"
cat > "$XDG_CONFIG_HOME/agent-ctl/config.env" <<EOF
AGENT_CTL_WORK_DIR="$HOME/custom-corp"
AGENT_CTL_WORK_ACCOUNT="corp"
EOF
mkdir -p "$HOME/custom-corp/repo"
out="$(cd "$HOME/custom-corp/repo" && "$VIX_BIN" claude corp-task)"
grep -qxF "ARGS=add --attach . -t corp-task -c claude --account corp --auto-mode " <<<"$out" || fail "legacy config.env fallback failed: $out"

# 6. Removed VIX_WORK_DIR / VIX_WORK_ACCOUNT names are ignored (no longer supported)
mkdir -p "$XDG_CONFIG_HOME/vix" "$HOME/vix-corp/repo"
out="$(cd "$HOME/vix-corp/repo" && VIX_WORK_DIR="$HOME/vix-corp" VIX_WORK_ACCOUNT="vixwork" "$VIX_BIN" claude vix-task)"
grep -qxF "ARGS=add --attach . -t vix-task -c claude --auto-mode " <<<"$out" || fail "removed VIX_WORK_DIR must be ignored: $out"
out="$(cd "$HOME/custom-corp/repo" && VIX_WORK_ACCOUNT="vixwork" "$VIX_BIN" claude vix-acct)"
grep -qxF "ARGS=add --attach . -t vix-acct -c claude --account corp --auto-mode " <<<"$out" || fail "removed VIX_WORK_ACCOUNT must be ignored: $out"

# 6b. Generic VIX_AUTO_PROFILE_DIR / VIX_AUTO_PROFILE in ~/.config/vix/config.env win over legacy config.env, with the same path guards
assert_line() {
    grep -qxF -- "$2" <<<"$1" || fail "$3 (want line: '$2', got: $1)"
}
assert_env_cleared() {
    assert_line "$1" "ENV_CLAUDE_CONFIG_DIR=<unset>" "$2"
    assert_line "$1" "ENV_CLAUDE_SECURESTORAGE_CONFIG_DIR=<unset>" "$2"
}
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
VIX_AUTO_PROFILE_DIR="$HOME/auto"
VIX_AUTO_PROFILE="team"
EOF
mkdir -p "$HOME/auto/repo" "$HOME/automatic"
ln -s "$HOME/auto/repo" "$HOME/personal/auto-link"
export CLAUDE_CONFIG_DIR=/should/clear CLAUDE_SECURESTORAGE_CONFIG_DIR=/should/clear
for d in "$HOME/auto" "$HOME/auto/repo" "$HOME/personal/auto-link"; do
    out="$(cd "$d" && "$VIX_BIN" claude t)"
    assert_line "$out" "ARGS=add --attach . -t t -c claude --account team --auto-mode " "auto profile in $d"
    assert_env_cleared "$out" "auto-routed profile must not inherit another profile's config dir"
done
for d in "$HOME/automatic" "$HOME/vix-corp/repo" "$HOME/personal/proj"; do
    out="$(cd "$d" && "$VIX_BIN" claude t)"
    assert_line "$out" "ARGS=add --attach . -t t -c claude --auto-mode " "no auto profile in $d"
    assert_env_cleared "$out" "outside the auto-profile dir"
done

# 6c. Every -p/--profile/--account spelling selects the profile for every tool, even inside the auto dir
#     (agy there also needs --allow-default, since no profile can isolate it)
cd "$HOME/auto/repo"
for flag in "-p alt" "--profile alt" "-p=alt" "--profile=alt" "--account alt" "--account=alt"; do
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" agy --allow-default $flag -g ml t)"
    assert_line "$out" "ARGS=add --attach . -t t -c antigravity --account alt -g ml " "vix agy $flag"
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" codex $flag -g ml t)"
    assert_line "$out" "ARGS=add --attach . -t t -c codex --account alt -g ml " "vix codex $flag"
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" claude $flag -g ml t)"
    assert_line "$out" "ARGS=add --attach . -t t -c claude --auto-mode --account alt -g ml " "vix claude $flag"
    assert_env_cleared "$out" "vix claude $flag"
done
out="$(cd "$HOME/personal/proj" && "$VIX_BIN" agy --parent abc t)"
assert_line "$out" "ARGS=add --attach . -t t -c antigravity --parent abc " "--parent still passes through"
out="$("$VIX_BIN" claude --bg -p alt --trust-folder --parent abc -w feat/slice -b -t vix-slice -m task)"
assert_line "$out" "ARGS=launch . -c claude --auto-mode --account alt --trust-folder --parent abc -w feat/slice -b -t vix-slice -m task " "vix claude --bg forwards --parent and worktree flags"
for bad in "-p" "-p=" "--profile=" "--account="; do
    if out="$("$VIX_BIN" claude "$bad" 2>&1)"; then fail "vix claude $bad must require a value: $out"; fi
    case "$out" in *"requires a value"*) ;; *) fail "vix claude $bad error message: $out" ;; esac
done
unset CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR

# 6d. vix <tool> ls|list filters by tool, renders a table, and never creates a session
export FAKE_SESSIONS='[
  {"title":"agy one","status":"running","group":"ml","account":"alt","path":"/p/one","tool":"antigravity"},
  {"title":"claude-one","status":"waiting","group":"","account":"","path":"/p/two","tool":"claude"}]'
for cmd in "agy ls" "antigravity list"; do
    # shellcheck disable=SC2086
    out="$("$VIX_BIN" $cmd)"
    assert_eq "$(printf '%s\n' "$out" | sed 's/  */ /g')" "TITLE STATUS GROUP ACCOUNT PATH
agy one running ml alt /p/one" "vix $cmd table"
done
out="$("$VIX_BIN" claude ls)"
assert_eq "$(printf '%s\n' "$out" | sed 's/  */ /g')" "TITLE STATUS GROUP ACCOUNT PATH
claude-one waiting - - /p/two" "vix claude ls table marks empty fields"
assert_eq "$("$VIX_BIN" agy list --json | jq -c 'map(.title)')" '["agy one"]' "vix agy list --json"
assert_eq "$("$VIX_BIN" codex ls)" "(no codex sessions)" "vix codex ls empty"
assert_eq "$("$VIX_BIN" codex ls --json | jq -c .)" "[]" "vix codex ls --json empty"
if out="$("$VIX_BIN" agy ls --bogus 2>&1)"; then fail "vix agy ls must reject unknown flags: $out"; fi
case "$out" in *"Unknown option: --bogus"*) ;; *) fail "vix agy ls --bogus message: $out" ;; esac
if FAKE_LIST_RC=3 "$VIX_BIN" agy ls >/dev/null 2>&1; then fail "vix agy ls must fail when agent-deck list fails"; fi
unset FAKE_SESSIONS

# 6e. vix <tool> attach|rm|remove forward to agent-deck
assert_line "$("$VIX_BIN" agy attach my-sess)" "ARGS=session attach my-sess " "vix agy attach"
assert_line "$("$VIX_BIN" agy rm my-sess)" "ARGS=remove my-sess " "vix agy rm"
assert_line "$("$VIX_BIN" codex remove --force my-sess)" "ARGS=remove --force my-sess " "vix codex remove"

# 6f. A subcommand after flags errors out instead of creating a session named after it; -t still allows it
for word in ls list attach rm remove; do
    if out="$("$VIX_BIN" claude -p alt "$word" 2>&1)"; then fail "vix claude -p alt $word must not start a session: $out"; fi
    case "$out" in *"must come right after"*) ;; *) fail "vix claude -p alt $word message: $out" ;; esac
done
assert_line "$(cd "$HOME/personal/proj" && "$VIX_BIN" agy -t ls)" "ARGS=add --attach . -c antigravity -t ls " "explicit -t ls"

# 6g. Help is generic; work/personal are no longer launcher subcommands
for h in -h --help help; do
    out="$("$VIX_BIN" "$h")" || fail "vix $h must succeed"
    case "$out" in *"Usage:"*"--profile"*) ;; *) fail "vix $h usage missing: $out" ;; esac
    case "$out" in *"vix work"*|*"vix personal"*) fail "vix $h mentions removed subcommands: $out" ;; esac
done
assert_line "$("$VIX_BIN" work x)" "ARGS=work x " "vix work is a plain passthrough"
assert_line "$("$VIX_BIN" personal x)" "ARGS=personal x " "vix personal is a plain passthrough"
cd "$REPO_DIR"

# 7. vix token reads web-default-token and prints tailscale URL
mkdir -p "$XDG_DATA_HOME/agent-deck"
printf 'tok-test-123\n' > "$XDG_DATA_HOME/agent-deck/web-default-token"
out="$("$VIX_BIN" token)"
grep -qxF "URL:   https://testbox.tailnet.ts.net/" <<<"$out" || fail "vix token URL missing: $out"
grep -qxF "Token: tok-test-123" <<<"$out" || fail "vix token value missing: $out"

# 8. vix verify runs ./checks/run.sh from git repo root (even from a subdir) and propagates exit code
FAKE_REPO="$TMP/fake-repo"
mkdir -p "$FAKE_REPO/checks" "$FAKE_REPO/sub/dir"
git -C "$FAKE_REPO" init -q
cat > "$FAKE_REPO/checks/run.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "VERIFY_RAN_OK:$*"
exit "${FAKE_VERIFY_RC:-0}"
EOF
chmod +x "$FAKE_REPO/checks/run.sh"

out="$(cd "$FAKE_REPO/sub/dir" && "$VIX_BIN" verify --fast)"
assert_eq "$out" "VERIFY_RAN_OK:--fast" "vix verify should invoke repo root checks/run.sh with args"

if (cd "$FAKE_REPO" && FAKE_VERIFY_RC=7 "$VIX_BIN" verify >/dev/null 2>&1); then
    fail "vix verify must propagate non-zero exit status"
fi

# 9. vix verify fails closed when a repo has no checks/run.sh
NO_CHECKS="$TMP/no-checks"
mkdir -p "$NO_CHECKS"
git -C "$NO_CHECKS" init -q
if (cd "$NO_CHECKS" && "$VIX_BIN" verify >/dev/null 2>&1); then
    fail "vix verify must fail closed when checks/run.sh is absent"
fi

# 10. vix --version resolves VERSION even when called via a symlink
ln -s "$VIX_BIN" "$STUB_BIN/vix-link"
want_ver="vix $(tr -d '[:space:]' < "$REPO_DIR/VERSION")"
got_ver="$("$STUB_BIN/vix-link" --version)"
assert_eq "$got_ver" "$want_ver" "vix --version through symlink should match VERSION"

# 11. vix hub-token reads ~/.config/vix/hub.env (and auto-discovers same-user hub when absent)
cat > "$STUB_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${SSH_FAIL:-0}" = "1" ]; then
    exit 255
fi
if [ -n "${EXPECT_SSH_TARGET:-}" ]; then
    case "$*" in
        *"$EXPECT_SSH_TARGET"*) ;;
        *) echo "unexpected ssh target: $*" >&2; exit 2 ;;
    esac
fi
printf 'hub-tok-xyz\n'
EOF
chmod +x "$STUB_BIN/ssh"

printf 'HUB_SSH=hubuser@hub-saved.tailnet.ts.net\n' > "$XDG_CONFIG_HOME/vix/hub.env"
out="$(EXPECT_SSH_TARGET="hubuser@hub-saved.tailnet.ts.net" "$VIX_BIN" hub-token)"
grep -qxF "URL:   https://hub-saved.tailnet.ts.net/" <<<"$out" || fail "vix hub-token URL mismatch: $out"
grep -qxF "Token: hub-tok-xyz" <<<"$out" || fail "vix hub-token value mismatch: $out"

# Caller HUB_SSH env var must beat hub.env, and hub.env must beat config.env (matching vix fleet precedence)
cp "$XDG_CONFIG_HOME/vix/config.env" "$TMP/config.env.bak"
printf 'HUB_SSH=cfguser@hub-cfg.tailnet.ts.net\n' >> "$XDG_CONFIG_HOME/vix/config.env"
out="$(EXPECT_SSH_TARGET="hubuser@hub-saved.tailnet.ts.net" "$VIX_BIN" hub-token)"
grep -qxF "URL:   https://hub-saved.tailnet.ts.net/" <<<"$out" || fail "vix hub-token hub.env must beat config.env: $out"
out="$(HUB_SSH="envuser@hub-env.tailnet.ts.net" EXPECT_SSH_TARGET="envuser@hub-env.tailnet.ts.net" "$VIX_BIN" hub-token)"
grep -qxF "URL:   https://hub-env.tailnet.ts.net/" <<<"$out" || fail "vix hub-token caller HUB_SSH env must beat hub.env: $out"
mv "$TMP/config.env.bak" "$XDG_CONFIG_HOME/vix/config.env"

# Propagates SSH failure cleanly
if SSH_FAIL=1 "$VIX_BIN" hub-token >/dev/null 2>&1; then
    fail "vix hub-token must fail when ssh fails"
fi

# Auto-discovery fallback when hub.env is absent (same Tailscale UserID only!)
rm -f "$XDG_CONFIG_HOME/vix/hub.env" "$XDG_CONFIG_HOME/agent-ctl/hub.env"
cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo '{"Self":{"UserID":42,"DNSName":"testbox.tailnet.ts.net."},"Peer":{"p1":{"UserID":42,"HostName":"agent-deck-hub","DNSName":"agent-deck-hub.tailnet.ts.net."}}}'
EOF
chmod +x "$STUB_BIN/tailscale"
out="$(EXPECT_SSH_TARGET="@agent-deck-hub.tailnet.ts.net" "$VIX_BIN" hub-token)"
grep -qxF "URL:   https://agent-deck-hub.tailnet.ts.net/" <<<"$out" || fail "vix hub-token auto-discovery URL mismatch: $out"
grep -qxF "Token: hub-tok-xyz" <<<"$out" || fail "vix hub-token auto-discovery token mismatch: $out"

# Rejects peer owned by a different Tailscale user (shared tailnet protection)
cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo '{"Self":{"UserID":42,"DNSName":"testbox.tailnet.ts.net."},"Peer":{"p1":{"UserID":99,"HostName":"agent-deck-hub","DNSName":"other-hub.tailnet.ts.net."}}}'
EOF
chmod +x "$STUB_BIN/tailscale"
if "$VIX_BIN" hub-token >/dev/null 2>&1; then
    fail "vix hub-token must not auto-discover another user's hub peer"
fi

# 12. bin/claude-work honors CLAUDE_WORK_CONFIG_DIR from ~/.config/vix/config.env
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
CLAUDE_WORK_CONFIG_DIR="$HOME/custom-work-cfg"
EOF
cat > "$STUB_BIN/fake-claude" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'CFG=%s\n' "${CLAUDE_CONFIG_DIR:-}"
EOF
chmod +x "$STUB_BIN/fake-claude"
out="$(CLAUDE_BIN="$STUB_BIN/fake-claude" "$REPO_DIR/bin/claude-work")"
assert_eq "$out" "CFG=$HOME/custom-work-cfg" "bin/claude-work should load CLAUDE_WORK_CONFIG_DIR from config.env"

# 13. vix account add / ls manage claude and codex slots; agent-deck is the only slot reader.
# The stub emulates 'agent-deck accounts' with tomllib (STUB_PY keeps it working when python3 is hidden).
STUB_PY="$(command -v python3)"
export STUB_PY FAKE_ACCOUNTS_TOML=1
# path_without <cmd>: prints $PATH with <cmd> hidden. A dir holding <cmd> is mirrored without it,
# so its siblings (e.g. bash) stay reachable.
path_without() {
    local d f out="" n=0 dirs=()
    IFS=: read -r -a dirs <<<"$PATH"
    for d in "${dirs[@]}"; do
        if [ -x "$d/$1" ]; then
            n=$((n + 1))
            mkdir -p "$TMP/no-$1-$n"
            for f in "$(cd "$d" && pwd)"/*; do [ "${f##*/}" = "$1" ] || ln -sf "$f" "$TMP/no-$1-$n/"; done
            d="$TMP/no-$1-$n"
        fi
        out="${out:+$out:}$d"
    done
    printf '%s' "$out"
}
AD_CFG="$XDG_CONFIG_HOME/agent-deck/config.toml"
rm -rf "$XDG_CONFIG_HOME/agent-deck"
assert_eq "$("$VIX_BIN" account ls)" "(no profiles configured)" "vix account ls when config missing"

# 13a. Default add writes claude and codex slots with 600 perms; agy cannot be profile-isolated
"$VIX_BIN" account add team >/dev/null
[ -f "$AD_CFG" ] || fail "vix account add did not create config.toml"
case "$(ls -l "$AD_CFG")" in -rw-------*) ;; *) fail "new config.toml must be mode 600: $(ls -l "$AD_CFG")" ;; esac
grep -qxF '[profiles.team.claude]' "$AD_CFG" || fail "missing [profiles.team.claude]"
grep -qxF 'config_dir = "~/.claude-team"' "$AD_CFG" || fail "missing claude config_dir"
grep -qxF '[profiles.team.codex]' "$AD_CFG" || fail "missing [profiles.team.codex]"
grep -qxF 'config_dir = "~/.codex-team"' "$AD_CFG" || fail "missing codex config_dir"
if grep -qF antigravity "$AD_CFG"; then fail "vix account add must not write agy slots (agy ignores them)"; fi
before_toml="$(cat "$AD_CFG")"
for agy in agy antigravity; do
    if out="$("$VIX_BIN" account add team2 "$agy" 2>&1)"; then fail "vix account add $agy must fail: $out"; fi
    grep -qF "cannot be profile-isolated" <<<"$out" || fail "vix account add $agy must explain why: $out"
done
assert_eq "$(cat "$AD_CFG")" "$before_toml" "refused agy add must leave config.toml untouched"

# 13b. Idempotency: second run does not duplicate sections; tightens 644 -> 600
chmod 644 "$AD_CFG"
out="$("$VIX_BIN" account add team)"
grep -qF "exists: [profiles.team.codex]" <<<"$out" || fail "second add must report existing slots: $out"
assert_eq "$(grep -c '^\[profiles\.team\.' "$AD_CFG")" "2" "second vix account add duplicated sections"
case "$(ls -l "$AD_CFG")" in -rw-------*) ;; *) fail "updated config.toml must be mode 600: $(ls -l "$AD_CFG")" ;; esac

# 13c. Subset of tools + custom --dir + preserves existing content
printf '\n[web]\nphone_view = true\n' >> "$AD_CFG"
"$VIX_BIN" account add client claude >/dev/null
grep -qxF '[profiles.client.claude]' "$AD_CFG" || fail "missing [profiles.client.claude]"
if grep -qxF '[profiles.client.codex]' "$AD_CFG"; then fail "vix account add client claude should not add codex"; fi
grep -qxF 'phone_view = true' "$AD_CFG" || fail "vix account add clobbered existing config.toml content"
# shellcheck disable=SC2088
"$VIX_BIN" account add custom codex --dir '~/.codex-custom' >/dev/null
grep -qxF '[profiles.custom.codex]' "$AD_CFG" || fail "missing [profiles.custom.codex]"
grep -qxF 'config_dir = "~/.codex-custom"' "$AD_CFG" || fail "missing custom codex config_dir"

# 13d. vix account ls renders agent-deck's slots (claude and codex) and fails closed when it cannot read them
out="$("$VIX_BIN" account ls)"
grep -qE '^PROFILE +TOOL +DIR$' <<<"$out" || fail "vix account ls header: $out"
grep -qE "^team +claude +${HOME}/\.claude-team$" <<<"$out" || fail "vix account ls missing team claude: $out"
grep -qE "^team +codex +${HOME}/\.codex-team$" <<<"$out" || fail "vix account ls missing team codex: $out"
grep -qE "^custom +codex +${HOME}/\.codex-custom$" <<<"$out" || fail "vix account ls missing custom codex: $out"
cp "$AD_CFG" "$TMP/ad-good.toml"
printf '[broken\n' > "$AD_CFG"
if out="$("$VIX_BIN" account ls 2>&1)"; then fail "vix account ls must fail when agent-deck cannot read config: $out"; fi
grep -qF "agent-deck accounts" <<<"$out" || fail "vix account ls error must name agent-deck accounts: $out"

# 13e0. Any TOML form agent-deck reads as an existing slot is reported, never duplicated
for alt in \
    $'[profiles.alt1."claude"]\nconfig_dir = "~/.a1"\n' \
    $'[profiles.\x27alt2\x27.claude]\nconfig_dir = \x27~/.a2\x27\n' \
    $'[ profiles.alt3.claude ]\nconfig_dir = "~/.a3"\n' \
    $'[profiles.alt4]\nclaude = { config_dir = "~/.a4" }\n' \
    $'[profiles.alt5]\nclaude.config_dir = "~/.a5"\n' \
    $'[profiles]\nalt6 = { claude = { config_dir = "~/.a6" } }\n' \
    $'profiles.alt7.claude.config_dir = "~/.a7"\n' \
    $'profiles = { alt8 = { claude = { config_dir = "~/.a8" } } }\n' \
    $'[profiles."\\u0061lt9".claude]\nconfig_dir = "~/.a9"\n'; do
    printf '%s' "$alt" > "$AD_CFG"
    pname="$(printf '%s' "$alt" | sed -nE 's/.*(alt[0-9]).*/\1/p' | head -1)"
    case "$alt" in *u0061lt9*) pname=alt9 ;; esac   # escaped key: \u0061 decodes to 'a'
    before_toml="$(cat "$AD_CFG")"
    out="$("$VIX_BIN" account add "$pname" claude)" || fail "existing slot must not fail for $pname: $out"
    grep -qF "exists: [profiles.${pname}.claude]" <<<"$out" || fail "missing exists notice for $pname: $out"
    assert_eq "$(cat "$AD_CFG")" "$before_toml" "must leave file unchanged for $pname"
done

# 13e1. Forms where an appended table would not parse are refused, leaving the file untouched
for conflict in \
    $'[profiles]\nc1 = { codex = { config_dir = "~/.c1" } }\n' \
    $'[profiles.c2.claude]\nmodel = "x"\n' \
    $'[broken c3\n'; do
    printf '%s' "$conflict" > "$AD_CFG"
    cname="$(printf '%s' "$conflict" | sed -nE 's/.*(c[0-9]).*/\1/p' | head -1)"
    before_toml="$(cat "$AD_CFG")"
    if out="$("$VIX_BIN" account add "$cname" claude 2>&1)"; then
        fail "vix account add must refuse a form it cannot extend ($cname): $out"
    fi
    if grep -qF "added:" <<<"$out"; then fail "refused write must not print added: $out"; fi
    grep -qF "parse error" <<<"$out" || fail "refused write must show agent-deck's reason ($cname): $out"
    assert_eq "$(cat "$AD_CFG")" "$before_toml" "refused write must leave file untouched: $conflict"
done

# 13e2. A multiline string that merely looks like a table header does not block adding the real slot
printf 'note = """\n[profiles.ml.claude]\n"""\n' > "$AD_CFG"
"$VIX_BIN" account add ml claude >/dev/null || fail "multiline string must not block add"
grep -qxF '[profiles.ml.claude]' "$AD_CFG" || fail "missing [profiles.ml.claude] after multiline string"

# 13e3. No python3 needed: agent-deck alone reads and validates
NO_PY_BIN="$TMP/no-py-bin"
mkdir -p "$NO_PY_BIN"
printf '#!/usr/bin/env bash\nexit 1\n' > "$NO_PY_BIN/python3"
chmod +x "$NO_PY_BIN/python3"
cp "$TMP/ad-good.toml" "$AD_CFG"
PATH="$NO_PY_BIN:$PATH" "$VIX_BIN" account add nopy claude >/dev/null || fail "vix account add must work without python3"
grep -qxF '[profiles.nopy.claude]' "$AD_CFG" || fail "missing [profiles.nopy.claude] without python3"
out="$(PATH="$NO_PY_BIN:$PATH" "$VIX_BIN" account ls)" || fail "vix account ls must work without python3"
grep -qE '^nopy +claude ' <<<"$out" || fail "vix account ls without python3: $out"

# 13e4. agent-deck's parser accepts adding a table to an inline one, which strict TOML rejects:
# vix still refuses it, via tomllib when present, else a grep guard (python3 hidden)
export FAKE_ACCOUNTS_TOML=lenient
for conflict in \
    $'[profiles]\nc1 = { codex = { config_dir = "~/.c1" } }\n' \
    $'profiles.c1 = { codex = { config_dir = "~/.c1" } }\n' \
    $'profiles = { c1 = { codex = { config_dir = "~/.c1" } } }\n' \
    $'[profiles]\n"c1" = { codex = { config_dir = "~/.c1" } }\n' \
    $'[ "profiles" ] # slots\n\x27c1\x27 = { codex = { config_dir = "~/.c1" } }\n'; do
    for py_dir in "" "$NO_PY_BIN:"; do
        printf '%s' "$conflict" > "$AD_CFG"
        before_toml="$(cat "$AD_CFG")"
        if out="$(PATH="${py_dir}$PATH" "$VIX_BIN" account add c1 claude 2>&1)"; then
            fail "vix account add must refuse extending an inline table (python3 hidden: ${py_dir:+yes}): $conflict / $out"
        fi
        assert_eq "$(cat "$AD_CFG")" "$before_toml" "refused inline-table write must leave file untouched: $conflict"
    done
done
# Same-named inline tables outside [profiles] (or another profile's slot) do not block a valid add
for ok_toml in \
    $'[profiles]\nother = { codex = { config_dir = "~/.o" } }\n' \
    $'[groups]\nc1 = { claude = { config_dir = "~/.g" } }\n' \
    $'[profiles.other]\nc1 = { config_dir = "~/.o" }\n'; do
    printf '%s' "$ok_toml" > "$AD_CFG"
    out="$(PATH="$NO_PY_BIN:$PATH" "$VIX_BIN" account add c1 claude 2>&1)" || fail "valid add must not be refused: $ok_toml / $out"
    grep -qxF '[profiles.c1.claude]' "$AD_CFG" || fail "missing [profiles.c1.claude] after: $ok_toml"
done
export FAKE_ACCOUNTS_TOML=1

# 13e5. vix account ls asks agent-deck even without the XDG config (agent-deck falls back to ~/.agent-deck)
rm -rf "$XDG_CONFIG_HOME/agent-deck"
mkdir -p "$HOME/.agent-deck"
printf '[profiles.leg.claude]\nconfig_dir = "~/.claude-leg"\n' > "$HOME/.agent-deck/config.toml"
out="$("$VIX_BIN" account ls)"
grep -qE "^leg +claude +${HOME}/\.claude-leg$" <<<"$out" || fail "vix account ls must show slots from agent-deck's legacy config: $out"
rm -rf "$HOME/.agent-deck"

# 13e6. Without agent-deck on PATH, add and ls fail and say it is required.
NO_AD_PATH="$(path_without agent-deck)"
PATH="$NO_AD_PATH" command -v agent-deck >/dev/null && fail "test PATH must hide agent-deck"
for sub in ls add; do
    args=(account "$sub"); [ "$sub" = add ] && args+=(noad claude)
    if out="$(PATH="$NO_AD_PATH" "$VIX_BIN" "${args[@]}" 2>&1)"; then fail "vix account $sub must fail without agent-deck: $out"; fi
    grep -qF "agent-deck is required" <<<"$out" || fail "vix account $sub must say agent-deck is required: $out"
done

# Concurrent vix account add calls must both persist without lost updates
rm -f "$AD_CFG"
"$VIX_BIN" account add conc1 claude >/dev/null &
pid1=$!
"$VIX_BIN" account add conc2 claude >/dev/null &
pid2=$!
wait "$pid1" "$pid2"
grep -qxF '[profiles.conc1.claude]' "$AD_CFG" || fail "concurrent add lost conc1"
grep -qxF '[profiles.conc2.claude]' "$AD_CFG" || fail "concurrent add lost conc2"

# Without flock (e.g. stock macOS), concurrent adds still serialize and leave no lock or temp files
NO_FLOCK_PATH="$(path_without flock)"
PATH="$NO_FLOCK_PATH" command -v flock >/dev/null && fail "test PATH must hide flock"
rm -f "$AD_CFG"
pids=()
for i in 1 2 3 4; do
    FAKE_ACCOUNTS_DELAY=0.3 PATH="$NO_FLOCK_PATH" "$VIX_BIN" account add "nf$i" claude >/dev/null &
    pids+=("$!")
done
wait "${pids[@]}"
for i in 1 2 3 4; do
    grep -qxF "[profiles.nf$i.claude]" "$AD_CFG" || fail "no-flock concurrent add lost nf$i: $(cat "$AD_CFG")"
done
leftover="$(find "$XDG_CONFIG_HOME/agent-deck" -name '.vix-account.*' -o -name '*.pid')"
[ -z "$leftover" ] || fail "no-flock add left files behind: $leftover"

# 13e. Validation, TOML-injection, symlink, and legacy-config guards fail closed (clean config state)
rm -f "$AD_CFG"
for bad_name in "" "bad.name" "bad name" "bad]x" "../evil" $'bad\nline'; do
    if "$VIX_BIN" account add "$bad_name" >/dev/null 2>&1; then
        fail "vix account add must reject invalid profile name '$bad_name'"
    fi
done
if "$VIX_BIN" account add "" claude >/dev/null 2>&1; then
    fail "vix account add must reject empty first arg even when tool follows"
fi
if "$VIX_BIN" account add ok bogus >/dev/null 2>&1; then
    fail "vix account add must reject unknown tool name"
fi
# shellcheck disable=SC2088
if "$VIX_BIN" account add ok claude codex --dir '~/.x' >/dev/null 2>&1; then
    fail "vix account add must reject --dir when multiple tools are selected"
fi
# shellcheck disable=SC2088
if "$VIX_BIN" account add ok claude --dir '~/.bad"quote' >/dev/null 2>&1; then
    fail "vix account add must reject quotes in --dir"
fi
if "$VIX_BIN" account add ok claude --dir $'~/.bad\nline' >/dev/null 2>&1; then
    fail "vix account add must reject newlines in --dir"
fi
if "$VIX_BIN" account add ok claude --dir $'~/.bad\001ctrl' >/dev/null 2>&1; then
    fail "vix account add must reject control chars in --dir"
fi

# Refuses symlinked config.toml
rm -f "$AD_CFG"
printf '[ui]\n' > "$TMP/real-config.toml"
ln -s "$TMP/real-config.toml" "$AD_CFG"
if "$VIX_BIN" account add symtest claude >/dev/null 2>&1; then
    fail "vix account add must refuse symlinked config.toml"
fi
rm -f "$AD_CFG"

# Refuses shadowing legacy ~/.agent-deck/config.toml when XDG config is absent
mkdir -p "$HOME/.agent-deck"
printf '[ui]\n' > "$HOME/.agent-deck/config.toml"
if "$VIX_BIN" account add legtest claude >/dev/null 2>&1; then
    fail "vix account add must refuse shadowing legacy ~/.agent-deck/config.toml"
fi
rm -rf "$HOME/.agent-deck"

# Works cleanly when existing config.toml lacks a trailing newline
printf '[ui]\nshow_only_installed_tools = true' > "$AD_CFG"
"$VIX_BIN" account add notrail claude >/dev/null
grep -qxF 'show_only_installed_tools = true' "$AD_CFG" || fail "corrupted line lacking trailing newline"
grep -qxF '[profiles.notrail.claude]' "$AD_CFG" || fail "missing [profiles.notrail.claude] after no-newline EOF"

unset FAKE_ACCOUNTS_TOML

# 14. Deterministic workflow subcommand routing (plan, review, dispatch, fleet, update)
out="$("$VIX_BIN" plan --help)"
grep -q 'vix-plan.sh init' <<<"$out" || fail "vix plan routing failed: $out"
out="$("$VIX_BIN" review --help)"
grep -q 'vix-review.sh' <<<"$out" || fail "vix review routing failed: $out"
out="$("$VIX_BIN" dispatch --help)"
grep -q 'vix-dispatch.sh' <<<"$out" || fail "vix dispatch routing failed: $out"
out="$("$VIX_BIN" fleet --help)"
grep -q 'vix-fleet.sh' <<<"$out" || fail "vix fleet routing failed: $out"

# End-to-end vix plan board through bin/vix
PLAN_TMP="$TMP/e2e-plan.json"
VIX_PLAN_FILE="$PLAN_TMP" "$VIX_BIN" plan init "Ship vix" >/dev/null
VIX_PLAN_FILE="$PLAN_TMP" "$VIX_BIN" plan add "Build CLI" --brief "Wire subcommands" >/dev/null
VIX_PLAN_FILE="$PLAN_TMP" "$VIX_BIN" plan start 1 --agent claude --branch feat/cli >/dev/null
out="$(VIX_PLAN_FILE="$PLAN_TMP" "$VIX_BIN" plan show)"
grep -q '0/1 steps' <<<"$out" || fail "vix plan show header mismatch: $out"
grep -q 'Build CLI' <<<"$out" || fail "vix plan show step mismatch: $out"
grep -q 'Wire subcommands' <<<"$out" || fail "vix plan show brief mismatch: $out"
VIX_PLAN_FILE="$PLAN_TMP" "$VIX_BIN" plan clear >/dev/null

# 14b. vix update on git checkout (help, happy fast-forward, local-ahead, diverged, broken remote, dirty, non-main)
UPD_REMOTE="$TMP/upd-remote.git"
UPD_REPO="$TMP/upd-repo"
UPD_UPSTREAM="$TMP/upd-upstream"
git init -q --bare -b main "$UPD_REMOTE"
git clone -q "$UPD_REMOTE" "$UPD_REPO"
git -C "$UPD_REPO" config user.name t
git -C "$UPD_REPO" config user.email t@example.com
git -C "$UPD_REPO" checkout -q -b main
mkdir -p "$UPD_REPO/bin" "$UPD_REPO/lib"
cp "$VIX_BIN" "$UPD_REPO/bin/vix"
cp "$REPO_DIR/lib/vix-common.sh" "$UPD_REPO/lib/vix-common.sh"
cat > "$UPD_REPO/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'INSTALL_ARGS=%s\n' "$*"
EOF
chmod +x "$UPD_REPO/bin/vix" "$UPD_REPO/install.sh"
git -C "$UPD_REPO" add bin/vix lib/vix-common.sh install.sh
git -C "$UPD_REPO" commit -qm init
git -C "$UPD_REPO" push -q -u origin main

# --help prints usage without fetching, merging, or running install.sh
git clone -q -b main "$UPD_REMOTE" "$UPD_UPSTREAM"
git -C "$UPD_UPSTREAM" config user.name t
git -C "$UPD_UPSTREAM" config user.email t@example.com
echo "v2" > "$UPD_UPSTREAM/marker.txt"
git -C "$UPD_UPSTREAM" add marker.txt
git -C "$UPD_UPSTREAM" commit -qm "feat: advance origin"
git -C "$UPD_UPSTREAM" push -q origin main
NEW_ORIGIN_SHA="$(git -C "$UPD_UPSTREAM" rev-parse HEAD)"

help_out="$("$UPD_REPO/bin/vix" update --help)"
grep -q 'Usage: vix update' <<<"$help_out" || fail "vix update --help missing usage: $help_out"
if grep -q 'INSTALL_ARGS=' <<<"$help_out"; then
    fail "vix update --help must not run install.sh: $help_out"
fi
[ "$(git -C "$UPD_REPO" rev-parse HEAD)" != "$NEW_ORIGIN_SHA" ] || fail "vix update --help must not fast-forward repo"

# Dirty tree must fail closed
touch "$UPD_REPO/dirty.txt"
if "$UPD_REPO/bin/vix" update >/dev/null 2>&1; then
    fail "vix update must fail on dirty git checkout"
fi
rm -f "$UPD_REPO/dirty.txt"

# Non-main branch must fail closed
git -C "$UPD_REPO" checkout -q -b feat/other
if "$UPD_REPO/bin/vix" update >/dev/null 2>&1; then
    fail "vix update must fail on non-main branch"
fi
git -C "$UPD_REPO" checkout -q main

# Happy fast-forward advances HEAD to origin/main, prints Updated, and runs install.sh --no-plugins
out="$("$UPD_REPO/bin/vix" update)"
assert_eq "$(git -C "$UPD_REPO" rev-parse HEAD)" "$NEW_ORIGIN_SHA" "vix update must fast-forward HEAD to origin/main"
grep -q 'Updated ' <<<"$out" || fail "vix update fast-forward should report Updated: $out"
grep -q 'INSTALL_ARGS=--no-plugins' <<<"$out" || fail "vix update git default install args: $out"

# Already up to date forwards explicit flags and reports Already up to date
out="$("$UPD_REPO/bin/vix" update --plugins)"
grep -q 'Already up to date' <<<"$out" || fail "vix update up-to-date message mismatch: $out"
grep -q 'INSTALL_ARGS=--plugins' <<<"$out" || fail "vix update git forwarded args: $out"

# Local main ahead of origin/main must NOT print Updated
echo "ahead" > "$UPD_REPO/ahead.txt"
git -C "$UPD_REPO" add ahead.txt
git -C "$UPD_REPO" commit -qm "chore: local ahead"
out="$("$UPD_REPO/bin/vix" update)"
if grep -q 'Updated ' <<<"$out"; then
    fail "vix update must not print Updated when local main is ahead: $out"
fi
grep -q 'Already up to date' <<<"$out" || fail "vix update local-ahead message mismatch: $out"
grep -q 'INSTALL_ARGS=--no-plugins' <<<"$out" || fail "vix update local-ahead install args: $out"

# Diverged main must fail closed without running install.sh
echo "v3" > "$UPD_UPSTREAM/marker.txt"
git -C "$UPD_UPSTREAM" add marker.txt
git -C "$UPD_UPSTREAM" commit -qm "feat: diverge origin"
git -C "$UPD_UPSTREAM" push -q origin main
div_out=""
if div_out="$("$UPD_REPO/bin/vix" update 2>&1)"; then
    fail "vix update must fail closed when local main diverged from origin/main: $div_out"
fi
if grep -q 'INSTALL_ARGS=' <<<"$div_out"; then
    fail "vix update must not run install.sh on diverged main: $div_out"
fi

# Broken remote (failed fetch) must fail closed without running install.sh
git -C "$UPD_REPO" reset -q --hard "$NEW_ORIGIN_SHA"
git -C "$UPD_REPO" remote set-url origin "$TMP/no-such-remote.git"
fetch_out=""
if fetch_out="$("$UPD_REPO/bin/vix" update 2>&1)"; then
    fail "vix update must fail closed when git fetch fails: $fetch_out"
fi
if grep -q 'INSTALL_ARGS=' <<<"$fetch_out"; then
    fail "vix update must not run install.sh when git fetch fails: $fetch_out"
fi

# 14c. vix update on release install (no .git): passes --dir <repo_dir> to bootstrap.sh and fails on curl error
REL_DIR="$TMP/custom-rel"
mkdir -p "$REL_DIR/bin" "$REL_DIR/lib"
cp "$VIX_BIN" "$REL_DIR/bin/vix"
cp "$REPO_DIR/lib/vix-common.sh" "$REL_DIR/lib/vix-common.sh"
chmod +x "$REL_DIR/bin/vix"
cat > "$STUB_BIN/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "${FAKE_CURL_RC:-0}" -eq 0 ] || exit "$FAKE_CURL_RC"
out=""
while [ "$#" -gt 0 ]; do
    [ "$1" = "-o" ] && { out="$2"; shift; }
    shift
done
cat > "$out" <<'BS'
#!/usr/bin/env bash
printf 'BS_ARGS=%s\n' "$*"
BS
EOF
chmod +x "$STUB_BIN/curl"
out="$("$REL_DIR/bin/vix" update --no-plugins)"
grep -q "BS_ARGS=--dir ${REL_DIR} --no-plugins" <<<"$out" || fail "vix update release must pass --dir: $out"
if FAKE_CURL_RC=22 "$REL_DIR/bin/vix" update >/dev/null 2>&1; then
    fail "vix update release must fail closed when curl fails"
fi

# 14d. Both statusline scripts render and truncate active plan badge cleanly
export XDG_STATE_HOME="$HOME/.local/state"
STATUS_DIR="$TMP/status-proj"
mkdir -p "$STATUS_DIR"
ln -sf "$VIX_BIN" "$STUB_BIN/vix"
(cd "$STATUS_DIR" && "$VIX_BIN" plan init "A very long workflow goal title for truncation testing" >/dev/null && "$VIX_BIN" plan add "Step one with a very long descriptive title" >/dev/null && "$VIX_BIN" plan start 1 >/dev/null)
sl_payload="{\"workspace\":{\"current_dir\":\"${STATUS_DIR}\"},\"model\":{\"display_name\":\"Test\"}}"
agy_sl="$(printf '%s' "$sl_payload" | bash "$REPO_DIR/bin/agy-statusline.sh")"
claude_sl="$(printf '%s' "$sl_payload" | bash "$REPO_DIR/claude/statusline-command.sh")"
grep -q '0/1: Step one with a very lon\.\.\.' <<<"$agy_sl" || fail "agy-statusline missing truncated plan badge: $agy_sl"
grep -q '0/1: Step one with a very lon\.\.\.' <<<"$claude_sl" || fail "claude statusline missing truncated plan badge: $claude_sl"
(cd "$STATUS_DIR" && "$VIX_BIN" plan clear >/dev/null)

# 15. vix hooks subcommand dispatches to lib/vix-hooks.sh
hooks_help="$("$VIX_BIN" hooks --help)"
grep -q 'Usage: vix-hooks.sh' <<<"$hooks_help" || fail "vix hooks --help failed: $hooks_help"
hooks_status="$(GIT_CONFIG_GLOBAL="$TMP/hooks-global.cfg" "$VIX_BIN" hooks status)"
grep -q 'global core.hooksPath:' <<<"$hooks_status" || fail "vix hooks status output mismatch: $hooks_status"

# 16. vix memory subcommand + automatic deterministic --instructions-file injection on tool launch
mem_short_hash() {
    local h=""
    if command -v sha256sum >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | sha256sum | awk '{print $1}')"
    elif command -v shasum >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | shasum -a 256 | awk '{print $1}')"
    elif command -v openssl >/dev/null 2>&1; then
        h="$(printf '%s' "$1" | openssl dgst -sha256 | awk '{print $NF}')"
    else
        h="$(printf '%08x' "$(printf '%s' "$1" | cksum | awk '{print $1}')")"
    fi
    printf '%s' "${h:0:8}" | tr '[:upper:]' '[:lower:]'
}
MEM_PROJ="$TMP/mem-proj"
mkdir -p "$MEM_PROJ"
git -C "$MEM_PROJ" init -q -b feat/mem-inject
git -C "$MEM_PROJ" remote add origin "git@github.com:ExampleOrg/MemInject.git"
(cd "$MEM_PROJ" && VIX_HOST_ID="pc-test" "$VIX_BIN" memory add "Project wide rule") >/dev/null
(cd "$MEM_PROJ" && VIX_HOST_ID="pc-test" "$VIX_BIN" memory add --feature "Feature specific rule") >/dev/null
mem_proj_slug="github.com-exampleorg-meminject-$(mem_short_hash "github.com/ExampleOrg/MemInject")"
mem_feat_slug="feat-mem-inject-$(mem_short_hash "feat/mem-inject")"
mem_feat_b_slug="feat-b-$(mem_short_hash "feat/b")"
mem_proj_md="$XDG_STATE_HOME/vix/memory/default/${mem_proj_slug}/PROJECT.md"
mem_feat_md="$XDG_STATE_HOME/vix/memory/default/${mem_proj_slug}/features/${mem_feat_slug}/FEATURE.md"
[ -f "$mem_proj_md" ] && [ -f "$mem_feat_md" ] || fail "vix memory add did not create 2-tier memory files"

got="$(cd "$MEM_PROJ" && "$VIX_BIN" agy --bg mem-task)"
assert_line "$got" "ARGS=launch . -t mem-task -c antigravity --instructions-file ${mem_proj_md} --instructions-file ${mem_feat_md} " \
    "vix agy must auto-inject PROJECT.md and FEATURE.md via --instructions-file"

got="$(cd "$MEM_PROJ" && "$VIX_BIN" codex --bg mem-task)"
assert_line "$got" "ARGS=launch . -t mem-task -c codex --instructions-file ${mem_proj_md} --instructions-file ${mem_feat_md} " \
    "vix codex must auto-inject memory files"

got="$(cd "$MEM_PROJ" && "$VIX_BIN" claude --bg mem-task)"
assert_line "$got" "ARGS=launch . -t mem-task -c claude --auto-mode --instructions-file ${mem_proj_md} --instructions-file ${mem_feat_md} " \
    "vix claude must auto-inject memory files"

# Explicit -p <other-profile> must NOT leak default memory into that profile
got="$(cd "$MEM_PROJ" && "$VIX_BIN" claude --bg -p work mem-task)"
assert_line "$got" "ARGS=launch . -t mem-task -c claude --auto-mode --account work " \
    "explicit -p work must not inject default profile memory"

# --no-memory, VIX_MEMORY_AUTO_INJECT=0, and --ssh suppress auto-injection without leaking --no-memory to agent-deck
got="$(cd "$MEM_PROJ" && "$VIX_BIN" agy --bg --no-memory mem-task)"
assert_line "$got" "ARGS=launch . -t mem-task -c antigravity " "--no-memory must disable memory injection and not forward flag"
got="$(cd "$MEM_PROJ" && VIX_MEMORY_AUTO_INJECT=0 "$VIX_BIN" agy --bg mem-task)"
assert_line "$got" "ARGS=launch . -t mem-task -c antigravity " "VIX_MEMORY_AUTO_INJECT=0 must disable memory injection"
got="$(cd "$MEM_PROJ" && "$VIX_BIN" agy --bg --ssh remote-pc mem-task)"
assert_line "$got" "ARGS=launch . -t mem-task -c antigravity --ssh remote-pc " "--ssh must skip local memory injection"

# -w <branch> injects the target worktree branch's FEATURE.md (both from another feature branch and from main)
(cd "$MEM_PROJ" && VIX_HOST_ID="pc-test" "$VIX_BIN" memory add "Branch B rule" --feature feat/b) >/dev/null
mem_feat_b="$XDG_STATE_HOME/vix/memory/default/${mem_proj_slug}/features/${mem_feat_b_slug}/FEATURE.md"
got="$(cd "$MEM_PROJ" && "$VIX_BIN" claude --bg -w feat/b -b mem-wt)"
assert_line "$got" "ARGS=launch . -t mem-wt -c claude --auto-mode -w feat/b -b --instructions-file ${mem_proj_md} --instructions-file ${mem_feat_b} " \
    "-w feat/b from feat/mem-inject must inject feat-b FEATURE.md, not caller branch"
git -C "$MEM_PROJ" config user.name t
git -C "$MEM_PROJ" config user.email t@example.invalid
git -C "$MEM_PROJ" commit -q --allow-empty -m init
git -C "$MEM_PROJ" checkout -q -b main
got="$(cd "$MEM_PROJ" && "$VIX_BIN" claude --bg -w feat/b -b mem-wt-main)"
assert_line "$got" "ARGS=launch . -t mem-wt-main -c claude --auto-mode -w feat/b -b --instructions-file ${mem_proj_md} --instructions-file ${mem_feat_b} " \
    "-w feat/b from main must inject feat-b FEATURE.md"

# External linked worktree of a repo inside VIX_AUTO_PROFILE_DIR routes Claude to auto profile AND matches work memory;
# non-Claude tools inside AUTO_DIR do NOT inject work memory unless -p <profile> is explicit.
WORK_MEM_REPO="$HOME/auto/work-mem"
mkdir -p "$WORK_MEM_REPO"
git -C "$WORK_MEM_REPO" init -q -b main
git -C "$WORK_MEM_REPO" remote add origin "git@git.internal.example:Team/WorkMem.git"
git -C "$WORK_MEM_REPO" config user.name t
git -C "$WORK_MEM_REPO" config user.email t@example.invalid
git -C "$WORK_MEM_REPO" commit -q --allow-empty -m init
git -C "$WORK_MEM_REPO" worktree add -q "$TMP/outside-auto-wt" -b wt-auto
(cd "$WORK_MEM_REPO" && VIX_AUTO_PROFILE_DIR="$HOME/auto" VIX_AUTO_PROFILE="team" VIX_HOST_ID="pc-test" "$VIX_BIN" memory add "Private team rule") >/dev/null
team_proj_slug="git.internal.example-team-workmem-$(mem_short_hash "git.internal.example/Team/WorkMem")"
team_proj_md="$XDG_STATE_HOME/vix/memory/team/${team_proj_slug}/PROJECT.md"
got="$(cd "$TMP/outside-auto-wt" && VIX_AUTO_PROFILE_DIR="$HOME/auto" VIX_AUTO_PROFILE="team" "$VIX_BIN" claude --bg wt-task)"
assert_line "$got" "ARGS=launch . -t wt-task -c claude --account team --auto-mode --instructions-file ${team_proj_md} " \
    "external worktree of AUTO_DIR repo must route Claude to --account team and inject team memory"
got="$(cd "$WORK_MEM_REPO" && VIX_AUTO_PROFILE_DIR="$HOME/auto" VIX_AUTO_PROFILE="team" "$VIX_BIN" agy --bg --allow-default agy-work)"
assert_line "$got" "ARGS=launch . -t agy-work -c antigravity " \
    "vix agy --allow-default inside AUTO_DIR must not inject team memory or forward --allow-default"
# agy cannot be profile-isolated, so even an explicit -p needs an opt-in and never gets work memory
if got="$(cd "$WORK_MEM_REPO" && VIX_AUTO_PROFILE_DIR="$HOME/auto" VIX_AUTO_PROFILE="team" "$VIX_BIN" agy --bg -p team agy-work 2>&1)"; then
    fail "explicit vix agy -p team inside AUTO_DIR must fail closed without an opt-in: $got"
fi
got="$(cd "$WORK_MEM_REPO" && VIX_AUTO_PROFILE_DIR="$HOME/auto" VIX_AUTO_PROFILE="team" "$VIX_BIN" agy --bg --allow-default -p team agy-work)"
assert_line "$got" "ARGS=launch . -t agy-work -c antigravity --account team " \
    "vix agy --allow-default -p team inside AUTO_DIR must not inject team memory"

# Caller VIX_MEMORY_SYNC_PROFILES env var must survive bin/vix sourcing config.env
printf 'VIX_MEMORY_SYNC_PROFILES="default,team"\n' >> "$XDG_CONFIG_HOME/vix/config.env"
if VIX_MEMORY_SYNC_PROFILES="default,*" "$VIX_BIN" memory sync --peer "user@pc-b.tailnet.ts.net" --dry-run >/dev/null 2>&1; then
    fail "bin/vix let config.env overwrite caller VIX_MEMORY_SYNC_PROFILES"
fi

# 17. Native remote-control bridging (--remote / --remote-control / --no-remote & VIX_REMOTE_CONTROL)
RC_PROJ="$TMP/rc-proj"
mkdir -p "$RC_PROJ"
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
VIX_AUTO_PROFILE_DIR="$HOME/auto"
VIX_AUTO_PROFILE="team"
EOF

# 17a. Explicit CLI flags for agy and claude (interactive and --bg)
for flag in --remote --remote-control; do
    out="$(cd "$RC_PROJ" && "$VIX_BIN" agy "$flag" my-agy)"
    assert_line "$out" "ARGS=add --attach . -t my-agy -c antigravity\\ --remote-control " "vix agy $flag"
    out="$(cd "$RC_PROJ" && "$VIX_BIN" agy --bg "$flag" my-agy)"
    assert_line "$out" "ARGS=launch . -t my-agy -c antigravity\\ --remote-control " "vix agy --bg $flag"
    out="$(cd "$RC_PROJ" && "$VIX_BIN" claude "$flag" my-claude)"
    assert_line "$out" "ARGS=add --attach . -t my-claude -c claude --auto-mode --extra-arg --remote-control " "vix claude $flag"
    out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --bg "$flag" my-claude)"
    assert_line "$out" "ARGS=launch . -t my-claude -c claude --auto-mode --extra-arg --remote-control " "vix claude --bg $flag"
done

# 17b. Named remote-control sessions on claude (including names with spaces)
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --remote=custom-name my-claude)"
assert_line "$out" "ARGS=add --attach . -t my-claude -c claude --auto-mode --extra-arg --remote-control --extra-arg custom-name " "vix claude --remote=custom-name"
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --remote-control="my remote session" my-claude)"
assert_line "$out" "ARGS=add --attach . -t my-claude -c claude --auto-mode --extra-arg --remote-control --extra-arg my\\ remote\\ session " "vix claude --remote-control with spaces"

# 17c. Config opt-in VIX_REMOTE_CONTROL=1: interactive agy & claude ON, codex untouched, --bg OFF, CLI flags & caller env win
printf 'VIX_REMOTE_CONTROL=1\n' >> "$XDG_CONFIG_HOME/vix/config.env"
out="$(cd "$RC_PROJ" && "$VIX_BIN" agy cfg-agy)"
assert_line "$out" "ARGS=add --attach . -t cfg-agy -c antigravity\\ --remote-control " "VIX_REMOTE_CONTROL=1 enables interactive agy"
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude cfg-claude)"
assert_line "$out" "ARGS=add --attach . -t cfg-claude -c claude --auto-mode --extra-arg --remote-control " "VIX_REMOTE_CONTROL=1 enables interactive claude"
out="$(cd "$RC_PROJ" && "$VIX_BIN" codex cfg-codex)"
assert_line "$out" "ARGS=add --attach . -t cfg-codex -c codex " "VIX_REMOTE_CONTROL=1 leaves codex untouched"
out="$(cd "$RC_PROJ" && "$VIX_BIN" agy --bg bg-agy)"
assert_line "$out" "ARGS=launch . -t bg-agy -c antigravity " "VIX_REMOTE_CONTROL=1 must not auto-enable on --bg agy"
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --bg bg-claude)"
assert_line "$out" "ARGS=launch . -t bg-claude -c claude --auto-mode " "VIX_REMOTE_CONTROL=1 must not auto-enable on --bg claude"

# --no-remote / --no-remote-control override config; last CLI flag wins
for off in --no-remote --no-remote-control; do
    out="$(cd "$RC_PROJ" && "$VIX_BIN" agy "$off" off-agy)"
    assert_line "$out" "ARGS=add --attach . -t off-agy -c antigravity " "vix agy $off overrides VIX_REMOTE_CONTROL=1"
    out="$(cd "$RC_PROJ" && "$VIX_BIN" claude "$off" off-claude)"
    assert_line "$out" "ARGS=add --attach . -t off-claude -c claude --auto-mode " "vix claude $off overrides VIX_REMOTE_CONTROL=1"
    out="$(cd "$RC_PROJ" && "$VIX_BIN" codex "$off" off-codex)"
    assert_line "$out" "ARGS=add --attach . -t off-codex -c codex " "vix codex $off is a clean no-op"
done
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --remote --no-remote last-off)"
assert_line "$out" "ARGS=add --attach . -t last-off -c claude --auto-mode " "last CLI flag --no-remote wins"
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --no-remote --remote last-on)"
assert_line "$out" "ARGS=add --attach . -t last-on -c claude --auto-mode --extra-arg --remote-control " "last CLI flag --remote wins"

# Caller env VIX_REMOTE_CONTROL=0, empty VIX_REMOTE_CONTROL="", and tool-specific overrides win over config.env
out="$(cd "$RC_PROJ" && VIX_REMOTE_CONTROL=0 "$VIX_BIN" agy env-off)"
assert_line "$out" "ARGS=add --attach . -t env-off -c antigravity " "caller VIX_REMOTE_CONTROL=0 overrides config.env"
out="$(cd "$RC_PROJ" && VIX_REMOTE_CONTROL="" "$VIX_BIN" agy env-empty)"
assert_line "$out" "ARGS=add --attach . -t env-empty -c antigravity " "caller empty VIX_REMOTE_CONTROL overrides config.env"
out="$(cd "$RC_PROJ" && VIX_AGY_REMOTE_CONTROL=0 "$VIX_BIN" agy tool-off)"
assert_line "$out" "ARGS=add --attach . -t tool-off -c antigravity " "VIX_AGY_REMOTE_CONTROL=0 overrides VIX_REMOTE_CONTROL=1"
out="$(cd "$RC_PROJ" && VIX_REMOTE_CONTROL=0 VIX_CLAUDE_REMOTE_CONTROL=1 "$VIX_BIN" claude tool-on)"
assert_line "$out" "ARGS=add --attach . -t tool-on -c claude --auto-mode --extra-arg --remote-control " "VIX_CLAUDE_REMOTE_CONTROL=1 overrides VIX_REMOTE_CONTROL=0"

# 17d. Work-directory guardrail inside VIX_AUTO_PROFILE_DIR
out="$(cd "$HOME/auto/repo" && CLAUDE_CONFIG_DIR=/should/clear "$VIX_BIN" claude work-rc)"
assert_line "$out" "ARGS=add --attach . -t work-rc -c claude --account team --auto-mode --extra-arg --remote-control " "vix claude inside AUTO_DIR keeps team account with remote-control"
assert_env_cleared "$out" "vix claude inside AUTO_DIR clears CLAUDE_CONFIG_DIR with remote-control"
out="$(cd "$HOME/auto/repo" && "$VIX_BIN" claude -p team explicit-team-rc)"
assert_line "$out" "ARGS=add --attach . -t explicit-team-rc -c claude --auto-mode --extra-arg --remote-control --account team " "vix claude -p team inside AUTO_DIR auto-enables remote-control"
out="$(cd "$HOME/auto/repo" && "$VIX_BIN" claude -p personal work-personal-no-auto-rc)"
assert_line "$out" "ARGS=add --attach . -t work-personal-no-auto-rc -c claude --auto-mode --account personal " "vix claude -p personal inside AUTO_DIR must NOT auto-enable remote-control"
out="$(cd "$HOME/auto/repo" && "$VIX_BIN" claude -p personal --remote work-personal-explicit-rc)"
assert_line "$out" "ARGS=add --attach . -t work-personal-explicit-rc -c claude --auto-mode --extra-arg --remote-control --account personal " "explicit --remote with -p personal inside AUTO_DIR is honored"
out="$(cd "$HOME/auto/repo" && "$VIX_BIN" agy --allow-default unrouted-work-agy)"
assert_line "$out" "ARGS=add --attach . -t unrouted-work-agy -c antigravity " "vix agy --allow-default inside AUTO_DIR must not auto-enable remote-control from config"
out="$(cd "$HOME/auto/repo" && "$VIX_BIN" agy --allow-default -p personal other-prof-work-agy)"
assert_line "$out" "ARGS=add --attach . -t other-prof-work-agy -c antigravity --account personal " "vix agy -p personal inside AUTO_DIR must not auto-enable remote-control"
for p_arg in team personal; do
    if out="$(cd "$HOME/auto/repo" && "$VIX_BIN" agy -p "$p_arg" no-optin-agy 2>&1)"; then
        fail "vix agy -p $p_arg inside AUTO_DIR must fail closed without an opt-in: $out"
    fi
done
out="$(cd "$HOME/auto/repo" && "$VIX_BIN" agy --allow-default -p team routed-work-agy)"
assert_line "$out" "ARGS=add --attach . -t routed-work-agy -c antigravity --account team " "vix agy -p team inside AUTO_DIR must not auto-enable remote-control (agy is never isolated)"
out="$(cd "$HOME/auto/repo" && "$VIX_BIN" agy --allow-default --remote explicit-work-agy)"
assert_line "$out" "ARGS=add --attach . -t explicit-work-agy -c antigravity\\ --remote-control " "explicit vix agy --allow-default --remote inside AUTO_DIR is honored"

# 17e. Deduplication, custom -c/--cmd handling, and fail-closed validation
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --remote --extra-arg --remote-control dedup-rc)"
assert_line "$out" "ARGS=add --attach . -t dedup-rc -c claude --auto-mode --extra-arg --remote-control " "must not duplicate user-supplied --extra-arg --remote-control"
out="$(cd "$RC_PROJ" && "$VIX_BIN" claude --remote --extra-arg=--remote-control dedup-rc-eq)"
assert_line "$out" "ARGS=add --attach . -t dedup-rc-eq -c claude --auto-mode --extra-arg=--remote-control " "must not duplicate user-supplied --extra-arg=--remote-control"
out="$(cd "$RC_PROJ" && "$VIX_BIN" agy -c custom-agy custom-cmd-cfg)"
assert_line "$out" "ARGS=add --attach . -t custom-cmd-cfg -c antigravity -c custom-agy " "VIX_REMOTE_CONTROL=1 skips auto-injection when user passes custom -c"

assert_rc_fail() {
    local want="$1"
    shift
    local err_out=""
    if err_out="$(cd "$RC_PROJ" && "$VIX_BIN" "$@" 2>&1)"; then
        fail "vix $* must fail closed: $err_out"
    fi
    grep -qF -- "$want" <<<"$err_out" || fail "vix $* error mismatch (want '$want', got: $err_out)"
}
assert_rc_fail "only supported for claude and agy" codex --remote-control
assert_rc_fail "only supported for claude and agy" codex --remote-control=foo
assert_rc_fail "only supported for claude and agy" codex --remote ws://127.0.0.1:9000
assert_rc_fail "only supported for claude and agy" codex --remote=ws://127.0.0.1:9000
assert_rc_fail "does not take a name argument" agy --remote=named
assert_rc_fail "does not take a name argument" agy --remote-control=named
assert_rc_fail "cannot combine --remote-control with -c/--cmd" agy --remote -c custom
assert_rc_fail "cannot combine --remote-control with -c/--cmd" claude --remote --cmd custom
assert_rc_fail "cannot combine --remote=<name> with an explicit --extra-arg --remote-control" claude --remote=myname --extra-arg --remote-control
assert_rc_fail "cannot combine --no-remote with an explicit --extra-arg --remote-control" claude --no-remote --extra-arg --remote-control
assert_rc_fail "cannot combine --no-remote with an explicit --extra-arg --remote-control" claude --no-remote-control --extra-arg=--remote-control
assert_rc_fail "cannot combine --no-remote with an explicit --extra-arg --remote-control" agy --no-remote --extra-arg --remote-control
assert_rc_fail "invalid remote-control session name" claude --remote=
assert_rc_fail "invalid remote-control session name" claude --remote-control=
assert_rc_fail "invalid remote-control session name" claude --remote=-badname
assert_rc_fail "invalid remote-control session name" claude --remote=$'bad\nname'
if out="$(cd "$RC_PROJ" && VIX_REMOTE_CONTROL=bogus "$VIX_BIN" agy bad-env 2>&1)"; then
    fail "invalid VIX_REMOTE_CONTROL value must fail closed: $out"
fi
grep -qF "invalid boolean value 'bogus' for VIX_REMOTE_CONTROL" <<<"$out" || fail "bad VIX_REMOTE_CONTROL error mismatch: $out"

# 18. All-tool work-profile guardrails (P0-1): auto-route when configured, fail closed otherwise
rm -f "$AD_CFG"
cat > "$XDG_CONFIG_HOME/vix/config.env" <<EOF
VIX_AUTO_PROFILE_DIR="$HOME/auto"
VIX_AUTO_PROFILE="team"
VIX_REMOTE_CONTROL=1
EOF

# 18a. Inside AUTO_DIR (direct, symlink, external worktree) with no config.toml slot -> fail closed for agy & codex
for d in "$HOME/auto/repo" "$HOME/personal/auto-link" "$TMP/outside-auto-wt"; do
    for t in agy antigravity codex; do
        if err_out="$(cd "$d" && "$VIX_BIN" "$t" fail-t 2>&1)"; then
            fail "vix $t inside $d without profile slot must fail closed: $err_out"
        fi
        if [ "$t" = codex ]; then
            grep -qF "vix account add team" <<<"$err_out" || fail "missing actionable hint for vix $t: $err_out"
        fi
        grep -qF -- "--allow-default" <<<"$err_out" || fail "missing --allow-default hint for vix $t: $err_out"
    done
done

# 18b. Outside AUTO_DIR (including sibling dir), agy & codex work without config.toml and scrub inherited env
for d in "$HOME/personal/proj" "$HOME/automatic"; do
    out="$(cd "$d" && ANTIGRAVITY_DATA_DIR=/leak/agy "$VIX_BIN" agy --no-remote out-agy)"
    assert_line "$out" "ENV_ANTIGRAVITY_DATA_DIR=<unset>" "vix agy outside AUTO_DIR must unset ANTIGRAVITY_DATA_DIR"
    assert_line "$out" "ARGS=add --attach . -t out-agy -c antigravity " "vix agy outside AUTO_DIR"
    out="$(cd "$d" && CODEX_HOME=/leak/codex "$VIX_BIN" codex out-codex)"
    assert_line "$out" "ENV_CODEX_HOME=<unset>" "vix codex outside AUTO_DIR must unset CODEX_HOME"
    assert_line "$out" "ARGS=add --attach . -t out-codex -c codex " "vix codex outside AUTO_DIR"
done

# 18c. Explicit --allow-default and VIX_ALLOW_DEFAULT_TOOLS opt-outs work cleanly (invalid env fails closed)
out="$(cd "$HOME/auto/repo" && ANTIGRAVITY_DATA_DIR=/leak/agy "$VIX_BIN" agy --allow-default opt-agy)"
assert_line "$out" "ENV_ANTIGRAVITY_DATA_DIR=<unset>" "vix agy --allow-default must scrub ANTIGRAVITY_DATA_DIR"
assert_line "$out" "ARGS=add --attach . -t opt-agy -c antigravity " "vix agy --allow-default must not forward flag or auto-enable remote"
out="$(cd "$HOME/auto/repo" && VIX_ALLOW_DEFAULT_TOOLS="agy,codex" "$VIX_BIN" agy env-opt-agy)"
assert_line "$out" "ARGS=add --attach . -t env-opt-agy -c antigravity " "VIX_ALLOW_DEFAULT_TOOLS=agy permits default agy without auto remote"
out="$(cd "$HOME/auto/repo" && VIX_ALLOW_DEFAULT_TOOLS="codex" CODEX_HOME=/leak/codex "$VIX_BIN" codex env-opt-codex)"
assert_line "$out" "ENV_CODEX_HOME=<unset>" "vix codex with VIX_ALLOW_DEFAULT_TOOLS must scrub CODEX_HOME"
assert_line "$out" "ARGS=add --attach . -t env-opt-codex -c codex " "VIX_ALLOW_DEFAULT_TOOLS=codex permits default codex"
if err_out="$(cd "$HOME/auto/repo" && VIX_ALLOW_DEFAULT_TOOLS="bogus" "$VIX_BIN" agy bad-allow 2>&1)"; then
    fail "invalid VIX_ALLOW_DEFAULT_TOOLS must fail closed: $err_out"
fi

# 18d. [profiles.team.codex] auto-routes codex. agy ignores ANTIGRAVITY_DATA_DIR (it always uses ~/.gemini),
#      so a [profiles.team.antigravity] slot cannot isolate it: vix agy still fails closed without an opt-in.
# (hand-written agy slot: vix account add no longer writes them)
grep -qxF '[profiles.team.antigravity]' "$AD_CFG" || printf '\n[profiles.team.antigravity]\ndata_dir = "~/.gemini-team"\n' >> "$AD_CFG"
FAKE_ACCOUNTS_TOML=1 "$VIX_BIN" account add team codex >/dev/null
export FAKE_CODEX_ACCOUNTS='[{"name":"team","config_dir":"/x/.codex-team","exists":true}]'
for t in agy antigravity; do
    if err_out="$(cd "$WORK_MEM_REPO" && "$VIX_BIN" "$t" slot-agy 2>&1)"; then
        fail "vix $t with an agy slot must still fail closed (agy cannot be isolated): $err_out"
    fi
    grep -qF -- "--allow-default" <<<"$err_out" || fail "missing --allow-default hint for slotted vix $t: $err_out"
done
out="$(cd "$WORK_MEM_REPO" && ANTIGRAVITY_DATA_DIR=/leak/agy ANTIGRAVITY_APP_DATA_DIR=/leak/app "$VIX_BIN" agy --allow-default slot-opt-agy)"
assert_line "$out" "ENV_ANTIGRAVITY_DATA_DIR=<unset>" "vix agy must scrub ANTIGRAVITY_DATA_DIR"
assert_line "$out" "ENV_ANTIGRAVITY_APP_DATA_DIR=<unset>" "vix agy must scrub ANTIGRAVITY_APP_DATA_DIR"
assert_line "$out" "ARGS=add --attach . -t slot-opt-agy -c antigravity " \
    "slotted vix agy --allow-default must not add --account, remote control, or work memory"
out="$(cd "$WORK_MEM_REPO" && CODEX_HOME=/leak/codex "$VIX_BIN" codex --bg auto-codex)"
assert_line "$out" "ENV_CODEX_HOME=<unset>" "auto-routed vix codex must scrub CODEX_HOME"
assert_line "$out" "ARGS=launch . -t auto-codex -c codex --account team --instructions-file ${team_proj_md} " \
    "auto-routed vix codex inside AUTO_DIR must add --account team and team memory"
out="$(cd "$TMP/outside-auto-wt" && "$VIX_BIN" codex --bg wt-codex)"
assert_line "$out" "ARGS=launch . -t wt-codex -c codex --account team --instructions-file ${team_proj_md} " \
    "external worktree of AUTO_DIR repo must auto-route vix codex to --account team and team memory"

# agent-deck is the source of truth: a config.toml slot it does not list is not routed
if err_out="$(cd "$WORK_MEM_REPO" && FAKE_CODEX_ACCOUNTS='[]' "$VIX_BIN" codex unlisted-codex 2>&1)"; then
    fail "codex slot not listed by agent-deck accounts must fail closed: $err_out"
fi
unset FAKE_CODEX_ACCOUNTS

# 18e. agent-deck unable to read config.toml inside AUTO_DIR must fail closed (even with --allow-default)
if err_out="$(cd "$HOME/auto/repo" && FAKE_ACCOUNTS_RC=1 "$VIX_BIN" codex --allow-default broken-toml 2>&1)"; then
    fail "unreadable agent-deck config inside AUTO_DIR must fail closed: $err_out"
fi
grep -qF "agent-deck accounts" <<<"$err_out" || fail "config error must name agent-deck accounts: $err_out"

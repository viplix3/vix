#!/usr/bin/env bash
# TDD tests for the /vixify skill: countdown.sh (clipboard + review window) and its SKILL.md contract.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CD="$REPO_DIR/skills/shared/vixify/countdown.sh"
unset TMUX DISPLAY WAYLAND_DISPLAY VIX_VIXIFY_DELAY XDG_CONFIG_HOME

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
has() { grep -qF -- "$2" <<<"$1" || fail "$3 (missing '$2' in: $1)"; }

export HOME="$TMP/home"
mkdir -p "$HOME/.config/vix"

[ -x "$CD" ] || fail "countdown.sh must exist and be executable"

# Minimal PATH (only what countdown.sh needs) so real clipboard tools never leak in; stubs are added per test.
BASE="$TMP/base" STUBS="$TMP/stubs"
mkdir -p "$BASE" "$STUBS"
for t in bash cat sleep dirname; do ln -s "$(command -v "$t")" "$BASE/$t"; done
# stub <name> [shell line run before reading stdin]: records args and stdin under $TMP.
stub() {
    printf '#!%s\nprintf "%%s\\n" "$*" > "%s/%s.args"\n%s\ncat > "%s/%s.in"\n' \
        "$BASE/bash" "$TMP" "$1" "${2:-}" "$TMP" "$1" > "$STUBS/$1"
    chmod +x "$STUBS/$1"
}
run_cd() { RC=0; OUT="$(PATH="$STUBS:$BASE" "$CD" "$@" < "$TMP/prompt.txt" 2>&1)" || RC=$?; }
cat > "$TMP/prompt.txt" <<'EOF'
Goal: a 'q' "d" `b` $x \n
line2
EOF

# 1. Inside tmux: load-buffer -w gets the prompt byte-for-byte
stub tmux
TMUX=/tmp/fake,1,0 VIX_VIXIFY_DELAY=0 run_cd
[ "$RC" -eq 0 ] || fail "tmux copy must succeed: $OUT"
has "$OUT" "clipboard: tmux" "tmux clipboard"
has "$(cat "$TMP/tmux.args")" "load-buffer -w -" "tmux load-buffer -w"
[ "$(tail -n 1 <<<"$OUT")" = "countdown: done" ] || fail "last line must be 'countdown: done' so agents know the wait finished: $OUT"
cmp -s "$TMP/prompt.txt" "$TMP/tmux.in" || fail "prompt must reach tmux verbatim"

# 2. tmux older than 3.2 (no -w): falls back to plain load-buffer, reported as tmux-buffer (not the system clipboard)
stub tmux 'case "$*" in *-w*) exit 1 ;; esac'
TMUX=/tmp/fake,1,0 VIX_VIXIFY_DELAY=0 run_cd
has "$OUT" "clipboard: tmux-buffer" "tmux fallback must not claim the system clipboard"
[ "$(cat "$TMP/tmux.args")" = "load-buffer -" ] || fail "fallback must call plain load-buffer: $(cat "$TMP/tmux.args")"
# 2b. Inside tmux on a desktop: also copy natively (terminals like VTE ignore tmux's OSC 52)
stub tmux
stub xclip
TMUX=/tmp/fake,1,0 DISPLAY=:0 VIX_VIXIFY_DELAY=0 run_cd
has "$OUT" "clipboard: tmux,xclip" "tmux plus native clipboard"
cmp -s "$TMP/prompt.txt" "$TMP/xclip.in" || fail "prompt must reach xclip verbatim inside tmux too"
rm -f "$STUBS/tmux" "$STUBS/xclip"

# 3. Outside tmux with X11: xclip clipboard selection
stub xclip
DISPLAY=:0 VIX_VIXIFY_DELAY=0 run_cd
has "$OUT" "clipboard: xclip" "xclip clipboard"
[ "$(cat "$TMP/xclip.args")" = "-selection clipboard" ] || fail "xclip args: $(cat "$TMP/xclip.args")"
cmp -s "$TMP/prompt.txt" "$TMP/xclip.in" || fail "prompt must reach xclip verbatim"
rm -f "$STUBS/xclip"

# 4. Headless, no clipboard tool: still succeeds
VIX_VIXIFY_DELAY=0 run_cd
[ "$RC" -eq 0 ] || fail "no clipboard must not fail: $OUT"
has "$OUT" "clipboard: unavailable" "no clipboard"

# 5. Countdown length: --wait, env, config.env precedence; default 20
start="$(date +%s)"; run_cd --wait 1; end="$(date +%s)"
has "$OUT" "countdown: 1s" "--wait 1"
[ $((end - start)) -ge 1 ] || fail "--wait 1 must sleep at least 1s"
printf 'VIX_VIXIFY_DELAY=0\n' > "$HOME/.config/vix/config.env"
run_cd; has "$OUT" "countdown: 0s" "config.env delay"
VIX_VIXIFY_DELAY=1 run_cd; has "$OUT" "countdown: 1s" "env beats config.env"
VIX_VIXIFY_DELAY=5 run_cd --wait 0; has "$OUT" "countdown: 0s" "--wait beats env"
rm "$HOME/.config/vix/config.env"
stub sleep   # record the default instead of waiting 20s (no GNU timeout on macOS)
run_cd; has "$OUT" "countdown: 20s" "default countdown"
[ "$(cat "$TMP/sleep.args")" = "20" ] || fail "default must sleep 20, got: $(cat "$TMP/sleep.args")"
rm -f "$STUBS/sleep"

# 6. Invalid input fails closed with exit 2
for args in "--wait abc" "--wait -1" "--wait" "--bogus"; do
    # shellcheck disable=SC2086
    run_cd $args
    [ "$RC" -eq 2 ] || fail "countdown.sh $args must exit 2 (got $RC): $OUT"
done
VIX_VIXIFY_DELAY=x run_cd
[ "$RC" -eq 2 ] || fail "invalid VIX_VIXIFY_DELAY must exit 2 (got $RC)"
has "$OUT" "invalid" "invalid delay message"
RC=0; OUT="$(PATH="$STUBS:$BASE" "$CD" --wait 0 < /dev/null 2>&1)" || RC=$?
[ "$RC" -eq 2 ] || fail "empty prompt must exit 2 (got $RC)"

# 7. SKILL.md contract: user-invoked only, heredoc-safe helper call, hands off to the renamed skills
SKILL="$REPO_DIR/skills/shared/vixify/SKILL.md"
[ -f "$SKILL" ] || fail "skills/shared/vixify/SKILL.md must exist"
body="$(cat "$SKILL")"
fm="$(awk 'NR==1 && /^---$/ {f=1; next} f && /^---$/ {exit} f' "$SKILL")"
grep -qx 'name: vixify' <<<"$fm" || fail "frontmatter must have name: vixify"
grep -qx 'disable-model-invocation: true' <<<"$fm" || fail "/vixify must be user-invoked only"
# Claude Code: pre-approve only the helper, or the permission prompt stalls the countdown (headless -p denies it outright)
# (both forms: with no args the heredoc is not an argument, so 'countdown.sh *' alone does not match)
grep -qx '  - Bash(\*/vixify/countdown.sh)' <<<"$fm" || fail "frontmatter must pre-approve bare countdown.sh"
grep -qx '  - Bash(\*/vixify/countdown.sh \*)' <<<"$fm" || fail "frontmatter must pre-approve countdown.sh with args"
[ "$(grep -c 'Bash(' <<<"$fm")" -eq 2 ] || fail "frontmatter must pre-approve nothing but countdown.sh"
for want in "countdown.sh" "<<'VIXIFY_EOF'" "/vix-workflow" "/vix-verify" "fleet-dispatch" "--wait" "countdown: done" "timeout" "tmux-buffer" "VIXIFY_EOF_2"; do
    has "$body" "$want" "SKILL.md must mention $want"
done
if grep -qE '`/vix`|vix skill' "$SKILL"; then fail "SKILL.md must not refer to a vix skill (vix is the CLI only)"; fi

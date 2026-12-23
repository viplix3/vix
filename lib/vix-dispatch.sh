#!/usr/bin/env bash
# Launch one worktree-isolated worker for the /vix workflow, with the profile guardrail,
# parent linking and worker contract enforced here instead of left to the prompt.
set -euo pipefail

unset CDPATH
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./vix-common.sh
source "${SCRIPT_DIR}/vix-common.sh"
VIX="${VIX_BIN:-$SCRIPT_DIR/../bin/vix}"
PLAN="$SCRIPT_DIR/vix-plan.sh"
CONTRACT='You are a dispatched worker; do not run /vix or spawn sub-workers. Follow strict TDD (Red -> Green -> Refactor) and return an Empirical Proof Block.'

vix_load_config

usage() {
    cat <<'EOF'
Usage: vix-dispatch.sh <claude|agy|antigravity|codex> -w <branch> -t <title>
                       (-m <msg> | --message-file <file>) [options]

Launch a background worker in its own git worktree on a new branch.

Options:
  -w <branch>            New branch (and worktree) for the worker
  -t <title>             Session title
  -m <msg>               Task for the worker
  --message-file <file>  Read the task from a file
  -p <profile>           Account profile (in $VIX_AUTO_PROFILE_DIR: auto-selects $VIX_AUTO_PROFILE if configured)
  -g <group>             Session group
  --allow-personal       Permit `-p personal` inside the auto-profile directory
  --allow-default        agy/codex: permit default login inside $VIX_AUTO_PROFILE_DIR (always needed for agy there)
  --no-parent            Do not nest the worker under the current session
  --step <id>            Track this vix-plan step
  --brief <text>         Brief recorded with --step
  --wait                 Wait for the worker to go idle, then print its output
  --poll <sec>           Seconds between --wait checks (default: 2)
  --dry-run              Print the launch command without running it
  -h, --help             Show this help
EOF
}

die() { echo "Error: $*" >&2; exit 1; }

tool="" branch="" title="" msg="" msg_file="" profile="" group="" brief="" step=""
wait_done=0 poll=2 allow_personal=0 allow_default=0 no_parent=0 dry_run=0

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    claude|agy|antigravity|codex) tool="$1"; shift ;;
    *) die "first argument must be a tool (claude, agy, antigravity or codex), got '${1:-}'." ;;
esac

while [ "$#" -gt 0 ]; do
    case "$1" in
        -w|-t|-m|--message-file|-p|-g|--brief|--step|--poll)
            [ -n "${2:-}" ] || die "$1 requires a value."
            case "$1" in
                -w) branch="$2" ;;
                -t) title="$2" ;;
                -m) msg="$2" ;;
                --message-file) msg_file="$2" ;;
                -p) profile="$2" ;;
                -g) group="$2" ;;
                --brief) brief="$2" ;;
                --step) step="$2" ;;
                --poll) poll="$2" ;;
            esac
            shift
            ;;
        --wait) wait_done=1 ;;
        --allow-personal) allow_personal=1 ;;
        --allow-default) allow_default=1 ;;
        --no-parent) no_parent=1 ;;
        --dry-run) dry_run=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
    shift
done

[ -n "$branch" ] || die "-w <branch> is required."
[ -n "$title" ] || die "-t <title> is required."
case "$branch" in -*) die "invalid branch name: '$branch'." ;; esac
git check-ref-format "refs/heads/$branch" || die "invalid branch name: '$branch'."
case "$title" in
    -*|*[[:cntrl:]]*) die "invalid title: '$title' (no leading '-' or control characters)." ;;
    *[![:space:]]*) ;;
    *) die "invalid title: it is blank." ;;
esac
case "$profile" in -*) die "invalid profile: '$profile'." ;; esac
case "$group" in -*) die "invalid group: '$group'." ;; esac
case "$step" in -*) die "invalid step: '$step'." ;; esac
[[ "$poll" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--poll must be a number of seconds, got '$poll'."

[ -z "$msg" ] || [ -z "$msg_file" ] || die "pass either -m or --message-file, not both."
if [ -n "$msg_file" ]; then
    [ -f "$msg_file" ] && [ -r "$msg_file" ] || die "cannot read message file: $msg_file"
    msg="$(cat "$msg_file")"
fi
case "$msg" in
    *[![:space:]]*) ;;
    *) die "a non-empty message is required (-m <msg> or --message-file <file>)." ;;
esac

if vix_in_auto_dir "$AUTO_DIR"; then
    auto="$(vix_resolved_auto_dir "$AUTO_DIR")"
    if [ "$profile" = personal ] && [ "$allow_personal" -eq 0 ]; then
        die "refusing the personal ${tool} profile inside $auto; use -p $AUTO_PROFILE, or --allow-personal to override."
    fi
    if [ -z "$profile" ]; then
        if [ "$tool" = claude ]; then
            profile="$AUTO_PROFILE"
        else
            norm_tool="$tool"
            [ "$norm_tool" = agy ] && norm_tool="antigravity"
            slot_rc=0
            vix_profile_slot_dir "$AUTO_PROFILE" "$norm_tool" >/dev/null || slot_rc=$?
            # agy ignores ANTIGRAVITY_DATA_DIR (the slot's only knob) and always uses ~/.gemini, so a slot cannot isolate it.
            if [ "$norm_tool" = antigravity ] && [ "$slot_rc" -eq 0 ]; then slot_rc=1; fi
            if [ "$slot_rc" -eq 0 ]; then
                profile="$AUTO_PROFILE"
            elif [ "$slot_rc" -eq 2 ]; then
                die "cannot inspect [profiles.${AUTO_PROFILE}.${norm_tool}] in ${CFG_BASE}/agent-deck/config.toml (invalid or unsupported TOML)."
            elif [ "$allow_default" -eq 0 ]; then
                allow_rc=0
                vix_tool_allows_default "$norm_tool" || allow_rc=$?
                if [ "$allow_rc" -eq 2 ]; then
                    exit 1
                elif [ "$allow_rc" -ne 0 ] && [ "$norm_tool" = antigravity ]; then
                    die "refusing default ${tool} login inside $auto: agy ignores agent-deck profile slots and always uses its default (~/.gemini) login (if that login is approved for work code, pass --allow-default or set VIX_ALLOW_DEFAULT_TOOLS=${tool})."
                elif [ "$allow_rc" -ne 0 ]; then
                    die "refusing default ${tool} profile inside $auto: [profiles.${AUTO_PROFILE}.${norm_tool}] is not configured (run 'vix account add ${AUTO_PROFILE} ${tool}', pass -p <profile>, or override with --allow-default / VIX_ALLOW_DEFAULT_TOOLS=${tool})."
                fi
            fi
        fi
    fi
fi

args=("$tool" --bg)
[ "$allow_default" -eq 1 ] && args+=(--allow-default)
[ -n "$profile" ] && args+=(-p "$profile")
[ -n "$group" ] && args+=(-g "$group")
if [ "$no_parent" -eq 1 ]; then
    # agent-deck links a parent by itself unless told not to.
    args+=(--no-parent)
else
    parent_id="${AGENTDECK_INSTANCE_ID:-}"
    [ -n "$parent_id" ] || parent_id="$(agent-deck session show --json 2>/dev/null | jq -r '.id // empty' || true)"
    [ -n "$parent_id" ] && args+=(--parent "$parent_id")
fi
args+=(--trust-folder --assert-done -w "$branch" -b -t "$title" -m "${CONTRACT}"$'\n\n'"${msg}")

if [ "$dry_run" -eq 1 ]; then
    printf '%q ' "$VIX" "${args[@]}"
    printf '\n'
    exit 0
fi

if [ -n "$step" ] && [ ! -x "$PLAN" ]; then
    echo "Warning: $PLAN not found; step $step is not tracked." >&2
    step=""
fi

# Record the step as failed (when tracked), then exit.
fail_step() {
    if [ -n "$step" ]; then
        "$PLAN" fail "$step" >&2 || echo "Warning: could not mark step $step as failed." >&2
    fi
    die "$*"
}

if [ -n "$step" ]; then
    plan_args=(start "$step" --agent "${tool}${profile:+/$profile}" --branch "$branch" --session "$title")
    [ -n "$brief" ] && plan_args+=(--brief "$brief")
    "$PLAN" "${plan_args[@]}" || die "vix-plan.sh could not start step $step; nothing was launched."
fi

if [ "$wait_done" -eq 0 ]; then
    "$VIX" "${args[@]}" || fail_step "launch of '$title' failed."
    exit 0
fi

# Capture session ID from the JSON launch receipt so --wait polls and reads output
# unambiguously even if another project shares the same worker title.
if ! launch_out="$("$VIX" "${args[@]}" --json)"; then
    [ -z "$launch_out" ] || printf '%s\n' "$launch_out" >&2
    fail_step "launch of '$title' failed."
fi
[ -z "$launch_out" ] || printf '%s\n' "$launch_out"
session_ref="$(jq -r '.session_id // .id // empty' <<<"$launch_out" 2>/dev/null || true)"
session_ref="${session_ref:-$title}"

while true; do
    status="$(agent-deck session show "$session_ref" --json | jq -er '.status')" \
        || fail_step "could not read the status of '$title' (${session_ref})."
    case "$status" in
        running|starting) sleep "$poll" ;;
        waiting|idle) break ;;
        *) fail_step "unexpected status of '$title' (${session_ref}): $status" ;;
    esac
done
output="$(agent-deck session output "$session_ref" --json)" || fail_step "could not read the output of '$title' (${session_ref})."
printf '%s\n' "$output"
# Waiting/idle alone does not prove completion; require the last non-blank line
# of the decoded output content to start with the explicit completion sentinel.
content="$(jq -er '.content | if type == "string" then . else error("non-string content") end' <<<"$output")" \
    || fail_step "could not parse output content of '$title'."
last_line="$(printf '%s\n' "$content" | tr -d '\r' | awk 'NF { line = $0 } END { print line }')"
case "$last_line" in
    "===AGENTDECK_DONE=== status=fail"|"===AGENTDECK_DONE=== status=fail "*) fail_step "worker '$title' reported status=fail." ;;
    "===AGENTDECK_DONE=== status=ok"|"===AGENTDECK_DONE=== status=ok "*) ;;
    *) fail_step "worker '$title' stopped without completion sentinel (===AGENTDECK_DONE=== status=ok)." ;;
esac
if [ -n "$step" ]; then
    "$PLAN" "done" "$step" || die "could not mark step $step as done."
fi

#!/usr/bin/env bash
# vix-plan: live plan board shared by every worktree of a repo. Run with --help for usage.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage:
  vix-plan.sh init <goal>
  vix-plan.sh add <title> [--id <id>] [--status pending|running|done|failed|skipped] [metadata]
  vix-plan.sh start <id> [metadata]
  vix-plan.sh done|fail|skip <id> [--brief <text>]
  vix-plan.sh show [--json]
  vix-plan.sh summary
  vix-plan.sh watch [--interval <sec>] [--until-done] [--once]
  vix-plan.sh clear

Metadata: --brief <text> --agent <label> --branch <branch> --session <name>
Plan file: $VIX_PLAN_FILE, or one per repo under ~/.local/state/vix/plans/
USAGE
}

die() { echo "Error: $*" >&2; exit 1; }

unset CDPATH
command -v jq >/dev/null 2>&1 || die "jq is required."

default_plan_file() {
    local common dir name sum
    if common="$(git rev-parse --git-common-dir 2>/dev/null)"; then
        dir="$(cd -P "$common" && pwd)"
    else
        dir="$(pwd -P)"
    fi
    name="$(basename "${dir%/.git}" | tr -c 'A-Za-z0-9._\n-' '_')"
    sum="$(printf '%s' "$dir" | cksum | cut -d ' ' -f 1)"
    printf '%s/vix/plans/%s-%s.json' "${XDG_STATE_HOME:-$HOME/.local/state}" "$name" "$sum"
}

PLAN_FILE="${VIX_PLAN_FILE:-$(default_plan_file)}"
PLAN_DIR="$(dirname "$PLAN_FILE")"
TMP_FILE=""
LOCK_FILE=""
RECLAIM_FILE=""
cleanup_plan() {
    [ -z "$TMP_FILE" ] || rm -f "$TMP_FILE"
    [ -z "$RECLAIM_FILE" ] || rm -f "$RECLAIM_FILE" 2>/dev/null || true
    [ -z "$LOCK_FILE" ] || rm -f "$LOCK_FILE" 2>/dev/null || true
}
trap cleanup_plan EXIT

lock_plan() {
    (umask 077 && mkdir -p "$PLAN_DIR")
    if command -v flock >/dev/null 2>&1; then
        exec 9>"${PLAN_DIR}/.plan.lock"
        flock 9
        return 0
    fi
    local lfile="${PLAN_DIR}/.plan.lock.pid"
    local reclaim="${PLAN_DIR}/.plan.reclaim.pid"
    local my_pid="${BASHPID:-$$}"
    local attempts=0 holder="" holder2="" rholder="" rholder2="" reclaimed=0
    # Use shell builtin noclobber (O_CREAT|O_EXCL) rather than external mkdir, which
    # avoids the Ubuntu 26.04 uutils mkdir race and writes the holder PID atomically.
    while ! (umask 077; set -C; printf '%s\n' "$my_pid" > "$lfile") 2>/dev/null; do
        if [ -f "$lfile" ]; then
            if (umask 077; set -C; printf '%s\n' "$my_pid" > "$reclaim") 2>/dev/null; then
                RECLAIM_FILE="$reclaim"
                reclaimed=0
                holder="$(tr -d '[:space:]' 2>/dev/null < "$lfile" || true)"
                if [[ "$holder" =~ ^[0-9]+$ ]] && ! kill -0 "$holder" 2>/dev/null; then
                    holder2="$(tr -d '[:space:]' 2>/dev/null < "$lfile" || true)"
                    if [ "$holder2" = "$holder" ] && rm -f "$lfile" 2>/dev/null; then
                        reclaimed=1
                    fi
                fi
                rm -f "$reclaim" 2>/dev/null || true
                RECLAIM_FILE=""
                [ "$reclaimed" -eq 0 ] || continue
            elif [ -f "$reclaim" ]; then
                # shortcut: stale-reclaim cleanup is best-effort check-then-rm (only reachable if a waiter crashes mid-reclaim without flock).
                rholder="$(tr -d '[:space:]' 2>/dev/null < "$reclaim" || true)"
                if [[ "$rholder" =~ ^[0-9]+$ ]] && ! kill -0 "$rholder" 2>/dev/null; then
                    rholder2="$(tr -d '[:space:]' 2>/dev/null < "$reclaim" || true)"
                    [ "$rholder2" = "$rholder" ] && rm -f "$reclaim" 2>/dev/null || true
                fi
            fi
        fi
        attempts=$((attempts + 1))
        if [ "$attempts" -ge 100 ]; then
            die "timed out waiting for plan lock ${lfile} (remove ${lfile} and ${reclaim} if no vix plan process is running)"
        fi
        sleep 0.05
    done
    LOCK_FILE="$lfile"
}

# write_plan <jq args...>: atomically replace the plan with jq's output (-e rejects empty output).
write_plan() {
    TMP_FILE="$(mktemp "${PLAN_DIR}/.plan.XXXXXX")"
    chmod 600 "$TMP_FILE"
    jq -e "$@" > "$TMP_FILE" || die "plan not updated: ${PLAN_FILE}"
    mv -f "$TMP_FILE" "$PLAN_FILE"
    TMP_FILE=""
}

update_plan() {
    lock_plan
    [ -f "$PLAN_FILE" ] || die "no active vix plan (run: init <goal>)"
    write_plan "$@" "$PLAN_FILE"
}

# parse_step <allowed flags> <args...>: sets TARGET (title or id) and PATCH (JSON of given flags).
TARGET=""
PATCH="{}"
parse_step() {
    local allowed=" $1 "
    shift
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --*)
                case "$allowed" in *" $1 "*) ;; *) die "unknown option for ${CMD}: $1" ;; esac
                [ "$#" -ge 2 ] || die "$1 requires a value"
                PATCH="$(jq -cn --argjson p "$PATCH" --arg k "${1#--}" --arg v "$2" '$p + {($k): $v}')"
                shift
                ;;
            *)
                [ -z "$TARGET" ] || die "unexpected argument: $1"
                TARGET="$1"
                ;;
        esac
        shift
    done
    [ -n "$TARGET" ] || die "${CMD} requires a step title or id"
}

# set_status <status> <allowed flags> <args...>
set_status() {
    local status="$1" allowed="$2"
    shift 2
    parse_step "$allowed" "$@"
    # shellcheck disable=SC2016
    update_plan --arg id "$TARGET" --arg status "$status" --argjson patch "$PATCH" '
        if any(.steps[]; .id == $id) then . else error("unknown step id: " + $id) end
        | (now | floor) as $now
        | (.steps[] | select(.id == $id)) |= (. + $patch + {status: $status}
            + if $status == "running" then {started_at: $now, finished_at: null}
              else {finished_at: $now} end)'
}

show_plan() {
    if [ ! -f "$PLAN_FILE" ]; then
        echo "(no active vix plan)"
        return 0
    fi
    # shellcheck disable=SC2016
    jq -er '
        def flat: gsub("[[:cntrl:]]+"; " ");
        def elapsed:
            if . < 60 then "\(.)s"
            elif . < 3600 then "\(. / 60 | floor)m \(. % 60)s"
            else "\(. / 3600 | floor)h \(. % 3600 / 60 | floor)m" end;
        def icon: {done: "✓", running: "●", pending: "○", failed: "✗", skipped: "-"}[.] // "?";
        (.steps | length) as $total
        | ([.steps[] | select(.status == "running")] | first) as $running
        | ($total > 0 and all(.steps[]; .status == "done" or .status == "skipped")) as $complete
        | any(.steps[]; .status == "pending" or .status == "running") as $active
        | (if $total > 0 and ($active | not)
           then ([.steps[].finished_at // 0] | max) else (now | floor) end) as $end
        | "*  \([.steps[] | select(.status == "done")] | length)/\($total) steps · "
          + (if $running then "Running: " + ($running.title | flat)
             elif $complete then "Complete" else "Idle" end)
          + " · " + ([$end - .created_at, 0] | max | elapsed),
          (.steps | to_entries[]
            | (if .key == 0 then "  ⎿  " else "     " end) as $lead
            | .value
            | ([.agent, .branch, .session] | map(select((. // "") != "") | flat) | join(" · ")) as $meta
            | $lead + (.status | icon) + " " + (.title | flat)
              + (if $meta != "" then "  [" + $meta + "]" else "" end),
              (if (.brief // "") != "" then "       " + (.brief | flat) else empty end))
        ' "$PLAN_FILE"
}

watch_plan() {
    local interval=2 once=0 until_done=0 active frame
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --interval)
                [ "$#" -ge 2 ] || die "--interval requires a value"
                interval="$2"
                shift
                ;;
            --until-done) until_done=1 ;;
            --once) once=1 ;;
            *) die "unknown option for watch: $1" ;;
        esac
        shift
    done
    if ! [[ "$interval" =~ ^[0-9]+(\.[0-9]+)?$ && "$interval" =~ [1-9] ]]; then
        die "--interval must be a positive number"
    fi
    while :; do
        # Read state before rendering, so the final state is always displayed.
        active=true
        if [ "$until_done" -eq 1 ]; then
            active=false
            if [ -f "$PLAN_FILE" ]; then
                active="$(jq 'any(.steps[]; .status == "pending" or .status == "running")' "$PLAN_FILE")"
            fi
        fi
        frame="$(show_plan)"
        if [ -t 1 ] && [ "$once" -eq 0 ]; then printf '\033[H\033[2J'; fi
        printf '%s\n' "$frame"
        [ "$once" -eq 0 ] && [ "$active" = true ] || return 0
        sleep "$interval"
    done
}

CMD="${1:-}"
[ "$#" -eq 0 ] || shift
case "$CMD" in
    init)
        [ "$#" -eq 1 ] && [ -n "$1" ] || die "usage: init <goal>"
        lock_plan
        # shellcheck disable=SC2016
        write_plan -n --arg goal "$1" '{goal: $goal, created_at: (now | floor), steps: []}'
        ;;
    add)
        parse_step "--id --brief --agent --branch --session --status" "$@"
        # shellcheck disable=SC2016
        update_plan --arg title "$TARGET" --argjson patch "$PATCH" '
            [.steps[].id] as $ids
            | ($ids | length + 1) as $n
            | (now | floor) as $now
            | ({id: "", title: $title, status: "pending", brief: "", agent: "", branch: "",
                session: "", started_at: null, finished_at: null} + $patch) as $step
            | (if $step.id != "" then $step.id
               else first(range($n; $n * 2) | tostring | select(. as $c | all($ids[]; . != $c))) end) as $id
            | if any($ids[]; . == $id) then error("duplicate step id: " + $id) else . end
            | .steps += [$step + {id: $id}
                + if $step.status == "pending" then {}
                  elif $step.status == "running" then {started_at: $now}
                  elif ["done", "failed", "skipped"] | any(.[]; . == $step.status) then {finished_at: $now}
                  else error("invalid status: " + $step.status) end]'
        ;;
    start)   set_status running "--brief --agent --branch --session" "$@" ;;
    done)    set_status "done" "--brief" "$@" ;;
    fail)    set_status failed "--brief" "$@" ;;
    skip)    set_status skipped "--brief" "$@" ;;
    show)
        case "$#:${1:-}" in
            0:) show_plan ;;
            1:--json)
                if [ -f "$PLAN_FILE" ]; then jq -e . "$PLAN_FILE"; else show_plan; fi
                ;;
            *) die "usage: show [--json]" ;;
        esac
        ;;
    summary)
        [ -f "$PLAN_FILE" ] || exit 0
        jq -r 'select(.steps | length > 0)
            | "\([.steps[] | select(.status == "done")] | length)/\(.steps | length): "
              + (([.steps[] | select(.status == "running")] | first | .title) // .goal
                 | gsub("[[:cntrl:]]+"; " "))' "$PLAN_FILE"
        ;;
    watch)   watch_plan "$@" ;;
    clear)
        [ -f "$PLAN_FILE" ] || exit 0
        lock_plan
        rm -f "$PLAN_FILE"
        ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 1 ;;
esac

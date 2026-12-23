#!/usr/bin/env bash
# vix-review: read-only cross-model /vix-verify runner. Exits 0 only on an explicit VERDICT: PASS.
set -euo pipefail

unset CDPATH
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./vix-common.sh
source "${SCRIPT_DIR}/vix-common.sh"
vix_load_config
PLAN_BIN="${SCRIPT_DIR}/vix-plan.sh"

usage() {
    cat <<'USAGE'
Usage: vix-review.sh [options]

  --by claude|agy   Verifier CLI (default: the opposite of the calling agent, else claude)
  --base <ref>      Compare against the merge base with <ref> (default: the main branch)
  --work            Force work-profile isolation (automatic under $VIX_AUTO_PROFILE_DIR)
  --allow-default   Allow agy default data dir in work repos when no work slot is configured
  --step <id>       Track the review as a vix-plan step
  --note <text>     Extra context for the verifier
  --dry-run         Print the resolved verifier without calling it
  -h, --help        Show this help

Settings (~/.config/vix/config.env):
  VIX_AGY_WORK_DATA_DIR    Override ANTIGRAVITY_DATA_DIR for work agy reviews
  VIX_ALLOW_DEFAULT_TOOLS  Allow default login in work repos (e.g. agy)
USAGE
}

die() { echo "Error: $*" >&2; exit 1; }

by="" base="" step="" note="" work=0 allow_default=0 dry_run=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --by|--base|--step|--note)
            [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 requires a value"
            case "$1" in
                --by) by="$2" ;;
                --base) base="$2" ;;
                --step) step="$2" ;;
                --note) note="$2" ;;
            esac
            shift
            ;;
        --work) work=1 ;;
        --allow-default) allow_default=1 ;;
        --dry-run) dry_run=1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
    shift
done
command -v jq >/dev/null 2>&1 || die "jq is required."

if [ -z "$by" ]; then
    if [ "${ANTIGRAVITY_AGENT:-0}" = 1 ]; then by=claude
    elif [ "${CLAUDECODE:-0}" = 1 ]; then by=agy
    else by=claude
    fi
fi

here="$(pwd -P)"
root="$here" git_dir=""
if top="$(git rev-parse --show-toplevel 2>/dev/null)" && [ -n "$top" ]; then
    root="$(cd -P "$top" && pwd)"
    git_dir="$(cd -P "$(git rev-parse --git-dir)" && pwd)"
fi

if vix_in_auto_dir "$AUTO_DIR"; then
    work=1
fi

case "$by" in
    claude)
        if [ "$work" -eq 1 ]; then
            bin="${VIX_CLAUDE_WORK_BIN:-claude-work}"
            [ "$(basename "$bin")" != claude-personal ] || die "refusing claude-personal for a work repo"
        else
            bin="${VIX_CLAUDE_PERSONAL_BIN:-claude-personal}"
        fi
        flags=(--permission-mode plan --output-format json)
        # An inherited config dir would override the profile chosen above.
        unset CLAUDE_CONFIG_DIR CLAUDE_SECURESTORAGE_CONFIG_DIR
        ;;
    agy)
        bin="${VIX_AGY_BIN:-agy}"
        flags=(--mode plan --output-format json)
        # An inherited data dir could cross personal/work profile boundaries.
        unset ANTIGRAVITY_DATA_DIR
        if [ "$work" -eq 1 ]; then
            if [ -n "${VIX_AGY_WORK_DATA_DIR:-}" ]; then
                export ANTIGRAVITY_DATA_DIR
                ANTIGRAVITY_DATA_DIR="$(vix_expand_tilde "$VIX_AGY_WORK_DATA_DIR")"
            else
                slot_rc=0
                agy_work_dir="$(vix_profile_slot_dir "$AUTO_PROFILE" antigravity)" || slot_rc=$?
                if [ "$slot_rc" -eq 0 ]; then
                    export ANTIGRAVITY_DATA_DIR="$agy_work_dir"
                elif [ "$slot_rc" -eq 2 ]; then
                    die "cannot resolve [profiles.${AUTO_PROFILE}.antigravity].data_dir in ${CFG_BASE}/agent-deck/config.toml (invalid or unsupported TOML)"
                elif [ "$allow_default" -eq 0 ]; then
                    allow_rc=0
                    vix_tool_allows_default agy || allow_rc=$?
                    if [ "$allow_rc" -eq 2 ]; then
                        exit 1
                    elif [ "$allow_rc" -ne 0 ]; then
                        die "refusing default agy profile for a work repo: neither VIX_AGY_WORK_DATA_DIR nor [profiles.${AUTO_PROFILE}.antigravity].data_dir is configured (run 'vix account add ${AUTO_PROFILE} agy', set VIX_AGY_WORK_DATA_DIR, or pass --allow-default / VIX_ALLOW_DEFAULT_TOOLS=agy)"
                    fi
                fi
            fi
        fi
        ;;
    *) die "--by must be claude or agy (got: $by)" ;;
esac

head_sha="" base_sha="" dirty_before="" diff_stat="(not a git repository)" untracked=""
if [ -n "$git_dir" ]; then
    head_sha="$(git rev-parse --verify --quiet 'HEAD^{commit}')" || die "no commits to review"
    dirty_before="$(git -C "$root" status --porcelain)"
    if [ -z "$base" ]; then
        base=HEAD
        for ref in origin/HEAD origin/main main origin/master master; do
            if git rev-parse --verify --quiet "${ref}^{commit}" >/dev/null; then
                base="$ref"
                break
            fi
        done
    fi
    base_sha="$(git rev-parse --verify --quiet "${base}^{commit}")" || die "unknown base ref: $base"
    base_sha="$(git merge-base "$base_sha" HEAD || printf '%s' "$base_sha")"
    # Capped: Linux limits one argv string to 128 KiB. Diffing the work tree covers uncommitted edits.
    diff_stat="$(git -C "$root" diff --no-color --stat=160 --stat-count=200 "$base_sha" --)"
    untracked="$(git -C "$root" ls-files --others --exclude-standard \
        | awk 'NR <= 200 { print } END { if (NR > 200) print "... (" NR - 200 " more)" }')"
elif [ -n "$base" ]; then
    die "--base needs a git repository"
fi

if [ "$dry_run" -eq 1 ]; then
    echo "Verifier: ${by} (${bin})"
    echo "Flags: -p <prompt> ${flags[*]}"
    if [ "$by" = agy ]; then echo "Data dir: ${ANTIGRAVITY_DATA_DIR:-default}"; fi
    if [ "$work" -eq 1 ]; then echo "Work repo: yes"; else echo "Work repo: no"; fi
    echo "Repo: ${root}"
    echo "Base: ${base:-none}${base_sha:+ (${base_sha})}"
    exit 0
fi

prompt="Act as an independent, skeptical, strictly read-only /vix-verify verifier. Never edit files.

Repository: ${root}
Base: ${base:-none}${base_sha:+ (merge base ${base_sha}, HEAD ${head_sha})}

Changes since base, including uncommitted edits (git diff --stat):
${diff_stat:-(none)}

Untracked files:
${untracked:-(none)}
${note:+
Note from the requester:
${note}
}
Inspect the actual changes (git diff ${base_sha}) and the connected code, not only this summary. Audit:
1. Scope and diff hygiene: no unrelated edits, debug leftovers, secrets, or private names.
2. Tests cover happy paths and failure cases, and would fail without the change.
3. Empirical proof: flag any unverified claim.
4. Correctness, Linux and macOS portability, and fail-closed guards.
5. Strike-2: repeats of mistakes tracked in checks/repeat-mistakes.md are BLOCKER.

Use zero em-dashes (U+2014). The first line of your reply must be exactly one of these, with no markdown:
VERDICT: PASS
VERDICT: CHANGES_REQUIRED
PASS requires zero BLOCKER and zero unresolved MAJOR findings. Then write:

### Findings
- [BLOCKER|MAJOR|MINOR] \`path/to/file:line\`: <concrete failure mode> -> <minimal fix>
(or \"None.\")

### Verification Audited
- Commands / checks confirmed: <list>
- Gaps / unverified paths: <list>"

command -v "$bin" >/dev/null 2>&1 || die "verifier not found: $bin"

passed=0
if [ -n "$step" ]; then
    [ -x "$PLAN_BIN" ] || die "--step needs an executable ${PLAN_BIN}"
    "$PLAN_BIN" start "$step"
    # On EXIT so that errors and interrupts also close the step.
    finish_step() {
        local result=fail
        [ "$passed" -eq 0 ] || result="done"
        "$PLAN_BIN" "$result" "$step" || echo "Warning: could not mark step ${step} as ${result}" >&2
    }
    trap finish_step EXIT
fi

rc=0
raw="$("$bin" -p "$prompt" "${flags[@]}" </dev/null)" || rc=$?
if [ "$rc" -ne 0 ]; then
    [ -z "$raw" ] || printf '%s\n' "$raw" >&2
    die "${bin} exited with status ${rc}"
fi

# Claude with verbose settings prints an array of events; its last result event has the answer.
if ! reply="$(jq -ces '
    if length == 1 then .[0] else error("expected one JSON document") end
    | if type == "array" then map(select(.type? == "result")) | last else . end
    | {body: (.result // .response), session: (.session_id // .conversation_id // "unknown"),
       denials: (.permission_denials // []),
       ok: ((.is_error // false) == false and (.status // "SUCCESS") == "SUCCESS")}
    | if (.body | type) == "string" then . else error("no result text") end' <<<"$raw")"; then
    printf '%s\n' "$raw" >&2
    die "${bin} returned unusable JSON"
fi
body="$(jq -r '.body' <<<"$reply" | tr -d '\r')"
session="$(jq -r '.session | tostring | gsub("[[:cntrl:]]"; "")' <<<"$reply")"

verdict=MISSING
first_line="$(printf '%s\n' "$body" | awk 'NF && !seen { print; seen = 1 }')"
if [ "$(jq -r '.ok' <<<"$reply")" != true ]; then
    verdict=ERROR
elif grep -qE '^[^[:alnum:]]*VERDICT:[^[:alnum:]]*CHANGES_REQUIRED' <<<"$body"; then
    verdict=CHANGES_REQUIRED
elif grep -qE '^VERDICT:[[:space:]]*PASS$' <<<"$first_line"; then
    verdict=PASS
fi

echo "Verifier: ${by} (${bin})"
echo "Verdict: ${verdict}"
echo "Session: ${session}"
echo "Permission denials: $(jq -c '.denials' <<<"$reply")"
printf '\n%s\n' "$body"

stamp="${git_dir}/vix-reviewed-sha"
if [ "$verdict" != PASS ]; then
    # A rejection revokes an earlier PASS; an inconclusive run does not.
    if [ -n "$git_dir" ] && [ "$verdict" = CHANGES_REQUIRED ]; then rm -f "$stamp"; fi
    exit 1
fi

if [ -n "$git_dir" ]; then
    dirty=0
    if [ -n "$dirty_before" ] || [ -n "$(git -C "$root" status --porcelain)" ]; then
        dirty=1
        echo "Warning: uncommitted changes were part of this review; the stamp only names ${head_sha}" >&2
    fi
    printf 'sha=%s\nverifier=%s\nsession=%s\ntimestamp=%s\ndirty=%s\n' \
        "$head_sha" "$by" "$session" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$dirty" > "$stamp"
fi
passed=1

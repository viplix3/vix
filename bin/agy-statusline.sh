#!/usr/bin/env bash
# vix:allow-non-strict (status bar degrades gracefully when fields are missing)
# Antigravity CLI (agy) status line: Powerline-style bar with cached 5h/7d quota.
# Layout: [ os ] [ cwd ] [ git-branch ] [ model ] [ effort ] [ ctx% ] [ 5h% ] [ 7d% ]
# Requires: jq, git, a Nerd Font.

input=$(cat)

ARROW=$(printf '\356\202\260')      # U+E0B0: powerline arrow
case "$(uname -s)" in
    Darwin) ICN_OS=$(printf '\357\205\271') ;; # U+F179: macOS Apple
    *)      ICN_OS=$(printf '\357\205\274') ;; # U+F17C: Linux Tux
esac
ICN_GIT=$(printf '\357\204\246')    # U+F126: nf-fa-code_fork
ICN_MODEL=$(printf '\357\213\233')  # U+F2DB: nf-fa-microchip
ICN_EFFORT=$(printf '\357\203\253') # U+F0EB: nf-fa-lightbulb_o
ICN_CTX=$(printf '\357\224\270')    # U+F538: nf-fa-memory
ICN_5H=$(printf '\357\211\222')     # U+F252: nf-fa-stopwatch
ICN_7D=$(printf '\357\201\263')     # U+F073: nf-fa-calendar

BG_OS=7;     FG_OS=232
BG_DIR=4;    FG_DIR=254
BG_GIT_CLEAN=2; BG_GIT_DIRTY=3; FG_GIT=0
BG_MODEL='2;66;133;244'; FG_MODEL=15
BG_EFFORT=141; FG_EFFORT=232
BG_OK=2;     FG_OK=0
BG_WARN=208; FG_WARN=232
BG_HOT=1;    FG_HOT=15

RESET='\033[0m'
BOLD='\033[1m'

seg() {
    bg="$1"; fg="$2"; next_bg="$3"; content="$4"
    case "$bg" in *\;*) bg_p="$bg" ;; *) bg_p="5;$bg" ;; esac
    case "$fg" in *\;*) fg_p="$fg" ;; *) fg_p="5;$fg" ;; esac
    printf '\033[48;%sm\033[38;%sm %s \033[0m' "$bg_p" "$fg_p" "$content"
    if [ -n "$next_bg" ]; then
        case "$next_bg" in *\;*) nb_p="$next_bg" ;; *) nb_p="5;$next_bg" ;; esac
        printf '\033[48;%sm\033[38;%sm%s\033[0m' "$nb_p" "$bg_p" "$ARROW"
    else
        printf '\033[38;%sm%s\033[0m' "$bg_p" "$ARROW"
    fi
}

pct_color() {
    p="$1"; bg_var="$2"; fg_var="$3"
    if   [ "$p" -ge 70 ]; then eval "$bg_var=$BG_HOT;  $fg_var=$FG_HOT"
    elif [ "$p" -ge 50 ]; then eval "$bg_var=$BG_WARN; $fg_var=$FG_WARN"
    else                        eval "$bg_var=$BG_OK;   $fg_var=$FG_OK"
    fi
}

file_mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

cwd=$(printf '%s' "$input"      | jq -r '.cwd // .workspace.current_dir // ""')
model=$(printf '%s' "$input"    | jq -r '.model.display_name // .model.id // ""')
effort=$(printf '%s' "$input"   | jq -r '.model.effort // empty')
used_pct=$(printf '%s' "$input" | jq -r '.context_window.used_percentage // empty')

model=$(printf '%s' "$model" | sed -E 's/[[:space:]]*\([^)]*\)[[:space:]]*$//')
short_cwd=$(printf '%s' "$cwd" | sed "s|^$HOME|~|")

branch=""
bg_git=$BG_GIT_CLEAN
if [ -n "$cwd" ] && git -C "$cwd" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    branch=$(git -C "$cwd" --no-optional-locks symbolic-ref --short HEAD 2>/dev/null \
             || git -C "$cwd" --no-optional-locks rev-parse --short HEAD 2>/dev/null)
    porcelain=$(git -C "$cwd" --no-optional-locks status --porcelain 2>/dev/null)
    if [ -n "$porcelain" ] && printf '%s\n' "$porcelain" | grep -qvE '^\?\?'; then
        bg_git=$BG_GIT_DIRTY
    fi
fi

bg_ctx="" fg_ctx="" bg_5h="" fg_5h="" bg_7d="" fg_7d=""
if [ -n "$used_pct" ]; then
    pct_int=$(printf '%.0f' "$used_pct")
    pct_color "$pct_int" bg_ctx fg_ctx
fi

# shortcut: 60s background cache of `agy usage --json`; remove once agy pipes quota on stdin.
cache_dir="${XDG_RUNTIME_DIR:-/tmp}"
cache_file="$cache_dir/agy-usage-cache-${USER:-$(id -u)}.json"
lock_dir="$cache_dir/agy-usage-cache-${USER:-$(id -u)}.lock"
now=$(date +%s)
mtime=0
[ -f "$cache_file" ] && mtime=$(file_mtime "$cache_file")
if [ $((now - mtime)) -ge 60 ]; then
    if [ -d "$lock_dir" ] && [ $((now - $(file_mtime "$lock_dir"))) -ge 120 ]; then
        rmdir "$lock_dir" 2>/dev/null || true
    fi
    if mkdir "$lock_dir" 2>/dev/null; then
        (
            trap 'rmdir "$lock_dir" 2>/dev/null || true' EXIT
            agy_bin=$(command -v agy || echo "$HOME/.local/bin/agy")
            tmp="${cache_file}.tmp.$$"
            if "$agy_bin" usage --json > "$tmp" 2>/dev/null && jq -e '.command.data.groups' "$tmp" >/dev/null 2>&1; then
                mv -f "$tmp" "$cache_file"
            else
                rm -f "$tmp"
            fi
        ) </dev/null >/dev/null 2>&1 &
    fi
fi

rl_5h=""
rl_7d=""
if [ -r "$cache_file" ]; then
    case "$model" in
        *Claude*|*GPT*|*claude*|*gpt*) group_name="Claude and GPT models" ;;
        *)                             group_name="Gemini Models" ;;
    esac
    rl_5h=$(jq -r --arg g "$group_name" '
        .command.data.groups[]? | select(.name == $g)
        | .buckets[]? | select(.window == "5h") | .remaining_fraction
        | select(. != null) | (1 - .) * 100
    ' "$cache_file" 2>/dev/null | head -1)
    rl_7d=$(jq -r --arg g "$group_name" '
        .command.data.groups[]? | select(.name == $g)
        | .buckets[]? | select(.window == "weekly") | .remaining_fraction
        | select(. != null) | (1 - .) * 100
    ' "$cache_file" 2>/dev/null | head -1)
fi

if [ -n "$rl_5h" ]; then
    p5=$(printf '%.0f' "$rl_5h")
    pct_color "$p5" bg_5h fg_5h
fi
if [ -n "$rl_7d" ]; then
    p7=$(printf '%.0f' "$rl_7d")
    pct_color "$p7" bg_7d fg_7d
fi

nxt_7d=""
if [ -n "$rl_7d" ]; then nxt_5h=$bg_7d; else nxt_5h=""; fi
if   [ -n "$rl_5h" ]; then nxt_ctx=$bg_5h
elif [ -n "$rl_7d" ]; then nxt_ctx=$bg_7d
else                       nxt_ctx=""
fi
if   [ -n "$used_pct" ]; then nxt_effort=$bg_ctx
elif [ -n "$rl_5h" ];    then nxt_effort=$bg_5h
elif [ -n "$rl_7d" ];    then nxt_effort=$bg_7d
else                          nxt_effort=""
fi
if   [ -n "$effort" ];   then nxt_model=$BG_EFFORT
elif [ -n "$used_pct" ]; then nxt_model=$bg_ctx
elif [ -n "$rl_5h" ];    then nxt_model=$bg_5h
elif [ -n "$rl_7d" ];    then nxt_model=$bg_7d
else                          nxt_model=""
fi
if   [ -n "$model" ];    then nxt_git=$BG_MODEL
elif [ -n "$effort" ];   then nxt_git=$BG_EFFORT
elif [ -n "$used_pct" ]; then nxt_git=$bg_ctx
elif [ -n "$rl_5h" ];    then nxt_git=$bg_5h
elif [ -n "$rl_7d" ];    then nxt_git=$bg_7d
else                          nxt_git=""
fi

out=""
out="$out$(seg "$BG_OS" "$FG_OS" "$BG_DIR" "$ICN_OS")"

if [ -n "$branch" ]; then nxt_dir=$bg_git; else nxt_dir=$nxt_git; fi
out="$out$(seg "$BG_DIR" "$FG_DIR" "$nxt_dir" "$short_cwd")"

if [ -n "$branch" ]; then
    out="$out$(seg "$bg_git" "$FG_GIT" "$nxt_git" "${ICN_GIT} ${branch}")"
fi
if [ -n "$model" ]; then
    out="$out$(seg "$BG_MODEL" "$FG_MODEL" "$nxt_model" "${ICN_MODEL} ${model}")"
fi
if [ -n "$effort" ]; then
    out="$out$(seg "$BG_EFFORT" "$FG_EFFORT" "$nxt_effort" "${ICN_EFFORT} ${effort}")"
fi
if [ -n "$used_pct" ]; then
    out="$out$(seg "$bg_ctx" "$fg_ctx" "$nxt_ctx" "${ICN_CTX} ${pct_int}%")"
fi
if [ -n "$rl_5h" ]; then
    out="$out$(seg "$bg_5h" "$fg_5h" "$nxt_5h" "${ICN_5H} ${p5}%")"
fi
if [ -n "$rl_7d" ]; then
    out="$out$(seg "$bg_7d" "$fg_7d" "$nxt_7d" "${ICN_7D} ${p7}%")"
fi

plan_txt=""
if [ -d "${XDG_STATE_HOME:-$HOME/.local/state}/vix/plans" ] && command -v vix >/dev/null 2>&1; then
    plan_txt=$(cd "$cwd" 2>/dev/null && vix plan summary 2>/dev/null || true)
    if [ "${#plan_txt}" -gt 32 ]; then plan_txt="${plan_txt:0:29}..."; fi
fi
if [ -n "$plan_txt" ]; then
    out="${out} $(printf '\033[36m[%s]\033[0m' "$plan_txt")"
fi

printf '%b%s%b' "$BOLD" "$out" "$RESET"

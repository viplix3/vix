#!/usr/bin/env bash
# Claude Code PreToolUse hook for the Bash tool. Reads the tool call as JSON on
# stdin; exit 2 blocks it and shows stderr to the agent. Blocks:
#   1. `git push` naming main/master as a destination (VIX_ALLOW_MAIN_PUSH=1 allows)
#   2. the personal profile (claude-personal, vix <tool> -p personal, or
#      vix dispatch <tool> -p personal) inside the auto-profile directory
#      (VIX_ALLOW_PERSONAL_IN_WORK=1 allows)
#   3. `tmux kill-server` without an isolated non-default `-L`/`-S` socket
#      (VIX_ALLOW_TMUX_KILL_SERVER=1 allows)
# Overrides are read from this hook's own environment, so an agent cannot grant
# itself one by prefixing its command. VIX_SKIP_HOOKS=1 disables the guard.
#
# shortcut: a guard against mistakes, not a sandbox. It reads the command text
# only, so variables, aliases, scripts, `cd` into the directory, and a bare
# `git push` on main pass; hooks/pre-push sees the real refs and covers pushes.
set -euo pipefail

# Claude Code only blocks on exit 2: turn every unexpected failure into one.
trap '[ "$?" -eq 0 ] || exit 2' EXIT

# Drain stdin before any exit, or the writer can hit EPIPE.
input="$(cat)"
[ "${VIX_SKIP_HOOKS:-}" != 1 ] || exit 0
[ -n "${input//[[:space:]]/}" ] || exit 0
if ! cmd="$(printf '%s' "$input" | jq -r 'select(.tool_name == "Bash") | .tool_input.command // empty')"; then
    echo "Blocked by vix tool-guard: could not parse the tool call (invalid JSON, or jq is missing)." >&2
    exit 2
fi
prefilter="${cmd//\\$'\n'/}"
case "$prefilter" in
    *push*|*personal*|*kill-ser*) ;;
    *) exit 0 ;;
esac

# Split the command the way a shell would (quotes, substitutions, heredocs,
# redirections) and print "push" / "personal" / "tmux_kill" for each offending simple command.
# \047 is a single quote. State is indexed by d, the nesting depth: C = finished
# words, W = current word, H = have a word, K = skip next word (redirect target),
# NQ/QD/QT = pending heredocs (count, delimiter, strip tabs).
# Held in a variable because Bash 3.2 misparses quotes nested inside $(...).
# shellcheck disable=SC2016
SCAN='
function put(c) { W[d] = W[d] c; H[d] = 1 }
function endword() {
    if (H[d]) { if (K[d]) K[d] = 0; else C[d] = C[d] W[d] SEP }
    W[d] = ""; H[d] = 0
}
function endcmd(   words) {
    endword(); K[d] = 0
    words = C[d]; C[d] = ""
    if (words != "") check(words)
}
function single(ansi,   c) {
    put("")
    while (p <= n && (c = substr(s, p++, 1)) != "\047") {
        if (ansi && c == "\\") c = substr(s, p++, 1)
        put(c)
    }
}
# Consume a substitution starting at c; returns 0 if c does not start one.
function subst(c) {
    if (c == "`") parse("`")
    else if (c == "$" && substr(s, p, 1) == "(") { p++; parse(")") }
    else return 0
    put("$()")
    return 1
}
function dquote(   c) {
    put("")
    while (p <= n && (c = substr(s, p++, 1)) != "\"") {
        if (c == "\\") { c = substr(s, p++, 1); if (c != "\n") put(c) }
        else if (!subst(c)) put(c)
    }
}
function redirect(c,   delim, q, quoted) {
    if (W[d] ~ /^[0-9]+$/) { W[d] = ""; H[d] = 0 }
    endword()
    if (c == "<" && substr(s, p, 1) == "<" && substr(s, p + 1, 1) != "<") {
        p++
        NQ[d]++
        QT[d, NQ[d]] = (substr(s, p, 1) == "-")
        if (QT[d, NQ[d]]) p++
        while (substr(s, p, 1) ~ /[ \t]/) p++
        q = ""; quoted = 0
        while (p <= n) {
            c = substr(s, p, 1)
            if (q != "") {
                if (c == q) { q = ""; p++; continue }
                if (q == "\"" && c == "\\") { p++; if (p <= n) { delim = delim substr(s, p, 1); p++ }; continue }
                delim = delim c; p++
            } else {
                if (c ~ /[ \t\n;|&<>()]/) break
                if (c == "\047" || c == "\"") { q = c; quoted = 1; p++; continue }
                if (c == "\\") { quoted = 1; p++; if (p <= n) { delim = delim substr(s, p, 1); p++ }; continue }
                delim = delim c; p++
            }
        }
        QD[d, NQ[d]] = delim
        QQ[d, NQ[d]] = quoted
        return
    }
    while (p <= n && substr(s, p, 1) ~ /[<>&|]/) p++
    K[d] = (substr(s, p, 1) != "(")
}
# Scan an unquoted heredoc body for executable $(...) and `...` command substitutions
# without mutating outer word state W[d]/H[d]. First fold \<newline> line continuations
# (preserving escaped \\, \$, and \`), matching Bash heredoc expansion rules.
function scan_heredoc_subst(text,   folded, i, m, c, nextc, s0, p0, n0) {
    folded = ""
    i = 1; m = length(text)
    while (i <= m) {
        c = substr(text, i++, 1)
        if (c == "\\" && i <= m) {
            nextc = substr(text, i, 1)
            if (nextc == "\n") { i++; continue }
            if (nextc == "\\" || nextc == "$" || nextc == "`") {
                folded = folded c nextc
                i++
                continue
            }
        }
        folded = folded c
    }
    s0 = s; p0 = p; n0 = n
    s = folded; p = 1; n = length(s)
    while (p <= n) {
        c = substr(s, p++, 1)
        if (c == "\\") {
            nextc = substr(s, p, 1)
            if (nextc == "$" || nextc == "`" || nextc == "\\") p++
            continue
        }
        if (c == "`") parse("`")
        else if (c == "$" && substr(s, p, 1) == "(") { p++; parse(")") }
    }
    s = s0; p = p0; n = n0
}
function heredocs(   i, len, line, body) {
    for (i = 1; i <= NQ[d]; i++) {
        body = ""
        while (p <= n) {
            len = index(substr(s, p), "\n")
            if (!len) len = n - p + 2
            line = substr(s, p, len - 1)
            p += len
            if (QT[d, i]) sub(/^\t+/, "", line)
            if (line == QD[d, i]) break
            if (!QQ[d, i]) body = body line "\n"
        }
        if (!QQ[d, i] && body != "") scan_heredoc_subst(body)
    }
    NQ[d] = 0
}
function parse(term,   c) {
    d++
    C[d] = W[d] = ""
    H[d] = K[d] = NQ[d] = 0
    while (p <= n) {
        c = substr(s, p++, 1)
        if (c == term) break
        if (c == "\\") { c = substr(s, p++, 1); if (c != "\n") put(c) }
        else if (c == "\047") single(0)
        else if (c == "$" && substr(s, p, 1) == "\047") { p++; single(1) }
        else if (c == "\"") dquote()
        else if (c == "(") parse(")")
        else if (c ~ /[ \t\r]/) endword()
        else if (c == "#" && !H[d]) { while (p <= n && substr(s, p, 1) != "\n") p++ }
        else if (c == "\n") { endcmd(); heredocs() }
        else if (c == "<" || c == ">" || (c == "&" && substr(s, p, 1) == ">")) redirect(c)
        else if (c ~ /[;|&)]/) endcmd()
        else if (!subst(c)) put(c)
    }
    endcmd()
    d--
}
function reparse(text,   s0, p0, n0) {
    s0 = s; p0 = p; n0 = n
    s = text; p = 1; n = length(s)
    parse("")
    s = s0; p = p0; n = n0
}
function base(w) { sub(/^.*\//, "", w); return w }
function check(words,   a, k, i, j, w, rest, remote, dest, has_s, sock_s, has_l, sock_l, opt, ch, at_cmd, has_kill, safe, norm, tok, sep) {
    k = split(words, a, SEP) - 1
    # Skip assignments, shell keywords, and wrappers with their options.
    for (i = 1; i <= k; i++) {
        if (a[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/) continue
        w = base(a[i])
        if (w ~ /^([{]|!|if|then|elif|else|while|until|do)$/) continue
        if (w !~ /^(command|exec|env|sudo|nohup|nice|time|timeout)$/) break
        while (i < k && a[i + 1] ~ /^(-.*|[0-9.]+[smhd]?)$/) {
            i++
            if (w == "command" && a[i] ~ /^-[vV]/) return
            if (w == "env" && a[i] ~ /^(-u|-C|--unset|--chdir)$/) i++
            else if (w == "timeout" && a[i] ~ /^(-s|-k|--signal|--kill-after)$/) i++
            else if (w == "nice" && a[i] ~ /^(-n|--adjustment)$/) i++
            else if (w == "sudo" && a[i] ~ /^(-u|-g|-C|--user|--group)$/) i++
        }
    }
    if (i > k) return
    if (w == "eval") {
        rest = ""
        for (j = i + 1; j <= k; j++) rest = rest (rest == "" ? "" : " ") a[j]
        reparse(rest)
        return
    } else if (w ~ /^(ba|z|da|k)?sh$/) {
        while (++i < k) if (a[i] ~ /^-[a-z]*c$/) { reparse(a[i + 1]); return }
    } else if (w == "claude-personal") {
        print "personal"
    } else if (w == "vix" && a[i + 1] ~ /^(claude|agy|antigravity|codex)$/) {
        for (i += 2; i <= k; i++) {
            if (a[i] ~ /^(-p|--profile|--account)=personal$/) {
                print "personal"
            } else if (a[i] ~ /^(-p|--profile|--account)$/) {
                if (a[i + 1] == "personal") print "personal"
                i++
            } else if (a[i] ~ /^(-t|--title|-g|--group|--parent|-w|--worktree|-c|--cmd|-m|--message|--message-file|--model|--effort|--instructions-file|--resume-session|--hint|--tag|--ticket|--why|--mcp|--plugin|--channel|--location|--wrapper|--startup-query|--tmux-socket|--sandbox-image|--additional-path|--remote-path|--ssh|--extra-arg)$/) {
                i++
            }
        }
    } else if ((w == "vix" && a[i + 1] == "dispatch" && a[i + 2] ~ /^(claude|agy|antigravity|codex)$/) || (w == "vix-dispatch.sh" && a[i + 1] ~ /^(claude|agy|antigravity|codex)$/)) {
        i += (w == "vix" ? 3 : 2)
        for (; i <= k; i++) {
            if (a[i] ~ /^(-p|--profile|--account)=personal$/) {
                print "personal"
            } else if (a[i] ~ /^(-p|--profile|--account)$/) {
                if (a[i + 1] == "personal") print "personal"
                i++
            } else if (a[i] ~ /^(-w|-t|-m|--message-file|-g|--brief|--step|--poll)$/) {
                i++
            }
        }
    } else if (w == "git") {
        for (i++; i <= k && a[i] ~ /^-/; i++)
            if (a[i] ~ /^(-C|-c|--git-dir|--work-tree|--namespace)$/) i++
        if (a[i] != "push") return
        for (i++; i <= k; i++) {
            if (a[i] ~ /^--repo=/) { remote = 1; continue }
            if (a[i] == "--repo") { remote = 1; i++; continue }
            if (a[i] ~ /^(--all|--branches|--mirror)$/) { print "push"; continue }
            if (a[i] ~ /^(-o|--push-option|--receive-pack|--exec)$/) { i++; continue }
            if (a[i] ~ /^-/) continue
            if (!remote) { remote = 1; continue }
            dest = a[i]
            sub(/^[+]/, "", dest); sub(/^.*:/, "", dest); sub(/^(refs\/)?heads\//, "", dest)
            if (dest == "main" || dest == "master" || dest ~ /\*/) print "push"
        }
    } else if (w == "tmux") {
        has_s = 0; sock_s = ""; has_l = 0; sock_l = ""
        for (i++; i <= k && a[i] ~ /^-/; i++) {
            if (a[i] == "--") { i++; break }
            opt = a[i]
            for (j = 2; j <= length(opt); j++) {
                ch = substr(opt, j, 1)
                if (ch == "S") {
                    has_s = 1
                    if (j < length(opt)) { sock_s = substr(opt, j + 1) }
                    else if (i < k) { i++; sock_s = a[i] }
                    else { sock_s = "" }
                    break
                } else if (ch == "L") {
                    has_l = 1
                    if (j < length(opt)) { sock_l = substr(opt, j + 1) }
                    else if (i < k) { i++; sock_l = a[i] }
                    else { sock_l = "" }
                    break
                } else if (ch == "f" || ch == "T" || ch == "c") {
                    if (j == length(opt) && i < k) i++
                    break
                }
            }
        }
        at_cmd = 1; has_kill = 0
        for (; i <= k; i++) {
            tok = a[i]
            sep = (tok == ";" || (tok ~ /;$/ && tok !~ /\\;$/))
            if (sep && tok != ";") sub(/;$/, "", tok)
            if (at_cmd && tok ~ /^kill-ser(v(er?)?)?$/) { has_kill = 1; break }
            at_cmd = sep
        }
        if (has_kill) {
            safe = 0
            # In tmux, -S always takes precedence over -L (any -L is ignored).
            if (has_s) {
                norm = sock_s
                gsub(/\/+/, "/", norm)
                while (gsub(/\/\.\//, "/", norm) > 0) {}
                sub(/^(\.\/)+/, "", norm)
                if (norm != "" && norm != "default" && norm !~ /^(\/private)?\/tmp\/tmux-[0-9]+\/default$/ && norm !~ /(^|\/)\.\.(\/|$)/) safe = 1
            } else if (has_l) {
                norm = sock_l
                gsub(/\/+/, "/", norm)
                while (gsub(/\/\.\//, "/", norm) > 0) {}
                sub(/^(\.\/)+/, "", norm)
                sub(/^\//, "", norm)
                if (norm != "" && norm != "default" && norm !~ /(^|\/)\.\.(\/|$)/) safe = 1
            }
            if (!safe) print "tmux_kill"
        }
    }
}
BEGIN { SEP = "\001" }
{ s = s $0 "\n" }
END { p = 1; n = length(s); parse("") }
'
found="$(printf '%s\n' "$cmd" | LC_ALL=C awk "$SCAN")"

case "$found" in
    *push*)
        if [ "${VIX_ALLOW_MAIN_PUSH:-}" != 1 ]; then
            echo "Blocked by vix tool-guard: direct push to main/master. Push a feature branch and open a pull request." >&2
            exit 2
        fi
        ;;
esac

case "$found" in
    *tmux_kill*)
        if [ "${VIX_ALLOW_TMUX_KILL_SERVER:-}" != 1 ]; then
            echo "Blocked by vix tool-guard: 'tmux kill-server' without an isolated non-default -L/-S socket can kill the host tmux server (TMUX_TMPDIR is ignored when \$TMUX is set). Pass -S <isolated-socket> or -L <name>." >&2
            exit 2
        fi
        ;;
esac

case "$found" in
    *personal*) [ "${VIX_ALLOW_PERSONAL_IN_WORK:-}" != 1 ] || exit 0 ;;
    *) exit 0 ;;
esac

# Same lookup as bin/vix via lib/vix-common.sh, so all entry points agree.
unset CDPATH
_tg_src="${BASH_SOURCE[0]}"
while [ -L "$_tg_src" ]; do
    _tg_dir="$(cd -P "$(dirname "$_tg_src")" && pwd)"
    _tg_tgt="$(readlink "$_tg_src")"
    case "$_tg_tgt" in /*) _tg_src="$_tg_tgt" ;; *) _tg_src="${_tg_dir}/${_tg_tgt}" ;; esac
done
_tg_hook_dir="$(cd -P "$(dirname "$_tg_src")" && pwd)"
# shellcheck source=../lib/vix-common.sh
source "${_tg_hook_dir}/../lib/vix-common.sh"

vix_load_config
if vix_in_auto_dir "$AUTO_DIR"; then
    resolved_auto="$(vix_resolved_auto_dir "$AUTO_DIR")"
    echo "Blocked by vix tool-guard: the personal profile must not be used inside ${resolved_auto}. Use ${AUTO_PROFILE} (claude-work, or 'vix claude|codex -p ${AUTO_PROFILE}') instead; agy cannot be profile-isolated, so use it there only with the user's --allow-default opt-in." >&2
    exit 2
fi

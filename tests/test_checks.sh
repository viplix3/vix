#!/usr/bin/env bash
# TDD tests proving each deterministic rule in checks/rules/ catches real violations
# and passes clean fixtures.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

TMP="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP" 2>/dev/null || true; rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }

[ -x "$REPO_DIR/checks/run.sh" ] || fail "checks/run.sh must exist and be executable"

# 1. 01-strict-bash.sh catches shell scripts missing `set -euo pipefail`
RULE_STRICT="$REPO_DIR/checks/rules/01-strict-bash.sh"
[ -x "$RULE_STRICT" ] || fail "missing executable $RULE_STRICT"

BAD_STRICT="$TMP/bad-strict"
mkdir -p "$BAD_STRICT/bin"
cat > "$BAD_STRICT/bin/loose.sh" <<'EOF'
#!/usr/bin/env bash
echo "no strict mode"
EOF
if "$RULE_STRICT" "$BAD_STRICT" >/dev/null 2>&1; then
    fail "01-strict-bash.sh failed to reject script without set -euo pipefail"
fi

# 1b. Heredoc containing `set -euo pipefail` must NOT satisfy strict-mode prologue check
BAD_HEREDOC="$TMP/bad-heredoc"
mkdir -p "$BAD_HEREDOC/bin"
cat > "$BAD_HEREDOC/bin/heredoc.sh" <<'EOF'
#!/usr/bin/env bash
cat <<'INNER' >/dev/null
set -euo pipefail
INNER
EOF
if "$RULE_STRICT" "$BAD_HEREDOC" >/dev/null 2>&1; then
    fail "01-strict-bash.sh accepted set -euo pipefail inside a heredoc"
fi

GOOD_STRICT="$TMP/good-strict"
mkdir -p "$GOOD_STRICT/bin"
cat > "$GOOD_STRICT/bin/ok.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "strict"
EOF
cat > "$GOOD_STRICT/bin/bar.sh" <<'EOF'
#!/usr/bin/env bash
# vix:allow-non-strict (statusbar degrades gracefully)
echo "bar"
EOF
"$RULE_STRICT" "$GOOD_STRICT" >/dev/null || fail "01-strict-bash.sh rejected valid scripts"

# 2. 02-no-secrets.sh catches accidental private keys and GitHub/Anthropic tokens
RULE_SECRETS="$REPO_DIR/checks/rules/02-no-secrets.sh"
[ -x "$RULE_SECRETS" ] || fail "missing executable $RULE_SECRETS"

BAD_SEC="$TMP/bad-sec"
mkdir -p "$BAD_SEC"
printf '%s\n' "-----BEGIN OPENSSH"" PRIVATE KEY-----" > "$BAD_SEC/leak.txt"
if "$RULE_SECRETS" "$BAD_SEC" >/dev/null 2>&1; then
    fail "02-no-secrets.sh failed to catch private key header"
fi

BAD_TOK="$TMP/bad-tok"
mkdir -p "$BAD_TOK"
printf 'token=%s%s\n' "ghp_" "1234567890abcdef1234567890abcdef1234" > "$BAD_TOK/leak.txt"
if "$RULE_SECRETS" "$BAD_TOK" >/dev/null 2>&1; then
    fail "02-no-secrets.sh failed to catch GitHub token"
fi

# Unified secret patterns: Tailscale, Google API, GitLab, OpenAI project, Slack
for pair in \
    "tskey-|auth-1234567890abcdef" \
    "AIza|SyDummyApiKey1234567890123456789012" \
    "glpat-|1234567890abcdef1234" \
    "sk-proj-|1234567890abcdef1234567890" \
    "xoxb-|1234567890-abcdefghij"; do
    pfx="${pair%%|*}"
    rest="${pair#*|}"
    d="$TMP/bad-${pfx%-}"
    mkdir -p "$d"
    printf 'leak=%s%s\n' "$pfx" "$rest" > "$d/leak.txt"
    if "$RULE_SECRETS" "$d" >/dev/null 2>&1; then
        fail "02-no-secrets.sh failed to catch ${pfx}* secret"
    fi
done

GOOD_SEC="$TMP/good-sec"
mkdir -p "$GOOD_SEC"
printf 'safe config example\n' > "$GOOD_SEC/ok.txt"
"$RULE_SECRETS" "$GOOD_SEC" >/dev/null || fail "02-no-secrets.sh rejected clean fixture"

# 3. 03-repo-hygiene.sh catches broken CLAUDE.md symlink and malformed skill frontmatter
RULE_HYGIENE="$REPO_DIR/checks/rules/03-repo-hygiene.sh"
[ -x "$RULE_HYGIENE" ] || fail "missing executable $RULE_HYGIENE"

BAD_HYG="$TMP/bad-hyg"
mkdir -p "$BAD_HYG/rules" "$BAD_HYG/skills/shared/broken"
touch "$BAD_HYG/AGENTS.md" "$BAD_HYG/rules/AGENTS.md"
# Missing CLAUDE.md -> AGENTS.md symlink and missing frontmatter in SKILL.md
echo "# no frontmatter" > "$BAD_HYG/skills/shared/broken/SKILL.md"
if "$RULE_HYGIENE" "$BAD_HYG" >/dev/null 2>&1; then
    fail "03-repo-hygiene.sh failed to reject missing CLAUDE.md link / bad SKILL.md"
fi

GOOD_HYG="$TMP/good-hyg"
mkdir -p "$GOOD_HYG/rules" "$GOOD_HYG/skills/shared/okskill"
touch "$GOOD_HYG/AGENTS.md" "$GOOD_HYG/rules/AGENTS.md"
ln -s AGENTS.md "$GOOD_HYG/CLAUDE.md"
cat > "$GOOD_HYG/skills/shared/okskill/SKILL.md" <<'EOF'
---
name: okskill
description: Valid test skill.
---
# Ok
EOF
"$RULE_HYGIENE" "$GOOD_HYG" >/dev/null || fail "03-repo-hygiene.sh rejected valid repo fixture"

# 3b. Isolated negative fixtures for YAML skill metadata (valid repo structure otherwise)
BAD_YAML_NULL="$TMP/bad-yaml-null"
mkdir -p "$BAD_YAML_NULL/rules" "$BAD_YAML_NULL/skills/shared/nullmeta"
touch "$BAD_YAML_NULL/AGENTS.md" "$BAD_YAML_NULL/rules/AGENTS.md"
ln -s AGENTS.md "$BAD_YAML_NULL/CLAUDE.md"
cat > "$BAD_YAML_NULL/skills/shared/nullmeta/SKILL.md" <<'EOF'
---
name: # no value
description: # no value
---
# Null metadata
EOF
if "$RULE_HYGIENE" "$BAD_YAML_NULL" >/dev/null 2>&1; then
    fail "03-repo-hygiene.sh accepted comment-only null YAML metadata"
fi

BAD_YAML_SYNTAX="$TMP/bad-yaml-syntax"
mkdir -p "$BAD_YAML_SYNTAX/rules" "$BAD_YAML_SYNTAX/skills/shared/badmeta"
touch "$BAD_YAML_SYNTAX/AGENTS.md" "$BAD_YAML_SYNTAX/rules/AGENTS.md"
ln -s AGENTS.md "$BAD_YAML_SYNTAX/CLAUDE.md"
cat > "$BAD_YAML_SYNTAX/skills/shared/badmeta/SKILL.md" <<'EOF'
---
name: [unterminated
description: Valid description
---
# Malformed YAML
EOF
if "$RULE_HYGIENE" "$BAD_YAML_SYNTAX" >/dev/null 2>&1; then
    fail "03-repo-hygiene.sh accepted malformed YAML frontmatter"
fi

# 4. checks/run.sh must fail closed on bad bash syntax AND bad JSON even when NOT the last file
BAD_HARNESS="$TMP/bad-harness"
mkdir -p "$BAD_HARNESS/checks/rules" "$BAD_HARNESS/bin"
cp "$REPO_DIR/checks/run.sh" "$BAD_HARNESS/checks/run.sh"
chmod +x "$BAD_HARNESS/checks/run.sh"
cat > "$BAD_HARNESS/checks/rules/00-noop.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
exit 0
EOF
chmod +x "$BAD_HARNESS/checks/rules/00-noop.sh"
cat > "$BAD_HARNESS/bin/01-bad.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ 1 -eq 1 ]; then
  echo "unterminated if"
EOF
cat > "$BAD_HARNESS/bin/02-good.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "ok"
EOF
if "$BAD_HARNESS/checks/run.sh" --fast >/dev/null 2>&1; then
    fail "checks/run.sh failed open on broken bash syntax before a valid script"
fi

rm -f "$BAD_HARNESS/bin/01-bad.sh"
printf '{invalid json\n' > "$BAD_HARNESS/01-bad.json"
printf '{"ok": true}\n' > "$BAD_HARNESS/02-good.json"
if "$BAD_HARNESS/checks/run.sh" --fast >/dev/null 2>&1; then
    fail "checks/run.sh failed open on invalid JSON before a valid JSON file"
fi

rm -f "$BAD_HARNESS/01-bad.json"
"$BAD_HARNESS/checks/run.sh" --fast >/dev/null || fail "checks/run.sh rejected clean fixture"

# Without --fast, missing tests/run.sh must fail closed!
if "$BAD_HARNESS/checks/run.sh" >/dev/null 2>&1; then
    fail "checks/run.sh failed open when tests/run.sh was missing (without --fast)"
fi

# 5. 04-no-em-dash.sh catches Unicode em-dash (U+2014) in tracked, untracked, and non-git files
RULE_EMDASH="$REPO_DIR/checks/rules/04-no-em-dash.sh"
[ -x "$RULE_EMDASH" ] || fail "missing executable $RULE_EMDASH"
EM_DASH="$(printf '\342\200\224')"

# 5a. Non-git fixture with em-dash -> FAIL with file:line
BAD_EM="$TMP/bad-emdash"
mkdir -p "$BAD_EM/docs"
printf 'ok line\nalpha %s beta\n' "$EM_DASH" > "$BAD_EM/docs/note.md"
if em_out="$("$RULE_EMDASH" "$BAD_EM" 2>&1)"; then
    fail "04-no-em-dash.sh failed to reject em-dash in non-git fixture"
fi
[[ "$em_out" == *"docs/note.md:2"* ]] || fail "04-no-em-dash.sh output missing path:line: $em_out"

ln -s "$BAD_EM" "$TMP/bad-emdash-link"
if em_link="$("$RULE_EMDASH" "$TMP/bad-emdash-link" 2>&1)"; then
    fail "04-no-em-dash.sh failed to reject em-dash via symlinked root"
fi
[[ "$em_link" == *"docs/note.md:2"* ]] || fail "04-no-em-dash.sh symlinked root missing path:line: $em_link"

# 5b. Clean non-git fixture (ASCII hyphens, double hyphens, and binary NUL files: early & late NUL) -> PASS
GOOD_EM="$TMP/good-emdash"
mkdir -p "$GOOD_EM"
printf 'alpha - beta -- gamma\n' > "$GOOD_EM/ok.md"
printf 'bin\000%s\n' "$EM_DASH" > "$GOOD_EM/blob.bin"
{
    printf '%s\n' "$EM_DASH"
    dd if=/dev/zero bs=1024 count=1024 2>/dev/null | LC_ALL=C tr '\000' 'a'
    printf '\000'
} > "$GOOD_EM/late-nul.bin"
"$RULE_EMDASH" "$GOOD_EM" >/dev/null || fail "04-no-em-dash.sh rejected clean non-git fixture"

# 5c. Git repo fixture: catches tracked & unignored untracked files, skips gitignored files
GIT_EM="$TMP/git-emdash"
mkdir -p "$GIT_EM/.handoff"
git -C "$GIT_EM" init -q
printf '.handoff/\n' > "$GIT_EM/.gitignore"
printf 'clean readme - ok\n' > "$GIT_EM/README.md"
printf 'ignored %s note\n' "$EM_DASH" > "$GIT_EM/.handoff/local.md"
git -C "$GIT_EM" add .gitignore README.md
"$RULE_EMDASH" "$GIT_EM" >/dev/null || fail "04-no-em-dash.sh failed on gitignored em-dash"

printf 'untracked %s draft\n' "$EM_DASH" > "$GIT_EM/draft.md"
if "$RULE_EMDASH" "$GIT_EM" >/dev/null 2>&1; then
    fail "04-no-em-dash.sh failed to catch unignored untracked em-dash"
fi
rm -f "$GIT_EM/draft.md"

printf 'tracked %s leak\n' "$EM_DASH" > "$GIT_EM/README.md"
if "$RULE_EMDASH" "$GIT_EM" >/dev/null 2>&1; then
    fail "04-no-em-dash.sh failed to catch tracked em-dash"
fi
printf 'clean readme - ok\n' > "$GIT_EM/README.md"

# 5d. Git repo edge cases: deleted tracked file, symlink, and filename with space + colon
printf 'delete me\n' > "$GIT_EM/deleted.md"
git -C "$GIT_EM" add deleted.md
rm -f "$GIT_EM/deleted.md"
ln -s README.md "$GIT_EM/link.md"
"$RULE_EMDASH" "$GIT_EM" >/dev/null || fail "04-no-em-dash.sh failed with deleted tracked file or symlink"

printf 'line1\nline2 %s bad\n' "$EM_DASH" > "$GIT_EM/a b:c.md"
if em_colon="$("$RULE_EMDASH" "$GIT_EM" 2>&1)"; then
    fail "04-no-em-dash.sh failed to catch em-dash in filename with space and colon"
fi
[[ "$em_colon" == *"a b:c.md:2"* ]] || fail "04-no-em-dash.sh misparsed colon filename: $em_colon"
rm -f "$GIT_EM/a b:c.md"

# 5e. Newline-containing filenames alongside a clean namesake must still fail (both git & non-git)
NL_DIR="$TMP/nl-nongit"
mkdir -p "$NL_DIR"
printf 'clean\n' > "$NL_DIR/note.md"
printf 'bad %s hit\n' "$EM_DASH" > "$NL_DIR/"$'note.md\n'
if "$RULE_EMDASH" "$NL_DIR" >/dev/null 2>&1; then
    fail "04-no-em-dash.sh missed em-dash in newline-containing filename (non-git)"
fi

printf 'clean\n' > "$GIT_EM/note.md"
printf 'bad %s hit\n' "$EM_DASH" > "$GIT_EM/"$'note.md\n'
if "$RULE_EMDASH" "$GIT_EM" >/dev/null 2>&1; then
    fail "04-no-em-dash.sh missed em-dash in newline-containing filename (git)"
fi
rm -f "$GIT_EM/note.md" "$GIT_EM/"$'note.md\n'

# 5f. Corrupt .git/index must fail closed (never silently pass)
printf 'not-a-valid-git-index\n' > "$GIT_EM/.git/index"
if "$RULE_EMDASH" "$GIT_EM" >/dev/null 2>&1; then
    fail "04-no-em-dash.sh failed open when git ls-files errored on corrupt index"
fi

# 6. Extensionless hooks/* are checked by 01-strict-bash.sh and checks/run.sh, while .worktrees/ is pruned
HOOK_FIX="$TMP/hook-strict"
mkdir -p "$HOOK_FIX/hooks" "$HOOK_FIX/.worktrees/wt/bin"
cat > "$HOOK_FIX/hooks/pre-commit" <<'EOF'
#!/usr/bin/env bash
echo "missing strict mode"
EOF
if "$RULE_STRICT" "$HOOK_FIX" >/dev/null 2>&1; then
    fail "01-strict-bash.sh failed to reject extensionless hooks/pre-commit without strict mode"
fi
cat > "$HOOK_FIX/hooks/pre-commit" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "strict ok"
EOF
cat > "$HOOK_FIX/.worktrees/wt/bin/ignored.sh" <<'EOF'
#!/usr/bin/env bash
echo "no strict inside .worktrees"
EOF
"$RULE_STRICT" "$HOOK_FIX" >/dev/null || fail "01-strict-bash.sh did not prune .worktrees or rejected strict hook"

# Harness syntax check catches broken syntax in hooks/* and ignores .worktrees/*
HARNESS_FIX="$TMP/harness-hooks"
mkdir -p "$HARNESS_FIX/checks/rules" "$HARNESS_FIX/hooks" "$HARNESS_FIX/.worktrees/wt/bin"
cp "$REPO_DIR/checks/run.sh" "$HARNESS_FIX/checks/run.sh"
cat > "$HARNESS_FIX/checks/rules/00-noop.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
exit 0
EOF
chmod +x "$HARNESS_FIX/checks/run.sh" "$HARNESS_FIX/checks/rules/00-noop.sh"
cat > "$HARNESS_FIX/.worktrees/wt/bin/broken.sh" <<'EOF'
#!/usr/bin/env bash
if then fi
EOF
cat > "$HARNESS_FIX/hooks/pre-commit" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "ok"
EOF
"$HARNESS_FIX/checks/run.sh" --fast >/dev/null || fail "checks/run.sh did not prune broken script under .worktrees"
cat > "$HARNESS_FIX/hooks/pre-commit" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if then fi
EOF
if "$HARNESS_FIX/checks/run.sh" --fast >/dev/null 2>&1; then
    fail "checks/run.sh failed to catch syntax error in extensionless hooks/pre-commit"
fi

# 7. 05-single-secret-pattern.sh rejects duplicate secret regexes outside lib/vix-common.sh
RULE_SINGLE_SEC="$REPO_DIR/checks/rules/05-single-secret-pattern.sh"
[ -x "$RULE_SINGLE_SEC" ] || fail "missing executable $RULE_SINGLE_SEC"

GOOD_SS="$TMP/good-single-sec"
mkdir -p "$GOOD_SS/lib" "$GOOD_SS/hooks" "$GOOD_SS/tests"
cat > "$GOOD_SS/lib/vix-common.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
VIX_SECRET_PATTERN='BEGIN ([A-Z]+ )?PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{20,}'
EOF
cat > "$GOOD_SS/hooks/pre-commit" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "uses VIX_SECRET_PATTERN"
EOF
cat > "$GOOD_SS/tests/fixture.sh" <<'EOF'
#!/usr/bin/env bash
# tests may reference pattern fragments freely
PATTERN='gh[pousr]_[A-Za-z0-9]{20,}'
EOF
"$RULE_SINGLE_SEC" "$GOOD_SS" >/dev/null || fail "05-single-secret-pattern.sh rejected clean fixture"

# Plain prose mentioning a private key header must NOT trigger rule 05 false positive
printf 'Never commit a %s%s header.\n' 'BEGIN ' 'PRIVATE KEY' > "$GOOD_SS/README.md"
"$RULE_SINGLE_SEC" "$GOOD_SS" >/dev/null || fail "05-single-secret-pattern.sh false-positived on plain prose"

for frag in \
    'BEGIN ([A-Z]+ )?PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{20,}' \
    'AKIA[0-9A-Z]{16}|glpat-[A-Za-z0-9_-]{16,}' \
    'sk-(ant|proj)-[A-Za-z0-9_-]{20,}' \
    'AIza[0-9A-Za-z_-]{35}'; do
    BAD_SS="$TMP/bad-single-sec"
    rm -rf "$BAD_SS"
    cp -R "$GOOD_SS" "$BAD_SS"
    printf '#!/usr/bin/env bash\nset -euo pipefail\nSECRET_PATTERN='\''%s'\''\n' "$frag" > "$BAD_SS/hooks/pre-commit"
    if "$RULE_SINGLE_SEC" "$BAD_SS" >/dev/null 2>&1; then
        fail "05-single-secret-pattern.sh failed to catch duplicate secret fragment: $frag"
    fi
done

# Unreadable subdirectory must fail closed (never silently pass when find errors)
if [ "$(id -u)" -ne 0 ]; then
    UNREAD_SS="$TMP/unread-single-sec"
    cp -R "$GOOD_SS" "$UNREAD_SS"
    mkdir -p "$UNREAD_SS/locked"
    printf 'clean\n' > "$UNREAD_SS/locked/file.txt"
    chmod 000 "$UNREAD_SS/locked"
    if "$RULE_SINGLE_SEC" "$UNREAD_SS" >/dev/null 2>&1; then
        chmod 700 "$UNREAD_SS/locked"
        fail "05-single-secret-pattern.sh failed open on unreadable directory"
    fi
    chmod 700 "$UNREAD_SS/locked"
fi

# Inside a git repo, rule 05 skips gitignored files (e.g. .handoff/) while catching tracked and untracked files
GIT_SS="$TMP/git-single-sec"
mkdir -p "$GIT_SS/lib" "$GIT_SS/.handoff"
git -C "$GIT_SS" init -q
printf '.handoff/\n' > "$GIT_SS/.gitignore"
printf '#!/usr/bin/env bash\nset -euo pipefail\nVIX_SECRET_PATTERN='\''gh[pousr]_[A-Za-z0-9]{20,}'\''\n' > "$GIT_SS/lib/vix-common.sh"
printf 'handoff quoting gh[pousr]_\n' > "$GIT_SS/.handoff/current.md"
git -C "$GIT_SS" add .gitignore lib/vix-common.sh
"$RULE_SINGLE_SEC" "$GIT_SS" >/dev/null || fail "05-single-secret-pattern.sh should skip gitignored files like .handoff/"
printf 'PATTERN='\''gh[pousr]_'\''\n' > "$GIT_SS/untracked.sh"
if "$RULE_SINGLE_SEC" "$GIT_SS" >/dev/null 2>&1; then
    fail "05-single-secret-pattern.sh missed unignored untracked duplicate regex in git repo"
fi
rm -f "$GIT_SS/untracked.sh"

# In a git repo, unreadable tracked or untracked directories must fail closed (git ls-files only warns)
if [ "$(id -u)" -ne 0 ]; then
    "$RULE_SINGLE_SEC" "$GIT_SS" >/dev/null || fail "05-single-secret-pattern.sh rejected clean git fixture"
    for kind in tracked untracked; do
        mkdir -p "$GIT_SS/$kind"
        printf 'clean\n' > "$GIT_SS/$kind/file.txt"
        [ "$kind" = tracked ] && git -C "$GIT_SS" add "$kind/file.txt"
        chmod 000 "$GIT_SS/$kind"
        if "$RULE_SINGLE_SEC" "$GIT_SS" >/dev/null 2>&1; then
            chmod 700 "$GIT_SS/$kind"
            fail "05-single-secret-pattern.sh failed open on unreadable $kind directory in git repo"
        fi
        chmod 700 "$GIT_SS/$kind"
        git -C "$GIT_SS" rm -rq --cached --ignore-unmatch "$kind"
        rm -rf "${GIT_SS:?}/$kind"
    done
fi


# 8. 06-flock-via-vix-with-lock.sh: locking goes through vix_with_lock (it has the no-flock fallback)
RULE_FLOCK="$REPO_DIR/checks/rules/06-flock-via-vix-with-lock.sh"
[ -x "$RULE_FLOCK" ] || fail "missing executable $RULE_FLOCK"
GOOD_FL="$TMP/good-flock"
mkdir -p "$GOOD_FL/lib" "$GOOD_FL/bin" "$GOOD_FL/tests"
cat > "$GOOD_FL/lib/vix-common.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
vix_with_lock() { (flock 9 || exit 1; "$@") 9>"$1.lock"; }
EOF
cat > "$GOOD_FL/bin/tool" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# flock alone is not portable (stock macOS lacks it), so use vix_with_lock.
command -v flock >/dev/null 2>&1 || echo "no flock here"
log "error: neither flock nor python3 available"; echo 'flock 9 is only text here'
echo "okay" # flock is documented here
vix_with_lock "$HOME/.x" 50 0.1 true
(flock 9; true) 9>/tmp/remote.lock  # vix:allow-flock (remote sh cannot source vix-common.sh)
EOF
printf '#!/usr/bin/env bash\n(flock 9; true) 9>x\n' > "$GOOD_FL/tests/fixture.sh"
"$RULE_FLOCK" "$GOOD_FL" >/dev/null || fail "06-flock-via-vix-with-lock.sh rejected clean fixture"
for bad in \
    '(flock 9; write_it) 9>"$lock"' \
    'if command -v flock >/dev/null; then flock -x "$f" write_it; else write_it; fi' \
    '    flock 9' \
    '/usr/bin/flock -n "$f" write_it' \
    '"/usr/bin/flock" -n 9 write_it' \
    'x="$(flock -n 9 write_it)"' \
    'printf "log: \"detail"; flock 9; echo "done"' \
    'flock 9 # vix:allow-flock' \
    'echo "vix:allow-flock"; flock 9'; do
    BAD_FL="$TMP/bad-flock"
    rm -rf "$BAD_FL"
    cp -R "$GOOD_FL" "$BAD_FL"
    printf '#!/usr/bin/env bash\nset -euo pipefail\n%s\n' "$bad" > "$BAD_FL/lib/other.sh"
    if "$RULE_FLOCK" "$BAD_FL" >/dev/null 2>&1; then
        fail "06-flock-via-vix-with-lock.sh missed hand-rolled flock: $bad"
    fi
done

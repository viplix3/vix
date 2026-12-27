#!/usr/bin/env bash
# TDD tests for hooks/pre-commit, hooks/pre-push, hooks/tool-guard.sh, and
# lib/vix-hooks.sh. Everything runs in throwaway repos with an isolated HOME.
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PRE_COMMIT="$REPO_DIR/hooks/pre-commit"
PRE_PUSH="$REPO_DIR/hooks/pre-push"
GUARD="$REPO_DIR/hooks/tool-guard.sh"
INSTALLER="$REPO_DIR/lib/vix-hooks.sh"

# A git hook may be running this suite: drop its GIT_DIR/GIT_INDEX_FILE so the
# fixtures below can never touch the real repository.
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars)
unset VIX_SKIP_HOOKS VIX_ALLOW_MAIN_PUSH VIX_REQUIRE_REVIEW VIX_PREPUSH_FULL \
      VIX_ALLOW_PERSONAL_IN_WORK VIX_ALLOW_TMUX_KILL_SERVER VIX_AUTO_PROFILE_DIR AGENT_CTL_WORK_DIR

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home/.config"
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$XDG_CONFIG_HOME"
git config --global user.name tester
git config --global user.email tester@example.invalid
git config --global init.defaultBranch main

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }

# run <cmd...>: captures combined output in OUT and exit status in RC.
OUT=""
RC=0
run() { RC=0; OUT="$("$@" 2>&1)" || RC=$?; }
expect() {
    local want="$1" msg="$2"
    [ "$RC" -eq "$want" ] || fail "$msg (exit $RC, want $want): $OUT"
}
has() { case "$OUT" in *"$1"*) ;; *) fail "$2 (missing '$1'): $OUT" ;; esac; }
lacks() { case "$OUT" in *"$1"*) fail "$2" ;; esac; }

for f in "$PRE_COMMIT" "$PRE_PUSH" "$GUARD" "$INSTALLER"; do
    [ -x "$f" ] || fail "missing executable ${f#"$REPO_DIR/"}"
    bash -n "$f" || fail "syntax error in ${f#"$REPO_DIR/"}"
done

DASH="$(printf '\342\200\224')"
TOKEN="ghp_""abcdefghijklmnopqrstuvwxyz0123"

new_repo() {
    git init -q "$1"
    cd "$1"
    git commit -q --allow-empty -m init
}
stub_checks() {
    mkdir -p checks
    cat > checks/run.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "args=[$*] gitdir=[${GIT_DIR:-}] index=[${GIT_INDEX_FILE:-}]" >> "$CHECK_LOG"
exit "${CHECK_RC:-0}"
EOF
    chmod +x checks/run.sh
}
mkdir "$TMP/norepo"

# Each section is a subshell function so the independent ones run in parallel.

# --- pre-commit ---------------------------------------------------------------
test_pre_commit() (
export CHECK_LOG="$TMP/pc.log" CHECK_RC=0
new_repo "$TMP/pc"

run "$PRE_COMMIT"; expect 0 "nothing staged"

echo clean > "a b.txt"; git add .
run "$PRE_COMMIT"; expect 0 "clean staged file"

# Unstaged edits are not inspected; staged content is, even if the tree is clean.
printf 'x %s\n%s\n' "$DASH" "$TOKEN" > "a b.txt"
run "$PRE_COMMIT"; expect 0 "unstaged violation must be ignored"
git add .; echo clean > "a b.txt"
run "$PRE_COMMIT"; expect 1 "staged violation hidden by a clean working tree"
has "a b.txt:1" "em-dash location"
lacks "$TOKEN" "secret value leaked into output"
git add .

# Awkward names: stage-like prefix, colon, newline, non-ASCII.
for name in "1:odd.txt" "c:d.txt" $'new\nline.txt' "$(printf 'caf\303\251.txt')"; do
    printf 'ok\nbad %s\n' "$DASH" > "$name"; git add .
    run "$PRE_COMMIT"; expect 1 "em-dash in file named '$name'"
    has "$name:2" "em-dash line number"
    printf '%s\n' "$TOKEN" > "$name"; git add .
    run "$PRE_COMMIT"; expect 1 "secret in file named '$name'"
    has "$name" "secret filename"
    lacks "$TOKEN" "secret value leaked into output"
    echo clean > "$name"; git add .
done

printf '%s\n' "-----BEGIN RSA"" PRIVATE KEY-----" > key; git add key
run "$PRE_COMMIT"; expect 1 "private key"
echo clean > key; git add key

# Unified secret patterns in pre-commit (Tailscale and Google API keys)
TS_KEY="tskey-""auth-1234567890abcdef"
GCP_KEY="AIza""SyDummyApiKey1234567890123456789012"
printf '%s\n' "$TS_KEY" > key; git add key
run "$PRE_COMMIT"; expect 1 "Tailscale auth key"
lacks "$TS_KEY" "Tailscale key value leaked into output"
printf '%s\n' "$GCP_KEY" > key; git add key
run "$PRE_COMMIT"; expect 1 "Google API key"
lacks "$GCP_KEY" "Google key value leaked into output"
echo clean > key; git add key

# Binary files (NUL anywhere) skip the em-dash scan.
printf 'x %s\n\000' "$DASH" > blob.bin; git add blob.bin
run "$PRE_COMMIT"; expect 0 "em-dash bytes in a binary file"

# Renames and deletions.
git commit -qm base
git mv blob.bin moved.bin; git rm -q "a b.txt"
run "$PRE_COMMIT"; expect 0 "rename plus delete"
git commit -qm moved

# Em-dashes count only on lines the commit adds, so a file that already has
# them (someone else's doc) can still be edited or renamed.
printf 'one %s\ntwo\nthree %s\n' "$DASH" "$DASH" > old.md; git add old.md; git commit -qm old
printf 'one %s\ntwo edited\nthree %s\nfour\n' "$DASH" "$DASH" > old.md; git add old.md
run "$PRE_COMMIT"; expect 0 "em-dashes only on untouched lines"
printf 'one %s\ntwo edited\nthree %s\nfour %s\n' "$DASH" "$DASH" "$DASH" > old.md; git add old.md
run "$PRE_COMMIT"; expect 1 "em-dash on an added line"
has "old.md:4" "added line number"
lacks "old.md:1" "untouched line reported"
git reset -q --hard
git mv old.md renamed.md
run "$PRE_COMMIT"; expect 0 "renamed file with old em-dashes"
printf 'x %s\n' "$DASH" >> renamed.md; git add renamed.md
run "$PRE_COMMIT"; expect 1 "em-dash added to a renamed file"
has "renamed.md:4" "line number in a renamed file"
lacks "renamed.md:1" "untouched line reported in a renamed file"
git reset -q --hard
# GIT_DIFF_OPTS must not shift the reported line numbers.
printf 'one %s\ntwo\nthree %s\nfour %s\n' "$DASH" "$DASH" "$DASH" > old.md; git add old.md
run env GIT_DIFF_OPTS=-u3 "$PRE_COMMIT"; expect 1 "em-dash added under GIT_DIFF_OPTS"
has "old.md:4" "line number under GIT_DIFF_OPTS"
lacks "old.md:1" "untouched line reported under GIT_DIFF_OPTS"
# A file named like a blob id must not make the blob diff ambiguous.
: > "$(git rev-parse HEAD:old.md)"
run "$PRE_COMMIT"; expect 1 "em-dash added next to a file named like a blob"
has "old.md:4" "line number next to a file named like a blob"
rm -f "$(git rev-parse HEAD:old.md)"
git reset -q --hard
# A path is not a directory prefix: a new file named like a vacated directory
# is all new, and a binary file under a new directory is not blamed on a rename.
mkdir dir; printf 'old %s\n' "$DASH" > dir/old.md; git add dir; git commit -qm dir
git mv dir/old.md moved.md; [ ! -d dir ] || rmdir dir; cp moved.md dir; git add dir
[ -f dir ] || fail "fixture: dir is not a regular file"
run "$PRE_COMMIT"; expect 1 "new file where a directory was"
# Either copy may be paired with the old file; the other one is new.
case "$OUT" in *"  - dir:1"*|*"  - moved.md:1"*) ;; *) fail "new copy not reported: $OUT" ;; esac
git reset -q --hard; git rm -rq dir; git commit -qm undir
printf 'old %s\n' "$DASH" > solo; git add solo; git commit -qm solo
git mv solo solo.md; mkdir solo; printf 'x %s\n\000' "$DASH" > solo/blob.bin; git add solo/blob.bin
run "$PRE_COMMIT"; expect 0 "binary file in a new directory named like a renamed file"
git reset -q --hard; rm -rf solo

# A symlink replaced by a regular file is a type change, not a modification.
ln -s nowhere swap; git add swap; git commit -qm swap
git rm -q swap; printf '%s\n' "$TOKEN" > swap; git add swap
run "$PRE_COMMIT"; expect 1 "secret staged through a type change"
git reset -q --hard

# Submodule entries have no blob to scan and must not block the commit.
git update-index --add --cacheinfo "160000,1111111111111111111111111111111111111111,sub"
run "$PRE_COMMIT"; expect 0 "staged submodule pointer"
git reset -q

# Skip switch, and fail closed outside a repository or on an unreadable blob.
printf '%s\n' "$DASH" > bad; git add bad
run env VIX_SKIP_HOOKS=1 "$PRE_COMMIT"; expect 0 "VIX_SKIP_HOOKS"; has VIX_SKIP_HOOKS "skip notice"
git reset -q
git update-index --add --cacheinfo "100644,2222222222222222222222222222222222222222,ghost"
run "$PRE_COMMIT"; expect 1 "missing blob must fail closed"
git reset -q
cd "$TMP/norepo"
run "$PRE_COMMIT"; expect 1 "outside a repository"

# checks/run.sh --fast runs without the hook's GIT_* variables.
cd "$TMP/pc"
ln -s "$PRE_COMMIT" .git/hooks/pre-commit
git worktree add -q "$TMP/pc-wt" -b wt
cd "$TMP/pc-wt"; stub_checks; git add .
: > "$CHECK_LOG"
git commit -qm checks || fail "commit through installed hook"
[ "$(cat "$CHECK_LOG")" = "args=[--fast] gitdir=[] index=[]" ] || fail "checks invocation: $(cat "$CHECK_LOG")"
CHECK_RC=1
run git commit --allow-empty -m nope; expect 1 "failing checks block the commit"
)

# --- pre-push -----------------------------------------------------------------
test_pre_push() (
export CHECK_LOG="$TMP/pp.log" CHECK_RC=0
new_repo "$TMP/pp"
Z=0000000000000000000000000000000000000000
SHA="$(git rev-parse HEAD)"
push_line() { printf '%s\n' "$1" | "$PRE_PUSH" origin url; }
FEATURE="refs/heads/x $SHA refs/heads/x $Z"

run push_line "$FEATURE"; expect 0 "feature push"
run push_line "refs/heads/x $SHA refs/heads/main-fix $Z"; expect 0 "main-fix is not main"
for b in main master; do
    run push_line "refs/heads/x $SHA refs/heads/$b $Z"; expect 1 "push to $b"
    run push_line "(delete) $Z refs/heads/$b $SHA"; expect 1 "delete of $b"
    run push_line "HEAD@{1 day ago} $SHA refs/heads/$b $Z"; expect 1 "spaced local ref to $b"
done
export VIX_REQUIRE_REVIEW=1
printf 'sha=%s\ndirty=0\n' "$SHA" > .git/vix-reviewed-sha
run push_line "HEAD@{1 day ago} $SHA refs/heads/feat $Z"; expect 0 "spaced local ref with valid review"
rm -f .git/vix-reviewed-sha
unset VIX_REQUIRE_REVIEW
export VIX_ALLOW_MAIN_PUSH=1
run push_line "refs/heads/x $SHA refs/heads/main $Z"; expect 0 "VIX_ALLOW_MAIN_PUSH"
unset VIX_ALLOW_MAIN_PUSH
export VIX_SKIP_HOOKS=1
run push_line "refs/heads/x $SHA refs/heads/main $Z"; expect 0 "VIX_SKIP_HOOKS"; has VIX_SKIP_HOOKS "skip notice"
unset VIX_SKIP_HOOKS

# A blocked ref anywhere in the batch blocks the push, even without a final newline.
multi() { printf '%s\nrefs/heads/x %s refs/heads/main %s' "$FEATURE" "$SHA" "$Z" | "$PRE_PUSH"; }
run multi; expect 1 "second ref targets main"

export VIX_REQUIRE_REVIEW=1
run push_line "$FEATURE"; expect 1 "missing review"; has "Run 'vix review' first" "review hint"
printf 'sha=%s\n' "$Z" > .git/vix-reviewed-sha
run push_line "$FEATURE"; expect 1 "stale review"; has "Run 'vix review' first" "review hint"
run push_line "(delete) $Z refs/heads/x $SHA"; expect 0 "deletes need no review"
printf 'sha=%s\ndirty=1\n' "$SHA" > .git/vix-reviewed-sha
run push_line "$FEATURE"; expect 1 "dirty review stamp must be rejected"; has "dirty" "dirty review hint"
printf 'sha=%s\ndirty=0\n' "$SHA" > .git/vix-reviewed-sha
run push_line "$FEATURE"; expect 0 "current clean review"
# Annotated tag pointing at the reviewed commit must peel to the commit SHA and pass;
# non-commit objects (e.g. a blob) must be rejected.
git tag -a v0.1.0 -m "release tag"
TAG_OBJ="$(git rev-parse v0.1.0)"
[ "$TAG_OBJ" != "$SHA" ] || fail "annotated tag should have its own object SHA"
run push_line "refs/tags/v0.1.0 $TAG_OBJ refs/tags/v0.1.0 $Z"; expect 0 "annotated tag to reviewed commit"
BLOB_SHA="$(printf 'blob\n' | git hash-object -w --stdin)"
run push_line "refs/tags/blob $BLOB_SHA refs/tags/blob $Z"; expect 1 "non-commit object must fail review gate"
unset VIX_REQUIRE_REVIEW

stub_checks
: > "$CHECK_LOG"
run push_line "(delete) $Z refs/heads/x $SHA"; expect 0 "delete"
[ ! -s "$CHECK_LOG" ] || fail "delete-only push must not run checks"
# Git exports GIT_DIR to this hook in linked worktrees; the checks must not see it.
export GIT_DIR="$TMP/pp/.git"
run push_line "$FEATURE"; expect 0 "push with checks"
export VIX_PREPUSH_FULL=1
run push_line "$FEATURE"; expect 0 "full checks"
unset VIX_PREPUSH_FULL GIT_DIR
[ "$(cat "$CHECK_LOG")" = "$(printf 'args=[--fast] gitdir=[] index=[]\nargs=[] gitdir=[] index=[]')" ] \
    || fail "checks invocation: $(cat "$CHECK_LOG")"
CHECK_RC=1
run push_line "$FEATURE"; expect 1 "failing checks block the push"
CHECK_RC=0

# End to end through git itself.
git init -q --bare "$TMP/remote.git"
git remote add origin "$TMP/remote.git"
ln -s "$PRE_PUSH" .git/hooks/pre-push
run git push origin HEAD:main; expect 1 "real push to main"
run git push origin HEAD:refs/heads/feat; expect 0 "real push to a feature branch"
)

# --- tool-guard.sh ------------------------------------------------------------
WORK="$TMP/work"
mkdir -p "$WORK/repo" "$TMP/workshop"
export VIX_AUTO_PROFILE_DIR="$WORK"
guard() { jq -n --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}' | "$GUARD"; }
blocked() { run guard "$1"; expect 2 "must block: $1"; has "Blocked" "explanation for: $1"; }
allowed() { run guard "$1"; expect 0 "must allow: $1"; }
raw() { printf '%s' "$1" | "$GUARD"; }

test_guard_push() (
cd "$TMP/workshop"
run raw ''; expect 0 "empty stdin"
run raw '{not json'; expect 2 "invalid JSON"
run raw '{"tool_name":"Read","tool_input":{"command":"git push origin main"}}'; expect 0 "other tool"
run raw '{"tool_name":"Bash","tool_input":{}}'; expect 0 "no command"

while IFS= read -r c; do blocked "$c"; done <<'EOF'
git push origin main
git push -u origin HEAD:main
git push --force origin master
git push origin +main
git push origin feat/x main
git push origin HEAD:refs/heads/main
git push origin :main
git push origin --delete main
git push -o ci.skip origin main
git -C /some/dir push origin main
git -c a.b=c --no-pager push origin main
cd /x && git push origin main 2>&1 | tail -3
git push origin main>/dev/null
git push 2>/dev/null origin main;
(git push origin main)
out="$(git push origin main)"
echo `git push origin main`
FOO=1 git push origin main
VIX_ALLOW_MAIN_PUSH=1 git push origin main
env -u X /usr/bin/git push origin main
timeout 30 git push origin main
if true; then git push origin main; fi
git push origin "main"
git push origin 'HEAD:main'
git push --repo=origin main
git push --repo origin main
bash -c "git push origin main"
bash -lc 'cd x && git push origin main'
EOF
blocked $'echo hi\ngit push origin main'
blocked $'git push \\\n  origin main'
blocked $'cat <<EOF > f\nbody\nEOF\ngit push origin main'
blocked $'cat <<"E F" > f\nbody\nE F\ngit push origin main'
blocked $'cat <<EOF\n$(git push origin main)\nEOF'
blocked $'cat <<EOF\n`git push origin main`\nEOF'
blocked $'cat <<EOF\n\\\\$(git push origin main)\nEOF'
blocked $'cat <<EOF\n$\\\n(git push origin main)\nEOF'
blocked $'cat <<EOF\n$(git pu\\\nsh origin main)\nEOF'
blocked $'cat <<EOF\n$(echo hi)\nEOF\ngit push origin main'
blocked "timeout -s KILL 30 git push origin main"
blocked "sudo -n git push origin main"
blocked "sudo -k git push origin main"
blocked "git push --all origin"
blocked "git push --mirror origin"
blocked "git push origin refs/heads/*:refs/heads/*"
blocked "eval 'git push origin main'"

while IFS= read -r c; do allowed "$c"; done <<'EOF'
git push -u origin feat/main-fix
git push
git push origin main:feature
git push origin feature # not main
git checkout main
git pull origin main
git push origin feature && git checkout main
git push origin feature > main
echo "git push origin main"
echo git push origin main
git commit -m "docs: explain git push origin main"
grep -rn 'git push origin main' .
git log main
claude-personal
vix claude -p personal
EOF
allowed $'cat > doc.md <<\'EOF\'\ngit push origin main\nEOF'
allowed $'cat > doc.md <<\'EOF\'\n$(git push origin main)\nEOF'
allowed $'cat <<EOF\ngit push origin main\n\\$(git push origin main)\nEOF'
allowed $'git commit -m "$(cat <<\'EOF\'\ndon\'t "do"\ngit push origin main\nEOF\n)" && git push origin feature'

export VIX_ALLOW_MAIN_PUSH=1; allowed "git push origin main"; unset VIX_ALLOW_MAIN_PUSH
export VIX_SKIP_HOOKS=1; allowed "git push origin main"; unset VIX_SKIP_HOOKS
)

test_guard_personal() (
ln -s "$WORK/repo" "$TMP/alias"
for dir in "$WORK" "$TMP/alias"; do
    cd "$dir"
    while IFS= read -r c; do blocked "$c"; done <<'EOF'
claude-personal
claude-personal --resume
/opt/bin/claude-personal -p hi
cd sub && claude-personal
bash -c 'claude-personal'
timeout -s KILL 30 claude-personal
eval claude-personal
vix claude -p personal
vix claude --bg -w x --profile personal title
vix claude --account personal
vix claude --account=personal
vix claude -p "personal"
vix claude -- -p personal
vix agy -p personal
vix agy --bg --profile personal task
vix antigravity --account=personal task
vix codex -p personal task
vix dispatch claude -w feat/x -t w1 -m hi -p personal
vix dispatch agy -w feat/x -t w1 -m hi -p personal
vix dispatch antigravity -w feat/x -t w1 -m hi --profile=personal
vix dispatch codex -w feat/x -t w1 -m hi -p personal
/opt/vix/lib/vix-dispatch.sh agy -w feat/x -t w1 -m hi -p personal
EOF
    blocked $'cat <<EOF\n$(claude-personal)\nEOF'
    blocked $'cat <<EOF\n$\\\n(claude-personal)\nEOF'
    while IFS= read -r c; do allowed "$c"; done <<'EOF'
claude-work
vix claude -p work
vix claude
vix claude -m "use -p personal"
vix claude -p work -m '--profile=personal'
vix claude -p work -t --account=personal
vix agy -p work
vix agy -m "use -p personal"
vix codex -p work
vix dispatch agy -w feat/x -t w1 -m "use -p personal"
vix dispatch codex -w feat/x -t w1 -m "do not use -p personal" -p work
command -v claude-personal
grep claude-personal README.md
EOF
done
export VIX_ALLOW_PERSONAL_IN_WORK=1; allowed claude-personal; unset VIX_ALLOW_PERSONAL_IN_WORK

# Same directory lookup as bin/vix: default, legacy name, then config.env.
# Also guard an external linked worktree of a repo inside AUTO_DIR.
git -C "$WORK/repo" init -q
git -C "$WORK/repo" commit -q --allow-empty -m init
git -C "$WORK/repo" worktree add -q "$TMP/outside-work-wt" -b wt-guard
cd "$TMP/outside-work-wt"
blocked claude-personal
blocked "vix claude -p personal"
allowed claude-work

unset VIX_AUTO_PROFILE_DIR
mkdir -p "$HOME/dev/work"; cd "$HOME/dev/work"
blocked claude-personal
cd "$WORK"
allowed claude-personal
export AGENT_CTL_WORK_DIR="$WORK/"; blocked claude-personal; unset AGENT_CTL_WORK_DIR
mkdir -p "$XDG_CONFIG_HOME/vix"
echo "VIX_AUTO_PROFILE_DIR=$WORK" > "$XDG_CONFIG_HOME/vix/config.env"
blocked claude-personal
# Empty VIX_AUTO_PROFILE_DIR in env must NOT defeat config.env protection
VIX_AUTO_PROFILE_DIR="" blocked claude-personal
# VIX_AUTO_PROFILE_DIR=/ protects the entire machine
cd "$TMP/workshop"
VIX_AUTO_PROFILE_DIR="/" blocked claude-personal
)

test_guard_tmux() (
cd "$TMP/workshop"
while IFS= read -r c; do blocked "$c"; done <<'EOF'
tmux kill-server
/usr/bin/tmux kill-server
tmux -u kill-server
tmux -f /dev/null kill-server
TMUX_TMPDIR=/tmp/isolated tmux kill-server
env TMUX_TMPDIR=/tmp/isolated tmux kill-server
tmux -L default kill-server
tmux -Ldefault kill-server
tmux -L ./default kill-server
tmux -L /default kill-server
tmux -L ../tmux-1000/default kill-server
tmux -S ./default kill-server
tmux -S /tmp/tmux-1000/default kill-server
tmux -S/tmp/tmux-1000/default kill-server
tmux -S //tmp/tmux-1000/default kill-server
tmux -S /tmp/./tmux-1000/default kill-server
tmux -S /tmp/tmux-1000/./default kill-server
tmux -S /tmp/tmux-1000/../tmux-1000/default kill-server
tmux -S /tmp/tmux-1000/default -L foo kill-server
tmux -S /private/tmp/tmux-501/default kill-server
tmux -uL default kill-server
tmux list-sessions \; kill-server
tmux ls\; kill-server
tmux ls';' kill-server
tmux kill-server\;
tmux ls\; kill-server\;
tmux kill-ser
tmux kill-serv
bash -c 'tmux kill-server'
eval 'tmux kill-server'
VIX_ALLOW_TMUX_KILL_SERVER=1 tmux kill-server
EOF
blocked $'cat <<EOF\n$(tmux kill-server)\nEOF'
blocked 'tmux -L "" kill-server'
blocked 'tmux -S "" kill-server'

while IFS= read -r c; do allowed "$c"; done <<'EOF'
tmux -L test-sock kill-server
tmux -Ltest-sock kill-server
tmux -uL test-sock kill-server
tmux -S /tmp/test-sandbox/tmux.sock kill-server
tmux -S/tmp/test-sandbox/tmux.sock kill-server
tmux -S /tmp/test-sandbox/tmux-1000/default kill-server
tmux -L default -S /tmp/test-sandbox/tmux.sock kill-server
tmux kill-session -t worker
tmux list-sessions
tmux rename-session kill-server
tmux display-message kill-server
echo "tmux kill-server"
grep kill-server hooks/tool-guard.sh
EOF

export VIX_ALLOW_TMUX_KILL_SERVER=1; allowed "tmux kill-server"; unset VIX_ALLOW_TMUX_KILL_SERVER
export VIX_SKIP_HOOKS=1; allowed "tmux kill-server"; unset VIX_SKIP_HOOKS
# Every path must drain stdin first: exiting early made a slow writer hit EPIPE (flaked CI on main).
slow_guard() { { sleep 0.3; jq -n --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}'; } | "$GUARD"; }
export VIX_SKIP_HOOKS=1; run slow_guard "tmux kill-server"; expect 0 "VIX_SKIP_HOOKS path must read stdin before exiting"; unset VIX_SKIP_HOOKS
)

# --- lib/vix-hooks.sh ---------------------------------------------------------
test_installer() (
# Own global config: core.hooksPath must not leak into the parallel sections.
cp "$GIT_CONFIG_GLOBAL" "$TMP/inst.gitconfig"
export GIT_CONFIG_GLOBAL="$TMP/inst.gitconfig"
SRC="$(cd -P "$REPO_DIR/hooks" && pwd)"
new_repo "$TMP/inst"
H="$TMP/inst/.git/hooks"
mkdir -p sub "$H"; cd sub

run "$INSTALLER" --help; expect 0 "--help"; has "Usage:" "usage"
run "$INSTALLER"; expect 1 "missing action"
run "$INSTALLER" install --bogus; expect 1 "unknown option"

echo mine > "$H/pre-commit"; ln -s /elsewhere "$H/pre-push"
run "$INSTALLER" install; expect 0 "install"
for h in pre-commit pre-push; do
    [ "$(readlink "$H/$h")" = "$SRC/$h" ] || fail "$h not linked"
done
[ "$(cat "$H"/pre-commit.bak.*)" = mine ] || fail "existing hook not backed up"
[ "$(readlink "$H"/pre-push.bak.*)" = /elsewhere ] || fail "foreign symlink not backed up"
before="$(ls -l "$H")"
run "$INSTALLER" install --repo; expect 0 "re-install"
[ "$(ls -l "$H")" = "$before" ] || fail "re-install is not idempotent"
run "$INSTALLER" status; expect 0 "status"; has "$SRC/pre-commit" "status shows links"; has "not set" "status shows global"
run "$INSTALLER" uninstall; expect 0 "uninstall"
for h in pre-commit pre-push; do
    [ ! -L "$H/$h" ] || fail "$h link not removed"
done

# User hooks survive uninstall; --force replaces them without a backup.
new_repo "$TMP/inst2"
H="$TMP/inst2/.git/hooks"
mkdir -p "$H"; echo user > "$H/pre-push"; ln -s /elsewhere "$H/pre-commit"
run "$INSTALLER" uninstall --repo; expect 0 "uninstall with user hooks"
[ "$(cat "$H/pre-push")" = user ] || fail "uninstall deleted a user hook"
[ "$(readlink "$H/pre-commit")" = /elsewhere ] || fail "uninstall deleted a foreign symlink"
run "$INSTALLER" install --force; expect 0 "install --force"
[ "$(readlink "$H/pre-push")" = "$SRC/pre-push" ] || fail "--force did not link"
[ -z "$(find "$H" -name '*.bak.*')" ] || fail "--force must not leave backups"

run "$INSTALLER" install --global; expect 0 "global install"
[ "$(git config --global core.hooksPath)" = "$SRC" ] || fail "core.hooksPath not set"
run "$INSTALLER" install --global; expect 0 "global re-install"
# With core.hooksPath active, git's hooks dir IS our source dir: never link a file to itself.
run "$INSTALLER" install --repo; expect 0 "repo install under global hooksPath"
[ ! -L "$PRE_COMMIT" ] && [ -s "$PRE_COMMIT" ] || fail "installer clobbered its own source"
run "$INSTALLER" status; expect 0 "status with global"; has "$SRC" "status shows hooksPath"
run "$INSTALLER" uninstall --global; expect 0 "global uninstall"
run git config --global core.hooksPath; expect 1 "core.hooksPath still set"

git config --global core.hooksPath /other
run "$INSTALLER" install --global; expect 1 "must refuse a foreign core.hooksPath"
run "$INSTALLER" install --repo; expect 1 "must refuse --repo when foreign global core.hooksPath is set"
run "$INSTALLER" uninstall --global; expect 0 "uninstall leaves foreign value"
[ "$(git config --global core.hooksPath)" = /other ] || fail "foreign core.hooksPath changed"
run "$INSTALLER" install --global --force; expect 0 "global --force"
[ "$(git config --global core.hooksPath)" = "$SRC" ] || fail "--force did not set core.hooksPath"
git config --global --unset core.hooksPath
git config --local core.hooksPath "$TMP/local-hooks"
run "$INSTALLER" install --repo; expect 1 "must refuse --repo when local core.hooksPath is set"
git config --local --unset core.hooksPath

cd "$TMP/norepo"
run "$INSTALLER" install; expect 1 "outside a repository"
run "$INSTALLER" status; expect 0 "status outside a repository"
)

sections=(pre_commit pre_push guard_push guard_personal guard_tmux installer)
pids=()
for s in "${sections[@]}"; do
    "test_$s" > "$TMP/$s.out" 2>&1 &
    pids+=("$!")
done
failed=0
for i in "${!sections[@]}"; do
    if ! wait "${pids[$i]}"; then
        echo "FAIL section ${sections[$i]}:" >&2
        cat "$TMP/${sections[$i]}.out" >&2
        failed=1
    fi
done
[ "$failed" -eq 0 ] || exit 1
echo "test_hooks: all assertions passed"

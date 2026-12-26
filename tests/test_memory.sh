#!/usr/bin/env bash
# TDD tests for lib/vix-memory.sh (pure P2P cross-PC 2-tier memory sync over Tailscale SSH).
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MEM_BIN="$REPO_DIR/lib/vix-memory.sh"

unset VIX_MEMORY_DIR VIX_MEMORY_PEERS VIX_MEMORY_SYNC_PROFILES VIX_HOST_ID \
      VIX_AUTO_PROFILE_DIR VIX_AUTO_PROFILE AGENT_CTL_WORK_DIR AGENT_CTL_WORK_ACCOUNT \
      HUB_SSH HUB_URL GCP_VM_NAME VIX_HUB_SSH AGENT_CTL_HUB_SSH

TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
assert_eq() {
    local got="$1" want="$2" msg="$3"
    [ "$got" = "$want" ] || fail "$msg (got: '$got', want: '$want')"
}
expected_hash() {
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

[ -x "$MEM_BIN" ] || fail "lib/vix-memory.sh must exist and be executable"

export HOME="$TMP/home"
export XDG_CONFIG_HOME="$HOME/.config"
export XDG_DATA_HOME="$HOME/.local/share"
export XDG_STATE_HOME="$HOME/.local/state"
export VIX_AUTO_PROFILE_DIR="$HOME/dev/work"
export VIX_AUTO_PROFILE="work"
mkdir -p "$HOME/personal/app" "$HOME/dev/work/corp-app" "$HOME/dev/workshop/side" "$HOME/personal/atpass"

# Set up git repos with remotes (SSH, HTTPS with creds, HTTPS with raw @ in password)
git -C "$HOME/personal/app" init -q -b main
git -C "$HOME/personal/app" remote add origin "git@github.com:ExampleOrg/MyApp.git"

git -C "$HOME/dev/work/corp-app" init -q -b feat/auth-flow
git -C "$HOME/dev/work/corp-app" remote add origin "https://user:topsecret@git.internal.example/Team/CorpApp.git/"

git -C "$HOME/personal/atpass" init -q -b main
git -C "$HOME/personal/atpass" remote add origin "https://user:p@ssw0rd@git.example.com/Team/Repo.git"

# 1. Slug normalization, collision resistance & profile auto-isolation (strips credentials including raw @, normalizes trailing /)
app_slug="github.com-exampleorg-myapp-$(expected_hash "github.com/ExampleOrg/MyApp")"
corp_slug="git.internal.example-team-corpapp-$(expected_hash "git.internal.example/Team/CorpApp")"
at_slug="git.example.com-team-repo-$(expected_hash "git.example.com/Team/Repo")"
auth_fslug="feat-auth-flow-$(expected_hash "feat/auth-flow")"
trail_fslug="trail-feat-$(expected_hash "trail-feat")"
hosts_fslug="hosts-$(expected_hash "hosts")"
feat_b_fslug="feat-b-$(expected_hash "feat/b")"

slug_p="$(cd "$HOME/personal/app" && "$MEM_BIN" slug)"
assert_eq "$slug_p" "$app_slug" "personal repo slug"

slug_w="$(cd "$HOME/dev/work/corp-app" && "$MEM_BIN" slug)"
assert_eq "$slug_w" "$corp_slug" "work repo slug must strip creds and trailing slash"
case "$slug_w" in *topsecret*|*user*) fail "slug leaked remote credentials: $slug_w" ;; esac

slug_at="$(cd "$HOME/personal/atpass" && "$MEM_BIN" slug)"
assert_eq "$slug_at" "$at_slug" "slug must strip creds containing raw @"
case "$slug_at" in *ssw0rd*|*user*) fail "slug leaked password containing @: $slug_at" ;; esac

# SSH and HTTPS URLs (with mixed-case host, creds, trailing slash) for the same repo MUST produce the exact same slug
mkdir -p "$HOME/personal/app-https" "$HOME/personal/acme-a" "$HOME/personal/acme-b" "$HOME/personal/case-upper" "$HOME/personal/case-lower"
git -C "$HOME/personal/app-https" init -q -b main
git -C "$HOME/personal/app-https" remote add origin "https://user:pass@GITHUB.COM/ExampleOrg/MyApp.git/"
slug_https="$(cd "$HOME/personal/app-https" && "$MEM_BIN" slug)"
assert_eq "$slug_https" "$slug_p" "SSH and HTTPS URLs for same repo (even mixed-case host) must produce identical slug"

# Repos whose paths differ only in case (team/App vs team/app) MUST get distinct slugs & memory on case-sensitive Git servers
git -C "$HOME/personal/case-upper" init -q -b main
git -C "$HOME/personal/case-upper" remote add origin "git@git.example:team/App.git"
git -C "$HOME/personal/case-lower" init -q -b main
git -C "$HOME/personal/case-lower" remote add origin "git@git.example:team/app.git"
slug_case_u="$(cd "$HOME/personal/case-upper" && "$MEM_BIN" slug)"
slug_case_l="$(cd "$HOME/personal/case-lower" && "$MEM_BIN" slug)"
[ "$slug_case_u" != "$slug_case_l" ] || fail "case-differing remote paths collided on slug: $slug_case_u"

# Distinct repos whose sanitized paths collide (acme-team/app vs acme/team-app) MUST get distinct slugs & memory
git -C "$HOME/personal/acme-a" init -q -b main
git -C "$HOME/personal/acme-a" remote add origin "git@github.com:acme-team/app.git"
git -C "$HOME/personal/acme-b" init -q -b main
git -C "$HOME/personal/acme-b" remote add origin "git@github.com:acme/team-app.git"
slug_acme_a="$(cd "$HOME/personal/acme-a" && "$MEM_BIN" slug)"
slug_acme_b="$(cd "$HOME/personal/acme-b" && "$MEM_BIN" slug)"
[ "$slug_acme_a" != "$slug_acme_b" ] || fail "distinct remotes collided on slug: $slug_acme_a"
(cd "$HOME/personal/acme-a" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Acme team-a note") >/dev/null
(cd "$HOME/personal/acme-b" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Acme team-b note") >/dev/null
acme_a_show="$(cd "$HOME/personal/acme-a" && "$MEM_BIN" show)"
acme_b_show="$(cd "$HOME/personal/acme-b" && "$MEM_BIN" show)"
grep -qF "Acme team-a note" <<<"$acme_a_show" || fail "acme-a missing its own note"
if grep -qF "Acme team-b note" <<<"$acme_a_show"; then
    fail "acme-b note leaked into acme-a memory"
fi
grep -qF "Acme team-b note" <<<"$acme_b_show" || fail "acme-b missing its own note"
if grep -qF "Acme team-a note" <<<"$acme_b_show"; then
    fail "acme-a note leaked into acme-b memory"
fi

# 1b. Persistent unique host-id is created outside memory dir when VIX_HOST_ID is unset (and atomic under concurrency)
hid1="$("$MEM_BIN" host-id)"
hid2="$("$MEM_BIN" host-id)"
assert_eq "$hid1" "$hid2" "host-id must be stable across calls"
[ -f "$XDG_CONFIG_HOME/vix/host-id" ] || fail "host-id file must be persisted in config dir"
case "$hid1" in *-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) fail "host-id missing random hex suffix: $hid1" ;; esac

CONC_CFG="$TMP/conc-host-id-cfg"
mkdir -p "$CONC_CFG"
conc_pids=()
for i in 1 2 3 4 5 6 7 8; do
    (XDG_CONFIG_HOME="$CONC_CFG" "$MEM_BIN" host-id > "$TMP/conc-hid-${i}.out") &
    conc_pids+=("$!")
done
for pid in "${conc_pids[@]}"; do
    wait "$pid" || fail "concurrent host-id invocation failed"
done
[ -s "$CONC_CFG/vix/host-id" ] || fail "concurrent host-id did not persist host-id file"
case "$(ls -l "$CONC_CFG/vix/host-id")" in -rw-------*) ;; *) fail "concurrent host-id must be mode 600" ;; esac
disk_hid="$(tr -d '[:space:]' < "$CONC_CFG/vix/host-id")"
for i in 1 2 3 4 5 6 7 8; do
    got_hid="$(tr -d '[:space:]' < "$TMP/conc-hid-${i}.out")"
    assert_eq "$got_hid" "$disk_hid" "concurrent host-id caller $i diverged from persisted host-id"
done
for stray in "$CONC_CFG/vix"/host-id.tmp.*; do
    [ ! -e "$stray" ] || fail "concurrent host-id left temp file behind: $stray"
done

# Concurrent host-id repair on an EMPTY or INVALID existing host-id file must still agree on one persisted ID
for repair_case in empty invalid; do
    REP_CFG="$TMP/repair-host-id-${repair_case}"
    mkdir -p "$REP_CFG/vix"
    if [ "$repair_case" = "empty" ]; then
        : > "$REP_CFG/vix/host-id"
    else
        printf '..\n' > "$REP_CFG/vix/host-id"
    fi
    rep_pids=()
    for i in 1 2 3 4 5 6 7 8; do
        (XDG_CONFIG_HOME="$REP_CFG" "$MEM_BIN" host-id > "$TMP/rep-${repair_case}-${i}.out") &
        rep_pids+=("$!")
    done
    for pid in "${rep_pids[@]}"; do
        wait "$pid" || fail "concurrent host-id repair ($repair_case) failed"
    done
    rep_disk="$(tr -d '[:space:]' < "$REP_CFG/vix/host-id")"
    [ -n "$rep_disk" ] && [ "$rep_disk" != ".." ] || fail "host-id repair ($repair_case) left invalid file: $rep_disk"
    for i in 1 2 3 4 5 6 7 8; do
        rep_got="$(tr -d '[:space:]' < "$TMP/rep-${repair_case}-${i}.out")"
        assert_eq "$rep_got" "$rep_disk" "concurrent host-id repair ($repair_case) caller $i diverged"
    done
done

# 2. Project-tier memory add & paths (stored under XDG_STATE_HOME so bootstrap updates never wipe it)
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Use strict bash everywhere") >/dev/null
proj_file="$XDG_STATE_HOME/vix/memory/default/${app_slug}/PROJECT.md"
host_a_file="$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts/pc-a.md"
[ -f "$proj_file" ] || fail "missing compiled PROJECT.md at $proj_file"
[ ! -d "$XDG_DATA_HOME/vix/memory" ] || fail "memory must not default under XDG_DATA_HOME/vix (bootstrap wipes that dir)"
[ -f "$host_a_file" ] || fail "missing host file at $host_a_file"
case "$(ls -ld "$XDG_STATE_HOME/vix/memory")" in drwx------*) ;; *) fail "memory root must be mode 700" ;; esac
case "$(ls -l "$proj_file")" in -rw-------*) ;; *) fail "PROJECT.md must be mode 600" ;; esac
grep -qF "Use strict bash everywhere" "$proj_file" || fail "PROJECT.md missing added note"

paths_main="$(cd "$HOME/personal/app" && "$MEM_BIN" paths)"
assert_eq "$paths_main" "$proj_file" "paths on main must return only PROJECT.md"

# 3. Work repo on feature branch -> isolated under 'work' profile + 2-tier PROJECT.md and features/<branch>/FEATURE.md
(cd "$HOME/dev/work/corp-app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Work project rule") >/dev/null
(cd "$HOME/dev/work/corp-app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add --feature "Auth token rotation note") >/dev/null
work_proj="$XDG_STATE_HOME/vix/memory/work/${corp_slug}/PROJECT.md"
work_feat="$XDG_STATE_HOME/vix/memory/work/${corp_slug}/features/${auth_fslug}/FEATURE.md"
[ -f "$work_proj" ] || fail "missing work PROJECT.md"
[ -f "$work_feat" ] || fail "missing work FEATURE.md"
if grep -qF "Auth token rotation note" "$work_proj"; then
    fail "feature note leaked into project memory"
fi
paths_feat="$(cd "$HOME/dev/work/corp-app" && "$MEM_BIN" paths)"
assert_eq "$paths_feat" "${work_proj}
${work_feat}" "paths on feature branch must return PROJECT.md then FEATURE.md"

# Distinct features whose sanitized names collide (feat/x vs feat-x) MUST get distinct FEATURE.md files
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add --feature "feat/x" "Slash feature note") >/dev/null
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add --feature "feat-x" "Hyphen feature note") >/dev/null
fx_slash_path="$(cd "$HOME/personal/app" && "$MEM_BIN" paths --feature "feat/x")"
fx_hyphen_path="$(cd "$HOME/personal/app" && "$MEM_BIN" paths --feature "feat-x")"
[ "$fx_slash_path" != "$fx_hyphen_path" ] || fail "feat/x and feat-x collided on FEATURE.md path: $fx_slash_path"
grep -qF "Slash feature note" "$fx_slash_path" || fail "feat/x missing its own note"
if grep -qF "Hyphen feature note" "$fx_slash_path"; then
    fail "feat-x note leaked into feat/x FEATURE.md"
fi
grep -qF "Hyphen feature note" "$fx_hyphen_path" || fail "feat-x missing its own note"
if grep -qF "Slash feature note" "$fx_hyphen_path"; then
    fail "feat/x note leaked into feat-x FEATURE.md"
fi

# Case-differing branches (feat/Auth vs feat/auth) MUST get distinct slugs & FEATURE.md files
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Upper Auth note" --feature feat/Auth) >/dev/null
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Lower auth note" --feature feat/auth) >/dev/null
auth_upper_show="$(cd "$HOME/personal/app" && "$MEM_BIN" show --feature feat/Auth)"
auth_lower_show="$(cd "$HOME/personal/app" && "$MEM_BIN" show --feature feat/auth)"
grep -qF "Upper Auth note" <<<"$auth_upper_show" || fail "feat/Auth missing its own note"
if grep -qF "Lower auth note" <<<"$auth_upper_show"; then
    fail "feat/auth note leaked into feat/Auth FEATURE.md"
fi
grep -qF "Lower auth note" <<<"$auth_lower_show" || fail "feat/auth missing its own note"
if grep -qF "Upper Auth note" <<<"$auth_lower_show"; then
    fail "feat/Auth note leaked into feat/auth FEATURE.md"
fi

# Very long feature name (250 chars) must bound readable prefix so hashed dir never hits ENAMETOOLONG
long_feat="feat/$(printf 'a%.0s' $(seq 1 245))"
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Long branch note" --feature "$long_feat") >/dev/null
long_feat_show="$(cd "$HOME/personal/app" && "$MEM_BIN" show --feature "$long_feat")"
grep -qF "Long branch note" <<<"$long_feat_show" || fail "long feature name note missing"

# Trailing --feature <name> after the note AND --feature "note" -p <profile> both parse cleanly
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Trailing flag note" --feature trail-feat) >/dev/null
trail_feat="$XDG_STATE_HOME/vix/memory/default/${app_slug}/features/${trail_fslug}/FEATURE.md"
[ -f "$trail_feat" ] || fail "trailing --feature <name> did not create FEATURE.md"
grep -qF "Trailing flag note" "$trail_feat" || fail "trailing --feature <name> note missing"
(cd "$HOME/dev/work/corp-app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add --feature "Option after note" -p work) >/dev/null
grep -qF "Option after note" "$work_feat" || fail "add --feature 'note' -p work misparsed note as feature name"

# External linked worktree of a work repo must still isolate memory under 'work' profile
git -C "$HOME/dev/work/corp-app" config user.name t
git -C "$HOME/dev/work/corp-app" config user.email t@example.invalid
git -C "$HOME/dev/work/corp-app" commit -q --allow-empty -m init
git -C "$HOME/dev/work/corp-app" worktree add -q "$HOME/personal/outside-work-wt" -b wt-mem
wt_paths="$(cd "$HOME/personal/outside-work-wt" && "$MEM_BIN" paths)"
case "$wt_paths" in */memory/work/*) ;; *) fail "external worktree of work repo must use work profile: $wt_paths" ;; esac

# show --feature (without explicit name) works cleanly and propagates invalid profile errors
show_feat="$(cd "$HOME/dev/work/corp-app" && "$MEM_BIN" show --feature)"
grep -qF "Auth token rotation note" <<<"$show_feat" || fail "show --feature missing feature note: $show_feat"
if (cd "$HOME/dev/work/corp-app" && "$MEM_BIN" show -p 'bad/x' >/dev/null 2>&1); then
    fail "show with invalid profile must fail closed"
fi

# Rejects path-traversal feature names like '.' and '..'
for bad_feat in "." ".."; do
    if (cd "$HOME/personal/app" && "$MEM_BIN" add --feature "$bad_feat" "escape" >/dev/null 2>&1); then
        fail "add --feature must reject '$bad_feat'"
    fi
done

# Sibling dir ~/dev/workshop must stay under 'default' profile, NOT 'work'
(cd "$HOME/dev/workshop/side" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Sibling note") >/dev/null
sib_paths="$(cd "$HOME/dev/workshop/side" && "$MEM_BIN" paths)"
case "$sib_paths" in */memory/default/*) ;; *) fail "sibling dir leaked into wrong profile: $sib_paths" ;; esac

# 4. Secret guard refuses storing tokens or private keys in memory
for fake_sec in \
    "token=ghp_""1234567890abcdef1234567890abcdef1234" \
    "-----BEGIN OPENSSH"" PRIVATE KEY-----" \
    "tskey-auth-""k1234567890abcdef" \
    "glpat-""1234567890abcdefghij"; do
    if (cd "$HOME/personal/app" && "$MEM_BIN" add "$fake_sec" >/dev/null 2>&1); then
        fail "vix memory add must refuse secret shape"
    fi
done

# 5. Pure P2P Tailscale peer discovery + custom hub.env exclusion + strict peer validation
mkdir -p "$XDG_CONFIG_HOME/vix"
cat > "$XDG_CONFIG_HOME/vix/hub.env" <<'EOF'
GCP_VM_NAME="my-custom-hub"
HUB_SSH="hubuser@my-custom-hub.tailnet.ts.net"
HUB_URL="https://my-custom-hub.tailnet.ts.net/"
EOF

STUB_BIN="$TMP/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cat <<'JSON'
{
  "Self": {"UserID": 42, "HostName": "pc-a", "DNSName": "pc-a.tailnet.ts.net."},
  "Peer": {
    "p_hub":      {"UserID": 42, "HostName": "agent-deck-hub", "DNSName": "agent-deck-hub.tailnet.ts.net.", "TailscaleIPs": ["100.64.0.1"], "Online": true,  "OS": "linux"},
    "p_cust_hub": {"UserID": 42, "HostName": "my-custom-hub",  "DNSName": "my-custom-hub.tailnet.ts.net.",  "TailscaleIPs": ["100.64.0.2"], "Online": true,  "OS": "linux"},
    "p_ip_hub":   {"UserID": 42, "HostName": "cloud-box",      "DNSName": "cloud-box.tailnet.ts.net.",      "TailscaleIPs": ["100.64.0.5"], "Online": true,  "OS": "linux"},
    "p_laptop":   {"UserID": 42, "HostName": "pc-b",           "DNSName": "pc-b.tailnet.ts.net.",           "TailscaleIPs": ["100.64.0.10"], "Online": true,  "OS": "linux"},
    "p_mac":      {"UserID": 42, "HostName": "mac-c",          "DNSName": "mac-c.tailnet.ts.net.",          "TailscaleIPs": ["100.64.0.11"], "Online": true,  "OS": "macOS"},
    "p_offline":  {"UserID": 42, "HostName": "pc-off",         "DNSName": "pc-off.tailnet.ts.net.",         "TailscaleIPs": ["100.64.0.12"], "Online": false, "OS": "linux"},
    "p_ios":      {"UserID": 42, "HostName": "iphone",         "DNSName": "iphone.tailnet.ts.net.",         "TailscaleIPs": ["100.64.0.13"], "Online": true,  "OS": "iOS"},
    "p_other":    {"UserID": 99, "HostName": "other-pc",       "DNSName": "other-pc.tailnet.ts.net.",       "TailscaleIPs": ["100.64.0.99"], "Online": true,  "OS": "linux"}
  }
}
JSON
EOF
chmod +x "$STUB_BIN/tailscale"

peers_out="$(PATH="$STUB_BIN:$PATH" "$MEM_BIN" peers)"
grep -qxF "pc-b.tailnet.ts.net" <<<"$peers_out" || fail "missing online linux peer pc-b: $peers_out"
grep -qxF "mac-c.tailnet.ts.net" <<<"$peers_out" || fail "missing online macOS peer mac-c: $peers_out"
for forbidden in agent-deck-hub my-custom-hub pc-off iphone other-pc; do
    if grep -q "$forbidden" <<<"$peers_out"; then
        fail "peers list must exclude $forbidden: $peers_out"
    fi
done

# Refuses explicit sync to default hub, custom hub, numbered hub, multi-@ spoofing, option-like peer, raw/shorthand/decimal/hex IP, or env-configured hub (with :port)
for bad_peer in \
    "user@agent-deck-hub.tailnet.ts.net" \
    "user@agent-deck-hub1.tailnet.ts.net" \
    "user@my-custom-hub.tailnet.ts.net" \
    "x@y@agent-deck-hub.tailnet.ts.net" \
    "-v" \
    "user@-oProxyCommand=x" \
    "user@100.64.0.1" \
    "user@100.64.1" \
    "user@1681915905" \
    "user@0x64400001"; do
    bad_err=""
    if bad_err="$(PATH="$STUB_BIN:$PATH" "$MEM_BIN" sync --dry-run --peer "$bad_peer" 2>&1)"; then
        fail "vix memory sync must refuse peer '$bad_peer'"
    fi
    grep -Eq 'invalid peer|refusing' <<<"$bad_err" || fail "unexpected error for peer '$bad_peer': $bad_err"
done
bad_err=""
if bad_err="$(PATH="$STUB_BIN:$PATH" VIX_HUB_SSH="u@env-hub.tailnet.ts.net" HUB_URL="https://port-hub.tailnet.ts.net:8443/" \
    "$MEM_BIN" sync --dry-run --peer "user@env-hub.tailnet.ts.net" 2>&1)"; then
    fail "vix memory sync must exclude inherited VIX_HUB_SSH"
fi
grep -qF 'refusing' <<<"$bad_err" || fail "expected refusal for inherited VIX_HUB_SSH: $bad_err"
bad_err=""
if bad_err="$(PATH="$STUB_BIN:$PATH" HUB_URL="https://port-hub.tailnet.ts.net:8443/" \
    "$MEM_BIN" sync --dry-run --peer "user@port-hub.tailnet.ts.net" 2>&1)"; then
    fail "vix memory sync must exclude inherited HUB_URL host with :port"
fi
grep -qF 'refusing' <<<"$bad_err" || fail "expected refusal for HUB_URL host with :port: $bad_err"

# Corrupt hub.env must fail closed instead of silently bypassing hub checks
cp "$XDG_CONFIG_HOME/vix/hub.env" "$TMP/hub.env.bak"
printf 'if then broken\n' > "$XDG_CONFIG_HOME/vix/hub.env"
if PATH="$STUB_BIN:$PATH" "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" --dry-run >/dev/null 2>&1; then
    fail "vix memory sync must fail closed on corrupt hub.env"
fi
mv "$TMP/hub.env.bak" "$XDG_CONFIG_HOME/vix/hub.env"

# Invalid or empty-after-parsing VIX_MEMORY_SYNC_PROFILES must fail closed
for bad_profs in "," "default,../work" "default,*"; do
    if PATH="$STUB_BIN:$PATH" VIX_MEMORY_SYNC_PROFILES="$bad_profs" \
        "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" --dry-run >/dev/null 2>&1; then
        fail "vix memory sync must reject invalid VIX_MEMORY_SYNC_PROFILES='$bad_profs'"
    fi
done

# Discovery failure (tailscale errors) must fail closed, never print 'No online peers' and exit 0
FAIL_TS_BIN="$TMP/fail-ts"
mkdir -p "$FAIL_TS_BIN"
cat > "$FAIL_TS_BIN/tailscale" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$FAIL_TS_BIN/tailscale"
if PATH="$FAIL_TS_BIN:$PATH" "$MEM_BIN" sync >/dev/null 2>&1; then
    fail "sync must fail closed when tailscale peer discovery fails"
fi

# 6. Bidirectional conflict-free P2P sync between pc-a and pc-b (resolving absolute remote path over ssh, zero $ in rsync args)
PC_B_MEM="$TMP/pc-b-mem"
mkdir -p "$PC_B_MEM/default/${app_slug}/hosts"
printf -- '- [2026-12-22 07:00Z] Remote note from pc-b\n' > "$PC_B_MEM/default/${app_slug}/hosts/pc-b.md"
chmod 644 "$PC_B_MEM/default/${app_slug}/hosts/pc-b.md"
# Seed pc-a's earlier prefix on pc-b so normal append-only sync succeeds and advances pc-b
cp "$host_a_file" "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md"
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Second pc-a note") >/dev/null

# Seed a symlink on pc-b to confirm sync ignores symlinks (--no-links) and compile_tier skips symlinks
ln -s /etc/hosts "$PC_B_MEM/default/${app_slug}/hosts/evil-link.md"
# Seed a local symlink inside hosts/ to confirm rebuild never follows symlinks
ln -s /etc/hosts "$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts/local-link.md"

cat > "$STUB_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-G" ]; then
    h="${2##*@}"
    case "$h" in
        hub-alias)      echo "hostname my-custom-hub.tailnet.ts.net" ;;
        cloudbox-alias) echo "hostname cloud-box.tailnet.ts.net" ;;
        ipv6-alias)     echo "hostname fd7a:115c:a1e0::1" ;;
        *)              echo "hostname $h" ;;
    esac
    exit 0
fi
echo "SSH_CALLED" >> "$TMP/ssh.log"
# Execute the REAL remote script via POSIX 'sh -s' reading stdin (enforcing fish/csh shell-agnostic invocation)
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift 2 ;;
        -*) shift ;;
        *)  shift; break ;;
    esac
done
if [ "$#" -ne 1 ] || [ "$1" != "sh -s" ]; then
    echo "stub ssh: remote command must be exact 'sh -s' for fish/csh compatibility, got: $*" >&2
    exit 2
fi
if [ -n "${FAKE_REMOTE_HOME:-}" ]; then
    exec env -i PATH="/usr/bin:/bin" HOME="$FAKE_REMOTE_HOME" \
        XDG_CONFIG_HOME="$FAKE_REMOTE_HOME/.config" \
        XDG_STATE_HOME="$FAKE_REMOTE_HOME/.local/state" \
        sh -s
else
    exec env -i PATH="/usr/bin:/bin" HOME="$TMP/fake-remote-empty-home" \
        XDG_CONFIG_HOME="$TMP/fake-remote-empty-home/.config" \
        XDG_STATE_HOME="$TMP/fake-remote-empty-home/.local/state" \
        VIX_MEMORY_DIR="$FAKE_REMOTE_MEM" \
        VIX_MEMORY_SYNC_PROFILES="${FAKE_REMOTE_PROFILES:-default}" \
        sh -s
fi
EOF
cat > "$STUB_BIN/rsync" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args=()
skip_next=0
is_push_stage=0
for a in "$@"; do
    if [ "$skip_next" -eq 1 ]; then
        skip_next=0
        continue
    fi
    if [ "$a" = "-e" ]; then
        skip_next=1
        continue
    fi
    case "$a" in
        --chmod=*[0-7]*)
            echo "stub rsync: numeric --chmod is unsupported on stock macOS rsync 2.6.9: $a" >&2
            exit 2
            ;;
        *:*'$'*)
            echo "stub rsync: remote path must be pre-resolved absolute path without $: $a" >&2
            exit 2
            ;;
        *:/?*)
            local_p="${a#*:}"
            case "$local_p" in
                */.vix-push-stage.*) is_push_stage=1 ;;
            esac
            args+=("$local_p")
            ;;
        *)
            args+=("$a")
            ;;
    esac
done
if [ "$is_push_stage" -eq 1 ] && [ -n "${TOCTOU_MUTATE_FILE:-}" ]; then
    printf '%b' "${TOCTOU_MUTATE_CONTENT:-}" > "$TOCTOU_MUTATE_FILE"
fi
exec /usr/bin/rsync "${args[@]}"
EOF
chmod +x "$STUB_BIN/ssh" "$STUB_BIN/rsync"

# SSH aliases resolving to a configured hub OR an IPv6 literal must be refused
for bad_alias in hub-alias ipv6-alias; do
    if TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
        "$MEM_BIN" sync --peer "$bad_alias" --dry-run >/dev/null 2>&1; then
        fail "sync must refuse SSH alias '$bad_alias'"
    fi
done

# Hub configured by raw Tailscale IP OR SSH alias in HUB_SSH must exclude cloud-box in BOTH peers discovery AND explicit --peer!
peers_ip_hub="$(PATH="$STUB_BIN:$PATH" HUB_SSH="u@100.64.0.5" "$MEM_BIN" peers)"
if grep -q "cloud-box" <<<"$peers_ip_hub"; then
    fail "peers discovery failed to exclude hub configured by IP 100.64.0.5: $peers_ip_hub"
fi
if PATH="$STUB_BIN:$PATH" HUB_SSH="u@100.64.0.5" "$MEM_BIN" sync --peer "u@cloud-box.tailnet.ts.net" --dry-run >/dev/null 2>&1; then
    fail "sync --peer failed to refuse hub configured by IP 100.64.0.5"
fi
peers_alias_hub="$(PATH="$STUB_BIN:$PATH" HUB_SSH="u@cloudbox-alias" "$MEM_BIN" peers)"
if grep -q "cloud-box" <<<"$peers_alias_hub"; then
    fail "peers discovery failed to exclude hub configured by SSH alias cloudbox-alias: $peers_alias_hub"
fi
if PATH="$STUB_BIN:$PATH" HUB_SSH="u@cloudbox-alias" "$MEM_BIN" sync --peer "u@cloud-box.tailnet.ts.net" --dry-run >/dev/null 2>&1; then
    fail "sync --peer failed to refuse hub configured by SSH alias cloudbox-alias"
fi
# Unmappable hub IP fails closed (never silently bypasses hub exclusion)
if PATH="$STUB_BIN:$PATH" HUB_SSH="u@100.64.0.250" "$MEM_BIN" sync --peer "u@pc-b.tailnet.ts.net" --dry-run >/dev/null 2>&1; then
    fail "unmappable hub IP must fail closed"
fi

# Validate ALL peers before syncing ANY peer (second peer is a hub -> zero SSH calls made!)
: > "$TMP/ssh.log"
if TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" --peer "user@agent-deck-hub.tailnet.ts.net" >/dev/null 2>&1; then
    fail "sync with one good peer and one hub peer must fail"
fi
[ ! -s "$TMP/ssh.log" ] || fail "sync contacted first peer before validating all peers"

# Safe default allowlist (VIX_MEMORY_SYNC_PROFILES unset) syncs ONLY 'default':
# neither local 'work' nor an unknown remote profile 'team' crosses the wire;
# also verifies a third host's longer local file (pc-c.md) is preserved when peer has an older prefix.
mkdir -p "$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts" \
         "$PC_B_MEM/team/git.internal.example-team-secret/hosts"
printf -- '- [2026-12-22 05:00Z] Secret team note\n' > "$PC_B_MEM/team/git.internal.example-team-secret/hosts/pc-b.md"
printf -- '- [2026-12-22 05:00Z] pc-c line 1\n' > "$PC_B_MEM/default/${app_slug}/hosts/pc-c.md"
printf -- '- [2026-12-22 05:00Z] pc-c line 1\n- [2026-12-22 05:30Z] pc-c line 2\n' \
    > "$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts/pc-c.md"
# Unset VIX_MEMORY_SYNC_PROFILES must exclude BOTH local work and remote unknown profile 'team'!
TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" \
    env -u USER "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null
[ ! -d "$PC_B_MEM/work" ] || fail "default sync with VIX_MEMORY_SYNC_PROFILES unset leaked work profile to peer"
[ ! -d "$XDG_STATE_HOME/vix/memory/team" ] || fail "default sync with VIX_MEMORY_SYNC_PROFILES unset pulled unknown remote profile 'team'"
grep -qF "pc-c line 2" "$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts/pc-c.md" \
    || fail "sync truncated longer local third-host file pc-c.md with peer's older prefix"
# Explicit caller env VIX_MEMORY_SYNC_PROFILES=default overrides persisted memory.env containing default,work
printf 'VIX_MEMORY_SYNC_PROFILES="default,work"\n' > "$XDG_CONFIG_HOME/vix/memory.env"
chmod 600 "$XDG_CONFIG_HOME/vix/memory.env"
TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" FAKE_REMOTE_PROFILES="default,work" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null
[ ! -d "$PC_B_MEM/work" ] || fail "memory.env overrode caller's VIX_MEMORY_SYNC_PROFILES=default and leaked work"
rm -f "$XDG_CONFIG_HOME/vix/memory.env"

# Mutual opt-in via REAL POSIX sh remote probe against a fake remote HOME with real memory.env!
REMOTE_PERSONAL_HOME="$TMP/remote-personal-home"
mkdir -p "$REMOTE_PERSONAL_HOME/.config/vix"
# No VIX_MEMORY_SYNC_PROFILES on personal peer -> probe returns default only, so work MUST NOT be pushed!
TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_HOME="$REMOTE_PERSONAL_HOME" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default,work" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null
[ ! -d "$REMOTE_PERSONAL_HOME/.local/state/vix/memory/work" ] \
    || fail "work profile leaked to a personal peer via real probe"
[ -f "$REMOTE_PERSONAL_HOME/.local/state/vix/memory/default/${app_slug}/hosts/pc-a.md" ] \
    || fail "default profile failed to sync to personal peer via real probe"
[ -f "$REMOTE_PERSONAL_HOME/.local/state/vix/memory/default/${app_slug}/PROJECT.md" ] \
    || fail "push did not compile PROJECT.md on personal peer"
for stg in "$REMOTE_PERSONAL_HOME/.local/state/vix/memory"/.vix-push-stage.*; do
    [ ! -e "$stg" ] || fail "push left staging dir behind on personal peer: $stg"
done

# When peer's memory.env sets custom VIX_MEMORY_DIR + VIX_MEMORY_SYNC_PROFILES=default,work -> work syncs into peer's custom dir!
REMOTE_WORK_HOME="$TMP/remote-work-home"
REMOTE_WORK_CUSTOM="$TMP/remote-work-custom-dir"
mkdir -p "$REMOTE_WORK_HOME/.config/vix"
cat > "$REMOTE_WORK_HOME/.config/vix/memory.env" <<EOF
VIX_MEMORY_DIR="$REMOTE_WORK_CUSTOM"
VIX_MEMORY_SYNC_PROFILES="default,work"
EOF
TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_HOME="$REMOTE_WORK_HOME" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default,work" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null
[ -f "$REMOTE_WORK_CUSTOM/work/${corp_slug}/hosts/pc-a.md" ] \
    || fail "real remote probe did not honor peer's VIX_MEMORY_DIR and VIX_MEMORY_SYNC_PROFILES=default,work"
[ -f "$REMOTE_WORK_CUSTOM/work/${corp_slug}/PROJECT.md" ] \
    || fail "push did not compile work PROJECT.md on peer"
[ -f "$REMOTE_WORK_CUSTOM/work/${corp_slug}/features/${auth_fslug}/FEATURE.md" ] \
    || fail "push did not compile work FEATURE.md on peer"
grep -qF "Auth token rotation note" "$REMOTE_WORK_CUSTOM/work/${corp_slug}/features/${auth_fslug}/FEATURE.md" \
    || fail "peer FEATURE.md missing pushed feature note"
for stg in "$REMOTE_WORK_CUSTOM"/.vix-push-stage.*; do
    [ ! -e "$stg" ] || fail "push left staging dir behind in custom peer dir: $stg"
done

# After sync: pc-a has BOTH notes compiled, pulled file is mode 600, pc-b received second pc-a note AND compiled PROJECT.md + FEATURE.md
grep -qF "Use strict bash everywhere" "$proj_file" || fail "pc-a lost its own note after sync"
grep -qF "Second pc-a note" "$proj_file" || fail "pc-a lost its second note after sync"
grep -qF "Remote note from pc-b" "$proj_file" || fail "pc-a did not merge pc-b note after sync"
if grep -qF "evil-link" "$proj_file" || grep -qF "local-link" "$proj_file"; then
    fail "memory compile or sync followed a symlink"
fi
[ ! -e "$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts/evil-link.md" ] \
    || fail "rsync pulled a symlink from remote peer"
case "$(ls -l "$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts/pc-b.md")" in -rw-------*) ;; *) fail "pulled host file must be mode 600" ;; esac
grep -qF "Second pc-a note" "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md" \
    || fail "push did not propagate pc-a.md to pc-b"
[ -f "$PC_B_MEM/default/${app_slug}/PROJECT.md" ] \
    || fail "push did not compile PROJECT.md directly on pc-b"
case "$(ls -l "$PC_B_MEM/default/${app_slug}/PROJECT.md")" in -rw-------*) ;; *) fail "peer PROJECT.md must be mode 600" ;; esac
grep -qF "Second pc-a note" "$PC_B_MEM/default/${app_slug}/PROJECT.md" \
    || fail "pc-b compiled PROJECT.md missing pushed pc-a note"
grep -qF "Remote note from pc-b" "$PC_B_MEM/default/${app_slug}/PROJECT.md" \
    || fail "pc-b compiled PROJECT.md missing pc-b own note"
if grep -qF "evil-link" "$PC_B_MEM/default/${app_slug}/PROJECT.md"; then
    fail "pc-b remote compile followed symlink evil-link.md"
fi
[ -f "$PC_B_MEM/default/${app_slug}/features/${trail_fslug}/FEATURE.md" ] \
    || fail "push did not compile FEATURE.md directly on pc-b"
grep -qF "Trailing flag note" "$PC_B_MEM/default/${app_slug}/features/${trail_fslug}/FEATURE.md" \
    || fail "pc-b compiled FEATURE.md missing pushed feature note"
for stg in "$PC_B_MEM"/.vix-push-stage.*; do
    [ ! -e "$stg" ] || fail "push left staging dir behind on pc-b: $stg"
done
# Profile filter kept 'work' profile strictly off the personal-only peer
if [ -d "$PC_B_MEM/work" ]; then
    fail "VIX_MEMORY_SYNC_PROFILES=default leaked work profile to peer"
fi

# 6b. Monotonic fast-forward, divergence protection (both push and pull), TOCTOU receiver check, and lost-store recovery:
# (i) Peer has a strict append-only extension of hosts/pc-a.md -> fast-forwards local pc-a.md cleanly
printf -- '- [2026-12-22 08:00Z] Peer extended pc-a history\n' >> "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md"
TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null
grep -qF "Peer extended pc-a history" "$host_a_file" || fail "sync did not fast-forward local own-host file when local was prefix of peer"

# (ii) Diverged own-host history where local is LONGER than peer (tests cmp branch!) -> refuses push, exits non-zero, preserves peer
cp "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md" "$TMP/pc-a-peer.bak"
printf -- '- [2026-12-22 08:10Z] Peer diverged branch\n' > "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md"
if TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null 2>&1; then
    fail "sync must fail closed on diverged own-host history (even when local is longer than peer)"
fi
grep -qF "Peer diverged branch" "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md" \
    || fail "sync overwrote diverged own-host file on peer"
mv "$TMP/pc-a-peer.bak" "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md"

# (iib) Receiver-side TOCTOU divergence (peer's hosts/pc-a.md diverges AFTER pull, BEFORE push install)
cp "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md" "$TMP/pc-a-toctou.bak"
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Local note racing TOCTOU") >/dev/null
toctou_err=""
if toctou_err="$(TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    TOCTOU_MUTATE_FILE="$PC_B_MEM/default/${app_slug}/hosts/pc-a.md" \
    TOCTOU_MUTATE_CONTENT='- [2026-12-22 10:00Z] Receiver diverged between pull and push\n' \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" 2>&1)"; then
    fail "sync must fail closed when receiver detects TOCTOU divergence during push install"
fi
grep -qF "divergence" <<<"$toctou_err" || fail "TOCTOU divergence must warn on stderr: $toctou_err"
grep -qF "Receiver diverged between pull and push" "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md" \
    || fail "receiver-side push overwrote diverged peer file during TOCTOU"
for stg in "$PC_B_MEM"/.vix-push-stage.*; do
    [ ! -e "$stg" ] || fail "TOCTOU failure left remote staging dir behind: $stg"
done
mv "$TMP/pc-a-toctou.bak" "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md"
# Sync once cleanly so peer catches up to the new local note before subsequent tests
TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null

# (iii) Pull protection: peer has a NEWER, SHORTER diverged foreign host file (pc-b.md after pc-b wiped store) -> must NOT overwrite local pc-b.md!
local_pc_b="$XDG_STATE_HOME/vix/memory/default/${app_slug}/hosts/pc-b.md"
printf -- '- [2026-12-22 07:30Z] Second precious pc-b note\n' >> "$local_pc_b"
printf -- '- [2026-12-22 09:00Z] Wiped short note\n' > "$PC_B_MEM/default/${app_slug}/hosts/pc-b.md"
sleep 1
touch "$PC_B_MEM/default/${app_slug}/hosts/pc-b.md"
if TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null 2>&1; then
    fail "sync must fail closed when peer presents a shorter diverged foreign host file"
fi
grep -qF "Second precious pc-b note" "$local_pc_b" || fail "pull destroyed local foreign host history with newer shorter file"
cp "$local_pc_b" "$PC_B_MEM/default/${app_slug}/hosts/pc-b.md"

# 6c. Recovery + atomic copy failure guard:
# (i) If cp fails during restore (disk full / I/O error), sync must abort non-zero and leave peer untouched!
rm -f "$host_a_file"
FAILCP_BIN="$TMP/failcp-bin"
mkdir -p "$FAILCP_BIN"
cat > "$FAILCP_BIN/cp" <<'EOF'
#!/usr/bin/env bash
echo "cp: simulated disk full" >&2
exit 1
EOF
chmod +x "$FAILCP_BIN/cp"
if TMP="$TMP" PATH="$FAILCP_BIN:$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null 2>&1; then
    fail "sync must fail closed when local cp fails during restore/fast-forward"
fi
grep -qF "Peer extended pc-a history" "$PC_B_MEM/default/${app_slug}/hosts/pc-a.md" \
    || fail "sync overwrote peer file after failed local cp"
[ ! -e "$host_a_file" ] || fail "failed atomic cp left partial destination file"

# (ii) Normal recovery: if local hosts/pc-a.md is wiped, sync restores it from peer instead of losing it
TMP="$TMP" PATH="$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" VIX_HOST_ID="pc-a" VIX_MEMORY_SYNC_PROFILES="default" \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" >/dev/null
grep -qF "Peer extended pc-a history" "$host_a_file" || fail "sync did not restore missing local own-host history from peer"
grep -qF "Peer extended pc-a history" "$proj_file" || fail "restored history not recompiled into PROJECT.md"

# 6d. Symlinked VIX_MEMORY_DIR still rebuilds PROJECT.md cleanly
ln -s "$XDG_STATE_HOME/vix/memory" "$TMP/mem-symlink"
rm -f "$proj_file"
VIX_MEMORY_DIR="$TMP/mem-symlink" "$MEM_BIN" rebuild
[ -s "$proj_file" ] || fail "rebuild did not descend into symlinked VIX_MEMORY_DIR"

# 6f. Portable noclobber lock fallback (no flock on PATH): successful add + stale dead-PID lock recovery + concurrent lock contention
NOFLOCK_BIN="$TMP/noflock-bin"
mkdir -p "$NOFLOCK_BIN"
for tool in bash sh git date mkdir rm rmdir chmod touch cat tr sed awk grep basename dirname mv cp od hostname cksum wc head cmp sleep sha256sum shasum openssl; do
    tpath="$(command -v "$tool" || true)"
    [ -n "$tpath" ] && ln -s "$tpath" "$NOFLOCK_BIN/$tool"
done
# Seed a stale lock file with a reaped dead child PID to verify automatic recovery
tier_app="$XDG_STATE_HOME/vix/memory/default/${app_slug}"
(true) &
dead_pid=$!
wait "$dead_pid"
printf '%s\n' "$dead_pid" > "$tier_app/.mem.lock.pid"
(cd "$HOME/personal/app" && PATH="$NOFLOCK_BIN" VIX_HOST_ID="pc-a" "$MEM_BIN" add "Added via noclobber lock fallback") >/dev/null
grep -qF "Added via noclobber lock fallback" "$proj_file" || fail "noclobber lock fallback failed to add note"
[ ! -e "$tier_app/.mem.lock.pid" ] || fail "noclobber lock fallback did not clean up .mem.lock.pid"
[ ! -e "$tier_app/.mem.reclaim.pid" ] || fail "noclobber lock fallback did not clean up .mem.reclaim.pid"

# Concurrent stale-lock reclamation under NOFLOCK_BIN: all parallel adds persist with zero stderr errors
(true) &
dead_pid=$!
wait "$dead_pid"
printf '%s\n' "$dead_pid" > "$tier_app/.mem.lock.pid"
: > "$TMP/noflock-conc.err"
nf_pids=()
for i in 1 2 3 4 5 6; do
    (cd "$HOME/personal/app" && PATH="$NOFLOCK_BIN" VIX_HOST_ID="pc-a" \
        "$MEM_BIN" add "Concurrent noclobber note ${i}" >/dev/null 2>> "$TMP/noflock-conc.err") &
    nf_pids+=("$!")
done
for pid in "${nf_pids[@]}"; do
    wait "$pid" || fail "concurrent NOFLOCK_BIN add failed"
done
[ ! -s "$TMP/noflock-conc.err" ] || fail "concurrent NOFLOCK_BIN add emitted stderr: $(cat "$TMP/noflock-conc.err")"
for i in 1 2 3 4 5 6; do
    grep -qF "Concurrent noclobber note ${i}" "$proj_file" || fail "concurrent NOFLOCK_BIN add lost note ${i}"
done
[ ! -e "$tier_app/.mem.lock.pid" ] || fail "concurrent NOFLOCK_BIN add left .mem.lock.pid behind"
[ ! -e "$tier_app/.mem.reclaim.pid" ] || fail "concurrent NOFLOCK_BIN add left .mem.reclaim.pid behind"

if (cd "$HOME/personal/app" && "$MEM_BIN" add >/dev/null 2>&1); then
    fail "add with no note must fail cleanly"
fi
VIX_MEMORY_PEERS=", ," PATH="$STUB_BIN:$PATH" "$MEM_BIN" sync --dry-run >/dev/null || fail "separator-only VIX_MEMORY_PEERS must not abort with unbound variable"

# 7. Repo with NO origin remote shares the exact same slug and PROJECT.md across linked worktrees
NOREMOTE="$HOME/personal/no-remote"
mkdir -p "$NOREMOTE"
git -C "$NOREMOTE" init -q -b main
git -C "$NOREMOTE" config user.name t
git -C "$NOREMOTE" config user.email t@example.invalid
git -C "$NOREMOTE" commit -q --allow-empty -m init
git -C "$NOREMOTE" worktree add -q "$HOME/personal/no-remote-wt" -b feat/local-wt
slug_main="$(cd "$NOREMOTE" && "$MEM_BIN" slug)"
slug_wt="$(cd "$HOME/personal/no-remote-wt" && "$MEM_BIN" slug)"
assert_eq "$slug_wt" "$slug_main" "worktree of no-remote repo must share project slug"
(cd "$NOREMOTE" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "No-remote project rule") >/dev/null
wt_proj_paths="$(cd "$HOME/personal/no-remote-wt" && "$MEM_BIN" paths)"
grep -qF "${slug_main}/PROJECT.md" <<<"$wt_proj_paths" || fail "worktree of no-remote repo missed PROJECT.md: $wt_proj_paths"

# 8. Feature named 'hosts' compiles cleanly without writing a stray features/PROJECT.md
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Hosts feature note" --feature hosts) >/dev/null
"$MEM_BIN" rebuild
[ -f "$XDG_STATE_HOME/vix/memory/default/${app_slug}/features/${hosts_fslug}/FEATURE.md" ] \
    || fail "feature named 'hosts' missing FEATURE.md"
[ ! -e "$XDG_STATE_HOME/vix/memory/default/${app_slug}/features/PROJECT.md" ] \
    || fail "rebuild wrote stray features/PROJECT.md for feature named 'hosts'"

# 9. paths --branch overrides branch selection while still returning PROJECT.md
(cd "$HOME/personal/app" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Branch B note" --feature feat/b) >/dev/null
b_paths="$(cd "$HOME/personal/app" && "$MEM_BIN" paths --branch feat/b)"
grep -qF "/PROJECT.md" <<<"$b_paths" || fail "paths --branch must include PROJECT.md: $b_paths"
grep -qF "/features/${feat_b_fslug}/FEATURE.md" <<<"$b_paths" || fail "paths --branch must include target FEATURE.md: $b_paths"
main_override="$(cd "$HOME/dev/work/corp-app" && "$MEM_BIN" paths --branch main)"
if grep -qF "FEATURE.md" <<<"$main_override"; then
    fail "paths --branch main on a feature branch must not include FEATURE.md: $main_override"
fi

# 10. enable-sync / disable-sync: refuses unpersisted env-only sync settings; isolated stubs never touch real crontab; embeds XDG paths
# enable-sync now probes peers: shadow any real tailscale so these tests never reach a real tailnet.
NOPEER_BIN="$TMP/nopeer-bin"
mkdir -p "$NOPEER_BIN"
printf '#!/usr/bin/env bash\necho %s\n' "'{\"Self\":{\"UserID\":42},\"Peer\":{}}'" > "$NOPEER_BIN/tailscale"
chmod +x "$NOPEER_BIN/tailscale"
export PATH="$NOPEER_BIN:$PATH"
SYSD_BIN="$TMP/sysd-bin"
mkdir -p "$SYSD_BIN"
cat > "$SYSD_BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "SYSTEMCTL $*" >> "$TMP/timer.log"
if [ "${FAKE_ENABLE_FAIL:-0}" = "1" ] && [ "${2:-}" = "enable" ]; then
    echo "Failed to enable unit" >&2
    exit 1
fi
exit 0
EOF
# Sentinel crontab stub: simulates normal 'no crontab for' on -l and fails test if disable-sync ever tries to mutate crontab
cat > "$SYSD_BIN/crontab" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-l" ]; then
    echo "no crontab for tester" >&2
    exit 1
fi
touch "$TMP/crontab-mutated"
exit 1
EOF
chmod +x "$SYSD_BIN/systemctl" "$SYSD_BIN/crontab"
# Isolate each unpersisted-env negative test (unset VIX_AUTO_PROFILE) and assert stderr names the exact offending variable!
err_out=""
if err_out="$(TMP="$TMP" PATH="$SYSD_BIN:$PATH" env -u VIX_AUTO_PROFILE VIX_MEMORY_SYNC_PROFILES="default" "$MEM_BIN" enable-sync 2>&1)"; then
    fail "enable-sync must refuse when VIX_MEMORY_SYNC_PROFILES is only set in shell env and not persisted in memory.env"
fi
grep -qF "VIX_MEMORY_SYNC_PROFILES" <<<"$err_out" || fail "stderr must name VIX_MEMORY_SYNC_PROFILES: $err_out"

if err_out="$(TMP="$TMP" PATH="$SYSD_BIN:$PATH" env -u VIX_AUTO_PROFILE VIX_HUB_SSH="u@unpersisted-hub.ts.net" "$MEM_BIN" enable-sync 2>&1)"; then
    fail "enable-sync must refuse when VIX_HUB_SSH is only set in shell env and not persisted in hub.env"
fi
grep -qF "VIX_HUB_SSH" <<<"$err_out" || fail "stderr must name VIX_HUB_SSH: $err_out"

if err_out="$(TMP="$TMP" PATH="$SYSD_BIN:$PATH" VIX_AUTO_PROFILE="team" "$MEM_BIN" enable-sync 2>&1)"; then
    fail "enable-sync must refuse when VIX_AUTO_PROFILE is only set in shell env and not persisted in config.env"
fi
grep -qF "VIX_AUTO_PROFILE" <<<"$err_out" || fail "stderr must name VIX_AUTO_PROFILE: $err_out"
printf 'VIX_MEMORY_SYNC_PROFILES="default"\n' > "$XDG_CONFIG_HOME/vix/memory.env"
chmod 600 "$XDG_CONFIG_HOME/vix/memory.env"
: > "$TMP/timer.log"
TMP="$TMP" PATH="$SYSD_BIN:$PATH" VIX_MEMORY_SYNC_PROFILES="default" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null
[ -f "$HOME/.config/systemd/user/vix-memory-sync.timer" ] || fail "enable-sync did not write systemd timer"
[ -f "$HOME/.config/systemd/user/vix-memory-sync.service" ] || fail "enable-sync did not write systemd service"
grep -qF 'Environment="PATH=' "$HOME/.config/systemd/user/vix-memory-sync.service" || fail "systemd service missing PATH"
grep -qF "XDG_CONFIG_HOME=${XDG_CONFIG_HOME}" "$HOME/.config/systemd/user/vix-memory-sync.service" || fail "systemd service missing XDG_CONFIG_HOME"
grep -qF "XDG_STATE_HOME=${XDG_STATE_HOME}" "$HOME/.config/systemd/user/vix-memory-sync.service" || fail "systemd service missing XDG_STATE_HOME"
# Trailing slash in XDG_CONFIG_HOME="$HOME/.config/" names the same dir and must NOT delete newly written units
: > "$TMP/timer.log"
TMP="$TMP" PATH="$SYSD_BIN:$PATH" XDG_CONFIG_HOME="$HOME/.config/" VIX_MEMORY_SYNC_PROFILES="default" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null
[ -f "$HOME/.config/systemd/user/vix-memory-sync.timer" ] || fail "trailing-slash XDG_CONFIG_HOME deleted newly written systemd timer"
[ -f "$HOME/.config/systemd/user/vix-memory-sync.service" ] || fail "trailing-slash XDG_CONFIG_HOME deleted newly written systemd service"
if grep -qF "SYSTEMCTL --user link " "$TMP/timer.log"; then
    fail "trailing-slash XDG_CONFIG_HOME unnecessarily linked default dir: $(cat "$TMP/timer.log")"
fi
TMP="$TMP" PATH="$SYSD_BIN:$PATH" "$MEM_BIN" disable-sync >/dev/null
[ ! -e "$TMP/crontab-mutated" ] || fail "disable-sync attempted to write crontab when crontab -l failed"
[ ! -e "$HOME/.config/systemd/user/vix-memory-sync.timer" ] || fail "disable-sync did not remove systemd timer"
[ ! -e "$HOME/.config/systemd/user/vix-memory-sync.service" ] || fail "disable-sync did not remove systemd service"

# Custom XDG_CONFIG_HOME distinct from $HOME/.config must clean up pre-upgrade HOME/.config units,
# link custom units, disable both timer and service on disable-sync, and fail closed on enable errors
CUSTOM_CFG="$TMP/custom-xdg-cfg"
mkdir -p "$CUSTOM_CFG/vix" "$HOME/.config/systemd/user"
printf 'VIX_MEMORY_SYNC_PROFILES="default"\n' > "$CUSTOM_CFG/vix/memory.env"
chmod 600 "$CUSTOM_CFG/vix/memory.env"
printf '[Unit]\nDescription=old\n' > "$HOME/.config/systemd/user/vix-memory-sync.service"
printf '[Unit]\nDescription=old\n' > "$HOME/.config/systemd/user/vix-memory-sync.timer"
: > "$TMP/timer.log"
TMP="$TMP" PATH="$SYSD_BIN:$PATH" XDG_CONFIG_HOME="$CUSTOM_CFG" VIX_MEMORY_SYNC_PROFILES="default" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null
[ -f "$CUSTOM_CFG/systemd/user/vix-memory-sync.timer" ] || fail "enable-sync did not honor custom XDG_CONFIG_HOME for systemd timer"
[ -f "$CUSTOM_CFG/systemd/user/vix-memory-sync.service" ] || fail "enable-sync did not honor custom XDG_CONFIG_HOME for systemd service"
[ ! -e "$HOME/.config/systemd/user/vix-memory-sync.timer" ] || fail "enable-sync did not clean up pre-upgrade HOME/.config timer"
[ ! -e "$HOME/.config/systemd/user/vix-memory-sync.service" ] || fail "enable-sync did not clean up pre-upgrade HOME/.config service"
grep -qF "SYSTEMCTL --user link ${CUSTOM_CFG}/systemd/user/vix-memory-sync.service ${CUSTOM_CFG}/systemd/user/vix-memory-sync.timer" "$TMP/timer.log" \
    || fail "enable-sync did not link custom XDG_CONFIG_HOME units into systemd manager: $(cat "$TMP/timer.log")"
grep -qF "XDG_CONFIG_HOME=${CUSTOM_CFG}" "$CUSTOM_CFG/systemd/user/vix-memory-sync.service" || fail "custom systemd service missing XDG_CONFIG_HOME"
if TMP="$TMP" FAKE_ENABLE_FAIL=1 PATH="$SYSD_BIN:$PATH" XDG_CONFIG_HOME="$CUSTOM_CFG" VIX_MEMORY_SYNC_PROFILES="default" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null 2>&1; then
    fail "enable-sync must fail closed when systemctl --user enable fails"
fi
: > "$TMP/timer.log"
TMP="$TMP" PATH="$SYSD_BIN:$PATH" XDG_CONFIG_HOME="$CUSTOM_CFG" "$MEM_BIN" disable-sync >/dev/null
grep -qF "SYSTEMCTL --user disable --now vix-memory-sync.timer vix-memory-sync.service" "$TMP/timer.log" \
    || fail "disable-sync did not disable both timer and linked service unit: $(cat "$TMP/timer.log")"
[ ! -e "$CUSTOM_CFG/systemd/user/vix-memory-sync.timer" ] || fail "disable-sync did not remove systemd timer under custom XDG_CONFIG_HOME"
[ ! -e "$CUSTOM_CFG/systemd/user/vix-memory-sync.service" ] || fail "disable-sync did not remove systemd service under custom XDG_CONFIG_HOME"

CRON_BIN="$TMP/cron-bin"
mkdir -p "$CRON_BIN"
printf '0 3 * * * /usr/local/bin/other-job\n' > "$TMP/fake-crontab"
cat > "$CRON_BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat > "$CRON_BIN/crontab" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-l" ]; then
    cat "$TMP/fake-crontab"
elif [ "${1:-}" = "-r" ]; then
    : > "$TMP/fake-crontab"
else
    cat > "$TMP/fake-crontab.new"
    mv -f "$TMP/fake-crontab.new" "$TMP/fake-crontab"
fi
EOF
chmod +x "$CRON_BIN/systemctl" "$CRON_BIN/crontab"
TMP="$TMP" PATH="$CRON_BIN:$PATH" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null
TMP="$TMP" PATH="$CRON_BIN:$PATH" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null
assert_eq "$(grep -c '# vix-memory-sync' "$TMP/fake-crontab")" "1" "enable-sync cron must be idempotent"
grep -qF 'PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin' "$TMP/fake-crontab" || fail "cron job missing explicit PATH"
grep -qF "XDG_CONFIG_HOME='${XDG_CONFIG_HOME}'" "$TMP/fake-crontab" || fail "cron job missing XDG_CONFIG_HOME"
grep -qF "XDG_STATE_HOME='${XDG_STATE_HOME}'" "$TMP/fake-crontab" || fail "cron job missing XDG_STATE_HOME"
grep -qF '/usr/local/bin/other-job' "$TMP/fake-crontab" || fail "enable-sync clobbered unrelated cron job"
TMP="$TMP" PATH="$CRON_BIN:$PATH" "$MEM_BIN" disable-sync >/dev/null
assert_eq "$(grep -c '# vix-memory-sync' "$TMP/fake-crontab" || true)" "0" "disable-sync did not remove cron job"
grep -qF '/usr/local/bin/other-job' "$TMP/fake-crontab" || fail "disable-sync clobbered unrelated cron job"

# Failing crontab -l (transient read error, not 'no crontab for') must abort enable-sync without overwriting crontab
BADCRON_BIN="$TMP/badcron-bin"
mkdir -p "$BADCRON_BIN"
cat > "$BADCRON_BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat > "$BADCRON_BIN/crontab" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-l" ]; then
    echo "crontab: permission denied" >&2
    exit 1
fi
touch "$TMP/badcron-wrote"
exit 1
EOF
chmod +x "$BADCRON_BIN/systemctl" "$BADCRON_BIN/crontab"
if TMP="$TMP" PATH="$BADCRON_BIN:$PATH" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null 2>&1; then
    fail "enable-sync must refuse to overwrite crontab when crontab -l fails with an error"
fi
[ ! -e "$TMP/badcron-wrote" ] || fail "enable-sync wrote crontab despite crontab -l failure"
if TMP="$TMP" PATH="$BADCRON_BIN:$PATH" "$MEM_BIN" disable-sync >/dev/null 2>&1; then
    fail "disable-sync must fail closed when crontab -l fails with a real error"
fi

# First-time enable with 'no crontab for <user>' on stderr installs cleanly without injecting stderr text
EMPTYCRON_BIN="$TMP/emptycron-bin"
mkdir -p "$EMPTYCRON_BIN"
cat > "$EMPTYCRON_BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat > "$EMPTYCRON_BIN/crontab" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-l" ]; then
    echo "no crontab for tester" >&2
    exit 1
fi
cat > "$TMP/empty-crontab.out"
EOF
chmod +x "$EMPTYCRON_BIN/systemctl" "$EMPTYCRON_BIN/crontab"
TMP="$TMP" PATH="$EMPTYCRON_BIN:$PATH" env -u VIX_AUTO_PROFILE "$MEM_BIN" enable-sync >/dev/null
grep -qF '# vix-memory-sync' "$TMP/empty-crontab.out" || fail "enable-sync failed on first-time 'no crontab for' user"
if grep -qF 'no crontab' "$TMP/empty-crontab.out"; then
    fail "enable-sync wrote crontab stderr warning into installed crontab"
fi
rm -f "$XDG_CONFIG_HOME/vix/memory.env"

# 11. Upgrade compatibility: legacy unhashed project & feature directories fall back read-only with a stderr migration warning
UPG_REPO="$HOME/personal/upgrade-repo"
mkdir -p "$UPG_REPO"
git -C "$UPG_REPO" init -q -b feat/upgrade-case
git -C "$UPG_REPO" remote add origin "git@github.com:ExampleOrg/UpgradeRepo.git"
legacy_proj_dir="$XDG_STATE_HOME/vix/memory/default/github.com-exampleorg-upgraderepo"
legacy_feat_dir="$legacy_proj_dir/features/feat-upgrade-case"
mkdir -p "$legacy_proj_dir/hosts" "$legacy_feat_dir/hosts"
printf '# vix Memory (Project)\n\n- legacy project note\n' > "$legacy_proj_dir/PROJECT.md"
printf -- '- [2026-12-22 01:00Z] legacy host pc-a note\n' > "$legacy_proj_dir/hosts/pc-a.md"
printf '# vix Memory (Feature)\n\n- legacy feature note\n' > "$legacy_feat_dir/FEATURE.md"
upg_err="$TMP/upgrade.err"
upg_paths="$(cd "$UPG_REPO" && "$MEM_BIN" paths 2>"$upg_err")"
grep -qxF "$legacy_proj_dir/PROJECT.md" <<<"$upg_paths" || fail "upgrade fallback missed legacy PROJECT.md: $upg_paths"
grep -qxF "$legacy_feat_dir/FEATURE.md" <<<"$upg_paths" || fail "upgrade fallback missed legacy FEATURE.md: $upg_paths"
grep -qF "$legacy_proj_dir/PROJECT.md" "$upg_err" || fail "upgrade fallback did not warn naming legacy PROJECT.md: $(cat "$upg_err")"
grep -qF "$legacy_feat_dir/FEATURE.md" "$upg_err" || fail "upgrade fallback did not warn naming legacy FEATURE.md: $(cat "$upg_err")"
if grep -qF "move hosts/*.md" "$upg_err"; then
    fail "upgrade warning must not advise moving hosts/*.md (could clobber same-host notes): $(cat "$upg_err")"
fi
grep -qF "every synced PC" "$upg_err" || fail "upgrade warning should remind removing legacy dir on every synced PC: $(cat "$upg_err")"
upg_show="$(cd "$UPG_REPO" && "$MEM_BIN" show 2>/dev/null)"
grep -qF "legacy project note" <<<"$upg_show" || fail "show did not display legacy project note: $upg_show"
grep -qF "legacy feature note" <<<"$upg_show" || fail "show did not display legacy feature note: $upg_show"
# Adding new notes under the SAME host-id preserves legacy hosts/pc-a.md intact and shows BOTH legacy and new notes
add_proj_err="$TMP/add-proj.err"
(cd "$UPG_REPO" && VIX_HOST_ID="pc-a" "$MEM_BIN" add "Migrated project note" >/dev/null 2>"$add_proj_err")
grep -qF "$legacy_proj_dir/PROJECT.md" "$add_proj_err" || fail "add did not warn about existing legacy PROJECT.md: $(cat "$add_proj_err")"
if grep -qF "migrate hosts/*.md" "$add_proj_err"; then
    fail "add warning must not advise moving hosts/*.md: $(cat "$add_proj_err")"
fi
grep -qF "legacy host pc-a note" "$legacy_proj_dir/hosts/pc-a.md" || fail "add clobbered legacy same-host file"
(cd "$UPG_REPO" && VIX_HOST_ID="pc-a" "$MEM_BIN" add --feature "Migrated feature note") >/dev/null 2>&1
: > "$upg_err"
upg_both_paths="$(cd "$UPG_REPO" && "$MEM_BIN" paths 2>"$upg_err")"
grep -qxF "$legacy_proj_dir/PROJECT.md" <<<"$upg_both_paths" || fail "legacy PROJECT.md disappeared after first add: $upg_both_paths"
grep -qxF "$legacy_feat_dir/FEATURE.md" <<<"$upg_both_paths" || fail "legacy FEATURE.md disappeared after first add: $upg_both_paths"
upg_both_show="$(cd "$UPG_REPO" && "$MEM_BIN" show 2>/dev/null)"
grep -qF "legacy project note" <<<"$upg_both_show" || fail "show dropped legacy project note after first add"
grep -qF "Migrated project note" <<<"$upg_both_show" || fail "show missing new project note after first add"
grep -qF "legacy feature note" <<<"$upg_both_show" || fail "show dropped legacy feature note after first add"
grep -qF "Migrated feature note" <<<"$upg_both_show" || fail "show missing new feature note after first add"
# Once legacy directory is removed after migration, only hashed paths remain with zero warning
rm -rf "$legacy_proj_dir"
: > "$upg_err"
upg_clean_paths="$(cd "$UPG_REPO" && "$MEM_BIN" paths 2>"$upg_err")"
[ ! -s "$upg_err" ] || fail "migrated hashed paths should not emit legacy warning after removing legacy dir: $(cat "$upg_err")"
grep -qF "/PROJECT.md" <<<"$upg_clean_paths" || fail "migrated hashed PROJECT.md missing: $upg_clean_paths"
grep -qF "/FEATURE.md" <<<"$upg_clean_paths" || fail "migrated hashed FEATURE.md missing: $upg_clean_paths"

# 11b. Upgrade compatibility for a NO-REMOTE repo (base code used <base>-<cksum>, HEAD uses <base>-<sha256>)
UPG_NOREM="$HOME/personal/upgrade-noremote"
mkdir -p "$UPG_NOREM"
git -C "$UPG_NOREM" init -q -b feat/local-upg
norem_cksum="$(printf '%s' "$UPG_NOREM" | cksum | awk '{print $1}')"
legacy_norem_dir="$XDG_STATE_HOME/vix/memory/default/upgrade-noremote-${norem_cksum}"
legacy_norem_feat="$legacy_norem_dir/features/feat-local-upg"
mkdir -p "$legacy_norem_dir/hosts" "$legacy_norem_feat/hosts"
printf '# vix Memory (Project)\n\n- legacy no-remote project note\n' > "$legacy_norem_dir/PROJECT.md"
printf '# vix Memory (Feature)\n\n- legacy no-remote feature note\n' > "$legacy_norem_feat/FEATURE.md"
: > "$upg_err"
norem_paths="$(cd "$UPG_NOREM" && "$MEM_BIN" paths 2>"$upg_err")"
grep -qxF "$legacy_norem_dir/PROJECT.md" <<<"$norem_paths" || fail "no-remote upgrade fallback missed legacy PROJECT.md: $norem_paths"
grep -qxF "$legacy_norem_feat/FEATURE.md" <<<"$norem_paths" || fail "no-remote upgrade fallback missed legacy FEATURE.md: $norem_paths"
grep -qF "$legacy_norem_dir/PROJECT.md" "$upg_err" || fail "no-remote upgrade fallback did not warn naming legacy PROJECT.md"
norem_show="$(cd "$UPG_NOREM" && "$MEM_BIN" show 2>/dev/null)"
grep -qF "legacy no-remote project note" <<<"$norem_show" || fail "no-remote show missed legacy project note"
grep -qF "legacy no-remote feature note" <<<"$norem_show" || fail "no-remote show missed legacy feature note"

# 12. SSH failures are explained with a fix, one bad peer never blocks the others, results are kept per peer.
SSHFAIL_BIN="$TMP/sshfail-bin"
mkdir -p "$SSHFAIL_BIN"
cat > "$SSHFAIL_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
target=""
i=1
while [ "$i" -le "$#" ]; do
    a="${!i}"
    case "$a" in
        -o|-p|-i|-l|-F) i=$((i + 2)); continue ;;
        -*) ;;
        *) target="$a"; break ;;
    esac
    i=$((i + 1))
done
host="${target##*@}"
if [ "${1:-}" = "-G" ]; then
    host="${2##*@}"
    echo "hostname $host"
    case "$2" in *@*) echo "user ${2%%@*}" ;; denied*|mac-c*) echo "user robot" ;; *) echo "user localuser" ;; esac
    exit 0
fi
echo "$*" >> "$TMP/sshfail.log"
# 12g: record whether the peer was already announced on stderr when real SSH work started.
if [ -n "${ANNOUNCE_ERR:-}" ]; then
    if grep -qF "$ANNOUNCE_WANT" "$ANNOUNCE_ERR"; then echo announced; else echo silent; fi >> "$TMP/announce.log"
fi
case "$host" in
    hk-unknown*) printf 'No ED25519 host key is known for %s and you have requested strict checking.\nHost key verification failed.\n' "$host" >&2; exit 255 ;;
    hk-changed*) printf '@@@@@@@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@@@@@@@@@\nThe fingerprint for the ED25519 key sent by the remote host is\nSHA256:AbCdEf0123456789+/xyz.\nHost key verification failed.\n' >&2; exit 255 ;;
    denied*|mac-c*) printf 'robot@%s: Permission denied (publickey).\n' "$host" >&2; exit 255 ;;
    down*)       printf 'ssh: connect to host %s port 22: Connection timed out\n' "$host" >&2; exit 255 ;;
    nodns*)      printf 'ssh: Could not resolve hostname %s: Name or service not known\n' "$host" >&2; exit 255 ;;
    odd*)        printf 'kex_exchange_identification: something weird\n' >&2; exit 255 ;;
    rfail*)      printf 'mkdir: cannot create directory: Permission denied\n' >&2; exit 1 ;;
    stagedrop*)
        # The probe works, then SSH drops while creating the push staging dir.
        if [ "${!#}" = "sh -s" ]; then
            script="$(cat)"
            case "$script" in *vix-push-stage*) printf 'Connection closed by %s port 22\n' "$host" >&2; exit 255 ;; esac
            printf '%s\n' "$script" | "$STUB_DIR/ssh" "$@"; exit $?
        fi ;;
esac
exec "$STUB_DIR/ssh" "$@"
EOF
# Log every transfer so tests can tell whether a command synced anything.
cat > "$SSHFAIL_BIN/rsync" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$TMP/sshfail-rsync.log"
exec "$STUB_DIR/rsync" "$@"
EOF
chmod +x "$SSHFAIL_BIN/ssh" "$SSHFAIL_BIN/rsync"
s12_out="$(TMP="$TMP" STUB_DIR="$STUB_BIN" PATH="$SSHFAIL_BIN:$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
    "$MEM_BIN" sync --peer "hk-unknown.tailnet.ts.net" --peer "hk-changed.tailnet.ts.net" --peer "denied.tailnet.ts.net" \
    --peer "down.tailnet.ts.net" --peer "nodns.tailnet.ts.net" --peer "odd.tailnet.ts.net" --peer "rfail.tailnet.ts.net" \
    --peer "user@pc-b.tailnet.ts.net" 2>&1)" || fail "sync must succeed when at least one peer synced: $s12_out"
s12_has() { grep -qF -- "$1" <<<"$s12_out" || fail "sync output missing '$1': $s12_out"; }
s12_has "Synced memory with user@pc-b.tailnet.ts.net"
s12_has "hk-unknown.tailnet.ts.net: this PC does not trust its SSH host key yet"
s12_has "run 'ssh hk-unknown.tailnet.ts.net' once in a terminal"
s12_has "hk-changed.tailnet.ts.net: its SSH host key CHANGED"
s12_has "ssh-keygen -R hk-changed.tailnet.ts.net"
s12_has "fingerprint ssh received: SHA256:AbCdEf0123456789+/xyz"
s12_has "denied.tailnet.ts.net refused this PC's SSH key (logging in as robot)"
s12_has "ssh-copy-id denied.tailnet.ts.net"
s12_has "down.tailnet.ts.net did not answer on SSH"
s12_has "tailscale ping down.tailnet.ts.net"
s12_has "nodns.tailnet.ts.net: the name does not resolve"
s12_has "kex_exchange_identification: something weird"
s12_has "rfail.tailnet.ts.net: SSH works, but the remote setup step failed (exit 1)"
if grep -qiE "StrictHostKeyChecking=(no|accept-new)|UserKnownHostsFile=/dev/null" <<<"$s12_out"; then
    fail "sync must never suggest weakening host key checks: $s12_out"
fi
grep -q "BatchMode=yes" "$TMP/sshfail.log" || fail "probe must keep BatchMode=yes"
[ -s "$TMP/sshfail-rsync.log" ] || fail "12a: expected the good peer's transfers in the rsync log"
if grep -qv "BatchMode=yes" "$TMP/sshfail.log"; then fail "every ssh call must keep BatchMode=yes: $(cat "$TMP/sshfail.log")"; fi

# 12b. status shows the last result per peer, in private files.
s12_status="$("$MEM_BIN" status)"
grep -E "^user@pc-b.tailnet.ts.net +[0-9T:-]+Z +ok$" <<<"$s12_status" >/dev/null || fail "status missing ok for pc-b: $s12_status"
grep -E "^denied.tailnet.ts.net +.* +auth-denied$" <<<"$s12_status" >/dev/null || fail "status missing auth-denied: $s12_status"
grep -E "^hk-changed.tailnet.ts.net +.* +host-key-changed$" <<<"$s12_status" >/dev/null || fail "status missing host-key-changed: $s12_status"
case "$(ls -ld "$XDG_STATE_HOME/vix/memory-sync-status")" in drwx------*) ;; *) fail "status dir must be 0700" ;; esac
case "$(ls -l "$XDG_STATE_HOME/vix/memory-sync-status/denied.tailnet.ts.net")" in -rw-------*) ;; *) fail "status file must be 0600" ;; esac

# 12c. check probes without syncing and fails when a peer is not ready.
: > "$TMP/sshfail.log"
: > "$TMP/sshfail-rsync.log"
# Inodes catch any rewrite: status writes always mv a fresh temp file into place.
s12_status_before="$(cd "$XDG_STATE_HOME/vix/memory-sync-status" && ls -lai && cat ./*)"
if s12_check="$(TMP="$TMP" STUB_DIR="$STUB_BIN" PATH="$SSHFAIL_BIN:$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
    "$MEM_BIN" check --peer "user@pc-b.tailnet.ts.net" --peer "denied.tailnet.ts.net" 2>&1)"; then
    fail "check must fail when a peer is not ready: $s12_check"
fi
grep -qF "ready: user@pc-b.tailnet.ts.net" <<<"$s12_check" || fail "check missing ready line: $s12_check"
grep -qF "ssh-copy-id denied.tailnet.ts.net" <<<"$s12_check" || fail "check missing auth fix: $s12_check"
if grep -qF "Synced memory" <<<"$s12_check"; then fail "check must not sync: $s12_check"; fi
[ ! -s "$TMP/sshfail-rsync.log" ] || fail "check must not transfer files: $(cat "$TMP/sshfail-rsync.log")"
[ "$(cd "$XDG_STATE_HOME/vix/memory-sync-status" && ls -lai && cat ./*)" = "$s12_status_before" ] \
    || fail "check must not write sync status"

# 12d. Discovered peers are not forced to the local username, so ~/.ssh/config User applies.
s12_dry="$(USER=localuser PATH="$STUB_BIN:$PATH" "$MEM_BIN" sync --dry-run)"
grep -qF "DRY-RUN P2P sync: pc-b.tailnet.ts.net " <<<"$s12_dry" || fail "discovered peer must be a bare host: $s12_dry"
if grep -qF "localuser@" <<<"$s12_dry"; then fail "discovered peer forced the local username: $s12_dry"; fi

# 12f. A drop while creating the push staging dir is reported as an SSH failure, with ssh's own line.
s12f_out="$(TMP="$TMP" STUB_DIR="$STUB_BIN" PATH="$SSHFAIL_BIN:$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
    "$MEM_BIN" sync --peer "stagedrop.tailnet.ts.net" 2>&1)" && fail "sync must fail when the only peer failed: $s12f_out"
grep -qF "failed to create remote push staging dir on stagedrop.tailnet.ts.net" <<<"$s12f_out" || fail "staging failure not named: $s12f_out"
grep -qF "stagedrop.tailnet.ts.net: SSH failed: Connection closed by stagedrop.tailnet.ts.net port 22" <<<"$s12f_out" \
    || fail "staging drop must show ssh's own error, not a remote exit code: $s12f_out"
grep -qF "ssh-error" "$XDG_STATE_HOME/vix/memory-sync-status/stagedrop.tailnet.ts.net" \
    || fail "staging failure must be recorded with its cause: $(cat "$XDG_STATE_HOME/vix/memory-sync-status/stagedrop.tailnet.ts.net")"

# 12g. Each peer is announced before its SSH work starts, so a slow peer does not look like a hang.
s12g_err="$TMP/12g.err"
rm -f "$TMP/announce.log"
s12g_out="$(TMP="$TMP" STUB_DIR="$STUB_BIN" PATH="$SSHFAIL_BIN:$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
    ANNOUNCE_ERR="$s12g_err" ANNOUNCE_WANT="Syncing with user@pc-b.tailnet.ts.net..." \
    "$MEM_BIN" sync --peer "user@pc-b.tailnet.ts.net" 2>"$s12g_err")" || fail "12g sync failed: $s12g_out $(cat "$s12g_err")"
[ -s "$TMP/announce.log" ] || fail "12g: the ssh stub never ran"
if grep -q silent "$TMP/announce.log"; then fail "sync must announce the peer before its first SSH call: $(cat "$TMP/announce.log")"; fi
grep -qF "Synced memory with user@pc-b.tailnet.ts.net" <<<"$s12g_out" || fail "12g: peer did not sync: $s12g_out"
s12g_check="$(TMP="$TMP" STUB_DIR="$STUB_BIN" PATH="$SSHFAIL_BIN:$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
    "$MEM_BIN" check --peer "user@pc-b.tailnet.ts.net" 2>&1)" || fail "12g check failed: $s12g_check"
grep -qF "Checking user@pc-b.tailnet.ts.net..." <<<"$s12g_check" || fail "check must announce the peer: $s12g_check"
s12g_dry="$(PATH="$STUB_BIN:$PATH" "$MEM_BIN" sync --dry-run --peer "user@pc-b.tailnet.ts.net" 2>&1)"
if grep -qF "Syncing with" <<<"$s12g_dry"; then fail "dry-run must not announce a sync: $s12g_dry"; fi

# 12e. enable-sync reports peers that are not ready but still enables the timer.
if ! s12_enable="$(TMP="$TMP" STUB_DIR="$STUB_BIN" PATH="$SYSD_BIN:$SSHFAIL_BIN:$STUB_BIN:$PATH" FAKE_REMOTE_MEM="$PC_B_MEM" \
    env -u VIX_AUTO_PROFILE -u VIX_MEMORY_SYNC_PROFILES "$MEM_BIN" enable-sync 2>&1)"; then
    fail "enable-sync must still enable when a peer is not ready: $s12_enable"
fi
grep -qF "mac-c.tailnet.ts.net refused this PC's SSH key" <<<"$s12_enable" || fail "enable-sync did not report the not-ready peer: $s12_enable"
grep -qF "not ready" <<<"$s12_enable" || fail "enable-sync did not summarize not-ready peers: $s12_enable"
[ -f "$XDG_CONFIG_HOME/systemd/user/vix-memory-sync.timer" ] || fail "enable-sync did not write the timer"
TMP="$TMP" PATH="$SYSD_BIN:$PATH" "$MEM_BIN" disable-sync >/dev/null

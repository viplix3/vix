# vix

A verification-first, multi-PC, multi-agent control plane for **Google Antigravity (`agy`)**, **Claude Code**, and **Codex**, with any number of named account profiles, unified under [`agent-deck`](https://github.com/asheshgoplani/agent-deck) over `tmux` and exposed privately to your phone via an always-on **GCP `e2-micro` hub + Tailscale Serve** (zero public ports, zero third-party cloud relays).

## Install & Quickstart

### Prerequisites

- **On each PC:** `git`, `jq`, `tmux`, `curl`, [Tailscale](https://tailscale.com/), and whichever agent CLIs you use (`agy`, `claude`, `codex`).
- **For the optional always-on cloud hub:** `gcloud` CLI authenticated to your Google Cloud project and **Tailscale Serve** enabled on your tailnet (keep **Tailscale Funnel OFF**).

### 1. Install on a PC

**Option A: One-line release install (no `git clone` required):**

```bash
curl -fsSL https://github.com/viplix3/vix/releases/latest/download/bootstrap.sh | bash
```

Pass any `install.sh` flags after `bash -s --` (e.g. `... | bash -s -- --no-plugins` or `--join-hub`). Re-run the same command later to upgrade.

**Option B: Git checkout (for contributors / 5-minute pull-only auto-sync on `main`):**

```bash
git clone https://github.com/viplix3/vix.git ~/vix
~/vix/install.sh --enable-auto-sync
```

Sign in once per machine with whichever CLIs you installed:

```bash
agy login
claude auth login
codex login
```

#### Multiple profiles (optional)

Add any number of named profiles (no manual TOML editing required):

```bash
vix account add <name>                    # adds claude and codex slots to config.toml
vix account add <name> claude             # or only selected tools
vix account ls                            # list the slots agent-deck reads
```

agent-deck is the only slot reader: `vix account ls` and the "slot already exists" check both ask `agent-deck accounts`, and `vix account add` lets agent-deck read the edited copy before saving it. agent-deck's parser also accepts a table added to an inline one, which strict TOML rejects, so `add` syntax-checks the copy with Python 3.11+ `tomllib` when present (without it, an awk guard catches an inline `profiles.<name>` at the root or under `[profiles]`). agy has no slots, since it always uses `~/.gemini` (see below).

This writes `[profiles.<name>.<tool>]` entries (`config_dir` for Claude and Codex) into `~/.config/agent-deck/config.toml` without overwriting existing slots. Select one with `-p <name>` (e.g. `vix claude -p <name>`) and sign in when the session first opens. `vix account ls` lists only Claude and Codex slots: a hand-written Antigravity slot is not shown, because agy (1.6.x) ignores `data_dir` and always uses `~/.gemini`.

To enforce automatic profile routing inside one directory tree (for work or proprietary repos), set both values in `~/.config/vix/config.env`:

```bash
VIX_AUTO_PROFILE_DIR="$HOME/dev/<dir>"   # default: ~/dev/work
VIX_AUTO_PROFILE="<name>"                # default: work
```

Inside `$VIX_AUTO_PROFILE_DIR` (including symlinks and external linked worktrees of repos inside it):
- `vix claude` automatically selects `--account $VIX_AUTO_PROFILE` and scrubs inherited `CLAUDE_CONFIG_DIR` / `CLAUDE_SECURESTORAGE_CONFIG_DIR`.
- `vix codex` automatically selects `--account $VIX_AUTO_PROFILE` when `agent-deck accounts --harness codex` lists that slot (scrubbing inherited `CODEX_HOME`), and **fails closed** otherwise so work code never silently hits a personal default login. Configure a slot with `vix account add <name> codex`. If agent-deck cannot read its `config.toml`, `vix codex` fails closed.
- `vix agy`, `vix dispatch agy`, and `vix review --by agy` (including auto-selected `agy` reviews from Claude Code) **always fail closed** there, even with `-p`: agy (1.6.x) ignores `ANTIGRAVITY_DATA_DIR`, the only knob an agent-deck profile slot sets, and always uses its default `~/.gemini` login, so it cannot be isolated to a work profile. With an opt-in it runs as the default login (no work memory, no auto remote control).
- Opt into the default login (only if it is approved for work code) with `--allow-default` or `VIX_ALLOW_DEFAULT_TOOLS=agy,codex` in `~/.config/vix/config.env`.
- For `claude` and `codex`, an explicit `-p <profile>` always wins on `vix <tool>`; outside `$VIX_AUTO_PROFILE_DIR` every tool uses its default login. Non-empty environment variables override `~/.config/vix/config.env` consistently across all `vix` commands and hooks.

#### Native remote sessions (Antigravity Web/Mobile & Claude Code app)

To make `vix agy` sessions appear in Antigravity Web/Mobile (`agy --remote-control`) and `vix claude` sessions appear in Claude Code Web/Mobile/Desktop (`claude --remote-control`), pass `--remote` (or `--remote-control`; Claude also accepts `--remote=<name>`) per session, or opt in by default in `~/.config/vix/config.env`:

```bash
VIX_REMOTE_CONTROL=1              # auto-enable on interactive `vix agy` and `vix claude` sessions
# Optional per-tool overrides (0 or 1):
# VIX_AGY_REMOTE_CONTROL=1
# VIX_CLAUDE_REMOTE_CONTROL=1
```

Safety defaults:
- Background sessions (`--bg`, including `vix dispatch` workers) do not auto-enable remote control unless `--remote` / `--remote-control` is passed explicitly.
- Pass `--no-remote` / `--no-remote-control` to disable it for a single session.
- Inside `$VIX_AUTO_PROFILE_DIR`, automatic remote control only activates when the session uses `$VIX_AUTO_PROFILE` (explicit `-p <other>` profiles or `--allow-default` sessions require an explicit `--remote` flag).

### 2. Add another PC to an existing hub (Linux or macOS)

1. Connect **Tailscale** on the new PC (same tailnet as your hub) and ensure an SSH server is running so the hub can SSH back in:
   - **Linux:** `sudo systemctl enable --now ssh` (or `sshd`), or enable Tailscale SSH (`sudo tailscale set --ssh`).
   - **macOS:** Enable **System Settings → General → Sharing → Remote Login**.
2. Install `vix` and join the hub (`join-hub.sh` **auto-discovers** your `agent-deck-hub` on Tailscale, authorizes the hub's SSH key, registers this PC, and saves `~/.config/vix/hub.env`):
   ```bash
   # Release install:
   curl -fsSL https://github.com/viplix3/vix/releases/latest/download/bootstrap.sh | bash -s -- --join-hub

   # Or from a git checkout:
   ~/vix/install.sh --enable-auto-sync --join-hub
   ```
   *(If your hub has a different SSH username, custom VM name, or uses a Tailscale tag/shared tailnet, pass `--hub <user>@<hub>.<tailnet>.ts.net`; run `tailscale status` to see the exact hostname.)*
3. **Get your Web UI login tokens** (never paste tokens into chats):

   | Which Web UI? | Command to get the bearer token (run on any joined PC) |
   | --- | --- |
   | **Cloud Hub Fleet UI** (`https://<hub>.<tailnet>.ts.net/`) | `vix hub-token` *(or `./hub/deploy-gcp.sh --token` via `gcloud`)* |
   | **This PC's Interactive Web UI** (`https://<pc>.<tailnet>.ts.net/`) | `vix token` |

### 3. Deploy a new always-on GCP hub (optional, one-time)

*(Paths below use `VIX_DIR=~/.local/share/vix` for release installs, or `~/vix` for a git checkout.)*

```bash
VIX_DIR="${VIX_HOME:-$HOME/.local/share/vix}"   # or ~/vix for a git checkout
"$VIX_DIR/hub/deploy-gcp.sh" --project <your-gcp-project-id>
# Defaults: --zone us-central1-a --name agent-deck-hub --machine-type e2-micro --disk-size 30GB
```

Then register your first PC and grab the hub login token:

```bash
"$VIX_DIR/join-hub.sh"
vix hub-token
```

Open `https://<vm-name>.<your-tailnet>.ts.net/` on your phone (with Tailscale connected) and paste the token → **Add to Home Screen** for PWA + Web Push notifications.

## Daily usage

```bash
vix                           # Open agent-deck TUI
vix <tool> [-p <profile>] [-g <group>] [--bg] [title]   # <tool>: agy, claude, or codex
vix agy my-task               # Launch & attach an Antigravity session (visible on hub web UI)
vix agy --remote my-task      # Also expose the session in Antigravity Web/Mobile (agy --remote-control)
vix claude --remote my-task   # Also expose the session in Claude Code Web/Mobile/Desktop (--remote-control)
vix claude -p <profile>       # Use a named profile (same flag for every tool)
vix codex -g "project"        # Launch into a named project/feature group
vix agy --bg my-task          # Launch in background without attaching
vix <tool> ls [--json]        # List only that tool's sessions
vix <tool> attach <name>      # Re-attach local terminal to a running session
vix <tool> rm [--force] <name>  # Stop and remove a session
vix verify                    # Run the current repo's deterministic checks & TDD tests
vix token                     # Print this PC's Tailscale web URL + bearer token
vix hub-token                 # Print the cloud hub's web URL + bearer token (over SSH)
vix --version                 # Print installed vix version
vix ls                        # List sessions across all tools
vix plan init "Ship v2"       # Track multi-step subagent progress live (vix plan show|watch)
vix dispatch claude -w feat/x -t w1 -m "..." --step 1 --wait
vix review                    # Run read-only cross-model /vix-verify (writes .git/vix-reviewed-sha)
vix fleet status              # Check online PCs registered on your hub
vix hooks install             # Install deterministic pre-commit / pre-push git hooks
vix memory add "note"         # Record 2-tier project/feature memory (pure P2P Tailscale sync)
vix memory sync               # Sync private memory directly across your online Tailscale PCs
vix memory check              # Check SSH to each peer; prints why it fails and the fix
vix memory status             # Last sync result per peer (the 5-minute timer writes it too)
vix update                    # Update vix (git sync or latest release)
vix --help                    # Show usage
```

## Verification-first orchestration (`/vixify`, `/vix-workflow` & `/vix-verify`)

- **`/vixify <rough prompt>`:** In any running Claude Code, agy, or codex session, the agent rewrites your rough prompt into a short brief (goal, context, constraints, done-when, verify-with, out of scope), prints it, copies it to your clipboard, and counts down before running it through `/vix-workflow`, `/vix-verify`, or `fleet-dispatch`. Press Esc to stop and paste the brief to edit it, or type a correction during the countdown. Set the wait with `/vixify --wait 60 ...` or `VIX_VIXIFY_DELAY=<seconds>` in `~/.config/vix/config.env` (default 20, `0` = no wait). (`vix` itself is the CLI only; there is no `/vix` skill.)
- **`vix plan` / `vix dispatch` (`/vix-workflow`, active by default via `rules/AGENTS.md`):** Deterministically tracks multi-step workflows in a shared live tree board (`vix plan show` / `vix plan watch` + compact status bar badge) and launches nested, worktree-isolated workers (`--parent`, `$VIX_AUTO_PROFILE_DIR` routing guardrail, TDD + Empirical Proof contract enforced in code).
- **`vix review` (`/vix-verify`):** Strictly read-only, cross-model verification pass auto-selecting the opposite CLI (`agy` <-> `claude`), enforcing `$VIX_AUTO_PROFILE_DIR` work isolation for both `claude` (`claude-work`) and `agy` (failing closed in work repos unless `--allow-default` / `VIX_ALLOW_DEFAULT_TOOLS=agy`, since agy cannot be profile-isolated), exiting `0` only on explicit `VERDICT: PASS`, and recording `.git/vix-reviewed-sha`.
- **`vix fleet` (`/fleet-dispatch`):** Runs exact-SHA commands across online Tailscale PCs in temporary detached worktrees with a unified pass/fail summary.
- **Guardrail hooks (`hooks/` & `vix hooks`):** `vix hooks install` (or `--global`) links deterministic `pre-commit` (blocks staged secrets, em-dashes, and failing `./checks/run.sh --fast`) and `pre-push` (blocks direct `main`/`master` pushes, optionally enforces clean `vix review` via `VIX_REQUIRE_REVIEW=1`). `install.sh` also registers `hooks/tool-guard.sh` as a Claude Code `PreToolUse` Bash hook to block `git push ... main`, `tmux kill-server` without an isolated `-L`/`-S` socket, and personal profile launches (`claude-personal`, `vix <tool> -p personal`, `vix dispatch <tool> -p personal`) inside `$VIX_AUTO_PROFILE_DIR`.
- **Pure P2P cross-PC memory (`vix memory`):** Stores private 2-tier project (`PROJECT.md`) and branch-scoped feature (`features/<branch>/FEATURE.md`) notes under `${XDG_STATE_HOME:-~/.local/state}/vix/memory/<profile>/<project-slug>/` using conflict-free per-host append files, syncs directly across your online Tailscale PCs over SSH + `rsync` (never stored in git repos or synced to cloud hubs; only `default` syncs unless you explicitly list additional profiles such as `VIX_MEMORY_SYNC_PROFILES="default,work"` in `~/.config/vix/memory.env`), reports each failing peer with its cause and fix (untrusted or changed host key, refused key, no answer, unknown name; host key checks are never weakened, and a different username per peer comes from `~/.ssh/config` `User`), and auto-injects relevant memory files via `--instructions-file` (sessions routed to `$VIX_AUTO_PROFILE` inside `$VIX_AUTO_PROFILE_DIR` inject that profile's memory automatically, while `--allow-default` skips work memory; disable with `--no-memory` or `VIX_MEMORY_AUTO_INJECT=0`).
- **Strike-2 Rule (`checks/`):** Any mistake seen twice graduates into an executable deterministic check with positive & negative TDD tests (repo-specific mistakes in that code repo's checks/CI/tests; universal cross-repo rules under `checks/rules/` in `vix`, enforced automatically by `vix verify` and CI).

## Architecture

```text
Phone PWA / Browser
  ├──(Tailscale HTTPS)──► GCP Always-On Hub (24/7 Fleet overview: online/offline PCs + sessions)
  │                          ├── SSH over Tailscale ──► Workstation (PC 1)
  │                          └── SSH over Tailscale ──► Laptop (PC 2)
  └──(Tailscale HTTPS)──► Each PC's agent-deck web UI (full clickable interactive terminals)
```

## What's included

- **`bin/vix` & `lib/vix-*.sh`:** single short CLI for every tool and profile (`vix <tool> [-p <profile>]`, `vix <tool> ls|attach|rm`, `vix account add|ls`, `vix plan`, `vix dispatch`, `vix review`, `vix fleet`, `vix hooks`, `vix memory`, `vix update`, `vix verify`, `vix token`, `vix hub-token`), with optional directory-based profile auto-routing for Claude and Codex (agy requires an opt-in) and legacy `~/.config/agent-ctl/` fallback.
- **`bin/claude-personal` & `bin/claude-work`:** `CLAUDE_CONFIG_DIR` wrappers kept for existing scripts and cross-agent handoffs.
- **`rules/AGENTS.md`:** generic global agent rules symlinked to `~/.claude/CLAUDE.md`, `$CLAUDE_WORK_CONFIG_DIR/CLAUDE.md`, every Claude account slot `agent-deck accounts` lists (which also get the Claude skills and settings), `~/.gemini/config/GEMINI.md`, and `~/.codex/AGENTS.md`.
- **`skills/shared/vixify`, `skills/shared/vix-workflow` & `skills/shared/vix-verify`:** Prompt improver, orchestrator & read-only cross-model Verifier skills installed across `agy`, Claude Code, and Codex (`~/.agents/skills`).
- **`skills/shared/fleet-dispatch`:** cross-PC parallelization skill discovering online PCs on your hub, syncing exact git SHAs, sharding tests/simulations, and aggregating results.
- **`skills/agy/handoff-claude` & `skills/claude/handoff-agy`:** bidirectional handoff & multi-turn session orchestration skills.
- **`checks/` & `tests/`:** deterministic rule engine (`checks/run.sh`, `checks/rules/*.sh`, `checks/repeat-mistakes.md`) and zero-dependency bash TDD suite (`tests/run.sh`).
- **`bin/agy-statusline.sh` & `claude/statusline-command.sh`:** portable Linux/macOS Powerline status bars (`cwd`, `git`, `model`, `effort`, `ctx%`, `5h%`, `7d%`).
- **`bootstrap.sh` & `install.sh`:** SHA-256-verified one-line release installer + idempotent machine setup.
- **`hub/deploy-gcp.sh`, `join-hub.sh` & `sync.sh`:** one-command Always-Free GCP `e2-micro` hub deployment (auto-updates enabled by default), auto-discovering PC onboarding, and pull-only `main` sync.
- **`tmux/tmux.conf`:** TrueColor (`*:RGB`), `allow-passthrough`, mouse scrolling, clipboard, and `extended-keys`.

## Hub management

```bash
VIX_DIR="${VIX_HOME:-$HOME/.local/share/vix}"      # or ~/vix for a git checkout
vix hub-token                                       # Print hub web token from any joined PC
"$VIX_DIR/hub/deploy-gcp.sh" --token                # Print hub web token via gcloud
"$VIX_DIR/hub/deploy-gcp.sh" --rotate-token         # Rotate token blind (invalidates old token)
"$VIX_DIR/hub/deploy-gcp.sh" --update-binary <bin>  # Upload fork binary, enable remote_control, pause auto-update
"$VIX_DIR/hub/deploy-gcp.sh" --remove-pc <name>     # Remove a PC from hub + --stream-remotes
"$VIX_DIR/hub/deploy-gcp.sh" --destroy              # Delete the GCP VM
```

## Security notes

- **No secrets in git:** OAuth tokens, `.credentials.json`, `~/.claude.json`, `~/.config/vix/hub.env`, and `web-default-token` are never committed and are scanned by `checks/rules/02-no-secrets.sh` in CI.
- **Zero public web ports:** `deploy-gcp.sh` leaves GCP HTTP/HTTPS firewall tags off and serves `agent-deck-web` strictly over private Tailscale Serve (`127.0.0.1:8420`). Never enable Tailscale Funnel. Both fresh deploys and plain redeploys on existing hubs lacking an explicit `remote_control` key enable `[web] remote_control = true` by default (enabling remote session control and SSH terminals on builds that support it); set `remote_control = false` in `~/.config/agent-deck/config.toml` beforehand to keep remote sessions read-only (preserved across plain redeploys).
- **Hub stays stateless:** No source repositories or AI credentials need to live on the GCP VM; all code executes locally on your workstations over SSH.

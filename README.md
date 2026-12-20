# agent-ctl

A portable, multi-PC, multi-agent control setup for **Google Antigravity (`agy`)**, **Claude Code** (personal + work profiles), and **Codex** — unified under [`agent-deck`](https://github.com/asheshgoplani/agent-deck) over `tmux` and exposed privately to your phone via an always-on **GCP `e2-micro` hub + Tailscale Serve** (zero public ports, zero third-party cloud relays).

```text
Phone PWA / Browser
  ├──(Tailscale HTTPS)──► GCP Always-On Hub (24/7 Fleet overview: online/offline PCs + sessions)
  │                          ├── SSH over Tailscale ──► Workstation (PC 1)
  │                          └── SSH over Tailscale ──► Laptop (PC 2)
  └──(Tailscale HTTPS)──► Each PC's agent-deck web UI (full clickable interactive terminals)
```

## What's included

- **`bin/agctl`** — single short launcher (`agctl`, `agctl agy`, `agctl claude`, `agctl work`, `agctl personal`, `agctl codex`, `--bg`, `agctl ls`, `agctl rm`). Automatically picks your `work` Claude profile inside `$AGENT_CTL_WORK_DIR` (default `~/dev/work`) and `personal` elsewhere.
- **`bin/claude-personal` & `bin/claude-work`** — executable `CLAUDE_CONFIG_DIR` wrappers so non-interactive shells and agent-to-agent handoffs never mix personal and work accounts.
- **`bin/agy-statusline.sh` & `claude/statusline-command.sh`** — portable Linux/macOS Powerline status bars (`cwd`, `git`, `model`, `effort`, `ctx%`, `5h%`, `7d%`).
- **`skills/agy/handoff-claude` & `skills/claude/handoff-agy`** — bidirectional handoff & multi-turn orchestration skills (`agent-deck launch/show/output/send`, `-p` one-shots, and `.handoff/current.md`).
- **`skills/shared/fleet-dispatch`** — cross-PC parallelization skill (available to both `agy` and `claude`): discovers online PCs on your hub, syncs exact git SHAs, shards tests/simulations across machines in parallel, monitors completion, and aggregates results.
- **`tmux/tmux.conf`** — TrueColor (`*:RGB`), `allow-passthrough`, mouse scrolling, clipboard, and `extended-keys`.
- **`hub/deploy-gcp.sh`** — one-command GCP `e2-micro` (Always-Free-eligible) cloud hub deployment with **auto-updates enabled by default** (`agent-deck-autoupdate.timer` + automatic `agent-deck-web.service` restart drop-in, `tailscale set --auto-update`, and Ubuntu `unattended-upgrades`), plus token retrieval/rotation, remote PC removal, and teardown.
- **`join-hub.sh` & `sync.sh`** — one-command PC onboarding to your hub + optional 5-minute conflict-safe two-way git auto-sync.

## Prerequisites

- **On each workstation:** `git`, `jq`, `tmux`, `curl`, [Tailscale](https://tailscale.com/), and whichever agent CLIs you use (`agy`, `claude`, `codex`).
- **To deploy the optional always-on cloud hub:** `gcloud` CLI authenticated to your Google Cloud project, and **Tailscale Serve** enabled on your tailnet (keep **Tailscale Funnel OFF** — never expose coding agents to the public internet).

## Quickstart

### 1. Set up your first PC

```bash
git clone https://github.com/viplix3/agent-ctl.git ~/agent-ctl
~/agent-ctl/install.sh --enable-auto-sync
agy login && claude-personal auth login && claude-work auth login
```

*(Optional)* Customize your work directory / profile slot in `~/.config/agent-ctl/config.env`:

```bash
AGENT_CTL_WORK_DIR="$HOME/dev/my-company"
AGENT_CTL_WORK_ACCOUNT="work"
CLAUDE_WORK_CONFIG_DIR="$HOME/.claude-work"
```

### 2. Deploy the always-on GCP hub (optional, for 24/7 phone access across PCs)

```bash
~/agent-ctl/hub/deploy-gcp.sh --project <your-gcp-project-id>
# Defaults: --zone us-central1-a --name agent-deck-hub --machine-type e2-micro --disk-size 30GB
```

Then:
1. Print your private login token locally (never paste tokens into chats):
   ```bash
   ~/agent-ctl/hub/deploy-gcp.sh --token
   ```
2. Open your hub URL (`https://<vm-name>.<your-tailnet>.ts.net/`) in your phone's browser (with Tailscale connected) → **Add to Home Screen** (PWA + Web Push notifications).
3. Register this PC with the hub:
   ```bash
   ~/agent-ctl/join-hub.sh
   ```

### 3. Add any additional PC (Linux or macOS)

*(On macOS, enable **System Settings → General → Sharing → Remote Login** first.)*

```bash
git clone https://github.com/viplix3/agent-ctl.git ~/agent-ctl
~/agent-ctl/install.sh --enable-auto-sync --join-hub
agy login && claude-personal auth login && claude-work auth login
```

## Daily usage

```bash
agctl                         # Open agent-deck TUI
agctl agy [title]             # Launch & attach Antigravity session (visible on phone)
agctl agy -g "project"        # Launch into a named project/feature group
agctl claude [title]          # Auto-picks work profile under $AGENT_CTL_WORK_DIR, else personal
agctl work [title]            # Explicit work Claude profile (--auto-mode)
agctl personal [title]        # Explicit personal Claude profile (--auto-mode)
agctl codex [title]           # Launch & attach Codex
agctl agy --bg [title]        # Launch in background without attaching
agctl token                   # Print this PC's Tailscale web URL + bearer token (local only)
agctl ls                      # List sessions
agctl attach <name>           # Re-attach local terminal to a running session
agctl rm [--force] <name>     # Stop and remove a session
```

> **Hub vs. per-PC URLs:** Your cloud hub (`https://<hub>.<tailnet>.ts.net/`) is your 24/7 Fleet dashboard showing which PCs are online/offline and what's running across them. To open a clickable interactive terminal from your phone or another browser, bookmark each PC's own Tailscale Serve URL (`https://<pc>.<tailnet>.ts.net/`, auto-configured by `install.sh`; run `agctl token` on that PC once to sign in).

## Hub management

```bash
~/agent-ctl/hub/deploy-gcp.sh --token              # Print hub web token locally
~/agent-ctl/hub/deploy-gcp.sh --rotate-token       # Rotate token blind (invalidates old token)
~/agent-ctl/hub/deploy-gcp.sh --remove-pc <name>   # Remove a PC from hub + --stream-remotes
~/agent-ctl/hub/deploy-gcp.sh --destroy            # Delete the GCP VM
```

## Security notes

- **No secrets in git:** OAuth tokens, `.credentials.json`, `~/.claude.json`, `~/.config/agent-ctl/hub.env`, and `web-default-token` are never committed.
- **Zero public web ports:** `deploy-gcp.sh` leaves GCP HTTP/HTTPS firewall tags off and serves `agent-deck-web` strictly over private Tailscale Serve (`127.0.0.1:8420`). Never enable Tailscale Funnel.
- **Hub stays stateless:** No source repositories or AI credentials need to live on the GCP VM; all code executes locally on your workstations over SSH.

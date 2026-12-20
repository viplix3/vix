---
name: handoff-claude
description: >-
  Hand off or delegate tasks from Antigravity to Claude Code (work
  `claude-work` or personal `claude-personal`), coordinate live multi-turn
  sessions via `agent-deck`, resume a Claude session, or write/read a shared
  `.handoff/current.md` brief. Use whenever the user asks to send a task to
  Claude, get a second opinion from Claude, or pick up work handed off from
  Claude.
---

# Handoff to Claude Code

Use the executable wrappers in `~/.local/bin/` so profile isolation works reliably from non-interactive shells:

- **Work / Enterprise**: `claude-work` (`CLAUDE_CONFIG_DIR=${CLAUDE_WORK_CONFIG_DIR:-~/.claude-work}`)
- **Personal**: `claude-personal` (`~/.claude`)

## 1. Choose the Right Profile (Guardrail)

- Inside `$AGENT_CTL_WORK_DIR` (default `~/dev/work`) or any proprietary/work repository: **always default to `work` / `claude-work`**. Never send proprietary code to `personal` / `claude-personal` unless the user explicitly overrides this.
- Outside work repositories: default to `personal` / `claude-personal` unless the user specifies `work`. If unsure, ask before running.

## 2. Agent Deck Orchestration (Preferred for Multi-Turn / Phone-Visible Work)

When `agent-deck` is installed (with `agent-deck notify-daemon` running) and the user wants you to spin up and coordinate a live Claude session visible on the web/phone hub:

```bash
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
agent-deck launch . -c claude --account work --auto-mode \
  -t "<short-task-title>" \
  -m "<clear task, relevant file paths, constraints, and expected output>"
agent-deck session wait "<short-task-title>" --since "$ts"
agent-deck session output "<short-task-title>" --json
```

- Pass `-w <branch> -b` on `launch` when editing in parallel with your own changes (git worktree isolation).
- Do not instruct Claude to omit extra lines (e.g., avoid "reply with ONLY one word") when using `session wait`, because `agent-deck` appends a completion marker (`===AGENTDECK_DONE===`) that `session wait` tracks.
- For follow-up rounds in the same Claude session:
  ```bash
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  agent-deck session send "<short-task-title>" --defer-if-busy "<follow-up instructions>"
  agent-deck session wait "<short-task-title>" --since "$ts"
  agent-deck session output "<short-task-title>" --json
  ```
- When finished: stop temporary workers (`agent-deck session stop "<short-task-title>"`) or leave open if the user wants to inspect/attach on their phone.

## 3. Direct One-Shot Delegation (`-p` Print Mode)

Use `-p` for quick read-only second opinions or when `agent-deck` is unavailable:

```bash
# Read-only review / analysis / planning
claude-work -p "<task + context>" --permission-mode plan --output-format json

# Implementation / edits
claude-work -p "<task + acceptance criteria>" --permission-mode acceptEdits --output-format json

# Follow-up in the same Claude session
claude-work -p "<follow-up>" --resume "<session_id>" --permission-mode plan --output-format json
```

Report back: which profile was used, a summary of `result` (and any `permission_denials`), and `session_id` so the user can resume interactively.

## 4. Manual Handoff Brief (`.handoff/current.md`)

1. Exclude `.handoff/` locally in git without touching tracked `.gitignore`:
   ```bash
   git rev-parse --git-dir >/dev/null 2>&1 && grep -qxF '.handoff/' "$(git rev-parse --git-dir)/info/exclude" || echo '.handoff/' >> "$(git rev-parse --git-dir)/info/exclude"
   ```
2. Write `.handoff/current.md` with: Goal & Acceptance Criteria, Current State & Files Modified, Key Decisions & Dead Ends, Exact Next Step, and Verification Command.
3. If picking up work from Claude Code, read `.handoff/current.md` first.

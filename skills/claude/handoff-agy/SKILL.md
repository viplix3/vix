---
name: handoff-agy
description: >-
  Hand off or delegate tasks from Claude Code to Google Antigravity (`agy`),
  coordinate live multi-turn sessions via `agent-deck`, resume an Antigravity
  conversation, or write/read a shared `.handoff/current.md` brief. Use
  whenever the user asks to send a task to Antigravity/agy, get a second
  opinion from Antigravity, or pick up work handed off from Antigravity.
---

# Handoff to Antigravity (`agy`)

Delegate tasks to the local Antigravity CLI (`agy`) from the target repository directory so Antigravity picks up `AGENTS.md`, `GEMINI.md`, and git context automatically.

## 1. Agent Deck Orchestration (Preferred for Multi-Turn / Phone-Visible Work)

When `agent-deck` is installed (with `agent-deck notify-daemon` running) and the user wants you to spin up and coordinate a live Antigravity session visible on the web/phone hub:

```bash
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
agent-deck launch . -c antigravity --assert-done \
  -t "<short-task-title>" \
  -m "<clear task, relevant file paths, constraints, and expected output>"
agent-deck session wait "<short-task-title>" --since "$ts"
agent-deck session output "<short-task-title>" --json
```

- Pass `-w <branch> -b` on `launch` when editing in parallel with your own changes (git worktree isolation).
- Do not instruct `agy` to omit extra lines when using `session wait` (the `===AGENTDECK_DONE===` marker is required for `session wait`).
- For follow-up rounds in the same Antigravity session:
  ```bash
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  agent-deck session send "<short-task-title>" --defer-if-busy "<follow-up instructions>"
  agent-deck session wait "<short-task-title>" --since "$ts"
  agent-deck session output "<short-task-title>" --json
  ```
- When finished: stop temporary workers (`agent-deck session stop "<short-task-title>"`) or leave open if the user wants to inspect it on their phone.

## 2. Direct One-Shot Delegation (`agy -p` Print Mode)

Use `agy -p` for quick read-only second opinions or when `agent-deck` is unavailable:

```bash
# Read-only review / analysis / planning
agy -p "<task + context>" --mode plan --output-format json

# Implementation / edits
agy -p "<task + acceptance criteria>" --mode accept-edits --output-format json

# Follow-up in the same Antigravity conversation
agy -p "<follow-up>" -r "<conversation_id>" --mode plan --output-format json
```

Report back: a summary of `response` and `conversation_id` so the user can open it interactively via `agy -r <conversation_id>`.

## 3. Manual Handoff Brief (`.handoff/current.md`)

1. Exclude `.handoff/` locally in git without touching tracked `.gitignore`:
   ```bash
   git rev-parse --git-dir >/dev/null 2>&1 && grep -qxF '.handoff/' "$(git rev-parse --git-dir)/info/exclude" || echo '.handoff/' >> "$(git rev-parse --git-dir)/info/exclude"
   ```
2. Write `.handoff/current.md` with: Goal & Acceptance Criteria, Current State & Files Modified, Key Decisions & Dead Ends, Exact Next Step, and Verification Command.
3. If picking up work from Antigravity, read `.handoff/current.md` first.

# `/vixify`: improve a rough prompt, review on a timer, then run (short design)

## Intent

The user gets much better results when a rough prompt is rewritten into a proper brief before an
agent acts on it. Today that takes a manual hop (rough prompt to Claude, copy the improved prompt
into a new agent). `/vixify` does that hop inside the session the user is already in.

`vix` is the CLI only; no skill or slash command is named `vix`.

## Goals

- Rename the workflow skill `skills/shared/vix` to `skills/shared/vix-workflow` (`/vix-workflow`).
  Agents still apply it automatically on non-trivial tasks (rules/AGENTS.md), and the user can type it.
- Add `skills/shared/vixify` (`/vixify <rough prompt>`), linked into Claude Code, agy, and codex by the
  existing `install.sh` loop:
  1. The current agent rewrites the prompt using the conversation and the repo: goal, relevant
     files, constraints, acceptance criteria, verification commands, out of scope.
  2. It prints the improved prompt and copies it to the clipboard.
  3. It counts down (default 20 s) so the user can read it. Esc stops it (then paste, edit, Enter);
     a correction typed during the countdown is applied before starting.
  4. It runs the improved prompt, handing off to `/vix-workflow` (code changes), `/vix-verify`
     (reviews), or `fleet-dispatch` (multi-PC), or just runs it for small tasks. Naming a skill in
     the rough prompt picks it.

## Non-goals

- Rewriting prompts typed without `/vixify`.
- A new session or process, or a `vix` CLI subcommand.
- Pre-typing the improved prompt into the input box after Esc (no tool supports it; see below).

## Anti-goals (a failure even if it works)

- Slow: the rewrite is a few file reads at most, never a research pass.
- Bloat: the improved prompt stays short (about 15 lines or fewer).
- Drift: it must not change what the user asked for. If the rough prompt is ambiguous, ask one
  question instead of starting the countdown.

## Approaches

| Approach | Trade-off | Decision |
| --- | --- | --- |
| (a) Separate `/vixify` that hands off to vix skills | One more command, but composes with every skill and runs only when asked | **Chosen by the user** |
| (b) Build the rewrite into a `/vix` skill | One command, but the user wants no skill named `vix` | Rejected by the user |
| (c) `vix <tool> --refine -m "..."` CLI flag | Starts a new session every time | Rejected by the user |

## Decided by the user

- Runs in the current session, not a new one.
- `/vixify` for the improver; the workflow skill becomes `/vix-workflow`; nothing is named `vix`.
- Show the improved prompt, wait on a timer so there is time to read, then autostart.
- After Esc, the improved prompt is available to paste (clipboard), since it cannot be pre-typed.

## Builder's calls (marked as such)

- Same agent rewrites (it has the conversation context the manual flow lacked); no subagent.
- Countdown is a `sleep <N>` tool call after the prompt is printed. `N` comes from
  `/vixify --wait <N> ...`, else `VIX_VIXIFY_DELAY` in `~/.config/vix/config.env`, else 20;
  `0` skips the wait.
- Clipboard: `tmux load-buffer -w -` inside tmux (vix's tmux.conf has `set-clipboard on`, so OSC 52
  also reaches the local clipboard over SSH), else `wl-copy` / `xclip` / `pbcopy`, else skip.
  Wrapped in a small helper so the skill stays one line per step.
- `install.sh` removes stale links named `vix` that point into the repo's old `skills/shared/vix`.
- Check that `sleep` does not trigger a permission prompt in default mode; if it does, allowlist it.

## Not verified yet

- Whether agy and codex deliver messages typed mid-turn the way Claude Code does (Esc should still
  work everywhere).
- OSC 52 support in agent-deck's web/phone view.

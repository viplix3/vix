---
name: vixify
description: >-
  Improve a rough prompt into a precise brief, show it with a short review
  countdown (the brief is copied to the clipboard), then run it in this
  session through the right skill. Use only when the user types
  /vixify <rough prompt>.
disable-model-invocation: true
allowed-tools:
  - Bash(*/vixify/countdown.sh)
  - Bash(*/vixify/countdown.sh *)
---

# `/vixify`: rough prompt in, sharp brief out, then run it

The text after `/vixify` is a rough prompt. Improve it, give the user a moment to read it, then act on it here, in this session.

## 1. Rewrite (fast)

- No text after `/vixify`: ask what they want done, then stop.
- A leading `--wait <N>` sets the countdown seconds; pass it to the helper.
- Use this conversation plus at most a few quick file reads or searches. No research pass, no edits yet.
- Keep the user's intent exactly. If it is ambiguous in a way that changes the work, ask ONE question and stop (no countdown).
- Write the brief in about 15 lines or fewer:

```text
Goal: <one-sentence outcome>
Context: <relevant files/functions, current state, decisions from this conversation>
Constraints: <repo rules, interfaces to keep, what not to touch>
Done when: <observable acceptance criteria>
Verify with: <exact commands>
Out of scope: <what not to do>
Route: </vix-workflow | /vix-verify | fleet-dispatch | direct>
```

## 2. Show it, copy it, count down

1. Print the brief in a fenced block, then one line: `Starting after the countdown. Esc to stop; the brief is also copied to your clipboard when one is available.`
2. In the same turn, run the helper with the brief on stdin. The quoted heredoc keeps quotes, backticks, and `$` intact. If the brief contains `VIXIFY_EOF` anywhere, use a delimiter it does not contain (e.g. `VIXIFY_EOF_2`): a matching line would end the heredoc early and run the rest of the brief as commands.

   ```bash
   "<this skill's base directory>/countdown.sh" [--wait <N>] <<'VIXIFY_EOF'
   <the brief, verbatim>
   VIXIFY_EOF
   ```

   If the base directory is unknown, use the first that exists: `~/.claude/skills/vixify`, `~/.gemini/config/skills/vixify`, `~/.agents/skills/vixify`. The wait defaults to `VIX_VIXIFY_DELAY` in `~/.config/vix/config.env`, else 20 seconds.

   Run it in the foreground with a tool timeout longer than the wait (Claude Code: more than (wait + 10) x 1000 ms). The window is over only when the output ends with `countdown: done`. If the tool returned earlier (backgrounded, yielded, or still running), wait for it to finish before section 3. If it timed out or was killed, stop.
3. Exit 2: show the error and stop. `clipboard: unavailable`: mention it in one line and carry on. `tmux-buffer` (or `tmux` when the terminal ignores tmux's clipboard): the brief is in tmux, paste it with the tmux prefix + `]`.
4. A correction typed during the countdown arrives with the tool result (Claude Code delivers mid-turn messages there): apply it, reprint the brief, and run the countdown once more. If the user pressed Esc, do nothing further.

## 3. Run it

Act on the brief now, as if the user had typed it:

- Code change, refactor, or bugfix: follow `/vix-workflow` (TDD, empirical proof, `/vix-verify`).
- Review or verification of a diff, branch, or PR: `/vix-verify`.
- Work to spread across PCs: `fleet-dispatch`.
- A question or one-step task: just do it.

A skill named in the rough prompt overrides this list.

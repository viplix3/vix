#!/usr/bin/env bash
# Lists GitHub PRs merged in the commit range $1, oldest first, excluding release PRs.
# Supports both GitHub merge commits ("Merge pull request #N") and squash commits ("subject (#N)").
set -euo pipefail

RANGE="${1:?usage: list-merged-prs.sh <from..to>}"
LOG="$(git log --first-parent --reverse --format='===COMMIT===%n%s%n%b' "$RANGE")"

printf '%s\n' "$LOG" | awk '
  /^===COMMIT===$/ { state = 1; pr = ""; subj = ""; next }
  state == 1 {
    subj = $0
    if (match(subj, /^Merge pull request #[0-9]+/)) {
      pr = substr(subj, RSTART + 19, RLENGTH - 19)
      state = 2
      next
    }
    if (match(subj, /\(#[0-9]+\)$/)) {
      pr = substr(subj, RSTART + 1, RLENGTH - 2)
      title = substr(subj, 1, RSTART - 2)
      if (title !~ /^chore\(release\)/) print "- " pr " " title
    }
    state = 0
    next
  }
  state == 2 && NF {
    if ($0 !~ /^chore\(release\)/) print "- " pr " " $0
    state = 0
  }
'

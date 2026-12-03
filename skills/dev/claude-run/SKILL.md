---
name: claude-run
description: "Hand Nathan a command to run by hand as a reviewable script instead of a long paste. Use whenever he has to run something himself (outside the sandbox, with his credentials, in his shell) that is longer than a short one-liner: write it to ~/.claude/claude-run/<name>.sh and tell him `claude-run <name>`."
---

# claude-run

Long commands are hard to copy and run correctly, and an opaque script is something Nathan would be running sight-unseen. `claude-run` fixes both: it shows him the script, asks `Run this? [y/N]`, and runs it only on yes. Scripts it ran are kept in `~/.claude/claude-run/done/`, stamped with date, time and exit code.

Requires `claude-run` on PATH (`bin/claude-run` in this repo).

## When

Nathan has to run something by hand, and it is more than a short one-liner he can read at a glance. For a one-liner, just give him the command.

## How

1. Look in `~/.claude/claude-run/done/` for earlier scripts that did something similar. Reuse what worked; note what failed (the last line records the exit code).
2. Write `~/.claude/claude-run/<name>.sh`. The name starts with a letter or digit, then letters, digits, `.`, `_` or `-` (no `..`), and says what it does (`rotate-r2-keys`, not `fix`).
3. Start it with a comment block saying **what** it does and **why**. `claude-run` with no argument lists pending scripts with exactly that block, so make the first line stand alone.

   ```bash
   #!/usr/bin/env bash
   # Allow the planner to write ~/.claude/claude-run/ and Daily Notes.
   # Why: the guard blocked adding today's checklist; Nathan agreed 2026-12-03.
   set -euo pipefail
   ...
   ```

4. Use `set -euo pipefail`, plain commands, and comments on anything not obvious. He reads it before saying yes. Plain text only: `claude-run` refuses a file with control characters other than tab and newline (ESC, CR, NUL), invisible Unicode (bidi controls, zero-width characters, a BOM), or bytes that aren't valid UTF-8, since any of these can make the preview differ from what runs. Ordinary non-English text, em dashes and arrows are fine. Write `$'\e'` or `printf '\033'` instead of a literal escape.
5. Tell him: `claude-run <name>`. For a file outside the queue, `claude-run <path>` shows and runs it the same way.

## Never

- Never run `claude-run` yourself. The confirmation is his.
- Never edit or delete anything in `done/`. It is the record.

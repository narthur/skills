#!/usr/bin/env bash
# shellcheck disable=SC2015  # ok/bad always return 0, so A && ok || bad is safe here
# claude-tasks: session-id validation, busy flip, end, show, the transcript-to-prompt
# extraction (fed to a fake `claude` on PATH), control-character stripping, and the
# board's staleness filter. No network.
#   ./bin/claude-tasks.test.sh
set -uo pipefail
cd "$(dirname "$0")" || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/claude-tasks-test.XXXXXX") || { echo "mktemp failed"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
fails=0
checks=0
ok() { echo "  ok  $1"; checks=$((checks + 1)); }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); checks=$((checks + 1)); }

SCRIPT="$PWD/claude-tasks"
DIR="$TMP/data/session-view/tasks"
mkdir -p "$TMP/fakebin" "$DIR"
# Fake claude: saves the prompt it was given, answers from $FAKE_REPLY (printf format).
cat >"$TMP/fakebin/claude" <<EOF2
#!/bin/sh
cat >"$TMP/prompt"
printf "\$FAKE_REPLY"
EOF2
chmod +x "$TMP/fakebin/claude"
ct() { XDG_DATA_HOME="$TMP/data" PATH="$TMP/fakebin:$PATH" "$SCRIPT" "$@"; }
hook() { printf '{"session_id":"%s","transcript_path":"%s","cwd":"/home/x"}' "$1" "${2:-}"; }

# busy: only 🙋 lines flip.
printf '🙋 api · oauth flow\n✅ web · logo\n' >"$DIR/s1"
hook s1 | ct busy
[ "$(cat "$DIR/s1")" = $'🔨 api · oauth flow\n✅ web · logo' ] \
	&& ok "busy flips 🙋 to 🔨 and leaves other lines" || bad "busy flips 🙋 to 🔨 and leaves other lines"
! find "$DIR" -name '.*' ! -name '*.busy' | grep -q . && ok "busy leaves no temp file or lock behind" || bad "busy leaves no temp file or lock behind"

# show prints this session's file only; unknown session prints nothing.
[ "$(hook s1 | ct show)" = $'🔨 api · oauth flow\n✅ web · logo' ] \
	&& ok "show prints the session's lines" || bad "show prints the session's lines"
[ -z "$(hook nope | ct show)" ] && ok "show of an unknown session is empty" || bad "show of an unknown session is empty"

# Invalid ids are a silent no-op and never touch files outside DIR.
echo keep >"$TMP/data/session-view/victim"
for id in "../victim" "a/b" "sp ace" ""; do
	hook "$id" | ct end >/dev/null 2>&1 && [ -e "$TMP/data/session-view/victim" ] && [ -e "$DIR/s1" ] \
		&& ok "end with id '$id' is a no-op" || bad "end with id '$id' is a no-op"
done

# end deletes the file.
hook s1 | ct end
[ ! -e "$DIR/s1" ] && ok "end deletes the session file" || bad "end deletes the session file"

[ -e "$DIR/.s1.ended" ] && ok "end leaves a tombstone" || bad "end leaves a tombstone"

# update: build a transcript, check what the model is shown and what is stored.
T="$TMP/t.jsonl"
{
	printf '%s\n' '{"type":"user","message":{"content":"fix the bug in /Users/x/code/skills"}}'
	printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"Looking at https://github.com/acme/widgets/pull/42"},{"type":"tool_use","input":{"command":"git -C /Users/x/code/skills status"}},{"type":"thinking","thinking":"hidden"}]}}'
	printf '%s\n' '{"type":"system","cwd":"/Users/x/code/startdir","message":{"content":"ignored"}}'
	printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","content":"noise"}]}}'
} >"$T"
FAKE_REPLY='🙋 skills · bug fix\n' hook s2 "$T" | FAKE_REPLY='🙋 skills · bug fix\n' ct update
p=$(cat "$TMP/prompt")
case "$p" in *"user: fix the bug in /Users/x/code/skills"*) ok "user text reaches the prompt" ;; *) bad "user text reaches the prompt" ;; esac
case "$p" in *"tool: git -C /Users/x/code/skills status"*) ok "tool_use command reaches the prompt" ;; *) bad "tool_use command reaches the prompt" ;; esac
case "$p" in *hidden*|*noise*|*ignored*) bad "thinking, tool_result and system entries are excluded" ;; *) ok "thinking, tool_result and system entries are excluded" ;; esac
case "$p" in *startdir*) bad "cwd field is not counted as a repo" ;; *) ok "cwd field is not counted as a repo" ;; esac
case "$p" in *"skills (2)"*) ok "repo counts name skills with its count" ;; *) bad "repo counts name skills with its count (got: $(grep -m1 '^Repos' "$TMP/prompt"))" ;; esac
case "$p" in *"widgets#42"*) ok "PR ref is repo#number" ;; *) bad "PR ref is repo#number (got: $(grep -m1 '^PR/' "$TMP/prompt"))" ;; esac
[ "$(cat "$DIR/s2")" = "🙋 skills · bug fix" ] && ok "update stores the reply" || bad "update stores the reply"

# Output filtering: control chars stripped, non-emoji lines dropped, capped at 4 lines.
reply='Sure!\n🙋 a · one\033[31m\n✅ b · two\r\n🔨 c · three\n⏸ d · four\n✅ e · five\n'
hook s3 "$T" | FAKE_REPLY="$reply" ct update
[ "$(wc -l <"$DIR/s3" | tr -d ' ')" = 4 ] && ok "at most 4 lines kept" || bad "at most 4 lines kept"
grep -q $'\033' "$DIR/s3" && bad "ESC removed from stored lines" || ok "ESC removed from stored lines"
grep -q $'\r' "$DIR/s3" && bad "CR removed from stored lines" || ok "CR removed from stored lines"
grep -q '^Sure' "$DIR/s3" && bad "preamble line dropped" || ok "preamble line dropped"

# Unusable reply keeps the old list.
hook s3 "$T" | FAKE_REPLY='sorry, no\n' ct update
grep -q '^🙋 a · one' "$DIR/s3" && ok "unusable reply keeps the previous list" || bad "unusable reply keeps the previous list"
grep -q ' s3 exit=0 sorry' "$TMP/data/session-view/claude-tasks.log" 2>/dev/null && ok "unusable reply is logged" || bad "unusable reply is logged"

# Emoji variation selector (⏸️) is stripped so the line still matches.
hook s6 "$T" | FAKE_REPLY='⏸\357\270\217 web · parked thing\n' ct update
[ "$(cat "$DIR/s6" 2>/dev/null)" = "⏸ web · parked thing" ] && ok "⏸️ line is kept" || bad "⏸️ line is kept"

# A late update after end must not recreate the list.
hook s1 "$T" | FAKE_REPLY='✅ late · reply\n' ct update
[ ! -e "$DIR/s1" ] && ok "update after end is dropped" || bad "update after end is dropped"
printf '🙋 x · y\n' >"$DIR/s1"; hook s1 | ct busy
[ ! -e "$DIR/.s1.ended" ] && ok "busy lifts the tombstone" || bad "busy lifts the tombstone"

# A list newer than the update's start stamp (busy ran meanwhile) is not overwritten.
cat >"$TMP/fakebin/claude" <<EOF3
#!/bin/sh
cat >/dev/null; sleep 1.2; printf '🙋 slow · reply\n'
EOF3
printf '🙋 s5 · old\n' >"$DIR/s5"; touch -t 202001010000 "$DIR/s5"
hook s5 "$T" | ct update & up=$!
sleep 0.5; hook s5 | ct busy; wait "$up"
[ "$(cat "$DIR/s5")" = "🔨 s5 · old" ] && ok "update yields to a newer busy" || bad "update yields to a newer busy"
# Same race on a first turn, when busy finds no list to flip.
hook s7 "$T" | ct update & up=$!
sleep 0.5; hook s7 | ct busy; wait "$up"
[ ! -e "$DIR/s7" ] && ok "first-turn update yields to busy" || bad "first-turn update yields to busy"
[ ! -d "$DIR/.s7.lock" ] && ok "lock released" || bad "lock released"
# Two overlapping updates: the slower, older one must not overwrite the newer list.
hook s8 "$T" | ct update & up=$!
sleep 0.3; printf '🙋 s8 · newer\n' >"$DIR/s8"; wait "$up"
[ "$(cat "$DIR/s8")" = "🙋 s8 · newer" ] && ok "older update yields to a newer list" || bad "older update yields to a newer list"
# A stale lock (killed hook) is broken after the wait, and busy still runs.
printf '🙋 s9 · x\n' >"$DIR/s9"; mkdir "$DIR/.s9.lock"
hook s9 | ct busy
[ "$(cat "$DIR/s9")" = "🔨 s9 · x" ] && [ ! -d "$DIR/.s9.lock" ] && ok "stale lock is broken" || bad "stale lock is broken"
# The lock vanishing while held (another hook broke it) must not fail the hook.
# A fake rmdir that always fails stands in for the lock dir already being gone.
mkdir -p "$TMP/failbin"; printf '#!/bin/sh\nexit 1\n' >"$TMP/failbin/rmdir"; chmod +x "$TMP/failbin/rmdir"
printf '🙋 s10 · x\n' >"$DIR/s10"
hook s10 | XDG_DATA_HOME="$TMP/data" PATH="$TMP/failbin:$PATH" "$SCRIPT" end; rc=$?
[ "$rc" -eq 0 ] && ok "end survives a vanished lock" || bad "end survives a vanished lock (rc=$rc)"
cat >"$TMP/fakebin/claude" <<EOF2
#!/bin/sh
cat >"$TMP/prompt"
printf "\$FAKE_REPLY"
EOF2

# The inner call must not recurse.
rm "$TMP/prompt"
hook s4 "$T" | CLAUDE_TASKS_INNER=1 FAKE_REPLY='✅ x · y\n' ct update
[ ! -e "$TMP/prompt" ] && [ ! -e "$DIR/s4" ] && ok "CLAUDE_TASKS_INNER short-circuits" || bad "CLAUDE_TASKS_INNER short-circuits"

# board: shows fresh sessions newest first, hides files older than a day and .tmp files.
find "$DIR" -type f -delete
echo "✅ old · stale" >"$DIR/old"; touch -t 202001010000 "$DIR/old"
echo "✅ half · written" >"$DIR/.x.AbC123"
echo "✅ a · older" >"$DIR/a"; touch -t "$(date -v-1H +%Y%m%d%H%M 2>/dev/null || date -d '1 hour ago' +%Y%m%d%H%M)" "$DIR/a"
echo "✅ b · newer" >"$DIR/b"
XDG_DATA_HOME="$TMP/data" "$SCRIPT" board >"$TMP/board.out" 2>&1 & bp=$!
sleep 1; kill "$bp" 2>/dev/null; wait "$bp" 2>/dev/null
b=$(tr -d '\033' <"$TMP/board.out")
case "$b" in *stale*|*written*) bad "board hides stale and dot-named files" ;; *) ok "board hides stale and dot-named files" ;; esac
[ "$(grep -n 'newer' <<<"$b" | cut -d: -f1)" -lt "$(grep -n 'older' <<<"$b" | cut -d: -f1)" ] 2>/dev/null \
	&& ok "board lists newest first" || bad "board lists newest first"

echo
[ "$fails" -eq 0 ] && echo "all $checks checks passed" || { echo "$fails of $checks checks FAILED"; exit 1; }

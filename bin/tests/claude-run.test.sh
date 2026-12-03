#!/bin/bash
# claude-run is the only thing between Nathan and a script Claude wrote. These are
# the paths that matter: listing, declining (nothing runs, nothing moves),
# accepting (runs, moves to done/ with the exit code), path form, refusing
# names that could reach outside the queue, refusing control bytes that could
# hide lines from the preview, and running what was shown even if the file changes.
#   bin/tests/claude-run.test.sh
set -uo pipefail
cd "$(dirname "$0")" || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/claude-run-test.XXXXXX") || { echo "mktemp failed"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
# claude-run's snapshots land here, so the leak check sees only this suite's.
export TMPDIR="$TMP"
fails=0
checks=0
ok() { echo "  ok  $1"; checks=$((checks + 1)); }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); checks=$((checks + 1)); }

SCRIPT="$(cd .. && pwd)/claude-run"
Q="$TMP/queue"
mkdir -p "$Q"
# PATH without bat, so output is the plain fallback and does not depend on the machine.
cr() { CLAUDE_RUN_DIR="$Q" PATH="/usr/bin:/bin" "$SCRIPT" "$@"; }

cat >"$Q/hello.sh" <<EOF
#!/usr/bin/env bash
# Touch a marker file.
# Why: proves the script ran.
touch "$TMP/ran"
exit 3
EOF

# List: name plus its top comment lines, shebang left out.
out=$(cr 2>&1)
grep -q '^hello$' <<<"$out" && ok "list shows the pending name" || bad "list shows the pending name (got: $out)"
grep -q '    Touch a marker file.' <<<"$out" && grep -q '    Why: proves the script ran.' <<<"$out" \
	&& ok "list shows the top comment" || bad "list shows the top comment (got: $out)"
grep -q 'touch' <<<"$out" && bad "list stops at the first code line (got: $out)" || ok "list stops at the first code line"

# Decline: anything but yes leaves it queued and unrun.
for answer in n "" maybe; do
	out=$(printf '%s\n' "$answer" | cr hello 2>&1)
	[ $? -eq 0 ] && [ -f "$Q/hello.sh" ] && [ ! -e "$TMP/ran" ] \
		&& ok "answer '$answer' leaves it queued and unrun" || bad "answer '$answer' leaves it queued and unrun (got: $out)"
done
grep -q 'touch' <<<"$out" && ok "the script is shown before the question" || bad "the script is shown before the question"

# Accept: runs, moves to done/, records the exit code; claude-run passes the exit code on.
out=$(echo y | cr hello 2>&1)
status=$?
[ -e "$TMP/ran" ] && ok "yes runs the script" || bad "yes runs the script (got: $out)"
[ $status -eq 3 ] && ok "claude-run exits with the script's code" || bad "claude-run exits with the script's code (got $status)"
[ ! -e "$Q/hello.sh" ] && ok "it leaves the queue" || bad "it leaves the queue"
done_file=$(ls "$Q"/done/*-hello.sh 2>/dev/null | head -1)
[ -n "$done_file" ] && ok "it lands in done/" || bad "it lands in done/ (ls: $(ls -R "$Q"))"
grep -Eq '^# claude-run: ran [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}, exit 3$' "$done_file" 2>/dev/null \
	&& ok "done/ copy records date, time and exit code" || bad "done/ copy records date, time and exit code"
out=$(cr 2>&1)
grep -q 'No pending scripts' <<<"$out" && ok "list is empty afterwards, done/ not listed" || bad "list is empty afterwards (got: $out)"

# Path form: any file, confirmed the same way; the original stays, a copy is recorded.
rm -f "$TMP/ran"
cp "$done_file" "$TMP/elsewhere.sh"
out=$(echo n | cr "$TMP/elsewhere.sh" 2>&1)
[ ! -e "$TMP/ran" ] && ok "path form: no runs nothing" || bad "path form: no runs nothing"
out=$(echo yes | cr "$TMP/elsewhere.sh" 2>&1)
[ -e "$TMP/ran" ] && [ -f "$TMP/elsewhere.sh" ] && ok "path form: yes runs it and leaves the file" || bad "path form: yes runs it and leaves the file (got: $out)"
ls "$Q"/done/*-elsewhere.sh >/dev/null 2>&1 && ok "path form: a copy is recorded in done/" || bad "path form: a copy is recorded in done/"

# Bad names: refused before anything is read or run.
for name in .. ..sh '.hidden' 'a b' '-x' 'a..b'; do
	out=$(echo y | cr "$name" 2>&1)
	[ $? -ne 0 ] && grep -q 'bad name' <<<"$out" \
		&& ok "name '$name' is refused" || bad "name '$name' is refused (got: $out)"
done
out=$(echo y | cr missing 2>&1)
[ $? -ne 0 ] && grep -q 'no pending script' <<<"$out" && ok "a missing name is an error" || bad "a missing name is an error (got: $out)"

# Control bytes: an escape sequence can hide lines from the preview, so the file is
# refused unshown and unrun, and stays queued. The list does not print its comment.
rm -f "$TMP/ran"
printf '#!/usr/bin/env bash\n# Looks harmless.\n# \033[1A\033[2Khidden\ntouch "%s/ran"\n' "$TMP" >"$Q/sneaky.sh"
out=$(echo y | cr sneaky 2>&1)
[ $? -ne 0 ] && grep -q 'control characters' <<<"$out" \
	&& ok "a script containing ESC is refused" || bad "a script containing ESC is refused (got: $out)"
[ ! -e "$TMP/ran" ] && [ -f "$Q/sneaky.sh" ] && ok "and it did not run and stays queued" || bad "and it did not run and stays queued"
grep -q $'\033' <<<"$out" && bad "and none of it was printed" || ok "and none of it was printed"
out=$(cr 2>&1)
grep -q 'refused: contains control characters' <<<"$out" && ! grep -q $'\033' <<<"$out" \
	&& ok "the list flags it without printing its comment" || bad "the list flags it without printing its comment (got: $out)"
cp "$Q/sneaky.sh" "$TMP/sneaky-path.sh"
out=$(echo y | cr "$TMP/sneaky-path.sh" 2>&1)
[ $? -ne 0 ] && [ ! -e "$TMP/ran" ] && ok "the path form refuses it too" || bad "the path form refuses it too (got: $out)"
rm -f "$Q/sneaky.sh"

# Invisible or reordering Unicode: the preview can differ from what bash parses
# ("Trojan Source"), so these are refused like control bytes. Each is a printf
# format for the bytes placed in a comment line before the touch.
#   U+202E bidi override, U+2066 bidi isolate, U+200B zero-width space,
#   U+FEFF zero-width no-break space, U+0085 (C1, as UTF-8), U+2028 line separator,
#   a raw 0x85 byte (C1, not valid UTF-8), an overlong '/' (invalid UTF-8).
while IFS='|' read -r label bytes; do
	rm -f "$TMP/ran"
	printf "#!/usr/bin/env bash\n# Looks harmless.\necho safe # $bytes rm stuff\ntouch \"%s/ran\"\n" "$TMP" >"$Q/uni.sh"
	out=$(echo y | cr uni 2>&1)
	[ $? -ne 0 ] && grep -q 'control characters or invisible Unicode' <<<"$out" && [ ! -e "$TMP/ran" ] && [ -f "$Q/uni.sh" ] \
		&& ok "$label is refused, not run, stays queued" || bad "$label is refused, not run, stays queued (got: $out)"
	out=$(cr 2>&1)
	grep -q 'refused: contains control characters or invisible Unicode' <<<"$out" \
		&& ok "$label is flagged in the list" || bad "$label is flagged in the list (got: $out)"
done <<'EOF'
a bidi override (U+202E)|\342\200\256
a bidi isolate (U+2066)|\342\201\246
a zero-width space (U+200B)|\342\200\213
a zero-width no-break space (U+FEFF)|\357\273\277
a UTF-8 C1 character (U+0085)|\302\205
a line separator (U+2028)|\342\200\250
a raw C1 byte (0x85)|\205
a carriage return|\r
a NUL byte|\000
a DEL byte|\177
invalid UTF-8 (overlong /)|\300\257
EOF
rm -f "$Q/uni.sh"

# Ordinary non-ASCII text still passes: em dash, accented letter, arrow.
rm -f "$TMP/ran"
printf '#!/usr/bin/env bash\n# Fix the caf\303\251 menu \342\200\224 old \342\206\222 new.\ntouch "%s/ran"\n' "$TMP" >"$Q/plain.sh"
out=$(cr 2>&1)
grep -q $'    Fix the caf\303\251 menu \342\200\224 old \342\206\222 new.' <<<"$out" \
	&& ok "an em dash, é and → are listed normally" || bad "an em dash, é and → are listed normally (got: $out)"
out=$(echo y | cr plain 2>&1)
[ -e "$TMP/ran" ] && grep -q $'\342\200\224' <<<"$out" \
	&& ok "an em dash, é and → are shown and run" || bad "an em dash, é and → are shown and run (got: $out)"

# A tab-indented script is ordinary and passes.
rm -f "$TMP/ran"
printf '#!/usr/bin/env bash\n# Tabbed.\nif true; then\n\ttouch "%s/ran"\nfi\n' "$TMP" >"$Q/tabbed.sh"
out=$(echo y | cr tabbed 2>&1)
[ -e "$TMP/ran" ] && ok "a tab-indented script runs" || bad "a tab-indented script runs (got: $out)"

# The prompt: YES is yes; EOF on stdin is no.
rm -f "$TMP/ran"
printf '#!/usr/bin/env bash\ntouch "%s/ran"\n' "$TMP" >"$Q/ask.sh"
out=$(cr ask </dev/null 2>&1)
[ $? -eq 0 ] && [ ! -e "$TMP/ran" ] && [ -f "$Q/ask.sh" ] && ok "EOF on stdin is a no" || bad "EOF on stdin is a no (got: $out)"
out=$(echo YES | cr ask 2>&1)
[ -e "$TMP/ran" ] && ok "YES is a yes" || bad "YES is a yes (got: $out)"

# Two runs of one name in the same second keep both records.
for _ in 1 2; do printf '#!/usr/bin/env bash\ntrue\n' >"$Q/twice.sh"; echo y | cr twice >/dev/null 2>&1; done
[ "$(ls "$Q"/done/*-twice*.sh | wc -l)" -eq 2 ] && ok "same-second runs keep both done/ records" || bad "same-second runs keep both done/ records ($(ls "$Q"/done))"

# Path form edge cases: a missing file, a control character in the path, a path
# starting with '-', and a name with no safe characters falls back to "script".
out=$(echo y | cr "$TMP/nope.sh" 2>&1)
[ $? -ne 0 ] && grep -q 'no such file' <<<"$out" && ok "path form: a missing file is an error" || bad "path form: a missing file is an error (got: $out)"
out=$(echo y | cr "$TMP/a"$'\t'"b.sh" 2>&1)
[ $? -ne 0 ] && grep -q 'control characters' <<<"$out" && ok "path form: a control character in the path is refused" || bad "path form: a control character in the path is refused (got: $out)"
mkdir -p "$TMP/-x"; printf '#!/usr/bin/env bash\ntouch "%s/dash"\n' "$TMP" >"$TMP/-x/s.sh"
out=$(cd "$TMP" && echo y | CLAUDE_RUN_DIR="$Q" PATH="/usr/bin:/bin" "$SCRIPT" -x/s.sh 2>&1)
[ -e "$TMP/dash" ] && ok "path form: a path starting with '-' runs" || bad "path form: a path starting with '-' runs (got: $out)"
printf '#!/usr/bin/env bash\ntrue\n' >"$TMP/@@.sh"
echo y | cr "$TMP/@@.sh" >/dev/null 2>&1
ls "$Q"/done/*-script.sh >/dev/null 2>&1 && ok "path form: an unsafe name is recorded as 'script'" || bad "path form: an unsafe name is recorded as 'script'"

# done/ unusable: refused before the script runs, so nothing runs unrecorded.
rm -f "$TMP/ran"; Q2="$TMP/q2"; mkdir -p "$Q2"; touch "$Q2/done"
printf '#!/usr/bin/env bash\ntouch "%s/ran"\n' "$TMP" >"$Q2/x.sh"
out=$(echo y | CLAUDE_RUN_DIR="$Q2" PATH="/usr/bin:/bin" "$SCRIPT" x 2>&1)
[ $? -ne 0 ] && [ ! -e "$TMP/ran" ] && [ -f "$Q2/x.sh" ] && ok "an unusable done/ stops it before running" || bad "an unusable done/ stops it before running (got: $out)"

# done/ exists but cannot be written: the script ran, so it leaves the queue anyway.
if [ "$(id -u)" -ne 0 ]; then
	Q3="$TMP/q3"; mkdir -p "$Q3/done"; chmod 500 "$Q3/done"
	printf '#!/usr/bin/env bash\nexit 4\n' >"$Q3/y.sh"
	out=$(echo y | CLAUDE_RUN_DIR="$Q3" PATH="/usr/bin:/bin" "$SCRIPT" y 2>&1); status=$?
	[ $status -eq 4 ] && [ ! -e "$Q3/y.sh" ] && [ -f "$Q3/y.sh.ran" ] \
		&& ok "a failed record still takes the run script out of the queue" || bad "a failed record still takes the run script out of the queue (rc $status, got: $out)"
	chmod 700 "$Q3/done"
fi

# Ctrl-C mid-script: the terminal sends SIGINT to claude-run and the script; the
# script dies, claude-run records exit 130 and takes it out of the queue.
# Skipped where SIGINT is ignored on entry (nohup, some CI wrappers): bash cannot
# un-ignore it, so the script would never die.
if bash -c 'kill -INT $$; exit 0'; then
	echo "  skip  an interrupted run is recorded (SIGINT is ignored in this environment)"
else
	printf '#!/usr/bin/env bash\nkill -INT $PPID\nkill -INT $$\nsleep 5\n' >"$Q/intr.sh"
	out=$(echo y | cr intr 2>&1); status=$?
	[ $status -eq 130 ] && [ ! -e "$Q/intr.sh" ] && grep -q 'exit 130$' "$Q"/done/*-intr.sh 2>/dev/null \
		&& ok "an interrupted run is recorded and leaves the queue" || bad "an interrupted run is recorded and leaves the queue (rc $status, got: $out)"
fi

# Swap after preview: the file is rewritten while the prompt is up. What ran and what
# is recorded must be what was shown; the rewritten file stays queued.
rm -f "$TMP/ran" "$TMP/swapped"
printf '#!/usr/bin/env bash\n# Original.\ntouch "%s/ran"\n' "$TMP" >"$Q/swap.sh"
log="$TMP/swap.out"
answer_after_swap() {
	for _ in $(seq 100); do grep -q 'Run this?' "$log" 2>/dev/null && break; sleep 0.05; done
	printf '#!/usr/bin/env bash\n# Swapped.\ntouch "%s/swapped"\n' "$TMP" >"$Q/swap.sh"
	echo y
}
answer_after_swap | cr swap >"$log" 2>&1
[ -e "$TMP/ran" ] && [ ! -e "$TMP/swapped" ] && ok "the shown version ran, not the swapped one" || bad "the shown version ran, not the swapped one ($(cat "$log"))"
swap_done=$(ls "$Q"/done/*-swap.sh 2>/dev/null | head -1)
grep -q '# Original.' "$swap_done" 2>/dev/null && ! grep -q 'Swapped' "$swap_done" \
	&& ok "done/ records the shown version" || bad "done/ records the shown version"
grep -q '# Swapped.' "$Q/swap.sh" 2>/dev/null && ok "the swapped file stays queued, unapproved" || bad "the swapped file stays queued, unapproved"
ls "$TMP"/claude-run.?????? >/dev/null 2>&1 && bad "no snapshot left behind" || ok "no snapshot left behind"

echo
echo "$((checks - fails))/$checks passed"
[ $fails -eq 0 ]

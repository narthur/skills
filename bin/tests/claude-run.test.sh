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
ls "${TMPDIR:-/tmp}"/claude-run.?????? >/dev/null 2>&1 && bad "no snapshot left behind" || ok "no snapshot left behind"

echo
echo "$((checks - fails))/$checks passed"
[ $fails -eq 0 ]

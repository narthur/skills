#!/bin/bash
# claude-run is the only thing between Nathan and a script Claude wrote. These are
# the paths that matter: listing, declining (nothing runs, nothing moves),
# accepting (runs, moves to done/ with the exit code), path form, and refusing
# names that could reach outside the queue.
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

echo
echo "$((checks - fails))/$checks passed"
[ $fails -eq 0 ]

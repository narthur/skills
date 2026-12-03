#!/bin/bash
# session-view --key lets a session be named outside a git repo (walk-pr from a
# ~/code session). These are the paths that matter: a keyed write lands where a
# keyed path says it does, without calling gh, and a key that could escape the
# data dir is refused.
#   ./bin/session-view.test.sh
set -uo pipefail
cd "$(dirname "$0")" || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/session-view-test.XXXXXX") || { echo "mktemp failed"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
fails=0
checks=0
ok() { echo "  ok  $1"; checks=$((checks + 1)); }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); checks=$((checks + 1)); }

SCRIPT="$PWD/session-view"
work="$TMP/not-a-repo"; mkdir -p "$work" "$TMP/fakebin"
# A gh that records being called and fails, so any repo detection shows up.
cat >"$TMP/fakebin/gh" <<EOF
#!/bin/sh
touch "$TMP/gh-called"
exit 1
EOF
chmod +x "$TMP/fakebin/gh"
run() { (cd "$work" && XDG_DATA_HOME="$TMP/data" PATH="$TMP/fakebin:$PATH" "$SCRIPT" "$@"); }

# Round trip: write with a key, then ask for the path with the same key.
printf 'hunk body\n' | run write walk-pr --key narthur-skills-21 "File 1/2 · Hunk 1/3"
[ $? -eq 0 ] && ok "keyed write succeeds outside a repo" || bad "keyed write succeeds outside a repo"
p=$(run path walk-pr --key narthur-skills-21)
[ "$p" = "$TMP/data/session-view/walk-pr/narthur-skills-21.md" ] \
	&& ok "keyed path names the key's file" || bad "keyed path names the key's file (got: $p)"
grep -q "hunk body" "$p" 2>/dev/null && grep -q "File 1/2 · Hunk 1/3" "$p" 2>/dev/null \
	&& ok "the written item and label are in that file" || bad "the written item and label are in that file"
grep -q "^Key: narthur-skills-21$" "$p" 2>/dev/null \
	&& ok "the header names the key" || bad "the header names the key"
sess=narthur-skills-21
p2=$(run "--key=$sess" path walk-pr)
[ "$p2" = "$p" ] && ok "--key=value before the subcommand reaches the same file" \
	|| bad "--key=value before the subcommand reaches the same file (got: $p2)"
[ ! -e "$TMP/gh-called" ] && ok "gh is never called when a key is given" \
	|| bad "gh is never called when a key is given"

# Without a key outside a repo it still fails, as before.
run path walk-pr >/dev/null 2>&1
[ $? -ne 0 ] && ok "no key outside a repo still fails" || bad "no key outside a repo still fails"

# Without a key, a working gh still names the file after owner/repo, as before
# (grooming and pr-triage rely on this), and --key owner-repo reaches the same file.
mkdir -p "$TMP/okbin"
printf '#!/bin/sh\necho narthur/skills\n' >"$TMP/okbin/gh"; chmod +x "$TMP/okbin/gh"
p3=$(cd "$work" && XDG_DATA_HOME="$TMP/data" PATH="$TMP/okbin:$PATH" "$SCRIPT" path grooming)
[ "$p3" = "$TMP/data/session-view/grooming/narthur-skills.md" ] \
	&& ok "no key still uses the gh repo name" || bad "no key still uses the gh repo name (got: $p3)"
[ "$(run path grooming --key narthur-skills)" = "$p3" ] \
	&& ok "--key owner-repo matches the gh-derived file" || bad "--key owner-repo matches the gh-derived file"

# Keys that could escape the namespace dir, or are empty, are refused.
for key in "../escape" "a/b" ".hidden" ".." "sp ace"; do
	printf 'x\n' | run write walk-pr --key "$key" "label" >/dev/null 2>&1
	[ $? -ne 0 ] && ok "key '$key' is refused" || bad "key '$key' is refused"
done
run path walk-pr --key "" >/dev/null 2>&1
[ $? -ne 0 ] && ok "an empty key is refused" || bad "an empty key is refused"
run path walk-pr --key >/dev/null 2>&1
[ $? -ne 0 ] && ok "--key with no value is refused" || bad "--key with no value is refused"
[ -z "$(find "$TMP/data" -name '*escape*' -o -name 'b.md' 2>/dev/null)" ] && [ ! -e "$TMP/data/session-view/escape.md" ] \
	&& ok "no refused key wrote a file" || bad "no refused key wrote a file"

run path walk-pr --key= >/dev/null 2>&1
[ $? -ne 0 ] && ok "--key= with an empty value is refused" || bad "--key= with an empty value is refused"
printf 'x\n' | run write "bad/ns" --key k "label" >/dev/null 2>&1
[ $? -ne 0 ] && ok "an invalid namespace is refused" || bad "an invalid namespace is refused"
out=$(run path grooming 2>/dev/null)
[ -z "$out" ] && ok "path prints nothing on stdout when gh fails" || bad "path prints nothing on stdout when gh fails (got: $out)"

# A second write replaces the file in place (same inode, old body gone), which
# is what lets entr keep following it.
printf 'first\n' | run write walk-pr --key inode "one" >/dev/null
f=$(run path walk-pr --key inode); i1=$(ls -i "$f" | awk '{print $1}')
printf 'second\n' | run write walk-pr --key inode "two" >/dev/null
i2=$(ls -i "$f" | awk '{print $1}')
[ "$i1" = "$i2" ] && grep -q second "$f" && ! grep -q first "$f" \
	&& ok "a write replaces the file in place" || bad "a write replaces the file in place ($i1 vs $i2)"

# A key that looks like an echo option is kept as-is.
[ "$(run path walk-pr --key=-n)" = "$TMP/data/session-view/walk-pr/-n.md" ] \
	&& ok "--key=-n names -n.md" || bad "--key=-n names -n.md (got: $(run path walk-pr --key=-n))"

# follow never writes into the shared file: an existing item survives, and a
# missing file is created empty (the empty-state message is only displayed).
printf 'real item\n' | run write walk-pr --key fol "one" >/dev/null
# Started directly (no subshell wrapper) so killing $! stops the polling loop itself.
cd "$work" || exit 1
XDG_DATA_HOME="$TMP/data" PATH="$TMP/fakebin:/usr/bin:/bin" TERM=xterm "$SCRIPT" follow walk-pr --key fol >"$TMP/fol.out" 2>&1 &
p1=$!
XDG_DATA_HOME="$TMP/data" PATH="$TMP/fakebin:/usr/bin:/bin" TERM=xterm "$SCRIPT" follow walk-pr --key fresh >"$TMP/fresh.out" 2>&1 &
p2=$!
cd - >/dev/null || exit 1
sleep 1; kill "$p1" "$p2" 2>/dev/null; wait "$p1" "$p2" 2>/dev/null
grep -q 'real item' "$TMP/data/session-view/walk-pr/fol.md" && ok "follow leaves an existing item alone" || bad "follow leaves an existing item alone"
[ -f "$TMP/data/session-view/walk-pr/fresh.md" ] && [ ! -s "$TMP/data/session-view/walk-pr/fresh.md" ] && grep -q 'No walk-pr item loaded yet' "$TMP/fresh.out" \
	&& ok "follow shows the empty state without writing it" || bad "follow shows the empty state without writing it ($(cat "$TMP/fresh.out"))"

echo "$((checks - fails))/$checks passed"
[ "$fails" -eq 0 ]

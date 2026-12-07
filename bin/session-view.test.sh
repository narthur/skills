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

# --lang (walk-pr's opt-in highlighting). A fake bat that knows only ruby/rb
# and wraps each line in magenta keeps these checks the same with or without a
# real bat installed (CI has none). Like bat 0.25, it checks --language only
# when colouring: under --color=never it passes input through and exits 0.
mkdir -p "$TMP/batbin"
cat >"$TMP/batbin/bat" <<'EOF'
#!/bin/sh
for a in "$@"; do case "$a" in --language=*) lang="${a#--language=}" ;; --color=never) exec cat ;; esac; done
case "$lang" in ruby|rb) ;; *) echo "unknown syntax: '$lang'" >&2; exit 1 ;; esac
esc=$(printf '\033')
while IFS= read -r l; do printf '%s[35m%s%s[0m\n' "$esc" "$l" "$esc"; done
EOF
chmod +x "$TMP/batbin/bat"
hunk="$TMP/hunk.txt"
printf '%s\n' 'lib/foo.rb' 'Does foo.' 'Hunk 1/1 · +2 -1 lines · class Foo' '' \
	'@@ -1,3 +1,4 @@ class Foo' ' class Foo' '-  def bar; end' '+  def bar' '+    2' '' '   end' \
	'\ No newline at end of file' >"$hunk"
E=$(printf '\033')
# write <key> <PATH> [args...]: pipe the sample hunk in, as walk-pr does.
lwrite() {
	local key="$1" path="$2"; shift 2
	(cd "$work" && cat "$hunk" | XDG_DATA_HOME="$TMP/data" PATH="$path" "$SCRIPT" write walk-pr --key "$key" "$@" "Hunk 1/1")
}
body() { tail -n +3 "$TMP/data/session-view/walk-pr/$1.md"; }   # lines 1-2 hold the timestamp and key
# /usr/bin and /bin minus any bat, so the no-bat cases run on every machine.
mkdir -p "$TMP/minbin"
for t in /usr/bin/* /bin/*; do
	case "${t##*/}" in bat|batcat) ;; *) ln -sf "$t" "$TMP/minbin/" 2>/dev/null ;; esac
done
nobat="$TMP/fakebin:$TMP/minbin"

lwrite plain "$nobat"
lwrite hl "$TMP/batbin:$nobat" --lang lib/foo.rb
[ $? -eq 0 ] && ok "--lang write succeeds" || bad "--lang write succeeds"
f="$TMP/data/session-view/walk-pr/hl.md"
grep -qx 'lib/foo.rb' "$f" && grep -qx 'Hunk 1/1 · +2 -1 lines · class Foo' "$f" \
	&& ok "--lang leaves the header lines plain" || bad "--lang leaves the header lines plain"
grep -qx "${E}\[32m+${E}\[0m${E}\[35m  def bar${E}\[0m" "$f" \
	&& ok "--lang gives added lines a green + and highlighted code" || bad "--lang gives added lines a green + and highlighted code ($(cat -v "$f"))"
grep -qx "${E}\[31m-${E}\[0m${E}\[35m  def bar; end${E}\[0m" "$f" \
	&& ok "--lang gives removed lines a red -" || bad "--lang gives removed lines a red -"
grep -qx "${E}\[36m@@ -1,3 +1,4 @@ class Foo${E}\[0m" "$f" \
	&& ok "--lang colours the @@ line cyan" || bad "--lang colours the @@ line cyan"
grep -qx '\\ No newline at end of file' "$f" \
	&& ok "--lang leaves a \\ line plain" || bad "--lang leaves a \\ line plain"
grep -qx " ${E}\[35mclass Foo${E}\[0m" "$f" && grep -qx " ${E}\[35m  end${E}\[0m" "$f" \
	&& ok "--lang highlights context lines without a marker" || bad "--lang highlights context lines without a marker"
[ "$(wc -l <"$f")" = "$(wc -l <"$TMP/data/session-view/walk-pr/plain.md")" ] \
	&& ok "--lang keeps the line count" || bad "--lang keeps the line count"
lwrite hl2 "$TMP/batbin:$nobat" --lang=ruby
grep -q "${E}\[35m" "$TMP/data/session-view/walk-pr/hl2.md" \
	&& ok "--lang=<language> also highlights" || bad "--lang=<language> also highlights"

mkdir -p "$TMP/batcatbin"; cp "$TMP/batbin/bat" "$TMP/batcatbin/batcat"
lwrite bc "$TMP/batcatbin:$nobat" --lang lib/foo.rb
grep -q "${E}\[35m" "$TMP/data/session-view/walk-pr/bc.md" \
	&& ok "--lang uses batcat when bat is absent" || bad "--lang uses batcat when bat is absent"
printf '%s\n' '@@ -1 +1,2 @@' "+x = \"${E}[31mred\"" '+y = 2' >"$TMP/esc.txt"
(cd "$work" && XDG_DATA_HOME="$TMP/data" PATH="$TMP/batbin:$nobat" "$SCRIPT" write walk-pr --key esc --lang rb "x" <"$TMP/esc.txt")
grep -qx "${E}\[32m+${E}\[0m${E}\[35mx = \"\[31mred\"${E}\[0m" "$TMP/data/session-view/walk-pr/esc.md" \
	&& ok "--lang drops ESC bytes from the code before bat" || bad "--lang drops ESC bytes from the code before bat ($(cat -v "$TMP/data/session-view/walk-pr/esc.md"))"

# Every miss stores exactly what a plain write stores.
lwrite nob "$nobat" --lang lib/foo.rb
[ "$(body nob)" = "$(body plain)" ] && ok "--lang without bat stores plain text" || bad "--lang without bat stores plain text"
# A bat that passes the syntax probe (empty input) but then fails, or prints
# one line too many, must not leave a half-rendered item.
mkdir -p "$TMP/batfail" "$TMP/batextra"
printf '#!/bin/sh\nread -r l || exit 0\nprintf "%%s\\n" "$l"; cat; exit 1\n' >"$TMP/batfail/bat"
printf '#!/bin/sh\ncat; echo extra\n' >"$TMP/batextra/bat"
chmod +x "$TMP/batfail/bat" "$TMP/batextra/bat"
lwrite bf "$TMP/batfail:$nobat" --lang lib/foo.rb
[ "$(body bf)" = "$(body plain)" ] && ok "--lang with a bat that fails mid-render stores plain text" || bad "--lang with a bat that fails mid-render stores plain text"
lwrite bx "$TMP/batextra:$nobat" --lang lib/foo.rb
[ "$(body bx)" = "$(body plain)" ] && ok "--lang with misaligned bat output stores plain text" || bad "--lang with misaligned bat output stores plain text"
lwrite unk "$TMP/batbin:$nobat" --lang src/x.zzq
[ $? -eq 0 ] && [ "$(body unk)" = "$(body plain)" ] \
	&& ok "--lang with an unknown language stores plain text" || bad "--lang with an unknown language stores plain text"
printf 'no diff here\n' | (cd "$work" && XDG_DATA_HOME="$TMP/data" PATH="$TMP/batbin:$nobat" "$SCRIPT" write walk-pr --key nodiff --lang rb "x")
grep -qx 'no diff here' "$TMP/data/session-view/walk-pr/nodiff.md" \
	&& ok "--lang with no @@ line stores plain text" || bad "--lang with no @@ line stores plain text"
lwrite nolang "$TMP/batbin:$nobat"
[ "$(body nolang)" = "$(body plain)" ] && ok "no --lang stores plain text even with bat present" || bad "no --lang stores plain text even with bat present"
(cd "$work" && XDG_DATA_HOME="$TMP/data" PATH="$nobat" "$SCRIPT" write walk-pr --key k --lang </dev/null >/dev/null 2>&1)
[ $? -ne 0 ] && ok "--lang with no value is refused" || bad "--lang with no value is refused"

# With the real bat, a Ruby hunk really comes out coloured.
if command -v bat >/dev/null 2>&1; then
	lwrite real "$TMP/fakebin:$PATH" --lang lib/foo.rb
	grep -q "^ ${E}\[[0-9;]*m" "$TMP/data/session-view/walk-pr/real.md" \
		&& ok "real bat colours a Ruby hunk" || bad "real bat colours a Ruby hunk"
else
	echo "  skip  real bat not installed"
fi

echo "$((checks - fails))/$checks passed"
[ "$fails" -eq 0 ]

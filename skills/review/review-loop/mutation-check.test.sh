#!/bin/bash
# mutation-check.py turns a repo's opt-in `test:mutation:changed` script into review-loop
# findings. The checks that matter are the honest-failure ones: a script that failed, or
# printed no MUTATION_REPORTS line, must read as a check that did not run, never as zero
# survivors; and `verify` may confirm a fix only when the rerun shows that exact mutant
# Killed. The package manager is a shim on PATH, so no Node or Stryker is needed.
#   ./mutation-check.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MC="$HERE/mutation-check.py"
fails=0
ok() { echo "  ok  $1"; }
bad() { echo "  FAIL  $1"; fails=$((fails + 1)); }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/mutation-check.XXXXXX") || { echo "mktemp failed"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
TMP=$(cd "$TMP" && pwd -P)
g() { git -c core.hooksPath=/dev/null -c commit.gpgsign=false -c user.email=t@t -c user.name=t "$@"; }
# field <json file> <python expression over d>. eval is deliberate: every expression is a
# literal written in this file, and the JSON comes from the script under test.
field() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2], {"d": d}))' "$@"; }

# The fake Stryker. FAKE_MODE picks what it does; it always writes the report Stryker
# would, keyed relative to the package, with that package as projectRoot.
cat > "$TMP/fake-stryker.py" <<'PY'
import json, os, sys
mode = os.environ.get("FAKE_MODE", "gaps")
pkg = os.path.join(os.getcwd(), "packages", "app")
report = os.path.join(pkg, "reports", "mutation", "mutation.json")
print("stryker: mutating", *sys.argv[1:])
if mode == "real":
    # Replays a real Stryker report (FIXTURE) as if Stryker had just written it. Only
    # projectRoot changes: the real one was the absolute path of the machine it ran on.
    pkg = os.path.join(os.getcwd(), "packages", "shared")
    report = os.path.join(pkg, "reports", "mutation", "mutation.json")
    rep = json.load(open(os.environ["FIXTURE"]))
    rep["projectRoot"] = pkg
    os.makedirs(os.path.dirname(report), exist_ok=True)
    json.dump(rep, open(report, "w"))
    print("MUTATION_REPORTS " + json.dumps([{"package": "shared", "report": report, "files": list(rep["files"])}]))
    sys.exit(0)
if mode == "noline":
    sys.exit(0)
if mode == "noreport":
    print("MUTATION_REPORTS " + json.dumps([{"package": "app", "report": report + ".missing", "files": ["src/a.ts"]}])); sys.exit(0)
if mode in ("badkey", "malformed"):
    # badkey: a report naming a file that is not there. malformed: a mutant with no location.
    files = ({"src/gone.ts": {"source": "", "mutants": []}} if mode == "badkey"
             else {"src/a.ts": {"source": "", "mutants": [{"id": "1", "status": "Survived"}]}})
    os.makedirs(os.path.dirname(report), exist_ok=True)
    json.dump({"schemaVersion": "1", "projectRoot": pkg, "files": files}, open(report, "w"))
    print("MUTATION_REPORTS " + json.dumps([{"package": "app", "report": report, "files": list(files)}])); sys.exit(0)
def m(i, line, c1, c2, status, repl=">"):
    return {"id": str(i), "mutatorName": "EqualityOperator", "replacement": repl, "status": status,
            "coveredBy": ["t1"], "killedBy": ["t1"] if status == "Killed" else [],
            "location": {"start": {"line": line, "column": c1}, "end": {"line": line, "column": c2}}}
src = open(os.path.join(pkg, "src", "a.ts")).read()
shift = 1 if mode == "moved" else 0
status = {"gaps": "Survived", "killed": "Killed", "moved": "Killed", "survived": "Survived", "crash": "Killed"}[mode]
mutants = [
    m(1, 2 + shift, 5, 11, status),           # changed line: the finding under test
    m(2, 1, 11, 12, "Survived", "2"),          # unchanged line: never a finding
    m(3, 3, 5, 10, "Killed"),                  # changed line, killed: not a gap
    m(4, 3, 5, 10, "NoCoverage", "true"),      # changed line, no coverage: a gap
    m(5, 3, 5, 10, "Timeout", "false"),        # changed line, timeout: not a gap
]
os.makedirs(os.path.dirname(report), exist_ok=True)
json.dump({"schemaVersion": "1", "thresholds": {"high": 80, "low": 60}, "projectRoot": pkg,
           "files": {"src/a.ts": {"language": "typescript", "source": src, "mutants": mutants}},
           "testFiles": {"src/a.test.ts": {"tests": [{"id": "t1", "name": "a works"}]}}},
          open(report, "w"))
print("MUTATION_REPORTS " + json.dumps([{"package": "app", "report": report, "files": ["src/a.ts"]}]))
# A real script prints the line for the packages that ran and still exits 1 when another
# package's Stryker failed, so a crash leaves a readable line and report behind.
if mode == "crash":
    print("stryker: boom in another package", file=sys.stderr); sys.exit(1)
PY

mkdir -p "$TMP/bin"
for pm in npm pnpm; do
	cat > "$TMP/bin/$pm" <<SH
#!/bin/sh
echo "$pm \$*" >> "$TMP/calls"
# npm separates the script's arguments with --; drop everything up to it.
[ "$pm" = npm ] && { while [ "\$#" -gt 0 ] && [ "\$1" != "--" ]; do shift; done; shift; } || shift 2
exec python3 "$TMP/fake-stryker.py" "\$@"
SH
	chmod +x "$TMP/bin/$pm"
done
export PATH="$TMP/bin:$PATH"

r="$TMP/repo"
mkdir -p "$r/packages/app/src"
g init -q -b main "$r"
printf 'const n = 1;\nif (x >= 3) {}\nreturn ok;\n' > "$r/packages/app/src/a.ts"
g -C "$r" add -A && g -C "$r" commit -qm base
g -C "$r" checkout -qb feature
printf 'const n = 1;\nif (x >= 4) {}\nreturn ok2;\n' > "$r/packages/app/src/a.ts"
g -C "$r" commit -qam change
out="$TMP/out"

# --- not opted in: nothing runs ------------------------------------------------
: > "$TMP/calls"
(cd "$r" && python3 "$MC" run --base main --out "$out/absent") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = absent ] \
	&& ok "no package.json reads as not opted in" || bad "no package.json reads as not opted in (exit $code)"
[ ! -s "$TMP/calls" ] && [ ! -e "$out/absent.log" ] \
	&& ok "not opted in runs nothing" || bad "not opted in runs nothing"

printf '{"scripts":{"test":"vitest"}}\n' > "$r/package.json"
(cd "$r" && python3 "$MC" run --base main --out "$out/absent2") > "$TMP/o.json"
[ "$(field "$TMP/o.json" 'd["status"]')" = absent ] && [ ! -s "$TMP/calls" ] \
	&& ok "a package.json without the script reads as not opted in" \
	|| bad "a package.json without the script reads as not opted in"

printf '{"scripts":{"test:mutation:changed":"node scripts/mutation-changed.mjs"}}\n' > "$r/package.json"
g -C "$r" add package.json && g -C "$r" commit -qm optin

# --- opted in: findings are the gaps on changed lines ----------------------------
: > "$TMP/calls"
(cd "$r/packages" && python3 "$MC" run --base main --out "$out/c1") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = ran ] \
	&& ok "an opted-in run reads as ran" || bad "an opted-in run reads as ran (exit $code: $(cat "$TMP/o.json"))"
grep -qx 'npm run test:mutation:changed -- main' "$TMP/calls" \
	&& ok "npm gets the base after --" || bad "npm gets the base after -- ($(cat "$TMP/calls"))"
[ "$(field "$TMP/o.json" 'sorted(f["status"] for f in d["findings"])')" = "['NoCoverage', 'Survived']" ] \
	&& ok "only Survived and NoCoverage on changed lines become findings" \
	|| bad "only Survived and NoCoverage on changed lines become findings (got $(field "$TMP/o.json" '[(f["line"], f["status"]) for f in d["findings"]]'))"
[ "$(field "$TMP/o.json" '[f["file"] for f in d["findings"]][0]')" = packages/app/src/a.ts ] \
	&& ok "a report key resolves to its repo path through projectRoot" \
	|| bad "a report key resolves to its repo path through projectRoot"
[ "$(field "$TMP/o.json" '[f["description"] for f in d["findings"] if f["status"]=="Survived"][0]')" \
	= 'no test fails if `x >= 4` becomes `>` at packages/app/src/a.ts:2' ] \
	&& ok "a survivor is framed as a test gap" || bad "a survivor is framed as a test gap ($(field "$TMP/o.json" 'd["findings"]'))"
[ "$(field "$TMP/o.json" 'd["on_changed_lines"]')" = "{'Survived': 1, 'Killed': 1, 'NoCoverage': 1, 'Timeout': 1}" ] \
	&& ok "every status on changed lines is counted" || bad "every status on changed lines is counted ($(field "$TMP/o.json" 'd["on_changed_lines"]'))"
[ -s "$out/c1.log" ] && [ -s "$out/c1.json" ] \
	&& ok "the log and the verdict are written beside --out" || bad "the log and the verdict are written beside --out"

# --- the base is passed explicitly, never left to the script's default -----------
# A script defaulting to local `main` mutates whatever a stale local main says changed
# (in one repo, 32 files the branch never touched). The review's own base must reach it.
g -C "$r" branch -q review-base main
: > "$TMP/calls"
(cd "$r" && python3 "$MC" run --base review-base --out "$out/explicit") > "$TMP/o.json"
grep -qx 'npm run test:mutation:changed -- review-base' "$TMP/calls" \
	&& grep -q '^stryker: mutating review-base$' "$out/explicit.log" \
	&& ok "the review's base reaches the script as its argument" \
	|| bad "the review's base reaches the script as its argument ($(cat "$TMP/calls"))"
[ "$(field "$TMP/o.json" 'd["merge_base"]')" = "$(g -C "$r" merge-base HEAD review-base)" ] \
	&& ok "changed lines are measured against the same base" \
	|| bad "changed lines are measured against the same base"
(cd "$r" && python3 "$MC" run --out "$out/nobase") >/dev/null 2>&1; code=$?
[ "$code" = 2 ] && ok "run refuses to start without --base" || bad "run refuses to start without --base (exit $code)"

# --- failures are checks that did not run ----------------------------------------
for mode in crash noline noreport badkey malformed; do
	(cd "$r" && FAKE_MODE=$mode python3 "$MC" run --base main --out "$out/$mode") > "$TMP/o.json"; code=$?
	if [ "$code" = 1 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = failed ] \
		&& [ "$(field "$TMP/o.json" '"findings" in d')" = False ]; then
		ok "$mode reads as failed, with no findings list ($(field "$TMP/o.json" 'd["reason"]'))"
	else
		bad "$mode reads as failed, with no findings list (exit $code: $(cat "$TMP/o.json"))"
	fi
done
(cd "$r" && python3 "$MC" run --base no-such-ref --out "$out/badbase") > "$TMP/o.json"; code=$?
[ "$code" = 1 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = failed ] \
	&& ok "an unresolvable base reads as failed" || bad "an unresolvable base reads as failed (exit $code)"

# --- verify: only the exact mutant Killed counts -------------------------------
sid=$(field "$out/c1.json" '[f["id"] for f in d["findings"] if f["status"]=="Survived"][0]')
nid=$(field "$out/c1.json" '[f["id"] for f in d["findings"] if f["status"]=="NoCoverage"][0]')
(cd "$r" && FAKE_MODE=killed python3 "$MC" verify --before "$out/c1.json" --ids "$sid,$nid" --out "$out/v1") > "$TMP/v.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/v.json" '[k["id"] for k in d["killed"]]')" = "['$sid']" ] \
	&& ok "verify confirms a mutant the rerun shows Killed" || bad "verify confirms a mutant the rerun shows Killed ($(cat "$TMP/v.json"))"
[ "$(field "$TMP/v.json" 'd["not_killed"]')" = "[{'id': '$nid', 'status': 'NoCoverage'}]" ] \
	&& ok "verify does not confirm a mutant still uncovered" || bad "verify does not confirm a mutant still uncovered ($(field "$TMP/v.json" 'd["not_killed"]'))"
[ "$(field "$TMP/v.json" 'd["killed"][0]["killed_by"]')" = "['a works']" ] \
	&& ok "verify names the killing test" || bad "verify names the killing test"
(cd "$r" && FAKE_MODE=survived python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/v2") > "$TMP/v.json"
[ "$(field "$TMP/v.json" 'd["killed"]')" = "[]" ] && [ "$(field "$TMP/v.json" 'len(d["not_killed"])')" = 1 ] \
	&& ok "verify does not confirm a mutant that still survives" || bad "verify does not confirm a mutant that still survives"
(cd "$r" && FAKE_MODE=moved python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/v3") > "$TMP/v.json"
[ "$(field "$TMP/v.json" 'd["killed"]')" = "[]" ] && [ "$(field "$TMP/v.json" 'd["missing"]')" = "['$sid']" ] \
	&& ok "a Killed mutant at another location is not the one fixed" || bad "a Killed mutant at another location is not the one fixed ($(cat "$TMP/v.json"))"
(cd "$r" && FAKE_MODE=crash python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/v4") > "$TMP/v.json"; code=$?
[ "$code" = 1 ] && [ "$(field "$TMP/v.json" 'd["killed"]')" = "[]" ] \
	&& ok "a failed rerun confirms nothing" || bad "a failed rerun confirms nothing (exit $code)"

# --- a real Stryker 10.1.1 report ---------------------------------------------
# The fake above writes the report shape this script expects, so it cannot catch a
# misreading of the real one. testdata/ holds a real report, trimmed to six mutants:
# Stryker 10.1.1 run by scripts/mutation-changed.mjs on TaskRatchet's packages/shared,
# with a weakly tested isPositiveStake (only `isPositiveStake(500)` is checked) planted at
# the end of formatMoney.ts. Kept: two survivors on the planted `return cents > 0;`, three
# Killed mutants on the planted lines (one spanning all three), and a survivor on line
# 120, which the planted change never touched. The branch here adds exactly those lines.
FIXTURE="$HERE/testdata/stryker-10.1.1-shared.mutation.json"
rr="$TMP/real"
mkdir -p "$rr/packages/shared/src"
g init -q -b main "$rr"
printf '{"scripts":{"test:mutation:changed":"node scripts/mutation-changed.mjs"}}\n' > "$rr/package.json"
python3 - "$FIXTURE" "$rr/packages/shared/src/formatMoney.ts" <<'PY'
import json, sys
src = json.load(open(sys.argv[1]))["files"]["src/formatMoney.ts"]["source"]
planted = "\nexport function isPositiveStake(cents: number): boolean {\n  return cents > 0;\n}\n"
assert src.endswith(planted), "the fixture's source no longer ends with the planted function"
open(sys.argv[2], "w").write(src[: -len(planted)])
open(sys.argv[2] + ".planted", "w").write(src)
PY
g -C "$rr" add -A && g -C "$rr" commit -qm base
g -C "$rr" checkout -qb feature
mv "$rr/packages/shared/src/formatMoney.ts.planted" "$rr/packages/shared/src/formatMoney.ts"
g -C "$rr" commit -qam plant
(cd "$rr" && FAKE_MODE=real FIXTURE="$FIXTURE" python3 "$MC" run --base main --out "$out/real") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = ran ] \
	&& ok "a real report reads as ran" || bad "a real report reads as ran (exit $code: $(cat "$TMP/o.json"))"
[ "$(field "$TMP/o.json" 'd["mutants_total"]')" = 6 ] \
	&& [ "$(field "$TMP/o.json" 'd["on_changed_lines"]')" = "{'Killed': 3, 'Survived': 2}" ] \
	&& ok "a real report's survivor on an unchanged line is left out" \
	|| bad "a real report's survivor on an unchanged line is left out ($(field "$TMP/o.json" 'd.get("on_changed_lines")'))"
[ "$(field "$TMP/o.json" '[(f["file"], f["line"], f["status"], f["original"], f["replacement"]) for f in d["findings"]]' | tr -d '\n')" \
	= "[('packages/shared/src/formatMoney.ts', 157, 'Survived', 'cents > 0', 'true'), ('packages/shared/src/formatMoney.ts', 157, 'Survived', 'cents > 0', 'cents >= 0')]" ] \
	&& ok "a real survivor comes out at its file:line with its original and replacement text" \
	|| bad "a real survivor comes out at its file:line with its original and replacement text ($(field "$TMP/o.json" '[(f["file"], f["line"], f["original"], f["replacement"]) for f in d["findings"]]'))"
[ "$(field "$TMP/o.json" 'sorted(f["description"] for f in d["findings"])')" \
	= "['no test fails if \`cents > 0\` becomes \`cents >= 0\` at packages/shared/src/formatMoney.ts:157', 'no test fails if \`cents > 0\` becomes \`true\` at packages/shared/src/formatMoney.ts:157']" ] \
	&& ok "a real survivor is described from the report's own source text" \
	|| bad "a real survivor is described from the report's own source text ($(field "$TMP/o.json" '[f["description"] for f in d["findings"]]'))"
[ "$(field "$TMP/o.json" '{tuple(f["covered_by"]) for f in d["findings"]}')" \
	= "{('isPositiveStake (planted, weakly tested) accepts a positive stake',)}" ] \
	&& ok "a real survivor names the tests that ran it" \
	|| bad "a real survivor names the tests that ran it ($(field "$TMP/o.json" '[f["covered_by"] for f in d["findings"]]'))"

# --- git config cannot rename the diff's paths ----------------------------------
# With diff.mnemonicPrefix the new side is w/<path>, and with diff.noprefix it has no
# prefix; either would put every mutant off the changed lines and read as a clean run.
for cfg in diff.mnemonicPrefix diff.noprefix; do
	g -C "$r" config "$cfg" true
	(cd "$r" && python3 "$MC" run --base main --out "$out/cfg") > "$TMP/o.json"
	g -C "$r" config --unset "$cfg"
	[ "$(field "$TMP/o.json" 'sorted(f["id"] for f in d["findings"])')" = "$(field "$out/c1.json" 'sorted(f["id"] for f in d["findings"])')" ] \
		&& ok "$cfg does not move the findings off the changed lines" \
		|| bad "$cfg does not move the findings off the changed lines ($(field "$TMP/o.json" 'd.get("findings")'))"
done

# --- package manager ---------------------------------------------------------
: > "$r/pnpm-lock.yaml"
: > "$TMP/calls"
(cd "$r" && python3 "$MC" run --base main --out "$out/pnpm") >/dev/null
grep -qx 'pnpm run test:mutation:changed main' "$TMP/calls" \
	&& ok "a pnpm lockfile runs the script through pnpm" || bad "a pnpm lockfile runs the script through pnpm ($(cat "$TMP/calls"))"

python3 "$MC" --selftest >/dev/null && ok "selftest" || bad "selftest"

echo
[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }

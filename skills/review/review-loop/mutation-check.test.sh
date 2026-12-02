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
if os.environ.get("PROBE"):
    # Records whether a verdict file was on disk while the script ran: a run that dies
    # here must leave no verdict behind, an earlier one included.
    open(os.environ["PROBE"] + ".seen", "w").write(str(os.path.exists(os.environ["PROBE"])))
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
if mode == "nothing":
    # Nothing changed that the script mutates: no reports at all, which is a clean run.
    print("MUTATION_REPORTS []"); sys.exit(0)
if mode == "stderrfirst":
    # An obsolete line on stderr, then the final one on stdout: the last line written is
    # the one that counts, whichever stream carried it.
    print("MUTATION_REPORTS " + json.dumps([{"package": "app", "report": report + ".obsolete", "files": ["src/a.ts"]}]),
          file=sys.stderr, flush=True)
    print("MUTATION_REPORTS []", flush=True); sys.exit(0)
if mode == "hang":
    # Stryker's workers are grandchildren of the package manager. This one keeps no pipe
    # open, so only killing the process group stops it.
    import subprocess, time
    gc = subprocess.Popen(["sleep", "60"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    open(os.environ["GRANDCHILD_PID"], "w").write(str(gc.pid))
    sys.stdout.flush(); time.sleep(60); sys.exit(0)
if mode in ("badkey", "malformed", "zeromutants", "emptyreport"):
    # badkey: a report naming a file that is not there. malformed: a mutant with no location.
    # zeromutants / emptyreport: a report with no mutants for the file its entry lists.
    survivor = {"id": "1", "mutatorName": "EqualityOperator", "replacement": ">", "status": "Survived",
                "location": {"start": {"line": 1, "column": 1}, "end": {"line": 1, "column": 2}}}
    files = {"badkey": {"src/gone.ts": {"source": "", "mutants": [survivor]}},
             "malformed": {"src/a.ts": {"source": "", "mutants": [{"id": "1", "status": "Survived"}]}},
             "zeromutants": {"src/a.ts": {"source": "", "mutants": []}},
             "emptyreport": {}}[mode]
    os.makedirs(os.path.dirname(report), exist_ok=True)
    json.dump({"schemaVersion": "1", "projectRoot": pkg, "files": files}, open(report, "w"))
    print("MUTATION_REPORTS " + json.dumps([{"package": "app", "report": report, "files": list(files) or ["src/a.ts"]}])); sys.exit(0)
def m(i, line, c1, c2, status, repl=">"):
    return {"id": str(i), "mutatorName": "EqualityOperator", "replacement": repl, "status": status,
            "coveredBy": ["t1"], "killedBy": ["t1"] if status == "Killed" else [],
            "location": {"start": {"line": line, "column": c1}, "end": {"line": line, "column": c2}}}
if mode == "quoted":
    # A survivor in a file whose name git quotes in a diff header.
    name = 'src/we"ird.ts'
    files = {name: {"language": "typescript", "source": open(os.path.join(pkg, name)).read(),
                    "mutants": [m(7, 1, 5, 11, "Survived")]}}
    os.makedirs(os.path.dirname(report), exist_ok=True)
    json.dump({"schemaVersion": "1", "projectRoot": pkg, "files": files}, open(report, "w"))
    print("MUTATION_REPORTS " + json.dumps([{"package": "app", "report": report, "files": list(files)}])); sys.exit(0)
src = open(os.path.join(pkg, "src", "a.ts")).read()
shift = 1 if mode == "moved" else 0
status = {"gaps": "Survived", "killed": "Killed", "moved": "Killed", "survived": "Survived", "crash": "Killed",
          "stale": "Survived", "stalekilled": "Killed", "untracked": "Survived", "timeout": "Timeout"}[mode]
mutants = [
    m(1, 2 + shift, 5, 11, status),           # changed line: the finding under test
    m(2, 1, 11, 12, "Survived", "2"),          # unchanged line: never a finding
    m(3, 3, 5, 10, "Killed"),                  # changed line, killed: not a gap
    m(4, 3, 5, 10, "NoCoverage", "true"),      # changed line, no coverage: a gap
    m(5, 3, 5, 10, "Timeout", "false"),        # changed line, timeout: not a gap
]
files = {"src/a.ts": {"language": "typescript", "source": src, "mutants": mutants}}
if mode == "untracked":
    # A script that also mutates the new file nobody has `git add`ed yet.
    files["src/new.ts"] = {"language": "typescript", "source": open(os.path.join(pkg, "src", "new.ts")).read(),
                           "mutants": [m(6, 1, 5, 11, "Survived")]}
os.makedirs(os.path.dirname(report), exist_ok=True)
json.dump({"schemaVersion": "1", "thresholds": {"high": 80, "low": 60}, "projectRoot": pkg, "files": files,
           "testFiles": {"src/a.test.ts": {"tests": [{"id": "t1", "name": "a works"}]}}},
          open(report, "w"))
if mode in ("stale", "stalekilled"):
    # The report an earlier run left on disk: this run wrote nothing, yet points at it.
    old = os.path.getmtime(report) - 3600
    os.utime(report, (old, old))
print("MUTATION_REPORTS " + json.dumps([{"package": "app", "report": report, "files": list(files)}]))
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
for mode in crash noline noreport badkey malformed zeromutants emptyreport stale; do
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
# The control for zeromutants and emptyreport: no report at all is a clean run.
(cd "$r" && FAKE_MODE=nothing python3 "$MC" run --base main --out "$out/nothing") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" '(d["status"], d["findings"])')" = "('ran', [])" ] \
	&& ok "MUTATION_REPORTS [] reads as ran with no findings" || bad "MUTATION_REPORTS [] reads as ran with no findings (exit $code: $(cat "$TMP/o.json"))"
# ...but the changed source file it left unmutated is named, so the run does not read as
# having checked it. The control: c1's report covers the same file, so c1 names nothing.
[ "$(field "$TMP/o.json" 'd["unmutated"]')" = "['packages/app/src/a.ts']" ] \
	&& [ "$(field "$out/c1.json" 'd["unmutated"]')" = "[]" ] \
	&& ok "a changed tracked source file no report covers is named as not mutated" \
	|| bad "a changed tracked source file no report covers is named as not mutated ($(field "$TMP/o.json" 'd.get("unmutated")'), c1: $(field "$out/c1.json" 'd.get("unmutated")'))"
# The last MUTATION_REPORTS line written wins across both streams. Read separately, the
# obsolete stderr line would land after the final stdout one and point at no report.
(cd "$r" && FAKE_MODE=stderrfirst python3 "$MC" run --base main --out "$out/stderrfirst") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" '(d["status"], d["findings"])')" = "('ran', [])" ] \
	&& ok "an obsolete stderr line before the final stdout line does not win" \
	|| bad "an obsolete stderr line before the final stdout line does not win (exit $code: $(cat "$TMP/o.json"))"

# --- a run that dies leaves no verdict, not an earlier one -----------------------
# A background run killed before it writes <out>.json must read as not checked; a
# verdict from an earlier attempt at the same --out would read as this one's result.
cp "$out/c1.json" "$out/retry.json"
(cd "$r" && FAKE_MODE=nothing PROBE="$out/retry.json" python3 "$MC" run --base main --out "$out/retry") >/dev/null
[ "$(cat "$out/retry.json.seen" 2>/dev/null)" = False ] \
	&& ok "run deletes an earlier verdict at its --out before the script starts" \
	|| bad "run deletes an earlier verdict at its --out before the script starts (seen: $(cat "$out/retry.json.seen" 2>/dev/null))"
# A run that exits before it starts the script (here: not a git repo) is no different.
mkdir "$TMP/notrepo"
cp "$out/c1.json" "$out/early.json"
(cd "$TMP/notrepo" && python3 "$MC" run --base main --out "$out/early") >/dev/null 2>&1; code=$?
[ "$code" = 2 ] && [ ! -e "$out/early.json" ] \
	&& ok "a run that exits early (not a git repo) still deletes an earlier verdict" \
	|| bad "a run that exits early (not a git repo) still deletes an earlier verdict (exit $code; left: $([ -e "$out/early.json" ] && echo yes || echo no))"

# A package.json that cannot be read cannot say the repo did not opt in.
for manifest in '{"scripts": {nope' '[]' '{"scripts": "x"}'; do
	printf '%s\n' "$manifest" > "$r/package.json"
	: > "$TMP/calls"
	(cd "$r" && python3 "$MC" run --base main --out "$out/manifest") > "$TMP/o.json"; code=$?
	if [ "$code" = 1 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = failed ] && [ ! -s "$TMP/calls" ]; then
		ok "a malformed package.json ($manifest) reads as failed, not absent"
	else
		bad "a malformed package.json ($manifest) reads as failed, not absent (exit $code: $(cat "$TMP/o.json"))"
	fi
done
g -C "$r" checkout -q -- package.json

# --- untracked files ---------------------------------------------------------
# `git diff <merge-base>` does not list a file nobody has added yet. Its mutants must
# still count when the script mutates it, and when the script does not, the verdict
# must name it rather than read as a clean run over it.
printf 'if (y >= 1) {}\n' > "$r/packages/app/src/new.ts"
printf 'test\n' > "$r/packages/app/src/new.test.ts"
(cd "$r" && FAKE_MODE=untracked python3 "$MC" run --base main --out "$out/untracked") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" '[f["line"] for f in d["findings"] if f["file"]=="packages/app/src/new.ts"]')" = "[1]" ] \
	&& ok "a survivor in an untracked new file is a finding" \
	|| bad "a survivor in an untracked new file is a finding (exit $code: $(field "$TMP/o.json" 'd.get("findings")'))"
[ "$(field "$TMP/o.json" 'd["unmutated"]')" = "[]" ] \
	&& ok "an untracked file the script mutated is not listed as unchecked" \
	|| bad "an untracked file the script mutated is not listed as unchecked ($(field "$TMP/o.json" 'd.get("unmutated")'))"
(cd "$r" && python3 "$MC" run --base main --out "$out/untracked2") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" 'd["unmutated"]')" = "['packages/app/src/new.ts']" ] \
	&& ok "an untracked source file no report covers is named, tests left out" \
	|| bad "an untracked source file no report covers is named, tests left out (exit $code: $(field "$TMP/o.json" 'd.get("unmutated")'))"
rm "$r/packages/app/src/new.ts" "$r/packages/app/src/new.test.ts"

# --- routing: findings carry bucket.py's fields themselves ---------------------
python3 -c 'import json,sys; json.dump(json.load(open(sys.argv[1]))["findings"], sys.stdout)' "$out/c1.json" \
	| python3 "$HERE/bucket.py" > "$TMP/b.json" 2>&1; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/b.json" '(len(d["auto_fix"]), len(d["ask"]), len(d["skip"]))')" = "(2, 0, 0)" ] \
	&& ok "mutation findings route to auto_fix through bucket.py as emitted" \
	|| bad "mutation findings route to auto_fix through bucket.py as emitted (exit $code: $(cat "$TMP/b.json"))"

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
# Stryker counts Timeout as detected, but a slow machine times out as readily as a new test.
(cd "$r" && FAKE_MODE=timeout python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/vtimeout") > "$TMP/v.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/v.json" '(d["killed"], d["not_killed"])')" = "([], [{'id': '$sid', 'status': 'Timeout'}])" ] \
	&& ok "verify does not confirm a mutant the rerun shows as Timeout" \
	|| bad "verify does not confirm a mutant the rerun shows as Timeout (exit $code: $(cat "$TMP/v.json"))"
(cd "$r" && FAKE_MODE=crash python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/v4") > "$TMP/v.json"; code=$?
[ "$code" = 1 ] && [ "$(field "$TMP/v.json" 'd["killed"]')" = "[]" ] \
	&& ok "a failed rerun confirms nothing" || bad "a failed rerun confirms nothing (exit $code)"
# An earlier run's report that already shows the mutant Killed is the one way a rerun
# that wrote nothing could confirm a fix nobody made.
(cd "$r" && FAKE_MODE=stalekilled python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/v5") > "$TMP/v.json"; code=$?
[ "$code" = 1 ] && [ "$(field "$TMP/v.json" '(d["status"], d["killed"], d["missing"])')" = "('failed', [], ['$sid'])" ] \
	&& ok "verify does not confirm a fix from a stale report" || bad "verify does not confirm a fix from a stale report (exit $code: $(cat "$TMP/v.json"))"
(cd "$r" && python3 "$MC" verify --before "$out/c1.json" --ids "nope" --out "$out/v6") >/dev/null 2>&1; code=$?
[ "$code" = 2 ] && [ ! -e "$out/v6.json" ] \
	&& ok "an id not in the earlier verdict is a usage error" || bad "an id not in the earlier verdict is a usage error (exit $code)"
for ids in "" ","; do
	: > "$TMP/calls"
	(cd "$r" && python3 "$MC" verify --before "$out/c1.json" --ids "$ids" --out "$out/v7") >/dev/null 2>&1; code=$?
	[ "$code" = 2 ] && [ ! -s "$TMP/calls" ] && [ ! -e "$out/v7.json" ] \
		&& ok "--ids '$ids' is a usage error that reruns nothing" \
		|| bad "--ids '$ids' is a usage error that reruns nothing (exit $code, calls: $(cat "$TMP/calls"))"
done
printf '{"status": "ran", nope' > "$out/corrupt.json"
for before in "$out/no-such-verdict.json" "$out/corrupt.json"; do
	: > "$TMP/calls"
	(cd "$r" && python3 "$MC" verify --before "$before" --ids "$sid" --out "$out/v8") > "$TMP/v.json" 2> "$TMP/v.err"; code=$?
	if [ "$code" = 1 ] && ! grep -q Traceback "$TMP/v.err" && [ ! -s "$TMP/calls" ] \
		&& [ "$(field "$out/v8.json" '(d["status"], d["killed"], d["missing"])')" = "('failed', [], ['$sid'])" ]; then
		ok "an unreadable --before ($(basename "$before")) is a failed verify, not a traceback"
	else
		bad "an unreadable --before ($(basename "$before")) is a failed verify, not a traceback (exit $code: $(cat "$TMP/v.err"))"
	fi
	rm -f "$out/v8.json"
done
# An earlier verify's `killed` list must not outlive a verify that wrote nothing: a
# reader would take those ids as confirmed. v1 confirmed $sid; each call below exits
# before it writes, on a usage error or outside a git repo.
for how in ids-empty not-a-repo; do
	cp "$out/v1.json" "$out/vstale.json"
	if [ "$how" = ids-empty ]; then
		(cd "$r" && python3 "$MC" verify --before "$out/c1.json" --ids "" --out "$out/vstale") >/dev/null 2>&1; code=$?
	else
		(cd "$TMP/notrepo" && python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/vstale") >/dev/null 2>&1; code=$?
	fi
	[ "$code" = 2 ] && [ ! -e "$out/vstale.json" ] \
		&& ok "a verify that exits early ($how) deletes an earlier verdict at its --out" \
		|| bad "a verify that exits early ($how) deletes an earlier verdict at its --out (exit $code; left: $([ -e "$out/vstale.json" ] && echo yes || echo no))"
done
# ...but never the --before it is about to read.
cp "$out/c1.json" "$out/self.json"
: > "$TMP/calls"
(cd "$r" && python3 "$MC" verify --before "$out/self.json" --ids "$sid" --out "$out/self") >/dev/null 2>&1; code=$?
[ "$code" = 2 ] && cmp -s "$out/c1.json" "$out/self.json" && [ ! -s "$TMP/calls" ] \
	&& ok "verify refuses an --out that is its --before, and keeps that file" \
	|| bad "verify refuses an --out that is its --before, and keeps that file (exit $code; kept: $([ -e "$out/self.json" ] && echo yes || echo no))"
# The same file under another name (a hard link here; a case variant on macOS) too.
ln "$out/self.json" "$out/alias.json"
(cd "$r" && python3 "$MC" verify --before "$out/self.json" --ids "$sid" --out "$out/alias") >/dev/null 2>&1; code=$?
[ "$code" = 2 ] && cmp -s "$out/c1.json" "$out/self.json" && [ ! -s "$TMP/calls" ] \
	&& ok "verify refuses an --out that names its --before by another path" \
	|| bad "verify refuses an --out that names its --before by another path (exit $code; kept: $([ -e "$out/self.json" ] && echo yes || echo no))"
# An earlier verdict that cannot be deleted (a directory here) stops both commands with
# exit 1 before any Stryker run, so a stale verdict is never left looking current.
mkdir -p "$out/stuck.json/x"
for cmd in run verify; do
	: > "$TMP/calls"
	if [ "$cmd" = run ]; then
		(cd "$r" && python3 "$MC" run --base main --out "$out/stuck") >/dev/null 2>&1; code=$?
	else
		(cd "$r" && python3 "$MC" verify --before "$out/c1.json" --ids "$sid" --out "$out/stuck") >/dev/null 2>&1; code=$?
	fi
	[ "$code" = 1 ] && [ ! -s "$TMP/calls" ] \
		&& ok "$cmd stops with exit 1 when the earlier verdict cannot be deleted" \
		|| bad "$cmd stops with exit 1 when the earlier verdict cannot be deleted (exit $code; Stryker ran: $([ -s "$TMP/calls" ] && echo yes || echo no))"
done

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
# Sorted: two findings share a line, so their order is the order of their hash-derived ids.
[ "$(field "$TMP/o.json" 'sorted((f["file"], f["line"], f["status"], f["original"], f["replacement"]) for f in d["findings"])' | tr -d '\n')" \
	= "[('packages/shared/src/formatMoney.ts', 157, 'Survived', 'cents > 0', 'cents >= 0'), ('packages/shared/src/formatMoney.ts', 157, 'Survived', 'cents > 0', 'true')]" ] \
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

# --- names git quotes in a diff header ------------------------------------------
# core.quotePath=false still leaves a name holding a double quote or a tab quoted:
# +++ "b/packages/app/src/we\"ird.ts". Read as-is, it matches no report key and does not
# end in .ts, so its survivor and its unmutated entry would both vanish.
rq="$TMP/quoted"
mkdir -p "$rq/packages/app/src"
g init -q -b main "$rq"
printf '{"scripts":{"test:mutation:changed":"node scripts/mutation-changed.mjs"}}\n' > "$rq/package.json"
g -C "$rq" add -A && g -C "$rq" commit -qm base
g -C "$rq" checkout -qb feature
printf 'if (q >= 1) {}\n' > "$rq/packages/app/src/we\"ird.ts"
printf 'if (t >= 1) {}\n' > "$rq/packages/app/src/t"$'\t'"ab.ts"
g -C "$rq" add -A && g -C "$rq" commit -qm quoted
(cd "$rq" && FAKE_MODE=quoted python3 "$MC" run --base main --out "$out/quoted") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" '[(f["file"], f["line"]) for f in d["findings"]]')" = "[('packages/app/src/we\"ird.ts', 1)]" ] \
	&& ok "a survivor in a file whose name git quotes is a finding" \
	|| bad "a survivor in a file whose name git quotes is a finding (exit $code: $(field "$TMP/o.json" 'd.get("findings")'))"
[ "$(field "$TMP/o.json" 'd["unmutated"]')" = "['packages/app/src/t\\tab.ts']" ] \
	&& ok "a changed file whose name git quotes is named as not mutated" \
	|| bad "a changed file whose name git quotes is named as not mutated ($(field "$TMP/o.json" 'd.get("unmutated")'))"

# --- package manager ---------------------------------------------------------
: > "$r/pnpm-lock.yaml"
: > "$TMP/calls"
(cd "$r" && python3 "$MC" run --base main --out "$out/pnpm") >/dev/null
grep -qx 'pnpm run test:mutation:changed main' "$TMP/calls" \
	&& ok "a pnpm lockfile runs the script through pnpm" || bad "a pnpm lockfile runs the script through pnpm ($(cat "$TMP/calls"))"

# --- timeout: the whole process tree dies, and the rest of the run skips the pass -----
rm -f "$r/pnpm-lock.yaml"
tout="$TMP/out-timeout"
gpid="$TMP/grandchild.pid"
(cd "$r" && FAKE_MODE=hang GRANDCHILD_PID="$gpid" python3 "$MC" run --base main --timeout 2 --out "$tout/mutation-c1") > "$TMP/o.json"; code=$?
[ "$code" = 1 ] && [ "$(field "$TMP/o.json" '(d["status"], d["timed_out"])')" = "('failed', True)" ] \
	&& ok "a timeout reads as failed" || bad "a timeout reads as failed (exit $code: $(cat "$TMP/o.json"))"
# A killed worker can linger briefly as an unreaped zombie, which kill -0 still sees.
for _ in 1 2 3 4 5 6 7 8 9 10; do
	{ [ -s "$gpid" ] && kill -0 "$(cat "$gpid")" 2>/dev/null; } || break
	sleep 0.3
done
if [ -s "$gpid" ] && ! kill -0 "$(cat "$gpid")" 2>/dev/null; then
	ok "a timeout kills Stryker's workers, not only the package manager"
else
	bad "a timeout kills Stryker's workers, not only the package manager (pid $(cat "$gpid" 2>/dev/null) still running)"
	kill "$(cat "$gpid")" 2>/dev/null
fi
: > "$TMP/calls"
(cd "$r" && python3 "$MC" run --base main --out "$tout/mutation-c2") > "$TMP/o.json"; code=$?
[ "$code" = 1 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = failed ] && [ ! -s "$TMP/calls" ] \
	&& ok "after a timeout, a later cycle's pass is not run and reads as failed" \
	|| bad "after a timeout, a later cycle's pass is not run and reads as failed (exit $code, calls: $(cat "$TMP/calls"))"
(cd "$r" && python3 "$MC" run --base main --out "$tout/mutation-c1") > "$TMP/o.json"; code=$?
[ "$code" = 0 ] && [ "$(field "$TMP/o.json" 'd["status"]')" = ran ] \
	&& ok "a retry of the timed-out pass itself still runs" || bad "a retry of the timed-out pass itself still runs (exit $code)"

# --- the docs start `run` in the background ---------------------------------------
# DEFAULT_TIMEOUT is longer than the 600 s foreground Bash cap, so a foreground call would
# be cut off before the helper writes a verdict, and the check would vanish unrecorded.
default=$(python3 -c 'import importlib.util,sys; s=importlib.util.spec_from_file_location("mc", sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.DEFAULT_TIMEOUT)' "$MC")
if [ "$default" -gt 540 ]; then
	if grep -q 'timeout: 600000' "$HERE/SKILL.md" "$HERE/references/mutation-testing.md" \
		|| ! grep -q 'run_in_background: true' "$HERE/SKILL.md" \
		|| ! grep -q 'run_in_background: true' "$HERE/references/mutation-testing.md"; then
		bad "the docs run a ${default}s pass in the background, never under the 600 s foreground cap"
	else
		ok "the docs run a ${default}s pass in the background, never under the 600 s foreground cap"
	fi
else
	ok "the default timeout fits under the foreground cap"
fi

python3 "$MC" --selftest >/dev/null && ok "selftest" || bad "selftest"

echo
[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }

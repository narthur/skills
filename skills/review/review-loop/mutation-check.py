#!/usr/bin/env python3
"""Opt-in, diff-scoped mutation testing for review-loop (SKILL.md Step 4c).

A repo opts in by defining a root package.json script `test:mutation:changed`.
Its contract:
  - it takes an optional base ref as its only argument;
  - it mutates the non-test source files changed since `git merge-base HEAD <base>`
    (working tree, so uncommitted edits count);
  - it prints a line `MUTATION_REPORTS <json array>`, each element
    {package, report, files}, where `report` is a Stryker
    mutation-testing-report-schema JSON file. The last such line in its combined
    stdout and stderr is the one read; other output is ignored;
  - it exits 0 when Stryker ran, surviving mutants included, and non-zero only
    when Stryker itself failed.

  mutation-check.py run --base <ref> --out <prefix> [--repo <dir>] [--timeout <s>]
  mutation-check.py verify --before <prefix>.json --ids <id,id,...> --out <prefix>
  mutation-check.py --selftest

`run` first deletes any earlier <prefix>.json, as soon as its arguments parse and before
it looks at the repo, so a run that exits early (not a git repo) or dies before writing
its verdict leaves none behind: a missing verdict means the check did not run (unless it
printed "absent", the one verdict written to no file). If that file cannot be deleted,
`run` exits 1 with a message and prints no verdict.
It reads the root package.json. With no such script it prints
{"status": "absent"} and runs nothing. Otherwise it runs the script with <base>,
writes the output to <prefix>.log, and prints (and writes to <prefix>.json) a
verdict:
  status "ran"    -> findings[]: every Survived or NoCoverage mutant on a line the
                     working tree changed since the merge-base, framed as a test gap,
                     each carrying its bucket.py routing fields. An untracked file counts
                     as changed throughout. unmutated[] lists the changed source files,
                     tracked or untracked, that no report covers: they were not checked
                     (a Stryker config may leave them out on purpose, so it is not a failure).
  status "failed" -> reason: a package.json that cannot be read, a non-zero exit, a
                     timeout, a missing MUTATION_REPORTS line, a report that cannot be
                     read, was not written during this run, or has no mutants for the
                     files its entry lists, or an earlier pass with verdicts in the same
                     directory that timed out (the script is then not run at all). This
                     is a check that did NOT run; never read it as zero findings.
Exit 0 for ran or absent, 1 for failed or an earlier verdict that cannot be deleted, 2 for
usage errors or a --repo that is not a git repo.

`verify` deletes any earlier <prefix>.json at the same point and for the same reason as
`run`, after refusing (exit 2) an --out whose <prefix>.json is the --before file. It
re-runs the script with the same base (Stryker's --incremental makes the
rerun cheap) and reports, for each id from the earlier verdict, whether that exact
mutant is now Killed. Only `killed` ids count as fixed; a mutant the rerun shows as
Timeout is not_killed, though Stryker counts it as detected. Exit 0 when the rerun ran
(whatever it found), 1 when it failed or --before cannot be read, in which case no id
is confirmed, and 2 when --ids names no id or one the earlier verdict does not hold.
"""
import argparse
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import time

SCRIPT = "test:mutation:changed"
PREFIX = "MUTATION_REPORTS "
# The statuses that mean "no test noticed this change". Timeout, CompileError,
# RuntimeError and Ignored are not test gaps; Killed is the goal.
GAP_STATUSES = ("Survived", "NoCoverage")
# Longer than the 600 s foreground Bash cap on purpose: a 15-file api diff takes 4.5+
# minutes, so SKILL.md has the orchestrator start `run` in the background, where no cap
# cuts the helper off before it writes a verdict.
DEFAULT_TIMEOUT = 1500
# A report written before the run started is an earlier run's. The slack covers
# filesystems that store modification times to the second or coarser.
MTIME_SLACK = 2
# Untracked files a Stryker setup could mutate. Tests, mocks and type declarations are
# not mutated, so an untracked one is not a gap.
SOURCE_EXTS = (".js", ".jsx", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".cts", ".vue", ".svelte")
NOT_SOURCE = re.compile(r"(^|/)(__tests__|__mocks__)/|\.(test|spec)\.[^/]+$|\.d\.[cm]?ts$")


class _AllLines:
    """Every line of a file: an untracked file is new, so all of it changed."""

    def __contains__(self, n):
        return True


ALL_LINES = _AllLines()


def _git(repo, *args):
    p = subprocess.run(["git", "-c", "core.quotePath=false", *args], cwd=repo, capture_output=True)
    # Decoded by hand, not text=True: universal newlines would turn a lone \r inside a
    # changed line into a line break and throw changed_lines' hunk-body count off.
    out, err = (b.decode("utf-8", "surrogateescape") for b in (p.stdout, p.stderr))
    if p.returncode:
        raise subprocess.CalledProcessError(p.returncode, p.args, out, err)
    return out


def toplevel(repo):
    return _git(repo, "rev-parse", "--show-toplevel").strip()


def detect(root):
    """The command that runs the opt-in script, or None when the repo has not opted in.

    Raises ValueError when package.json exists but cannot be read: whether the repo
    opted in is then unknown, and reading that as "not opted in" would drop a check
    the repo asked for without a word."""
    pj = os.path.join(root, "package.json")
    try:
        with open(pj) as fh:
            pkg = json.load(fh)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as e:
        raise ValueError(f"cannot read {pj}, so whether the repo opted in is unknown: {e}") from None
    if not isinstance(pkg, dict):
        raise ValueError(f"{pj} is not a JSON object, so whether the repo opted in is unknown")
    scripts = pkg.get("scripts")
    if scripts is not None and not isinstance(scripts, dict):
        raise ValueError(f"{pj} has a `scripts` that is not an object, so whether the repo opted in is unknown")
    if not scripts or SCRIPT not in scripts:
        return None
    pm = str(pkg.get("packageManager") or "").split("@")[0]
    if not pm:
        for lock, name in (("pnpm-lock.yaml", "pnpm"), ("yarn.lock", "yarn"),
                           ("bun.lockb", "bun"), ("bun.lock", "bun")):
            if os.path.exists(os.path.join(root, lock)):
                pm = name
                break
    if pm in ("pnpm", "yarn", "bun"):
        return [pm, "run", SCRIPT]
    # npm passes arguments to the script only after `--`.
    return ["npm", "run", SCRIPT, "--"]


def parse_reports_line(text):
    """The MUTATION_REPORTS array from the script's output, or raise ValueError."""
    line = None
    for raw in text.splitlines():
        if raw.startswith(PREFIX):
            line = raw[len(PREFIX):]
    if line is None:
        raise ValueError(f"no `{PREFIX.strip()}` line in the script's output")
    try:
        reports = json.loads(line)
    except ValueError as e:
        raise ValueError(f"`{PREFIX.strip()}` line is not JSON: {e}") from None
    if not isinstance(reports, list) or not all(
        isinstance(r, dict) and isinstance(r.get("report"), str) for r in reports
    ):
        raise ValueError(f"`{PREFIX.strip()}` is not a list of {{package, report, files}}")
    return reports


HUNK = re.compile(r"^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
# git's C-style escapes in a quoted path: \" \\ \a \b \t \n \v \f \r, or three octal digits.
C_ESCAPE = re.compile(rb'\\([0-7]{3}|.)', re.DOTALL)
C_ESCAPES = {b'"': b'"', b"\\": b"\\", b"a": b"\a", b"b": b"\b", b"t": b"\t",
             b"n": b"\n", b"v": b"\v", b"f": b"\f", b"r": b"\r"}


def unquote_path(s):
    """A diff header path with git's quoting undone.

    core.quotePath=false leaves non-ASCII bytes alone, but git still quotes a name that
    holds a double quote, a backslash or a control character such as a tab, prefix
    included: "b/we\\"ird.ts". Left quoted, the path matches no report key and does not
    end in a source extension, so its survivors and its unmutated entry both vanish."""
    if len(s) < 2 or s[0] != '"' or s[-1] != '"':
        return s
    raw = s[1:-1].encode("utf-8", "surrogateescape")
    raw = C_ESCAPE.sub(lambda m: bytes([int(m[1], 8)]) if len(m[1]) == 3 else C_ESCAPES.get(m[1], m[1]), raw)
    return raw.decode("utf-8", "surrogateescape")


def same_file(a, b):
    """Whether a and b both exist and are one file (same inode)."""
    try:
        return os.path.samefile(a, b)
    except OSError:
        return False


def changed_lines(diff_text):
    """{repo-relative path: set of new-side line numbers} from a `git diff -U0`."""
    out, path, body = {}, None, 0
    # split("\n"), not splitlines(): git breaks lines only on \n, and splitlines also
    # breaks on a form feed or U+2028 inside a line, which would throw the body count off.
    for line in diff_text.split("\n"):
        if line.startswith("\\"):
            continue  # `\ No newline at end of file`: not counted in the hunk header
        if body > 0:
            # Inside a hunk every line is content, however it starts: a removed
            # `-- x` and an added `++ y` would otherwise read as a file header.
            body -= 1
            continue
        if line.startswith("+++ "):
            # git appends a tab to a path containing a space, and quotes one holding a
            # double quote, a backslash or a control character.
            target = unquote_path(line[4:].rstrip("\t"))
            path = None if target == "/dev/null" else target.removeprefix("b/")
            continue
        m = HUNK.match(line)
        if m:
            old_n = int(m.group(1) if m.group(1) is not None else 1)
            start, count = int(m.group(2)), int(m.group(3) if m.group(3) is not None else 1)
            body = old_n + count
            if path is not None:
                out.setdefault(path, set()).update(range(start, start + count))
    return out


def branch_changes(root, base):
    mb = _git(root, "merge-base", "HEAD", base).strip()
    diff = _git(root, "diff", "-U0", "--no-color", "--no-ext-diff",
                # Fixed prefixes: diff.mnemonicPrefix or diff.noprefix would otherwise
                # rename every path, and no mutant would land on a changed line.
                "--src-prefix=a/", "--dst-prefix=b/", mb, "--")
    changed = changed_lines(diff)
    # `git diff <mb>` leaves out untracked files, so a new file not yet added would
    # have every mutant dropped as off the changed lines. All of an untracked file is new.
    untracked = [p for p in _git(root, "ls-files", "-z", "--others", "--exclude-standard").split("\0") if p]
    for p in untracked:
        changed[p] = ALL_LINES
    return mb, changed


def is_source(path):
    return path.endswith(SOURCE_EXTS) and not NOT_SOURCE.search(path)


def unmutated(changed, covered):
    """The changed source files no report covers, tracked or untracked.

    Without this list, a changed file the script did not mutate (MUTATION_REPORTS [],
    or an entry whose `files` leaves it out) reads as "ran, 0 findings" over code no
    mutant touched. A file whose only change is a deletion has no new line a mutant
    could land on, so it is not listed."""
    return sorted(p for p, lines in changed.items()
                  if is_source(p) and p not in covered and (lines is ALL_LINES or lines))


def mutant_lines(m):
    """The lines a mutant spans. End is exclusive, so an end at column 1 stops a line short."""
    loc = m["location"]
    first, last = loc["start"]["line"], loc["end"]["line"]
    if last > first and loc["end"].get("column", 1) <= 1:
        last -= 1
    return range(first, last + 1)


def snippet(source, loc, limit=60):
    """The original text a mutant replaced, collapsed to one short line."""
    if not isinstance(source, str):
        return None
    lines = source.split("\n")
    (sl, sc), (el, ec) = (loc["start"]["line"], loc["start"]["column"]), (loc["end"]["line"], loc["end"]["column"])
    if sl < 1 or el > len(lines):
        return None
    if sl == el:
        text = lines[sl - 1][sc - 1:ec - 1]
    else:
        text = "\n".join([lines[sl - 1][sc - 1:], *lines[sl:el - 1], lines[el - 1][:ec - 1]])
    return short(text, limit)


def short(text, limit=60):
    text = " ".join(str(text).split())
    return text if len(text) <= limit else text[: limit - 1] + "…"


def mutant_key(path, m):
    loc = m["location"]
    return "|".join([
        path, m.get("mutatorName", ""), str(m.get("replacement", "")),
        f'{loc["start"]["line"]}:{loc["start"]["column"]}-{loc["end"]["line"]}:{loc["end"]["column"]}',
    ])


def mutant_id(key):
    return "m" + hashlib.sha256(key.encode()).hexdigest()[:8]


def report_path(root, report, key):
    """The repo-relative path of a report's file key.

    Stryker writes keys relative to its own cwd and records that cwd as
    projectRoot. Without projectRoot, try the repo root, then each directory
    between the report and the repo root."""
    candidates = []
    if isinstance(report.get("projectRoot"), str):
        candidates.append(report["projectRoot"])
    candidates.append(root)
    d = os.path.dirname(os.path.realpath(report["_path"]))
    while d.startswith(root + os.sep):
        candidates.append(d)
        d = os.path.dirname(d)
    for base in candidates:
        full = key if os.path.isabs(key) else os.path.join(base, key)
        if os.path.exists(full):
            return os.path.relpath(os.path.realpath(full), root)
    return None


def load_reports(root, entries, started):
    """[(report dict with _path)], or raise ValueError naming the report that failed.

    `started` is when this run began. A report older than that is one an earlier run
    left on disk, and reading it would report that run's result as this one's."""
    loaded = []
    for e in entries:
        path = e["report"] if os.path.isabs(e["report"]) else os.path.join(root, e["report"])
        try:
            mtime = os.path.getmtime(path)
            with open(path) as fh:
                rep = json.load(fh)
        except (OSError, ValueError) as err:
            raise ValueError(f"cannot read report {path}: {err}") from None
        if mtime < started - MTIME_SLACK:
            raise ValueError(f"report {path} was last written {round(started - mtime)}s before this run "
                             "started, so it is an earlier run's report, not this run's result")
        if not isinstance(rep, dict) or not isinstance(rep.get("files"), dict):
            raise ValueError(f"report {path} has no `files` object; not a mutation-testing-report-schema file")
        claimed = e.get("files") or []
        if claimed and not any(fr.get("mutants") for fr in rep["files"].values()):
            # Stryker found something to mutate in the files it was given, or the run
            # went wrong; zero mutants for a non-empty file list is not a clean result.
            raise ValueError(f"report {path} has no mutants, though its entry lists {len(claimed)} "
                             "file(s) to mutate; Stryker produced nothing to check")
        rep["_path"] = path
        loaded.append(rep)
    return loaded


def test_names(rep, ids):
    names = {}
    for tf in (rep.get("testFiles") or {}).values():
        for t in tf.get("tests") or []:
            if "id" in t:
                names[str(t["id"])] = t.get("name", str(t["id"]))
    return [names.get(str(i), str(i)) for i in ids or []]


def iter_mutants(root, reports):
    """(repo-relative path, mutant, file result, report) for every mutant in every report."""
    for rep in reports:
        for key, fr in rep["files"].items():
            path = report_path(root, rep, key)
            if path is None:
                raise ValueError(f"report {rep['_path']} names {key!r}, which exists under neither its projectRoot nor the repo")
            for m in fr.get("mutants") or []:
                yield path, m, fr, rep


def finding(path, m, fr, rep):
    loc = m["location"]
    lines = mutant_lines(m)
    original = snippet(fr.get("source"), loc)
    repl = m.get("replacement")
    where = f"{path}:{loc['start']['line']}"
    if original is not None and repl is not None:
        change = f"`{original}` becomes `{short(repl)}`"
    else:
        change = f"the {m.get('mutatorName', 'unknown')} mutation is applied"
    if m["status"] == "NoCoverage":
        desc = f"no test runs {where}, so nothing fails if {change}"
    else:
        desc = f"no test fails if {change} at {where}"
    key = mutant_key(path, m)
    return {
        "id": mutant_id(key),
        "key": key,
        # bucket.py's routing fields. Not Haiku-scored: the tool has shown that no test
        # fails with the mutant applied. The fix is a new test, a pure test-only addition
        # that binds nothing, so all three Step 8a dimensions are low.
        "agent": "mutation",
        "score": 80,
        "risk": "low",
        "always_ask": False,
        "cost_recurrence": "once",
        "behavioral": False,
        "file": path,
        "line": loc["start"]["line"],
        "line_range": f"{lines.start}-{lines.stop - 1}",
        "status": m["status"],
        "mutator": m.get("mutatorName"),
        "original": original,
        "replacement": repl,
        "covered_by": test_names(rep, m.get("coveredBy")),
        "description": desc,
        "suggested_fix": (
            "add or strengthen a test that fails when this mutant is applied; "
            "it counts only once a rerun shows the mutant Killed"
        ),
    }


def gather(root, entries, changed, started):
    reports = load_reports(root, entries, started)
    findings, counts, total = [], {}, 0
    covered = {report_path(root, rep, k) for rep in reports for k in rep["files"]}
    for path, m, fr, rep in iter_mutants(root, reports):
        total += 1
        lines = changed.get(path, set())
        if not any(n in lines for n in mutant_lines(m)):
            continue
        counts[m["status"]] = counts.get(m["status"], 0) + 1
        if m["status"] in GAP_STATUSES:
            findings.append(finding(path, m, fr, rep))
    findings.sort(key=lambda f: (f["file"], f["line"], f["id"]))
    return findings, counts, total, covered


def execute(root, cmd, base, log, timeout):
    """Run the script; (exit code or None on timeout, output text, seconds)."""
    t0 = time.time()
    try:
        # Its own session, so a timeout can kill the whole process group: killing only
        # the package manager would leave Stryker and its test-runner workers running.
        # stderr goes down the stdout pipe: the last MUTATION_REPORTS line is the one read,
        # and reading the streams separately would put every stderr line after every
        # stdout line, whichever came last.
        p = subprocess.Popen([*cmd, base], cwd=root, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, start_new_session=True)
    except OSError as e:
        code, text = 127, f"cannot run {cmd[0]}: {e}\n"
    else:
        try:
            out, _ = p.communicate(timeout=timeout)
            code = p.returncode
        except subprocess.TimeoutExpired:
            code = None
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                out, _ = p.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                # A process that left the group still holds the pipe; give up on the output.
                p.kill()
                out = ""
        text = out or ""
    secs = round(time.time() - t0, 1)
    os.makedirs(os.path.dirname(os.path.abspath(log)), exist_ok=True)
    with open(log, "w") as fh:
        fh.write(text)
    return code, text, secs


def earlier_timeout(out):
    """The verdict file of an earlier pass in --out's directory that timed out, or None.

    A pass that timed out once will time out again on the next cycle, at the same cost,
    so the rest of the run skips it. Its own earlier verdict is not counted, so a manual
    retry of that one pass (with a longer --timeout) still runs."""
    d = os.path.dirname(os.path.abspath(out))
    own = os.path.abspath(out) + ".json"
    try:
        names = sorted(os.listdir(d))
    except OSError:
        return None
    for name in names:
        p = os.path.join(d, name)
        if not name.endswith(".json") or p == own:
            continue
        try:
            with open(p) as fh:
                v = json.load(fh)
        except (OSError, ValueError):
            continue
        if isinstance(v, dict) and v.get("script") == SCRIPT and v.get("timed_out") is True:
            return p
    return None


def check(root, base, out, timeout):
    try:
        cmd = detect(root)
    except ValueError as e:
        return {"status": "failed", "script": SCRIPT, "base": base, "reason": str(e)}
    if cmd is None:
        return {"status": "absent", "script": SCRIPT}
    earlier = earlier_timeout(out)
    if earlier:
        return {"status": "failed", "script": SCRIPT, "base": base, "skipped_after": earlier,
                "reason": f"not run: an earlier mutation pass in this run timed out ({earlier}), "
                          "and this one would cost as much again"}
    log = out + ".log"
    verdict = {"status": "failed", "script": SCRIPT, "base": base, "command": [*cmd, base], "log": log}
    try:
        verdict["merge_base"], changed = branch_changes(root, base)
    except subprocess.CalledProcessError as e:
        verdict["reason"] = f"cannot diff against {base!r}: {e.stderr.strip() or e}"
        return verdict
    started = time.time()
    code, text, secs = execute(root, cmd, base, log, timeout)
    verdict.update(exit=code, seconds=secs)
    if code is None:
        verdict.update(timed_out=True, reason=f"timed out after {timeout}s")
        return verdict
    if code != 0:
        verdict["reason"] = f"script exited {code}; Stryker failed (see {log})"
        return verdict
    try:
        entries = parse_reports_line(text)
        findings, counts, total, covered = gather(root, entries, changed, started)
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        # A malformed report must still produce a failed verdict, not a traceback.
        verdict["reason"] = str(e) if isinstance(e, ValueError) else f"malformed report ({type(e).__name__}: {e})"
        return verdict
    verdict.update(status="ran", reason=None, reports=entries, mutants_total=total,
                   on_changed_lines=counts, findings=findings,
                   unmutated=unmutated(changed, covered))
    return verdict


def verify(root, before, ids, out, timeout):
    wanted = [i for i in ids if i]
    by_id = {f["id"]: f for f in before.get("findings", [])}
    unknown = [i for i in wanted if i not in by_id]
    if unknown:
        # A usage error (exit 2), not a failed rerun (exit 1): nothing was run.
        print(f"mutation-check: ids not in the earlier verdict: {', '.join(unknown)}", file=sys.stderr)
        raise SystemExit(2)
    gone = {"status": "failed", "script": SCRIPT, "killed": [], "not_killed": [], "missing": wanted}
    try:
        cmd = detect(root)
    except ValueError as e:
        return {**gone, "reason": str(e)}
    if cmd is None:
        return {**gone, "reason": f"the {SCRIPT} script is gone"}
    log = out + ".log"
    base = before["base"]
    started = time.time()
    code, text, secs = execute(root, cmd, base, log, timeout)
    res = {**gone, "base": base, "log": log, "exit": code, "seconds": secs}
    if code is None:
        res.update(timed_out=True, reason=f"timed out after {timeout}s")
        return res
    if code != 0:
        res["reason"] = f"script exited {code}; Stryker failed (see {log})"
        return res
    try:
        reports = load_reports(root, parse_reports_line(text), started)
        now = {mutant_key(p, m): (m, rep) for p, m, _fr, rep in iter_mutants(root, reports)}
    except (ValueError, KeyError, TypeError, AttributeError) as e:
        res["reason"] = str(e) if isinstance(e, ValueError) else f"malformed report ({type(e).__name__}: {e})"
        return res
    killed, not_killed, missing = [], [], []
    for i in wanted:
        hit = now.get(by_id[i]["key"])
        if hit is None:
            missing.append(i)
        elif hit[0]["status"] == "Killed":
            # Killed only. Stryker counts Timeout as detected too, but a timeout can come
            # from a slow machine or a hung worker as easily as from the new test, so it
            # does not confirm that the test catches the mutant.
            killed.append({"id": i, "killed_by": test_names(hit[1], hit[0].get("killedBy"))})
        else:
            not_killed.append({"id": i, "status": hit[0]["status"]})
    res.update(status="ran", reason=None, killed=killed, not_killed=not_killed, missing=missing)
    return res


def _emit(obj, out):
    text = json.dumps(obj, indent=2)
    if out:
        os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
        with open(out + ".json", "w") as fh:
            fh.write(text + "\n")
    print(text)


def _selftest():
    # The line contract: last MUTATION_REPORTS line wins, anything else is refused.
    assert parse_reports_line("noise\nMUTATION_REPORTS []\n") == []
    assert parse_reports_line('MUTATION_REPORTS [{"report":"a"}]\nMUTATION_REPORTS []') == []
    for bad in ("no line here", "MUTATION_REPORTS {nope", 'MUTATION_REPORTS {"report":"a"}',
                'MUTATION_REPORTS [{"package":"p"}]'):
        try:
            parse_reports_line(bad)
        except ValueError:
            continue
        raise AssertionError(f"accepted {bad!r}")

    diff = "\n".join([
        "diff --git a/src/a.ts b/src/a.ts", "--- a/src/a.ts", "+++ b/src/a.ts",
        "@@ -3 +3 @@", "-old", "+new", "@@ -10,0 +11,2 @@", "+a", "+b",
        "@@ -20,3 +22,0 @@", "-x", "-y", "-z", "\\ No newline at end of file",
        "diff --git a/gone.ts b/gone.ts", "--- a/gone.ts", "+++ /dev/null", "@@ -1 +0,0 @@", "-q",
    ])
    assert changed_lines(diff) == {"src/a.ts": {3, 11, 12}}, changed_lines(diff)
    # A path with a space carries git's trailing tab; hunk bodies that look like
    # `---`/`+++` headers (a removed `-- x`, an added `++ y`) are still content.
    tricky = "\n".join([
        "--- a/sp ace.ts\t", "+++ b/sp ace.ts\t", "@@ -1 +1 @@", "--- old comment", "+++ new",
        "@@ -9,0 +10 @@", "+++ added line, not a header", "@@ -20,0 +21 @@", "+x",
    ])
    assert changed_lines(tricky) == {"sp ace.ts": {1, 10, 21}}, changed_lines(tricky)
    # A name git quotes: a double quote, a tab (with a space, so the trailing tab too),
    # and an octal-escaped byte. Unquoted names pass through untouched.
    quoted = "\n".join(['+++ "b/we\\"ird.ts"', "@@ -0,0 +1 @@", "+a",
                        '+++ "b/t a\\tb.ts"\t', "@@ -0,0 +2 @@", "+b",
                        '+++ "b/\\303\\274.ts"', "@@ -0,0 +3 @@", "+c"])
    assert changed_lines(quoted) == {'we"ird.ts': {1}, "t a\tb.ts": {2}, "ü.ts": {3}}, changed_lines(quoted)
    assert unquote_path("b/plain.ts") == "b/plain.ts" and unquote_path('"') == '"'
    # Every other entry of the escape table, and a lone byte that is not UTF-8.
    assert unquote_path('"b/\\\\\\a\\b\\n\\v\\f\\r.ts"') == "b/\\\a\b\n\v\f\r.ts"
    assert unquote_path('"b/\\377.ts"') == "b/\udcff.ts"
    ff = "\n".join(["--- a/a.c", "+++ b/a.c", "@@ -1,0 +2,2 @@", "+x\x0c\ry", "+++ y", "@@ -9,0 +10 @@", "+z"])
    assert changed_lines(ff) == {"a.c": {2, 3, 10}}, changed_lines(ff)

    def mut(sl, sc, el, ec, status="Survived"):
        return {"id": "1", "mutatorName": "EqualityOperator", "replacement": ">",
                "status": status, "location": {"start": {"line": sl, "column": sc}, "end": {"line": el, "column": ec}}}
    assert list(mutant_lines(mut(4, 1, 6, 1))) == [4, 5]
    assert list(mutant_lines(mut(4, 1, 6, 2))) == [4, 5, 6]
    assert list(mutant_lines(mut(4, 3, 4, 5))) == [4]

    src = "const a = 1;\nif (x >= 3) {}\n"
    assert snippet(src, mut(2, 5, 2, 11)["location"]) == "x >= 3"
    f = finding("src/a.ts", mut(2, 5, 2, 11), {"source": src}, {})
    assert f["description"] == "no test fails if `x >= 3` becomes `>` at src/a.ts:2", f
    f = finding("src/a.ts", mut(2, 5, 2, 11, "NoCoverage"), {"source": src}, {})
    assert f["description"].startswith("no test runs src/a.ts:2"), f
    assert finding("src/a.ts", mut(2, 5, 2, 11), {"source": src}, {})["id"] == f["id"], "id must not depend on status"
    assert finding("src/a.ts", mut(2, 5, 2, 12), {"source": src}, {})["id"] != f["id"]

    for p, src in (("src/a.ts", True), ("pkg/src/b.tsx", True), ("lib/c.mjs", True),
                   ("src/a.test.ts", False), ("src/__mocks__/m.ts", False), ("src/t.d.ts", False),
                   ("README.md", False), ("src/a.spec.js", False)):
        assert is_source(p) is src, p
    assert 1 in ALL_LINES and 10 ** 6 in ALL_LINES
    changed = {"src/a.ts": {1}, "src/gone.ts": set(), "src/a.test.ts": {1}, "new.ts": ALL_LINES,
               "README.md": {1}, "src/b.ts": {2}}
    assert unmutated(changed, {"src/b.ts"}) == ["new.ts", "src/a.ts"], unmutated(changed, {"src/b.ts"})

    assert detect("/nonexistent-dir-for-selftest") is None
    print("selftest ok")


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--selftest", action="store_true")
    sub = ap.add_subparsers(dest="cmd")
    r = sub.add_parser("run")
    r.add_argument("--base", required=True)
    r.add_argument("--out", required=True)
    r.add_argument("--repo", default=".")
    r.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT)
    v = sub.add_parser("verify")
    v.add_argument("--before", required=True)
    v.add_argument("--ids", required=True)
    v.add_argument("--out", required=True)
    v.add_argument("--repo", default=".")
    v.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT)
    args = ap.parse_args(argv)
    if args.selftest:
        _selftest()
        return 0
    if args.cmd is None:
        ap.error("a subcommand is required")
    # An earlier verdict at this path must not outlive this call: a run or verify that
    # exits early (not a git repo, a usage error) or dies before writing its own (killed,
    # out of memory, session ended) would leave the earlier one to be read as this call's
    # result, and an earlier verify's `killed` list as confirmed fixes. So it goes before
    # the repo check, the first exit a call can reach (--selftest and a missing
    # subcommand exit earlier, but neither is a run).
    stale = args.out + ".json"
    if args.cmd == "verify" and (os.path.realpath(stale) == os.path.realpath(args.before)
                                 or same_file(stale, args.before)):
        # Deleting it would delete the verdict verify is about to read. realpath alone
        # misses a hard link and, on a case-insensitive filesystem, a case variant.
        print(f"mutation-check: --out {args.out} would overwrite --before {args.before}", file=sys.stderr)
        return 2
    try:
        os.remove(stale)
    except FileNotFoundError:
        pass
    except OSError as e:
        print(f"mutation-check: cannot remove the earlier verdict {stale}: {e}", file=sys.stderr)
        return 1
    try:
        # Real paths throughout: Stryker records its cwd as projectRoot, and on macOS
        # a temp dir is reachable as both /var/... and /private/var/....
        root = os.path.realpath(toplevel(args.repo))
    except subprocess.CalledProcessError as e:
        print(f"mutation-check: not a git repo: {e.stderr.strip()}", file=sys.stderr)
        return 2
    if args.cmd == "run":
        verdict = check(root, args.base, args.out, args.timeout)
        _emit(verdict, None if verdict["status"] == "absent" else args.out)
        return 1 if verdict["status"] == "failed" else 0
    ids = [i for i in args.ids.split(",") if i]
    if not ids:
        # A usage error, not "verify everything": nothing to confirm, so nothing is run.
        print("mutation-check: --ids names no mutant id", file=sys.stderr)
        return 2
    try:
        with open(args.before) as fh:
            before = json.load(fh)
        if not isinstance(before, dict):
            raise ValueError("not a JSON object")
    except (OSError, ValueError) as e:
        # The earlier verdict is gone or corrupt, so no id can be looked up: a failed
        # verify that confirms nothing, recorded like any other, not a traceback.
        res = {"status": "failed", "script": SCRIPT, "killed": [], "not_killed": [], "missing": ids,
               "reason": f"cannot read the earlier verdict {args.before}: {e}"}
        _emit(res, args.out)
        return 1
    if before.get("status") != "ran":
        print("mutation-check: the earlier verdict did not run, so it has nothing to verify", file=sys.stderr)
        return 2
    res = verify(root, before, ids, args.out, args.timeout)
    _emit(res, args.out)
    return 0 if res["status"] == "ran" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

package report

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/narthur/skills/packages/looper/internal/evidence"
	"github.com/narthur/skills/packages/looper/internal/run"
)

// shBudget bounds every subprocess this package starts.
//
// NOT the Python's — pr-report.py's `sh()` passes no timeout at all and can hang forever on a
// stuck gh. (push-check.py does pass `timeout=20`, which is where this line's wording came
// from; it was copied with the number and without the fact.) A bound this port adds, with the
// same value its sibling gate uses so an operator sees one figure.
//
// Threaded through shTimeout rather than read inline, so the kill branch can be exercised in
// milliseconds. With the constant inline that claim was false by construction: a const cannot
// be lowered by a test, so the one branch deciding whether a hung gh fails open or closed had
// no test and could not have one.
const shBudget = 20 * time.Second

// result is one subprocess outcome, INCLUDING its stderr. The Python throws stderr away on
// the probe — `rc, num, _ = sh(...)` — which is the whole defect this file exists to fix: the
// discarded stream is the only thing that says why gh failed.
type result struct {
	// Runnable is false when the program could not be started at all: not installed, not
	// executable, not on PATH. Distinct from "ran and failed", which has an exit code.
	Runnable bool
	Code     int
	Out, Err string
	// Drained is false when the output pipe could not be read to EOF within the drain bound,
	// which happens when a DESCENDANT of the child inherited it and outlived it. The child's
	// exit status is still trustworthy in that case; `Out` is NOT, because the descendant
	// writes into the same fd and therefore into the same buffer. Measured: a `gh pr list`
	// that exited 0 printing nothing — meaning there is no PR — alongside a descendant that
	// printed "42" yielded Out="42", and FindPR answered "PR #42" for a PR that does not
	// exist, after which the disclosure was commented onto it. Any caller that READS Out must
	// test this; a caller that only needs the exit status must not, because rejecting those
	// is what made a `gh pr comment` that had already landed read as failed.
	Drained bool
}

func sh(repo, prog string, args ...string) result {
	return shTimeout(repo, shBudget, prog, args...)
}

func shTimeout(repo string, budget time.Duration, prog string, args ...string) result {
	// internal/run bounds the call: the budget, and a drain bound so a grandchild holding the
	// pipes cannot hold the call past it. What each ending means here is decided below.
	rr := run.Run(repo, budget, prog, args...)
	err := rr.Error
	r := result{Runnable: true, Drained: true,
		Out: strings.TrimSpace(string(rr.Out)), Err: strings.TrimSpace(string(rr.Err))}
	switch {
	case err == nil:
		return r
	// The child exited CLEANLY and only the DRAIN timed out, because a descendant inherited
	// the output pipe and outlived it. The EXIT STATUS is a real success; `Out` is not
	// trustworthy, so this sets Drained false rather than claiming the output is whole.
	//
	// Both halves are load-bearing and each was measured after getting it wrong. Rejecting the
	// whole call — which is what happened before this arm existed — made a `gh pr comment`
	// that had ALREADY LANDED read as failed, so the body was deferred and Step 0c posted a
	// SECOND public disclosure; under the production 20s budget, with 19 of them unused.
	// Accepting it as a success WITH its output — the first version of this arm — let the
	// descendant's bytes become the answer: measured, a `gh pr list` that exited 0 printing
	// NOTHING, meaning there is no PR, alongside a descendant printing "42", gave Out="42",
	// FindPR said "PR #42", and the disclosure was commented onto a PR that does not exist for
	// this branch. The descendant is not a bystander; it writes into the same fd.
	//
	// `!rr.Expired` means a call whose own deadline expired is never reported as a success.
	// It cannot tell a kill from a drain: a kill is an ExitError, which the default arm takes.
	case !rr.Expired && !rr.Drained:
		r.Drained = false
		drain := "a descendant held the output pipe past the drain bound (" + err.Error() +
			"), so the output cannot be trusted; the subprocess itself exited cleanly"
		// APPENDED, not assigned: gh's stderr is the only stream that says what gh thought,
		// and the arm one level down was fixed for dropping it. This one dropped it too.
		if r.Err != "" {
			drain += "; its stderr: " + r.Err
		}
		r.Err = drain
		return r
	// OUR OWN budget cancelled the probe before the fork. `Start` checks the context after
	// LookPath and returns `ctx.Err()`, so without this arm it fell to the "never started"
	// test below and answered "install gh" for a gh the caller's own deadline cancelled.
	//
	// The test is on the ERROR's identity and NOT on `rr.Expired`, which was the first
	// attempt and asked the clock instead. `Start` returns a missing binary's lookPathErr
	// BEFORE it consults the context, so with both true at once that arm claimed an uninstalled
	// gh and reported "gh ran and failed" — measured, `Runnable=true Code=1` with "executable
	// file not found in $PATH" in the very same string.
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, context.Canceled):
		r.Code = 1
		if r.Err == "" {
			r.Err = err.Error()
		}
		return r
	// Never STARTED: not installed, not executable, the wrong format. The remedy is to
	// install gh, which is never the advice for a gh that ran.
	case !rr.Started:
		r.Runnable, r.Code = false, 127
		if r.Err == "" {
			r.Err = err.Error()
		}
		return r
	default:
		// Everything else RAN. Including a signalled process killed by something other than
		// this function's own budget, which is deliberately not folded in with "not
		// installed": the two call for opposite actions. A signal is not a value any caller
		// here could read as "cannot tell", so it becomes 1 with the signal named in Err.
		// Also an I/O copy error, which names a process that did run, and a drain failure on
		// a call whose budget had expired.
		r.Code = 1
		if errors.As(err, new(*exec.ExitError)) && rr.Code >= 0 {
			r.Code = rr.Code
		}
		// The DRAIN cause has to be stated even when gh wrote to stderr, or gh's own words
		// stand as the cause of a failure they had nothing to do with: a deprecation warning
		// on a working `gh pr comment` rendered as "gh ran and failed (warning: ...)". The
		// drain reason goes first and gh's stderr is labelled as possibly unrelated.
		if errors.Is(err, exec.ErrWaitDelay) {
			drain := "the subprocess outlived the drain bound (" + err.Error() + ")"
			if r.Err != "" {
				drain += "; gh's own stderr, which may be unrelated: " + r.Err
			}
			r.Err = drain
		}
		if r.Err == "" {
			r.Err = err.Error()
		}
		return r
	}
}

// PRState is what the probe actually established. The Python collapses the first three into
// one — `if rc != 0 or not num:` prints "no PR yet" — and that assertion is wrong in two of
// the three cases, on a machine where this repo has already watched `gh` fail with a keychain
// TLS error while `git push` worked. An instrument that asserts a cause it never checked is
// the defect class this whole port keeps finding; here it tells an operator to create a PR
// when the actual problem is that gh cannot reach GitHub.
type PRState int

const (
	// PRFound: gh answered and named a PR.
	PRFound PRState = iota
	// NoPR: gh answered and said there are none — meaning it printed an EMPTY JSON ARRAY,
	// `[]`. Not empty stdout: the probe now asks REST (`gh api` on evidence.PRsForBranch),
	// which answers the same `[]`; the lines below date from `gh pr list --json number`, and empty
	// output from it reaches json.Unmarshal("") and comes back GhFailed, because a descendant
	// sharing the fd can produce empty output just as easily as gh can. This comment said the
	// opposite for one commit — "it exits 0 with empty output for no PRs" — which was true of
	// the pre-`--json` command and was left standing when the probe changed. Verified against
	// the live repo: `--head` on a branch with no PR gives rc 0 and `[]`; on this branch it
	// gives `[{"number":5}]`. The bare `gh pr list` without `--json` does print nothing for no
	// PR, which is where the stale sentence came from, and is not the command used here.
	// `gh pr view` is the other contrast: it exits 1 for no PR, the same code it uses for
	// every other failure, which is why the probe does not use it.
	NoPR
	// GhUnrunnable: gh never started — not installed, not executable, or the wrong binary
	// format. NOT a kill: this said "or was killed" and no kill has reached it since shTimeout
	// grew an arm for the deadline, because a kill before the fork is a context error and one
	// after it is an ExitError, so both land on GhFailed. A state nothing can produce is worse
	// than an undocumented one — it tells a reader a cause has been accounted for.
	GhUnrunnable
	// GhFailed: gh ran and failed, or this function's own budget cancelled it. Auth, rate
	// limit, TLS, a network error, a repo it cannot see, a hang. Its stderr is the only thing
	// that says which, so it is carried, not dropped.
	GhFailed
	// NoBranch: there was no branch to look a PR up by — a detached HEAD, an unborn branch, or
	// a `git branch --show-current` that could not run. GH WAS NEVER ASKED. This state exists
	// because folding it into GhFailed made Note() say "gh ran and failed … Step 0c can flush
	// it once gh works" for a gh that was never invoked and a condition no amount of gh
	// working will fix — the operator has to check out a branch or pass -branch. That is this
	// file's own defect class, inside the file written to remove it, and the test for the path
	// asserted GhFailed, so it pinned the wrong answer.
	NoBranch
)

// Probe is the answer plus what it rests on.
type Probe struct {
	State  PRState
	Number string
	// Detail is gh's own stderr, or the exec error. Empty only when gh succeeded.
	Detail string
}

// Note says what an operator should do, naming the cause rather than guessing at it.
func (p Probe) Note() string {
	switch p.State {
	case PRFound:
		return fmt.Sprintf("PR #%s", p.Number)
	case NoPR:
		return "no PR for this branch yet — the normal case for a fresh branch, since the " +
			"push gate forces loop-then-push-then-PR"
	case GhUnrunnable:
		return "gh could not be run (" + p.Detail + ") — whether a PR exists is UNKNOWN, " +
			"not answered; install gh or post the report by hand"
	case NoBranch:
		return "no branch to look a PR up by (" + p.Detail + ") — gh was NOT asked, so " +
			"whether a PR exists is unknown; check out a branch or pass -branch. The report " +
			"is kept"
	default:
		return "gh ran and failed (" + p.Detail + ") — whether a PR exists is UNKNOWN, not " +
			"answered; the report is kept, and Step 0c can flush it once gh works"
	}
}

// FindPR asks whether this branch has a PR, in a way whose failure modes are distinguishable.
//
// Every state rather than open-only: a report belongs on the PR whose branch this is even
// after it merges, which is what `gh pr view` does and what Step 0c's backfill needs when the
// PR was merged between the loop finishing and the flush.
func FindPR(repo, branch string) Probe {
	// Why there is no branch, in git's own words when git is what failed. Defaults to the
	// answer for the case where git worked and simply reported no branch.
	gitDetail := "detached HEAD or an unborn branch"
	if branch == "" {
		// `git branch --show-current`, not `rev-parse --abbrev-ref HEAD`. Measured: on an
		// UNBORN branch — a repo with no commits yet — rev-parse exits 128 and prints the
		// literal "HEAD" on stdout, and on a detached HEAD it exits 0 and prints "HEAD",
		// so the caller needs a magic-string check to tell a branch named HEAD from no
		// branch at all. --show-current answers the question asked: the branch name, or
		// empty when there is none, exit 0 either way.
		switch r := sh(repo, "git", "branch", "--show-current"); {
		case !r.Runnable:
			gitDetail = "git could not be run: " + firstLine(r.Err)
		case r.Code != 0:
			gitDetail = "git branch --show-current failed: " + firstLine(r.Err)
		case !r.Drained:
			// A descendant co-wrote this buffer, so the "branch name" may be its bytes.
			gitDetail = "git's output could not be trusted: " + firstLine(r.Err)
		default:
			branch = r.Out
		}
	}
	if branch == "" {
		// No branch to ask about. Not an error: a detached HEAD has no PR by this route, and
		// the report still has to survive. NoBranch rather than GhFailed because gh has not
		// been invoked at this point, and `detail` carries git's own words when git is what
		// failed — the old single detail guessed "detached HEAD?" for an unrunnable git too.
		return Probe{State: NoBranch, Detail: gitDetail}
	}
	// The FULL JSON, not `-q .[0].number`. Asking gh to reduce its answer to a bare number
	// makes any byte on stdout a valid answer, and stdout is shared with every descendant that
	// inherited the fd: measured, a `gh pr list` that exited 0 printing NOTHING — meaning there
	// is no PR for this branch — next to a descendant that printed "42" yielded "42", and the
	// public disclosure was commented onto a PR that does not exist. `Drained` does not catch
	// it, because a descendant that writes and then EXITS leaves Wait with no error at all; it
	// only catches the one that outlives the drain bound. The oracle has to be the SHAPE of the
	// answer rather than the liveness of a pipe. A stray "42" makes `[{"number":9}]42` and
	// `[]42`, neither of which decodes, so contamination is reported as unknown instead of
	// being believed.
	//
	// REST (`gh api`), not `gh pr list`, which is GraphQL: see evidence.PRsForBranch, which also
	// keeps `state=all`. The answer has the same shape — an array of PRs, `[]` for none, exit 0
	// either way and non-zero only when gh itself failed — so every state below is decided as
	// it was. Each element is the whole PR object; only `number` is read.
	r := sh(repo, "gh", "api", evidence.PRsForBranch(branch))
	switch {
	case !r.Runnable:
		return Probe{State: GhUnrunnable, Detail: r.Err}
	case r.Code != 0:
		return Probe{State: GhFailed, Detail: firstLine(r.Err)}
	case !r.Drained:
		return Probe{State: GhFailed, Detail: firstLine(r.Err)}
	}
	var prs []struct {
		Number int `json:"number"`
	}
	if err := json.Unmarshal([]byte(r.Out), &prs); err != nil {
		// Unknown, NOT "no PR": the one thing this probe must never do is assert a cause it
		// has not established, and an answer it cannot read establishes nothing.
		return Probe{State: GhFailed, Detail: fmt.Sprintf(
			"gh's answer could not be read as JSON (%v) — output was %q", err, firstLine(r.Out))}
	}
	if len(prs) == 0 {
		return Probe{State: NoPR}
	}
	return Probe{State: PRFound, Number: strconv.Itoa(prs[0].Number)}
}

func firstLine(s string) string {
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		return strings.TrimSpace(s[:i])
	}
	return s
}

// PostParams is one publish. Body is rendered by Render and passed in, so the thing posted and
// the thing deferred are the same bytes by construction.
type PostParams struct {
	Repo, RunID, Branch string
	// Convergence is the DERIVED word, used for the label and written into the pending file's
	// "label still owed" note so Step 0c applies the same one.
	Convergence string
	// Risk is report.Risk's answer, "" when the plan cannot say: labelled beside the
	// convergence and named in the pending note the same way. "" removes any risk label.
	Risk  string
	Body  string
	Label bool
	// KeepRisk leaves every risk:* label as it stands. Only Flush sets it, for a pending
	// report written before looper v0.2.9, whose notes say nothing about risk: the run never
	// decided one, so neither adding nor removing a level would be its answer.
	KeepRisk bool
	// Diag takes the operator-facing notes. Nothing here writes to stdout.
	Diag io.Writer
	// labelFailed, when set, is marked by every label call that failed in a way that may leave
	// the PR wrong. Post ignores it, since a label there is best-effort; Flush keeps the pending
	// file on it, so the next flush retries the labels.
	labelFailed *bool
}

// failLabel marks a label call that failed, for a caller that asked to know.
func (p PostParams) failLabel() {
	if p.labelFailed != nil {
		*p.labelFailed = true
	}
}

// Post publishes the report, or keeps it. The invariant, which the Python states and this
// keeps: FAIL ON A MISSING REPORT, NEVER ON A FAILED POST. Every path that cannot comment
// writes the pending file, so a transient GitHub error cannot discard the body and leave the
// push gate refusing on advice that could not succeed.
//
// Returns the pending path when one was written. A plain error means the report could not be
// preserved anywhere, the one outcome that loses it. With Label, ErrLabelsUnconfirmed means the
// report IS safe (posted, or kept) but the PR's labels did not read back as this run owes, or
// the PR lookup did not answer so nothing was labelled; ErrLabelsUnconfirmed says the rest.
func Post(p PostParams) (pending string, err error) {
	diag := func(format string, a ...any) {
		if p.Diag != nil {
			fmt.Fprintf(p.Diag, "pr-report: "+format+"\n", a...)
		}
	}

	probe := FindPR(p.Repo, p.Branch)
	if probe.State != PRFound {
		path, werr := WritePending(p.Repo, p.RunID, p.Convergence, p.Risk, p.Body)
		if werr != nil {
			return "", fmt.Errorf("%s, and the report could not be preserved: %w", probe.Note(), werr)
		}
		if probe.State == NoBranch {
			// Step 0c routes by the branch the run recorded, not this HEAD: see below.
			diag("%s — kept at %s", probe.Note(), path)
		} else {
			diag("%s — deferred to %s (Step 0c flushes it)", probe.Note(), path)
		}
		// No PR is the ordinary case on a fresh branch, and the pending note carries the labels.
		// Every other state leaves whether a PR exists UNKNOWN (gh failed, gh could not run, no
		// branch to ask by): a PR may well exist and go unlabelled, so -label says so loudly. The
		// diag above has the full Note; the error names only the cause.
		//
		// No branch is worded apart: Step 0c routes by the branch the run recorded, so it posts
		// this file only when that was a real branch. Nothing was posted, so a re-run with
		// -branch is safe, and it is the only fix when the run recorded none.
		if p.Label && probe.State == NoBranch {
			return path, fmt.Errorf("pr-report: %w: there was no branch to look a PR up by, so "+
				"nothing was posted or labelled. The report is kept at %s: re-run with -branch "+
				"<the run's branch> to post and label it now; Step 0c posts it only if the run "+
				"recorded a branch", ErrLabelsUnconfirmed, path)
		}
		if p.Label && probe.State != NoPR {
			cause := probe.Detail
			if cause == "" {
				cause = "no reason given"
			}
			return path, fmt.Errorf("pr-report: %w: the PR lookup did not answer (%s), so no label "+
				"was set or read back. The report is only kept, not posted: it is safe at %s, so "+
				"do NOT re-run --post. Step 0c posts it and applies the labels its note names",
				ErrLabelsUnconfirmed, cause, path)
		}
		return path, nil
	}

	// REST, not `gh pr comment`, which goes through gh's GraphQL endpoint: see issueEndpoint.
	c := sh(p.Repo, "gh", "api", issueEndpoint(probe.Number, "comments"), "-f", "body="+p.Body)
	if !c.Runnable || c.Code != 0 {
		// A transient GitHub error — 502, a rate limit, expired auth, the keychain TLS
		// failure this repo has already hit while `git push` worked — used to discard the
		// body and leave push-check refusing the push on advice that could not succeed.
		diag("comment failed on PR #%s: %s", probe.Number, firstLine(c.Err))
		path, werr := WritePending(p.Repo, p.RunID, p.Convergence, p.Risk, p.Body)
		if werr != nil {
			return "", fmt.Errorf("the comment failed on PR #%s and the report could not be "+
				"preserved: %w (its labels were not attempted)", probe.Number, werr)
		}
		diag("kept the report at %s for Step 0c", path)
		// The label still goes on. The Python's `if a.label:` sits AFTER both the posted and
		// the comment-failed branches, so it runs whenever a PR number is known, and nothing
		// about labelling depends on the comment having landed: it is a separate set of REST
		// label calls against a PR this probe already found. Returning here instead dropped the
		// at-a-glance signal for exactly the runs whose report is hardest to find — the ones
		// whose comment failed.
		if p.Label {
			applyLabels(p, probe.Number, diag)
			return path, checkLabels(p, probe.Number, "The comment FAILED, so the report is not on "+
				"the PR yet: it is kept at "+path+" and Step 0c posts it", diag)
		}
		return path, nil
	}
	diag("posted to PR #%s", probe.Number)

	// Also locally, so the push gate rests on an artifact that does not depend on a SECOND
	// successful remote read. Without this, a post that succeeded while the read-back failed
	// refused the push forever and posted a duplicate on every retry.
	path, werr := WritePending(p.Repo, p.RunID, p.Convergence, p.Risk, p.Body)
	if werr != nil {
		// The report is POSTED; the local copy is belt-and-braces. Say so and carry on.
		diag("posted, but the local copy could not be written: %v", werr)
	} else {
		pending = path
	}

	if p.Label {
		applyLabels(p, probe.Number, diag)
		return pending, checkLabels(p, probe.Number, "The report is posted", diag)
	}
	return pending, nil
}

// issueEndpoint is the `gh api` endpoint for part of PR num's issue side: "comments" or
// "labels", with any further path appended.
//
// REST for every call Post makes and every label call, not `gh pr comment`, `gh pr view` and
// `gh pr edit`, which go through gh's GraphQL endpoint. pr-flush's comments are the exception:
// flushOne posts them with `gh pr comment`, the only command that takes --attach. FindPR already moved for the reason
// evidence.PRsForBranch gives, and these did not, so a sandbox that refuses GraphQL found the
// PR and then failed at everything after it. Measured on PinePeakDigital/taskratchet#1558
// (2026-12-11): the comment failed, the labels failed with it, the operator posted the report
// by hand, and the PR went unlabelled until someone noticed.
func issueEndpoint(num, part string) string {
	return "repos/{owner}/{repo}/issues/" + num + "/" + part
}

// labelPath escapes a label name for a REST path. The colon is sent encoded as well, for the
// reason evidence.PRsForBranch gives: gh rewrites the legacy `:owner`, `:repo` and `:branch`
// spellings anywhere in an endpoint, so a label whose suffix started with one would be changed.
func labelPath(name string) string {
	return strings.ReplaceAll(url.PathEscape(name), ":", "%3A")
}

// ErrLabelsUnconfirmed is Post's answer when the report is safe (posted, or kept in the pending
// file) but the PR's labels, read back after labelling, are not the ones this run owes, or could
// not be read, or when the PR lookup itself did not answer, so nothing was labelled. A label is
// best-effort while it is being moved and NOT after: the review:* and risk:* labels are the
// at-a-glance signal, and a run that ends without them reads, to anyone scanning PRs, like a run
// that never happened. So the read-back is the last word, and a miss is loud. With a PR number,
// the text says not to post again and names the commands that put the labels right; a lookup
// that did not answer names none, and says what posts the kept report.
var ErrLabelsUnconfirmed = errors.New("labels not confirmed on the PR")

// convWord is the convergence a label is chosen by: "" is the record's unknown.
func convWord(c string) string {
	if c == "" {
		return "unknown"
	}
	return c
}

// owedLabels is what this run puts on the PR: the review label for its convergence and its
// risk level, each only when one exists. applyLabels moves these and checkLabels confirms
// them, so the two cannot disagree about what is owed.
func owedLabels(p PostParams) []Label {
	var want []Label
	if l, ok := Labels[convWord(p.Convergence)]; ok {
		want = append(want, l)
	}
	if l, ok := Risks[p.Risk]; ok {
		want = append(want, l)
	}
	return want
}

// strayLabels are the review:* and risk:* labels on the PR that this run does not owe,
// known to looper or not: a risk:critical or review:pending from elsewhere contradicts the
// run's at-a-glance signal as much as a stale known level. Unrelated labels are left alone.
// applyLabels removes these and checkLabels flags them, so the two cannot disagree. Names come
// back lower-cased, as prLabels keys them; GitHub matches label names case-insensitively.
// Under KeepRisk no risk:* label is stray: the run decided none, so every one stands.
func strayLabels(p PostParams, onPR map[string]bool) []string {
	wanted := map[string]bool{}
	for _, l := range owedLabels(p) {
		wanted[strings.ToLower(l.Name)] = true
	}
	var stray []string
	for name := range onPR {
		if p.KeepRisk && strings.HasPrefix(name, "risk:") {
			continue
		}
		if !wanted[name] && (strings.HasPrefix(name, "review:") || strings.HasPrefix(name, "risk:")) {
			stray = append(stray, name)
		}
	}
	sort.Strings(stray)
	return stray
}

// checkLabels reads PR num's labels back and answers nil when they are exactly what this run
// owes: the review label for its convergence, its risk level (or no risk label when it has
// none), and no other review:* or risk:* label, known to looper or not (strayLabels).
// report says where the report is, for the error's text.
func checkLabels(p PostParams, num, report string, diag func(string, ...any)) error {
	want := owedLabels(p)
	onPR, why := prLabels(p, num)
	var add, remove []string
	if onPR == nil {
		// Unknown, so any other label looper knows may still stand: the repair lists those
		// removals too, or running it could leave two labels standing at once. A label looper
		// does not know cannot be listed unread, so the text says to look for one.
		wanted := map[string]bool{}
		for _, l := range want {
			add = append(add, l.Name)
			wanted[l.Name] = true
		}
		for _, members := range []map[string]Label{Labels, Risks} {
			for _, l := range members {
				if !wanted[l.Name] {
					remove = append(remove, l.Name)
				}
			}
		}
		return labelsError(num, "could not be read back ("+why+"), so each other review:* and "+
			"risk:* label looper knows is listed for removal (one that answers \"Label does not "+
			"exist\" is harmless); when you read them back, remove any other review:* or risk:* "+
			"label standing too", report, add, remove)
	}
	for _, l := range want {
		if !onPR[strings.ToLower(l.Name)] {
			add = append(add, l.Name)
		}
	}
	remove = strayLabels(p, onPR)
	if len(add) == 0 && len(remove) == 0 {
		diag("labels confirmed on PR #%s", num)
		return nil
	}
	return labelsError(num, "are not what this run owes", report, add, remove)
}

// labelCommands are the lone REST commands, from addCommand and removeCommand, that put PR num's
// labels right in the exit-4 text. The pending note uses the same two, so Step 0c and the
// operator run the calls looper does.
func labelCommands(num string, add, remove []string) []string {
	var cmds []string
	for _, n := range add {
		cmds = append(cmds, addCommand(num, n))
	}
	for _, n := range remove {
		cmds = append(cmds, removeCommand(num, labelPath(n)))
	}
	return cmds
}

// addCommand adds label name to PR num.
func addCommand(num, name string) string {
	return fmt.Sprintf("gh api -X POST '%s' -f 'labels[]=%s'", issueEndpoint(num, "labels"), name)
}

// removeCommand removes one label from PR num. segment is the label's path segment, already
// escaped (labelPath), so the pending note can pass a placeholder like risk%3A<level>.
func removeCommand(num, segment string) string {
	return fmt.Sprintf("gh api -X DELETE '%s'", issueEndpoint(num, "labels/"+segment))
}

// labelsError says what is wrong, where the report is, and the lone commands that fix the
// labels, one per line, so the operator runs them rather than re-running --post.
func labelsError(num, what, report string, add, remove []string) error {
	sort.Strings(add)
	sort.Strings(remove)
	var b strings.Builder
	fmt.Fprintf(&b, "PR #%s's labels %s. %s, so do NOT re-run --post. Run each of these as its "+
		"own command, then read the labels back with `gh api '%s'`:", num, what, report,
		issueEndpoint(num, "labels?per_page=100"))
	for _, c := range labelCommands(num, add, remove) {
		b.WriteString("\n  " + c)
	}
	return fmt.Errorf("pr-report: %w: %s", ErrLabelsUnconfirmed, b.String())
}

// applyLabels moves the review label and the risk label.
func applyLabels(p PostParams, num string, diag func(string, ...any)) {
	conv := convWord(p.Convergence)
	// Read once for both families: they are disjoint, so the review label's add cannot change
	// what the risk family's removals need to know.
	onPR, why := prLabels(p, num)
	if onPR == nil {
		diag("the PR's labels could not be read, so every removal is tried: %s", why)
		// Unread, the unknown review:* and risk:* labels below cannot be named, so they stay.
		// Post's checkLabels reports that; under Flush this keeps the file for a retry.
		p.failLabel()
	}
	if want, ok := Labels[conv]; ok {
		moveLabel(p, num, want, Labels, onPR, diag)
	} else {
		// record.Convergence answers only the four words, so this is unreachable from the
		// record — but Convergence is a plain string on the way in, and a caller that
		// mistypes it would otherwise take a nil-map read.
		diag("no label for convergence %q — none applied", conv)
	}
	if p.KeepRisk {
		// Not a return: the unknown review:* labels below still come off. strayLabels leaves
		// every risk:* label out under KeepRisk.
		diag("risk labels left as they stand: the report's notes name no risk level")
	} else if want, ok := Risks[p.Risk]; ok {
		moveLabel(p, num, want, Risks, onPR, diag)
	} else {
		// No answer removes every risk label rather than leaving one standing: a risk:low from
		// an earlier run would claim a safety this run's plan can no longer vouch for.
		diag("no risk label: the plan's inputs do not give a risk level (risk %q)", p.Risk)
		removeFamily(p, num, Label{}, Risks, onPR, "so a stale level may still stand", diag)
	}
	// Then any review:* or risk:* label looper does not know, which the families above cannot
	// name. Only from a read: unread, there is nothing to name them by.
	for _, name := range strayLabels(p, onPR) {
		if _, known := Labels[strings.TrimPrefix(name, "review:")]; known && strings.HasPrefix(name, "review:") {
			continue
		}
		if _, known := Risks[strings.TrimPrefix(name, "risk:")]; known && strings.HasPrefix(name, "risk:") {
			continue
		}
		if r := sh(p.Repo, "gh", "api", "-X", "DELETE",
			issueEndpoint(num, "labels/"+labelPath(name))); !r.Runnable || r.Code != 0 &&
			!strings.Contains(r.Err, "Label does not exist") {
			diag("label %s not removed, so it contradicts this run's labels: %s", name, firstLine(r.Err))
			p.failLabel()
		}
	}
}

// prLabels answers the names of the labels PR num carries now, or nil when they cannot be
// read. nil is "unknown", not "none": a PR with no labels answers an empty, non-nil map.
//
// It lets removeFamily skip a label the PR does not carry instead of sending a DELETE that can
// only answer 404, and checkLabels reads it again to confirm what the moves left.
//
// A nil answer comes with the reason as the second result: applyLabels says it on diag, so the
// warnings the fallback may then raise for labels the PR never carried come with the reason
// they were not filtered, and checkLabels puts it in the exit-4 text.
func prLabels(p PostParams, num string) (map[string]bool, string) {
	r := sh(p.Repo, "gh", "api", issueEndpoint(num, "labels?per_page=100"))
	// Drained too: Out is read, and a descendant's bytes in it would be believed.
	if !r.Runnable || r.Code != 0 {
		if why := firstLine(r.Err); why != "" {
			return nil, why
		}
		return nil, "gh failed with no message"
	}
	if !r.Drained {
		return nil, "gh's output was not fully read: " + firstLine(r.Err)
	}
	// A pointer, so an answer that is not a list (null, an object) reads as unknown rather
	// than as no labels. A PR has at most 100 labels, so one page is all of them.
	var v *[]struct {
		Name string `json:"name"`
	}
	if json.Unmarshal([]byte(r.Out), &v) != nil || v == nil {
		return nil, "the answer was not a labels list"
	}
	// Keyed in lower case, because GitHub's label names are case-insensitive: a PR carrying
	// Risk:Low carries risk:low, and skipping it would leave a stale level standing.
	on := map[string]bool{}
	for _, l := range *v {
		on[strings.ToLower(l.Name)] = true
	}
	return on, ""
}

// moveLabel moves one at-a-glance signal, removing the rest of its family so two cannot
// stand at once. Every call is best-effort and never fails the publish, so a missing `labels`
// scope cannot lose a posted report. What decides is Post's checkLabels read-back afterwards,
// and under Flush, which reads nothing back, failLabel: a failed call keeps the pending file.
func moveLabel(p PostParams, num string, want Label, family map[string]Label, onPR map[string]bool, diag func(string, ...any)) {
	// Create, remove the rest of the family, then add. Every call is checked; removeFamily
	// says why that matters for the removals.
	if r := sh(p.Repo, "gh", "label", "create", want.Name, "--color", want.Colour,
		"--description", want.Description); !r.Runnable || r.Code != 0 {
		// A label that already exists from a previous run is the normal case, so gh's
		// `label with name "…" already exists` says nothing: pr-flush printed it once per
		// label on every run. Any other failure is noted, not treated as one, because the
		// add below is what actually has to work.
		if !labelExists(r) {
			diag("label %s not created: %s", want.Name, firstLine(r.Err))
		}
	}
	removeFamily(p, num, want, family, onPR, "so two may now stand at once", diag)
	if r := sh(p.Repo, "gh", "api", "-X", "POST", issueEndpoint(num, "labels"),
		"-f", "labels[]="+want.Name); !r.Runnable || r.Code != 0 {
		diag("label %s failed: %s", want.Name, firstLine(r.Err))
		p.failLabel()
		return
	}
	diag("label %s", want.Name)
}

// labelExists reports whether a failed `gh label create` failed only because the repo already
// has the label. gh 2.106 answers that with exit 1 and this text:
//
//	label with name "<name>" already exists; use `--force` to update its color and description
//
// Matched on the phrase, so a gh that words it differently prints the note again rather than
// hiding a real failure.
func labelExists(r result) bool {
	return r.Runnable && r.Code != 0 && strings.Contains(r.Err, "already exists")
}

// removeFamily removes every label of family but keep from the PR; harm says what a failed
// removal leaves behind. onPR is what prLabels read: a label it does not list is skipped,
// since nothing can be left standing that was never there. nil means the read failed, and
// then every removal is tried and every unexplained failure warned about, as before the read
// existed — a label is best-effort, and missing a real double label is worse than a
// spurious warning.
//
// Each removal is checked. It once was not: a removal that failed left the PREVIOUS run's
// label standing beside the new one, the add still succeeded, and the diag still said the
// label had moved — a PR advertising two convergences at once with nothing anywhere saying
// so. Discarding the stream that says why a gh call failed is the exact defect this whole
// slice exists to stop doing.
func removeFamily(p PostParams, num string, keep Label, family map[string]Label, onPR map[string]bool, harm string, diag func(string, ...any)) {
	for _, l := range family {
		if l.Name == keep.Name {
			continue
		}
		if onPR != nil && !onPR[strings.ToLower(l.Name)] {
			continue
		}
		if r := sh(p.Repo, "gh", "api", "-X", "DELETE",
			issueEndpoint(num, "labels/"+labelPath(l.Name))); !r.Runnable || r.Code != 0 {
			// REST answers 404 "Label does not exist" for a label that is not on the PR,
			// whether or not the repo has it (gh prints "Label does not exist (HTTP 404)"), so
			// nothing is left standing. A bare "Not Found (HTTP 404)" is another matter, a repo
			// or PR the token cannot see, and is warned about like any failure.
			if strings.Contains(r.Err, "Label does not exist") {
				continue
			}
			diag("label %s not removed, %s: %s", l.Name, harm, firstLine(r.Err))
			p.failLabel()
		}
	}
}

// WritePending writes the report where Step 0c will find it: the fallback channel for
// "nowhere to post it right now". push-check looks for this file when no PR comment carries
// the run's marker, so writing it is also what keeps a transient GitHub error from blocking
// the push permanently.
func WritePending(repo, runID, conv, risk, body string) (string, error) {
	// The run id reaches a PATH here, from the caller's -run-id, and a traversing one would
	// write outside the run dirs. evidence.PendingPath refuses it.
	path, ok := evidence.PendingPath(runID)
	if !ok {
		return "", fmt.Errorf("run id %q is not a plain id, or there is no home directory — refusing to build a path from it", runID)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return "", err
	}
	if conv == "" {
		conv = "unknown"
	}
	// The label block only runs when a PR exists, and on a fresh branch there is none — the
	// common case, since the push gate forces loop-then-push-then-PR. Say the label is still
	// owed so Step 0c applies it, and name the commands that DO, the same REST calls looper
	// makes (addCommand, removeCommand): `gh pr edit` is GraphQL, which some sandboxes refuse while REST
	// works, so a GraphQL recipe here failed exactly where the deferred report was most likely.
	//
	// A second line does the same for the risk label: owed, or, with no risk answer, every
	// risk label removed.
	note := fmt.Sprintf("\n<!-- review-loop: label review:%s still owed for run %s; Step 0c "+
		"applies it with `%s`, then removes each other review:* label the PR carries -->\n",
		conv, runID, addCommand("<n>", "review:"+conv))
	// The risk line carries the create too, so the label gets its colour on a repo that has
	// never had it (a REST add would create it plain).
	if l, ok := Risks[risk]; ok {
		note += fmt.Sprintf("<!-- review-loop: label %s also owed for run %s; Step 0c applies it with "+
			"`gh label create %s --color %s`, `%s`, then removes each other risk:* label -->\n",
			l.Name, runID, l.Name, l.Colour, addCommand("<n>", l.Name))
	} else {
		note += fmt.Sprintf("<!-- review-loop: no risk label for run %s, the plan's inputs cannot say; "+
			"Step 0c removes any risk:* label with `%s` for each -->\n", runID,
			removeCommand("<n>", "risk%3A<level>"))
	}
	if err := os.WriteFile(path, []byte(body+note), 0o644); err != nil {
		return "", err
	}
	return path, nil
}

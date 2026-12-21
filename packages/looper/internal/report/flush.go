package report

// Flush is Step 0c's backfill as one command: post a branch's pending reports to a PR that was
// opened after the run finished. Before it, the flush ran only at the start of the NEXT
// review-loop run, by hand, so a PR opened after a run and never reviewed again carried no
// summary and no labels (narthur/skills#31: PinePeakDigital/taskratchet#1524, and 14 other
// pending reports found unposted alongside it). Whoever opens the PR runs this.

import (
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/narthur/skills/packages/looper/internal/evidence"
	"github.com/narthur/skills/packages/looper/internal/home"
	"github.com/narthur/skills/packages/looper/internal/record"
)

// FlushParams is one flush: the PR, and which runs' pending reports go to it.
type FlushParams struct {
	// Repo is the local checkout git and gh run in: any worktree of the repo the runs were
	// planned in.
	Repo string
	// PR is a number, or a URL https://github.com/<owner>/<repo>/pull/<n>. A URL's repo is
	// the one gh is pointed at, through GH_REPO, for every call.
	PR string
	// RunIDs, when given, are the runs to flush. Otherwise every pending report of this
	// repo's runs planned on Branch, or on the PR's head branch when Branch is "".
	RunIDs []string
	Branch string
	Store  string
	// Out gets one line per run, `<run id>\t<outcome>\t<detail>`; Diag the notes behind it.
	Out, Diag io.Writer
}

// The outcomes Flush prints, one per run.
const (
	FlushPosted  = "posted"  // posted now, labelled, pending file deleted
	FlushLanded  = "landed"  // the marker was already on the PR: labelled, pending file deleted
	FlushSkipped = "skipped" // not this PR's run, or another repo's: file left for its own PR
	FlushKept    = "kept"    // something failed or could not be checked, or an older run of this PR was kept: file left for a retry
	FlushNone    = "none"    // the run has no pending report
)

// ErrFlushKept is returned when at least one report was kept for a retry.
var ErrFlushKept = errors.New("pr-flush: at least one pending report was kept — see the lines marked kept")

var prURLRe = regexp.MustCompile(`^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull/([0-9]+)(?:[/?#].*)?$`)

// parsePR reads a PR number or URL into the number and, for a URL, owner/repo.
func parsePR(s string) (num int, slug string, err error) {
	s = strings.TrimSpace(s)
	if m := prURLRe.FindStringSubmatch(s); m != nil {
		num, _ = strconv.Atoi(m[3])
		return num, m[1] + "/" + m[2], nil
	}
	if n, err := strconv.Atoi(strings.TrimPrefix(s, "#")); err == nil && n > 0 {
		return n, "", nil
	}
	return 0, "", fmt.Errorf("pr-flush: -pr %q is neither a PR number nor a https://github.com/<owner>/<repo>/pull/<n> URL", s)
}

// prHead is what GitHub says the PR's head is.
type prHead struct {
	Number int `json:"number"`
	Head   struct {
		SHA string `json:"sha"`
		Ref string `json:"ref"`
	} `json:"head"`
}

// Flush posts each selected run's pending report to the PR. It returns ErrFlushKept when a
// report was kept for a retry, and another error when nothing could be flushed at all.
func Flush(p FlushParams) error {
	out, diag := p.Out, func(format string, a ...any) {
		if p.Diag != nil {
			fmt.Fprintf(p.Diag, "pr-flush: "+format+"\n", a...)
		}
	}
	if out == nil {
		out = io.Discard
	}
	num, slug, err := parsePR(p.PR)
	if err != nil {
		return err
	}
	if slug != "" {
		// gh's own override: it fills {owner}/{repo} in `gh api` endpoints from it and points
		// `gh pr`/`gh label` at it, so every call below talks to the URL's repo.
		prev, had := os.LookupEnv("GH_REPO")
		os.Setenv("GH_REPO", slug)
		defer func() {
			if had {
				os.Setenv("GH_REPO", prev)
			} else {
				os.Unsetenv("GH_REPO")
			}
		}()
	}
	for _, id := range p.RunIDs {
		if !evidence.ValidRunID(id) {
			return fmt.Errorf("pr-flush: %q is not a usable run id (letters, digits, - and _, max 64)", id)
		}
	}

	r := sh(p.Repo, "gh", "api", fmt.Sprintf("repos/{owner}/{repo}/pulls/%d", num))
	if !r.Runnable || r.Code != 0 || !r.Drained {
		return fmt.Errorf("pr-flush: could not read PR #%d from GitHub, so nothing was flushed: %s", num, firstLine(r.Err))
	}
	var pr prHead
	if err := json.Unmarshal([]byte(r.Out), &pr); err != nil || pr.Head.SHA == "" {
		return fmt.Errorf("pr-flush: GitHub's answer for PR #%d has no head commit, so nothing was flushed (%q)", num, firstLine(r.Out))
	}

	if p.Store == "" {
		p.Store = record.StorePath()
	}
	runs, err := record.Raw(p.Store)
	if err != nil {
		return err
	}
	repoID := home.RepoID(p.Repo)
	ids := p.RunIDs
	if len(ids) == 0 {
		branch := p.Branch
		if branch == "" {
			branch = pr.Head.Ref
		}
		pend, perr := evidence.PendingReports(p.Repo)
		if perr != nil {
			diag("%v", perr)
		}
		for _, f := range pend {
			run := runs[f.ID]
			if run == nil {
				diag("run %s: a pending report with no run record, so it is left alone; pass -run-id %s to see why", f.ID, f.ID)
				continue
			}
			if br, _ := run["branch"].(string); br == branch && !otherRepo(run, repoID) {
				ids = append(ids, f.ID)
			}
		}
		if len(ids) == 0 {
			diag("no pending report of this repo's runs on branch %q", branch)
			return nil
		}
	}
	// Oldest first, so the newest run's labels are the ones left standing.
	sort.SliceStable(ids, func(i, j int) bool {
		return plannedBefore(runs[ids[i]], runs[ids[j]])
	})

	// Every comment once: which markers have already landed. Unreadable means no run can be
	// told apart from one already posted, so none is posted.
	own, err := ownComments(p.Repo, num)
	commentsRead := err == nil
	if !commentsRead {
		diag("PR #%d's comments could not be read, so no report is posted: %v", num, err)
	}

	// keptBy is the oldest run kept so far. Every newer run's file is kept with it, though it
	// posts and labels: deleting it would leave the older file alone on disk, and the next flush
	// would then apply the older run's labels last, over the newer run's. Kept, both are retried
	// together, oldest first, and the newest labels stand. Only a run confirmed to be this PR's
	// holds the rest: one kept before that check (no run dir, no record, no head) would never
	// label this PR, and holding behind it would keep every newer file for good.
	keptBy, anyKept := "", false
	for _, id := range ids {
		ours := false
		outcome, detail := flushOne(p, id, runs[id], repoID, num, pr, commentsRead, own, keptBy, &ours, diag)
		fmt.Fprintf(out, "%s\t%s\t%s\n", id, outcome, detail)
		if outcome == FlushKept {
			anyKept = true
			if ours && keptBy == "" {
				keptBy = id
			}
		}
	}
	if anyKept {
		return ErrFlushKept
	}
	return nil
}

// ownComments is the bodies of PR #num's comments that gh's authenticated user wrote. Only
// those can show a report landed: anyone who can comment can paste a run's marker, and a match
// on their comment would skip the post and delete the report unposted.
func ownComments(repo string, num int) ([]string, error) {
	me := sh(repo, "gh", "api", "user", "--jq", ".login")
	login := strings.TrimSpace(me.Out)
	if !me.Runnable || me.Code != 0 || login == "" {
		return nil, fmt.Errorf("gh's user is unknown: %s", firstLine(me.Err))
	}
	c := sh(repo, "gh", "api", "--paginate", evidence.PRComments(num), "--jq",
		".[] | {login: .user.login, body} | @json")
	if !c.Runnable || c.Code != 0 || !c.Drained {
		return nil, errors.New(firstLine(c.Err))
	}
	var own []string
	for _, line := range strings.Split(c.Out, "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		var cm struct{ Login, Body string }
		if err := json.Unmarshal([]byte(line), &cm); err != nil {
			return nil, fmt.Errorf("a comment did not parse: %v", err)
		}
		if cm.Login == login {
			own = append(own, cm.Body)
		}
	}
	return own, nil
}

// posted reports whether one of own opens with marker, as every body looper posts does; a
// comment quoting the marker further down is not the post.
func posted(own []string, marker string) bool {
	return firstPosted(own, marker) != ""
}

// plannedBefore orders runs by when they were planned. planned_at carries the local UTC offset,
// so the strings alone misorder runs either side of a DST change or a time-zone move: 01:50-04:00
// is before 01:10-05:00. A run whose planned_at is missing or does not parse sorts first, as the
// oldest, so a run that can be placed in time always labels after it; two such runs keep their
// string order.
func plannedBefore(a, b map[string]any) bool {
	as, _ := a["planned_at"].(string)
	bs, _ := b["planned_at"].(string)
	at, aerr := time.Parse(time.RFC3339, as)
	bt, berr := time.Parse(time.RFC3339, bs)
	switch {
	case aerr != nil && berr != nil:
		return as < bs
	case aerr != nil || berr != nil:
		return aerr != nil
	}
	return at.Before(bt)
}

// firstPosted is the first of own that opens with marker, or "".
func firstPosted(own []string, marker string) string {
	for _, b := range own {
		if strings.HasPrefix(b, marker) {
			return b
		}
	}
	return ""
}

// localRefs is the files of attach whose absolute path body still contains: not uploaded.
func localRefs(body string, attach []string) []string {
	var out []string
	for _, f := range attach {
		if body != "" && strings.Contains(body, f) {
			out = append(out, f)
		}
	}
	return out
}

func mediaMarker(id string) string {
	return fmt.Sprintf("<!-- review-loop:run=%s media -->", id)
}

func otherRepo(run map[string]any, repo string) bool {
	r, ok := run["repo"].(string)
	return ok && r != repo
}

func flushOne(p FlushParams, id string, run map[string]any, repoID string, num int, pr prHead,
	commentsRead bool, own []string, keptBy string, ours *bool, diag func(string, ...any)) (string, string) {
	path, ok := evidence.PendingPath(id)
	if !ok {
		return FlushKept, "no run dir for this id"
	}
	body, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return FlushNone, "no pending report at " + path
	}
	if err != nil {
		return FlushKept, fmt.Sprintf("the pending report could not be read: %v", err)
	}
	if run == nil {
		return FlushKept, "no run record, so whether it belongs to this PR cannot be checked"
	}
	if otherRepo(run, repoID) {
		return FlushSkipped, "another repo's run"
	}
	if ok, why := belongs(p.Repo, run, pr); !ok {
		if why != "" {
			return FlushKept, why
		}
		return FlushSkipped, fmt.Sprintf("not PR #%d's run: its reviewed commits are not in the PR's head %s", num, short(pr.Head.SHA))
	}
	*ours = true
	if !commentsRead {
		return FlushKept, "the PR's comments could not be read"
	}

	marker, _ := evidence.Marker(id)
	landed := posted(own, marker)
	landedBody := firstPosted(own, marker)
	attach, text, other, werr := evidenceFiles(id)
	if werr != nil {
		return FlushKept, "its evidence could not be read: " + werr.Error()
	}
	for _, f := range other {
		diag("run %s: %s is neither an image, a video nor text, so it is not posted", id, f)
	}
	if !landed {
		args := []string{"pr", "comment", strconv.Itoa(num), "--body-file", path}
		for _, f := range attach {
			args = append(args, "--attach", f)
		}
		if r := sh(p.Repo, "gh", args...); !r.Runnable || r.Code != 0 {
			return FlushKept, "the comment failed: " + firstLine(r.Err)
		}
		diag("run %s: posted to PR #%d", id, num)
	}
	// A report that landed without its media: `pr-report` posts over REST, which has no
	// --attach, so a PR opened between the evidence gate and Step 14 got a body whose images
	// are still local paths. gh rewrites each path it uploads, so a path still in the body is
	// one that never went up. Those go in a comment of their own, under their own marker, so a
	// retry does not post them twice; until it lands, the file is kept.
	if unsent := localRefs(landedBody, attach); landed && len(unsent) > 0 && !posted(own, mediaMarker(id)) {
		args := []string{"pr", "comment", strconv.Itoa(num), "--body", mediaMarker(id) + "\n### Media evidence for run " + id +
			"\n\nThe report above was posted without these, so its references to them are local paths.\n"}
		for _, f := range unsent {
			args = append(args, "--attach", f)
		}
		if r := sh(p.Repo, "gh", args...); !r.Runnable || r.Code != 0 {
			return FlushKept, "the report had landed without its media, and the media comment failed: " + firstLine(r.Err)
		}
		diag("run %s: posted %d image or video file(s) the landed report lacked to PR #%d", id, len(unsent), num)
	}
	if len(text) > 0 && !posted(own, evidenceMarker(id)) {
		eb, err := evidenceBody(id, text)
		if err != nil {
			return FlushKept, "the report posted, but its text evidence could not be read: " + err.Error()
		}
		if r := sh(p.Repo, "gh", "pr", "comment", strconv.Itoa(num), "--body", eb); !r.Runnable || r.Code != 0 {
			return FlushKept, "the report posted, but the text-evidence comment failed: " + firstLine(r.Err)
		}
		diag("run %s: posted %d text evidence file(s) to PR #%d", id, len(text), num)
	}

	conv, risk, keepRisk := noteLabels(string(body))
	if conv == "" {
		conv = "unknown"
		if rs, err := record.Load(p.Store, 0); err == nil && rs[id] != nil {
			if c, err := rs[id].Convergence(); err == nil {
				conv = c
			}
		}
		diag("run %s: the report names no review label, so the record's convergence is used: %s", id, conv)
	}
	failed := false
	applyLabels(PostParams{Repo: p.Repo, RunID: id, Convergence: conv, Risk: risk, KeepRisk: keepRisk,
		labelFailed: &failed}, strconv.Itoa(num), diag)
	if failed {
		return FlushKept, "a label command failed; the next flush retries the labels without reposting"
	}
	if keptBy != "" {
		return FlushKept, fmt.Sprintf("posted and labelled, but older run %s was kept, so this file stays: "+
			"the retry applies both runs' labels again, oldest first, so this run's stand", keptBy)
	}
	if err := os.Remove(path); err != nil {
		return FlushKept, fmt.Sprintf("posted and labelled, but the pending file could not be deleted: %v", err)
	}
	if landed {
		return FlushLanded, fmt.Sprintf("already on PR #%d; labelled, pending file deleted", num)
	}
	return FlushPosted, fmt.Sprintf("PR #%d; labelled, pending file deleted", num)
}

// belongs is Step 0c's ownership check. The planned head — the branch tip `record plan` saw —
// must be in the PR's head, and so must one of: the run's recorded branch being the PR's head
// branch, or head_at_finish. head_at_finish alone is not enough, because before
// narthur/skills#31 it was read from whatever checkout the shell sat in, so it could be main's
// HEAD (in every PR branched from main) or a sibling branch's tip (in none). A "" reason with
// false is a clear no; a reason is a check that could not be made.
func belongs(repo string, run map[string]any, pr prHead) (bool, string) {
	planned, _ := run["head"].(string)
	finished, _ := run["head_at_finish"].(string)
	if planned == "" {
		planned = finished
	}
	if planned == "" {
		return false, "the run records no head, so whether it belongs to this PR cannot be checked"
	}
	if !haveCommit(repo, pr.Head.SHA) {
		sh(repo, "git", "fetch", "--quiet", "origin", pr.Head.SHA)
		if !haveCommit(repo, pr.Head.SHA) {
			return false, "the PR's head " + short(pr.Head.SHA) + " is not in the local repo and could not be fetched"
		}
	}
	in, why := isAncestor(repo, planned, pr.Head.SHA)
	if why != "" || !in {
		return false, why
	}
	if br, _ := run["branch"].(string); br != "" && br == pr.Head.Ref {
		return true, ""
	}
	if finished == "" {
		return false, ""
	}
	in, why = isAncestor(repo, finished, pr.Head.SHA)
	return in && why == "", why
}

func haveCommit(repo, sha string) bool {
	r := sh(repo, "git", "cat-file", "-e", sha+"^{commit}")
	return r.Runnable && r.Code == 0
}

// isAncestor is `git merge-base --is-ancestor`: 0 yes, 1 no, anything else a check that failed.
func isAncestor(repo, a, b string) (bool, string) {
	r := sh(repo, "git", "merge-base", "--is-ancestor", a, b)
	switch {
	case r.Runnable && r.Code == 0:
		return true, ""
	case r.Runnable && r.Code == 1:
		return false, ""
	}
	return false, fmt.Sprintf("whether %s is in the PR's head could not be checked: %s", short(a), firstLine(r.Err))
}

func short(sha string) string {
	if len(sha) > 9 {
		return sha[:9]
	}
	return sha
}

var (
	reviewNoteRe = regexp.MustCompile(`<!-- review-loop:[^\n]*?\breview:(converged|capped|halted|unknown)\b`)
	riskNoteRe   = regexp.MustCompile(`<!-- review-loop: label risk:(high|medium|low) also owed`)
	noRiskNoteRe = regexp.MustCompile(`<!-- review-loop: no risk label`)
)

// noteLabels reads the labels a pending report's trailing notes say are still owed (WritePending
// writes them). No risk note at all is a report from before looper v0.2.9, which leaves the
// risk labels alone.
func noteLabels(body string) (conv, risk string, keepRisk bool) {
	if m := reviewNoteRe.FindAllStringSubmatch(body, -1); len(m) > 0 {
		conv = m[len(m)-1][1]
	}
	switch m := riskNoteRe.FindAllStringSubmatch(body, -1); {
	case len(m) > 0:
		risk = m[len(m)-1][1]
	case noRiskNoteRe.MatchString(body):
	default:
		keepRisk = true
	}
	return conv, risk, keepRisk
}

// mediaExt is what `gh pr comment --attach` uploads: images and video.
var mediaExt = map[string]bool{".png": true, ".jpg": true, ".jpeg": true, ".gif": true, ".webp": true,
	".mp4": true, ".mov": true, ".webm": true}

// evidenceFiles sorts the run dir's evidence/ into files to attach, text files to post in a
// second comment, and the rest, which neither route takes. Absolute paths, sorted.
func evidenceFiles(id string) (attach, text, other []string, err error) {
	rd, err := home.RunDir(id)
	if err != nil {
		return nil, nil, nil, err
	}
	err = filepath.WalkDir(filepath.Join(rd, "evidence"), func(f string, d os.DirEntry, err error) error {
		if errors.Is(err, os.ErrNotExist) && f == filepath.Join(rd, "evidence") {
			return filepath.SkipDir
		}
		if err != nil {
			return err
		}
		if !d.Type().IsRegular() {
			return nil
		}
		if mediaExt[strings.ToLower(filepath.Ext(f))] {
			attach = append(attach, f)
			return nil
		}
		b, err := os.ReadFile(f)
		if err != nil {
			return err
		}
		if utf8.Valid(b) && !strings.ContainsRune(string(b), 0) {
			text = append(text, f)
		} else {
			other = append(other, f)
		}
		return nil
	})
	return attach, text, other, err
}

func evidenceMarker(id string) string {
	return fmt.Sprintf("<!-- review-loop:run=%s evidence -->", id)
}

// evidenceBudget keeps the text-evidence comment under GitHub's 65536-character body limit.
const evidenceBudget = 60000

var backticksRe = regexp.MustCompile("`+")

// evidenceBody is the second comment: each text file in a collapsed <details>, fenced with
// one more backtick than the longest run inside it. The whole rendered body stays under the
// budget: each file's wrapper, name, fences and cut notice count against it, a file past it is
// cut and says where the whole of it is, and once no room is left the rest are named by count.
func evidenceBody(id string, files []string) (string, error) {
	const section = "\n<details><summary><code>%s</code></summary>\n\n%stext\n%s\n%s\n%s</details>\n"
	var b strings.Builder
	b.WriteString(evidenceMarker(id) + "\n### Text evidence for run " + id + "\n")
	for i, f := range files {
		raw, err := os.ReadFile(f)
		if err != nil {
			return "", err
		}
		content := string(raw)
		name := html.EscapeString(filepath.Base(f))
		fence := fenceFor(content)
		cutNote := func(n int) string {
			return fmt.Sprintf("\n\n_Cut at %d of %d bytes; the whole file is %s on the machine that ran the review._\n", n, len(raw), f)
		}
		omitted := fmt.Sprintf("\n_%d more file(s) not shown, for GitHub's comment limit; they are in %s on the machine that ran the review._\n",
			len(files)-i, filepath.Dir(f))
		// Everything but the content, at its longest, plus room to say the rest were left out.
		left := evidenceBudget - b.Len() - len(fmt.Sprintf(section, name, fence, "", fence, cutNote(len(raw)))) - len(omitted)
		if left <= 0 {
			b.WriteString(omitted)
			break
		}
		cut := ""
		if left < len(content) {
			for left > 0 && !utf8.RuneStart(content[left]) {
				left--
			}
			cut = cutNote(left)
			content = content[:left]
			fence = fenceFor(content) // never longer than the whole file's
		}
		fmt.Fprintf(&b, section, name, fence, strings.TrimRight(content, "\n"), fence, cut)
	}
	return b.String(), nil
}

// fenceFor is a code fence one backtick longer than the longest run of them in content.
func fenceFor(content string) string {
	fence := "```"
	for _, m := range backticksRe.FindAllString(content, -1) {
		if len(m) >= len(fence) {
			fence = strings.Repeat("`", len(m)+1)
		}
	}
	return fence
}

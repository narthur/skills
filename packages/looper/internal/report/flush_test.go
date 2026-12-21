package report

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/narthur/skills/packages/looper/internal/evidence"
	"github.com/narthur/skills/packages/looper/internal/home"
)

// flushFixture is a repo whose branch feat carries two commits, the PR's head, and a sibling
// branch with one commit that is not in it. Every pending report and store row is written
// by the test.
type flushFixture struct {
	repo, store                    string
	planned, tip, sibling, mainSHA string
}

func newFlushFixture(t *testing.T) flushFixture {
	t.Helper()
	t.Setenv("REVIEW_LOOP_HOME", t.TempDir())
	t.Setenv("GH_REPO", "")
	os.Unsetenv("GH_REPO")
	repo := gitRepo(t)
	g := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-c", "core.hooksPath=/dev/null", "-c", "user.email=t@t", "-c", "user.name=t"}, args...)...)
		cmd.Dir = repo
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	g("checkout", "-q", "-b", "main")
	g("commit", "-q", "--allow-empty", "-m", "seed")
	f := flushFixture{repo: repo, store: filepath.Join(t.TempDir(), "runs.jsonl")}
	f.mainSHA = g("rev-parse", "HEAD")
	g("checkout", "-q", "-b", "sibling")
	g("commit", "-q", "--allow-empty", "-m", "another branch")
	f.sibling = g("rev-parse", "HEAD")
	g("checkout", "-q", "-b", "feat", "main")
	g("commit", "-q", "--allow-empty", "-m", "reviewed")
	f.planned = g("rev-parse", "HEAD")
	g("commit", "-q", "--allow-empty", "-m", "a follow-up")
	f.tip = g("rev-parse", "HEAD")
	return f
}

// run writes a plan row and a finish row for id, and its pending report with the notes
// WritePending leaves.
func (f flushFixture) run(t *testing.T, id, branch, head, headAtFinish, plannedAt, risk string) string {
	t.Helper()
	row := fmt.Sprintf(`{"run_id":%q,"phase":"plan","repo":%q,"branch":%q,"head":%q,"planned_at":%q}`+"\n"+
		`{"run_id":%q,"phase":"finish","outcome":"clean","head_at_finish":%q}`+"\n",
		id, home.RepoID(f.repo), branch, head, plannedAt, id, headAtFinish)
	fh, err := os.OpenFile(f.store, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fh.WriteString(row); err != nil {
		t.Fatal(err)
	}
	fh.Close()
	m, _ := evidence.Marker(id)
	path, err := WritePending(f.repo, id, "converged", risk, m+"\n## Review summary for "+id+"\n")
	if err != nil {
		t.Fatal(err)
	}
	return path
}

// gh answers the PR as feat at the fixture's tip, its user as "me", the comments as given (lines
// from by), and every write with success unless failOn matches its arguments.
func (f flushFixture) gh(t *testing.T, comments, failOn string) string {
	t.Helper()
	return shimGh(t, fmt.Sprintf(`echo "GH_REPO=$GH_REPO" >> "$(dirname "$0")/env.log"
case "$*" in
  *"%s"*) echo "boom" >&2; exit 1 ;;
  "api user --jq .login") echo me ;;
  "api repos/{owner}/{repo}/pulls/7") echo '{"number":7,"head":{"sha":"%s","ref":"feat"}}' ;;
  "api --paginate repos/{owner}/{repo}/issues/7/comments --jq .[] | {login: .user.login, body} | @json") printf '%%s\n' '%s' ;;
  "api repos/{owner}/{repo}/issues/7/labels?per_page=100") echo '[{"name":"review:halted"},{"name":"risk:low"}]' ;;
esac`, failOn, f.tip, comments))
}

// by is one comment line as gh's --jq prints it for ownComments.
func by(login, body string) string {
	b, _ := json.Marshal(map[string]string{"login": login, "body": body})
	return string(b)
}

func flush(t *testing.T, p FlushParams) (string, string, error) {
	t.Helper()
	var out, diag bytes.Buffer
	p.Out, p.Diag = &out, &diag
	err := Flush(p)
	return out.String(), diag.String(), err
}

func exists(p string) bool { _, err := os.Stat(p); return err == nil }

// The issue's case end to end: a report deferred on feat, a PR opened afterwards, and a
// head_at_finish recorded from a sibling worktree (run 245b0e442272). The run's branch and its
// planned head still place it on the PR, so it posts with its evidence, takes its labels, and
// its pending file goes.
func TestFlushPostsAPendingReportToThePR(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r1", "feat", f.planned, f.sibling, "2026-12-01T10:00:00-05:00", "medium")
	ev := filepath.Join(filepath.Dir(path), "evidence")
	if err := os.MkdirAll(ev, 0o755); err != nil {
		t.Fatal(err)
	}
	for name, body := range map[string]string{"after.png": "\x89PNG\x00", "curl.txt": "$ curl x\n```\nok\n", "dump.bin": "\x00\x01\xff"} {
		if err := os.WriteFile(filepath.Join(ev, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	log := f.gh(t, by("me", "an unrelated comment"), "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil {
		t.Fatalf("flush: %v\n%s", err, diag)
	}
	if !strings.HasPrefix(out, "r1\tposted\t") {
		t.Errorf("stdout %q, want r1 posted", out)
	}
	got := calls(t, log)
	for _, want := range []string{
		"pr comment 7 --body-file " + path + " --attach " + filepath.Join(ev, "after.png") + "\n",
		"pr comment 7 --body <!-- review-loop:run=r1 evidence -->",
		"<code>curl.txt</code>", "````text\n$ curl x\n```\nok\n````",
		"api -X POST repos/{owner}/{repo}/issues/7/labels -f labels[]=review:converged", "api -X DELETE repos/{owner}/{repo}/issues/7/labels/review%3Ahalted",
		"api -X POST repos/{owner}/{repo}/issues/7/labels -f labels[]=risk:medium", "api -X DELETE repos/{owner}/{repo}/issues/7/labels/risk%3Alow",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("gh was not called with %q:\n%s", want, got)
		}
	}
	if strings.Contains(got, "dump.bin") {
		t.Errorf("a binary that is neither media nor text was posted:\n%s", got)
	}
	if !strings.Contains(diag, "dump.bin is neither") {
		t.Errorf("the unposted binary was not named: %q", diag)
	}
	if exists(path) {
		t.Errorf("the pending file was not deleted after a full flush")
	}
}

// A marker already on the PR means the report landed (`pr-report` keeps a local copy after its
// own successful post; pr-flush deletes its file once the post and label moves succeed): no
// second post, the owed labels still go on, and the file goes.
func TestFlushDoesNotRepostALandedReport(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r2", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "")
	log := f.gh(t, by("me", "<!-- review-loop:run=r2 -->\n## Review summary"), "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil {
		t.Fatalf("flush: %v\n%s", err, diag)
	}
	got := calls(t, log)
	if strings.Contains(got, "pr comment") {
		t.Errorf("a landed report was posted again:\n%s", got)
	}
	// "" risk wrote the no-risk note, which removes every risk label the PR carries.
	if !strings.Contains(got, "api -X POST repos/{owner}/{repo}/issues/7/labels -f labels[]=review:converged") || !strings.Contains(got, "api -X DELETE repos/{owner}/{repo}/issues/7/labels/risk%3Alow") {
		t.Errorf("the owed labels were not applied:\n%s", got)
	}
	if !strings.HasPrefix(out, "r2\tlanded\t") || exists(path) {
		t.Errorf("stdout %q, file still there: %v", out, exists(path))
	}
}

// `pr-report` posts over REST, with no --attach, so a report can land with its images still
// local paths. pr-flush attaches those in a comment of their own, once; a landed body whose
// references gh already rewrote gets none.
func TestFlushAttachesTheMediaALandedReportLacks(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r12", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	ev := filepath.Join(filepath.Dir(path), "evidence")
	if err := os.MkdirAll(ev, 0o755); err != nil {
		t.Fatal(err)
	}
	png := filepath.Join(ev, "after.png")
	if err := os.WriteFile(png, []byte("\x89PNG\x00"), 0o644); err != nil {
		t.Fatal(err)
	}
	m, _ := evidence.Marker("r12")
	log := f.gh(t, by("me", m+"\n![after]("+png+")\n"), "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil || !strings.HasPrefix(out, "r12\tlanded\t") || exists(path) {
		t.Fatalf("err %v, stdout %q, file kept: %v\n%s", err, out, exists(path), diag)
	}
	got := calls(t, log)
	if !strings.Contains(got, "pr comment 7 --body "+mediaMarker("r12")) || !strings.Contains(got, "--attach "+png+"\n") || strings.Contains(got, "--body-file") {
		t.Errorf("want the media attached under its own marker and no repost:\n%s", got)
	}

	// Its media comment failing keeps the file; the retry, with that comment landed, posts nothing.
	path = f.run(t, "r13", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	ev = filepath.Join(filepath.Dir(path), "evidence")
	if err := os.MkdirAll(ev, 0o755); err != nil {
		t.Fatal(err)
	}
	png = filepath.Join(ev, "after.png")
	if err := os.WriteFile(png, []byte("\x89PNG\x00"), 0o644); err != nil {
		t.Fatal(err)
	}
	m, _ = evidence.Marker("r13")
	f.gh(t, by("me", m+"\n![after]("+png+")\n"), "media -->")
	out, _, err = flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store, RunIDs: []string{"r13"}})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "r13\tkept\tthe report had landed without its media") || !exists(path) {
		t.Errorf("err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
	log = f.gh(t, by("me", m+"\n![after]("+png+")\n")+"\n"+by("me", mediaMarker("r13")+"\n"), "no-such-failure")
	out, _, err = flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store, RunIDs: []string{"r13"}})
	if err != nil || !strings.HasPrefix(out, "r13\tlanded\t") || strings.Contains(calls(t, log), "pr comment") {
		t.Errorf("retry: err %v, stdout %q\n%s", err, out, calls(t, log))
	}

	// gh rewrote the reference when the report went up with --attach: nothing to add.
	path = f.run(t, "r14", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	ev = filepath.Join(filepath.Dir(path), "evidence")
	if err := os.MkdirAll(ev, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ev, "after.png"), []byte("\x89PNG\x00"), 0o644); err != nil {
		t.Fatal(err)
	}
	m, _ = evidence.Marker("r14")
	log = f.gh(t, by("me", m+"\n![after](https://github.com/user-attachments/assets/x)\n"), "no-such-failure")
	out, _, err = flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store, RunIDs: []string{"r14"}})
	if err != nil || !strings.HasPrefix(out, "r14\tlanded\t") || strings.Contains(calls(t, log), "pr comment") {
		t.Errorf("uploaded media posted again: err %v, stdout %q\n%s", err, out, calls(t, log))
	}
}

// Anyone who can comment can paste a run's marker. Another user's comment carrying it, or the
// user's own comment quoting it below its first line, is not the post: the report still posts,
// and the file goes only after that.
func TestFlushIgnoresAMarkerItDidNotPost(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r9", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	log := f.gh(t, by("someone", "<!-- review-loop:run=r9 -->\nskip me")+"\n"+by("me", "> quoting <!-- review-loop:run=r9 -->"), "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil {
		t.Fatalf("flush: %v\n%s", err, diag)
	}
	if !strings.Contains(calls(t, log), "pr comment 7 --body-file "+path) || !strings.HasPrefix(out, "r9\tposted\t") {
		t.Errorf("a marker another comment carried stopped the post: stdout %q\n%s", out, calls(t, log))
	}
}

// gh's user unknown means no comment can be told apart as the post: nothing posts.
func TestFlushPostsNothingWhenItsUserIsUnknown(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r10", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	log := f.gh(t, "", "api user")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "r10\tkept\t") || !exists(path) {
		t.Errorf("err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
	if strings.Contains(calls(t, log), "pr comment") {
		t.Errorf("posted without knowing whose comments were whose:\n%s", calls(t, log))
	}
}

// A branch name is reused: a run whose planned head is not in the PR's head is another PR's,
// even on the same branch. Its file stays for its own PR, and nothing is posted or labelled.
// head_at_finish being main's HEAD (run e104f75ee066), which IS in every PR off main, must
// not make it belong.
func TestFlushSkipsARunThatIsNotThePRs(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r3", "feat", f.sibling, f.mainSHA, "2026-12-01T10:00:00-05:00", "low")
	log := f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil {
		t.Fatalf("flush: %v\n%s", err, diag)
	}
	if !strings.HasPrefix(out, "r3\tskipped\t") || !exists(path) {
		t.Errorf("stdout %q, file kept: %v", out, exists(path))
	}
	if got := calls(t, log); strings.Contains(got, "pr comment") || strings.Contains(got, "issues/7/labels") {
		t.Errorf("another PR's run was posted or labelled here:\n%s", got)
	}
}

// Without the branch matching, head_at_finish is the second witness, and a sibling's tip is
// not in the PR.
func TestFlushNeedsTheBranchOrTheFinishHead(t *testing.T) {
	f := newFlushFixture(t)
	f.run(t, "on", "renamed", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	f.run(t, "off", "renamed", f.planned, f.sibling, "2026-12-02T10:00:00-05:00", "low")
	f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Branch: "renamed", Store: f.store})
	if err != nil {
		t.Fatalf("flush: %v\n%s", err, diag)
	}
	if want := "on\tposted\t"; !strings.Contains(out, want) {
		t.Errorf("stdout %q lacks %q", out, want)
	}
	if want := "off\tskipped\t"; !strings.Contains(out, want) {
		t.Errorf("stdout %q lacks %q", out, want)
	}
}

// A failed label keeps the file, so the next flush retries; the marker then skips the repost.
func TestFlushKeepsTheFileWhenALabelFails(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r4", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "high")
	f.gh(t, "", "labels[]=risk:high")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) {
		t.Errorf("err %v, want ErrFlushKept", err)
	}
	if !strings.HasPrefix(out, "r4\tkept\t") || !exists(path) {
		t.Errorf("stdout %q, file kept: %v", out, exists(path))
	}
	// The retry: the post landed the first time, so only the labels are applied again.
	m, _ := evidence.Marker("r4")
	log := f.gh(t, by("me", m+"\n## Review summary for r4\n"), "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil || !strings.HasPrefix(out, "r4\tlanded\t") || exists(path) {
		t.Errorf("retry: err %v, stdout %q, file kept: %v\n%s", err, out, exists(path), diag)
	}
	if got := calls(t, log); strings.Contains(got, "pr comment") || !strings.Contains(got, "labels[]=risk:high") {
		t.Errorf("retry reposted, or did not relabel:\n%s", got)
	}
}

// A failed post keeps the file and labels nothing.
func TestFlushKeepsTheFileWhenThePostFails(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r5", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	log := f.gh(t, "", "pr comment")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "r5\tkept\t") || !exists(path) {
		t.Errorf("err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
	if strings.Contains(calls(t, log), "issues/7/labels") {
		t.Errorf("labelled a PR whose report did not post:\n%s", calls(t, log))
	}
}

// Unreadable comments mean a landed report cannot be told from an unposted one: nothing posts.
func TestFlushPostsNothingWhenTheCommentsCannotBeRead(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r6", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	log := f.gh(t, "", "--paginate")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "r6\tkept\t") || !exists(path) {
		t.Errorf("err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
	if strings.Contains(calls(t, log), "pr comment") {
		t.Errorf("posted without knowing whether it had landed:\n%s", calls(t, log))
	}
}

// With no -run-id, only the PR's head branch's reports go, oldest first so the newest run's
// labels stand; another branch's and another repo's stay.
func TestFlushTakesThePRBranchesReportsOldestFirst(t *testing.T) {
	f := newFlushFixture(t)
	newer := f.run(t, "newer", "feat", f.planned, f.tip, "2026-12-03T10:00:00-05:00", "low")
	older := f.run(t, "older", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	elsewhere := f.run(t, "elsewhere", "sibling", f.sibling, f.sibling, "2026-12-02T10:00:00-05:00", "low")
	f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil {
		t.Fatalf("flush: %v\n%s", err, diag)
	}
	if !strings.HasPrefix(out, "older\tposted\t") || !strings.Contains(out, "\nnewer\tposted\t") || strings.Contains(out, "elsewhere") {
		t.Errorf("stdout %q", out)
	}
	if exists(newer) || exists(older) || !exists(elsewhere) {
		t.Errorf("files left: newer %v older %v elsewhere %v", exists(newer), exists(older), exists(elsewhere))
	}
}

// planned_at carries the local UTC offset, so the order is by instant, not by string: across a
// DST change 01:50-04:00 is the older run though its string sorts after 01:10-05:00. A run with
// no usable planned_at goes first, as the oldest.
func TestFlushOrdersRunsByInstantNotString(t *testing.T) {
	f := newFlushFixture(t)
	f.run(t, "later", "feat", f.planned, f.tip, "2026-11-01T01:10:00-05:00", "low")
	f.run(t, "earlier", "feat", f.planned, f.tip, "2026-11-01T01:50:00-04:00", "low")
	f.run(t, "undated", "feat", f.planned, f.tip, "", "low")
	f.run(t, "garbled", "feat", f.planned, f.tip, "yesterday", "low")
	f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil {
		t.Fatalf("flush: %v\n%s", err, diag)
	}
	var order []string
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		order = append(order, strings.SplitN(line, "\t", 2)[0])
	}
	// Two unparseable values keep their string order: "" before "yesterday".
	if strings.Join(order, " ") != "undated garbled earlier later" {
		t.Errorf("flush order %v, want [undated garbled earlier later]", order)
	}
}

// The older run's label fails and the newer run's succeeds. Deleting the newer file would leave
// the older one alone, and the retry would apply its labels last, over the newer run's. So the
// newer file is kept too, and the retry relabels both, oldest first.
func TestFlushKeepsNewerRunsBehindAKeptOlderOne(t *testing.T) {
	f := newFlushFixture(t)
	older := f.run(t, "older", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "high")
	newer := f.run(t, "newer", "feat", f.planned, f.tip, "2026-12-02T10:00:00-05:00", "low")
	log := f.gh(t, "", "labels[]=risk:high")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "older\tkept\t") || !strings.Contains(out, "\nnewer\tkept\tposted and labelled, but older run older was kept") {
		t.Errorf("err %v, stdout %q", err, out)
	}
	if !exists(older) || !exists(newer) {
		t.Errorf("files kept: older %v newer %v", exists(older), exists(newer))
	}
	if got := calls(t, log); !strings.Contains(got, "labels[]=risk:low") {
		t.Errorf("the newer run was not labelled:\n%s", got)
	}
	mo, _ := evidence.Marker("older")
	mn, _ := evidence.Marker("newer")
	log = f.gh(t, by("me", mo+"\n")+"\n"+by("me", mn+"\n"), "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil || out != "older\tlanded\talready on PR #7; labelled, pending file deleted\nnewer\tlanded\talready on PR #7; labelled, pending file deleted\n" {
		t.Errorf("retry: err %v, stdout %q\n%s", err, out, diag)
	}
	got := calls(t, log)
	if hi, lo := strings.LastIndex(got, "labels[]=risk:high"), strings.LastIndex(got, "labels[]=risk:low"); hi < 0 || lo < hi {
		t.Errorf("retry did not leave the newer run's risk label last:\n%s", got)
	}
	if exists(older) || exists(newer) {
		t.Errorf("retry left files: older %v newer %v", exists(older), exists(newer))
	}
}

// A run kept before it is known to be this PR's (here, one with no head) would never label
// this PR, so it must not hold newer files: they would stay on every flush for good.
func TestFlushDoesNotHoldBehindARunOfUnknownPR(t *testing.T) {
	f := newFlushFixture(t)
	older := f.run(t, "older", "feat", "", "", "2026-12-01T10:00:00-05:00", "high")
	newer := f.run(t, "newer", "feat", f.planned, f.tip, "2026-12-02T10:00:00-05:00", "low")
	f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "older\tkept\tthe run records no head") || !strings.Contains(out, "\nnewer\tposted\t") {
		t.Errorf("err %v, stdout %q\n%s", err, out, diag)
	}
	if !exists(older) || exists(newer) {
		t.Errorf("files: older %v (want kept) newer %v (want deleted)", exists(older), exists(newer))
	}
}

// A URL points gh at its repo through GH_REPO, which gh uses for {owner}/{repo} too.
func TestFlushTakesAPRURL(t *testing.T) {
	f := newFlushFixture(t)
	f.run(t, "r7", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	log := f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "https://github.com/acme/widgets/pull/7/files", Store: f.store})
	if err != nil || !strings.HasPrefix(out, "r7\tposted\t") {
		t.Fatalf("err %v stdout %q\n%s", err, out, diag)
	}
	env, _ := os.ReadFile(filepath.Join(filepath.Dir(log), "env.log"))
	if strings.Count(string(env), "GH_REPO=acme/widgets\n") != strings.Count(string(env), "\n") {
		t.Errorf("a gh call did not get the URL's repo:\n%s", env)
	}
	if v, set := os.LookupEnv("GH_REPO"); set {
		t.Errorf("GH_REPO left set to %q after the flush", v)
	}
}

func TestParsePR(t *testing.T) {
	for in, want := range map[string]string{"7": "7 ", "#12": "12 ", "https://github.com/a/b/pull/3": "3 a/b"} {
		n, slug, err := parsePR(in)
		if got := fmt.Sprintf("%d %s", n, slug); err != nil || got != want {
			t.Errorf("parsePR(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, bad := range []string{"", "0", "x", "https://example.com/a/b/pull/3", "https://github.com/a/b/issues/3"} {
		if _, _, err := parsePR(bad); err == nil {
			t.Errorf("parsePR(%q) accepted", bad)
		}
	}
}

// A report from before looper v0.2.9 has no risk note: the risk labels are left alone.
func TestOwedLabels(t *testing.T) {
	for _, c := range []struct {
		body, conv, risk string
		keep             bool
	}{
		{"<!-- review-loop: label review:halted still owed for run x; ... -->\n<!-- review-loop: label risk:high also owed for run x -->", "halted", "high", false},
		{"<!-- review-loop: label review:capped still owed for run x -->\n<!-- review-loop: no risk label for run x -->", "capped", "", false},
		{"<!-- review-loop: label review:converged still owed for run x -->", "converged", "", true},
		{"no notes", "", "", true},
	} {
		conv, risk, keep := noteLabels(c.body)
		if conv != c.conv || risk != c.risk || keep != c.keep {
			t.Errorf("noteLabels(%q) = %q %q %v, want %q %q %v", c.body, conv, risk, keep, c.conv, c.risk, c.keep)
		}
	}
}

// The text-evidence comment stays under GitHub's body limit, and a cut file says where the
// whole of it is.
func TestEvidenceBodyIsCutToTheBudget(t *testing.T) {
	dir := t.TempDir()
	big := filepath.Join(dir, "big<1>.log")
	if err := os.WriteFile(big, []byte(strings.Repeat("é", evidenceBudget)), 0o644); err != nil {
		t.Fatal(err)
	}
	b, err := evidenceBody("r", []string{big})
	if err != nil {
		t.Fatal(err)
	}
	if len(b) > evidenceBudget {
		t.Errorf("body is %d bytes, over the %d budget", len(b), evidenceBudget)
	}
	if !strings.Contains(b, "the whole file is "+big) || !strings.Contains(b, "<code>big&lt;1&gt;.log</code>") {
		t.Errorf("the cut file is not named, or its name is not escaped:\n%s", b[len(b)-400:])
	}
}

// The budget is the rendered comment's, not the files' content alone: a file of backticks needs
// fences as long as itself, and the files after the budget is spent are named, not wrapped.
func TestEvidenceBodyBudgetsTheWholeComment(t *testing.T) {
	dir := t.TempDir()
	var files []string
	for i, body := range []string{strings.Repeat("`", 25000), strings.Repeat("x", evidenceBudget), "small", "smaller"} {
		f := filepath.Join(dir, fmt.Sprintf("%d.log", i))
		if err := os.WriteFile(f, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
		files = append(files, f)
	}
	b, err := evidenceBody("r", files)
	if err != nil {
		t.Fatal(err)
	}
	if len(b) > evidenceBudget {
		t.Errorf("body is %d bytes, over the %d budget", len(b), evidenceBudget)
	}
	if !strings.Contains(b, "<code>0.log</code>") || !strings.Contains(b, "more file(s) not shown") || strings.Contains(b, "<code>3.log</code>") {
		t.Errorf("want the first file in, and the rest named by count:\n%s", b[len(b)-600:])
	}
}

// An evidence file that cannot be read is not dropped silently: nothing posts and the pending
// file stays, so the next flush, with the file fixed, posts it whole.
func TestFlushKeepsTheFileWhenEvidenceCannotBeRead(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r8", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	ev := filepath.Join(filepath.Dir(path), "evidence")
	if err := os.MkdirAll(ev, 0o755); err != nil {
		t.Fatal(err)
	}
	locked := filepath.Join(ev, "curl.txt")
	if err := os.WriteFile(locked, []byte("ok\n"), 0o000); err != nil {
		t.Fatal(err)
	}
	if _, err := os.ReadFile(locked); err == nil {
		t.Skip("running as a user who can read a mode-000 file")
	}
	log := f.gh(t, "", "no-such-failure")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "r8\tkept\tits evidence could not be read") || !exists(path) {
		t.Errorf("err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
	if strings.Contains(calls(t, log), "pr comment") {
		t.Errorf("posted without its evidence:\n%s", calls(t, log))
	}
}

// A pending report whose run has no record row is named on stderr, not dropped without a word.
func TestFlushNamesAPendingReportWithNoRecord(t *testing.T) {
	f := newFlushFixture(t)
	m, _ := evidence.Marker("orphan")
	path, err := WritePending(f.repo, "orphan", "converged", "low", m+"\n")
	if err != nil {
		t.Fatal(err)
	}
	f.run(t, "r9", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil || strings.Contains(out, "orphan") || !strings.Contains(diag, "run orphan: a pending report with no run record") || !exists(path) {
		t.Errorf("err %v, stdout %q, diag %q, file kept: %v", err, out, diag, exists(path))
	}
}

// The report posts but its text-evidence comment fails: kept. The retry, with both markers on
// the PR as gh's user's comments, posts neither again.
func TestFlushRetriesAFailedEvidenceCommentWithoutReposting(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r10", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	ev := filepath.Join(filepath.Dir(path), "evidence")
	if err := os.MkdirAll(ev, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ev, "curl.txt"), []byte("ok\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	log := f.gh(t, "", "evidence -->")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, "r10\tkept\tthe report posted, but the text-evidence") || !exists(path) {
		t.Errorf("err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
	if got := calls(t, log); !strings.Contains(got, "--body-file") || strings.Contains(got, "issues/7/labels") {
		t.Errorf("want the report posted and no labels yet:\n%s", got)
	}
	m, _ := evidence.Marker("r10")
	log = f.gh(t, by("me", m+"\n")+"\n"+by("me", evidenceMarker("r10")+"\n"), "no-such-failure")
	out, _, err = flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil || !strings.HasPrefix(out, "r10\tlanded\t") || exists(path) {
		t.Errorf("retry: err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
	if got := calls(t, log); strings.Contains(got, "pr comment") {
		t.Errorf("retry posted again:\n%s", got)
	}
}

// A report from before looper v0.2.9 carries no risk note: its review label is applied and the
// PR's risk labels are left as they are.
func TestFlushLeavesRiskLabelsAloneForAnOldReport(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r11", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	m, _ := evidence.Marker("r11")
	if err := os.WriteFile(path, []byte(m+"\n## Review summary for r11\n<!-- review-loop: label review:converged also owed -->\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	log := f.gh(t, "", "no-such-failure")
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil || !strings.HasPrefix(out, "r11\tposted\t") {
		t.Fatalf("err %v, stdout %q\n%s", err, out, diag)
	}
	got := calls(t, log)
	if !strings.Contains(got, "labels[]=review:converged") || strings.Contains(got, "risk:") || strings.Contains(got, "risk%3A") {
		t.Errorf("want the review label and no risk label call:\n%s", got)
	}
}

// Leaving an old report's risk labels alone must not skip the removal of a review:* label
// looper does not know, and must not reach a risk:* label looper does not know either: the
// run decided no risk, so every risk:* label stands.
func TestFlushOldReportStillRemovesAnUnknownReviewLabel(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r12", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	m, _ := evidence.Marker("r12")
	if err := os.WriteFile(path, []byte(m+"\n## Review summary for r12\n<!-- review-loop: label review:converged also owed -->\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	log := shimGh(t, fmt.Sprintf(`case "$*" in
  "api user --jq .login") echo me ;;
  "api repos/{owner}/{repo}/pulls/7") echo '{"number":7,"head":{"sha":"%s","ref":"feat"}}' ;;
  "api repos/{owner}/{repo}/issues/7/labels?per_page=100") echo '[{"name":"review:pending"},{"name":"risk:critical"},{"name":"risk:low"}]' ;;
esac`, f.tip))
	out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err != nil || !strings.HasPrefix(out, "r12\tposted\t") {
		t.Fatalf("err %v, stdout %q\n%s", err, out, diag)
	}
	got := calls(t, log)
	if !strings.Contains(got, "api -X DELETE repos/{owner}/{repo}/issues/7/labels/review%3Apending") {
		t.Errorf("the unknown review label was not removed:\n%s", got)
	}
	if strings.Contains(got, "risk%3A") || strings.Contains(got, "labels[]=risk:") {
		t.Errorf("a risk label was touched for a report that names no risk:\n%s", got)
	}
}

// A stray label that cannot be removed, or labels that cannot be read so no stray can be named,
// keeps the file: deleting it would leave the stray on the PR with nothing left to retry.
func TestFlushKeepsTheFileWhenAStrayLabelMayStand(t *testing.T) {
	f := newFlushFixture(t)
	for name, shim := range map[string]string{
		"removal fails": `case "$*" in
  *"labels/review%%3Apending"*) echo "boom" >&2; exit 1 ;;
  "api user --jq .login") echo me ;;
  "api repos/{owner}/{repo}/pulls/7") echo '{"number":7,"head":{"sha":"%s","ref":"feat"}}' ;;
  "api repos/{owner}/{repo}/issues/7/labels?per_page=100") echo '[{"name":"review:pending"}]' ;;
esac`,
		"read fails": `case "$*" in
  *"per_page=100"*) echo "boom" >&2; exit 1 ;;
  "api user --jq .login") echo me ;;
  "api repos/{owner}/{repo}/pulls/7") echo '{"number":7,"head":{"sha":"%s","ref":"feat"}}' ;;
esac`,
	} {
		t.Run(name, func(t *testing.T) {
			id := "r13" + strings.ReplaceAll(name, " ", "")
			path := f.run(t, id, "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
			shimGh(t, fmt.Sprintf(shim, f.tip))
			out, diag, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
			if !errors.Is(err, ErrFlushKept) || !strings.HasPrefix(out, id+"\tkept\t") || !exists(path) {
				t.Errorf("err %v, stdout %q, file kept: %v\n%s", err, out, exists(path), diag)
			}
			_ = os.Remove(path)
		})
	}
}

// What cannot be checked is kept, not guessed: a run with no recorded head, a PR head the local
// repo lacks and cannot fetch, a named run with no record. Another repo's run is skipped.
func TestFlushKeepsWhatItCannotCheck(t *testing.T) {
	f := newFlushFixture(t)
	nohead := f.run(t, "nohead", "feat", "", "", "2026-12-01T10:00:00-05:00", "low")
	m, _ := evidence.Marker("norecord")
	norecord, err := WritePending(f.repo, "norecord", "converged", "low", m+"\n")
	if err != nil {
		t.Fatal(err)
	}
	other := f.run(t, "other", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	row := `{"run_id":"other","phase":"plan","repo":"elsewhere-0000","branch":"feat","head":"x","planned_at":"2026-12-02T00:00:00Z"}` + "\n"
	fh, err := os.OpenFile(f.store, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	fh.WriteString(row)
	fh.Close()
	f.gh(t, "", "no-such-failure")
	out, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store, RunIDs: []string{"nohead", "norecord", "other"}})
	for _, want := range []string{"nohead\tkept\tthe run records no head", "norecord\tkept\tno run record", "other\tskipped\tanother repo's run"} {
		if !strings.Contains(out, want) {
			t.Errorf("stdout lacks %q:\n%s", want, out)
		}
	}
	if !errors.Is(err, ErrFlushKept) || !exists(nohead) || !exists(norecord) || !exists(other) {
		t.Errorf("err %v, files: %v %v %v", err, exists(nohead), exists(norecord), exists(other))
	}

	gone := f
	gone.tip = strings.Repeat("ab", 20)
	path := f.run(t, "r12", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	gone.gh(t, "", "no-such-failure")
	out, _, err = flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store, RunIDs: []string{"r12"}})
	if !errors.Is(err, ErrFlushKept) || !strings.Contains(out, "r12\tkept\tthe PR's head abababab") || !exists(path) {
		t.Errorf("unfetchable head: err %v, stdout %q, file kept: %v", err, out, exists(path))
	}
}

// A PR GitHub will not describe flushes nothing and says so.
func TestFlushStopsWhenThePRCannotBeRead(t *testing.T) {
	f := newFlushFixture(t)
	path := f.run(t, "r13", "feat", f.planned, f.tip, "2026-12-01T10:00:00-05:00", "low")
	f.gh(t, "", "pulls/7")
	_, _, err := flush(t, FlushParams{Repo: f.repo, PR: "7", Store: f.store})
	if err == nil || errors.Is(err, ErrFlushKept) || !strings.Contains(err.Error(), "could not read PR #7") || !exists(path) {
		t.Errorf("err %v, file kept: %v", err, exists(path))
	}
}

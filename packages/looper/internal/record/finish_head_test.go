package record

import (
	"bytes"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// narthur/skills#31: head_at_finish came from `git rev-parse HEAD` in whatever directory
// `record finish` ran in. A builder whose shell had drifted into a sibling worktree recorded
// that worktree's tip (run 245b0e442272), and one in the main checkout recorded main's HEAD
// (run e104f75ee066), so Step 0c's ownership check either refused the run's own PR or accepted
// any PR branched from main. The run is planned in one worktree and finished from another;
// both rows must name the planned branch's tip.
func TestFinishRecordsThePlannedBranchFromAnotherWorktree(t *testing.T) {
	repo, _ := scenarioRepo(t, wscenario{}) // on main
	g := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-c", "core.hooksPath=/dev/null", "-c", "user.email=t@t", "-c", "user.name=t"}, args...)...)
		cmd.Dir = dir
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	reviewed := filepath.Join(t.TempDir(), "reviewed")
	other := filepath.Join(t.TempDir(), "other")
	g(repo, "worktree", "add", "-q", "-b", "feat", reviewed)
	g(reviewed, "commit", "-q", "--allow-empty", "-m", "the reviewed change")
	g(repo, "worktree", "add", "-q", "-b", "sibling", other)
	g(other, "commit", "-q", "--allow-empty", "-m", "someone else's change")
	feat, sibling, main := g(reviewed, "rev-parse", "HEAD"), g(other, "rev-parse", "HEAD"), g(repo, "rev-parse", "HEAD")

	setEnv(t, nil)
	store := filepath.Join(t.TempDir(), "runs.jsonl")
	t.Setenv("REVIEW_LOOP_RUNS", store)
	run := func(dir string, args ...string) {
		t.Helper()
		t.Chdir(dir)
		var out, errb bytes.Buffer
		if c := Command(args, &out, &errb); c != 0 {
			t.Fatalf("%v from %s: exit %d, stderr %q", args, dir, c, errb.String())
		}
	}
	run(reviewed, "plan", "--tier", "fast", "--model", "m", "--run-id", "fin")
	run(reviewed, "plan", "--tier", "fast", "--model", "m", "--run-id", "abn")
	run(other, "finish", "--run-id", "fin", "--outcome", "cycle-limit", "--tier", "fast") // a sibling worktree
	run(repo, "abandon", "--run-id", "abn", "--missing", "everything, the session ended") // the main checkout

	b, err := os.ReadFile(store)
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(b)), "\n") {
		var rec map[string]any
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			t.Fatal(err)
		}
		if h, ok := rec["head_at_finish"].(string); ok {
			got[rec["run_id"].(string)] = h
		}
	}
	names := map[string]string{feat: "feat", sibling: "sibling", main: "main"}
	for _, id := range []string{"fin", "abn"} {
		if got[id] != feat {
			t.Errorf("run %s recorded head_at_finish %s (%s), want feat's tip %s", id, got[id], names[got[id]], feat)
		}
	}
}

// A plan on a detached HEAD records no branch, so there is nothing to resolve but the working
// directory: the old answer, kept rather than guessed at.
func TestFinishOnADetachedPlanReadsTheWorkingDirectory(t *testing.T) {
	repo, _ := scenarioRepo(t, wscenario{detach: true})
	t.Chdir(repo)
	setEnv(t, nil)
	store := filepath.Join(t.TempDir(), "runs.jsonl")
	t.Setenv("REVIEW_LOOP_RUNS", store)
	var out, errb bytes.Buffer
	for _, args := range [][]string{
		{"plan", "--tier", "fast", "--model", "m", "--run-id", "det"},
		{"finish", "--run-id", "det", "--outcome", "cycle-limit", "--tier", "fast"},
	} {
		if c := Command(args, &out, &errb); c != 0 {
			t.Fatalf("%v: %d %s", args, c, errb.String())
		}
	}
	b, _ := os.ReadFile(store)
	if head := git("rev-parse", "HEAD"); head == "" || !strings.Contains(string(b), `"head_at_finish":"`+head+`"`) {
		t.Errorf("a detached plan's finish did not record the working directory's HEAD %s:\n%s", head, b)
	}
}

// A branch that no longer names the reviewed work at finish time: deleted after a merge, or
// deleted and cut again from main. Falling back to the working directory's HEAD there brings
// back #31 (the main checkout's HEAD is in every PR off main); the plan's own head is the
// commit the run saw, so that is what is recorded.
func TestFinishOnAGoneOrRecutBranchRecordsThePlannedHead(t *testing.T) {
	for _, recut := range []bool{false, true} {
		repo, _ := scenarioRepo(t, wscenario{})
		g := func(dir string, args ...string) string {
			t.Helper()
			cmd := exec.Command("git", append([]string{"-c", "core.hooksPath=/dev/null", "-c", "user.email=t@t", "-c", "user.name=t"}, args...)...)
			cmd.Dir = dir
			out, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("git %v: %v\n%s", args, err, out)
			}
			return strings.TrimSpace(string(out))
		}
		wt := filepath.Join(t.TempDir(), "wt")
		g(repo, "worktree", "add", "-q", "-b", "feat", wt)
		g(wt, "commit", "-q", "--allow-empty", "-m", "the reviewed change")
		planned := g(wt, "rev-parse", "HEAD")

		setEnv(t, nil)
		store := filepath.Join(t.TempDir(), "runs.jsonl")
		t.Setenv("REVIEW_LOOP_RUNS", store)
		var out, errb bytes.Buffer
		t.Chdir(wt)
		if c := Command([]string{"plan", "--tier", "fast", "--model", "m", "--run-id", "gone"}, &out, &errb); c != 0 {
			t.Fatalf("plan: %d %s", c, errb.String())
		}
		g(repo, "worktree", "remove", "--force", wt)
		g(repo, "branch", "-D", "feat")
		if recut {
			g(repo, "branch", "feat")
		}
		t.Chdir(repo) // the main checkout, on main
		if c := Command([]string{"finish", "--run-id", "gone", "--outcome", "cycle-limit", "--tier", "fast"}, &out, &errb); c != 0 {
			t.Fatalf("finish: %d %s", c, errb.String())
		}
		b, _ := os.ReadFile(store)
		if !strings.Contains(string(b), `"head_at_finish":"`+planned+`"`) {
			t.Errorf("recut=%v: finish did not record the planned head %s:\n%s", recut, planned, b)
		}
	}
}

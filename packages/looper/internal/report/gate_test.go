package report

import (
	"strings"
	"testing"
)

// A blocked gate's line comes BEFORE the convergence line, on a converged run and on one that
// owes a convergence disclosure alike. Under "Review **converged**" a reader has already taken
// the run as clean, so a line below it saying the change went untested arrives too late to be
// read as the condition the push was made on.
func TestABlockedGateRendersAboveTheConvergenceLine(t *testing.T) {
	const gate = "> **Impact measurement gate BLOCKED — not run before the push: no read access to the store**"
	blocked := `,"executed":{"measurement_gate":{"status":"blocked","reason":"no read access to the store"}}`
	for _, c := range []struct {
		name, cycles, banner string
	}{
		{"converged", `,"n":1,"applied":0,"agents":2`, "Review **converged**"},
		{"halted", `,"n":1,"applied":3,"agents":2`, "> **Review "},
	} {
		t.Run(c.name, func(t *testing.T) {
			body := goRender(t, storeWith(t, plan(""), cycle(c.cycles), finishRow(blocked)), parityID, "")
			g, b := strings.Index(body, gate), strings.Index(body, c.banner)
			if g < 0 || b < 0 {
				t.Fatalf("want both the gate line and %q in the body:\n%s", c.banner, body)
			}
			if g > b {
				t.Errorf("the blocked gate's line renders below %q:\n%s", c.banner, body)
			}
		})
	}
}

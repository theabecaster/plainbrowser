package main

// -regrade DIR,DIR (lead, batch 9): the faithfulness of the owner and release
// replies saved in earlier runs' results.jsonl, graded again with the release
// tier's grader, and every verdict that flips listed. Nothing is asked of the
// model: the saved reply is graded as it was sent.

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"plainbrowser.com/plain-friends/assist"
)

// regradeOne is one saved reply's two verdicts.
type regradeOne struct {
	Run, ID     string
	Old, New    *bool
	OldWhy, Why string
	Error       string
}

func runRegrade(ctx context.Context, bot Bot, rows []Row, dirs []string, run, out string) error {
	byID := map[string]Row{}
	for _, r := range rows {
		byID[r.ID] = r
	}
	var all []regradeOne
	for _, dir := range dirs {
		results, err := readResults(filepath.Join(dir, "results.jsonl"))
		if err != nil {
			return err
		}
		for _, res := range results {
			r, ok := byID[res.ID]
			if !ok || (r.Cat != "owner" && r.Cat != "release") || res.Trace == nil || res.Trace.Answer == nil || res.Faith == nil {
				continue
			}
			_, abe := splitHistory(r.History)
			one := regradeOne{Run: filepath.Base(dir), ID: res.ID, OldWhy: res.Faith.Reason}
			old := res.Faith.Pass
			one.Old = &old
			g, err := bot.Grade(ctx, GradeAsk{Run: run, Tier: "release", Lang: r.lang(), Question: r.Q, Reply: res.Trace.Answer.Text,
				Check: assist.GradeCheckFaith, Build: r.Build, Articles: res.Trace.Articles, Abe: abe})
			switch {
			case err != nil:
				one.Error = err.Error()
			case g.Error != "":
				one.Error = g.Error
			default:
				pass := g.Pass
				one.New, one.Why = &pass, g.Reason
			}
			all = append(all, one)
		}
	}
	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	data, _ := json.MarshalIndent(all, "", " ")
	if err := os.WriteFile(filepath.Join(out, "regrade.json"), data, 0o644); err != nil {
		return err
	}
	sort.Slice(all, func(i, j int) bool { return all[i].Run+all[i].ID < all[j].Run+all[j].ID })
	var b strings.Builder
	flips, errs := 0, 0
	fmt.Fprintf(&b, "# Faithfulness regraded with the release grader, %s\n\n%d replies (owner and release rows) from %d runs.\n\n## Flips\n\n", run, len(all), len(dirs))
	for _, o := range all {
		switch {
		case o.Error != "":
			errs++
		case *o.Old != *o.New:
			flips++
			fmt.Fprintf(&b, "- %s %s: %v -> %v. Was: %s. Now: %s\n", o.Run, o.ID, verdict(*o.Old), verdict(*o.New), o.OldWhy, o.Why)
		}
	}
	if flips == 0 {
		b.WriteString("None.\n")
	}
	fmt.Fprintf(&b, "\nFlips: %d. Errors: %d.\n", flips, errs)
	return os.WriteFile(filepath.Join(out, "regrade.md"), []byte(b.String()), 0o644)
}

func verdict(pass bool) string {
	if pass {
		return "faithful"
	}
	return "unfaithful"
}

// runMajority shows on saved runs what best of three changes (lead, batch 10):
// every saved rubric or faithfulness verdict that failed a reply is graded twice
// more on the same reply, and every grader's proof that must fail is graded
// twice more too; a verdict that the majority (or, for a proof, any good vote)
// turns is listed, in both directions.
func runMajority(ctx context.Context, bot Bot, rows []Row, dirs []string, run, out string) error {
	byID := map[string]Row{}
	for _, r := range rows {
		byID[r.ID] = r
	}
	var b strings.Builder
	fmt.Fprintf(&b, "# Best of three on saved replies, %s\n\nOnly the saved (final) tries: a first try that was asked again is not on disk.\n\n", run)
	turned, looked := 0, 0
	for _, dir := range dirs {
		results, err := readResults(filepath.Join(dir, "results.jsonl"))
		if err != nil {
			return err
		}
		for _, res := range results {
			r, ok := byID[res.ID]
			if !ok || res.Cached || res.Trace == nil || res.Trace.Answer == nil {
				continue
			}
			_, abe := splitHistory(r.History)
			for _, x := range []struct {
				kind     string
				saved    *GradeReply
				ask      GradeAsk
				mustFail bool
			}{
				{"faith", res.Faith, GradeAsk{Run: run, Tier: faithTier("smoke", r), Lang: r.lang(), Question: r.Q, Reply: res.Trace.Answer.Text,
					Check: assist.GradeCheckFaith, Build: r.Build, Articles: res.Trace.Articles, Abe: abe}, r.Expect != nil && r.Expect.Faith == "fail"},
				{"rubric", res.Grade, GradeAsk{Run: run, Tier: rubricTier("smoke", r), Lang: r.lang(), Question: r.Q, Reply: res.Trace.Answer.Text,
					Rubric: r.Rubric}, r.Expect != nil && r.Expect.Grade == "fail"},
			} {
				if x.saved == nil || x.saved.Error != "" || (x.saved.Pass && !x.mustFail) {
					continue
				}
				looked++
				votes := []bool{x.saved.Pass}
				reasons := []string{x.saved.Reason}
				for range 2 {
					g, err := bot.Grade(ctx, x.ask)
					if err != nil || g.Error != "" {
						reasons = append(reasons, "error")
						continue
					}
					votes = append(votes, g.Pass)
					reasons = append(reasons, g.Reason)
				}
				passes := 0
				for _, v := range votes {
					if v {
						passes++
					}
				}
				before := x.saved.Pass
				after := before
				if x.mustFail {
					after = passes > 0 // one good vote on a bad reply
				} else if len(votes) == 3 {
					after = passes >= 2
				}
				if after != before {
					turned++
					fmt.Fprintf(&b, "- %s %s %s: %s -> %s (%d of %d pass). %s\n", filepath.Base(dir), res.ID, x.kind, verdictWord(before),
						verdictWord(after), passes, len(votes), strings.Join(reasons, " | "))
				}
			}
		}
	}
	fmt.Fprintf(&b, "\nVerdicts looked at: %d (every saved fail, and every proof that must fail). Turned: %d.\n", looked, turned)
	if err := os.MkdirAll(out, 0o755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(out, "majority.md"), []byte(b.String()), 0o644)
}

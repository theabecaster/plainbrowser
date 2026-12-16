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
			if !ok || (r.Cat != "owner" && r.Cat != "release") || res.Trace == nil || res.Trace.Answer == nil || res.Faith == nil || r.graderProof() {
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

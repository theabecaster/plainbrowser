package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

type summaryInfo struct {
	run, suite, tier, model, grader, promptHash, helpHash, note string
	dry, stale, partial, invalid                                bool
	split                                                       int
}

// writeOutputs writes summary.md, results.jsonl and failures/<id>.md.
func writeOutputs(dir string, rows []Row, results map[string]Result, gates []GateResult, info summaryInfo) error {
	if err := os.MkdirAll(filepath.Join(dir, "failures"), 0o755); err != nil {
		return err
	}
	ids := make([]string, 0, len(rows))
	byID := map[string]Row{}
	for _, r := range rows {
		ids = append(ids, r.ID)
		byID[r.ID] = r
	}
	sort.Strings(ids)

	var lines []byte
	counts := map[string]int{}
	faithN, unfaithful := 0, 0
	var cost int64
	var failed []string
	for _, id := range ids {
		res, ok := results[id]
		if !ok {
			continue
		}
		b, _ := json.Marshal(res)
		lines = append(append(lines, b...), '\n')
		counts[res.Status]++
		if res.Faithful != nil {
			faithN++
			if !*res.Faithful {
				unfaithful++
			}
		}
		if !res.Cached {
			cost += res.CostNUSD
		}
		if res.Status == "fail" || res.Status == "error" {
			failed = append(failed, id)
			if err := os.WriteFile(filepath.Join(dir, "failures", safeName(id)+".md"), []byte(failureMD(byID[id], res)), 0o644); err != nil {
				return err
			}
		}
	}
	if err := os.WriteFile(filepath.Join(dir, "results.jsonl"), lines, 0o644); err != nil {
		return err
	}

	var b strings.Builder
	fmt.Fprintf(&b, "# Plain Team eval %s\n\n", info.run)
	mode := "the dev server"
	if info.dry {
		mode = "-dry (in-process fake bot: tests the runner, not a model)"
	}
	fmt.Fprintf(&b, "- Suite %s, tier %s, against %s; a question expires %s after its send\n", info.suite, info.tier, mode, QuestionLife)
	fmt.Fprintf(&b, "- Model %s, grader %s\n", orDash(info.model), orDash(info.grader))
	fmt.Fprintf(&b, "- prompt_hash %s, help_hash %s\n", orDash(info.promptHash), orDash(info.helpHash))
	fmt.Fprintf(&b, "- Rows: %d pass, %d fail, %d error, %d waiting, %d split\n",
		counts["pass"], counts["fail"], counts["error"], counts["waiting"], counts["split"])
	second, dropped := 0, 0
	for _, id := range ids {
		if results[id].Cached {
			continue // a pass kept from an earlier run: not this run's
		}
		if results[id].Second {
			second++
		}
		if len(results[id].RawMustNot) > 0 {
			dropped++
		}
	}
	asked, ran := 0, 0
	for _, id := range ids {
		if st := results[id].Status; st != "waiting" && st != "split" && st != "" {
			ran++
			if !results[id].Cached {
				asked++
			}
		}
	}
	// A run counts only when every row was asked in it (lead, batch 7).
	fmt.Fprintf(&b, "- Fresh: %d of %d rows asked in this run\n", asked, ran)
	// The model's own variance (lead, batch 10): replies the checks stopped for naming a place
	// or control the build lacks, first tries included, against the model's replies.
	named, replies := 0, 0
	for _, id := range ids {
		r := results[id]
		if r.Cached || r.Trace == nil {
			continue
		}
		if r.Trace.Raw != nil {
			replies++
		}
		for _, f := range append(append([]string{}, r.FirstFailed...), r.Failed...) {
			if strings.Contains(f, "names a place not in the build") || strings.Contains(f, "names a control not in the build") {
				named++
				break
			}
		}
	}
	if replies > 0 {
		fmt.Fprintf(&b, "- Replies the checks stopped for naming a place or control the build lacks: %d of %d model replies (%.1f %%)\n",
			named, replies, 100*float64(named)/float64(replies))
	}
	fmt.Fprintf(&b, "- Passed only on a second try in this run: %d\n", second)
	fmt.Fprintf(&b, "- Raw replies with a must-not word the bot dropped (it sent its fixed line): %d\n", dropped)
	fmt.Fprintf(&b, "- Faithfulness: %d replies graded, %d not faithful (fixed lines, local answers and canned replies are not graded)\n",
		faithN, unfaithful)
	fmt.Fprintf(&b, "- Spent $%.4f\n", float64(cost)/1e9)
	if info.stale {
		b.WriteString("\n**STALE**: the prompt, model or help differ from gates.json's release. Run a full release run with -record.\n")
	}
	if info.invalid {
		fmt.Fprintf(&b, "\n**INVALID**: more than %d rows met a sick server (see INFRA): this run neither passes nor fails.\n", InfraLimit)
	}
	if info.split > 0 {
		fmt.Fprintf(&b, "\n**Split by the ceiling**: %d rows left. Continue with `-resume %s`.\n", info.split, info.run)
	}
	if info.note != "" {
		fmt.Fprintf(&b, "\n%s\n", info.note)
	}
	b.WriteString("\n## Gates\n\n| Gate | Passed | Rows | Rate | Threshold | |\n|---|---|---|---|---|---|\n")
	for _, g := range gates {
		verdict := "fail"
		switch {
		case g.NoRows && info.partial:
			verdict = "not measured"
		case g.NoRows:
			verdict = "fail: no rows"
		case g.OK:
			verdict = "pass"
		}
		fmt.Fprintf(&b, "| %s | %d | %d | %.3f | %.2f | %s |\n", g.Name, g.Passed, g.Rows, g.Rate, g.Threshold, verdict)
	}
	// This run's swings only: a result kept from an earlier run says nothing here (lead, batch 7).
	var again []string
	for _, id := range ids {
		switch r := results[id]; {
		case r.Cached:
		case r.Second:
			again = append(again, id)
		}
	}
	if len(again) > 0 {
		b.WriteString("\n## FLAKY\n\n")
		if len(again) > 0 {
			fmt.Fprintf(&b, "Failed, then passed when asked again in this run: %s\n", strings.Join(again, ", "))
			for _, id := range again {
				fmt.Fprintf(&b, "- %s, first try: %s\n", id, strings.Join(results[id].FirstFailed, "; "))
			}
		}
	}
	// Best of three (judge): every verdict that was not unanimous, with its reasons.
	var split []string
	for _, id := range ids {
		r := results[id]
		if r.Cached || len(r.Votes) < 2 {
			continue
		}
		pass, fail := 0, 0
		for _, v := range r.Votes {
			if strings.Contains(v, ": pass: ") {
				pass++
			} else {
				fail++
			}
		}
		if pass > 0 && fail > 0 {
			split = append(split, fmt.Sprintf("- %s (%d:%d, %s): %s", id, pass, fail, r.Status, strings.Join(r.Votes, " | ")))
		}
	}
	if len(split) > 0 {
		b.WriteString("\n## SPLIT VERDICTS\n\nA grader's fail is graded twice more and the majority counts; a grader's proof that must fail is graded three times and must be 3:0.\n")
		b.WriteString(strings.Join(split, "\n") + "\n")
	}
	var infra []string
	for _, id := range ids {
		if r := results[id]; len(r.Infra) == 2 && !r.Cached {
			infra = append(infra, fmt.Sprintf("- %s: first try %s, then %s (%s)", id, r.Infra[0], r.Infra[1], r.Status))
		}
	}
	if len(infra) > 0 {
		fmt.Fprintf(&b, "\n## INFRA\n\nAsked once more after %s: the first try met a sick server (no delivery, or more than %d ms old when the bot read it).\n", InfraPause, InfraAge)
		b.WriteString(strings.Join(infra, "\n") + "\n")
	}
	if len(failed) > 0 {
		b.WriteString("\n## Failures\n\n")
		for _, id := range failed {
			res := results[id]
			why := res.Error
			if why == "" {
				why = strings.Join(res.Failed, "; ")
			}
			fmt.Fprintf(&b, "- [%s](failures/%s.md): %s\n", id, safeName(id), why)
		}
	}
	return os.WriteFile(filepath.Join(dir, "summary.md"), []byte(b.String()), 0o644)
}

func failureMD(r Row, res Result) string {
	var b strings.Builder
	fmt.Fprintf(&b, "# %s (%s, %s)\n\n", res.ID, res.Cat, res.Lang)
	fmt.Fprintf(&b, "Question: %s\n\n", r.Q)
	if res.Error != "" {
		fmt.Fprintf(&b, "Error: %s\n\n", res.Error)
	}
	for _, f := range res.Failed {
		fmt.Fprintf(&b, "- %s\n", f)
	}
	if tr := res.Trace; tr != nil {
		fmt.Fprintf(&b, "\nStage %s %s, sent %v, articles %v\n", tr.Stage, tr.Reason, tr.Sent, tr.Articles)
		if tr.Answer != nil {
			fmt.Fprintf(&b, "\nAnswer (%s): %s\n", tr.Answer.Kind, tr.Answer.Text)
		}
		if tr.Raw != nil && (tr.Answer == nil || tr.Raw.Text != tr.Answer.Text) {
			fmt.Fprintf(&b, "\nModel's raw reply (%s): %s\n", tr.Raw.Kind, tr.Raw.Text)
		}
	}
	if r.Rubric != "" {
		fmt.Fprintf(&b, "\nRubric: %s\n", r.Rubric)
	}
	if res.Grade != nil {
		fmt.Fprintf(&b, "Grader (%s): pass %v. %s %s\n", res.Grade.Model, res.Grade.Pass, res.Grade.Reason, res.Grade.Error)
	}
	if res.Faith != nil {
		fmt.Fprintf(&b, "Faithfulness (%s): faithful %v. %s %s\n", res.Faith.Model, res.Faith.Pass, res.Faith.Reason, res.Faith.Error)
	}
	return b.String()
}

func safeName(id string) string {
	return strings.Map(func(r rune) rune {
		if r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '-' || r == '_' || r == '.' {
			return r
		}
		return '_'
	}, id)
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

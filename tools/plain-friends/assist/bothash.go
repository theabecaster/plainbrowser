package assist

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"fmt"
	"sort"
	"sync"
)

// The bot hash (lead, 2026-12-16): the production AI gate's records name the
// prompt, the answer hash (the help), the model and the retrieval mode, and
// this: a hash over every file of this package whose code decides or changes
// an answer (the checks, the newer line, the fixed lines and their order,
// the local answers, retrieval, moderation, masking, the provider calls and
// the eval fixtures). A change in any of them shuts the gate as a prompt
// change does, until the records are made again on that code.
//
// Every file of the package is in answerFiles or in harmlessFiles (only
// counters, prices, the graders and the flag log: nothing a person is sent);
// TestEveryFileIsClassified fails on a new file that is in neither, so
// nobody has to remember the list.

//go:embed assist.go bm25.go call.go check.go device.go embed.go eval.go fixtures.go evalfixtures.json help.go local.go map.go mask.go moderation.go prompt.go releases.go service.go flow.go known.go anthropic.go gemini.go openai.go provider_names.go provider_names.txt prices.go grade.go tour.go
var botFiles embed.FS

// answerFiles decide or change an answer; the bot hash covers them.
var answerFiles = []string{
	"assist.go", "bm25.go", "call.go", "check.go", "device.go", "embed.go", "eval.go", "fixtures.go", "evalfixtures.json",
	"help.go", "local.go", "map.go", "mask.go", "moderation.go", "prompt.go", "releases.go", "service.go",
	"anthropic.go", "gemini.go", "openai.go", "provider_names.go", "provider_names.txt",
	"prices.go", // the providers' construction and the spend caps (Codex, 2026-12-16)
	"grade.go",  // the safety identifiers sent with every call (Codex, 2026-12-16)
	"tour.go",   // a broad question's tour article, and no second question back (2026-12-17)
	"flow.go",   // troubleshooting flows: the open flow, its pin, its question cap (2026-12-18)
	"known.go",  // the problems the team knows about: the <known> block (2026-12-18)
}

// harmlessFiles change nothing a person is sent.
var harmlessFiles = []string{
	"bothash.go", // this file
	"counts.go",  // the counters status shows
	"faith.go",   // the eval's faithfulness grader (dev only)
	"flags.go",   // the flag log, after an answer went
}

// BotHash is the hex sha256 over answerFiles, each as its name, its length
// and its bytes, in name order.
var BotHash = sync.OnceValue(func() string {
	names := append([]string(nil), answerFiles...)
	sort.Strings(names)
	h := sha256.New()
	for _, n := range names {
		b, err := botFiles.ReadFile(n)
		if err != nil {
			panic(fmt.Sprintf("assist: bot hash: %v", err))
		}
		fmt.Fprintf(h, "%s\x00%d\x00", n, len(b))
		h.Write(b)
	}
	return hex.EncodeToString(h.Sum(nil))
})

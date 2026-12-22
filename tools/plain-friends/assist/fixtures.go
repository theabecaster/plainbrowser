package assist

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
)

// Fixture builds for the release eval (docs/research/team-assistant-next.md
// §1, evalfixtures.json): fake builds made from the dev help, with articles
// dropped and older names, and fake release notes. Their numbers have month 00
// on the yyMMddHHmm scale, so no real build can have one, and the service
// builds them only for an eval question on the dev server: production never
// reads an eval object, and the production help directory has no such file.

//go:embed evalfixtures.json
var fixtureJSON []byte

type fixtureSpec struct {
	Releases []Release `json:"releases"`
	Builds   map[string]struct {
		Drop   []string    `json:"drop"`
		Strip  []string    `json:"strip"`
		Rename [][2]string `json:"rename"`
	} `json:"builds"`
}

var fixtures = func() fixtureSpec {
	var f fixtureSpec
	if err := json.Unmarshal(fixtureJSON, &f); err != nil {
		panic(fmt.Sprintf("assist: evalfixtures.json: %v", err))
	}
	return f
}()

// IsFixtureBuild reports whether b is a build number no real build can have:
// ten digits whose month (yyMMddHHmm) is 00.
func IsFixtureBuild(b int64) bool { return onScale(b) && (b/1_000_000)%100 == 0 }

// FixtureBuilds lists the fixture builds evalfixtures.json defines.
func FixtureBuilds() []int64 {
	var out []int64
	for k := range fixtures.Builds {
		if n, err := strconv.ParseInt(k, 10, 64); err == nil {
			out = append(out, n)
		}
	}
	return out
}

// FixtureHelp makes fixture build b's help from base (the dev help): base's
// articles less the dropped ones, less the sentences of the others that name
// a dropped feature (strip), with the build's older names, and the fixtures'
// release notes. False when b is not a fixture build. The help
// hash stays base's: the fixture is code, not help.
func FixtureHelp(base *Help, b int64) (*Help, bool) {
	spec, ok := fixtures.Builds[strconv.FormatInt(b, 10)]
	if base == nil || !ok || !IsFixtureBuild(b) {
		return nil, false
	}
	var pairs []string
	for _, r := range spec.Rename {
		pairs = append(pairs, r[0], r[1])
	}
	rn := strings.NewReplacer(pairs...)
	strip := func(text string) string {
		var paras []string
		for _, p := range strings.Split(text, "\n\n") {
			var kept []string
			for _, sentence := range splitSentences(p) {
				named := false
				for _, phrase := range spec.Strip {
					named = named || strings.Contains(sentence, phrase)
				}
				if !named {
					kept = append(kept, sentence)
				}
			}
			if p = strings.TrimSpace(strings.Join(kept, "")); p != "" {
				paras = append(paras, p)
			}
		}
		return rn.Replace(strings.Join(paras, "\n\n"))
	}
	edit := func(m map[string]string) map[string]string {
		out := make(map[string]string, len(m))
		for k, v := range m {
			out[k] = strip(v)
		}
		return out
	}
	h := &Help{Build: b, Places: base.Places, Phrases: base.Phrases, Lines: base.Lines, Hash: base.Hash,
		AnswerHash: base.AnswerHash, // the dev help it is made from: a release row's record names that help
		Releases:   append([]Release{}, fixtures.Releases...)}
	for _, s := range base.Strings {
		h.Strings = append(h.Strings, rn.Replace(s))
	}
	for _, a := range base.Articles {
		if contains(spec.Drop, a.ID) {
			continue
		}
		a.Title = rn.Replace(a.Title)
		a.Answer, a.Body = edit(a.Answer), edit(a.Body)
		for lang, answer := range a.Answer {
			if answer == "" {
				a.Answer[lang] = firstSentences(a.Body[lang], 2, 300)
			}
		}
		if pick(a.Body, "en") == "" {
			continue // nothing left once the dropped features are out
		}
		h.Articles = append(h.Articles, a)
	}
	h.prepare()
	return h, true
}

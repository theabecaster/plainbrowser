package main

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"strings"

	"plainbrowser.com/plain-friends/assist"
)

// stubProvider is the dry run's provider: a recorded reply for a question
// when testdata has one, else the first article's own answer (what a
// faithful model would say at its plainest). Usage is the token estimate of
// the real prompt, so the cost line shows the scale.
type stubProvider struct {
	recorded map[string]recorded
}

type recorded struct {
	Q     string `json:"q"`
	Kind  string `json:"kind"`
	Text  string `json:"text"`
	Place string `json:"place"`
	Offer string `json:"offer"`
	Ms    int64  `json:"ms"`
}

func newStub(path string, _ *assist.Help) (*stubProvider, error) {
	s := &stubProvider{recorded: map[string]recorded{}}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "//") {
			continue
		}
		var r recorded
		if err := json.Unmarshal([]byte(line), &r); err != nil {
			return nil, err
		}
		s.recorded[r.Q] = r
	}
	return s, sc.Err()
}

func (s *stubProvider) Provider() string { return "dry" }
func (s *stubProvider) Model() string    { return "recorded" }

func (s *stubProvider) ms(q string) int64 {
	if r, ok := s.recorded[q]; ok && r.Ms > 0 {
		return r.Ms
	}
	return 0
}

func (s *stubProvider) Answer(_ context.Context, req assist.Request) (assist.Reply, error) {
	q := req.Turns[len(req.Turns)-1].Text
	usage := assist.Usage{
		In:  assist.EstimateTokens(assist.Instructions) + assist.EstimateTokens(assist.Prompt(req)) + assist.EstimateTokens(assist.SchemaText(req.Places)),
		Out: 60,
	}
	if r, ok := s.recorded[q]; ok {
		place := r.Place
		if place == "none" {
			place = ""
		}
		offer := r.Offer
		if offer == "none" {
			offer = ""
		}
		return assist.Reply{Kind: r.Kind, Text: r.Text, Place: place, Offer: offer, Usage: usage}, nil
	}
	if len(req.Articles) == 0 {
		return assist.Reply{Kind: assist.KindUnknown, Text: "I'm not sure. Want me to send it to Abe?", Offer: assist.OfferReport, Usage: usage}, nil
	}
	a := req.Articles[0]
	return assist.Reply{Kind: assist.KindAnswer, Text: a.Answer, Place: a.Place, Usage: usage}, nil
}

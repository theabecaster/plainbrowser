package proto

import (
	"bytes"
	"encoding/json"
	"errors"
	"strings"
	"unicode/utf8"
)

// Body is a decoded body (protocol §9). Only the members the bot reads
// are kept; unknown members are ignored.
type Body struct {
	T        string          `json:"t"`
	Text     *string         `json:"text,omitempty"`
	Mentions []ID            `json:"mentions,omitempty"`
	URL      string          `json:"url,omitempty"`
	Title    string          `json:"title,omitempty"`
	Caption  string          `json:"caption,omitempty"`
	Author   string          `json:"author,omitempty"`
	Handle   string          `json:"handle,omitempty"`
	Video    *bool           `json:"video,omitempty"`
	Target   *ID             `json:"target,omitempty"`
	TAuthor  *ID             `json:"target_author,omitempty"`
	Emoji    string          `json:"emoji,omitempty"`
	Remove   *bool           `json:"remove,omitempty"`
	Mode     string          `json:"mode,omitempty"`
	TSeq     *uint64         `json:"target_seq,omitempty"`
	State    string          `json:"state,omitempty"`
	Targets  []ID            `json:"targets,omitempty"`
	Commit   B64             `json:"commit,omitempty"`
	Name     *string         `json:"name,omitempty"`
	On       *bool           `json:"on,omitempty"`
	Previous json.RawMessage `json:"previous,omitempty"`
}

// ParseBody checks §9's JSON rules (I-JSON, no duplicate members,
// integers only, a top-level object with a string t) and decodes it.
func ParseBody(b []byte) (*Body, error) {
	if !utf8.Valid(b) {
		return nil, ErrMalformed
	}
	d := json.NewDecoder(bytes.NewReader(b))
	d.UseNumber()
	if err := strictValue(d, 0); err != nil {
		return nil, ErrMalformed
	}
	if _, err := d.Token(); err == nil {
		return nil, ErrMalformed // trailing value
	}
	var top map[string]json.RawMessage
	if json.Unmarshal(b, &top) != nil {
		return nil, ErrMalformed
	}
	var t string
	if json.Unmarshal(top["t"], &t) != nil {
		return nil, ErrMalformed
	}
	var body Body
	if err := json.Unmarshal(b, &body); err != nil {
		return nil, ErrMalformed
	}
	return &body, nil
}

func strictValue(d *json.Decoder, depth int) error {
	if depth > 32 {
		return ErrMalformed
	}
	tok, err := d.Token()
	if err != nil {
		return err
	}
	switch v := tok.(type) {
	case json.Delim:
		switch v {
		case '{':
			seen := map[string]bool{}
			for d.More() {
				k, err := d.Token()
				if err != nil {
					return err
				}
				key := k.(string)
				if seen[key] {
					return errors.New("duplicate member")
				}
				seen[key] = true
				if err := strictValue(d, depth+1); err != nil {
					return err
				}
			}
			_, err = d.Token()
			return err
		case '[':
			for d.More() {
				if err := strictValue(d, depth+1); err != nil {
					return err
				}
			}
			_, err = d.Token()
			return err
		}
	case json.Number:
		if strings.ContainsAny(string(v), ".eE-") {
			return errors.New("not an integer")
		}
	}
	return nil
}

// Clean strips the controls a recipient strips before display (§9).
func Clean(s string) string {
	return strings.Map(func(r rune) rune {
		switch {
		case r == '\n':
			return r
		case r < 0x20, r >= 0x7f && r <= 0x9f, r == 0x061c, r == 0x200e, r == 0x200f,
			r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069:
			return -1
		}
		return r
	}, s)
}

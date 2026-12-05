package comments

import (
	"strings"
	"unicode"
)

// Link is one link in a comment's text. Start and Length are UTF-16 code
// units of the text (what the app's text views count in); URL is what a
// tap opens.
type Link struct {
	Start  int    `json:"start"`
	Length int    `json:"length"`
	URL    string `json:"url"`
}

// ParseLinks finds the links of a comment (§7 "Links"). The app runs the
// same rules against the same fixture (docs/messages-fixtures/
// comment-links.json), so the server counts the links a reader will see:
//
//  1. The text is cut into words at white space.
//  2. Leading '(' characters are not part of a link.
//  3. From the end, '.', ',', ';', ':', '!', '?' are dropped, and a ')'
//     is dropped while the word has more ')' than '('; repeated until
//     neither applies.
//  4. What is left is a link when it starts with http:// or https:// (any
//     case), or with www. (any case), which is taken as https://.
//  5. Its host must have a thread key (§4): an IP address, localhost, a
//     private name, a user name or a non-default port stays plain text.
//
// The URL is the word as written (with https:// put before a www. word).
func ParseLinks(text string) []Link {
	var out []Link
	unit := 0 // UTF-16 offset of the rune at i
	wordStart, wordUnit := -1, 0
	flush := func(end, endUnit int) {
		if wordStart < 0 {
			return
		}
		if l, ok := linkOfWord(text[wordStart:end], wordUnit); ok {
			out = append(out, l)
		}
		wordStart = -1
	}
	for i, r := range text {
		if unicode.IsSpace(r) {
			flush(i, unit)
		} else if wordStart < 0 {
			wordStart, wordUnit = i, unit
		}
		unit += utf16Len(r)
	}
	flush(len(text), unit)
	return out
}

func utf16Len(r rune) int {
	if r > 0xFFFF {
		return 2
	}
	return 1
}

func utf16LenOf(s string) int {
	n := 0
	for _, r := range s {
		n += utf16Len(r)
	}
	return n
}

// linkOfWord applies rules 2 to 5 to one word that starts at UTF-16
// offset unit.
func linkOfWord(w string, unit int) (Link, bool) {
	for strings.HasPrefix(w, "(") {
		w = w[1:]
		unit++
	}
	for w != "" {
		last := w[len(w)-1]
		if strings.IndexByte(".,;:!?", last) >= 0 ||
			(last == ')' && strings.Count(w, ")") > strings.Count(w, "(")) {
			w = w[:len(w)-1]
			continue
		}
		break
	}
	url := w
	switch {
	case hasPrefixFold(w, "http://"), hasPrefixFold(w, "https://"):
	case hasPrefixFold(w, "www."):
		url = "https://" + w
	default:
		return Link{}, false
	}
	if _, ok := KeyOfURL(url); !ok {
		return Link{}, false
	}
	return Link{Start: unit, Length: utf16LenOf(w), URL: url}, true
}

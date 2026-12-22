package web

import (
	_ "embed"
	"html"
	"html/template"
	"net/http"
	"regexp"
	"strconv"
	"strings"
)

// The privacy policy and the terms of use (docs/app-store-readiness.md): the
// App Store's privacy policy URL, the terms the app links before sign-in
// (guideline 1.2), and the rules moderation §3 cites. The texts are copies
// of docs/privacy.md and docs/terms.md, kept equal by TestLegalCopies, and
// rendered once at start from a small Markdown subset (renderDoc).
//
// Spanish has a courtesy translation (owner, 2026-12-10): privacy.es.md and
// terms.es.md, served for `?lang=es`, each saying at its top that the
// English governs. The app asks for it when it runs in Spanish; a server
// without it ignores the query and serves the English. legal-es.sha256
// records the English each translation follows: scripts/l10n.py lint fails
// when an English page changes and its Spanish does not.

//go:embed privacy.md
var privacyText string

//go:embed terms.md
var termsText string

//go:embed privacy.es.md
var privacyTextES string

//go:embed terms.es.md
var termsTextES string

// fillPolicy puts the server's Plain Team processor and its retention in the
// policy's placeholders. The app never names them (owner, 2026-12-10): this
// page, which the consent card links, does. With none configured (a server
// with no Plain Team) it says so in general words, never a bare "{".
func fillPolicy(text, processor string, days int) string {
	if processor == "" {
		processor = "the AI provider Plain Team uses"
	}
	n := "a few"
	if days > 0 {
		n = strconv.Itoa(days)
	}
	return strings.NewReplacer("{PROVIDER}", processor, "{N}", n).Replace(text)
}

// fillPolicyES is fillPolicy for the Spanish page, its general words in Spanish.
func fillPolicyES(text, processor string, days int) string {
	if processor == "" {
		processor = "el servicio de IA que usa Plain Team"
	}
	n := "unos pocos"
	if days > 0 {
		n = strconv.Itoa(days)
	}
	return strings.NewReplacer("{PROVIDER}", processor, "{N}", n).Replace(text)
}

const (
	routePrivacy = "/privacy"
	routeTerms   = "/terms"
)

// docStyle is the documents' look: the pages' paper and ink, left-aligned
// text at a reading width, links as links.
const docStyle = `html{background:#FFF6E6;color:#121552;font:17px/1.5 ui-serif,"New York",Georgia,serif}` +
	`main{max-width:38rem;margin:3rem auto;padding:0 1.25rem}` +
	`h1{font-size:2rem;margin:0 0 1rem}h2{font-size:1.25rem;margin:2rem 0 .5rem}` +
	`p,li{margin:.75rem 0}ul,ol{padding-left:1.25rem}` +
	`code{font:15px ui-monospace,Menlo,monospace}` +
	`a{color:#2973FF}`

var docTemplate = template.Must(template.New("doc").Parse(`<!doctype html>
<html lang="{{.Lang}}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Plain: {{.Title}}</title>
<meta name="description" content="{{.Description}}">
<link rel="apple-touch-icon" href="/get.png">
<style>{{.Style}}</style>
</head>
<body><main>{{.Body}}</main></body>
</html>
`))

type docData struct {
	Lang        string
	Title       string
	Description string
	Style       template.CSS
	Body        template.HTML // renderDoc's output: every text run is escaped there
}

func renderDocPage(lang, title, description, markdown string) []byte {
	var b strings.Builder
	data := docData{Lang: lang, Title: title, Description: description, Style: template.CSS(docStyle), Body: template.HTML(renderDoc(markdown))}
	if err := docTemplate.Execute(&b, data); err != nil {
		panic(err) // constants only: a failure is a programming error
	}
	return []byte(b.String())
}

var orderedItem = regexp.MustCompile(`^\d+\. `)

// renderDoc turns the documents' Markdown subset into HTML: "# " and "## "
// headings, paragraphs, "- " and "1. " list items (a line that does not
// start a block continues the one before), and the inline forms of
// renderInline. Anything else is text, escaped.
func renderDoc(src string) string {
	var out strings.Builder
	list := ""         // "ul", "ol" or "" while no list is open
	var block []string // the open paragraph's or item's lines
	kind := ""         // "p" or "li"
	flush := func() {
		if len(block) > 0 {
			out.WriteString("<" + kind + ">" + renderInline(strings.Join(block, " ")) + "</" + kind + ">\n")
		}
		block, kind = nil, ""
	}
	closeList := func() {
		if list != "" {
			out.WriteString("</" + list + ">\n")
			list = ""
		}
	}
	openList := func(l string) {
		if list != l {
			closeList()
			out.WriteString("<" + l + ">\n")
			list = l
		}
	}
	for _, raw := range strings.Split(strings.ReplaceAll(src, "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(raw)
		switch {
		case line == "":
			flush()
			closeList()
		case strings.HasPrefix(line, "# "), strings.HasPrefix(line, "## "):
			flush()
			closeList()
			tag := "h1"
			if strings.HasPrefix(line, "## ") {
				tag = "h2"
			}
			out.WriteString("<" + tag + ">" + renderInline(strings.TrimLeft(line, "# ")) + "</" + tag + ">\n")
		case strings.HasPrefix(line, "- "):
			flush()
			openList("ul")
			block, kind = []string{line[2:]}, "li"
		case orderedItem.MatchString(line):
			flush()
			openList("ol")
			block, kind = []string{orderedItem.ReplaceAllString(line, "")}, "li"
		default:
			if kind == "" {
				closeList()
				kind = "p"
			}
			block = append(block, line)
		}
	}
	flush()
	closeList()
	return out.String()
}

var (
	codeSpan = regexp.MustCompile("`([^`]+)`")
	strong   = regexp.MustCompile(`\*\*([^*]+)\*\*`)
	bareLink = regexp.MustCompile(`https://[A-Za-z0-9./?=_%:~#&;+-]+[A-Za-z0-9/=_~#-]`)
)

// renderInline escapes a text run, then marks `code`, **bold** and bare
// https links (the only links the documents use). An escaped run holds no
// "<", so the inserted tags are the only markup.
func renderInline(s string) string {
	s = html.EscapeString(s)
	// Code first, set aside so its text is never read as bold or a link.
	var codes []string
	s = codeSpan.ReplaceAllStringFunc(s, func(m string) string {
		codes = append(codes, "<code>"+m[1:len(m)-1]+"</code>")
		return "\x00" + string(rune('A'+len(codes)-1)) + "\x00"
	})
	s = strong.ReplaceAllString(s, "<strong>$1</strong>")
	s = bareLink.ReplaceAllStringFunc(s, func(u string) string {
		return `<a href="` + u + `">` + u + `</a>`
	})
	for i, c := range codes {
		s = strings.Replace(s, "\x00"+string(rune('A'+i))+"\x00", c, 1)
	}
	return s
}

// pickLanguage is a legal page's Spanish for `?lang=es` and its English for
// anything else: the URL names the language, so a cache keeps both apart. The
// response says which one it is (Content-Language), as the page's <html lang> does.
func pickLanguage(w http.ResponseWriter, r *http.Request, en, es []byte) []byte {
	if r.URL.Query().Get("lang") == "es" {
		w.Header().Set("Content-Language", "es")
		return es
	}
	w.Header().Set("Content-Language", "en")
	return en
}

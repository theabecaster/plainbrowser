package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"image"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/text/unicode/norm"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// A card the way the app's CardBuilder makes one (Messages/CardBuilder.swift,
// BrowserCore/Proofs/PostCard.swift): YouTube and X from their keyless
// oEmbed, Instagram and TikTok from the page's Open Graph read as a logged-out
// phone; then the picture, made a JPEG of at most 1,080 px and sent as an
// encrypted card_image attachment. What the fetch cannot give falls back to
// the post's pinned values, so a card always has its author and title.

const (
	cardUA         = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
	cardTimeout    = 8 * time.Second // LinkFetchRules.totalSeconds, with room for the upload after
	cardPageBytes  = 512 * 1024      // the head is in the first half megabyte
	cardImageBytes = 8 * 1024 * 1024 // LinkFetchRules.imageBytes
	cardPixels     = 1080            // LinkFetchRules.cardPixels
	cardMaxPixels  = 60_000_000      // LinkFetchRules.maxDeclaredPixels
	thumbPixels    = 32              // FixedChoices.messagesCardThumbPixels
	thumbMaxBytes  = 2048            // protocol §9, the ref's `thumb`
)

// BuiltCard is a card's body members (protocol §9) and its picture.
type BuiltCard struct {
	Members map[string]any
	JPEG    []byte // nil: the card goes without a picture
	W, H    int
}

var cardHTTP = &http.Client{
	Timeout: cardTimeout,
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 || req.URL.Scheme != "https" {
			return errors.New("redirect refused")
		}
		return nil
	},
}

// buildCard reads p's card now. It never fails: with nothing read, the
// pinned values make the card.
func buildCard(ctx context.Context, p Post, logf func(string, ...any)) BuiltCard {
	ctx, cancel := context.WithTimeout(ctx, cardTimeout)
	defer cancel()
	m := map[string]any{"url": p.URL}
	var imageURL string
	var read error
	switch platformOf(p.URL) {
	case "youtube":
		var o oEmbed
		if read = getJSON(ctx, "https://www.youtube.com/oembed?format=json&url="+url.QueryEscape(p.URL), &o); read == nil {
			put(m, "author", o.AuthorName, 80)
			put(m, "title", o.Title, 200)
			imageURL = o.ThumbnailURL
		}
		m["video"] = true
	case "x":
		var o oEmbed
		if read = getJSON(ctx, "https://publish.x.com/oembed?omit_script=1&dnt=true&url="+url.QueryEscape(p.URL), &o); read == nil {
			put(m, "author", o.AuthorName, 80)
			put(m, "caption", postText(o.HTML), 400)
		}
	default: // instagram, tiktok
		var tags map[string]string
		if tags, read = openGraph(ctx, p.URL); read == nil {
			applyOpenGraph(m, tags, platformOf(p.URL))
			imageURL = html.UnescapeString(first(tags, "og:image", "twitter:image"))
		}
	}
	if read != nil {
		logf("card %s: %v (pinned values)", p.URL, read)
	}
	// The pinned values fill what the fetch did not give.
	if _, ok := m["author"]; !ok {
		put(m, "author", p.Author, 80)
	}
	if _, ok := m["title"]; !ok {
		if _, has := m["caption"]; !has {
			put(m, "title", p.Title, 200)
		}
	}
	put(m, "handle", p.Handle, 100)
	if p.Video {
		m["video"] = true
	}
	if _, ok := m["duration_ms"]; !ok && p.Seconds > 0 {
		m["duration_ms"] = p.Seconds * 1000
	}
	out := BuiltCard{Members: m}
	if imageURL != "" && strings.HasPrefix(imageURL, "https://") {
		jpg, w, h, err := cardPicture(ctx, imageURL)
		if err != nil {
			logf("card %s: picture: %v", p.URL, err)
		} else {
			out.JPEG, out.W, out.H = jpg, w, h
		}
	}
	return out
}

func platformOf(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return ""
	}
	host := strings.TrimPrefix(strings.TrimPrefix(strings.ToLower(u.Host), "www."), "m.")
	switch host {
	case "youtube.com", "youtu.be", "music.youtube.com":
		return "youtube"
	case "x.com", "twitter.com":
		return "x"
	case "instagram.com":
		return "instagram"
	case "tiktok.com":
		return "tiktok"
	}
	return ""
}

type oEmbed struct {
	Title        string `json:"title"`
	AuthorName   string `json:"author_name"`
	ThumbnailURL string `json:"thumbnail_url"`
	HTML         string `json:"html"`
}

func get(ctx context.Context, u string, limit int64) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", cardUA)
	req.Header.Set("Accept-Language", "en")
	res, err := cardHTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	if res.StatusCode/100 != 2 {
		return nil, fmt.Errorf("HTTP %d", res.StatusCode)
	}
	return io.ReadAll(io.LimitReader(res.Body, limit))
}

func getJSON(ctx context.Context, u string, out any) error {
	b, err := get(ctx, u, 512*1024)
	if err != nil {
		return err
	}
	return json.Unmarshal(b, out)
}

var (
	metaTag  = regexp.MustCompile(`(?is)<meta\s[^>]*>`)
	attrRe   = regexp.MustCompile(`(?is)\s([a-z:_-]+)\s*=\s*("([^"]*)"|'([^']*)'|([^\s"'>/]+))`)
	titleTag = regexp.MustCompile(`(?is)<title[^>]*>(.*?)</title>`)
	pTag     = regexp.MustCompile(`(?is)<p[^>]*>(.*?)</p>`)
	anyTag   = regexp.MustCompile(`(?s)<[^>]*>`)
	spaces   = regexp.MustCompile(`\s+`)
)

// openGraph reads the head's meta values, first one wins, and the title.
func openGraph(ctx context.Context, u string) (map[string]string, error) {
	b, err := get(ctx, u, cardPageBytes)
	if err != nil {
		return nil, err
	}
	head := string(b)
	if i := strings.Index(strings.ToLower(head), "</head>"); i >= 0 {
		head = head[:i]
	}
	tags := map[string]string{}
	for _, tag := range metaTag.FindAllString(head, -1) {
		attrs := map[string]string{}
		for _, a := range attrRe.FindAllStringSubmatch(tag, -1) {
			attrs[strings.ToLower(a[1])] = a[3] + a[4] + a[5]
		}
		key := attrs["property"]
		if key == "" {
			key = attrs["name"]
		}
		if key = strings.ToLower(key); key != "" && attrs["content"] != "" {
			if _, seen := tags[key]; !seen {
				tags[key] = attrs["content"]
			}
		}
	}
	if t := titleTag.FindStringSubmatch(head); t != nil {
		tags["title"] = t[1]
	}
	if len(tags) == 0 {
		return nil, errors.New("no Open Graph")
	}
	return tags, nil
}

// applyOpenGraph is PostCard.apply(openGraph:link:).
func applyOpenGraph(m map[string]any, tags map[string]string, platform string) {
	title := html.UnescapeString(first(tags, "og:title", "twitter:title", "title"))
	description := html.UnescapeString(first(tags, "og:description", "twitter:description", "description"))
	if platform == "instagram" && title != "" {
		if i := strings.Index(title, " on Instagram"); i >= 0 {
			put(m, "author", title[:i], 80)
			rest := strings.TrimLeft(title[i+len(" on Instagram"):], ": ")
			put(m, "caption", strings.Trim(rest, "\"“”"), 400)
		} else {
			put(m, "title", title, 200)
		}
		if _, ok := m["caption"]; !ok {
			put(m, "caption", description, 400)
		}
	} else {
		put(m, "title", title, 200)
		put(m, "caption", description, 400)
	}
	if strings.Contains(strings.ToLower(tags["og:type"]), "video") || tags["og:video"] != "" || tags["og:video:url"] != "" {
		m["video"] = true
	}
	if s, err := strconv.Atoi(first(tags, "og:video:duration", "video:duration")); err == nil && s > 0 {
		m["duration_ms"] = s * 1000
	}
}

// postText is OEmbed.postText: the first <p>'s text.
func postText(h string) string {
	p := pTag.FindStringSubmatch(h)
	if p == nil {
		return ""
	}
	return html.UnescapeString(anyTag.ReplaceAllString(p[1], ""))
}

func first(tags map[string]string, keys ...string) string {
	for _, k := range keys {
		if v := tags[k]; v != "" {
			return v
		}
	}
	return ""
}

// put is CardText.clean: NFC (protocol §9), controls and bidi overrides
// out, whitespace collapsed, cut to limit characters; nothing when empty.
func put(m map[string]any, key, v string, limit int) {
	v = strings.Map(func(r rune) rune {
		if (r < 0x20 && r != '\n') || (r >= 0x7f && r < 0xa0) || r == 0x061c || r == 0x200e || r == 0x200f ||
			(r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069) {
			return -1
		}
		return r
	}, v)
	v = strings.TrimSpace(spaces.ReplaceAllString(norm.NFC.String(v), " "))
	if v == "" {
		return
	}
	if r := []rune(v); len(r) > limit {
		v = norm.NFC.String(strings.TrimSpace(string(r[:limit-1])) + "…")
	}
	m[key] = v
}

// cardPicture fetches the picture and makes it a JPEG of at most cardPixels
// on its long side (quality 80, as CardBuilder.thumbnail).
func cardPicture(ctx context.Context, u string) ([]byte, int, int, error) {
	b, err := get(ctx, u, cardImageBytes)
	if err != nil {
		return nil, 0, 0, err
	}
	cfg, _, err := image.DecodeConfig(strings.NewReader(string(b)))
	if err != nil {
		return nil, 0, 0, err
	}
	if cfg.Width <= 0 || cfg.Height <= 0 || cfg.Width*cfg.Height > cardMaxPixels {
		return nil, 0, 0, errors.New("picture size refused")
	}
	img, _, err := image.Decode(strings.NewReader(string(b)))
	if err != nil {
		return nil, 0, 0, err
	}
	img = fit(img, cardPixels)
	jpg, err := encodeJPEG(img, 80)
	if err != nil {
		return nil, 0, 0, err
	}
	return jpg, img.Bounds().Dx(), img.Bounds().Dy(), nil
}

// thumbOf is the ref's inline stand-in: at most thumbPixels, at most
// thumbMaxBytes; nil when it does not fit.
func thumbOf(jpg []byte) []byte {
	img, err := jpeg.Decode(strings.NewReader(string(jpg)))
	if err != nil {
		return nil
	}
	t, err := encodeJPEG(fit(img, thumbPixels), 50)
	if err != nil || len(t) > thumbMaxBytes {
		return nil
	}
	return t
}

func encodeJPEG(img image.Image, quality int) ([]byte, error) {
	var w strings.Builder
	if err := jpeg.Encode(&w, img, &jpeg.Options{Quality: quality}); err != nil {
		return nil, err
	}
	return []byte(w.String()), nil
}

// fit scales img down (an area average) so its long side is at most max.
func fit(img image.Image, max int) image.Image {
	b := img.Bounds()
	w, h := b.Dx(), b.Dy()
	if w <= max && h <= max {
		return img
	}
	nw, nh := max, max*h/w
	if h > w {
		nw, nh = max*w/h, max
	}
	nw, nh = maxInt(nw, 1), maxInt(nh, 1)
	out := image.NewRGBA(image.Rect(0, 0, nw, nh))
	for y := 0; y < nh; y++ {
		y0, y1 := b.Min.Y+y*h/nh, b.Min.Y+maxInt((y+1)*h/nh, y*h/nh+1)
		for x := 0; x < nw; x++ {
			x0, x1 := b.Min.X+x*w/nw, b.Min.X+maxInt((x+1)*w/nw, x*w/nw+1)
			var r, g, bl, n uint64
			for sy := y0; sy < y1; sy++ {
				for sx := x0; sx < x1; sx++ {
					cr, cg, cb, _ := img.At(sx, sy).RGBA()
					r, g, bl, n = r+uint64(cr), g+uint64(cg), bl+uint64(cb), n+1
				}
			}
			i := out.PixOffset(x, y)
			out.Pix[i], out.Pix[i+1], out.Pix[i+2], out.Pix[i+3] = uint8(r/n>>8), uint8(g/n>>8), uint8(bl/n>>8), 0xff
		}
	}
	return out
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}

// uploadCardImage seals and uploads a card's picture for conv and answers
// the body's `image` attachment ref (protocol §9).
func (f *Friend) uploadCardImage(ctx context.Context, conv proto.ID, c BuiltCard) (map[string]any, error) {
	key := make([]byte, 32)
	rand.Read(key)
	sealed, err := proto.SealAttachment(c.JPEG, key)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(sealed)
	r, err := f.c.ReserveAttachment(ctx, conv, len(sealed), sum[:], "card_image")
	if err != nil {
		return nil, fmt.Errorf("reserve: %w", err)
	}
	if err := f.c.Upload(ctx, r, sealed); err != nil {
		return nil, err
	}
	var expires int64
	for attempt := 0; ; attempt++ {
		expires, err = f.c.FinalizeAttachment(ctx, r.AttachmentID)
		if err == nil || attempt == 3 || !api.Transient(err) && api.Code(err) != "not_uploaded" {
			break
		}
		sleep(ctx, time.Second)
	}
	if err != nil {
		return nil, fmt.Errorf("finalize: %w", err)
	}
	ref := map[string]any{
		"id": r.AttachmentID, "key": proto.B64url.EncodeToString(key), "sha256": proto.B64url.EncodeToString(sum[:]),
		"size": len(sealed), "type": "image/jpeg", "w": c.W, "h": c.H, "expires_at": expires,
	}
	if t := thumbOf(c.JPEG); t != nil {
		ref["thumb"] = base64.StdEncoding.EncodeToString(t)
	}
	return ref, nil
}

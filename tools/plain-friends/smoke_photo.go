package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"time"

	"plainbrowser.com/plain-friends/api"
	"plainbrowser.com/plain-friends/proto"
)

// photo gives the smoke account a profile photo in its DM, as the app sends
// one (protocol §9 `profile` with `avatar`): a made-up portrait, 320 px, so
// the phone's chat and countdown card show a picture of the sender
// (countdown-card-person's real-path proof).
func (s *smoke) photo(ctx context.Context) int {
	f := s.f
	pic := smokePortrait(320)
	key := make([]byte, 32)
	rand.Read(key)
	sealed, err := proto.SealAttachment(pic, key)
	if err != nil {
		return s.fail(err)
	}
	sum := sha256.Sum256(sealed)
	r, err := f.c.ReserveAttachment(ctx, s.dm, len(sealed), sum[:], "image")
	if err != nil {
		return s.fail(fmt.Errorf("reserve: %w", err))
	}
	if err := f.c.Upload(ctx, r, sealed); err != nil {
		return s.fail(err)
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
		return s.fail(fmt.Errorf("finalize: %w", err))
	}
	ref := map[string]any{
		"id": r.AttachmentID, "key": proto.B64url.EncodeToString(key), "sha256": proto.B64url.EncodeToString(sum[:]),
		"size": len(sealed), "type": "image/jpeg", "w": 320, "h": 320, "expires_at": expires,
	}
	name := persona(f.st.Name).Display
	if f.display != "" {
		name = f.display
	}
	if name == "" {
		name = title(f.st.Name)
	}
	body := mustJSON(map[string]any{"t": "profile", "name": name, "avatar": ref})
	client, seq, err := f.send(ctx, Send{Conv: s.dm, Body: body, Class: proto.ClassControl, SelfCopy: true})
	if err != nil {
		return s.fail(err)
	}
	s.sent(client, seq, nil)
	return 0
}

// smokePortrait draws a head and shoulders on a wash (no real face), as the
// app's fixture photos do.
func smokePortrait(side int) []byte {
	img := image.NewRGBA(image.Rect(0, 0, side, side))
	bg, fg := color.RGBA{0x2B, 0x6C, 0xB0, 0xFF}, color.RGBA{0xF4, 0xC9, 0x9B, 0xFF}
	cx, cy := side/2, side*2/5
	for y := 0; y < side; y++ {
		for x := 0; x < side; x++ {
			c := bg
			dx, dy := x-cx, y-cy
			if dx*dx+dy*dy < (side/5)*(side/5) {
				c = fg
			}
			sx, sy := x-cx, y-side
			if sx*sx+sy*sy < (side*2/5)*(side*2/5) {
				c = color.RGBA{0xE8, 0x6A, 0x4F, 0xFF}
			}
			img.Set(x, y, c)
		}
	}
	var b bytes.Buffer
	jpeg.Encode(&b, img, &jpeg.Options{Quality: 80})
	return b.Bytes()
}

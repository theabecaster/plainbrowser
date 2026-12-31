package api

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"time"

	"plainbrowser.com/plain-friends/proto"
)

// ReservedParts is the answer to a reserve with "resumable" (messages-api §9 "Parts").
type ReservedParts struct {
	AttachmentID proto.ID `json:"attachment_id"`
	ExpiresAt    int64    `json:"expires_at"`
	Parts        *struct {
		Unit int64 `json:"unit"`
		Max  int64 `json:"max"`
	} `json:"parts"`
}

// ReserveParts is POST /v1/attachments for an upload in parts.
func (c *Client) ReserveParts(ctx context.Context, conv proto.ID, size int, sha256 []byte, kind string) (*ReservedParts, error) {
	var out ReservedParts
	err := c.do(ctx, "POST", "/v1/attachments", map[string]any{
		"conversation_id": conv, "size": size, "sha256": base64.StdEncoding.EncodeToString(sha256), "kind": kind, "resumable": true,
	}, &out, true)
	return &out, err
}

// PartAnswer is the answer to one part.
type PartAnswer struct {
	ReceivedBytes int64 `json:"received_bytes"`
	Complete      bool  `json:"complete"`
}

// PutPart is PUT /v1/attachments/{id}/parts. rng is the Content-Range, "" for none.
func (c *Client) PutPart(ctx context.Context, id proto.ID, rng string, body io.Reader, length int64) (*PartAnswer, error) {
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "PUT", c.Base+"/v1/attachments/"+id.String()+"/parts", body)
	if err != nil {
		return nil, err
	}
	req.ContentLength = length
	req.Header.Set("Plain-Client", "ios/1/1")
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("Authorization", "Bearer "+c.Token)
	if rng != "" {
		req.Header.Set("Content-Range", rng)
	}
	hc := c.HTTP
	if hc == nil {
		hc = http.DefaultClient
	}
	c.Requests.Add(1)
	res, err := hc.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if err != nil {
		return nil, transportError{err}
	}
	if res.StatusCode != http.StatusOK {
		return nil, answerError(res, raw)
	}
	var out PartAnswer
	return &out, json.Unmarshal(raw, &out)
}

// PartRange is the Content-Range of the bytes [from, to) of size.
func PartRange(from, to, size int64) string { return fmt.Sprintf("bytes %d-%d/%d", from, to-1, size) }

// PartsHeld is GET /v1/attachments/{id}/parts: what arrived, as [first byte, end).
type PartsHeld struct {
	Received [][2]int64 `json:"received"`
	Complete bool       `json:"complete"`
	Final    bool       `json:"final"`
}

func (c *Client) Parts(ctx context.Context, id proto.ID) (*PartsHeld, error) {
	var out PartsHeld
	err := c.do(ctx, "GET", "/v1/attachments/"+id.String()+"/parts", nil, &out, false)
	return &out, err
}

// GiveUp is DELETE /v1/attachments/{id}.
func (c *Client) GiveUp(ctx context.Context, id proto.ID) error {
	return c.do(ctx, "DELETE", "/v1/attachments/"+id.String(), nil, nil, false)
}

// DownloadURL is GET /v1/attachments/{id}: a signed address, never to be printed.
func (c *Client) DownloadURL(ctx context.Context, id proto.ID) (string, error) {
	var out struct {
		URL string `json:"url"`
	}
	err := c.do(ctx, "GET", "/v1/attachments/"+id.String(), nil, &out, false)
	return out.URL, err
}

// Package bucket is the object store behind an interface: the deletion
// list (operations 6) and, later, attachments. Tests use the in-memory
// fake; nothing in tests talks to a real bucket.
package bucket

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"maps"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

// ErrNotFound is returned for a missing object.
var ErrNotFound = errors.New("bucket: object not found")

// Object is one listed object.
type Object struct {
	Key          string
	Size         int64
	LastModified time.Time
}

// Info describes one stored object.
type Info struct {
	Size int64
	// SHA256 is the object's SHA-256 (32 bytes) as the store reports it;
	// nil when the store has none.
	SHA256       []byte
	LastModified time.Time
}

// Store is what the server needs from the bucket. A call counts only when
// it returns nil (a 2xx answer); every call is idempotent.
type Store interface {
	Put(ctx context.Context, key string, body []byte) error
	// PutStream stores the size bytes of body, which have this SHA-256,
	// without holding them. A body that errors, ends early or has another
	// hash stores nothing. Only ctx bounds its time.
	PutStream(ctx context.Context, key string, size int64, sha256 []byte, body io.Reader) error
	Get(ctx context.Context, key string) ([]byte, error)
	Delete(ctx context.Context, key string) error
	// List returns every object under prefix, with LastModified.
	List(ctx context.Context, prefix string) ([]Object, error)
	// ListPages hands the objects under prefix to page a bounded number at a
	// time, in key order, and stops at its first error. page may delete them.
	ListPages(ctx context.Context, prefix string, page func([]Object) error) error
	// Head returns the object's Info, or ErrNotFound.
	Head(ctx context.Context, key string) (Info, error)
	// Copy copies src to dst inside the bucket, overwriting dst.
	// ErrNotFound when src is missing.
	Copy(ctx context.Context, src, dst string) error
	// PresignPut returns a URL that accepts a PUT of a body with exactly
	// this length and SHA-256, valid for expires, and the headers the
	// client must send with it: exactly "Content-Length" (decimal) and
	// "x-amz-checksum-sha256" (standard base64 of the 32 bytes).
	PresignPut(key string, size int64, sha256 []byte, expires time.Duration) (url string, headers map[string]string, err error)
	// PresignGet returns a URL that reads the object, valid for expires.
	PresignGet(key string, expires time.Duration) (url string, err error)
}

// Presigned URLs live between these bounds (the SigV4 query form allows at
// most seven days).
const (
	minPresign = time.Second
	maxPresign = 7 * 24 * time.Hour
)

var (
	_ Store = (*Memory)(nil)
	_ Store = (*S3)(nil)
)

// Memory is an in-memory Store for tests and local runs.
type Memory struct {
	mu      sync.Mutex
	objects map[string]memObject
	now     func() time.Time
	// Fail, when set, is consulted before every call: a non-nil error is
	// returned and nothing changes. FailAfter makes the change and then
	// reports an error (a write that landed without an answer).
	Fail      func(op, key string) error
	FailAfter func(op, key string) error
	// Calls records every call as "op key", in order. Copy records
	// "copy src dst".
	Calls []string

	// uploads holds the reservations PresignPut made, by URL.
	uploads map[string]memUpload
	seq     int
}

type memUpload struct {
	key     string
	size    int64
	sum     []byte
	expires time.Time
	headers map[string]string
}

type memObject struct {
	body []byte
	at   time.Time
}

// NewMemory returns an empty store whose LastModified comes from now.
func NewMemory(now func() time.Time) *Memory {
	if now == nil {
		now = time.Now
	}
	return &Memory{objects: map[string]memObject{}, now: now, uploads: map[string]memUpload{}}
}

func (m *Memory) begin(op, key string) error {
	m.Calls = append(m.Calls, op+" "+key)
	if m.Fail != nil {
		return m.Fail(op, key)
	}
	return nil
}

func (m *Memory) end(op, key string) error {
	if m.FailAfter != nil {
		return m.FailAfter(op, key)
	}
	return nil
}

// Put stores body under key.
func (m *Memory) Put(ctx context.Context, key string, body []byte) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("put", key); err != nil {
		return err
	}
	m.objects[key] = memObject{body: append([]byte(nil), body...), at: m.now()}
	return m.end("put", key)
}

// PutStream reads body to its end, then stores it. The hooks see the op
// "put_stream" once the body is read.
func (m *Memory) PutStream(ctx context.Context, key string, size int64, sum []byte, body io.Reader) error {
	if err := checkPutStream(key, size, sum); err != nil {
		return err
	}
	data, err := io.ReadAll(io.LimitReader(body, size+1))
	if err != nil {
		return err
	}
	got := sha256.Sum256(data)
	if int64(len(data)) != size || !bytes.Equal(got[:], sum) {
		return errors.New("bucket: put stream: the body is not the announced one")
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("put_stream", key); err != nil {
		return err
	}
	m.objects[key] = memObject{body: data, at: m.now()}
	return m.end("put_stream", key)
}

// Get returns the object's body.
func (m *Memory) Get(ctx context.Context, key string) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("get", key); err != nil {
		return nil, err
	}
	o, ok := m.objects[key]
	if !ok {
		return nil, ErrNotFound
	}
	return append([]byte(nil), o.body...), nil
}

// Delete removes key. A missing key is not an error.
func (m *Memory) Delete(ctx context.Context, key string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("delete", key); err != nil {
		return err
	}
	delete(m.objects, key)
	return m.end("delete", key)
}

// List returns the objects under prefix, sorted by key.
func (m *Memory) List(ctx context.Context, prefix string) ([]Object, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("list", prefix); err != nil {
		return nil, err
	}
	var out []Object
	for k, o := range m.objects {
		if strings.HasPrefix(k, prefix) {
			out = append(out, Object{Key: k, Size: int64(len(o.body)), LastModified: o.at})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

// memPage is how many objects a page of Memory's ListPages has at most, as S3's.
const memPage = 1000

// ListPages lists page by page. The hooks see the op "list_page" for each.
func (m *Memory) ListPages(ctx context.Context, prefix string, page func([]Object) error) error {
	after := ""
	for {
		out, err := m.listPage(ctx, prefix, after)
		if err != nil || len(out) == 0 {
			return err
		}
		if err := page(out); err != nil {
			return err
		}
		if len(out) < memPage {
			return nil
		}
		after = out[len(out)-1].Key
	}
}

func (m *Memory) listPage(ctx context.Context, prefix, after string) ([]Object, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("list_page", prefix); err != nil {
		return nil, err
	}
	var out []Object
	for k, o := range m.objects {
		if strings.HasPrefix(k, prefix) && k > after {
			out = append(out, Object{Key: k, Size: int64(len(o.body)), LastModified: o.at})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out[:min(len(out), memPage)], m.end("list_page", prefix)
}

// Has reports whether key exists (tests).
func (m *Memory) Has(key string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	_, ok := m.objects[key]
	return ok
}

// CallLog returns a copy of the recorded calls (tests).
func (m *Memory) CallLog() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string(nil), m.Calls...)
}

// Head returns the object's size, SHA-256 and LastModified.
func (m *Memory) Head(ctx context.Context, key string) (Info, error) {
	if err := ctx.Err(); err != nil {
		return Info{}, err
	}
	if err := validateKey(key); err != nil {
		return Info{}, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("head", key); err != nil {
		return Info{}, err
	}
	o, ok := m.objects[key]
	if !ok {
		return Info{}, ErrNotFound
	}
	sum := sha256.Sum256(o.body)
	info := Info{Size: int64(len(o.body)), SHA256: sum[:], LastModified: o.at}
	if err := m.end("head", key); err != nil {
		return Info{}, err
	}
	return info, nil
}

// Copy copies src to dst, overwriting dst. The hooks see the key as
// "src dst".
func (m *Memory) Copy(ctx context.Context, src, dst string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := validateKey(src); err != nil {
		return err
	}
	if err := validateKey(dst); err != nil {
		return err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	pair := src + " " + dst
	if err := m.begin("copy", pair); err != nil {
		return err
	}
	o, ok := m.objects[src]
	if !ok {
		return ErrNotFound
	}
	m.objects[dst] = memObject{body: append([]byte(nil), o.body...), at: m.now()}
	return m.end("copy", pair)
}

// PresignPut reserves a memory://put/ URL that Upload accepts until it
// expires. Like S3, the URL can be used more than once while it is valid.
func (m *Memory) PresignPut(key string, size int64, sum []byte, expires time.Duration) (string, map[string]string, error) {
	if err := checkPresignPut(key, size, sum, expires); err != nil {
		return "", nil, err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("presign_put", key); err != nil {
		return "", nil, err
	}
	m.seq++
	until := m.now().Add(expires)
	u := fmt.Sprintf("memory://put/%s?expires=%d&n=%d", uriEncode(key, true), until.UnixMilli(), m.seq)
	headers := putHeaders(size, sum)
	m.uploads[u] = memUpload{key: key, size: size, sum: bytes.Clone(sum), expires: until, headers: maps.Clone(headers)}
	if err := m.end("presign_put", key); err != nil {
		return "", nil, err
	}
	return u, headers, nil
}

// PresignGet returns memory://get/<key>?expires=<unix ms>, which Download
// reads.
func (m *Memory) PresignGet(key string, expires time.Duration) (string, error) {
	if err := validateKey(key); err != nil {
		return "", err
	}
	if err := checkExpires(expires); err != nil {
		return "", err
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if err := m.begin("presign_get", key); err != nil {
		return "", err
	}
	u := fmt.Sprintf("memory://get/%s?expires=%d", uriEncode(key, true), m.now().Add(expires).UnixMilli())
	if err := m.end("presign_get", key); err != nil {
		return "", err
	}
	return u, nil
}

// Upload plays the client of a PresignPut URL (tests). It stores nothing
// and returns an error when the URL is unknown or expired, the headers
// differ from the ones PresignPut returned, or the body's length or SHA-256
// differs from the presigned ones.
func (m *Memory) Upload(url string, headers map[string]string, body []byte) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	r, ok := m.uploads[url]
	switch {
	case !ok:
		return errors.New("bucket: memory upload: unknown URL")
	case m.now().After(r.expires):
		return errors.New("bucket: memory upload: URL expired")
	case !maps.Equal(headers, r.headers):
		return errors.New("bucket: memory upload: headers differ from the presigned ones")
	case int64(len(body)) != r.size:
		return errors.New("bucket: memory upload: body length differs")
	}
	sum := sha256.Sum256(body)
	if !bytes.Equal(sum[:], r.sum) {
		return errors.New("bucket: memory upload: body SHA-256 differs")
	}
	m.objects[r.key] = memObject{body: bytes.Clone(body), at: m.now()}
	return nil
}

// Download plays the client of a PresignGet URL (tests): ErrNotFound for a
// missing object, an error for an expired or malformed URL.
func (m *Memory) Download(url string) ([]byte, error) {
	rest, ok := strings.CutPrefix(url, "memory://get/")
	if !ok {
		return nil, errors.New("bucket: memory download: not a memory get URL")
	}
	enc, query, ok := strings.Cut(rest, "?")
	if !ok {
		return nil, errors.New("bucket: memory download: no expiry")
	}
	key, err := uriDecode(enc)
	if err != nil {
		return nil, errors.New("bucket: memory download: bad key")
	}
	ms, ok := strings.CutPrefix(query, "expires=")
	if !ok {
		return nil, errors.New("bucket: memory download: no expiry")
	}
	until, err := strconv.ParseInt(ms, 10, 64)
	if err != nil {
		return nil, errors.New("bucket: memory download: bad expiry")
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.now().UnixMilli() > until {
		return nil, errors.New("bucket: memory download: URL expired")
	}
	o, ok := m.objects[key]
	if !ok {
		return nil, ErrNotFound
	}
	return bytes.Clone(o.body), nil
}

// putHeaders are the headers a presigned PUT must carry.
func putHeaders(size int64, sum []byte) map[string]string {
	return map[string]string{
		"Content-Length":        strconv.FormatInt(size, 10),
		"x-amz-checksum-sha256": base64.StdEncoding.EncodeToString(sum),
	}
}

func checkPutStream(key string, size int64, sum []byte) error {
	if err := validateKey(key); err != nil {
		return err
	}
	if size < 1 {
		return errors.New("bucket: put stream: empty body")
	}
	if len(sum) != sha256.Size {
		return errors.New("bucket: put stream: SHA-256 must be 32 bytes")
	}
	return nil
}

func checkPresignPut(key string, size int64, sum []byte, expires time.Duration) error {
	if err := validateKey(key); err != nil {
		return err
	}
	if size < 0 {
		return errors.New("bucket: presign put: negative size")
	}
	if len(sum) != sha256.Size {
		return errors.New("bucket: presign put: SHA-256 must be 32 bytes")
	}
	return checkExpires(expires)
}

func checkExpires(expires time.Duration) error {
	if expires < minPresign || expires > maxPresign {
		return fmt.Errorf("bucket: presign: expiry %v outside %v..%v", expires, minPresign, maxPresign)
	}
	return nil
}

// validateKey refuses keys that are empty, carry NUL/CR/LF, are not UTF-8,
// exceed S3's 1024 bytes, or have an empty, "." or ".." path segment
// (which proxies and some stores normalize away).
func validateKey(key string) error {
	switch {
	case key == "":
		return errors.New("bucket: empty key")
	case len(key) > 1024:
		return errors.New("bucket: key longer than 1024 bytes")
	case strings.ContainsAny(key, "\x00\r\n"):
		return errors.New("bucket: key contains NUL, CR or LF")
	case !utf8.ValidString(key):
		return errors.New("bucket: key is not UTF-8")
	}
	for seg := range strings.SplitSeq(key, "/") {
		if seg == "" || seg == "." || seg == ".." {
			return errors.New("bucket: key has an empty, \".\" or \"..\" segment")
		}
	}
	return nil
}

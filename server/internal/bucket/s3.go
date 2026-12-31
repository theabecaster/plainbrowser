package bucket

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// S3Config configures an S3-compatible bucket client.
type S3Config struct {
	Endpoint  string // e.g. https://storage.example.com (scheme required; https, or http for tests)
	Region    string // e.g. "auto" or "us-east-1"
	Bucket    string
	AccessKey string
	SecretKey string
	PathStyle bool             // true: <endpoint>/<bucket>/<key>; false: <bucket>.<endpoint host>/<key>
	HTTP      *http.Client     // nil: a client with a 30 s timeout
	Now       func() time.Time // nil: time.Now
}

// S3 is a Store backed by an S3-compatible bucket. Requests are signed with
// AWS Signature Version 4.
type S3 struct {
	scheme    string
	host      string // endpoint host[:port]
	bucket    string
	pathStyle bool
	sign      signer
	http      *http.Client
	stream    *http.Client // http without its timeout, for PutStream
	now       func() time.Time
}

// Limits on what the client reads.
const (
	maxGetBody   = 64 << 20 // Get is for small JSON objects
	idleConns    = 128      // the reads an assembly makes at once (devices.assembleReads)
	maxListBody  = 16 << 20 // one ListObjectsV2 page
	maxErrorBody = 64 << 10 // an S3 error document
	maxCopyBody  = 1 << 20  // a CopyObjectResult or Error document
)

// S3Error is a non-2xx (or 200 with an <Error> body) answer. It never
// carries the request's signature, the secret or an object body.
type S3Error struct {
	Op     string // put, get, delete, list, head, copy
	Key    string
	Status int
	Code   string // the S3 error Code, "" when the body had none
}

func (e *S3Error) Error() string {
	msg := fmt.Sprintf("bucket: s3 %s %q: HTTP %d", e.Op, e.Key, e.Status)
	if e.Code != "" {
		msg += " " + e.Code
	}
	return msg
}

// NewS3 validates cfg and returns the client.
func NewS3(cfg S3Config) (*S3, error) {
	u, err := url.Parse(cfg.Endpoint)
	if err != nil {
		return nil, errors.New("bucket: s3 endpoint is not a URL")
	}
	switch {
	case u.Scheme != "https" && u.Scheme != "http":
		return nil, errors.New("bucket: s3 endpoint needs an https or http scheme")
	case u.Host == "" || u.Hostname() == "":
		return nil, errors.New("bucket: s3 endpoint has no host")
	case u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/"):
		return nil, errors.New("bucket: s3 endpoint must be scheme://host[:port] only")
	case cfg.Region == "" || strings.ContainsAny(cfg.Region, "/ \t\r\n"):
		return nil, errors.New("bucket: s3 region is missing or invalid")
	case cfg.AccessKey == "" || strings.ContainsAny(cfg.AccessKey, "/ \t\r\n"):
		return nil, errors.New("bucket: s3 access key is missing or invalid")
	case cfg.SecretKey == "":
		return nil, errors.New("bucket: s3 secret key is missing")
	case !validBucket(cfg.Bucket):
		return nil, errors.New("bucket: s3 bucket name must be 3-63 of a-z 0-9 . -")
	}
	// The default keeps 2 idle connections to a host: of many reads at once,
	// nearly each would then open its own.
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.MaxIdleConns, tr.MaxIdleConnsPerHost = idleConns, idleConns
	client := &http.Client{Transport: tr, Timeout: 30 * time.Second}
	if cfg.HTTP != nil {
		c := *cfg.HTTP
		client = &c
	}
	// A redirect would resend a request signed for another URL; surface it.
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	stream := *client
	stream.Timeout = 0
	now := cfg.Now
	if now == nil {
		now = time.Now
	}
	return &S3{
		scheme:    u.Scheme,
		host:      strings.ToLower(u.Host),
		bucket:    cfg.Bucket,
		pathStyle: cfg.PathStyle,
		sign:      signer{accessKey: cfg.AccessKey, secretKey: cfg.SecretKey, region: cfg.Region, service: "s3"},
		http:      client,
		stream:    &stream,
		now:       now,
	}, nil
}

func validBucket(b string) bool {
	if len(b) < 3 || len(b) > 63 {
		return false
	}
	for i := 0; i < len(b); i++ {
		c := b[i]
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '.' || c == '-') {
			return false
		}
	}
	return b[0] != '.' && b[0] != '-' && b[len(b)-1] != '.' && b[len(b)-1] != '-' && !strings.Contains(b, "..")
}

// target returns the request host and the canonical (encoded) path for key;
// key "" addresses the bucket itself.
func (s *S3) target(key string) (host, path string) {
	enc := uriEncode(key, false)
	if s.pathStyle {
		if key == "" {
			return s.host, "/" + s.bucket
		}
		return s.host, "/" + s.bucket + "/" + enc
	}
	return s.bucket + "." + s.host, "/" + enc
}

// do sends one header-signed request. headers use lowercase names.
func (s *S3) do(ctx context.Context, method, key string, query url.Values, headers map[string]string, body []byte) (*http.Response, error) {
	payload := emptySHA256
	if len(body) > 0 {
		payload = hexSHA256(body)
	}
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := s.request(ctx, method, key, query, headers, payload, rd)
	if err != nil {
		return nil, err
	}
	return s.http.Do(req)
}

// request builds a signed request; payload is the hex SHA-256 of body.
func (s *S3) request(ctx context.Context, method, key string, query url.Values, headers map[string]string, payload string, body io.Reader) (*http.Request, error) {
	host, path := s.target(key)
	now := s.now()
	h := map[string]string{
		"host":                 host,
		"x-amz-date":           now.UTC().Format(amzDateFormat),
		"x-amz-content-sha256": payload,
	}
	for k, v := range headers {
		h[k] = v
	}
	rawQuery := canonicalQuery(query)
	auth := s.sign.authorization(method, path, query, h, payload, now)
	u := &url.URL{Scheme: s.scheme, Host: host, RawPath: path, RawQuery: rawQuery}
	decoded, err := url.PathUnescape(path)
	if err != nil {
		return nil, err
	}
	u.Path = decoded
	req, err := http.NewRequestWithContext(ctx, method, u.String(), body)
	if err != nil {
		return nil, err
	}
	req.Host = host
	for k, v := range h {
		if k != "host" {
			req.Header.Set(k, v)
		}
	}
	req.Header.Set("Authorization", auth)
	// The store's answer must not be transparently decompressed: Head reads
	// Content-Length.
	req.Header.Set("Accept-Encoding", "identity")
	return req, nil
}

func (s *S3) netErr(op, key string, err error) error {
	return fmt.Errorf("bucket: s3 %s %q: %w", op, key, err)
}

// Put stores body under key and has the store record its SHA-256.
func (s *S3) Put(ctx context.Context, key string, body []byte) error {
	if err := validateKey(key); err != nil {
		return err
	}
	sum := sha256.Sum256(body)
	resp, err := s.do(ctx, http.MethodPut, key, nil, map[string]string{
		"content-type":          "application/octet-stream",
		"x-amz-checksum-sha256": base64.StdEncoding.EncodeToString(sum[:]),
	}, nonNil(body))
	if err != nil {
		return s.netErr("put", key, err)
	}
	defer drainClose(resp)
	if !ok2xx(resp.StatusCode) {
		return responseError("put", key, resp)
	}
	return nil
}

// PutStream sends body as it is read. The signature covers its SHA-256, so
// the store refuses other bytes, and a body that breaks off is
// an unfinished request, which stores nothing.
func (s *S3) PutStream(ctx context.Context, key string, size int64, sum []byte, body io.Reader) error {
	if err := checkPutStream(key, size, sum); err != nil {
		return err
	}
	req, err := s.request(ctx, http.MethodPut, key, nil, map[string]string{
		"content-type":          "application/octet-stream",
		"x-amz-checksum-sha256": base64.StdEncoding.EncodeToString(sum),
	}, hex.EncodeToString(sum), body)
	if err != nil {
		return err
	}
	req.ContentLength = size
	resp, err := s.stream.Do(req)
	if err != nil {
		return s.netErr("put", key, err)
	}
	defer drainClose(resp)
	if !ok2xx(resp.StatusCode) {
		return responseError("put", key, resp)
	}
	return nil
}

// Get returns the object's body (at most 64 MiB).
func (s *S3) Get(ctx context.Context, key string) ([]byte, error) {
	if err := validateKey(key); err != nil {
		return nil, err
	}
	resp, err := s.do(ctx, http.MethodGet, key, nil, nil, nil)
	if err != nil {
		return nil, s.netErr("get", key, err)
	}
	defer drainClose(resp)
	if !ok2xx(resp.StatusCode) {
		return nil, notFoundOr(responseError("get", key, resp))
	}
	if resp.ContentLength > maxGetBody {
		return nil, fmt.Errorf("bucket: s3 get %q: object larger than %d bytes", key, maxGetBody)
	}
	if resp.ContentLength >= 0 {
		data := make([]byte, resp.ContentLength) // the exact size: no growing buffer beside it
		if _, err := io.ReadFull(resp.Body, data); err != nil {
			return nil, s.netErr("get", key, err)
		}
		return data, nil
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxGetBody+1))
	if err != nil {
		return nil, s.netErr("get", key, err)
	}
	if len(data) > maxGetBody {
		return nil, fmt.Errorf("bucket: s3 get %q: object larger than %d bytes", key, maxGetBody)
	}
	return data, nil
}

// Delete removes key. A missing key is not an error.
func (s *S3) Delete(ctx context.Context, key string) error {
	if err := validateKey(key); err != nil {
		return err
	}
	resp, err := s.do(ctx, http.MethodDelete, key, nil, nil, nil)
	if err != nil {
		return s.netErr("delete", key, err)
	}
	defer drainClose(resp)
	if ok2xx(resp.StatusCode) {
		return nil
	}
	err = responseError("delete", key, resp)
	if errors.Is(notFoundOr(err), ErrNotFound) {
		return nil
	}
	return err
}

// List returns every object under prefix, sorted by key. It follows
// ListObjectsV2 truncation to the end.
func (s *S3) List(ctx context.Context, prefix string) ([]Object, error) {
	var out []Object
	if err := s.ListPages(ctx, prefix, func(page []Object) error {
		out = append(out, page...)
		return nil
	}); err != nil {
		return nil, err
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

// ListPages hands over each ListObjectsV2 page, at most 1,000 objects. The
// next page starts after the last key, whatever was deleted meanwhile.
func (s *S3) ListPages(ctx context.Context, prefix string, page func([]Object) error) error {
	if len(prefix) > 1024 || strings.ContainsAny(prefix, "\x00\r\n") || !utf8.ValidString(prefix) {
		return errors.New("bucket: invalid list prefix")
	}
	token := ""
	for {
		q := url.Values{"list-type": {"2"}, "prefix": {prefix}}
		if token != "" {
			q.Set("continuation-token", token)
		}
		resp, err := s.do(ctx, http.MethodGet, "", q, nil, nil)
		if err != nil {
			return s.netErr("list", prefix, err)
		}
		if !ok2xx(resp.StatusCode) {
			err := responseError("list", prefix, resp)
			drainClose(resp)
			return err
		}
		data, err := io.ReadAll(io.LimitReader(resp.Body, maxListBody+1))
		drainClose(resp)
		if err != nil {
			return s.netErr("list", prefix, err)
		}
		if len(data) > maxListBody {
			return fmt.Errorf("bucket: s3 list %q: page larger than %d bytes", prefix, maxListBody)
		}
		objs, truncated, next, err := parseListXML(data)
		if err != nil {
			return fmt.Errorf("bucket: s3 list %q: %w", prefix, err)
		}
		if err := page(objs); err != nil {
			return err
		}
		if !truncated {
			return nil
		}
		if next == "" || next == token {
			return fmt.Errorf("bucket: s3 list %q: truncated page without a new continuation token", prefix)
		}
		token = next
	}
}

// Head returns the object's size, LastModified and, when the store has
// one, its SHA-256.
func (s *S3) Head(ctx context.Context, key string) (Info, error) {
	if err := validateKey(key); err != nil {
		return Info{}, err
	}
	resp, err := s.do(ctx, http.MethodHead, key, nil, map[string]string{"x-amz-checksum-mode": "ENABLED"}, nil)
	if err != nil {
		return Info{}, s.netErr("head", key, err)
	}
	defer drainClose(resp)
	if !ok2xx(resp.StatusCode) {
		return Info{}, notFoundOr(responseError("head", key, resp))
	}
	size := resp.ContentLength
	if size < 0 {
		if size, err = strconv.ParseInt(resp.Header.Get("Content-Length"), 10, 64); err != nil || size < 0 {
			return Info{}, fmt.Errorf("bucket: s3 head %q: no Content-Length", key)
		}
	}
	info := Info{Size: size}
	if lm := resp.Header.Get("Last-Modified"); lm != "" {
		if t, err := http.ParseTime(lm); err == nil {
			info.LastModified = t.UTC()
		}
	}
	if c := resp.Header.Get("x-amz-checksum-sha256"); c != "" {
		if sum, err := base64.StdEncoding.DecodeString(c); err == nil && len(sum) == sha256.Size {
			info.SHA256 = sum
		}
	}
	return info, nil
}

// Copy copies src to dst inside the bucket, overwriting dst; the copy keeps
// the source's checksum. ErrNotFound when src is missing.
func (s *S3) Copy(ctx context.Context, src, dst string) error {
	if err := validateKey(src); err != nil {
		return err
	}
	if err := validateKey(dst); err != nil {
		return err
	}
	if src == dst {
		// S3 refuses to copy an object onto itself; the result is already there.
		_, err := s.Head(ctx, src)
		return err
	}
	resp, err := s.do(ctx, http.MethodPut, dst, nil, map[string]string{
		"x-amz-copy-source": "/" + s.bucket + "/" + uriEncode(src, false),
	}, nil)
	if err != nil {
		return s.netErr("copy", dst, err)
	}
	defer drainClose(resp)
	if !ok2xx(resp.StatusCode) {
		return notFoundOr(responseError("copy", src, resp))
	}
	// S3 can answer 200 and still fail: the body is then an <Error>.
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxCopyBody))
	if err != nil {
		return s.netErr("copy", dst, err)
	}
	if root, code := xmlRoot(data); root == "Error" {
		return notFoundOr(&S3Error{Op: "copy", Key: src, Status: resp.StatusCode, Code: code})
	}
	return nil
}

// PresignPut returns a query-signed PUT URL whose signature covers the
// body's length and SHA-256, so storage refuses any other body.
func (s *S3) PresignPut(key string, size int64, sum []byte, expires time.Duration) (string, map[string]string, error) {
	if err := checkPresignPut(key, size, sum, expires); err != nil {
		return "", nil, err
	}
	headers := putHeaders(size, sum)
	host, path := s.target(key)
	raw := s.sign.presign(http.MethodPut, path, nil, map[string]string{
		"host":                  host,
		"content-length":        headers["Content-Length"],
		"x-amz-checksum-sha256": headers["x-amz-checksum-sha256"],
	}, s.now(), expires)
	return s.scheme + "://" + host + path + "?" + raw, headers, nil
}

// PresignGet returns a query-signed GET URL for key.
func (s *S3) PresignGet(key string, expires time.Duration) (string, error) {
	if err := validateKey(key); err != nil {
		return "", err
	}
	if err := checkExpires(expires); err != nil {
		return "", err
	}
	host, path := s.target(key)
	raw := s.sign.presign(http.MethodGet, path, nil, map[string]string{"host": host}, s.now(), expires)
	return s.scheme + "://" + host + path + "?" + raw, nil
}

func ok2xx(code int) bool { return code >= 200 && code < 300 }

func nonNil(b []byte) []byte {
	if b == nil {
		return []byte{}
	}
	return b
}

func drainClose(resp *http.Response) {
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
	_ = resp.Body.Close()
}

// responseError reads the error document's Code. Nothing else of the body
// is kept: S3 echoes the signature and string to sign in some errors.
func responseError(op, key string, resp *http.Response) error {
	data, _ := io.ReadAll(io.LimitReader(resp.Body, maxErrorBody))
	_, code := xmlRoot(data)
	return &S3Error{Op: op, Key: key, Status: resp.StatusCode, Code: code}
}

// notFoundOr maps a 404 (other than a missing bucket) or NoSuchKey to
// ErrNotFound.
func notFoundOr(err error) error {
	var e *S3Error
	if errors.As(err, &e) && e.Code != "NoSuchBucket" && (e.Status == http.StatusNotFound || e.Code == "NoSuchKey") {
		return ErrNotFound
	}
	return err
}

// xmlRoot returns the document's root element name and, for an <Error>,
// its sanitized Code.
func xmlRoot(data []byte) (root, code string) {
	var doc struct {
		XMLName xml.Name
		Code    string `xml:"Code"`
	}
	if err := xml.Unmarshal(data, &doc); err != nil {
		return "", ""
	}
	if doc.XMLName.Local != "Error" {
		return doc.XMLName.Local, ""
	}
	return "Error", sanitizeCode(doc.Code)
}

func sanitizeCode(c string) string {
	c = strings.TrimSpace(c)
	if len(c) > 64 {
		c = c[:64]
	}
	var b strings.Builder
	for i := 0; i < len(c); i++ {
		ch := c[i]
		if ch >= 'A' && ch <= 'Z' || ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '.' || ch == '-' || ch == '_' {
			b.WriteByte(ch)
		}
	}
	return b.String()
}

// parseListXML parses one ListObjectsV2 page.
func parseListXML(data []byte) (objs []Object, truncated bool, next string, err error) {
	var doc struct {
		XMLName  xml.Name
		Contents []struct {
			Key          string `xml:"Key"`
			Size         int64  `xml:"Size"`
			LastModified string `xml:"LastModified"`
		} `xml:"Contents"`
		IsTruncated           bool   `xml:"IsTruncated"`
		NextContinuationToken string `xml:"NextContinuationToken"`
		EncodingType          string `xml:"EncodingType"`
	}
	if err := xml.Unmarshal(data, &doc); err != nil {
		return nil, false, "", fmt.Errorf("bad ListObjectsV2 XML: %w", err)
	}
	if doc.XMLName.Local != "ListBucketResult" {
		return nil, false, "", fmt.Errorf("unexpected XML root %q", sanitizeCode(doc.XMLName.Local))
	}
	objs = make([]Object, 0, len(doc.Contents))
	for _, c := range doc.Contents {
		key := c.Key
		if doc.EncodingType == "url" {
			if key, err = url.QueryUnescape(key); err != nil {
				return nil, false, "", errors.New("bad url-encoded key")
			}
		}
		if c.Size < 0 {
			return nil, false, "", errors.New("negative object size")
		}
		t, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(c.LastModified))
		if err != nil {
			return nil, false, "", errors.New("bad LastModified")
		}
		objs = append(objs, Object{Key: key, Size: c.Size, LastModified: t.UTC()})
	}
	return objs, doc.IsTruncated, doc.NextContinuationToken, nil
}

// ---- Signature Version 4 ----

const (
	sigAlgorithm    = "AWS4-HMAC-SHA256"
	amzDateFormat   = "20060102T150405Z"
	emptySHA256     = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	unsignedPayload = "UNSIGNED-PAYLOAD"
)

// signer computes SigV4 signatures. It is pure: time, headers and query
// come from the caller, so the AWS published examples can drive it.
type signer struct {
	accessKey, secretKey, region, service string
}

func (s signer) scope(t time.Time) string {
	return t.UTC().Format("20060102") + "/" + s.region + "/" + s.service + "/aws4_request"
}

// authorization returns the Authorization header value. path is the
// canonical (already encoded) URI; query holds decoded parameters; headers
// maps lowercase names to values and must include host.
func (s signer) authorization(method, path string, query url.Values, headers map[string]string, payload string, t time.Time) string {
	canon, signed := canonicalRequest(method, path, query, headers, payload)
	return sigAlgorithm + " Credential=" + s.accessKey + "/" + s.scope(t) +
		",SignedHeaders=" + signed + ",Signature=" + s.signature(canon, t)
}

// presign returns the raw query string of a query-signed URL, signature
// last. headers are the headers the request must carry (host included).
func (s signer) presign(method, path string, query url.Values, headers map[string]string, t time.Time, expires time.Duration) string {
	q := url.Values{}
	for k, v := range query {
		q[k] = append([]string(nil), v...)
	}
	_, signed := canonicalHeaders(headers)
	q.Set("X-Amz-Algorithm", sigAlgorithm)
	q.Set("X-Amz-Credential", s.accessKey+"/"+s.scope(t))
	q.Set("X-Amz-Date", t.UTC().Format(amzDateFormat))
	q.Set("X-Amz-Expires", strconv.FormatInt(int64(expires/time.Second), 10))
	q.Set("X-Amz-SignedHeaders", signed)
	canon, _ := canonicalRequest(method, path, q, headers, unsignedPayload)
	return canonicalQuery(q) + "&X-Amz-Signature=" + s.signature(canon, t)
}

func (s signer) signature(canonical string, t time.Time) string {
	sts := sigAlgorithm + "\n" + t.UTC().Format(amzDateFormat) + "\n" + s.scope(t) + "\n" + hexSHA256([]byte(canonical))
	k := hmacSHA256([]byte("AWS4"+s.secretKey), t.UTC().Format("20060102"))
	k = hmacSHA256(k, s.region)
	k = hmacSHA256(k, s.service)
	k = hmacSHA256(k, "aws4_request")
	return hex.EncodeToString(hmacSHA256(k, sts))
}

func canonicalRequest(method, path string, query url.Values, headers map[string]string, payload string) (canon, signed string) {
	ch, signed := canonicalHeaders(headers)
	return method + "\n" + path + "\n" + canonicalQuery(query) + "\n" + ch + "\n" + signed + "\n" + payload, signed
}

// canonicalHeaders returns "name:value\n" lines sorted by lowercase name,
// values trimmed with inner runs of spaces collapsed, and the signed
// header list.
func canonicalHeaders(headers map[string]string) (lines, signed string) {
	names := make([]string, 0, len(headers))
	vals := make(map[string]string, len(headers))
	for k, v := range headers {
		n := strings.ToLower(strings.TrimSpace(k))
		names = append(names, n)
		vals[n] = strings.Join(strings.Fields(v), " ")
	}
	sort.Strings(names)
	var b strings.Builder
	for _, n := range names {
		b.WriteString(n + ":" + vals[n] + "\n")
	}
	return b.String(), strings.Join(names, ";")
}

// canonicalQuery encodes names and values per RFC 3986 and sorts by name,
// then value.
func canonicalQuery(q url.Values) string {
	pairs := make([]string, 0, len(q))
	for k, vs := range q {
		ek := uriEncode(k, true)
		for _, v := range vs {
			pairs = append(pairs, ek+"="+uriEncode(v, true))
		}
	}
	sort.Strings(pairs)
	return strings.Join(pairs, "&")
}

// uriEncode percent-encodes every byte outside A-Za-z0-9-._~, keeping "/"
// unless encodeSlash.
func uriEncode(s string, encodeSlash bool) string {
	const hexDigits = "0123456789ABCDEF"
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' ||
			c == '-' || c == '.' || c == '_' || c == '~' || (c == '/' && !encodeSlash) {
			b.WriteByte(c)
			continue
		}
		b.WriteByte('%')
		b.WriteByte(hexDigits[c>>4])
		b.WriteByte(hexDigits[c&15])
	}
	return b.String()
}

func uriDecode(s string) (string, error) { return url.PathUnescape(s) }

func hexSHA256(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func hmacSHA256(key []byte, data string) []byte {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(data))
	return h.Sum(nil)
}

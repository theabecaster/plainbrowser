package bucket

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/iotest"
	"time"
)

// ---- AWS published SigV4 examples ----
//
// From the AWS S3 docs "Signature Calculations for the Authorization Header:
// Transferring Payload in a Single Chunk" and "Authenticating Requests:
// Using Query Parameters".

var awsExample = signer{
	accessKey: "AKIAIOSFODNN7EXAMPLE",
	secretKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
	region:    "us-east-1",
	service:   "s3",
}

var awsTime = time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC)

const awsHost = "examplebucket.s3.amazonaws.com"

func TestSigV4AWSHeaderExamples(t *testing.T) {
	if got := hexSHA256([]byte("Welcome to Amazon S3.")); got != "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072" {
		t.Fatalf("PUT example payload hash %s", got)
	}
	cases := []struct {
		name, method, path string
		query              url.Values
		headers            map[string]string
		payload            string
		signed, want       string
	}{
		{
			name: "GET Object", method: "GET", path: "/test.txt",
			headers: map[string]string{"host": awsHost, "range": "bytes=0-9", "x-amz-content-sha256": emptySHA256, "x-amz-date": "20130524T000000Z"},
			payload: emptySHA256, signed: "host;range;x-amz-content-sha256;x-amz-date",
			want: "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41",
		},
		{
			name: "PUT Object", method: "PUT", path: "/" + uriEncode("test$file.text", false),
			headers: map[string]string{
				"date": "Fri, 24 May 2013 00:00:00 GMT", "host": awsHost,
				"x-amz-content-sha256": "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072",
				"x-amz-date":           "20130524T000000Z", "x-amz-storage-class": "REDUCED_REDUNDANCY",
			},
			payload: "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072",
			signed:  "date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class",
			want:    "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd",
		},
		{
			name: "GET Bucket Lifecycle", method: "GET", path: "/", query: url.Values{"lifecycle": {""}},
			headers: map[string]string{"host": awsHost, "x-amz-content-sha256": emptySHA256, "x-amz-date": "20130524T000000Z"},
			payload: emptySHA256, signed: "host;x-amz-content-sha256;x-amz-date",
			want: "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543",
		},
		{
			name: "GET Bucket (List Objects)", method: "GET", path: "/", query: url.Values{"max-keys": {"2"}, "prefix": {"J"}},
			headers: map[string]string{"host": awsHost, "x-amz-content-sha256": emptySHA256, "x-amz-date": "20130524T000000Z"},
			payload: emptySHA256, signed: "host;x-amz-content-sha256;x-amz-date",
			want: "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7",
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := awsExample.authorization(c.method, c.path, c.query, c.headers, c.payload, awsTime)
			want := "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,SignedHeaders=" +
				c.signed + ",Signature=" + c.want
			if got != want {
				t.Fatalf("got  %s\nwant %s", got, want)
			}
		})
	}
}

func TestSigV4AWSPresignExample(t *testing.T) {
	raw := awsExample.presign("GET", "/test.txt", nil, map[string]string{"host": awsHost}, awsTime, 86400*time.Second)
	want := "X-Amz-Algorithm=AWS4-HMAC-SHA256" +
		"&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request" +
		"&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host" +
		"&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
	if raw != want {
		t.Fatalf("got  %s\nwant %s", raw, want)
	}
}

func TestURIEncode(t *testing.T) {
	for in, want := range map[string]string{
		"a b+c=d&e/f": "a%20b%2Bc%3Dd%26e/f",
		"~-._AZaz09":  "~-._AZaz09",
		"é":           "%C3%A9",
		"$*'()!@:,;":  "%24%2A%27%28%29%21%40%3A%2C%3B",
	} {
		if got := uriEncode(in, false); got != want {
			t.Errorf("uriEncode(%q) = %q, want %q", in, got, want)
		}
	}
	if got := uriEncode("a/b", true); got != "a%2Fb" {
		t.Errorf("slash encoded = %q", got)
	}
}

// ---- fake S3 server ----

type testClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *testClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *testClock) Advance(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

type fakeObj struct {
	body []byte
	sum  string // base64 SHA-256 as stored; "" when none
	at   time.Time
}

// fakeS3 is an in-memory S3 that verifies every request's SigV4 with its
// own canonicalization code (not the client's).
type fakeS3 struct {
	bucket, access, secret, region string
	clock                          *testClock

	mu        sync.Mutex
	objects   map[string]fakeObj
	requests  int
	lists     int
	lastSig   string
	hook      func(w http.ResponseWriter, r *http.Request) bool
	copyError bool // answer copies with 200 and an <Error> body
}

const (
	testBucket = "plain-test"
	testAccess = "AKIDTESTONLY"
	testSecret = "test-secret-do-not-leak-0123456789"
)

func newFakeS3() *fakeS3 {
	return &fakeS3{
		bucket: testBucket, access: testAccess, secret: testSecret, region: "auto",
		clock:   &testClock{t: time.Date(2026, 3, 1, 12, 0, 0, 0, time.UTC)},
		objects: map[string]fakeObj{},
	}
}

// start serves the fake and returns a client in path or virtual-host style.
func (f *fakeS3) start(t *testing.T, pathStyle bool) *S3 {
	t.Helper()
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	addr := srv.Listener.Addr().String()
	tr := &http.Transport{DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, network, addr)
	}}
	t.Cleanup(tr.CloseIdleConnections)
	endpoint := srv.URL
	if !pathStyle {
		endpoint = "http://storage.test"
	}
	s, err := NewS3(S3Config{
		Endpoint: endpoint, Region: f.region, Bucket: f.bucket, AccessKey: f.access, SecretKey: f.secret,
		PathStyle: pathStyle, HTTP: &http.Client{Transport: tr, Timeout: 10 * time.Second}, Now: f.clock.Now,
	})
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func (f *fakeS3) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.requests
}

func writeS3Error(w http.ResponseWriter, status int, code, extra string) {
	w.Header().Set("Content-Type", "application/xml")
	w.WriteHeader(status)
	fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>%s</Code><Message>fake</Message>%s<RequestId>1</RequestId></Error>`, code, extra)
}

func (f *fakeS3) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	f.requests++
	hook := f.hook
	f.mu.Unlock()
	if hook != nil && hook(w, r) {
		return
	}
	var key string
	if h, ok := strings.CutPrefix(r.Host, f.bucket+"."); ok && h != "" {
		key = strings.TrimPrefix(r.URL.Path, "/")
	} else {
		b, k, _ := strings.Cut(strings.TrimPrefix(r.URL.Path, "/"), "/")
		if b != f.bucket {
			writeS3Error(w, 404, "NoSuchBucket", "")
			return
		}
		key = k
	}
	body, err := io.ReadAll(r.Body)
	if err != nil {
		writeS3Error(w, 400, "IncompleteBody", "")
		return
	}
	if status, code, sig := f.verify(r, body); status != 0 {
		f.mu.Lock()
		f.lastSig = sig
		f.mu.Unlock()
		writeS3Error(w, status, code, "<SignatureProvided>"+sig+"</SignatureProvided><StringToSign>AWS4-HMAC-SHA256</StringToSign>")
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	q := r.URL.Query()
	switch {
	case r.Method == "GET" && key == "" && q.Get("list-type") == "2":
		f.list(w, q)
	case r.Method == "GET":
		o, ok := f.objects[key]
		if !ok {
			writeS3Error(w, 404, "NoSuchKey", "")
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(len(o.body)))
		w.Write(o.body)
	case r.Method == "HEAD":
		o, ok := f.objects[key]
		if !ok {
			w.WriteHeader(404)
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(len(o.body)))
		w.Header().Set("Last-Modified", o.at.UTC().Format(http.TimeFormat))
		if o.sum != "" && r.Header.Get("x-amz-checksum-mode") == "ENABLED" {
			w.Header().Set("x-amz-checksum-sha256", o.sum)
		}
	case r.Method == "PUT" && r.Header.Get("x-amz-copy-source") != "":
		src := strings.TrimPrefix(r.Header.Get("x-amz-copy-source"), "/")
		b, k, _ := strings.Cut(src, "/")
		k, err := url.PathUnescape(k)
		if b != f.bucket || err != nil {
			writeS3Error(w, 400, "InvalidArgument", "")
			return
		}
		o, ok := f.objects[k]
		if !ok {
			writeS3Error(w, 404, "NoSuchKey", "")
			return
		}
		if f.copyError {
			w.WriteHeader(200)
			io.WriteString(w, `<?xml version="1.0" encoding="UTF-8"?>`+"\n"+`<Error><Code>InternalError</Code><Message>We encountered an internal error.</Message></Error>`)
			return
		}
		f.objects[key] = fakeObj{body: bytes.Clone(o.body), sum: o.sum, at: f.clock.Now()}
		fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><CopyObjectResult><LastModified>%s</LastModified><ETag>"x"</ETag></CopyObjectResult>`, f.clock.Now().Format(time.RFC3339))
	case r.Method == "PUT":
		sum := sha256.Sum256(body)
		b64 := base64.StdEncoding.EncodeToString(sum[:])
		if c := r.Header.Get("x-amz-checksum-sha256"); c != "" && c != b64 {
			writeS3Error(w, 400, "BadDigest", "")
			return
		}
		stored := ""
		if r.Header.Get("x-amz-checksum-sha256") != "" {
			stored = b64
		}
		f.objects[key] = fakeObj{body: body, sum: stored, at: f.clock.Now()}
	case r.Method == "DELETE":
		delete(f.objects, key)
		w.WriteHeader(204)
	default:
		writeS3Error(w, 405, "MethodNotAllowed", "")
	}
}

// list serves ListObjectsV2 with pages of two keys.
func (f *fakeS3) list(w http.ResponseWriter, q url.Values) {
	f.lists++
	prefix := q.Get("prefix")
	after := ""
	if tok := q.Get("continuation-token"); tok != "" {
		b, err := base64.StdEncoding.DecodeString(tok)
		if err != nil {
			writeS3Error(w, 400, "InvalidArgument", "")
			return
		}
		after = string(b)
	}
	var keys []string
	for k := range f.objects {
		if strings.HasPrefix(k, prefix) && k > after {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	truncated := len(keys) > 2
	if truncated {
		keys = keys[:2]
	}
	var b strings.Builder
	b.WriteString(`<?xml version="1.0" encoding="UTF-8"?>` + "\n" + `<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>` + f.bucket + `</Name><Prefix>`)
	xmlEscape(&b, prefix)
	b.WriteString(`</Prefix><KeyCount>` + strconv.Itoa(len(keys)) + `</KeyCount><MaxKeys>2</MaxKeys>`)
	for _, k := range keys {
		o := f.objects[k]
		b.WriteString("<Contents><Key>")
		xmlEscape(&b, k)
		fmt.Fprintf(&b, "</Key><LastModified>%s</LastModified><ETag>&quot;x&quot;</ETag><Size>%d</Size><StorageClass>STANDARD</StorageClass></Contents>",
			o.at.UTC().Format("2006-01-02T15:04:05.000Z"), len(o.body))
	}
	fmt.Fprintf(&b, "<IsTruncated>%t</IsTruncated>", truncated)
	if truncated {
		b.WriteString("<NextContinuationToken>" + base64.StdEncoding.EncodeToString([]byte(keys[len(keys)-1])) + "</NextContinuationToken>")
	}
	b.WriteString("</ListBucketResult>")
	w.Header().Set("Content-Type", "application/xml")
	io.WriteString(w, b.String())
}

func xmlEscape(b *strings.Builder, s string) {
	r := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", `"`, "&quot;", "'", "&apos;")
	b.WriteString(r.Replace(s))
}

var authRE = regexp.MustCompile(`^AWS4-HMAC-SHA256 Credential=([^/,]+)/(\d{8})/([^/,]+)/s3/aws4_request, ?SignedHeaders=([a-z0-9;-]+), ?Signature=([0-9a-f]{64})$`)

// verify checks the header or query SigV4 of r. A non-zero status means
// refused; sig is the signature the request carried.
func (f *fakeS3) verify(r *http.Request, body []byte) (status int, code, sig string) {
	q := r.URL.Query()
	now := f.clock.Now()
	var access, date, region, signedList, amzDate, payload string
	presigned := q.Has("X-Amz-Signature")
	if presigned {
		sig = q.Get("X-Amz-Signature")
		cred := strings.Split(q.Get("X-Amz-Credential"), "/")
		if q.Get("X-Amz-Algorithm") != "AWS4-HMAC-SHA256" || len(cred) != 5 || cred[3] != "s3" || cred[4] != "aws4_request" {
			return 403, "AuthorizationQueryParametersError", sig
		}
		access, date, region = cred[0], cred[1], cred[2]
		signedList, amzDate, payload = q.Get("X-Amz-SignedHeaders"), q.Get("X-Amz-Date"), "UNSIGNED-PAYLOAD"
		exp, err := strconv.Atoi(q.Get("X-Amz-Expires"))
		at, err2 := time.Parse("20060102T150405Z", amzDate)
		if err != nil || err2 != nil || exp < 1 || exp > 604800 {
			return 403, "AuthorizationQueryParametersError", sig
		}
		if now.After(at.Add(time.Duration(exp) * time.Second)) {
			return 403, "AccessDenied", sig
		}
	} else {
		m := authRE.FindStringSubmatch(r.Header.Get("Authorization"))
		if m == nil {
			return 403, "AccessDenied", ""
		}
		access, date, region, signedList, sig = m[1], m[2], m[3], m[4], m[5]
		amzDate, payload = r.Header.Get("x-amz-date"), r.Header.Get("x-amz-content-sha256")
		at, err := time.Parse("20060102T150405Z", amzDate)
		if err != nil || at.Sub(now).Abs() > 15*time.Minute {
			return 403, "RequestTimeTooSkewed", sig
		}
		if payload != "UNSIGNED-PAYLOAD" && payload != testHexSHA(body) {
			return 400, "XAmzContentSHA256Mismatch", sig
		}
	}
	if access != f.access {
		return 403, "InvalidAccessKeyId", sig
	}
	if region != f.region || !strings.HasPrefix(amzDate, date) {
		return 403, "AuthorizationHeaderMalformed", sig
	}
	signed := strings.Split(signedList, ";")
	if !sort.StringsAreSorted(signed) || !contains(signed, "host") {
		return 403, "SignatureDoesNotMatch", sig
	}
	// Every x-amz-* header sent must be signed.
	for name := range r.Header {
		if n := strings.ToLower(name); strings.HasPrefix(n, "x-amz-") && !contains(signed, n) {
			return 403, "AccessDenied", sig
		}
	}
	if presigned && r.Method == "PUT" {
		if !contains(signed, "content-length") || !contains(signed, "x-amz-checksum-sha256") {
			return 403, "AccessDenied", sig
		}
	}
	// Canonical request, built independently of the client's code.
	var cq []string
	for k, vs := range q {
		if k == "X-Amz-Signature" {
			continue
		}
		for _, v := range vs {
			cq = append(cq, testEscape(k, true)+"="+testEscape(v, true))
		}
	}
	sort.Strings(cq)
	var ch strings.Builder
	for _, n := range signed {
		var v string
		switch n {
		case "host":
			v = r.Host
		case "content-length":
			v = strconv.FormatInt(r.ContentLength, 10)
		default:
			v = strings.Join(r.Header.Values(n), ",")
		}
		ch.WriteString(n + ":" + strings.Join(strings.Fields(v), " ") + "\n")
	}
	canon := strings.Join([]string{r.Method, testEscape(r.URL.Path, false), strings.Join(cq, "&"), ch.String(), signedList, payload}, "\n")
	scope := date + "/" + region + "/s3/aws4_request"
	sts := "AWS4-HMAC-SHA256\n" + amzDate + "\n" + scope + "\n" + testHexSHA([]byte(canon))
	k := testHMAC([]byte("AWS4"+f.secret), date)
	for _, part := range []string{region, "s3", "aws4_request"} {
		k = testHMAC(k, part)
	}
	want := hex.EncodeToString(testHMAC(k, sts))
	if !hmac.Equal([]byte(want), []byte(sig)) {
		return 403, "SignatureDoesNotMatch", sig
	}
	if presigned && r.Method == "PUT" {
		sum := sha256.Sum256(body)
		if r.Header.Get("x-amz-checksum-sha256") != base64.StdEncoding.EncodeToString(sum[:]) {
			return 400, "BadDigest", sig
		}
	}
	return 0, "", sig
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

func testEscape(s string, slash bool) string {
	const unreserved = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
	var b []byte
	for _, c := range []byte(s) {
		if strings.IndexByte(unreserved, c) >= 0 || (!slash && c == '/') {
			b = append(b, c)
		} else {
			b = fmt.Appendf(b, "%%%02X", c)
		}
	}
	return string(b)
}

func testHexSHA(b []byte) string {
	s := sha256.Sum256(b)
	return hex.EncodeToString(s[:])
}

func testHMAC(key []byte, data string) []byte {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(data))
	return h.Sum(nil)
}

// sendPresigned plays a client of a presigned URL.
func sendPresigned(t *testing.T, s *S3, method, u string, headers map[string]string, body []byte) (int, []byte) {
	t.Helper()
	req, err := http.NewRequest(method, u, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	for k, v := range headers {
		if k != "Content-Length" {
			req.Header.Set(k, v)
		}
	}
	resp, err := s.http.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, data
}

// ---- tests through the fake ----

var trickyKeys = []string{
	"plain.json",
	"dir/sub/file name.json",
	"unicode/ñandú-日本語-ü.bin",
	"sym/a+b=c&d.txt",
	"sym/semi;colon,comma:at@$!*'()",
	"sym/percent%20literal~tilde",
}

func forStyles(t *testing.T, fn func(t *testing.T, f *fakeS3, s *S3)) {
	for _, style := range []struct {
		name string
		path bool
	}{{"path", true}, {"virtual", false}} {
		t.Run(style.name, func(t *testing.T) {
			f := newFakeS3()
			fn(t, f, f.start(t, style.path))
		})
	}
}

func TestS3RoundTrip(t *testing.T) {
	forStyles(t, func(t *testing.T, f *fakeS3, s *S3) {
		ctx := context.Background()
		for i, k := range trickyKeys {
			body := []byte(fmt.Sprintf(`{"n":%d}`, i))
			if err := s.Put(ctx, k, body); err != nil {
				t.Fatalf("put %q: %v", k, err)
			}
			got, err := s.Get(ctx, k)
			if err != nil || !bytes.Equal(got, body) {
				t.Fatalf("get %q = %q, %v", k, got, err)
			}
			info, err := s.Head(ctx, k)
			sum := sha256.Sum256(body)
			if err != nil || info.Size != int64(len(body)) || !bytes.Equal(info.SHA256, sum[:]) || !info.LastModified.Equal(f.clock.Now()) {
				t.Fatalf("head %q = %+v, %v", k, info, err)
			}
		}
		if err := s.Put(ctx, "empty", nil); err != nil {
			t.Fatal(err)
		}
		if got, err := s.Get(ctx, "empty"); err != nil || len(got) != 0 {
			t.Fatalf("empty get %q %v", got, err)
		}
		objs, err := s.List(ctx, "")
		if err != nil {
			t.Fatal(err)
		}
		want := append([]string{"empty"}, trickyKeys...)
		sort.Strings(want)
		if len(objs) != len(want) {
			t.Fatalf("list %d objects, want %d: %+v", len(objs), len(want), objs)
		}
		for i, o := range objs {
			if o.Key != want[i] || !o.LastModified.Equal(f.clock.Now()) {
				t.Fatalf("list[%d] = %+v, want key %q", i, o, want[i])
			}
		}
		if err := s.Copy(ctx, trickyKeys[3], "copies/"+trickyKeys[2]); err != nil {
			t.Fatal(err)
		}
		if got, _ := s.Get(ctx, "copies/"+trickyKeys[2]); string(got) != `{"n":3}` {
			t.Fatalf("copy body %q", got)
		}
		for _, k := range trickyKeys {
			if err := s.Delete(ctx, k); err != nil {
				t.Fatalf("delete %q: %v", k, err)
			}
			if _, err := s.Get(ctx, k); !errors.Is(err, ErrNotFound) {
				t.Fatalf("get after delete %q: %v", k, err)
			}
		}
	})
}

// Each page is handed over by itself, may be deleted at once, and the first
// error ends the listing.
func TestS3ListPagesOneAtATime(t *testing.T) {
	forStyles(t, func(t *testing.T, f *fakeS3, s *S3) {
		ctx := context.Background()
		for i := range 5 {
			if err := s.Put(ctx, fmt.Sprintf("p/%d", i), nil); err != nil {
				t.Fatal(err)
			}
		}
		var sizes []int
		if err := s.ListPages(ctx, "p/", func(page []Object) error {
			sizes = append(sizes, len(page))
			for _, o := range page {
				if err := s.Delete(ctx, o.Key); err != nil {
					return err
				}
			}
			return nil
		}); err != nil || fmt.Sprint(sizes) != "[2 2 1]" {
			t.Fatalf("%v %v", sizes, err)
		}
		if left, _ := s.List(ctx, "p/"); len(left) != 0 {
			t.Fatalf("%v", left)
		}
		for i := range 5 {
			_ = s.Put(ctx, fmt.Sprintf("p/%d", i), nil)
		}
		stop, calls := errors.New("stop"), 0
		if err := s.ListPages(ctx, "p/", func([]Object) error { calls++; return stop }); !errors.Is(err, stop) || calls != 1 {
			t.Fatalf("%v after %d pages", err, calls)
		}
	})
}

// PutStream sends a body it does not hold, for longer than the client's
// timeout if need be, and stores the announced bytes or nothing.
func TestS3PutStream(t *testing.T) {
	forStyles(t, func(t *testing.T, f *fakeS3, s *S3) {
		ctx := context.Background()
		body := bytes.Repeat([]byte("0123456789abcdef"), 1<<14)
		sum := sha256.Sum256(body)
		size := int64(len(body))
		if err := s.PutStream(ctx, trickyKeys[2], size, sum[:], bytes.NewReader(body)); err != nil {
			t.Fatal(err)
		}
		if got, err := s.Get(ctx, trickyKeys[2]); err != nil || !bytes.Equal(got, body) {
			t.Fatalf("%d bytes, %v", len(got), err)
		}
		if info, err := s.Head(ctx, trickyKeys[2]); err != nil || !bytes.Equal(info.SHA256, sum[:]) {
			t.Fatalf("%+v %v", info, err)
		}
		broken := errors.New("broken")
		other := bytes.Clone(body)
		other[5] ^= 1
		for name, r := range map[string]io.Reader{
			"other bytes": bytes.NewReader(other),
			"too short":   bytes.NewReader(body[:len(body)-1]),
			"breaks off":  io.MultiReader(bytes.NewReader(body[:1<<17]), iotest.ErrReader(broken)),
		} {
			if err := s.PutStream(ctx, "bad", size, sum[:], r); err == nil {
				t.Errorf("%s: stored", name)
			}
			if _, err := s.Get(ctx, "bad"); !errors.Is(err, ErrNotFound) {
				t.Errorf("%s: %v", name, err)
			}
		}
		n := f.count()
		for _, err := range []error{s.PutStream(ctx, "a//b", size, sum[:], bytes.NewReader(body)), s.PutStream(ctx, "k", 0, sum[:], bytes.NewReader(nil)),
			s.PutStream(ctx, "k", size, sum[:5], bytes.NewReader(body))} {
			if err == nil {
				t.Error("a bad argument passed")
			}
		}
		if f.count() != n {
			t.Error("a bad argument made a request")
		}
		s.http.Timeout = 50 * time.Millisecond
		slow := io.MultiReader(bytes.NewReader(body[:1<<17]), readerFunc(func([]byte) (int, error) { time.Sleep(200 * time.Millisecond); return 0, io.EOF }), bytes.NewReader(body[1<<17:]))
		if err := s.PutStream(ctx, "slow", size, sum[:], slow); err != nil {
			t.Fatalf("a slow body: %v", err)
		}
		short, cancel := context.WithTimeout(ctx, 50*time.Millisecond)
		defer cancel()
		wait := readerFunc(func([]byte) (int, error) { <-short.Done(); return 0, short.Err() })
		if err := s.PutStream(short, "never", size, sum[:], wait); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("%v", err)
		}
	})
}

type readerFunc func([]byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }

func TestS3ListPagesAndPrefix(t *testing.T) {
	forStyles(t, func(t *testing.T, f *fakeS3, s *S3) {
		ctx := context.Background()
		for _, k := range []string{"p/e", "p/a b", "p/c+", "p/d&", "p/b=", "q/x", "pp/y"} {
			if err := s.Put(ctx, k, []byte(k)); err != nil {
				t.Fatal(err)
			}
		}
		objs, err := s.List(ctx, "p/")
		if err != nil {
			t.Fatal(err)
		}
		var keys []string
		for _, o := range objs {
			keys = append(keys, o.Key)
			if o.Size != int64(len(o.Key)) {
				t.Fatalf("size of %q = %d", o.Key, o.Size)
			}
		}
		if got := strings.Join(keys, "|"); got != "p/a b|p/b=|p/c+|p/d&|p/e" {
			t.Fatalf("keys %s", got)
		}
		f.mu.Lock()
		lists := f.lists
		f.mu.Unlock()
		if lists != 3 {
			t.Fatalf("%d list pages, want 3", lists)
		}
		if objs, err := s.List(ctx, "none/"); err != nil || len(objs) != 0 {
			t.Fatalf("empty list %v %v", objs, err)
		}
	})
}

func TestS3HeadChecksum(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, true)
	ctx := context.Background()
	if _, err := s.Head(ctx, "missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing head: %v", err)
	}
	f.mu.Lock()
	f.objects["nosum"] = fakeObj{body: []byte("abc"), at: f.clock.Now()}
	f.objects["badsum"] = fakeObj{body: []byte("abc"), sum: "bm90LTMyLWJ5dGVz", at: f.clock.Now()}
	f.objects["multipart"] = fakeObj{body: []byte("abc"), sum: "ungA4Iq2UUj4/dxLmz8rVOT2DVF5uXFPCQETn8WxL2s=-3", at: f.clock.Now()}
	f.mu.Unlock()
	for _, k := range []string{"nosum", "badsum", "multipart"} {
		info, err := s.Head(ctx, k)
		if err != nil || info.Size != 3 || info.SHA256 != nil {
			t.Fatalf("head %s = %+v, %v", k, info, err)
		}
	}
}

func TestS3Copy(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, false)
	ctx := context.Background()
	if err := s.Copy(ctx, "missing/src", "dst"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing source: %v", err)
	}
	if err := s.Put(ctx, "src key+1", []byte("payload")); err != nil {
		t.Fatal(err)
	}
	f.clock.Advance(time.Minute)
	if err := s.Copy(ctx, "src key+1", "dst/é"); err != nil {
		t.Fatal(err)
	}
	info, err := s.Head(ctx, "dst/é")
	sum := sha256.Sum256([]byte("payload"))
	if err != nil || !bytes.Equal(info.SHA256, sum[:]) || !info.LastModified.Equal(f.clock.Now()) {
		t.Fatalf("copied head %+v %v", info, err)
	}
	if err := s.Copy(ctx, "src key+1", "src key+1"); err != nil {
		t.Fatalf("self copy: %v", err)
	}
	if err := s.Copy(ctx, "gone", "gone"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("self copy of missing: %v", err)
	}
	f.mu.Lock()
	f.copyError = true
	f.mu.Unlock()
	err = s.Copy(ctx, "src key+1", "dst2")
	var se *S3Error
	if !errors.As(err, &se) || se.Status != 200 || se.Code != "InternalError" || errors.Is(err, ErrNotFound) {
		t.Fatalf("200 with Error body: %v", err)
	}
}

func TestS3DeleteMissingAndMissingBucket(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, true)
	ctx := context.Background()
	if err := s.Delete(ctx, "never/was"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Get(ctx, "never/was"); !errors.Is(err, ErrNotFound) {
		t.Fatal(err)
	}
	// A missing bucket is a misconfiguration, not a missing object.
	f.hook = func(w http.ResponseWriter, r *http.Request) bool {
		writeS3Error(w, 404, "NoSuchBucket", "")
		return true
	}
	if _, err := s.Get(ctx, "k"); err == nil || errors.Is(err, ErrNotFound) || !strings.Contains(err.Error(), "NoSuchBucket") {
		t.Fatalf("get: %v", err)
	}
	if err := s.Delete(ctx, "k"); err == nil || !strings.Contains(err.Error(), "NoSuchBucket") {
		t.Fatalf("delete: %v", err)
	}
}

func TestS3PresignPut(t *testing.T) {
	forStyles(t, func(t *testing.T, f *fakeS3, s *S3) {
		ctx := context.Background()
		body := []byte("attachment ciphertext")
		sum := sha256.Sum256(body)
		key := "att/a b+c/é"
		u, headers, err := s.PresignPut(key, int64(len(body)), sum[:], 10*time.Minute)
		if err != nil {
			t.Fatal(err)
		}
		if len(headers) != 2 || headers["Content-Length"] != strconv.Itoa(len(body)) ||
			headers["x-amz-checksum-sha256"] != base64.StdEncoding.EncodeToString(sum[:]) {
			t.Fatalf("headers %v", headers)
		}
		if strings.Contains(u, testSecret) || !strings.Contains(u, "X-Amz-SignedHeaders=content-length%3Bhost%3Bx-amz-checksum-sha256") ||
			!strings.Contains(u, "X-Amz-Expires=600") {
			t.Fatalf("url %s", u)
		}
		refused := func(name, u string, h map[string]string, b []byte) {
			t.Helper()
			if code, _ := sendPresigned(t, s, "PUT", u, h, b); code < 400 {
				t.Fatalf("%s: accepted (%d)", name, code)
			}
			if _, err := s.Head(ctx, key); !errors.Is(err, ErrNotFound) {
				t.Fatalf("%s: stored something: %v", name, err)
			}
		}
		refused("wrong length", u, headers, append(bytes.Clone(body), '!'))
		wrong := bytes.Clone(body)
		wrong[0] ^= 1
		refused("wrong checksum", u, headers, wrong)
		refused("tampered expiry", strings.Replace(u, "X-Amz-Expires=600", "X-Amz-Expires=6000", 1), headers, body)
		refused("tampered key", strings.Replace(u, "/att/", "/atx/", 1), headers, body)
		refused("header swapped", u, map[string]string{"x-amz-checksum-sha256": base64.StdEncoding.EncodeToString(make([]byte, 32))}, body)

		if code, resp := sendPresigned(t, s, "PUT", u, headers, body); code != 200 {
			t.Fatalf("valid upload: %d %s", code, resp)
		}
		info, err := s.Head(ctx, key)
		if err != nil || info.Size != int64(len(body)) || !bytes.Equal(info.SHA256, sum[:]) {
			t.Fatalf("head after upload %+v %v", info, err)
		}

		f.clock.Advance(10*time.Minute + time.Second)
		if code, _ := sendPresigned(t, s, "PUT", u, headers, body); code != 403 {
			t.Fatalf("expired upload: %d", code)
		}
	})
}

func TestS3PresignGet(t *testing.T) {
	forStyles(t, func(t *testing.T, f *fakeS3, s *S3) {
		ctx := context.Background()
		if err := s.Put(ctx, "files/x y.bin", []byte("secret body")); err != nil {
			t.Fatal(err)
		}
		u, err := s.PresignGet("files/x y.bin", time.Hour)
		if err != nil {
			t.Fatal(err)
		}
		if code, body := sendPresigned(t, s, "GET", u, nil, nil); code != 200 || string(body) != "secret body" {
			t.Fatalf("download %d %q", code, body)
		}
		missing, _ := s.PresignGet("files/none", time.Hour)
		if code, _ := sendPresigned(t, s, "GET", missing, nil, nil); code != 404 {
			t.Fatalf("missing download %d", code)
		}
		f.clock.Advance(time.Hour + time.Second)
		if code, _ := sendPresigned(t, s, "GET", u, nil, nil); code != 403 {
			t.Fatalf("expired download %d", code)
		}
	})
}

func TestS3PresignArguments(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, true)
	sum := make([]byte, 32)
	bad := []struct {
		name    string
		key     string
		size    int64
		sum     []byte
		expires time.Duration
	}{
		{"negative size", "k", -1, sum, time.Minute},
		{"short sha", "k", 1, sum[:31], time.Minute},
		{"nil sha", "k", 1, nil, time.Minute},
		{"zero expiry", "k", 1, sum, 0},
		{"sub-second expiry", "k", 1, sum, 999 * time.Millisecond},
		{"eight days", "k", 1, sum, 8 * 24 * time.Hour},
		{"bad key", "a//b", 1, sum, time.Minute},
	}
	for _, c := range bad {
		if _, _, err := s.PresignPut(c.key, c.size, c.sum, c.expires); err == nil {
			t.Errorf("PresignPut %s accepted", c.name)
		}
	}
	if _, _, err := s.PresignPut("k", 0, sum, 7*24*time.Hour); err != nil {
		t.Errorf("seven days refused: %v", err)
	}
	if _, err := s.PresignGet("k", 8*24*time.Hour); err == nil {
		t.Error("PresignGet eight days accepted")
	}
	if _, err := s.PresignGet("../k", time.Minute); err == nil {
		t.Error("PresignGet bad key accepted")
	}
}

func TestS3ErrorsNameCodeNotSecrets(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, true)
	ctx := context.Background()
	f.hook = func(w http.ResponseWriter, r *http.Request) bool {
		writeS3Error(w, 500, "InternalError", "<Body>object body here</Body>")
		return true
	}
	err := s.Put(ctx, "k", []byte("object body here"))
	if err == nil || !strings.Contains(err.Error(), "500") || !strings.Contains(err.Error(), "InternalError") || !strings.Contains(err.Error(), "put") {
		t.Fatalf("500: %v", err)
	}
	if strings.Contains(err.Error(), "object body") {
		t.Fatalf("error leaks the body: %v", err)
	}
	f.hook = nil

	// A client with the wrong secret gets SignatureDoesNotMatch.
	wrong := *s
	wrong.sign.secretKey = "wrong-secret-also-not-to-leak"
	for name, call := range map[string]func() error{
		"put":    func() error { return wrong.Put(ctx, "k", []byte("object body here")) },
		"get":    func() error { _, err := wrong.Get(ctx, "k"); return err },
		"delete": func() error { return wrong.Delete(ctx, "k") },
		"list":   func() error { _, err := wrong.List(ctx, ""); return err },
		"head":   func() error { _, err := wrong.Head(ctx, "k"); return err },
		"copy":   func() error { return wrong.Copy(ctx, "k", "k2") },
	} {
		err := call()
		var se *S3Error
		if name == "head" {
			// HEAD answers carry no body, so no code.
			if !errors.As(err, &se) || se.Status != 403 {
				t.Fatalf("%s: %v", name, err)
			}
		} else if !errors.As(err, &se) || se.Status != 403 || se.Code != "SignatureDoesNotMatch" || se.Op != name {
			t.Fatalf("%s: %v", name, err)
		}
		f.mu.Lock()
		sig := f.lastSig
		f.mu.Unlock()
		msg := err.Error()
		for _, leak := range []string{testSecret, "wrong-secret", "Signature=", "AWS4-HMAC-SHA256", "object body", sig} {
			if leak != "" && strings.Contains(msg, leak) {
				t.Fatalf("%s error %q leaks %q", name, msg, leak)
			}
		}
	}
}

func TestS3ContextCancel(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, true)
	f.hook = func(w http.ResponseWriter, r *http.Request) bool {
		<-r.Context().Done()
		return true
	}
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := s.Get(ctx, "k"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("get: %v", err)
	}
	ctx2, cancel2 := context.WithCancel(context.Background())
	cancel2()
	if err := s.Put(ctx2, "k", []byte("x")); !errors.Is(err, context.Canceled) {
		t.Fatalf("put: %v", err)
	}
}

func TestS3GetTooLarge(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, true)
	f.hook = func(w http.ResponseWriter, r *http.Request) bool {
		w.Header().Set("Content-Length", strconv.Itoa(maxGetBody+1))
		w.WriteHeader(200)
		w.Write([]byte("partial"))
		return true
	}
	if _, err := s.Get(context.Background(), "big"); err == nil || !strings.Contains(err.Error(), "larger") {
		t.Fatalf("get: %v", err)
	}
}

func TestS3BadKeysMakeNoRequest(t *testing.T) {
	f := newFakeS3()
	s := f.start(t, true)
	ctx := context.Background()
	for _, k := range []string{"", "/lead", "trail/", "a//b", "a/../b", "..", "a/./b", "nul\x00", "cr\r", "lf\n", "bad\xff", strings.Repeat("k", 1025)} {
		calls := []error{
			s.Put(ctx, k, nil),
			s.Delete(ctx, k),
			s.Copy(ctx, k, "ok"),
			s.Copy(ctx, "ok", k),
		}
		_, err := s.Get(ctx, k)
		calls = append(calls, err)
		_, err = s.Head(ctx, k)
		calls = append(calls, err)
		for i, err := range calls {
			if err == nil {
				t.Errorf("key %q call %d accepted", k, i)
			}
		}
	}
	if _, err := s.List(ctx, "p\n"); err == nil {
		t.Error("list prefix with LF accepted")
	}
	if n := f.count(); n != 0 {
		t.Fatalf("%d requests sent for bad keys", n)
	}
}

func TestNewS3Validation(t *testing.T) {
	good := S3Config{Endpoint: "https://storage.example.com", Region: "auto", Bucket: "my-bucket", AccessKey: "AK", SecretKey: "SK"}
	if s, err := NewS3(good); err != nil || s.http.Timeout != 30*time.Second {
		t.Fatalf("good config: %v", err)
	}
	for name, mut := range map[string]func(*S3Config){
		"no scheme":   func(c *S3Config) { c.Endpoint = "storage.example.com" },
		"ftp":         func(c *S3Config) { c.Endpoint = "ftp://storage.example.com" },
		"path":        func(c *S3Config) { c.Endpoint = "https://storage.example.com/x" },
		"query":       func(c *S3Config) { c.Endpoint = "https://storage.example.com?a=b" },
		"no region":   func(c *S3Config) { c.Region = "" },
		"no bucket":   func(c *S3Config) { c.Bucket = "" },
		"bad bucket":  func(c *S3Config) { c.Bucket = "My_Bucket" },
		"no access":   func(c *S3Config) { c.AccessKey = "" },
		"no secret":   func(c *S3Config) { c.SecretKey = "" },
		"user in url": func(c *S3Config) { c.Endpoint = "https://u:p@storage.example.com" },
	} {
		c := good
		mut(&c)
		if _, err := NewS3(c); err == nil {
			t.Errorf("%s accepted", name)
		} else if strings.Contains(err.Error(), "SK") && name != "no secret" {
			t.Errorf("%s: error mentions secret: %v", name, err)
		}
	}
}

func TestParseListXML(t *testing.T) {
	doc := `<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>b</Name>
<Contents><Key>a &amp; b</Key><LastModified>2009-10-12T17:50:30.000Z</LastModified><Size>434234</Size></Contents>
<Contents><Key>c</Key><LastModified>2009-10-12T17:50:31Z</LastModified><Size>0</Size></Contents>
<IsTruncated>true</IsTruncated><NextContinuationToken>1ueGcxLPRx1Tr/XYExHnhbYLgveDs2J/wm36Hy4vbOwM=</NextContinuationToken></ListBucketResult>`
	objs, trunc, next, err := parseListXML([]byte(doc))
	if err != nil || !trunc || next != "1ueGcxLPRx1Tr/XYExHnhbYLgveDs2J/wm36Hy4vbOwM=" || len(objs) != 2 ||
		objs[0].Key != "a & b" || objs[0].Size != 434234 || objs[0].LastModified.Unix() != 1255369830 {
		t.Fatalf("%+v %v %q %v", objs, trunc, next, err)
	}
	enc := `<ListBucketResult><EncodingType>url</EncodingType><Contents><Key>a%20b%2Bc</Key><LastModified>2009-10-12T17:50:30Z</LastModified><Size>1</Size></Contents></ListBucketResult>`
	if objs, _, _, err := parseListXML([]byte(enc)); err != nil || objs[0].Key != "a b+c" {
		t.Fatalf("url encoding: %+v %v", objs, err)
	}
	for _, bad := range []string{"", "<Error><Code>X</Code></Error>", "<ListBucketResult><Contents><Key>k</Key><LastModified>nope</LastModified></Contents></ListBucketResult>",
		"<ListBucketResult><Contents><Key>k</Key><LastModified>2009-10-12T17:50:30Z</LastModified><Size>-1</Size></Contents></ListBucketResult>"} {
		if _, _, _, err := parseListXML([]byte(bad)); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

func FuzzListXML(f *testing.F) {
	f.Add([]byte(`<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Contents><Key>a</Key><LastModified>2009-10-12T17:50:30.000Z</LastModified><Size>1</Size></Contents><IsTruncated>true</IsTruncated><NextContinuationToken>t</NextContinuationToken></ListBucketResult>`))
	f.Add([]byte(`<ListBucketResult><EncodingType>url</EncodingType><Contents><Key>%zz</Key></Contents></ListBucketResult>`))
	f.Add([]byte(`<Error><Code>NoSuchBucket</Code></Error>`))
	f.Fuzz(func(t *testing.T, data []byte) {
		objs, _, _, err := parseListXML(data)
		if err != nil {
			return
		}
		for _, o := range objs {
			if o.Size < 0 {
				t.Fatalf("negative size accepted: %+v", o)
			}
		}
	})
}

func FuzzURIEncode(f *testing.F) {
	f.Add("dir/a b+c=d&e")
	f.Add("ñandú/日本語/%41~")
	f.Add("\xff\x00/")
	f.Fuzz(func(t *testing.T, s string) {
		for _, slash := range []bool{false, true} {
			enc := uriEncode(s, slash)
			for i := 0; i < len(enc); i++ {
				c := enc[i]
				ok := c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || strings.IndexByte("-._~%", c) >= 0 || (!slash && c == '/')
				if !ok {
					t.Fatalf("uriEncode(%q, %v) = %q has %q", s, slash, enc, c)
				}
			}
			dec, err := url.PathUnescape(enc)
			if err != nil || dec != s {
				t.Fatalf("round trip %q -> %q -> %q, %v", s, enc, dec, err)
			}
			if enc != testEscape(s, slash) {
				t.Fatalf("encoders disagree on %q", s)
			}
		}
	})
}

// Many reads at once, again and again, go over the connections they have.
func TestS3KeepsItsConnections(t *testing.T) {
	var opened atomic.Int64
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		time.Sleep(20 * time.Millisecond)
		_, _ = w.Write(make([]byte, 4096))
	}))
	srv.Config.ConnState = func(_ net.Conn, s http.ConnState) {
		if s == http.StateNew {
			opened.Add(1)
		}
	}
	srv.Start()
	defer srv.Close()
	s, err := NewS3(S3Config{Endpoint: srv.URL, Region: "auto", Bucket: testBucket, AccessKey: testAccess, SecretKey: testSecret, PathStyle: true})
	if err != nil {
		t.Fatal(err)
	}
	defer s.http.CloseIdleConnections()
	for range 10 {
		var wg sync.WaitGroup
		for range idleConns {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if _, err := s.Get(context.Background(), "parts/a"); err != nil {
					t.Error(err)
				}
			}()
		}
		wg.Wait()
	}
	if n := opened.Load(); n > 2*idleConns {
		t.Fatalf("%d connections for %d reads at once", n, idleConns)
	}
}

package flowtest_test

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"plainbrowser.com/server/internal/ids"
)

// The direct upload as apps 1.0 and 1.1.0 use it, request by request: the
// status, every header and every body member stay what testdata/direct-upload.txt
// records. It was recorded on the server from before uploads in parts; what each
// run makes new (ids, signed addresses, request ids) is replaced by a name.
// PLAIN_RECORD=1 records it again.
func TestDirectUploadOfReleasedApps(t *testing.T) {
	e := newDeviceEnv(t)
	e.gateOff()
	ana, _, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	e.friends(ana, ben)
	conv := e.dmChat(ana, ad, ben).id
	var out strings.Builder
	known := map[string]string{conv.String(): "<conversation>"}
	random := regexp.MustCompile(`[0-9a-f]{32}`)
	clean := func(s string) string {
		for id, name := range known {
			s = strings.ReplaceAll(s, id, name)
		}
		return random.ReplaceAllString(s, "<random>")
	}
	do := func(title, method, path, token, key, body string) map[string]any {
		t.Helper()
		var rd io.Reader
		if body != "" {
			rd = strings.NewReader(body)
		}
		req, err := http.NewRequest(method, e.base+path, rd)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Plain-Client", "ios/412/1")
		req.Header.Set("Authorization", "Bearer "+token)
		if key != "" {
			req.Header.Set("Idempotency-Key", key)
		}
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		raw, _ := io.ReadAll(res.Body)
		var answer map[string]any
		_ = json.Unmarshal(raw, &answer)
		if id, ok := answer["attachment_id"].(string); ok {
			known[id] = "<attachment>"
		}
		fmt.Fprintf(&out, "== %s\n%s %s\n%d\n", title, method, clean(path), res.StatusCode)
		var headers []string
		for name, values := range res.Header {
			value := strings.Join(values, ", ")
			if name == "Date" || name == "Plain-Request-Id" {
				value = "<new>"
			}
			headers = append(headers, name+": "+value)
		}
		slices.Sort(headers)
		fmt.Fprintf(&out, "%s\n%s\n\n", strings.Join(headers, "\n"), clean(string(raw)))
		return answer
	}
	reserve := func(bl blob) string {
		return fmt.Sprintf(`{"conversation_id":"%s","kind":"%s","sha256":"%s","size":%d}`, conv, bl.req["kind"], bl.req["sha256"], len(bl.body))
	}
	for _, kind := range []string{"image", "video", "card_image"} {
		bl := newBlob(conv, kind, 4096, 7)
		key := ids.NewV7(e.clock.Now()).String()
		a := do(kind+": reserve", "POST", "/v1/attachments", atok, key, reserve(bl))
		id := a["attachment_id"].(string)
		do(kind+": the same reserve again", "POST", "/v1/attachments", atok, key, reserve(bl))
		do(kind+": finalize before the upload", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
		up := a["upload"].(map[string]any)
		headers := map[string]string{}
		for k, v := range up["headers"].(map[string]any) {
			headers[k] = v.(string)
		}
		if err := e.bucket.Upload(up["url"].(string), headers, bl.body); err != nil {
			t.Fatal(err)
		}
		do(kind+": finalize", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
		do(kind+": finalize again", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
		do(kind+": download", "GET", "/v1/attachments/"+id, btok, "", "")
		do(kind+": finalize by another account", "POST", "/v1/attachments/"+id+"/finalize", btok, "", "")
	}
	// Refusals.
	do("too large", "POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()).String(),
		strings.Replace(reserve(newBlob(conv, "image", 1, 1)), `"size":1`, `"size":26214401`, 1))
	bl := newBlob(conv, "image", 64, 9)
	a := do("wrong bytes: reserve", "POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()).String(), reserve(bl))
	id := a["attachment_id"].(string)
	if err := e.bucket.Put(t.Context(), e.text(`SELECT staging_key FROM attachments WHERE id = $1`, id), make([]byte, 64)); err != nil {
		t.Fatal(err)
	}
	do("wrong bytes: finalize", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
	do("wrong bytes: finalize again", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
	do("wrong bytes: download", "GET", "/v1/attachments/"+id, btok, "", "")
	e.exec(`UPDATE upload_counters SET n = 200`)
	do("day quota", "POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()).String(), reserve(bl))
	e.clock.Advance(time.Second)

	const file = "testdata/direct-upload.txt"
	if os.Getenv("PLAIN_RECORD") != "" {
		if err := os.MkdirAll("testdata", 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, []byte(out.String()), 0o644); err != nil {
			t.Fatal(err)
		}
		t.Logf("recorded:\n%s", out.String())
		return
	}
	want, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	got, exp := strings.Split(out.String(), "\n"), strings.Split(string(want), "\n")
	for i := range max(len(got), len(exp)) {
		if i >= len(got) || i >= len(exp) || got[i] != exp[i] {
			t.Fatalf("line %d differs from %s\n got %q\nwant %q", i+1, file, slices.Concat(got, []string{""})[min(i, len(got))], slices.Concat(exp, []string{""})[min(i, len(exp))])
		}
	}
}

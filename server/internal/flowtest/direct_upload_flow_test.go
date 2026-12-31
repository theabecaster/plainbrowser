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
	ana, anaPK, atok := e.signUp("ana")
	ad := ana.first(atok)
	ben, _, btok := e.signUp("ben")
	ben.first(btok)
	cat, _, ctok := e.signUp("cat")
	cat.first(ctok)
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
	// kept is what the cleanup left of an upload, and of the day's quota.
	kept := func(title, id string) {
		t.Helper()
		objects, err := e.bucket.List(t.Context(), "")
		if err != nil {
			t.Fatal(err)
		}
		row := "none"
		if e.count(`SELECT count(*) FROM attachments WHERE id = $1`, id) == 1 {
			row = e.text(`SELECT concat_ws(' ', state, 'account', account_id IS NOT NULL, 'staging gone', staging_gone_at IS NOT NULL,
				'objects gone', objects_gone_at IS NOT NULL) FROM attachments WHERE id = $1`, id)
		}
		fmt.Fprintf(&out, "== %s\nrow: %s\nobjects: %d\nquota: %s\n\n", title, row, len(objects),
			e.text(`SELECT coalesce(string_agg(n || ' of ' || bytes || ' bytes', ', ' ORDER BY day), 'none') FROM upload_counters`))
	}
	pass := func(d time.Duration, jobs ...string) {
		t.Helper()
		e.clock.Advance(d)
		for _, token := range []string{atok, btok, ctok} {
			e.bindAlive(token)
		}
		for _, job := range jobs {
			e.run(job)
		}
	}
	events := e.open(btok, 0, false)
	events.want("meta")
	events.want("row") // the chat itself
	for _, kind := range []string{"image", "video", "card_image"} {
		bl := newBlob(conv, kind, 4096, 7)
		key := ids.NewV7(e.clock.Now()).String()
		a := do(kind+": reserve", "POST", "/v1/attachments", atok, key, reserve(bl))
		id := a["attachment_id"].(string)
		do(kind+": the same reserve again", "POST", "/v1/attachments", atok, key, reserve(bl))
		do(kind+": download before it is final", "GET", "/v1/attachments/"+id, btok, "", "")
		do(kind+": download before it is final, by its sender", "GET", "/v1/attachments/"+id, atok, "", "")
		do(kind+": download before it is final, by an outsider", "GET", "/v1/attachments/"+id, ctok, "", "")
		do(kind+": finalize before the upload", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
		do(kind+": download after that finalize", "GET", "/v1/attachments/"+id, btok, "", "")
		up := a["upload"].(map[string]any)
		headers := map[string]string{}
		for k, v := range up["headers"].(map[string]any) {
			headers[k] = v.(string)
		}
		if err := e.bucket.Upload(up["url"].(string), headers, bl.body); err != nil {
			t.Fatal(err)
		}
		do(kind+": download between upload and finalize", "GET", "/v1/attachments/"+id, btok, "", "")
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
	counters := e.text(`SELECT n::text FROM upload_counters`)
	e.exec(`UPDATE upload_counters SET n = 200`)
	do("day quota", "POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()).String(), reserve(bl))
	e.exec(`UPDATE upload_counters SET n = $1::text::bigint`, counters)
	// Nobody's stream hears of a direct upload.
	events.quiet(300 * time.Millisecond)
	events.cancel()

	// Never finished: one asked for by the reader, one also by a finalize.
	key := ids.NewV7(e.clock.Now()).String()
	id = do("never finished: reserve", "POST", "/v1/attachments", atok, key, reserve(bl))["attachment_id"].(string)
	tried := do("tried and never finished: reserve", "POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()).String(), reserve(bl))["attachment_id"].(string)
	do("tried and never finished: finalize", "POST", "/v1/attachments/"+tried+"/finalize", atok, "", "")
	do("never finished: download", "GET", "/v1/attachments/"+id, btok, "", "")
	for _, step := range []struct {
		title string
		wait  time.Duration
		jobs  []string
	}{
		{"after 59 minutes", 59 * time.Minute, []string{"attachments"}},
		{"after the hour, before the cleanup", 61 * time.Second, nil},
		{"after the hour and the cleanup", 0, []string{"attachments"}},
		{"after the next cleanup", time.Minute, []string{"attachments", "sweep"}},
		{"a day later", 25 * time.Hour, []string{"attachments", "sweep"}},
	} {
		pass(step.wait, step.jobs...)
		for i, one := range []string{id, tried} {
			title := []string{"never finished, ", "tried and never finished, "}[i] + step.title
			do(title+": download", "GET", "/v1/attachments/"+one, btok, "", "")
			do(title+": download by its sender", "GET", "/v1/attachments/"+one, atok, "", "")
			if step.wait != 61*time.Second { // a finalize then would claim it again
				do(title+": finalize", "POST", "/v1/attachments/"+one+"/finalize", atok, "", "")
			}
			kept(title, one)
		}
		if step.wait == 59*time.Minute {
			do("never finished, "+step.title+": the same reserve again", "POST", "/v1/attachments", atok, key, reserve(bl))
		}
	}

	send := func(title string) string {
		t.Helper()
		a := do(title+": reserve", "POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()).String(), reserve(bl))
		id := a["attachment_id"].(string)
		headers := map[string]string{}
		for k, v := range a["upload"].(map[string]any)["headers"].(map[string]any) {
			headers[k] = v.(string)
		}
		if err := e.bucket.Upload(a["upload"].(map[string]any)["url"].(string), headers, bl.body); err != nil {
			t.Fatal(err)
		}
		return id
	}
	// Uploaded, and finalized only after the hour.
	id = send("late finalize")
	pass(61 * time.Minute)
	do("late finalize: download before", "GET", "/v1/attachments/"+id, btok, "", "")
	do("late finalize: finalize", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
	do("late finalize: download", "GET", "/v1/attachments/"+id, btok, "", "")
	pass(30*24*time.Hour, "attachments")
	do("after 30 days: download", "GET", "/v1/attachments/"+id, btok, "", "")
	do("after 30 days: finalize", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
	kept("after 30 days", id)

	// Blocked, then deleted, with one upload final and one open.
	id = send("block")
	do("block: finalize", "POST", "/v1/attachments/"+id+"/finalize", atok, "", "")
	open := send("block, open")
	e.want(e.call("PUT", "/v1/blocks/"+ana.account.String(), btok, nil), 204, "")
	do("blocked: download", "GET", "/v1/attachments/"+id, btok, "", "")
	do("blocked: download of the open one", "GET", "/v1/attachments/"+open, btok, "", "")
	do("blocked: reserve", "POST", "/v1/attachments", atok, ids.NewV7(e.clock.Now()).String(), reserve(bl))
	e.want(e.call("DELETE", "/v1/blocks/"+ana.account.String(), btok, nil), 204, "")
	e.passkeyReauth(anaPK, atok)
	e.want(e.call("POST", "/v1/account/delete", atok, map[string]any{}), 200, "")
	for i, one := range []string{id, open} {
		name := []string{"account deleted, final", "account deleted, open"}[i]
		do(name+": download", "GET", "/v1/attachments/"+one, btok, "", "")
		kept(name, one)
	}
	e.run("attachments")
	do("account deleted, after the cleanup: download", "GET", "/v1/attachments/"+id, btok, "", "")
	kept("account deleted, after the cleanup", id)
	kept("account deleted, open, after the cleanup", open)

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

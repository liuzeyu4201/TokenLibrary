package api_test

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"

	"github.com/google/uuid"
	"tokenlibrary/internal/api"
	"tokenlibrary/internal/jobs"
	"tokenlibrary/internal/storage"
)

func TestHomeAI(t *testing.T) {
	f := newSyncFixture(t)
	// The default and public deployments must never register this interface.
	res := get(t, f.url+"/api/v1/ai/items", f.token, f.epoch)
	if res.StatusCode != 404 {
		t.Fatal("unexpected public API")
	}
	res.Body.Close()
	cfg := f.s.Cfg
	cfg.HomeAPI = true
	app := api.New(cfg, f.s, &jobs.Runner{S: f.s})
	ts := httptest.NewServer(app)
	defer ts.Close()
	request := func(method, path, body string, headers ...string) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+"/api/v1/ai"+path, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		req.SetBasicAuth("token", "local-dev-pass")
		req.Header.Set("Content-Type", "application/json")
		for i := 0; i < len(headers); i += 2 {
			req.Header.Set(headers[i], headers[i+1])
		}
		res, err := ts.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return res
	}
	f.decode(request("GET", "/items", "", "Authorization", ""), 401)
	f.decode(request("GET", "/items", "", "Authorization", "Basic dG9rZW46YmFk"), 401)
	f.decode(request("GET", "/items", "", "Origin", "https://somewhere.invalid"), 403)
	if f.decode(request("GET", "/meta", ""), 200)["rootId"] != f.root {
		t.Fatal("wrong library")
	}
	f.decode(request("GET", "/items", "", "Authorization", "Basic dG9rZW46YmFk"), 401)
	f.decode(request("GET", "/items?limit=200", ""), 422)
	f.decode(request("POST", "/items", `{"name":"xyz","unknown":1}`), 422)
	f.decode(request("POST", "/items", `{"name":"a"}{}`), 422)
	f.decode(request("POST", "/items", `{"name":"a"}`, "Content-Type", "text/plain"), 415)
	f.decode(request("DELETE", "/items/"+f.root, ""), 422)
	folder := f.decode(request("POST", "/items", `{"kind":"folder","name":"读书笔记"}`), 201)["objectId"].(string)
	key := uuid.NewString()
	note := fmt.Sprintf(`{"name":"first.md","markdownSource":"初稿 80%%","parentId":%q,"metadata":{"authors":["叶"],"tags":["历史"],"title":"隋唐"}}`, folder)
	create := f.decode(request("POST", "/items", note, "Idempotency-Key", key), 201)
	id := create["objectId"].(string)
	item := "/items/" + id
	replay := f.decode(request("POST", "/items", note, "Idempotency-Key", key), 201)
	if replay["replayed"] != true || replay["objectId"] != id {
		t.Fatal("create replay failed")
	}
	f.decode(request("POST", "/items", `{"name":"other"}`, "Idempotency-Key", key), 409)
	f.decode(request("POST", "/items", note), 409)
	f.decode(request("DELETE", "/items/"+folder, ""), 409)
	for _, q := range []string{"初稿", "80%", "历史", "隋唐", "叶", "FIRST"} {
		list := f.decode(request("GET", "/items?kind=md&parentId="+folder+"&q="+url.QueryEscape(q), ""), 200)
		items := list["items"].([]any)
		if len(items) != 1 || items[0].(map[string]any)["id"] != id || items[0].(map[string]any)["markdownSource"] != nil {
			t.Fatalf("bad list for %q: %v", q, list)
		}
	}
	page := f.decode(request("GET", "/items?limit=1", ""), 200)
	if page["nextOffset"] != float64(1) {
		t.Fatal(page)
	}
	next := f.decode(request("GET", "/items?limit=1&offset=1", ""), 200)
	if next["nextOffset"] != nil || len(next["items"].([]any)) != 1 {
		t.Fatal(next)
	}
	initial := request("GET", item, "")
	if initial.Header.Get("ETag") != `"1"` {
		t.Fatal("missing etag")
	}
	if snapshotOf(t, f.decode(initial, 200))["markdownSource"] != "初稿 80%" {
		t.Fatal("read body")
	}
	patch := `{"name":"new.md","append":"，补充","metadata":{"title":"唐朝"}}`
	editKey := uuid.NewString()
	for i := 0; i < 2; i++ {
		res := request("PATCH", item, patch, "If-Match", `"1"`, "Idempotency-Key", editKey)
		updated := snapshotOf(t, f.decode(res, 200))
		if updated["revision"] != "2" || updated["markdownSource"] != "初稿 80%，补充" || updated["name"] != "new.md" || updated["metadata"].(map[string]any)["authors"] == nil {
			t.Fatal(updated)
		}
	}
	f.decode(request("PATCH", item, `{"markdownSource":"overwrite"}`, "If-Match", "1"), 412)
	f.decode(request("DELETE", item, "", "If-Match", "1"), 412)
	f.decode(request("PATCH", item, `{"append":"extra","markdownSource":"x"}`), 422)
	f.decode(request("PATCH", "/items/"+folder, `{"markdownSource":"x"}`), 422)
	f.decode(request("PATCH", item, `{"parentId":"root","markdownSource":"定稿"}`, "If-Match", "2"), 200)
	native := snapshotOf(t, f.decode(get(t, f.url+"/api/v1/objects/"+id, f.token, f.epoch), 200))
	if native["parentId"] != f.root || native["markdownSource"] != "定稿" {
		t.Fatal(native)
	}
	f.decode(request("DELETE", item, ""), 200)
	f.decode(request("PATCH", item, `{"append":"x"}`), 409)
	trash := f.decode(request("GET", "/items?state=trashed", ""), 200)
	if len(trash["items"].([]any)) != 1 {
		t.Fatal(trash)
	}
	restored := snapshotOf(t, f.decode(request("POST", item+"/restore", fmt.Sprintf(`{"parentId":%q}`, folder)), 200))
	if restored["state"] != "active" || restored["parentId"] != folder {
		t.Fatal(restored)
	}
	f.decode(request("DELETE", "/items/"+folder+"?recursive=true", ""), 200)
	list := f.decode(request("GET", "/items", ""), 200)
	if len(list["items"].([]any)) != 0 {
		t.Fatal(list)
	}
	f.decode(request("POST", "/items/"+folder+"/restore", ""), 200)
	current := snapshotOf(t, f.decode(request("GET", item, ""), 200))
	if current["state"] != "active" {
		t.Fatal("subtree restore")
	}
	// Two agents edit from one reading. Only one may commit a conditional
	// write. Without a precondition, both appends must survive.
	for _, conditional := range []bool{true, false} {
		status := make(chan int, 2)
		for _, body := range []string{`{"append":"A"}`, `{"append":"B"}`} {
			req := httptest.NewRequest("PATCH", "/api/v1/ai"+item, strings.NewReader(body))
			req.SetBasicAuth("token", "local-dev-pass")
			req.Header.Set("Content-Type", "application/json")
			if conditional {
				req.Header.Set("If-Match", current["revision"].(string))
			}
			go func() {
				rec := httptest.NewRecorder()
				app.ServeHTTP(rec, req)
				status <- rec.Code
			}()
		}
		codes := map[int]int{}
		codes[<-status]++
		codes[<-status]++
		if conditional && (codes[200] != 1 || codes[412] != 1) || !conditional && codes[200] != 2 {
			t.Fatal("concurrent edit responses", codes)
		}
	}
	after := snapshotOf(t, f.decode(request("PATCH", item, `{"metadata":{"tags":null}}`), 200))
	if _, present := after["metadata"].(map[string]any)["tags"]; present {
		t.Fatal("metadata key was not removed")
	}
	switch after["markdownSource"] {
	case "定稿AAB", "定稿ABA", "定稿BAB", "定稿BBA":
	default:
		t.Fatal("lost concurrent append", after["markdownSource"])
	}
	var sessions int
	if err := f.s.Pool.QueryRow(context.Background(), "SELECT count(*) FROM sessions").Scan(&sessions); err != nil || sessions != 1 {
		t.Fatal("unexpected auth sessions", sessions, err)
	}
	var data bytes.Buffer
	w := multipart.NewWriter(&data)
	file, err := w.CreateFormFile("file", "sample.pdf")
	if err != nil {
		t.Fatal(err)
	}
	io.WriteString(file, "%PDF-1.4\n%%EOF\n")
	w.Close()
	importKey := uuid.NewString()
	upload := func() map[string]any {
		return f.decode(request("POST", "/imports", data.String(), "Content-Type", w.FormDataContentType(), "Idempotency-Key", importKey), 201)
	}
	imported := upload()
	if again := upload(); again["replayed"] != true || again["objectId"] != imported["objectId"] {
		t.Fatal("unexpected PDF upload replay")
	}
	blob := snapshotOf(t, imported)["pdfBlobId"].(string)
	book := "/items/" + imported["objectId"].(string)
	updated := snapshotOf(t, f.decode(request("PATCH", book, `{"metadata":{"category":"book","title":"新书"}}`), 200))
	if updated["pdfBlobId"] != blob || updated["metadata"].(map[string]any)["title"] != "新书" {
		t.Fatal("expected catalog changes to preserve the PDF")
	}
	f.decode(request("PATCH", book, `{"append":"text"}`), 422)
	part := request("GET", "/blobs/"+blob, "", "Range", "bytes=0-4")
	descriptor, err := base64.StdEncoding.DecodeString(part.Header.Get("X-TokenLibrary-Blob"))
	var ref storage.Blob
	if err != nil || json.Unmarshal(descriptor, &ref) != nil || ref.Version != 1 || ref.LibraryID != f.s.LibID ||
		ref.BlobID.String() != blob || ref.SHA256 != part.Header.Get("X-Content-SHA256") || ref.Size <= 5 || ref.MIME != "application/pdf" {
		t.Fatal("missing or incorrect complete blob descriptor on partial response")
	}
	if raw := read(t, part); part.StatusCode != 206 || raw != "%PDF-" {
		t.Fatalf("blob status=%d %s", part.StatusCode, raw)
	}
	var epub bytes.Buffer
	z := zip.NewWriter(&epub)
	for path, body := range map[string]string{
		"mimetype":               "application/epub+zip",
		"META-INF/container.xml": `<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>`,
		"book.opf":               `<package><metadata><title>河岸</title><creator>小林</creator></metadata><manifest><item id="ch" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="ch"/></spine></package>`,
		"a.xhtml":                `<html><body><p>正文</p></body></html>`,
	} {
		entry, err := z.Create(path)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = io.WriteString(entry, body); err != nil {
			t.Fatal(err)
		}
	}
	if err := z.Close(); err != nil {
		t.Fatal(err)
	}
	sendBook := func(raw []byte, status int) map[string]any {
		var payload bytes.Buffer
		form := multipart.NewWriter(&payload)
		part, err := form.CreateFormFile("file", "river.epub")
		if err != nil {
			t.Fatal(err)
		}
		part.Write(raw)
		form.Close()
		return f.decode(request("POST", "/imports", payload.String(), "Content-Type", form.FormDataContentType(), "Idempotency-Key", uuid.NewString()), status)
	}
	sendBook([]byte("not epub"), 422)
	created := sendBook(epub.Bytes(), 201)
	snapshot := snapshotOf(t, created)
	epubID, ok := snapshot["epubBlobId"].(string)
	if !ok || snapshot["kind"] != "epub" || snapshot["metadata"].(map[string]any)["title"] != "河岸" {
		t.Fatal(snapshot)
	}
	updatedBook := snapshotOf(t, f.decode(request("PATCH", "/items/"+created["objectId"].(string), `{"metadata":{"readingPositions":[{"deviceID":"mac","pageIndex":0,"epub":{"path":"a.xhtml","block":7,"blockCount":10}}]}}`), 200))
	if updatedBook["epubBlobId"] != epubID || updatedBook["pdfBlobId"] != nil {
		t.Fatal(updatedBook)
	}
	f.decode(request("GET", "/items?kind=epub", ""), 200)
	if original := read(t, request("GET", "/blobs/"+epubID, "")); original != epub.String() {
		t.Fatal("EPUB bytes changed")
	}
	if err := f.s.SetMaintenance(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	f.decode(request("POST", "/items", `{"name":"paused"}`), 503)
	f.decode(request("GET", "/items", ""), 200)
}

func TestHomeSchema(t *testing.T) {
	f := newSyncFixture(t)
	cfg := f.s.Cfg
	cfg.HomeAPI = true
	app := api.New(cfg, f.s, &jobs.Runner{S: f.s})
	rec := httptest.NewRecorder()
	req := httptest.NewRequest("GET", "/api/v1/ai/openapi.json", nil)
	req.SetBasicAuth("token", "local-dev-pass")
	app.ServeHTTP(rec, req)
	var doc struct{ Paths map[string]map[string]any }
	if rec.Code != 200 || json.Unmarshal(rec.Body.Bytes(), &doc) != nil {
		t.Fatal("invalid schema")
	}
	for _, route := range app.Routes() {
		if !strings.HasPrefix(route.Path, "/api/v1/ai/") || strings.HasSuffix(route.Path, "openapi.json") {
			continue
		}
		path := strings.ReplaceAll(strings.TrimPrefix(route.Path, "/api/v1/ai"), ":id", "{id}")
		if doc.Paths[path][strings.ToLower(route.Method)] == nil {
			t.Errorf("missing %s %s", route.Method, path)
		}
	}
}

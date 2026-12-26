package api

import (
	"archive/zip"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"tokenlibrary/internal/extsource"
	"tokenlibrary/internal/jobs"
	"tokenlibrary/internal/testdb"
)

func makeTestEPUB(t *testing.T, drm bool) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	add := func(name, content string) {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = w.Write([]byte(content))
	}
	add("mimetype", "application/epub+zip")
	add("META-INF/container.xml", `<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>`)
	add("OEBPS/content.opf", `<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>External EPUB Title</dc:title>
    <dc:creator>Grace Hopper</dc:creator>
  </metadata>
  <manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest>
  <spine><itemref idref="c1"/></spine>
</package>`)
	add("OEBPS/c1.xhtml", `<html xmlns="http://www.w3.org/1999/xhtml"><body><p>Chapter 1</p></body></html>`)
	if drm {
		add("META-INF/encryption.xml", `<encryption/>`)
	}
	_ = zw.Close()
	return buf.Bytes()
}

// 1x1 PNG pixel for cover proxy test.
var tinyPNG = []byte{
	0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
	0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
	0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
	0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
	0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
	0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
}

func TestExternalSourcesEndToEndPDFAndEPUB(t *testing.T) {
	st, cfg := testdb.Start(t)
	defer st.Close()

	samplePDF := []byte("%PDF-1.7\n1 0 obj << /Type /Catalog >> endobj\n%%EOF\n")
	validEPUB := makeTestEPUB(t, false)
	drmEPUB := makeTestEPUB(t, true)

	const opdsUser, opdsPass = "reader", "secret-pass"
	opdsSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u, p, ok := r.BasicAuth()
		if !ok || u != opdsUser || p != opdsPass {
			w.Header().Set("WWW-Authenticate", `Basic realm="OPDS"`)
			w.WriteHeader(401)
			return
		}
		switch r.URL.Path {
		case "/opds":
			w.Header().Set("Content-Type", "application/atom+xml; charset=utf-8")
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/">
  <title>Test Library OPDS</title>
  <link rel="search" type="application/atom+xml" href="/opds/search?q={searchTerms}"/>
  <entry>
    <id>urn:isbn:9780262033848</id>
    <title>Introduction to Algorithms</title>
    <author><name>Thomas H. Cormen</name></author>
    <dc:issued>2009</dc:issued>
    <summary>Classic algorithms textbook.</summary>
    <link rel="http://opds-spec.org/image/thumbnail" type="image/png" href="/cover.png"/>
    <link rel="http://opds-spec.org/acquisition" type="application/pdf" href="/dl/clrs.pdf"/>
    <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/dl/clrs.epub"/>
  </entry>
  <entry>
    <id>drm-book-1</id>
    <title>Locked Book</title>
    <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/dl/locked.epub"/>
  </entry>
</feed>`))
		case "/opds/search":
			w.Header().Set("Content-Type", "application/atom+xml; charset=utf-8")
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/">
  <title>Search Results</title>
  <entry>
    <id>urn:isbn:9780262033848</id>
    <title>Introduction to Algorithms</title>
    <author><name>Thomas H. Cormen</name></author>
    <dc:issued>2009</dc:issued>
    <link rel="http://opds-spec.org/acquisition" type="application/pdf" href="/dl/clrs.pdf"/>
    <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/dl/clrs.epub"/>
  </entry>
</feed>`))
		case "/cover.png":
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write(tinyPNG)
		case "/dl/clrs.pdf":
			w.Header().Set("Content-Type", "application/pdf")
			_, _ = w.Write(samplePDF)
		case "/dl/clrs.epub":
			w.Header().Set("Content-Type", "application/epub+zip")
			_, _ = w.Write(validEPUB)
		case "/dl/locked.epub":
			w.Header().Set("Content-Type", "application/epub+zip")
			_, _ = w.Write(drmEPUB)
		default:
			http.NotFound(w, r)
		}
	}))
	defer opdsSrv.Close()

	cfg.HomeAPI = true
	cfg.ExternalSourcesAllowLANCIDRs = []string{"127.0.0.1/32"}
	cfg.ExternalSourcesSecretKey = "test-external-secret-key-2026"
	st.Cfg = cfg

	engine, stopAPI := NewServer(cfg, st, &jobs.Runner{S: st}, extsource.ManagerOptions{ArxivMinInterval: 0})
	t.Cleanup(stopAPI)
	ts := httptest.NewServer(engine)
	defer ts.Close()

	// Login to get bearer session token.
	loginReq, _ := http.NewRequest("POST", ts.URL+"/api/v1/auth/login", strings.NewReader(`{"username":"token","password":"local-dev-pass","deviceId":"`+uuid.NewString()+`","deviceName":"MacTest","platform":"macos"}`))
	loginReq.Header.Set("Content-Type", "application/json")
	loginResp, err := http.DefaultClient.Do(loginReq)
	if err != nil || loginResp.StatusCode != 200 {
		t.Fatalf("login failed: err=%v status=%v", err, loginResp)
	}
	var loginEnv struct {
		Data struct {
			SessionToken string `json:"sessionToken"`
			Epoch        string `json:"epoch"`
		} `json:"data"`
	}
	_ = json.NewDecoder(loginResp.Body).Decode(&loginEnv)
	loginResp.Body.Close()

	doJSON := func(method, path string, body any, extraHeaders map[string]string) (*http.Response, []byte) {
		t.Helper()
		var rdr io.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rdr = bytes.NewReader(b)
		}
		req, err := http.NewRequest(method, ts.URL+path, rdr)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+loginEnv.Data.SessionToken)
		req.Header.Set("X-Library-Epoch", loginEnv.Data.Epoch)
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		for k, v := range extraHeaders {
			req.Header.Set(k, v)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		return resp, raw
	}

	// 1. List sources -> built-in arXiv must be present.
	resp, raw := doJSON("GET", "/api/v1/sources", nil, nil)
	if resp.StatusCode != 200 || !strings.Contains(string(raw), `"kind":"arxiv"`) {
		t.Fatalf("expected builtin arxiv source: %d %s", resp.StatusCode, raw)
	}
	var listRes struct {
		Data struct {
			Items []extsource.Source `json:"items"`
		} `json:"data"`
	}
	_ = json.Unmarshal(raw, &listRes)
	arxivID := listRes.Data.Items[0].ID.String()

	// Deleting builtin arXiv must fail with 409.
	resp, raw = doJSON("DELETE", "/api/v1/sources/"+arxivID, nil, nil)
	if resp.StatusCode != 409 {
		t.Fatalf("expected 409 deleting builtin source, got %d %s", resp.StatusCode, raw)
	}

	// 2. Create authenticated OPDS source.
	resp, raw = doJSON("POST", "/api/v1/sources", map[string]any{
		"kind":     "opds",
		"name":     "家庭 Calibre",
		"baseUrl":  opdsSrv.URL + "/opds",
		"authType": "basic",
		"credentials": map[string]string{
			"username": opdsUser,
			"password": opdsPass,
		},
		"options": map[string]any{"allowHttp": true},
	}, nil)
	if resp.StatusCode != 201 {
		t.Fatalf("create source failed: %d %s", resp.StatusCode, raw)
	}
	if strings.Contains(string(raw), opdsPass) {
		t.Fatalf("response leaked credentials: %s", raw)
	}
	var created struct {
		Data extsource.Source `json:"data"`
	}
	_ = json.Unmarshal(raw, &created)
	srcID := created.Data.ID.String()
	if !created.Data.HasCredentials {
		t.Fatal("expected hasCredentials=true")
	}

	// 3. Test source connectivity.
	resp, raw = doJSON("POST", "/api/v1/sources/"+srcID+"/test", nil, nil)
	if resp.StatusCode != 200 || !strings.Contains(string(raw), `"ok":true`) {
		t.Fatalf("test source failed: %d %s", resp.StatusCode, raw)
	}

	// 4. Browse catalog & fetch cover proxy.
	resp, raw = doJSON("GET", "/api/v1/sources/"+srcID+"/browse", nil, nil)
	if resp.StatusCode != 200 {
		t.Fatalf("browse failed: %d %s", resp.StatusCode, raw)
	}
	var pageRes struct {
		Data extsource.CatalogPage `json:"data"`
	}
	_ = json.Unmarshal(raw, &pageRes)
	if len(pageRes.Data.Entries) != 2 {
		t.Fatalf("expected 2 entries, got %d", len(pageRes.Data.Entries))
	}
	clrs := pageRes.Data.Entries[0]
	locked := pageRes.Data.Entries[1]
	if clrs.CoverToken == "" || len(clrs.Acquisitions) != 2 {
		t.Fatalf("expected coverToken and 2 acquisitions: %+v", clrs)
	}

	resp, coverRaw := doJSON("GET", "/api/v1/sources/"+srcID+"/cover?coverToken="+clrs.CoverToken, nil, nil)
	if resp.StatusCode != 200 || resp.Header.Get("Content-Type") != "image/png" || !bytes.Equal(coverRaw, tinyPNG) {
		t.Fatalf("cover proxy failed: status=%d ct=%q len=%d", resp.StatusCode, resp.Header.Get("Content-Type"), len(coverRaw))
	}

	// Helper to wait for download terminal state.
	waitJob := func(jobID string) extsource.DownloadJob {
		t.Helper()
		deadline := time.Now().Add(10 * time.Second)
		for time.Now().Before(deadline) {
			r, b := doJSON("GET", "/api/v1/external-downloads/"+jobID, nil, nil)
			if r.StatusCode != 200 {
				t.Fatalf("get download %s failed: %d %s", jobID, r.StatusCode, b)
			}
			var jr struct {
				Data extsource.DownloadJob `json:"data"`
			}
			_ = json.Unmarshal(b, &jr)
			if !jr.Data.IsActive() {
				return jr.Data
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Fatalf("download %s timed out", jobID)
		return extsource.DownloadJob{}
	}

	// 5. Enqueue PDF download + verify idempotency replay.
	var pdfTok, epubTok string
	for _, a := range clrs.Acquisitions {
		if a.Format == extsource.FormatPDF {
			pdfTok = a.AcquisitionToken
		} else if a.Format == extsource.FormatEPUB {
			epubTok = a.AcquisitionToken
		}
	}
	pdfIdem := uuid.NewString()
	resp, raw = doJSON("POST", "/api/v1/external-downloads", map[string]any{
		"acquisitionToken": pdfTok,
		"putInInbox":       true,
	}, map[string]string{"Idempotency-Key": pdfIdem})
	if resp.StatusCode != 202 {
		t.Fatalf("enqueue pdf failed: %d %s", resp.StatusCode, raw)
	}
	var pdfJobResp struct {
		Data extsource.DownloadJob `json:"data"`
	}
	_ = json.Unmarshal(raw, &pdfJobResp)

	// Replay with same Idempotency-Key -> 200 replayed.
	resp, raw = doJSON("POST", "/api/v1/external-downloads", map[string]any{
		"acquisitionToken": pdfTok,
		"putInInbox":       true,
	}, map[string]string{"Idempotency-Key": pdfIdem})
	if resp.StatusCode != 200 || !strings.Contains(string(raw), `"replayed":true`) {
		t.Fatalf("expected idempotent replay: %d %s", resp.StatusCode, raw)
	}

	donePDF := waitJob(pdfJobResp.Data.ID.String())
	if donePDF.State != extsource.StateCompleted || donePDF.ObjectID == nil || donePDF.BlobID == nil {
		t.Fatalf("PDF download did not complete: %+v", donePDF)
	}

	// Verify PDF object exists in sync API with full CatalogMetadata!
	resp, objRaw := doJSON("GET", "/api/v1/objects/"+donePDF.ObjectID.String(), nil, nil)
	if resp.StatusCode != 200 || !strings.Contains(string(objRaw), `"kind":"pdf"`) || !strings.Contains(string(objRaw), `"9780262033848"`) || !strings.Contains(string(objRaw), `"inbox":true`) {
		t.Fatalf("unexpected imported PDF object: %d %s", resp.StatusCode, objRaw)
	}

	// 6. Enqueue EPUB download -> verify createEPUB + epubBlobId!
	resp, raw = doJSON("POST", "/api/v1/external-downloads", map[string]any{
		"acquisitionToken": epubTok,
		"putInInbox":       false,
	}, map[string]string{"Idempotency-Key": uuid.NewString()})
	if resp.StatusCode != 202 {
		t.Fatalf("enqueue epub failed: %d %s", resp.StatusCode, raw)
	}
	var epubJobResp struct {
		Data extsource.DownloadJob `json:"data"`
	}
	_ = json.Unmarshal(raw, &epubJobResp)

	doneEPUB := waitJob(epubJobResp.Data.ID.String())
	if doneEPUB.State != extsource.StateCompleted || doneEPUB.ObjectID == nil {
		t.Fatalf("EPUB download did not complete: %+v", doneEPUB)
	}
	resp, objRaw = doJSON("GET", "/api/v1/objects/"+doneEPUB.ObjectID.String(), nil, nil)
	if resp.StatusCode != 200 || !strings.Contains(string(objRaw), `"kind":"epub"`) || !strings.Contains(string(objRaw), `"epubBlobId"`) {
		t.Fatalf("unexpected imported EPUB object: %d %s", resp.StatusCode, objRaw)
	}

	// 7. Re-search -> verify inLibrary match is annotated!
	resp, raw = doJSON("GET", "/api/v1/sources/"+srcID+"/search?q=algorithms", nil, nil)
	if resp.StatusCode != 200 || !strings.Contains(string(raw), `"inLibrary"`) {
		t.Fatalf("expected inLibrary match after import: %d %s", resp.StatusCode, raw)
	}

	// 8. Enqueue DRM-protected EPUB -> must fail cleanly with DRM_PROTECTED.
	resp, raw = doJSON("POST", "/api/v1/external-downloads", map[string]any{
		"acquisitionToken": locked.Acquisitions[0].AcquisitionToken,
	}, map[string]string{"Idempotency-Key": uuid.NewString()})
	if resp.StatusCode != 202 {
		t.Fatalf("enqueue locked epub failed: %d %s", resp.StatusCode, raw)
	}
	var drmJobResp struct {
		Data extsource.DownloadJob `json:"data"`
	}
	_ = json.Unmarshal(raw, &drmJobResp)
	doneDRM := waitJob(drmJobResp.Data.ID.String())
	if doneDRM.State != extsource.StateFailed || doneDRM.ErrorCode != "DRM_PROTECTED" || doneDRM.Retryable {
		t.Fatalf("expected DRM_PROTECTED non-retryable failure, got %+v", doneDRM)
	}

	// 9. Delete completed/failed download record.
	resp, _ = doJSON("DELETE", "/api/v1/external-downloads/"+doneDRM.ID.String(), nil, nil)
	if resp.StatusCode != 200 {
		t.Fatalf("delete download record failed: %d", resp.StatusCode)
	}

	// 10. Home AI API parity check (HTTP Basic).
	aiReq, _ := http.NewRequest("GET", ts.URL+"/api/v1/ai/sources", nil)
	aiReq.Header.Set("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("token:local-dev-pass")))
	aiResp, err := http.DefaultClient.Do(aiReq)
	if err != nil || aiResp.StatusCode != 200 {
		t.Fatalf("home AI /sources failed: err=%v status=%v", err, aiResp)
	}
	aiResp.Body.Close()

	// 11. Crash recovery check: simulate an interrupted downloading job and verify NewServer marks it retryable INTERRUPTED.
	interruptedID := uuid.New()
	_, err = st.Pool.Exec(t.Context(), `
		INSERT INTO external_downloads(
			id, library_id, epoch, source_id, source_kind, source_name, external_id,
			format, download_url, filename, target_parent_id, put_in_inbox, metadata, state)
		VALUES($1,$2,$3,$4,'opds','家庭 Calibre','recover-1','pdf',$5,'recover.pdf',$6,TRUE,'{}'::jsonb,'downloading')`,
		interruptedID, st.LibID, st.Epoch, created.Data.ID, opdsSrv.URL+"/dl/clrs.pdf", st.RootID)
	if err != nil {
		t.Fatalf("seed interrupted job: %v", err)
	}
	restartedEngine, stopRestarted := NewServer(cfg, st, &jobs.Runner{S: st}, extsource.ManagerOptions{ArxivMinInterval: 0})
	t.Cleanup(stopRestarted)
	restartedTS := httptest.NewServer(restartedEngine)
	defer restartedTS.Close()

	checkReq, _ := http.NewRequest("GET", restartedTS.URL+"/api/v1/external-downloads/"+interruptedID.String(), nil)
	checkReq.Header.Set("Authorization", "Bearer "+loginEnv.Data.SessionToken)
	checkResp, err := http.DefaultClient.Do(checkReq)
	if err != nil || checkResp.StatusCode != 200 {
		t.Fatalf("get recovered job failed: err=%v status=%v", err, checkResp)
	}
	var recJob struct {
		Data extsource.DownloadJob `json:"data"`
	}
	_ = json.NewDecoder(checkResp.Body).Decode(&recJob)
	checkResp.Body.Close()
	if recJob.Data.State != extsource.StateFailed || recJob.Data.ErrorCode != "INTERRUPTED" || !recJob.Data.Retryable {
		t.Fatalf("expected INTERRUPTED retryable job after restart, got %+v", recJob.Data)
	}

	// Retry the interrupted job and verify it completes cleanly!
	retryReq, _ := http.NewRequest("POST", restartedTS.URL+"/api/v1/external-downloads/"+interruptedID.String()+"/retry", nil)
	retryReq.Header.Set("Authorization", "Bearer "+loginEnv.Data.SessionToken)
	retryReq.Header.Set("X-Library-Epoch", loginEnv.Data.Epoch)
	retryResp, err := http.DefaultClient.Do(retryReq)
	if err != nil || retryResp.StatusCode != 202 {
		t.Fatalf("retry recovered job failed: err=%v status=%v", err, retryResp)
	}
	retryResp.Body.Close()

	deadline := time.Now().Add(10 * time.Second)
	for {
		r, _ := http.NewRequest("GET", restartedTS.URL+"/api/v1/external-downloads/"+interruptedID.String(), nil)
		r.Header.Set("Authorization", "Bearer "+loginEnv.Data.SessionToken)
		resp, err := http.DefaultClient.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		var j struct {
			Data extsource.DownloadJob `json:"data"`
		}
		_ = json.NewDecoder(resp.Body).Decode(&j)
		resp.Body.Close()
		if !j.Data.IsActive() {
			if j.Data.State != extsource.StateCompleted || j.Data.ObjectID == nil {
				t.Fatalf("retried job did not complete: %+v", j.Data)
			}
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("retried job timed out")
		}
		time.Sleep(50 * time.Millisecond)
	}
}

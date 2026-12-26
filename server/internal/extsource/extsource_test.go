package extsource

import (
	"archive/zip"
	"bytes"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

func buildSampleEPUB(t *testing.T, extraFiles map[string]string, opfOverride string) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	writeEntry := func(name, content string) {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write([]byte(content)); err != nil {
			t.Fatal(err)
		}
	}
	writeEntry("mimetype", "application/epub+zip")
	writeEntry("META-INF/container.xml", `<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>`)
	opf := opfOverride
	if opf == "" {
		opf = `<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Sample Flowable Book</dc:title>
    <dc:creator>Ada Lovelace</dc:creator>
    <dc:language>en</dc:language>
  </metadata>
  <manifest>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>`
	}
	writeEntry("OEBPS/content.opf", opf)
	writeEntry("OEBPS/ch1.xhtml", `<html xmlns="http://www.w3.org/1999/xhtml"><body><p>Hello world</p></body></html>`)
	for k, v := range extraFiles {
		writeEntry(k, v)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestSSRFProtection(t *testing.T) {
	policy, err := ParsePolicy(nil, "", 10_000_000)
	if err != nil {
		t.Fatal(err)
	}
	sc := NewSafeClient(policy)

	blocked := []struct {
		url       string
		allowHTTP bool
		wantCode  string
	}{
		{"https://127.0.0.1/opds", false, "SSRF_BLOCKED"},
		{"https://[::1]/opds", false, "SSRF_BLOCKED"},
		{"https://[::ffff:127.0.0.1]/opds", false, "SSRF_BLOCKED"},
		{"https://localhost/opds", false, "SSRF_BLOCKED"},
		{"https://10.0.0.5/opds", false, "SSRF_BLOCKED"},
		{"https://192.168.1.10/opds", false, "SSRF_BLOCKED"},
		{"https://172.16.0.1/opds", false, "SSRF_BLOCKED"},
		{"https://169.254.169.254/latest/meta-data", false, "SSRF_BLOCKED"},
		{"https://100.64.0.1/opds", false, "SSRF_BLOCKED"},
		{"http://example.com/opds", false, "HTTPS_REQUIRED"},
		{"file:///etc/passwd", true, "INVALID_URL"},
		{"https://user:pass@example.com/opds", false, "INVALID_URL"},
	}
	for _, tc := range blocked {
		_, err := sc.ValidateURL(tc.url, tc.allowHTTP)
		var te *TypedError
		if !errors.As(err, &te) || te.Code != tc.wantCode {
			t.Errorf("ValidateURL(%q, %v) = %v, want code %s", tc.url, tc.allowHTTP, err, tc.wantCode)
		}
	}

	if _, err := sc.ValidateURL("https://example.com/opds", false); err != nil {
		t.Fatalf("expected public HTTPS URL to pass, got %v", err)
	}
	if _, err := sc.ValidateURL("http://example.com/opds", true); err != nil {
		t.Fatalf("expected public HTTP URL with allowHTTP=true to pass, got %v", err)
	}

	lanPolicy, err := ParsePolicy([]string{"192.168.1.0/24", "127.0.0.1/32"}, "", 10_000_000)
	if err != nil {
		t.Fatal(err)
	}
	lanClient := NewSafeClient(lanPolicy)
	if _, err := lanClient.ValidateURL("http://192.168.1.42:8083/opds", false); err != nil {
		t.Fatalf("expected allowlisted LAN OPDS to pass, got %v", err)
	}
	if _, err := lanClient.ValidateURL("http://192.168.2.42:8083/opds", true); err == nil {
		t.Fatalf("expected non-allowlisted subnet to remain blocked")
	}
}

func TestRedirectStripsAuthOnCrossOrigin(t *testing.T) {
	var seenAuthOnTarget string
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenAuthOnTarget = r.Header.Get("Authorization")
		w.WriteHeader(200)
		_, _ = w.Write([]byte("ok"))
	}))
	defer target.Close()

	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") == "" {
			t.Errorf("expected Authorization on origin")
		}
		http.Redirect(w, r, target.URL+"/file", http.StatusFound)
	}))
	defer origin.Close()

	policy, _ := ParsePolicy([]string{"127.0.0.1/32"}, "", 10_000_000)
	sc := NewSafeClient(policy)
	src := Source{
		AuthType: AuthBearer,
		Creds:    &Credentials{Token: "top-secret"},
		Options:  SourceOptions{AllowHTTP: true},
	}
	resp, err := sc.FetchBytes(context.Background(), origin.URL+"/start", src, "*/*", 1024)
	if err != nil {
		t.Fatalf("FetchBytes failed: %v", err)
	}
	if string(resp.Body) != "ok" {
		t.Fatalf("unexpected body %q", string(resp.Body))
	}
	if seenAuthOnTarget != "" {
		t.Fatalf("Authorization header leaked across redirect origin: %q", seenAuthOnTarget)
	}
}

func TestSecretBoxAndTokenSigner(t *testing.T) {
	unconfigured := NewSecretBox("")
	if _, err := unconfigured.Encrypt(Credentials{Token: "abc"}); err == nil {
		t.Fatal("expected error encrypting without secret key")
	}

	box := NewSecretBox("super-secret-passphrase-for-tests")
	ct, err := box.Encrypt(Credentials{Username: "alice", Password: "p@ssword"})
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(ct, []byte("p@ssword")) {
		t.Fatal("ciphertext contains plaintext password")
	}
	got, err := box.Decrypt(ct)
	if err != nil {
		t.Fatal(err)
	}
	if got.Username != "alice" || got.Password != "p@ssword" {
		t.Fatalf("unexpected decrypted creds: %+v", got)
	}

	signer := NewTokenSigner("signer-key")
	tok, err := signer.Sign(SignedTokenPayload{
		Purpose:    PurposeAcquire,
		SourceID:   "src-1",
		URL:        "https://books.example/1.epub",
		Format:     FormatEPUB,
		ExternalID: "ext-1",
	})
	if err != nil {
		t.Fatal(err)
	}
	payload, err := signer.Verify(tok, PurposeAcquire, "src-1")
	if err != nil {
		t.Fatalf("verify failed: %v", err)
	}
	if payload.URL != "https://books.example/1.epub" || payload.Format != FormatEPUB {
		t.Fatalf("unexpected payload: %+v", payload)
	}
	if _, err := signer.Verify(tok, PurposeBrowse, "src-1"); err == nil {
		t.Fatal("expected purpose mismatch rejection")
	}
	if _, err := signer.Verify(tok, PurposeAcquire, "src-2"); err == nil {
		t.Fatal("expected sourceId mismatch rejection")
	}
	if _, err := signer.Verify(tok+"tamper", PurposeAcquire, "src-1"); err == nil {
		t.Fatal("expected tampered token rejection")
	}

	signer.now = func() time.Time { return time.Now().Add(time.Hour) }
	if _, err := signer.Verify(tok, PurposeAcquire, "src-1"); err == nil {
		t.Fatal("expected expired token rejection")
	}
}

func TestOPDS12FeedAndOpenSearch(t *testing.T) {
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/opds":
			w.Header().Set("Content-Type", "application/atom+xml; charset=utf-8")
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/">
  <title>Family Calibre OPDS</title>
  <link rel="search" type="application/opensearchdescription+xml" href="/opensearch.xml"/>
  <link rel="next" type="application/atom+xml" href="/opds?page=2"/>
  <entry>
    <id>nav-recent</id>
    <title>最新入库</title>
    <summary>&lt;p&gt;最近添加的图书&lt;/p&gt;</summary>
    <link rel="subsection" type="application/atom+xml;profile=opds-catalog;kind=acquisition" href="/opds/recent"/>
  </entry>
  <entry>
    <id>urn:isbn:978-0-13-235088-4</id>
    <title>Clean Code</title>
    <author><name>Robert C. Martin</name></author>
    <dc:issued>2008-08-01</dc:issued>
    <dc:publisher>Prentice Hall</dc:publisher>
    <summary>&lt;b&gt;A Handbook&lt;/b&gt; of Agile Software Craftsmanship.</summary>
    <category term="software" label="软件工程"/>
    <link rel="http://opds-spec.org/image/thumbnail" type="image/png" href="/covers/1.png"/>
    <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" length="123456" href="/books/clean.epub"/>
    <link rel="http://opds-spec.org/acquisition" type="application/pdf" length="654321" href="/books/clean.pdf"/>
  </entry>
</feed>`))
		case "/opensearch.xml":
			w.Header().Set("Content-Type", "application/opensearchdescription+xml")
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
  <Url type="application/atom+xml" template="/opds/search?q={searchTerms}&amp;page={startPage?}"/>
</OpenSearchDescription>`))
		case "/opds/search":
			if r.URL.Query().Get("q") != "clean" {
				t.Errorf("unexpected query %q", r.URL.RawQuery)
			}
			w.Header().Set("Content-Type", "application/atom+xml")
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Search: clean</title>
  <entry>
    <id>book-clean</id>
    <title>Clean Architecture</title>
    <author><name>Robert C. Martin</name></author>
    <link rel="http://opds-spec.org/acquisition" type="application/epub+zip" href="/books/arch.epub"/>
  </entry>
</feed>`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	policy, _ := ParsePolicy([]string{"127.0.0.1/32"}, "", 10_000_000)
	prov := NewOPDSProvider(NewSafeClient(policy))
	src := Source{ID: uuid.New(), Kind: KindOPDS, Name: "Calibre", BaseURL: srv.URL + "/opds", Options: SourceOptions{AllowHTTP: true}}

	tr, err := prov.Test(context.Background(), src)
	if err != nil {
		t.Fatalf("Test failed: %v", err)
	}
	if !tr.OK || tr.Protocol != "opds-1.2" || !tr.SupportsSearch || tr.EntryCount != 1 || tr.NavCount != 1 {
		t.Fatalf("unexpected TestResult: %+v", tr)
	}

	page, err := prov.Browse(context.Background(), src, "", "all")
	if err != nil {
		t.Fatalf("Browse failed: %v", err)
	}
	if len(page.Entries) != 1 || len(page.Navigation) != 1 {
		t.Fatalf("unexpected page counts: entries=%d nav=%d", len(page.Entries), len(page.Navigation))
	}
	entry := page.Entries[0]
	if entry.ISBN != "9780132350884" || entry.Year == nil || *entry.Year != 2008 {
		t.Fatalf("unexpected metadata: isbn=%q year=%v", entry.ISBN, entry.Year)
	}
	if entry.Abstract != "A Handbook of Agile Software Craftsmanship." {
		t.Fatalf("expected stripped HTML abstract, got %q", entry.Abstract)
	}
	if len(entry.Acquisitions) != 2 {
		t.Fatalf("expected 2 acquisitions (epub+pdf), got %d", len(entry.Acquisitions))
	}
	if page.RawNextURL != srv.URL+"/opds?page=2" {
		t.Fatalf("unexpected next URL: %q", page.RawNextURL)
	}

	pdfOnly, err := prov.Browse(context.Background(), src, "", "pdf")
	if err != nil {
		t.Fatal(err)
	}
	if len(pdfOnly.Entries) != 1 || len(pdfOnly.Entries[0].Acquisitions) != 1 || pdfOnly.Entries[0].Acquisitions[0].Format != FormatPDF {
		t.Fatalf("format filter pdf failed: %+v", pdfOnly.Entries)
	}

	searched, err := prov.Search(context.Background(), src, SearchRequest{Query: "clean", Format: "epub"})
	if err != nil {
		t.Fatalf("Search failed: %v", err)
	}
	if len(searched.Entries) != 1 || searched.Entries[0].Title != "Clean Architecture" {
		t.Fatalf("unexpected search results: %+v", searched.Entries)
	}
}

func TestOPDS20FeedAndSearch(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/opds+json")
		if strings.HasPrefix(r.URL.Path, "/search") {
			if r.URL.Query().Get("query") != "design" {
				t.Errorf("expected query=design, got %q", r.URL.RawQuery)
			}
			_, _ = w.Write([]byte(`{
				"metadata": {"title": "OPDS2 Search", "numberOfItems": 1},
				"publications": [{
					"metadata": {
						"title": {"en": "Designing Data-Intensive Applications"},
						"identifier": "urn:isbn:9781449373320",
						"author": [{"name": "Martin Kleppmann"}],
						"published": "2017-03-16"
					},
					"links": [
						{"rel": "http://opds-spec.org/acquisition", "href": "/dl/ddia.epub", "type": "application/epub+zip"}
					]
				}]
			}`))
			return
		}
		_, _ = w.Write([]byte(`{
			"metadata": {"title": "Standard Catalog"},
			"links": [
				{"rel": "self", "href": "/catalog.json", "type": "application/opds+json"},
				{"rel": "search", "href": "/search{?query}", "type": "application/opds+json", "templated": true}
			],
			"navigation": [
				{"title": "Featured", "href": "/featured.json", "type": "application/opds+json"}
			],
			"groups": [{
				"metadata": {"title": "New Releases", "numberOfItems": 1},
				"publications": [{
					"metadata": {
						"title": "The Art of Unix Programming",
						"author": "Eric S. Raymond",
						"published": "2003"
					},
					"links": [
						{"rel": ["http://opds-spec.org/acquisition/open-access"], "href": "/dl/taoup.pdf", "type": "application/pdf"}
					],
					"images": [{"href": "/img/taoup.jpg", "type": "image/jpeg"}]
				}]
			}]
		}`))
	}))
	defer srv.Close()

	policy, _ := ParsePolicy([]string{"127.0.0.1/32"}, "", 10_000_000)
	prov := NewOPDSProvider(NewSafeClient(policy))
	src := Source{ID: uuid.New(), Kind: KindOPDS, Name: "OPDS2", BaseURL: srv.URL + "/catalog.json", Options: SourceOptions{AllowHTTP: true}}

	tr, err := prov.Test(context.Background(), src)
	if err != nil {
		t.Fatalf("OPDS2 Test failed: %v", err)
	}
	if !tr.OK || tr.Protocol != "opds-2.0" || !tr.SupportsSearch || tr.EntryCount != 1 {
		t.Fatalf("unexpected OPDS2 TestResult: %+v", tr)
	}

	res, err := prov.Search(context.Background(), src, SearchRequest{Query: "design", Format: "all"})
	if err != nil {
		t.Fatalf("OPDS2 Search failed: %v", err)
	}
	if len(res.Entries) != 1 || res.Entries[0].ISBN != "9781449373320" || len(res.Entries[0].Authors) != 1 {
		t.Fatalf("unexpected OPDS2 search entry: %+v", res.Entries)
	}
}

func TestArxivProvider(t *testing.T) {
	var seenIDList, seenSearchQuery string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenIDList = r.URL.Query().Get("id_list")
		seenSearchQuery = r.URL.Query().Get("search_query")
		w.Header().Set("Content-Type", "application/atom+xml")
		_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:opensearch="http://a9.com/-/spec/opensearch/1.1/" xmlns:arxiv="http://arxiv.org/schemas/atom">
  <title>ArXiv Query</title>
  <opensearch:totalResults>42</opensearch:totalResults>
  <opensearch:startIndex>0</opensearch:startIndex>
  <opensearch:itemsPerPage>20</opensearch:itemsPerPage>
  <entry>
    <id>http://arxiv.org/abs/1706.03762v7</id>
    <published>2017-06-12T17:57:34Z</published>
    <title>Attention Is
      All You Need</title>
    <summary>We propose a new simple network architecture, the Transformer.</summary>
    <author><name>Ashish Vaswani</name></author>
    <author><name>Noam Shazeer</name></author>
    <arxiv:doi>10.48550/arXiv.1706.03762</arxiv:doi>
    <arxiv:primary_category term="cs.CL"/>
    <link rel="alternate" type="text/html" href="http://arxiv.org/abs/1706.03762v7"/>
    <link title="pdf" rel="related" type="application/pdf" href="http://arxiv.org/pdf/1706.03762v7"/>
  </entry>
</feed>`))
	}))
	defer srv.Close()

	policy, _ := ParsePolicy([]string{"127.0.0.1/32"}, "", 10_000_000)
	prov := NewArxivProvider(NewSafeClient(policy), 0)
	src := Source{ID: uuid.New(), Kind: KindArxiv, Name: "arXiv", BaseURL: srv.URL + "/api/query", Options: SourceOptions{AllowHTTP: true}}

	page, err := prov.Search(context.Background(), src, SearchRequest{Query: "transformer attention", Format: "all"})
	if err != nil {
		t.Fatalf("arXiv search failed: %v", err)
	}
	if seenSearchQuery != "all:transformer AND all:attention" {
		t.Fatalf("unexpected search_query: %q", seenSearchQuery)
	}
	if len(page.Entries) != 1 {
		t.Fatalf("expected 1 entry, got %d", len(page.Entries))
	}
	e := page.Entries[0]
	if e.Title != "Attention Is All You Need" || e.Category != "paper" || e.DOI != "10.48550/arXiv.1706.03762" {
		t.Fatalf("unexpected entry: %+v", e)
	}
	if e.Acquisitions[0].RawURL != "https://arxiv.org/pdf/1706.03762v7" {
		t.Fatalf("expected arxiv http URL upgraded to https, got %q", e.Acquisitions[0].RawURL)
	}
	if page.RawNextURL == "" {
		t.Fatal("expected next page URL when totalResults=42")
	}

	// Direct arXiv ID search
	_, err = prov.Search(context.Background(), src, SearchRequest{Query: "https://arxiv.org/abs/1706.03762v7", Format: "pdf"})
	if err != nil {
		t.Fatal(err)
	}
	if seenIDList != "1706.03762v7" {
		t.Fatalf("expected id_list=1706.03762v7, got %q", seenIDList)
	}

	// EPUB filter returns empty cleanly
	epubPage, err := prov.Search(context.Background(), src, SearchRequest{Query: "transformer", Format: "epub"})
	if err != nil || len(epubPage.Entries) != 0 {
		t.Fatalf("expected empty epub results for arxiv, got %d, err=%v", len(epubPage.Entries), err)
	}
}

func TestValidateBookFile(t *testing.T) {
	dir := t.TempDir()

	// Valid PDF
	validPDF := filepath.Join(dir, "ok.pdf")
	_ = os.WriteFile(validPDF, []byte("%PDF-1.7\n1 0 obj << /Type /Catalog >> endobj\n%%EOF\n"), 0640)
	if v, err := ValidateBookFile(validPDF, FormatPDF); err != nil || v.Mime != "application/pdf" {
		t.Fatalf("valid PDF failed: %+v, %v", v, err)
	}

	// Encrypted PDF
	encPDF := filepath.Join(dir, "enc.pdf")
	_ = os.WriteFile(encPDF, []byte("%PDF-1.7\n1 0 obj << /Encrypt 2 0 R >> endobj\n%%EOF\n"), 0640)
	_, err := ValidateBookFile(encPDF, FormatPDF)
	var te *TypedError
	if !errors.As(err, &te) || te.Code != "PASSWORD_REQUIRED" {
		t.Fatalf("expected PASSWORD_REQUIRED, got %v", err)
	}

	// HTML pretending to be PDF
	fakePDF := filepath.Join(dir, "fake.pdf")
	_ = os.WriteFile(fakePDF, []byte("<html><body>Login required</body></html>"), 0640)
	_, err = ValidateBookFile(fakePDF, FormatPDF)
	if !errors.As(err, &te) || te.Code != "UNSUPPORTED_FORMAT" {
		t.Fatalf("expected UNSUPPORTED_FORMAT, got %v", err)
	}

	// Valid flowable EPUB
	validEPUB := filepath.Join(dir, "ok.epub")
	_ = os.WriteFile(validEPUB, buildSampleEPUB(t, nil, ""), 0640)
	v, err := ValidateBookFile(validEPUB, FormatEPUB)
	if err != nil {
		t.Fatalf("valid EPUB failed: %v", err)
	}
	if v.Title != "Sample Flowable Book" || len(v.Authors) != 1 || v.Authors[0] != "Ada Lovelace" {
		t.Fatalf("unexpected EPUB extracted meta: %+v", v)
	}

	// DRM EPUB
	drmEPUB := filepath.Join(dir, "drm.epub")
	_ = os.WriteFile(drmEPUB, buildSampleEPUB(t, map[string]string{
		"META-INF/encryption.xml": `<encryption/>`,
	}, ""), 0640)
	_, err = ValidateBookFile(drmEPUB, FormatEPUB)
	if !errors.As(err, &te) || te.Code != "DRM_PROTECTED" {
		t.Fatalf("expected DRM_PROTECTED, got %v", err)
	}

	// Fixed-layout EPUB
	fixedEPUB := filepath.Join(dir, "fixed.epub")
	_ = os.WriteFile(fixedEPUB, buildSampleEPUB(t, nil, `<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Fixed Comic</dc:title>
    <meta property="rendition:layout">pre-paginated</meta>
  </metadata>
  <manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
  <spine><itemref idref="c1"/></spine>
</package>`), 0640)
	_, err = ValidateBookFile(fixedEPUB, FormatEPUB)
	if !errors.As(err, &te) || te.Code != "FIXED_LAYOUT_UNSUPPORTED" {
		t.Fatalf("expected FIXED_LAYOUT_UNSUPPORTED, got %v", err)
	}
}

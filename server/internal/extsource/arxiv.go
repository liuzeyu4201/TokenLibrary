package extsource

import (
	"context"
	"encoding/xml"
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	DefaultArxivBaseURL = "https://export.arxiv.org/api/query"
	arxivPageSize       = 20
)

var (
	arxivNewIDRe = regexp.MustCompile(`(?i)^(?:arxiv:)?(\d{4}\.\d{4,5}(?:v\d+)?)$`)
	arxivOldIDRe = regexp.MustCompile(`(?i)^(?:arxiv:)?([a-z-]+(?:\.[a-z]{2})?/\d{7}(?:v\d+)?)$`)
	arxivURLRe   = regexp.MustCompile(`(?i)^https?://(?:export\.)?arxiv\.org/(?:abs|pdf)/([^?#]+?)(?:\.pdf)?$`)
	arxivFieldRe = regexp.MustCompile(`(?i)\b(ti|au|abs|co|jr|cat|rn|id|all):`)
)

type arxivCategoryPreset struct {
	Code  string
	Title string
}

var arxivCategories = []arxivCategoryPreset{
	{Code: "cs.AI", Title: "人工智能 (cs.AI)"},
	{Code: "cs.CL", Title: "计算与语言 (cs.CL)"},
	{Code: "cs.LG", Title: "机器学习 (cs.LG)"},
	{Code: "cs.CV", Title: "计算机视觉 (cs.CV)"},
	{Code: "cs.SE", Title: "软件工程 (cs.SE)"},
	{Code: "cs.CR", Title: "密码与安全 (cs.CR)"},
	{Code: "math.CO", Title: "组合数学 (math.CO)"},
	{Code: "physics.gen-ph", Title: "综合物理 (physics)"},
}

type ArxivProvider struct {
	client      *SafeClient
	minInterval time.Duration
	mu          sync.Mutex
	lastReq     time.Time
}

func NewArxivProvider(client *SafeClient, minInterval time.Duration) *ArxivProvider {
	return &ArxivProvider{client: client, minInterval: minInterval}
}

func (p *ArxivProvider) Kind() string { return KindArxiv }

func (p *ArxivProvider) baseURL(src Source) string {
	if strings.TrimSpace(src.BaseURL) != "" {
		return strings.TrimSpace(src.BaseURL)
	}
	return DefaultArxivBaseURL
}

func (p *ArxivProvider) waitRateLimit(ctx context.Context) error {
	if p.minInterval <= 0 {
		return nil
	}
	p.mu.Lock()
	wait := time.Until(p.lastReq.Add(p.minInterval))
	if wait <= 0 {
		p.lastReq = time.Now()
		p.mu.Unlock()
		return nil
	}
	p.mu.Unlock()

	t := time.NewTimer(wait)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		p.mu.Lock()
		p.lastReq = time.Now()
		p.mu.Unlock()
		return nil
	}
}

func (p *ArxivProvider) Test(ctx context.Context, src Source) (TestResult, error) {
	start := time.Now()
	queryURL := p.buildQueryURL(src, "cat:cs.AI", 0, 1)
	if err := p.waitRateLimit(ctx); err != nil {
		return TestResult{OK: false, LatencyMs: time.Since(start).Milliseconds(), Message: err.Error()}, err
	}
	resp, err := p.client.FetchBytes(ctx, queryURL, src, "application/atom+xml", p.client.Policy.MaxFeedBytes)
	if err != nil {
		return TestResult{OK: false, LatencyMs: time.Since(start).Milliseconds(), Message: err.Error()}, err
	}
	page, err := p.parseAtom(src, resp.Body, queryURL, false)
	if err != nil {
		return TestResult{OK: false, LatencyMs: time.Since(start).Milliseconds(), Message: err.Error()}, err
	}
	return TestResult{
		OK:             true,
		Protocol:       "arxiv-atom",
		FeedTitle:      "arXiv 学术论文库",
		SupportsSearch: true,
		EntryCount:     len(page.Entries),
		NavCount:       len(arxivCategories),
		LatencyMs:      time.Since(start).Milliseconds(),
		Message:        "连接成功",
	}, nil
}

func (p *ArxivProvider) Browse(ctx context.Context, src Source, targetURL string, format string) (CatalogPage, error) {
	format = NormalizeFormatFilter(format)
	if format == FormatEPUB {
		return CatalogPage{
			SourceID:   src.ID.String(),
			SourceName: src.Name,
			Title:      "arXiv 学术论文",
			Entries:    []BookEntry{},
			Navigation: p.defaultNav(src),
		}, nil
	}
	includeNav := false
	reqURL := strings.TrimSpace(targetURL)
	if reqURL == "" || reqURL == p.baseURL(src) {
		reqURL = p.buildQueryURL(src, "cat:cs.AI", 0, arxivPageSize)
		includeNav = true
	}
	if err := p.waitRateLimit(ctx); err != nil {
		return CatalogPage{}, classifyNetError(err)
	}
	resp, err := p.client.FetchBytes(ctx, reqURL, src, "application/atom+xml", p.client.Policy.MaxFeedBytes)
	if err != nil {
		return CatalogPage{}, err
	}
	return p.parseAtom(src, resp.Body, reqURL, includeNav)
}

func (p *ArxivProvider) Search(ctx context.Context, src Source, req SearchRequest) (CatalogPage, error) {
	format := NormalizeFormatFilter(req.Format)
	if format == FormatEPUB {
		return CatalogPage{
			SourceID:   src.ID.String(),
			SourceName: src.Name,
			Title:      "arXiv 搜索结果",
			Entries:    []BookEntry{},
			Navigation: []NavLink{},
		}, nil
	}
	if strings.TrimSpace(req.PageURL) != "" {
		return p.Browse(ctx, src, req.PageURL, format)
	}
	q := strings.TrimSpace(req.Query)
	if q == "" {
		return p.Browse(ctx, src, "", format)
	}
	reqURL := p.buildQueryURL(src, q, 0, arxivPageSize)
	if err := p.waitRateLimit(ctx); err != nil {
		return CatalogPage{}, classifyNetError(err)
	}
	resp, err := p.client.FetchBytes(ctx, reqURL, src, "application/atom+xml", p.client.Policy.MaxFeedBytes)
	if err != nil {
		return CatalogPage{}, err
	}
	return p.parseAtom(src, resp.Body, reqURL, false)
}

func (p *ArxivProvider) defaultNav(src Source) []NavLink {
	out := make([]NavLink, 0, len(arxivCategories))
	for _, cat := range arxivCategories {
		out = append(out, NavLink{
			Title:  cat.Title,
			RawURL: p.buildQueryURL(src, "cat:"+cat.Code, 0, arxivPageSize),
		})
	}
	return out
}

func (p *ArxivProvider) buildQueryURL(src Source, query string, start, maxResults int) string {
	base := p.baseURL(src)
	u, err := url.Parse(base)
	if err != nil {
		return base
	}
	params := u.Query()
	if id := extractArxivID(query); id != "" {
		params.Set("id_list", id)
	} else {
		params.Set("search_query", buildArxivSearchExpr(query))
		params.Set("start", strconv.Itoa(start))
		params.Set("max_results", strconv.Itoa(maxResults))
		params.Set("sortBy", "submittedDate")
		params.Set("sortOrder", "descending")
	}
	u.RawQuery = params.Encode()
	return u.String()
}

func extractArxivID(raw string) string {
	s := strings.TrimSpace(raw)
	if m := arxivURLRe.FindStringSubmatch(s); len(m) == 2 {
		return strings.TrimSpace(m[1])
	}
	if m := arxivNewIDRe.FindStringSubmatch(s); len(m) == 2 {
		return strings.TrimSpace(m[1])
	}
	if m := arxivOldIDRe.FindStringSubmatch(s); len(m) == 2 {
		return strings.TrimSpace(m[1])
	}
	return ""
}

func buildArxivSearchExpr(query string) string {
	q := strings.TrimSpace(query)
	if arxivFieldRe.MatchString(q) {
		return q
	}
	if strings.HasPrefix(q, "\"") && strings.HasSuffix(q, "\"") {
		return "all:" + q
	}
	tokens := strings.Fields(q)
	if len(tokens) <= 1 {
		return "all:" + q
	}
	parts := make([]string, 0, len(tokens))
	for _, tok := range tokens {
		parts = append(parts, "all:"+tok)
	}
	return strings.Join(parts, " AND ")
}

type arxivFeedXML struct {
	Title        string          `xml:"title"`
	TotalResults string          `xml:"totalResults"`
	StartIndex   string          `xml:"startIndex"`
	ItemsPerPage string          `xml:"itemsPerPage"`
	Entries      []arxivEntryXML `xml:"entry"`
}

type arxivEntryXML struct {
	ID              string         `xml:"id"`
	Title           string         `xml:"title"`
	Summary         string         `xml:"summary"`
	Published       string         `xml:"published"`
	Updated         string         `xml:"updated"`
	DOI             string         `xml:"doi"`
	JournalRef      string         `xml:"journal_ref"`
	Authors         []atomAuthor   `xml:"author"`
	Links           []atomLink     `xml:"link"`
	PrimaryCategory atomCategory   `xml:"primary_category"`
	Categories      []atomCategory `xml:"category"`
}

func (p *ArxivProvider) parseAtom(src Source, body []byte, reqURL string, includeNav bool) (CatalogPage, error) {
	var feed arxivFeedXML
	if err := xml.Unmarshal(body, &feed); err != nil {
		return CatalogPage{}, NewError(502, "INVALID_FEED", "无法解析 arXiv 返回数据", false, err)
	}
	page := CatalogPage{
		SourceID:   src.ID.String(),
		SourceName: src.Name,
		Title:      "arXiv 论文",
		Entries:    []BookEntry{},
		Navigation: []NavLink{},
	}
	if includeNav {
		page.Navigation = p.defaultNav(src)
	}
	total, _ := strconv.Atoi(strings.TrimSpace(feed.TotalResults))
	startIdx, _ := strconv.Atoi(strings.TrimSpace(feed.StartIndex))
	perPage, _ := strconv.Atoi(strings.TrimSpace(feed.ItemsPerPage))
	if total >= 0 && strings.TrimSpace(feed.TotalResults) != "" {
		t := total
		page.TotalResults = &t
	}
	if perPage <= 0 {
		perPage = arxivPageSize
	}

	if u, err := url.Parse(reqURL); err == nil && u.Query().Get("search_query") != "" {
		if total > startIdx+len(feed.Entries) && len(feed.Entries) > 0 {
			nextU := *u
			q := nextU.Query()
			q.Set("start", strconv.Itoa(startIdx+perPage))
			nextU.RawQuery = q.Encode()
			page.RawNextURL = nextU.String()
		}
		if startIdx > 0 {
			prevStart := startIdx - perPage
			if prevStart < 0 {
				prevStart = 0
			}
			prevU := *u
			q := prevU.Query()
			q.Set("start", strconv.Itoa(prevStart))
			prevU.RawQuery = q.Encode()
			page.RawPrevURL = prevU.String()
		}
	}

	for i, e := range feed.Entries {
		if i >= maxFeedEntries {
			break
		}
		title := CollapseWhitespace(e.Title)
		if title == "" {
			continue
		}
		var pdfURL, absURL string
		for _, l := range e.Links {
			href := strings.TrimSpace(l.Href)
			if href == "" {
				continue
			}
			if strings.EqualFold(l.Title, "pdf") || strings.Contains(strings.ToLower(l.Type), "application/pdf") {
				pdfURL = upgradeArxivHTTPS(href)
			} else if strings.EqualFold(l.Rel, "alternate") && absURL == "" {
				absURL = upgradeArxivHTTPS(href)
			}
		}
		cleanID := extractArxivID(e.ID)
		if absURL == "" {
			absURL = upgradeArxivHTTPS(e.ID)
		}
		if pdfURL == "" && cleanID != "" {
			pdfURL = fmt.Sprintf("https://arxiv.org/pdf/%s.pdf", cleanID)
		}
		if pdfURL == "" {
			continue
		}
		authors := make([]string, 0, len(e.Authors))
		for _, a := range e.Authors {
			if name := CollapseWhitespace(a.Name); name != "" {
				authors = append(authors, name)
			}
		}
		tags := make([]string, 0, len(e.Categories)+1)
		if c := strings.TrimSpace(e.PrimaryCategory.Term); c != "" {
			tags = append(tags, c)
		}
		for _, c := range e.Categories {
			if t := strings.TrimSpace(c.Term); t != "" {
				tags = append(tags, t)
			}
		}
		pub := "arXiv"
		if j := CollapseWhitespace(e.JournalRef); j != "" {
			pub = j
		}
		extID := cleanID
		if extID == "" {
			extID = strings.TrimSpace(e.ID)
		}

		page.Entries = append(page.Entries, BookEntry{
			ExternalID:  extID,
			Title:       title,
			Authors:     uniqueStrings(authors, 20),
			Year:        ExtractYear(e.Published, e.Updated),
			Publisher:   "arXiv",
			DOI:         ExtractDOI(e.DOI),
			Abstract:    truncateRunes(CollapseWhitespace(e.Summary), 2400),
			Tags:        uniqueStrings(tags, 16),
			SourceURL:   SanitizeSourceURL(absURL),
			Category:    "paper",
			Publication: pub,
			Acquisitions: []Acquisition{{
				Format:   FormatPDF,
				Mime:     "application/pdf",
				Filename: SafeFilename(title, extID, FormatPDF),
				RawURL:   pdfURL,
			}},
		})
	}
	return page, nil
}

func upgradeArxivHTTPS(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return raw
	}
	if strings.EqualFold(u.Scheme, "http") && (strings.EqualFold(u.Hostname(), "arxiv.org") || strings.EqualFold(u.Hostname(), "export.arxiv.org")) {
		u.Scheme = "https"
		return u.String()
	}
	return u.String()
}

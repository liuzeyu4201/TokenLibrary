package extsource

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/xml"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	opdsAcceptHeader = "application/opds+json, application/atom+xml;q=0.9, application/xml;q=0.8, application/json;q=0.7"
	maxFeedEntries   = 200
)

type cachedSearch struct {
	template string
	protocol string
	expires  time.Time
}

type OPDSProvider struct {
	client *SafeClient
	mu     sync.RWMutex
	cache  map[string]cachedSearch
}

func NewOPDSProvider(client *SafeClient) *OPDSProvider {
	return &OPDSProvider{
		client: client,
		cache:  make(map[string]cachedSearch),
	}
}

func (p *OPDSProvider) Kind() string { return KindOPDS }

func (p *OPDSProvider) Test(ctx context.Context, src Source) (TestResult, error) {
	start := time.Now()
	resp, err := p.client.FetchBytes(ctx, src.BaseURL, src, opdsAcceptHeader, p.client.Policy.MaxFeedBytes)
	if err != nil {
		return TestResult{OK: false, LatencyMs: time.Since(start).Milliseconds(), Message: err.Error()}, err
	}
	page, proto, searchTmpl, err := p.parseFeed(ctx, src, resp)
	if err != nil {
		return TestResult{OK: false, LatencyMs: time.Since(start).Milliseconds(), Message: err.Error()}, err
	}
	if searchTmpl != "" {
		p.cacheSearch(src, searchTmpl, proto)
	}
	return TestResult{
		OK:             true,
		Protocol:       proto,
		FeedTitle:      page.Title,
		SupportsSearch: searchTmpl != "" || strings.TrimSpace(src.Options.SearchURL) != "",
		EntryCount:     len(page.Entries),
		NavCount:       len(page.Navigation),
		LatencyMs:      time.Since(start).Milliseconds(),
		Message:        "连接成功",
	}, nil
}

func (p *OPDSProvider) Browse(ctx context.Context, src Source, targetURL string, format string) (CatalogPage, error) {
	u := strings.TrimSpace(targetURL)
	if u == "" {
		u = src.BaseURL
	}
	resp, err := p.client.FetchBytes(ctx, u, src, opdsAcceptHeader, p.client.Policy.MaxFeedBytes)
	if err != nil {
		return CatalogPage{}, err
	}
	page, proto, searchTmpl, err := p.parseFeed(ctx, src, resp)
	if err != nil {
		return CatalogPage{}, err
	}
	if u == src.BaseURL && searchTmpl != "" {
		p.cacheSearch(src, searchTmpl, proto)
	}
	return FilterPageByFormat(page, format), nil
}

func (p *OPDSProvider) Search(ctx context.Context, src Source, req SearchRequest) (CatalogPage, error) {
	if strings.TrimSpace(req.PageURL) != "" {
		return p.Browse(ctx, src, req.PageURL, req.Format)
	}
	q := strings.TrimSpace(req.Query)
	if q == "" {
		return p.Browse(ctx, src, src.BaseURL, req.Format)
	}
	tmpl, err := p.resolveSearchTemplate(ctx, src)
	if err != nil {
		return CatalogPage{}, err
	}
	if tmpl == "" {
		return CatalogPage{}, NewError(422, "SEARCH_UNSUPPORTED", "该 OPDS 书源未提供搜索入口，可直接浏览目录或手动配置搜索模板", false, nil)
	}
	searchURL := expandSearchTemplate(tmpl, q)
	resp, err := p.client.FetchBytes(ctx, searchURL, src, opdsAcceptHeader, p.client.Policy.MaxFeedBytes)
	if err != nil {
		return CatalogPage{}, err
	}
	page, _, _, err := p.parseFeed(ctx, src, resp)
	if err != nil {
		return CatalogPage{}, err
	}
	return FilterPageByFormat(page, req.Format), nil
}

func (p *OPDSProvider) cacheKey(src Source) string {
	return src.ID.String() + "|" + src.BaseURL
}

func (p *OPDSProvider) cacheSearch(src Source, tmpl, proto string) {
	p.mu.Lock()
	p.cache[p.cacheKey(src)] = cachedSearch{template: tmpl, protocol: proto, expires: time.Now().Add(15 * time.Minute)}
	p.mu.Unlock()
}

func (p *OPDSProvider) resolveSearchTemplate(ctx context.Context, src Source) (string, error) {
	if custom := strings.TrimSpace(src.Options.SearchURL); custom != "" {
		return custom, nil
	}
	p.mu.RLock()
	hit, ok := p.cache[p.cacheKey(src)]
	p.mu.RUnlock()
	if ok && time.Now().Before(hit.expires) && hit.template != "" {
		return hit.template, nil
	}
	resp, err := p.client.FetchBytes(ctx, src.BaseURL, src, opdsAcceptHeader, p.client.Policy.MaxFeedBytes)
	if err != nil {
		return "", err
	}
	_, proto, tmpl, err := p.parseFeed(ctx, src, resp)
	if err != nil {
		return "", err
	}
	if tmpl != "" {
		p.cacheSearch(src, tmpl, proto)
	}
	return tmpl, nil
}

func (p *OPDSProvider) parseFeed(ctx context.Context, src Source, resp FetchResponse) (CatalogPage, string, string, error) {
	trimmed := bytes.TrimSpace(resp.Body)
	if len(trimmed) == 0 {
		return CatalogPage{}, "", "", NewError(502, "INVALID_FEED", "OPDS 书源返回空内容", false, nil)
	}
	ct := strings.ToLower(resp.ContentType)
	if strings.Contains(ct, "json") || trimmed[0] == '{' {
		page, tmpl, err := parseOPDS2JSON(src, resp.FinalURL, trimmed)
		return page, "opds-2.0", tmpl, err
	}
	page, searchHref, searchType, err := parseOPDS1Atom(src, resp.FinalURL, trimmed)
	if err != nil {
		return CatalogPage{}, "", "", err
	}
	tmpl := ""
	if searchHref != "" {
		if strings.Contains(strings.ToLower(searchType), "opensearchdescription") {
			if discovered, derr := p.fetchOpenSearchTemplate(ctx, src, searchHref); derr == nil && discovered != "" {
				tmpl = discovered
			}
		} else if strings.Contains(searchHref, "{") {
			tmpl = searchHref
		} else {
			// Fallback: treat non-templated Atom search endpoint as query param target.
			tmpl = searchHref + "{?query}"
		}
	}
	return page, "opds-1.2", tmpl, nil
}

type openSearchDoc struct {
	URLs []struct {
		Type     string `xml:"type,attr"`
		Template string `xml:"template,attr"`
	} `xml:"Url"`
}

func (p *OPDSProvider) fetchOpenSearchTemplate(ctx context.Context, src Source, osURL string) (string, error) {
	resp, err := p.client.FetchBytes(ctx, osURL, src, "application/opensearchdescription+xml, application/xml", 256*1024)
	if err != nil {
		return "", err
	}
	var doc openSearchDoc
	if err := xml.Unmarshal(resp.Body, &doc); err != nil {
		return "", err
	}
	var fallback string
	for _, u := range doc.URLs {
		t := strings.TrimSpace(u.Template)
		if t == "" {
			continue
		}
		resolved := ResolveURL(resp.FinalURL, t)
		if strings.Contains(strings.ToLower(u.Type), "atom+xml") || strings.Contains(strings.ToLower(u.Type), "opds") {
			return resolved, nil
		}
		if fallback == "" {
			fallback = resolved
		}
	}
	return fallback, nil
}

// --- OPDS 1.2 (Atom XML) ---

type atomFeed struct {
	Title        string      `xml:"title"`
	TotalResults string      `xml:"totalResults"`
	Links        []atomLink  `xml:"link"`
	Entries      []atomEntry `xml:"entry"`
}

type atomLink struct {
	Rel    string `xml:"rel,attr"`
	Type   string `xml:"type,attr"`
	Href   string `xml:"href,attr"`
	Title  string `xml:"title,attr"`
	Length string `xml:"length,attr"`
}

type atomEntry struct {
	ID          string         `xml:"id"`
	Title       string         `xml:"title"`
	Updated     string         `xml:"updated"`
	Published   string         `xml:"published"`
	Issued      []string       `xml:"issued"`
	Identifiers []string       `xml:"identifier"`
	Publishers  []string       `xml:"publisher"`
	Languages   []string       `xml:"language"`
	Summary     string         `xml:"summary"`
	Content     string         `xml:"content"`
	Authors     []atomAuthor   `xml:"author"`
	Categories  []atomCategory `xml:"category"`
	Links       []atomLink     `xml:"link"`
}

type atomAuthor struct {
	Name string `xml:"name"`
}

type atomCategory struct {
	Term  string `xml:"term,attr"`
	Label string `xml:"label,attr"`
}

func parseOPDS1Atom(src Source, baseURL string, body []byte) (CatalogPage, string, string, error) {
	var feed atomFeed
	if err := xml.Unmarshal(body, &feed); err != nil {
		return CatalogPage{}, "", "", NewError(502, "INVALID_FEED", "无法解析 OPDS 1.2 (Atom XML) 目录", false, err)
	}
	page := CatalogPage{
		SourceID:   src.ID.String(),
		SourceName: src.Name,
		Title:      CollapseWhitespace(feed.Title),
		Entries:    []BookEntry{},
		Navigation: []NavLink{},
	}
	if page.Title == "" {
		page.Title = src.Name
	}
	if n, err := strconv.Atoi(strings.TrimSpace(feed.TotalResults)); err == nil && n >= 0 {
		page.TotalResults = &n
	}

	var searchHref, searchType string
	for _, l := range feed.Links {
		href := ResolveURL(baseURL, l.Href)
		if href == "" {
			continue
		}
		rel := strings.ToLower(strings.TrimSpace(l.Rel))
		switch rel {
		case "next":
			if page.RawNextURL == "" {
				page.RawNextURL = href
			}
		case "previous", "prev":
			if page.RawPrevURL == "" {
				page.RawPrevURL = href
			}
		case "search":
			if searchHref == "" || strings.Contains(strings.ToLower(l.Type), "opensearchdescription") {
				searchHref = href
				searchType = l.Type
			}
		}
	}

	defaultCategory := src.Options.DefaultCategory
	if defaultCategory != "paper" {
		defaultCategory = "book"
	}

	for i, e := range feed.Entries {
		if i >= maxFeedEntries {
			break
		}
		title := CollapseWhitespace(e.Title)
		if title == "" {
			continue
		}
		var acqs []Acquisition
		var navHref string
		var coverURL string
		var altURL string

		for _, l := range e.Links {
			href := ResolveURL(baseURL, l.Href)
			if href == "" {
				continue
			}
			rel := strings.ToLower(strings.TrimSpace(l.Rel))
			lt := strings.ToLower(strings.TrimSpace(l.Type))

			if strings.Contains(rel, "acquisition") && !strings.Contains(rel, "acquisition/buy") {
				if format, canonMime, ok := DetectAcquisitionFormat(lt, href); ok {
					var sizePtr *int64
					if sz, err := strconv.ParseInt(strings.TrimSpace(l.Length), 10, 64); err == nil && sz > 0 {
						sizePtr = &sz
					}
					acqs = append(acqs, Acquisition{
						Format:   format,
						Mime:     canonMime,
						FileSize: sizePtr,
						Filename: SafeFilename(title, e.ID, format),
						RawURL:   href,
					})
				}
				continue
			}
			if strings.Contains(rel, "image/thumbnail") || strings.Contains(rel, "cover-image-thumbnail") {
				coverURL = href
			} else if coverURL == "" && (strings.Contains(rel, "opds-spec.org/image") || strings.Contains(rel, "cover-image")) {
				coverURL = href
			}
			if rel == "alternate" && altURL == "" {
				altURL = SanitizeSourceURL(href)
			}
			if navHref == "" && (rel == "subsection" || rel == "" || strings.Contains(rel, "opds-spec.org/sort") || strings.Contains(rel, "opds-spec.org/featured") || strings.Contains(lt, "profile=opds-catalog")) {
				if strings.Contains(lt, "atom+xml") || strings.Contains(lt, "opds+json") {
					navHref = href
				}
			}
		}

		// Navigation-only entry (catalog shelf / category)
		if len(acqs) == 0 && navHref != "" {
			sub := StripHTML(e.Summary)
			if sub == "" {
				sub = StripHTML(e.Content)
			}
			page.Navigation = append(page.Navigation, NavLink{
				Title:    title,
				Subtitle: truncateRunes(sub, 120),
				RawURL:   navHref,
			})
			continue
		}
		if len(acqs) == 0 {
			continue
		}

		authors := make([]string, 0, len(e.Authors))
		for _, a := range e.Authors {
			if name := CollapseWhitespace(a.Name); name != "" {
				authors = append(authors, name)
			}
		}
		tags := make([]string, 0, len(e.Categories))
		for _, c := range e.Categories {
			if lbl := CollapseWhitespace(c.Label); lbl != "" {
				tags = append(tags, lbl)
			} else if term := CollapseWhitespace(c.Term); term != "" {
				tags = append(tags, term)
			}
		}
		abstract := StripHTML(e.Summary)
		if abstract == "" {
			abstract = StripHTML(e.Content)
		}
		idCandidates := append([]string{e.ID}, e.Identifiers...)
		yearCandidates := append(append([]string{}, e.Issued...), e.Published, e.Updated)
		publisher := ""
		if len(e.Publishers) > 0 {
			publisher = CollapseWhitespace(e.Publishers[0])
		}
		language := ""
		if len(e.Languages) > 0 {
			language = CollapseWhitespace(e.Languages[0])
		}
		extID := strings.TrimSpace(e.ID)
		if extID == "" {
			extID = acqs[0].RawURL
		}
		if altURL == "" {
			altURL = SanitizeSourceURL(e.ID)
		}

		page.Entries = append(page.Entries, BookEntry{
			ExternalID:   extID,
			Title:        title,
			Authors:      uniqueStrings(authors, 20),
			Year:         ExtractYear(yearCandidates...),
			Publisher:    publisher,
			ISBN:         ExtractISBN(idCandidates...),
			DOI:          ExtractDOI(idCandidates...),
			Language:     language,
			Abstract:     truncateRunes(abstract, 2400),
			Tags:         uniqueStrings(tags, 20),
			SourceURL:    altURL,
			Category:     defaultCategory,
			Publication:  publisher,
			Acquisitions: dedupeAcquisitions(acqs),
			RawCoverURL:  coverURL,
		})
	}
	return page, searchHref, searchType, nil
}

// --- OPDS 2.0 (JSON) ---

type opds2Feed struct {
	Metadata struct {
		Title         json.RawMessage `json:"title"`
		NumberOfItems *int            `json:"numberOfItems"`
	} `json:"metadata"`
	Links        []opds2Link        `json:"links"`
	Navigation   []opds2Link        `json:"navigation"`
	Publications []opds2Publication `json:"publications"`
	Groups       []opds2Group       `json:"groups"`
}

type opds2Group struct {
	Metadata struct {
		Title         json.RawMessage `json:"title"`
		NumberOfItems *int            `json:"numberOfItems"`
	} `json:"metadata"`
	Links        []opds2Link        `json:"links"`
	Navigation   []opds2Link        `json:"navigation"`
	Publications []opds2Publication `json:"publications"`
}

type opds2Link struct {
	Href       string          `json:"href"`
	Type       string          `json:"type"`
	Title      string          `json:"title"`
	Rel        json.RawMessage `json:"rel"`
	Templated  bool            `json:"templated"`
	Properties struct {
		NumberOfItems *int `json:"numberOfItems"`
	} `json:"properties"`
}

type opds2Publication struct {
	Metadata struct {
		Title       json.RawMessage `json:"title"`
		Identifier  string          `json:"identifier"`
		Published   string          `json:"published"`
		Modified    string          `json:"modified"`
		Description string          `json:"description"`
		Author      json.RawMessage `json:"author"`
		Publisher   json.RawMessage `json:"publisher"`
		Language    json.RawMessage `json:"language"`
		Subject     json.RawMessage `json:"subject"`
	} `json:"metadata"`
	Links  []opds2Link `json:"links"`
	Images []opds2Link `json:"images"`
}

func parseOPDS2JSON(src Source, baseURL string, body []byte) (CatalogPage, string, error) {
	var feed opds2Feed
	if err := json.Unmarshal(body, &feed); err != nil {
		return CatalogPage{}, "", NewError(502, "INVALID_FEED", "无法解析 OPDS 2.0 (JSON) 目录", false, err)
	}
	page := CatalogPage{
		SourceID:     src.ID.String(),
		SourceName:   src.Name,
		Title:        extractLocalizedString(feed.Metadata.Title),
		Entries:      []BookEntry{},
		Navigation:   []NavLink{},
		TotalResults: feed.Metadata.NumberOfItems,
	}
	if page.Title == "" {
		page.Title = src.Name
	}

	var searchTmpl string
	for _, l := range feed.Links {
		href := ResolveURL(baseURL, l.Href)
		if href == "" {
			continue
		}
		rels := extractStringList(l.Rel)
		for _, r := range rels {
			switch strings.ToLower(r) {
			case "next":
				if page.RawNextURL == "" {
					page.RawNextURL = href
				}
			case "previous", "prev":
				if page.RawPrevURL == "" {
					page.RawPrevURL = href
				}
			case "search":
				if searchTmpl == "" {
					searchTmpl = href
				}
			}
		}
	}

	for _, nav := range feed.Navigation {
		href := ResolveURL(baseURL, nav.Href)
		title := CollapseWhitespace(nav.Title)
		if href != "" && title != "" {
			page.Navigation = append(page.Navigation, NavLink{
				Title:  title,
				RawURL: href,
				Count:  nav.Properties.NumberOfItems,
			})
		}
	}

	defaultCategory := src.Options.DefaultCategory
	if defaultCategory != "paper" {
		defaultCategory = "book"
	}

	addPubs := func(pubs []opds2Publication) {
		for _, pub := range pubs {
			if len(page.Entries) >= maxFeedEntries {
				return
			}
			if entry, ok := convertOPDS2Pub(pub, baseURL, defaultCategory); ok {
				page.Entries = append(page.Entries, entry)
			}
		}
	}
	addPubs(feed.Publications)

	for _, g := range feed.Groups {
		gTitle := extractLocalizedString(g.Metadata.Title)
		for _, l := range g.Links {
			href := ResolveURL(baseURL, l.Href)
			if href == "" {
				continue
			}
			for _, r := range extractStringList(l.Rel) {
				if strings.EqualFold(r, "self") && gTitle != "" {
					page.Navigation = append(page.Navigation, NavLink{
						Title:  gTitle,
						RawURL: href,
						Count:  g.Metadata.NumberOfItems,
					})
					break
				}
			}
		}
		for _, nav := range g.Navigation {
			href := ResolveURL(baseURL, nav.Href)
			title := CollapseWhitespace(nav.Title)
			if href != "" && title != "" {
				page.Navigation = append(page.Navigation, NavLink{
					Title:    title,
					Subtitle: gTitle,
					RawURL:   href,
					Count:    nav.Properties.NumberOfItems,
				})
			}
		}
		addPubs(g.Publications)
	}

	return page, searchTmpl, nil
}

func convertOPDS2Pub(pub opds2Publication, baseURL, defaultCategory string) (BookEntry, bool) {
	title := extractLocalizedString(pub.Metadata.Title)
	if title == "" {
		return BookEntry{}, false
	}
	var acqs []Acquisition
	var altURL string
	for _, l := range pub.Links {
		href := ResolveURL(baseURL, l.Href)
		if href == "" {
			continue
		}
		rels := extractStringList(l.Rel)
		isAcq := false
		isBuy := false
		for _, r := range rels {
			lr := strings.ToLower(r)
			if strings.Contains(lr, "acquisition/buy") {
				isBuy = true
			} else if strings.Contains(lr, "acquisition") {
				isAcq = true
			} else if lr == "alternate" || lr == "self" {
				if altURL == "" && strings.Contains(strings.ToLower(l.Type), "html") {
					altURL = SanitizeSourceURL(href)
				}
			}
		}
		if isBuy {
			continue
		}
		if isAcq || len(rels) == 0 {
			if format, canonMime, ok := DetectAcquisitionFormat(l.Type, href); ok {
				acqs = append(acqs, Acquisition{
					Format:   format,
					Mime:     canonMime,
					Filename: SafeFilename(title, pub.Metadata.Identifier, format),
					RawURL:   href,
				})
			}
		}
	}
	if len(acqs) == 0 {
		return BookEntry{}, false
	}
	var coverURL string
	for _, img := range pub.Images {
		if href := ResolveURL(baseURL, img.Href); href != "" {
			coverURL = href
			break
		}
	}
	authors := extractNamedList(pub.Metadata.Author)
	publishers := extractNamedList(pub.Metadata.Publisher)
	languages := extractStringList(pub.Metadata.Language)
	subjects := extractNamedList(pub.Metadata.Subject)
	publisher := ""
	if len(publishers) > 0 {
		publisher = publishers[0]
	}
	language := ""
	if len(languages) > 0 {
		language = languages[0]
	}
	extID := strings.TrimSpace(pub.Metadata.Identifier)
	if extID == "" {
		extID = acqs[0].RawURL
	}
	if altURL == "" {
		altURL = SanitizeSourceURL(pub.Metadata.Identifier)
	}
	return BookEntry{
		ExternalID:   extID,
		Title:        title,
		Authors:      uniqueStrings(authors, 20),
		Year:         ExtractYear(pub.Metadata.Published, pub.Metadata.Modified),
		Publisher:    publisher,
		ISBN:         ExtractISBN(pub.Metadata.Identifier),
		DOI:          ExtractDOI(pub.Metadata.Identifier),
		Language:     language,
		Abstract:     truncateRunes(StripHTML(pub.Metadata.Description), 2400),
		Tags:         uniqueStrings(subjects, 20),
		SourceURL:    altURL,
		Category:     defaultCategory,
		Publication:  publisher,
		Acquisitions: dedupeAcquisitions(acqs),
		RawCoverURL:  coverURL,
	}, true
}

func extractLocalizedString(raw json.RawMessage) string {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || bytes.Equal(raw, []byte("null")) {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return CollapseWhitespace(s)
	}
	var m map[string]string
	if json.Unmarshal(raw, &m) == nil {
		for _, pref := range []string{"zh", "zh-CN", "zh-Hans", "en"} {
			if v, ok := m[pref]; ok && strings.TrimSpace(v) != "" {
				return CollapseWhitespace(v)
			}
		}
		for _, v := range m {
			if strings.TrimSpace(v) != "" {
				return CollapseWhitespace(v)
			}
		}
	}
	return ""
}

func extractStringList(raw json.RawMessage) []string {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || bytes.Equal(raw, []byte("null")) {
		return nil
	}
	var single string
	if json.Unmarshal(raw, &single) == nil {
		if s := CollapseWhitespace(single); s != "" {
			return []string{s}
		}
		return nil
	}
	var list []string
	if json.Unmarshal(raw, &list) == nil {
		return uniqueStrings(list, 32)
	}
	return nil
}

func extractNamedList(raw json.RawMessage) []string {
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 || bytes.Equal(raw, []byte("null")) {
		return nil
	}
	var single string
	if json.Unmarshal(raw, &single) == nil {
		if s := CollapseWhitespace(single); s != "" {
			return []string{s}
		}
		return nil
	}
	type named struct {
		Name json.RawMessage `json:"name"`
	}
	var one named
	if json.Unmarshal(raw, &one) == nil {
		if n := extractLocalizedString(one.Name); n != "" {
			return []string{n}
		}
	}
	var items []json.RawMessage
	if json.Unmarshal(raw, &items) == nil {
		out := make([]string, 0, len(items))
		for _, it := range items {
			out = append(out, extractNamedList(it)...)
		}
		return uniqueStrings(out, 32)
	}
	return nil
}

func dedupeAcquisitions(in []Acquisition) []Acquisition {
	seen := make(map[string]bool, len(in))
	out := make([]Acquisition, 0, len(in))
	for _, a := range in {
		key := a.Format + "|" + a.RawURL
		if seen[key] {
			continue
		}
		seen[key] = true
		out = append(out, a)
	}
	return out
}

var (
	rfc6570QueryRe  = regexp.MustCompile(`\{\?([^}]+)\}`)
	rfc6570AmpRe    = regexp.MustCompile(`\{&([^}]+)\}`)
	openSearchVarRe = regexp.MustCompile(`\{[^}]+\}`)
)

func expandSearchTemplate(tmpl, query string) string {
	esc := url.QueryEscape(query)
	s := strings.TrimSpace(tmpl)
	replaced := false

	// RFC 6570 query expansion: /search{?query,page} -> /search?query=...
	s = rfc6570QueryRe.ReplaceAllStringFunc(s, func(m string) string {
		inner := strings.TrimSuffix(strings.TrimPrefix(m, "{?"), "}")
		for _, p := range strings.Split(inner, ",") {
			name := strings.TrimSpace(strings.TrimSuffix(p, "*"))
			switch strings.ToLower(name) {
			case "query", "q", "search", "searchterms", "term", "keyword":
				replaced = true
				return "?" + name + "=" + esc
			}
		}
		first := strings.TrimSpace(strings.Split(inner, ",")[0])
		if first != "" {
			replaced = true
			return "?" + first + "=" + esc
		}
		return ""
	})
	s = rfc6570AmpRe.ReplaceAllStringFunc(s, func(m string) string {
		inner := strings.TrimSuffix(strings.TrimPrefix(m, "{&"), "}")
		for _, p := range strings.Split(inner, ",") {
			name := strings.TrimSpace(strings.TrimSuffix(p, "*"))
			switch strings.ToLower(name) {
			case "query", "q", "search", "searchterms", "term", "keyword":
				replaced = true
				return "&" + name + "=" + esc
			}
		}
		return ""
	})

	// OpenSearch placeholders: {searchTerms}, {query}, {q}
	for _, ph := range []string{"{searchTerms}", "{searchTerms?}", "{query}", "{query?}", "{q}", "{q?}"} {
		if strings.Contains(s, ph) {
			s = strings.ReplaceAll(s, ph, esc)
			replaced = true
		}
	}
	// Strip remaining optional OpenSearch placeholders like {startPage?}, {count?}
	s = openSearchVarRe.ReplaceAllString(s, "")

	if !replaced {
		sep := "?"
		if strings.Contains(s, "?") {
			sep = "&"
		}
		s = s + sep + "query=" + esc
	}
	return s
}

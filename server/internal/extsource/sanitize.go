package extsource

import (
	"html"
	"net/url"
	"path"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"tokenlibrary/internal/names"
)

var (
	htmlTagRe    = regexp.MustCompile(`<[^>]+>`)
	multiSpaceRe = regexp.MustCompile(`\s+`)
	yearRe       = regexp.MustCompile(`\b(1[4-9]\d{2}|20\d{2}|2100)\b`)
	isbn13Re     = regexp.MustCompile(`(?i)\b(?:isbn(?:-1[03])?[:\s-]*)?(97[89][-\s]?(?:\d[-\s]?){9}\d)\b`)
	isbn10Re     = regexp.MustCompile(`(?i)\bisbn(?:-10)?[:\s-]*((?:\d[-\s]?){9}[\dxX])\b`)
	doiRe        = regexp.MustCompile(`(?i)\b(10\.\d{4,9}/[-._;()/:A-Z0-9]+)\b`)
)

func StripHTML(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	s = htmlTagRe.ReplaceAllString(s, " ")
	s = html.UnescapeString(s)
	s = multiSpaceRe.ReplaceAllString(s, " ")
	return strings.TrimSpace(s)
}

func CollapseWhitespace(s string) string {
	return strings.TrimSpace(multiSpaceRe.ReplaceAllString(s, " "))
}

func ExtractYear(candidates ...string) *int {
	for _, c := range candidates {
		m := yearRe.FindStringSubmatch(c)
		if len(m) == 2 {
			if y, err := strconv.Atoi(m[1]); err == nil && y >= 1400 && y <= 2100 {
				return &y
			}
		}
	}
	return nil
}

func ExtractISBN(candidates ...string) string {
	for _, c := range candidates {
		s := strings.TrimSpace(c)
		if s == "" {
			continue
		}
		lower := strings.ToLower(s)
		if strings.HasPrefix(lower, "urn:isbn:") {
			clean := cleanISBN(strings.TrimPrefix(lower, "urn:isbn:"))
			if len(clean) == 10 || len(clean) == 13 {
				return clean
			}
		}
		if m := isbn13Re.FindStringSubmatch(s); len(m) == 2 {
			clean := cleanISBN(m[1])
			if len(clean) == 13 {
				return clean
			}
		}
		if m := isbn10Re.FindStringSubmatch(s); len(m) == 2 {
			clean := cleanISBN(m[1])
			if len(clean) == 10 {
				return clean
			}
		}
	}
	return ""
}

func cleanISBN(raw string) string {
	var b strings.Builder
	for _, r := range raw {
		if (r >= '0' && r <= '9') || r == 'x' || r == 'X' {
			b.WriteRune(unicode.ToUpper(r))
		}
	}
	return b.String()
}

func ExtractDOI(candidates ...string) string {
	for _, c := range candidates {
		s := strings.TrimSpace(c)
		if s == "" {
			continue
		}
		if m := doiRe.FindStringSubmatch(s); len(m) == 2 {
			return strings.TrimRight(m[1], ".,;)")
		}
	}
	return ""
}

func DetectAcquisitionFormat(mimeType, href string) (format, canonicalMime string, ok bool) {
	mt := strings.ToLower(strings.TrimSpace(strings.Split(mimeType, ";")[0]))
	switch mt {
	case "application/pdf", "application/x-pdf":
		return FormatPDF, "application/pdf", true
	case "application/epub+zip", "application/epub":
		return FormatEPUB, "application/epub+zip", true
	case "", "application/octet-stream", "binary/octet-stream":
		// Fall through to URL extension inspection.
	default:
		if strings.Contains(mt, "epub+zip") {
			return FormatEPUB, "application/epub+zip", true
		}
		if strings.HasSuffix(mt, "/pdf") {
			return FormatPDF, "application/pdf", true
		}
		return "", "", false
	}
	u, err := url.Parse(href)
	p := href
	if err == nil && u.Path != "" {
		p = u.Path
	}
	ext := strings.ToLower(path.Ext(p))
	switch ext {
	case ".pdf":
		return FormatPDF, "application/pdf", true
	case ".epub":
		return FormatEPUB, "application/epub+zip", true
	default:
		return "", "", false
	}
}

func SafeFilename(title, fallback, format string) string {
	ext := ".pdf"
	if format == FormatEPUB {
		ext = ".epub"
	}
	base := strings.TrimSpace(title)
	if base == "" {
		base = strings.TrimSpace(fallback)
	}
	if base == "" {
		base = "book"
	}
	// Strip existing matching extension to avoid ".pdf.pdf"
	lower := strings.ToLower(base)
	if strings.HasSuffix(lower, ".pdf") || strings.HasSuffix(lower, ".epub") {
		base = base[:len(base)-len(path.Ext(base))]
	}
	var b strings.Builder
	for _, r := range base {
		switch {
		case r == '/' || r == '\\' || r == 0 || r == ':' || r == '*' || r == '?' || r == '"' || r == '<' || r == '>' || r == '|':
			b.WriteRune(' ')
		case unicode.IsControl(r):
			continue
		default:
			b.WriteRune(r)
		}
	}
	clean := CollapseWhitespace(b.String())
	clean = strings.Trim(clean, ". ")
	if clean == "" || clean == "." || clean == ".." {
		clean = "book"
	}
	// Keep final filename well under names.Validate's 240-byte limit.
	maxBaseBytes := 180
	if len(clean) > maxBaseBytes {
		var truncated strings.Builder
		for _, r := range clean {
			if truncated.Len()+utf8.RuneLen(r) > maxBaseBytes {
				break
			}
			truncated.WriteRune(r)
		}
		clean = strings.TrimRight(truncated.String(), ". ")
		if clean == "" {
			clean = "book"
		}
	}
	candidate := clean + ext
	if err := names.Validate(candidate, false); err != nil {
		return "book" + ext
	}
	return candidate
}

func SanitizeSourceURL(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return ""
	}
	if u.User != nil {
		u.User = nil
	}
	return u.String()
}

func ResolveURL(baseRaw, refRaw string) string {
	refRaw = strings.TrimSpace(refRaw)
	if refRaw == "" {
		return ""
	}
	ref, err := url.Parse(refRaw)
	if err != nil {
		return ""
	}
	if ref.IsAbs() {
		return ref.String()
	}
	base, err := url.Parse(strings.TrimSpace(baseRaw))
	if err != nil {
		return ""
	}
	return base.ResolveReference(ref).String()
}

func NormalizeFormatFilter(format string) string {
	switch strings.ToLower(strings.TrimSpace(format)) {
	case FormatPDF:
		return FormatPDF
	case FormatEPUB:
		return FormatEPUB
	default:
		return "all"
	}
}

func FilterPageByFormat(page CatalogPage, format string) CatalogPage {
	format = NormalizeFormatFilter(format)
	if format == "all" {
		return page
	}
	filtered := make([]BookEntry, 0, len(page.Entries))
	for _, entry := range page.Entries {
		var acqs []Acquisition
		for _, a := range entry.Acquisitions {
			if a.Format == format {
				acqs = append(acqs, a)
			}
		}
		if len(acqs) > 0 {
			entry.Acquisitions = acqs
			filtered = append(filtered, entry)
		}
	}
	page.Entries = filtered
	return page
}

func uniqueStrings(items []string, limit int) []string {
	seen := make(map[string]struct{}, len(items))
	out := make([]string, 0, len(items))
	for _, item := range items {
		s := CollapseWhitespace(item)
		if s == "" {
			continue
		}
		key := strings.ToLower(s)
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, s)
		if limit > 0 && len(out) >= limit {
			break
		}
	}
	return out
}

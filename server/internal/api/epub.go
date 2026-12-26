package api

import (
	"archive/zip"
	"encoding/xml"
	"errors"
	"io"
	"io/fs"
	"strings"
)

// A multipart import has no client-supplied book metadata. Only read the
// package manifest, never extract a directory or evaluate chapter content.
func epubMetadata(filename string) (map[string]any, error) {
	book, err := zip.OpenReader(filename)
	if err != nil {
		return nil, err
	}
	defer book.Close()
	invalid := errors.New("invalid or unsupported EPUB package")
	if len(book.File) > 10000 {
		return nil, invalid
	}
	entries := map[string]*zip.File{}
	var total uint64
	for _, entry := range book.File {
		if entry.FileInfo().IsDir() {
			continue
		}
		if !fs.ValidPath(entry.Name) || strings.Contains(entry.Name, "\\") || !entry.Mode().IsRegular() ||
			entry.UncompressedSize64 > 64_000_000 || entries[entry.Name] != nil || entry.Name == "META-INF/encryption.xml" {
			return nil, invalid
		}
		total += entry.UncompressedSize64
		if total > 300_000_000 {
			return nil, invalid
		}
		entries[entry.Name] = entry
	}
	read := func(name string) ([]byte, error) {
		entry := entries[name]
		if entry == nil || entry.UncompressedSize64 > 4_000_000 {
			return nil, invalid
		}
		r, err := entry.Open()
		if err != nil {
			return nil, err
		}
		defer r.Close()
		b, err := io.ReadAll(io.LimitReader(r, 4_000_001))
		if err != nil || len(b) > 4_000_000 {
			return nil, invalid
		}
		return b, nil
	}
	mime, err := read("mimetype")
	if err != nil || strings.TrimSpace(string(mime)) != "application/epub+zip" {
		return nil, invalid
	}
	var container struct {
		Files []struct {
			Path string `xml:"full-path,attr"`
		} `xml:"rootfiles>rootfile"`
	}
	b, err := read("META-INF/container.xml")
	if err != nil || xml.Unmarshal(b, &container) != nil || len(container.Files) == 0 {
		return nil, invalid
	}
	var opf struct {
		Title   string     `xml:"metadata>title"`
		Authors []string   `xml:"metadata>creator"`
		Items   []struct{} `xml:"spine>itemref"`
		Meta    []struct {
			Property string `xml:"property,attr"`
			Text     string `xml:",chardata"`
		} `xml:"metadata>meta"`
	}
	b, err = read(container.Files[0].Path)
	if err != nil || xml.Unmarshal(b, &opf) != nil || len(opf.Items) == 0 || len(opf.Items) > 4096 {
		return nil, invalid
	}
	for _, m := range opf.Meta {
		if m.Property == "rendition:layout" && strings.TrimSpace(m.Text) == "pre-paginated" {
			return nil, invalid
		}
	}
	meta := map[string]any{"category": "book"}
	if len(opf.Title) <= 2048 {
		meta["title"] = strings.TrimSpace(opf.Title)
	}
	var names []any
	for _, name := range opf.Authors {
		if name = strings.TrimSpace(name); name != "" && len(name) <= 640 && len(names) < 32 {
			names = append(names, name)
		}
	}
	if len(names) > 0 {
		meta["authors"] = names
	}
	return meta, nil
}

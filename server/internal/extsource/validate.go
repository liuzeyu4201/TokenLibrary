package extsource

import (
	"archive/zip"
	"bytes"
	"encoding/xml"
	"io"
	"io/fs"
	"os"
	"strings"

	"tokenlibrary/internal/pdfcheck"
)

type ValidatedBook struct {
	Format   string
	Mime     string
	Title    string
	Authors  []string
	Language string
}

// ValidateBookFile verifies format magic bytes, PDF encryption, and EPUB container/DRM/layout rules
// aligned with TokenLibrary's reader and server import invariants.
func ValidateBookFile(path, format string) (ValidatedBook, error) {
	switch format {
	case FormatPDF:
		return validatePDF(path)
	case FormatEPUB:
		return validateEPUB(path)
	default:
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "仅支持 PDF 与 EPUB 格式", false, nil)
	}
}

func validatePDF(path string) (ValidatedBook, error) {
	f, err := os.Open(path)
	if err != nil {
		return ValidatedBook{}, NewError(500, "STORAGE_ERROR", "无法读取已下载的 PDF 文件", true, err)
	}
	defer f.Close()

	var scan pdfcheck.Scanner
	head := make([]byte, 1024)
	n, err := f.Read(head)
	if err != nil && err != io.EOF {
		return ValidatedBook{}, NewError(500, "STORAGE_ERROR", "读取 PDF 文件失败", true, err)
	}
	head = head[:n]
	if !bytes.Contains(head, []byte("%PDF-")) {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "下载的文件不是有效的 PDF 文档（外部源可能返回了网页或错误提示）", false, nil)
	}
	_, _ = scan.Write(head)
	if _, err := io.Copy(&scan, f); err != nil {
		return ValidatedBook{}, NewError(500, "STORAGE_ERROR", "校验 PDF 文件失败", true, err)
	}
	res := scan.Result()
	if !res.PDF {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "下载的文件不是有效的 PDF 文档", false, nil)
	}
	if res.PasswordRequired {
		return ValidatedBook{}, NewError(422, "PASSWORD_REQUIRED", "该 PDF 已加密并需要打开密码，暂不支持导入", false, nil)
	}
	return ValidatedBook{Format: FormatPDF, Mime: "application/pdf"}, nil
}

func validateEPUB(path string) (ValidatedBook, error) {
	f, err := os.Open(path)
	if err != nil {
		return ValidatedBook{}, NewError(500, "STORAGE_ERROR", "无法读取已下载的 EPUB 文件", true, err)
	}
	magic := make([]byte, 4)
	n, _ := io.ReadFull(f, magic)
	_ = f.Close()
	if n < 4 || magic[0] != 'P' || magic[1] != 'K' || magic[2] != 0x03 || magic[3] != 0x04 {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "下载的文件不是有效的 EPUB 压缩包（外部源可能返回了网页或错误提示）", false, nil)
	}

	book, err := zip.OpenReader(path)
	if err != nil {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 文件损坏或无法解析", false, err)
	}
	defer book.Close()

	if len(book.File) > 10000 {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 内部文件条目过多，已被安全限制拒绝", false, nil)
	}
	entries := make(map[string]*zip.File, len(book.File))
	var total uint64
	for _, entry := range book.File {
		if entry.FileInfo().IsDir() {
			continue
		}
		if entry.Name == "META-INF/encryption.xml" {
			return ValidatedBook{}, NewError(422, "DRM_PROTECTED", "该 EPUB 包含 DRM 或加密内容，暂不支持导入阅读", false, nil)
		}
		if !fs.ValidPath(entry.Name) || strings.Contains(entry.Name, "\\") || !entry.Mode().IsRegular() ||
			entry.UncompressedSize64 > 64_000_000 || entries[entry.Name] != nil {
			return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 压缩包结构不合法", false, nil)
		}
		total += entry.UncompressedSize64
		if total > 300_000_000 {
			return ValidatedBook{}, NewError(422, "TOO_LARGE", "EPUB 解压体积超过安全上限", false, nil)
		}
		entries[entry.Name] = entry
	}
	readEntry := func(name string) ([]byte, error) {
		entry := entries[name]
		if entry == nil || entry.UncompressedSize64 > 4_000_000 {
			return nil, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 缺少必需的清单文件", false, nil)
		}
		r, err := entry.Open()
		if err != nil {
			return nil, NewError(422, "UNSUPPORTED_FORMAT", "无法读取 EPUB 内容", false, err)
		}
		defer r.Close()
		b, err := io.ReadAll(io.LimitReader(r, 4_000_001))
		if err != nil || len(b) > 4_000_000 {
			return nil, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 清单文件过大或损坏", false, err)
		}
		return b, nil
	}

	mimeBytes, err := readEntry("mimetype")
	if err != nil || strings.TrimSpace(string(mimeBytes)) != "application/epub+zip" {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 缺少合法的 mimetype 声明", false, err)
	}
	var container struct {
		Files []struct {
			Path string `xml:"full-path,attr"`
		} `xml:"rootfiles>rootfile"`
	}
	containerBytes, err := readEntry("META-INF/container.xml")
	if err != nil || xml.Unmarshal(containerBytes, &container) != nil || len(container.Files) == 0 {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 缺少合法的 container.xml", false, err)
	}
	var opf struct {
		Title    string     `xml:"metadata>title"`
		Authors  []string   `xml:"metadata>creator"`
		Language string     `xml:"metadata>language"`
		Items    []struct{} `xml:"spine>itemref"`
		Meta     []struct {
			Property string `xml:"property,attr"`
			Text     string `xml:",chardata"`
		} `xml:"metadata>meta"`
	}
	opfBytes, err := readEntry(container.Files[0].Path)
	if err != nil || xml.Unmarshal(opfBytes, &opf) != nil || len(opf.Items) == 0 || len(opf.Items) > 4096 {
		return ValidatedBook{}, NewError(422, "UNSUPPORTED_FORMAT", "EPUB 书脊目录无效或为空", false, err)
	}
	for _, m := range opf.Meta {
		if m.Property == "rendition:layout" && strings.TrimSpace(m.Text) == "pre-paginated" {
			return ValidatedBook{}, NewError(422, "FIXED_LAYOUT_UNSUPPORTED", "该 EPUB 为固定版式，暂不支持，请改选流式 EPUB 或 PDF", false, nil)
		}
	}

	out := ValidatedBook{
		Format:   FormatEPUB,
		Mime:     "application/epub+zip",
		Language: strings.TrimSpace(opf.Language),
	}
	if t := strings.TrimSpace(opf.Title); t != "" && len(t) <= 2048 {
		out.Title = t
	}
	for _, a := range opf.Authors {
		if a = strings.TrimSpace(a); a != "" && len(a) <= 640 && len(out.Authors) < 32 {
			out.Authors = append(out.Authors, a)
		}
	}
	return out, nil
}

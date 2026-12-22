package pdfcheck

import "bytes"

type Classification struct {
	PDF              bool
	PasswordRequired bool
}

var (
	pdfMarker     = []byte("%PDF-")
	encryptMarker = []byte("/Encrypt")
)

// Classify recognizes a PDF header and an encryption dictionary.
// It does not decrypt the file or rewrite the caller's bytes.
func Classify(data []byte) Classification {
	if !bytes.Contains(data, pdfMarker) {
		return Classification{}
	}
	return Classification{PDF: true, PasswordRequired: bytes.Contains(data, encryptMarker)}
}

// Scanner detects PDF headers and encryption dictionaries in a single streaming
// pass using O(1) memory, handling markers split across chunk boundaries.
type Scanner struct {
	hasPDF     bool
	hasEncrypt bool
	tail       [7]byte // len(encryptMarker) - 1
	tailLen    int
}

func (s *Scanner) Write(p []byte) (int, error) {
	if len(p) == 0 || (s.hasPDF && s.hasEncrypt) {
		return len(p), nil
	}
	if s.tailLen > 0 {
		var win [14]byte
		n := copy(win[:], s.tail[:s.tailLen])
		take := len(p)
		if take > len(s.tail) {
			take = len(s.tail)
		}
		n += copy(win[n:], p[:take])
		if !s.hasPDF && bytes.Contains(win[:n], pdfMarker) {
			s.hasPDF = true
		}
		if !s.hasEncrypt && bytes.Contains(win[:n], encryptMarker) {
			s.hasEncrypt = true
		}
	}
	if !s.hasPDF && bytes.Contains(p, pdfMarker) {
		s.hasPDF = true
	}
	if !s.hasEncrypt && bytes.Contains(p, encryptMarker) {
		s.hasEncrypt = true
	}
	if !s.hasPDF || !s.hasEncrypt {
		if len(p) >= len(s.tail) {
			copy(s.tail[:], p[len(p)-len(s.tail):])
			s.tailLen = len(s.tail)
		} else {
			total := s.tailLen + len(p)
			if total > len(s.tail) {
				shift := total - len(s.tail)
				copy(s.tail[:], s.tail[shift:s.tailLen])
				s.tailLen -= shift
			}
			copy(s.tail[s.tailLen:], p)
			s.tailLen += len(p)
		}
	}
	return len(p), nil
}

func (s *Scanner) Result() Classification {
	if !s.hasPDF {
		return Classification{}
	}
	return Classification{PDF: true, PasswordRequired: s.hasEncrypt}
}

package pdfcheck

import "testing"

func TestPasswordProtectedPDFIsMarked(t *testing.T) {
	plain := []byte("%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n")
	locked := []byte("%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R /Encrypt 2 0 R >>\n2 0 obj << /Filter /Standard >> endobj\n%%EOF\n")
	if got := Classify(plain); !got.PDF || got.PasswordRequired {
		t.Fatalf("plain pdf: %+v", got)
	}
	if got := Classify(locked); !got.PDF || !got.PasswordRequired {
		t.Fatalf("locked pdf: %+v", got)
	}
	if got := Classify([]byte("not a pdf")); got.PDF || got.PasswordRequired {
		t.Fatalf("non pdf: %+v", got)
	}
	for _, chunkSize := range []int{1, 2, 3, 5, 7, 8, 13, len(locked)} {
		for _, tc := range []struct {
			name string
			data []byte
			want Classification
		}{
			{"plain", plain, Classification{PDF: true, PasswordRequired: false}},
			{"locked", locked, Classification{PDF: true, PasswordRequired: true}},
			{"nonpdf", []byte("not a pdf /Encrypt"), Classification{PDF: false, PasswordRequired: false}},
		} {
			var s Scanner
			for off := 0; off < len(tc.data); off += chunkSize {
				end := off + chunkSize
				if end > len(tc.data) {
					end = len(tc.data)
				}
				if _, err := s.Write(tc.data[off:end]); err != nil {
					t.Fatalf("%s chunk=%d: %v", tc.name, chunkSize, err)
				}
			}
			if got := s.Result(); got != tc.want {
				t.Fatalf("%s chunk=%d: got %+v want %+v", tc.name, chunkSize, got, tc.want)
			}
		}
	}
}

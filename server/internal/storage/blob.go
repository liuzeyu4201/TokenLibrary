// Package storage defines portable object identities independently of local paths.
package storage

import (
	"encoding/hex"
	"fmt"

	"github.com/google/uuid"
)

// Blob describes immutable bytes. Names, folders, device paths and credentials
// belong to the catalog or the storage provider, never to this descriptor.
type Blob struct {
	Version   int       `json:"version"`
	LibraryID uuid.UUID `json:"libraryId"`
	BlobID    uuid.UUID `json:"blobId"`
	SHA256    string    `json:"sha256"`
	Size      int64     `json:"size"`
	MIME      string    `json:"mime"`
}

func Describe(library, id uuid.UUID, digest []byte, size int64, mime string) Blob {
	return Blob{1, library, id, hex.EncodeToString(digest), size, mime}
}

func LibraryPrefix(library uuid.UUID) string {
	return "v1/libraries/" + library.String()
}

// FileKey is also the relative file name inside a v1 backup.
func FileKey(id uuid.UUID) string {
	s := id.String()
	return fmt.Sprintf("files/%s/%s", s[:2], s)
}

func (b Blob) ObjectKey() string { return LibraryPrefix(b.LibraryID) + "/" + FileKey(b.BlobID) }

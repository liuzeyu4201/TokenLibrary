package storage

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"

	"github.com/google/uuid"
)

// Originals is scoped to a single library. Callers hash and fsync the local
// staging file before Publish. A remote backend can stream it to Blob.ObjectKey.
// Open must support seeks for HTTP ranges. Delete must tolerate missing objects.
type Originals interface {
	Publish(context.Context, Blob, string) error
	Open(context.Context, Blob) (io.ReadSeekCloser, error)
	Delete(context.Context, uuid.UUID) error
}

// Disk preserves the original single-library layout. Changing a book's title,
// folder, provider or device must never change its blob ID.
type Disk struct {
	Root      string
	LibraryID uuid.UUID
}

func DiskPath(root string, id uuid.UUID) string {
	s := id.String()
	return filepath.Join(root, "files", "objects", s[:2], s)
}

func (d Disk) check(ctx context.Context, b Blob, path string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if b.LibraryID != d.LibraryID || b.Version != 1 {
		return errors.New("wrong library or storage version")
	}
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Size() != b.Size {
		return errors.New("invalid original or size")
	}
	return nil
}

func (d Disk) Publish(ctx context.Context, b Blob, staged string) error {
	if err := d.check(ctx, b, staged); err != nil {
		return err
	}
	dst := DiskPath(d.Root, b.BlobID)
	if err := os.MkdirAll(filepath.Dir(dst), 0750); err != nil {
		return err
	}
	if err := os.Rename(staged, dst); err != nil {
		return err
	}
	parent, err := os.Open(filepath.Dir(dst))
	if err != nil {
		return err
	}
	defer parent.Close()
	return parent.Sync()
}

func (d Disk) Open(ctx context.Context, b Blob) (io.ReadSeekCloser, error) {
	path := DiskPath(d.Root, b.BlobID)
	if err := d.check(ctx, b, path); err != nil {
		return nil, err
	}
	return os.Open(path)
}

func (d Disk) Delete(ctx context.Context, id uuid.UUID) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	err := os.Remove(DiskPath(d.Root, id))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

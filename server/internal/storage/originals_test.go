package storage

import (
	"context"
	"crypto/sha256"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/google/uuid"
)

func TestDiskKeepsLegacyKeysAndIsolatesLibrary(t *testing.T) {
	ctx := context.Background()
	disk := Disk{Root: t.TempDir(), LibraryID: uuid.New()}
	sum := sha256.Sum256([]byte("payload"))
	id := uuid.New()
	blob := Describe(disk.LibraryID, id, sum[:], 7, "text/plain")
	stage := filepath.Join(disk.Root, "staged")
	if err := os.WriteFile(stage, []byte("payload"), 0600); err != nil {
		t.Fatal(err)
	}
	bad := blob
	bad.LibraryID = uuid.New()
	if err := disk.Publish(ctx, bad, stage); err == nil {
		t.Fatal("wrong library")
	}
	if err := disk.Publish(ctx, blob, stage); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(disk.Root, "files", "objects", id.String()[:2], id.String())); err != nil {
		t.Fatal(err)
	}
	if _, err := disk.Open(ctx, bad); err == nil {
		t.Fatal("read across libraries")
	}
	in, err := disk.Open(ctx, blob)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := in.Seek(3, io.SeekStart); err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(in)
	in.Close()
	if err != nil || string(got) != "load" {
		t.Fatal("range read failed")
	}
	for range 2 {
		if err := disk.Delete(ctx, id); err != nil {
			t.Fatal(err)
		}
	}
}

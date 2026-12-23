package storage

import (
	"crypto/sha256"
	"encoding/json"
	"os"
	"testing"

	"github.com/google/uuid"
)

func TestPortableBlobContract(t *testing.T) {
	raw, err := os.ReadFile("../../../tests/fixtures/storage-blob-v1.json")
	if err != nil {
		t.Fatal(err)
	}
	var fixture Blob
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte("complete"))
	got := Describe(uuid.MustParse("b76b800b-1662-4bb1-a059-d11a2d442654"), uuid.MustParse("a7c46d46-4bc0-431c-bd7a-b39d54eeb940"), sum[:], 8, "application/pdf")
	if fixture != got || got.ObjectKey() != "v1/libraries/b76b800b-1662-4bb1-a059-d11a2d442654/files/a7/a7c46d46-4bc0-431c-bd7a-b39d54eeb940" {
		t.Fatalf("storage contract mismatch: %+v", got)
	}
}

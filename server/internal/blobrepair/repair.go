package blobrepair

import (
	"bytes"
	"crypto/sha256"
	"errors"
)

var (
	ErrNotRepairable = errors.New("blob is not unavailable")
	ErrMismatch      = errors.New("repair bytes do not match the original blob")
)

// Accept reports whether these bytes may replace an unavailable blob.
// The original hash and size are the only accepted identity.
func Accept(state string, expectedHash []byte, expectedSize int64, body []byte) error {
	sum := sha256.Sum256(body)
	return AcceptDigest(state, expectedHash, expectedSize, sum[:], int64(len(body)))
}

// AcceptDigest validates a streaming repair without buffering the entire blob in memory.
func AcceptDigest(state string, expectedHash []byte, expectedSize int64, actualHash []byte, actualSize int64) error {
	if state != "unavailable" {
		return ErrNotRepairable
	}
	if actualSize != expectedSize || !bytes.Equal(actualHash, expectedHash) {
		return ErrMismatch
	}
	return nil
}

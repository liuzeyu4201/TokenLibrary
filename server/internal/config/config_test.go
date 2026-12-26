package config

import (
	"path/filepath"
	"testing"
	"time"
)

func TestTrashRetentionDefaultsAndValidation(t *testing.T) {
	var zero Config
	if got := zero.TrashRetention(); got != 7*24*time.Hour {
		t.Fatalf("zero Config.TrashRetention() = %v, want 7d", got)
	}

	root := t.TempDir()
	setRequired := func(t *testing.T) {
		t.Helper()
		t.Setenv("DATABASE_URL", "postgres://user:pass@127.0.0.1:5432/tl")
		t.Setenv("DATA_ROOT", filepath.Join(root, "data"))
		t.Setenv("BACKUP_ROOT", filepath.Join(root, "backup"))
		t.Setenv("ADMIN_USERNAME", "token")
		t.Setenv("ADMIN_PASSWORD_HASH", "argon2id$dummy")
	}

	t.Run("default 7 days", func(t *testing.T) {
		setRequired(t)
		t.Setenv("TRASH_RETENTION_DAYS", "")
		cfg, err := Load()
		if err != nil {
			t.Fatalf("Load() error = %v", err)
		}
		if cfg.TrashRetentionDays != 7 || cfg.TrashRetention() != 7*24*time.Hour {
			t.Fatalf("got days=%d duration=%v, want 7 / 168h", cfg.TrashRetentionDays, cfg.TrashRetention())
		}
	})

	t.Run("custom positive days", func(t *testing.T) {
		setRequired(t)
		t.Setenv("TRASH_RETENTION_DAYS", "14")
		cfg, err := Load()
		if err != nil {
			t.Fatalf("Load() error = %v", err)
		}
		if cfg.TrashRetentionDays != 14 || cfg.TrashRetention() != 14*24*time.Hour {
			t.Fatalf("got days=%d duration=%v, want 14 / 336h", cfg.TrashRetentionDays, cfg.TrashRetention())
		}
	})

	for _, invalid := range []string{"0", "-5", "abc"} {
		t.Run("reject invalid "+invalid, func(t *testing.T) {
			setRequired(t)
			t.Setenv("TRASH_RETENTION_DAYS", invalid)
			if _, err := Load(); err == nil {
				t.Fatalf("Load() accepted invalid TRASH_RETENTION_DAYS=%q", invalid)
			}
		})
	}
}

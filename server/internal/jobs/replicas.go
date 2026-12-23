package jobs

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"tokenlibrary/internal/config"
	"tokenlibrary/internal/storage"
	"tokenlibrary/internal/store"
)

// A destination receives only committed, immutable snapshots. An object-store
// adapter can use the same prefix, upload the payloads first and commit last.
type snapshotTarget interface {
	prune(context.Context, time.Time) error
	ensure(context.Context, snapshotSource) (verified bool, err error)
}

type snapshotSource struct {
	id   uuid.UUID
	dir  string
	hash []byte
}

func (r *Runner) startReplicaWorkers(ctx context.Context) func() {
	r.mu.Lock()
	defer r.mu.Unlock()
	var workers sync.WaitGroup
	for name, root := range r.S.Cfg.BackupTargets {
		wake := make(chan struct{}, 1)
		r.replicas = append(r.replicas, wake)
		workers.Add(1)
		go func() {
			defer workers.Done()
			t := &directoryTarget{name: name, root: root, s: r.S, checked: make(map[uuid.UUID]time.Time)}
			ticker := time.NewTicker(15 * time.Minute)
			defer ticker.Stop()
			for {
				if err := reconcile(ctx, r.S, name, t); err != nil && ctx.Err() == nil {
					log.Printf("backup replica target=%s failed: %v", name, err)
				}
				select {
				case <-ctx.Done():
					return
				case <-ticker.C:
				case <-wake:
				}
			}
		}()
	}
	return workers.Wait
}

func reconcile(ctx context.Context, s *store.Store, name string, target snapshotTarget) error {
	// Do not hold database connections while waiting for a removable drive.
	rows, err := s.Pool.Query(ctx, `SELECT id,manifest_hash FROM backups WHERE state='success'
		AND verified_at IS NOT NULL AND expires_at > now() ORDER BY snapshot_at DESC`)
	if err != nil {
		return err
	}
	var sources []snapshotSource
	for rows.Next() {
		var src snapshotSource
		if err := rows.Scan(&src.id, &src.hash); err != nil {
			rows.Close()
			return err
		}
		src.dir = filepath.Join(s.Cfg.BackupRoot, src.id.String())
		sources = append(sources, src)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	if err := target.prune(ctx, time.Now()); err != nil {
		return fmt.Errorf("retention: %w", err)
	}
	var failures []error
	for _, src := range sources {
		if err := ctx.Err(); err != nil {
			return err
		}
		verified, err := target.ensure(ctx, src)
		if err != nil {
			failures = append(failures, fmt.Errorf("backup=%s: %w", src.id, err))
		} else if verified {
			log.Printf("backup replica target=%s backup=%s verified", name, src.id)
		}
	}
	return errors.Join(failures...)
}

// Each directoryTarget belongs to one worker. A missing drive must never be
// recreated as a directory on the system disk.
type directoryTarget struct {
	name, root string
	s          *store.Store
	checked    map[uuid.UUID]time.Time
}

func (t *directoryTarget) directory() (string, error) {
	return replicaDirectory(t.s.Cfg, t.s.LibID, t.name, t.root, true)
}

func replicaDirectory(cfg config.Config, library uuid.UUID, name, root string, create bool) (string, error) {
	if err := ValidateRoots(cfg.DataRoot, root); err != nil {
		return "", err
	}
	if err := ValidateRoots(cfg.BackupRoot, root); err != nil {
		return "", err
	}
	marker := filepath.Join(root, ".tokenlibrary-target")
	info, err := os.Lstat(marker)
	if err != nil || !info.Mode().IsRegular() || info.Size() > 64 {
		return "", errors.New("target offline or marker missing")
	}
	label, err := os.ReadFile(marker)
	if err != nil || strings.TrimSpace(string(label)) != name {
		return "", errors.New("target identity mismatch")
	}
	dir := root
	for _, part := range strings.Split(storage.LibraryPrefix(library)+"/backups", "/") {
		dir = filepath.Join(dir, part)
		if create {
			if err := os.Mkdir(dir, 0750); err != nil && !errors.Is(err, os.ErrExist) {
				return "", err
			}
		}
		info, err := os.Lstat(dir)
		if err != nil || !info.IsDir() {
			return "", errors.New("unsafe replica directory")
		}
	}
	return dir, nil
}

// VerifyLatestCopies is read-only. It does not start a second server, claim
// singleton ownership or create any directories, even for offline volumes.
func VerifyLatestCopies(ctx context.Context, cfg config.Config) (string, []string, error) {
	pool, err := pgxpool.New(ctx, cfg.DatabaseURL)
	if err != nil {
		return "", nil, errors.New("cannot open backup catalog")
	}
	defer pool.Close()
	var id, library uuid.UUID
	var digest []byte
	err = pool.QueryRow(ctx, `SELECT b.id,l.id,b.manifest_hash FROM backups b CROSS JOIN libraries l
		WHERE b.state='success' AND b.verified_at IS NOT NULL AND b.expires_at>now()
		ORDER BY b.snapshot_at DESC LIMIT 1`).Scan(&id, &library, &digest)
	if err != nil || len(digest) != sha256.Size {
		return "", nil, errors.New("no current verified backup or catalog unavailable")
	}
	var verified []string
	var failures []error
	check := func(name, root string, err error) {
		dir := filepath.Join(root, id.String())
		if err == nil {
			var m Manifest
			m, err = readManifest(ctx, dir, time.Now(), false, digest)
			if err == nil {
				err = verifyContents(ctx, dir, m)
				if m.LibraryID != library.String() || m.BackupID != id.String() || !m.ExpiresAt.After(time.Now()) {
					err = errors.New("invalid or expired snapshot")
				}
			}
		}
		if err != nil {
			failures = append(failures, fmt.Errorf("target=%s: %w", name, err))
			return
		}
		verified = append(verified, name)
	}
	check("primary", cfg.BackupRoot, ValidateRoots(cfg.DataRoot, cfg.BackupRoot))
	for name, root := range cfg.BackupTargets {
		dir, err := replicaDirectory(cfg, library, name, root, false)
		check(name, dir, err)
	}
	sort.Strings(verified)
	return id.String(), verified, errors.Join(failures...)
}

func (t *directoryTarget) ensure(ctx context.Context, src snapshotSource) (bool, error) {
	dir, err := t.directory()
	if err != nil {
		return false, err
	}
	if len(src.hash) != sha256.Size {
		return false, errors.New("missing committed digest")
	}
	dst := filepath.Join(dir, src.id.String())
	if _, err := os.Lstat(dst); err == nil {
		// Never replace a published copy, even if damaged. Periodically
		// re-read the bytes, without rehashing every book every 15 minutes.
		m, err := readManifest(ctx, dst, time.Now(), false, src.hash)
		if err != nil {
			return false, err
		}
		if time.Since(t.checked[src.id]) < 24*time.Hour {
			return false, nil
		}
		if err := verifyContents(ctx, dst, m); err != nil {
			return false, err
		}
		t.checked[src.id] = time.Now()
		return true, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return false, err
	}

	m, err := readManifest(ctx, src.dir, time.Now(), false, src.hash)
	if err != nil {
		return false, err
	}
	if m.LibraryID != t.s.LibID.String() || m.BackupID != src.id.String() {
		return false, errors.New("backup identity mismatch")
	}
	stage, err := os.MkdirTemp(dir, ".partial-"+src.id.String()+"-")
	if err != nil {
		return false, err
	}
	defer os.RemoveAll(stage)
	for _, file := range m.Files {
		path := filepath.Join(src.dir, file.Path)
		if err := rejectSymlinkPath(src.dir, path); err != nil {
			return false, err
		}
		copy, err := copyChecked(ctx, path, filepath.Join(stage, file.Path), file.Path)
		if err != nil {
			return false, err
		}
		if copy.Size != file.Size || copy.SHA256 != file.SHA256 {
			return false, fmt.Errorf("source changed: %s", file.Path)
		}
	}
	for _, name := range []string{"manifest.json", "manifest.sha256"} {
		if _, err := copyChecked(ctx, filepath.Join(src.dir, name), filepath.Join(stage, name), name); err != nil {
			return false, err
		}
	}
	copied, err := readManifest(ctx, stage, time.Now(), true, src.hash)
	if err != nil {
		return false, err
	}
	if err := verifyContents(ctx, stage, copied); err != nil {
		return false, err
	}
	if err := syncTreeDirectories(stage); err != nil {
		return false, err
	}
	if err := ctx.Err(); err != nil {
		return false, err
	}
	if !m.ExpiresAt.After(time.Now()) {
		return false, errors.New("snapshot expired during replication")
	}
	if err := os.Rename(stage, dst); err != nil {
		return false, err
	}
	if err := syncDirectory(dir); err != nil {
		return false, err
	}
	t.checked[src.id] = time.Now()
	return true, nil
}

func (t *directoryTarget) prune(ctx context.Context, now time.Time) error {
	dir, err := t.directory()
	if err != nil {
		return err
	}
	items, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	for _, item := range items {
		if err := ctx.Err(); err != nil {
			return err
		}
		if !item.IsDir() {
			continue
		}
		name := item.Name()
		path := filepath.Join(dir, name)
		if strings.HasPrefix(name, ".partial-") {
			rest := strings.TrimPrefix(name, ".partial-")
			if len(rest) <= 37 || rest[36] != '-' {
				continue
			}
			if _, err := uuid.Parse(rest[:36]); err != nil {
				continue
			}
			if info, err := item.Info(); err == nil && now.Sub(info.ModTime()) >= 7*24*time.Hour {
				if err := removeBackupDirectory(path); err != nil {
					return err
				}
			}
			continue
		}
		id, err := uuid.Parse(name)
		if err != nil || name != id.String() {
			continue
		}
		// Only prune snapshots in this library's namespace whose complete
		// manifest proves the original seven-day deadline has passed.
		m, err := readManifest(ctx, path, time.Time{}, false, nil)
		if err != nil || m.BackupID != name || m.LibraryID != t.s.LibID.String() || m.ExpiresAt.After(now) {
			continue
		}
		if err := removeBackupDirectory(path); err != nil {
			return err
		}
		delete(t.checked, id)
	}
	return nil
}

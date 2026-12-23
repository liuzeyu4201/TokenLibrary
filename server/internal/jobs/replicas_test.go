package jobs

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"tokenlibrary/internal/config"
	"tokenlibrary/internal/storage"
	"tokenlibrary/internal/store"
)

func TestReplicaRootValidation(t *testing.T) {
	for _, targets := range []map[string]string{
		{"a": "/data/sub"}, {"a": "/backup"}, {"a": "/a", "b": "/a/other"},
		{"a": "/a", "b": "/a"}, {"a": "relative"}, {"../a": "/a"}, {"a": "/a/../b"},
	} {
		if config.ValidateTargets("/data", "/backup", targets) == nil {
			t.Fatal("unsafe targets accepted", targets)
		}
	}
	must(t, config.ValidateTargets("/data", "/backup", map[string]string{"a": "/disk-1", "b": "/disk-2"}))
}

func TestReplicaDiskIdentityAndSymlinks(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	must(t, err)
	s := &store.Store{LibID: uuid.New(), Cfg: config.Config{DataRoot: filepath.Join(root, "data"), BackupRoot: filepath.Join(root, "primary")}}
	for _, d := range []string{s.Cfg.DataRoot, s.Cfg.BackupRoot} {
		must(t, os.Mkdir(d, 0700))
	}
	target := &directoryTarget{s: s, root: filepath.Join(root, "disk"), name: "disk"}
	if _, err := target.directory(); err == nil {
		t.Fatal("created offline target")
	}
	must(t, os.Mkdir(target.root, 0700))
	marker := filepath.Join(target.root, ".tokenlibrary-target")
	must(t, os.WriteFile(marker, []byte("other"), 0600))
	if _, err := target.directory(); err == nil {
		t.Fatal("accepted swapped disk")
	}
	must(t, os.WriteFile(marker, []byte("disk"), 0600))
	must(t, os.Symlink(s.Cfg.DataRoot, filepath.Join(target.root, "v1")))
	if _, err := target.directory(); err == nil {
		t.Fatal("followed target symlink")
	}
	if _, err := os.Stat(filepath.Join(s.Cfg.DataRoot, "libraries")); !os.IsNotExist(err) {
		t.Fatal("wrote into data root")
	}
}

func TestIndependentBackupTargetsRestoreAndRecover(t *testing.T) {
	s, cfg, root := localPG(t)
	ctx := context.Background()
	blob, original := seedBlob(t, s, "replica original")
	seedDocument(t, s, blob, false)
	cfg.BackupTargets = map[string]string{"east": filepath.Join(root, "east"), "west": filepath.Join(root, "west")}
	s.Cfg.BackupTargets = cfg.BackupTargets
	mount := func(name string) {
		dir := cfg.BackupTargets[name]
		must(t, os.Mkdir(dir, 0700))
		must(t, os.WriteFile(filepath.Join(dir, ".tokenlibrary-target"), []byte(name), 0600))
	}
	mount("east")
	r := &Runner{S: s}
	run, stop := context.WithCancel(ctx)
	wait := r.startReplicaWorkers(run)
	defer func() { stop(); wait() }()
	must(t, r.RunBackup(ctx))
	var id uuid.UUID
	var primary string
	must(t, s.Pool.QueryRow(ctx, "SELECT id,path FROM backups WHERE state='success'").Scan(&id, &primary))
	target := func(name string) *directoryTarget {
		return &directoryTarget{s: s, name: name, root: cfg.BackupTargets[name], checked: make(map[uuid.UUID]time.Time)}
	}
	east, west := target("east"), target("west")
	rootA, err := east.directory()
	must(t, err)
	a := filepath.Join(rootA, id.String())
	for deadline := time.Now().Add(8 * time.Second); ; {
		if _, err := os.Stat(a); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("healthy disk did not receive automatic copy")
		}
		time.Sleep(20 * time.Millisecond)
	}
	stop()
	wait()
	check := func(want string, complete bool) {
		t.Helper()
		got, names, err := VerifyLatestCopies(ctx, cfg)
		if got != id.String() || strings.Join(names, ",") != want || (err == nil) != complete {
			t.Fatalf("unexpected verification report: %s %v %v", got, names, err)
		}
	}
	check("east,primary", false)
	if _, err := os.Stat(west.root); !os.IsNotExist(err) {
		t.Fatal("missing mount recreated")
	}
	must(t, reconcile(ctx, s, "east", east))
	if err := reconcile(ctx, s, "west", west); err == nil {
		t.Fatal("missing disk reported success")
	}
	mount("west")
	must(t, reconcile(ctx, s, "west", west))
	check("east,primary,west", true)
	rootB, err := west.directory()
	must(t, err)
	b := filepath.Join(rootB, id.String())
	for _, dir := range []string{primary, a, b} {
		m, err := VerifyBackup(ctx, dir, time.Now())
		must(t, err)
		if m.BackupID != id.String() || len(m.Files) != 2 || m.Files[1].MIME != "application/pdf" {
			t.Fatal("manifest mismatch")
		}
	}
	// A damaged copy must not be overwritten or influence the other targets.
	must(t, os.WriteFile(filepath.Join(a, storage.FileKey(blob)), []byte("corrupted"), 0600))
	check("primary,west", false)
	if err := reconcile(ctx, s, "east", target("east")); err == nil {
		t.Fatal("altered replica accepted")
	}
	if _, err := VerifyBackup(ctx, primary, time.Now()); err != nil {
		t.Fatal(err)
	}
	must(t, os.Rename(primary, primary+"-offline"))
	check("west", false)
	_, err = s.Pool.Exec(ctx, "CREATE DATABASE from_replica")
	must(t, err)
	restore := cfg
	restore.DataRoot = filepath.Join(root, "restored")
	restore.BackupRoot = rootB
	restore.DatabaseURL = strings.Replace(cfg.DatabaseURL, "/postgres?", "/from_replica?", 1)
	_, err = RestoreBackup(ctx, b, restore)
	must(t, err)
	restored, err := os.ReadFile(store.BlobPath(restore.DataRoot, blob))
	must(t, err)
	if !bytes.Equal(original, restored) {
		t.Fatal("restore did not recover the original")
	}
	unrelated := filepath.Join(rootB, uuid.NewString())
	must(t, os.Mkdir(unrelated, 0700))
	must(t, west.prune(ctx, time.Now().Add(8*24*time.Hour)))
	if _, err := os.Stat(b); !os.IsNotExist(err) {
		t.Fatal("expired copy retained")
	}
	if _, err := os.Stat(unrelated); err != nil {
		t.Fatal("removed unrelated data")
	}
}

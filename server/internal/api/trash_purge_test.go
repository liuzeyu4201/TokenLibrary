package api_test

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"

	"tokenlibrary/internal/api"
	"tokenlibrary/internal/jobs"
	"tokenlibrary/internal/store"
	"tokenlibrary/internal/testdb"
)

func (f *syncFixture) uploadBlob(blobID, mime string, body []byte) {
	f.t.Helper()
	sum := sha256.Sum256(body)
	initBody := fmt.Sprintf(`{"blobId":%q,"size":%d,"sha256":%q,"mime":%q}`, blobID, len(body), hex.EncodeToString(sum[:]), mime)
	upload := f.decode(post(f.t, f.url+"/api/v1/uploads", initBody, f.token, f.epoch, ""), 200)
	if upload["state"] == "ready" || upload["state"] == "complete" {
		return
	}
	uid := upload["uploadId"].(string)
	for i, start := 0, 0; start < len(body); i, start = i+1, start+1048576 {
		end := start + 1048576
		if end > len(body) {
			end = len(body)
		}
		chunk := body[start:end]
		hash := sha256.Sum256(chunk)
		req, _ := http.NewRequest(http.MethodPut, f.url+"/api/v1/uploads/"+uid+"/chunks/"+strconv.Itoa(i), bytes.NewReader(chunk))
		req.Header.Set("Authorization", "Bearer "+f.token)
		req.Header.Set("X-Library-Epoch", f.epoch)
		req.Header.Set("X-Chunk-SHA256", hex.EncodeToString(hash[:]))
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			f.t.Fatal(err)
		}
		f.decode(res, 200)
	}
	f.decode(post(f.t, f.url+"/api/v1/uploads/"+uid+"/complete", `{}`, f.token, f.epoch, ""), 200)
}

func (f *syncFixture) purgeTrashRaw(opID string, ids []string) *http.Response {
	f.t.Helper()
	payload := map[string]any{
		"operationId": opID,
		"epoch":       f.epoch,
		"ids":         ids,
	}
	raw, _ := json.Marshal(payload)
	return post(f.t, f.url+"/api/v1/trash/purge", string(raw), f.token, f.epoch, opID)
}

func (f *syncFixture) purgeTrash(ids []string) (map[string]any, string, string) {
	f.t.Helper()
	opID := uuid.NewString()
	payload := map[string]any{
		"operationId": opID,
		"epoch":       f.epoch,
		"ids":         ids,
	}
	raw, _ := json.Marshal(payload)
	res := post(f.t, f.url+"/api/v1/trash/purge", string(raw), f.token, f.epoch, opID)
	return f.decode(res, 200), opID, string(raw)
}

func stringSlice(t *testing.T, v any) []string {
	t.Helper()
	arr, ok := v.([]any)
	if !ok {
		t.Fatalf("expected []any, got %T (%#v)", v, v)
	}
	out := make([]string, 0, len(arr))
	for _, item := range arr {
		out = append(out, item.(string))
	}
	return out
}

func TestTrashDefaultsToSevenDayRetention(t *testing.T) {
	f := newSyncFixture(t)
	id := uuid.NewString()
	f.note(id, "seven-day.md", "body", nil)
	before := time.Now().UTC()
	res, _, _ := f.op("trash", id, 0, map[string]any{}, nil)
	after := time.Now().UTC()

	rawPurgeAt, ok := snapshotOf(t, res)["purgeAt"].(string)
	if !ok || rawPurgeAt == "" {
		t.Fatalf("missing purgeAt in trash snapshot: %#v", res)
	}
	purgeAt, err := time.Parse(time.RFC3339Nano, rawPurgeAt)
	if err != nil {
		t.Fatalf("parse purgeAt: %v", err)
	}
	minWant := before.Add(7*24*time.Hour - time.Minute)
	maxWant := after.Add(7*24*time.Hour + time.Minute)
	if purgeAt.Before(minWant) || purgeAt.After(maxWant) {
		t.Fatalf("purgeAt=%s outside 7-day window [%s, %s]", purgeAt, minWant, maxWant)
	}
}

func TestManualPurgeDeletesObjectRowsAndUnreferencedBlobsImmediately(t *testing.T) {
	f := newSyncFixture(t)
	ctx := context.Background()

	// Upload three blobs: exclusive PDF, replaced-annotation old PDF, and a shared PDF.
	exclusiveBlob := uuid.NewString()
	oldAnnBlob := uuid.NewString()
	sharedBlob := uuid.NewString()
	f.uploadBlob(exclusiveBlob, "application/pdf", []byte("%PDF-1.7 exclusive content"))
	f.uploadBlob(oldAnnBlob, "application/pdf", []byte("%PDF-1.7 old annotation pdf"))
	f.uploadBlob(sharedBlob, "application/pdf", []byte("%PDF-1.7 shared content"))
	blobPath := func(id string) string {
		return store.BlobPath(f.s.Cfg.DataRoot, uuid.MustParse(id))
	}
	for _, uploaded := range []string{exclusiveBlob, oldAnnBlob, sharedBlob} {
		if _, err := os.Stat(blobPath(uploaded)); err != nil {
			t.Fatalf("uploaded blob file %s missing before purge: %v", uploaded, err)
		}
	}

	pdfToDelete := uuid.NewString()
	f.op("createPDF", pdfToDelete, 0, map[string]any{
		"parentId":  f.root,
		"name":      "book.pdf",
		"pdfBlobId": exclusiveBlob,
		"annotations": []any{
			map[string]any{
				"id":             uuid.NewString(),
				"type":           "highlight",
				"pageIndex":      0,
				"geometry":       map[string]any{"x": 1, "y": 2, "width": 3, "height": 4},
				"color":          "#FFE08A",
				"text":           "old page quote",
				"placementState": "needs_review",
				"pdfBlobId":      oldAnnBlob,
			},
		},
	}, nil)

	sharedDocDelete := uuid.NewString()
	sharedDocKeep := uuid.NewString()
	f.op("createPDF", sharedDocDelete, 0, map[string]any{"parentId": f.root, "name": "copy1.pdf", "pdfBlobId": sharedBlob}, nil)
	f.op("createPDF", sharedDocKeep, 0, map[string]any{"parentId": f.root, "name": "copy2.pdf", "pdfBlobId": sharedBlob}, nil)

	f.op("trash", pdfToDelete, 0, map[string]any{}, nil)
	f.op("trash", sharedDocDelete, 0, map[string]any{}, nil)

	meta := f.decode(get(t, f.url+"/api/v1/meta", f.token, f.epoch), 200)
	beforeSeq := meta["latestSeq"].(string)

	// Connect a WebSocket client to confirm real-time change broadcast on manual purge.
	wsURL := "ws" + strings.TrimPrefix(f.url, "http") + "/api/v1/ws"
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, http.Header{"Authorization": []string{"Bearer " + f.token}})
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	defer conn.Close()

	data, opID, wire := f.purgeTrash([]string{pdfToDelete, sharedDocDelete})
	if data["status"] != "committed" || data["replayed"] != false {
		t.Fatalf("unexpected purge response: %#v", data)
	}
	gotPurged := stringSlice(t, data["purgedIds"])
	wantPurged := []string{pdfToDelete, sharedDocDelete}
	slices.Sort(wantPurged)
	if !slices.Equal(gotPurged, wantPurged) {
		t.Fatalf("purgedIds=%v want=%v", gotPurged, wantPurged)
	}

	// Verify WS notification arrived.
	_ = conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	_, msg, err := conn.ReadMessage()
	if err != nil {
		t.Fatalf("expected ws notification after purge: %v", err)
	}
	if !strings.Contains(string(msg), "changes_available") {
		t.Fatalf("unexpected ws message: %s", string(msg))
	}

	// Verify GET /objects returns 410 GONE and DB rows are physically removed.
	for _, id := range wantPurged {
		res := get(t, f.url+"/api/v1/objects/"+id, f.token, f.epoch)
		_ = read(t, res)
		if res.StatusCode != 410 {
			t.Fatalf("object %s status=%d want 410", id, res.StatusCode)
		}
		var objCount, docCount, revCount, annCount, tombCount int
		_ = f.s.Pool.QueryRow(ctx, `SELECT count(*) FROM objects WHERE id=$1`, id).Scan(&objCount)
		_ = f.s.Pool.QueryRow(ctx, `SELECT count(*) FROM documents WHERE object_id=$1`, id).Scan(&docCount)
		_ = f.s.Pool.QueryRow(ctx, `SELECT count(*) FROM revisions WHERE object_id=$1`, id).Scan(&revCount)
		_ = f.s.Pool.QueryRow(ctx, `SELECT count(*) FROM annotations WHERE document_id=$1`, id).Scan(&annCount)
		_ = f.s.Pool.QueryRow(ctx, `SELECT count(*) FROM tombstones WHERE library_id=$1 AND object_id=$2`, f.s.LibID, id).Scan(&tombCount)
		if objCount != 0 || docCount != 0 || revCount != 0 || annCount != 0 || tombCount != 1 {
			t.Fatalf("purge left unexpected rows for %s: obj=%d doc=%d rev=%d ann=%d tomb=%d", id, objCount, docCount, revCount, annCount, tombCount)
		}
	}

	// Verify exclusive + old-annotation blobs are immediately deleted from DB and disk,
	// while sharedBlob (still referenced by sharedDocKeep) remains intact.
	for _, removedBlob := range []string{exclusiveBlob, oldAnnBlob} {
		var count int
		_ = f.s.Pool.QueryRow(ctx, `SELECT count(*) FROM blobs WHERE id=$1`, removedBlob).Scan(&count)
		if count != 0 {
			t.Fatalf("unreferenced blob %s still in blobs table", removedBlob)
		}
		if _, err := os.Stat(blobPath(removedBlob)); !os.IsNotExist(err) {
			t.Fatalf("unreferenced blob file %s still on disk (err=%v)", removedBlob, err)
		}
	}
	var sharedCount int
	_ = f.s.Pool.QueryRow(ctx, `SELECT count(*) FROM blobs WHERE id=$1 AND state='ready'`, sharedBlob).Scan(&sharedCount)
	if sharedCount != 1 {
		t.Fatalf("shared blob was removed prematurely")
	}
	if _, err := os.Stat(blobPath(sharedBlob)); err != nil {
		t.Fatalf("shared blob file missing from disk: %v", err)
	}

	// Verify incremental changes emit deletedIds for other devices.
	changes := f.decode(get(t, f.url+"/api/v1/sync/changes?after="+beforeSeq, f.token, f.epoch), 200)["changes"].([]any)
	deletedFromChanges := []string{}
	for _, raw := range changes {
		ev := raw.(map[string]any)
		for _, id := range stringSlice(t, ev["deletedIds"]) {
			deletedFromChanges = append(deletedFromChanges, id)
		}
	}
	slices.Sort(deletedFromChanges)
	if !slices.Equal(deletedFromChanges, wantPurged) {
		t.Fatalf("changes deletedIds=%v want=%v", deletedFromChanges, wantPurged)
	}

	// Verify idempotent replay returns 200 with replayed=true (never 410 GONE).
	replay := f.decode(post(t, f.url+"/api/v1/trash/purge", wire, f.token, f.epoch, opID), 200)
	if replay["replayed"] != true || replay["changeSeq"] != data["changeSeq"] {
		t.Fatalf("unexpected idempotent replay: %#v", replay)
	}
	if !slices.Equal(stringSlice(t, replay["purgedIds"]), wantPurged) {
		t.Fatalf("replayed purgedIds mismatch: %#v", replay)
	}

	// Reusing the same operationId with different payload must return 409 IDEMPOTENCY_MISMATCH.
	mismatchPayload, _ := json.Marshal(map[string]any{"operationId": opID, "epoch": f.epoch, "ids": []string{pdfToDelete}})
	mismatchRes := post(t, f.url+"/api/v1/trash/purge", string(mismatchPayload), f.token, f.epoch, opID)
	mismatchBody := read(t, mismatchRes)
	if mismatchRes.StatusCode != 409 || !strings.Contains(mismatchBody, "IDEMPOTENCY_MISMATCH") {
		t.Fatalf("expected 409 IDEMPOTENCY_MISMATCH, got %d %s", mismatchRes.StatusCode, mismatchBody)
	}

	// A new operationId targeting already-purged objects succeeds idempotently as no_change.
	again, _, _ := f.purgeTrash([]string{pdfToDelete})
	if again["status"] != "no_change" || len(stringSlice(t, again["purgedIds"])) != 0 {
		t.Fatalf("expected no_change for already purged object, got %#v", again)
	}
	if !slices.Equal(stringSlice(t, again["alreadyPurgedIds"]), []string{pdfToDelete}) {
		t.Fatalf("expected alreadyPurgedIds=[%s], got %#v", pdfToDelete, again["alreadyPurgedIds"])
	}
}

func TestManualPurgeFolderBatchIsolationAndActiveProtection(t *testing.T) {
	f := newSyncFixture(t)
	outer := uuid.NewString()
	nested := uuid.NewString()
	leaf := uuid.NewString()
	prior := uuid.NewString()
	rescued := uuid.NewString()
	unrelatedTrash := uuid.NewString()

	f.op("createFolder", outer, 0, map[string]any{"parentId": f.root, "name": "Outer"}, nil)
	f.op("createFolder", nested, 0, map[string]any{"parentId": outer, "name": "Nested"}, nil)
	f.op("createMarkdown", leaf, 0, map[string]any{"parentId": nested, "name": "leaf.md", "markdownSource": "leaf"}, nil)
	f.op("createMarkdown", prior, 0, map[string]any{"parentId": nested, "name": "prior.md", "markdownSource": "prior"}, nil)
	f.op("createMarkdown", rescued, 0, map[string]any{"parentId": outer, "name": "rescued.md", "markdownSource": "rescued"}, nil)
	f.note(unrelatedTrash, "unrelated.md", "keep in trash", nil)

	// Trash prior first (separate batch), then trash outer (captures outer, nested, leaf, rescued),
	// then restore rescued back to active, and separately trash unrelatedTrash.
	f.op("trash", prior, 0, map[string]any{}, nil)
	f.op("trash", outer, 0, map[string]any{}, nil)
	f.op("restore", rescued, 0, map[string]any{}, nil)
	f.op("trash", unrelatedTrash, 0, map[string]any{}, nil)

	// Attempting to purge a batch that includes an active item must return 409 NOT_TRASHED
	// and roll back without deleting outer.
	res := f.purgeTrashRaw(uuid.NewString(), []string{outer, rescued})
	body := read(t, res)
	if res.StatusCode != 409 || !strings.Contains(body, "NOT_TRASHED") || !strings.Contains(body, rescued) {
		t.Fatalf("expected 409 NOT_TRASHED for active item, got %d %s", res.StatusCode, body)
	}
	if snap := snapshotOf(t, f.decode(get(t, f.url+"/api/v1/objects/"+outer, f.token, f.epoch), 200)); snap["state"] != "trashed" {
		t.Fatalf("outer should still be trashed after rolled-back purge: %#v", snap)
	}

	// Purging outer removes outer + nested + leaf (same batch), while prior & unrelatedTrash stay trashed
	// and rescued stays active.
	purged, _, _ := f.purgeTrash([]string{outer})
	got := stringSlice(t, purged["purgedIds"])
	want := []string{outer, nested, leaf}
	slices.Sort(want)
	if !slices.Equal(got, want) {
		t.Fatalf("folder purge ids=%v want=%v", got, want)
	}
	for _, keepTrashed := range []string{prior, unrelatedTrash} {
		snap := snapshotOf(t, f.decode(get(t, f.url+"/api/v1/objects/"+keepTrashed, f.token, f.epoch), 200))
		if snap["state"] != "trashed" {
			t.Fatalf("%s should remain trashed, got %#v", keepTrashed, snap)
		}
	}
	rescuedSnap := snapshotOf(t, f.decode(get(t, f.url+"/api/v1/objects/"+rescued, f.token, f.epoch), 200))
	if rescuedSnap["state"] != "active" {
		t.Fatalf("rescued should remain active, got %#v", rescuedSnap)
	}

	// Empty trash with explicit visible IDs purges prior & unrelatedTrash cleanly.
	emptied, _, _ := f.purgeTrash([]string{prior, unrelatedTrash})
	wantEmpty := []string{prior, unrelatedTrash}
	slices.Sort(wantEmpty)
	if !slices.Equal(stringSlice(t, emptied["purgedIds"]), wantEmpty) {
		t.Fatalf("empty trash ids=%v want=%v", emptied["purgedIds"], wantEmpty)
	}
}

func TestManualPurgeValidationMaintenanceAndHomeAIIsolation(t *testing.T) {
	s, cfg := testdb.Start(t)
	t.Cleanup(s.Close)
	cfg.HomeAPI = true
	srv := httptest.NewServer(api.New(cfg, s, &jobs.Runner{S: s}))
	t.Cleanup(srv.Close)

	device := uuid.NewString()
	loginRes := post(t, srv.URL+"/api/v1/auth/login", `{"username":"token","password":"local-dev-pass","deviceId":"`+device+`"}`, "", "", "")
	var loginWrap struct {
		Data map[string]any `json:"data"`
	}
	if err := json.Unmarshal([]byte(read(t, loginRes)), &loginWrap); err != nil {
		t.Fatal(err)
	}
	token := loginWrap.Data["sessionToken"].(string)
	epoch := loginWrap.Data["epoch"].(string)
	root := loginWrap.Data["rootId"].(string)

	// Root cannot be purged.
	rootPayload, _ := json.Marshal(map[string]any{"operationId": uuid.NewString(), "epoch": epoch, "ids": []string{root}})
	if res := post(t, srv.URL+"/api/v1/trash/purge", string(rootPayload), token, epoch, ""); res.StatusCode != 422 {
		t.Fatalf("purging root status=%d want 422 (%s)", res.StatusCode, read(t, res))
	}

	// Missing UUID returns 404.
	missingPayload, _ := json.Marshal(map[string]any{"operationId": uuid.NewString(), "epoch": epoch, "ids": []string{uuid.NewString()}})
	if res := post(t, srv.URL+"/api/v1/trash/purge", string(missingPayload), token, epoch, ""); res.StatusCode != 404 {
		t.Fatalf("purging missing id status=%d want 404 (%s)", res.StatusCode, read(t, res))
	}

	// Maintenance mode rejects manual purge with 503 MAINTENANCE.
	_ = s.SetMaintenance(context.Background(), true)
	maintRes := post(t, srv.URL+"/api/v1/trash/purge", string(missingPayload), token, epoch, "")
	maintBody := read(t, maintRes)
	_ = s.SetMaintenance(context.Background(), false)
	if maintRes.StatusCode != 503 || !strings.Contains(maintBody, "MAINTENANCE") {
		t.Fatalf("expected 503 MAINTENANCE, got %d %s", maintRes.StatusCode, maintBody)
	}

	// Home/AI API must not expose a permanent delete endpoint.
	aiReq, _ := http.NewRequest("POST", srv.URL+"/api/v1/ai/trash/purge", strings.NewReader(string(missingPayload)))
	aiReq.SetBasicAuth("token", "local-dev-pass")
	aiReq.Header.Set("Content-Type", "application/json")
	aiRes, err := http.DefaultClient.Do(aiReq)
	if err != nil {
		t.Fatal(err)
	}
	_ = read(t, aiRes)
	if aiRes.StatusCode != 404 {
		t.Fatalf("Home/AI API unexpectedly exposed trash purge: status=%d", aiRes.StatusCode)
	}
}

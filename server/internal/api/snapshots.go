package api

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"strconv"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"tokenlibrary/internal/canon"
)

func pageLimit(c *gin.Context) int {
	n, _ := strconv.Atoi(c.DefaultQuery("limit", "100"))
	if n < 1 || n > 100 {
		n = 100
	}
	return n
}

func (s *Server) createSnapshot(c *gin.Context) {
	var req struct {
		Limit int `json:"limit"`
	}
	if c.Request.Body != nil {
		if err := json.NewDecoder(io.LimitReader(c.Request.Body, 4096)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
			c.JSON(422, errBody(c, "VALIDATION", "body", false))
			return
		}
	}
	if req.Limit < 1 || req.Limit > 100 {
		req.Limit = 100
	}
	tx, err := s.S.Pool.Begin(c)
	if err != nil {
		c.JSON(503, errBody(c, "UNAVAILABLE", "database", true))
		return
	}
	defer tx.Rollback(c)
	epoch, seq, _, err := s.S.LockLibrary(c, tx)
	if err != nil {
		c.JSON(503, errBody(c, "UNAVAILABLE", "database", true))
		return
	}
	if header := c.GetHeader("X-Library-Epoch"); header != "" && header != epoch.String() {
		c.JSON(409, errBody(c, "EPOCH_CHANGED", "epoch", false))
		return
	}
	id := uuid.New()
	expires := time.Now().UTC().Add(time.Hour)
	if _, err = tx.Exec(c, `INSERT INTO sync_snapshots(id,library_id,epoch,at_seq,expires_at,state) VALUES($1,$2,$3,$4,$5,'ready')`, id, s.S.LibID, epoch, seq, expires); err != nil {
		c.JSON(500, errBody(c, "INTERNAL", "snapshot", false))
		return
	}
	// Batch-load all open conflicts and non-purged objects + latest revisions
	// instead of N+1 LoadPublic calls while holding the library row lock.
	cRows, err := tx.Query(c, `SELECT c.object_id, c.id FROM conflicts c
		JOIN objects o ON o.id=c.object_id
		WHERE o.library_id=$1 AND c.status='open' AND (o.purge_at IS NULL OR o.purge_at>now())
		ORDER BY c.object_id, c.id`, s.S.LibID)
	if err != nil {
		c.JSON(500, errBody(c, "INTERNAL", "conflicts", false))
		return
	}
	conflictsByObj := make(map[uuid.UUID][]string)
	for cRows.Next() {
		var oid, cid uuid.UUID
		if err = cRows.Scan(&oid, &cid); err != nil {
			cRows.Close()
			c.JSON(500, errBody(c, "INTERNAL", "conflicts", false))
			return
		}
		conflictsByObj[oid] = append(conflictsByObj[oid], cid.String())
	}
	cRows.Close()
	if err = cRows.Err(); err != nil {
		c.JSON(500, errBody(c, "INTERNAL", "conflicts", false))
		return
	}
	type snapRow struct {
		id       uuid.UUID
		kind     string
		parent   *uuid.UUID
		name     string
		revision int64
		state    string
		purgeAt  *time.Time
		orig     *uuid.UUID
		metadata []byte
		batch    *uuid.UUID
		revBytes []byte
	}
	rows, err := tx.Query(c, `SELECT o.id, o.kind, o.parent_id, o.name, o.revision, o.state, o.purge_at, o.original_parent_id, o.metadata, o.trash_batch_id, r.snapshot_bytes
		FROM objects o
		LEFT JOIN revisions r ON r.library_id=o.library_id AND r.epoch=$2 AND r.object_id=o.id AND r.revision=o.revision
		WHERE o.library_id=$1 AND (o.purge_at IS NULL OR o.purge_at>now())
		ORDER BY o.id`, s.S.LibID, epoch)
	if err != nil {
		c.JSON(500, errBody(c, "INTERNAL", "objects", false))
		return
	}
	objs := make([]snapRow, 0)
	for rows.Next() {
		var r snapRow
		if err = rows.Scan(&r.id, &r.kind, &r.parent, &r.name, &r.revision, &r.state, &r.purgeAt, &r.orig, &r.metadata, &r.batch, &r.revBytes); err != nil {
			rows.Close()
			c.JSON(500, errBody(c, "INTERNAL", "objects", false))
			return
		}
		objs = append(objs, r)
	}
	rows.Close()
	if err = rows.Err(); err != nil {
		c.JSON(500, errBody(c, "INTERNAL", "objects", false))
		return
	}
	copyRows := make([][]any, 0, len(objs))
	for i, r := range objs {
		var snap map[string]any
		if len(r.revBytes) > 0 {
			if parsed, perr := canon.Parse(r.revBytes); perr == nil {
				snap = parsed
			}
		}
		if snap == nil {
			if r.kind == "folder" {
				var parentVal any
				if r.parent != nil {
					parentVal = r.parent.String()
				}
				snap = map[string]any{
					"kind":     "folder",
					"name":     r.name,
					"parentId": parentVal,
					"state":    r.state,
				}
			} else {
				loaded, lerr := s.E.LoadPublic(c, tx, r.id)
				if lerr != nil {
					c.JSON(500, errBody(c, "INTERNAL", "object snapshot", false))
					return
				}
				snap = loaded
			}
		}
		if snap["id"] == nil {
			meta, merr := canon.Parse(r.metadata)
			if merr != nil {
				c.JSON(500, errBody(c, "INTERNAL", "object snapshot", false))
				return
			}
			snap["metadata"] = meta
			snap["id"] = r.id.String()
			snap["revision"] = strconv.FormatInt(r.revision, 10)
			snap["state"] = r.state
			if r.batch != nil {
				snap["trashBatchId"] = r.batch.String()
			} else {
				snap["trashBatchId"] = nil
			}
			if r.state == "trashed" && r.orig != nil && *r.orig != uuid.Nil {
				snap["parentId"] = r.orig.String()
			}
			cids := conflictsByObj[r.id]
			if cids == nil {
				cids = []string{}
			}
			snap["conflictIds"] = cids
			if r.purgeAt != nil {
				snap["purgeAt"] = r.purgeAt.UTC().Format(time.RFC3339Nano)
			}
		}
		raw, err := json.Marshal(snap)
		if err != nil {
			c.JSON(500, errBody(c, "INTERNAL", "snapshot encoding", false))
			return
		}
		hash := sha256.Sum256(raw)
		copyRows = append(copyRows, []any{id, r.id, r.kind, r.revision, raw, hash[:], int64(i + 1)})
	}
	if len(copyRows) > 0 {
		if _, err = tx.CopyFrom(c,
			pgx.Identifier{"sync_snapshot_items"},
			[]string{"snapshot_id", "item_id", "kind", "revision_ref", "frozen_content", "hash", "ordinal"},
			pgx.CopyFromRows(copyRows),
		); err != nil {
			c.JSON(500, errBody(c, "INTERNAL", "snapshot item", false))
			return
		}
	}
	if err = tx.Commit(c); err != nil {
		c.JSON(503, errBody(c, "UNAVAILABLE", "snapshot commit", true))
		return
	}
	s.snapshotPage(c, id, 0, req.Limit)
}

func (s *Server) getSnapshot(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "snapshot", false))
		return
	}
	after, err := strconv.ParseInt(c.DefaultQuery("after", "0"), 10, 64)
	if err != nil || after < 0 {
		c.JSON(422, errBody(c, "VALIDATION", "after", false))
		return
	}
	s.snapshotPage(c, id, after, pageLimit(c))
}

func (s *Server) snapshotPage(c *gin.Context, id uuid.UUID, after int64, limit int) {
	var epoch uuid.UUID
	var seq int64
	var expires time.Time
	var state string
	err := s.S.Pool.QueryRow(c, `SELECT epoch,at_seq,expires_at,state FROM sync_snapshots WHERE id=$1 AND library_id=$2`, id, s.S.LibID).Scan(&epoch, &seq, &expires, &state)
	if errors.Is(err, pgx.ErrNoRows) {
		c.JSON(404, errBody(c, "NOT_FOUND", "snapshot", false))
		return
	}
	if err != nil {
		c.JSON(503, errBody(c, "UNAVAILABLE", "snapshot", true))
		return
	}
	if state != "ready" || !expires.After(time.Now()) {
		c.JSON(410, errBody(c, "SNAPSHOT_EXPIRED", "start a new snapshot", false))
		return
	}
	if epoch != s.S.Epoch {
		c.JSON(409, errBody(c, "EPOCH_CHANGED", "epoch", false))
		return
	}
	rows, err := s.S.Pool.Query(c, `SELECT i.ordinal,i.item_id,i.revision_ref,i.frozen_content FROM sync_snapshot_items i JOIN objects o ON o.id=i.item_id WHERE i.snapshot_id=$1 AND i.ordinal>$2 AND (o.purge_at IS NULL OR o.purge_at>now()) ORDER BY i.ordinal LIMIT $3`, id, after, limit+1)
	if err != nil {
		c.JSON(503, errBody(c, "UNAVAILABLE", "snapshot items", true))
		return
	}
	defer rows.Close()
	items := []gin.H{}
	next := after
	more := false
	pageBytes := 0
	for rows.Next() {
		var ordinal, revision int64
		var oid uuid.UUID
		var raw []byte
		if err = rows.Scan(&ordinal, &oid, &revision, &raw); err != nil {
			c.JSON(500, errBody(c, "INTERNAL", "snapshot item", false))
			return
		}
		if len(items) == limit || len(items) > 0 && pageBytes+len(raw) > 16<<20 {
			more = true
			break
		}
		items = append(items, gin.H{"id": oid.String(), "revision": strconv.FormatInt(revision, 10), "snapshot": json.RawMessage(raw)})
		pageBytes += len(raw)
		next = ordinal
	}
	if err = rows.Err(); err != nil {
		c.JSON(500, errBody(c, "INTERNAL", "snapshot item", false))
		return
	}
	c.JSON(200, gin.H{"data": gin.H{"snapshotId": id.String(), "libraryId": s.S.LibID.String(), "rootId": s.S.RootID.String(), "epoch": epoch.String(), "atSeq": strconv.FormatInt(seq, 10), "expiresAt": expires.Format(time.RFC3339Nano), "items": items, "nextCursor": strconv.FormatInt(next, 10), "hasMore": more}, "requestId": reqID(c)})
}

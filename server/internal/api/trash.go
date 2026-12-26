package api

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"log"
	"sort"
	"strconv"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"tokenlibrary/internal/jobs"
)

const maxPurgeBatchIDs = 1000

type purgeTrashRequest struct {
	OperationID string   `json:"operationId"`
	Epoch       string   `json:"epoch"`
	IDs         []string `json:"ids"`
}

type purgeTrashResult struct {
	OperationID      string   `json:"operationId"`
	Status           string   `json:"status"`
	PurgedIDs        []string `json:"purgedIds"`
	AlreadyPurgedIDs []string `json:"alreadyPurgedIds"`
	ChangeSeq        string   `json:"changeSeq"`
	Epoch            string   `json:"epoch"`
	Replayed         bool     `json:"replayed"`
}

type trashCandidate struct {
	id           uuid.UUID
	kind         string
	state        string
	trashBatchID *uuid.UUID
}

func (s *Server) purgeTrash(c *gin.Context) {
	body, err := io.ReadAll(io.LimitReader(c.Request.Body, 2<<20))
	if err != nil {
		c.JSON(422, errBody(c, "VALIDATION", "body", false))
		return
	}
	var req purgeTrashRequest
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.UseNumber()
	if err := dec.Decode(&req); err != nil {
		c.JSON(422, errBody(c, "VALIDATION", "json", false))
		return
	}
	if err := dec.Decode(new(any)); err != io.EOF {
		c.JSON(422, errBody(c, "VALIDATION", "json", false))
		return
	}
	if k := c.GetHeader("Idempotency-Key"); k != "" && req.OperationID != "" && !strings.EqualFold(k, req.OperationID) {
		c.JSON(422, errBody(c, "VALIDATION", "Idempotency-Key must match operationId", false))
		return
	}
	if req.OperationID == "" {
		req.OperationID = c.GetHeader("Idempotency-Key")
	}
	opID, err := uuid.Parse(req.OperationID)
	if err != nil || opID == uuid.Nil {
		c.JSON(422, errBody(c, "VALIDATION", "operationId", false))
		return
	}
	if req.Epoch == "" {
		req.Epoch = c.GetHeader("X-Library-Epoch")
	}
	if req.Epoch == "" {
		req.Epoch = s.S.Epoch.String()
	}
	reqEpoch, err := uuid.Parse(req.Epoch)
	if err != nil {
		c.JSON(409, errBody(c, "EPOCH_CHANGED", "epoch mismatch", false))
		return
	}
	if len(req.IDs) == 0 || len(req.IDs) > maxPurgeBatchIDs {
		c.JSON(422, errBody(c, "VALIDATION", "ids must contain 1..1000 UUIDs", false))
		return
	}
	seen := make(map[uuid.UUID]struct{}, len(req.IDs))
	requested := make([]uuid.UUID, 0, len(req.IDs))
	for _, raw := range req.IDs {
		id, err := uuid.Parse(raw)
		if err != nil || id == uuid.Nil {
			c.JSON(422, errBody(c, "VALIDATION", "invalid id", false))
			return
		}
		if id == s.S.RootID {
			c.JSON(422, errBody(c, "VALIDATION", "cannot purge root", false))
			return
		}
		if _, ok := seen[id]; !ok {
			seen[id] = struct{}{}
			requested = append(requested, id)
		}
	}

	inputHash := sha256.Sum256(body)
	var (
		res           purgeTrashResult
		finalSeq      int64
		finalEpoch    uuid.UUID
		shouldCollect bool
	)

	statusCode, errPayload, handled := s.runPurgeTrashTx(c, opID, reqEpoch, requested, inputHash[:], &res, &finalSeq, &finalEpoch, &shouldCollect)
	if handled {
		c.JSON(statusCode, errPayload)
		return
	}

	if shouldCollect {
		if s.Hub != nil && finalSeq > 0 {
			s.Hub.Publish(changeNote{Type: "changes_available", Epoch: finalEpoch.String(), LatestSequence: finalSeq})
		}
		if err := jobs.CollectUnreferencedBlobs(c.Request.Context(), s.S); err != nil && !errors.Is(err, jobs.ErrBusy) {
			log.Printf("trash purge blob collect: %v", err)
		}
	}
	c.JSON(200, gin.H{"data": res, "requestId": reqID(c)})
}

func (s *Server) runPurgeTrashTx(
	c *gin.Context,
	opID uuid.UUID,
	reqEpoch uuid.UUID,
	requested []uuid.UUID,
	inputHash []byte,
	out *purgeTrashResult,
	finalSeq *int64,
	finalEpoch *uuid.UUID,
	shouldCollect *bool,
) (int, gin.H, bool) {
	ctx := c.Request.Context()
	if !s.S.Writes.TryRLock() {
		maintenance, err := s.S.Ready(ctx)
		code, message, retryAfter := "BUSY", "short write contention", "1"
		if err != nil {
			code, message = "UNAVAILABLE", "database"
		} else if maintenance {
			code, message, retryAfter = "MAINTENANCE", "cloud writes paused", "30"
		}
		c.Header("Retry-After", retryAfter)
		return 503, errBody(c, code, message, true), true
	}
	defer s.S.Writes.RUnlock()

	if maint, err := s.S.Ready(ctx); err != nil {
		c.Header("Retry-After", "1")
		return 503, errBody(c, "UNAVAILABLE", "database", true), true
	} else if maint {
		c.Header("Retry-After", "30")
		return 503, errBody(c, "MAINTENANCE", "cloud writes paused", true), true
	}

	tx, err := s.S.Pool.Begin(ctx)
	if err != nil {
		c.Header("Retry-After", "1")
		return 503, errBody(c, "UNAVAILABLE", "database", true), true
	}
	defer tx.Rollback(ctx)

	epoch, seq, maint, err := s.S.LockLibrary(ctx, tx)
	if err != nil {
		c.Header("Retry-After", "1")
		return 503, errBody(c, "UNAVAILABLE", "database", true), true
	}
	if maint {
		c.Header("Retry-After", "30")
		return 503, errBody(c, "MAINTENANCE", "cloud writes paused", true), true
	}
	if reqEpoch != epoch {
		return 409, errBody(c, "EPOCH_CHANGED", "epoch mismatch", false), true
	}

	var existingAction string
	var existingHash []byte
	var existingRaw json.RawMessage
	err = tx.QueryRow(ctx, `SELECT action, input_hash, result_json FROM operations WHERE library_id=$1 AND epoch=$2 AND operation_id=$3`,
		s.S.LibID, epoch, opID).Scan(&existingAction, &existingHash, &existingRaw)
	if err == nil {
		if existingAction != "purge" || !bytes.Equal(existingHash, inputHash) {
			return 409, errBody(c, "IDEMPOTENCY_MISMATCH", "operationId reused with different request", false), true
		}
		var replayed purgeTrashResult
		if err := json.Unmarshal(existingRaw, &replayed); err != nil {
			return 500, errBody(c, "INTERNAL", "corrupt receipt", false), true
		}
		if replayed.PurgedIDs == nil {
			replayed.PurgedIDs = []string{}
		}
		if replayed.AlreadyPurgedIDs == nil {
			replayed.AlreadyPurgedIDs = []string{}
		}
		replayed.OperationID = opID.String()
		replayed.Replayed = true
		*out = replayed
		return 200, nil, false
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		c.Header("Retry-After", "1")
		return 503, errBody(c, "UNAVAILABLE", "database", true), true
	}

	found := make(map[uuid.UUID]trashCandidate, len(requested))
	rows, err := tx.Query(ctx, `SELECT id, kind, state, trash_batch_id FROM objects WHERE library_id=$1 AND id = ANY($2)`, s.S.LibID, requested)
	if err != nil {
		c.Header("Retry-After", "1")
		return 503, errBody(c, "UNAVAILABLE", "database", true), true
	}
	for rows.Next() {
		var cand trashCandidate
		if err := rows.Scan(&cand.id, &cand.kind, &cand.state, &cand.trashBatchID); err != nil {
			rows.Close()
			return 500, errBody(c, "INTERNAL", "scan object", false), true
		}
		found[cand.id] = cand
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return 500, errBody(c, "INTERNAL", "objects", false), true
	}

	tombstoned := make(map[uuid.UUID]struct{})
	tRows, err := tx.Query(ctx, `SELECT object_id FROM tombstones WHERE library_id=$1 AND object_id = ANY($2)`, s.S.LibID, requested)
	if err != nil {
		c.Header("Retry-After", "1")
		return 503, errBody(c, "UNAVAILABLE", "database", true), true
	}
	for tRows.Next() {
		var id uuid.UUID
		if err := tRows.Scan(&id); err != nil {
			tRows.Close()
			return 500, errBody(c, "INTERNAL", "scan tombstone", false), true
		}
		tombstoned[id] = struct{}{}
	}
	tRows.Close()
	if err := tRows.Err(); err != nil {
		return 500, errBody(c, "INTERNAL", "tombstones", false), true
	}

	activeIDs := []string{}
	missingIDs := []string{}
	alreadyPurgedIDs := []string{}
	trashedRoots := []trashCandidate{}

	for _, id := range requested {
		if cand, ok := found[id]; ok {
			switch cand.state {
			case "active":
				activeIDs = append(activeIDs, id.String())
			case "trashed":
				trashedRoots = append(trashedRoots, cand)
			case "purged":
				alreadyPurgedIDs = append(alreadyPurgedIDs, id.String())
			}
			continue
		}
		if _, ok := tombstoned[id]; ok {
			alreadyPurgedIDs = append(alreadyPurgedIDs, id.String())
			continue
		}
		missingIDs = append(missingIDs, id.String())
	}

	if len(activeIDs) > 0 {
		sort.Strings(activeIDs)
		return 409, gin.H{
			"error": gin.H{
				"code":      "NOT_TRASHED",
				"message":   "active items cannot be permanently deleted",
				"retryable": false,
				"activeIds": activeIDs,
			},
			"requestId": reqID(c),
		}, true
	}
	if len(missingIDs) > 0 {
		return 404, errBody(c, "NOT_FOUND", "object not found", false), true
	}

	targetKinds := make(map[uuid.UUID]string, len(trashedRoots))
	for _, cand := range trashedRoots {
		targetKinds[cand.id] = cand.kind
		if cand.kind != "folder" || cand.trashBatchID == nil {
			continue
		}
		subRows, err := tx.Query(ctx, `WITH RECURSIVE subtree AS (
			SELECT id FROM objects WHERE id=$2 AND library_id=$1 AND state='trashed'
			UNION ALL
			SELECT o.id FROM objects o JOIN subtree t ON o.original_parent_id=t.id
			WHERE o.library_id=$1 AND o.state='trashed' AND o.trash_batch_id=$3
		)
		SELECT o.id, o.kind FROM objects o JOIN subtree s ON s.id=o.id
		WHERE o.library_id=$1 AND o.state='trashed'
		ORDER BY o.id`, s.S.LibID, cand.id, *cand.trashBatchID)
		if err != nil {
			return 500, errBody(c, "INTERNAL", "expand trash subtree", false), true
		}
		for subRows.Next() {
			var cid uuid.UUID
			var ckind string
			if err := subRows.Scan(&cid, &ckind); err != nil {
				subRows.Close()
				return 500, errBody(c, "INTERNAL", "scan trash subtree", false), true
			}
			targetKinds[cid] = ckind
		}
		subRows.Close()
		if err := subRows.Err(); err != nil {
			return 500, errBody(c, "INTERNAL", "trash subtree", false), true
		}
	}

	toPurge := make([]jobs.PurgeObject, 0, len(targetKinds))
	for id, kind := range targetKinds {
		toPurge = append(toPurge, jobs.PurgeObject{ID: id, Kind: kind})
	}
	sort.Slice(toPurge, func(i, j int) bool {
		return toPurge[i].ID.String() < toPurge[j].ID.String()
	})
	sort.Strings(alreadyPurgedIDs)

	purgedIDs := make([]string, 0, len(toPurge))
	for _, o := range toPurge {
		purgedIDs = append(purgedIDs, o.ID.String())
	}

	status := "no_change"
	if len(toPurge) > 0 {
		newSeq, err := jobs.PurgeObjectsTx(ctx, tx, s.S.LibID, epoch, seq, toPurge)
		if err != nil {
			return 500, errBody(c, "INTERNAL", "purge objects", false), true
		}
		if _, err := tx.Exec(ctx, `UPDATE libraries SET change_seq=$2 WHERE id=$1`, s.S.LibID, newSeq); err != nil {
			return 500, errBody(c, "INTERNAL", "update change_seq", false), true
		}
		seq = newSeq
		status = "committed"
	}

	result := purgeTrashResult{
		OperationID:      opID.String(),
		Status:           status,
		PurgedIDs:        purgedIDs,
		AlreadyPurgedIDs: alreadyPurgedIDs,
		ChangeSeq:        strconv.FormatInt(seq, 10),
		Epoch:            epoch.String(),
		Replayed:         false,
	}
	receiptBytes, err := json.Marshal(result)
	if err != nil {
		return 500, errBody(c, "INTERNAL", "marshal receipt", false), true
	}
	if _, err := tx.Exec(ctx, `INSERT INTO operations(library_id, epoch, operation_id, principal_kind, action, object_id, request_hash, input_hash, status, result_revision, result_seq, conflict_ids, result_json)
		VALUES ($1,$2,$3,'client','purge',NULL,$4,$4,$5,NULL,$6,'[]'::jsonb,$7::jsonb)`,
		s.S.LibID, epoch, opID, inputHash, status, seq, string(receiptBytes)); err != nil {
		return 500, errBody(c, "INTERNAL", "store receipt", false), true
	}
	if err := tx.Commit(ctx); err != nil {
		c.Header("Retry-After", "1")
		return 503, errBody(c, "UNAVAILABLE", "commit", true), true
	}

	*out = result
	*finalSeq = seq
	*finalEpoch = epoch
	*shouldCollect = len(toPurge) > 0
	return 200, nil, false
}

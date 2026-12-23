package synceng

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"tokenlibrary/internal/canon"
)

// prepareHomeWrite runs after LockLibrary and the operation receipt check.
// An append or metadata patch always uses the latest committed revision.
func (e *Engine) prepareHomeWrite(ctx context.Context, tx pgx.Tx, env *Envelope, id uuid.UUID) (OpResult, error) {
	if env.Action == "createFolder" || env.Action == "createMarkdown" {
		return OpResult{}, nil
	}
	if id == e.S.RootID {
		return OpResult{HTTP: 422, ErrorCode: "VALIDATION", ErrorMessage: "cannot modify root"}, ErrValidation
	}
	desired := env.DesiredSnapshot
	patch, patchMetadata := desired["metadata"].(map[string]any)
	suffix, appendText := desired["append"].(string)
	var kind, state, body string
	var rev int64
	var deadline *time.Time
	var metadata []byte
	err := tx.QueryRow(ctx, `SELECT o.kind,o.state,o.revision,o.purge_at,
        CASE WHEN $3 THEN o.metadata END,
        CASE WHEN $4 THEN coalesce(d.markdown_source,'') ELSE '' END
        FROM objects o LEFT JOIN documents d ON d.object_id=o.id
        WHERE o.library_id=$1 AND o.id=$2`, e.S.LibID, id, patchMetadata, appendText).
		Scan(&kind, &state, &rev, &deadline, &metadata, &body)
	if errors.Is(err, pgx.ErrNoRows) {
		return OpResult{HTTP: 404, ErrorCode: "NOT_FOUND"}, ErrNotFound
	}
	if err != nil {
		return OpResult{HTTP: 503, ErrorCode: "UNAVAILABLE", Retryable: true}, err
	}
	if state == "purged" || deadline != nil && !deadline.After(time.Now()) {
		return OpResult{HTTP: 410, ErrorCode: "GONE"}, ErrGone
	}
	if env.Base != nil && env.Base.Revision != rev {
		return OpResult{HTTP: 412, ErrorCode: "REVISION_MISMATCH", ErrorMessage: "read the item again before editing"}, ErrBase
	}
	if env.Action == "trash" && kind == "folder" && state == "active" && env.Scope["recursive"] != true {
		var children bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM objects WHERE library_id=$1 AND parent_id=$2 AND state='active')`, e.S.LibID, id).Scan(&children); err != nil {
			return OpResult{HTTP: 503, ErrorCode: "UNAVAILABLE", Retryable: true}, err
		}
		if children {
			return OpResult{HTTP: 409, ErrorCode: "FOLDER_NOT_EMPTY", ErrorMessage: "use recursive=true to trash this folder and its children"}, ErrValidation
		}
	}
	if env.Action != "updateDocument" {
		return OpResult{}, nil
	}
	if state != "active" {
		return OpResult{HTTP: 409, ErrorCode: "TRASHED", ErrorMessage: "restore before editing"}, ErrValidation
	}
	if _, replace := desired["markdownSource"]; (replace || appendText) && kind != "md" {
		return OpResult{HTTP: 422, ErrorCode: "VALIDATION", ErrorMessage: "only Markdown items have text"}, ErrValidation
	}
	if appendText {
		desired["markdownSource"] = body + suffix
		delete(desired, "append")
	}
	if patchMetadata {
		merged, err := canon.Parse(metadata)
		if err != nil {
			return OpResult{HTTP: 500, ErrorCode: "INTERNAL"}, err
		}
		for k, v := range patch {
			if v == nil {
				delete(merged, k)
			} else {
				merged[k] = v
			}
		}
		desired["metadata"] = merged
	}
	env.Base = &BaseRef{Source: "revision", Revision: rev}
	return OpResult{}, nil
}

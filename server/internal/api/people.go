package api

import (
	"bytes"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net/http"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

type personalChange struct {
	ID     uuid.UUID `json:"id"`
	Sealed []byte    `json:"sealed"`
}

type personalRequest struct {
	Action     string           `json:"action"`
	Space      uuid.UUID        `json:"space"`
	Credential []byte           `json:"credential"`
	Invitation []byte           `json:"invitation"`
	Wrapped    []byte           `json:"wrapped"`
	Target     uuid.UUID        `json:"target"`
	After      int64            `json:"after"`
	Changes    []personalChange `json:"changes"`
}

var errPersonalRevoked = errors.New("personal device revoked")
var errPersonalDenied = errors.New("personal access denied")
var errPersonalConflict = errors.New("invalid personal cursor or operation")

// The family session is necessary but does not grant access to any space.
// The device secret is independent of both the session and the encryption key.
// Neither people nor keys go through the family changes, snapshots or AI index.
func (s *Server) people(c *gin.Context) {
	c.Header("Cache-Control", "no-store")
	var req personalRequest
	dec := json.NewDecoder(http.MaxBytesReader(c.Writer, c.Request.Body, 2<<20))
	dec.DisallowUnknownFields()
	if dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF || req.Space == uuid.Nil ||
		len(req.Credential) != 32 || req.After < 0 || len(req.Changes) > 16 ||
		c.GetHeader("X-Library-Epoch") != s.S.Epoch.String() ||
		(req.Action != "sync" && len(req.Changes) > 0) {
		c.JSON(422, errBody(c, "VALIDATION", "private request", false))
		return
	}
	for _, item := range req.Changes {
		if item.ID == uuid.Nil || len(item.Sealed) < 28 || len(item.Sealed) > 512<<10 {
			c.JSON(422, errBody(c, "VALIDATION", "private change", false))
			return
		}
	}
	data, err := s.exchangePeople(c, req, c.MustGet("session").(sessionInfo).DeviceID)
	switch {
	case errors.Is(err, errPersonalRevoked):
		c.JSON(403, errBody(c, "PERSONAL_REVOKED", "device revoked", false))
	case errors.Is(err, errPersonalDenied):
		c.JSON(403, errBody(c, "PERSONAL_DENIED", "device authorization required", false))
	case errors.Is(err, errPersonalConflict):
		c.JSON(409, errBody(c, "PERSONAL_CONFLICT", "review local changes", false))
	case err != nil:
		c.JSON(503, errBody(c, "UNAVAILABLE", "private storage", true))
	default:
		c.JSON(200, data)
	}
}

func (s *Server) exchangePeople(c *gin.Context, req personalRequest, device uuid.UUID) (gin.H, error) {
	ctx := c.Request.Context()
	tx, err := s.S.Pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	digest := sha256.Sum256(req.Credential)
	if req.Action == "create" {
		result, e := tx.Exec(ctx, `INSERT INTO personal_spaces(id,library_id,epoch) VALUES ($1,$2,$3) ON CONFLICT DO NOTHING`, req.Space, s.S.LibID, s.S.Epoch)
		if e != nil {
			return nil, e
		}
		if result.RowsAffected() == 1 {
			if _, e = tx.Exec(ctx, `INSERT INTO personal_devices(space,device,credential) VALUES ($1,$2,$3)`, req.Space, device, digest[:]); e != nil {
				return nil, e
			}
		}
	}
	// Serialize membership, revocation, replay detection and sequence allocation.
	var seq int64
	err = tx.QueryRow(ctx, `SELECT seq FROM personal_spaces WHERE id=$1 AND library_id=$2 AND epoch=$3 FOR UPDATE`, req.Space, s.S.LibID, s.S.Epoch).Scan(&seq)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errPersonalDenied
	}
	if err != nil {
		return nil, err
	}
	var stored, wrapped []byte
	var revoked bool
	err = tx.QueryRow(ctx, `SELECT credential,revoked,wrapped FROM personal_devices WHERE space=$1 AND device=$2`, req.Space, device).Scan(&stored, &revoked, &wrapped)
	if err == nil && revoked && subtle.ConstantTimeCompare(stored, digest[:]) == 1 {
		return nil, errPersonalRevoked
	}
	if (errors.Is(err, pgx.ErrNoRows) || (err == nil && revoked)) && req.Action == "join" && len(req.Invitation) == 32 {
		proof := sha256.Sum256(req.Invitation)
		e := tx.QueryRow(ctx, `UPDATE personal_spaces SET invitation=NULL,expires_at=NULL
            WHERE id=$1 AND invitation=$2 AND expires_at>now() RETURNING wrapped`, req.Space, proof[:]).Scan(&wrapped)
		if errors.Is(e, pgx.ErrNoRows) {
			return nil, errPersonalDenied
		}
		if e != nil {
			return nil, e
		}
		if _, e = tx.Exec(ctx, `UPDATE personal_spaces SET wrapped=NULL WHERE id=$1`, req.Space); e != nil {
			return nil, e
		}
		_, err = tx.Exec(ctx, `INSERT INTO personal_devices(space,device,credential,wrapped) VALUES ($1,$2,$3,$4)
            ON CONFLICT (space,device) DO UPDATE SET credential=excluded.credential, revoked=false, wrapped=excluded.wrapped WHERE personal_devices.revoked`, req.Space, device, digest[:], wrapped)
	} else if errors.Is(err, pgx.ErrNoRows) || (err == nil && (revoked || subtle.ConstantTimeCompare(stored, digest[:]) != 1)) {
		return nil, errPersonalDenied
	}
	if err != nil {
		return nil, err
	}
	if req.After > seq {
		return nil, errPersonalConflict
	}
	switch req.Action {
	case "create", "join":
		// Replays require the exact device credential from the first attempt.
	case "invite":
		if len(req.Invitation) != 32 || len(req.Wrapped) != 60 {
			return nil, errPersonalDenied
		}
		proof := sha256.Sum256(req.Invitation)
		_, err = tx.Exec(ctx, `UPDATE personal_spaces SET invitation=$2,wrapped=$3,expires_at=now()+interval '5 minutes' WHERE id=$1`, req.Space, proof[:], req.Wrapped)
	case "revoke":
		if req.Target == device || req.Target == uuid.Nil {
			return nil, errPersonalDenied
		}
		result, e := tx.Exec(ctx, `UPDATE personal_devices SET revoked=true,wrapped=NULL WHERE space=$1 AND device=$2`, req.Space, req.Target)
		if e != nil {
			return nil, e
		}
		if result.RowsAffected() != 1 {
			return nil, errPersonalDenied
		}
		_, err = tx.Exec(ctx, `UPDATE personal_spaces SET invitation=NULL,wrapped=NULL,expires_at=NULL WHERE id=$1`, req.Space)
	case "erase":
		// Keep an empty, revoked space as a tombstone so old create retries
		// and restored offline sessions cannot resurrect the journal.
		if _, err = tx.Exec(ctx, `DELETE FROM personal_changes WHERE space=$1`, req.Space); err != nil {
			return nil, err
		}
		if _, err = tx.Exec(ctx, `UPDATE personal_devices SET revoked=true,wrapped=NULL WHERE space=$1`, req.Space); err != nil {
			return nil, err
		}
		if _, err = tx.Exec(ctx, `UPDATE personal_spaces SET invitation=NULL,wrapped=NULL,expires_at=NULL,seq=0 WHERE id=$1`, req.Space); err != nil {
			return nil, err
		}
		if err = tx.Commit(ctx); err != nil {
			return nil, err
		}
		return gin.H{"devices": []uuid.UUID{}, "latest": 0, "changes": []personalChange{}}, nil
	case "sync":
		// A sync proves the client received its join response. No more retries need the wrapped key.
		if wrapped != nil {
			if _, err = tx.Exec(ctx, `UPDATE personal_devices SET wrapped=NULL WHERE space=$1 AND device=$2`, req.Space, device); err != nil {
				return nil, err
			}
		}
		for _, item := range req.Changes {
			result, e := tx.Exec(ctx, `INSERT INTO personal_changes(space,seq,operation,sealed)
                VALUES ($1,$2,$3,$4) ON CONFLICT(space,operation) DO NOTHING`, req.Space, seq+1, item.ID, item.Sealed)
			if e != nil {
				return nil, e
			}
			if result.RowsAffected() == 1 {
				seq++
				continue
			}
			var old []byte
			if e = tx.QueryRow(ctx, `SELECT sealed FROM personal_changes WHERE space=$1 AND operation=$2`, req.Space, item.ID).Scan(&old); e != nil {
				return nil, e
			}
			if !bytes.Equal(old, item.Sealed) {
				return nil, errPersonalConflict
			}
		}
		if len(req.Changes) > 0 {
			_, err = tx.Exec(ctx, `UPDATE personal_spaces SET seq=$2 WHERE id=$1`, req.Space, seq)
		}
	default:
		return nil, errPersonalDenied
	}
	if err != nil {
		return nil, err
	}
	rows, err := tx.Query(ctx, `SELECT device FROM personal_devices WHERE space=$1 AND NOT revoked ORDER BY device`, req.Space)
	if err != nil {
		return nil, err
	}
	devices, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
	if err != nil {
		return nil, err
	}
	changes := []personalChange{}
	if req.Action == "sync" {
		rows, err = tx.Query(ctx, `SELECT operation,sealed FROM personal_changes WHERE space=$1 AND seq>$2 ORDER BY seq LIMIT 32`, req.Space, req.After)
		if err != nil {
			return nil, err
		}
		size := 0
		for rows.Next() {
			var change personalChange
			if err = rows.Scan(&change.ID, &change.Sealed); err != nil {
				rows.Close()
				return nil, err
			}
			changes = append(changes, change)
			size += len(change.Sealed)
			if size >= 1<<20 {
				break
			}
		}
		rows.Close()
		if err = rows.Err(); err != nil {
			return nil, err
		}
	}
	if err = tx.Commit(ctx); err != nil {
		return nil, err
	}
	if req.Action != "join" {
		wrapped = nil
	}
	return gin.H{"wrapped": wrapped, "changes": changes, "devices": devices, "latest": seq}, nil
}

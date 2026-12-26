package api

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	_ "embed"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"tokenlibrary/internal/authn"
	"tokenlibrary/internal/synceng"
)

//go:embed home.openapi.json
var homeSpec []byte

func (s *Server) registerHomeAPI(v1 *gin.RouterGroup) {
	api := v1.Group("/ai", s.homeAuth())
	api.GET("/openapi.json", func(c *gin.Context) { c.Data(200, "application/json", homeSpec) })
	api.GET("/meta", s.meta)
	api.GET("/items", s.homeList)
	api.GET("/items/:id", s.getObject)
	api.POST("/items", s.homeWrite("create"))
	api.PATCH("/items/:id", s.homeWrite("updateDocument"))
	api.DELETE("/items/:id", s.homeWrite("trash"))
	api.POST("/items/:id/restore", s.homeWrite("restore"))
	api.GET("/blobs/:id", s.getBlob)
	api.POST("/imports", s.writeGuard, func(c *gin.Context) {
		c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, 51_000_000)
		if c.GetHeader("Idempotency-Key") == "" {
			c.Request.Header.Set("Idempotency-Key", uuid.NewString())
		}
		s.importFile(c)
	})
	s.registerHomeExternalRoutes(api)
}

// One successful credential fingerprint per process, never a reusable session.
// Resetting credentials recreates the service, discarding the key and cache.
func (s *Server) homeAuth() gin.HandlerFunc {
	key := authn.RandomBytes(32)
	var mu sync.Mutex
	var last []byte
	var expires time.Time
	return func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		// This interface is for agent and CLI traffic, not cross-site browser requests.
		if c.GetHeader("Origin") != "" || c.GetHeader("Sec-Fetch-Site") == "cross-site" {
			c.AbortWithStatusJSON(403, errBody(c, "FORBIDDEN", "browser origins are not accepted", false))
			return
		}
		username, password, ok := c.Request.BasicAuth()
		if !ok || username == "" || password == "" || len(password) > 4096 {
			c.Header("WWW-Authenticate", `Basic realm="TokenLibrary", charset="UTF-8"`)
			c.AbortWithStatusJSON(401, errBody(c, "UNAUTHORIZED", "HTTP Basic credentials required", false))
			return
		}
		digest := hmac.New(sha256.New, key)
		digest.Write([]byte(c.GetHeader("Authorization")))
		fingerprint := digest.Sum(nil)
		mu.Lock()
		hit := time.Now().Before(expires) && hmac.Equal(fingerprint, last)
		mu.Unlock()
		if !hit {
			c.Header("WWW-Authenticate", `Basic realm="TokenLibrary", charset="UTF-8"`)
			if !s.checkPassword(c, username, password) {
				c.Abort()
				return
			}
			c.Header("WWW-Authenticate", "")
			mu.Lock()
			last, expires = fingerprint, time.Now().Add(2*time.Minute)
			mu.Unlock()
		}
		c.Next()
	}
}

type homeItem struct {
	ID       string `json:"id"`
	Kind     string `json:"kind"`
	Name     string `json:"name"`
	Parent   string `json:"parentId"`
	Revision string `json:"revision"`
	State    string `json:"state"`
	Title    string `json:"title,omitempty"`
}

func invalidHome(c *gin.Context, message string) {
	c.JSON(422, errBody(c, "VALIDATION", message, false))
}

func (s *Server) homeParent(raw string) (uuid.UUID, error) {
	if raw == "root" {
		return s.S.RootID, nil
	}
	return uuid.Parse(raw)
}

// List records without decoding revisions, attachments or complete books.
// Position treats user text (including % and _) as a literal substring.
func (s *Server) homeList(c *gin.Context) {
	state, kind, q := c.DefaultQuery("state", "active"), c.Query("kind"), strings.TrimSpace(c.Query("q"))
	if (state != "active" && state != "trashed") || (kind != "" && kind != "md" && kind != "pdf" && kind != "epub" && kind != "folder") {
		invalidHome(c, "state or kind")
		return
	}
	if !utf8.ValidString(q) || len(q) > 1024 || strings.ContainsRune(q, 0) {
		invalidHome(c, "q")
		return
	}
	limit, err := strconv.Atoi(c.DefaultQuery("limit", "30"))
	if err != nil || limit < 1 || limit > 100 {
		invalidHome(c, "limit must be 1..100")
		return
	}
	offset, err := strconv.ParseInt(c.DefaultQuery("offset", "0"), 10, 32)
	if err != nil || offset < 0 {
		invalidHome(c, "offset must be nonnegative")
		return
	}
	var parent *uuid.UUID
	if raw, ok := c.GetQuery("parentId"); ok {
		id, err := s.homeParent(raw)
		if err != nil {
			invalidHome(c, "parentId")
			return
		}
		parent = &id
	}
	rows, err := s.S.Pool.Query(c, `SELECT o.id::text,o.kind,o.name,coalesce(o.parent_id,o.original_parent_id,$2)::text,
        o.revision::text,o.state,coalesce(o.metadata->>'title','')
        FROM objects o
        WHERE o.library_id=$1 AND o.id<>$2 AND o.state=$3 AND (o.purge_at IS NULL OR o.purge_at>now())
          AND ($4='' OR o.kind=$4)
          AND ($5::uuid IS NULL OR coalesce(o.parent_id,o.original_parent_id)=$5)
          AND ($6='' OR strpos(lower(o.name),lower($6))>0
            OR strpos(lower(concat_ws(' ',o.metadata->>'title',o.metadata->>'authors',o.metadata->>'tags',o.metadata->>'isbn',o.metadata->>'abstract')),lower($6))>0
            OR EXISTS (SELECT 1 FROM documents d WHERE d.object_id=o.id AND strpos(lower(d.markdown_source),lower($6))>0))
        ORDER BY o.updated_seq DESC,o.id LIMIT $7 OFFSET $8`,
		s.S.LibID, s.S.RootID, state, kind, parent, q, limit+1, offset)
	if err != nil {
		c.JSON(503, errBody(c, "UNAVAILABLE", "list", true))
		return
	}
	defer rows.Close()
	items := make([]homeItem, 0, limit)
	for rows.Next() {
		var item homeItem
		if err = rows.Scan(&item.ID, &item.Kind, &item.Name, &item.Parent, &item.Revision, &item.State, &item.Title); err != nil {
			c.JSON(503, errBody(c, "UNAVAILABLE", "list", true))
			return
		}
		items = append(items, item)
	}
	if rows.Err() != nil {
		c.JSON(503, errBody(c, "UNAVAILABLE", "list", true))
		return
	}
	var next *int64
	if len(items) > limit {
		items = items[:limit]
		n := offset + int64(limit)
		next = &n
	}
	c.JSON(200, gin.H{"data": gin.H{"rootId": s.S.RootID.String(), "items": items, "nextOffset": next}, "requestId": reqID(c)})
}

// Decode a deliberately small set of fields. In particular, callers cannot
// supply raw sync envelopes, state transitions, revision snapshots or blob IDs.
func (s *Server) homeFields(c *gin.Context, action string) (map[string]any, bool) {
	fields := make(map[string]any)
	if action == "trash" {
		if c.Request.ContentLength != 0 {
			invalidHome(c, "DELETE takes no body")
			return nil, false
		}
		return fields, true
	}
	if action == "restore" && c.Request.ContentLength == 0 {
		return fields, true
	}
	if c.ContentType() != "application/json" {
		c.JSON(415, errBody(c, "UNSUPPORTED_MEDIA_TYPE", "use application/json", false))
		return nil, false
	}
	raw, err := io.ReadAll(http.MaxBytesReader(c.Writer, c.Request.Body, 8<<20))
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		c.JSON(413, errBody(c, "TOO_LARGE", "JSON body", false))
		return nil, false
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err != nil || !utf8.Valid(raw) || dec.Decode(&fields) != nil || fields == nil || dec.Decode(new(any)) != io.EOF {
		invalidHome(c, "expected one JSON object")
		return nil, false
	}
	for key, v := range fields {
		text, ok := v.(string)
		if strings.ContainsRune(text, 0) {
			invalidHome(c, "NUL in text")
			return nil, false
		}
		switch key {
		case "name":
			if ok && strings.TrimSpace(text) != "" {
				continue
			}
		case "parentId":
			id, err := s.homeParent(text)
			if ok && err == nil && id != uuid.Nil {
				fields[key] = id.String()
				continue
			}
		case "kind":
			if action == "create" && (text == "md" || text == "folder") {
				continue
			}
		case "markdownSource":
			if ok && action != "restore" && fields["kind"] != "folder" {
				continue
			}
		case "append":
			if ok && action == "updateDocument" && text != "" && fields["markdownSource"] == nil {
				continue
			}
		case "metadata":
			if _, ok := v.(map[string]any); ok && action != "restore" {
				continue
			}
		}
		invalidHome(c, "invalid or unsupported field: "+key)
		return nil, false
	}
	if action == "create" && fields["name"] == nil {
		invalidHome(c, "name is required")
		return nil, false
	}
	if action == "updateDocument" && len(fields) == 0 {
		invalidHome(c, "empty patch")
		return nil, false
	}
	return fields, true
}

func (s *Server) homeWrite(action string) gin.HandlerFunc {
	return func(c *gin.Context) {
		op := uuid.New()
		if key := c.GetHeader("Idempotency-Key"); key != "" {
			var err error
			op, err = uuid.Parse(key)
			if err != nil || op == uuid.Nil {
				invalidHome(c, "Idempotency-Key must be a UUID")
				return
			}
		}
		fields, ok := s.homeFields(c, action)
		if !ok {
			return
		}
		env := synceng.Envelope{ProtocolVersion: 1, Epoch: s.S.Epoch.String(), OperationID: op.String(), Action: action, DesiredSnapshot: fields}
		if action == "create" {
			env.Action = "createMarkdown"
			if fields["kind"] == "folder" {
				env.Action = "createFolder"
			}
			delete(fields, "kind")
			// A retry must address the same object even before the receipt lookup.
			env.ObjectID = uuid.NewSHA1(op, []byte("home-item")).String()
		} else {
			id, err := uuid.Parse(c.Param("id"))
			if err != nil {
				invalidHome(c, "id")
				return
			}
			env.ObjectID = id.String()
		}
		if match := c.GetHeader("If-Match"); match != "" {
			if len(match) >= 2 && match[0] == '"' && match[len(match)-1] == '"' {
				match = match[1 : len(match)-1]
			}
			rev, err := strconv.ParseInt(match, 10, 64)
			if err != nil || rev < 1 || action == "create" {
				invalidHome(c, "If-Match must contain the current revision")
				return
			}
			env.Base = &synceng.BaseRef{Source: "revision", Revision: rev}
		}
		if action == "trash" {
			recursive := c.DefaultQuery("recursive", "false")
			if recursive != "true" && recursive != "false" {
				invalidHome(c, "recursive")
				return
			}
			env.Scope = map[string]any{"recursive": recursive == "true"}
		}
		raw, err := json.Marshal(env)
		if err != nil {
			invalidHome(c, "invalid fields")
			return
		}
		res, err := s.E.Apply(c, env, "home", append([]byte("home:"), raw...))
		if res.HTTP == 0 || res.HTTP == 500 {
			c.JSON(500, errBody(c, "INTERNAL", "could not commit", false))
			return
		}
		if res.HTTP < 400 {
			if !res.Replayed {
				s.notify(res)
			}
			c.Header("ETag", strconv.Quote(strconv.FormatInt(res.Revision, 10)))
			c.Header("Idempotency-Key", op.String())
		}
		s.writeOp(c, res, err)
	}
}

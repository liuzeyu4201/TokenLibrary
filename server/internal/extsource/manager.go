package extsource

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"tokenlibrary/internal/storage"
	"tokenlibrary/internal/store"
	"tokenlibrary/internal/synceng"
)

const (
	maxActiveDownloads = 20
	workerConcurrency  = 2
	appleEpochOffset   = 978307200.0 // 2001-01-01T00:00:00Z in Unix seconds
)

type Manager struct {
	S            *store.Store
	E            *synceng.Engine
	Notify       func(synceng.OpResult)
	Client       *SafeClient
	Secrets      *SecretBox
	Tokens       *TokenSigner
	providers    map[string]Provider
	arxivBaseURL string

	queue chan uuid.UUID

	mu        sync.Mutex
	started   bool
	stopped   bool
	cancels   map[uuid.UUID]context.CancelFunc
	inFlight  map[uuid.UUID]bool
	runCtx    context.Context
	runCancel context.CancelFunc
	wg        sync.WaitGroup
}

type ManagerOptions struct {
	ArxivMinInterval time.Duration
	ArxivBaseURL     string
}

func NewManager(s *store.Store, e *synceng.Engine, notify func(synceng.OpResult), opts ...ManagerOptions) (*Manager, error) {
	var opt ManagerOptions
	opt.ArxivMinInterval = 3 * time.Second
	if len(opts) > 0 {
		opt = opts[0]
	}
	policy, err := ParsePolicy(s.Cfg.ExternalSourcesAllowLANCIDRs, s.Cfg.ExternalSourcesProxyURL, s.Cfg.MaxExternalDownloadBytes())
	if err != nil {
		return nil, err
	}
	arxivBase := DefaultArxivBaseURL
	if strings.TrimSpace(opt.ArxivBaseURL) != "" {
		arxivBase = strings.TrimSpace(opt.ArxivBaseURL)
	}
	client := NewSafeClient(policy)
	m := &Manager{
		S:            s,
		E:            e,
		Notify:       notify,
		Client:       client,
		Secrets:      NewSecretBox(s.Cfg.ExternalSourcesSecretKey),
		Tokens:       NewTokenSigner(s.Cfg.ExternalSourcesSecretKey),
		arxivBaseURL: arxivBase,
		providers: map[string]Provider{
			KindOPDS:  NewOPDSProvider(client),
			KindArxiv: NewArxivProvider(client, opt.ArxivMinInterval),
		},
		queue:    make(chan uuid.UUID, 64),
		cancels:  make(map[uuid.UUID]context.CancelFunc),
		inFlight: make(map[uuid.UUID]bool),
	}
	return m, nil
}

func (m *Manager) BuiltinArxivID() uuid.UUID {
	return uuid.NewSHA1(m.S.LibID, []byte("builtin-source:arxiv"))
}

func (m *Manager) EnsureBuiltinSources(ctx context.Context) error {
	id := m.BuiltinArxivID()
	opts, _ := json.Marshal(SourceOptions{DefaultCategory: "paper", PreferredFormat: FormatPDF})
	_, err := m.S.Pool.Exec(ctx, `
		INSERT INTO external_sources(id, library_id, kind, name, base_url, enabled, builtin, auth_type, options)
		VALUES($1, $2, 'arxiv', 'arXiv', $3, TRUE, TRUE, 'none', $4::jsonb)
		ON CONFLICT (id) DO NOTHING`,
		id, m.S.LibID, m.arxivBaseURL, string(opts))
	return err
}

func (m *Manager) Start(ctx context.Context) {
	m.mu.Lock()
	if m.started || m.stopped {
		m.mu.Unlock()
		return
	}
	m.started = true
	m.runCtx, m.runCancel = context.WithCancel(ctx)
	runCtx := m.runCtx
	m.mu.Unlock()

	if err := m.EnsureBuiltinSources(runCtx); err != nil {
		log.Printf("extsource seed builtin: %v", err)
	}
	m.recoverInterrupted(runCtx)

	for i := 0; i < workerConcurrency; i++ {
		m.wg.Add(1)
		go func() {
			defer m.wg.Done()
			m.workerLoop(runCtx)
		}()
	}
}

func (m *Manager) Stop() {
	m.mu.Lock()
	m.stopped = true
	if !m.started {
		m.mu.Unlock()
		return
	}
	cancel := m.runCancel
	for _, fn := range m.cancels {
		fn()
	}
	m.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	m.wg.Wait()
}

func (m *Manager) recoverInterrupted(ctx context.Context) {
	// Mark in-progress jobs from prior process as interrupted and retryable.
	_, err := m.S.Pool.Exec(ctx, `
		UPDATE external_downloads
		SET state='failed', error_code='INTERRUPTED', error_message='服务重启导致下载中断，可点击重试', retryable=TRUE, updated_at=now()
		WHERE library_id=$1 AND state IN ('downloading','validating','importing')`, m.S.LibID)
	if err != nil {
		log.Printf("extsource recover interrupted: %v", err)
	}
	// Clean up orphaned temporary download files.
	staging := filepath.Join(m.S.Cfg.DataRoot, "files", "staging")
	if entries, err := os.ReadDir(staging); err == nil {
		for _, ent := range entries {
			if strings.HasPrefix(ent.Name(), ".extdl-") {
				_ = os.Remove(filepath.Join(staging, ent.Name()))
			}
		}
	}
	// Re-enqueue remaining queued jobs.
	rows, err := m.S.Pool.Query(ctx, `
		SELECT id FROM external_downloads
		WHERE library_id=$1 AND state='queued'
		ORDER BY created_at ASC LIMIT 64`, m.S.LibID)
	if err != nil {
		return
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err == nil {
			m.enqueueID(id)
		}
	}
}

func (m *Manager) enqueueID(id uuid.UUID) {
	m.mu.Lock()
	if m.stopped || m.inFlight[id] {
		m.mu.Unlock()
		return
	}
	needStart := !m.started
	m.inFlight[id] = true
	m.mu.Unlock()
	if needStart {
		m.Start(context.Background())
	}

	go func() {
		m.mu.Lock()
		ctx := m.runCtx
		m.mu.Unlock()
		if ctx == nil {
			ctx = context.Background()
		}
		select {
		case m.queue <- id:
		case <-ctx.Done():
			m.mu.Lock()
			delete(m.inFlight, id)
			m.mu.Unlock()
		}
	}()
}

func (m *Manager) workerLoop(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case id := <-m.queue:
			m.processJob(ctx, id)
			m.mu.Lock()
			delete(m.inFlight, id)
			m.mu.Unlock()
		}
	}
}

// --- Source CRUD ---

type CreateSourceInput struct {
	Kind        string        `json:"kind"`
	Name        string        `json:"name"`
	BaseURL     string        `json:"baseUrl"`
	AuthType    string        `json:"authType"`
	Credentials *Credentials  `json:"credentials,omitempty"`
	Options     SourceOptions `json:"options"`
}

type UpdateSourceInput struct {
	Name        *string        `json:"name,omitempty"`
	BaseURL     *string        `json:"baseUrl,omitempty"`
	Enabled     *bool          `json:"enabled,omitempty"`
	AuthType    *string        `json:"authType,omitempty"`
	Credentials *Credentials   `json:"credentials,omitempty"`
	Options     *SourceOptions `json:"options,omitempty"`
}

func hydrateSourceCapabilities(s *Source) {
	s.SupportsBrowse = true
	s.SupportsSearch = true
	switch s.Kind {
	case KindArxiv:
		s.Formats = []string{FormatPDF}
	default:
		s.Formats = []string{FormatPDF, FormatEPUB}
	}
}

func (m *Manager) ListSources(ctx context.Context) ([]Source, error) {
	if err := m.EnsureBuiltinSources(ctx); err != nil {
		return nil, err
	}
	rows, err := m.S.Pool.Query(ctx, `
		SELECT id, library_id, kind, name, base_url, enabled, builtin, auth_type,
		       (auth_ciphertext IS NOT NULL AND octet_length(auth_ciphertext) > 0),
		       options, created_at, updated_at
		FROM external_sources
		WHERE library_id=$1
		ORDER BY builtin DESC, created_at ASC`, m.S.LibID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Source, 0)
	for rows.Next() {
		var s Source
		var rawOpts []byte
		if err := rows.Scan(&s.ID, &s.LibraryID, &s.Kind, &s.Name, &s.BaseURL, &s.Enabled, &s.Builtin,
			&s.AuthType, &s.HasCredentials, &rawOpts, &s.CreatedAt, &s.UpdatedAt); err != nil {
			return nil, err
		}
		_ = json.Unmarshal(rawOpts, &s.Options)
		hydrateSourceCapabilities(&s)
		out = append(out, s)
	}
	return out, rows.Err()
}

func (m *Manager) loadSource(ctx context.Context, id uuid.UUID, withCreds bool) (Source, error) {
	if err := m.EnsureBuiltinSources(ctx); err != nil {
		return Source{}, err
	}
	var s Source
	var rawOpts, cipherBytes []byte
	err := m.S.Pool.QueryRow(ctx, `
		SELECT id, library_id, kind, name, base_url, enabled, builtin, auth_type,
		       auth_ciphertext, options, created_at, updated_at
		FROM external_sources
		WHERE library_id=$1 AND id=$2`, m.S.LibID, id).
		Scan(&s.ID, &s.LibraryID, &s.Kind, &s.Name, &s.BaseURL, &s.Enabled, &s.Builtin,
			&s.AuthType, &cipherBytes, &rawOpts, &s.CreatedAt, &s.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return Source{}, NewError(404, "NOT_FOUND", "书源不存在", false, err)
	}
	if err != nil {
		return Source{}, err
	}
	_ = json.Unmarshal(rawOpts, &s.Options)
	s.HasCredentials = len(cipherBytes) > 0
	hydrateSourceCapabilities(&s)
	if withCreds && len(cipherBytes) > 0 {
		creds, err := m.Secrets.Decrypt(cipherBytes)
		if err != nil {
			return Source{}, err
		}
		s.Creds = &creds
	}
	return s, nil
}

func validateAuthInput(authType string, creds *Credentials, existingCipher []byte, secrets *SecretBox) (string, []byte, error) {
	at := strings.ToLower(strings.TrimSpace(authType))
	if at == "" {
		at = AuthNone
	}
	switch at {
	case AuthNone:
		return AuthNone, nil, nil
	case AuthBasic:
		if creds == nil {
			if len(existingCipher) > 0 {
				return AuthBasic, existingCipher, nil
			}
			return "", nil, NewError(422, "VALIDATION", "Basic 认证需要填写用户名或密码", false, nil)
		}
		if strings.TrimSpace(creds.Username) == "" && creds.Password == "" {
			return "", nil, NewError(422, "VALIDATION", "Basic 认证需要填写用户名或密码", false, nil)
		}
		enc, err := secrets.Encrypt(Credentials{Username: strings.TrimSpace(creds.Username), Password: creds.Password})
		return AuthBasic, enc, err
	case AuthBearer:
		if creds == nil {
			if len(existingCipher) > 0 {
				return AuthBearer, existingCipher, nil
			}
			return "", nil, NewError(422, "VALIDATION", "Bearer 认证需要填写令牌", false, nil)
		}
		if strings.TrimSpace(creds.Token) == "" {
			return "", nil, NewError(422, "VALIDATION", "Bearer 认证需要填写令牌", false, nil)
		}
		enc, err := secrets.Encrypt(Credentials{Token: strings.TrimSpace(creds.Token)})
		return AuthBearer, enc, err
	default:
		return "", nil, NewError(422, "VALIDATION", "不支持的认证类型", false, nil)
	}
}

func (m *Manager) CreateSource(ctx context.Context, in CreateSourceInput) (Source, error) {
	kind := strings.ToLower(strings.TrimSpace(in.Kind))
	if kind == "" {
		kind = KindOPDS
	}
	if kind != KindOPDS {
		return Source{}, NewError(422, "VALIDATION", "仅支持新增 OPDS 书源", false, nil)
	}
	name := CollapseWhitespace(in.Name)
	if name == "" || len(name) > 120 {
		return Source{}, NewError(422, "VALIDATION", "书源名称长度须为 1-120 字节", false, nil)
	}
	u, err := m.Client.ValidateURL(in.BaseURL, in.Options.AllowHTTP)
	if err != nil {
		return Source{}, err
	}
	if in.Options.SearchURL != "" {
		probe := expandSearchTemplate(in.Options.SearchURL, "test")
		if _, err := m.Client.ValidateURL(probe, in.Options.AllowHTTP); err != nil {
			return Source{}, NewError(422, "INVALID_URL", "自定义搜索模板地址无效或被安全策略拦截", false, err)
		}
	}
	authType, cipherBytes, err := validateAuthInput(in.AuthType, in.Credentials, nil, m.Secrets)
	if err != nil {
		return Source{}, err
	}
	if in.Options.DefaultCategory != "" && in.Options.DefaultCategory != "book" && in.Options.DefaultCategory != "paper" {
		in.Options.DefaultCategory = "book"
	}
	optsRaw, _ := json.Marshal(in.Options)
	id := uuid.New()
	now := time.Now().UTC()
	_, err = m.S.Pool.Exec(ctx, `
		INSERT INTO external_sources(id, library_id, kind, name, base_url, enabled, builtin, auth_type, auth_ciphertext, options, created_at, updated_at)
		VALUES($1, $2, $3, $4, $5, TRUE, FALSE, $6, $7, $8::jsonb, $9, $9)`,
		id, m.S.LibID, kind, name, u.String(), authType, cipherBytes, string(optsRaw), now)
	if err != nil {
		return Source{}, err
	}
	return m.loadSource(ctx, id, false)
}

func (m *Manager) UpdateSource(ctx context.Context, id uuid.UUID, in UpdateSourceInput) (Source, error) {
	var existing Source
	var rawOpts, existingCipher []byte
	err := m.S.Pool.QueryRow(ctx, `
		SELECT id, library_id, kind, name, base_url, enabled, builtin, auth_type, auth_ciphertext, options, created_at, updated_at
		FROM external_sources WHERE library_id=$1 AND id=$2`, m.S.LibID, id).
		Scan(&existing.ID, &existing.LibraryID, &existing.Kind, &existing.Name, &existing.BaseURL,
			&existing.Enabled, &existing.Builtin, &existing.AuthType, &existingCipher, &rawOpts, &existing.CreatedAt, &existing.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return Source{}, NewError(404, "NOT_FOUND", "书源不存在", false, err)
	}
	if err != nil {
		return Source{}, err
	}
	_ = json.Unmarshal(rawOpts, &existing.Options)

	name := existing.Name
	if in.Name != nil {
		n := CollapseWhitespace(*in.Name)
		if n == "" || len(n) > 120 {
			return Source{}, NewError(422, "VALIDATION", "书源名称无效", false, nil)
		}
		name = n
	}
	enabled := existing.Enabled
	if in.Enabled != nil {
		enabled = *in.Enabled
	}
	opts := existing.Options
	if in.Options != nil {
		opts = *in.Options
	}
	baseURL := existing.BaseURL
	if in.BaseURL != nil && !existing.Builtin {
		u, err := m.Client.ValidateURL(*in.BaseURL, opts.AllowHTTP)
		if err != nil {
			return Source{}, err
		}
		baseURL = u.String()
	} else if !existing.Builtin {
		if _, err := m.Client.ValidateURL(baseURL, opts.AllowHTTP); err != nil {
			return Source{}, err
		}
	}
	if opts.SearchURL != "" {
		if _, err := m.Client.ValidateURL(expandSearchTemplate(opts.SearchURL, "test"), opts.AllowHTTP); err != nil {
			return Source{}, NewError(422, "INVALID_URL", "自定义搜索模板地址无效或被安全策略拦截", false, err)
		}
	}
	authType := existing.AuthType
	cipherBytes := existingCipher
	if !existing.Builtin && (in.AuthType != nil || in.Credentials != nil) {
		wantType := authType
		if in.AuthType != nil {
			wantType = *in.AuthType
		}
		var err error
		authType, cipherBytes, err = validateAuthInput(wantType, in.Credentials, existingCipher, m.Secrets)
		if err != nil {
			return Source{}, err
		}
	}
	optsRaw, _ := json.Marshal(opts)
	_, err = m.S.Pool.Exec(ctx, `
		UPDATE external_sources
		SET name=$3, base_url=$4, enabled=$5, auth_type=$6, auth_ciphertext=$7, options=$8::jsonb, updated_at=now()
		WHERE library_id=$1 AND id=$2`,
		m.S.LibID, id, name, baseURL, enabled, authType, cipherBytes, string(optsRaw))
	if err != nil {
		return Source{}, err
	}
	return m.loadSource(ctx, id, false)
}

func (m *Manager) DeleteSource(ctx context.Context, id uuid.UUID) error {
	src, err := m.loadSource(ctx, id, false)
	if err != nil {
		return err
	}
	if src.Builtin {
		return NewError(409, "BUILTIN_SOURCE", "内置书源不可删除，可将其停用", false, nil)
	}
	_, err = m.S.Pool.Exec(ctx, `DELETE FROM external_sources WHERE library_id=$1 AND id=$2`, m.S.LibID, id)
	return err
}

func (m *Manager) TestSource(ctx context.Context, id uuid.UUID) (TestResult, error) {
	src, err := m.loadSource(ctx, id, true)
	if err != nil {
		return TestResult{}, err
	}
	prov, ok := m.providers[src.Kind]
	if !ok {
		return TestResult{}, NewError(422, "VALIDATION", "未知的书源类型", false, nil)
	}
	return prov.Test(ctx, src)
}

// --- Search, Browse, Cover ---

func (m *Manager) Search(ctx context.Context, sourceID uuid.UUID, query, format, pageToken string) (CatalogPage, error) {
	src, err := m.loadSource(ctx, sourceID, true)
	if err != nil {
		return CatalogPage{}, err
	}
	if !src.Enabled {
		return CatalogPage{}, NewError(409, "SOURCE_DISABLED", "该书源已停用", false, nil)
	}
	prov, ok := m.providers[src.Kind]
	if !ok {
		return CatalogPage{}, NewError(422, "VALIDATION", "未知的书源类型", false, nil)
	}
	var pageURL string
	if strings.TrimSpace(pageToken) != "" {
		payload, err := m.Tokens.Verify(pageToken, PurposeBrowse, src.ID.String())
		if err != nil {
			return CatalogPage{}, err
		}
		pageURL = payload.URL
	}
	page, err := prov.Search(ctx, src, SearchRequest{Query: query, Format: format, PageURL: pageURL})
	if err != nil {
		return CatalogPage{}, err
	}
	return m.finalizePage(ctx, src, page)
}

func (m *Manager) Browse(ctx context.Context, sourceID uuid.UUID, browseToken, format string) (CatalogPage, error) {
	src, err := m.loadSource(ctx, sourceID, true)
	if err != nil {
		return CatalogPage{}, err
	}
	if !src.Enabled {
		return CatalogPage{}, NewError(409, "SOURCE_DISABLED", "该书源已停用", false, nil)
	}
	prov, ok := m.providers[src.Kind]
	if !ok {
		return CatalogPage{}, NewError(422, "VALIDATION", "未知的书源类型", false, nil)
	}
	var targetURL string
	if strings.TrimSpace(browseToken) != "" {
		payload, err := m.Tokens.Verify(browseToken, PurposeBrowse, src.ID.String())
		if err != nil {
			return CatalogPage{}, err
		}
		targetURL = payload.URL
	}
	page, err := prov.Browse(ctx, src, targetURL, format)
	if err != nil {
		return CatalogPage{}, err
	}
	return m.finalizePage(ctx, src, page)
}

func (m *Manager) FetchCover(ctx context.Context, sourceID uuid.UUID, coverToken string) ([]byte, string, error) {
	src, err := m.loadSource(ctx, sourceID, true)
	if err != nil {
		return nil, "", err
	}
	payload, err := m.Tokens.Verify(coverToken, PurposeCover, src.ID.String())
	if err != nil {
		return nil, "", err
	}
	resp, err := m.Client.FetchBytes(ctx, payload.URL, src, "image/jpeg, image/png, image/webp, image/gif", m.Client.Policy.MaxCoverBytes)
	if err != nil {
		return nil, "", err
	}
	detected := http.DetectContentType(resp.Body)
	switch detected {
	case "image/jpeg", "image/png", "image/webp", "image/gif":
		return resp.Body, detected, nil
	default:
		return nil, "", NewError(415, "UNSUPPORTED_MEDIA", "封面不是受支持的位图格式", false, nil)
	}
}

func (m *Manager) finalizePage(ctx context.Context, src Source, page CatalogPage) (CatalogPage, error) {
	page.SourceID = src.ID.String()
	page.SourceName = src.Name
	if page.Entries == nil {
		page.Entries = []BookEntry{}
	}
	if page.Navigation == nil {
		page.Navigation = []NavLink{}
	}

	if page.RawNextURL != "" {
		if tok, err := m.Tokens.Sign(SignedTokenPayload{Purpose: PurposeBrowse, SourceID: src.ID.String(), URL: page.RawNextURL}); err == nil {
			page.NextToken = tok
		}
	}
	if page.RawPrevURL != "" {
		if tok, err := m.Tokens.Sign(SignedTokenPayload{Purpose: PurposeBrowse, SourceID: src.ID.String(), URL: page.RawPrevURL}); err == nil {
			page.PrevToken = tok
		}
	}
	for i := range page.Navigation {
		if page.Navigation[i].RawURL != "" {
			if tok, err := m.Tokens.Sign(SignedTokenPayload{Purpose: PurposeBrowse, SourceID: src.ID.String(), URL: page.Navigation[i].RawURL}); err == nil {
				page.Navigation[i].BrowseToken = tok
			}
		}
	}

	matches := m.findLibraryMatches(ctx, page.Entries)
	for i := range page.Entries {
		e := &page.Entries[i]
		if e.Authors == nil {
			e.Authors = []string{}
		}
		if e.Tags == nil {
			e.Tags = []string{}
		}
		if e.RawCoverURL != "" {
			if tok, err := m.Tokens.Sign(SignedTokenPayload{Purpose: PurposeCover, SourceID: src.ID.String(), URL: e.RawCoverURL}); err == nil {
				e.CoverToken = tok
			}
		}
		meta := BookMetadata{
			Title:       e.Title,
			Authors:     e.Authors,
			Year:        e.Year,
			Publisher:   e.Publisher,
			ISBN:        e.ISBN,
			DOI:         e.DOI,
			Language:    e.Language,
			SourceURL:   e.SourceURL,
			Abstract:    e.Abstract,
			Tags:        e.Tags,
			Category:    e.Category,
			Publication: e.Publication,
		}
		for j := range e.Acquisitions {
			acq := &e.Acquisitions[j]
			if tok, err := m.Tokens.Sign(SignedTokenPayload{
				Purpose:    PurposeAcquire,
				SourceID:   src.ID.String(),
				URL:        acq.RawURL,
				Format:     acq.Format,
				ExternalID: e.ExternalID,
				Filename:   acq.Filename,
				Meta:       &meta,
			}); err == nil {
				acq.AcquisitionToken = tok
			}
		}
		if match := matchEntry(e, matches); match != nil {
			e.InLibrary = match
		}
	}
	return page, nil
}

type libraryMatchIndex struct {
	byISBN map[string]LibraryMatch
	byDOI  map[string]LibraryMatch
	byURL  map[string]LibraryMatch
}

func (m *Manager) findLibraryMatches(ctx context.Context, entries []BookEntry) libraryMatchIndex {
	idx := libraryMatchIndex{
		byISBN: map[string]LibraryMatch{},
		byDOI:  map[string]LibraryMatch{},
		byURL:  map[string]LibraryMatch{},
	}
	if len(entries) == 0 {
		return idx
	}
	isbns := make([]string, 0)
	dois := make([]string, 0)
	urls := make([]string, 0)
	for _, e := range entries {
		if e.ISBN != "" {
			isbns = append(isbns, strings.ToUpper(e.ISBN))
		}
		if e.DOI != "" {
			dois = append(dois, strings.ToLower(e.DOI))
		}
		if e.SourceURL != "" {
			urls = append(urls, e.SourceURL)
		}
	}
	if len(isbns) == 0 && len(dois) == 0 && len(urls) == 0 {
		return idx
	}
	rows, err := m.S.Pool.Query(ctx, `
		SELECT id, kind, name,
		       COALESCE(metadata->>'title', ''),
		       COALESCE(metadata->>'isbn', ''),
		       COALESCE(metadata->>'doi', ''),
		       COALESCE(metadata->>'sourceURL', '')
		FROM objects
		WHERE library_id=$1 AND state='active' AND kind IN ('pdf','epub')
		  AND (
		    (array_length($2::text[], 1) IS NOT NULL AND UPPER(COALESCE(metadata->>'isbn','')) = ANY($2::text[])) OR
		    (array_length($3::text[], 1) IS NOT NULL AND LOWER(COALESCE(metadata->>'doi','')) = ANY($3::text[])) OR
		    (array_length($4::text[], 1) IS NOT NULL AND COALESCE(metadata->>'sourceURL','') = ANY($4::text[]))
		  )`, m.S.LibID, isbns, dois, urls)
	if err != nil {
		return idx
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var kind, name, title, isbn, doi, srcURL string
		if err := rows.Scan(&id, &kind, &name, &title, &isbn, &doi, &srcURL); err != nil {
			continue
		}
		if strings.TrimSpace(title) == "" {
			title = name
		}
		match := LibraryMatch{ObjectID: id.String(), Title: title, Kind: kind}
		if isbn = strings.ToUpper(strings.TrimSpace(isbn)); isbn != "" {
			idx.byISBN[isbn] = match
		}
		if doi = strings.ToLower(strings.TrimSpace(doi)); doi != "" {
			idx.byDOI[doi] = match
		}
		if srcURL = strings.TrimSpace(srcURL); srcURL != "" {
			idx.byURL[srcURL] = match
		}
	}
	return idx
}

func matchEntry(e *BookEntry, idx libraryMatchIndex) *LibraryMatch {
	if e.ISBN != "" {
		if m, ok := idx.byISBN[strings.ToUpper(e.ISBN)]; ok {
			return &m
		}
	}
	if e.DOI != "" {
		if m, ok := idx.byDOI[strings.ToLower(e.DOI)]; ok {
			return &m
		}
	}
	if e.SourceURL != "" {
		if m, ok := idx.byURL[e.SourceURL]; ok {
			return &m
		}
	}
	return nil
}

// --- Download Queue ---

type EnqueueDownloadInput struct {
	AcquisitionToken string `json:"acquisitionToken"`
	TargetParentID   string `json:"targetParentId,omitempty"`
	PutInInbox       *bool  `json:"putInInbox,omitempty"`
	CustomTitle      string `json:"title,omitempty"`
	CustomFilename   string `json:"filename,omitempty"`
	IdempotencyKey   uuid.UUID
	DeviceID         *uuid.UUID
}

func (m *Manager) EnqueueDownload(ctx context.Context, in EnqueueDownloadInput) (DownloadJob, bool, error) {
	if in.IdempotencyKey != uuid.Nil {
		existing, err := m.findDownloadByIdem(ctx, in.IdempotencyKey)
		if err == nil {
			return existing, true, nil
		} else if !errors.Is(err, pgx.ErrNoRows) {
			return DownloadJob{}, false, err
		}
	}

	payload, err := m.Tokens.Verify(in.AcquisitionToken, PurposeAcquire, "")
	if err != nil {
		return DownloadJob{}, false, err
	}
	if payload.Format != FormatPDF && payload.Format != FormatEPUB {
		return DownloadJob{}, false, NewError(422, "UNSUPPORTED_FORMAT", "仅支持 PDF 与 EPUB 格式", false, nil)
	}
	sourceID, err := uuid.Parse(payload.SourceID)
	if err != nil {
		return DownloadJob{}, false, NewError(422, "INVALID_TOKEN", "无效的书源标识", false, err)
	}
	src, err := m.loadSource(ctx, sourceID, false)
	if err != nil {
		return DownloadJob{}, false, err
	}
	if !src.Enabled {
		return DownloadJob{}, false, NewError(409, "SOURCE_DISABLED", "该书源已停用", false, nil)
	}

	parentID := m.S.RootID
	if raw := strings.TrimSpace(in.TargetParentID); raw != "" && raw != "root" {
		pid, err := uuid.Parse(raw)
		if err != nil {
			return DownloadJob{}, false, NewError(422, "VALIDATION", "目标文件夹 ID 无效", false, err)
		}
		if pid != m.S.RootID {
			var ok bool
			err = m.S.Pool.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM objects WHERE library_id=$1 AND id=$2 AND kind='folder' AND state='active')`, m.S.LibID, pid).Scan(&ok)
			if err != nil {
				return DownloadJob{}, false, err
			}
			if !ok {
				return DownloadJob{}, false, NewError(422, "VALIDATION", "目标文件夹不存在或已在回收站中", false, nil)
			}
		}
		parentID = pid
	}

	var activeCount int
	if err := m.S.Pool.QueryRow(ctx, `
		SELECT COUNT(*) FROM external_downloads
		WHERE library_id=$1 AND state IN ('queued','downloading','validating','importing')`, m.S.LibID).Scan(&activeCount); err != nil {
		return DownloadJob{}, false, err
	}
	if activeCount >= maxActiveDownloads {
		return DownloadJob{}, false, NewError(429, "QUEUE_FULL", "当前正在拉取的任务过多，请等待部分完成后再添加", true, nil)
	}

	meta := BookMetadata{Category: "book"}
	if payload.Meta != nil {
		meta = *payload.Meta
	}
	if t := CollapseWhitespace(in.CustomTitle); t != "" {
		meta.Title = truncateRunes(t, 500)
	}
	if meta.Category != "paper" {
		meta.Category = "book"
	}
	filename := SafeFilename(in.CustomFilename, "", payload.Format)
	if strings.TrimSpace(in.CustomFilename) == "" {
		if meta.Title != "" {
			filename = SafeFilename(meta.Title, payload.Filename, payload.Format)
		} else {
			filename = SafeFilename(payload.Filename, payload.ExternalID, payload.Format)
		}
	}
	putInInbox := true
	if in.PutInInbox != nil {
		putInInbox = *in.PutInInbox
	}
	metaJSON, _ := json.Marshal(meta)
	id := uuid.New()
	var idemPtr *uuid.UUID
	if in.IdempotencyKey != uuid.Nil {
		k := in.IdempotencyKey
		idemPtr = &k
	}
	now := time.Now().UTC()
	_, err = m.S.Pool.Exec(ctx, `
		INSERT INTO external_downloads(
			id, library_id, epoch, source_id, source_kind, source_name, external_id, idempotency_key,
			format, download_url, filename, target_parent_id, put_in_inbox, metadata, state,
			created_by_device_id, created_at, updated_at)
		VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14::jsonb,'queued',$15,$16,$16)`,
		id, m.S.LibID, m.S.Epoch, src.ID, src.Kind, src.Name, payload.ExternalID, idemPtr,
		payload.Format, payload.URL, filename, parentID, putInInbox, string(metaJSON), in.DeviceID, now)
	if err != nil {
		// Handle concurrent idempotency race.
		if idemPtr != nil {
			if existing, rerr := m.findDownloadByIdem(ctx, *idemPtr); rerr == nil {
				return existing, true, nil
			}
		}
		return DownloadJob{}, false, err
	}
	job, err := m.GetDownload(ctx, id)
	if err != nil {
		return DownloadJob{}, false, err
	}
	m.enqueueID(id)
	return job, false, nil
}

func (m *Manager) findDownloadByIdem(ctx context.Context, key uuid.UUID) (DownloadJob, error) {
	var id uuid.UUID
	err := m.S.Pool.QueryRow(ctx, `
		SELECT id FROM external_downloads
		WHERE library_id=$1 AND epoch=$2 AND idempotency_key=$3`, m.S.LibID, m.S.Epoch, key).Scan(&id)
	if err != nil {
		return DownloadJob{}, err
	}
	return m.GetDownload(ctx, id)
}

func scanDownloadJob(row pgx.Row) (DownloadJob, error) {
	var j DownloadJob
	var metaRaw, shaBytes []byte
	var errCode, errMsg *string
	err := row.Scan(
		&j.ID, &j.SourceID, &j.SourceKind, &j.SourceName, &j.ExternalID,
		&j.Format, &j.DownloadURL, &j.Filename, &j.TargetParentID, &j.PutInInbox,
		&metaRaw, &j.State, &j.BytesDownloaded, &j.TotalBytes, &shaBytes,
		&j.BlobID, &j.ObjectID, &errCode, &errMsg, &j.Retryable,
		&j.CreatedAt, &j.UpdatedAt, &j.CompletedAt,
	)
	if err != nil {
		return DownloadJob{}, err
	}
	_ = json.Unmarshal(metaRaw, &j.Metadata)
	if len(shaBytes) > 0 {
		j.SHA256 = hex.EncodeToString(shaBytes)
	}
	if errCode != nil {
		j.ErrorCode = *errCode
	}
	if errMsg != nil {
		j.ErrorMessage = *errMsg
	}
	return j, nil
}

const selectDownloadCols = `
	id, source_id, source_kind, source_name, external_id,
	format, download_url, filename, target_parent_id, put_in_inbox,
	metadata, state, bytes_downloaded, total_bytes, sha256,
	blob_id, object_id, error_code, error_message, retryable,
	created_at, updated_at, completed_at`

func (m *Manager) GetDownload(ctx context.Context, id uuid.UUID) (DownloadJob, error) {
	row := m.S.Pool.QueryRow(ctx, `SELECT `+selectDownloadCols+` FROM external_downloads WHERE library_id=$1 AND id=$2`, m.S.LibID, id)
	j, err := scanDownloadJob(row)
	if errors.Is(err, pgx.ErrNoRows) {
		return DownloadJob{}, NewError(404, "NOT_FOUND", "下载任务不存在", false, err)
	}
	return j, err
}

type DownloadListResult struct {
	Items       []DownloadJob `json:"items"`
	ActiveCount int           `json:"activeCount"`
}

func (m *Manager) ListDownloads(ctx context.Context, scope string, limit, offset int) (DownloadListResult, error) {
	if limit <= 0 || limit > 100 {
		limit = 30
	}
	if offset < 0 {
		offset = 0
	}
	var activeCount int
	if err := m.S.Pool.QueryRow(ctx, `
		SELECT COUNT(*) FROM external_downloads
		WHERE library_id=$1 AND state IN ('queued','downloading','validating','importing')`, m.S.LibID).Scan(&activeCount); err != nil {
		return DownloadListResult{}, err
	}
	where := `library_id=$1`
	if strings.EqualFold(scope, "active") {
		where += ` AND state IN ('queued','downloading','validating','importing')`
	}
	rows, err := m.S.Pool.Query(ctx, `
		SELECT `+selectDownloadCols+`
		FROM external_downloads
		WHERE `+where+`
		ORDER BY created_at DESC LIMIT $2 OFFSET $3`, m.S.LibID, limit, offset)
	if err != nil {
		return DownloadListResult{}, err
	}
	defer rows.Close()
	items := make([]DownloadJob, 0)
	for rows.Next() {
		j, err := scanDownloadJob(rows)
		if err != nil {
			return DownloadListResult{}, err
		}
		items = append(items, j)
	}
	return DownloadListResult{Items: items, ActiveCount: activeCount}, rows.Err()
}

func (m *Manager) CancelDownload(ctx context.Context, id uuid.UUID) (DownloadJob, error) {
	job, err := m.GetDownload(ctx, id)
	if err != nil {
		return DownloadJob{}, err
	}
	if !job.IsActive() {
		return job, nil
	}
	tag, err := m.S.Pool.Exec(ctx, `
		UPDATE external_downloads
		SET state='cancelled', error_code='CANCELLED', error_message='已取消下载', retryable=TRUE, updated_at=now()
		WHERE library_id=$1 AND id=$2 AND state IN ('queued','downloading','validating')`, m.S.LibID, id)
	if err != nil {
		return DownloadJob{}, err
	}
	if tag.RowsAffected() > 0 {
		m.mu.Lock()
		cancel := m.cancels[id]
		m.mu.Unlock()
		if cancel != nil {
			cancel()
		}
	}
	return m.GetDownload(ctx, id)
}

func (m *Manager) RetryDownload(ctx context.Context, id uuid.UUID) (DownloadJob, error) {
	job, err := m.GetDownload(ctx, id)
	if err != nil {
		return DownloadJob{}, err
	}
	if job.State != StateFailed && job.State != StateCancelled {
		return DownloadJob{}, NewError(409, "INVALID_STATE", "仅失败或已取消的任务可以重试", false, nil)
	}
	_, err = m.S.Pool.Exec(ctx, `
		UPDATE external_downloads
		SET state='queued', bytes_downloaded=0, total_bytes=NULL, error_code=NULL, error_message=NULL, retryable=FALSE, updated_at=now()
		WHERE library_id=$1 AND id=$2 AND state IN ('failed','cancelled')`, m.S.LibID, id)
	if err != nil {
		return DownloadJob{}, err
	}
	updated, err := m.GetDownload(ctx, id)
	if err != nil {
		return DownloadJob{}, err
	}
	m.enqueueID(id)
	return updated, nil
}

func (m *Manager) DeleteDownload(ctx context.Context, id uuid.UUID) error {
	job, err := m.GetDownload(ctx, id)
	if err != nil {
		return err
	}
	if job.IsActive() {
		return NewError(409, "ACTIVE_DOWNLOAD", "请先取消进行中的下载任务再删除记录", false, nil)
	}
	_, err = m.S.Pool.Exec(ctx, `DELETE FROM external_downloads WHERE library_id=$1 AND id=$2`, m.S.LibID, id)
	return err
}

// --- Background Job Execution ---

func (m *Manager) processJob(parentCtx context.Context, id uuid.UUID) {
	tag, err := m.S.Pool.Exec(parentCtx, `
		UPDATE external_downloads
		SET state='downloading', updated_at=now()
		WHERE library_id=$1 AND id=$2 AND state='queued'`, m.S.LibID, id)
	if err != nil || tag.RowsAffected() == 0 {
		return
	}

	jobCtx, cancel := context.WithCancel(parentCtx)
	m.mu.Lock()
	m.cancels[id] = cancel
	m.mu.Unlock()
	defer func() {
		cancel()
		m.mu.Lock()
		delete(m.cancels, id)
		m.mu.Unlock()
	}()

	job, err := m.GetDownload(jobCtx, id)
	if err != nil {
		return
	}

	var src Source
	if job.SourceID != nil {
		if loaded, lerr := m.loadSource(jobCtx, *job.SourceID, true); lerr == nil {
			src = loaded
		}
	}
	if src.AuthType == "" {
		src.AuthType = AuthNone
	}

	stagedPath := filepath.Join(m.S.Cfg.DataRoot, "files", "staging", ".extdl-"+id.String())
	defer os.Remove(stagedPath)

	streamRes, err := m.Client.DownloadToFile(jobCtx, job.DownloadURL, src, stagedPath, m.Client.Policy.MaxDownloadBytes, func(dl int64, total *int64) {
		_, _ = m.S.Pool.Exec(context.Background(), `
			UPDATE external_downloads
			SET bytes_downloaded=$3, total_bytes=COALESCE($4, total_bytes), updated_at=now()
			WHERE library_id=$1 AND id=$2 AND state='downloading'`,
			m.S.LibID, id, dl, total)
	})
	if err != nil {
		m.recordFailure(id, err)
		return
	}

	if _, err := m.S.Pool.Exec(jobCtx, `
		UPDATE external_downloads
		SET state='validating', bytes_downloaded=$3, total_bytes=$3, sha256=$4, updated_at=now()
		WHERE library_id=$1 AND id=$2 AND state='downloading'`,
		m.S.LibID, id, streamRes.Size, streamRes.SHA256[:]); err != nil {
		m.recordFailure(id, err)
		return
	}

	validated, err := ValidateBookFile(stagedPath, job.Format)
	if err != nil {
		m.recordFailure(id, err)
		return
	}

	// Enrich sparse feed metadata with OPF metadata extracted from EPUB.
	if job.Metadata.Title == "" && validated.Title != "" {
		job.Metadata.Title = validated.Title
	}
	if len(job.Metadata.Authors) == 0 && len(validated.Authors) > 0 {
		job.Metadata.Authors = validated.Authors
	}
	if job.Metadata.Language == "" && validated.Language != "" {
		job.Metadata.Language = validated.Language
	}

	if _, err := m.S.Pool.Exec(jobCtx, `
		UPDATE external_downloads SET state='importing', updated_at=now()
		WHERE library_id=$1 AND id=$2 AND state='validating'`, m.S.LibID, id); err != nil {
		m.recordFailure(id, err)
		return
	}

	objID, blobID, err := m.importStagedBook(jobCtx, job, stagedPath, streamRes, validated.Mime)
	if err != nil {
		m.recordFailure(id, err)
		return
	}

	now := time.Now().UTC()
	_, _ = m.S.Pool.Exec(context.Background(), `
		UPDATE external_downloads
		SET state='completed', blob_id=$3, object_id=$4, error_code=NULL, error_message=NULL, retryable=FALSE, completed_at=$5, updated_at=$5
		WHERE library_id=$1 AND id=$2`,
		m.S.LibID, id, blobID, objID, now)
}

func (m *Manager) importStagedBook(ctx context.Context, job DownloadJob, stagedPath string, res StreamResult, mime string) (uuid.UUID, uuid.UUID, error) {
	// Wait briefly if a backup maintenance window is active rather than failing immediately.
	for attempt := 0; attempt < 4; attempt++ {
		maint, err := m.S.ReadyFresh(ctx)
		if err != nil {
			return uuid.Nil, uuid.Nil, NewError(503, "UNAVAILABLE", "数据库暂不可用", true, err)
		}
		if !maint {
			break
		}
		if attempt == 3 {
			return uuid.Nil, uuid.Nil, NewError(503, "MAINTENANCE", "服务器正在备份维护，稍后可点击重试入库", true, nil)
		}
		t := time.NewTimer(time.Duration(attempt+1) * 2 * time.Second)
		select {
		case <-ctx.Done():
			t.Stop()
			return uuid.Nil, uuid.Nil, ctx.Err()
		case <-t.C:
		}
	}

	// Resolve target folder (fall back to root if target was deleted while downloading).
	parentID := job.TargetParentID
	if parentID == uuid.Nil {
		parentID = m.S.RootID
	} else if parentID != m.S.RootID {
		var ok bool
		if err := m.S.Pool.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM objects WHERE library_id=$1 AND id=$2 AND kind='folder' AND state='active')`, m.S.LibID, parentID).Scan(&ok); err != nil || !ok {
			parentID = m.S.RootID
		}
	}

	seed := append([]byte("extdl:"), res.SHA256[:]...)
	bid := uuid.NewSHA1(job.ID, append([]byte("blob:"), seed...))
	opID := uuid.NewSHA1(job.ID, append([]byte("op:"), seed...))
	objID := uuid.NewSHA1(job.ID, append([]byte("obj:"), seed...))

	// Hold the shared write lock while publishing the original and registering the blob
	// so backups never snapshot an inconsistent blob state, then release before Engine.Apply.
	published := false
	for attempt := 0; attempt < 4; attempt++ {
		if m.S.Writes.TryRLock() {
			maint, err := m.S.Ready(ctx)
			if err != nil {
				m.S.Writes.RUnlock()
				return uuid.Nil, uuid.Nil, NewError(503, "UNAVAILABLE", "数据库暂不可用", true, err)
			}
			if !maint {
				pubErr := m.S.Originals.Publish(ctx, storage.Describe(m.S.LibID, bid, res.SHA256[:], res.Size, mime), stagedPath)
				if pubErr == nil {
					_, pubErr = m.S.Pool.Exec(ctx, `
						INSERT INTO blobs(id, library_id, sha256, size, mime, state, password_required)
						VALUES($1,$2,$3,$4,$5,'ready',FALSE)
						ON CONFLICT(id) DO UPDATE SET state='ready', password_required=FALSE`,
						bid, m.S.LibID, res.SHA256[:], res.Size, mime)
				}
				m.S.Writes.RUnlock()
				if pubErr != nil {
					return uuid.Nil, uuid.Nil, NewError(500, "STORAGE_ERROR", "发布书籍原件失败", true, pubErr)
				}
				published = true
				break
			}
			m.S.Writes.RUnlock()
		}
		if attempt == 3 {
			return uuid.Nil, uuid.Nil, NewError(503, "MAINTENANCE", "服务器正在备份维护，稍后可点击重试入库", true, nil)
		}
		t := time.NewTimer(time.Duration(attempt+1) * 2 * time.Second)
		select {
		case <-ctx.Done():
			t.Stop()
			return uuid.Nil, uuid.Nil, ctx.Err()
		case <-t.C:
		}
	}
	if !published {
		return uuid.Nil, uuid.Nil, NewError(503, "MAINTENANCE", "服务器正在备份维护，稍后可点击重试入库", true, nil)
	}

	now := time.Now().UTC()
	importedAtApple := float64(now.UnixNano())/1e9 - appleEpochOffset
	category := job.Metadata.Category
	if category != "paper" {
		category = "book"
	}
	catalogMeta := map[string]any{
		"version":          1,
		"category":         category,
		"title":            job.Metadata.Title,
		"authors":          nonNilSlice(job.Metadata.Authors),
		"isbn":             job.Metadata.ISBN,
		"doi":              job.Metadata.DOI,
		"publication":      firstNonEmpty(job.Metadata.Publication, job.Metadata.Publisher),
		"sourceURL":        job.Metadata.SourceURL,
		"abstract":         job.Metadata.Abstract,
		"tags":             nonNilSlice(job.Metadata.Tags),
		"inbox":            job.PutInInbox,
		"archived":         false,
		"readingStatus":    "toRead",
		"originalFilename": job.Filename,
		"originalFileHash": hex.EncodeToString(res.SHA256[:]),
		"importedAt":       importedAtApple,
	}
	if job.Metadata.Year != nil {
		catalogMeta["year"] = *job.Metadata.Year
	}

	filename := SafeFilename(job.Filename, job.Metadata.Title, job.Format)
	desired := map[string]any{
		"name":       filename,
		"parentId":   parentID.String(),
		"autoSuffix": true,
		"metadata":   catalogMeta,
	}
	action := "createPDF"
	if job.Format == FormatEPUB {
		action = "createEPUB"
		desired["epubBlobId"] = bid.String()
	} else {
		desired["pdfBlobId"] = bid.String()
	}

	inputBytes, _ := json.Marshal(map[string]any{
		"downloadId": job.ID.String(),
		"filename":   filename,
		"parentId":   parentID.String(),
		"sha256":     hex.EncodeToString(res.SHA256[:]),
		"size":       res.Size,
		"format":     job.Format,
	})
	env := synceng.Envelope{
		ProtocolVersion: 1,
		OperationID:     opID.String(),
		Epoch:           m.S.Epoch.String(),
		DeviceID:        uuid.Nil.String(),
		ObjectID:        objID.String(),
		Action:          action,
		DesiredSnapshot: desired,
	}

	opRes, err := m.E.Apply(ctx, env, "external", inputBytes)
	if err != nil || opRes.HTTP >= 400 {
		if errors.Is(err, synceng.ErrMaintenance) || errors.Is(err, synceng.ErrBusy) {
			return uuid.Nil, uuid.Nil, NewError(503, "MAINTENANCE", "服务器正忙于备份维护，请稍后重试", true, err)
		}
		msg := opRes.ErrorMessage
		if msg == "" && err != nil {
			msg = err.Error()
		}
		return uuid.Nil, uuid.Nil, NewError(500, "IMPORT_FAILED", fmt.Sprintf("写入书库失败：%s", msg), true, err)
	}
	if m.Notify != nil {
		m.Notify(opRes)
	}
	return opRes.ObjectID, bid, nil
}

func (m *Manager) recordFailure(id uuid.UUID, err error) {
	// Respect prior cancellation.
	var state string
	if qerr := m.S.Pool.QueryRow(context.Background(), `SELECT state FROM external_downloads WHERE library_id=$1 AND id=$2`, m.S.LibID, id).Scan(&state); qerr == nil && state == StateCancelled {
		return
	}
	if errors.Is(err, context.Canceled) {
		_, _ = m.S.Pool.Exec(context.Background(), `
			UPDATE external_downloads
			SET state='cancelled', error_code='CANCELLED', error_message='已取消下载', retryable=TRUE, updated_at=now()
			WHERE library_id=$1 AND id=$2 AND state NOT IN ('completed','cancelled')`, m.S.LibID, id)
		return
	}
	code, msg, retryable := "DOWNLOAD_FAILED", "拉取失败，请稍后重试", true
	var te *TypedError
	if errors.As(err, &te) {
		code = te.Code
		msg = te.Message
		retryable = te.Retryable
	} else if err != nil {
		msg = err.Error()
	}
	_, _ = m.S.Pool.Exec(context.Background(), `
		UPDATE external_downloads
		SET state='failed', error_code=$3, error_message=$4, retryable=$5, updated_at=now()
		WHERE library_id=$1 AND id=$2 AND state NOT IN ('completed','cancelled')`,
		m.S.LibID, id, code, truncateRunes(msg, 400), retryable)
}

func nonNilSlice(in []string) []string {
	if in == nil {
		return []string{}
	}
	return in
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}

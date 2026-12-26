package extsource

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
)

const (
	KindOPDS  = "opds"
	KindArxiv = "arxiv"

	AuthNone   = "none"
	AuthBasic  = "basic"
	AuthBearer = "bearer"

	FormatPDF  = "pdf"
	FormatEPUB = "epub"

	StateQueued      = "queued"
	StateDownloading = "downloading"
	StateValidating  = "validating"
	StateImporting   = "importing"
	StateCompleted   = "completed"
	StateFailed      = "failed"
	StateCancelled   = "cancelled"
)

// TypedError carries a stable API/job error code and retryability flag.
type TypedError struct {
	HTTP      int
	Code      string
	Message   string
	Retryable bool
	Cause     error
}

func (e *TypedError) Error() string {
	if e.Message != "" {
		return e.Message
	}
	if e.Cause != nil {
		return e.Cause.Error()
	}
	return e.Code
}

func (e *TypedError) Unwrap() error { return e.Cause }

func NewError(httpStatus int, code, message string, retryable bool, cause error) *TypedError {
	return &TypedError{HTTP: httpStatus, Code: code, Message: message, Retryable: retryable, Cause: cause}
}

type Credentials struct {
	Username string `json:"username,omitempty"`
	Password string `json:"password,omitempty"`
	Token    string `json:"token,omitempty"`
}

type SourceOptions struct {
	AllowHTTP       bool   `json:"allowHttp,omitempty"`
	DefaultCategory string `json:"defaultCategory,omitempty"` // "book" | "paper"
	PreferredFormat string `json:"preferredFormat,omitempty"` // "pdf" | "epub"
	SearchURL       string `json:"searchUrl,omitempty"`       // optional manual OpenSearch template override
}

type Source struct {
	ID             uuid.UUID     `json:"id"`
	LibraryID      uuid.UUID     `json:"-"`
	Kind           string        `json:"kind"`
	Name           string        `json:"name"`
	BaseURL        string        `json:"baseUrl"`
	Enabled        bool          `json:"enabled"`
	Builtin        bool          `json:"builtin"`
	AuthType       string        `json:"authType"`
	HasCredentials bool          `json:"hasCredentials"`
	Options        SourceOptions `json:"options"`
	SupportsBrowse bool          `json:"supportsBrowse"`
	SupportsSearch bool          `json:"supportsSearch"`
	Formats        []string      `json:"formats"`
	CreatedAt      time.Time     `json:"createdAt"`
	UpdatedAt      time.Time     `json:"updatedAt"`

	// Internal decrypted credentials — never serialized.
	Creds *Credentials `json:"-"`
}

type BookMetadata struct {
	Title       string   `json:"title,omitempty"`
	Authors     []string `json:"authors,omitempty"`
	Year        *int     `json:"year,omitempty"`
	Publisher   string   `json:"publisher,omitempty"`
	ISBN        string   `json:"isbn,omitempty"`
	DOI         string   `json:"doi,omitempty"`
	Language    string   `json:"language,omitempty"`
	SourceURL   string   `json:"sourceURL,omitempty"`
	Abstract    string   `json:"abstract,omitempty"`
	Tags        []string `json:"tags,omitempty"`
	Category    string   `json:"category,omitempty"` // "book" | "paper"
	Publication string   `json:"publication,omitempty"`
}

type Acquisition struct {
	Format           string `json:"format"` // "pdf" | "epub"
	Mime             string `json:"mime"`
	FileSize         *int64 `json:"fileSize,omitempty"`
	Filename         string `json:"filename"`
	AcquisitionToken string `json:"acquisitionToken"`

	// Internal raw URL used prior to token signing.
	RawURL string `json:"-"`
}

type LibraryMatch struct {
	ObjectID string `json:"objectId"`
	Title    string `json:"title"`
	Kind     string `json:"kind"`
}

type BookEntry struct {
	ExternalID   string        `json:"externalId"`
	Title        string        `json:"title"`
	Authors      []string      `json:"authors"`
	Year         *int          `json:"year,omitempty"`
	Publisher    string        `json:"publisher,omitempty"`
	ISBN         string        `json:"isbn,omitempty"`
	DOI          string        `json:"doi,omitempty"`
	Language     string        `json:"language,omitempty"`
	Abstract     string        `json:"abstract,omitempty"`
	Tags         []string      `json:"tags"`
	SourceURL    string        `json:"sourceURL,omitempty"`
	Category     string        `json:"category"`
	Publication  string        `json:"publication,omitempty"`
	CoverToken   string        `json:"coverToken,omitempty"`
	Acquisitions []Acquisition `json:"acquisitions"`
	InLibrary    *LibraryMatch `json:"inLibrary,omitempty"`

	// Internal raw cover URL prior to token signing.
	RawCoverURL string `json:"-"`
}

type NavLink struct {
	Title       string `json:"title"`
	Subtitle    string `json:"subtitle,omitempty"`
	BrowseToken string `json:"browseToken"`
	Count       *int   `json:"count,omitempty"`

	RawURL string `json:"-"`
}

type CatalogPage struct {
	SourceID     string      `json:"sourceId"`
	SourceName   string      `json:"sourceName"`
	Title        string      `json:"title"`
	Entries      []BookEntry `json:"entries"`
	Navigation   []NavLink   `json:"navigation"`
	NextToken    string      `json:"nextToken,omitempty"`
	PrevToken    string      `json:"prevToken,omitempty"`
	TotalResults *int        `json:"totalResults,omitempty"`

	RawNextURL string `json:"-"`
	RawPrevURL string `json:"-"`
}

type TestResult struct {
	OK             bool   `json:"ok"`
	Protocol       string `json:"protocol"` // "opds-1.2" | "opds-2.0" | "arxiv-atom"
	FeedTitle      string `json:"feedTitle,omitempty"`
	SupportsSearch bool   `json:"supportsSearch"`
	EntryCount     int    `json:"entryCount"`
	NavCount       int    `json:"navCount"`
	LatencyMs      int64  `json:"latencyMs"`
	Message        string `json:"message,omitempty"`
}

type DownloadJob struct {
	ID              uuid.UUID    `json:"id"`
	SourceID        *uuid.UUID   `json:"sourceId,omitempty"`
	SourceKind      string       `json:"sourceKind"`
	SourceName      string       `json:"sourceName"`
	ExternalID      string       `json:"externalId"`
	Format          string       `json:"format"`
	Filename        string       `json:"filename"`
	TargetParentID  uuid.UUID    `json:"targetParentId"`
	PutInInbox      bool         `json:"putInInbox"`
	Metadata        BookMetadata `json:"metadata"`
	State           string       `json:"state"`
	BytesDownloaded int64        `json:"bytesDownloaded"`
	TotalBytes      *int64       `json:"totalBytes,omitempty"`
	SHA256          string       `json:"sha256,omitempty"`
	BlobID          *uuid.UUID   `json:"blobId,omitempty"`
	ObjectID        *uuid.UUID   `json:"objectId,omitempty"`
	ErrorCode       string       `json:"errorCode,omitempty"`
	ErrorMessage    string       `json:"errorMessage,omitempty"`
	Retryable       bool         `json:"retryable"`
	CreatedAt       time.Time    `json:"createdAt"`
	UpdatedAt       time.Time    `json:"updatedAt"`
	CompletedAt     *time.Time   `json:"completedAt,omitempty"`

	DownloadURL string `json:"-"`
}

func (j DownloadJob) IsActive() bool {
	switch j.State {
	case StateQueued, StateDownloading, StateValidating, StateImporting:
		return true
	default:
		return false
	}
}

type SearchRequest struct {
	Query   string
	Format  string // "" | "all" | "pdf" | "epub"
	PageURL string // verified URL from next/prev pageToken
}

type Provider interface {
	Kind() string
	Test(ctx context.Context, src Source) (TestResult, error)
	Search(ctx context.Context, src Source, req SearchRequest) (CatalogPage, error)
	Browse(ctx context.Context, src Source, targetURL string, format string) (CatalogPage, error)
}

func FormatMime(format string) (string, error) {
	switch format {
	case FormatPDF:
		return "application/pdf", nil
	case FormatEPUB:
		return "application/epub+zip", nil
	default:
		return "", fmt.Errorf("unsupported format %q", format)
	}
}

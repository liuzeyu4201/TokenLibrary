package config

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

type Config struct {
	ListenAddr         string
	DatabaseURL        string
	DataRoot           string
	BackupRoot         string
	BackupTargets      map[string]string
	AdminUsername      string
	AdminPasswordHash  string
	UploadTokenHash    []byte
	UploadTokenEnabled bool
	PublicBaseURL      string
	BackupEnabled      *bool
	BackupTime         string
	BackupTimezone     string
	BackupTimeout      time.Duration
	RetentionInterval  time.Duration
	TrashRetentionDays int
	DBMaxConns         int32
	LogLevel           string
	TestHooks          bool
	HomeAPI            bool
	SchemaPath         string
	CredentialGen      int
	// TrustedProxyCIDRs are the only peers allowed to supply X-Forwarded-For or
	// X-Real-IP. Empty means the TCP connection address is the client.
	TrustedProxyCIDRs []string

	ExternalSourcesEnabled       *bool
	ExternalSourcesAllowLANCIDRs []string
	ExternalSourcesSecretKey     string
	ExternalSourcesProxyURL      string
	ExternalDownloadMaxBytes     int64
}

// BackupsEnabled defaults to true when BackupEnabled is unset (e.g. direct struct construction in tests).
func (c Config) BackupsEnabled() bool {
	return c.BackupEnabled == nil || *c.BackupEnabled
}

// ExternalSourcesOn defaults to true when ExternalSourcesEnabled is unset.
func (c Config) ExternalSourcesOn() bool {
	return c.ExternalSourcesEnabled == nil || *c.ExternalSourcesEnabled
}

// MaxExternalDownloadBytes returns the configured limit or the 50 MB default.
func (c Config) MaxExternalDownloadBytes() int64 {
	if c.ExternalDownloadMaxBytes <= 0 {
		return 50_000_000
	}
	return c.ExternalDownloadMaxBytes
}

// TrashRetention returns how long trashed items are kept before automatic purge.
// Defaults to 7 days when unset (e.g. direct struct construction in tests).
func (c Config) TrashRetention() time.Duration {
	days := c.TrashRetentionDays
	if days <= 0 {
		days = 7
	}
	return time.Duration(days) * 24 * time.Hour
}

func Load() (Config, error) {
	backupEnabled := parseBoolDefault(os.Getenv("BACKUP_ENABLED"), true)
	extEnabled := parseBoolDefault(os.Getenv("EXTERNAL_SOURCES_ENABLED"), true)
	c := Config{
		ListenAddr:               getenv("LISTEN_ADDR", ":8080"),
		DatabaseURL:              os.Getenv("DATABASE_URL"),
		DataRoot:                 os.Getenv("DATA_ROOT"),
		BackupRoot:               os.Getenv("BACKUP_ROOT"),
		AdminUsername:            os.Getenv("ADMIN_USERNAME"),
		AdminPasswordHash:        os.Getenv("ADMIN_PASSWORD_HASH"),
		PublicBaseURL:            os.Getenv("PUBLIC_BASE_URL"),
		BackupEnabled:            &backupEnabled,
		BackupTime:               getenv("BACKUP_TIME", "03:00"),
		BackupTimezone:           getenv("BACKUP_TIMEZONE", "Asia/Shanghai"),
		RetentionInterval:        5 * time.Minute,
		TrashRetentionDays:       7,
		DBMaxConns:               6,
		LogLevel:                 getenv("LOG_LEVEL", "info"),
		TestHooks:                os.Getenv("TOKENLIBRARY_TEST_HOOKS") == "1",
		HomeAPI:                  os.Getenv("TOKENLIBRARY_HOME_API") == "1",
		SchemaPath:               getenv("SCHEMA_PATH", "schema/initial.sql"),
		CredentialGen:            1,
		ExternalSourcesEnabled:   &extEnabled,
		ExternalSourcesSecretKey: strings.TrimSpace(os.Getenv("EXTERNAL_SOURCES_SECRET_KEY")),
		ExternalSourcesProxyURL:  strings.TrimSpace(os.Getenv("EXTERNAL_SOURCES_PROXY_URL")),
		ExternalDownloadMaxBytes: 50_000_000,
	}
	if raw := strings.TrimSpace(os.Getenv("BACKUP_TARGETS")); raw != "" {
		if json.Unmarshal([]byte(raw), &c.BackupTargets) != nil || c.BackupTargets == nil {
			return c, fmt.Errorf("BACKUP_TARGETS must map target names to mounted directories")
		}
		if err := ValidateTargets(c.DataRoot, c.BackupRoot, c.BackupTargets); err != nil {
			return c, err
		}
	}
	to := getenv("BACKUP_TIMEOUT", "20m")
	d, err := time.ParseDuration(to)
	if err != nil {
		d = 20 * time.Minute
	}
	c.BackupTimeout = d
	if raw := strings.TrimSpace(os.Getenv("RETENTION_INTERVAL")); raw != "" {
		if ri, err := time.ParseDuration(raw); err == nil && ri >= time.Second {
			c.RetentionInterval = ri
		}
	}
	if raw := strings.TrimSpace(os.Getenv("TRASH_RETENTION_DAYS")); raw != "" {
		days, err := strconv.Atoi(raw)
		if err != nil || days < 1 {
			return c, fmt.Errorf("TRASH_RETENTION_DAYS must be a positive integer")
		}
		c.TrashRetentionDays = days
	}
	if raw := strings.TrimSpace(os.Getenv("DB_MAX_CONNS")); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil {
			if n < 2 {
				n = 2
			} else if n > 50 {
				n = 50
			}
			c.DBMaxConns = int32(n)
		}
	}
	c.UploadTokenEnabled = getenv("UPLOAD_TOKEN_ENABLED", "true") == "true"
	if h := os.Getenv("UPLOAD_TOKEN_HASH"); h != "" {
		b, err := hex.DecodeString(strings.TrimPrefix(h, "sha256:"))
		if err != nil {
			return c, fmt.Errorf("UPLOAD_TOKEN_HASH: %w", err)
		}
		c.UploadTokenHash = b
	}
	if n := os.Getenv("CREDENTIAL_GENERATION"); n != "" {
		if v, err := strconv.Atoi(n); err == nil {
			c.CredentialGen = v
		}
	}
	if c.DatabaseURL == "" {
		return c, fmt.Errorf("DATABASE_URL required")
	}
	if c.DataRoot == "" || c.BackupRoot == "" {
		return c, fmt.Errorf("DATA_ROOT and BACKUP_ROOT required")
	}
	if c.AdminUsername == "" || c.AdminPasswordHash == "" {
		return c, fmt.Errorf("ADMIN_USERNAME and ADMIN_PASSWORD_HASH required")
	}
	if filepath.Clean(c.DataRoot) == filepath.Clean(c.BackupRoot) {
		return c, fmt.Errorf("DATA_ROOT and BACKUP_ROOT must differ")
	}
	if c.PublicBaseURL != "" {
		u, err := url.Parse(c.PublicBaseURL)
		if err != nil || u.Host == "" {
			return c, fmt.Errorf("PUBLIC_BASE_URL invalid")
		}
	}
	if raw := strings.TrimSpace(os.Getenv("TRUSTED_PROXY_CIDRS")); raw != "" {
		for _, part := range strings.Split(raw, ",") {
			part = strings.TrimSpace(part)
			if part == "" {
				continue
			}
			if err := validateProxyCIDR(part); err != nil {
				return c, fmt.Errorf("TRUSTED_PROXY_CIDRS: %w", err)
			}
			c.TrustedProxyCIDRs = append(c.TrustedProxyCIDRs, part)
		}
	}
	if raw := strings.TrimSpace(os.Getenv("EXTERNAL_SOURCES_ALLOW_LAN_CIDRS")); raw != "" {
		for _, part := range strings.Split(raw, ",") {
			part = strings.TrimSpace(part)
			if part == "" {
				continue
			}
			if err := validateProxyCIDR(part); err != nil {
				return c, fmt.Errorf("EXTERNAL_SOURCES_ALLOW_LAN_CIDRS: %w", err)
			}
			c.ExternalSourcesAllowLANCIDRs = append(c.ExternalSourcesAllowLANCIDRs, part)
		}
	}
	if c.ExternalSourcesProxyURL != "" {
		u, err := url.Parse(c.ExternalSourcesProxyURL)
		if err != nil || u.Host == "" || (u.Scheme != "http" && u.Scheme != "https" && u.Scheme != "socks5" && u.Scheme != "socks5h") {
			return c, fmt.Errorf("EXTERNAL_SOURCES_PROXY_URL invalid")
		}
	}
	if raw := strings.TrimSpace(os.Getenv("EXTERNAL_DOWNLOAD_MAX_BYTES")); raw != "" {
		n, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || n < 1_000_000 || n > 500_000_000 {
			return c, fmt.Errorf("EXTERNAL_DOWNLOAD_MAX_BYTES must be between 1000000 and 500000000")
		}
		c.ExternalDownloadMaxBytes = n
	}
	return c, nil
}

var targetName = regexp.MustCompile(`^[a-z][a-z0-9-]{0,31}$`)

func ValidateTargets(data, backup string, targets map[string]string) error {
	roots := []string{filepath.Clean(data), filepath.Clean(backup)}
	for name, root := range targets {
		if name == "primary" || !targetName.MatchString(name) || !filepath.IsAbs(root) || filepath.Clean(root) != root || root == "/" {
			return fmt.Errorf("invalid backup target name or absolute path")
		}
		for _, other := range roots {
			if root == other || strings.HasPrefix(root, other+"/") || strings.HasPrefix(other, root+"/") {
				return fmt.Errorf("backup target %s overlaps another storage root", name)
			}
		}
		roots = append(roots, root)
	}
	return nil
}

func validateProxyCIDR(value string) error {
	if strings.Contains(value, "/") {
		if _, _, err := net.ParseCIDR(value); err != nil {
			return err
		}
		return nil
	}
	if net.ParseIP(value) == nil {
		return fmt.Errorf("invalid proxy address %q", value)
	}
	return nil
}

func getenv(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func parseBoolDefault(raw string, def bool) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	default:
		return def
	}
}

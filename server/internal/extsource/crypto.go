package extsource

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"time"
)

const (
	PurposeAcquire = "acquire"
	PurposeBrowse  = "browse"
	PurposeCover   = "cover"

	defaultTokenTTL = 30 * time.Minute
)

// SecretBox encrypts source credentials at rest with AES-256-GCM.
type SecretBox struct {
	key []byte
}

func NewSecretBox(secret string) *SecretBox {
	secret = strings.TrimSpace(secret)
	if secret == "" {
		return &SecretBox{}
	}
	h := sha256.New()
	h.Write([]byte("tokenlibrary-external-sources-secret-v1:"))
	h.Write([]byte(secret))
	return &SecretBox{key: h.Sum(nil)}
}

func (b *SecretBox) Configured() bool {
	return b != nil && len(b.key) == 32
}

func (b *SecretBox) Encrypt(creds Credentials) ([]byte, error) {
	if !b.Configured() {
		return nil, NewError(422, "SECRET_KEY_REQUIRED", "服务器未配置 EXTERNAL_SOURCES_SECRET_KEY，无法保存带认证信息的书源", false, nil)
	}
	plain, err := json.Marshal(creds)
	if err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(b.key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := io.ReadFull(rand.Reader, nonce); err != nil {
		return nil, err
	}
	return gcm.Seal(nonce, nonce, plain, []byte("extsource-creds-v1")), nil
}

func (b *SecretBox) Decrypt(ciphertext []byte) (Credentials, error) {
	if len(ciphertext) == 0 {
		return Credentials{}, nil
	}
	if !b.Configured() {
		return Credentials{}, NewError(503, "SECRET_KEY_REQUIRED", "服务器未配置 EXTERNAL_SOURCES_SECRET_KEY，无法解密书源凭据", false, nil)
	}
	block, err := aes.NewCipher(b.key)
	if err != nil {
		return Credentials{}, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return Credentials{}, err
	}
	if len(ciphertext) < gcm.NonceSize() {
		return Credentials{}, errors.New("corrupted credential ciphertext")
	}
	nonce, data := ciphertext[:gcm.NonceSize()], ciphertext[gcm.NonceSize():]
	plain, err := gcm.Open(nil, nonce, data, []byte("extsource-creds-v1"))
	if err != nil {
		return Credentials{}, errors.New("credential decryption failed")
	}
	var creds Credentials
	if err := json.Unmarshal(plain, &creds); err != nil {
		return Credentials{}, err
	}
	return creds, nil
}

// SignedTokenPayload prevents open-proxy / SSRF tampering on browse, cover, and download calls.
type SignedTokenPayload struct {
	Purpose    string        `json:"p"`
	SourceID   string        `json:"s"`
	URL        string        `json:"u"`
	Format     string        `json:"f,omitempty"`
	ExternalID string        `json:"e,omitempty"`
	Filename   string        `json:"n,omitempty"`
	Meta       *BookMetadata `json:"m,omitempty"`
	Exp        int64         `json:"x"`
}

type TokenSigner struct {
	key []byte
	now func() time.Time
	ttl time.Duration
}

func NewTokenSigner(secret string) *TokenSigner {
	h := sha256.New()
	h.Write([]byte("tokenlibrary-external-token-signer-v1:"))
	if strings.TrimSpace(secret) != "" {
		h.Write([]byte(strings.TrimSpace(secret)))
	} else {
		buf := make([]byte, 32)
		if _, err := io.ReadFull(rand.Reader, buf); err != nil {
			panic(err)
		}
		h.Write(buf)
	}
	return &TokenSigner{key: h.Sum(nil), now: time.Now, ttl: defaultTokenTTL}
}

func (s *TokenSigner) Sign(p SignedTokenPayload) (string, error) {
	if p.Exp == 0 {
		p.Exp = s.now().UTC().Add(s.ttl).Unix()
	}
	if p.Meta != nil {
		cp := *p.Meta
		cp.Abstract = truncateRunes(cp.Abstract, 1800)
		p.Meta = &cp
	}
	raw, err := json.Marshal(p)
	if err != nil {
		return "", err
	}
	enc := base64.RawURLEncoding.EncodeToString(raw)
	mac := hmac.New(sha256.New, s.key)
	mac.Write([]byte(enc))
	sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	return enc + "." + sig, nil
}

func (s *TokenSigner) Verify(token, wantPurpose, wantSourceID string) (SignedTokenPayload, error) {
	var zero SignedTokenPayload
	parts := strings.Split(strings.TrimSpace(token), ".")
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return zero, NewError(422, "INVALID_TOKEN", "无效或过期的书源令牌，请重新搜索", false, nil)
	}
	gotSig, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return zero, NewError(422, "INVALID_TOKEN", "无效或过期的书源令牌，请重新搜索", false, nil)
	}
	mac := hmac.New(sha256.New, s.key)
	mac.Write([]byte(parts[0]))
	if !hmac.Equal(gotSig, mac.Sum(nil)) {
		return zero, NewError(422, "INVALID_TOKEN", "书源令牌校验失败，请重新搜索", false, nil)
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return zero, NewError(422, "INVALID_TOKEN", "无效的书源令牌", false, nil)
	}
	var p SignedTokenPayload
	if err := json.Unmarshal(raw, &p); err != nil {
		return zero, NewError(422, "INVALID_TOKEN", "无效的书源令牌", false, nil)
	}
	if s.now().UTC().Unix() > p.Exp {
		return zero, NewError(410, "TOKEN_EXPIRED", "书源链接已过期，请刷新后重试", true, nil)
	}
	if wantPurpose != "" && p.Purpose != wantPurpose {
		return zero, NewError(422, "INVALID_TOKEN", "书源令牌用途不匹配", false, nil)
	}
	if wantSourceID != "" && p.SourceID != wantSourceID {
		return zero, NewError(422, "INVALID_TOKEN", "书源令牌与当前书源不匹配", false, nil)
	}
	if p.URL == "" {
		return zero, NewError(422, "INVALID_TOKEN", "书源令牌缺少地址", false, nil)
	}
	return p, nil
}

func truncateRunes(s string, max int) string {
	r := []rune(strings.TrimSpace(s))
	if len(r) <= max {
		return string(r)
	}
	return string(r[:max])
}

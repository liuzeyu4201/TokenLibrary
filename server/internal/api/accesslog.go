package api

import (
	"log"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/gin-gonic/gin"
)

// ASVS V14.2.1 / V16.2.1: request logs record the route template, status, and
// latency. They omit the raw URL, query string, body, cookies, and Authorization
// so tokens and passwords cannot land in logs.
func accessLog(debug bool) gin.HandlerFunc {
	return func(c *gin.Context) {
		start := time.Now()
		id := reqID(c)
		c.Next()
		route := c.FullPath()
		if route == "" {
			route = "unmatched"
		}
		status := c.Writer.Status()
		if !debug && status == 200 && (route == "/health/live" || route == "/health/ready") {
			return
		}
		if kind, tracked := syncKind(route); tracked {
			platform, device := "unknown", "unknown"
			if raw, ok := c.Get("session"); ok {
				if info, ok := raw.(sessionInfo); ok {
					if info.Platform != "" {
						platform = info.Platform
					}
					if info.Name != "" {
						device = info.Name
					}
				}
			}
			log.Printf("event=http method=%s route=%s status=%d latency_ms=%d bytes=%d ip=%s request_id=%s sync_kind=%s platform=%s device=%q",
				c.Request.Method, route, status, time.Since(start).Milliseconds(), c.Writer.Size(), c.ClientIP(), id, kind, platform, device)
			return
		}
		log.Printf("event=http method=%s route=%s status=%d latency_ms=%d bytes=%d ip=%s request_id=%s",
			c.Request.Method, route, status, time.Since(start).Milliseconds(), c.Writer.Size(), c.ClientIP(), id)
	}
}

// ASVS V16.3.1: authentication outcomes are recorded without the password,
// session token, or the submitted username.
func logAuth(result, reason, ip string) {
	log.Printf("event=auth result=%s reason=%s ip=%s", result, reason, ip)
}

func cleanPlatform(value string) string {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "ios", "mac", "swift":
		return strings.ToLower(strings.TrimSpace(value))
	default:
		return ""
	}
}

func cleanDeviceName(value string) string {
	value = strings.TrimSpace(value)
	if value == "" || strings.ContainsAny(value, "\r\n\t") {
		return ""
	}
	if utf8.RuneCountInString(value) > 40 {
		runes := []rune(value)
		value = string(runes[:40])
	}
	return value
}

func syncKind(route string) (string, bool) {
	switch {
	case strings.HasPrefix(route, "/api/v1/sync/changes"), strings.HasPrefix(route, "/api/v1/sync/snapshots"):
		return "pull", true
	case strings.Contains(route, "/sync/operations"), strings.HasPrefix(route, "/api/v1/uploads"), strings.HasPrefix(route, "/api/v1/blobs"):
		return "push", true
	default:
		return "", false
	}
}

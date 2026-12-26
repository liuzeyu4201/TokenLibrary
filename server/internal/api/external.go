package api

import (
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"tokenlibrary/internal/extsource"
)

func (s *Server) registerExternalRoutes(v1 *gin.RouterGroup) {
	v1.GET("/sources", s.requireSession, s.extGuard, s.listExternalSources)
	v1.POST("/sources", s.requireSession, s.extGuard, s.writeGuard, s.createExternalSource)
	v1.PATCH("/sources/:id", s.requireSession, s.extGuard, s.writeGuard, s.updateExternalSource)
	v1.DELETE("/sources/:id", s.requireSession, s.extGuard, s.writeGuard, s.deleteExternalSource)
	v1.POST("/sources/:id/test", s.requireSession, s.extGuard, s.testExternalSource)
	v1.GET("/sources/:id/search", s.requireSession, s.extGuard, s.searchExternalSource)
	v1.GET("/sources/:id/browse", s.requireSession, s.extGuard, s.browseExternalSource)
	v1.GET("/sources/:id/cover", s.requireSession, s.extGuard, s.coverExternalSource)

	v1.POST("/external-downloads", s.requireSession, s.extGuard, s.writeGuard, s.enqueueExternalDownload)
	v1.GET("/external-downloads", s.requireSession, s.extGuard, s.listExternalDownloads)
	v1.GET("/external-downloads/:id", s.requireSession, s.extGuard, s.getExternalDownload)
	v1.POST("/external-downloads/:id/cancel", s.requireSession, s.extGuard, s.cancelExternalDownload)
	v1.POST("/external-downloads/:id/retry", s.requireSession, s.extGuard, s.writeGuard, s.retryExternalDownload)
	v1.DELETE("/external-downloads/:id", s.requireSession, s.extGuard, s.deleteExternalDownload)
}

func (s *Server) registerHomeExternalRoutes(ai *gin.RouterGroup) {
	ai.GET("/sources", s.extGuard, s.listExternalSources)
	ai.GET("/sources/:id/search", s.extGuard, s.searchExternalSource)
	ai.GET("/sources/:id/browse", s.extGuard, s.browseExternalSource)
	ai.POST("/external-downloads", s.extGuard, s.writeGuard, func(c *gin.Context) {
		if strings.TrimSpace(c.GetHeader("Idempotency-Key")) == "" {
			c.Request.Header.Set("Idempotency-Key", uuid.NewString())
		}
		s.enqueueExternalDownload(c)
	})
	ai.GET("/external-downloads", s.extGuard, s.listExternalDownloads)
	ai.GET("/external-downloads/:id", s.extGuard, s.getExternalDownload)
}

func (s *Server) extGuard(c *gin.Context) {
	if s.Ext == nil || !s.Cfg.ExternalSourcesOn() {
		c.AbortWithStatusJSON(403, errBody(c, "EXTERNAL_SOURCES_DISABLED", "外置书源功能已在服务端禁用", false))
		return
	}
	c.Next()
}

func (s *Server) writeExtError(c *gin.Context, err error) {
	var te *extsource.TypedError
	if errors.As(err, &te) {
		status := te.HTTP
		if status < 400 || status >= 600 {
			status = 500
		}
		c.JSON(status, errBody(c, te.Code, te.Message, te.Retryable))
		return
	}
	c.JSON(500, errBody(c, "INTERNAL", "外置书源操作失败", true))
}

func (s *Server) listExternalSources(c *gin.Context) {
	items, err := s.Ext.ListSources(c.Request.Context())
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{
		"data": gin.H{
			"items":               items,
			"maxDownloadBytes":    s.Cfg.MaxExternalDownloadBytes(),
			"secretKeyConfigured": s.Ext.Secrets.Configured(),
		},
		"requestId": reqID(c),
	})
}

func (s *Server) createExternalSource(c *gin.Context) {
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, 64*1024)
	var req extsource.CreateSourceInput
	if err := c.ShouldBindJSON(&req); err != nil {
		c.JSON(422, errBody(c, "VALIDATION", "请求体格式无效", false))
		return
	}
	src, err := s.Ext.CreateSource(c.Request.Context(), req)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(201, gin.H{"data": src, "requestId": reqID(c)})
}

func (s *Server) updateExternalSource(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "书源不存在", false))
		return
	}
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, 64*1024)
	var req extsource.UpdateSourceInput
	if err := c.ShouldBindJSON(&req); err != nil {
		c.JSON(422, errBody(c, "VALIDATION", "请求体格式无效", false))
		return
	}
	src, err := s.Ext.UpdateSource(c.Request.Context(), id, req)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": src, "requestId": reqID(c)})
}

func (s *Server) deleteExternalSource(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "书源不存在", false))
		return
	}
	if err := s.Ext.DeleteSource(c.Request.Context(), id); err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": gin.H{"deleted": true, "id": id.String()}, "requestId": reqID(c)})
}

func (s *Server) testExternalSource(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "书源不存在", false))
		return
	}
	res, err := s.Ext.TestSource(c.Request.Context(), id)
	if err != nil {
		// Still return structured test diagnostic payload with 200 when upstream failed,
		// unless the source itself was not found.
		var te *extsource.TypedError
		if errors.As(err, &te) && te.HTTP == 404 {
			s.writeExtError(c, err)
			return
		}
		if res.Message == "" {
			res.Message = err.Error()
		}
		c.JSON(200, gin.H{"data": res, "requestId": reqID(c)})
		return
	}
	c.JSON(200, gin.H{"data": res, "requestId": reqID(c)})
}

func (s *Server) searchExternalSource(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "书源不存在", false))
		return
	}
	q := strings.TrimSpace(c.Query("q"))
	if len(q) > 512 {
		c.JSON(422, errBody(c, "VALIDATION", "搜索词过长", false))
		return
	}
	format := c.DefaultQuery("format", "all")
	pageToken := strings.TrimSpace(c.Query("pageToken"))
	page, err := s.Ext.Search(c.Request.Context(), id, q, format, pageToken)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": page, "requestId": reqID(c)})
}

func (s *Server) browseExternalSource(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "书源不存在", false))
		return
	}
	browseToken := strings.TrimSpace(c.Query("browseToken"))
	format := c.DefaultQuery("format", "all")
	page, err := s.Ext.Browse(c.Request.Context(), id, browseToken, format)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": page, "requestId": reqID(c)})
}

func (s *Server) coverExternalSource(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "书源不存在", false))
		return
	}
	tok := strings.TrimSpace(c.Query("coverToken"))
	if tok == "" {
		c.JSON(422, errBody(c, "VALIDATION", "缺少 coverToken", false))
		return
	}
	body, contentType, err := s.Ext.FetchCover(c.Request.Context(), id, tok)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.Header("X-Content-Type-Options", "nosniff")
	c.Header("Cache-Control", "private, max-age=3600")
	c.Data(200, contentType, body)
}

func (s *Server) enqueueExternalDownload(c *gin.Context) {
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, 64*1024)
	idemRaw := strings.TrimSpace(c.GetHeader("Idempotency-Key"))
	idemID, err := uuid.Parse(idemRaw)
	if err != nil {
		c.JSON(422, errBody(c, "VALIDATION", "缺少有效的 Idempotency-Key (UUID)", false))
		return
	}
	var req extsource.EnqueueDownloadInput
	if err := c.ShouldBindJSON(&req); err != nil {
		c.JSON(422, errBody(c, "VALIDATION", "请求体格式无效", false))
		return
	}
	req.IdempotencyKey = idemID
	if rawSess, ok := c.Get("session"); ok {
		if sess, ok := rawSess.(sessionInfo); ok && sess.DeviceID != uuid.Nil {
			did := sess.DeviceID
			req.DeviceID = &did
		}
	}
	job, replayed, err := s.Ext.EnqueueDownload(c.Request.Context(), req)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	status := 202
	if replayed {
		status = 200
	}
	c.JSON(status, gin.H{"data": job, "replayed": replayed, "requestId": reqID(c)})
}

func (s *Server) listExternalDownloads(c *gin.Context) {
	scope := c.DefaultQuery("scope", "all")
	limit, _ := strconv.Atoi(c.DefaultQuery("limit", "30"))
	offset, _ := strconv.Atoi(c.DefaultQuery("offset", "0"))
	res, err := s.Ext.ListDownloads(c.Request.Context(), scope, limit, offset)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": res, "requestId": reqID(c)})
}

func (s *Server) getExternalDownload(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "下载任务不存在", false))
		return
	}
	job, err := s.Ext.GetDownload(c.Request.Context(), id)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": job, "requestId": reqID(c)})
}

func (s *Server) cancelExternalDownload(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "下载任务不存在", false))
		return
	}
	job, err := s.Ext.CancelDownload(c.Request.Context(), id)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": job, "requestId": reqID(c)})
}

func (s *Server) retryExternalDownload(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "下载任务不存在", false))
		return
	}
	job, err := s.Ext.RetryDownload(c.Request.Context(), id)
	if err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(202, gin.H{"data": job, "requestId": reqID(c)})
}

func (s *Server) deleteExternalDownload(c *gin.Context) {
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		c.JSON(404, errBody(c, "NOT_FOUND", "下载任务不存在", false))
		return
	}
	if err := s.Ext.DeleteDownload(c.Request.Context(), id); err != nil {
		s.writeExtError(c, err)
		return
	}
	c.JSON(200, gin.H{"data": gin.H{"deleted": true, "id": id.String()}, "requestId": reqID(c)})
}

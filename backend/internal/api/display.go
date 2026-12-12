package api

import (
	"crypto/rand"
	"encoding/hex"
	"net/http"
	"time"

	"dcim/backend/internal/model"
	"dcim/backend/pkg/auth"
	"dcim/backend/pkg/response"

	"github.com/gin-gonic/gin"
)

// ==================== V77: HDMI 大屏展示（Kiosk）免密会话 ====================
// 场景：XM-E16 网关 / 一体机开机后 HDMI 直接投送大屏，现场无人值守，不能每天手输验证码。
// 方案：管理员为站点生成一枚长期展示令牌（display_token），
//       展示端用它换取 role=viewer 的只读 JWT（默认 30 天，可续），
//       该 JWT 与普通用户登录完全隔离（只读、无写权限、站点范围锁定）。
// 安全：
//   1) 令牌 48 位十六进制随机值，只在生成时明文返回一次；
//   2) 展示端只能在站点范围内读数据（SiteScope 生效）；
//   3) 可随时轮换/吊销；泄露影响仅为“看板只读数据”。

// DisplaySession POST/GET /display/session （公开，令牌换只读 JWT）
func (h *Handler) DisplaySession(c *gin.Context) {
	token := c.Query("token")
	if token == "" {
		var req struct {
			Token string `json:"token"`
		}
		_ = c.ShouldBindJSON(&req)
		token = req.Token
	}
	if token == "" {
		response.BadRequest(c, "缺少展示令牌")
		return
	}
	var site model.Site
	if err := h.DB.Where("display_token = ? AND display_token <> ''", token).First(&site).Error; err != nil {
		response.Unauthorized(c, "展示令牌无效或已吊销")
		return
	}
	if site.Status == 0 {
		response.Forbidden(c, "站点已停用")
		return
	}
	// 只读 viewer + 锁定单站点；30 天有效期
	jwtStr, err := auth.GenerateToken(0, "kiosk", "viewer", []uint{site.ID}, 24*30)
	if err != nil {
		response.ServerError(c, "生成展示令牌失败")
		return
	}
	response.Success(c, gin.H{
		"token":    jwtStr,
		"site":     gin.H{"id": site.ID, "name": site.Name, "code": site.Code},
		"site_ids": []uint{site.ID},
		"user": gin.H{
			"id":           0,
			"username":     "kiosk",
			"display_name": site.Name + " 大屏",
			"role":         "viewer",
		},
	})
}

// GetDisplayToken GET /sites/:id/display-token （管理员：查询是否已配置，不明文回显）
func (h *Handler) GetDisplayToken(c *gin.Context) {
	var site model.Site
	if err := h.DB.First(&site, c.Param("id")).Error; err != nil {
		response.NotFound(c, "站点不存在")
		return
	}
	tail := ""
	if len(site.DisplayToken) >= 6 {
		tail = "****" + site.DisplayToken[len(site.DisplayToken)-6:]
	}
	response.Success(c, gin.H{
		"enabled": site.DisplayToken != "",
		"tail":    tail,
		"set_at":  site.DisplayTokenAt,
	})
}

// CreateDisplayToken POST /sites/:id/display-token （管理员：生成/轮换，明文只返回这一次）
func (h *Handler) CreateDisplayToken(c *gin.Context) {
	var site model.Site
	if err := h.DB.First(&site, c.Param("id")).Error; err != nil {
		response.NotFound(c, "站点不存在")
		return
	}
	buf := make([]byte, 24)
	if _, err := rand.Read(buf); err != nil {
		response.ServerError(c, "随机数生成失败")
		return
	}
	token := hex.EncodeToString(buf)
	now := time.Now()
	if err := h.DB.Model(&site).Updates(map[string]interface{}{
		"display_token":    token,
		"display_token_at": now,
	}).Error; err != nil {
		response.ServerError(c, "保存展示令牌失败")
		return
	}
	response.Success(c, gin.H{
		"site_id": site.ID,
		"token":   token,
		"set_at":  now,
		"usage":   "HDMI 展示端访问 http://<平台IP>:3000/#/kiosk?t=<token>，令牌仅本次返回，请立即保存",
	})
}

// RevokeDisplayToken DELETE /sites/:id/display-token （管理员：吊销）
func (h *Handler) RevokeDisplayToken(c *gin.Context) {
	var site model.Site
	if err := h.DB.First(&site, c.Param("id")).Error; err != nil {
		response.NotFound(c, "站点不存在")
		return
	}
	if err := h.DB.Model(&site).Updates(map[string]interface{}{
		"display_token": "", "display_token_at": nil,
	}).Error; err != nil {
		response.ServerError(c, "吊销失败")
		return
	}
	c.Status(http.StatusOK)
	response.Success(c, gin.H{"revoked": true})
}

#!/bin/bash
# ============================================================
# DCIM HDMI 展示终端启动器（XM-E16 / Ubuntu 18.04 arm64）
# 由 systemd 或出厂 /opt/scripts/boot/view.sh 调用，单实例运行。
#
# 配置：/opt/dcim/kiosk.env
#   PLATFORM_URL=http://192.168.1.10:3000   # 中心平台地址（边缘模式）
#   DISPLAY_TOKEN=<站点展示令牌>             # 平台「系统设置→大屏展示终端」生成
#   LOCAL_URL=http://127.0.0.1:3000          # 单机模式本机平台地址
#   KIOSK_LOCAL=0                            # 1=单机模式（本机平台）
#
# 行为：
#   1) 等待平台 /api/v1/health 就绪（最多 3 分钟，期间显示本地等待页）
#   2) 启动 X/matchbox 窗口管理器，关闭屏保与 DPMS
#   3) Chromium kiosk 打开 平台/#/kiosk?t=令牌，崩溃由 systemd 拉起
#   4) 平台不可达时打开本地兜底页（含排查信息），不出现 Chromium 报错页
# ============================================================
set -u

CONF=/opt/dcim/kiosk.env
FALLBACK_DIR=/opt/dcim/web-fallback
FALLBACK=$FALLBACK_DIR/index.html
PROFILE=/opt/dcim/kiosk-profile
CACHE=/tmp/chromium-kiosk-cache
LOG=/var/log/dcim-kiosk.log
LOCK=/var/lock/dcim-kiosk.lock

PLATFORM_URL=""
DISPLAY_TOKEN=""
LOCAL_URL="http://127.0.0.1:3000"
KIOSK_LOCAL=0
[ -f "$CONF" ] && . "$CONF"

# 单实例锁：出厂 view.sh 与 dcim-kiosk.service 可能同时触发
if ! : 2>/dev/null >"$LOCK"; then LOCK=/tmp/dcim-kiosk.lock; fi
exec 9>"$LOCK" || { echo "无法创建锁文件 $LOCK" >&2; exit 0; }
if ! flock -n 9; then
  echo "$(date '+%F %T') 已有展示进程运行，退出" >>"$LOG" 2>/dev/null || true
  exit 0
fi

log() { echo "$(date '+%F %T') $*" >>"$LOG"; }

[ "$KIOSK_LOCAL" = "1" ] && PLATFORM_URL="${PLATFORM_URL:-$LOCAL_URL}"
PLATFORM_URL="${PLATFORM_URL%/}"

mkdir -p "$FALLBACK_DIR" "$PROFILE" "$CACHE"

# ---------- 本地兜底页 ----------
write_fallback() {
  local reason="$1"
  cat >"$FALLBACK" <<HTML
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<title>DCIM 展示终端</title>
<style>
 html,body{height:100%;margin:0;background:radial-gradient(1200px 600px at 50% 0%,#12203a,#0a1120 55%,#070b14);color:#e6edf7;font-family:Arial,"Microsoft YaHei",sans-serif}
 .w{height:100%;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:14px;text-align:center}
 h1{font-size:26px;letter-spacing:2px;margin:0;font-weight:600}
 .s{color:#7f8ea6;font-size:13px;letter-spacing:1px}
 .r{color:#f0a0a0;font-size:13px;max-width:70vw}
 .t{margin-top:18px;color:#5c6b82;font-size:12px;line-height:1.9}
 code{color:#9fd0ff}
</style></head><body><div class="w">
<div class="s">DCIM · 可视化展示终端</div>
<h1>正在连接展示服务…</h1>
<div class="r">${reason}</div>
<div class="t">平台地址：<code>${PLATFORM_URL}</code><br>
本页每 5 秒自动重试；持续无法连接请检查网线/IP/平台服务<br>
日志：<code>/var/log/dcim-kiosk.log</code></div>
</div>
<script>setTimeout(function(){location.href='file://${FALLBACK}'},5000)</script>
</body></html>
HTML
}

# ---------- 等待平台 ----------
platform_ready() {
  curl -sf -m 3 "$PLATFORM_URL/api/v1/health" >/dev/null 2>&1
}
if [ -z "$PLATFORM_URL" ]; then
  log "未配置 PLATFORM_URL，进入兜底页"
  write_fallback "未配置平台地址（/opt/dcim/kiosk.env）"
  TARGET="file://$FALLBACK"
else
  ok=0
  TRIES=${KIOSK_READY_TRIES:-36}
  for i in $(seq 1 "$TRIES"); do
    if platform_ready; then ok=1; break; fi
    log "等待平台就绪 ${i}/${TRIES}：$PLATFORM_URL"
    sleep 5
  done
  if [ "$ok" = "1" ] && [ -n "$DISPLAY_TOKEN" ]; then
    TARGET="$PLATFORM_URL/#/kiosk?t=$DISPLAY_TOKEN"
    log "平台就绪，打开展示页"
  elif [ "$ok" = "1" ]; then
    # 平台在但无令牌：打开登录页（管理员首配时可手工登录后投屏）
    TARGET="$PLATFORM_URL/#/login"
    log "平台就绪但未配置展示令牌，打开登录页"
  else
    write_fallback "平台 ${PLATFORM_URL} 不可达"
    TARGET="file://$FALLBACK"
    log "平台不可达，进入兜底页"
  fi
fi

# ---------- X 与窗口管理器 ----------
export DISPLAY=:0
export XDG_RUNTIME_DIR=/run/user/0
if ! pgrep -x matchbox-window-manager >/dev/null 2>&1; then
  nohup xinit matchbox-window-manager >/dev/null 2>&1 &
  sleep 2
fi
xset s off 2>/dev/null || true
xset -dpms 2>/dev/null || true
xset s noblank 2>/dev/null || true
if command -v unclutter >/dev/null 2>&1; then
  pgrep -x unclutter >/dev/null 2>&1 || nohup unclutter -idle 0.5 -root >/dev/null 2>&1 &
fi

# ---------- Chromium kiosk ----------
# --disable-gpu：Mali-G31 + Ubuntu 18.04 的 GL 栈不稳定，2D 大屏用软件渲染更稳
# --disk-cache-dir 指向 /tmp：每次重启清空，避免旧版 SPA 被缓存（曾导致 404/空白页）
# --user-data-dir 持久化：保留 localStorage 中的展示会话
BIN=$(command -v chromium-browser || command -v chromium)
if [ -z "$BIN" ]; then
  log "未找到 chromium，请先 apt install chromium-browser"
  write_fallback "本机未安装 Chromium 浏览器"
  exec sleep 3600
fi

log "启动 Chromium：$TARGET"
exec "$BIN" \
  --kiosk \
  --no-sandbox \
  --noerrdialogs \
  --disable-infobars \
  --disable-session-crashed-bubble \
  --disable-dev-shm-usage \
  --disable-gpu \
  --disable-features=TranslateUI,Translate \
  --disable-translate \
  --disable-pinch \
  --overscroll-history-navigation=0 \
  --check-for-update-interval=31536000 \
  --user-data-dir="$PROFILE" \
  --disk-cache-dir="$CACHE" \
  --disk-cache-size=67108864 \
  "$TARGET"
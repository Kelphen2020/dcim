#!/bin/bash
# ============================================================
# DCIM 一键部署 — XM-E16 数据采集网关（Ubuntu 18.04 arm64）
#
# 两种形态：
#   edge        边缘采集网关（推荐）：只跑 dcim-edge，采集后上报中心 DCIM；
#               HDMI 直接投送中心平台大屏（需站点展示令牌）。
#   standalone  单机全量：API + PostgreSQL + 前端 + Chromium 全部在本机，
#               适合单机房、无中心平台的场景（建议 4GB/32GB + SATA SSD）。
#
# 用法：
#   sudo bash install-xm-e16.sh --mode edge --platform http://192.168.1.10:3000 \
#        --token <站点展示令牌> --code <网关编码> --secret <网关密钥>
#   sudo bash install-xm-e16.sh --mode standalone --pgdata /mnt/data/dcim-pg
#
# 选项：
#   --mode edge|standalone   部署形态，默认 edge
#   --platform URL           中心平台地址（edge 模式用于采集上报与 HDMI）
#   --token TOKEN            站点展示令牌（HDMI 免密大屏）
#   --code / --secret        平台「站点网关」注册得到的网关编码/密钥
#   --pgdata DIR             standalone：PostgreSQL 数据目录迁到数据盘（保护 eMMC）
#   --no-kiosk               不配置 HDMI 开机展示
#   --skip-apt               跳过 apt（离线镜像已预装依赖）
#
# 幂等：重复执行更新程序与 systemd 单元，不覆盖已有数据库、edge.json、kiosk.env
# ============================================================
set -euo pipefail

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$SELF_DIR/../edge/dcim-edge-arm64" ]; then
  PKG="$(cd "$SELF_DIR/.." && pwd)"
elif [ -n "${1:-}" ] && [ -d "${1:-}" ]; then
  PKG="$(cd "$1" && pwd)"; shift
else
  PKG="$SELF_DIR"
fi

DCIM_HOME=/opt/dcim
RUN_USER=dcim
LOG=/var/log/dcim-install.log
MODE=edge
PLATFORM_URL=""
DISPLAY_TOKEN=""
GW_CODE=""
GW_SECRET=""
PGDATA=""
ENABLE_KIOSK=1
SKIP_APT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE="${2:-edge}"; shift 2 ;;
    --platform) PLATFORM_URL="${2:-}"; shift 2 ;;
    --token) DISPLAY_TOKEN="${2:-}"; shift 2 ;;
    --code) GW_CODE="${2:-}"; shift 2 ;;
    --secret) GW_SECRET="${2:-}"; shift 2 ;;
    --pgdata) PGDATA="${2:-}"; shift 2 ;;
    --no-kiosk) ENABLE_KIOSK=0; shift ;;
    --skip-apt) SKIP_APT=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done
[ "$MODE" = "edge" ] || [ "$MODE" = "standalone" ] || { echo "--mode 只能是 edge 或 standalone"; exit 2; }
PLATFORM_URL="${PLATFORM_URL%/}"

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

say()  { echo -e "\n=== $* ==="; }
warn() { echo "  [!] $*"; }

say "[1/10] 环境检查"
ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
MEM_MB=$(awk '/MemTotal/{printf "%d",$2/1024}' /proc/meminfo)
DISK_FREE=$(df -Pm /opt | awk 'NR==2{print $4}')
echo "  架构: $ARCH   内核: $(uname -r)   内存: ${MEM_MB}MB   /opt 可用: ${DISK_FREE}MB"
echo "  形态: $MODE   安装包: $PKG"
[ "$ARCH" = "arm64" ] || { echo "错误：本脚本仅适用于 arm64 网关（当前 $ARCH）"; exit 1; }
[ -f "$PKG/edge/dcim-edge-arm64" ] || { echo "错误：找不到 $PKG/edge/dcim-edge-arm64（请整包解压）"; exit 1; }
if [ "$MODE" = "standalone" ]; then
  [ -f "$PKG/backend/dcim-api-arm64" ] || { echo "错误：standalone 缺少 $PKG/backend/dcim-api-arm64"; exit 1; }
  [ -f "$PKG/frontend/dist/index.html" ] || { echo "错误：standalone 缺少 $PKG/frontend/dist"; exit 1; }
  [ "$MEM_MB" -lt 1800 ] && warn "内存 ${MEM_MB}MB 偏紧：建议 4GB 机型，并限制 Chromium 缓存"
  [ "$DISK_FREE" -lt 4000 ] && warn "/opt 可用 ${DISK_FREE}MB：请挂 SATA/TF 并用 --pgdata 把数据库迁出 eMMC"
elif [ -z "$PLATFORM_URL" ]; then
  warn "edge 模式未指定 --platform：采集可运行，HDMI 稍后需改 /opt/dcim/kiosk.env"
fi

say "[2/10] 安全加固"
cat <<'SEC'
  出厂 root 口令为公开信息（手册 3.3 节），请确认已完成：
    passwd root
    sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config && systemctl restart ssh
  Ubuntu 18.04 已 EOL：整机必须部署在内网，管理口不得映射公网。
SEC
SUDO="sudo"
command -v sudo >/dev/null 2>&1 || SUDO=""
if [ -z "$SUDO" ] && [ "$(id -u)" != "0" ]; then echo "错误：需要 root 权限或 sudo"; exit 1; fi
id -u "$RUN_USER" >/dev/null 2>&1 || useradd -r -m -s /bin/bash "$RUN_USER"

say "[3/10] 目录与基础依赖"
mkdir -p "$DCIM_HOME"/{bin,configs,logs,web,web-fallback,uploads} /var/lib/dcim-edge /var/log/dcim
chown -R "$RUN_USER:$RUN_USER" /var/lib/dcim-edge "$DCIM_HOME/logs" "$DCIM_HOME/uploads" /var/log/dcim
chmod 755 "$DCIM_HOME"

if [ "$SKIP_APT" = "0" ]; then
  if grep -rqE 'archive\.ubuntu\.com|security\.ubuntu\.com' /etc/apt/sources.list 2>/dev/null; then
    cp /etc/apt/sources.list "/etc/apt/sources.list.bak.$(date +%s)"
    sed -i 's|http://archive.ubuntu.com|http://old-releases.ubuntu.com|g; s|http://security.ubuntu.com|http://old-releases.ubuntu.com|g' /etc/apt/sources.list
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y || warn "apt update 失败（离线环境可忽略）"
  BASE="curl ca-certificates jq unclutter openssl"
  [ "$MODE" = "standalone" ] && BASE="$BASE postgresql nginx rsync"
  # shellcheck disable=SC2086
  apt-get install -y $BASE || warn "部分依赖安装失败，请检查离线源"
else
  echo "  跳过 apt（--skip-apt）"
fi
systemctl enable systemd-timesyncd >/dev/null 2>&1 || true
timedatectl set-ntp true >/dev/null 2>&1 || warn "NTP 启用失败：采集时间戳依赖系统时间，请手工校时"

say "[4/10] 部署边缘采集器 dcim-edge"
install -m 755 "$PKG/edge/dcim-edge-arm64" "$DCIM_HOME/bin/dcim-edge"
EDGE_CFG="$DCIM_HOME/edge.json"
if [ ! -f "$EDGE_CFG" ]; then
  if [ "$MODE" = "edge" ]; then PURL="${PLATFORM_URL}/api/v1"; else PURL="http://127.0.0.1:8095/api/v1"; fi
  cat >"$EDGE_CFG" <<EOF
{
  "platform_url": "$PURL",
  "code": "$GW_CODE",
  "secret": "$GW_SECRET",
  "cache_dir": "/var/lib/dcim-edge",
  "simulate": false,
  "hb_interval": 15,
  "pull_interval": 3,
  "sync_interval": 300
}
EOF
  chmod 600 "$EDGE_CFG"
  echo "  已生成 $EDGE_CFG"
else
  echo "  已存在 $EDGE_CFG（保留），可用 jq 修改 code/secret/platform_url"
fi

cat >/etc/systemd/system/dcim-edge.service <<EOF
[Unit]
Description=DCIM Edge Collector (XM-E16)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$DCIM_HOME
ExecStart=$DCIM_HOME/bin/dcim-edge $EDGE_CFG
Restart=always
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

say "[5/10] 串口与设备节点自检"
SER_OK=0
for i in $(seq 1 16); do [ -c "/dev/com$i" ] && SER_OK=$((SER_OK+1)); done
echo "  串口节点: ${SER_OK}/16"
[ "$SER_OK" -lt 16 ] && warn "部分 /dev/comN 不存在：确认内核串口模块已加载，或联系厂商确认节点命名"
[ -r /dev/di ] && echo "  /dev/di 可读" || warn "/dev/di 不存在（DI 采集会失败）"
[ -w /dev/do ] && echo "  /dev/do 可写" || warn "/dev/do 不可写（DO 控制会失败）"
getent group dialout >/dev/null && usermod -aG dialout root 2>/dev/null || true

if [ "$MODE" = "standalone" ]; then
say "[6/10] 单机模式：PostgreSQL + API + 前端"
  PGVER=$(ls /etc/postgresql 2>/dev/null | sort -V | tail -1 || true)
  [ -n "$PGVER" ] || { echo "错误：PostgreSQL 未安装"; exit 1; }
  systemctl enable postgresql nginx >/dev/null 2>&1 || true

  mkdir -p "/etc/postgresql/$PGVER/main/conf.d"
  cat >"/etc/postgresql/$PGVER/main/conf.d/dcim-tuning.conf" <<'EOF'
# DCIM on XM-E16（2~4GB 内存、eMMC/SSD）：单机房小规模调优
listen_addresses = '127.0.0.1'
max_connections = 40
shared_buffers = 192MB
effective_cache_size = 512MB
work_mem = 8MB
maintenance_work_mem = 64MB
wal_compression = on
checkpoint_timeout = 15min
checkpoint_completion_target = 0.9
random_page_cost = 1.1
effective_io_concurrency = 200
log_min_duration_statement = 1000
log_line_prefix = '%m [%p] '
EOF

  DB_PASS_FILE="$DCIM_HOME/.db_pass"
  if [ ! -f "$DB_PASS_FILE" ]; then
    DB_PASS=$(head -c 32 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 24)
    echo "$DB_PASS" >"$DB_PASS_FILE"; chmod 600 "$DB_PASS_FILE"
    if $SUDO -u postgres psql -tc "SELECT 1 FROM pg_roles WHERE rolname='dcim'" | grep -q 1; then
      $SUDO -u postgres psql -c "ALTER USER dcim WITH PASSWORD '$DB_PASS';" >/dev/null
    else
      $SUDO -u postgres psql -c "CREATE USER dcim WITH PASSWORD '$DB_PASS';" >/dev/null
    fi
    $SUDO -u postgres psql -tc "SELECT 1 FROM pg_database WHERE datname='dcim'" | grep -q 1 || \
      $SUDO -u postgres psql -c "CREATE DATABASE dcim OWNER dcim;" >/dev/null
    echo "  数据库 dcim 已创建（口令存于 $DB_PASS_FILE，权限 600）"
  else
    DB_PASS=$(cat "$DB_PASS_FILE")
    echo "  数据库已存在，跳过创建"
  fi

  if [ -n "$PGDATA" ]; then
    if grep -qE "^[[:space:]]*data_directory" "/etc/postgresql/$PGVER/main/postgresql.conf"; then
      echo "  data_directory 已配置，跳过迁移"
    else
      mkdir -p "$PGDATA"
      systemctl stop postgresql
      rsync -a /var/lib/postgresql/"$PGVER"/main/ "$PGDATA"/
      chown -R postgres:postgres "$PGDATA"; chmod 700 "$PGDATA"
      echo "data_directory = '$PGDATA'" >>"/etc/postgresql/$PGVER/main/postgresql.conf"
      echo "  PostgreSQL 数据目录已迁移到 $PGDATA"
    fi
  fi
  systemctl restart postgresql
  sleep 2

  install -m 755 "$PKG/backend/dcim-api-arm64" "$DCIM_HOME/bin/dcim-api"
  CFG="$DCIM_HOME/configs/production.yaml"
  if [ ! -f "$CFG" ]; then
    cat >"$CFG" <<EOF
server:
  host: 127.0.0.1
  port: 8095
database:
  host: 127.0.0.1
  port: 5432
  user: dcim
  password: $DB_PASS
  dbname: dcim
  sslmode: disable
jwt:
  secret: $(head -c 48 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 48)
  expire_hours: 72
simulate:
  enabled: false
EOF
    chmod 600 "$CFG"
    echo "  已生成 $CFG"
  fi

  cat >/etc/systemd/system/dcim-api.service <<EOF
[Unit]
Description=DCIM Platform API
After=network-online.target postgresql.service
Wants=postgresql.service

[Service]
Type=simple
User=$RUN_USER
WorkingDirectory=$DCIM_HOME
ExecStart=$DCIM_HOME/bin/dcim-api -c $CFG
Restart=always
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

  rm -rf "$DCIM_HOME/web.new" "$DCIM_HOME/web.bak"
  cp -r "$PKG/frontend/dist" "$DCIM_HOME/web.new"
  [ -d "$DCIM_HOME/web" ] && mv "$DCIM_HOME/web" "$DCIM_HOME/web.bak"
  mv "$DCIM_HOME/web.new" "$DCIM_HOME/web"
  chown -R "$RUN_USER:$RUN_USER" "$DCIM_HOME/web"

  cat >/etc/nginx/sites-available/dcim <<'EOF'
server {
    listen 3000 default_server;
    server_name _;
    root /opt/dcim/web;
    index index.html;
    client_max_body_size 64m;
    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml;
    gzip_min_length 512;

    location = /index.html { add_header Cache-Control "no-store, must-revalidate"; }
    location /assets/ { expires 30d; add_header Cache-Control "public"; }

    location /api/ {
        proxy_pass http://127.0.0.1:8095;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_read_timeout 120s;
    }
    location /ws/ {
        proxy_pass http://127.0.0.1:8095;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
    }
    location /uploads/ { alias /opt/dcim/uploads/; expires 1h; }
    location / { try_files $uri $uri/ /index.html; }
}
EOF
  ln -sf /etc/nginx/sites-available/dcim /etc/nginx/sites-enabled/dcim
  rm -f /etc/nginx/sites-enabled/default

  systemctl daemon-reload
  systemctl enable dcim-api >/dev/null 2>&1 || true
  systemctl restart dcim-api
  systemctl restart nginx
  sleep 3
  if curl -sf -m 5 http://127.0.0.1:8095/api/v1/health >/dev/null; then
    echo "  API 健康检查通过"
  else
    warn "API 未就绪：journalctl -u dcim-api -n 80"
  fi

  if [ -z "$DISPLAY_TOKEN" ]; then
    DISPLAY_TOKEN=$(printf '%s' "$($SUDO -u postgres psql -d dcim -tAc "SELECT display_token FROM t_site WHERE display_token<>'' LIMIT 1" 2>/dev/null | tr -d '[:space:]')")
    if [ -z "$DISPLAY_TOKEN" ]; then
      SID=$(printf '%s' "$($SUDO -u postgres psql -d dcim -tAc "SELECT id FROM t_site ORDER BY id LIMIT 1" 2>/dev/null | tr -d '[:space:]')")
      if [ -n "$SID" ]; then
        DISPLAY_TOKEN=$(openssl rand -hex 24 2>/dev/null || head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
        $SUDO -u postgres psql -d dcim -c "UPDATE t_site SET display_token='$DISPLAY_TOKEN', display_token_at=now() WHERE id=$SID" >/dev/null
        echo "  ！已直接为站点 #$SID 生成展示令牌（也可在「系统设置」页重新生成）"
      else
        warn "数据库暂无站点：登录平台创建站点后，在「系统设置→大屏展示终端」生成令牌"
      fi
    fi
  fi
fi

if [ "$ENABLE_KIOSK" = "1" ]; then
say "[7/10] HDMI 展示终端"
  if [ "$MODE" = "edge" ]; then
    [ -n "$PLATFORM_URL" ] || PLATFORM_URL="http://127.0.0.1:3000"
    cat >"$DCIM_HOME/kiosk.env" <<EOF
PLATFORM_URL=$PLATFORM_URL
DISPLAY_TOKEN=$DISPLAY_TOKEN
LOCAL_URL=http://127.0.0.1:3000
KIOSK_LOCAL=0
EOF
  else
    cat >"$DCIM_HOME/kiosk.env" <<EOF
PLATFORM_URL=http://127.0.0.1:3000
DISPLAY_TOKEN=$DISPLAY_TOKEN
LOCAL_URL=http://127.0.0.1:3000
KIOSK_LOCAL=1
EOF
  fi
  chmod 600 "$DCIM_HOME/kiosk.env"
  install -m 755 "$PKG/deploy/dcim-kiosk.sh" "$DCIM_HOME/bin/dcim-kiosk.sh"

  cat >/etc/systemd/system/dcim-kiosk.service <<EOF
[Unit]
Description=DCIM HDMI Kiosk
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=DISPLAY=:0
ExecStart=$DCIM_HOME/bin/dcim-kiosk.sh
Restart=always
RestartSec=8

[Install]
WantedBy=multi-user.target
EOF

  VIEW=/opt/scripts/boot/view.sh
  if [ -f "$VIEW" ] && ! grep -q "dcim-kiosk.sh" "$VIEW" 2>/dev/null; then
    cp "$VIEW" "$VIEW.bak.$(date +%s)"
    cat >"$VIEW" <<EOF
#!/bin/bash
# 由 DCIM 部署脚本接管：统一启动 HDMI 展示终端（原文件已备份）
exec $DCIM_HOME/bin/dcim-kiosk.sh
EOF
    chmod 755 "$VIEW"
    echo "  已接管 $VIEW（原文件已备份）"
  fi

  systemctl daemon-reload
  systemctl enable dcim-kiosk >/dev/null 2>&1 || true
  systemctl restart dcim-kiosk || warn "dcim-kiosk 启动失败：journalctl -u dcim-kiosk -n 50"
  [ -z "$DISPLAY_TOKEN" ] && warn "未配置展示令牌：HDMI 会停在登录页/兜底页；生成后写入 kiosk.env 并重启服务"
else
  echo "  已指定 --no-kiosk，跳过 HDMI 配置"
fi

say "[8/10] 可靠性：看门狗 + 日志轮转（保护 eMMC）"
cat >"$DCIM_HOME/bin/dcim-healthcheck.sh" <<'EOF'
#!/bin/bash
# 每分钟健康检查；连续 3 次失败才重启（避免 eMMC 上的重启风暴）
set -u
STATE=/var/lib/dcim-edge/health.fail
FAIL=0; [ -f "$STATE" ] && FAIL=$(cat "$STATE" 2>/dev/null || echo 0)
ok() { curl -sf -m 5 "$1" >/dev/null 2>&1; }
if ! ok "http://127.0.0.1:8095/api/v1/health"; then
  FAIL=$((FAIL+1))
  if [ "$FAIL" -ge 3 ] && systemctl list-unit-files dcim-api.service >/dev/null 2>&1; then systemctl restart dcim-api; FAIL=0; fi
else
  FAIL=0
fi
echo "$FAIL" >"$STATE"
systemctl is-active --quiet dcim-edge || systemctl restart dcim-edge
EOF
chmod 755 "$DCIM_HOME/bin/dcim-healthcheck.sh"

cat >/etc/systemd/system/dcim-healthcheck.service <<EOF
[Unit]
Description=DCIM Health Check

[Service]
Type=oneshot
ExecStart=$DCIM_HOME/bin/dcim-healthcheck.sh
EOF
cat >/etc/systemd/system/dcim-healthcheck.timer <<'EOF'
[Unit]
Description=DCIM Health Check every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now dcim-healthcheck.timer >/dev/null 2>&1 || true

cat >/etc/logrotate.d/dcim <<'EOF'
/var/log/dcim/*.log /var/log/dcim-*.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
    maxsize 20M
}
EOF
mkdir -p /etc/systemd/journald.conf.d
cat >/etc/systemd/journald.conf.d/dcim.conf <<'EOF'
[Journal]
Storage=volatile
RuntimeMaxUse=64M
SystemMaxUse=64M
EOF
systemctl restart systemd-journald >/dev/null 2>&1 || true

say "[9/10] 启动服务"
systemctl daemon-reload
systemctl enable dcim-edge >/dev/null 2>&1 || true
systemctl restart dcim-edge || warn "dcim-edge 启动失败（检查 edge.json 的 code/secret）"
sleep 2
systemctl is-active dcim-edge | sed 's/^/  dcim-edge: /' || true

say "[10/10] 自检汇总"
echo "  部署形态    : $MODE"
echo "  程序目录    : $DCIM_HOME/bin"
SER_OK=$(ls /dev/com* 2>/dev/null | wc -l)
echo "  串口节点    : ${SER_OK}/16"
[ -e /dev/di ] && echo "  DI 节点     : 可用" || echo "  DI 节点     : 缺失"
[ -e /dev/do ] && echo "  DO 节点     : 可用" || echo "  DO 节点     : 缺失"
if [ "$MODE" = "standalone" ]; then
  curl -sf -m 5 http://127.0.0.1:8095/api/v1/health >/dev/null && echo "  平台 API    : OK" || echo "  平台 API    : FAIL"
  curl -sf -m 5 -o /dev/null http://127.0.0.1:3000/ && echo "  前端页面    : OK" || echo "  前端页面    : FAIL"
  IP=$(ip -4 addr show eth2 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -1 || true)
  [ -n "${IP:-}" ] || IP=$(hostname -I | awk '{print $1}')
  echo "  访问地址    : http://$IP:3000"
else
  if curl -sf -m 5 "${PLATFORM_URL}/api/v1/health" >/dev/null 2>&1; then
    echo "  中心平台    : 可达 $PLATFORM_URL"
  else
    echo "  中心平台    : 不可达（采集会落盘重试）"
  fi
  echo "  网关编码    : ${GW_CODE:-未配置}"
fi
echo
echo "下一步："
if [ "$MODE" = "edge" ]; then
cat <<EOF
  1) 平台「站点网关」注册本机 → code/secret 写入 $DCIM_HOME/edge.json → systemctl restart dcim-edge
  2) 平台「测点管理」新增 modbus-rtu / di 测点（点位映射见方案第 6 章）
  3) 平台「系统设置→大屏展示终端」生成令牌 → 写入 $DCIM_HOME/kiosk.env → systemctl restart dcim-kiosk
  4) 观察采集：journalctl -u dcim-edge -f
EOF
else
cat <<EOF
  1) 浏览器打开 http://<设备IP>:3000，admin 登录并立即改密
  2) 「站点网关」注册本机 → code/secret 写入 $DCIM_HOME/edge.json → systemctl restart dcim-edge
  3) 「测点管理」批量导入 CSV（模板见方案 6.4）
  4) HDMI 已指向本机大屏；令牌可在「系统设置→大屏展示终端」轮换
EOF
fi
echo
echo "安装日志：$LOG"
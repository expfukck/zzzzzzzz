#!/bin/bash
# ============================================================
# 超级一键部署脚本 v5.2（Ubuntu/Debian）
#   1. Nginx HTTPS：静态 / 普通反代 / AI 反代（SSE+WS+长超时+大缓冲）
#   2. Apache WebDAV
#   3. DNS 修复
# v5.2：HTTP 自定义端口支持域名 80 反代；保留默认 HTTP/80 和 HTTPS 自动签证/续期。
# 修复菜单吞错、端口误杀、仓库覆盖权限、证书路径及旧版 Nginx HTTP/2 兼容。
# 变更摘要（v4.0 → v5.0）：
#   - map 写入改用 printf，彻底解决空格丢失导致 "invalid number of arguments"
#   - AI 反代模板对齐生产配置：补 proxy_buffer_size/proxy_buffers/proxy_busy_buffers_size
#     + X-Accel-Buffering no，解决 1M 上下文场景 upstream sent too big header
#   - http2 配置改用独立 http2 on; 指令，消除 nginx 1.25.1+ 弃用警告
#   - ACME 验证 location 统一用 ^~ 前缀，确保优先级
#   - map 文件加幂等检测，重复运行不再报 duplicate map
#   - 保留：set -euo pipefail / 端口释放安全化 / certbot deploy-hook / 三大功能模块
# ============================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
trap 'echo -e "\n${RED}脚本被中断，退出${NC}"; exit 1' INT TERM

export DEBIAN_FRONTEND=noninteractive

# -------------------- 工具函数 --------------------
check_port() {
    local listeners
    listeners=$(ss -H -ltnp) || return 1
    awk -v port="$1" '$4 ~ (":" port "$") { found=1 } END { exit !found }' <<< "$listeners"
}

# 只检测占用，不杀进程；避免误杀 SSH、容器和其他业务。
free_port() {
    local port=$1 allowed=${2:-'nginx|apache2'} listeners line process
    listeners=$(ss -H -ltnp) || return 1
    listeners=$(awk -v port="$port" '$4 ~ (":" port "$")' <<< "$listeners")
    [ -z "$listeners" ] && return 0
    while IFS= read -r line; do
        local matched=0
        while IFS= read -r process; do
            [ -z "$process" ] && continue
            matched=1
            if [[ ! "$process" =~ ^($allowed)$ ]]; then
                echo -e "${RED}端口 $port 已由 $process 占用，请更换端口或手动处理；未停止任何进程。${NC}" >&2
                echo "$line" >&2
                return 1
            fi
        done < <(grep -oE '\("[^"]+"' <<< "$line" | cut -d '"' -f2)
        if [ "$matched" -ne 1 ]; then
            echo -e "${RED}无法确认端口 $port 的占用进程，停止部署。${NC}" >&2
            return 1
        fi
    done <<< "$listeners"
    return 0
}

validate_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]
}

validate_domain() {
    local label
    [[ ${#1} -le 253 && "$1" =~ ^[a-zA-Z0-9.-]+$ && "$1" == *.* && "$1" != *. && "$1" != *..* ]] || return 1
    local -a labels
    IFS='.' read -r -a labels <<< "$1"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || return 1
    done
    [[ "${labels[-1]}" =~ ^[a-zA-Z]{2,}$ ]]
}

validate_path() {
    [[ "$1" == /* && "$1" != *//* && "$1" != *\\* && "$1" != *\"* && "$1" != *\'* && "$1" != *';'* && "$1" != *'{'* && "$1" != *'}'* && "$1" != *'$'* && "$1" != *'#'* && "$1" != *'`'* ]] || return 1
    [[ ! "$1" =~ [[:cntrl:]] && "$1" != *'/../'* && "$1" != */.. && "$1" != *'/./'* && "$1" != */. ]] || return 1
    case "${1%/}" in
        ''|/|/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/lib64|/lib64/*|/etc|/etc/*|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/boot|/boot/*|/run|/run/*|/usr|/usr/*|/var|/var/www|/var/lib|/var/log|/var/cache|/var/spool|/var/backups|/var/backups/*|/var/lib/apache2|/var/lib/apache2/*|/var/lib/letsencrypt|/var/lib/letsencrypt/*|/root|/home|/tmp|/var/tmp|/srv|/opt|/mnt|/media) return 1 ;;
    esac
    return 0
}

# 只对已启用的 UFW 添加业务端口，不自动启用防火墙或改动 SSH。
allow_service_port() {
    local status
    if command -v ufw >/dev/null 2>&1; then
        status=$(LC_ALL=C ufw status) || return 1
        if [[ "$status" == *'Status: active'* ]]; then
            ufw allow "$1/tcp"
            return
        fi
    fi
    echo -e "${YELLOW}未启用 UFW；请在云安全组/上游防火墙放行 TCP $1。${NC}"
}

# 新旧 Nginx 的 HTTP/2 语法不同，还需检查编译模块。
nginx_http2_config() {
    local version build
    version=$(nginx -v 2>&1) || return 1
    build=$(nginx -V 2>&1) || return 1
    version=${version#*nginx/}; version=${version%% *}
    if [[ "$build" != *--with-http_v2_module* ]]; then
        printf '    listen 443 ssl;\n    listen [::]:443 ssl;\n'
    elif dpkg --compare-versions "$version" ge 1.25.1; then
        printf '    listen 443 ssl;\n    listen [::]:443 ssl;\n    http2 on;\n'
    else
        printf '    listen 443 ssl http2;\n    listen [::]:443 ssl http2;\n'
    fi
}

get_public_ip() {
    local ip
    ip=$(curl -s --connect-timeout 5 --max-time 10 ifconfig.me 2>/dev/null || true)
    [ -z "$ip" ] && ip=$(curl -s --connect-timeout 5 --max-time 10 ip.sb 2>/dev/null || true)
    [ -z "$ip" ] && ip=$(curl -s --connect-timeout 5 --max-time 10 api.ipify.org 2>/dev/null || true)
    [ -z "$ip" ] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    echo "${ip:-unknown}"
}

apt_ensure() {
    for pkg in "$@"; do
        if [[ "$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)" != 'install ok installed' ]]; then
            apt-get install -y "$pkg"
        fi
    done
}

# 写入全局 map（幂等 + printf 保空格）
ensure_connection_upgrade_map() {
    local MAP_CONF="/etc/nginx/conf.d/connection_upgrade.map.conf"
    mkdir -p /etc/nginx/conf.d
    # 幂等：已存在且内容正确则跳过
    if [ -f "$MAP_CONF" ] && grep -q 'connection_upgrade' "$MAP_CONF" 2>/dev/null; then
        return 0
    fi
    # 用 printf 写入，避免 heredoc 复制时 $http_upgrade 与 $connection_upgrade 之间空格丢失
    printf 'map $http_upgrade $connection_upgrade {\n    default upgrade;\n    '"''"'      keep-alive;\n}\n' > "$MAP_CONF"
    echo -e "${GREEN}✅ map 配置已写入 $MAP_CONF${NC}"
}

# 确保 nginx.conf 的 http 块 include 了 conf.d
ensure_nginx_includes() {
    local NGINX_CONF="/etc/nginx/nginx.conf"
    if ! grep -qE "include\s+/etc/nginx/conf\.d/\*\.conf\s*;" "$NGINX_CONF"; then
        cp "$NGINX_CONF" "${NGINX_CONF}.bak.$(date +%s)"
        sed -i '/^http {/a\    include /etc/nginx/conf.d/*.conf;' "$NGINX_CONF"
        echo -e "${YELLOW}已补充 conf.d include${NC}"
    fi
    if ! grep -qE "include\s+/etc/nginx/sites-enabled/\*\s*;" "$NGINX_CONF"; then
        sed -i '/^http {/a\    include /etc/nginx/sites-enabled/*;' "$NGINX_CONF"
        echo -e "${YELLOW}已补充 sites-enabled include${NC}"
    fi
}

# -------------------- DNS 修复 --------------------
fix_dns() {
    echo -e "${YELLOW}=========== DNS 修复（可选）===========${NC}"
    cat /etc/resolv.conf 2>/dev/null || echo "无法读取 resolv.conf"
    read -rp "是否修复 DNS（阿里云+Google）？(y/n): " dns_fix
    if [[ "$dns_fix" =~ ^[Yy]$ ]]; then
        cp -f /etc/resolv.conf "/etc/resolv.conf.bak.$(date +%s)" 2>/dev/null || true
        if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
            local iface; iface=$(ip route | awk '/default/ {print $5; exit}')
            [ -n "$iface" ] && resolvectl dns "$iface" 223.5.5.5 8.8.8.8 2>/dev/null || true
        fi
        cat > /etc/resolv.conf <<EOF
# 由部署脚本生成 $(date)
nameserver 223.5.5.5
nameserver 223.6.6.6
nameserver 8.8.8.8
nameserver 8.8.4.4
EOF
        echo -e "${GREEN}DNS 已修复${NC}"
    else
        echo -e "${YELLOW}跳过${NC}"
    fi
}

# -------------------- Nginx HTTPS 部署 --------------------
install_nginx_https() {
    echo -e "${GREEN}=========== Nginx HTTPS 部署 v5.0 ===========${NC}"

    read -rp "主域名（如 ai.movemama.cn 或 example.com）: " DOMAIN
    read -rp "邮箱（用于证书提醒）: " EMAIL
    [ -z "$DOMAIN" ] || [ -z "$EMAIL" ] && { echo -e "${RED}域名/邮箱不能为空${NC}"; return 1; }
    validate_domain "$DOMAIN" || { echo -e "${RED}域名格式不正确${NC}"; return 1; }

    local BARE_DOMAIN
    BARE_DOMAIN=$(echo "$DOMAIN" | sed -E 's/^(www\.|\*\.)//')

    local CERT_DOMAINS=() NGINX_SERVER_NAMES=()

    echo -e "${YELLOW}━━━ 泛域名通配符证书 ━━━${NC}"
    echo -e "泛域名证书覆盖 *.${BARE_DOMAIN}，${RED}必须 DNS 验证${NC}。"
    echo -e "如需自动续期，须配置 DNS API hook（阿里云/Cloudflare），否则每次续期都要手动加 TXT。"
    read -rp "是否申请泛域名 *.${BARE_DOMAIN}？(y/n 默认 n): " USE_WILDCARD

    if [[ "$USE_WILDCARD" =~ ^[Yy]$ ]]; then
        CERT_DOMAINS+=("*.${BARE_DOMAIN}" "${BARE_DOMAIN}")
        NGINX_SERVER_NAMES+=("*.${BARE_DOMAIN}" "${BARE_DOMAIN}")
    else
        CERT_DOMAINS+=("$DOMAIN"); NGINX_SERVER_NAMES+=("$DOMAIN")
        if [[ ! "$DOMAIN" =~ ^www\. ]]; then
            read -rp "同时添加 www.${BARE_DOMAIN}？(y/n 默认 y): " ADD_WWW
            [[ ! "$ADD_WWW" =~ ^[Nn]$ ]] && { CERT_DOMAINS+=("www.${BARE_DOMAIN}"); NGINX_SERVER_NAMES+=("www.${BARE_DOMAIN}"); }
        else
            read -rp "同时添加裸域名 ${BARE_DOMAIN}？(y/n 默认 y): " ADD_BARE
            [[ ! "$ADD_BARE" =~ ^[Nn]$ ]] && { CERT_DOMAINS+=("${BARE_DOMAIN}"); NGINX_SERVER_NAMES+=("${BARE_DOMAIN}"); }
        fi
    fi

    echo -e "${YELLOW}━━━ 额外子域名（回车跳过）━━━${NC}"
    while true; do
        read -rp "添加子域名: " EXTRA_SUB
        [ -z "$EXTRA_SUB" ] && break
        [[ ! "$EXTRA_SUB" =~ \. ]] && EXTRA_SUB="${EXTRA_SUB}.${BARE_DOMAIN}"
        validate_domain "$EXTRA_SUB" || { echo -e "${RED}子域名格式不正确${NC}"; return 1; }
        local dup=n
        for d in "${CERT_DOMAINS[@]}"; do [ "$d" == "$EXTRA_SUB" ] && dup=y && break; done
        if [ "$dup" == n ]; then
            CERT_DOMAINS+=("$EXTRA_SUB"); NGINX_SERVER_NAMES+=("$EXTRA_SUB")
            echo -e "${GREEN}✅ 已加 $EXTRA_SUB${NC}"
        else
            echo -e "${YELLOW}⚠  已存在，跳过${NC}"
        fi
    done

    echo -e "${YELLOW}━━━ 证书域名汇总 ━━━${NC}"
    local CERT_LIST=()
    for d in "${CERT_DOMAINS[@]}"; do echo -e "  🔒 $d"; CERT_LIST+=(-d "$d"); done
    read -rp "确认？(y/n 默认 y): " CONFIRM_DOMAINS
    [[ "$CONFIRM_DOMAINS" =~ ^[Nn]$ ]] && { echo -e "${YELLOW}已取消${NC}"; return 0; }

    free_port 80 nginx; free_port 443 nginx

    echo -e "${BLUE}部署模式：${NC}"
    echo "  1) 静态文件托管"
    echo "  2) 普通反向代理"
    echo "  3) AI 反向代理（SSE 流式 + WebSocket + 长超时 + 大缓冲，推荐 LLM 场景）"
    read -rp "请输入 [1/2/3 默认 3]: " MODE
    MODE="${MODE:-3}"

    local DEPLOY_MODE STATIC_PATH BACKEND
    case "$MODE" in
        1)
            DEPLOY_MODE="static"
            read -rp "静态文件绝对路径（如 /var/www/html）: " STATIC_PATH
            validate_path "$STATIC_PATH" || { echo -e "${RED}需安全的绝对路径${NC}"; return 1; }
            STATIC_PATH=$(readlink -m -- "$STATIC_PATH")
            validate_path "$STATIC_PATH" || { echo -e "${RED}目录或符号链接指向系统目录，已拒绝${NC}"; return 1; }
            mkdir -p "$STATIC_PATH"
            chown www-data:www-data "$STATIC_PATH"
            chmod 755 "$STATIC_PATH"
            if [ ! -f "$STATIC_PATH/index.html" ]; then
                cat > "$STATIC_PATH/index.html" <<EOF
<!DOCTYPE html><html><head><meta charset="UTF-8"><title>$BARE_DOMAIN</title></head>
<body><h1>🎉 就绪</h1><p>$BARE_DOMAIN</p></body></html>
EOF
            fi
            ;;
        2|3)
            DEPLOY_MODE=$([ "$MODE" == 3 ] && echo "ai_proxy" || echo "proxy")
            [ "$MODE" == 3 ] && echo -e "${YELLOW}AI 反代：后端建议为 http://127.0.0.1:PORT${NC}"
            read -rp "后端目标地址（如 http://127.0.0.1:3000）: " BACKEND
            [ -z "$BACKEND" ] && { echo -e "${RED}不能为空${NC}"; return 1; }
            [[ ! "$BACKEND" =~ ^https?:// ]] && BACKEND="http://$BACKEND"
            [[ "$BACKEND" =~ ^https?://[^[:space:]\;\{\}\"\'\$\\]+$ ]] || { echo -e "${RED}后端地址含非法字符${NC}"; return 1; }
            ;;
        *) echo -e "${RED}无效选择${NC}"; return 1 ;;
    esac

    echo -e "${BLUE}安装依赖...${NC}"
    apt-get update -qq
    apt_ensure curl wget nginx certbot python3-certbot-nginx ufw
    mkdir -p /var/www/html

    # —— 先确保全局 map 与 include 到位（AI/普通反代都要用 $connection_upgrade）——
    ensure_connection_upgrade_map
    ensure_nginx_includes

    local SERVER_NAME_STR
    SERVER_NAME_STR=$(IFS=' '; echo "${NGINX_SERVER_NAMES[*]}")
    local NGINX_CONF="/etc/nginx/sites-available/$BARE_DOMAIN"

    [ -f "$NGINX_CONF" ] && cp "$NGINX_CONF" "${NGINX_CONF}.bak.$(date +%s)" && echo -e "${YELLOW}已备份旧配置${NC}"

    # —— 生成 HTTP 配置（含 ACME 验证路径，用 ^~ 保证优先级）——
    generate_http_conf() {
        cat > "$NGINX_CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAME_STR;
    server_tokens off;

    # ACME HTTP-01 验证：^~ 前缀优先级最高，不被 location / 抢
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        allow all;
    }
EOF
        if [ "$DEPLOY_MODE" == "static" ]; then
            cat >> "$NGINX_CONF" <<EOF
    root "$STATIC_PATH";
    index index.html index.htm;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
        else
            cat >> "$NGINX_CONF" <<EOF
    location / { return 301 https://\$host\$request_uri; }
}
EOF
        fi
    }
    generate_http_conf

    rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
    ln -sf "$NGINX_CONF" /etc/nginx/sites-enabled/

    nginx -t
    systemctl restart nginx
    systemctl enable nginx

    allow_service_port 80
    allow_service_port 443

    echo -e "${BLUE}申请 SSL 证书...${NC}"
    local CERT_OK=0
    if [[ "$USE_WILDCARD" =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo -e "${YELLOW}泛域名证书需 DNS 验证${NC}"
        echo -e "请到 DNS 后台为 ${GREEN}_acme-challenge.${BARE_DOMAIN}${NC} 添加 TXT 记录"
        echo -e "${RED}注意：手动模式续期时仍需人工干预，建议改用 --manual-auth-hook 接 DNS API${NC}"
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        read -rp "准备好按回车开始: "
        if certbot certonly --manual --preferred-challenges dns \
            --agree-tos --no-eff-email --email "$EMAIL" \
            --cert-name "$BARE_DOMAIN" --keep-until-expiring "${CERT_LIST[@]}"; then
            CERT_OK=1
        fi
    else
        if certbot certonly --webroot -w /var/www/html \
            --agree-tos --no-eff-email --email "$EMAIL" \
            --non-interactive --cert-name "$BARE_DOMAIN" --keep-until-expiring "${CERT_LIST[@]}"; then
            CERT_OK=1
        fi
    fi

    [ "$CERT_OK" -ne 1 ] && { echo -e "${RED}证书申请失败${NC}"; return 1; }
    [ -s "/etc/letsencrypt/live/$BARE_DOMAIN/fullchain.pem" ] && [ -s "/etc/letsencrypt/live/$BARE_DOMAIN/privkey.pem" ] || { echo -e "${RED}证书文件不存在${NC}"; return 1; }
    local HTTP2_LISTEN
    HTTP2_LISTEN=$(nginx_http2_config)

    # —— 生成 HTTPS 配置 ——
    generate_https_conf() {
        local SSL_CONF="/etc/nginx/sites-available/${BARE_DOMAIN}-ssl"

        cat > "$SSL_CONF" <<EOF
server {
$HTTP2_LISTEN
    server_name $SERVER_NAME_STR;
    server_tokens off;

    ssl_certificate     /etc/letsencrypt/live/${BARE_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${BARE_DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    # 安全响应头
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Strict-Transport-Security "max-age=31536000" always;

    client_max_body_size 0;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        allow all;
    }
EOF
        if [ "$DEPLOY_MODE" == "static" ]; then
            cat >> "$SSL_CONF" <<EOF
    root "$STATIC_PATH";
    index index.html index.htm;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
        elif [ "$DEPLOY_MODE" == "proxy" ]; then
            cat >> "$SSL_CONF" <<EOF
    location / {
        proxy_pass $BACKEND;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
}
EOF
        else
            # —— AI 反向代理模板（对齐生产配置：map + 大缓冲 + SSE 透传）——
            cat >> "$SSL_CONF" <<EOF
    location / {
        proxy_pass $BACKEND;

        # 透传客户端信息
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # 超时：AI 推理 / 流式输出必须拉长（10 年 ≈ 永不超时，覆盖 1M 上下文 prefill）
        proxy_connect_timeout 315360000s;
        proxy_send_timeout    315360000s;
        proxy_read_timeout    315360000s;

        # SSE 流式输出：关闭缓冲，否则打字机效果变一次性吐出
        proxy_buffering         off;
        proxy_cache             off;
        proxy_http_version      1.1;

        # 响应头/响应体缓冲：防止大 header 被截断触发 502/500（1M 上下文场景关键）
        proxy_buffer_size       1m;
        proxy_buffers           128 1m;
        proxy_busy_buffers_size 2m;

        # WebSocket + SSE 共存：map 动态判定 Connection 头
        proxy_set_header Upgrade    \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;

        # 通知后端不要再次缓冲（部分框架识别此头）
        proxy_set_header X-Accel-Buffering no;

        # 关闭请求体缓冲，大 JSON / 多模态请求体直接流式转发
        proxy_request_buffering off;
        client_body_buffer_size 0;

        # gzip 会强制缓冲，流式场景必须关
        gzip off;
    }
}
EOF
        fi

        # HTTP -> HTTPS 301（保留 ACME 验证路径）
        cat >> "$SSL_CONF" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAME_STR;
    server_tokens off;
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
        allow all;
    }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
        ln -sf "$SSL_CONF" /etc/nginx/sites-enabled/
        # 移除纯 HTTP 配置软链，避免重复 server_name
        rm -f "/etc/nginx/sites-enabled/$(basename "$NGINX_CONF")"
    }
    generate_https_conf

    nginx -t
    systemctl reload nginx

    # —— 续期后自动 reload nginx 的 deploy hook（幂等）——
    local HOOK_DIR="/etc/letsencrypt/renewal-hooks/deploy"
    mkdir -p "$HOOK_DIR"
    local HOOK_FILE="$HOOK_DIR/nginx-reload.sh"
    if [ ! -f "$HOOK_FILE" ]; then
        cat > "$HOOK_FILE" <<'EOF'
#!/bin/bash
# 证书续期成功后自动 reload nginx
if systemctl reload nginx 2>/dev/null; then
    echo "[certbot-hook] nginx reloaded" >&2
else
    systemctl restart nginx 2>/dev/null || true
fi
EOF
        chmod +x "$HOOK_FILE"
        echo -e "${GREEN}✅ 已创建 certbot deploy-hook${NC}"
    fi

    systemctl enable --now certbot.timer 2>/dev/null || true

    local IP; IP=$(get_public_ip)
    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN} ✅ 部署完成${NC}"
    for d in "${CERT_DOMAINS[@]}"; do echo -e "  🌐 https://$d"; done
    echo -e "服务器IP：$IP"
    case "$DEPLOY_MODE" in
        static)    echo -e "静态目录：$STATIC_PATH" ;;
        proxy)     echo -e "反代目标：$BACKEND" ;;
        ai_proxy)  echo -e "AI 反代目标：$BACKEND（SSE+WS+大缓冲+10年超时）" ;;
    esac
    echo -e "${GREEN}========================================${NC}"
}

# -------------------- WebDAV --------------------
# 仅恢复本次改动的文件/软链，不删除数据目录、证书或用户其他站点。
restore_webdav_config() {
    local backup=$1 status=$2 path name
    [ "$status" -eq 0 ] && return 0
    echo -e "${RED}部署失败，恢复 Apache 配置和原认证文件：$backup${NC}" >&2
    cp -a "$backup/apache2/ports.conf" /etc/apache2/ports.conf
    for name in webdav.passwd sites-available/webdav.conf sites-enabled/webdav.conf \
        mods-enabled/dav.load mods-enabled/dav_fs.load mods-enabled/dav_fs.conf \
        mods-enabled/auth_basic.load mods-enabled/authn_file.load mods-enabled/authz_user.load \
        mods-enabled/alias.load mods-enabled/alias.conf mods-enabled/headers.load \
        mods-enabled/proxy.load mods-enabled/proxy.conf mods-enabled/proxy_http.load \
        mods-enabled/ssl.load mods-enabled/ssl.conf mods-enabled/socache_shmcb.load \
        mods-enabled/setenvif.load mods-enabled/setenvif.conf mods-enabled/mime.load mods-enabled/mime.conf; do
        path="/etc/apache2/$name"
        if [ -e "$backup/apache2/$name" ] || [ -L "$backup/apache2/$name" ]; then
            cp -a --remove-destination "$backup/apache2/$name" "$path"
        elif [[ "$path" == /etc/apache2/webdav.passwd || "$path" == /etc/apache2/sites-available/webdav.conf || "$path" == /etc/apache2/sites-enabled/webdav.conf || "$path" == /etc/apache2/mods-enabled/* ]]; then
            rm -f -- "$path"
        fi
    done
    if [ -f "$backup/apache-was-active" ]; then
        if apache2ctl configtest; then
            systemctl restart apache2 || echo -e "${RED}自动恢复服务失败，请检查 $backup。${NC}" >&2
        fi
    else
        systemctl stop apache2 || true
    fi
    return 0
}

ensure_apache_listen() {
    if ! grep -qE "^[[:space:]]*Listen[[:space:]]+([^[:space:]]+:)?${1}([[:space:]]|$)" /etc/apache2/ports.conf; then
        printf '\nListen %s\n' "$1" >> /etc/apache2/ports.conf
    fi
}

# 同一仓库的兼容入口必须共用认证文件和持久锁数据库。
write_webdav_vhost() {
    local domain=$1 port=$2 root=$3 conf=$4 cert=${5:-} compat=${6:-} address="*:$2"
    if [ -n "$compat" ] && [ "$compat" != "$port" ]; then address+=" *:$compat"; fi
    cat > "$conf" <<EOF
<VirtualHost $address>
    ServerName $domain
    DocumentRoot "$root"
    # 保留外部 Host 的端口语义，确保反代后的 Destination/If 和目录链接一致。
    UseCanonicalName Off
    UseCanonicalPhysicalPort Off
    EnableSendfile Off
    EnableMMAP Off
    DavLockDB /var/lib/apache2/webdav/DAVLock
    LimitRequestBody 0
    Timeout 600
    Alias /.well-known/acme-challenge/ /var/lib/letsencrypt/.well-known/acme-challenge/
    <Directory "/var/lib/letsencrypt/.well-known/acme-challenge">
        Options None
        AllowOverride None
        Dav Off
        Require all granted
    </Directory>
    <Directory "$root">
        Dav On
        AuthType Basic
        AuthName "WebDAV"
        AuthUserFile /etc/apache2/webdav.passwd
        Require valid-user
        Options Indexes
        DirectoryIndex disabled
        AllowOverride None
        AllowOverrideList None
        Header always set X-Content-Type-Options "nosniff"
        <FilesMatch "(?i:\\.(php[0-9]*|phtml|phar|cgi|pl|py|sh|shtml))$">
            SetHandler default-handler
        </FilesMatch>
    </Directory>
    ErrorLog \${APACHE_LOG_DIR}/webdav_error.log
    CustomLog \${APACHE_LOG_DIR}/webdav_access.log combined
EOF
    if [ -n "$cert" ]; then
        cat >> "$conf" <<EOF
    SSLEngine on
    SSLProtocol -all +TLSv1.2 +TLSv1.3
    SSLCertificateFile /etc/letsencrypt/live/$cert/fullchain.pem
    SSLCertificateKeyFile /etc/letsencrypt/live/$cert/privkey.pem
EOF
    fi
    printf '</VirtualHost>\n' >> "$conf"
    if [ -n "$cert" ]; then
        local target="https://$domain"
        [ "$port" == 443 ] || target+=":$port"
        cat >> "$conf" <<EOF
<VirtualHost *:80>
    ServerName $domain
    DocumentRoot /var/lib/letsencrypt
    <Directory "/var/lib/letsencrypt">
        Options None
        AllowOverride None
        Dav Off
        Require all granted
    </Directory>
    RedirectMatch 308 "^/(?!\\.well-known/acme-challenge/)(.*)$" "$target/\$1"
</VirtualHost>
EOF
    fi
}

# HTTP 非标准端口可增加域名 80 反代；内部转发，不向浏览器发送跳转。
write_webdav_http_proxy() {
    local domain=$1 backend_port=$2 conf=$3
    validate_domain "$domain" && validate_port "$backend_port" || return 1
    [[ "$backend_port" != 80 && "$backend_port" != 443 ]] || return 1
    cat >> "$conf" <<EOF
<VirtualHost *:80>
    ServerName $domain
    ProxyRequests Off
    ProxyPreserveHost On
    ProxyTimeout 600
    LimitRequestBody 0
    # ACME 文件由前端直接提供，不交给需要登录的 DAV 仓库。
    ProxyPass "/.well-known/acme-challenge/" "!"
    Alias /.well-known/acme-challenge/ /var/lib/letsencrypt/.well-known/acme-challenge/
    <Directory "/var/lib/letsencrypt/.well-known/acme-challenge">
        Options None
        AllowOverride None
        Dav Off
        Require all granted
    </Directory>
    ProxyPass "/" "http://127.0.0.1:$backend_port/" nocanon connectiontimeout=10 timeout=600
    ProxyPassReverse "/" "http://127.0.0.1:$backend_port/"
    ErrorLog \${APACHE_LOG_DIR}/webdav_proxy_error.log
    CustomLog \${APACHE_LOG_DIR}/webdav_proxy_access.log combined
</VirtualHost>
EOF
}

# 首次签发只提供 ACME 文件，不能因签发失败意外留下明文 DAV 仓库。
write_webdav_acme_vhost() {
    cat > "$2" <<EOF
<VirtualHost *:80>
    ServerName $1
    DocumentRoot /var/lib/letsencrypt
    <Directory "/var/lib/letsencrypt">
        Options None
        AllowOverride None
        Dav Off
        Require all denied
    </Directory>
    <Directory "/var/lib/letsencrypt/.well-known/acme-challenge">
        Options None
        AllowOverride None
        Dav Off
        Require all granted
    </Directory>
</VirtualHost>
EOF
}

# 密码写入仅 root 可读的临时 curl 配置，不放在命令行参数中。
webdav_selftest() (
    set -e
    local port=$1 domain=$2 user=$3 pass=$4 scheme=${5:-http} tmp auth url
    tmp=$(mktemp -d /tmp/webdav-test.XXXXXXXX)
    chmod 700 "$tmp"
    auth="$user:$pass"; auth=${auth//\\/\\\\}; auth=${auth//\"/\\\"}
    printf 'user = "%s"\n' "$auth" > "$tmp/auth"
    chmod 600 "$tmp/auth"
    local -a client=(curl --noproxy '*' --config "$tmp/auth" --resolve "$domain:$port:127.0.0.1" --connect-timeout 10 --max-time 30 --fail --silent --show-error)
    url="$scheme://$domain:$port/webdav-test-${tmp##*.}.txt"
    trap '"${client[@]}" -X DELETE "$url" -o /dev/null 2>/dev/null || true; if [[ "$tmp" == /tmp/webdav-test.* ]]; then rm -rf -- "$tmp"; fi' EXIT
    "${client[@]}" -X PROPFIND -H 'Depth: 0' "$scheme://$domain:$port/" -o "$tmp/list.xml"
    grep -q 'multistatus' "$tmp/list.xml"
    printf 'WebDAV 安装自检 %s\n' "${tmp##*.}" > "$tmp/payload"
    "${client[@]}" -T "$tmp/payload" "$url" -o /dev/null
    "${client[@]}" "$url" -o "$tmp/download"
    cmp "$tmp/payload" "$tmp/download"
    "${client[@]}" -X DELETE "$url" -o /dev/null
    echo -e "${GREEN}✅ PROPFIND / PUT / GET / DELETE 自检通过${NC}"
)

install_webdav() {
    echo -e "${GREEN}=========== Apache WebDAV v5.2 ===========${NC}"
    local WEBDAV_DOMAIN="www1.movemama.cn" WEBDAV_USER="movemama" WEBDAV_ROOT="/var/www/webdav"
    local WEBDAV_PASS='' WEBDAV_SCHEME=http WEBDAV_PORT i c email='' keep=n generated=n domain_proxy=n
    local WEBDAV_CONF=/etc/apache2/sites-available/webdav.conf old_port='' backup
    read -rp "域名 [$WEBDAV_DOMAIN]: " i; [ -z "$i" ] || WEBDAV_DOMAIN="$i"
    validate_domain "$WEBDAV_DOMAIN" || { echo -e "${RED}域名格式不正确（不要填写协议或端口）${NC}"; return 1; }
    read -rp "协议 [1=HTTP（默认） / 2=HTTPS 自动证书+续期]: " i
    case "${i,,}" in
        ''|1|http) WEBDAV_SCHEME=http; WEBDAV_PORT=80 ;;
        2|https) WEBDAV_SCHEME=https; WEBDAV_PORT=443 ;;
        *) echo -e "${RED}无效协议选择${NC}"; return 1 ;;
    esac
    read -rp "服务端口 [$WEBDAV_PORT]: " i; [ -z "$i" ] || WEBDAV_PORT="$i"
    validate_port "$WEBDAV_PORT" || { echo -e "${RED}端口非法${NC}"; return 1; }
    if [[ "$WEBDAV_SCHEME:$WEBDAV_PORT" == https:80 || "$WEBDAV_SCHEME:$WEBDAV_PORT" == http:443 ]]; then
        echo -e "${RED}80 用于 HTTP/证书验证，443 用于 HTTPS，请勿交叉使用${NC}"; return 1
    fi
    if [ "$WEBDAV_SCHEME" == http ] && [ "$WEBDAV_PORT" != 80 ]; then
        read -rp "启用域名 80 → 本机 $WEBDAV_PORT 反代（网址不带端口）？[Y/n]: " i
        [[ "$i" =~ ^[Nn]$ ]] || domain_proxy=y
    fi
    read -rp "用户名 [$WEBDAV_USER]: " i; [ -z "$i" ] || WEBDAV_USER="$i"
    [[ "$WEBDAV_USER" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}$ ]] || { echo -e "${RED}用户名只能包含字母、数字、下划线、点或横线${NC}"; return 1; }
    if [ -f /etc/apache2/webdav.passwd ] && grep -q "^${WEBDAV_USER//./\\.}:" /etc/apache2/webdav.passwd; then
        read -rp "保留此用户的原密码？[Y/n]: " i
        [[ "$i" =~ ^[Nn]$ ]] || keep=y
    fi
    if [ "$keep" == y ]; then
        read -rs -p "输入原密码以验证并完成读写自检（不会修改密码）: " WEBDAV_PASS; echo
        printf '%s\n' "$WEBDAV_PASS" | htpasswd -vi /etc/apache2/webdav.passwd "$WEBDAV_USER" || return 1
    else
        read -rs -p "密码（回车随机生成，输入不回显）: " WEBDAV_PASS; echo
        if [ -z "$WEBDAV_PASS" ]; then WEBDAV_PASS=$(head -c 24 /dev/urandom | base64); generated=y; fi
        [[ ! "$WEBDAV_PASS" =~ [[:cntrl:]] ]] || { echo -e "${RED}密码不能包含控制字符${NC}"; return 1; }
    fi
    read -rp "存储目录 [$WEBDAV_ROOT]: " i; [ -z "$i" ] || WEBDAV_ROOT="$i"
    validate_path "$WEBDAV_ROOT" || { echo -e "${RED}请使用非系统目录的安全绝对路径${NC}"; return 1; }
    WEBDAV_ROOT=$(readlink -m -- "$WEBDAV_ROOT")
    validate_path "$WEBDAV_ROOT" || { echo -e "${RED}目录或符号链接指向系统目录，已拒绝${NC}"; return 1; }
    if [ "$WEBDAV_SCHEME" == https ]; then
        read -rp "证书通知邮箱（可留空）: " email
        echo -e "${YELLOW}需要域名 A/AAAA 正确指向本机，公网 TCP 80 及 $WEBDAV_PORT 可达；将同意 Let's Encrypt 条款并自动续期。${NC}"
    else
        echo -e "${YELLOW}警告：HTTP + Basic 认证不加密密码和文件，部分客户端会拒绝；有此问题请选择 HTTPS。${NC}"
    fi
    echo "域名:$WEBDAV_DOMAIN 协议:$WEBDAV_SCHEME 端口:$WEBDAV_PORT 用户:$WEBDAV_USER 目录:$WEBDAV_ROOT"
    if [ "$domain_proxy" == y ]; then echo "域名入口：http://$WEBDAV_DOMAIN/ → http://127.0.0.1:$WEBDAV_PORT/（内部反代）"; fi
    read -rp "确认安装？[y/N]: " c
    [[ "$c" =~ ^[Yy]$ ]] || return 0
    free_port "$WEBDAV_PORT" apache2
    if [ "$WEBDAV_SCHEME" == https ] || [ "$domain_proxy" == y ]; then free_port 80 apache2; fi

    apt-get update -qq
    apt_ensure apache2 apache2-utils curl ca-certificates
    if [ "$WEBDAV_SCHEME" == https ]; then apt_ensure certbot; fi
    # 即使选择其他端口，也不能忽略 Apache 原有 Listen 与其他服务的冲突。
    local listen_port
    while IFS= read -r listen_port; do free_port "$listen_port" apache2; done < <(
        awk '/^[[:space:]]*Listen[[:space:]]/ { p=$2; sub(/^.*:/,"",p); if (p ~ /^[0-9]+$/) print p }' /etc/apache2/ports.conf | sort -u
    )
    backup="/var/backups/all-in-one/$(date +%Y%m%dT%H%M%S)-$$"
    install -d -m 700 "$backup"
    cp -a /etc/apache2 "$backup/apache2"
    if systemctl is-active --quiet apache2; then touch "$backup/apache-was-active"; fi
    trap "status=\$?; trap - EXIT; restore_webdav_config $(printf '%q' "$backup") \"\$status\"; exit \"\$status\"" EXIT
    echo "配置备份：$backup"
    a2enmod dav dav_fs auth_basic authn_file authz_user alias headers
    if [ "$domain_proxy" == y ]; then a2enmod proxy proxy_http; fi
    if [ "$WEBDAV_SCHEME" == https ]; then a2enmod ssl; fi
    if [ -f "$WEBDAV_CONF" ]; then old_port=$(sed -nE 's/^<VirtualHost.*\*:([0-9]+).*/\1/p' "$WEBDAV_CONF" | head -n 1); fi
    install -d -o www-data -g www-data -m 750 "$WEBDAV_ROOT" /var/lib/apache2/webdav
    install -d -m 755 /var/lib/letsencrypt/.well-known/acme-challenge
    runuser -u www-data -- test -r "$WEBDAV_ROOT"
    runuser -u www-data -- test -w "$WEBDAV_ROOT"
    runuser -u www-data -- test -x "$WEBDAV_ROOT"
    if [ "$keep" != y ]; then
        local create=()
        [ -f /etc/apache2/webdav.passwd ] || create=(-c)
        printf '%s\n' "$WEBDAV_PASS" | htpasswd -iB "${create[@]}" /etc/apache2/webdav.passwd "$WEBDAV_USER"
    fi
    chmod 640 /etc/apache2/webdav.passwd
    chown root:www-data /etc/apache2/webdav.passwd
    ensure_apache_listen "$WEBDAV_PORT"
    allow_service_port "$WEBDAV_PORT"
    if [ "$WEBDAV_SCHEME" == https ]; then
        ensure_apache_listen 80
        allow_service_port 80
        # 首次签发前只公开 ACME；不提前暴露 HTTP 仓库或引用缺失证书。
        write_webdav_acme_vhost "$WEBDAV_DOMAIN" "$WEBDAV_CONF"
    else
        write_webdav_vhost "$WEBDAV_DOMAIN" "$WEBDAV_PORT" "$WEBDAV_ROOT" "$WEBDAV_CONF"
        if [ "$domain_proxy" == y ]; then
            ensure_apache_listen 80
            allow_service_port 80
            write_webdav_http_proxy "$WEBDAV_DOMAIN" "$WEBDAV_PORT" "$WEBDAV_CONF"
        fi
    fi
    a2ensite webdav.conf
    apache2ctl configtest
    systemctl restart apache2

    if [ "$WEBDAV_SCHEME" == https ]; then
        local cert_name="webdav-$WEBDAV_DOMAIN" cert_email=()
        if [ -n "$email" ]; then cert_email=(--email "$email"); else cert_email=(--register-unsafely-without-email); fi
        certbot certonly --webroot -w /var/lib/letsencrypt --cert-name "$cert_name" \
            -d "$WEBDAV_DOMAIN" --agree-tos --non-interactive --keep-until-expiring "${cert_email[@]}"
        [ -s "/etc/letsencrypt/live/$cert_name/fullchain.pem" ] && [ -s "/etc/letsencrypt/live/$cert_name/privkey.pem" ] || return 1
        write_webdav_vhost "$WEBDAV_DOMAIN" "$WEBDAV_PORT" "$WEBDAV_ROOT" "$WEBDAV_CONF" "$cert_name"
        local hook=/etc/letsencrypt/renewal-hooks/deploy/webdav-apache-reload.sh
        install -d -m 755 "${hook%/*}"
        cat > "$hook" <<'EOF'
#!/bin/bash
set -e
if systemctl is-active --quiet apache2; then
    apache2ctl configtest
    systemctl reload apache2
fi
EOF
        chmod 755 "$hook"
        systemctl enable --now certbot.timer
        systemctl is-active --quiet certbot.timer
    fi
    # 迁移旧的专用端口时，仅删除不再被任何站点引用的旧 Listen；不动共享 80/443。
    if [ -n "$old_port" ] && [ "$old_port" != "$WEBDAV_PORT" ] && [ "$old_port" != 80 ] && [ "$old_port" != 443 ]; then
        if ! grep -qE "<VirtualHost[^>]*:${old_port}([[:space:]>]|$)" /etc/apache2/sites-enabled/*.conf; then
            sed -i -E "/^[[:space:]]*Listen[[:space:]]+${old_port}([[:space:]]|$)/d" /etc/apache2/ports.conf
        fi
    fi
    apache2ctl configtest
    systemctl restart apache2
    systemctl enable apache2
    systemctl is-active --quiet apache2
    webdav_selftest "$WEBDAV_PORT" "$WEBDAV_DOMAIN" "$WEBDAV_USER" "$WEBDAV_PASS" "$WEBDAV_SCHEME"
    if [ "$domain_proxy" == y ]; then webdav_selftest 80 "$WEBDAV_DOMAIN" "$WEBDAV_USER" "$WEBDAV_PASS" http; fi
    if [ "$WEBDAV_SCHEME" == https ]; then
        certbot renew --cert-name "webdav-$WEBDAV_DOMAIN" --dry-run --run-deploy-hooks
        echo -e "${GREEN}✅ HTTPS 证书链验证、自动续期演练及部署钩子通过${NC}"
    fi
    local url="$WEBDAV_SCHEME://$WEBDAV_DOMAIN"
    if [[ "$WEBDAV_SCHEME:$WEBDAV_PORT" != http:80 && "$WEBDAV_SCHEME:$WEBDAV_PORT" != https:443 ]]; then url+=":$WEBDAV_PORT"; fi
    echo -e "${GREEN}✅ WebDAV 安装与读写验证完成${NC}"
    if [ "$domain_proxy" == y ]; then
        echo "域名访问：http://$WEBDAV_DOMAIN/（80 → 本机 $WEBDAV_PORT 反代）"
        echo "后端兼容入口：$url/"
    else
        echo "访问：$url/"
    fi
    echo "用户名：$WEBDAV_USER"
    if [ "$generated" == y ]; then echo "随机密码（仅显示此次，请妥善保存）：$WEBDAV_PASS"; else echo "密码：使用你输入的密码（未改动其他用户）"; fi
    unset WEBDAV_PASS
    trap - EXIT
    echo "配置备份：$backup"
    echo -e "${YELLOW}这是 WebDAV 文件服务，不是网页管理后台；浏览器登录后只显示文件列表。${NC}"
}

# -------------------- 主菜单 --------------------
# 子 shell 在非条件上下文启用 errexit，失败会立刻停止该操作，再返回菜单。
run_menu_action() {
    local status
    set +e
    (
        set -Ee
        trap 'status=$?; echo -e "${RED}操作失败（第 $LINENO 行，退出码 $status），未报告成功。${NC}" >&2; exit "$status"' ERR
        "$@"
    )
    status=$?
    set -e
    if [ "$status" -ne 0 ]; then echo -e "${RED}本次操作失败，请检查上方错误；已生成的配置备份可用于恢复。${NC}" >&2; fi
    return 0
}

main_menu() {
    while true; do
        echo -e "${YELLOW}========================================${NC}"
        echo -e "${GREEN}       超级一键部署脚本 v5.2${NC}"
        echo -e "${YELLOW}========================================${NC}"
        echo "1) Nginx + HTTPS（静态 / 普通反代 / AI 反代）"
        echo "2) Apache WebDAV"
        echo "3) 修复 DNS"
        echo "4) 退出"
        read -rp "选择: " choice
        case "$choice" in
            1) run_menu_action install_nginx_https ;;
            2) run_menu_action install_webdav ;;
            3) run_menu_action fix_dns ;;
            4) echo -e "${GREEN}再见${NC}"; exit 0 ;;
            *) echo -e "${RED}无效${NC}" ;;
        esac
        echo ""
        read -rp "回车返回菜单..."
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    [ "$EUID" -eq 0 ] || { echo -e "${RED}请使用 sudo 或以 root 执行${NC}"; exit 1; }
    main_menu
fi

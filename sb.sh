#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# echolunet/sing-box - 极简 sing-box 管理与中转命令行工具 (sb)
# Repo: https://github.com/echolunet/sing-box
# ==============================================================================

SB_BIN="/usr/local/bin/sing-box"
SB_CTL="/usr/local/bin/sb"
BASE_DIR="/etc/sing-box"
MAIN_CONF="${BASE_DIR}/config.json"
CONF_DIR="${BASE_DIR}/conf"
META_DIR="${BASE_DIR}/meta"
CERT_DIR="${BASE_DIR}/certs"
SERVICE_FILE="/etc/systemd/system/sing-box.service"
REPO_RAW="https://raw.githubusercontent.com/echolunet/sing-box/main"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
PLAIN='\033[0m'

info() { echo -e "${CYAN}[INFO]${PLAIN} $*"; }
ok()   { echo -e "${GREEN}[OK]${PLAIN} $*"; }
warn() { echo -e "${YELLOW}[WARN]${PLAIN} $*"; }
err()  { echo -e "${RED}[ERROR]${PLAIN} $*" >&2; return 1; }

require_root() {
    [[ $EUID -eq 0 ]] || { echo -e "${RED}[ERROR]${PLAIN} 请使用 root 权限运行 sb" >&2; exit 1; }
}

ensure_dirs() {
    mkdir -p "$CONF_DIR" "$META_DIR" "$CERT_DIR"
    chmod 700 "$META_DIR" "$CERT_DIR"
}

check_core() {
    [[ -x "$SB_BIN" ]] || { echo -e "${RED}[ERROR]${PLAIN} 未找到 ${SB_BIN}，请先运行 install.sh 安装" >&2; exit 1; }
    [[ -f "$MAIN_CONF" ]] || { echo -e "${RED}[ERROR]${PLAIN} 未找到基础配置 ${MAIN_CONF}" >&2; exit 1; }
}

# ------------------------------------------------------------------------------
# 通用工具函数
# ------------------------------------------------------------------------------

CACHED_IP=""
get_public_ip() {
    if [[ -n "$CACHED_IP" ]]; then
        echo "$CACHED_IP"
        return 0
    fi
    local ip=""
    for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ip.sb"; do
        ip=$(curl -4fsS --max-time 4 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            CACHED_IP="$ip"
            echo "$ip"
            return 0
        fi
    done
    ip=$(curl -6fsS --max-time 4 "https://api64.ipify.org" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ -n "$ip" ]]; then
        CACHED_IP="$ip"
        echo "$ip"
        return 0
    fi
    echo ""
}

format_host_for_uri() {
    local host="$1"
    if [[ "$host" == *:* && "$host" != \[*\] ]]; then
        echo "[${host}]"
    else
        echo "$host"
    fi
}

is_valid_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

is_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        if ss -tuln 2>/dev/null | awk '{print $5}' | grep -qE "(^|:)${port}$"; then
            return 0
        fi
    fi
    if grep -qE "\"listen_port\"[[:space:]]*:[[:space:]]*${port}([^0-9]|$)" "${CONF_DIR}"/*.json 2>/dev/null; then
        return 0
    fi
    return 1
}

gen_random_port() {
    local p i
    for ((i = 0; i < 40; i++)); do
        if command -v shuf >/dev/null 2>&1; then
            p=$(shuf -i 20000-59999 -n 1)
        else
            p=$(( (RANDOM % 40000) + 20000 ))
        fi
        if ! is_port_in_use "$p"; then
            echo "$p"
            return 0
        fi
    done
    echo 30001
}

check_sing_box_min_version() {
    local req_major="$1" req_minor="$2"
    local ver major minor
    ver=$("$SB_BIN" version 2>/dev/null | sed -nE 's/.*version[[:space:]]+([0-9]+\.[0-9]+).*/\1/p' | head -n1 || true)
    [[ "$ver" =~ ^([0-9]+)\.([0-9]+)$ ]] || return 0
    major="${BASH_REMATCH[1]}"
    minor="${BASH_REMATCH[2]}"
    if (( major < req_major || (major == req_major && minor < req_minor) )); then
        return 1
    fi
    return 0
}

CERT_CRT_PATH=""
CERT_KEY_PATH=""
ensure_self_signed_cert() {
    local sni="${1:-bing.com}"
    local safe_sni
    safe_sni=$(printf '%s' "$sni" | tr -cd 'A-Za-z0-9._-')
    [[ -n "$safe_sni" ]] || safe_sni="selfsigned"

    CERT_CRT_PATH="${CERT_DIR}/${safe_sni}.crt"
    CERT_KEY_PATH="${CERT_DIR}/${safe_sni}.key"

    if [[ ! -f "$CERT_CRT_PATH" || ! -f "$CERT_KEY_PATH" ]]; then
        info "生成自签 ECDSA 证书 (CN=${sni}) ..."
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -keyout "$CERT_KEY_PATH" -out "$CERT_CRT_PATH" -days 3650 \
            -subj "/CN=${sni}" -addext "subjectAltName=DNS:${sni}" >/dev/null 2>&1 \
        || openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -keyout "$CERT_KEY_PATH" -out "$CERT_CRT_PATH" -days 3650 \
            -subj "/CN=${sni}" >/dev/null 2>&1
        chmod 600 "$CERT_KEY_PATH"
    fi
}

open_firewall_port() {
    local port="$1"
    local proto="${2:-tcp}" # tcp | udp | both

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        if [[ "$proto" == "both" ]]; then
            ufw allow "${port}/tcp" >/dev/null 2>&1 || true
            ufw allow "${port}/udp" >/dev/null 2>&1 || true
        else
            ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
        fi
        info "已在 UFW 防火墙放行 ${port} (${proto})"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        if [[ "$proto" == "both" ]]; then
            firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
            firewall-cmd --permanent --add-port="${port}/udp" >/dev/null 2>&1 || true
        else
            firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 || true
        fi
        firewall-cmd --reload >/dev/null 2>&1 || true
        info "已在 firewalld 放行 ${port} (${proto})"
    fi
}

validate_and_reload() {
    if ! "$SB_BIN" check -c "$MAIN_CONF" -C "$CONF_DIR"; then
        return 1
    fi
    systemctl restart sing-box
    sleep 0.8
    if ! systemctl is-active --quiet sing-box; then
        warn "sing-box 启动失败，最近日志如下："
        journalctl -u sing-box -n 15 --no-pager || true
        return 1
    fi
    return 0
}

reset_meta_vars() {
    TYPE="" TAG="" PORT="" UUID="" PUBLIC_KEY="" SHORT_ID="" SNI=""
    PASSWORD="" METHOD="" WS_PATH="" TARGET_HOST="" TARGET_PORT="" NETWORK="" RELAY_URL=""
}

load_meta() {
    local meta_file="$1"
    reset_meta_vars
    # shellcheck disable=SC1090
    source "$meta_file"
}

write_kv() {
    printf '%s=%q\n' "$1" "$2"
}

trim_str() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s//$'\n'/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

PARSED_SCHEME=""
PARSED_HOST=""
PARSED_PORT=""
PARSED_NET=""

parse_uri_target() {
    local url
    url=$(trim_str "$1")
    PARSED_SCHEME="" PARSED_HOST="" PARSED_PORT="" PARSED_NET=""

    [[ "$url" == *://* ]] || return 1
    local scheme="${url%%://*}"
    scheme=$(printf '%s' "$scheme" | tr '[:upper:]' '[:lower:]')
    PARSED_SCHEME="$scheme"

    case "$scheme" in
        hysteria2|hy2|tuic) PARSED_NET="udp" ;;
        ss|shadowsocks)     PARSED_NET="both" ;;
        *)                  PARSED_NET="tcp" ;;
    esac

    if [[ "$scheme" == "vmess" ]]; then
        local payload decoded
        payload="${url#vmess://}"
        decoded=$(printf '%s' "$payload" | base64 -d 2>/dev/null || true)
        [[ -n "$decoded" && "$decoded" == \{* ]] || return 1
        PARSED_HOST=$(printf '%s\n' "$decoded" | sed -nE 's/.*"add"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n1)
        PARSED_PORT=$(printf '%s\n' "$decoded" | sed -nE 's/.*"port"[[:space:]]*:[[:space:]]*"?([0-9]+)"?.*/\1/p' | head -n1)
        [[ -n "$PARSED_HOST" ]] && is_valid_port "$PARSED_PORT" || return 1
        return 0
    fi

    local base after_at host_part rest
    base="${url%%#*}"
    [[ "$base" == *@* ]] || return 1
    after_at="${base#*@}"

    if [[ "$after_at" == \[* ]]; then
        [[ "$after_at" == *\]* ]] || return 1
        PARSED_HOST="${after_at#\[}"
        PARSED_HOST="${PARSED_HOST%%\]*}"
        rest="${after_at#*\]}"
        if [[ "$rest" == :* ]]; then
            rest="${rest#:}"
            PARSED_PORT="${rest%%[!0-9]*}"
        fi
    else
        host_part="${after_at%%[/?]*}"
        if [[ "$host_part" == *:* ]]; then
            PARSED_HOST="${host_part%%:*}"
            PARSED_PORT="${host_part##*:}"
        else
            PARSED_HOST="$host_part"
        fi
    fi

    if [[ -z "$PARSED_PORT" ]]; then
        case "$scheme" in
            vless|anytls|hysteria2|hy2|tuic|trojan) PARSED_PORT="443" ;;
        esac
    fi

    [[ -n "$PARSED_HOST" ]] && is_valid_port "$PARSED_PORT" || return 1
    return 0
}

rewrite_uri_for_relay() {
    local orig_url relay_host relay_port node_name
    orig_url=$(trim_str "$1")
    relay_host=$(trim_str "$2")
    relay_port=$(trim_str "$3")
    node_name=$(trim_str "$4")

    [[ "$orig_url" == *://* ]] || return 1
    [[ -n "$relay_host" && -n "$relay_port" ]] || return 1

    if [[ "$orig_url" == vmess://* ]]; then
        local payload decoded updated encoded
        payload="${orig_url#vmess://}"
        decoded=$(printf '%s' "$payload" | base64 -d 2>/dev/null || true)
        if [[ -n "$decoded" && "$decoded" == \{* ]]; then
            updated=$(printf '%s\n' "$decoded" \
                | sed -E "s|\"add\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"add\":\"${relay_host}\"|g" \
                | sed -E "s|\"port\"[[:space:]]*:[[:space:]]*\"?[0-9]+\"?|\"port\":\"${relay_port}\"|g" \
                | sed -E "s|\"ps\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"ps\":\"${node_name}\"|g")
            [[ -n "$updated" && "$updated" == \{* ]] || return 1
            encoded=$(printf '%s' "$updated" | base64 | tr -d '\r\n')
            [[ -n "$encoded" ]] || return 1
            printf 'vmess://%s\n' "$encoded"
            return 0
        fi
        return 1
    fi

    local host_fmt base prefix after_at host_part rest
    host_fmt=$(format_host_for_uri "$relay_host")
    base="${orig_url%%#*}"
    [[ "$base" == *://* && "$base" == *@* ]] || return 1

    prefix="${base%%@*}"
    after_at="${base#*@}"
    [[ -n "$prefix" && -n "$after_at" ]] || return 1

    if [[ "$after_at" == \[* ]]; then
        [[ "$after_at" == *\]* ]] || return 1
        rest="${after_at#*\]}"
        if [[ "$rest" == :* ]]; then
            rest="${rest#:}"
            rest="${rest#"${rest%%[!0-9]*}"}"
        fi
    else
        host_part="${after_at%%[/?]*}"
        rest="${after_at#"$host_part"}"
    fi

    printf '%s@%s:%s%s#%s\n' "$prefix" "$host_fmt" "$relay_port" "$rest" "$node_name"
}

build_node_url() {
    local meta_file="$1"
    local server_ip="${2:-}"
    load_meta "$meta_file"

    if [[ "$TYPE" == "relay" ]]; then
        [[ -n "$RELAY_URL" ]] && echo "$RELAY_URL"
        return 0
    fi

    [[ -n "$server_ip" ]] || server_ip=$(get_public_ip)
    local raw_host="${server_ip:-YOUR_SERVER_IP}"
    local host_fmt
    host_fmt=$(format_host_for_uri "$raw_host")

    case "$TYPE" in
        reality)
            printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#%s\n' \
                "$UUID" "$host_fmt" "$PORT" "$SNI" "$PUBLIC_KEY" "$SHORT_ID" "$TAG"
            ;;
        anytls)
            printf 'anytls://%s@%s:%s/?sni=%s&insecure=1#%s\n' \
                "$PASSWORD" "$host_fmt" "$PORT" "$SNI" "$TAG"
            ;;
        hy2)
            printf 'hysteria2://%s@%s:%s?sni=%s&insecure=1#%s\n' \
                "$PASSWORD" "$host_fmt" "$PORT" "$SNI" "$TAG"
            ;;
        tuic)
            printf 'tuic://%s:%s@%s:%s?congestion_control=bbr&alpn=h3&sni=%s&udp_relay_mode=native&allow_insecure=1#%s\n' \
                "$UUID" "$PASSWORD" "$host_fmt" "$PORT" "$SNI" "$TAG"
            ;;
        trojan)
            printf 'trojan://%s@%s:%s?security=tls&sni=%s&allowInsecure=1&type=tcp#%s\n' \
                "$PASSWORD" "$host_fmt" "$PORT" "$SNI" "$TAG"
            ;;
        ss)
            local userinfo
            userinfo=$(printf '%s:%s' "$METHOD" "$PASSWORD" | base64 | tr -d '\r\n')
            printf 'ss://%s@%s:%s#%s\n' "$userinfo" "$host_fmt" "$PORT" "$TAG"
            ;;
        vmess)
            local vmess_json vmess_b64
            vmess_json=$(printf '{"v":"2","ps":"%s","add":"%s","port":"%s","id":"%s","aid":"0","scy":"auto","net":"ws","type":"none","host":"","path":"%s","tls":""}' \
                "$TAG" "$raw_host" "$PORT" "$UUID" "${WS_PATH:-/ws}")
            vmess_b64=$(printf '%s' "$vmess_json" | base64 | tr -d '\r\n')
            printf 'vmess://%s\n' "$vmess_b64"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# 添加代理节点
# ------------------------------------------------------------------------------

cmd_add_reality() {
    check_core
    ensure_dirs

    local auto_mode=0
    local port="" sni=""

    if [[ "${1:-}" == "--auto" ]]; then
        auto_mode=1
        port=$(gen_random_port)
        sni="${2:-www.apple.com}"
    else
        port="${1:-}"
        sni="${2:-}"
    fi

    if [[ "$auto_mode" -eq 0 && -z "$port" ]]; then
        local default_port
        default_port=$(gen_random_port)
        read -rp "监听端口 [默认随机: ${default_port}]: " port
        port=${port:-$default_port}
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }
    if is_port_in_use "$port"; then
        err "端口 ${port} 已被占用，请更换端口"
        return 1
    fi

    if [[ "$auto_mode" -eq 0 && -z "$sni" ]]; then
        echo "常用伪装域名参考: www.apple.com / www.microsoft.com / itunes.apple.com / addons.mozilla.org"
        read -rp "SNI 伪装域名 [默认: www.apple.com]: " sni
        sni=${sni:-www.apple.com}
    fi
    sni=${sni:-www.apple.com}

    local tag="reality-${port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"

    local uuid keypair priv_key pub_key short_id
    uuid=$("$SB_BIN" generate uuid)
    keypair=$("$SB_BIN" generate reality-keypair)
    priv_key=$(printf '%s\n' "$keypair" | awk '/PrivateKey/ {print $2}')
    pub_key=$(printf '%s\n' "$keypair" | awk '/PublicKey/ {print $2}')
    short_id=$("$SB_BIN" generate rand --hex 8)

    [[ -n "$priv_key" && -n "$pub_key" ]] || { err "生成 Reality 密钥对失败"; return 1; }

    cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "vless",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${port},
      "users": [
        {
          "uuid": "${uuid}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${sni}",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "${sni}",
            "server_port": 443
          },
          "private_key": "${priv_key}",
          "short_id": [
            "${short_id}"
          ]
        }
      }
    }
  ]
}
EOF

    {
        write_kv TYPE "reality"
        write_kv TAG "$tag"
        write_kv PORT "$port"
        write_kv UUID "$uuid"
        write_kv PUBLIC_KEY "$pub_key"
        write_kv SHORT_ID "$short_id"
        write_kv SNI "$sni"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$port" "tcp"
    ok "VLESS + REALITY 节点创建成功 (${tag}, 端口: ${port}/tcp)"
    echo ""
    echo -e "${GREEN}分享链接 (可直接导入客户端):${PLAIN}"
    build_node_url "$meta_file"
}

cmd_add_anytls() {
    check_core
    ensure_dirs

    if ! check_sing_box_min_version 1 12; then
        err "AnyTLS 需要 sing-box >= 1.12.0，请先运行 'sb update' 更新核心"
        return 1
    fi

    local port="${1:-}"
    local sni="${2:-}"

    if [[ -z "$port" ]]; then
        local default_port
        default_port=$(gen_random_port)
        read -rp "AnyTLS 监听端口 (TCP) [默认随机: ${default_port}]: " port
        port=${port:-$default_port}
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }
    if is_port_in_use "$port"; then
        err "端口 ${port} 已被占用，请更换端口"
        return 1
    fi

    if [[ -z "$sni" && -z "${1:-}" ]]; then
        read -rp "自签证书 SNI 伪装域名 [默认: bing.com]: " sni
    fi
    sni=${sni:-bing.com}

    ensure_self_signed_cert "$sni"

    local tag="anytls-${port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"
    local password
    password=$("$SB_BIN" generate rand --hex 16)

    cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "anytls",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${port},
      "users": [
        {
          "name": "${tag}",
          "password": "${password}"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${sni}",
        "certificate_path": "${CERT_CRT_PATH}",
        "key_path": "${CERT_KEY_PATH}"
      }
    }
  ]
}
EOF

    {
        write_kv TYPE "anytls"
        write_kv TAG "$tag"
        write_kv PORT "$port"
        write_kv PASSWORD "$password"
        write_kv SNI "$sni"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$port" "tcp"
    ok "AnyTLS 节点创建成功 (${tag}, 端口: ${port}/tcp)"
    echo ""
    echo -e "${GREEN}分享链接 (可直接导入客户端):${PLAIN}"
    build_node_url "$meta_file"
}

cmd_add_hy2() {
    check_core
    ensure_dirs

    local port="${1:-}"
    local sni="${2:-}"

    if [[ -z "$port" ]]; then
        local default_port
        default_port=$(gen_random_port)
        read -rp "Hysteria2 监听端口 (UDP) [默认随机: ${default_port}]: " port
        port=${port:-$default_port}
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }
    if is_port_in_use "$port"; then
        err "端口 ${port} 已被占用，请更换端口"
        return 1
    fi

    if [[ -z "$sni" && -z "${1:-}" ]]; then
        read -rp "自签证书 SNI 伪装域名 [默认: bing.com]: " sni
    fi
    sni=${sni:-bing.com}

    ensure_self_signed_cert "$sni"

    local tag="hy2-${port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"
    local password
    password=$("$SB_BIN" generate rand --hex 16)

    cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${port},
      "users": [
        {
          "password": "${password}"
        }
      ],
      "tls": {
        "enabled": true,
        "certificate_path": "${CERT_CRT_PATH}",
        "key_path": "${CERT_KEY_PATH}"
      }
    }
  ]
}
EOF

    {
        write_kv TYPE "hy2"
        write_kv TAG "$tag"
        write_kv PORT "$port"
        write_kv PASSWORD "$password"
        write_kv SNI "$sni"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$port" "udp"
    ok "Hysteria2 节点创建成功 (${tag}, 端口: ${port}/udp)"
    echo ""
    echo -e "${GREEN}分享链接 (可直接导入客户端):${PLAIN}"
    build_node_url "$meta_file"
}

cmd_add_tuic() {
    check_core
    ensure_dirs

    local port="${1:-}"
    local sni="${2:-}"

    if [[ -z "$port" ]]; then
        local default_port
        default_port=$(gen_random_port)
        read -rp "TUIC v5 监听端口 (UDP) [默认随机: ${default_port}]: " port
        port=${port:-$default_port}
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }
    if is_port_in_use "$port"; then
        err "端口 ${port} 已被占用，请更换端口"
        return 1
    fi

    if [[ -z "$sni" && -z "${1:-}" ]]; then
        read -rp "自签证书 SNI 伪装域名 [默认: bing.com]: " sni
    fi
    sni=${sni:-bing.com}

    ensure_self_signed_cert "$sni"

    local tag="tuic-${port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"
    local uuid password
    uuid=$("$SB_BIN" generate uuid)
    password=$("$SB_BIN" generate rand --hex 16)

    cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "tuic",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${port},
      "users": [
        {
          "name": "${tag}",
          "uuid": "${uuid}",
          "password": "${password}"
        }
      ],
      "congestion_control": "bbr",
      "auth_timeout": "3s",
      "zero_rtt_handshake": false,
      "heartbeat": "10s",
      "tls": {
        "enabled": true,
        "alpn": [
          "h3"
        ],
        "certificate_path": "${CERT_CRT_PATH}",
        "key_path": "${CERT_KEY_PATH}"
      }
    }
  ]
}
EOF

    {
        write_kv TYPE "tuic"
        write_kv TAG "$tag"
        write_kv PORT "$port"
        write_kv UUID "$uuid"
        write_kv PASSWORD "$password"
        write_kv SNI "$sni"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$port" "udp"
    ok "TUIC v5 节点创建成功 (${tag}, 端口: ${port}/udp)"
    echo ""
    echo -e "${GREEN}分享链接 (可直接导入客户端):${PLAIN}"
    build_node_url "$meta_file"
}

cmd_add_trojan() {
    check_core
    ensure_dirs

    local port="${1:-}"
    local sni="${2:-}"

    if [[ -z "$port" ]]; then
        local default_port
        default_port=$(gen_random_port)
        read -rp "Trojan 监听端口 (TCP) [默认随机: ${default_port}]: " port
        port=${port:-$default_port}
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }
    if is_port_in_use "$port"; then
        err "端口 ${port} 已被占用，请更换端口"
        return 1
    fi

    if [[ -z "$sni" && -z "${1:-}" ]]; then
        read -rp "自签证书 SNI 伪装域名 [默认: bing.com]: " sni
    fi
    sni=${sni:-bing.com}

    ensure_self_signed_cert "$sni"

    local tag="trojan-${port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"
    local password
    password=$("$SB_BIN" generate rand --hex 16)

    cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "trojan",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${port},
      "users": [
        {
          "name": "${tag}",
          "password": "${password}"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${sni}",
        "certificate_path": "${CERT_CRT_PATH}",
        "key_path": "${CERT_KEY_PATH}"
      }
    }
  ]
}
EOF

    {
        write_kv TYPE "trojan"
        write_kv TAG "$tag"
        write_kv PORT "$port"
        write_kv PASSWORD "$password"
        write_kv SNI "$sni"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$port" "tcp"
    ok "Trojan 节点创建成功 (${tag}, 端口: ${port}/tcp)"
    echo ""
    echo -e "${GREEN}分享链接 (可直接导入客户端):${PLAIN}"
    build_node_url "$meta_file"
}

cmd_add_vmess() {
    check_core
    ensure_dirs

    local port="${1:-}"
    local ws_path="${2:-}"

    if [[ -z "$port" ]]; then
        local default_port
        default_port=$(gen_random_port)
        read -rp "VMess + WS 监听端口 (TCP) [默认随机: ${default_port}]: " port
        port=${port:-$default_port}
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }
    if is_port_in_use "$port"; then
        err "端口 ${port} 已被占用，请更换端口"
        return 1
    fi

    if [[ -z "$ws_path" && -z "${1:-}" ]]; then
        read -rp "WebSocket 路径 [默认: /ws]: " ws_path
    fi
    ws_path=${ws_path:-/ws}
    [[ "$ws_path" == /* ]] || ws_path="/${ws_path}"

    local tag="vmess-${port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"
    local uuid
    uuid=$("$SB_BIN" generate uuid)

    cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "vmess",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${port},
      "users": [
        {
          "name": "${tag}",
          "uuid": "${uuid}",
          "alterId": 0
        }
      ],
      "transport": {
        "type": "ws",
        "path": "${ws_path}"
      }
    }
  ]
}
EOF

    {
        write_kv TYPE "vmess"
        write_kv TAG "$tag"
        write_kv PORT "$port"
        write_kv UUID "$uuid"
        write_kv WS_PATH "$ws_path"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$port" "tcp"
    ok "VMess + WS 节点创建成功 (${tag}, 端口: ${port}/tcp, 路径: ${ws_path})"
    echo ""
    echo -e "${GREEN}分享链接 (可直接导入客户端):${PLAIN}"
    build_node_url "$meta_file"
}

cmd_add_ss() {
    check_core
    ensure_dirs

    local port="${1:-}"
    if [[ -z "$port" ]]; then
        local default_port
        default_port=$(gen_random_port)
        read -rp "Shadowsocks-2022 监听端口 [默认随机: ${default_port}]: " port
        port=${port:-$default_port}
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }
    if is_port_in_use "$port"; then
        err "端口 ${port} 已被占用，请更换端口"
        return 1
    fi

    local tag="ss-${port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"
    local method="2022-blake3-aes-128-gcm"
    local password
    password=$("$SB_BIN" generate rand --base64 16)

    cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "shadowsocks",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${port},
      "method": "${method}",
      "password": "${password}"
    }
  ]
}
EOF

    {
        write_kv TYPE "ss"
        write_kv TAG "$tag"
        write_kv PORT "$port"
        write_kv METHOD "$method"
        write_kv PASSWORD "$password"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$port" "both"
    ok "Shadowsocks-2022 节点创建成功 (${tag}, 端口: ${port}/tcp+udp)"
    echo ""
    echo -e "${GREEN}分享链接 (可直接导入客户端):${PLAIN}"
    build_node_url "$meta_file"
}

# ------------------------------------------------------------------------------
# 添加中转转发 (核心优化功能)
# ------------------------------------------------------------------------------

cmd_add_relay() {
    check_core
    ensure_dirs

    local local_port="" target_host="" target_port="" net_mode=""
    local orig_url="" node_name="" my_host=""

    # 模式 1: 命令行直接传落地机链接 -> sb relay <落地机链接> [本机端口] [节点名称]
    if [[ "${1:-}" == *://* ]]; then
        orig_url=$(trim_str "$1")
        local_port="${2:-}"
        node_name="${3:-}"
        if ! parse_uri_target "$orig_url"; then
            err "链接格式无法解析，请提供完整分享链接 (vless:// / anytls:// / hysteria2:// 等)"
            return 1
        fi
        target_host="$PARSED_HOST"
        target_port="$PARSED_PORT"
        net_mode="$PARSED_NET"
        [[ -n "$local_port" ]] || local_port=$(gen_random_port)
        node_name="${node_name:-Relay-${local_port}}"
        info "已自动识别落地机: ${PARSED_SCHEME} -> ${target_host}:${target_port} (${net_mode})"

    # 模式 2: 命令行手动参数 -> sb relay <本机端口> <落地机IP> <落地机端口> [tcp|udp|both]
    elif [[ -n "${1:-}" && -n "${2:-}" && -n "${3:-}" ]]; then
        local_port="$1"
        target_host="$2"
        target_port="$3"
        net_mode="${4:-tcp}"

    # 模式 3: 交互模式 (优先粘贴落地机链接，自动识别并生成单节点链接)
    else
        echo -e "\n${BOLD}=== 添加中转转发 (粘贴落地链接自动识别并生成节点) ===${PLAIN}"
        read -rp "粘贴落地机分享链接 (直接回车改为手动填 IP/端口): " orig_url
        orig_url=$(trim_str "$orig_url")

        if [[ -n "$orig_url" ]]; then
            if ! parse_uri_target "$orig_url"; then
                err "链接格式无法解析，请粘贴以 vless:// / anytls:// / hysteria2:// / tuic:// / trojan:// / ss:// / vmess:// 开头的完整链接"
                return 1
            fi
            target_host="$PARSED_HOST"
            target_port="$PARSED_PORT"
            net_mode="$PARSED_NET"
            info "已自动识别: ${PARSED_SCHEME} -> ${target_host}:${target_port} (${net_mode})"

            local default_port
            default_port=$(gen_random_port)
            read -rp "本机中转监听端口 [默认随机: ${default_port}]: " local_port
            local_port=${local_port:-$default_port}

            read -rp "给这个中转节点起个名字 [默认: Relay-${local_port}]: " node_name
            node_name=${node_name:-Relay-${local_port}}
        else
            local default_port
            default_port=$(gen_random_port)
            read -rp "本机中转监听端口 [默认随机: ${default_port}]: " local_port
            local_port=${local_port:-$default_port}

            read -rp "落地机 IP 或域名: " target_host
            read -rp "落地机节点端口: " target_port

            echo "转发协议类型:"
            echo "  1) 仅 TCP (VLESS+Reality / AnyTLS / Trojan / VMess)"
            echo "  2) 仅 UDP (Hysteria2 / TUIC)"
            echo "  3) TCP + UDP (Shadowsocks)"
            read -rp "请选择 [默认 1]: " net_choice
            case "${net_choice:-1}" in
                2) net_mode="udp" ;;
                3) net_mode="both" ;;
                *) net_mode="tcp" ;;
            esac
        fi
    fi

    is_valid_port "$local_port" || { err "无效本机端口: ${local_port}"; return 1; }
    [[ -n "$target_host" ]] || { err "落地机地址不能为空"; return 1; }
    is_valid_port "$target_port" || { err "无效落地机端口: ${target_port}"; return 1; }

    case "$net_mode" in
        tcp|udp|both) ;;
        *) err "协议类型仅支持 tcp / udp / both"; return 1 ;;
    esac

    if is_port_in_use "$local_port"; then
        err "本机端口 ${local_port} 已被占用，请更换端口"
        return 1
    fi

    local relay_url=""
    if [[ -n "$orig_url" ]]; then
        my_host=$(get_public_ip)
        if [[ -z "$my_host" ]]; then
            read -rp "未自动检测到公网 IP，请输入本机对外 IP 或域名: " my_host
        fi
        if [[ -n "$my_host" ]]; then
            relay_url=$(rewrite_uri_for_relay "$orig_url" "$my_host" "$local_port" "${node_name:-Relay-${local_port}}" || true)
        fi
    fi

    local tag="relay-${local_port}"
    local conf_file="${CONF_DIR}/${tag}.json"
    local meta_file="${META_DIR}/${tag}.env"

    if [[ "$net_mode" == "both" ]]; then
        cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "direct",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${local_port},
      "override_address": "${target_host}",
      "override_port": ${target_port}
    }
  ]
}
EOF
    else
        cat > "$conf_file" << EOF
{
  "inbounds": [
    {
      "type": "direct",
      "tag": "${tag}",
      "listen": "::",
      "listen_port": ${local_port},
      "network": "${net_mode}",
      "override_address": "${target_host}",
      "override_port": ${target_port}
    }
  ]
}
EOF
    fi

    {
        write_kv TYPE "relay"
        write_kv TAG "$tag"
        write_kv PORT "$local_port"
        write_kv TARGET_HOST "$target_host"
        write_kv TARGET_PORT "$target_port"
        write_kv NETWORK "$net_mode"
        write_kv RELAY_URL "$relay_url"
    } > "$meta_file"
    chmod 600 "$meta_file"

    if ! validate_and_reload; then
        rm -f "$conf_file" "$meta_file"
        err "配置校验或重启失败，已自动回滚"
        return 1
    fi

    open_firewall_port "$local_port" "$net_mode"
    ok "中转规则已生效: 本机 :${local_port} (${net_mode}) ---> ${target_host}:${target_port}"

    if [[ -n "$relay_url" && "$relay_url" == *://* ]]; then
        echo ""
        echo -e "${GREEN}中转单节点链接 (可直接导入客户端，随时用 sb url 查看):${PLAIN}"
        echo "$relay_url"
    else
        info "提示: 如需事后绑定或改写链接，可运行 'sb link'"
    fi
}

cmd_link() {
    ensure_dirs
    echo -e "\n${BOLD}=== 落地机链接 -> 中转单节点链接转换器 ===${PLAIN}"

    local auto_ip my_host relay_port orig_url node_name
    auto_ip=$(get_public_ip)
    read -rp "中转机对外公网 IP 或域名 [默认: ${auto_ip}]: " my_host
    my_host=${my_host:-$auto_ip}
    [[ -n "$my_host" ]] || { err "中转机地址不能为空"; return 1; }

    read -rp "中转监听端口: " relay_port
    is_valid_port "$relay_port" || { err "无效端口号: ${relay_port}"; return 1; }

    read -rp "粘贴落地机分享链接 (vless:// / anytls:// / hysteria2:// / tuic:// / trojan:// / ss:// / vmess://): " orig_url
    [[ -n "$orig_url" ]] || { err "链接不能为空"; return 1; }

    read -rp "新节点名称 [默认: Relay-${relay_port}]: " node_name
    node_name=${node_name:-Relay-${relay_port}}

    local new_url=""
    if ! new_url=$(rewrite_uri_for_relay "$orig_url" "$my_host" "$relay_port" "$node_name") || [[ "$new_url" != *://* ]]; then
        err "链接格式无法解析，请确认粘贴了以 vless:// / anytls:// / hysteria2:// / tuic:// / trojan:// / ss:// / vmess:// 开头的完整分享链接"
        return 1
    fi

    local meta_file="${META_DIR}/relay-${relay_port}.env"
    if [[ -f "$meta_file" ]]; then
        load_meta "$meta_file"
        {
            write_kv TYPE "$TYPE"
            write_kv TAG "$TAG"
            write_kv PORT "$PORT"
            write_kv TARGET_HOST "$TARGET_HOST"
            write_kv TARGET_PORT "$TARGET_PORT"
            write_kv NETWORK "$NETWORK"
            write_kv RELAY_URL "$new_url"
        } > "$meta_file"
        chmod 600 "$meta_file"
        info "已同步保存到 relay-${relay_port}，后续可直接通过 'sb url' 查看"
    fi

    echo ""
    echo -e "${GREEN}转换后的中转单节点链接:${PLAIN}"
    echo "$new_url"
}

# ------------------------------------------------------------------------------
# 查看与删除
# ------------------------------------------------------------------------------

cmd_list() {
    ensure_dirs
    local has_node=0 has_relay=0 f

    echo -e "\n${BOLD}▶ 代理节点 (Nodes):${PLAIN}"
    printf "  %-18s %-10s %-10s %s\n" "TAG" "协议" "端口" "详情"
    printf "  %-18s %-10s %-10s %s\n" "------------------" "----------" "----------" "------------------------------"
    for f in "${META_DIR}"/*.env; do
        [[ -e "$f" ]] || continue
        load_meta "$f"
        [[ "$TYPE" == "relay" ]] && continue
        has_node=1
        local detail=""
        case "$TYPE" in
            reality) detail="SNI=${SNI} (TCP/Vision)" ;;
            anytls)  detail="SNI=${SNI} (TCP/自签)" ;;
            hy2)     detail="SNI=${SNI} (UDP/自签)" ;;
            tuic)    detail="SNI=${SNI} (UDP/BBR)" ;;
            trojan)  detail="SNI=${SNI} (TCP/自签)" ;;
            ss)      detail="${METHOD} (TCP+UDP)" ;;
            vmess)   detail="WS=${WS_PATH:-/ws} (TCP)" ;;
        esac
        printf "  %-18s %-10s %-10s %s\n" "$TAG" "$TYPE" "$PORT" "$detail"
    done
    [[ $has_node -eq 0 ]] && echo -e "  ${DIM}(暂无代理节点，可运行 sb add reality 添加)${PLAIN}"

    echo -e "\n${BOLD}▶ 中转转发 (Relays):${PLAIN}"
    printf "  %-18s %-10s %-10s %s\n" "TAG" "协议" "监听端口" "转发目标"
    printf "  %-18s %-10s %-10s %s\n" "------------------" "----------" "----------" "------------------------------"
    for f in "${META_DIR}"/*.env; do
        [[ -e "$f" ]] || continue
        load_meta "$f"
        [[ "$TYPE" != "relay" ]] && continue
        has_relay=1
        printf "  %-18s %-10s %-10s %s:%s\n" "$TAG" "${NETWORK:-tcp}" "$PORT" "$TARGET_HOST" "$TARGET_PORT"
    done
    [[ $has_relay -eq 0 ]] && echo -e "  ${DIM}(暂无中转规则，可运行 sb relay 添加)${PLAIN}"
    echo ""
}

cmd_url() {
    ensure_dirs
    local filter="${1:-}"
    local ip f found=0
    ip=$(get_public_ip)

    echo ""
    for f in "${META_DIR}"/*.env; do
        [[ -e "$f" ]] || continue
        load_meta "$f"
        if [[ -n "$filter" && "$TAG" != "$filter" ]]; then
            continue
        fi
        local link
        link=$(build_node_url "$f" "$ip")
        if [[ -n "$link" ]]; then
            found=1
            echo -e "${CYAN}[${TAG}]${PLAIN} (${TYPE}, 端口 ${PORT})"
            echo "$link"
            echo ""
        elif [[ "$TYPE" == "relay" ]]; then
            found=1
            echo -e "${YELLOW}[${TAG}]${PLAIN} (中转: :${PORT} -> ${TARGET_HOST}:${TARGET_PORT})"
            echo -e "  ${DIM}尚未绑定落地链接，可运行 'sb link' 补绑单节点链接${PLAIN}"
            echo ""
        fi
    done

    if [[ $found -eq 0 ]]; then
        warn "未找到可显示的节点或中转链接"
    fi
}

cmd_info() {
    ensure_dirs
    local filter="${1:-}"
    local ip f found=0
    ip=$(get_public_ip)

    echo ""
    for f in "${META_DIR}"/*.env; do
        [[ -e "$f" ]] || continue
        load_meta "$f"
        if [[ -n "$filter" && "$TAG" != "$filter" ]]; then
            continue
        fi
        found=1
        echo -e "${BOLD}======== ${TAG} ========${PLAIN}"
        echo "  类型      : ${TYPE}"
        echo "  监听端口  : ${PORT}"
        if [[ "$TYPE" == "relay" ]]; then
            echo "  转发协议  : ${NETWORK}"
            echo "  目标地址  : ${TARGET_HOST}:${TARGET_PORT}"
            [[ -n "$RELAY_URL" ]] && echo "  单节点链接: ${RELAY_URL}"
        else
            echo "  本机 IP   : ${ip:-未检测到}"
            [[ -n "$UUID" ]]       && echo "  UUID      : ${UUID}"
            [[ -n "$PUBLIC_KEY" ]] && echo "  PublicKey : ${PUBLIC_KEY}"
            [[ -n "$SHORT_ID" ]]   && echo "  ShortID   : ${SHORT_ID}"
            [[ -n "$SNI" ]]        && echo "  SNI       : ${SNI}"
            [[ -n "$METHOD" ]]     && echo "  加密方式  : ${METHOD}"
            [[ -n "$PASSWORD" ]]   && echo "  密码      : ${PASSWORD}"
            [[ -n "$WS_PATH" ]]    && echo "  WS 路径   : ${WS_PATH}"
            echo "  分享链接  : $(build_node_url "$f" "$ip")"
        fi
        echo ""
    done
    if [[ $found -eq 0 ]]; then
        warn "未找到匹配的配置"
    fi
}

cmd_del() {
    check_core
    ensure_dirs

    local target="${1:-}"
    if [[ -z "$target" ]]; then
        local items=() f idx=1
        echo -e "\n${BOLD}请选择要删除的节点或中转:${PLAIN}"
        for f in "${META_DIR}"/*.env; do
            [[ -e "$f" ]] || continue
            load_meta "$f"
            items+=("$TAG")
            if [[ "$TYPE" == "relay" ]]; then
                echo "  ${idx}) ${TAG}  [中转 :${PORT} -> ${TARGET_HOST}:${TARGET_PORT}]"
            else
                echo "  ${idx}) ${TAG}  [${TYPE} :${PORT}]"
            fi
            ((idx++))
        done
        if [[ ${#items[@]} -eq 0 ]]; then
            warn "当前没有任何可删除的配置"
            return 0
        fi
        read -rp "输入编号 (回车取消): " choice
        [[ -n "$choice" ]] || return 0
        [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#items[@]} )) || { err "编号无效"; return 1; }
        target="${items[$((choice - 1))]}"
    fi

    local conf_file="${CONF_DIR}/${target}.json"
    local meta_file="${META_DIR}/${target}.env"
    if [[ ! -f "$conf_file" && ! -f "$meta_file" ]]; then
        err "未找到配置: ${target}"
        return 1
    fi

    local del_port=""
    if [[ -f "$meta_file" ]]; then
        load_meta "$meta_file"
        del_port="${PORT:-}"
    fi

    rm -f "$conf_file" "$meta_file"
    if is_valid_port "$del_port"; then
        close_firewall_port "$del_port"
        if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
            firewall-cmd --reload >/dev/null 2>&1 || true
        fi
    fi

    if validate_and_reload; then
        ok "已删除 ${target} 并重载 sing-box"
    else
        warn "已删除文件，但重载 sing-box 时出现异常，请运行 sb log 排查"
    fi
}

# ------------------------------------------------------------------------------
# 系统优化、安全与维护
# ------------------------------------------------------------------------------

cmd_bbr() {
    local cc qdisc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")

    if [[ "$cc" == "bbr" && "$qdisc" == "fq" ]]; then
        ok "TCP BBR 已处于开启状态 (congestion_control=${cc}, default_qdisc=${qdisc})"
        return 0
    fi

    cat > /etc/sysctl.d/99-sing-box-bbr.conf << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/99-sing-box-bbr.conf
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    if [[ "$cc" == "bbr" ]]; then
        ok "TCP BBR 开启成功！"
    else
        err "开启 BBR 失败，当前内核可能不支持 BBR (kernel: $(uname -r))"
    fi
}

cmd_whitelist() {
    command -v ufw >/dev/null 2>&1 || { err "未安装 ufw，请先执行 apt install -y ufw"; return 1; }

    local port="${1:-}"
    shift || true
    local ips=("$@")

    if [[ -z "$port" ]]; then
        echo -e "\n${BOLD}=== 落地机端口白名单 (只允许指定中转机 IP 访问) ===${PLAIN}"
        read -rp "需要保护的本机节点端口: " port
    fi
    is_valid_port "$port" || { err "无效端口号: ${port}"; return 1; }

    if [[ ${#ips[@]} -eq 0 ]]; then
        local ip_line
        read -rp "允许访问的中转机 IP (多个用空格分隔, 如 203.0.113.10): " ip_line
        # shellcheck disable=SC2206
        ips=($ip_line)
    fi
    [[ ${#ips[@]} -gt 0 ]] || { err "至少输入一个允许的 IP"; return 1; }

    local ssh_port
    ssh_port=$(grep -iE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | tail -n1 || true)
    ssh_port=${ssh_port:-22}

    info "确保 SSH 端口 (${ssh_port}/tcp) 已放行，避免断连 ..."
    ufw allow "${ssh_port}/tcp" >/dev/null

    # 先清理该端口已有的全局放行规则，再添加指定 IP 白名单
    ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
    ufw delete allow "${port}/udp" >/dev/null 2>&1 || true
    ufw delete allow "${port}" >/dev/null 2>&1 || true

    local ip
    for ip in "${ips[@]}"; do
        ufw allow from "$ip" to any port "$port" >/dev/null
        ok "已放行来源 ${ip} ---> 端口 ${port}"
    done

    if ! ufw status 2>/dev/null | grep -q "Status: active"; then
        warn "UFW 当前尚未启用。确认 SSH 端口 (${ssh_port}) 正确后，可执行 'ufw --force enable' 开启防火墙。"
    else
        ok "白名单规则已立即生效！(其他公网 IP 无法直连端口 ${port})"
    fi
}

cmd_update() {
    echo "1) 更新 sing-box 核心与 sb 脚本 (保留全部配置)"
    echo "2) 仅更新 sb 管理脚本"
    read -rp "请选择 [默认 1]: " c
    local ts
    ts=$(date +%s)
    case "${c:-1}" in
        2)
            curl -fsSL --max-time 30 "${REPO_RAW}/sb.sh?${ts}" -o "${SB_CTL}.tmp" || { err "下载失败"; return 1; }
            install -m 755 "${SB_CTL}.tmp" "$SB_CTL"
            rm -f "${SB_CTL}.tmp"
            ok "sb 脚本已更新到最新版本"
            ;;
        *)
            bash <(curl -fsSL "${REPO_RAW}/install.sh?${ts}") --no-default
            ;;
    esac
}

close_firewall_port() {
    local port="$1"
    [[ -n "$port" ]] || return 0

    local ssh_port
    ssh_port=$(grep -iE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | tail -n1 || true)
    ssh_port=${ssh_port:-22}
    [[ "$port" != "$ssh_port" ]] || return 0

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
        ufw delete allow "${port}/udp" >/dev/null 2>&1 || true
        ufw delete allow "${port}" >/dev/null 2>&1 || true
        # 同时清理该端口可能配置的来源 IP 白名单规则
        local rule_nums num
        rule_nums=$(ufw status numbered 2>/dev/null | awk -v p="$port" '$0 ~ (" " p "(/| |$)") {gsub(/[\[\]]/, "", $1); print $1}' | sort -rn || true)
        for num in $rule_nums; do
            ufw --force delete "$num" >/dev/null 2>&1 || true
        done
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --remove-port="${port}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --permanent --remove-port="${port}/udp" >/dev/null 2>&1 || true
    fi
}

cmd_uninstall() {
    echo ""
    warn "即将彻底卸载 sing-box，并删除以下全部相关数据："
    echo "  - sing-box 核心程序与 sb 管理命令 (${SB_BIN}, ${SB_CTL})"
    echo "  - 全部节点/中转配置、元数据与自签证书 (${BASE_DIR})"
    echo "  - systemd 服务文件与运行日志 (${SERVICE_FILE})"
    echo "  - BBR 内核配置文件 (/etc/sysctl.d/99-sing-box-bbr.conf)"
    echo "  - 本脚本创建的节点/中转防火墙放行规则 (不影响 SSH)"
    echo ""
    read -rp "确认彻底卸载请输入 y 或 yes [回车取消]: " confirm
    case "$confirm" in
        y|Y|yes|YES) ;;
        *) info "已取消卸载"; return 0 ;;
    esac

    # 1. 清理本脚本开放过的节点/中转端口防火墙规则
    local f cleaned_fw=0
    if [[ -d "$META_DIR" ]]; then
        for f in "${META_DIR}"/*.env; do
            [[ -e "$f" ]] || continue
            load_meta "$f"
            if is_valid_port "${PORT:-}"; then
                close_firewall_port "$PORT"
                cleaned_fw=1
            fi
        done
        if [[ "$cleaned_fw" -eq 1 ]] && command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
            firewall-cmd --reload >/dev/null 2>&1 || true
        fi
    fi

    # 2. 停止并移除 systemd 服务
    systemctl stop sing-box 2>/dev/null || true
    systemctl disable sing-box 2>/dev/null || true
    rm -rf "$SERVICE_FILE" /etc/systemd/system/sing-box.service.d
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed 2>/dev/null || true

    # 3. 删除 BBR 配置
    if [[ -f /etc/sysctl.d/99-sing-box-bbr.conf ]]; then
        rm -f /etc/sysctl.d/99-sing-box-bbr.conf
        sysctl --system >/dev/null 2>&1 || true
    fi

    # 4. 删除核心、脚本、配置、元数据、证书及残留日志/临时文件
    rm -rf "$BASE_DIR" "$SB_BIN" "$SB_CTL" /var/log/sing-box /tmp/sing-box*
    hash -r 2>/dev/null || true

    ok "sing-box 及全部相关数据已彻底清除"
}

cmd_help() {
    cat << 'EOF'
用法: sb [command] [args...]

常用命令:
  sb                                       打开交互式管理菜单
  sb list                                  查看所有节点和中转规则
  sb url [tag]                             查看分享链接 (含中转单节点链接)
  sb info [tag]                            查看详细配置参数

添加节点:
  sb add reality [port] [sni]              添加 VLESS + REALITY (Vision) 节点
  sb add anytls [port] [sni]               添加 AnyTLS 节点 (sing-box 1.12+, 自签证书)
  sb add hy2 [port] [sni]                  添加 Hysteria2 节点 (UDP, 自签证书)
  sb add tuic [port] [sni]                 添加 TUIC v5 节点 (UDP/BBR, 自签证书)
  sb add trojan [port] [sni]               添加 Trojan 节点 (TCP/TLS, 自签证书)
  sb add ss [port]                         添加 Shadowsocks-2022 节点 (TCP+UDP)
  sb add vmess [port] [path]               添加 VMess + WebSocket 节点 (TCP/CDN 友好)

中转转发:
  sb relay <url> [port] [name]             粘贴落地链接一键建中转并自动生成单节点链接
  sb relay <port> <target_ip> <target_port> [tcp|udp|both]
                                           手动指定参数添加四层端口中转
  sb link                                  事后补绑或改写中转单节点链接

安全与运维:
  sb del [tag]                             删除节点或中转并清理端口规则
  sb bbr                                   一键开启 TCP BBR
  sb whitelist [port] [ip...]              落地机端口白名单 (UFW)
  sb start | stop | restart | status       服务启停与状态
  sb log | check                           查看实时日志 / 校验配置
  sb update | uninstall                    更新 / 彻底卸载
EOF
}

# ------------------------------------------------------------------------------
# 交互式菜单
# ------------------------------------------------------------------------------

menu_add_node() {
    echo ""
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    echo -e "  ${BOLD}添加代理节点${PLAIN}"
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} VLESS + REALITY      ${DIM}TCP · 推荐${PLAIN}"
    echo -e "  ${GREEN}2.${PLAIN} AnyTLS               ${DIM}TCP${PLAIN}"
    echo -e "  ${GREEN}3.${PLAIN} Hysteria2            ${DIM}UDP${PLAIN}"
    echo -e "  ${GREEN}4.${PLAIN} TUIC v5              ${DIM}UDP${PLAIN}"
    echo -e "  ${GREEN}5.${PLAIN} Trojan               ${DIM}TCP${PLAIN}"
    echo -e "  ${GREEN}6.${PLAIN} Shadowsocks 2022     ${DIM}TCP+UDP${PLAIN}"
    echo -e "  ${GREEN}7.${PLAIN} VMess + WS           ${DIM}TCP${PLAIN}"
    echo -e "  ${DIM}0. 返回${PLAIN}"
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    read -rp "请选择 [1-7]: " ch
    case "$ch" in
        1) cmd_add_reality ;;
        2) cmd_add_anytls ;;
        3) cmd_add_hy2 ;;
        4) cmd_add_tuic ;;
        5) cmd_add_trojan ;;
        6) cmd_add_ss ;;
        7) cmd_add_vmess ;;
        0|"") return 0 ;;
        *) warn "无效选项" ;;
    esac
}

menu_service() {
    echo ""
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    echo -e "  ${BOLD}服务管理${PLAIN}"
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 启动 / 重启 sing-box"
    echo -e "  ${GREEN}2.${PLAIN} 停止 sing-box"
    echo -e "  ${GREEN}3.${PLAIN} 查看运行状态"
    echo -e "  ${GREEN}4.${PLAIN} 查看最近 30 条日志"
    echo -e "  ${GREEN}5.${PLAIN} 校验全部配置文件"
    echo -e "  ${DIM}0. 返回${PLAIN}"
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    read -rp "请选择 [1-5]: " ch
    case "$ch" in
        1) check_core && validate_and_reload && ok "已重启 sing-box" ;;
        2) systemctl stop sing-box && ok "已停止 sing-box" ;;
        3) systemctl status sing-box --no-pager || true ;;
        4) journalctl -u sing-box -n 30 --no-pager || true ;;
        5) "$SB_BIN" check -c "$MAIN_CONF" -C "$CONF_DIR" && ok "配置校验通过" ;;
        0|"") return 0 ;;
        *) warn "无效选项" ;;
    esac
}

menu_security() {
    echo ""
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    echo -e "  ${BOLD}BBR 与白名单${PLAIN}"
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    echo -e "  ${GREEN}1.${PLAIN} 开启 TCP BBR 加速"
    echo -e "  ${GREEN}2.${PLAIN} 配置端口 IP 白名单"
    echo -e "  ${DIM}0. 返回${PLAIN}"
    echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
    read -rp "请选择 [1-2]: " ch
    case "$ch" in
        1) cmd_bbr ;;
        2) cmd_whitelist ;;
        0|"") return 0 ;;
        *) warn "无效选项" ;;
    esac
}

count_entries() {
    local f nodes=0 relays=0
    if [[ -d "$META_DIR" ]]; then
        for f in "${META_DIR}"/*.env; do
            [[ -e "$f" ]] || continue
            load_meta "$f"
            if [[ "$TYPE" == "relay" ]]; then
                ((++relays))
            else
                ((++nodes))
            fi
        done
    fi
    MENU_NODE_COUNT="$nodes"
    MENU_RELAY_COUNT="$relays"
}

show_menu() {
    while true; do
        local st_str ver_str bbr_str
        if systemctl is-active --quiet sing-box 2>/dev/null; then
            st_str="${GREEN}● 运行中${PLAIN}"
        else
            st_str="${RED}● 未运行${PLAIN}"
        fi
        ver_str=$("$SB_BIN" version 2>/dev/null | awk 'NR==1{print $3}' || echo "未安装")
        if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" == "bbr" ]]; then
            bbr_str="${GREEN}已开启${PLAIN}"
        else
            bbr_str="${YELLOW}未开启${PLAIN}"
        fi
        MENU_NODE_COUNT=0
        MENU_RELAY_COUNT=0
        count_entries

        echo ""
        echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
        echo -e "  ${BOLD}sing-box 管理面板${PLAIN}"
        echo -e "  状态: ${st_str}   核心: ${CYAN}v${ver_str}${PLAIN}   BBR: ${bbr_str}"
        echo -e "  节点: ${BOLD}${MENU_NODE_COUNT}${PLAIN} 个       中转: ${BOLD}${MENU_RELAY_COUNT}${PLAIN} 条"
        echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
        echo -e "  ${GREEN}1.${PLAIN} 查看节点与中转"
        echo -e "  ${GREEN}2.${PLAIN} 查看分享链接"
        echo -e "  ${GREEN}3.${PLAIN} 添加代理节点"
        echo -e "  ${GREEN}4.${PLAIN} 添加中转转发"
        echo -e "  ${GREEN}5.${PLAIN} 删除节点或中转"
        echo -e "${DIM}──────────────────────────────────────────────${PLAIN}"
        echo -e "  ${GREEN}6.${PLAIN} 服务管理"
        echo -e "  ${GREEN}7.${PLAIN} BBR 与白名单"
        echo -e "  ${GREEN}8.${PLAIN} 更新核心 / 脚本"
        echo -e "  ${RED}0.${PLAIN} 彻底卸载"
        echo -e "  ${DIM}q. 退出${PLAIN}"
        echo -e "${CYAN}──────────────────────────────────────────────${PLAIN}"
        read -rp "请输入选项: " opt

        case "$opt" in
            1|"sb list"|list)       cmd_list || true ;;
            2|"sb url"|url)         cmd_url || true ;;
            3|"sb add"|add)         menu_add_node || true ;;
            4|"sb relay"|relay)     cmd_add_relay || true ;;
            5|"sb del"|del)         cmd_del || true ;;
            6|"sb status"|status)   menu_service || true ;;
            7|"sb bbr"|bbr)         menu_security || true ;;
            8|"sb update"|update)   cmd_update || true ;;
            "sb link"|link)         cmd_link || true ;;
            0|"sb uninstall")       cmd_uninstall || true; [[ -x "$SB_CTL" ]] || exit 0 ;;
            q|Q|exit)               exit 0 ;;
            *) warn "无效选项: ${opt}" ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# 主入口分发
# ------------------------------------------------------------------------------

main() {
    require_root
    local cmd="${1:-}"
    shift || true

    case "$cmd" in
        "")           show_menu ;;
        list|ls)      cmd_list ;;
        url|link-all) cmd_url "$@" ;;
        info)         cmd_info "$@" ;;
        add)
            local sub="${1:-}"
            shift || true
            case "$sub" in
                "")                 menu_add_node ;;
                reality|vless)      cmd_add_reality "$@" ;;
                anytls|any)         cmd_add_anytls "$@" ;;
                hy2|hy|hysteria2)   cmd_add_hy2 "$@" ;;
                tuic|tuic5)         cmd_add_tuic "$@" ;;
                trojan)             cmd_add_trojan "$@" ;;
                ss|ss2022)          cmd_add_ss "$@" ;;
                vmess|vmess-ws)     cmd_add_vmess "$@" ;;
                relay|forward)      cmd_add_relay "$@" ;;
                *) err "不支持的类型: ${sub} (可选: reality / anytls / hy2 / tuic / trojan / ss / vmess / relay)" ;;
            esac
            ;;
        relay)        cmd_add_relay "$@" ;;
        link)         cmd_link ;;
        del|rm)       cmd_del "$@" ;;
        bbr)          cmd_bbr ;;
        whitelist)    cmd_whitelist "$@" ;;
        start)        systemctl start sing-box && ok "已启动 sing-box" ;;
        stop)         systemctl stop sing-box && ok "已停止 sing-box" ;;
        restart)      check_core && validate_and_reload && ok "已重启 sing-box" ;;
        status)       systemctl status sing-box --no-pager || true ;;
        log)          journalctl -u sing-box -f --no-pager ;;
        check)        check_core && "$SB_BIN" check -c "$MAIN_CONF" -C "$CONF_DIR" && ok "配置校验通过" ;;
        update)       cmd_update ;;
        uninstall)    cmd_uninstall ;;
        -h|--help|help) cmd_help ;;
        *)
            warn "未知命令: ${cmd}"
            cmd_help
            exit 1
            ;;
    esac
}

main "$@"

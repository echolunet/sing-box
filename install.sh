#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# echolunet/sing-box - 简洁、现代、自带中转能力的 sing-box 一键安装脚本
# Repo: https://github.com/echolunet/sing-box
# ==============================================================================

REPO_RAW="https://raw.githubusercontent.com/echolunet/sing-box/main"
SB_BIN="/usr/local/bin/sing-box"
SB_CTL="/usr/local/bin/sb"
BASE_DIR="/etc/sing-box"
MAIN_CONF="${BASE_DIR}/config.json"
CONF_DIR="${BASE_DIR}/conf"
META_DIR="${BASE_DIR}/meta"
CERT_DIR="${BASE_DIR}/certs"
SERVICE_FILE="/etc/systemd/system/sing-box.service"

GH_PROXY=""
PIN_VERSION=""
NO_DEFAULT=0

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
PLAIN='\033[0m'

info() { echo -e "${CYAN}[INFO]${PLAIN} $*"; }
ok()   { echo -e "${GREEN}[OK]${PLAIN} $*"; }
warn() { echo -e "${YELLOW}[WARN]${PLAIN} $*"; }
err()  { echo -e "${RED}[ERROR]${PLAIN} $*" >&2; exit 1; }

usage() {
    cat << 'EOF'
用法: bash install.sh [选项]

选项:
  -v, --version <版本号>   指定安装的 sing-box 版本 (例如: 1.11.14)
  -p, --proxy <代理前缀>   指定 GitHub 加速前缀 (例如: https://ghfast.top/)
      --no-default         仅安装核心与 sb 管理工具，不自动创建默认节点
  -h, --help               显示帮助信息
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -v|--version)
                [[ $# -ge 2 ]] || err "参数 $1 需要指定版本号"
                PIN_VERSION="${2#v}"
                shift 2
                ;;
            -p|--proxy)
                [[ $# -ge 2 ]] || err "参数 $1 需要指定代理 URL"
                GH_PROXY="${2%/}/"
                shift 2
                ;;
            --no-default)
                NO_DEFAULT=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                err "未知参数: $1 (使用 -h 查看帮助)"
                ;;
        esac
    done
}

check_env() {
    [[ $EUID -eq 0 ]] || err "请使用 root 用户运行此脚本 (sudo -i)"
    [[ "$(uname -s)" == "Linux" ]] || err "仅支持 Linux 系统"
    command -v systemctl >/dev/null 2>&1 || err "未检测到 systemd，暂不支持当前系统"
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   echo "amd64" ;;
        aarch64|arm64)  echo "arm64" ;;
        armv7l|armv7)   echo "armv7" ;;
        *) err "不支持的 CPU 架构: $(uname -m)" ;;
    esac
}

install_deps() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=(curl)
    command -v tar >/dev/null 2>&1 || missing+=(tar)
    command -v openssl >/dev/null 2>&1 || missing+=(openssl)
    command -v ss >/dev/null 2>&1 || missing+=(iproute2)

    [[ ${#missing[@]} -eq 0 ]] && return 0

    info "安装基础依赖: ${missing[*]}"
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq "${missing[@]}" ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q "${missing[@]}" ca-certificates
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q "${missing[@]}" ca-certificates
    elif command -v pacman >/dev/null 2>&1; then
        pacman -Sy --noconfirm --needed "${missing[@]}" ca-certificates
    else
        warn "未识别包管理器，请确保已手动安装: ${missing[*]}"
    fi
}

get_latest_version() {
    if [[ -n "$PIN_VERSION" ]]; then
        echo "$PIN_VERSION"
        return 0
    fi

    local ver=""
    local redirect_url=""
    redirect_url=$(curl -fsSLI --max-time 15 -o /dev/null -w '%{url_effective}' \
        "${GH_PROXY}https://github.com/SagerNet/sing-box/releases/latest" 2>/dev/null || true)
    ver=$(printf '%s' "$redirect_url" | sed -nE 's|.*/tag/v?([0-9]+\.[0-9]+\.[0-9]+[^/]*).*|\1|p')

    if [[ -z "$ver" ]]; then
        ver=$(curl -fsSL --max-time 15 \
            "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 2>/dev/null \
            | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v?([^"]+)".*/\1/p' | head -n1 || true)
    fi

    [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || err "无法获取最新 sing-box 版本号，请使用 -v 手动指定或使用 -p 指定代理"
    echo "$ver"
}

install_sing_box() {
    local arch ver dl_url tmp_dir
    arch=$(detect_arch)
    ver=$(get_latest_version)

    info "准备安装 sing-box v${ver} (linux-${arch}) ..."
    dl_url="${GH_PROXY}https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz"

    tmp_dir=$(mktemp -d)
    trap 'rm -rf "${tmp_dir:-}"' EXIT

    curl -fL --progress-bar --max-time 180 "$dl_url" -o "${tmp_dir}/sing-box.tar.gz" \
        || err "下载 sing-box 失败: ${dl_url}"

    tar -xzf "${tmp_dir}/sing-box.tar.gz" -C "$tmp_dir"
    local extracted="${tmp_dir}/sing-box-${ver}-linux-${arch}/sing-box"
    [[ -f "$extracted" ]] || extracted=$(find "$tmp_dir" -type f -name "sing-box" | head -n1)
    [[ -f "$extracted" ]] || err "解压后未找到 sing-box 二进制文件"

    if systemctl is-active --quiet sing-box 2>/dev/null; then
        systemctl stop sing-box
    fi

    rm -f "$SB_BIN"
    install -m 755 "$extracted" "$SB_BIN"
    rm -rf "$tmp_dir"
    trap - EXIT

    ok "sing-box 安装成功: $("$SB_BIN" version | head -n1)"
}

clean_conflicting_sb() {
    local p
    for p in /usr/bin/sb /usr/sbin/sb /bin/sb; do
        if [[ -L "$p" || -f "$p" ]]; then
            rm -f "$p"
        fi
    done

    local rc found_alias=0
    for rc in /root/.bashrc /root/.zshrc /etc/profile /etc/bash.bashrc /etc/profile.d/*.sh; do
        [[ -f "$rc" ]] || continue
        if grep -qE '^[[:space:]]*alias[[:space:]]+sb=' "$rc" 2>/dev/null; then
            sed -i -E '/^[[:space:]]*alias[[:space:]]+sb=/d' "$rc"
            found_alias=1
        fi
    done

    unalias sb 2>/dev/null || true
    hash -r 2>/dev/null || true
    if [[ "$found_alias" -eq 1 ]]; then
        warn "已自动清理冲突的 alias sb=，若当前终端仍异常请执行一次: unalias sb 2>/dev/null; hash -r"
    fi
}

install_sb_cli() {
    clean_conflicting_sb
    rm -f "$SB_CTL"

    local script_dir=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    fi

    if [[ -n "$script_dir" && -f "${script_dir}/sb.sh" ]]; then
        info "从本地目录安装管理脚本 sb ..."
        install -m 755 "${script_dir}/sb.sh" "$SB_CTL"
    else
        info "下载管理脚本 sb ..."
        local dl_ok=0
        if [[ -z "$GH_PROXY" ]]; then
            if curl -fsSL --max-time 30 -H "Accept: application/vnd.github.raw" \
                "https://api.github.com/repos/echolunet/sing-box/contents/sb.sh" -o "${SB_CTL}.tmp" 2>/dev/null \
                && [[ -s "${SB_CTL}.tmp" ]]; then
                dl_ok=1
            fi
        fi
        if [[ "$dl_ok" -eq 0 ]]; then
            local ts
            ts=$(date +%s)
            curl -fsSL --max-time 30 "${GH_PROXY}${REPO_RAW}/sb.sh?${ts}" -o "${SB_CTL}.tmp" \
                || err "下载 sb.sh 失败，请检查网络连接或使用 -p 参数"
        fi
        install -m 755 "${SB_CTL}.tmp" "$SB_CTL"
        rm -f "${SB_CTL}.tmp"
    fi
    ok "管理命令已安装: ${SB_CTL} (随时输入 sb 呼出面板)"
}

init_config_and_service() {
    mkdir -p "$CONF_DIR" "$META_DIR" "$CERT_DIR"
    chmod 700 "$META_DIR" "$CERT_DIR"

    if [[ ! -f "$MAIN_CONF" ]]; then
        cat > "$MAIN_CONF" << 'EOF'
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "final": "direct"
  }
}
EOF
        ok "已生成基础配置: ${MAIN_CONF}"
    else
        info "保留现有基础配置: ${MAIN_CONF}"
    fi

    cat > "$SERVICE_FILE" << EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
ExecStart=${SB_BIN} run -c ${MAIN_CONF} -C ${CONF_DIR}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable sing-box >/dev/null 2>&1
    ok "已配置 systemd 服务 (多配置目录: ${CONF_DIR})"
}

main() {
    parse_args "$@"
    check_env
    install_deps
    install_sing_box
    install_sb_cli
    init_config_and_service

    local existing_count
    existing_count=$(find "$CONF_DIR" -maxdepth 1 -type f -name '*.json' | wc -l | tr -d ' ')

    if [[ "$NO_DEFAULT" -eq 0 && "$existing_count" -eq 0 ]]; then
        echo ""
        info "首次安装，自动创建默认 VLESS + REALITY 节点 ..."
        "$SB_CTL" add reality --auto
    else
        "$SB_BIN" check -c "$MAIN_CONF" -C "$CONF_DIR"
        systemctl restart sing-box
        ok "sing-box 服务已启动"
    fi

    echo ""
    echo -e "${GREEN}======================================================${PLAIN}"
    echo -e "  安装完成！常用命令："
    echo -e "  ${CYAN}sb${PLAIN}                 打开交互式管理菜单"
    echo -e "  ${CYAN}sb url${PLAIN}             查看所有节点/中转分享链接"
    echo -e "  ${CYAN}sb relay${PLAIN}           快速添加中转转发 (拉取落地机)"
    echo -e "  ${CYAN}sb bbr${PLAIN}             一键开启 TCP BBR 加速"
    echo -e "${GREEN}======================================================${PLAIN}"
}

main "$@"

#!/bin/sh
set -eu

# ==============================================================================
# echolunet/sing-box - 简洁、现代、自带中转能力的 sing-box 一键安装脚本
# 支持 systemd (Debian/Ubuntu/CentOS/Rocky/Fedora/Arch) 与 OpenRC (Alpine)
# Repo: https://github.com/echolunet/sing-box
# ==============================================================================

REPO_RAW="https://raw.githubusercontent.com/echolunet/sing-box/main"
REPO_API="https://api.github.com/repos/echolunet/sing-box/contents"
SB_BIN="/usr/local/bin/sing-box"
SB_CTL="/usr/local/bin/sb"
BASE_DIR="/etc/sing-box"
MAIN_CONF="${BASE_DIR}/config.json"
CONF_DIR="${BASE_DIR}/conf"
META_DIR="${BASE_DIR}/meta"
CERT_DIR="${BASE_DIR}/certs"
LOG_DIR="/var/log/sing-box"
SYSTEMD_FILE="/etc/systemd/system/sing-box.service"
OPENRC_FILE="/etc/init.d/sing-box"

GH_PROXY=""
PIN_VERSION=""
NO_DEFAULT=0
INIT_SYS=""
TMP_DIR=""
GO_MEMLIMIT="128MiB"
GO_GC="50"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
PLAIN='\033[0m'

info() { printf '%b[INFO]%b %s\n' "$CYAN" "$PLAIN" "$*"; }
ok()   { printf '%b[OK]%b %s\n' "$GREEN" "$PLAIN" "$*"; }
warn() { printf '%b[WARN]%b %s\n' "$YELLOW" "$PLAIN" "$*"; }
err()  { printf '%b[ERROR]%b %s\n' "$RED" "$PLAIN" "$*" >&2; exit 1; }

cleanup() {
    if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

usage() {
    cat << 'EOF'
用法: sh install.sh [选项]

选项:
  -v, --version <版本号>   指定安装的 sing-box 版本 (例如: 1.12.0)
  -p, --proxy <代理前缀>   指定 GitHub 加速前缀 (例如: https://ghfast.top/)
      --no-default         仅安装核心与 sb 管理工具，不自动创建默认节点
  -h, --help               显示帮助信息
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -v|--version)
                [ $# -ge 2 ] || err "参数 $1 需要指定版本号"
                PIN_VERSION="${2#v}"
                shift 2
                ;;
            -p|--proxy)
                [ $# -ge 2 ] || err "参数 $1 需要指定代理 URL"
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

detect_init_system() {
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        INIT_SYS="systemd"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
        INIT_SYS="openrc"
    else
        err "未检测到 systemd 或 OpenRC，暂不支持当前系统"
    fi
}

check_env() {
    [ "$(id -u)" -eq 0 ] || err "请使用 root 用户运行此脚本 (sudo -i)"
    [ "$(uname -s)" = "Linux" ] || err "仅支持 Linux 系统"
    detect_init_system
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   printf '%s\n' "amd64" ;;
        aarch64|arm64)  printf '%s\n' "arm64" ;;
        armv7l|armv7)   printf '%s\n' "armv7" ;;
        *) err "不支持的 CPU 架构: $(uname -m)" ;;
    esac
}

is_musl_libc() {
    [ -f /etc/alpine-release ] && return 0
    if command -v ldd >/dev/null 2>&1 && ldd --version 2>&1 | grep -qi musl; then
        return 0
    fi
    return 1
}

install_deps() {
    missing=""
    command -v bash >/dev/null 2>&1    || missing="$missing bash"
    command -v curl >/dev/null 2>&1    || missing="$missing curl"
    command -v tar >/dev/null 2>&1     || missing="$missing tar"
    command -v openssl >/dev/null 2>&1 || missing="$missing openssl"
    if ! command -v ss >/dev/null 2>&1 && ! command -v netstat >/dev/null 2>&1; then
        if command -v apk >/dev/null 2>&1; then
            missing="$missing iproute2-ss"
        else
            missing="$missing iproute2"
        fi
    fi

    missing=$(printf '%s' "$missing" | sed 's/^ *//')
    [ -n "$missing" ] || return 0

    info "安装最小基础依赖: $missing"
    if command -v apk >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        apk add --no-cache $missing ca-certificates
    elif command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        # shellcheck disable=SC2086
        apt-get install -y -qq --no-install-recommends $missing ca-certificates
        apt-get clean >/dev/null 2>&1 || true
        rm -rf /var/lib/apt/lists/* >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        dnf install -y -q --setopt=install_weak_deps=False $missing ca-certificates
        dnf clean all >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        yum install -y -q $missing ca-certificates
        yum clean all >/dev/null 2>&1 || true
    elif command -v pacman >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        pacman -Sy --noconfirm --needed $missing ca-certificates
    else
        warn "未识别包管理器，请确保已手动安装: $missing"
    fi
}

calc_mem_tuning() {
    mem_mb=0
    if [ -r /proc/meminfo ]; then
        mem_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
        mem_mb=$((mem_kb / 1024))
    fi
    if [ "$mem_mb" -gt 0 ] && [ "$mem_mb" -le 160 ]; then
        GO_MEMLIMIT="32MiB"
        GO_GC="20"
    elif [ "$mem_mb" -gt 0 ] && [ "$mem_mb" -le 320 ]; then
        GO_MEMLIMIT="64MiB"
        GO_GC="30"
    elif [ "$mem_mb" -gt 0 ] && [ "$mem_mb" -le 640 ]; then
        GO_MEMLIMIT="128MiB"
        GO_GC="50"
    else
        GO_MEMLIMIT="256MiB"
        GO_GC="50"
    fi
}

svc_stop_if_running() {
    if [ "$INIT_SYS" = "systemd" ]; then
        if systemctl is-active --quiet sing-box 2>/dev/null; then
            systemctl stop sing-box
        fi
    else
        if rc-service sing-box status >/dev/null 2>&1; then
            rc-service sing-box stop
        fi
    fi
}

svc_restart() {
    if [ "$INIT_SYS" = "systemd" ]; then
        systemctl restart sing-box
    else
        rc-service sing-box restart
    fi
}

get_latest_version() {
    if [ -n "$PIN_VERSION" ]; then
        printf '%s\n' "$PIN_VERSION"
        return 0
    fi

    ver=""
    redirect_url=$(curl -fsSLI --max-time 15 -o /dev/null -w '%{url_effective}' \
        "${GH_PROXY}https://github.com/SagerNet/sing-box/releases/latest" 2>/dev/null || true)
    ver=$(printf '%s' "$redirect_url" | sed -nE 's|.*/tag/v?([0-9]+\.[0-9]+\.[0-9]+[^/]*).*|\1|p')

    if [ -z "$ver" ]; then
        ver=$(curl -fsSL --max-time 15 \
            "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 2>/dev/null \
            | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v?([^"]+)".*/\1/p' | head -n1 || true)
    fi

    case "$ver" in
        [0-9]*.[0-9]*.[0-9]*) ;;
        *) err "无法获取最新 sing-box 版本号，请使用 -v 手动指定或使用 -p 指定代理" ;;
    esac
    printf '%s\n' "$ver"
}

install_sing_box() {
    arch=$(detect_arch)
    ver=$(get_latest_version)
    suffix=""
    if is_musl_libc; then
        suffix="-musl"
    fi

    TMP_DIR=$(mktemp -d)
    pkg_name="sing-box-${ver}-linux-${arch}${suffix}"
    dl_url="${GH_PROXY}https://github.com/SagerNet/sing-box/releases/download/v${ver}/${pkg_name}.tar.gz"
    info "准备安装 sing-box v${ver} (linux-${arch}${suffix}) ..."

    if ! curl -fL --progress-bar --max-time 180 "$dl_url" -o "${TMP_DIR}/sing-box.tar.gz"; then
        if [ -n "$suffix" ]; then
            warn "未找到 musl 构建包，回退尝试标准 linux-${arch} 构建包 ..."
            pkg_name="sing-box-${ver}-linux-${arch}"
            dl_url="${GH_PROXY}https://github.com/SagerNet/sing-box/releases/download/v${ver}/${pkg_name}.tar.gz"
            curl -fL --progress-bar --max-time 180 "$dl_url" -o "${TMP_DIR}/sing-box.tar.gz" \
                || err "下载 sing-box 失败: ${dl_url}"
        else
            err "下载 sing-box 失败: ${dl_url}"
        fi
    fi

    tar -xzf "${TMP_DIR}/sing-box.tar.gz" -C "$TMP_DIR"
    rm -f "${TMP_DIR}/sing-box.tar.gz"
    extracted="${TMP_DIR}/${pkg_name}/sing-box"
    [ -f "$extracted" ] || extracted=$(find "$TMP_DIR" -type f -name "sing-box" | head -n1)
    [ -f "$extracted" ] || err "解压后未找到 sing-box 二进制文件"

    svc_stop_if_running

    mkdir -p /usr/local/bin
    rm -f "$SB_BIN"
    mv -f "$extracted" "$SB_BIN" 2>/dev/null || install -m 755 "$extracted" "$SB_BIN"
    chmod 755 "$SB_BIN"
    rm -rf "$TMP_DIR"
    TMP_DIR=""

    ver_out=$("$SB_BIN" version 2>&1 | head -n1 || true)
    if ! "$SB_BIN" version >/dev/null 2>&1; then
        err "sing-box 二进制无法在当前系统运行 (${ver_out})"
    fi

    ok "sing-box 安装成功: ${ver_out}"
}

clean_conflicting_sb() {
    for p in /usr/bin/sb /usr/sbin/sb /bin/sb; do
        if [ -L "$p" ] || [ -f "$p" ]; then
            rm -f "$p"
        fi
    done

    found_alias=0
    for rc in /root/.bashrc /root/.zshrc /root/.profile /etc/profile /etc/bash.bashrc /etc/profile.d/*.sh; do
        [ -f "$rc" ] || continue
        if grep -qE '^[[:space:]]*alias[[:space:]]+sb=' "$rc" 2>/dev/null; then
            sed -i -E '/^[[:space:]]*alias[[:space:]]+sb=/d' "$rc"
            found_alias=1
        fi
    done

    unalias sb 2>/dev/null || true
    hash -r 2>/dev/null || true
    if [ "$found_alias" -eq 1 ]; then
        warn "已自动清理冲突的 alias sb=，若当前终端仍异常请执行一次: unalias sb 2>/dev/null; hash -r"
    fi
}

install_sb_cli() {
    clean_conflicting_sb
    mkdir -p /usr/local/bin
    rm -f "$SB_CTL"

    script_dir=""
    if [ -n "${0:-}" ] && [ -f "$0" ]; then
        script_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd || true)
    fi

    if [ -n "$script_dir" ] && [ -f "${script_dir}/sb.sh" ]; then
        info "从本地目录安装管理脚本 sb ..."
        install -m 755 "${script_dir}/sb.sh" "$SB_CTL"
    else
        info "下载管理脚本 sb ..."
        dl_ok=0
        if [ -z "$GH_PROXY" ]; then
            if curl -fsSL --max-time 30 -H "Accept: application/vnd.github.raw" \
                "${REPO_API}/sb.sh" -o "${SB_CTL}.tmp" 2>/dev/null \
                && [ -s "${SB_CTL}.tmp" ]; then
                dl_ok=1
            fi
        fi
        if [ "$dl_ok" -eq 0 ]; then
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
    mkdir -p "$CONF_DIR" "$META_DIR" "$CERT_DIR" "$LOG_DIR"
    chmod 700 "$META_DIR" "$CERT_DIR"

    if [ ! -f "$MAIN_CONF" ]; then
        cat > "$MAIN_CONF" << 'EOF'
{
  "log": {
    "level": "error",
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

    calc_mem_tuning

    if [ "$INIT_SYS" = "systemd" ]; then
        cat > "$SYSTEMD_FILE" << EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
Environment=GOMEMLIMIT=${GO_MEMLIMIT}
Environment=GOGC=${GO_GC}
Environment=GODEBUG=madvdontneed=1
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_PTRACE CAP_DAC_READ_SEARCH
ExecStart=${SB_BIN} run -c ${MAIN_CONF} -C ${CONF_DIR}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable sing-box >/dev/null 2>&1
        ok "已配置 systemd 服务 (内存上限: ${GO_MEMLIMIT}, GOGC=${GO_GC})"
    else
        cat > "$OPENRC_FILE" << EOF
#!/sbin/openrc-run

name="sing-box"
description="sing-box service"
command="${SB_BIN}"
command_args="run -c ${MAIN_CONF} -C ${CONF_DIR}"
command_background="yes"
pidfile="/run/\${RC_SVCNAME}.pid"
output_log="${LOG_DIR}/sing-box.log"
error_log="${LOG_DIR}/sing-box.log"
rc_ulimit="-n 65535"

export GOMEMLIMIT="${GO_MEMLIMIT}"
export GOGC="${GO_GC}"
export GODEBUG="madvdontneed=1"

depend() {
    need net
    after firewall
}

start_pre() {
    mkdir -p "${LOG_DIR}"
    if [ -f "${LOG_DIR}/sing-box.log" ]; then
        log_sz=\$(wc -c < "${LOG_DIR}/sing-box.log" 2>/dev/null || echo 0)
        if [ "\$log_sz" -gt 2097152 ]; then
            tail -n 200 "${LOG_DIR}/sing-box.log" > "${LOG_DIR}/sing-box.log.tmp" 2>/dev/null \
                && mv -f "${LOG_DIR}/sing-box.log.tmp" "${LOG_DIR}/sing-box.log" \
                || : > "${LOG_DIR}/sing-box.log"
        fi
    fi
}
EOF
        chmod 755 "$OPENRC_FILE"
        rc-update add sing-box default >/dev/null 2>&1 || true
        ok "已配置 OpenRC 服务 (内存上限: ${GO_MEMLIMIT}, GOGC=${GO_GC})"
    fi
}

main() {
    parse_args "$@"
    check_env
    install_deps
    install_sing_box
    install_sb_cli
    init_config_and_service

    existing_count=$(find "$CONF_DIR" -maxdepth 1 -type f -name '*.json' | wc -l | tr -d ' ')

    if [ "$NO_DEFAULT" -eq 0 ] && [ "$existing_count" -eq 0 ]; then
        printf '\n'
        info "首次安装，自动创建默认 VLESS + REALITY 节点 ..."
        "$SB_CTL" add reality --auto
    else
        "$SB_BIN" check -c "$MAIN_CONF" -C "$CONF_DIR"
        svc_restart
        ok "sing-box 服务已启动"
    fi

    printf '\n'
    printf '%b======================================================%b\n' "$GREEN" "$PLAIN"
    printf '  安装完成！常用命令：\n'
    printf '  %bsb%b                 打开交互式管理面板\n' "$CYAN" "$PLAIN"
    printf '  %bsb url%b             查看所有节点/中转分享链接\n' "$CYAN" "$PLAIN"
    printf '  %bsb relay%b           快速添加中转转发\n' "$CYAN" "$PLAIN"
    printf '  %bsb bbr%b             一键开启 TCP BBR 加速\n' "$CYAN" "$PLAIN"
    printf '%b======================================================%b\n' "$GREEN" "$PLAIN"
}

main "$@"

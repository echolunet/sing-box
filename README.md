# echolunet/sing-box

> 极简、现代、原生支持四层中转的 `sing-box` 一键安装与管理脚本（适配 `sing-box 1.11 / 1.12+`）。

## 1. 核心特性

- **全平台兼容**：同时支持 **systemd**（Debian / Ubuntu / CentOS / Rocky / Fedora / Arch）与 **OpenRC**（**Alpine Linux**）。
- **低内存 / 省硬盘**：按机器内存自动配置 Go 运行时软上限（`GOMEMLIMIT` / `GOGC` / `madvdontneed=1`），安装仅拉取最小依赖并自动清包缓存，日志默认 `error` 级别且自动截断防撑爆硬盘。
- **零重依赖**：不依赖 `jq` / Caddy，独立管理命令 `sb`。
- **配置隔离**：基于 `sing-box -C /etc/sing-box/conf`，改动前自动校验、失败自动回滚。
- **主流免域名协议**：覆盖 7 种常用协议，TLS 协议自动签发 ECDSA 自签证书。
- **一键四层中转**：粘贴落地机链接自动识别地址/端口/协议，同步生成客户端直连的单节点链接。
- **彻底卸载**：一键清除核心、配置、证书、系统服务、BBR 配置及防火墙端口规则。

## 2. 快速安装

### 2.1 默认安装

在 Linux（Debian / Ubuntu / CentOS / Rocky / Fedora / Arch / **Alpine**）以 `root` 执行：

```bash
# Debian / Ubuntu / CentOS / Arch 等
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)

# Alpine Linux (极简系统无需预先安装 bash/curl，直接用自带 wget + sh)
wget -qO- https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh | sh
```

首次安装会自动创建默认 **VLESS + REALITY** 节点并输出链接，随时输入 `sb` 打开面板。

### 2.2 高级安装选项

```bash
# 指定 sing-box 版本
curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh | sh -s -- -v 1.12.0

# 使用 GitHub 加速前缀
curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh | sh -s -- -p https://ghfast.top/

# 仅安装核心与 sb，不创建默认节点
curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh | sh -s -- --no-default
```

## 3. 使用方式

### 3.1 交互面板（推荐）

终端输入 `sb` 打开极简单栏面板，支持 `0` 返回上一层 / `m` 返回主菜单 / `q` 退出：

```text
── sing-box ──────────────────────────────────
  ● 运行中  v1.12.x  BBR:开  节点:2  中转:1
──────────────────────────────────────────────
  1. 节点与中转
  2. 添加节点
  3. 添加中转
  4. 服务管理
  5. BBR / 白名单
  6. 更新核心 / 脚本
  0. 彻底卸载
──────────────────────────────────────────────
  q 退出
```

进入 **`1. 节点与中转`** 后：
- 按 **`a`** 查看全部链接；
- 输入 **编号** 进入单项管理：查看链接、查看完整参数、修改端口、修改协议/中转参数或删除。

### 3.2 命令行速查

| 命令 | 对应菜单 | 说明 |
| :--- | :---: | :--- |
| `sb` | - | 打开交互面板 |
| `sb list` / `sb url [tag]` / `sb info [tag]` | `1` | 查看列表、分享链接、完整参数 |
| `sb edit [tag]` / `sb del [tag]` | `1` | 修改或删除节点/中转（端口、SNI、密码、中转目标等） |
| `sb add [protocol]` | `2` | 添加代理节点 |
| `sb relay [url\|args]` | `3` | 添加中转并自动生成单节点链接 |
| `sb start \| stop \| restart \| status \| log \| check` | `4` | 服务启停、状态、日志与配置校验 |
| `sb bbr` / `sb whitelist [port] [ip...]` | `5` | 开启 BBR / 配置 UFW 端口白名单 |
| `sb update` / `sb uninstall` | `6` / `0` | 更新（自动重载面板）/ 彻底卸载并清除全部数据 |

## 4. 支持协议

| 协议 | 添加命令 | 传输层 | 说明 |
| :--- | :--- | :--- | :--- |
| **VLESS + REALITY** | `sb add reality [port] [sni]` | TCP | 默认创建，Vision 流控，免域名/证书 |
| **AnyTLS** | `sb add anytls [port] [sni]` | TCP | 需 `sing-box >= 1.12`，抗 TLS 特征，自签证书 |
| **Hysteria2** | `sb add hy2 [port] [sni]` | UDP | QUIC 高抗丢包，自签证书 |
| **TUIC v5** | `sb add tuic [port] [sni]` | UDP | QUIC + BBR，自签证书 |
| **Trojan** | `sb add trojan [port] [sni]` | TCP | 全端兼容，自签证书 |
| **Shadowsocks 2022** | `sb add ss [port]` | TCP+UDP | `2022-blake3-aes-128-gcm` |
| **VMess + WS** | `sb add vmess [port] [path]` | TCP | 传统兼容 / CDN 反代友好 |

## 5. 中转转发

### 5.1 转发架构

通过 `sing-box` 原生 `direct` 四层透传（单层加密、零二次握手），客户端直接导入普通单节点即可，无需链式代理：

```text
直连中转:  客户端 ──▶ 中转机:20001 (节点) ──▶ 互联网
中转落地:  客户端 ──▶ 中转机:40001 (direct) ──▶ 落地机:30001 (节点) ──▶ 互联网
```

### 5.2 配置步骤

1. **落地机**：安装并复制节点链接
   ```bash
   sb bbr && sb url
   ```
2. **中转机**：安装并添加中转
   ```bash
   sb bbr && sb relay
   ```
   粘贴落地机链接后会自动识别 IP、端口与协议，并直接生成中转单节点链接。
   - 一行命令：`sb relay 'vless://...' [port] [name]`
   - 手动参数：`sb relay <port> <target_ip> <target_port> [tcp|udp|both]`
3. **（可选）落地机加白名单**：仅放行中转机 IP（自动保留 SSH）
   ```bash
   sb whitelist <port> <relay_ip>
   ```

## 6. 目录结构

```text
/usr/local/bin/sing-box              # 核心程序
/usr/local/bin/sb                    # 管理脚本
/etc/sing-box/config.json            # 基础配置
/etc/sing-box/conf/*.json            # 节点与中转配置
/etc/sing-box/meta/*.env             # 元数据 (600)
/etc/sing-box/certs/                 # 自签证书
/etc/sysctl.d/99-sing-box-bbr.conf   # BBR 配置
/etc/init.d/sing-box                 # OpenRC 服务脚本 (Alpine)
/var/log/sing-box/sing-box.log       # 运行日志 (Alpine)
```

## License

[MIT](./LICENSE)

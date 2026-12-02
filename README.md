# echolunet/sing-box

极简、现代、原生支持**多机中转转发**的 `sing-box` 一键安装与管理脚本（全面适配 `sing-box 1.11 / 1.12+`）。

---

## 核心特性

- **极简干净，零重依赖**：不依赖 `jq` / Caddy，不覆盖官方 `/usr/local/bin/sing-box` 核心程序，管理命令独立为 `sb`。
- **原生多配置隔离**：基于 `sing-box -C /etc/sing-box/conf`，每个节点与每条中转规则独立存放；每次改动前自动执行 `sing-box check`，校验失败自动回滚。
- **开箱即用的主流免域名协议**：
  - `VLESS + REALITY (xtls-rprx-vision)`：安装自动创建，纯 TCP、免域名/证书，综合首选。
  - `AnyTLS`（`sing-box 1.12+`）：新一代抗特征协议，纯 TCP，自动生成自签 ECDSA 证书。
  - `Hysteria2`：基于 QUIC/UDP，高抗丢包，自动生成自签证书。
  - `TUIC v5`：基于 QUIC/UDP + BBR 拥塞控制，自动生成自签证书。
  - `Trojan`：经典 TCP + TLS，客户端全覆盖，自动生成自签证书。
  - `Shadowsocks 2022`：`2022-blake3-aes-128-gcm`，超轻量 TCP+UDP。
  - `VMess + WebSocket`：经典 TCP 协议，兼容老客户端与 CDN / 反代场景。
- **原生四层中转（`sb relay` + `sb link`）**：
  - 基于 `sing-box` 原生 `direct` 入站四层原样透传（单层加密、零二次握手损耗）。
  - 一键把落地机链接转换为中转单节点链接并保存，客户端直接导入，**无需配置链式代理**。
- **内置加速与安全**：`sb bbr` 一键开启 BBR、`sb whitelist` 落地机来源 IP 白名单（自动保留 SSH 防断连），并自动清理旧脚本残留的 `alias sb=` 冲突。

---

## 快速安装

使用 `root` 权限在 Linux（Debian / Ubuntu / CentOS / Rocky / Fedora / Arch）上执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)
```

或使用 `wget`：

```bash
bash <(wget -qO- https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)
```

### 安装选项

```bash
# 指定 sing-box 版本
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh) -v 1.12.0

# 使用 GitHub 加速前缀
bash <(curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh) -p https://ghfast.top/

# 仅安装核心与 sb 命令，不自动创建默认节点
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh) --no-default
```

> 首次安装会自动在随机高位端口创建一个 **VLESS + REALITY** 节点并输出分享链接。随时输入 `sb` 打开交互菜单。
>
> **从旧版 `233boy/sing-box` 迁移提示**：安装脚本会自动清理旧版残留的 `alias sb=`，若当前终端仍触发旧别名，执行一次 `unalias sb 2>/dev/null; hash -r` 即可。

---

## 中转转发指南（以 HK 拉 US 为例）

一台**中转机（如 HK）**既可以保留自己的独立节点，也可以通过不同端口四层透传到**落地机（如 US）**，客户端直接导入一个普通单节点即可，无需链式代理。

```text
【直连中转机】客户端 ──▶ HK:20001 (节点) ──▶ 互联网 (HK 出口)
【中转拉落地】客户端 ──▶ HK:40001 (direct 透传) ──▶ US:30001 (节点) ──▶ 互联网 (US 出口)
```

- **性能高**：中转机不解密、不二次加密，端到端直连握手。
- **防盗刷**：转发目标固定为你的落地机，且 TCP 协议默认只转发 TCP，避免 UDP 扫包。

### 快速部署

**1. 落地机（US）安装并记下端口和链接**

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)
sb bbr
sb url
```

**2. 中转机（HK）安装并添加中转**

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)
sb bbr
sb relay
```

按提示输入即可：
- **本机监听端口**：回车随机，或填指定高位端口（如 `40001`）。
- **落地机 IP / 端口**：填 US 的公网 IP 和第 1 步记下的端口（如 `30001`）。
- **转发协议**：VLESS-Reality / AnyTLS / Trojan / VMess 选 `tcp`，Hysteria2 / TUIC 选 `udp`，Shadowsocks 选 `both`。
- **粘贴落地机链接**：自动替换成 HK 的地址与中转端口并保存（如命名为 `HK-US`）。

> 命令行快捷模式：`sb relay 40001 <落地机IP> 30001 tcp`，之后可随时用 `sb link` 转换并保存链接。

**3. 查看并导入链接**

在 HK 上运行 `sb url`，会同时列出 HK 自己的独立节点和 `HK-US` 中转单节点，直接复制导入客户端即可。

**4. （可选）给落地机加 IP 白名单**

在 US 上运行以下命令，让落地端口只允许 HK 访问（脚本会自动放行当前 SSH 端口）：

```bash
sb whitelist 30001 <HK公网IP>
```

> **小提示**：建议中转机和落地机都执行 `sb bbr`；端口尽量选高位随机端口；需要检查链路质量时可用 `mtr` / `iperf3 -R` 先测延迟和拉取带宽。

---

## 常用命令速查

| 分类 | 命令 | 说明 |
| :--- | :--- | :--- |
| **管理面板** | `sb` | 打开交互式管理菜单 |
| **查看信息** | `sb list` | 查看所有代理节点、中转规则及外部配置 |
| | `sb url [tag]` | 输出所有分享链接（含已保存的中转单节点链接） |
| | `sb info [tag]` | 查看节点或中转的完整参数详情 |
| **添加节点** | `sb add reality [端口] [SNI]` | 添加 VLESS + REALITY (Vision) 节点 |
| | `sb add anytls [端口] [SNI]` | 添加 AnyTLS 节点（需 `sing-box >= 1.12`，自动自签证书） |
| | `sb add hy2 [端口] [SNI]` | 添加 Hysteria2 节点（UDP，自动自签证书） |
| | `sb add tuic [端口] [SNI]` | 添加 TUIC v5 节点（UDP/BBR，自动自签证书） |
| | `sb add trojan [端口] [SNI]` | 添加 Trojan 节点（TCP/TLS，自动自签证书） |
| | `sb add ss [端口]` | 添加 Shadowsocks 2022 节点（TCP+UDP） |
| | `sb add vmess [端口] [路径]` | 添加 VMess + WebSocket 节点（TCP） |
| **中转转发** | `sb relay [本机端口] [目标IP] [目标端口] [tcp\|udp\|both]` | 添加四层端口中转（兼容别名：`sb add door`） |
| | `sb link` | 落地机链接 → 中转单节点链接转换器 |
| **删除管理** | `sb del [tag]` | 删除指定节点或中转规则（不带参数进入列表选择） |
| **安全加速** | `sb bbr` | 一键开启 TCP BBR + fq 拥塞控制 |
| | `sb whitelist [端口] [IP...]` | 配置 UFW 端口来源 IP 白名单 |
| **服务运维** | `sb start \| stop \| restart \| status` | 服务启停与运行状态 |
| | `sb log \| check` | 查看实时日志 / 校验全部配置 |
| | `sb update \| uninstall` | 更新核心与脚本 / 彻底卸载 |

---

## 目录结构

```text
/usr/local/bin/sing-box       # 官方 sing-box 核心二进制（独立存放，不冲突）
/usr/local/bin/sb             # 本项目 CLI 管理脚本
/etc/sing-box/config.json     # 基础配置 (log / direct outbound / route)
/etc/sing-box/conf/*.json     # 节点与中转规则配置目录 (-C 自动合并加载)
/etc/sing-box/meta/*.env      # 节点元数据 (权限 600，供 sb list/url/info 快速读取)
/etc/sing-box/certs/          # 自签证书目录 (AnyTLS / Hysteria2 / TUIC / Trojan 共用)
```

## 常见问题

- **执行 `sb url` 或 `sb bbr` 提示 `unknown command for "sing-box"`？**
  说明当前终端残留旧版脚本的 shell 别名（如 `alias sb=sing-box`）。运行 `unalias sb 2>/dev/null; hash -r` 即可。
- **添加中转后连不上？**
  依次排查：① 中转机安全组/面板是否放行中转端口；② 落地机安全组/防火墙是否放行中转机 IP；③ 中转机执行 `sb check` 和 `sb status` 确认服务正常。

## License

[MIT](./LICENSE)

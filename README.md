# echolunet/sing-box

极简、现代、内置四层中转能力的 `sing-box` 一键安装与管理脚本（全面适配 `sing-box 1.11 / 1.12+`）。

## 特性

- **零重依赖**：不依赖 `jq` / Caddy，独立管理命令 `sb`，随时呼出交互面板。
- **配置隔离与安全回滚**：基于 `sing-box -C /etc/sing-box/conf`，每个节点与中转规则独立文件；变更前自动 `sing-box check`，失败自动回滚。
- **主流免域名协议全覆盖**：支持 VLESS+REALITY、AnyTLS、Hysteria2、TUIC v5、Trojan、Shadowsocks 2022、VMess+WS，TLS 协议自动签发 ECDSA 自签证书。
- **一键四层中转**：粘贴落地机分享链接即可自动识别地址/端口/协议，同步生成客户端直连的单节点链接，无需配置链式代理。
- **干净卸载**：`sb uninstall` 一键清除核心、配置、证书、systemd 服务、BBR 配置及本脚本开放的防火墙规则。

---

## 快速安装

使用 `root` 权限在 Linux（Debian / Ubuntu / CentOS / Rocky / Fedora / Arch）执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)
```

> 首次安装会自动在随机高位端口创建一个 **VLESS + REALITY** 节点并输出分享链接。随时输入 `sb` 打开管理面板。

<details>
<summary>更多安装选项（指定版本 / GitHub 加速 / 仅安装核心）</summary>

```bash
# 使用 wget 安装
bash <(wget -qO- https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)

# 指定 sing-box 版本
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh) -v 1.12.0

# 使用 GitHub 加速前缀
bash <(curl -fsSL https://ghfast.top/https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh) -p https://ghfast.top/

# 仅安装核心与 sb 命令，不创建默认节点
bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh) --no-default
```

</details>

---

## 支持协议

| 协议 | 添加命令 | 传输层 | 说明 |
| :--- | :--- | :--- | :--- |
| **VLESS + REALITY** | `sb add reality [port] [sni]` | TCP | 安装默认创建，Vision 流控，免域名/证书 |
| **AnyTLS** | `sb add anytls [port] [sni]` | TCP | 需 `sing-box >= 1.12`，抗 TLS 特征，自动自签证书 |
| **Hysteria2** | `sb add hy2 [port] [sni]` | UDP | QUIC 高抗丢包，自动自签证书 |
| **TUIC v5** | `sb add tuic [port] [sni]` | UDP | QUIC + BBR 拥塞控制，自动自签证书 |
| **Trojan** | `sb add trojan [port] [sni]` | TCP | 经典全端兼容，自动自签证书 |
| **Shadowsocks 2022** | `sb add ss [port]` | TCP+UDP | `2022-blake3-aes-128-gcm`，超轻量 |
| **VMess + WS** | `sb add vmess [port] [path]` | TCP | 传统兼容，适合 CDN / 反代场景 |

---

## 中转转发

中转机可同时保留自己的独立节点，并通过四层 `direct` 透传拉取落地机（单层加密、零二次握手损耗），客户端直接导入普通单节点即可：

```text
直连中转:  客户端 ──▶ 中转机:20001 (节点) ──▶ 互联网 (中转机出口)
中转落地:  客户端 ──▶ 中转机:40001 (direct) ──▶ 落地机:30001 (节点) ──▶ 互联网 (落地机出口)
```

1. **落地机安装并复制链接**
   ```bash
   bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)
   sb bbr && sb url
   ```

2. **中转机安装并添加中转**
   ```bash
   bash <(curl -fsSL https://raw.githubusercontent.com/echolunet/sing-box/main/install.sh)
   sb bbr && sb relay
   ```
   粘贴第 1 步的落地机分享链接，脚本会自动识别落地机 IP、端口与协议，回车选定监听端口和节点名称后，直接生成并保存中转单节点链接。
   - 命令行一行完成：`sb relay 'vless://...' [port] [name]`
   - 手动指定参数：`sb relay <port> <target_ip> <target_port> [tcp|udp|both]`

3. **查看全部链接 / （可选）配置落地机白名单**
   - 在中转机运行 `sb url`（或面板选 `1` → `a`）即可同时获取中转机独立节点与中转落地单节点。
   - 在落地机运行 `sb whitelist <port> <relay_ip>`（或面板选 `5`）让落地端口仅允许中转机访问（自动保留 SSH 端口）。

---

## 使用方式

### 1. 交互菜单模式（推荐）

终端直接输入 `sb` 打开管理面板，支持分层操作（`0` 返回上一级 / `m` 返回主菜单 / `q` 退出），不会刷屏重复打印菜单：

```text
──────────────────────────────────────────────
  sing-box 管理面板
  状态: ● 运行中   核心: v1.12.x   BBR: 已开启
  节点: 1 个       中转: 1 条
──────────────────────────────────────────────
  1. 节点与中转管理
  2. 添加代理节点
  3. 添加中转转发
──────────────────────────────────────────────
  4. 服务管理
  5. BBR 与白名单
  6. 更新核心 / 脚本
  0. 彻底卸载
  q. 退出
──────────────────────────────────────────────
```

> 进入 **`1. 节点与中转管理`** 后，输入 `a` 可查看全部链接；输入任意编号可对单个节点或中转进行 **查看链接 / 查看完整参数 / 修改监听端口 / 修改协议参数（SNI、WS 路径、加密方式、重置密钥密码或更新中转目标与链接）/ 删除**。

### 2. 命令行模式

| 命令行 | 对应菜单 | 说明 |
| :--- | :---: | :--- |
| `sb` | - | 打开交互式管理面板 |
| `sb list` / `sb url [tag]` / `sb info [tag]` | `1` | 查看节点与中转、分享链接、完整参数 |
| `sb edit [tag]` | `1` | 交互式管理与修改节点/中转配置（端口、SNI、密码、中转目标等） |
| `sb del [tag]` | `1` | 删除节点或中转并清理端口规则 |
| `sb add [protocol]` | `2` | 添加代理节点 |
| `sb relay [url\|args]` | `3` | 添加四层中转并自动生成单节点链接 |
| `sb link` | `1` | 事后补绑或改写中转单节点链接 |
| `sb start \| stop \| restart \| status \| log \| check` | `4` | 服务启停、状态、日志与配置校验 |
| `sb bbr` | `5` | 一键开启 TCP BBR + fq |
| `sb whitelist [port] [ip...]` | `5` | 配置 UFW 端口来源 IP 白名单 |
| `sb update` | `6` | 更新核心与脚本 |
| `sb uninstall` | `0` | 彻底卸载并清除全部数据 |

---

## 目录结构

```text
/usr/local/bin/sing-box              # sing-box 核心程序
/usr/local/bin/sb                    # 管理脚本
/etc/sing-box/config.json            # 基础配置
/etc/sing-box/conf/*.json            # 节点与中转配置 (-C 合并加载)
/etc/sing-box/meta/*.env             # 元数据 (权限 600)
/etc/sing-box/certs/                 # 自签证书目录
/etc/sysctl.d/99-sing-box-bbr.conf   # BBR 内核参数配置
```

## License

[MIT](./LICENSE)

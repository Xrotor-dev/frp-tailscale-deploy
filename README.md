# frp + Tailscale 一键部署

Debian VPS 部署脚本，按需选择组件：

| 组件 | 作用 |
|------|------|
| frp 服务端 | 两台电脑之间的连接，可选 P2P 打洞或强制经 VPS 中转；导出 Windows / Linux 客户端包 |
| Tailscale 节点 | VPS 以标签 `tag:relay` 加入 tailnet，默认开启 Peer Relay |
| 自建 DERP | derper 中继，IP 自签证书 + 证书指纹校验，只允许本 tailnet 设备使用 |

## 一键部署

以 root 登录 VPS 后执行：

```bash
wget -O deploy.sh https://raw.githubusercontent.com/Xrotor-dev/frp-tailscale-deploy/main/deploy.sh && bash deploy.sh
```

没有 wget 时：

```bash
curl -fsSL -o deploy.sh https://raw.githubusercontent.com/Xrotor-dev/frp-tailscale-deploy/main/deploy.sh && bash deploy.sh
```

- 系统：Debian 12 / 13；amd64 / arm64；建议在 `tmux` / `screen` 中运行
- 部署 Tailscale 前，先在 tailnet 策略中定义标签 `tag:relay`（见下节），否则登录失败
- 按提示填写项目名称、选择组件与参数，回车使用默认值；确认摘要后才开始部署
- 不支持 `curl ... | bash` 方式执行（交互输入需要终端）
- 系统更新、防火墙与 SSH 加固请先用 [server-hardening](https://github.com/Xrotor-dev/server-hardening) 完成

## frp 连接方式

部署时选择：

| 方式 | 说明 |
|------|------|
| P2P 优先（默认） | 先 XTCP 打洞直连，超时（默认 10 秒）自动改走 VPS 中转 |
| 强制中转 | 只用 STCP，流量全部经 VPS 转发，不打洞；任何网络都能连，速度受 VPS 带宽限制 |

## 部署前：定义标签

在 <https://login.tailscale.com/admin/acls> 的现有策略中加入（已有 `tagOwners` 时只加其中一行）并保存：

```jsonc
"tagOwners": {
	"tag:relay": ["autogroup:admin"],
},
```

浏览器登录与 auth key 均可；auth key 可在 Settings → Keys 生成时直接选择标签 `tag:relay`。

## 放行端口

| 用途 | 端口（默认） | 要求 |
|------|------|------|
| frps 服务端口 | TCP 7500 | 必须 |
| frp WebUI（HTTPS） | TCP 8000 | 启用时，建议只对自己的 IP 放行 |
| tailscaled 直连 | UDP 41641 | 建议 |
| Peer Relay | UDP 40000 | 开启时必须 |
| DERP HTTPS | TCP 8443 | 必须 |
| DERP STUN | UDP 3478 | 必须 |
| ICMP | — | 部署 DERP 时必须（入站与出站） |

- 在服务商的云防火墙 / 安全组放行；UDP 端口按 UDP 协议放行；DERP 使用 IPv6 时同时放行 IPv6
- 本机 UFW 已启用时，脚本在各组件部署完成后自动放行对应端口（规则注释 `frp-tailscale-deploy:组件`）
- TARGET 共享的端口（例如 3389）与 VISITOR 的 `127.0.0.1:9969` 都是客户端电脑的本机端口，无需放行

## 部署后

导出文件在 `/root/<项目名称>/`（含密钥，下载后删除：`rm -rf /root/<项目名称>`）：

| 文件 | 内容 |
|------|------|
| `frpc-<项目名称>.zip` | `TARGET/`、`VISITOR/` 两个客户端目录（Windows / Linux 通用） |
| `tailscale-acl.json` | 完整的 tailnet 策略 |
| `derp-region-<RegionID>.txt` | 本机的 DERP 区域片段，多台 VPS 合并用 |
| `部署摘要.txt` | 服务状态、地址、WebUI 账号密码、放行清单、后续步骤 |

### frp 客户端

解压 `frpc-<项目名称>.zip`，`TARGET` 目录放到被访问的电脑，`VISITOR` 目录放到访问的电脑：

| 系统 | 安装 | 卸载 |
|------|------|------|
| Windows | 双击 `run.bat` | 双击 `uninstall.bat` |
| Linux（systemd） | `sudo bash install.sh` | `sudo bash install.sh --uninstall` |

- 安装脚本自动下载与服务端同版本的 frpc（部署时选择的下载来源优先，失败时改用 GitHub 官方），校验官方 SHA256，并设为开机自启
- 名称：Windows 计划任务与 Linux 服务都名为 `frpc-<项目名称>-target`（VISITOR 为 `-visitor`）；旧版本客户端包创建的计划任务（末尾带 `-autostart`）会在安装或卸载时自动删除
- Windows 先把目录放到固定位置（如 `C:\frpc\<项目名称>-target`），安装后不要移动
- 客户端电脑无法联网时：把同版本的 `frpc.exe` / `frpc` 放入目录后再安装
- 连接：在访问端连接 `127.0.0.1:9969`；远程桌面「计算机」填 `127.0.0.1:9969`

### Tailscale 策略

- 第一台 VPS：在 <https://login.tailscale.com/admin/acls> 用 `tailscale-acl.json` 整份替换并保存
- 其余各台：只把各自的 `derp-region-<RegionID>.txt` 粘贴到 `derpMap` → `Regions`，与已有区域用逗号分隔；RegionID 不能重复

| 段落 | 作用 |
|------|------|
| `grants` | 本人设备之间互通；本人设备可连接 VPS 的 TCP 22 与使用 Peer Relay；VPS 不能主动连接本人设备 |
| `ssh` | Tailscale SSH 官方默认规则（登录前需浏览器确认身份） |
| `derpMap` | 自建 DERP 区域，`CertName` 固定证书指纹 |
| `tests` | 保存时检查 VPS 不能连接本人设备的 22 / 445 / 3389 / 5900；未识别登录账号时为注释状态 |

在 tailnet 内其它设备上验证：

```bash
tailscale netcheck                   # 应列出自建 DERP 区域及延迟
tailscale ping <VPS 的 tailnet 名称>
tailscale status | grep peer-relay   # 经本机中继时可见
```

## 下载来源与离线包

| 内容 | 可选来源（第一项为默认） |
|------|------|
| frp（服务端与客户端） | GitHub 官方、南京大学镜像（仅最新版）、`ghfast.top`、`gh-proxy.com`、自定义加速前缀 |
| Go（编译 derper） | `go.dev`、`golang.google.cn`、中科大镜像、南京大学镜像、自定义 |
| Go 模块（GOPROXY） | 默认 `proxy.golang.org`（Go 官方）、不经代理（direct，需要 git）、`goproxy.cn`、`goproxy.io`、自定义 |
| Tailscale | 官方 APT 软件源、官方静态包 |

在线下载均校验官方 SHA256（Go 模块经官方校验数据库校验）。服务器无法访问时，把下列文件放在 `deploy.sh` 同一目录，启动时自动识别（离线包不做来源校验）：

| 文件名 | 用途 |
|------|------|
| `frp_<版本>_linux_amd64.tar.gz` | frp 服务端 |
| `frp_<版本>_windows_amd64.zip` | 可选：附带到客户端包（Windows 电脑无法联网时） |
| `tailscale_<版本>_amd64.tgz` | Tailscale 静态包 |
| `go<版本>.linux-amd64.tar.gz` | 编译 derper 用的 Go |

arm64 服务器把 `linux_amd64`、`_amd64.tgz`、`linux-amd64` 换成 arm64；Windows 包按 Windows 电脑架构选择。

## 常用命令

| 命令 | 说明 |
|------|------|
| `bash deploy.sh` | 重新部署所选组件（frp 生成新密钥，需重新安装客户端；DERP 证书更换，需更新 `derpMap`） |
| `bash deploy.sh --self-test` | 只在临时目录生成配置并自检，不修改系统 |
| `journalctl -u frps -f` | frps 日志 |
| `journalctl -u frpc-<项目名称>-target -f` | Linux 客户端日志（VISITOR 为 `-visitor`） |
| `journalctl -u derper -f` | DERP 日志 |
| `tailscale status` | Tailscale 状态 |

## 文件位置

| 用途 | 路径 |
|------|------|
| frps | `/etc/frp/`、`/usr/local/bin/frps`、`/etc/systemd/system/frps.service` |
| DERP | `/etc/derper/`、`/var/lib/derper/`、`/usr/local/bin/derper`、`/etc/systemd/system/derper.service` |
| Tailscale 端口 | `/etc/default/tailscaled`（`PORT`） |
| 导出文件 | `/root/<项目名称>/` |
| Linux 客户端 | `/opt/frpc-<项目名称>-target/`（VISITOR 为 `-visitor`） |

## 卸载

frp：

```bash
systemctl disable --now frps && rm -f /etc/systemd/system/frps.service /usr/local/bin/frps && rm -rf /etc/frp && userdel frp
```

DERP：

```bash
systemctl disable --now derper && rm -f /etc/systemd/system/derper.service /usr/local/bin/derper && rm -rf /etc/derper /var/lib/derper && userdel derper
```

Tailscale：先执行 `tailscale logout`，APT 方式安装时再执行 `apt-get purge -y tailscale`；然后在后台 Machines 页删除该 VPS，并从 `derpMap` 中删除其区域。

UFW：`ufw status numbered` 查看注释为 `frp-tailscale-deploy:…` 的规则，用 `ufw delete <编号>` 逐条删除。

frp 客户端：Windows 运行 `uninstall.bat`；Linux 执行 `sudo bash install.sh --uninstall`。

## 常见问题

**Tailscale 登录失败（tags invalid or not permitted）**：策略中尚未定义 `tag:relay`，按「部署前：定义标签」添加后重试。

**frp 客户端连不上**：确认云防火墙已放行 7500（本机 UFW 由脚本放行，可用 `ufw status` 查看）。Linux 用 `journalctl -u frpc-<项目名称>-target -f` 查看日志；Windows 可先运行 `uninstall.bat`，在目录中执行 `frpc.exe -c frpc.toml` 查看实时日志（出现 `login to server success` 即已连上服务器），排查后重新运行 `run.bat`。

**客户端下载 frpc 失败**：按提示重试；网络无法访问 GitHub 时，重新部署并选择加速来源，或手动把同版本 frpc 放入客户端目录。

**frpc.exe 消失**：被杀毒软件（含 Windows Defender）误删，为客户端目录添加排除项后重新运行 `run.bat`。

**每次连接都要等几秒**：对称型 NAT（常见于移动网络、部分公司网络）无法打洞，「P2P 优先」会等超时后才改走中转；这种网络下重新部署并改选「强制中转」。

**frp 的 STUN**：仅「P2P 优先」方式使用。XTCP 探测 NAT 需要支持 RFC 5780 的 STUN 服务器；Tailscale DERP 的 STUN 不支持，不能填给 frp，未指定时使用 frp 内置默认值。

**derper 编译失败**：编译时需要下载 Go 模块，失败时可按提示重试；中国大陆服务器无法访问 `proxy.golang.org`，重新部署时改选 `goproxy.cn`。

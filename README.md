# Xrayctl

在 Debian 13 上部署和管理 Xray，支持单台 VPS 和双 VPS。下载 `xrayctl.sh` 后直接运行即可使用数字菜单或命令行，无需安装管理工具。Xray 服务以独立的 `xray` 用户运行。

[首次部署](#首次部署) · [数字菜单架构](#数字菜单架构) · [日常管理](#日常管理) · [命令行用法](#命令行用法) · [支持的协议](#支持的协议) · [技术栈](#技术栈) · [致谢](#致谢)

## 首次部署

在运行 systemd 的 Debian 13 主机上，进入 `xrayctl.sh` 所在目录并打开管理菜单。

```bash
sudo bash xrayctl.sh
```

菜单路径按顺序输入数字，每次输入后按 Enter。比如 `9 → 1` 表示先打开「一键部署」，再选择「独立节点」。只浏览菜单可以省略 `sudo`。

首次部署适用于新主机或本工具管理的初始配置。输入 `yes` 确认预览后，向导会按需安装依赖和指定版本的 Xray，并配置节点。已部署的主机可通过 `9 → 4` 引导创建节点。

### 单台 VPS

1. 选择 `9 → 1`。例如再选 `8`，部署 **VLESS + XHTTP + TLS**。客户端需要支持 XHTTP。
2. 按提示填写节点名、传输路径、监听端口和域名。使用默认端口时，请确保客户端能访问这台 VPS 的 TCP 443。
3. 选择证书来源，确认部署预览并输入 `yes`。
4. 将结果页上的链接导入客户端。以后可在 `2 → 8` 重新获取。若节点名和用户名沿用默认值，在提示处输入 `node1 default`。

### 双 VPS

流量路径为 `客户端 → 线路机 → 落地机 → 互联网`。两台主机各自运行同一份脚本。线路机通过 `upstream` 出站连接落地机，落地机通过自己的入站接收连接。

1. **先配置落地机。** 选择 `9 → 3 → 1` 部署 Trojan + TLS，填写落地机域名、证书和允许连接的线路机来源 IP。公网互连时，填落地机实际看到的线路机出口 IP。部署后保存链接。
2. **再配置线路机。** 选择 `9 → 2`，挑选客户端要使用的入站协议，按提示粘贴落地机链接并填写线路机的节点参数。线路机需要能访问落地机端口，并信任落地机的 TLS 证书。
3. **连接客户端。** 导入线路机生成的入站链接。选择 VMess 时，按「日常管理」中的方法手动填写客户端参数。落地机链接含上游认证凭据，只交给线路机使用。

如果两台主机已有加密隧道，也可在落地机使用 `9 → 3 → 2` 部署认证 SOCKS5。监听地址填落地机的隧道 IP，允许来源填线路机的隧道 IP。

### 选择协议和证书

独立节点 `9 → 1` 和线路机 `9 → 2` 使用相同的入站选项。选 `8` 可直接进入 VLESS + XHTTP + TLS，选 `3` 或 `4` 分别使用无需证书的 VLESS REALITY 或 Shadowsocks 2022。VLESS、Trojan、VMess 的 TLS 入站可在选择传输方式时输入 `3` 使用 gRPC。

TLS 节点需要与域名匹配的有效证书。向导提供三种方式。

| 证书选项 | 需要准备 |
|---|---|
| `1` 自动签发 | 域名已解析到当前主机，公网 TCP 80 可达且可供 Certbot 使用，以及联系邮箱 |
| `2` 导入文件 | 当前主机上的完整证书链和私钥文件 |
| `3` 使用已导入证书 | 之前通过本脚本导入证书时填写的名称 |

自动签发使用 Let’s Encrypt。[Certbot 独立模式](https://eff-certbot.readthedocs.io/en/stable/using.html#standalone)

## 数字菜单架构

从主菜单按层级输入数字。例如 `5 → 4 → 1` 会打开「配置与网络」→「证书」→「列出证书」。

```text
主菜单
├─ 1 基础与诊断
│  ├─ 1 查看版本
│  └─ 2 运行诊断
├─ 2 节点
│  ├─ 1 列出节点
│  ├─ 2 导入节点 JSON
│  ├─ 3 查看节点
│  ├─ 4 编辑节点
│  ├─ 5 启用节点
│  ├─ 6 禁用节点
│  ├─ 7 删除节点
│  ├─ 8 生成连接链接
│  └─ 9 生成二维码
├─ 3 出站与落地机
│  ├─ 1 列出落地机
│  ├─ 2 更换落地机
│  ├─ 3 删除落地机并阻断相关流量
│  ├─ 4 部署本机为落地机（与 9 → 3 共用向导）
│  ├─ 5 列出出站
│  ├─ 6 添加出站
│  ├─ 7 编辑出站
│  ├─ 8 删除出站
│  └─ 9 设置默认出站
├─ 4 用户
│  ├─ 1 列出用户
│  ├─ 2 添加用户
│  ├─ 3 启用用户
│  ├─ 4 禁用用户
│  └─ 5 删除用户
├─ 5 配置与网络
│  ├─ 1 路由
│  │  ├─ 1 列出路由规则
│  │  ├─ 2 添加路由规则
│  │  ├─ 3 编辑路由规则
│  │  ├─ 4 删除路由规则
│  │  └─ 5 调整路由顺序
│  ├─ 2 DNS
│  │  ├─ 1 查看 DNS
│  │  └─ 2 导入 DNS 配置
│  ├─ 3 配置
│  │  ├─ 1 查看配置
│  │  ├─ 2 导入完整配置
│  │  └─ 3 恢复中断事务
│  ├─ 4 证书
│  │  ├─ 1 列出证书
│  │  ├─ 2 导入证书
│  │  ├─ 3 签发证书
│  │  ├─ 4 续期证书
│  │  └─ 5 模拟证书续期
│  └─ 5 防火墙
│     ├─ 1 查看防火墙规则
│     ├─ 2 应用防火墙规则
│     └─ 3 移除防火墙规则
├─ 6 服务与日志
│  ├─ 1 查看服务状态
│  ├─ 2 启动服务
│  ├─ 3 停止服务
│  ├─ 4 重启服务
│  ├─ 5 查看最近 50 行日志
│  └─ 6 验证运行配置
├─ 7 内核安装、更新与备份
│  ├─ 1 安装 Xray 内核
│  ├─ 2 更新 Xray 内核
│  ├─ 3 更新 Geo 数据
│  ├─ 4 创建配置备份
│  ├─ 5 列出备份
│  ├─ 6 从指定备份恢复
│  ├─ 7 回滚到最近备份
│  └─ 8 卸载 Xray
├─ 8 工具
│  ├─ 1 生成 UUID
│  ├─ 2 查询端口
│  ├─ 3 生成密码
│  ├─ 4 生成 Short ID
│  ├─ 5 生成 X25519 密钥
│  ├─ 6 查看 Xray 内核版本
│  ├─ 7 查看 Xray 内核帮助
│  └─ 8 生成 VLESS 加密配置
├─ 9 一键部署
│  ├─ 1 独立节点（入站编号见下表）
│  ├─ 2 线路机（入站编号见下表）
│  ├─ 3 落地机
│  │  ├─ 1 Trojan + TLS
│  │  └─ 2 SOCKS5（已有加密隧道）
│  └─ 4 引导创建节点（已部署主机，入站编号见下表）
└─ 0 退出
```

### 客户端入站选项

表中的编号是进入对应向导后输入的数字。例如 `9 → 2 → 3` 在线路机选择 VLESS REALITY + Vision，`9 → 4 → 2` 在已部署的主机上选择同一模板。

| 入站模板 | 独立节点 `9 → 1` / 线路机 `9 → 2` | 创建节点 `9 → 4` |
|---|---|---|
| VLESS + TLS | `1` | `1` |
| SOCKS5 | `2`（本机） | `6` |
| VLESS REALITY + Vision | `3` | `2` |
| Shadowsocks 2022 | `4` | `3` |
| Trojan + TLS | `5` | `4` |
| VMess + TLS | `6` | `5` |
| HTTP | `7`（本机代理） | `7` |
| VLESS + XHTTP + TLS | `8` | `8` |

VLESS、Trojan 和 VMess 的 TLS 模板会询问传输方式。`1` 为 RAW（默认），`2` 为 WebSocket，`3` 为 gRPC。VLESS + TLS 还提供 `4` XHTTP，直接选用 VLESS + XHTTP + TLS 模板会跳到传输路径提示。证书要求见[选择协议和证书](#选择协议和证书)。在 `9 → 4` 创建 TLS 节点时，需要填写已导入的证书名和域名。

在菜单按 `0` 返回上一级，在主菜单按 `0` 退出，输入 `?` 刷新当前菜单。结果页用 `n` 和 `p` 翻页，按 Enter 或输入 `0` 返回。实时日志用 Ctrl+C 返回。可用 `NO_COLOR=1 bash xrayctl.sh` 关闭颜色，或用 `TERM=dumb bash xrayctl.sh` 切换成逐行显示。

## 日常管理

| 要做的事 | 菜单路径 |
|---|---|
| 查看或添加节点 | `2 → 1` 查看列表，`9 → 4` 打开新增向导，`2 → 2` 导入节点 JSON |
| 在线路机管理落地机 | `3 → 1` 查看落地出站，`3 → 2` 用出站 JSON 更换，`3 → 3` 删除落地出站并阻断相关流量 |
| 管理全部出站 | 主菜单 `3`「出站与落地机」。`3 → 5` 列出出站，`3 → 6` 添加，`3 → 7` 编辑，`3 → 8` 删除，`3 → 9` 设置默认出站 |
| 管理路由 | `5 → 1` 打开路由菜单 |
| 查看或添加用户 | `4 → 1` 输入节点名。`4 → 2` 输入节点名和新用户名 |
| 导出客户端连接信息 | `2 → 8` 生成链接，`2 → 9` 生成二维码。输入节点名和用户名，例如 `node1 default` |
| 检查服务 | `6 → 1` 查看状态，`6 → 5` 查看最近 50 行日志 |
| 备份或恢复配置 | `7 → 4` 创建备份，`7 → 5` 查备份编号，`7 → 6` 按编号恢复 |

首次部署前，各列表显示零项，可以在列表页按 `9` 开始部署。落地机本身也可以从 `3 → 4` 进入部署向导。二维码依赖本机的 `qrencode`。VMess 可用 `sudo bash xrayctl.sh info node1 --show-secret` 查看参数并手动填入客户端。连接链接、二维码和带密钥的输出都应妥善保管。

## 命令行用法

`bash xrayctl.sh help` 查看命令列表，`bash xrayctl.sh help add` 或 `bash xrayctl.sh help init` 查看具体参数。已通过菜单部署的主机可直接使用下方的日常管理命令。

### 安装内核并创建首个节点

在准备通过命令行部署的新主机上，安装依赖和固定版本的官方 Xray 内核。[Xray-core Releases](https://github.com/XTLS/Xray-core/releases)

```bash
sudo apt-get update
sudo apt-get install -y jq curl ca-certificates unzip openssl iproute2 util-linux
sudo bash xrayctl.sh install --version v26.11.9
```

离线安装时可在 `install` 命令追加 `--archive ZIP --sha256 HEX`。

下面以 **VLESS + XHTTP + TLS** 为例。将证书路径和 `proxy.example.com` 替换为自己的值。示例导入已有证书。如需签发，先安装 `certbot`，再用 `help cert` 查看参数。

```bash
sudo bash xrayctl.sh cert import tls1 --chain /path/fullchain.pem --key /path/privkey.pem
sudo bash xrayctl.sh init standalone node1 --protocol vless --transport xhttp \
  --listen 0.0.0.0 --port 443 --path /xray --cert tls1 --domain proxy.example.com
sudo bash xrayctl.sh test
sudo bash xrayctl.sh url node1 default
```

`init` 用于安装后的初始配置。已有节点时用 `add` 新增节点，例如在空闲的 TCP 8443 上添加 Shadowsocks 2022。

```bash
sudo bash xrayctl.sh add ss1 --protocol shadowsocks --listen 0.0.0.0 \
  --port 8443 --host proxy.example.com
sudo bash xrayctl.sh url ss1 default
```

用 `help add` 查阅 REALITY 的 `--target`、gRPC 的 `--service-name` 等协议参数。

<details>
<summary>使用命令行部署双 VPS（已有加密隧道）</summary>

先在两台主机上安装 Xray。假设落地机的隧道 IP 是 `10.50.0.2`，线路机的隧道 IP 是 `10.50.0.1`。在落地机创建认证 SOCKS5，并从链接中取得默认用户的密码。

```bash
sudo bash xrayctl.sh init exit exit-socks --listen 10.50.0.2 --source 10.50.0.1/32
sudo bash xrayctl.sh url exit-socks default
```

在线路机将上游配置保存为 `/root/exit.json`，替换示例密码，并执行 `sudo chmod 600 /root/exit.json`。

```json
{
  "protocol": "socks",
  "settings": {
    "servers": [
      {
        "address": "10.50.0.2",
        "port": 1080,
        "users": [{"user": "default", "pass": "REPLACE_WITH_PASSWORD"}]
      }
    ]
  }
}
```

在线路机为自己的域名导入证书 `tls1`，再运行以下命令，将生成的线路机链接导入客户端。

```bash
sudo bash xrayctl.sh init relay entry --upstream /root/exit.json --protocol vless \
  --transport xhttp --listen 0.0.0.0 --port 443 --path /xray \
  --cert tls1 --domain proxy.example.com
sudo bash xrayctl.sh url entry default
```

使用 Trojan + TLS 作为上游时，可用一键部署向导，或根据 `help init` 配置证书和上游 JSON。已有业务配置时，可以用 `outbound add`、`outbound default` 和 `route add` 配置转发。

</details>

### 常用命令

在表中的命令前加上 `sudo bash xrayctl.sh`。将示例中的节点名、用户名、版本或备份编号替换为实际值。

| 用途 | 命令 |
|---|---|
| 节点 | `list`、`info node1`、`edit node1 --host proxy.example.com`、`disable node1`、`enable node1`、`delete node1` |
| 用户与连接 | `user add node1 alice`、`user list node1`、`url node1 alice`、`qr node1 alice` |
| 出站、路由、DNS | `outbound list upstream`、`outbound add exit --json FILE`、`outbound remove-upstream`、`route add --json FILE`、`dns edit --json FILE` |
| 证书 | `cert list`、`cert issue proxy.example.com --email admin@example.com`、`cert renew` |
| 服务与诊断 | `status`、`start`、`stop`、`restart`、`log --lines 100`、`test`、`doctor` |
| 备份与恢复 | `backup`、`backups`、`restore BACKUP_ID`、`rollback`、`config recover` |
| 更新与卸载 | `update core --version TAG`、`update geo --version TAG`、`uninstall --yes` |
| 可选防火墙 | `firewall apply 1080 --allow 10.50.0.1/32`、`firewall show`、`firewall remove --yes` |

改动会先验证和备份，提交失败时尝试回滚。运行配置在 `/usr/local/etc/xray/config.json`，状态和备份在 `/var/lib/xrayctl`。卸载会保留配置和备份，备份含凭据。防火墙命令只管理本工具的 nftables 表。需要规则在重启后继续生效时，请纳入主机的 nftables 持久化配置。

`outbound remove-upstream` 只操作线路机的本地配置。它在一次提交中删除 `upstream`，将指向它的路由改为 `block`，并保留客户端节点和用户。如果只是更换落地机，可用 `outbound edit upstream --json FILE` 更新出站配置，沿用已有路由。

## 支持的协议

| 协议 | 入站模板 | 客户端连接信息 |
|---|---|---|
| VLESS | TLS，支持 RAW、WebSocket、XHTTP 和 gRPC。RAW 可选 Vision | 链接、二维码 |
| VLESS REALITY | RAW + Vision，自动生成密钥和 Short ID | 链接、二维码 |
| Trojan | TLS，支持 RAW、WebSocket 和 gRPC | 链接、二维码 |
| VMess | TLS，支持 RAW、WebSocket 和 gRPC | 手动填写客户端参数 |
| Shadowsocks 2022 | TCP，`2022-blake3-aes-128-gcm`，支持多用户 | 链接、二维码 |
| SOCKS5、HTTP | 密码认证，默认监听回环地址 | 链接、二维码 |

- REALITY 需要一个服务器可访问的 TLS 目标，支持 TLS 1.3 和 HTTP/2。向导会另外询问客户端实际连接的服务器域名或 IP。[REALITY 目标说明](https://github.com/XTLS/REALITY#readme)
- Shadowsocks 2022 客户端需支持 AEAD-2022 多用户认证。
- Hysteria、WireGuard 等可通过 `add TAG --json FILE` 或 `outbound add TAG --json FILE` 导入所选内核支持的原生配置。将 JSON 文件权限设为 `600`。

## 技术栈

| 技术 | 在 Xrayctl 中的用途 |
|---|---|
| Bash、Debian 13 | 运行安装部署脚本、命令行和数字菜单 |
| Xray-core、systemd | 处理代理流量，管理 Xray 服务和日志 |
| JSON、jq、flock | 生成和修改配置，对并发写入加锁 |
| curl、unzip、SHA-256 | 下载、解压和校验内核发布包 |
| OpenSSL | 检查证书、匹配私钥并生成随机凭据 |
| Certbot、Let’s Encrypt（可选） | 用 ACME HTTP-01 签发和续期 TLS 证书 |
| nftables、qrencode（可选） | 分别用于管理端口访问规则、在本机生成连接二维码 |

## 致谢

感谢 XTLS、Certbot 和 Let’s Encrypt 的维护者与贡献者，提供代理内核、配置文档和证书签发工具与服务。[Xray-core](https://github.com/XTLS/Xray-core) · [Xray 配置文档](https://xtls.github.io/en/config/) · [Certbot](https://eff-certbot.readthedocs.io/en/stable/using.html) · [Let’s Encrypt](https://letsencrypt.org/)

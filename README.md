# Xrayctl v1.0.0 — 本地管理工具

本源码包是 v1.0.0 目标版本的实现与本地测试版，尚未经过独立安全审计和真实 VPS 全流程验收，不应视为已达到生产稳定发布条件。

## 快速开始

管理工具是单文件 `xrayctl.sh`，可免安装运行。以下示例均在脚本所在目录执行。

| 部署方式   | 流量路径                             | 配置入口 |
| ---------- | ------------------------------------ | -------- |
| 独立服务器 | 客户端 → Xray 服务器 → 互联网      | 在单台服务器上运行独立节点向导。 [面板步骤](#通过面板部署独立节点) [初始化命令](#初始化部署) |
| 双 VPS     | 客户端 → 线路机 → 落地机 → 互联网 | 先在落地机运行向导，再把连接链接粘贴到线路机向导。 [面板步骤](#通过面板配置双-vps) [初始化命令](#初始化部署) |

## 交互式面板指南

在终端运行以下命令打开面板。

```bash
bash xrayctl.sh
```

`bash xrayctl.sh menu` 也可打开面板。打开面板无需 root。部署或管理 Xray 服务时，运行 `sudo bash xrayctl.sh` 打开面板。标准输入来自管道或普通文件时，脚本会显示命令帮助。

```text
Xrayctl 1.0.0
1. 基础与诊断
2. 节点
3. 用户
4. 配置与网络
5. 服务与日志
6. 内核安装、更新与备份
7. 工具
8. 引导创建节点
9. 一键部署
0. 退出
输入数字选择，输入 ? 重显菜单，也可直接输入命令。
xrayctl>
```

### 通过数字执行操作

输入编号后按 Enter。下表的 `→` 表示依次输入各个数字，每次都按 Enter。操作完成后停留在当前菜单。输入 `?` 重新显示当前菜单，在子菜单输入 `0` 返回上一级，在主菜单输入 `0` 退出。

| 从主菜单输入    | 执行的操作               | 参数                                                 |
| --------------- | ------------------------ | ---------------------------------------------------- |
| `1 → 2`      | 检查系统和依赖           | —                                                   |
| `2 → 1`      | 列出节点                 | —                                                   |
| `2 → 3`      | 查看某个节点             | 输入节点名，例如 `node1`                           |
| `2 → 8`      | 生成节点连接链接         | 输入节点名和用户名，例如 `node1 default`           |
| `2 → 10`     | 导入原生节点配置         | 输入 `node1 --json /root/node.json`                |
| `3 → 2`      | 添加用户                 | 输入节点名和用户名，例如 `node1 alice`             |
| `4 → 2 → 1` | 列出路由规则             | —                                                   |
| `5 → 1`      | 查看 Xray 服务状态       | —                                                   |
| `5 → 5`      | 查看最近 50 行 Xray 日志 | —                                                   |
| `6 → 1`      | 安装 Xray 内核并启用服务 | 先[准备依赖](#安装官方内核)，再按提示输入实际版本标签 |
| `6 → 4`      | 备份当前配置             | —                                                   |
| `7 → 2`      | 查询端口监听             | 输入端口号，例如 `443`                             |
| `9 → 1`      | 一键部署独立节点         | 按向导填写入站及证书信息 |
| `9 → 2`      | 一键部署线路机           | 按向导粘贴落地机连接链接并设置入站 |
| `9 → 3`      | 一键部署落地机           | 按向导设置连接方式和允许的线路机来源 |

选中操作后，按提示只填写参数，无需再输入命令名。用空格分隔多个参数，带空格的路径请加引号。参数提示标有「留空取消」时，直接回车即可取消。删除、恢复、回滚或卸载等操作有确认提示，输入 `yes` 执行，直接回车取消。

### 用向导创建节点

从主菜单输入 `8`，或依次输入 `2 → 2`。以下是创建本机 SOCKS 节点的输入顺序。

1. 节点名输入 `local-socks`。
2. 协议输入 `socks`。
3. 端口输入 `1080`。
4. 监听地址直接回车，使用默认地址 `127.0.0.1`。
5. 用于生成链接的地址可以留空，直接回车。
6. 确认创建时输入 `yes`。

创建成功后，主菜单输入 `2 → 1` 查看列表。如果当前已在「节点」子菜单，输入 `1` 即可。

创建 TLS 节点前，从主菜单依次输入 `4 → 5 → 2` 导入已有证书。按提示输入 `tls1 --chain /path/fullchain.pem --key /path/privkey.pem`，替换为实际证书和私钥路径。返回主菜单后输入 `8`，选用 `vless`、`trojan` 或 `vmess`，按提示输入已导入的证书名 `tls1` 和证书对应的域名。

在主菜单也可以直接输入 `help add` 等命令查看用法。

### 通过面板部署独立节点

在 Debian 13 上运行 `sudo bash xrayctl.sh`。主菜单输入 `9` 进入「一键部署」，再输入 `1` 进入「独立节点 · 选择入站」。选择 `1` 部署 VLESS + TLS + Vision，或选择 `2` 部署本机 SOCKS5，然后按提示填写节点信息。节点名默认 `node1`。VLESS 默认监听 `0.0.0.0:443`，可修改监听地址和端口。本机 SOCKS5 监听 `127.0.0.1`，默认端口 `1080`。

选择 TLS 时填写实际域名，然后选择用 Certbot 自动签发并导入、填写已有证书链和私钥的路径，或者使用已导入的证书。自动签发需要域名的公开 DNS 记录指向当前服务器，且服务器的 TCP 80 端口可供 Certbot 使用并允许公网访问。 [Certbot 独立模式](https://eff-certbot.readthedocs.io/en/stable/using.html#standalone)

未安装内核时，按提示选择固定版本，默认 `v26.11.9`。已有 xrayctl 管理的初始配置时，向导复用已安装内核。查看部署预览后输入 `yes`，向导会用 Debian 软件源安装缺失的依赖并完成本机部署。部署完成后使用终端显示的连接链接，或从「节点」和「用户」子菜单继续管理。

### 通过面板配置双 VPS

在两台服务器上分别运行 `sudo bash xrayctl.sh`。先完成落地机，再配置线路机。

1. 在落地机输入 `9 → 3`，打开链路菜单。节点名默认 `exit-node`。选择 `1` 使用 Trojan + TLS，填写允许的线路机来源 IP 或 CIDR、落地机域名和证书信息。若线路机通过 NAT 访问，来源填写落地机实际看到的出口 IP。线路机需能访问落地机的部署端口（默认 `443`），并信任落地机的证书链。已有加密隧道时可选择 `2` 部署认证 SOCKS5，填写落地机的隧道监听地址和线路机的隧道来源，默认端口 `1080`。 [Xray TLS 配置](https://xtls.github.io/en/config/transports/tls.html)
2. 输入 `yes` 确认部署，复制落地机生成的连接链接。链接含认证凭据，请通过可信渠道传给线路机。
3. 在线路机输入 `9 → 2`，选择 `1` 部署 VLESS + TLS + Vision，或选择 `2` 部署本机 SOCKS5。节点名默认 `entry`。按提示粘贴落地机链接，粘贴内容不回显。填写本机入站信息后输入 `yes`，向导会生成上游配置并添加路由。客户端使用线路机部署后显示的连接链接。

向导适用于首次部署和 xrayctl 管理的初始配置。已有业务配置的主机可通过「出站」和「路由」菜单手动组网。系统防火墙仍可在落地机通过 `4 → 6 → 2` 按需设置。 [手动配置命令](#双-vps出站路由和-dns) [防火墙用法](#防火墙可选默认不碰)

## 命令行指南

在终端直接运行 `bash xrayctl.sh <命令> [参数]`。下列命令可查看帮助、检查环境和查看版本。

```bash
bash xrayctl.sh help
bash xrayctl.sh help add
bash xrayctl.sh doctor
bash xrayctl.sh version
```

### 安装官方内核

目标为 Debian 13 amd64，内核下载也支持 arm64。脚本的 `install` 命令部署 Xray 内核并启用 systemd 服务。部署和管理 Xray 服务需要 root，请在 root shell 中执行相应示例或在命令前加 `sudo`。Xray 服务使用专用 `xray` 用户。

```bash
apt update
apt install -y jq curl ca-certificates unzip openssl iproute2 util-linux
```

按需安装 `certbot`（签发和续期）、`nftables`（防火墙）和 `qrencode`（终端二维码）。Debian 的 Certbot 自身依赖 Python。

在 https://github.com/XTLS/Xray-core/releases 选择经过自己确认的正式版本（不要使用不固定的 latest）。将下列 `vX.Y.Z` 替换为实际标签：

```bash
bash xrayctl.sh install --version vX.Y.Z
bash xrayctl.sh version
bash xrayctl.sh status
bash xrayctl.sh test
```

下载官方 ZIP 和 `.dgst`，强制 HTTPS 验证及 HTTPS 重定向，核对 SHA256，仅提取三个指定成员；可附加 `--sha256` 固定独立可信摘要。离线方式：`bash xrayctl.sh install --version vX.Y.Z --archive /root/Xray-linux-64.zip --sha256 <可信的64位十六进制摘要>`。摘要不能代替发布者签名；未实现签名链验证。安装成功时没有任何入站。安装失败尝试清理已创建文件，专用用户及状态目录可能保留；掉电时首次安装仍可能留有部分文件。

### 初始化部署

`init` 将模板应用到内核安装后尚未修改的初始配置。模板提交后，仍可用通常的节点、用户、出站和路由命令增删配置。TLS 示例中的 `tls1` 为已导入证书，`proxy.example.com` 为证书覆盖的实际域名。 [导入证书](#建立-tls-节点)

**独立节点。** 在单台服务器执行以下命令，创建客户端使用的入站和认证用户。流量经 `direct` 出站连接目标。

```bash
bash xrayctl.sh init standalone node1 --protocol vless --port 443 --listen 0.0.0.0 --cert tls1 --domain proxy.example.com --vision
```

**落地机。** 使用 `--cert` 和 `--domain` 可配置 Trojan + TLS，默认端口为 `443`。`--source` 指定允许访问的线路机 IP 或 CIDR，并与监听地址使用同一 IP 版本。将下列示例中的来源和域名替换为实际值。

```bash
bash xrayctl.sh init exit exit-tls --listen 0.0.0.0 --source 203.0.113.4/32 --cert tls1 --domain exit.example.com
bash xrayctl.sh url exit-tls default
```

在已有加密隧道上也可用 SOCKS5 模板。监听地址和线路机来源须使用相同 IP 版本的 RFC 1918 私有 IPv4 地址或 IPv6 唯一本地地址，来源可填写完全位于相应私网地址段的 CIDR。默认端口为 `1080`，`--user` 可指定用户名，默认 `default`。两个模板均按来源允许转发到 `direct`，拦截该入站的其他来源。SOCKS5 密码用于认证，传输加密由隧道提供。

```bash
bash xrayctl.sh init exit exit-socks --listen 10.50.0.2 --source 10.50.0.1/32
bash xrayctl.sh url exit-socks default
```

如需让系统防火墙也限制到此端口的 TCP 连接，可按需应用 nftables 规则。 [防火墙用法](#防火墙可选默认不碰)

```bash
bash xrayctl.sh firewall apply 1080 --allow 10.50.0.1/32
```

**线路机。** 使用落地机地址和凭据准备原生出站 JSON，保存为权限为 `600` 的文件。模板在一次配置事务中创建客户端入站和 `upstream` 出站，并仅将该入站的流量路由到上游。未命中路由时使用默认直连。 [出站 JSON 示例](#双-vps出站路由和-dns)

```bash
bash xrayctl.sh init relay entry --upstream /root/exit.json --protocol vless --port 443 --listen 0.0.0.0 --cert tls1 --domain proxy.example.com --vision
```

独立节点和线路机共用 `add` 的入站选项。运行 `bash xrayctl.sh help init` 查看初始化参数。

### 支持的协议

| 入站模板     | 传输和安全层                                 | 连接链接和二维码 |
| ------------ | -------------------------------------------- | ---------------- |
| VLESS        | RAW、WebSocket、XHTTP + TLS。RAW 可选 Vision | 支持             |
| Trojan       | RAW、WebSocket + TLS                         | 支持             |
| VMess        | RAW、WebSocket + TLS                         | 使用客户端配置   |
| SOCKS5、HTTP | 带密码认证，默认监听回环地址                 | 支持             |

可用 `--json` 导入当前 Xray 内核支持的原生配置，例如 Shadowsocks、Hysteria、WireGuard 和 REALITY 传输安全配置。可用 `bash xrayctl.sh help add` 查看模板参数。

#### 建立 TLS 节点

证书可由已有 CA 证书导入，也可用 Certbot 独立签发（域名正确解析、80 端口可用且允许入站才可签发）。不要把私钥放在可公开读取的位置。

```bash
bash xrayctl.sh cert issue proxy.example.com --email admin@example.com
bash xrayctl.sh cert import tls1 --chain /etc/letsencrypt/live/proxy.example.com/fullchain.pem --key /etc/letsencrypt/live/proxy.example.com/privkey.pem
bash xrayctl.sh cert list
bash xrayctl.sh add node1 --protocol vless --port 443 --listen 0.0.0.0 --cert tls1 --domain proxy.example.com --vision
bash xrayctl.sh list
bash xrayctl.sh info node1
bash xrayctl.sh url node1 default
bash xrayctl.sh qr node1 default
```

替换示例域名和邮件。监听地址默认为回环；明确需要外部连接才选择外部监听地址。上述模板为 RAW + TLS + Vision。XHTTP 使用 `--transport xhttp --path /your-path`，不加 `--vision`。WS 使用 `--transport ws`。证书验证由客户端执行，工具不生成跳过验证的 URI。`--host` 应与 TLS 的 SNI 一致；不同 SNI、Nginx 反代等复杂设置需要手工配置客户端。导入证书只检查可读取性、有效期及私钥匹配，不替代 CA 链和域名校验。续期执行 `bash xrayctl.sh cert renew` 后，导入新名称，再通过 `edit --json` 修改证书路径；不自动替换私钥或重启。

### 用户与节点操作

```bash
bash xrayctl.sh user add node1 alice
bash xrayctl.sh user list node1
bash xrayctl.sh url node1 alice
bash xrayctl.sh user disable node1 alice
bash xrayctl.sh user enable node1 alice
bash xrayctl.sh user delete node1 alice
bash xrayctl.sh disable node1
bash xrayctl.sh enable node1
bash xrayctl.sh edit node1 --host proxy.example.com
bash xrayctl.sh delete node1
```

最后一个启用用户不能直接删除/禁用，先禁用节点。修改监听、端口及协议等可用 `edit TAG --json FILE` 替换该入站。导入 JSON 文件权限不得宽于 600；内容是 Xray 原生 JSON 对象而非完整配置。不会把秘密放进参数（密钥/URL 显式导出除外）。配置详情默认按已知字段脱敏，任意自定义字段可能带有秘密，不应将输出直接公开。禁用节点不删除数据。配置备份含秘密，必须妥善保管。

### 双 VPS、出站、路由和 DNS

线路机与落地机均可直接运行相同版本的 `xrayctl.sh`。初始配置可使用部署模板。以下是已配置主机的手动组网示例，使用已建立且可达的加密隧道。 [部署模板](#初始化部署)

落地机：例如隧道地址 10.50.0.2（按实际替换）：

```bash
bash xrayctl.sh add exit-socks --protocol socks --listen 10.50.0.2 --port 1080 --allow-cleartext --host 10.50.0.2
bash xrayctl.sh url exit-socks default
```

在线路机上将以下内容保存到 `/root/exit.json`，替换地址、用户名和密码，再执行 `chmod 600 /root/exit.json`。

```json
{
  "protocol": "socks",
  "settings": {
    "servers": [
      {
        "address": "10.50.0.2",
        "port": 1080,
        "users": [{"user": "default", "pass": "REPLACE_WITH_GENERATED_PASSWORD"}]
      }
    ]
  }
}
```

确认连通性和凭据后，在管理工具中添加该出站。

```bash
bash xrayctl.sh outbound add exit --json /root/exit.json
bash xrayctl.sh outbound list
# 将 exit 放在首位作为默认出站；显式路由优先。
bash xrayctl.sh outbound default exit
bash xrayctl.sh route list
```

为单个入站指定出站时，将以下 JSON 保存为权限为 `600` 的文件，替换对应 tag，再执行 `bash xrayctl.sh route add --json FILE`。

```json
{"type":"field","inboundTag":["node1"],"outboundTag":"exit"}
```

路由序号从 1 开始，可用 `bash xrayctl.sh route move 3 1` 调整顺序。删除仍被路由引用的入站或出站会失败。DNS 配置可保存为权限为 `600` 的文件，再用 `bash xrayctl.sh dns edit --json FILE` 导入。

```json
{"servers":["1.1.1.1","8.8.8.8"],"queryStrategy":"UseIPv4"}
```

高级协议（REALITY、Shadowsocks、Hysteria、WireGuard 等）使用对应版本 Xray 官方原生 JSON，通过 `add --json`、`outbound add --json` 或 `config import --json` 导入，不提供完整引导、密钥组合或 URL 生成器。内核版本决定实际协议支持。完整配置导入会重置禁用/对外地址元数据。VMess 模板不提供 URI 导出。

### 服务、诊断、备份与回滚

```bash
bash xrayctl.sh start
bash xrayctl.sh stop
bash xrayctl.sh restart
bash xrayctl.sh status
bash xrayctl.sh log --lines 100
bash xrayctl.sh log --follow
bash xrayctl.sh test
bash xrayctl.sh doctor
bash xrayctl.sh port 443
bash xrayctl.sh backup
bash xrayctl.sh backups
bash xrayctl.sh restore BACKUP_ID
bash xrayctl.sh rollback
bash xrayctl.sh config recover
```

配置事务通过文件锁、同目录原子替换、候选配置以 xray 用户运行内核测试、持久化旧配置与中断日志、服务重启检查、失败恢复。若原服务未启动，修改不会启动它。检测到外部修改运行配置时拒绝覆盖。异常中断后显式执行 `config recover`，没有开机自动恢复 hook。active 检查不是端到端连通验证；仍需实际客户端测试。配置备份包含状态和原生配置，不含证书文件、内核和防火墙，不是完整机器备份。证书和备份应另行加密保存。

### 防火墙（可选，默认不碰）

`bash xrayctl.sh firewall apply 1080 --allow 10.50.0.1/32` 创建/替换专属 `inet xrayctl_guard` 表，仅限制指定 TCP 端口，其他流量保持原规则；可重复 `--allow` 添加 CIDR。先确认没有同名外部表、该端口不是 SSH 或其他重要服务、已有防火墙配置允许所需流量。它不负责打开系统防火墙、UDP 或云平台安全组。不保证重启持久化，默认不自动应用；在正式公网部署中应使用独立的持久防火墙。`bash xrayctl.sh firewall show` / `bash xrayctl.sh firewall remove --yes`。卸载不删除该表，需显式移除。

### 更新与卸载 Xray

```bash
bash xrayctl.sh update core --version vX.Y.Z
bash xrayctl.sh update geo --version vX.Y.Z
bash xrayctl.sh uninstall --yes
```

core 更新包括同一发布包的 Geo；geo 更新只更换 Geo。固定版本下载、摘要核对、持久化旧文件、中断日志、失败恢复。成功更新后的旧文件保存在 `/var/lib/xrayctl/versions/`，暂未提供独立的历史内核回滚命令；`rollback` 只处理配置。卸载 Xray 保留用户、配置、状态和备份；目前不支持卸载后无缝重新接管，需手工迁移。没有自动更新、遥测或推广。

更新管理脚本时，直接运行已审核的新版 `xrayctl.sh`。

## Xray 服务与管理数据的路径

- `/usr/local/bin/xray`：官方内核
- `/usr/local/etc/xray/config.json`：运行配置（root:xray 0640）
- `/usr/local/etc/xray/certs`：导入证书（私钥 root:xray 0640）
- `/usr/local/share/xray`：Geo 文件
- `/var/lib/xrayctl`：状态、备份、事务日志（0700）
- `/etc/systemd/system/xray.service`：服务，独立用户和最小能力集，日志使用 journal

## 验证范围

Debian 13 amd64 容器使用 Xray-core `v26.11.9`、jq 1.7 和 systemd 257，验证了官方内核安装与校验、更新和卸载、服务启停、备份回滚、证书导入、二维码及 nftables 规则。SOCKS5 和 HTTP 通过认证回环请求，VLESS RAW/Vision、WS、XHTTP、Trojan WS 和 VMess RAW 通过配置校验和 TLS 握手。18 项 Bash 引擎回归测试通过。

一键部署向导仍待 Debian 13 实机验收。Certbot 签发和续期、TLS 模板与原生 JSON 协议的客户端联调、跨主机及公网 VPS 验收仍待验证。

参考：官方 [Xray 配置文档](https://xtls.github.io/en/config/)、[Xray-core Releases](https://github.com/XTLS/Xray-core/releases)、[官方安装脚本](https://github.com/XTLS/Xray-install)。

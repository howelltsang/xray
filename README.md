# Xrayctl v1.0.0 — 本地管理工具

本源码包是 v1.0.0 目标版本的实现与本地测试版，尚未经过独立安全审计和真实 VPS 全流程验收，不应视为已达到生产稳定发布条件。参考 233boy 的 CLI 操作方式，独立编写，没有使用其管理脚本或在线服务。

## 1. 安装管理工具（不安装内核）

目标为 Debian 13 amd64。内核下载也支持 arm64。管理工具由单文件 `xrayctl.sh` 提供，使用 Bash 和 Debian 命令行工具，通过 `jq` 处理 JSON。安装和管理需要 root，Xray 服务使用专用 `xray` 用户。

```bash
apt update
apt install -y jq curl ca-certificates unzip openssl iproute2 util-linux
bash xrayctl.sh help
bash xrayctl.sh doctor
sudo bash xrayctl.sh install-tool
xrayctl help
```

按需安装 `certbot`（签发和续期）、`nftables`（防火墙）和 `qrencode`（终端二维码）。Debian 的 Certbot 自身依赖 Python。直接运行 `bash xrayctl.sh` 可打开菜单。使用 `sudo bash xrayctl.sh install-tool --replace` 更新管理工具，已有的 Xray 服务和状态仍从原路径读取。

## 2. 安装官方内核

在 https://github.com/XTLS/Xray-core/releases 选择经过自己确认的正式版本（不要使用不固定的 latest）。将下列 `vX.Y.Z` 替换为实际标签：

```bash
xrayctl install --version vX.Y.Z
xrayctl version
xrayctl status
xrayctl test
```

下载官方 ZIP 和 `.dgst`，强制 HTTPS 验证及 HTTPS 重定向，核对 SHA256，仅提取三个指定成员；可附加 `--sha256` 固定独立可信摘要。离线方式：`xrayctl install --version vX.Y.Z --archive /root/Xray-linux-64.zip --sha256 <可信的64位十六进制摘要>`。摘要不能代替发布者签名；未实现签名链验证。安装成功时没有任何入站。安装失败尝试清理已创建文件，专用用户及状态目录可能保留；掉电时首次安装仍可能留有部分文件。

## 3. 支持的协议

| 入站模板 | 传输和安全层 | 连接链接和二维码 |
|---|---|---|
| VLESS | RAW、WebSocket、XHTTP + TLS。RAW 可选 Vision | 支持 |
| Trojan | RAW、WebSocket + TLS | 支持 |
| VMess | RAW、WebSocket + TLS | 使用客户端配置 |
| SOCKS5、HTTP | 带密码认证，默认监听回环地址 | 支持 |

可用 `--json` 导入当前 Xray 内核支持的原生配置，例如 Shadowsocks、Hysteria、WireGuard 和 REALITY 传输安全配置。可用 `xrayctl help add` 查看模板参数。

### 建立 TLS 节点

证书可由已有 CA 证书导入，也可用 Certbot 独立签发（域名正确解析、80 端口可用且允许入站才可签发）。不要把私钥放在可公开读取的位置。

```bash
xrayctl cert issue proxy.example.com --email admin@example.com
xrayctl cert import tls1 --chain /etc/letsencrypt/live/proxy.example.com/fullchain.pem --key /etc/letsencrypt/live/proxy.example.com/privkey.pem
xrayctl cert list
xrayctl add node1 --protocol vless --port 443 --listen 0.0.0.0 --cert tls1 --domain proxy.example.com --vision
xrayctl list
xrayctl info node1
xrayctl url node1 default
xrayctl qr node1 default
```

替换示例域名和邮件。监听地址默认为回环；明确需要外部连接才选择外部监听地址。上述模板为 RAW + TLS + Vision。XHTTP 使用 `--transport xhttp --path /your-path`，不加 `--vision`。WS 使用 `--transport ws`。证书验证由客户端执行，工具不生成跳过验证的 URI。`--host` 应与 TLS 的 SNI 一致；不同 SNI、Nginx 反代等复杂设置需要手工配置客户端。导入证书只检查可读取性、有效期及私钥匹配，不替代 CA 链和域名校验。续期执行 `xrayctl cert renew` 后，导入新名称，再通过 `edit --json` 修改证书路径；不自动替换私钥或重启。

## 4. 用户与节点操作

```bash
xrayctl user add node1 alice
xrayctl user list node1
xrayctl url node1 alice
xrayctl user disable node1 alice
xrayctl user enable node1 alice
xrayctl user delete node1 alice
xrayctl disable node1
xrayctl enable node1
xrayctl edit node1 --host proxy.example.com
xrayctl delete node1
```

最后一个启用用户不能直接删除/禁用，先禁用节点。修改监听、端口及协议等可用 `edit TAG --json FILE` 替换该入站。导入 JSON 文件权限不得宽于 600；内容是 Xray 原生 JSON 对象而非完整配置。不会把秘密放进参数（密钥/URL 显式导出除外）。配置详情默认按已知字段脱敏，任意自定义字段可能带有秘密，不应将输出直接公开。禁用节点不删除数据。配置备份含秘密，必须妥善保管。

## 5. 双 VPS、出站、路由和 DNS

线路机与落地机均安装同一工具。建议 VPS 之间使用已部署的 WireGuard 等加密链路，或者经验证的 Xray TLS 出站；普通 SOCKS5 不加密。以下使用已建立且可达的加密隧道作为前提，工具不负责部署隧道。

落地机：例如隧道地址 10.50.0.2（按实际替换）：

```bash
xrayctl add exit-socks --protocol socks --listen 10.50.0.2 --port 1080 --allow-cleartext --host 10.50.0.2
xrayctl url exit-socks default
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
xrayctl outbound add exit --json /root/exit.json
xrayctl outbound list
# 将 exit 放在首位作为默认出站；显式路由优先。
xrayctl outbound default exit
xrayctl route list
```

为单个入站指定出站时，将以下 JSON 保存为权限为 `600` 的文件，替换对应 tag，再执行 `xrayctl route add --json FILE`。

```json
{"type":"field","inboundTag":["node1"],"outboundTag":"exit"}
```

路由序号从 1 开始，可用 `xrayctl route move 3 1` 调整顺序。删除仍被路由引用的入站或出站会失败。DNS 配置可保存为权限为 `600` 的文件，再用 `xrayctl dns edit --json FILE` 导入。

```json
{"servers":["1.1.1.1","8.8.8.8"],"queryStrategy":"UseIPv4"}
```

高级协议（REALITY、Shadowsocks、Hysteria、WireGuard 等）使用对应版本 Xray 官方原生 JSON，通过 `add --json`、`outbound add --json` 或 `config import --json` 导入，不提供完整引导、密钥组合或 URL 生成器。内核版本决定实际协议支持。完整配置导入会重置禁用/对外地址元数据。VMess 模板不提供 URI 导出。

## 6. 服务、诊断、备份与回滚

```bash
xrayctl start
xrayctl stop
xrayctl restart
xrayctl status
xrayctl log --lines 100
xrayctl log --follow
xrayctl test
xrayctl doctor
xrayctl port 443
xrayctl backup
xrayctl backups
xrayctl restore BACKUP_ID
xrayctl rollback
xrayctl config recover
```

配置事务通过文件锁、同目录原子替换、候选配置以 xray 用户运行内核测试、持久化旧配置与中断日志、服务重启检查、失败恢复。若原服务未启动，修改不会启动它。检测到外部修改运行配置时拒绝覆盖。异常中断后显式执行 `config recover`，没有开机自动恢复 hook。active 检查不是端到端连通验证；仍需实际客户端测试。配置备份包含状态和原生配置，不含证书文件、内核和防火墙，不是完整机器备份。证书和备份应另行加密保存。

## 7. 防火墙（可选，默认不碰）

`xrayctl firewall apply 1080 --allow 10.50.0.1/32` 创建/替换专属 `inet xrayctl_guard` 表，仅限制指定 TCP 端口，其他流量保持原规则；可重复 `--allow` 添加 CIDR。先确认没有同名外部表、该端口不是 SSH 或其他重要服务、已有防火墙配置允许所需流量。它不负责打开系统防火墙、UDP 或云平台安全组。不保证重启持久化，默认不自动应用；在正式公网部署中应使用独立的持久防火墙。`xrayctl firewall show` / `xrayctl firewall remove --yes`。卸载不删除该表，需显式移除。

## 8. 更新与卸载

```bash
xrayctl update core --version vX.Y.Z
xrayctl update geo --version vX.Y.Z
# 管理工具源码更新：在已审核的新目录
sudo bash xrayctl.sh install-tool --replace
xrayctl uninstall --yes
```

core 更新包括同一发布包的 Geo；geo 更新只更换 Geo。固定版本下载、摘要核对、持久化旧文件、中断日志、失败恢复。成功更新后的旧文件保存在 `/var/lib/xrayctl/versions/`，暂未提供独立的历史内核回滚命令；`rollback` 只处理配置。卸载保留管理工具、用户、配置、状态和备份；目前不支持卸载后无缝重新接管，需手工迁移。没有自动更新、遥测或推广。

## 9. 路径

- `/usr/local/bin/xrayctl`：管理命令软链接
- `/usr/local/lib/xrayctl/bin/xrayctl`：已安装的 Bash 脚本，root 所有
- `/usr/local/bin/xray`：官方内核
- `/usr/local/etc/xray/config.json`：运行配置（root:xray 0640）
- `/usr/local/etc/xray/certs`：导入证书（私钥 root:xray 0640）
- `/usr/local/share/xray`：Geo 文件
- `/var/lib/xrayctl`：状态、备份、事务日志（0700）
- `/etc/systemd/system/xray.service`：服务，独立用户和最小能力集，日志使用 journal

## 10. 验证范围

Debian 13 amd64 容器使用 Xray-core `v26.11.9`、jq 1.7 和 systemd 257，验证了官方内核安装与校验、管理工具替换、更新和卸载、服务启停、备份回滚、证书导入、二维码及 nftables 规则。SOCKS5 和 HTTP 通过认证回环请求，VLESS RAW/Vision、WS、XHTTP、Trojan WS 和 VMess RAW 通过配置校验和 TLS 握手。18 项 Bash 引擎回归测试通过。

Certbot 签发和续期、TLS 模板与原生 JSON 协议的客户端联调、跨主机及公网 VPS 验收仍待验证。

参考：官方 [Xray 配置文档](https://xtls.github.io/en/config/)、[Xray-core Releases](https://github.com/XTLS/Xray-core/releases)、[官方安装脚本](https://github.com/XTLS/Xray-install)。

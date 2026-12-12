# Xrayctl

面向 Debian 13 的 Xray 管理脚本，支持独立服务器、双 VPS、数字菜单和命令行。管理工具是单文件 `xrayctl.sh`，可直接运行。Xray 服务以独立的 `xray` 用户运行。

## 快速开始

在脚本所在目录运行 `sudo bash xrayctl.sh`，输入 `9` 进入「一键部署」。每选一个编号按一次 Enter。

| 用途 | 菜单路径 | 操作 |
|---|---|---|
| 独立服务器 | `9 → 1` | 选择入站协议并按提示填写信息 |
| 双 VPS | 落地机 `9 → 3`，线路机 `9 → 2` | 先部署落地机，再把生成的链接粘贴到线路机向导 |
| 添加节点 | `8` 或 `2 → 2` | 选择协议，填写参数并确认 |
| 查看节点与链接 | `2 → 1`、`2 → 8` | 列表或按节点名、用户名查询 |
| 查看服务与日志 | `5 → 1`、`5 → 5` | 检查服务状态或读取日志 |

输入 `0` 返回上一级，在主菜单输入 `0` 退出。`?` 重显当前菜单。只浏览菜单可用 `bash xrayctl.sh`，管理操作需要 `sudo`。

交互终端会在同一屏幕中切换菜单和结果页。结果页用 `n`、`p` 翻页，输入 `0` 或直接按 Enter 返回；实时日志用 Ctrl+C 返回。首页显示 Xray 服务状态。`NO_COLOR=1 bash xrayctl.sh` 可关闭颜色，`TERM=dumb bash xrayctl.sh` 可切换为逐行显示。

`2 → 1` 查看当前主机的节点。首次部署前，列表会显示「0 个节点」和一键部署入口。已有初始配置时，空列表会提供创建节点入口。

一键部署适用于裸机或由本脚本管理的初始配置。确认 `yes` 后，向导会按需安装依赖和指定版本的 Xray。TLS 可用已有证书或由 Certbot 签发。自动签发需要域名指向本机且 TCP 80 可达。[Certbot 独立模式](https://eff-certbot.readthedocs.io/en/stable/using.html#standalone)

独立节点（`9 → 1`）和线路机（`9 → 2`）使用同一份入站列表。选 `8` 直接部署 VLESS + XHTTP + TLS，选 `3` 部署 VLESS REALITY，选 `4` 部署 Shadowsocks 2022。选择 VLESS、Trojan 或 VMess 的 TLS 入站后，传输方式选 `3` 即可使用 gRPC。线路机还会询问落地机链接并自动配置转发。

双 VPS 可用 Trojan + TLS 直连两台服务器。落地机只转发允许来源的流量，线路机需要信任落地机证书并能访问节点端口。已有加密隧道时也可用认证 SOCKS5。生成的连接链接包含凭据。

## 支持的协议

| 协议 | 入站模板 | 连接链接和二维码 |
|---|---|---|
| VLESS | TLS（RAW、WebSocket、XHTTP、gRPC），RAW 可选 Vision | 支持 |
| VLESS REALITY | RAW + Vision，自动生成密钥和 Short ID | 支持 |
| Trojan | TLS（RAW、WebSocket、gRPC） | 支持 |
| VMess | TLS（RAW、WebSocket、gRPC） | 使用客户端配置 |
| Shadowsocks 2022 | TCP，`2022-blake3-aes-128-gcm`，支持多用户 | 支持 |
| SOCKS5、HTTP | 密码认证，默认监听回环地址 | 支持 |

Shadowsocks 2022 客户端需支持 AEAD-2022 多用户认证。gRPC 用于兼容现有客户端，Xray 官方建议新部署优先考虑 XHTTP。Hysteria、WireGuard 等可通过 `add TAG --json FILE` 或 `outbound add TAG --json FILE` 导入所用内核支持的原生配置。JSON 文件权限不得宽于 `600`。[Xray gRPC 文档](https://xtls.github.io/en/config/transports/grpc.html)

## 命令行指南

使用 `bash xrayctl.sh help` 查看命令，`bash xrayctl.sh help add` 查看节点参数。以下命令可在 Debian 13 上从终端安装固定版本的官方内核。

```bash
sudo apt-get update
sudo apt-get install -y jq curl ca-certificates unzip openssl iproute2 util-linux
sudo bash xrayctl.sh install --version v26.11.9
sudo bash xrayctl.sh test
```

选择内核时使用固定版本。离线安装可追加 `--archive ZIP --sha256 HEX`。证书签发和二维码分别需要 `certbot` 和 `qrencode`。[Xray-core Releases](https://github.com/XTLS/Xray-core/releases)

### 添加节点

将域名、端口和证书路径替换为实际值。`proxy.example.com` 是客户端连接的服务器域名。`target.example.com` 是 REALITY 使用的独立 TLS 目标，应能从服务器访问并支持 TLS 1.3 和 HTTP/2。[REALITY 目标说明](https://github.com/XTLS/REALITY#readme)

```bash
sudo bash xrayctl.sh add reality1 --protocol vless --security reality --listen 0.0.0.0 \
  --port 443 --target target.example.com --host proxy.example.com
sudo bash xrayctl.sh url reality1 default

sudo bash xrayctl.sh add ss1 --protocol shadowsocks --listen 0.0.0.0 --port 8443 \
  --host proxy.example.com
sudo bash xrayctl.sh url ss1 default

sudo bash xrayctl.sh cert import tls1 --chain /path/fullchain.pem --key /path/privkey.pem
sudo bash xrayctl.sh add grpc1 --protocol vless --transport grpc --service-name xray \
  --listen 0.0.0.0 --port 9443 --cert tls1 --domain proxy.example.com
sudo bash xrayctl.sh url grpc1 default
```

### 初始化部署

`init` 用于内核安装后的初始配置。线路机的 `exit.json` 需要包含落地机地址、端口和认证信息。用 `bash xrayctl.sh help init` 查看参数。

```bash
# 独立服务器
sudo bash xrayctl.sh init standalone node1 --protocol vless --listen 0.0.0.0 \
  --cert tls1 --domain proxy.example.com --vision

# 双 VPS 落地机，已有加密隧道
sudo bash xrayctl.sh init exit exit-socks --listen 10.50.0.2 --source 10.50.0.1/32
sudo bash xrayctl.sh url exit-socks default

# 双 VPS 线路机
sudo bash xrayctl.sh init relay entry --upstream /root/exit.json --protocol vless \
  --listen 0.0.0.0 --cert tls1 --domain proxy.example.com --vision
```

上例的 `/root/exit.json` 可以使用以下格式。替换凭据后执行 `sudo chmod 600 /root/exit.json`。

```json
{
  "protocol": "socks",
  "settings": {"servers": [{"address": "10.50.0.2", "port": 1080,
    "users": [{"user": "default", "pass": "REPLACE_WITH_PASSWORD"}]}]}
}
```

落地机也可设置 Trojan + TLS。对 `init exit` 传入 `--cert NAME --domain DOMAIN`，并将 `--source` 设为线路机的实际来源。已有业务配置时可用 `outbound add`、`outbound default`、`route add` 手动组网。

### 命令速查

下表只列出参数部分。在前面加 `sudo bash xrayctl.sh` 执行管理操作。

| 用途 | 参数示例 |
|---|---|
| 节点 | `list`、`info node1`、`edit node1 --host proxy.example.com`、`disable node1`、`enable node1`、`delete node1` |
| 用户与连接 | `user add node1 alice`、`user list node1`、`url node1 alice`、`qr node1 alice` |
| 出站、路由、DNS | `outbound add exit --json FILE`、`route add --json FILE`、`dns edit --json FILE` |
| 证书 | `cert issue proxy.example.com --email admin@example.com`、`cert renew`、`cert list` |
| 服务与诊断 | `start`、`stop`、`restart`、`status`、`log --lines 100`、`test`、`doctor` |
| 配置与恢复 | `backup`、`backups`、`restore BACKUP_ID`、`rollback`、`config recover` |
| 更新与卸载 | `update core --version TAG`、`update geo --version TAG`、`uninstall --yes` |
| 可选防火墙 | `firewall apply 1080 --allow 10.50.0.1/32`、`firewall show`、`firewall remove --yes` |

配置改动会先验证和备份，提交失败时尝试回滚。运行配置位于 `/usr/local/etc/xray/config.json`，状态和备份位于 `/var/lib/xrayctl`。卸载保留配置与备份，备份含凭据。防火墙命令只管理本工具的 nftables 表，规则不保证重启后仍生效。

## 验证与参考

在 Debian 13 Docker 容器中通过了 18 项配置引擎回归、一键部署、真实 systemd 启停、端口冲突回滚、同版本离线更新和卸载测试。使用官方 Xray-core `v26.11.9` 验证了 VLESS XHTTP + TLS、VLESS REALITY + Vision、Shadowsocks 2022，以及 VLESS、Trojan、VMess 的 gRPC + TLS 回环请求。双容器转发和 nftables 也通过了隔离测试。Certbot 公网签发及公网双 VPS 仍待实机验证。

管理方式与文档结构参考 233boy/Xray。脚本、配置逻辑和部署流程均独立实现，配置格式遵循 Xray 官方文档。[233boy/Xray](https://github.com/233boy/Xray) · [Xray 配置文档](https://xtls.github.io/en/config/)

# Xrayctl

在 Linux 上通过数字菜单或命令行部署和管理 Xray。支持独立节点、一台线路机连接多台落地机、多台线路机共用一个落地节点。每个线路节点可单独选择出口。

## 快速开始

### 一键运行

在运行 systemd 的 `x86_64` 或 `aarch64` Linux 主机上，复制下面这行命令到终端。需要 Wget 和 Bash 4.4 或更新版本。已登录 root 时可省略 `sudo`。

```bash
( script=$(mktemp) && trap 'rm -f -- "$script"' EXIT && wget -nv -O "$script" https://raw.githubusercontent.com/howelltsang/xray/main/xrayctl.sh && sudo bash "$script" )
```

## 部署向导

主菜单 `9`「一键部署」会检查本机的 Xray 内核、运行配置和服务。**已有线路节点时，第一屏先选节点**。每行显示节点名、协议、监听地址和端口，以及对应的落地机出站名和地址。停用或还在等待选择落地机的节点也会列出。

按当前页的节点序号（从 `4` 开始）直接进入该节点的进度页，按 `0` 返回列表。按 `a` 新建线路节点，按 `n` 或 `p` 翻页。`1`、`2`、`3` 保留原来的角色入口。没有线路节点时，直接显示角色选择页。

| 入口 | 用途 | 可以继续配置的项目 |
| --- | --- | --- |
| `9 → 节点序号` | 管理已有线路节点 | 从「连接与路由」切换该节点的落地机、导出链接或测试实际联通。 |
| `9 → 1` | 独立节点 | 限制入站ip或域名、限制出网ip、修改端口、补齐 TLS 域名和证书、启动服务、导出客户端链接。 |
| `9 → 2` | 线路机 | 限制入站ip或域名、为每个节点选择或更换落地机、调整 WireGuard 出网 IP 版本、导出回传链接、测试转发。 |
| `3 → 10`、`3 → 1` | 线路机上的落地机管理 | 通过链接添加落地机出站，查看各出站的地址和共用节点。 |
| `9 → 3` 或 `3 → 4` | 落地机 | 选中落地节点后按 `5` 管理线路机。也可修改监听端口、连接地址和 TLS 证书，导出 WireGuard 配对链接或登记回传链接。 |
| `2 → 1`、`2 → 4` | 节点管理 | 选中节点查看「限制入站ip或域名」和「限制出网ip」。在编辑页修改设置。 |
| `2 → 10` | 添加节点 | 设置监听 IP 和链接地址，确认普通直连的出网 IP。 |
| `6` | 证书与 Certbot | 分页查看、导入、签发和续期证书。 |
| `8 → 10` | 工具 → 服务与日志 | 查看状态、启停或重启 Xray、查看日志、验证运行配置。 |

进度页会标明已完成、待配置和待验证的项目。显示「下一步」时，按 Enter 执行推荐操作。联通验证通过后，可按需查看客户端连接信息或导出供线路机导入的落地机链接。也可选择单项修改或重新检查。每项修改确认后独立保存，重新进入向导时会按当前配置继续。应用配置时会校验并备份，提交失败会恢复旧配置或保留恢复记录。主机检查页提供「恢复中断事务」和「补齐缺失文件」入口。

数字菜单里的「列出…」和已有项目选择页按终端高度调整页容量，每页最多 10 项。长名称和说明会缩短显示，选中后可查看完整信息。输入本页序号选择，按 `n` 翻到下一页、`p` 返回上一页、`0` 返回。在 `4`「用户与流量管理」中，管理账号时先选用户或输入用户名，再选节点。从 `2`「节点管理」导出链接、生成二维码或管理 WireGuard 对端时先选节点。多个节点匹配部署角色时，可在节点选择页按 `a` 新建节点。新增节点、出站或用户时，直接回车可使用建议名称。

填写设置时，按 `←`、`→` 移动光标，按 `Home`、`End` 跳到行首或行尾。按 `↑`、`↓` 可调出本次会话的普通设置输入。隐藏的落地机连接链接不会回显或加入历史。节点名、端口、IP、域名、邮箱等校验失败时，只需更正当前项。

进入 `2 → 4` 选择节点。编辑页以表格显示当前配置，按编号可修改连接地址、监听地址、端口，以及当前传输使用的路径或 gRPC 服务名。TLS 节点可选择匹配域名的已导入证书。修改单个字段会保留现有用户。也可用 `sudo bash xrayctl.sh edit TAG --port 8443 --path /ws` 更新 WebSocket 节点。

填写本机监听 IP 或连接地址时，可输入 `i` 查询网卡上的 IPv4 和 IPv6，再按序号选择。按 `0` 返回原输入框，可继续手填 IP 或该字段接受的域名。平时可从 `5 → 6` 查看本机 IP，`5 → 4` 管理防火墙。若云平台通过 NAT 提供公网地址，连接地址按实际情况手填。系统 WireGuard 的落地机设置（`1 → 8 → 2`）可先只输入线路机公钥，再查询本机地址。

节点、出站、路由、DNS 和完整配置在菜单中按字段分组显示，长详情可以翻页。用 `2 → 3` 查看节点，`3 → 5` 查看出站，`5 → 1 → 1` 查看路由，`5 → 2 → 1` 查看 DNS，`5 → 3 → 1` 查看完整配置。需要在命令行获取 JSON 时，可使用 `info TAG`、`outbound list [TAG]`、`route list`、`dns show` 或 `config show`。

「配对已登记」表示落地机已经保存对端。通过「测试实际联通」，可以从独立节点或线路机所在主机建立临时客户端，通过所选入站向指定 HTTP(S) 地址发送请求。请求失败时，结果页会显示 curl 退出码和可识别的入站错误。如果域名请求超时或 TLS 握手中断（curl 28 或 35），且未收到 HTTP 状态码、未发现入站错误，脚本会尝试用本机解析到的 IPv4 对照测试同一站点，保留 TLS 域名校验。仅用 IPv6 的直连和 WireGuard 出站会跳过 IPv4 对照。只有原始请求成功才会生成验证凭据。验证双 VPS 转发时，在线路机执行测试，再把生成的凭据粘贴到落地机进度页的联通验证操作。生成和校验凭据需要 Python 3，请在五分钟内导入。公网入口仍需用外部客户端验证。

命令行可用 `bash xrayctl.sh help wizard` 查看检查、修复和测试命令。比如 `sudo bash xrayctl.sh wizard inspect entry` 查看节点状态，`sudo bash xrayctl.sh wizard node entry --port 1081` 修改入站端口。

### 限制入站ip或域名、限制出网ip

客户端连接节点时看「限制入站ip或域名」。**想改变 IP 查询网站看到的地址，请看「限制出网ip」。**

| 菜单说明 | 独立节点 | 线路机 |
| --- | --- | --- |
| 限制入站ip或域名 | 选择本机监听 IP 和客户端链接中的 IP 或域名。 | 选择线路机的监听 IP 和客户端链接中的 IP 或域名。 |
| 限制出网ip | 普通直连使用监听 IP 出网。 | 出网 IP 由落地机决定。原生 WireGuard 可在线路机限制转发的 IP 版本。 |

例如，线路机可以只接受客户端通过 IPv6 连接，再通过落地机的 IPv4 访问网站。此时 IP 查询网站显示落地机的公网 IPv4。

#### 限制入站ip或域名

每个客户端入站只监听一个本机 IP。要同时提供 IPv4 和 IPv6 入口，请分别建两个节点。域名供客户端解析，脚本不会按域名过滤连接。只想更改分享链接里的地址时，选「只修改链接地址（IP 或域名）」，监听和出网设置保持不变。

- **新节点**在 `9 → 1`、`9 → 2` 或 `2 → 10` 填写监听 IP。输入 `4` 筛选 IPv4，`6` 筛选 IPv6，`i` 查看全部，也可以直接填写。选本机网卡上实际可用的地址。回环地址 `127.0.0.1` 和 `::1` 仅供本机使用。
- **已有节点**在 `2 → 4 → 选择节点`，或在 `9 → 1`、`9 → 2` 的「修改节点参数或服务」中选择「限制入站ip或域名（监听 IP 和链接地址）」。确认后保留用户和凭据。若连接地址改变，请重新导出链接或二维码并更新客户端。
- **旧版节点**不会自动迁移。`2 → 1` 或 `sudo bash xrayctl.sh list` 可查看地址族。标为「通配」或「映射」的客户端入口需逐个选择 IP。[Xray 的通配地址](https://xtls.github.io/config/inbound.html) `0.0.0.0` 和 `::` 都可能同时接受 IPv4 和 IPv6，因此客户端模板不接受这两个地址。也不能填写 IPv4 映射地址、网段或带作用域的 IPv6。

命令行用 `--listen` 指定本机 IP，省略时默认 `127.0.0.1`。下面在初始配置上创建一个 IPv4 独立节点，再添加一个 IPv6 节点。请把示例地址换成本机地址，IPv6 无需方括号。

```bash
sudo bash xrayctl.sh init standalone node4 --protocol shadowsocks --listen 192.0.2.10 --port 443
sudo bash xrayctl.sh add node6 --protocol shadowsocks --listen 2001:db8::10 --port 443
sudo bash xrayctl.sh url node6 default
```

#### 限制出网ip

- **独立节点**使用普通直连时，绑定 IPv4 就用该 IPv4 出网，绑定 IPv6 就用该 IPv6 出网。目标域名只解析对应版本，客户端直接请求另一版本的 IP 时连接会失败。监听回环地址时只限定出网版本，系统选择该版本的源地址。
- **线路机**在 `9 → 2 → 选择节点 → 连接与路由` 核对落地机。使用原生 WireGuard 的双栈出站时，可选择「限制出网ip · WireGuard 出站改为仅 IPv4」或相应的 IPv6 选项。更改会影响共用该出站的所有节点。其他上游协议请在落地机设置出网 IP。

**旧独立节点已监听 IPv4，查 IP 仍显示 IPv6**

更新脚本后，在 `9 → 1 → 选择节点 → 连接与路由` 或 `2 → 4 → 选择节点` 选「限制出网ip（直连跟随监听 IP）」。此操作保留原链接和账号。命令行将 `node4` 换成实际节点名。

```bash
sudo bash xrayctl.sh list
sudo bash xrayctl.sh edit node4 --bind-egress
sudo bash xrayctl.sh wizard inspect node4 | jq '{listen, host, egress_family, egress_ip}'
```

如果当前监听 IPv6 或通配地址，先选网卡上实际可用的 IPv4。也可一步执行 `sudo bash xrayctl.sh edit node4 --listen 192.0.2.10 --bind-egress`，请替换示例 IP。检查 `egress_family` 为 `ipv4`、`egress_ip` 为本机 IPv4，然后让客户端重连并通过该节点打开双栈 IP 查询网站。使用云平台 NAT 时，网站看到的是平台映射后的公网 IPv4。

脚本在生成运行配置时为普通直连设置 [Xray 出站源地址](https://xtls.github.io/config/outbound.html) 和解析策略，保留共享的 `direct`。绑定适用于没有匹配路由时的默认普通直连，或首条匹配规则只按该节点标签选择普通直连的情况。自定义出站、条件路由、共享规则或路由脚本优先，无法安全绑定时 `--bind-egress` 会报错。可用 `list` 或 `wizard inspect` 核对实际绑定。无需禁用整机 IPv6。

直接请求另一版本的 IP 由 Freedom 的 `finalRules` 阻断，已用 Xray v26.11.9 验证。使用旧内核时请先确认它支持该设置。

#### 线路机和连接地址

线路机也可以用 IPv6 接入客户端。以下命令分别演示在初始配置上创建线路机和修改已有入口。

```bash
sudo bash xrayctl.sh init relay entry --exit-link exit-link.txt --protocol shadowsocks --listen 2001:db8::10
sudo bash xrayctl.sh edit entry --listen 192.0.2.10
```

**连接地址**默认跟随监听 IP。TLS 模板保留 `--domain` 作为证书域名和 SNI，监听回环时默认用该域名生成链接。通过 NAT 接入时，`--listen` 填本机内网 IP，`--host` 填映射到它的同版本公网 IP。例如 `sudo bash xrayctl.sh edit entry --listen 10.0.0.8 --host 203.0.113.8`。单独改 `--host` 只更新连接地址。更换监听 IP 时，如需继续使用公网映射或域名，请同时指定 `--host`。

用域名作为连接地址时，IPv4 入口请使用只指向该入口的 A 记录，IPv6 入口请使用相应的 AAAA 记录。客户端自行解析域名。如需避免双栈 DNS 选错地址，可直接用 IP 生成链接。反向代理、CDN 或跨地址族转发提供的外部入口，需要在相应服务上单独限制。

通过 `2 → 2` 或 `add --json` 导入单个客户端节点时，请在 JSON 中填写具体的 `listen` 地址。Unix 套接字和落地机入口沿用各自的配置方式。完整的 `config import` 和备份还原保留文件中的原生监听设置，完成后请用 `list` 核对。

### 本机 IPv6

在每台主机选 `5 → 5`「本机 IPv6」。也可从 `9 → 1`、`9 → 2` 或 `9 → 3` 的节点进度页打开「修改节点参数或服务」，选择「本机 IPv6（影响整台机器）」。这里可以查看当前接口和新建接口的 IPv6 状态，并启用或禁用本机 IPv6。设置即时生效，并保存到 `/etc/sysctl.d/99-z-xrayctl-ipv6.conf` 供开机应用。

禁用会中断本机的 IPv6 连接，包括 IPv6 SSH。请通过 IPv4 或本机控制台操作。若某段链路使用 IPv6 地址，禁用前先确认它有可用的 IPv4 地址。双 VPS 要同时禁用，在两台机器分别操作。只在线路机关闭时，旧版双栈 WireGuard 出站仍可能通过 IPv4 隧道向落地机发送 IPv6 流量。重新启用后，地址和路由由系统的网络配置提供。

```bash
bash xrayctl.sh ipv6 show
sudo bash xrayctl.sh ipv6 disable --yes
sudo bash xrayctl.sh ipv6 enable --yes
```

### 原生 WireGuard 落地机关闭 IPv6 后如何恢复转发

旧版双栈 WireGuard 出站即使通过 IPv4 连接落地机，也可能为目标网站选择 IPv6。落地机关闭 IPv6 后，这类请求可能在 TLS 握手时中断。若「测试实际联通」显示 curl 35 或 28，且同一站点的 IPv4 对照成功，可按以下步骤处理。

1. 更新两端的脚本。在**线路机**选 `9 → 2`，进入对应节点的「连接与路由」，选「限制出网ip · WireGuard 出站改为仅 IPv4」并确认。若原落地地址是 IPv6，先在落地机用 `1 → 5` 导出 IPv4 已配对链接，在线路机导入。
2. 要让落地机使用链接里的确切 IPv4，在同一页选「重新导出线路机回传链接」，也可在线路机选 `1 → 10`。复制含 `?peer=` 的完整 `wireguard://` 链接，到**落地机**用 `1 → 3` 登记。保留现有密钥和隧道编号。
3. 回线路机执行「测试实际联通」。如果 IPv4 对照也失败，请检查落地机是否能绑定该地址并通过 IPv4 出网，以及两端的 WireGuard 地址和 UDP 端口。

命令行可先用 `wizard nodes` 查看线路节点名（`tag`）和出站名（`upstream`）。将下面的 `entry` 和 `upstream` 换成实际名称。

```bash
sudo bash xrayctl.sh wizard nodes
sudo bash xrayctl.sh wireguard mode upstream ipv4
sudo bash xrayctl.sh wireguard relay-link upstream
```

在落地机把 `exit-node` 换成实际节点名，把 `RELAY_LINK` 换成上一步的完整回传链接，保留单引号。

```bash
sudo bash xrayctl.sh wireguard peer add exit-node 'RELAY_LINK'
sudo bash xrayctl.sh wireguard peer list exit-node
```

核对 `sendThrough` 后，在线路机执行 `sudo bash xrayctl.sh wizard probe entry`。切换模式会影响共用该出站的所有节点。无需关闭线路机的 IPv6。

## 单节点部署

客户端直接连接这台 VPS，流量从该 VPS 出网。

1. **选择协议。** 运行脚本，选 `9 → 1`「独立节点」。创建新节点时选择客户端协议，例如 `4`「Shadowsocks 2022」。
2. **确认部署。** 选择要绑定的本机 IPv4 或 IPv6，填写监听端口和客户端可访问的连接地址，核对直连出口，放行所选的 TCP 端口，再输入 `yes`。向导会按需安装依赖和 Xray 内核。
3. **连接客户端。** 部署结果默认打开最后一页，显示连接链接或手动配置说明。按 `p` 可查看前面的日志。将链接导入支持所选协议的客户端。重新导出链接用 `2 → 8`，生成二维码用 `2 → 9`。两处均按序号选择节点和用户，分享链接时还可选格式。首次生成二维码时，如果缺少 `qrencode`，Xrayctl 会通过系统包管理器自动安装。安装需要 root。

已有独立节点可再次进入 `9 → 1`，打开进度页继续配置。

## 线路机与落地机部署

客户端连接线路机，线路机按入站节点把流量转发到指定的落地机。在每台线路机和落地机上分别运行上面的一键命令。落地机向导也可从 `3 → 4` 进入。

### 一台线路机接多台落地机

每个线路节点固定使用一个落地机出站，同一节点下的所有用户共用这个出口。多个节点可以选同一个出站。例如，在线路机上设置以下三个节点。

| 线路节点 | 入站端口 | 落地机出站 |
| --- | --- | --- |
| `entry1` | 1081 | `east` |
| `entry2` | 1082 | `east` |
| `entry3` | 1083 | `west` |

1. 在两台落地机分别用 `9 → 3` 部署并导出链接。在线路机安装好 Xray 后，进入 `3 → 10`，依次用两条链接添加出站 `east`、`west`。添加出站会保留现有路由。原生 WireGuard 需要将各自的回传链接交回对应落地机登记。
2. 在线路机用 `9 → 2` 创建首个节点，选择协议、填写节点名，再按上表选择落地机出站。回到 `9` 的节点列表，按 `a` 新建其余节点。
3. 用 `3 → 1` 按落地机查看共用节点，或用 `9` 按节点查看出口。例如，选中 `entry2`，在「连接与路由 → 选择已有落地机出站」中选 `west` 并确认，再用「测试实际联通」验证。`entry1` 继续走 `east`，`entry3` 继续走 `west`。客户端链接保持不变。

命令行示例使用仅供本机访问的 SOCKS5 入站。把两条落地机链接各自保存为权限 `600` 的单行文件。

```bash
sudo bash xrayctl.sh outbound add east --exit-link east.txt
sudo bash xrayctl.sh outbound add west --exit-link west.txt
sudo bash xrayctl.sh wizard create relay entry1 --protocol socks --port 1081 --outbound east
sudo bash xrayctl.sh wizard create relay entry2 --protocol socks --port 1082 --outbound east
sudo bash xrayctl.sh wizard create relay entry3 --protocol socks --port 1083 --outbound west
sudo bash xrayctl.sh wizard nodes
sudo bash xrayctl.sh wizard route entry2 west
sudo bash xrayctl.sh wizard probe entry2
```

`wizard nodes` 中的 `tag` 是节点名，`upstream` 是出站名，`upstream_endpoint` 是落地机连接地址。已有的 `upstream` 和 `upstream-节点名` 出站可直接复用。已有条件路由或路由脚本可能分流时，先用 `5 → 1` 核对规则。

**修改共享出站会影响所有共用节点。** `3 → 2` 替换整个出站的 JSON。`3 → 3` 或 `outbound remove-upstream west` 删除指定出站，原来发往它的流量会被阻断。可在 `9 → 2` 给受影响的节点另选落地机。需要保留原出站时，先用 `3 → 10` 添加新出站，再切换指定节点。

### 复用已有落地机出站

删除线路机节点会移除该入站及其路由引用，保留落地机出站。同一台线路机上的多个节点可以共用一个出站。复用时保留原有的地址族和出口绑定，地址和绑定都没变化时无需重新登记。

1. 在线路机选 `9`，在节点列表按 `a` 新建。如果还没有线路节点，选 `2`「线路机」。
2. 选择客户端协议，填写新节点名。在「选择已有落地机出站」中按序号选原出站，例如 `upstream` 或 `upstream-old`。可通过 `3 → 5` 查看全部出站。
3. 填写入站参数，在部署预览核对出站名，确认后从进度页「连接与路由」选择「测试实际联通」。

**新节点已创建**时，在 `9` 选择该节点，进入「连接与路由 → 选择已有落地机出站」，按序号选择并确认。

命令行也可以复用。以下示例用已有的 `upstream-old` 创建一个本机 SOCKS5 入口。

```bash
sudo bash xrayctl.sh outbound list
sudo bash xrayctl.sh wizard create relay entry2 --protocol socks --port 1081 --host 127.0.0.1 --outbound upstream-old
```

若 `entry2` 已存在，运行 `sudo bash xrayctl.sh wizard route entry2 upstream-old` 即可。请将示例中的出站名替换为实际标签。

### 一台落地机接多台线路机

在落地机进入 **`9 → 3` 或 `3 → 4`**，有多个落地节点时先选节点，在进度页按 **`5`「线路机管理」**。已有的标准来源规则和原生 WireGuard 对端会直接出现在列表里。

1. 按 `a` 添加一台线路机，填写可选的名称和备注，确认后生效。
2. 按序号查看详情。选 `1` 改名称，`2` 改备注，`3` 移除这一项，`4` 导出连接链接。修改名称或备注时，回车清空，`0` 返回。名称和备注按落地节点分别保存，修改时无需重启 Xray。
3. 添加下一台时重复以上步骤。对照下表选择登记方式。

| 落地链路 | 登记一台线路机时填写 | 需要注意 |
| --- | --- | --- |
| Trojan + TLS、SOCKS5 + TLS | 落地机看到的线路机出口 IP 或 CIDR | 共用同一 NAT 出口的机器会匹配同一条来源规则。 |
| 加密隧道内的 SOCKS5 | 线路机的私网隧道 IP 或 CIDR | 先在隧道中为各线路机分配不同地址。 |
| Xray 原生 WireGuard | 该线路机的回传链接或公钥 | 还未配对时，按 `a` 后输入 `i` 导出邀请。每登记一台，再导出下一条邀请。各公钥有独立的隧道地址和出口绑定。 |

TCP 来源规则按 IP 限制转发。一个网段会允许其中所有地址，需要逐台撤销时请分别填写单个 IP。添加来源不会创建独立账号，使用同一用户导出的 TCP 链接会共用凭据。移除最后一个来源后，节点保留阻断规则，重新添加来源即可恢复转发。线路机管理不会修改主机防火墙、云安全组或系统 WireGuard 配对。

以下示例在已有加密隧道的落地机上创建 SOCKS5 节点，先允许两个来源，再添加第三个并移除其中一个。已部署的节点可以直接从 `wizard relays list` 开始。

```bash
sudo bash xrayctl.sh init exit landing --listen 10.50.0.2 --source 10.50.0.3 --source 10.50.0.4
sudo bash xrayctl.sh wizard relays list landing
sudo bash xrayctl.sh wizard relays edit landing 10.50.0.3 --name 上海 --remark '主线路'
sudo bash xrayctl.sh wizard relays add landing 10.50.0.5 --name 广州 --remark '备用线路'
sudo bash xrayctl.sh wizard relays remove landing 10.50.0.4 --yes
```

`wizard relays list` 中的 `id` 可直接用于 `edit` 和 `remove`。原生 WireGuard 节点的 `id` 为线路机公钥，`add` 可传入用单引号包住的完整回传链接。用 `--remark ''` 清空备注，省略的字段保持原值。

**替换全部 TCP 来源**时才使用「替换全部线路机来源 IP 或 CIDR」或 `sudo bash xrayctl.sh wizard exit-source landing 10.50.0.3 10.50.0.5`。未列出的来源和对应备注会被移除。

### 使用 Xray 原生 WireGuard

线路机通过 `9 → 2`、`3 → 10`、`outbound add --exit-link`、`init relay`、`wizard create relay` 或 `wizard relay` 导入 `wireguard://` 链接时，按链接中落地地址的类型配置转发。**落地机登记对应的回传链接后，出口绑定才会同步。**

| 链接中的落地地址 | 线路机转发 | 落地机出网源地址 |
| --- | --- | --- |
| IPv4，如 `192.0.2.10` | 仅 IPv4 | 绑定 `192.0.2.10` |
| IPv6，如 `[2001:db8::10]` | 仅 IPv6 | 绑定 `2001:db8::10` |
| 域名，如 `exit.example.com` | 默认仅 IPv4，域名须有 A 记录 | 清除该对端原有绑定，由落地机路由选择源 IPv4 |

填写的 IP 须能在落地机本地绑定，并有对应的出网路由。落地机用 Xray 的 `sendThrough` 设置源地址，绑定失败时请求会失败，不会回退到其他 IP。若云平台通过 NAT 映射公网 IP，外部看到的地址仍可能被改写。单栈出站只能访问对应地址族的目标。系统 WireGuard、手写上游 JSON 和标准客户端配置模板不使用这套导入规则。

1. **先部署落地机。** 选 `9 → 3 → 3`，填写节点名（默认 `exit-node`）、这台落地机自己的 IP 或域名以及 UDP 端口（默认 `51820`）。选线路机能访问的地址，公网连接可用落地机公网 IP 或指向该 IP 的域名，走私网可用落地机私网 IP。首次配对时，直接回车跳过「线路机配对链接」。在落地机的防火墙或云安全组放行来自线路机的 UDP 端口，确认部署后从结果页复制落地机的 `wireguard://` 链接。
2. **再部署线路机。** 选 `9 → 2`，选择面向应用的客户端协议。远程客户端可选 `4`「Shadowsocks 2022」。粘贴落地机的 `wireguard://` 链接，填写线路机入站参数，再确认部署。线路机会自动生成或沿用本机密钥。部署结果会显示客户端连接信息和需要交回落地机的 `wireguard://` 回传链接。
3. **在落地机完成配对。** 在落地机部署结果页按 `a`「登记线路机」，粘贴回传链接并确认。如果已经退出结果页，重新进入 `9 → 3`，选择落地节点后选「粘贴线路机回传链接」。也可用 `1 → 3`，按序号选择落地节点后粘贴回传链接。
4. **验证联通。** 在线路机的节点进度页选「测试实际联通」。测试成功后，可把输出的验证凭据粘贴到落地机的联通验证操作，更新落地机进度页。远程应用接入需要放行线路机的客户端 TCP 端口，并使用线路机生成的客户端链接或配置参数从公网验证。

| 用途 | 在线路机获取 | 在落地机粘贴 |
| --- | --- | --- |
| 登记对端或更新出口 | `1 → 10` 选对应出站，复制含 `?peer=` 的 `wireguard://` 回传链接 | `1 → 3` 选对应节点，核对出口并确认 |
| 验证联通结果 | `9 → 2` 测试实际联通，复制 `xrayctl-check://` 凭据 | 5 分钟内进入 `9 → 3`，选节点的「连接与路由 → 测试实际联通」 |

若已持有线路机通过 `1 → 7` 生成的未绑定配对链接，可在第一步填入。落地机会按本次填写的连接地址预先设置出口。单独添加对端公钥也使用节点保存的连接地址。

**更换地址时**，在落地机用 `1 → 5` 为该对端导出新地址的已配对链接，在线路机用「连接与路由 → 导入或更换落地机链接」导入，再到落地机用 `1 → 3` 登记最新回传链接。仅修改落地节点的连接地址不会改动已有绑定。用 `1 → 2` 可查看各对端的出口。同一落地节点按线路机公钥分别绑定，同一公钥只能使用一个出口，以最后一次成功登记为准。需要同时使用不同出口时，使用不同对端公钥或不同落地节点。

已有配置不会自动迁移。手动调整旧出站可用 `wireguard mode upstream ipv4` 或 `wireguard mode upstream ipv6`，后者要求链接使用 IPv6 地址。仅在落地机有双栈出网能力且对端未绑定单个 IP 时，才适合用 `wireguard mode upstream dual` 恢复双栈。

如果出现已有出站列表，按 `a` 可粘贴新链接或稍后配置。没有可复用出站时，向导会直接提示粘贴链接。留空保存入站后，入口流量会被阻断，直到从 `9 → 2` 的进度页为该节点选择已有落地机出站或导入链接。

向导里的「本机 SOCKS5」和「本机 HTTP 代理」默认监听 `127.0.0.1`。在端口提示处输入 `v6` 切换到 `::1`，输入 `v4` 切回 IPv4，再填端口。两者仅供本机应用使用。手机或其他电脑连接线路机时，选择支持远程连接的客户端协议，并填写该客户端能访问的线路机 IP 或域名。

在 `9 → 3` 的节点进度页选「导出落地机链接（供线路机导入）」。还没有登记对端时，会显示 `wireguard://` 待配对链接。已有对端时，会显示该线路机的已配对链接。若有多个对端，先选线路机。添加新线路机时，从「连接与路由」选「为新线路机导出待配对链接」，也可用 `1 → 9`。多台线路机应逐台登记，每次登记成功后再导出下一条待配对链接。在线路机进入 `9 → 2`，选择相应节点即可重新导出回传链接或客户端连接链接。

#### 限制 WireGuard UDP 来源

WireGuard 通过线路机公钥配对。如果需要限制外部来源 IP，在**落地机**选 `1 → 11`，或者从 `9 → 3` 的节点进度页选「限制 WireGuard UDP 来源」。系统 WireGuard 也可以在 `1 → 8 → 5` 配置。可直接应用来源限制，也可生成命令、查看或移除按端口生效的规则。

新建原生 WireGuard 落地机时，部署预览会按实际端口显示一键命令。以下示例使用默认 UDP `51820`，执行后输入落地机实际看到的线路机公网出口 IP 或 CIDR。多台线路机可在菜单里用空格分隔，或在 CLI 重复传入 `--allow`。

```bash
read -r -p '线路机来源 IP 或 CIDR: ' xrayctl_wg_source && sudo bash xrayctl.sh firewall wireguard apply 51820 --allow "$xrayctl_wg_source"
```

此功能需要 `nftables`，只管理所选 UDP 端口的本机来源限制。云安全组和其他防火墙仍需放行相应流量。规则即时生效，重启或防火墙重载后可用菜单或 `firewall wireguard show 51820` 核对。

#### 命令行部署示例

以下命令适用于两台 VPS 均已安装 Xray 且仍处于初始配置的场景。先在落地机执行下列命令，将示例域名替换为线路机可访问的落地机地址。

```bash
sudo bash xrayctl.sh init exit exit-node --wireguard --host exit.example.com --port 51820
sudo bash xrayctl.sh wireguard invite exit-node
```

将落地机输出的链接保存为线路机上的单行文件 `exit-link.txt`，文件权限设为 `600`。以下示例在线路机上创建仅供本机应用使用的 SOCKS5 入口。

```bash
sudo bash xrayctl.sh init relay entry --exit-link exit-link.txt \
  --protocol socks --listen 127.0.0.1 --port 1080 --host 127.0.0.1
sudo bash xrayctl.sh wireguard relay-link upstream
```

将线路机输出的回传链接带回落地机，替换命令中的 `RELAY_LINK`。保留引号，以便传入完整链接。

```bash
sudo bash xrayctl.sh wireguard peer add exit-node 'RELAY_LINK'
```

### 其他落地链路

| 链路 | 落地机入口 | 准备事项 | 导入线路机的链接 |
| --- | --- | --- | --- |
| Trojan + TLS | `9 → 3 → 1` | 准备落地机域名和受线路机信任的证书，填写允许接入的线路机来源 IP 或 CIDR，放行所选 TCP 端口（默认 `443`）。 | `trojan://` |
| SOCKS5 + TLS | `9 → 3 → 2 → 1` | 同样需要落地机域名、受线路机信任的证书和允许接入的线路机来源 IP 或 CIDR，默认使用 TCP `443`。 | `socks5tls://` |
| SOCKS5（已有加密隧道） | `9 → 3 → 2 → 2` | 可先用 `1 → 8` 配对系统 WireGuard。落地机填写自己的隧道监听 IP 和允许接入的线路机隧道 IP 或 CIDR，默认使用 TCP `1080`。 | `socks5://` |

部署时会提示填写线路机来源 IP 或 CIDR。公网直连可填 `203.0.113.10/32` 这样的线路机出口地址，隧道内使用线路机自己的隧道地址，例如 `10.50.0.3/32`。多个来源用空格或逗号分隔，命令行可以重复传入 `--source`。来源须与监听地址使用同一 IP 版本，不能重复或重叠。单个 IPv4 地址会记为 `/32`，单个 IPv6 地址记为 `/128`。部署后可以在落地节点进度页按 `5` 单独增删来源。

从落地机部署结果页复制链接，在线路机进入 `9 → 2`，选好客户端协议后粘贴。要重新获取这三种链接，进入落地机 `9 → 3` 的节点进度页，选「导出落地机链接（供线路机导入）」。也可用 `2 → 8`，依次选择落地节点和用户。

由链接生成的 Trojan + TLS 和 SOCKS5 + TLS 上游使用线路机的系统 CA 校验证书。更新已有 Trojan + TLS 上游时，可在线路机的「连接与路由 → 导入或更换落地机链接」重新导入原链接。

使用系统 WireGuard 时，先在线路机选 `1 → 8 → 1` 取公钥，再在落地机选 `1 → 8 → 2`，输入 `线路机公钥 落地机地址 [UDP 端口]`。把结果页的 `wireguard-system://` 链接在线路机用 `1 → 8 → 3` 导入。隧道互通后，在落地机用 `9 → 3 → 2 → 2` 部署 SOCKS5，将其生成的 `socks5://` 链接导入线路机的 `9 → 2` 向导。

## 客户端协议与证书

| 选项 `9 → 1` / `9 → 2` | 选项 `2 → 10` | 客户端协议 | 参数 | 导出结果 |
| --- | --- | --- | --- | --- |
| `1` | `1` | VLESS + TLS | TLS 域名和证书。WebSocket 填路径，gRPC 填服务名。 | 链接、二维码 |
| `2` | `6` | SOCKS5 | 一键部署选 `127.0.0.1` 或 `::1`，默认端口 `1080`。 | 链接、二维码 |
| `3` | `2` | VLESS REALITY + Vision | 填目标 TLS 域名，无需本机证书。连接地址默认用监听 IP。 | 链接、二维码 |
| `4` | `3` | Shadowsocks 2022 | 无需证书。连接地址默认用监听 IP，客户端须支持 Shadowsocks 2022。 | 链接、二维码 |
| `5` | `4` | Trojan + TLS | TLS 域名和证书。WebSocket 填路径，gRPC 填服务名。 | 链接、二维码 |
| `6` | `5` | VMess + TLS | TLS 域名和证书。WebSocket 填路径，gRPC 填服务名。 | `vmess://` 分享链接、二维码 |
| `7` | `7` | HTTP 代理 | 一键部署选 `127.0.0.1` 或 `::1`，默认端口 `8080`。 | 链接、二维码 |
| `8` | `8` | VLESS + XHTTP + TLS | TLS 域名、证书和传输路径，客户端须支持 XHTTP。 | 单条分享链接、二维码 |

### 证书与 Certbot

| 主菜单 | 用途 |
| --- | --- |
| `6 → 1` | 直接分页列出已导入证书，显示域名、名称和到期信息。按 `n`、`p` 翻页，输入序号查看详情，返回后保留当前页。 |
| `6 → 2` | 输入域名、完整证书链和私钥文件路径，校验匹配后自动命名导入。 |
| `6 → 3` | 在已由 xrayctl 管理的主机上，分别填写新域名和联系邮箱，确认服务条款后按需安装 Certbot、签发并导入证书。节点使用后会自动续期并应用。 |
| `6 → 4`、`6 → 5` | 检查 Certbot 续期并应用，或仅模拟续期。 |
| `6 → 6`、`6 → 7` | 同步已续期的证书，或按域名接管一键部署签发的证书。 |

签发前请检查域名的 DNS 解析。A 记录应指向本机公网 IPv4，配置了 AAAA 记录时请同时确认 IPv6 可达。签发和续期时，需为 Certbot 预留公网 TCP 80，并检查防火墙和安全组。若签发失败，结果页会保留 Certbot 报错和排查提示。按 `e` 可更正域名或邮箱，回车沿用原值，重新确认后继续。部署向导会保留已填的节点设置。

在 TLS 向导中也可以选「自动签发和续期」。复用证书时，先填连接域名，再从匹配该域名且可用的证书中按序号选取。选取证书时，或导入的证书与域名不匹配时，按 `a` 可更正域名。一键部署时，退出证书选择或文件输入会回到证书来源菜单，保留节点设置。

CLI 的 `add`、`init standalone` 和 `init relay` 使用同一套入站选项。TLS 模板检查域名、证书有效期和私钥是否匹配。WebSocket 和 XHTTP 的 `--path` 以 `/` 开头。SOCKS5 和 HTTP 客户端入站支持明文 TCP，默认用回环地址生成分享链接。把监听从回环改到可信网络时，在菜单中确认，或执行 `sudo bash xrayctl.sh edit TAG --listen 192.168.1.10 --allow-cleartext`。

### 分享链接与二维码

在 `2 → 8`「分享链接」按序号选择节点和用户，再选格式。也可从 `9 → 1` 或 `9 → 2` 的「连接与路由」进入。

`2 → 9` 和成员账号的「生成二维码」会同时提供可复制的标准链接。首次安装 `qrencode` 的日志会单独处理。窗口放不下链接和完整二维码时，按 `1` 可在两者之间切换。若单独显示二维码仍放不下，可按提示放大窗口或缩小字体，再按 `r` 刷新。安装或编码失败时，仍可复制链接。链接和二维码都含有账号凭据，请妥善保管。

VLESS 的第二个选项是「Mihomo 链接」。它保留 `vless://`、UUID、查询参数和备注，对 `@` 后的服务器地址和端口做 Base64 编码。Mihomo 从 v1.19.12 起支持解码这个字段，导入 VLESS XHTTP 链接需要 v1.19.23 或更新版本。使用 Mihomo 内核时，可将这一行链接保存到 `proxy-providers` 的本地文件。 [地址解码版本](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.12) [XHTTP 导入版本](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.23) [Mihomo 文件格式](https://wiki.metacubex.one/config/proxy-providers/content/)

命令行使用 `sudo bash xrayctl.sh url entry default`，把 `entry` 和 `default` 换成实际的节点名和用户名。导出 Mihomo 链接时加 `--mihomo`，导出整条链接的 Base64 文本时加 `--base64`。`sudo bash xrayctl.sh qr entry default` 会先输出标准链接，再显示二维码。

- VLESS、Trojan 和 VMess 的 TLS 模板支持用 `--host` 指定连接地址，同时用 `--domain` 指定证书域名。分享链接会保留证书域名作为 TLS SNI。WebSocket 和 XHTTP 默认也用这个域名作为 HTTP Host。WebSocket 和 gRPC 模板分别使用 ALPN `http/1.1` 和 `h2`。已有节点可从 `2 → 8` 重新导出并导入客户端。
- 如果旧节点用 IP 作为连接地址且未保存证书域名，可在客户端单独设置 TLS SNI。WebSocket 和 XHTTP 也应核对 HTTP Host。若证书域名可直接访问节点，也可以在 `2 → 4` 将连接地址改为证书域名后重新导出。
- VMess + TLS 的 RAW、WebSocket 和 gRPC 模板会输出 `vmess://` 加 Base64 编码的客户端 JSON。 [VMess 分享链接格式](https://github.com/2dust/v2rayN/wiki/Description-of-VMess-share-link)
- VLESS 分享链接使用 `vless://UUID@主机:端口?参数#备注`。链接组件里的特殊字符使用百分号编码，例如 XHTTP 路径里的 `/` 会显示为 `%2F`。 [VLESS 分享链接格式](https://github.com/XTLS/Xray-core/discussions/716)

## 成员与流量管理

部署后只需设置一次。使用双 VPS 时，在线路机管理成员并开启统计。独立节点和线路机可汇总本机多个客户端入站，落地链路不计入成员用量。

1. 进入 `4 → 6`，按 `a` 添加成员。成员名用字母、数字、点、下划线或短横线，以字母或数字开头，最长 64 个字符。备注可用中文。
2. 再次进入 `4 → 6`，选中成员。已有账号选 `2` 关联，保持原凭证和链接。新账号选 `1`，依次选择节点，按 `a` 完成选择，确认后一次提交。每个节点独立生成凭证。选 `4` 查看账号并逐个导出链接或二维码。二维码使用同一套自动安装流程。
3. 在 `4 → 9 → 4` 设置每月结算日（默认 1 日），然后用 `4 → 9 → 2` 开启统计。首次开启可能短暂重启 Xray。此后即使不打开脚本，也会在服务器本地时间每小时整点保存。
4. 成员停止使用时，选 `4 → 6 → 选择成员 → 6` 禁用其全部关联账号。若有启用中的节点将没有可用账号，整批取消并列出冲突节点。请先增加其他账号或停用对应节点。

| 入口 | 操作 |
| --- | --- |
| `4 → 1` | 列出用户。先选用户，再查看名下的节点和实际账号，选择节点后可查看节点配置或管理该账号。 |
| `4 → 2` | 先输入新用户名，再选节点。已存在同名账号的节点会隐藏。新账号独立创建，同名不会自动关联。 |
| `4 → 3–4` | 先选要启用或禁用的用户，再选节点。两步都按账号自身的启停状态筛选，仅修改选中的账号，节点开关保持不变。 |
| `4 → 5` | 先选用户，再选节点，确认后只删除该节点上的账号。 |
| `4 → 6` | 管理跨节点成员、账号关联、备注、链接、流量和批量启停。 |
| `4 → 7` | 查看本期成员、节点、账号用量及历史账期，查看跨账期未分摊流量和已知缺口。 |
| `4 → 8` | 每两秒显示平均上传和下载速率，按 `q` 退出。非交互调用只采样一次。 |
| `4 → 9` | 查看状态、启用或修复定时任务、关闭统计、设置每月结算日。关闭后保留历史记录。 |

查看、启停和删除用户共用同一份用户列表。同一成员的账号归为一行，显示备注和符合当前操作的节点数。未关联的账号单独列出，同名时用 `default #1`、`default #2` 等编号区分。编号仅供本次选择，不改变登录名。命令行用 `user list` 查看用户及关联节点，用 `user list TAG` 查看指定节点的账号。

### 设置每月结算日

在 `4 → 9 → 4` 输入 1 到 31 的整数并确认，也可运行 `sudo bash xrayctl.sh traffic billing-day 15` 将结算日设为每月 15 日。省略数字可查看当前设置和下一结算日。短月份取当月最后一天，例如设为 31 日时，2 月在 28 日或 29 日结算，3 月恢复为 31 日。

每个账期从结算日零点开始，至下一个结算日零点结束。修改日期无需重启 Xray，本期已记用量保留到下一结算日，历史账期保持原样。`traffic month` 默认显示本期，用 `traffic month 2026-12` 查看 2026 年 12 月开始的账期。例如每月 15 日结算时，12 月 15 日到次年 1 月 15 日零点前的流量归在一起。若调整日期后同月有两个账期，报表会按起始日分开列出。

### 命令行示例

以下示例将已有节点 `hk` 的 `default` 账号关联给小明，再为他在 `jp` 和 `us` 创建新账号。将示例名称替换为本机的节点和账号名。

```bash
sudo bash xrayctl.sh member add xiaoming --remark 小明
sudo bash xrayctl.sh member bind xiaoming hk default
sudo bash xrayctl.sh member provision xiaoming jp us
sudo bash xrayctl.sh member show xiaoming
sudo bash xrayctl.sh user list
sudo bash xrayctl.sh url hk default
sudo bash xrayctl.sh traffic billing-day 15
sudo bash xrayctl.sh traffic enable
sudo bash xrayctl.sh traffic status
sudo bash xrayctl.sh traffic month
sudo bash xrayctl.sh traffic member xiaoming
sudo bash xrayctl.sh traffic node hk
sudo bash xrayctl.sh traffic history
sudo bash xrayctl.sh traffic month 2026-12
sudo bash xrayctl.sh traffic gaps
sudo bash xrayctl.sh traffic speed
```

用 `member disable xiaoming` 或 `member enable xiaoming` 一次调整所有关联账号。**解除关联不会撤销访问权限**。转交账号时先用 `member unbind xiaoming hk default` 解绑，再绑定给其他成员。历史流量保留原归属。只有空成员可用 `member delete` 删除。更多参数见 `bash xrayctl.sh help member` 和 `bash xrayctl.sh help traffic`。

菜单中批量创建账号后会列出成员和账号明细。命令行运行 `member provision NAME --text TAG [TAG ...]` 可使用同样的显示格式。

### 统计口径与维护

- 默认关闭，从开启时开始记录。使用 Xray 的 StatsService 和私有 Unix 套接字，不增加 TCP 监听端口。适用内核需支持 Unix 套接字 API 和 `api statsquery`，已在 v26.11.9 验证。已有自定义 API、按用户匹配的路由或路由脚本时会拒绝开启，防止改变其行为。
- VLESS（含 REALITY、XHTTP）、VMess、Trojan 和 Shadowsocks 2022 的运行配置使用独立统计标识。原账号名和连接参数保持不变。SOCKS5 和 HTTP 使用登录名统计，批量创建时自动避开重名。已有同名登录的合并计数单独列出，不分摊给成员。未关联的账号也可查看用量。
- 上传和下载按客户端方向统计。节点汇总使用可区分的账号流量，原生入站计数仅供单独参考，两者不相加。这里统计 Xray 代理流量，VPS 套餐计费请以服务商数据为准。
- 定时器 `xrayctl-traffic.timer` 每小时调用同一份 Bash 脚本的本地副本，完成即退出。查看报表、修改月结日或账号关联、通过脚本停止或重启服务前也会采集。异常重启可能丢失自上次采集以来的用量，正常采集时通常在一小时以内。若跨账期未能及时结算，无法确定归属的增量单列在 `traffic gaps`，不重复计入账期汇总。
- `/var/lib/xrayctl/traffic.json` 以权限 `600` 保存计数基线、账期汇总和缺口记录，不记录访问地址和密码。配置备份包含成员、关联、结算日和统计开关。还原配置不回退历史流量，迁移时请另外备份流量文件。完整的 `config import` 会重建管理状态，需重新关联成员和启用统计。
- 用 `traffic collect` 立即采集，`traffic status` 查看最近成功时间。采集异常可查看 `journalctl -u xrayctl-traffic.service`。用新版脚本再次执行 `traffic enable` 可刷新本地副本和定时任务。用 `traffic disable` 关闭采集并保留记录。

## 详细文档

完整的部署说明、数字菜单、命令行参考和故障排查见[项目 Wiki](https://gitea.970113.xyz/misuch/xray/wiki)或 [GitHub Wiki](https://github.com/howelltsang/xray/wiki)。

## 鸣谢

感谢 XTLS、Certbot 和 Let’s Encrypt 的维护者与贡献者，提供代理内核、配置文档和证书签发工具与服务。

[Xray-core](https://github.com/XTLS/Xray-core) · [Xray 配置文档](https://xtls.github.io/en/config/) · [Certbot](https://eff-certbot.readthedocs.io/en/stable/using.html) · [Let’s Encrypt](https://letsencrypt.org/)

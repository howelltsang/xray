# Xrayctl

在 Linux 上通过数字菜单或命令行部署和管理 Xray，支持独立节点和线路机经远端落地机出网。

## 快速开始

### 一键运行

在运行 systemd 的 `x86_64` 或 `aarch64` Linux 主机上，复制下面这行命令到终端。需要 Wget 和 Bash 4.4 或更新版本。已登录 root 时可省略 `sudo`。

```bash
( script=$(mktemp) && trap 'rm -f -- "$script"' EXIT && wget -nv -O "$script" https://raw.githubusercontent.com/howelltsang/xray/main/xrayctl.sh && sudo bash "$script" )
```

### 部署首个节点

1. **选择协议。** 在新主机依次输入 `9 → 1 → 4`，每次按 Enter，进入 Shadowsocks 2022 独立节点向导。
2. **确认部署。** 按提示填写监听端口和客户端连接地址，放行对应的 TCP 端口，再输入 `yes`。向导会按需安装依赖和 Xray 内核。
3. **连接客户端。** 将生成的链接导入支持 Shadowsocks 2022 的客户端。需要重新导出时，选 `2 → 8`。

### 其他部署入口

| 场景                | 菜单入口                                       | 准备事项                                                                              |
| ------------------- | ---------------------------------------------- | ------------------------------------------------------------------------------------- |
| VLESS + XHTTP + TLS | `9 → 1 → 8`                                | 准备域名，客户端需支持 XHTTP。                                                        |
| 线路机与落地机      | 落地机 `9 → 3 → 2 → 1`，线路机 `9 → 2` | 用落地机域名部署 SOCKS5 + TLS。在线路机导入配对链接，再用线路机生成的链接连接客户端。 |
| 已部署主机添加节点  | `9 → 4`                                     | 选择协议并按提示填写参数。                                                            |

TLS 向导选择「自动签发和续期」后，脚本按需安装 Certbot，签发证书并在续期后自动更新 Xray。请提前把域名指向本机，为 Certbot 预留公网 TCP 80。已有证书也可直接导入。

## 详细文档

完整的部署说明、数字菜单、命令行参考和故障排查见[项目 Wiki](https://gitea.970113.xyz/misuch/xray/wiki)或 [GitHub Wiki](https://github.com/howelltsang/xray/wiki)。

## 鸣谢

感谢 XTLS、Certbot 和 Let’s Encrypt 的维护者与贡献者，提供代理内核、配置文档和证书签发工具与服务。

[Xray-core](https://github.com/XTLS/Xray-core) · [Xray 配置文档](https://xtls.github.io/en/config/) · [Certbot](https://eff-certbot.readthedocs.io/en/stable/using.html) · [Let’s Encrypt](https://letsencrypt.org/)

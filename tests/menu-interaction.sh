#!/bin/bash
# Exercise the CLI and real terminal menus without a live Xray, ACME account or systemd.
set -euo pipefail
umask 077
cd -- "$(dirname -- "$0")/.."
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
mkdir "$root"/{base,conf,assets}
touch "$root/xray.service" "$root/assets/"{geoip,geosite}.dat
fixture=$root/manager.sh
printf 'source %q\n' "$PWD/xrayctl.sh" > "$fixture"
cat >> "$fixture" <<'STUB'
SCRIPT_PATH=$(readlink -f -- "${BASH_SOURCE[0]}")
D=${SCRIPT_PATH%/*}
BASE=$D/base CONF_DIR=$D/conf CERTBOT_ROOT=$D/letsencrypt
CONFIG=$CONF_DIR/config.json STATE=$BASE/state.json BACKUPS=$BASE/backups
JOURNAL=$BASE/pending UPDATE_JOURNAL=$BASE/update
CORE=$(readlink -f /bin/true) ASSETS=$D/assets UNIT=$D/xray.service
CERT_RENEW_WORKER=$BASE/cert-renew.sh TRAFFIC_WORKER=$BASE/traffic.sh
TRAFFIC_FILE=$BASE/traffic.json TRAFFIC_SOCKET=$D/traffic.sock
require_root() { :; }
require_install_system() { :; }
chgrp() { :; }
chown() { :; }
install() {
    if [[ $1 == -d ]]; then mkdir -p -- "${!#}"
    else command install "$@"; fi
}
validate_config() { jq -e '.inbounds | type=="array"' "$1" >/dev/null; }
service() {
    case $* in
        *ActiveState*) echo active ;;
        *LoadState*) echo loaded ;;
        restart) [[ ! -e $D/fail-restart ]] ;;
    esac
}
service_active() { :; }
service_healthy() { :; }
systemctl() { :; }
ip() {
    [[ $* == '-o address show up' ]] || return 1
    printf '%s\n' '2: eth0 inet 192.0.2.8/24 scope global eth0' \
        '2: eth0 inet6 2001:db8::7/64 scope global tentative' \
        '2: eth0 inet6 2001:db8::8/64 scope global'
}
certificate_install_automation() { touch "$D/enabled"; }
certbot() {
    local domain='' lineage='' live
    printf '%s\n' "$*" >> "$D/requests"
    if [[ $1 == renew ]]; then
        if [[ -e $D/fail-renew ]]; then echo 'Could not bind TCP port 80' >&2; return 1; fi
        echo 'Renewal successful'
        return 0
    fi
    while (( $# )); do
        case "$1" in -d) domain=$2 ;; --cert-name) lineage=$2 ;; esac
        shift
    done
    case $domain in
        missing.test)
            printf 'log %d\n' {1..40}
            echo 'DNS problem: NXDOMAIN looking up A for missing.test' >&2
            return 7 ;;
        silent.test) return 6 ;;
        site.test) ;;
        *) return 1 ;;
    esac
    live=$CERTBOT_ROOT/live/$lineage
    mkdir -p "$live" "$CERTBOT_ROOT/renewal"
    touch "$CERTBOT_ROOT/renewal/$lineage.conf"
    cp "$D/cert.pem" "$live/fullchain.pem"
    cp "$D/cert.pem" "$live/cert.pem"
    cp "$D/key.pem" "$live/privkey.pem"
}
# Simulate a missing package even on machines with qrencode installed.
command() {
    if [[ $* == '-v qrencode' && ! -e $D/installed ]]; then return 1; fi
    builtin command "$@"
}
install_dependency_packages() {
    [[ $* == qrencode ]] || return 1
    printf 'noisy installer %d\n' {1..80} >&2
    [[ ! -e $D/fail-install ]] || die 'install failed'
    touch "$D/installed"
}
qrencode() {
    local lines=21 i
    cat > "$D/encoded"
    [[ ! -e $D/empty-qr ]] || return 0
    if [[ $* == *'-m 2'* ]]; then lines=19; fi
    for (( i=0; i<lines; ++i )); do printf '\033[40;37;1mQR-ROW-%030d\033[0m\n' "$i"; done
}
if [[ $1 == setup ]]; then initial_state > "$STATE"; render_state "$STATE" > "$CONFIG"
else main "$@"; fi
STUB
cli() { bash "$fixture" "$@"; }
reject() {
    cp "$root/base/state.json" "$root/original"
    cp "$root/conf/config.json" "$root/running"
    if cli "$@" > "$root/screen" 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi
    cmp "$root/original" "$root/base/state.json"
    cmp "$root/running" "$root/conf/config.json"
}
menu() {
    local rows=$1 cols=$2
    shift 2
    printf '%s\n' "$@" | TERM=xterm-256color NO_COLOR=1 timeout 20 script -qec \
        "stty rows $rows cols $cols; bash '$fixture' menu" /dev/null > "$root/screen"
}
visible() { grep -Fq -- "$1" "$root/screen" || { echo "Expected on screen: $1" >&2; exit 1; }; }
absent() { if grep -Fq -- "$1" "$root/screen"; then echo "Unexpected on screen: $1" >&2; exit 1; fi; }
# Non-C collation can reject ASCII ranges in the terminal escape filter.
result_locale=${LC_ALL:-${LANG:-C}}
if [[ ${result_locale,,} == @(c|posix|c.utf8|c.utf-8) ]]; then
    while read -r candidate; do
        case ${candidate,,} in
            en_us.utf8|en_us.utf-8|zh_cn.utf8|zh_cn.utf-8) result_locale=$candidate; break ;;
        esac
    done < <(locale -a 2>/dev/null)
fi
visible_link() {
    local expected
    expected=$(cli url "$1" default)
    if [[ -z $expected ]] || ! grep -Fq -- "$expected" "$root/screen"; then
        echo "Missing share link for $1" >&2
        exit 1
    fi
    absent '操作完成'
}
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3 -subj /CN=site.test \
    -addext subjectAltName=DNS:site.test -keyout "$root/key.pem" -out "$root/cert.pem" 2>/dev/null
cli setup
for topic in add init edit wizard list; do
    cli help "$topic" > "$root/screen"
    visible '限制入站ip或域名'
    visible '限制出网ip'
done
for ip in 0.0.0.0 :: 0:0:0:0:0:0:0:0 ::ffff:192.0.2.1 0:0:0:0:0:FFFF:c000:201 ff02::1 255.255.255.255 192.0.2.0/24; do
    reject init standalone bad --protocol shadowsocks --listen "$ip"
done
reject init standalone bad --protocol shadowsocks --listen ::1 --host 127.0.0.1
cli init standalone v4 --protocol shadowsocks --listen 192.0.2.8 >/dev/null
cli add v6 --protocol vless --security reality --target site.test --listen 2001:db8::8 >/dev/null
[[ $(cli url v4 default) == *'@192.0.2.8:443#'* ]]
[[ $(cli url v6 default) == *'@[2001:db8::8]:443?'*'sni=site.test'* ]]
cli list | jq -e 'map(.listen_family) == ["ipv4","ipv6"]' >/dev/null
cli list | jq -e 'map(.egress_family)==["ipv4","ipv6"] and map(.egress_ip)==["192.0.2.8","2001:db8::8"]' >/dev/null
check_direct() {
    jq -e --arg tag "$1" --arg ip "$2" --arg strategy "$3" --arg blocked "$4" '
        [.routing.rules[] | select(.inboundTag == [$tag])] as $rules
        | .outbounds[0] == {tag:"direct",protocol:"freedom"} and ($rules | length) == 1 and
          any(.outbounds[]; .tag == $rules[0].outboundTag and .protocol == "freedom" and
              (.sendThrough // "") == $ip and .streamSettings.sockopt.domainStrategy == $strategy and
              .settings.finalRules == [{action:"block", ip:[$blocked]}])
    ' "$root/conf/config.json" >/dev/null
}
check_direct v4 192.0.2.8 ForceIPv4 ::/0
check_direct v6 2001:db8::8 ForceIPv6 0.0.0.0/0
cli disable v6 >/dev/null
jq -e '(.outbounds|length)==3 and (.routing.rules|length)==1' "$root/conf/config.json" >/dev/null
cli enable v6 >/dev/null
check_direct v6 2001:db8::8 ForceIPv6 0.0.0.0/0
reject outbound add direct-ip-192.0.2.8 --type direct
reject add bad --protocol socks --listen 192.0.2.8
visible 'allow-cleartext'
reject add bad --protocol shadowsocks --listen 192.0.2.8 --host '[2001:db8::1]'
reject edit v4 --host ::1
reject edit v6 --listen 0.0.0.0
reject wizard node v6 --host 192.0.2.8
cli info v4 --show-secret | jq 'del(.listen)' > "$root/inbound"
reject add bad --json "$root/inbound"
reject edit v4 --json "$root/inbound"
cli info v4 --show-secret | jq '.listen="::1" | .port=8443' > "$root/inbound"
reject edit v4 --json "$root/inbound" --host 192.0.2.8
cli add imported --json "$root/inbound" --host ::1 >/dev/null
check_direct imported '' ForceIPv6 0.0.0.0/0
[[ $(cli url imported default) == *'@[::1]:8443#'* ]]
cli delete imported >/dev/null
printf '%s\n' '{"protocol":"vless","listen":"@local","settings":{"decryption":"none","clients":[{"email":"demo","id":"00000000-0000-4000-8000-000000000001"}]}}' > "$root/inbound"
cli add socket --json "$root/inbound" >/dev/null
reject edit socket --listen ::
reject edit socket --bind-egress
cli delete socket >/dev/null
cp "$root/conf/config.json" "$root/original"
cli edit v6 --listen 192.0.2.9 --host 203.0.113.9 >/dev/null
check_direct v4 192.0.2.8 ForceIPv4 ::/0
check_direct v6 192.0.2.9 ForceIPv4 ::/0
[[ $(cli url v6 default) == *'@203.0.113.9:443?'* ]]
jq -e --slurpfile old "$root/original" '
    .inbounds[0] == $old[0].inbounds[0] and
    .inbounds[1] == ($old[0].inbounds[1] | .listen="192.0.2.9" | del(.streamSettings.sockopt))
' "$root/conf/config.json" >/dev/null
# An existing deployment has native direct routing and no binding metadata.
# Synchronizing the exit alone must not rewrite the NAT link or the other node.
jq 'del(.direct_egress)' "$root/base/state.json" > "$root/legacy"
cp "$root/legacy" "$root/base/state.json"
jq '.config' "$root/legacy" > "$root/conf/config.json"
cli wizard inspect v6 | jq -e '.egress_family=="" and .can_bind_egress' >/dev/null
before=$(cli url v6 default)
cli edit v6 --bind-egress >/dev/null
[[ $(cli url v6 default) == "$before" ]]
check_direct v6 192.0.2.9 ForceIPv4 ::/0
cli wizard inspect v4 | jq -e '.egress_family==""' >/dev/null
cli wizard inspect v6 | jq -e '.egress_ip=="192.0.2.9" and .egress_family=="ipv4"' >/dev/null
cli delete v6 >/dev/null
jq -e '.direct_egress==null' "$root/base/state.json" >/dev/null
jq -e '(.outbounds|length)==2 and .routing.rules==[]' "$root/conf/config.json" >/dev/null
echo '{"type":"field","inboundTag":["v4"],"port":"25","outboundTag":"block"}' > "$root/acl"
cli route add --json "$root/acl" >/dev/null
reject edit v4 --bind-egress
visible '普通直连路由'
cli edit v4 --listen 192.0.2.10 >/dev/null
jq -e --slurpfile acl "$root/acl" '.routing.rules==$acl and (.outbounds|length)==2' "$root/conf/config.json" >/dev/null
cli setup
echo '{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":1080}]}}' > "$root/upstream"
reject init relay bad --upstream "$root/upstream" --protocol shadowsocks --listen ::
cli init relay entry --upstream "$root/upstream" --protocol shadowsocks --listen ::1 >/dev/null
reject edit entry --bind-egress
cli wizard inspect entry | jq -e '.listen_family=="ipv6" and .upstream=="upstream" and .host=="::1"' >/dev/null
cp "$root/conf/config.json" "$root/relay"
cli edit entry --listen 127.0.0.1 >/dev/null
[[ $(cli url entry default) == *'@127.0.0.1:443#'* ]]
jq -e --slurpfile old "$root/relay" '
    $old[0].inbounds[0].streamSettings.sockopt.v6only == true and
    . == ($old[0] | .inbounds[0].listen="127.0.0.1" | del(.inbounds[0].streamSettings))
' "$root/conf/config.json" >/dev/null
cli wizard route entry direct >/dev/null
check_direct entry '' ForceIPv4 ::/0
cli wizard route entry upstream >/dev/null
cli wizard inspect entry | jq -e '.egress_family=="" and .upstream=="upstream"' >/dev/null
jq -e '(.outbounds|length)==3 and .routing.rules[0].outboundTag=="upstream"' "$root/conf/config.json" >/dev/null
# Exit-side listeners and source restrictions keep their separate semantics.
cli setup
cli init exit landing --listen 10.50.0.2 --source 10.50.0.3 >/dev/null
reject edit landing --bind-egress
cli edit landing --listen 10.50.0.4 >/dev/null
jq -e '.advertise.landing=="10.50.0.2" and .config.routing.rules[0].sourceIP==["10.50.0.3/32"]' "$root/base/state.json" >/dev/null
cli setup
cli init standalone demo --protocol socks --port 1080 --host 127.0.0.1 >/dev/null
cli url demo default | tr -d '\n' > "$root/url"
LC_ALL=$result_locale menu 24 80 2 8 1 1 1 0 0 0
visible '单条分享链接'
visible_link demo
(
    source ./xrayctl.sh
    menu_output=$root/result menu_ok='' menu_reset=''
    printf '\033[1;32m部署完成。\033[0m\n%s\n' "$(< "$root/url")" > "$menu_output"
    LC_ALL=$result_locale menu_show_result 部署结果 0 deploy last <<< 0 > "$root/screen"
    visible '部署完成。'
    absent '[1;32m'
    visible_link demo
    : > "$menu_output"
    menu_show_result 部署结果 0 deploy last <<< 0 > "$root/screen"
    visible '未收到部署结果'
    absent '操作完成'
    : > "$menu_output"
    menu_show_result 分享链接 0 url <<< 0 > "$root/screen"
    visible '未收到分享链接'
    absent '操作完成'
)
menu 24 80 6 1 0 0 0
absent 'TLS 域名（'
visible '暂无已导入证书'
for domain in missing.test silent.test; do
    status=0
    cli cert issue "$domain" --email admin@site.test > "$root/screen" 2>&1 || status=$?
    if [[ $domain == missing.test ]]; then [[ $status == 7 ]]; else [[ $status == 6 ]]; fi
    visible "$domain"
    visible 'DNS'
    visible 'AAAA'
    visible 'TCP 80'
done
menu 24 80 6 3 site.test admin@site.test no 0 0
[[ ! -e $root/enabled && $(wc -l < "$root/requests") == 2 ]]
# The third input recalls "missing" with Up, Up, Down, then appends the TLD.
menu 24 80 6 3 bad missing $'\e[A\e[A\e[B.test' invalid admin@site.test yes e site.test '' yes 0 0 0
visible '请输入完整的 TLS 域名'
visible '请输入有效邮箱'
visible 'DNS 解析失败'
visible '证书已保存'
[[ -e $root/enabled && $(wc -l < "$root/requests") == 4 ]]
grep -q -- '--standalone.*--email admin@site.test -d site.test .*--cert-name deploy-' "$root/requests"
touch "$root/fail-renew"
menu 24 80 6 5 0 0 0
visible '模拟续期失败'
visible '无法监听 TCP 80'
mv "$root/fail-renew" "$root/renew-fixed"
menu 24 80 6 4 0 0 0
visible 'Renewal successful'
menu 24 80 6 2 typo.test "$root/absent" "$root/cert.pem" a site.test "$root/cert.pem" "$root/key.pem" yes 0 0 0
visible '请输入可读取的证书链文件路径'
visible '不匹配 typo.test'
visible '无法读取私钥或私钥与证书不匹配'
visible '证书已保存'
for i in {01..12}; do
    mkdir "$root/conf/certs/test-$i"
    cp "$root/cert.pem" "$root/conf/certs/test-$i/fullchain.pem"
done
menu 16 80 6 1 n 1 0 p 0 0 0
absent 'TLS 域名（'
visible 'test-01'
visible '第 2 页'
visible 'DNS:site.test'
[[ $(grep -c '第 2 页' "$root/screen") == 2 ]]
menu 24 80 8 10 0 0 0
visible '服务与日志'
visible '查看最近 50 行日志'
menu 24 80 2 9 1 1 0 0 0
visible "$(< "$root/url")"
absent 'noisy installer'
absent '操作完成'
[[ $(grep -c QR-ROW "$root/screen") == 21 ]]
cmp "$root/url" "$root/encoded"
menu 20 40 2 9 1 1 1 0 0 0
visible '查看二维码'
visible '查看链接'
[[ $(grep -c QR-ROW "$root/screen") == 19 ]]
menu 12 40 2 9 1 1 0 0 0
visible '二维码至少需要'
visible "$(< "$root/url")"
absent 'QR-ROW'
cli member add m >/dev/null
cli member bind m demo default >/dev/null
LC_ALL=$result_locale menu 24 80 4 6 1 4 1 1 0 0 0
visible_link demo
menu 24 80 4 6 1 4 1 2 0 0 0
visible "$(< "$root/url")"
visible 'QR-ROW'
touch "$root/empty-qr"
if cli qr demo default > "$root/screen" 2>&1; then exit 1; fi
visible "$(< "$root/url")"
visible '生成二维码失败'
mv "$root/installed" "$root/fail-install"
if cli qr demo default > "$root/screen" 2>&1; then exit 1; fi
visible "$(< "$root/url")"
visible '安装 qrencode 失败'
menu 24 80 2 9 1 1 0 0 0
visible "$(< "$root/url")"
visible '安装 qrencode 失败'
absent '操作完成'
if (( EUID == 0 )); then
    # Exercise Readline's arrows, Home and End, duplicate names, invalid port and address.
    menu 30 90 2 10 3 demo 'bad/name' $'tp\e[Hxh\e[Ct\e[F2\e[Ds' 70000 1081 bad-ip 127.0.0.1 '' yes 0 0 0 0
    visible '节点名已存在'
    visible '无效端口'
    visible '监听地址必须是 IP'
    jq -e '.inbounds[1] | .tag=="xhttps2" and .port==1081 and .listen=="127.0.0.1"' "$root/conf/config.json" >/dev/null
    LC_ALL=$result_locale menu 30 90 2 10 8 tls-node 1082 '' wrongpath /api other.test a site.test 1 yes 0 0 0 0
    visible_link tls-node
    visible '传输路径必须以 / 开头'
    visible '没有可用的证书覆盖该域名'
    visible '更正域名'
    jq -e '.inbounds[2] | .tag=="tls-node" and .port==1082 and .streamSettings.xhttpSettings.path=="/api"' "$root/conf/config.json" >/dev/null
    jq -e '.advertise["tls-node"]=="site.test"' "$root/base/state.json" >/dev/null
    # Keep the port, transport and path across a failed ACME challenge.
    LC_ALL=$result_locale menu 30 90 9 1 a 8 retry 127.0.0.1 /retry 1083 missing.test 3 0 2 '' 1 admin@site.test yes e site.test '' yes 0 0 0 0 0
    visible_link retry
    visible '没有可用的证书覆盖该域名'
    visible 'DNS 解析失败'
    visible '部署完成'
    jq -e '.inbounds[3] | .tag=="retry" and .port==1083 and .streamSettings.xhttpSettings.path=="/retry"' "$root/conf/config.json" >/dev/null
    jq -e '.advertise.retry=="site.test"' "$root/base/state.json" >/dev/null
    cli cert auto-renew > "$root/screen"
    visible 'Renewal successful'
    grep -q -- 'renew .*--non-interactive --cert-name deploy-' "$root/requests"
    cp "$root/conf/config.json" "$root/old.json"
    touch "$root/fail-restart"
    menu 30 90 2 10 6 rollback 1084 '' '' yes 0 0 0 0
    visible '已恢复旧配置'
    cmp "$root/old.json" "$root/conf/config.json"
    [[ ! -e $root/base/pending ]]
    mv "$root/fail-restart" "$root/restart-fixed"
    # An implicit TLS SNI must survive migration to an IPv6 literal.
    cli edit tls-node --listen 2001:db8::8 >/dev/null
    [[ $(cli url tls-node default) == *'@[2001:db8::8]:1082?'*'sni=site.test'*'host=site.test'* ]]
    cli wizard node tls-node --host 2001:db8::9 >/dev/null
    cli wizard node tls-node --domain site.test >/dev/null
    [[ $(cli url tls-node default) == *'@[2001:db8::9]:1082?'*'sni=site.test'* ]]
    cert=$(jq -r '.inbounds[2].streamSettings.tlsSettings.certificates[0].certificateFile | split("/")[-2]' "$root/conf/config.json")
    cli add vm6 --protocol vmess --listen 2001:db8::10 --cert "$cert" --domain site.test --transport grpc >/dev/null
    cli url vm6 default | cut -c9- | base64 -d | jq -e '.add=="2001:db8::10" and .sni=="site.test" and .net=="grpc"' >/dev/null
    cli add trojan6 --protocol trojan --listen 2001:db8::11 --cert "$cert" --domain site.test --transport ws >/dev/null
    [[ $(cli url trojan6 default) == *'@[2001:db8::11]:443?'*'sni=site.test'*'host=site.test'* ]]
    cli add proxy6 --protocol http --listen ::1 --port 8888 >/dev/null
    reject edit proxy6 --listen 192.0.2.8
    visible 'allow-cleartext'
    cli edit proxy6 --listen 192.0.2.8 --allow-cleartext >/dev/null
    [[ $(cli url proxy6 default) == *'@192.0.2.8:8888' ]]
    cli setup
    menu 32 110 2 10 3 v6 1085 :: 6 1 192.0.2.8 '' yes 0 0 0 0
    visible '必须绑定一个具体 IP'
    visible '已选择本机 IP 2001:db8::8'
    visible '必须同为 IPv4 或同为 IPv6'
    visible '限制入站ip或域名 · 仅 IPv6，监听 2001:db8::8'
    visible '限制出网ip · 普通直连仅使用 IPv6'
    check_direct v6 2001:db8::8 ForceIPv6 0.0.0.0/0
    visible_link v6
    [[ $(cli url v6 default) == *'@[2001:db8::8]:1085#'* ]]
    mv "$root/empty-qr" "$root/qr-fixed"
    mv "$root/fail-install" "$root/installed"
    menu 32 110 2 9 1 1 0 0 0
    [[ $(<"$root/encoded") == "$(cli url v6 default)" ]]
    menu 32 110 2 4 1 2 4 1 '' yes 0 0 0
    visible '限制入站ip或域名（监听 IP 和链接地址）'
    visible '只修改链接地址（IP 或域名）'
    visible '限制出网ip · 仅 IPv6，源地址 2001:db8::8'
    visible '已选择本机 IP 192.0.2.8'
    [[ $(cli url v6 default) == *'@192.0.2.8:1085#'* ]]
    check_direct v6 192.0.2.8 ForceIPv4 ::/0
    # Upgrade an IPv4 listener on both menu paths, preserving its credentials.
    jq 'del(.direct_egress)' "$root/base/state.json" > "$root/legacy"
    cp "$root/legacy" "$root/base/state.json"
    jq '.config' "$root/legacy" > "$root/conf/config.json"
    before=$(cli url v6 default)
    menu 32 110 2 4 1 4 no 0 0 0
    visible '限制出网ip（直连跟随监听 IP）'
    cmp "$root/legacy" "$root/base/state.json"
    touch "$root/fail-restart"
    menu 32 110 2 4 1 4 yes 0 0 0 0
    visible '已恢复旧配置'
    cmp "$root/legacy" "$root/base/state.json"
    mv "$root/fail-restart" "$root/restart-fixed"
    menu 32 110 9 1 3 4 yes 0 0 0 0
    visible '修改节点参数或服务 · 限制入站ip或域名'
    visible '连接与路由 · 限制出网ip'
    visible '限制出网ip · 普通直连未绑定监听 IP'
    visible '限制出网ip · 仅 IPv4，源地址 192.0.2.8'
    check_direct v6 192.0.2.8 ForceIPv4 ::/0
    [[ $(cli url v6 default) == "$before" ]]
    cli setup
    cp "$root/base/state.json" "$root/before-cancel"
    menu 32 110 9 1 4 cancel 6 0 0 0 0 0
    cmp "$root/before-cancel" "$root/base/state.json"
    menu 32 110 9 1 8 web 0.0.0.0 4 1 /path 1086 site.test 3 1 '' yes 0 0 0 0
    visible '必须绑定一个具体 IP'
    visible '限制入站ip或域名 · 仅 IPv4，监听 192.0.2.8'
    visible '限制出网ip · 普通直连仅使用 IPv4'
    check_direct web 192.0.2.8 ForceIPv4 ::/0
    visible_link web
    [[ $(cli url web default) == *'@192.0.2.8:1086?'*'sni=site.test'*'host=site.test'* ]]
    # Model a pre-upgrade wildcard with an implicit TLS SNI and a custom socket option.
    jq 'del(.direct_egress) | .config.inbounds[0] |= (.listen="0.0.0.0" | del(.streamSettings.tlsSettings.serverName)
        | .streamSettings.sockopt.tcpFastOpen=true) | .advertise.web="site.test"' \
        "$root/base/state.json" > "$root/legacy"
    cp "$root/legacy" "$root/base/state.json"
    jq '.config' "$root/legacy" > "$root/conf/config.json"
    menu 32 110 9 1 0 0 0
    visible '通配监听'
    cmp "$root/legacy" "$root/base/state.json"
    menu 32 110 9 1 1 6 1 '' yes 0 0 0 0
    check_direct web 2001:db8::8 ForceIPv6 0.0.0.0/0
    [[ $(cli url web default) == *'@[2001:db8::8]:1086?'*'sni=site.test'* ]]
    jq -e '.inbounds[0].streamSettings.sockopt == {tcpFastOpen:true,v6only:true}' "$root/conf/config.json" >/dev/null
    cli setup
    menu 32 110 9 1 2 local6 v6 1088 yes 0 0 0 0
    check_direct local6 '' ForceIPv6 0.0.0.0/0
    visible '限制出网ip · 仅 IPv6，源地址由系统选择'
    [[ $(cli url local6 default) == *'@[::1]:1088' ]]
    cli setup
    menu 32 110 9 2 4 relay '' 6 1 1087 '' no 0 0 0 0
    cmp "$root/before-cancel" "$root/base/state.json"
    menu 32 110 9 2 4 relay '' 6 1 1087 '' yes 0 0 0 0
    visible '限制入站ip或域名 · 仅 IPv6，监听 2001:db8::8'
    visible '限制出网ip · 出网 IP 由落地机决定'
    visible '限制出网ip · 已阻断，待配置落地机'
    absent '普通直连仅使用'
    visible_link relay
    cli wizard inspect relay | jq -e '.role=="relay" and .listen=="2001:db8::8" and .route_kind=="blocked"' >/dev/null
    cp "$root/base/state.json" "$root/before-edit"
    touch "$root/fail-restart"
    menu 32 110 9 2 2 7 4 1 '' yes 0 0 0 0
    visible '限制入站ip或域名（监听 IP 和链接地址）'
    visible '已恢复旧配置'
    cmp "$root/before-edit" "$root/base/state.json"
    [[ ! -e $root/base/pending ]]
    mv "$root/fail-restart" "$root/restart-fixed"
    cli setup
    cli init relay entry --upstream "$root/upstream" --protocol shadowsocks --listen 192.0.2.8 --host site.test >/dev/null
    for path in '2 1 1' '2 4 1' '9 2 3'; do
        read -r -a route <<< "$path"
        menu 32 110 "${route[@]}" 0 0 0 0
        visible '限制入站ip或域名 · 仅 IPv4，监听 192.0.2.8，链接地址 site.test'
        visible '限制出网ip · 出网 IP 由落地机决定'
        absent '直连跟随监听 IP'
    done
fi
echo 'Client IP, menu, Certbot and QR regression tests passed'

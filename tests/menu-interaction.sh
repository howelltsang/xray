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
fi
echo 'Menu, Certbot and QR regression tests passed'

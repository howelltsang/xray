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
# One effective route per entry, including after switching just one of several
# entries sharing an exit. Check both the wizard and the generated Xray rules.
check_relays() {
    cli wizard nodes | jq -e --argjson expected "$1" '
        all(.[]; .role=="relay" and .route=="ready" and .route_scoped) and
        (map({key:.tag,value:.upstream}) | from_entries) == $expected
    ' >/dev/null
    jq -e --argjson expected "$1" '
        (.routing.rules|length) == ($expected|length) and
        all(.routing.rules[]; (.inboundTag|length)==1) and
        (.routing.rules | map({key:.inboundTag[0],value:.outboundTag}) | from_entries) == $expected
    ' "$root/conf/config.json" >/dev/null
}
cli setup
echo 'socks5://user:secret@10.0.0.1:1080' > "$root/east"
echo 'socks5tls://user:secret@west.test:443' > "$root/west"
cli init relay a --protocol socks --port 1081 --exit-link "$root/east" >/dev/null
cp "$root/conf/config.json" "$root/first"
reject outbound add west --exit-link "$root/west" --type direct
reject outbound add west --exit-link "$root/upstream"
reject outbound add upstream --exit-link "$root/west"
cli outbound add west --exit-link "$root/west" >/dev/null
jq -e --slurpfile before "$root/first" 'del(.outbounds[-1]) == $before[0]' "$root/conf/config.json" >/dev/null
reject wizard create relay b --protocol socks --outbound direct
reject wizard create relay b --protocol socks --outbound west --exit-link "$root/east"
cli wizard create relay b --protocol socks --port 1082 --outbound upstream >/dev/null
cli wizard create relay c --protocol http --port 1083 --outbound west >/dev/null
check_relays '{"a":"upstream","b":"upstream","c":"west"}'
cli wizard nodes | jq -e 'map(.upstream_endpoint)==["10.0.0.1:1080","10.0.0.1:1080","west.test:443"]' >/dev/null
reject wizard route b unknown
reject wizard route b block
touch "$root/fail-restart"
reject wizard route b west
visible '已恢复旧配置'
mv "$root/fail-restart" "$root/recovered"
before=$(cli url b default)
cli wizard route b west >/dev/null
[[ $(cli url b default) == "$before" ]]
check_relays '{"a":"upstream","b":"west","c":"west"}'
cli outbound remove-upstream upstream >/dev/null
cli wizard nodes | jq -e 'map(.route_kind)==["blocked","upstream","upstream"] and
    .[0].role=="relay" and .[1].upstream=="west" and .[2].upstream=="west"' >/dev/null
cli wizard route a west >/dev/null
check_relays '{"a":"west","b":"west","c":"west"}'

# The node that created an outbound may not overwrite it once another node
# uses it. Releasing a pending entry should not leave an orphan blackhole.
cli setup
cli wizard create relay owner --protocol socks --port 1080 --exit-link "$root/east" >/dev/null
cli wizard create relay copy --protocol socks --port 1081 >/dev/null
cli wizard route copy upstream-owner >/dev/null
jq -e '(.outbounds | map(.tag)) == ["direct","block","upstream-owner"]' "$root/conf/config.json" >/dev/null
cli wizard relay owner --exit-link "$root/west" >/dev/null
check_relays '{"owner":"upstream-owner-2","copy":"upstream-owner"}'
cli wizard inspect copy | jq -e '.upstream_endpoint=="10.0.0.1:1080"' >/dev/null
cli delete owner >/dev/null
cli outbound remove-upstream upstream-owner >/dev/null
cli wizard route copy upstream-owner-2 >/dev/null
check_relays '{"copy":"upstream-owner-2"}'

# Split a legacy shared rule, keeping the rest intact. Never bypass an ACL.
cli wizard create relay other --protocol socks --port 1082 --outbound upstream-owner-2 >/dev/null
cli outbound add east --exit-link "$root/east" >/dev/null
echo '{"type":"field","inboundTag":["copy","other"],"outboundTag":"upstream-owner-2","ruleTag":"shared"}' > "$root/shared"
cli route edit 1 --json "$root/shared" >/dev/null
cli wizard route other east >/dev/null
check_relays '{"copy":"upstream-owner-2","other":"east"}'
jq -e '.routing.rules[1].ruleTag=="shared" and .routing.rules[1].inboundTag==["copy"]' "$root/conf/config.json" >/dev/null
echo '{"type":"field","port":"25","outboundTag":"block"}' > "$root/global"
cli route add --json "$root/global" >/dev/null
cli route move 3 1 >/dev/null
cli wizard route copy east >/dev/null
jq -e --slurpfile acl "$root/global" '.routing.rules[0]==$acl[0]' "$root/conf/config.json" >/dev/null
echo '{"type":"field","port":"25","outboundTag":"upstream-owner-2"}' > "$root/global"
cli route edit 1 --json "$root/global" >/dev/null
reject wizard route copy east
visible '前置全局路由'
# Exit-side listeners and source restrictions keep their separate semantics.
cli setup
cli init exit landing --listen 10.50.0.2 --source 10.50.0.3 >/dev/null
reject edit landing --bind-egress
cli edit landing --listen 10.50.0.4 >/dev/null
jq -e '.advertise.landing=="10.50.0.2" and .config.routing.rules[0].sourceIP==["10.50.0.3/32"]' "$root/base/state.json" >/dev/null

# Legacy single-source exits need no migration. Labels belong to one exit,
# stay out of Xray JSON and do not cause a restart.
cli wizard relays list landing | jq -e '.==[{id:"10.50.0.3/32",source:"10.50.0.3/32",name:"",remark:""}]' >/dev/null
cli wizard relays add landing 10.50.0.5 --name '线路 A' --remark '备用 1' >/dev/null
reject wizard relays add landing 10.50.0.5/32
reject wizard relays add landing 10.50.0.0/24
reject wizard relays add landing '10.50.0.6,10.50.0.7'
reject wizard relays add landing 203.0.113.7
reject wizard relays remove landing 10.50.0.5
reject wizard relays edit landing 10.50.0.5 --name $'bad\nname'
reject wizard relays edit landing 10.50.0.9 --name absent
cp "$root/conf/config.json" "$root/unlabelled"
touch "$root/fail-restart"
cli wizard relays edit landing 10.50.0.5 --name '上海 A' >/dev/null
cmp "$root/unlabelled" "$root/conf/config.json"
reject wizard relays remove landing 10.50.0.5 --yes
visible '已恢复旧配置'
reject wizard relays add landing 10.50.0.8 --name rollback
mv "$root/fail-restart" "$root/restart-fixed"
cli wizard relays list landing | jq -e 'length==2 and .[1].name=="上海 A" and .[1].remark=="备用 1"' >/dev/null
cli wizard relays edit landing 10.50.0.5 --remark '' >/dev/null
cli wizard exit-source landing 10.50.0.5 '10.50.1.7/24，10.50.2.1' >/dev/null
cli wizard relays list landing | jq -e 'map(.id)==["10.50.0.5/32","10.50.1.0/24","10.50.2.1/32"] and .[0].name=="上海 A" and .[0].remark==""' >/dev/null
reject wizard relays add landing 10.50.1.8
reject wizard exit-source landing 10.50.0.5 'bad-source'
cli wizard create exit another --listen 10.50.0.20 --port 2080 --source 10.50.0.5 --source=10.50.0.6 >/dev/null
cli wizard relays edit another 10.50.0.5 --name '上海 B' >/dev/null
jq '.routing.rules[:2]' "$root/conf/config.json" > "$root/first-rules"
cli wizard relays remove landing 10.50.0.5/32 --yes >/dev/null
cli wizard relays add landing 10.50.0.5 >/dev/null
jq '.routing.rules[:2]' "$root/conf/config.json" | cmp - "$root/first-rules"
cli wizard relays list landing | jq -e '.[2].name==""' >/dev/null
cli wizard relays list another | jq -e '.[0].name=="上海 B"' >/dev/null
cli wizard exit-source another 10.50.0.6 >/dev/null
jq -e 'has("relay_labels")|not' "$root/base/state.json" >/dev/null
cli wizard relays remove another 10.50.0.6 --yes >/dev/null
cli wizard inspect another | jq -e '.role=="exit" and .route_kind=="blocked" and .relay_count==0' >/dev/null
jq -e '[.routing.rules[] | select(.inboundTag==["another"])]==[{type:"field",inboundTag:["another"],outboundTag:"block"}]' "$root/conf/config.json" >/dev/null
reject wizard route another direct
cli wizard relays add another 10.50.0.7 --name restored >/dev/null
cli wizard inspect another | jq -e '.route=="ready" and .sources==["10.50.0.7/32"] and .relay_count==1' >/dev/null
cli delete another >/dev/null
jq -e 'has("relay_labels")|not' "$root/base/state.json" >/dev/null
echo '{"type":"field","inboundTag":["landing"],"port":"25","outboundTag":"block"}' > "$root/custom-rule"
cli route add --json "$root/custom-rule" >/dev/null
reject wizard relays remove landing 10.50.0.5 --yes
reject wizard relays add landing 10.50.0.9
cli setup
reject init exit bad --listen 10.50.0.2 --source 10.50.0.3 --source ''
reject init exit bad --listen 10.50.0.2 --source '10.50.0.3,,10.50.0.4'
reject init exit bad --listen 10.50.0.2 --source 10.50.0.3 --source fd12::4
reject init exit bad --listen fd12::2 --source fd12::3 --source fd12:0:0::3/128
cli init exit ula --listen fd12::2 --source fd12::3 --source fd13::1/64 >/dev/null
reject wizard relays add ula fd13::7
cli wizard relays remove ula fd12::3 --yes >/dev/null
cli wizard relays list ula | jq -e 'map(.id)==["fd13:0:0:0:0:0:0:0/64"]' >/dev/null

cli setup
cli init standalone demo --protocol socks --port 1080 --host 127.0.0.1 >/dev/null
reject wizard relays add demo 10.50.0.3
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
    menu 32 110 9 4 0 0 0
    visible '一键部署 · 选择线路节点'
    visible 'relay · shadowsocks · [2001:db8::8]:1087'
    visible '已阻断，待选择落地机'
    visible '线路机 · relay'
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
    # Add a named exit without moving the original entry. Pick it during
    # deployment, then move only the original entry to share it.
    cp "$root/base/state.json" "$root/before-landing"
    menu 32 110 3 10 west invalid "$(<"$root/west")" no 0 0
    visible '无效的落地机连接链接'
    cmp "$root/base/state.json" "$root/before-landing"
    menu 32 110 3 10 west "$(<"$root/west")" yes 0 0 0
    visible '添加落地机出站 west'
    cli outbound list west | jq -e '.[0].settings.servers[0].address=="west.test"' >/dev/null
    menu 32 110 9 2 5 2 second 2 1091 yes 0 0 0 0 0
    visible '已复用落地机出站 west'
    check_relays '{"entry":"upstream","second":"west"}'
    menu 32 110 9 2 1 3 2 2 no 0 0 0 0
    visible '→ west west.test:443'
    check_relays '{"entry":"upstream","second":"west"}'
    menu 32 110 9 2 1 3 2 2 yes 0 0 0 0 0
    check_relays '{"entry":"west","second":"west"}'
    menu 32 110 3 1 0 0 0
    visible 'west.test:443 节点 entry、second'
    absent 'secret'

    # Menu 9 opens a node picker before the role shortcuts. No role choice
    # is required to move one entry or to add another relay from here.
    menu 32 110 9 5 3 2 1 yes 0 0 0 0
    visible '线路机 · second'
    visible '→ upstream 127.0.0.1:1080'
    check_relays '{"entry":"west","second":"upstream"}'
    menu 32 110 9 a 2 third 2 1092 yes 0 0 0
    visible '新建线路节点'
    visible 'third · socks · 127.0.0.1:1092'
    check_relays '{"entry":"west","second":"upstream","third":"west"}'
    cli disable third >/dev/null
    cli wizard create standalone local --protocol socks --port 1093 >/dev/null
    cli wizard create exit landing --listen 10.50.0.2 --source 10.50.0.3 >/dev/null
    cp "$root/base/state.json" "$root/before-picker"
    menu 12 48 9 99 n 4 0 p 0 0
    visible '请选择本页列出的操作'
    visible '线路机 · third'
    [[ $(grep -c '第 2 页' "$root/screen") == 2 ]]
    visible '已禁用'
    absent 'local · socks'
    absent 'landing · socks'
    cmp "$root/base/state.json" "$root/before-picker"

    # Both TLS templates accept multiple public sources of the listener's family.
    cli setup
    exit_tls=(--listen 0.0.0.0 --cert "$cert" --domain site.test)
    reject init exit bad "${exit_tls[@]}" --source 0.0.0.0/0 --source 203.0.113.10
    cli init exit secure "${exit_tls[@]}" --source 203.0.113.10 --source 198.51.100.9 >/dev/null
    cli wizard relays remove secure 203.0.113.10 --yes >/dev/null
    cli wizard inspect secure | jq -e '.protocol=="trojan" and .sources==["198.51.100.9/32"]' >/dev/null
    cli wizard create exit encrypted "${exit_tls[@]}" --port 8443 --socks-tls --source 203.0.113.10 >/dev/null
    cli wizard relays add encrypted 198.51.100.9 --name second >/dev/null
    cli wizard inspect encrypted | jq -e '.protocol=="socks" and .security=="tls" and .relay_count==2' >/dev/null
    reject wizard relays add encrypted 0.0.0.0/0

    # Both landing wizards manage individual relays on the same exit.
    cli setup
    menu 36 112 9 3 2 2 hub 10.50.0.2 '10.50.0.3 10.50.0.4' 1080 yes 0 0 0 0
    visible '已允许 2 个来源'
    visible '线路机管理'
    cp "$root/base/state.json" "$root/before-relays"
    menu 36 112 3 4 5 a invalid 10.50.0.5 cancelled '' no 0 0 0 0
    visible '无效的线路机来源'
    cmp "$root/base/state.json" "$root/before-relays"
    menu 36 112 9 3 5 a 10.50.0.5 '深圳' '备用入口' yes 0 0 0 0 0
    visible '深圳 · 10.50.0.5/32'
    visible '备用入口'
    menu 36 112 3 4 5 3 1 '广州' 0 3 2 '电信' 0 0 0 0 0
    visible '线路机详情 · hub'
    cli wizard relays list hub | jq -e 'length==3 and .[2].name=="广州" and .[2].remark=="电信"' >/dev/null
    cp "$root/base/state.json" "$root/before-relays"
    menu 36 112 9 3 5 3 3 no 0 0 0 0
    cmp "$root/base/state.json" "$root/before-relays"
    menu 36 112 9 3 7 '10.50.0.4,10.50.0.5' no 0 0 0
    visible '将移除 10.50.0.3'
    cmp "$root/base/state.json" "$root/before-relays"
    touch "$root/fail-restart"
    menu 36 112 9 3 5 1 3 yes 0 0 0 0 0
    visible '已恢复旧配置'
    cmp "$root/base/state.json" "$root/before-relays"
    mv "$root/fail-restart" "$root/restart-fixed"
    menu 36 112 3 4 5 1 3 yes 0 0 0 0 0
    cli wizard relays list hub | jq -e 'map(.source)==["10.50.0.4/32","10.50.0.5/32"] and .[1].name=="广州"' >/dev/null

    # The reply for a named WireGuard import belongs to that exit, even when
    # both invitations assigned the same tunnel slot on different machines.
    for name in east west; do
        cli setup
        cli init exit "$name" --wireguard --host "$name.test" >/dev/null
        cli wireguard invite "$name" > "$root/$name.invite"
    done
    cli setup
    for name in east west; do
        cli outbound add "$name" --exit-link "$root/$name.invite" > "$root/screen"
        reply=$(cli wireguard relay-link "$name")
        visible "$reply"
        [[ $reply == *"@$name.test:51820?peer="* ]]
    done
    cli wizard create relay one --protocol socks --port 1091 --outbound east >/dev/null
    cli wizard create relay two --protocol socks --port 1092 --outbound west >/dev/null
    check_relays '{"one":"east","two":"west"}'
    cli wizard nodes | jq -e 'map(.upstream_endpoint)==["east.test:51820","west.test:51820"]' >/dev/null

    # Register a native WireGuard reply and a second distinct public key.
    cli setup
    cli init exit hub --wireguard --host 192.0.2.1 >/dev/null
    cli wireguard invite hub > "$root/hub.invite"
    menu 36 112 3 4 5 a i 0 0 0 0 0
    visible "$(<"$root/hub.invite")"
    cli outbound add back --exit-link "$root/hub.invite" >/dev/null
    reply=$(cli wireguard relay-link back)
    first=$(cli wireguard key)
    other=$(<"$root/east.invite")
    other=${other#wireguard://}
    other=${other%%@*}
    menu 36 112 9 3 5 a "$reply" '广州' '主线' yes 0 0 0 0 0
    visible '广州 · 隧道 2'
    cli wizard relays add hub "$other" --name '深圳' --remark '备用' >/dev/null
    cli wireguard peer add hub "$reply" >/dev/null
    cli wizard relays list hub | jq -e --arg first "$first" --arg other "$other" '
        map(.id)==[$first,$other] and map(.slot)==[2,3] and map(.name)==["广州","深圳"]
        and map(.remark)==["主线","备用"] and all(.[]; .sendThrough=="192.0.2.1")' >/dev/null
    reject wizard relays add hub "$other" --name duplicate
    reject wizard relays remove hub "$first"
    cli wizard relays edit hub "$other" --name '上海' >/dev/null
    menu 36 112 3 4 5 1 3 yes 0 0 0 0 0
    visible '上海 · 隧道 3'
    cli wireguard peer list hub | jq -e --arg other "$other" 'length==1 and
        (.[0] | .publicKey==$other and .slot==3 and .name=="上海" and .remark=="备用" and .sendThrough=="192.0.2.1")' >/dev/null
    jq -e --arg other "$other" '(.relay_labels.hub|keys)==[$other] and (.wireguard_egress.hub|keys)==[$other]' "$root/base/state.json" >/dev/null
    cli wizard relays remove hub "$other" --yes >/dev/null
    cli wizard relays list hub | jq -e '.==[]' >/dev/null
    jq -e 'has("relay_labels") or has("wireguard_egress") | not' "$root/base/state.json" >/dev/null
fi
echo 'Client IP, menu, Certbot and QR regression tests passed'

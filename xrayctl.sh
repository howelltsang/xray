#!/bin/bash
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

VERSION=1.1.0
PROJECT_SOURCE_URL=https://github.com/howelltsang/xray
SCRIPT_PATH=$(readlink -f -- "${BASH_SOURCE[0]}")
BASE=/var/lib/xrayctl
CONF_DIR=/usr/local/etc/xray
CONFIG=$CONF_DIR/config.json
STATE=$BASE/state.json
JOURNAL=$BASE/pending.json
UPDATE_JOURNAL=$BASE/update-pending.json
BACKUPS=$BASE/backups
CORE=/usr/local/bin/xray
ASSETS=/usr/local/share/xray
UNIT=/etc/systemd/system/xray.service
TRAFFIC_FILE=$BASE/traffic.json
TRAFFIC_WORKER=$BASE/traffic.sh
TRAFFIC_TIMER=xrayctl-traffic.timer
TRAFFIC_SERVICE=xrayctl-traffic.service
TRAFFIC_SOCKET=/run/xrayctl-stats/api.sock
TRAFFIC_MARKER='# Managed by xrayctl for traffic statistics'
CERTBOT_ROOT=/etc/letsencrypt
CERT_RENEW_SERVICE=xrayctl-cert-renew.service
CERT_RENEW_TIMER=xrayctl-cert-renew.timer
CERT_RENEW_WORKER=$BASE/cert-renew.sh
CERT_RENEW_MARKER='# Managed by xrayctl for Certbot renewal'
SYSTEM_WG_INTERFACE=xrayctl-wg
SYSTEM_WG_CONFIG=/etc/wireguard/$SYSTEM_WG_INTERFACE.conf
SYSTEM_WG_SERVICE=wg-quick@$SYSTEM_WG_INTERFACE.service
SYSTEM_WG_ORDER=/etc/systemd/system/$SYSTEM_WG_SERVICE.d/xrayctl.conf
IPV6_SYSCTL_DIR=/proc/sys/net/ipv6/conf
IPV6_SYSCTL_CONFIG=/etc/sysctl.d/99-z-xrayctl-ipv6.conf
WORK=

terminal_color_enabled() {
    [[ -t $1 && -z ${NO_COLOR:-} && -n ${TERM:-} && $TERM != dumb ]]
}

strip_terminal_escapes() {
    # CSI ranges describe ASCII bytes. Localized collation can reject [0-?].
    LC_ALL=C sed -E $'s/\x1b\\[[0-?]*[ -/]*[@-~]//g' "$@"
}

print_error() {
    if [[ -t 0 && -t 1 ]] && terminal_color_enabled 2; then
        printf '\033[1;31m错误：\033[0m%s\n' "$*" >&2
    else
        printf '错误：%s\n' "$*" >&2
    fi
}

die() {
    print_error "$@"
    exit 1
}

usage_error() {
    print_error "$@"
    exit 2
}

need() {
    local executable
    for executable; do
        command -v -- "$executable" >/dev/null || die "缺少命令 $executable，请先安装发行版提供的相应软件包"
    done
}

require_root() {
    (( EUID == 0 )) || die '此操作需要 root（sudo）'
}

require_tag() {
    [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$ ]] || die "无效标识：$1"
}

require_port() {
    [[ $1 =~ ^0*([0-9]{1,5})$ ]] &&
        (( 10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 65535 )) ||
        die '无效端口，范围为 1–65535'
}

require_transport_path() {
    [[ $1 == /* && $1 != *[[:space:][:cntrl:]]* ]] ||
        die '传输路径必须以 / 开头且不能包含空白或控制字符'
}

require_core_version() {
    [[ $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]] || die '必须指定 vX.Y.Z 格式的固定版本'
}

require_traffic_period() {
    [[ -z $1 || $1 =~ ^[0-9]{4}-(0[1-9]|1[0-2])$ ]] || usage_error '账期起始月份应为 YYYY-MM'
}

require_probe_url() {
    [[ $1 =~ ^https?://[^/@?#[:space:]]+([/?#].*)?$ && ! $1 =~ [[:space:][:cntrl:]] ]] ||
        usage_error '请输入有效的 HTTP 或 HTTPS 测试地址'
}

uuid() {
    local value
    IFS= read -r value </proc/sys/kernel/random/uuid
    printf '%s\n' "$value"
}

random_password() {
    need openssl
    openssl rand -base64 "${1:-24}" | tr '/+' '_-' | tr -d '='
}

new_workdir() {
    WORK=$(mktemp -d /tmp/xrayctl.XXXXXXXX) || die '无法创建临时工作目录'
    trap 'rm -rf -- "$WORK"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

ipv4_valid() {
    local address=$1 octet
    local -a octets
    [[ $address =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<<"$address"
    for octet in "${octets[@]}"; do
        [[ $octet == 0 || $octet != 0* ]] && (( 10#$octet <= 255 )) || return 1
    done
}

ipv6_groups() {
    local address=$1 left right suffix ipv4_tail groups=0
    local -a halves=() before=() after=() octets
    if [[ $address == *.* ]]; then
        [[ $address == *:* ]] || return 1
        suffix=${address##*:}
        ipv4_valid "$suffix" || return 1
        IFS=. read -r -a octets <<<"$suffix"
        printf -v ipv4_tail '%x:%x' "$((10#${octets[0]} * 256 + 10#${octets[1]}))" \
            "$((10#${octets[2]} * 256 + 10#${octets[3]}))"
        address=${address%:*}:$ipv4_tail
    fi
    if [[ $address == *::* ]]; then
        left=${address%%::*}
        right=${address#*::}
        halves=("$left" "$right")
    else
        [[ -n $address ]] || return 1
        halves=("$address")
    fi
    local half
    for half in "${halves[@]}"; do
        [[ -z $half || $half =~ ^[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{1,4})*$ ]] || return 1
    done
    IFS=: read -r -a before <<<"${halves[0]}"
    if (( ${#halves[@]} == 1 )); then
        (( ${#before[@]} == 8 )) || return 1
    else
        IFS=: read -r -a after <<<"${halves[1]}"
        groups=$((${#before[@]} + ${#after[@]}))
        (( groups < 8 )) || return 1
        while (( groups < 8 )); do
            before+=(0)
            groups=$((groups + 1))
        done
    fi
    printf '%s\n' "${before[@]}" "${after[@]}"
}

require_ip() {
    local address=$1 scope
    if [[ $address == *%* ]]; then
        scope=${address#*%}
        [[ -n $scope && $scope != *%* && $address == *:* ]] || die '无效 IPv6 作用域'
        address=${address%%%*}
    fi
    ipv4_valid "$address" || ipv6_groups "$address" >/dev/null || die '监听地址必须是 IP'
}

ip_is_loopback() {
    local address=${1%%%*} group
    local -a groups
    if ipv4_valid "$address"; then
        [[ $address == 127.* ]]
        return
    fi
    local expanded
    expanded=$(ipv6_groups "$address") || return 1
    mapfile -t groups <<<"$expanded"
    for group in "${groups[@]:0:7}"; do
        (( 16#$group == 0 )) || return 1
    done
    (( 16#${groups[7]} == 1 ))
}

normalize_cidr() {
    local supplied=$1 address prefix expanded group bits result decimal mask
    local -a groups octets
    address=${supplied%/*}
    prefix=${supplied#*/}
    if ipv4_valid "$address"; then
        [[ $address != "$supplied" ]] || prefix=32
        [[ $prefix =~ ^[0-9]{1,2}$ ]] && (( 10#$prefix <= 32 )) || return 1
        prefix=$((10#$prefix))
        IFS=. read -r -a octets <<<"$address"
        decimal=$((10#${octets[0]} << 24 | 10#${octets[1]} << 16 | 10#${octets[2]} << 8 | 10#${octets[3]}))
        mask=$((0xffffffff << (32 - prefix)))
        result=$((decimal & mask))
        printf 'ip %d.%d.%d.%d/%d\n' "$((result >> 24 & 255))" "$((result >> 16 & 255))" \
            "$((result >> 8 & 255))" "$((result & 255))" "$prefix"
    else
        expanded=$(ipv6_groups "$address") || return 1
        [[ $address != "$supplied" ]] || prefix=128
        [[ $prefix =~ ^[0-9]{1,3}$ ]] && (( 10#$prefix <= 128 )) || return 1
        prefix=$((10#$prefix))
        mapfile -t groups <<<"$expanded"
        bits=$prefix
        result=
        for group in "${groups[@]}"; do
            if (( bits >= 16 )); then
                mask=0xffff
                bits=$((bits - 16))
            else
                mask=$((0xffff << (16 - bits)))
                bits=0
            fi
            printf -v group '%x' "$((16#$group & mask))"
            result+=${result:+:}$group
        done
        printf 'ip6 %s/%d\n' "$result" "$prefix"
    fi
}

# Xray can open a dual-stack socket for either wildcard. Go also treats
# IPv4-mapped IPv6 literals as IPv4, including their hexadecimal spellings.
require_client_ip() {
    local address=$1 network
    [[ $address != *[[:space:][:cntrl:]]* ]] || die '客户端入站地址不能包含空白或控制字符'
    [[ $address != *%* ]] || die '客户端入站不支持带作用域的 IPv6 地址'
    [[ $address != */* ]] || die '客户端入站请填写单个 IP，不要填写 CIDR'
    network=$(normalize_cidr "$address") || die "${2:-客户端入站监听地址必须是 IP}"
    case "$network" in
        'ip 0.0.0.0/32'|'ip6 0:0:0:0:0:0:0:0/128')
            die '客户端入站必须绑定一个具体 IP，不能使用 0.0.0.0 或 ::' ;;
        'ip6 0:0:0:0:0:ffff:'*)
            die '请直接填写 IPv4 地址，不能使用 IPv4 映射的 IPv6 地址' ;;
        'ip 255.255.255.255/32'|'ip 22'[4-9].*|'ip 23'[0-9].*|'ip6 ff'??:*)
            die '客户端入站不能使用广播或组播地址' ;;
    esac
}

require_client_host() {
    local listen=$1 host=$2
    if [[ $host == localhost ]] || deployment_domain_valid "$host"; then return 0; fi
    if [[ $host == \[*:*\] ]]; then host=${host:1:-1}; fi
    require_client_ip "$host" '请填写有效的连接 IP 或域名'
    [[ ( $listen == *:* && $host == *:* ) || ( $listen != *:* && $host != *:* ) ]] ||
        die '连接 IP 和监听 IP 必须同为 IPv4 或同为 IPv6，请核对 --listen 和 --host'
}

require_client_addresses() {
    require_client_ip "$1"
    if [[ -n $2 && $2 != "$1" ]]; then require_client_host "$1" "$2"; fi
}

# Preserve the advertised TLS domain for a reverse proxy on the same host.
client_uses_local_tls() {
    [[ -n $2 ]] && ip_is_loopback "$1"
}

certificate_import() {
    local name=$1 chain=$2 key=$3 lineage=${4:-} base=$CONF_DIR/certs stage
    local directory=$CONF_DIR/certs/$1 public_key private_public_key
    need openssl
    require_tag "$name"
    [[ -f $chain && -f $key ]] || die '请输入可读取的证书链和私钥文件'
    [[ ! -e $directory && ! -L $directory ]] || die '证书名已存在，请选择新名称'
    install -m 600 -- "$chain" "$WORK/chain.pem" && install -m 600 -- "$key" "$WORK/key.pem" ||
        die '无法读取证书链或私钥'
    openssl x509 -in "$WORK/chain.pem" -noout -checkend 0 >/dev/null || die '证书无效或已过期'
    public_key=$(openssl x509 -in "$WORK/chain.pem" -noout -pubkey) || die '无法读取证书公钥'
    private_public_key=$(openssl pkey -in "$WORK/key.pem" -passin pass: -pubout) || die '无法读取证书私钥'
    [[ $public_key == "$private_public_key" ]] || die '证书和私钥不匹配'
    if [[ -n $lineage ]]; then
        printf '%s\n' "$lineage" > "$WORK/certbot-lineage" || return 1
    fi
    install -d -m 750 -o root -g xray -- "$base" || die '无法创建证书目录'
    stage=$(mktemp -d "$base/.xrayctl.XXXXXXXX") || die '无法创建证书暂存目录'
    if ! chown root:xray -- "$stage" || ! chmod 750 -- "$stage" ||
       ! atomic_copy "$WORK/chain.pem" "$stage/fullchain.pem" 640 xray ||
       ! atomic_copy "$WORK/key.pem" "$stage/privkey.pem" 640 xray ||
       { [[ -n $lineage ]] && ! atomic_copy "$WORK/certbot-lineage" "$stage/certbot-lineage" 0600; } ||
       ! mv -T -- "$stage" "$directory"; then
        rm -rf -- "$stage"
        die '证书导入失败'
    fi
    sync -- "$base"
}

certificate_acme_lineage() {
    local domain=$1 digest
    deployment_domain_valid "$domain" || return 1
    digest=$(sha256sum <<< "${domain,,}") || return 1
    printf 'deploy-%s\n' "${digest:0:24}"
}

certificate_acme_domain() {
    local names domain
    names=$(openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null) || return 1
    read -r names <<< "${names##*$'\n'}"
    [[ ${names,,} == dns:* ]] || return 1
    domain=${names:4}
    deployment_domain_valid "$domain" || return 1
    printf '%s\n' "${domain,,}"
}

certificate_acme_stage() {
    local lineage=$1 domain=${2,,} live=$CERTBOT_ROOT/live/$1
    local chain=$WORK/acme-chain.pem key=$WORK/acme-key.pem
    local digest name directory
    if [[ $(certificate_acme_lineage "$domain") != "$lineage" || ! -f $CERTBOT_ROOT/renewal/$lineage.conf ]]; then
        print_error "缺少 $domain 的 Certbot 续期配置（$lineage）"
        return 1
    fi
    if [[ ! -f $live/fullchain.pem || ! -f $live/privkey.pem ]] ||
       ! install -m 600 -- "$live/fullchain.pem" "$chain" ||
       ! install -m 600 -- "$live/privkey.pem" "$key" ||
       [[ $(certificate_acme_domain "$chain") != "$domain" ]] ||
       ! deployment_certificate_matches "$chain" "$domain"; then
        print_error "无法读取 $domain 的有效 Certbot 证书和私钥"
        return 1
    fi
    digest=$(sha256sum < "$chain") || return 1
    name=acme-${lineage#deploy-}-${digest:0:24}
    directory=$CONF_DIR/certs/$name
    if [[ -e $directory || -L $directory ]]; then
        if [[ -L $directory || -L $directory/certbot-lineage || -L $directory/fullchain.pem || -L $directory/privkey.pem ||
            ! -f $directory/certbot-lineage || $(< "$directory/certbot-lineage") != "$lineage" ]] ||
           ! cmp -s -- "$chain" "$directory/fullchain.pem" || ! cmp -s -- "$key" "$directory/privkey.pem"; then
            print_error "同名证书文件与 Certbot 证书不一致（$name）"
            return 1
        fi
    else
        certificate_import "$name" "$chain" "$key" "$lineage" || return 1
    fi
    printf '%s\n' "$name"
}

certificate_acme_refs() {
    local refs name directory lineage domain live chain key suffix digest legacy=false
    local -A referenced=()
    [[ -f $STATE && ! -L $STATE ]] || return 0
    refs=$(jq -r --arg base "$CONF_DIR/certs/" '
        [.config.inbounds[]?, .config.outbounds[]?
        | select(.streamSettings.security == "tls")
        | .streamSettings.tlsSettings.certificates[]?
        | select(.certificateFile | type == "string" and startswith($base) and endswith("/fullchain.pem"))
        | . as $cert
        | .certificateFile | ltrimstr($base) | rtrimstr("/fullchain.pem")
        | select(test("^(acme-[a-f0-9]{24}-[a-f0-9]{24}|deploy-[a-f0-9]{24})\\z"))
        | select($cert.keyFile == ($base + . + "/privkey.pem"))]
        | unique[]
    ' -- "$STATE") || return 1
    while IFS= read -r name; do
        if [[ $name == deploy-* ]]; then
            legacy=true
            referenced[$name]=1
        elif [[ $name == acme-* ]]; then
            directory=$CONF_DIR/certs/$name
            lineage=deploy-${name:5:24}
            [[ ! -L $directory && ! -L $directory/certbot-lineage && -f $directory/certbot-lineage &&
                $(< "$directory/certbot-lineage") == "$lineage" ]] || continue
            domain=$(certificate_acme_domain "$directory/fullchain.pem") || continue
            [[ $(certificate_acme_lineage "$domain") == "$lineage" ]] || continue
            printf '%s\t%s\t%s\n' "$lineage" "$domain" "$name"
        fi
    done <<< "$refs"

    [[ $legacy == true ]] || return 0
    # Legacy imports lack a marker, so adopt only a pair found in the deployment's Certbot lineage.
    for live in "$CERTBOT_ROOT"/live/deploy-*; do
        lineage=${live##*/}
        [[ $lineage =~ ^deploy-[a-f0-9]{24}$ && -f $CERTBOT_ROOT/renewal/$lineage.conf ]] || continue
        domain=$(certificate_acme_domain "$live/fullchain.pem") || continue
        [[ $(certificate_acme_lineage "$domain") == "$lineage" ]] || continue
        for chain in "$live/fullchain.pem" "$CERTBOT_ROOT/archive/$lineage"/fullchain*.pem; do
            [[ -f $chain ]] || continue
            suffix=${chain##*/fullchain}
            [[ $suffix == .pem || $suffix =~ ^[0-9]+\.pem$ ]] || continue
            key=${chain%/*}/privkey$suffix
            digest=$(sha256sum < "$chain") || return 1
            name=deploy-${digest:0:24}
            [[ ${referenced[$name]+set} ]] || continue
            directory=$CONF_DIR/certs/$name
            [[ ! -L $directory && ! -L $directory/fullchain.pem && ! -L $directory/privkey.pem ]] &&
                cmp -s -- "$chain" "$directory/fullchain.pem" && cmp -s -- "$key" "$directory/privkey.pem" || continue
            printf '%s\t%s\t%s\n' "$lineage" "$domain" "$name"
            unset 'referenced[$name]'
        done
    done
}

certificate_acme_targets() {
    recover_transactions >&2 || die '无法恢复中断事务'
    certificate_acme_refs | cut -f 1,2 | sort -u
}

certificate_acme_replace_refs() {
    local state=$1 replacements=$2
    jq --arg base "$CONF_DIR/certs/" --slurpfile replacements "$replacements" '
        ($replacements[0] | with_entries(.key = ($base + .key + "/fullchain.pem"))) as $versions
        | (.config.inbounds[]?, .config.outbounds[]?) |=
            if .streamSettings.security == "tls" and (.streamSettings.tlsSettings.certificates | type == "array") then
                .streamSettings.tlsSettings.certificates |= map(
                    ($versions[.certificateFile // ""] // null) as $new
                    | if $new and .keyFile == ((.certificateFile | rtrimstr("/fullchain.pem")) + "/privkey.pem") then
                        .certificateFile = ($base + $new + "/fullchain.pem")
                        | .keyFile = ($base + $new + "/privkey.pem")
                      else . end
                )
            else . end
    ' -- "$state"
}

certificate_acme_sync() {
    local selected=${1:-} refs lineage domain name new status=0
    local -A staged=()
    recover_transactions || die '无法恢复中断事务'
    refs=$(certificate_acme_refs) || return 1
    : > "$WORK/acme-replacements.tsv" || return 1
    while IFS=$'\t' read -r lineage domain name; do
        [[ -n $lineage && ( -z $selected || $selected == "$lineage" ) ]] || continue
        if [[ ! ${staged[$lineage]+set} ]]; then
            if new=$(certificate_acme_stage "$lineage" "$domain"); then
                staged[$lineage]=$new
            else
                staged[$lineage]=''
                status=1
            fi
        fi
        new=${staged[$lineage]}
        [[ -n $new && $name != "$new" ]] || continue
        printf '%s\t%s\n' "$name" "$new" >> "$WORK/acme-replacements.tsv" || return 1
    done <<< "$refs"
    if [[ -s $WORK/acme-replacements.tsv ]]; then
        jq -Rn 'reduce inputs as $line ({}; ($line | split("\t")) as $pair | .[$pair[0]] = $pair[1])' \
            -- "$WORK/acme-replacements.tsv" > "$WORK/acme-replacements.json" || return 1
        change_state certificate_acme_replace_refs "$WORK/acme-replacements.json" || return 1
    fi
    return "$status"
}

certificate_email_valid() {
    [[ $1 =~ ^[A-Za-z0-9][^[:space:][:cntrl:]@]*@[^[:space:][:cntrl:]@]+$ ]] &&
        deployment_domain_valid "${1#*@}"
}

# Keep Certbot's diagnostics, then put the actionable summary on the result page.
certificate_run_certbot() {
    local task=$1 log=$WORK/certbot.log status reason
    shift
    if certbot "$@" > "$log" 2>&1; then
        cat -- "$log"
        return
    else
        status=$?
    fi
    cat -- "$log" >&2
    if grep -Eiq 'rateLimited|too many (certificates|failed authorizations|requests)' "$log"; then
        reason='已触发频率限制，请按 Certbot 提示的时间重试。'
    elif grep -Eiq 'address already in use|could not bind|port 80 .*in use' "$log"; then
        reason='无法监听 TCP 80，请检查端口占用。'
    else
        printf '%s\n' '请核对 DNS 的 A 记录是否指向本机公网 IPv4，如有 AAAA 记录也请检查本机 IPv6 是否可达。' \
            '独立验证需要公网 TCP 80 可达且未被占用，请检查防火墙、安全组和端口转发。' >&2
        if grep -Eiq 'DNS problem|NXDOMAIN|SERVFAIL|no valid (A|AAAA|IP) records|type:[[:space:]]*dns' "$log"; then
            reason='DNS 解析失败，请更正记录并等待解析生效。'
        else
            reason='请检查 DNS 解析、TCP 80 和上方的报错。'
        fi
    fi
    print_error "Certbot ${task}失败（退出码 $status）。$reason"
    return "$status"
}

certificate_command() {
    local operation=${1:-} name base=$CONF_DIR/certs directory chain= key= path email
    local cert_names domain lineage
    local -a operands=() issue_args=()
    local -A options=()
    [[ -n $operation ]] || usage_error '用法：bash xrayctl.sh cert {list|import|issue|renew|track|sync}'
    shift
    case "$operation" in
        list)
            (( $# == 0 )) || usage_error '用法：bash xrayctl.sh cert list'
            for path in "$base"/*/fullchain.pem; do
                [[ -f $path ]] || continue
                directory=${path%/*}
                printf '%s\n' "${directory##*/}"
                openssl x509 -in "$path" -noout -subject -enddate
            done
            ;;
        import)
            parse_options '--chain --key' '' "$@"
            (( ${#operands[@]} == 1 )) || usage_error '用法：bash xrayctl.sh cert import NAME --chain FILE --key FILE'
            chain=${options[--chain]-}
            key=${options[--key]-}
            certificate_import "${operands[0]}" "$chain" "$key" || return 1
            printf '%s\n' '证书已导入。使用节点设置选择该证书。'
            ;;
        issue)
            parse_options '--email --name' '' "$@"
            email=${options[--email]-}
            (( ${#operands[@]} == 1 )) && [[ -n $email ]] ||
                usage_error '用法：bash xrayctl.sh cert issue DOMAIN --email EMAIL [--name NAME]'
            domain=${operands[0]}
            deployment_domain_valid "$domain" || die '请输入完整的 TLS 域名'
            certificate_email_valid "$email" || die '请输入有效邮箱'
            need certbot
            if [[ ${options[--name]+set} ]]; then
                name=${options[--name]}
                require_tag "$name"
                directory=$CERTBOT_ROOT/live/$name
                path=$CERTBOT_ROOT/renewal/$name.conf
                if [[ -e $directory || -L $directory || -e $path || -L $path ]]; then
                    need openssl
                    cert_names=$(openssl x509 -in "$directory/cert.pem" -noout -ext subjectAltName) ||
                        die '已有同名 Certbot 证书但无法读取，请选择其他名称'
                    read -r cert_names <<< "${cert_names##*$'\n'}"
                    [[ ${cert_names,,} == "dns:${domain,,}" ]] ||
                        die '已有同名 Certbot 证书的域名不同，请选择其他名称'
                fi
                issue_args=(--config-dir "$CERTBOT_ROOT" --cert-name "$name" --keep-until-expiring)
            fi
            certificate_run_certbot "为 $domain 签发证书" certonly --standalone --non-interactive --agree-tos \
                --email "$email" -d "$domain" "${issue_args[@]}" || return $?
            printf 'Certbot 已为 %s 签发或复用有效证书。\n' "$domain"
            ;;
        track)
            (( $# == 1 )) || usage_error '用法：bash xrayctl.sh cert track DOMAIN'
            need openssl
            domain=$1
            lineage=$(certificate_acme_lineage "$domain") || die '无效域名'
            name=$(certificate_acme_stage "$lineage" "$domain") || return 1
            certificate_install_automation >&2 || return 1
            certificate_acme_sync "$lineage" >&2 || return 1
            printf '%s\n' "$name"
            ;;
        targets|sync)
            (( $# == 0 )) || usage_error "用法：bash xrayctl.sh cert $operation"
            need openssl
            if [[ $operation == targets ]]; then
                certificate_acme_targets
            else
                certificate_acme_sync
            fi
            ;;
        *) usage_error "未知证书操作 $operation" ;;
    esac
}

firewall_command() {
    local operation=${1:-} table=xrayctl_guard exists=no port= network source
    local -a networks=()
    [[ -n $operation ]] || usage_error '用法：bash xrayctl.sh firewall {show|apply|remove}'
    shift
    need nft
    if nft list table inet "$table" >/dev/null 2>&1; then
        exists=yes
    fi
    case "$operation" in
        show)
            (( $# == 0 )) || usage_error '用法：bash xrayctl.sh firewall show'
            nft list table inet "$table"
            ;;
        remove)
            (( $# == 1 )) && [[ $1 == --yes ]] || usage_error '用法：bash xrayctl.sh firewall remove --yes'
            if [[ $exists == yes ]]; then
                nft delete table inet "$table"
            fi
            ;;
        apply)
            while (( $# )); do
                case "$1" in
                    --allow)
                        (( $# >= 2 )) || usage_error '--allow 缺少 CIDR'
                        source=$2
                        shift 2
                        ;;
                    --allow=*) source=${1#*=}; shift ;;
                    -*)
                        usage_error "未知选项 $1"
                        ;;
                    *)
                        [[ -z $port ]] || usage_error '请指定一个端口'
                        require_port "$1"
                        port=$((10#$1))
                        shift
                        continue
                        ;;
                esac
                network=$(normalize_cidr "$source") || die "无效 CIDR：$source"
                networks+=("$network")
            done
            [[ -n $port ]] && (( ${#networks[@]} > 0 )) ||
                usage_error '用法：bash xrayctl.sh firewall apply PORT --allow CIDR [--allow CIDR]'
            (( port != 22 )) || die '拒绝管理默认 SSH 端口'
            {
                if [[ $exists == yes ]]; then
                    printf 'delete table inet %s\n' "$table"
                fi
                printf 'add table inet %s\n' "$table"
                printf 'add chain inet %s input { type filter hook input priority -10; policy accept; }\n' "$table"
                for network in "${networks[@]}"; do
                    printf 'add rule inet %s input %s saddr %s tcp dport %s accept\n' \
                        "$table" "${network%% *}" "${network#* }" "$port"
                done
                printf 'add rule inet %s input tcp dport %s drop\n' "$table" "$port"
            } > "$WORK/nft.rules"
            nft -c -f "$WORK/nft.rules"
            nft -f "$WORK/nft.rules"
            printf '已替换防火墙表 inet %s 的 TCP 端口规则。\n' "$table"
            ;;
        *) usage_error "未知防火墙操作 $operation" ;;
    esac
}

firewall_wireguard_source() {
    local network
    network=$(normalize_cidr "$1") || die "无效的来源 IP 或 CIDR：$1"
    [[ ${network##*/} != 0 ]] || die '请指定线路机来源，不能允许所有地址'
    printf '%s\n' "$network"
}

firewall_wireguard_command() {
    local operation=${1:-} port=${2:-} table network source listing first comment table_handle=
    local marker='xrayctl WireGuard UDP sources' rules=$WORK/wireguard-udp.nft
    local -a networks=()
    (( $# >= 2 )) || usage_error '用法：firewall wireguard {show|apply|remove} PORT'
    require_port "$port"
    port=$((10#$port))
    table=xrayctl_wg_udp_$port
    shift 2
    case "$operation" in
        show) require_no_arguments 'firewall wireguard show PORT' "$@" ;;
        remove)
            (( $# == 1 )) && [[ $1 == --yes ]] || usage_error '用法：firewall wireguard remove PORT --yes'
            ;;
        apply)
            while (( $# )); do
                case "$1" in
                    --allow)
                        (( $# >= 2 )) || usage_error '--allow 缺少来源 IP 或 CIDR'
                        source=$2
                        shift 2
                        ;;
                    --allow=*) source=${1#*=}; shift ;;
                    *) usage_error "未知选项 $1" ;;
                esac
                network=$(firewall_wireguard_source "$source") || return 1
                networks+=("$network")
            done
            (( ${#networks[@]} > 0 )) || usage_error '用法：firewall wireguard apply PORT --allow IP/CIDR [--allow IP/CIDR]'
            ;;
        *) usage_error "未知 WireGuard 防火墙操作 $operation" ;;
    esac
    need nft
    listing=$(nft -n list tables inet) || die '无法读取本机 nftables 规则'
    if [[ $'\n'$listing$'\n' == *$'\n'"table inet $table"$'\n'* ]]; then
        listing=$(nft -a -n list table inet "$table") || return 1
        IFS= read -r first <<< "$listing"
        [[ $first =~ \#[[:space:]]handle[[:space:]]([0-9]+)$ ]] || die "无法读取防火墙表 $table 的标识"
        table_handle=${BASH_REMATCH[1]}
        comment=${listing#*$'\n'}
        comment=${comment#"${comment%%[!$' \t\n']*}"}
        comment=${comment%%$'\n'*}
        [[ $comment == "comment \"$marker\"" || $comment == "comment \"$marker\";" ]] ||
            die "防火墙表 $table 已被其他规则使用"
    fi
    if [[ $operation == show ]]; then
        if [[ -n $table_handle ]]; then printf '%s\n' "$listing"
        else printf 'UDP %s 未设置本机 WireGuard 来源限制。\n' "$port"; fi
    elif [[ $operation == remove ]]; then
        if [[ -n $table_handle ]]; then
            nft delete table inet handle "$table_handle" || return 1
        fi
        printf 'UDP %s 的本机 WireGuard 来源限制已移除。\n' "$port"
    else
        {
            if [[ -n $table_handle ]]; then printf 'delete table inet handle %s\n' "$table_handle"; fi
            printf 'create table inet %s { comment "%s"; }\n' "$table" "$marker"
            printf 'add chain inet %s input { type filter hook input priority -10; policy accept; }\n' "$table"
            for network in "${networks[@]}"; do
                printf 'add rule inet %s input %s saddr %s udp dport %s accept\n' \
                    "$table" "${network%% *}" "${network#* }" "$port"
            done
            printf 'add rule inet %s input udp dport %s drop\n' "$table" "$port"
        } > "$rules" || return 1
        nft -c -f "$rules" || return 1
        nft -f "$rules" || return 1
        printf '已设置 UDP %s 的本机 WireGuard 来源限制。\n' "$port"
    fi
}

ipv6_config() {
    printf '%s\n' '# Managed by xrayctl for host IPv6' \
        "net.ipv6.conf.default.disable_ipv6 = $1" "net.ipv6.conf.all.disable_ipv6 = $1"
}

ipv6_saved_mode() {
    if [[ -L $IPV6_SYSCTL_CONFIG ]]; then printf '%s\n' foreign
    elif [[ ! -e $IPV6_SYSCTL_CONFIG ]]; then printf '%s\n' unset
    elif [[ -f $IPV6_SYSCTL_CONFIG ]] && cmp -s -- "$IPV6_SYSCTL_CONFIG" <(ipv6_config 0); then printf '%s\n' 0
    elif [[ -f $IPV6_SYSCTL_CONFIG ]] && cmp -s -- "$IPV6_SYSCTL_CONFIG" <(ipv6_config 1); then printf '%s\n' 1
    else printf '%s\n' foreign; fi
}

ipv6_show() {
    local path mode enabled=0 disabled=0 default_mode
    if [[ -r $IPV6_SYSCTL_DIR/default/disable_ipv6 ]]; then
        default_mode=$(<"$IPV6_SYSCTL_DIR/default/disable_ipv6")
        for path in "$IPV6_SYSCTL_DIR"/*/disable_ipv6; do
            [[ $path != "$IPV6_SYSCTL_DIR/all/disable_ipv6" && $path != "$IPV6_SYSCTL_DIR/default/disable_ipv6" && -r $path ]] || continue
            if ! mode=$(cat -- "$path" 2>/dev/null); then continue; fi
            case "$mode" in 0) enabled=$((enabled + 1)) ;; 1) disabled=$((disabled + 1)) ;; esac
        done
        printf '当前接口：%s 个启用 IPv6，%s 个禁用 IPv6。\n' "$enabled" "$disabled"
        case "$default_mode" in
            0) printf '%s\n' '新建接口默认启用 IPv6。' ;;
            1) printf '%s\n' '新建接口默认禁用 IPv6。' ;;
        esac
    else
        printf '%s\n' '当前系统没有可用的 IPv6 内核设置。'
    fi
    case $(ipv6_saved_mode) in
        0) printf '%s\n' '开机设置：启用 IPv6（Xrayctl）。' ;;
        1) printf '%s\n' '开机设置：禁用 IPv6（Xrayctl）。' ;;
        unset) printf '%s\n' '开机设置：由系统管理。' ;;
        foreign) printf '开机设置：%s 已由其他方式配置。\n' "$IPV6_SYSCTL_CONFIG" ;;
    esac
}

ipv6_command() {
    local desired previous
    case "${1:-}/$#" in
        show/1) ipv6_show; return ;;
        enable/2) desired=0 ;;
        disable/2) desired=1 ;;
        *) usage_error '用法：ipv6 show 或 ipv6 {enable|disable} --yes' ;;
    esac
    [[ $2 == --yes ]] || usage_error '请用 --yes 确认修改整台机器的 IPv6 设置'
    require_root
    need sysctl flock
    [[ -f $IPV6_SYSCTL_DIR/all/disable_ipv6 && -f $IPV6_SYSCTL_DIR/default/disable_ipv6 ]] ||
        die '内核 IPv6 设置不可用，请检查内核模块或启动参数'
    [[ -d ${IPV6_SYSCTL_CONFIG%/*} ]] || die '缺少 sysctl.d 配置目录'
    new_workdir
    lock_manager
    previous=$(ipv6_saved_mode) || return 1
    [[ $previous != foreign ]] || die "拒绝覆盖现有配置：$IPV6_SYSCTL_CONFIG"

    if [[ $previous != "$desired" ]]; then
        ipv6_config "$desired" > "$WORK/ipv6.conf" || return 1
        if ! atomic_copy "$WORK/ipv6.conf" "$IPV6_SYSCTL_CONFIG" 0644; then
            ipv6_restore_config "$previous" "$desired" || print_error '无法恢复原开机设置，请检查 sysctl.d'
            die '无法保存 IPv6 开机设置'
        fi
    fi
    # Writing all updates the default and every current interface in one kernel operation.
    if ! sysctl -q -w "net.ipv6.conf.all.disable_ipv6=$desired"; then
        if [[ $previous != "$desired" ]]; then
            ipv6_restore_config "$previous" "$desired" || print_error '无法恢复原开机设置，请检查 sysctl.d'
        fi
        die '无法应用 IPv6 设置，请检查当前环境的内核写入权限'
    fi
    ipv6_show
    if [[ $desired == 1 && -f $STATE ]] && command -v jq >/dev/null &&
       jq -e 'any(.config.inbounds[]?; .protocol == "wireguard")' "$STATE" >/dev/null; then
        printf '%s\n' '旧双栈线路可在 9 → 2 → 连接与路由中将 WireGuard 出站改为仅 IPv4。若原落地地址是 IPv6，请改用 IPv4 链接并重新登记回传链接。'
    fi
}

ipv6_restore_config() {
    local previous=$1 expected=$2 current
    current=$(ipv6_saved_mode) || return 1
    if [[ $current == "$previous" ]]; then return 0; fi
    [[ $current == "$expected" ]] || return 1
    if [[ $previous == unset ]]; then
        rm -- "$IPV6_SYSCTL_CONFIG" && sync -- "${IPV6_SYSCTL_CONFIG%/*}"
    else
        ipv6_config "$previous" > "$WORK/ipv6.previous" &&
            atomic_copy "$WORK/ipv6.previous" "$IPV6_SYSCTL_CONFIG" 0644
    fi
}

initial_state() {
    cat <<'JSON'
{
  "schema": 1,
  "config": {
    "log": { "loglevel": "warning" },
    "inbounds": [],
    "outbounds": [
      { "tag": "direct", "protocol": "freedom" },
      { "tag": "block", "protocol": "blackhole" }
    ],
    "routing": { "rules": [] }
  },
  "disabled_nodes": [],
  "disabled_users": {},
  "advertise": {}
}
JSON
}

IFS= read -r -d '' CLIENT_FILTERS <<'JQ' || true
def client_entry($s):
  . as $n | ($s.wizard_roles[.tag] // "") as $role
  | (.protocol | IN("vless","vmess","trojan","shadowsocks","http","socks"))
    and $role != "exit"
    and ($role != "" or (.protocol != "trojan" and .protocol != "socks") or
      (any($s.config.routing.rules[]?; .inboundTag == [$n.tag] and (.sourceIP // .source) != null) | not))
    and (.protocol != "shadowsocks" or
      ((.settings.method | IN("2022-blake3-aes-128-gcm","2022-blake3-aes-256-gcm")) and
       all(.settings.clients[]?; .address == null)));
def listen_family:
  (.listen // "0.0.0.0") as $ip
  | if ($ip | type) != "string" or ($ip | startswith("/") or startswith("@")) then "other"
    elif ($ip | test("^[0:.]*$")) then "wildcard"
    elif ($ip | test("^[0:]+:ffff:([0-9.]+|[0-9a-f]{1,4}:[0-9a-f]{1,4})$"; "i")) then "mapped"
    elif ($ip | contains(":")) then "ipv6"
    elif ($ip | test("^[0-9.]+$")) then "ipv4"
    else "other" end;
def plain_field_route:
  (.type // "field") == "field" and (.outboundTag | type) == "string" and
  (del(.type,.inboundTag,.outboundTag,.ruleTag) | length) == 0;
# Only specialize the default direct outbound or the first unconditional route
# dedicated to this node. Never insert a shortcut ahead of an ACL or upstream.
def direct_binding($s):
  .tag as $tag | $s.config as $c
  | if ($s.wizard_roles[$tag] | IN("exit","relay")) or (client_entry($s) | not) or
       ($c.routing.script // "") != "" or (listen_family | IN("ipv4","ipv6") | not)
    then null else
      (first(($c.routing.rules // []) | to_entries[] |
        select(.value.inboundTag == null or (.value.inboundTag | index($tag)) != null)) // null) as $rule
      | (if $rule == null then $c.outbounds[0]
         elif $rule.value | .inboundTag == [$tag] and plain_field_route
         then first($c.outbounds[] | select(.tag == $rule.value.outboundTag)) // null
         else null end) as $target
      | if $target.protocol == "freedom" and ($target | del(.tag,.protocol,.settings) | length) == 0
           and ($target.settings // {}) == {}
        then {family:listen_family, rule:$rule.key,
              ip:(if .listen | test("^127\\.|^[0:]+:(0*1|0\\.0\\.0\\.1)$") then "" else .listen end)}
        else null end
    end;
def bind_direct($tag; $required):
  . as $s | (first(.config.inbounds[] | select(.tag == $tag)) | direct_binding($s)) as $binding
  | if $binding != null then .direct_egress[$tag] = true
    elif $required then error("仅支持绑定了单个 IP、使用普通直连路由的独立节点：" + $tag)
    else del(.direct_egress[$tag]) end
  | if (.direct_egress | length) == 0 then del(.direct_egress) else . end;
def direct_status($s):
  direct_binding($s) as $binding
  | (if $s.direct_egress[.tag] then $binding else null end) as $b
  | {egress_family:($b.family // ""), egress_ip:($b.ip // ""), can_bind_egress:($binding != null)};
JQ

# State names remain the public names. Only the runtime config gets private emails.
IFS= read -r -d '' ACCOUNT_FILTERS <<'JQ' || true
def login_protocol: .protocol == "socks" or .protocol == "http";
def account_rows:
  . as $s | .config.inbounds[] as $n
  | ($n | login_protocol) as $login
  | ($n | client_entry($s)) as $entry
  | $n.settings[if $login then "accounts" else "clients" end][]?
  | (.email // .user) as $user | select($user | type == "string")
  | {tag:$n.tag, user:$user, login:$login, entry:$entry, level:(.level // $n.settings.userLevel // 0),
     node_enabled:(($s.disabled_nodes | index($n.tag)) == null),
     account_enabled:((($s.disabled_users[$n.tag] // []) | index($user)) == null)}
  | .enabled = (.node_enabled and .account_enabled);
def stats_key($s):
  if .login or (.entry | not) then .user
  else "xc:" + ($s.account_ids[.tag][.user] // error("缺少账号统计标识")) end;
def stats_config($s):
  if has("api") or any(.routing.rules[]?; has("user")) or (.routing.script // "") != ""
    then error("已配置 API、用户路由或路由脚本，无法安全合并流量统计") else . end
  | [$s | account_rows | select(.entry)] as $accounts
  | if any($accounts[]; .user == "" or (.user | test(">>>|[[:cntrl:]]")))
    then error("用户标识不适用于流量统计") else . end
  | .api = {tag:"xrayctl-stats", listen:$stats_socket, services:["StatsService"]}
  | .stats //= {}
  | .policy.system.statsInboundUplink = true | .policy.system.statsInboundDownlink = true
  | reduce ($accounts[].level | tostring) as $level (.;
      .policy.levels[$level].statsUserUplink = true | .policy.levels[$level].statsUserDownlink = true)
  | .inbounds |= map(
      if client_entry($s) and (login_protocol | not) and (.settings.clients | type == "array")
      then .tag as $tag | .settings.clients |= map(
        if (.email // "") == "" then error("缺少统计用户标识：" + $tag)
        else .email = ({tag:$tag,user:.email,entry:true,login:false} | stats_key($s)) end)
      else . end);
JQ

# Keep metadata out of the native Xray config. Deleted accounts never pass their
# bindings or historical identity on to a newly created account with the same name.
account_reconcile() {
    local file=$1 nonce
    jq -e 'has("members") or .traffic == true or has("account_ids")' "$file" >/dev/null || return 0
    nonce=$(uuid) || return 1
    jq -e "$CLIENT_FILTERS$ACCOUNT_FILTERS"'
      . as $s | [.members[]?.id] as $ids
      | if ($ids | length) != ($ids | unique | length) then error("成员 ID 重复") else . end
      | [account_rows | select(.entry)] | to_entries
      | reduce .[] as $row ($s | del(.bindings,.account_ids);
          $row.value as $a | $s.bindings[$a.tag][$a.user] as $owner
          | if $owner != null and $s.members[$owner] != null
            then .bindings[$a.tag][$a.user] = $owner else . end
          | if $s.traffic == true or $s.account_ids[$a.tag][$a.user] != null then
              .account_ids[$a.tag][$a.user] = ($s.account_ids[$a.tag][$a.user] // ($nonce + "-" + ($row.key|tostring)))
            else . end)
    ' --arg nonce "$nonce" "$file" > "$WORK/reconciled" && mv -- "$WORK/reconciled" "$file"
}

render_state() {
    jq -es --arg stats_socket "$TRAFFIC_SOCKET" "$CLIENT_FILTERS$ACCOUNT_FILTERS
$WIREGUARD_INBOUND_FILTERS"'
        # Keep the native direct outbound and other nodes untouched. Force DNS
        # to one family and also block opposite-family literals supplied by clients.
        def direct_egress($state):
            [.inbounds[] | .tag as $tag | select($state.direct_egress[$tag])
             | direct_binding($state) | select(. != null)
             | . + {node:$tag, out:("direct-ip-" + (if .ip == "" then .family else .ip | gsub(":";"-") end))}
            ] as $bindings
            | . as $config
            | .outbounds += [$bindings | unique_by(.out)[] | . as $b
                | if any($config.routing.balancers[]?; .fallbackTag == $b.out or
                     any(.selector[]?; . as $prefix | $b.out | startswith($prefix)))
                  then error("直连出口标签与负载均衡选择器冲突：" + .out) else . end
                | (.family == "ipv4") as $v4
                | {tag:.out, protocol:"freedom",
                   streamSettings:{sockopt:{domainStrategy:(if $v4 then "ForceIPv4" else "ForceIPv6" end)}},
                   settings:{finalRules:[{action:"block", ip:[if $v4 then "::/0" else "0.0.0.0/0" end]}]}}
                | if $b.ip != "" then .sendThrough = $b.ip else . end]
            | reduce $bindings[] as $b (.;
                if $b.rule == null then
                    .routing.rules += [{type:"field", inboundTag:[$b.node], outboundTag:$b.out}]
                else .routing.rules[$b.rule].outboundTag = $b.out end);
        # Keep per-peer source bindings out of the shared direct outbound. Only
        # expand plain, scoped direct routes, never bypass a custom route or ACL.
        def wg_egress($state):
            . as $config
            | [.inbounds[] | .tag as $tag | select($state.wireguard_egress[$tag] != null)
               | if wg_inbound_valid then . else error("绑定出口的节点须符合 WireGuard 落地模板：" + $tag) end
               | .settings.peers[] | $state.wireguard_egress[$tag][.publicKey] as $ip
               | select($ip != null)
               | {node: $tag, source: .allowedIPs, ip: $ip}] as $bindings
            | if ($bindings | length) == 0 then . else
                ($bindings | map(.ip) | unique) as $ips
                | def name($ip): "wg-egress-" + ($ip | gsub(":"; "-"));
                [ $bindings[] | . as $b
                  | (first($config.routing.rules[] | select(.inboundTag == null or
                        (.inboundTag | index($b.node)) != null)) // {}) as $rule
                  | if ($config.routing.script // "") != "" or $rule.inboundTag != [$b.node] or
                       ($rule.type // "field") != "field" or
                       ($rule | del(.type,.ruleTag,.inboundTag,.outboundTag) | length) != 0 or
                       (any($config.outbounds[]; .tag == $rule.outboundTag and .protocol == "freedom" and
                           (del(.tag,.protocol,.settings) | length) == 0 and (.settings // {} | length) == 0) | not)
                    then error("WireGuard 绑定出口需要独立的普通直连路由，请核对节点 " + $b.node) else
                      {type:"field", inboundTag:[$b.node], sourceIP:$b.source, outboundTag:name($b.ip)} end
                ] as $rules
                | if any($ips[]; name(.) as $tag | any($config.routing.balancers[]?;
                       .fallbackTag == $tag or any(.selector[]?; . as $prefix | $tag | startswith($prefix))))
                  then error("WireGuard 出口标签与负载均衡选择器冲突") else . end
                | .outbounds += [$ips[] | {protocol:"freedom", tag:name(.), sendThrough:.}]
                | .routing.rules = ($rules + .routing.rules)
              end;
        def tagged:
            map(.tag | if type == "string" and test("^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\\z")
                       then . else error("无效 tag") end)
            | if length != (unique | length) then error("重复 tag") else . end;
        def user_name: if has("email") then .email else .user end;
        def enabled_users($disabled; $field):
            if (.settings // {} | has($field)) then
                .settings[$field] |= (
                    if length != (map(user_name) | unique | length) then error("重复用户标识") else . end
                    | map(select(user_name as $name | ($disabled | index($name)) == null))
                    | if length == 0 then error("启用节点必须至少有一个启用用户；请先禁用节点") else . end
                )
            else . end;

        (if length != 1 or .[0].schema != 1 then error("不支持的状态版本") else .[0] end) as $state
        | if ($state.billing_day // 1 | type == "number" and . == floor and . >= 1 and . <= 31)
          then . else error("月结日应为 1–31 的整数") end
        | $state.config as $config
        | if ($config.inbounds | type) != "array" or ($config.outbounds | type) != "array"
          then error("配置需要入站和出站数组") else . end
        | ($config.inbounds | tagged) as $in
        | ($config.outbounds | tagged) as $out
        | if ($out | length) == 0 then error("至少需要一个出站") else . end
        | if (($state.advertise // {} | keys) - $in | length) != 0
          then error("无效连接地址引用") else . end
        | if ($state.disabled_nodes | type) != "array" or ($state.disabled_users | type) != "object"
          or (($state.disabled_nodes - $in) + (($state.disabled_users | keys) - $in) | length) != 0
          then error("无效禁用引用") else . end
        | ($config.routing.rules // []) as $rules
        | if ($rules | type) != "array" then error("路由规则必须为数组") else . end
        | $config
        | .inbounds |= map(
            .tag as $tag
            | select(($state.disabled_nodes | index($tag)) == null)
            | ($state.disabled_users[$tag] // []) as $disabled
            | enabled_users($disabled; "clients") | enabled_users($disabled; "accounts")
          )
        | .routing.rules = ($rules | map(
            if has("outboundTag") and (.outboundTag as $tag | ($out | index($tag)) == null)
            then error("路由引用不存在的出站") else . end
            | if has("inboundTag") and ((.inboundTag | type) != "array" or ((.inboundTag - $in) | length) != 0)
              then error("路由引用不存在的入站") else . end
          ))
        | if ($state.direct_egress // {} | length) > 0 then
            direct_egress($state) | (.outbounds | tagged) as $checked | .
          else . end
        | .routing.rules |= map(
            if has("inboundTag") then
                .inboundTag -= $state.disabled_nodes
                | select(.inboundTag | length > 0)
            else . end
          )
        | if ($state.wireguard_egress // {} | length) > 0 then
            wg_egress($state) | (.outbounds | tagged) as $checked | .
          else . end
        | if $state.traffic == true then stats_config($state) else . end
    ' -- "$1"
}

load_private_json() {
    local source=$1 descriptor mode valid=0
    [[ -f $source ]] || die 'JSON 文件必须为普通文件且权限不宽于 600'
    exec {descriptor}<"$source" || die '无法打开 JSON 文件'
    if [[ -f /proc/self/fd/$descriptor ]] &&
        mode=$(stat -Lc %a -- "/proc/self/fd/$descriptor") &&
        (( (8#$mode & 077) == 0 )); then
        jq -es 'if length == 1 and (.[0] | type) == "object" then .[0]
                else error("期望一个 JSON 对象") end' <&"$descriptor" && valid=1
    fi
    exec {descriptor}<&-
    (( valid )) || die 'JSON 文件必须为普通文件、权限不宽于 600 且仅包含一个对象'
}

MANAGER_LOCK_FD=

lock_manager() {
    [[ -z $MANAGER_LOCK_FD ]] || return 0
    mkdir -p -m 700 -- "$BASE" || die '无法创建状态目录'
    [[ ! -L $BASE && ! -L $BASE/lock ]] || die '状态目录或锁文件不能为符号链接'
    exec {MANAGER_LOCK_FD}>>"$BASE/lock" || die '无法打开状态锁'
    flock -x "$MANAGER_LOCK_FD" || die '无法锁定管理状态'
}

management_state() {
    if [[ -f $STATE && ! -L $STATE ]]; then printf '%s\n' managed
    elif [[ -e $STATE || -L $STATE ]]; then printf '%s\n' invalid
    elif [[ -e $BASE/uninstalled || -L $BASE/uninstalled ]]; then printf '%s\n' uninstalled
    elif [[ -e $JOURNAL || -L $JOURNAL || -e $UPDATE_JOURNAL || -L $UPDATE_JOURNAL ]]; then printf '%s\n' pending
    elif command -v xray >/dev/null || xray_installation_exists; then printf '%s\n' external
    else printf '%s\n' fresh
    fi
}

require_managed() {
    if [[ -f $STATE && ! -L $STATE ]]; then return 0; fi
    case "$(management_state)" in
        managed) return 0 ;;
        invalid) die "管理状态文件无效：$STATE" ;;
        uninstalled) die '检测到保留的卸载状态，请先迁移配置' ;;
        pending) die "检测到中断事务，但缺少管理状态文件：$STATE" ;;
        external) die "检测到现有 Xray 文件或服务，但缺少本工具的管理状态：$STATE。请先确认原有部署方式。" ;;
        fresh) die '当前主机尚未部署 Xray。请在运行 systemd 的 Linux 主机上选择主菜单 9「部署向导」。' ;;
    esac
}

service() {
    local result
    if systemctl "$@" xray.service; then
        return 0
    else
        result=$?
    fi
    case "$1" in
        start|restart)
            # A deliberate start or rollback can follow several rapid edits.
            # Leave automatic unit restarts subject to systemd's rate limit.
            if [[ $(systemctl show -p Result --value xray.service) == start-limit-hit ]]; then
                systemctl reset-failed xray.service && systemctl "$@" xray.service
                return
            fi
            ;;
    esac
    return "$result"
}

service_active() {
    service is-active --quiet
}

service_healthy() {
    local attempt
    for attempt in 1 2 3; do
        sleep 0.5 || return 1
        if ! service_active; then
            printf '错误：服务未保持 active\n' >&2
            return 1
        fi
    done
}

atomic_copy() {
    local source=$1 dest=$2 mode=$3 group=${4:-}
    local dest_dir=${dest%/*} temporary
    temporary=$(mktemp -- "$dest_dir/.xrayctl.XXXXXXXX") || return
    if cp -- "$source" "$temporary" &&
        { [[ -z $group ]] || chgrp -- "$group" "$temporary"; } &&
        chmod -- "$mode" "$temporary" &&
        sync -- "$temporary" &&
        mv -fT -- "$temporary" "$dest" &&
        sync -- "$dest_dir"; then
        return 0
    fi
    rm -f -- "$temporary"
    return 1
}

certificate_owned_unit() {
    local marker
    [[ -f $1 && ! -L $1 ]] && IFS= read -r marker < "$1" && [[ $marker == "$CERT_RENEW_MARKER" ]]
}

certificate_private_path() {
    local info mode
    [[ ! -L $1 ]] && info=$(stat -c '%u %a' -- "$1") && [[ $info == '0 '* ]] || return 1
    mode=${info#* }
    (( (8#$mode & 077) == 0 ))
}

certificate_install_automation() {
    local service_file=${UNIT%/*}/$CERT_RENEW_SERVICE timer_file=${UNIT%/*}/$CERT_RENEW_TIMER unit
    local enabled=no active=no
    need certbot systemctl
    [[ -d $BASE ]] && certificate_private_path "$BASE" || die '证书续期需要权限为 0700 的 root 状态目录'
    if [[ -e $CERT_RENEW_WORKER || -L $CERT_RENEW_WORKER ]]; then
        [[ -f $CERT_RENEW_WORKER ]] && certificate_private_path "$CERT_RENEW_WORKER" ||
            die "证书续期脚本的路径或权限不安全：$CERT_RENEW_WORKER"
    fi
    for unit in "$service_file" "$timer_file"; do
        if [[ -e $unit || -L $unit ]]; then
            certificate_owned_unit "$unit" || die "证书续期单元名称已被占用：$unit"
        fi
    done

    cat > "$WORK/cert-renew.service" <<EOF || die '无法生成证书续期服务'
$CERT_RENEW_MARKER
[Unit]
Description=Renew and apply Xrayctl TLS certificates
Wants=network-online.target
After=network-online.target
ConditionPathExists=$STATE
ConditionPathExists=!$BASE/uninstalled

[Service]
Type=oneshot
ExecStart=/bin/bash "$CERT_RENEW_WORKER" cert auto-renew
EOF
    cat > "$WORK/cert-renew.timer" <<EOF || die '无法生成证书续期定时器'
$CERT_RENEW_MARKER
[Unit]
Description=Check Xrayctl TLS certificates twice daily

[Timer]
OnCalendar=*-*-* 03,15:00:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    if ! cmp -s -- "$SCRIPT_PATH" "$CERT_RENEW_WORKER"; then
        atomic_copy "$SCRIPT_PATH" "$CERT_RENEW_WORKER" 0700 || die '无法安装证书续期脚本'
    fi
    if ! cmp -s -- "$WORK/cert-renew.service" "$service_file"; then
        atomic_copy "$WORK/cert-renew.service" "$service_file" 0644 || die '无法安装证书续期服务'
    fi
    if ! cmp -s -- "$WORK/cert-renew.timer" "$timer_file"; then
        atomic_copy "$WORK/cert-renew.timer" "$timer_file" 0644 || die '无法安装证书续期定时器'
    fi
    systemctl daemon-reload >&2 || die 'systemd 无法加载证书续期单元'
    if systemctl is-enabled --quiet "$CERT_RENEW_TIMER"; then enabled=yes; fi
    if systemctl is-active --quiet "$CERT_RENEW_TIMER"; then active=yes; fi
    if [[ $enabled == yes && $active == yes ]]; then return 0; fi
    if ! systemctl enable --now "$CERT_RENEW_TIMER" >&2 || ! systemctl is-active --quiet "$CERT_RENEW_TIMER"; then
        if [[ $enabled == no && $active == no ]]; then
            systemctl disable --now "$CERT_RENEW_TIMER" >&2 || true
        elif [[ $enabled == no ]]; then
            systemctl disable "$CERT_RENEW_TIMER" >&2 || true
        else
            systemctl stop "$CERT_RENEW_TIMER" >&2 || true
        fi
        die '无法启用证书续期定时器'
    fi
}

certificate_renew() {
    local operation=$1 targets lineage domain result=0
    shift
    if [[ $operation == renew ]]; then
        (( $# == 0 )) || { (( $# == 1 )) && [[ $1 == --dry-run ]]; } ||
            usage_error '用法：bash xrayctl.sh cert renew [--dry-run]'
        need certbot
        if (( $# == 1 )); then
            certificate_run_certbot '模拟续期' renew --config-dir "$CERTBOT_ROOT" --dry-run
            return
        fi
        certificate_run_certbot '续期' renew --config-dir "$CERTBOT_ROOT" --non-interactive || result=1
    else
        require_no_arguments 'cert auto-renew' "$@"
        targets=$("$BASH" "$SCRIPT_PATH" cert targets) || return 1
        [[ -n $targets ]] || return 0
        need certbot
        while IFS=$'\t' read -r lineage domain; do
            if ! certificate_run_certbot "为 $domain 续期" renew --config-dir "$CERTBOT_ROOT" --non-interactive --cert-name "$lineage"; then
                result=1
            fi
        done <<< "$targets"
    fi
    "$BASH" "$SCRIPT_PATH" cert sync || result=1
    return "$result"
}

validate_config() {
    local source=$1 directory result=0
    directory=$(mktemp -d -- "$CONF_DIR/.xrayctl-validate.XXXXXXXX") || return
    if chgrp -- xray "$directory" && chmod 0750 -- "$directory" &&
        atomic_copy "$source" "$directory/config.json" 0640 xray; then
        if XRAY_LOCATION_ASSET=$ASSETS runuser -u xray -- "$CORE" run -test -c "$directory/config.json" \
            >"$directory/stdout" 2>"$directory/stderr"; then
            :
        else
            result=$?
            cat -- "$directory/stderr" >&2
        fi
    else
        result=1
    fi
    rm -rf -- "$directory" || return 1
    return "$result"
}

# Traffic snapshots are cumulative and never reset the core's counters.
# Managed by xrayctl for traffic statistics
traffic_enabled() {
    jq -e '.traffic == true' "$1" >/dev/null
}

traffic_billing_day() {
    jq -er '.billing_day // 1' "${1:-$STATE}"
}

# Clamp each calendar month separately, so a short February never shifts March.
traffic_month_date() {
    local month=$1 day=$2 last
    if (( day > 28 )); then
        last=$(date -d "$month-01 +1 month -1 day" +%d) || return 1
        if (( day > last )); then day=$last; fi
    fi
    printf '%s-%02d\n' "$month" "$day"
}

# Return the nominal start, boundary and next settlement in server local time.
# The original YYYY-MM keys still denote cycles starting on the first.
traffic_calendar() {
    local day=$1 at=${2:-} today month start next stamp
    [[ $day =~ ^([1-9]|[12][0-9]|3[01])$ ]] || return 1
    if [[ -z $at ]]; then at=$(date +%s) || return 1; fi
    today=$(date -d "@$at" +%F) || return 1
    month=${today%-*}
    start=$(traffic_month_date "$month" "$day") || return 1
    if [[ $today < $start ]]; then
        next=$start
        month=$(date -d "$month-01 -1 month" +%Y-%m) || return 1
        start=$(traffic_month_date "$month" "$day") || return 1
    else
        month=$(date -d "$month-01 +1 month" +%Y-%m) || return 1
        next=$(traffic_month_date "$month" "$day") || return 1
    fi
    stamp=$(date -d "$start 00:00" +%s) || return 1
    if [[ $day == 1 ]]; then start=${start%-*}; fi
    printf '%s %s %s %s\n' "$at" "$start" "$stamp" "$next"
}

traffic_invocation() {
    local id
    id=$(service show --property=InvocationID --value) || return 1
    [[ $id =~ ^[a-fA-F0-9]{32}$ && $id != 00000000000000000000000000000000 ]] || return 1
    printf '%s\n' "$id"
}

traffic_snapshot() {
    local invocation now
    invocation=$(traffic_invocation) || return 1
    "$CORE" api statsquery --server="unix://$TRAFFIC_SOCKET" -timeout 3 > "$WORK/counters" || return 1
    [[ $invocation == "$(traffic_invocation)" ]] || return 1
    now=$(traffic_calendar "$(traffic_billing_day)") || return 1
    jq -e "$CLIENT_FILTERS$ACCOUNT_FILTERS"'
      def pair($all; $prefix):
        {up:($all[$prefix + ">>>traffic>>>uplink"] // 0),
         down:($all[$prefix + ">>>traffic>>>downlink"] // 0)};
      if ($query|length) != 1 or ($query[0]|type) != "object" or
        (($query[0]|has("stat")|not) and $query[0] != {}) or (($query[0].stat // [])|type) != "array"
        then error("统计响应格式异常") else . end
      | (reduce $query[0].stat[]? as $c ({}; ($c.value // 0 | tonumber) as $v
          | if ($c.name|type) != "string" or $v < 0 or $v != ($v|floor) then error("无效流量计数")
            else .[$c.name] = $v end)) as $all
      | . as $s | ($now | split(" ")) as $time
      | [account_rows | select(.enabled) | .key = stats_key($s)] as $users
      | ($time[0]|tonumber) as $at | ($time[2]|tonumber) as $start
      | {at:$at,month:$time[1],start:$start,boundary:($at - $start < 60),inv:$inv,
          rows:[
            (.config.inbounds[] | select(client_entry($s) and (.tag as $t | $s.disabled_nodes|index($t)) == null)
             | {kind:"inbound",tag:.tag,key:("inbound>>>" + .tag)}),
            ($users | group_by(.key)[] | select(any(.[]; .entry))
             | if length > 1 then {kind:"shared",user:.[0].user,key:("user>>>" + .[0].key),
                    tags:map(.tag)}
               else .[0] | $s.bindings[.tag][.user] as $member
               | {kind:"account",tag,user,id:$s.account_ids[.tag][.user],member:$member,
                  owner:(if $member != null then $s.members[$member].id else null end),key:("user>>>" + .key)}
               end)
          ] | map(. + pair($all; .key))}
    ' --slurpfile query "$WORK/counters" --arg inv "$invocation" --arg now "$now" "$STATE"
}

# Counters are global to one Xray invocation. Attribute deltas at collection
# time; changes of ownership always close the old interval before committing.
IFS= read -r -d '' TRAFFIC_MATH <<'JQ' || true
# Changing the billing day does not reopen a past period. Keep the old key
# until the next local midnight on the newly selected day.
def period_key($last; $key; $start):
  if $start != null and $last.at >= $start then $last.month else $key end;
def increments($old; $new):
  (if $old.inv == $new.inv then INDEX($old.rows[]; .key) else {} end) as $base
  | [$new.rows[] | ($base[.key] // {}) as $b
      | if .up < ($b.up // 0) or .down < ($b.down // 0)
        then error("同一次运行的计数回退，保留上次记录")
        else .up -= ($b.up // 0) | .down -= ($b.down // 0) end];
def combine:
  group_by([.kind,.tag,.user,.id,.owner,.tags])
  | map(.[0] + {up:(map(.up)|add),down:(map(.down)|add)});
JQ

traffic_database() {
    if [[ -L $TRAFFIC_FILE || ( -e $TRAFFIC_FILE && ! -f $TRAFFIC_FILE ) ]]; then
        print_error '统计数据路径无效'; return 1
    fi
    if [[ -f $TRAFFIC_FILE ]]; then
        jq -se 'if length == 1 and .[0].version == 1 and (.[0].months|type) == "object" and
                  (.[0].gaps|type) == "array" and (.[0].last.rows|type) == "array"
                then .[0] else error("统计记录异常，已保留原文件") end' "$TRAFFIC_FILE"
    else
        printf '%s\n' '{"version":1,"months":{},"gaps":[]}'
    fi
}

traffic_store() {
    local sample=$1 closing=${2:-false}
    traffic_database > "$WORK/ledger" || return 1
    jq -e "$TRAFFIC_MATH"'
      .last as $old | ($snapshot[0] | .month = period_key($old;.month;.start)) as $new
      | increments($old;$new) as $delta
      | if $old != null and $new.at < $old.at then error("系统时钟倒退，暂不采集") else . end
      | ($old != null and $old.inv != $new.inv) as $restart
      | if $restart and $old.closed != true then
          .gaps += [{from:$old.at,to:$new.at,start:$old.month,end:$new.month,reason:"服务重启，可能漏计"}]
        else . end
      | if $old != null and $old.month != $new.month and
            ($new.boundary != true or $restart or $new.at - $old.at > 3720) and
            (($restart and $old.closed == true) | not) then
          .gaps += [{from:$old.at,to:$new.at,start:$old.month,end:$new.month,reason:"跨账期未分摊",rows:$delta}]
        else
          (if $new.boundary and $old != null and $old.month != $new.month and ($restart | not)
           then $old.month else $new.month end) as $m
          | .months[$m] = (((.months[$m] // []) + $delta) | combine)
        end
      | .last = ($new + {closed:$closing})
    ' --slurpfile snapshot "$sample" --argjson closing "$closing" "$WORK/ledger" > "$WORK/next-ledger" &&
        atomic_copy "$WORK/next-ledger" "$TRAFFIC_FILE" 0600
}

traffic_collect() {
    traffic_snapshot > "$WORK/sample" && traffic_store "$WORK/sample" "${1:-false}"
}

traffic_before_stop() {
    if traffic_enabled "$STATE" && service_active; then
        traffic_collect true || print_error '停止前未能保存流量，本时段可能漏计'
    fi
    return 0
}

traffic_status() {
    local day=$1 next=$2 last enabled=关闭 timer=未运行 now
    if traffic_enabled "$STATE"; then enabled=开启; fi
    if systemctl is-active --quiet "$TRAFFIC_TIMER" 2>/dev/null; then timer=每小时整点; fi
    printf '流量统计：%s  自动采集：%s\n' "$enabled" "$timer"
    printf '每月 %s 日零点结算，下一结算日：%s（服务器本地时间）\n' "$day" "$next"
    if [[ $enabled == 开启 ]]; then
        if ! service_active; then printf 'Xray 未运行，自动采集暂停。\n'; fi
        if [[ $timer == 未运行 ]]; then printf '运行 traffic enable 可修复定时任务。\n'; fi
    fi
    last=$(jq -r '.last.at // empty' "$WORK/ledger") || return 1
    if [[ -n $last ]]; then
        printf '最近成功采集：%s\n' "$(date -d "@$last" '+%F %T %Z')"
        now=$(date +%s)
        if [[ $enabled == 开启 ]] && (( now - last > 3720 )); then printf '警告：已超过一小时未更新，请检查服务和定时器。\n'; fi
    else
        printf '尚无采集记录。\n'
    fi
}

traffic_table() {
    local view=$1 subject=$2 period=$3 interval=${4:-1}
    jq -r --slurpfile state "$STATE" --arg view "$view" --arg subject "$subject" --arg period "$period" \
      --argjson interval "$interval" --arg current "${5:-}" '
      def size:
        . / $interval | if . >= 1073741824 then (. / 1073741824), "GiB"
          elif . >= 1048576 then (. / 1048576), "MiB"
          elif . >= 1024 then (. / 1024), "KiB" else ., "B" end;
      def fmt: [size] | ((.[0]*100|round)/100|tostring) + " " + .[1] + (if $view == "speed" then "/s" else "" end);
      def line($title):
        (map(.up)|add // 0) as $u | (map(.down)|add // 0) as $d
        | [$title,($u|fmt),($d|fmt),($u+$d|fmt)] | @tsv;
      def who:
        if .member == null then "未关联"
        elif $state[0].members[.member].id != .owner then .member + "（历史 " + .owner[:6] + "）"
        else .member + (if ($state[0].members[.member].remark // "") == "" then ""
                        else " · " + $state[0].members[.member].remark end) end;
      def table($rows):
        [$rows[] | select(.kind == "account")
          | select(if $view == "member" then .member == $subject and
                     ($state[0].members[$subject] == null or .owner == $state[0].members[$subject].id)
                   elif $view == "node" then .tag == $subject else true end)] as $a
        | (if $view|IN("members","month","speed","gaps") then
             "成员\t上传\t下载\t合计", ($a | group_by(.owner)[] | line(.[0]|who)), ($a | line("可归属账号合计"))
           else empty end),
          (if $view|IN("nodes","month","speed","node","gaps") then
             "节点（账号汇总）\t上传\t下载\t合计", ($a | group_by(.tag)[] | line(.[0].tag)),
             "原生入站（单独参考）\t上传\t下载\t合计",
             ($rows[] | select(.kind == "inbound" and ($view != "node" or .tag == $subject)) | [.] | line(.[0].tag))
           else empty end),
          (if $view|IN("accounts","member","node","gaps") then
             "账号 / 成员 / 节点\t上传\t下载\t合计",
             ($a[] | [.] | line(.[0] | .user + " / " + who + " / " + .tag)),
             ($a | line("合计"))
           else empty end),
          ($rows[] | select(.kind == "shared" and ($view != "node" or (.tags|index($subject)) != null))
            | [.] | line(.[0] | "同名无法归属 " + .user + " · " + (.tags|join("/"))));
      def local_time: localtime | strftime("%Y-%m-%d %H:%M:%S");
      def start_date: if length == 7 then . + "-01" else . end;
      if $view == "history" then
        "账期起始日（可归属账号）\t上传\t下载\t合计",
        (.months|to_entries|sort_by(.key)|reverse[]|.key as $m | [.value[]|select(.kind=="account")]|line($m|start_date))
      elif $view == "gaps" then
        if (.gaps|length) == 0 then "无未分摊流量或已知缺口。" else
          .gaps[] | (.reason + " · " + (.from|local_time) + " 至 " + (.to|local_time)),
          (if .rows then table(.rows) else empty end) end
      elif $view == "speed" then table(.rows)
      else
        . as $db
        | (if $period == "" then [$current]
           else [(.months|keys[]), .last.month?, (.gaps[] | .start,.end)]
             | map(strings | select(.[:7] == $period)) | unique end) as $keys
        | if ($keys|length) == 0 then $period + " 没有开始的账期。"
          else $keys[] as $k
            | ("流量统计 · 账期自 " + ($k|start_date) + " 起 " + $subject),
              (if any($db.gaps[]; .start <= $k and .end >= $k) then "本期有统计缺口，请查看 traffic gaps。" else empty end),
              (if $db.months[$k] == null then "该账期尚无数据。" else table($db.months[$k]) end)
          end
      end
    ' "$WORK/ledger"
}

traffic_speed() {
    local key= interval
    traffic_snapshot > "$WORK/previous" || die '无法读取当前计数'
    while :; do
        flock -u "$MANAGER_LOCK_FD" || return 1
        if [[ -t 0 && -t 1 ]]; then
            if IFS= read -rsn1 -t 2 key; then
                case "$key" in q|Q|0|'') return 0 ;; *) continue ;; esac
            elif [[ $? == 1 ]]; then return 0; fi
        else sleep 2; fi
        flock -x "$MANAGER_LOCK_FD" || return 1
        [[ ! -e $JOURNAL && ! -e $UPDATE_JOURNAL ]] && traffic_enabled "$STATE" &&
            traffic_snapshot > "$WORK/current" || die '统计已停止或采样失败'
        interval=$(jq -er --slurpfile old "$WORK/previous" '
            select(.inv == $old[0].inv and .at > $old[0].at) | .at - $old[0].at
        ' "$WORK/current") || die '采样期间服务重启或时钟异常，请重试'
        jq -e "$TRAFFIC_MATH"' {rows:increments($old[0];.)}' \
            --slurpfile old "$WORK/previous" "$WORK/current" > "$WORK/ledger" || return 1
        if [[ -t 1 ]]; then printf '\033[H\033[2J'; fi
        printf '实时速率 · %s 秒平均 · 按 q 返回\n' "$interval"
        traffic_table speed '' '' "$interval" || return 1
        [[ -t 0 && -t 1 ]] || return 0
        mv -- "$WORK/current" "$WORK/previous" || return 1
    done
}

traffic_command() {
    local op=${1:-} subject= period= enabled=no day calendar key start next current
    if traffic_enabled "$STATE"; then enabled=yes; fi
    case "$op/$#" in
        billing-day/2)
            [[ $2 =~ ^(0?[1-9]|[12][0-9]|3[01])$ ]] || usage_error '月结日应为 1–31 的整数'
            day=$((10#$2))
            change_state node_mutate 'if $day == 1 then del(.billing_day) else .billing_day = $day end' \
                --argjson day "$day" || return 1
            printf '已保存月结日。已有流量保留在原账期。\n' ;;
        enable/1)
            if [[ $enabled == yes ]]; then
                ensure_no_drift
                traffic_units on || die '修复定时任务失败'
            else
                change_state node_mutate '.traffic = true' || return 1
            fi
            printf '已开启每小时采集，按服务器本地时间每月 %s 日零点结算。\n' "$(traffic_billing_day)"
            if ! service_active; then printf 'Xray 尚未运行，启动后开始统计。\n'; fi
            return ;;
        disable/1)
            if [[ $enabled == yes ]]; then change_state node_mutate 'del(.traffic)' || return 1; fi
            printf '已关闭统计，保留历史数据。\n'
            return ;;
        collect/1|speed/1)
            [[ $enabled == yes ]] || die '请先运行 traffic enable 或使用 4 → 9 开启统计'
            service_active || die 'Xray 未运行，无法采集'
            if [[ $op == speed ]]; then traffic_speed; return; fi
            traffic_collect || die '采集失败，保留历史数据'
            printf '流量已保存。\n'
            return ;;
        status/1|billing-day/1|history/1|gaps/1) ;;
        month/1|month/2|nodes/1|nodes/2|members/1|members/2|accounts/1|accounts/2) period=${2-} ;;
        member/2|member/3|node/2|node/3) subject=$2; require_tag "$subject"; period=${3-} ;;
        *) show_help traffic; usage_error '流量操作或参数无效' ;;
    esac
    require_traffic_period "$period"
    if [[ $enabled == yes && $op != status && $op != billing-day ]]; then
        service_active && traffic_collect || print_error '当前采集不可用，显示上次保存的数据'
    fi
    traffic_database > "$WORK/ledger" || return 1
    day=$(traffic_billing_day) || return 1
    calendar=$(traffic_calendar "$day") || return 1
    read -r _ key start next <<< "$calendar"
    traffic_status "$day" "$next" || return 1
    if [[ $op != status && $op != billing-day ]]; then
        current=$(jq -er "$TRAFFIC_MATH"'period_key(.last;$key;$start)' --arg key "$key" \
            --argjson start "$start" "$WORK/ledger") || return 1
        traffic_table "$op" "$subject" "$period" 1 "$current"
    fi
}

traffic_owned() {
    local first
    [[ -f $1 && ! -L $1 ]] && IFS= read -r first < "$1" && [[ $first == "$TRAFFIC_MARKER" ]]
}

# A private runtime directory also works with the existing ProtectSystem=strict.
# Only our own marked units may be replaced or removed.
traffic_units() {
    local mode=$1 directory=${UNIT%/*} drop=$UNIT.d/xrayctl-traffic.conf path
    local timer=$directory/$TRAFFIC_TIMER worker=$directory/$TRAFFIC_SERVICE
    [[ ! -L $UNIT.d && ! -L $TRAFFIC_WORKER ]] || { print_error '统计任务路径无效'; return 1; }
    for path in "$drop" "$timer" "$worker"; do
        if [[ -e $path || -L $path ]]; then
            traffic_owned "$path" || { print_error "统计单元已被占用：$path"; return 1; }
        fi
    done
    if [[ $mode == check ]]; then return 0; fi
    if [[ $mode == off ]]; then
        if [[ -e $timer ]]; then systemctl disable --now "$TRAFFIC_TIMER" >&2 || return 1; fi
        rm -f -- "$timer" "$worker" "$drop" || return 1
        if [[ -f $TRAFFIC_WORKER ]] && grep -qxF "$TRAFFIC_MARKER" "$TRAFFIC_WORKER"; then
            rm -- "$TRAFFIC_WORKER" || return 1
        fi
        systemctl daemon-reload >&2
        return
    fi
    [[ -d $BASE && ! -L $BASE && $(stat -c '%u:%a' "$BASE") == "$EUID:700" ]] ||
        { print_error '统计脚本需要当前账户所有且权限为 0700 的状态目录'; return 1; }
    if [[ -e $TRAFFIC_WORKER ]] && { [[ ! -f $TRAFFIC_WORKER ]] || ! grep -qxF "$TRAFFIC_MARKER" "$TRAFFIC_WORKER"; }; then
        print_error '统计脚本路径已被占用'; return 1
    fi
    # Installed copies may predate configurable billing. Refresh them before
    # changing the day, without restarting Xray or changing the hourly timer.
    if certificate_owned_unit "$directory/$CERT_RENEW_SERVICE"; then
        [[ -f $CERT_RENEW_WORKER ]] && certificate_private_path "$CERT_RENEW_WORKER" ||
            { print_error '已有证书续期脚本缺失或权限异常'; return 1; }
        atomic_copy "$SCRIPT_PATH" "$CERT_RENEW_WORKER" 0700 || return 1
    fi
    atomic_copy "$SCRIPT_PATH" "$TRAFFIC_WORKER" 0700 || return 1
    if [[ $mode == refresh ]]; then return 0; fi
    mkdir -p -m 0755 -- "$UNIT.d" || return 1
    printf '%s\n' "$TRAFFIC_MARKER" '[Service]' 'RuntimeDirectory=xrayctl-stats' 'RuntimeDirectoryMode=0700' > "$WORK/drop" || return 1
    cat > "$WORK/oneshot" <<UNIT || return 1
$TRAFFIC_MARKER
[Unit]
Description=Collect Xrayctl traffic counters
After=xray.service
ConditionPathExists=$STATE
ConditionPathExists=!$BASE/uninstalled
[Service]
Type=oneshot
ExecStart=/bin/bash "$TRAFFIC_WORKER" traffic collect
UNIT
    cat > "$WORK/timer" <<UNIT || return 1
$TRAFFIC_MARKER
[Unit]
Description=Collect Xrayctl traffic hourly
[Timer]
OnCalendar=*-*-* *:00:00
AccuracySec=1s
Persistent=true
[Install]
WantedBy=timers.target
UNIT
    atomic_copy "$WORK/drop" "$drop" 0644 &&
        atomic_copy "$WORK/oneshot" "$worker" 0644 &&
        atomic_copy "$WORK/timer" "$timer" 0644 &&
        systemctl daemon-reload >&2 && systemctl enable --now "$TRAFFIC_TIMER" >&2 &&
        systemctl is-active --quiet "$TRAFFIC_TIMER"
}

traffic_sync() {
    if traffic_enabled "$1"; then traffic_units on; else traffic_units off; fi
}

write_state() {
    local source=$1 config_render="$WORK/engine-write-config.json"
    render_state "$source" >"$config_render" &&
        atomic_copy "$config_render" "$CONFIG" 0640 xray &&
        atomic_copy "$source" "$STATE" 0600
}

create_backup() {
    local source=$1 backup_time nonce backup_id
    mkdir -p -m 700 -- "$BACKUPS" || return
    backup_time=$(date -u +%Y%m%dT%H%M%S) || return
    nonce=$(uuid) || return
    nonce=${nonce//-/}
    backup_id=$backup_time-${nonce:0:10}
    [[ ! -e $BACKUPS/$backup_id.json && ! -L $BACKUPS/$backup_id.json ]] || return 1
    jq -se 'length == 1 and (.[0] | type) == "object"' -- "$source" >/dev/null &&
        atomic_copy "$source" "$BACKUPS/$backup_id.json" 0600 &&
        printf '%s\n' "$backup_id"
}

# Compare JSON values so changes to presentation or field order are harmless.
engine_json_equal() {
    jq -ne --slurpfile expected "$1" --slurpfile observed "$2" '
        ($expected | length) == 1 and ($observed | length) == 1
        and ($expected[0] | type) == "object" and $expected[0] == $observed[0]
    ' >/dev/null
}

ensure_no_drift() {
    local config_render="$WORK/engine-drift-render.json"
    render_state "$STATE" >"$config_render" &&
        engine_json_equal "$config_render" "$CONFIG" ||
        die '运行配置被外部修改或无效，拒绝覆盖；请先检查差异'
}

engine_restore_service() {
    if [[ $1 == true ]]; then
        # Cancel auto-restart and clear the failed candidate's start-limit counter.
        service stop && service reset-failed && service start && service_healthy
    else
        service stop
    fi
}

engine_remove_journal() {
    rm -f -- "$1" && sync -- "$BASE"
}

engine_recover_update() {
    local recovery_spec="$WORK/engine-update-recovery.json"
    local recovery_files="$WORK/engine-update-recovery-files"
    local backup_id active member destination mode old_files
    jq -es '
        if length == 1 and (.[0] | type) == "object" and (.[0].backup | type) == "string"
          and (.[0].active | type) == "boolean" and (.[0].files | type) == "array"
          and (.[0].files | length) > 0
          and all(.[0].files[]; . == "xray" or . == "geoip.dat" or . == "geosite.dat")
        then .[0] else error("无效的内核更新事务") end
    ' -- "$UPDATE_JOURNAL" >"$recovery_spec" || return
    backup_id=$(jq -r .backup -- "$recovery_spec") || return
    require_tag "$backup_id"
    old_files=$BASE/versions/$backup_id
    active=$(jq -r .active -- "$recovery_spec") || return
    jq -r '.files[]' -- "$recovery_spec" >"$recovery_files" || return
    while IFS= read -r member; do
        [[ -f $old_files/$member && ! -L $old_files/$member ]] || return 1
        if [[ $member == xray ]]; then
            destination=$CORE
            mode=0755
        else
            destination=$ASSETS/$member
            mode=0644
        fi
        atomic_copy "$old_files/$member" "$destination" "$mode" || return
    done <"$recovery_files"
    engine_restore_service "$active" && engine_remove_journal "$UPDATE_JOURNAL"
}

recover_transactions() {
    local old="$WORK/engine-recovery-state.json" active
    lock_manager
    if [[ -e $UPDATE_JOURNAL ]]; then
        engine_recover_update || return
    fi
    if [[ -e $JOURNAL ]]; then
        jq -es 'if length == 1 and (.[0].old | type) == "object" and (.[0].active | type) == "boolean"
                then .[0].old else error("无效的配置事务") end' -- "$JOURNAL" >"$old" || return
        active=$(jq -r .active -- "$JOURNAL") || return
        if jq -e '.traffic_change == true' "$JOURNAL" >/dev/null; then traffic_sync "$old" || return 1; fi
        write_state "$old" &&
            engine_restore_service "$active" &&
            engine_remove_journal "$JOURNAL" || return
    fi
}

change_state() {
    local mutator=$1
    shift
    local candidate="$WORK/engine-candidate-state.json" candidate_config="$WORK/engine-candidate-config.json"
    local pending="$WORK/engine-pending.json" backup_id active=false
    lock_manager
    require_managed
    recover_transactions || die '无法恢复中断事务'
    ensure_no_drift
    "$mutator" "$STATE" "$@" >"$candidate" || return
    account_reconcile "$candidate" || return 1
    render_state "$candidate" >"$candidate_config" || return
    validate_config "$candidate_config" || return
    if engine_json_equal "$STATE" "$candidate"; then
        return 0
    fi
    backup_id=$(create_backup "$STATE") || die '无法备份当前配置'
    local traffic_change=false billing_change=false
    if ! jq -e --slurpfile next "$candidate" '(.traffic // false) == ($next[0].traffic // false)' "$STATE" >/dev/null; then
        traffic_units check || return 1
        traffic_change=true
    elif traffic_enabled "$STATE" && [[ $(traffic_billing_day) != "$(traffic_billing_day "$candidate")" ]]; then
        billing_change=true
        traffic_units refresh || die '无法更新统计脚本，月结日未修改'
    fi
    if service_active; then active=true; fi
    # Binding and remark changes don't invalidate connections or require a restart.
    if [[ $traffic_change == false ]] && engine_json_equal "$CONFIG" "$candidate_config"; then
        if [[ $active == true ]] && traffic_enabled "$STATE" &&
            { [[ $billing_change == true ]] || ! jq -e --slurpfile next "$candidate" '
              def ownership: . as $s | (.bindings // {}) | map_values(map_values(. as $n | $s.members[$n].id));
              ownership == ($next[0]|ownership)' "$STATE" >/dev/null; }; then
            traffic_collect || die '无法保存变更前的流量，设置未修改'
        fi
        atomic_copy "$candidate" "$STATE" 0600 || return 1
        printf '配置已提交；备份：%s\n' "$backup_id"
        return 0
    fi
    traffic_before_stop
    jq -e --argjson active "$active" --argjson change "$traffic_change" \
        '{old: ., active: $active, traffic_change:$change}' -- "$STATE" >"$pending" &&
        atomic_copy "$pending" "$JOURNAL" 0600 || die '无法持久化配置事务'
    if { [[ $traffic_change == false ]] || traffic_sync "$candidate"; } &&
        atomic_copy "$candidate_config" "$CONFIG" 0640 xray &&
        atomic_copy "$candidate" "$STATE" 0600 &&
        { [[ $active == false ]] || { service restart && service_healthy &&
            { [[ $traffic_change == false ]] || ! traffic_enabled "$candidate" || traffic_collect; }; }; }; then
        engine_remove_journal "$JOURNAL" || die '无法清理配置事务'
        printf '配置已提交；备份：%s\n' "$backup_id"
    else
        recover_transactions || die '配置提交失败，事务保留，请执行 config recover'
        die '配置提交失败，已恢复旧配置'
    fi
}

engine_restore_snapshot() {
    local snapshot=$2
    [[ -f $snapshot && ! -L $snapshot ]] || die '备份不存在'
    cat -- "$snapshot"
}

restore_backup() {
    require_tag "$1"
    change_state engine_restore_snapshot "$BACKUPS/$1.json"
}

rollback_config() {
    local backup_file
    lock_manager
    require_managed
    [[ -d $BACKUPS ]] || die '没有备份'
    backup_file=$(find "$BACKUPS" -maxdepth 1 -type f -name '*.json' -printf '%T@ %f\n' |
        sort -nr | sed -n '1s/^[^ ]* //p') || return
    [[ -n $backup_file ]] || die '没有备份'
    restore_backup "${backup_file%.json}"
}

# Official core package installation, updates, and service removal.
verify_core_bundle() {
    local version=$1 dest=$2 archive=$3 digest=$4
    local arch name url zip official actual listing member bytes extracted
    local -a digests

    require_core_version "$version"
    if [[ -n $digest && ! $digest =~ ^[[:xdigit:]]{64}$ ]]; then
        die 'SHA256 必须为 64 位十六进制'
    fi
    case $(uname -m) in
        x86_64) arch=64 ;;
        aarch64) arch=arm64-v8a ;;
        *) die '不支持的 CPU 架构' ;;
    esac

    need unzip sha256sum
    zip=$dest/bundle.zip
    if [[ -n $archive ]]; then
        [[ -n $digest ]] || die '离线包必须提供可信 SHA256'
        [[ -f $archive ]] || die '离线包必须为普通文件'
        cp -- "$archive" "$zip" || die '无法读取离线包'
    else
        need curl
        name=Xray-linux-$arch.zip
        url=https://github.com/XTLS/Xray-core/releases/download/$version/$name
        core_download "$url" "$zip"
        core_download "$url.dgst" "$dest/bundle.dgst"
        official=$(LC_ALL=C awk -F= '
            {
                label = toupper($1)
                sub(/^[[:space:]]+/, "", label)
                sub(/[[:space:]]+$/, "", label)
                value = $2
                sub(/^[[:space:]]+/, "", value)
                sub(/[[:space:]]+$/, "", value)
                if (NF == 2 && label ~ /^SHA(2-)?256$/ &&
                    value ~ /^[[:xdigit:]]+$/ && length(value) == 64)
                    print tolower(value)
            }
        ' "$dest/bundle.dgst") || die '无法读取官方摘要'
        mapfile -t digests <<<"$official"
        [[ ${#digests[@]} == 1 && -n ${digests[0]} ]] || die '官方摘要格式不匹配'
        if [[ -n $digest && ${digest,,} != "${digests[0]}" ]]; then
            die '固定摘要与官方摘要不符'
        fi
        digest=${digests[0]}
    fi

    # Read the archive on stdin so a path containing newlines cannot affect the hash output.
    actual=$(sha256sum < "$zip") || die '无法计算 SHA256'
    [[ ${actual%% *} == "${digest,,}" ]] || die 'SHA256 校验失败'

    for member in xray geoip.dat geosite.dat; do
        listing=$(LC_ALL=C unzip -Z1 "$zip" "$member") || die "归档成员异常：$member"
        [[ $listing == "$member" ]] || die "归档成员异常：$member"
        bytes=$(LC_ALL=C unzip -l "$zip" "$member" | LC_ALL=C awk -v member="$member" '
            NF == 4 && $1 ~ /^[0-9]+$/ && $4 == member { print $1 }
        ') || die "无法读取归档成员：$member"
        [[ $bytes =~ ^[0-9]{1,10}$ ]] && (( 10#$bytes <= 200 * 1024 * 1024 )) ||
            die "归档成员超过大小限制：$member"
        # Extract just this exact member, with an additional output-size limit.
        if ! (ulimit -f 204801 && unzip -p "$zip" "$member" > "$dest/$member"); then
            die "无法提取归档成员：$member"
        fi
        extracted=$(stat -c '%s' -- "$dest/$member") || die "无法读取归档成员：$member"
        [[ $extracted == "$bytes" ]] || die "归档成员大小不匹配：$member"
    done
    chmod 0755 -- "$dest/xray" || die '无法设置内核权限'
    printf 'SHA256 校验通过：%s\n' "$digest"
}

core_download() {
    curl --disable --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 300 \
        --output "$2" -- "$1" || die '无法下载官方 Xray 发布文件'
}

write_service_unit() {
    cat <<'UNIT_FILE'
[Unit]
Description=Xray (managed by xrayctl)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=xray
Group=xray
UMask=0077
Environment=XRAY_LOCATION_ASSET=/usr/local/share/xray
ExecStart=/usr/local/bin/xray run -c /usr/local/etc/xray/config.json
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT_FILE
}

require_install_system() {
    [[ $(uname -s) == Linux ]] || die '部署需要 Linux'
    need systemctl
    [[ -d /run/systemd/system ]] && systemctl show --property=Version --value >/dev/null 2>&1 ||
        die '部署需要正在运行且可连接的 systemd 系统服务管理器'
}

xray_installation_exists() {
    local path
    for path in "$CORE" "$CONF_DIR" "$ASSETS" "$UNIT"; do
        if [[ -e $path || -L $path ]]; then return 0; fi
    done
    service cat >/dev/null 2>&1
}

require_unused_install_paths() {
    if xray_installation_exists; then
        die '检测到现有 Xray 文件或服务，拒绝覆盖'
    fi
}

deployment_preflight() (
    require_root
    require_install_system
    [[ ! -L $BASE && ( ! -e $BASE || -d $BASE ) && ! -L $BASE/lock &&
       ( ! -e $BASE/lock || -f $BASE/lock ) ]] || die '无效的状态目录或锁文件'
    [[ ! -e $BASE/uninstalled && ! -L $BASE/uninstalled ]] || die '检测到保留的卸载状态；请先迁移配置'
    [[ ! -e $JOURNAL && ! -L $JOURNAL && ! -e $UPDATE_JOURNAL && ! -L $UPDATE_JOURNAL ]] ||
        die '存在中断事务，先执行 config recover'
    if [[ ! -e $STATE && ! -L $STATE ]]; then
        require_unused_install_paths
        return
    fi

    require_managed
    [[ -f $CORE && -x $CORE && ! -L $CORE &&
       -d $CONF_DIR && ! -L $CONF_DIR && -f $CONFIG && ! -L $CONFIG &&
       -d $ASSETS && ! -L $ASSETS &&
       -f $ASSETS/geoip.dat && ! -L $ASSETS/geoip.dat &&
       -f $ASSETS/geosite.dat && ! -L $ASSETS/geosite.dat &&
       -f $UNIT && ! -L $UNIT ]] || die '管理实例的核心、配置或 systemd 服务文件不完整'
    if command -v jq >/dev/null; then
        engine_json_equal "$CONFIG" <(render_state "$STATE") ||
            die '运行配置被外部修改或无效，拒绝覆盖'
    fi
)

dependency_package_manager() {
    local manager
    for manager in apt-get dnf zypper yum pacman; do
        if command -v "$manager" >/dev/null; then
            printf '%s\n' "$manager"
            return
        fi
    done
}

install_dependency_packages() {
    local manager
    (( $# )) || return 0
    manager=$(dependency_package_manager)
    case "$manager" in
        apt-get) apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y -- "$@" ;;
        dnf|yum) "$manager" -y install -- "$@" ;;
        zypper) zypper --non-interactive install -- "$@" ;;
        pacman) pacman -S --needed --noconfirm -- "$@" ;;
        *) die "未找到可自动安装依赖的软件包管理器，请先安装：$*" ;;
    esac || die "无法通过 $manager 安装依赖，请检查软件仓库或手动安装后重试：$*"
}

deployment_packages() {
    local cert_mode=$1 install_needed=$2 manager accounts_package=useradd ca_package=ca-certificates
    manager=$(dependency_package_manager)
    case "$manager" in
        apt-get) accounts_package=passwd ;;
        dnf|yum) accounts_package=shadow-utils ;;
        zypper) accounts_package=shadow; ca_package=ca-certificates-mozilla ;;
        pacman) accounts_package=shadow ;;
    esac
    if ! command -v jq >/dev/null; then printf 'jq\n'; fi
    if ! command -v flock >/dev/null || ! command -v runuser >/dev/null; then printf 'util-linux\n'; fi
    if ! command -v openssl >/dev/null; then printf 'openssl\n'; fi
    if [[ $install_needed == yes ]]; then
        if ! command -v useradd >/dev/null; then printf '%s\n' "$accounts_package"; fi
        if ! command -v curl >/dev/null; then printf 'curl\n'; fi
        if [[ ! -s /etc/ssl/certs/ca-certificates.crt && ! -s /etc/ssl/cert.pem &&
              ! -s /etc/pki/tls/certs/ca-bundle.crt && ! -s /etc/ssl/ca-bundle.pem &&
              ! -s ${CURL_CA_BUNDLE:-} && ! -s ${SSL_CERT_FILE:-} ]]; then
            printf '%s\n' "$ca_package"
        fi
        if ! command -v unzip >/dev/null; then printf 'unzip\n'; fi
    fi
    if [[ $cert_mode == issue ]] && ! command -v certbot >/dev/null; then printf 'certbot\n'; fi
}

install_core() (
    local version=$1 archive=${2:-} digest=${3:-}
    local account uid shell nologin group_gid created_conf= created_assets=
    local created_core= created_state= created_unit= installed=

    require_root
    require_install_system
    need getent runuser
    lock_manager
    [[ ! -e $STATE && ! -L $STATE ]] || die '已经安装；请使用 update'
    require_unused_install_paths
    verify_core_bundle "$version" "$WORK" "$archive" "$digest"

    if ! account=$(getent passwd xray); then
        need useradd
        nologin=$(command -v nologin) || nologin=/bin/false
        useradd --system --user-group --no-create-home --shell "$nologin" xray ||
            die '无法创建 xray 服务账户'
        account=$(getent passwd xray) || die '找不到 xray 服务账户'
    fi
    IFS=: read -r _ _ uid _ _ _ shell <<<"$account"
    [[ $uid =~ ^[1-9][0-9]*$ ]] || die '现有 xray 用户不是专用服务账户'
    case $shell in
        /usr/sbin/nologin|/sbin/nologin|/usr/bin/nologin|/bin/nologin|/usr/bin/false|/bin/false) ;;
        *) die '现有 xray 用户不是专用服务账户' ;;
    esac
    group_gid=$(getent group xray | cut -d: -f3) || die '找不到 xray 服务组'
    [[ $group_gid =~ ^[1-9][0-9]*$ ]] || die '找不到有效的 xray 服务组'

    trap '
        result=$?
        trap - EXIT
        if [[ -z $installed ]]; then
            if [[ -n $created_unit ]]; then
                service disable --now >/dev/null 2>&1 || true
                rm -f -- "$UNIT" || true
            fi
            if [[ -n $created_state ]]; then
                rm -f -- "$STATE" || true
            fi
            if [[ -n $created_core ]]; then
                rm -f -- "$CORE" || true
            fi
            if [[ -n $created_assets ]]; then
                rm -rf -- "$ASSETS" || true
            fi
            if [[ -n $created_conf ]]; then
                rm -rf -- "$CONF_DIR" || true
            fi
            if [[ -n $created_unit ]]; then
                systemctl daemon-reload >/dev/null 2>&1 || true
            fi
        fi
        exit "$result"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    mkdir -p -- "${CONF_DIR%/*}" "${ASSETS%/*}" "${CORE%/*}" "${UNIT%/*}" ||
        die '无法创建系统安装目录'
    mkdir -m 0750 -- "$CONF_DIR" || die '无法创建 Xray 配置目录'
    created_conf=1
    chown root:xray -- "$CONF_DIR" || die '无法设置 Xray 配置目录权限'
    mkdir -m 0755 -- "$ASSETS" || die '无法创建 Xray 数据目录'
    created_assets=1
    created_core=1
    atomic_copy "$WORK/xray" "$CORE" 0755 || die '无法安装 Xray 内核'
    atomic_copy "$WORK/geoip.dat" "$ASSETS/geoip.dat" 0644 || die '无法安装 GeoIP 数据'
    atomic_copy "$WORK/geosite.dat" "$ASSETS/geosite.dat" 0644 || die '无法安装 GeoSite 数据'

    initial_state > "$WORK/initial-state.json" || die '无法生成初始状态'
    render_state "$WORK/initial-state.json" > "$WORK/initial-config.json" || die '无法生成初始配置'
    validate_config "$WORK/initial-config.json" || die 'Xray 初始配置验证失败'
    created_state=1
    write_state "$WORK/initial-state.json" || die '无法写入初始配置'

    write_service_unit > "$WORK/xray.service" || die '无法生成 systemd 单元'
    created_unit=1
    atomic_copy "$WORK/xray.service" "$UNIT" 0644 || die '无法安装 systemd 单元'
    systemctl daemon-reload || die 'systemd 重新加载失败'
    service enable && service start && service_healthy || die 'Xray 服务启用或启动失败'
    installed=1
    printf '%s\n' '安装完成；尚未开放任何入站端口。'
)

core_update_target() {
    case $1 in
        xray) printf '%s\n' "$CORE" ;;
        geoip.dat|geosite.dat) printf '%s/%s\n' "$ASSETS" "$1" ;;
        *) die '不支持的更新成员' ;;
    esac
}

apply_core_update() {
    local active=$1 member target mode
    shift
    for member in "$@"; do
        target=$(core_update_target "$member") || return
        mode=0644
        if [[ $member == xray ]]; then
            mode=0755
        fi
        atomic_copy "$WORK/$member" "$target" "$mode" || return
    done
    validate_config "$CONFIG" || return
    if [[ $active == true ]]; then
        service restart && service_healthy || return
        if traffic_enabled "$STATE"; then traffic_snapshot >/dev/null || return 1; fi
    fi
}

update_core() {
    local component=$1 version=$2 archive=${3:-} digest=${4:-}
    local active=false suffix backup member target
    local -a members=(geoip.dat geosite.dat)

    require_root
    case $component in
        core) members=(xray "${members[@]}") ;;
        geo) ;;
        *) die '无效的更新组件' ;;
    esac
    lock_manager
    require_managed
    recover_transactions || die '无法恢复中断事务'
    ensure_no_drift
    verify_core_bundle "$version" "$WORK" "$archive" "$digest"

    if service_active; then
        active=true
    fi
    suffix=$(uuid) || die '无法生成备份编号'
    suffix=${suffix//-/}
    backup=$BASE/versions/$suffix
    mkdir -m 0700 -p -- "$BASE/versions" && mkdir -m 0700 -- "$backup" ||
        die '无法创建内核备份目录'
    for member in "${members[@]}"; do
        target=$(core_update_target "$member") || die '无法查找更新成员'
        atomic_copy "$target" "$backup/$member" 0600 || die '无法保存现有内核或数据文件'
    done
    jq -n --arg backup "$suffix" --argjson active "$active" \
        '{backup:$backup, files:$ARGS.positional, active:$active}' --args "${members[@]}" > "$WORK/update.json" ||
        die '无法生成内核更新日志'
    atomic_copy "$WORK/update.json" "$UPDATE_JOURNAL" 0600 || die '无法写入内核更新日志'

    traffic_before_stop
    if ! apply_core_update "$active" "${members[@]}"; then
        recover_transactions || die '更新失败，事务保留，请执行 config recover'
        die '更新失败；已恢复旧文件'
    fi
    rm -f -- "$UPDATE_JOURNAL" || die '无法移除已完成的更新日志'
    sync -- "$BASE" || die '无法同步状态目录'
    printf '更新完成；旧文件：%s\n' "$backup"
}

uninstall_core() {
    local backup
    require_root
    lock_manager
    require_managed
    recover_transactions || die '无法恢复中断事务'
    backup=$(create_backup "$STATE") || die '无法备份现有配置'
    traffic_before_stop
    if traffic_enabled "$STATE" || traffic_owned "${UNIT%/*}/$TRAFFIC_TIMER"; then
        traffic_units off || die '无法停用统计任务'
    fi
    if certificate_owned_unit "${UNIT%/*}/$CERT_RENEW_TIMER"; then
        systemctl disable --now "$CERT_RENEW_TIMER" || die '无法停用证书续期定时器'
    fi
    if [[ -e $UNIT || -L $UNIT ]]; then
        service disable --now || die '无法停用 Xray 服务'
        rm -- "$UNIT" || die '无法移除 systemd 单元'
    fi
    systemctl daemon-reload || die 'systemd 重新加载失败'
    if service_active; then
        service stop || die '无法停止 Xray 服务'
    fi
    rm -f -- "$CORE" || die '无法移除 Xray 内核'
    rm -rf -- "$ASSETS" || die '无法移除 Geo 数据目录'
    printf '%s' "$backup" > "$WORK/uninstalled" || die '无法生成卸载标记'
    atomic_copy "$WORK/uninstalled" "$BASE/uninstalled" 0600 || die '无法写入卸载标记'
    printf '已卸载服务和内核，保留配置及备份：%s\n' "$backup"
}

# JSON definitions shared by the node, user, routing and configuration commands.
IFS= read -r -d '' NODE_JSON_FILTERS <<'JQ' || true
def redact:
  walk(if type == "object" then
    with_entries(
      (.key | ascii_downcase) as $key
      | if ["id","password","pass","privatekey","secretkey","presharedkey","psk","shortids","shortid",
            "secret","key","token","users","authorization"] | index($key)
        then .value = "***" else . end
    ) else . end);
def tag_index($tag):
  map(.tag == $tag) | index(true) // error("不存在：" + $tag);
def node($tag):
  .config.inbounds | .[tag_index($tag)];
# A public key or source CIDR identifies a relay within one exit node.
# Labels never grant access and never enter the Xray configuration.
def relay_label($tag; $id):
  {name:"", remark:""} + (.relay_labels[$tag][$id] // {});
def set_relay_label($tag; $id; $patch):
  if $patch == {} then . else
    (relay_label($tag; $id) + $patch) as $label
    | if $label.name == "" and $label.remark == "" then del(.relay_labels[$tag][$id])
      else .relay_labels[$tag][$id] = $label end
  end;
def prune_relay_labels:
  if .relay_labels == null then . else
    .config as $config
    | .relay_labels |= with_entries(
        .key as $tag
        | [$config.inbounds[] | select(.tag == $tag)
           | if .protocol == "wireguard" then .settings.peers[]?.publicKey
             elif .protocol == "socks" or .protocol == "trojan" then
               $config.routing.rules[]? | select(.inboundTag == [$tag]) | (.sourceIP // .source // [])[]?
             else empty end] as $ids
        | .value |= with_entries(select(.key as $id | ($ids | index($id)) != null))
        | select(.value | length > 0))
    | if .relay_labels == {} then del(.relay_labels) else . end
  end;
def client_listen($ip):
  .listen = $ip
  | del(.streamSettings.sockopt.V6Only, .streamSettings.sockopt.v6Only)
  | if ($ip | contains(":")) then .streamSettings.sockopt.v6only = true
    else del(.streamSettings.sockopt.v6only)
      | if .streamSettings.sockopt == {} then del(.streamSettings.sockopt) else . end
      | if .streamSettings == {} then del(.streamSettings) else . end
    end;
# Older TLS nodes used the advertised DNS name as implicit SNI.
def update_node_host($index; $tag; $host; $client_ip):
  if $host == "" then . else
    (.advertise[$tag] // "") as $old
    | .config.inbounds[$index].streamSettings as $stream
    | if $client_ip != "" and $stream.security == "tls" and ($stream.tlsSettings.serverName // "") == "" and
         ($old | test("^[a-zA-Z0-9.-]*[a-zA-Z][a-zA-Z0-9.-]*$")) and ($host | test(":|^[0-9.]+$"))
      then .config.inbounds[$index].streamSettings.tlsSettings.serverName = $old else . end
    | .advertise[$tag] = $host end;
def relay_outbound:
  .protocol | type == "string" and length > 0 and
    (ascii_downcase | IN("freedom", "direct", "blackhole", "block", "dns", "loopback") | not);
# The actual outbounds survive their creating node. wizard_upstreams only
# records which per-node entries the wizard may replace, including placeholders.
def landing_outbound($state):
  relay_outbound or (.protocol == "blackhole" and
    (.tag as $tag | any($state.wizard_upstreams[]?; . == $tag)));
def forget_upstream($tag):
  if (.wizard_upstreams | type) == "object"
  then .wizard_upstreams |= with_entries(select(.value != $tag)) else . end;
def relay_endpoint:
  (try (if .protocol == "wireguard" then .settings.peers[0].endpoint
        else (.settings.servers[0] // .settings.vnext[0] // .settings)
          | select(.address and .port)
          | if (.address | contains(":")) then "[\(.address)]:\(.port)" else "\(.address):\(.port)" end
        end | strings | select(test("^[a-zA-Z0-9_.:\\[\\]-]+$"))) // "");
def selected_by_balancer($outbound):
  any(.config.routing.balancers[]?; .fallbackTag == $outbound or
    any(.selector[]?; . as $prefix | $outbound | startswith($prefix)));
def without_node($tag):
  if (.inboundTag | type == "array" and index($tag) != null) then
    .inboundTag -= [$tag] | select(.inboundTag | length > 0)
  else . end;
def user_field:
  (if .protocol == "socks" or .protocol == "http" then "accounts" else "clients" end) as $field
  | if (.settings[$field] | type) == "array" then $field
    else error("不支持此协议的结构化用户管理，请使用 JSON 编辑") end;
def user_name: .email // .user;
def user_index($member): map(user_name == $member) | index(true);
def stream_network:
  (.method // .network // "raw" | ascii_downcase)
  | if . == "websocket" then "ws" elif . == "splithttp" then "xhttp" else . end;
def tls_server_name($host):
  (first(.tlsSettings.serverName | strings | select(length > 0)) // $host)
  | ltrimstr("[") | rtrimstr("]");
def tls_alpn($network):
  (.tlsSettings.alpn // [] | if type == "string" then split(",") else . end)
  | if length > 0 then . elif $network == "ws" then ["http/1.1"]
    elif $network == "grpc" then ["h2"] else [] end;
def ws_host($fallback):
  first((.wsSettings.host, (.wsSettings.headers // {} | with_entries(.key |= ascii_downcase) | .host),
         .tlsSettings.serverName)
    | strings | select(length > 0)) // $fallback;
def member_portion($protocol; $member; $credential; $vision):
  if $protocol == "vless" or $protocol == "vmess" then
    {email: $member, id: $credential}
    | if $vision then .flow = "xtls-rprx-vision" else . end
  elif $protocol == "trojan" or $protocol == "shadowsocks" then {email: $member, password: $credential}
  elif $protocol == "socks" or $protocol == "http" then {user: $member, pass: $credential}
  else error("此协议仅支持 JSON 编辑") end;
def advertised_uri($tag; $member; $reality_public; $mihomo):
  . as $state | node($tag) as $node
  | ($node | user_field) as $field
  | ($node.settings[$field] | user_index($member) // error("用户不存在")) as $index
  | $node.settings[$field][$index] as $user
  | if ($state.disabled_nodes | index($tag)) != null or
       (($state.disabled_users[$tag] // []) | index($member)) != null
    then error("节点或用户已禁用") else . end
  | ($state.advertise[$tag] // error("先通过 edit --host 设置对外域名/IP")) as $host
  | if ($host | length) == 0 or ($host | test("[/@?#[:space:][:cntrl:]]"))
    then error("无效主机") else . end
  | (if ($host | contains(":")) and ($host | startswith("[") | not)
     then "[" + $host + "]" else $host end) as $endpoint
  | ($node.port | tostring) as $port
  | $node.protocol as $protocol
  | if $mihomo and $protocol != "vless" then error("--mihomo 仅适用于 VLESS 节点") else . end
  | if $protocol == "vless" or $protocol == "trojan" then
      $node.streamSettings as $stream
      | ($stream | stream_network) as $network
      | ($stream.security // "none" | ascii_downcase) as $security
      | if $security == "tls" then
          {security: "tls", type: (if $network == "raw" then "tcp" else $network end),
           sni: ($stream | tls_server_name($host))}
          | ($stream | tls_alpn($network) | join(",")) as $alpn
          | if $alpn != "" then .alpn = $alpn else . end
        elif $security == "reality" and $protocol == "vless" and ($network | IN("raw", "tcp")) and
             ($stream.realitySettings.mldsa65Seed // "") == "" and $reality_public != "" then
          {security: "reality", type: "tcp", fp: "chrome", pbk: $reality_public,
           sni: ($stream.realitySettings.serverNames[0] // error("REALITY 缺少 SNI")),
           sid: ($stream.realitySettings.shortIds[0] // error("REALITY 缺少 Short ID"))}
        else error("此安全层请手动导出客户端配置") end
      | if $protocol == "vless" then .encryption = "none" else . end
      | if $user.flow then .flow = $user.flow else . end
      | if $network == "ws" then
          .path = ($stream.wsSettings.path // "/")
          | .host = ($stream | ws_host($endpoint))
        elif $network == "xhttp" then
          ($stream.xhttpSettings // $stream.splithttpSettings // {}) as $http
          | .path = ($http.path // "/") | .mode = ($http.mode // "auto")
          | .host = (first(($http.host, $stream.tlsSettings.serverName) | strings | select(length > 0)) // $endpoint)
        elif $network == "grpc" then
          .serviceName = ($stream.grpcSettings.serviceName | if type == "string" and length > 0 then .
                          else error("gRPC 缺少服务名，请使用客户端 JSON") end)
          | .mode = (if $stream.grpcSettings.multiMode then "multi" else "gun" end)
          | if ($stream.grpcSettings.authority // "") != "" then .authority = $stream.grpcSettings.authority else . end
        else . end
      | (to_entries | map((.key | @uri) + "=" + (.value | tostring | @uri)) | join("&")) as $query
      | ($endpoint + ":" + $port | if $mihomo then
          @base64 | sub("=+$"; "")
          | if contains("/") then error("此服务器地址请使用标准分享链接") else . end
        else . end) as $server
      | $protocol + "://" + (($user.id // $user.password // "") | @uri) + "@" +
        $server + "?" + $query + "#" + (($tag + "-" + $member) | @uri)
    elif $protocol == "vmess" then
      $node.streamSettings as $stream
      | ($stream | stream_network) as $network
      | ($host | ltrimstr("[") | rtrimstr("]")) as $address
      | if ($stream.security // "none" | ascii_downcase) != "tls" or
           ($network | IN("raw", "tcp", "ws", "grpc") | not) or
           ($stream.finalmask // {} | length > 0) or
           ($port | test("^[0-9]{1,5}\\z") | not) or ($port | tonumber | . < 1 or . > 65535) or
           ($user.id | type != "string" or (test("^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}\\z") | not)) or
           ($user.alterId // 0 | tostring) != "0"
        then error("此 VMess 配置请手动填写客户端参数") else . end
      | {v: "2", ps: ($tag + "-" + $member), add: $address, port: $port, id: $user.id,
         aid: "0", scy: "auto", net: $network, type: "none", host: "", path: "", tls: "tls",
         sni: ($stream | tls_server_name($address)),
         alpn: ($stream | tls_alpn($network) | join(","))}
      | if $network == "ws" then
          .path = ($stream.wsSettings.path // "/")
          | .host = ($stream | ws_host($endpoint))
        elif $network == "grpc" then
          .path = ($stream.grpcSettings.serviceName | if type == "string" and length > 0 then .
                     else error("gRPC 缺少服务名，请手动填写客户端参数") end)
          | .host = ($stream.grpcSettings.authority // "")
          | .type = (if $stream.grpcSettings.multiMode then "multi" else "gun" end)
        elif (($stream.rawSettings // $stream.tcpSettings).header.type // "none") == "none" then
          .net = "tcp"
        else error("此 VMess TCP 伪装请手动填写客户端参数") end
      | @json | @base64 | "vmess://" + .
    elif $protocol == "shadowsocks" then
      $node.settings.method as $method
      | if (($method == "2022-blake3-aes-128-gcm" or $method == "2022-blake3-aes-256-gcm") and
            ($node.streamSettings | stream_network | IN("raw", "tcp")) and
            ($node.streamSettings.security // "none") == "none" and $user.address == null)
        then "ss://" + ($method | @uri) + ":" + (($node.settings.password + ":" + $user.password) | @uri) +
          "@" + $endpoint + ":" + $port + "#" + (($tag + "-" + $member) | @uri)
        else error("此 Shadowsocks 配置请手动导出客户端配置") end
    elif $protocol == "socks" or $protocol == "http" then
      (if $protocol == "http" then "http"
       elif ($node.streamSettings.security // "none") == "none" then "socks5"
       elif $node.streamSettings.security == "tls" and
            ($node.streamSettings | stream_network | IN("raw", "tcp")) then "socks5tls"
       else error("此 SOCKS 传输请手动导出客户端配置") end) + "://" +
      ($user.user | @uri) + ":" + ($user.pass | @uri) + "@" + $endpoint + ":" + $port
    else error("此协议未提供标准 URL 导出，请使用客户端 JSON") end;
JQ

node_jq() {
    local filter=$1
    shift
    jq -e "$CLIENT_FILTERS$NODE_JSON_FILTERS
$filter" "$@"
}

node_mutate() {
    local original=$1 filter=$2
    shift 2
    node_jq "$filter"$'\n| prune_relay_labels' "$@" "$original"
}

node_client_listen() {
    # Classify an imported replacement using the node's role and routing ACLs.
    # A native Unix socket has no IP family.
    node_jq "$ACCOUNT_FILTERS"'
        . as $s | if $replacement[0] != null then $replacement[0] | .tag = $tag else node($tag) end
        | if client_entry($s) then
            (.listen // "0.0.0.0")
            | if $override != "" then $override
              elif startswith("/") or startswith("@") then ""
              elif . == "" then "0.0.0.0"
              elif test("[[:cntrl:]]") then error("无效监听 IP") else . end
          else "" end
    ' -r --arg tag "$1" --slurpfile replacement "${2:-/dev/null}" --arg override "${3:-}" "$STATE"
}

# Each command declares its value options and switches. Operands and options are
# local variables in the caller so no parser state survives across commands.
parse_options() {
    local value_options=$1 switches=$2 option value argument
    shift 2
    while (($#)); do
        argument=$1
        shift
        case $argument in
            --)
                operands+=("$@")
                break
                ;;
            --*)
                option=${argument%%=*}
                case " $value_options " in
                    *" $option "*)
                        if [[ $argument == *=* ]]; then
                            value=${argument#*=}
                        else
                            (($#)) && [[ $1 != --* ]] || die "缺少参数：$option"
                            value=$1
                            shift
                        fi
                        if [[ $option == --source ]]; then
                            [[ -n ${value//[[:space:]]/} ]] || die '线路机来源不能为空'
                            value=${options[$option]:+"${options[$option]} "}$value
                        fi
                        options[$option]=$value
                        continue
                        ;;
                esac
                case " $switches " in
                    *" $argument "*) options[$argument]=true ;;
                    *) die "无效参数：$argument" ;;
                esac
                ;;
            *)
                operands+=("$argument")
                ;;
        esac
    done
}

node_generate_credential() {
    local protocol=$1 destination=$2 method=${3:-} bytes
    case $protocol in
        vless|vmess) uuid > "$destination" ;;
        socks|http|trojan) random_password > "$destination" ;;
        shadowsocks)
            case "$method" in
                2022-blake3-aes-128-gcm) bytes=16 ;;
                2022-blake3-aes-256-gcm) bytes=32 ;;
                *) die '此 Shadowsocks 加密方式仅支持 JSON 编辑' ;;
            esac
            need openssl
            openssl rand -base64 "$bytes" > "$destination"
            ;;
        *) die '此协议仅支持 JSON 编辑' ;;
    esac
}

node_add() {
    node_configure add legacy "$@"
}

initial_configuration() {
    engine_json_equal <(jq 'del(.members,.bindings,.traffic,.account_ids,.billing_day)' "$STATE") <(initial_state)
}

initialize_role() {
    local role=${1:-}
    case "$role" in
        standalone|relay|exit) ;;
        *) show_help init; usage_error '请选择初始化模式 standalone、relay 或 exit' ;;
    esac
    shift
    initial_configuration ||
        die '初始化模板仅适用于初始配置；请用节点、出站和路由命令管理已有配置'
    node_configure "$role" legacy "$@"
}

configure_role() {
    local role=${1:-}
    case "$role" in
        standalone|relay|exit) ;;
        *) usage_error '请指定配置向导角色 standalone、relay 或 exit' ;;
    esac
    shift
    lock_manager
    node_configure "$role" wizard "$@"
}

private_network_prefix() {
    case "$1" in
        10.*) printf '8\n' ;;
        172.1[6-9].*|172.2[0-9].*|172.3[01].*) printf '12\n' ;;
        192.168.*) printf '16\n' ;;
        [Ff][CcDd][[:xdigit:]][[:xdigit:]]:*) printf '7\n' ;;
        *) return 1 ;;
    esac
}

exit_allowed_source() {
    local listen=$1 source=$2 protocol=$3 network family cidr minimum
    require_ip "$listen"
    [[ $listen != *%* ]] || die '落地机监听地址不能使用 IPv6 作用域'
    network=$(normalize_cidr "$source") || die '无效的线路机来源 IP 或 CIDR'
    family=${network%% *}
    cidr=${network#* }
    [[ ( $family == ip && $listen != *:* ) || ( $family == ip6 && $listen == *:* ) ]] ||
        die '来源和监听地址须使用相同 IP 版本'
    if [[ $protocol == socks ]]; then
        private_network_prefix "$listen" >/dev/null ||
            die '落地机须监听加密隧道上的私网 IPv4 或 IPv6 ULA 地址'
        minimum=$(private_network_prefix "${cidr%/*}") || die '来源须为私网 IPv4 或 IPv6 ULA 地址段'
        (( ${cidr##*/} >= minimum )) || die '来源 CIDR 超出私网地址段'
    else
        (( ${cidr##*/} > 0 )) || die 'TLS 落地机须限制线路机来源，不能允许所有地址'
    fi
    printf '%s\n' "$cidr"
}

# Validate the entire list before changing an ACL. Keep one canonical key per
# source so that removing an IP cannot leave it covered by another entry.
exit_allowed_sources() {
    local listen=$1 input=$2 protocol=$3 item cidr other prefix network
    local -a items=() sources=()
    input=${input//，/,}
    [[ $input != *[[:cntrl:]]* && ! $input =~ (^|,)[[:space:]]*(,|$) ]] ||
        die '请用空格或逗号分隔完整的线路机来源 IP 或 CIDR'
    IFS=' ,' read -r -a items <<< "$input"
    (( ${#items[@]} )) || die '请至少填写一个线路机来源'
    for item in "${items[@]}"; do
        cidr=$(exit_allowed_source "$listen" "$item" "$protocol") || return 1
        for other in "${sources[@]}"; do
            prefix=${other##*/}
            if (( prefix == ${cidr##*/} )); then
                [[ $cidr != "$other" ]] || die "线路机来源重复：$cidr"
            elif (( prefix < ${cidr##*/} )); then
                network=$(normalize_cidr "${cidr%/*}/$prefix") || return 1
                [[ ${network#* } != "$other" ]] || die "线路机来源重叠：$cidr 和 $other"
            else
                network=$(normalize_cidr "${other%/*}/${cidr##*/}") || return 1
                [[ ${network#* } != "$cidr" ]] || die "线路机来源重叠：$cidr 和 $other"
            fi
        done
        sources+=("$cidr")
    done
    local IFS=' '
    printf '%s\n' "${sources[*]}"
}

exit_tcp_settings() {
    local inbound
    inbound=$(node_jq 'node($tag) | [.listen // "0.0.0.0", .protocol, .streamSettings.security // "none"] | @tsv' \
        -r --arg tag "$1" "$STATE") || return 1
    IFS=$'\t' read -r listen protocol security <<< "$inbound"
    case "$protocol/$security" in
        trojan/tls|socks/none) ;;
        socks/tls) protocol=socks-tls ;;
        *) die '来源限制向导适用于 Trojan + TLS、SOCKS5 + TLS 或加密隧道中的 SOCKS5 落地机' ;;
    esac
}

wireguard_public_key_valid() {
    [[ $1 =~ ^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$ && ! $1 =~ ^A{43}$ ]]
}

wireguard_normalize_public_key() {
    local key=$1
    if [[ $key =~ ^[A-Za-z0-9+/]{43}=?$ ]]; then
        key=${key%=}
        key=${key//+/-}
        key=${key//\//_}
    fi
    wireguard_public_key_valid "$key" || return 1
    printf '%s\n' "$key"
}

wireguard_host_valid() {
    local host=$1 groups
    if ipv4_valid "$host"; then
        [[ $host != 0.0.0.0 ]]
    elif [[ $host == *:* ]]; then
        groups=$(ipv6_groups "$host") || return 1
        [[ $groups == *[1-9A-Fa-f]* ]]
    else
        deployment_domain_valid "$host"
    fi
}

wireguard_link_host_valid() {
    local host=$1
    if [[ $host == \[*\] ]]; then
        [[ $host == *:* ]] || return 1
        host=${host#\[}
        host=${host%\]}
    fi
    wireguard_host_valid "$host"
}

wireguard_egress_ip() {
    local host=$1
    if [[ $host == \[*\] ]]; then host=${host:1:-1}; fi
    if ipv4_valid "$host" || [[ $host == *:* ]]; then
        wireguard_host_valid "$host" || die '无效的 WireGuard 出口 IP'
        printf '%s\n' "$host"
    fi
}

wireguard_egress_hint() {
    local host=${1%:*}
    if [[ $host == \[*\] ]]; then
        printf '仅 IPv6，落地出口绑定 %s' "${host:1:-1}"
    elif ipv4_valid "$host"; then
        printf '仅 IPv4，落地出口绑定 %s' "$host"
    else
        printf '仅 IPv4，域名须有 A 记录，落地机自动选择源 IPv4'
    fi
}

wireguard_parse_link() {
    local link=$1 exit_key relay_key host port slot
    local pattern='^wireguard://([A-Za-z0-9_-]{43})@(\[[A-Fa-f0-9:.]+\]|[A-Za-z0-9.-]+):([0-9]{1,5})\?peer=([A-Za-z0-9_-]{43})(&slot=([1-9][0-9]{0,2}))?$'
    [[ $link =~ $pattern ]] || return 1
    exit_key=${BASH_REMATCH[1]}
    host=${BASH_REMATCH[2]}
    port=${BASH_REMATCH[3]}
    relay_key=${BASH_REMATCH[4]}
    slot=${BASH_REMATCH[6]:-2}
    [[ $exit_key != "$relay_key" ]] && wireguard_public_key_valid "$exit_key" &&
        wireguard_public_key_valid "$relay_key" && (( 10#$port >= 1 && 10#$port <= 65535 && slot >= 2 && slot <= 254 )) || return 1
    wireguard_link_host_valid "$host" || return 1
    wireguard_exit_key=$exit_key
    wireguard_relay_key=$relay_key
    wireguard_endpoint="$host:$((10#$port))"
    wireguard_slot=$slot
}

wireguard_parse_invite() {
    local link=$1 exit_key host port slot
    local pattern='^wireguard://([A-Za-z0-9_-]{43})@(\[[A-Fa-f0-9:.]+\]|[A-Za-z0-9.-]+):([0-9]{1,5})\?invite=([1-9][0-9]{0,2})$'
    [[ $link =~ $pattern ]] || return 1
    exit_key=${BASH_REMATCH[1]}
    host=${BASH_REMATCH[2]}
    port=${BASH_REMATCH[3]}
    slot=${BASH_REMATCH[4]}
    wireguard_public_key_valid "$exit_key" && wireguard_link_host_valid "$host" &&
        (( 10#$port >= 1 && 10#$port <= 65535 && slot >= 2 && slot <= 254 )) || return 1
    wireguard_exit_key=$exit_key
    wireguard_endpoint="$host:$((10#$port))"
    wireguard_slot=$slot
}

wireguard_parse_identity() {
    [[ $1 =~ ^wireguard://([A-Za-z0-9_-]{43})\?role=relay$ ]] || return 1
    wireguard_normalize_public_key "${BASH_REMATCH[1]}"
}

# Accept one copied value. Never extract a key from a partial link or shell command.
wireguard_parse_peer_input() {
    local input=$1 allow_key=${2:-yes}
    local guide='请在线路机选 1 → 10，复制以 wireguard:// 开头且含 ?peer= 的完整回传链接。'
    wireguard_exit_key= wireguard_relay_key= wireguard_endpoint= wireguard_slot=0
    input=${input#$'\e[200~'}
    input=${input%$'\e[201~'}
    input=${input#$'\xef\xbb\xbf'}
    input=${input//$'\xe3\x80\x80'/ }
    input=${input//$'\xc2\xa0'/ }
    input=${input#"${input%%[![:space:]]*}"}
    input=${input%"${input##*[![:space:]]}"}
    case $input in
        \'*\'|\"*\"|\`*\`) input=${input:1:-1} ;;
    esac
    if [[ ${input,,} == xrayctl-check://* ]]; then
        print_error "这是联通验证凭据，仅用于落地机「测试实际联通」。登记对端或更新出口时，$guide"
        return 1
    fi
    if [[ ${input,,} == wireguard://* ]]; then input=wireguard://${input#*://}; fi
    if wireguard_parse_link "$input"; then return 0; fi
    if [[ $allow_key == yes ]]; then
        if wireguard_relay_key=$(wireguard_parse_identity "$input") ||
           wireguard_relay_key=$(wireguard_normalize_public_key "$input"); then return 0; fi
    fi
    case "$input" in
        wireguard-system://*) print_error "这是系统 WireGuard 链接。$guide" ;;
        wireguard://*\?invite=*) print_error "这是落地机的待配对链接，请先在线路机导入。$guide" ;;
        wireguard://*\?role=relay) print_error "未绑定链接不含落地地址。$guide" ;;
        *wireguard://*|*\?peer=*) print_error "回传链接格式不完整或混入了其他文字。$guide" ;;
        *) print_error "无法识别输入。$guide" ;;
    esac
    return 1
}

x25519_encode_key() {
    tail -c 32 | base64 | tr '/+' '_-' | tr -d '=\n'
}

x25519_public_key() {
    # Wrap the raw X25519 key for OpenSSL using the RFC 8410 PKCS#8 header.
    {
        printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'
        { cat; printf '='; } | tr '_-' '/+' | base64 -d
    } | openssl pkey -inform DER -pubout -outform DER | x25519_encode_key
}

wireguard_relay_public() {
    local key_file=$1 owner_mode spki public
    owner_mode=$(stat -c '%u:%a' -- "$key_file") || return 1
    [[ -f $key_file && ! -L $key_file && ( $owner_mode == 0:600 || $owner_mode == 0:400 ) ]] || return 1
    spki=$(openssl pkey -in "$key_file" -passin pass: -pubout -outform DER | base64 -w 0) || return 1
    # This is the DER SubjectPublicKeyInfo header for X25519, in base64.
    [[ $spki == MCowBQYDK2VuAyEA*= ]] || return 1
    public=$(printf '%s' "${spki#MCowBQYDK2VuAyEA}" | tr '/+' '_-' | tr -d '=') || return 1
    wireguard_public_key_valid "$public" || return 1
    printf '%s\n' "$public"
}

wireguard_key() {
    local key_file="$BASE/wireguard-relay.pem"
    if ! command -v openssl >/dev/null; then
        install_dependency_packages openssl >&2 || return 1
        need openssl
    fi
    if [[ ! -e $key_file && ! -L $key_file ]]; then
        openssl genpkey -algorithm X25519 -out "$WORK/wireguard-relay.pem" &&
            atomic_copy "$WORK/wireguard-relay.pem" "$key_file" 0600 ||
            die '无法生成或保存线路机 WireGuard 私钥'
    fi
    wireguard_relay_public "$key_file" || die '无法读取线路机 WireGuard 密钥，请检查密钥文件及权限'
}

IFS= read -r -d '' WIREGUARD_INBOUND_FILTERS <<'JQ' || true
def wg_key:
  type == "string" and test("^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]\\z") and (test("^A{43}\\z") | not);
def wg_addresses($slot):
  "0123456789abcdef" as $hex
  | ($slot / 16 | floor) as $hi | ($slot % 16) as $lo
  | ((if $hi == 0 then "" else $hex[$hi:$hi + 1] end) + $hex[$lo:$lo + 1]) as $suffix
  | ["10.66.66.\($slot)/32", "fd64:0:0:66::\($suffix)/128"];
def wg_slot:
  .allowedIPs[0] | capture("^10\\.66\\.66\\.(?<slot>[1-9][0-9]{0,2})/32\\z").slot | tonumber;
def wg_inbound_valid:
  # Materialize the result so jq 1.6 does not catch errors in subsequent filters.
  [try (
    .protocol == "wireguard" and keys == ["listen", "port", "protocol", "settings", "tag"] and
    (.settings | keys == ["address", "peers", "secretKey"] and (.secretKey | wg_key) and
      .address == ["10.66.66.1", "fd64:0:0:66::1"] and
      (.peers | type == "array" and
        all(.[]; keys == ["allowedIPs", "publicKey"] and (.publicKey | wg_key) and
          ((wg_slot // 0) as $slot | $slot >= 2 and $slot <= 254 and .allowedIPs == wg_addresses($slot))) and
        (map(.publicKey) | length == (unique | length)) and
        (map(wg_slot) | length == (unique | length))))
  ) catch false] == [true];
JQ

IFS= read -r -d '' WIREGUARD_JSON_FILTERS <<'JQ' || true
# The userspace WireGuard resolver selects A/AAAA queries from its local tunnel addresses.
def wg_client_network($slot; $mode):
  (if $mode == "ipv4" then [0] elif $mode == "ipv6" then [1] else [0,1] end) as $families
  | {address: (wg_addresses($slot) | [.[$families[]] | split("/")[0]]),
     allowedIPs: (["0.0.0.0/0", "::/0"] | [.[$families[]]])};
def wg_client_slot:
  if startswith("fd64:0:0:66::") then
    capture("^fd64:0:0:66::(?<hex>[0-9a-f]{1,2})\\z").hex
    | reduce (split("")[]) as $digit (0; . * 16 + ("0123456789abcdef" | index($digit)))
  else {allowedIPs: [(. + "/32")]} | wg_slot end;
def wg_endpoint_mode: if startswith("[") then "ipv6" else "ipv4" end;
def wg_domain: test("^[A-Za-z0-9.-]*[A-Za-z][A-Za-z0-9.-]*:[0-9]+$");
def wg_relay_info:
  if .protocol != "wireguard" or (.settings.address | type) != "array"
    then error("请选择 xrayctl 原生 WireGuard 出站") else . end
  | .settings as $s
  | (($s.address[0] | strings | wg_client_slot) // 0) as $slot
  | (if ($s.address | length) == 2 then "dual"
     elif ($s.address[0] | contains(":")) then "ipv6" else "ipv4" end) as $mode
  | if $s.noKernelTun == true and
       $slot >= 2 and $slot <= 254 and ($s.secretKey | wg_key) and
       ($s.peers | type == "array" and length == 1) and ($s.peers[0].publicKey | wg_key) and
       ($s.peers[0].endpoint | type) == "string" and
       {address: $s.address, allowedIPs: $s.peers[0].allowedIPs} == wg_client_network($slot; $mode)
    then {slot: $slot, mode: $mode} else error("当前上游不符合 xrayctl WireGuard 线路配置") end;
def wg_ipv4_socket: {sockopt: {domainStrategy: "ForceIPv4"}};
# Limit Xray's built-in remote DNS list to reachable servers on IPv6-only tunnels.
def wg_ipv6_dns: ["2606:4700:4700::1111","2606:4700:4700::1001"];
def wg_mode_info:
  wg_relay_info as $info
  | .settings.peers[0].endpoint as $endpoint
  | if has("targetStrategy") or (.settings | has("domainStrategy")) or
       (has("streamSettings") and ($info.mode != "ipv4" or ($endpoint | wg_domain | not) or .streamSettings != wg_ipv4_socket)) or
       (if ($endpoint | startswith("[")) then
          (.settings | has("remoteDNS")) and ($info.mode != "ipv6" or .settings.remoteDNS != wg_ipv6_dns)
        else ((.settings.remoteDNS // []) | length > 0 and all(.[]; contains(":"))) end)
    then error("此出站有自定义解析或传输设置，请通过出站 JSON 调整")
    else $info + {default: ($endpoint | wg_endpoint_mode)} end;
def wg_set_network($slot; $mode):
  wg_client_network($slot; $mode) as $net
  | .settings.address = $net.address | .settings.peers[0].allowedIPs = $net.allowedIPs
  | .settings.peers[0].endpoint as $endpoint
  | if $mode == "ipv4" and ($endpoint | wg_domain) then .streamSettings = wg_ipv4_socket
    else del(.streamSettings) end
  | if $mode == "ipv6" then .settings.remoteDNS = wg_ipv6_dns
    elif ($endpoint | startswith("[")) then del(.settings.remoteDNS) else . end;
def wg_next_slot:
  map(wg_slot) as $taken
  | first(range(2; 255) as $candidate | select(($taken | index($candidate)) == null) | $candidate)
    // error("WireGuard 对端地址已用完");
def wg_managed_node($tag):
  node($tag) | if wg_inbound_valid then . else error("此入站须由 WireGuard 落地模板创建或与模板一致") end;
def wg_peers($tag):
  . as $s | wg_managed_node($tag).settings.peers
  | map(.publicKey as $key | . + {slot: wg_slot, sendThrough: $s.wireguard_egress[$tag][$key]}
        + ($s | relay_label($tag; $key))) | sort_by(.slot);
JQ
WIREGUARD_JSON_FILTERS="$WIREGUARD_INBOUND_FILTERS
$WIREGUARD_JSON_FILTERS"

wireguard_jq() {
    local filter=$1
    shift
    node_jq "$WIREGUARD_JSON_FILTERS
$filter" "$@"
}

wireguard_write_inbound() {
    local listen=$1 port=$2 relay_public=${3-} exit_public
    require_ip "$listen"
    [[ $listen != *%* ]] || die 'WireGuard 监听地址不能使用 IPv6 作用域'
    if [[ -n $relay_public ]]; then
        relay_public=$(wireguard_normalize_public_key "$relay_public") || die '无效的对端 WireGuard 公钥'
    fi
    need openssl
    openssl genpkey -algorithm X25519 -outform DER | x25519_encode_key > "$WORK/wireguard-private" ||
        die '无法生成落地机 WireGuard 密钥'
    if [[ -n $relay_public ]]; then
        exit_public=$(x25519_public_key < "$WORK/wireguard-private") || die '无法生成落地机 WireGuard 公钥'
        [[ $exit_public != "$relay_public" ]] || die '不能将落地机的 WireGuard 公钥用作对端公钥'
    fi
    wireguard_jq '
        {protocol: "wireguard", listen: $listen, port: $port, settings: {
          secretKey: $secret, address: ["10.66.66.1", "fd64:0:0:66::1"],
          peers: (if $peer == "" then [] else [{publicKey: $peer, allowedIPs: wg_addresses(2)}] end)
        }}
    ' -n --arg listen "$listen" --argjson port "$((10#$port))" --arg peer "$relay_public" \
        --rawfile secret "$WORK/wireguard-private"
}

wireguard_require_relay_key() {
    local key_file="$BASE/wireguard-relay.pem" public
    [[ -e $key_file || -L $key_file ]] || die '请先在线路机执行 wireguard key 生成配对密钥'
    need openssl
    public=$(wireguard_relay_public "$key_file") || die '无法读取线路机 WireGuard 密钥，请检查密钥文件及权限'
    [[ $public == "$1" ]] || die '此链接与本机 WireGuard 公钥不匹配，请在落地机核对线路机公钥'
}

wireguard_write_upstream() {
    local file=$1 link=
    local wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot
    [[ -f $file && ! -L $file ]] || die 'WireGuard 连接链接须保存为普通文件'
    if IFS= read -r -d '' -n 513 link < "$file"; then
        die '无效的 WireGuard 上游链接文件'
    fi
    link=${link%$'\n'}
    if wireguard_parse_link "$link"; then
        wireguard_require_relay_key "$wireguard_relay_key"
    elif wireguard_parse_invite "$link"; then
        wireguard_relay_key=$(wireguard_key) || return 1
        [[ $wireguard_exit_key != "$wireguard_relay_key" ]] || die '线路机公钥不能与落地机公钥相同'
    else
        die '无效的 WireGuard 上游链接'
    fi
    openssl pkey -in "$BASE/wireguard-relay.pem" -passin pass: -outform DER | x25519_encode_key > "$WORK/wireguard-private" ||
        die '无法读取线路机 WireGuard 私钥'
    wireguard_jq '
        {protocol: "wireguard", settings: {
          secretKey: $secret, noKernelTun: true, peers: [{publicKey: $peer, endpoint: $endpoint}]
        }} | wg_set_network($slot; ($endpoint | wg_endpoint_mode))
    ' -n --arg endpoint "$wireguard_endpoint" --arg peer "$wireguard_exit_key" \
        --argjson slot "$wireguard_slot" --rawfile secret "$WORK/wireguard-private"
}

wireguard_server_public() {
    local tag=$1 secret public
    need openssl
    secret=$(wireguard_jq 'wg_managed_node($tag).settings.secretKey' -r --arg tag "$tag" "$STATE") || return 1
    public=$(printf '%s' "$secret" | x25519_public_key) || return 1
    wireguard_public_key_valid "$public" || return 1
    if node_jq 'node($tag).settings.peers | any(.[]; .publicKey == $server)' \
        --arg tag "$tag" --arg server "$public" "$STATE" >/dev/null; then
        die '落地机公钥不能同时用作 WireGuard 对端公钥'
    fi
    printf '%s\n' "$public"
}

wireguard_export_peer() {
    local tag=$1 host=$2 requested_peer=${3-} entry port
    require_tag "$tag"
    wireguard_host_valid "$host" || die '请提供有效的落地机域名或 IP'
    if [[ -n $requested_peer ]]; then
        requested_peer=$(wireguard_normalize_public_key "$requested_peer") || die '无效的 WireGuard 对端公钥'
    fi
    entry=$(wireguard_jq '
        if (.disabled_nodes | index($tag)) != null then error("WireGuard 落地入站已停用") else . end
        | wg_managed_node($tag) as $inbound
        | $inbound.settings.peers
        | if $peer != "" then first(.[] | select(.publicKey == $peer)) // error("找不到此 WireGuard 对端")
          elif length == 0 then error("请先添加 WireGuard 对端")
          elif length == 1 then .[0]
          else error("存在多个 WireGuard 对端，请指定对端公钥") end
        | [$inbound.port, .publicKey, wg_slot] | @tsv
    ' -r --arg tag "$tag" --arg peer "$requested_peer" "$STATE") || return 1
    IFS=$'\t' read -r port wireguard_relay_key wireguard_slot <<<"$entry"
    require_port "$port"
    wireguard_exit_key=$(wireguard_server_public "$tag") || die '无法导出落地机 WireGuard 公钥'
    if [[ $host == *:* ]]; then host="[$host]"; fi
    wireguard_endpoint="$host:$((10#$port))"
}

wireguard_bound_link() {
    local exit_key=$1 endpoint=$2 relay_key=$3 slot=$4 suffix=
    if (( slot != 2 )); then suffix="&slot=$slot"; fi
    printf 'wireguard://%s@%s?peer=%s%s\n' "$exit_key" "$endpoint" "$relay_key" "$suffix"
}

wireguard_export_link() {
    local wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot
    wireguard_export_peer "$@" || return 1
    wireguard_bound_link "$wireguard_exit_key" "$wireguard_endpoint" "$wireguard_relay_key" "$wireguard_slot"
}

wireguard_export_invite() {
    local tag=$1 host=${2-} entry port slot saved_host exit_key
    require_tag "$tag"
    entry=$(wireguard_jq '
        if (.disabled_nodes | index($tag)) != null then error("WireGuard 落地入站已停用") else . end
        | (.advertise[$tag] // "") as $host
        | wg_managed_node($tag)
        | [.port, (.settings.peers | wg_next_slot), $host] | @tsv
    ' -r --arg tag "$tag" "$STATE") || return 1
    IFS=$'\t' read -r port slot saved_host <<<"$entry"
    host=${host:-$saved_host}
    wireguard_host_valid "$host" || die '请提供线路机可访问的落地机域名或 IP'
    require_port "$port"
    exit_key=$(wireguard_server_public "$tag") || die '无法导出落地机 WireGuard 公钥'
    if [[ $host == *:* ]]; then host="[$host]"; fi
    printf 'wireguard://%s@%s:%d?invite=%d\n' "$exit_key" "$host" "$((10#$port))" "$slot"
}

wireguard_export_reply() {
    local relay_key entry slot exit_key endpoint secret upstream_key link outbound_tag=${1-}
    local wireguard_exit_key wireguard_endpoint wireguard_relay_key wireguard_slot
    if (( $# == 0 )); then
        relay_key=$(wireguard_key) || return 1
        printf 'wireguard://%s?role=relay\n' "$relay_key"
        return
    fi
    (( $# == 1 )) || usage_error '用法：wireguard relay-link [OUTBOUND]'
    require_tag "$outbound_tag"
    entry=$(wireguard_jq '
        .config.outbounds | .[tag_index($tag)] | wg_relay_info as $info
        | .settings | [$info.slot, .peers[0].publicKey, .peers[0].endpoint, .secretKey] | @tsv
    ' -r --arg tag "$outbound_tag" "$STATE") || return 1
    IFS=$'\t' read -r slot exit_key endpoint secret <<<"$entry"
    need openssl
    upstream_key=$(printf '%s' "$secret" | x25519_public_key) || die '无法读取 WireGuard 上游公钥'
    wireguard_require_relay_key "$upstream_key"
    link=$(wireguard_bound_link "$exit_key" "$endpoint" "$upstream_key" "$slot") || return 1
    wireguard_parse_link "$link" || die '无效的 WireGuard 上游地址或公钥'
    printf '%s\n' "$link"
}

wireguard_show_reply() {
    local reply
    if reply=$(wireguard_export_reply "$1"); then
        printf '请在落地机登记此回传链接以同步出口 IP。\n%s\n' "$reply"
    else
        print_error '上游已保存，可从配置向导重新导出线路机回传链接'
    fi
}

wireguard_set_mode() {
    local tag=$1 mode=$2 label
    require_tag "$tag"
    case $mode in
        ipv4) label='仅 IPv4' ;;
        ipv6) label='仅 IPv6' ;;
        dual) label='IPv4 和 IPv6 双栈' ;;
        *) usage_error '用法：wireguard mode OUTBOUND {ipv4|ipv6|dual}' ;;
    esac
    change_state node_mutate "$WIREGUARD_JSON_FILTERS"'
        (.config.outbounds | tag_index($tag)) as $index
        | .config.outbounds[$index] as $out
        | ($out | wg_mode_info) as $info
        | if $mode == "ipv4" and $info.default == "ipv6"
          then error("落地地址为 IPv6，请先导入使用 IPv4 地址的已配对链接")
          elif $mode == "ipv6" and $info.default != "ipv6"
          then error("请先导入使用 IPv6 地址的已配对链接")
          else .config.outbounds[$index] = ($out | wg_set_network($info.slot; $mode))
          end
    ' --arg tag "$tag" --arg mode "$mode" || return 1
    printf 'WireGuard 出站 %s 当前为%s。请重新测试实际联通。\n' "$tag" "$label"
}

wireguard_export_profile() {
    local wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot public
    wireguard_export_peer "$@" || return 1
    public=${wireguard_exit_key//-/+}
    public=${public//_/\/}
    printf '[Interface]\nPrivateKey = <在客户端填入对应私钥>\nAddress = 10.66.66.%d/32, fd64:0:0:66::%x/128\nDNS = 1.1.1.1, 1.0.0.1\n' \
        "$wireguard_slot" "$wireguard_slot"
    printf '\n[Peer]\nPublicKey = %s=\nEndpoint = %s\nAllowedIPs = 0.0.0.0/0, ::/0\nPersistentKeepalive = 25\n' \
        "$public" "$wireguard_endpoint"
}

relay_label_options() {
    local -a operands=()
    local -A options=()
    parse_options '--name --remark' '' "$@"
    (( ${#operands[@]} == 0 )) || usage_error '线路机名称和备注请用 --name 名称、--remark 备注'
    [[ ! ${options[--name]-}${options[--remark]-} =~ [[:cntrl:]] ]] || die '线路机名称和备注不能包含控制字符'
    jq -cn --arg name "${options[--name]-}" --arg remark "${options[--remark]-}" \
        --arg has_name "${options[--name]+yes}" --arg has_remark "${options[--remark]+yes}" '
        {} | if $has_name == "yes" then .name = $name else . end
           | if $has_remark == "yes" then .remark = $remark else . end'
}

wireguard_peer_command() {
    local operation=${1-} tag peer server requested_slot=0 wireguard_exit_key= wireguard_relay_key wireguard_endpoint= wireguard_slot host= egress=
    local label='{}'
    case "$operation" in
        list)
            (( $# == 2 )) || usage_error '用法：wireguard peer list TAG'
            require_tag "$2"
            wireguard_jq 'wg_peers($tag)' --arg tag "$2" "$STATE"
            return
            ;;
        add)
            (( $# >= 3 )) || usage_error '用法：wireguard peer add TAG KEY|LINK [--name 名称] [--remark 备注]'
            if (( $# > 3 )); then label=$(relay_label_options "${@:4}") || return 1; fi
            ;;
        remove)
            (( $# == 4 )) && [[ $2 == --yes || $4 == --yes ]] ||
                usage_error '用法：wireguard peer remove TAG KEY --yes'
            if [[ $2 == --yes ]]; then shift; fi
            ;;
        *) usage_error '用法：wireguard peer {list|add|remove} TAG [KEY|LINK] [--yes]' ;;
    esac
    tag=$2
    require_tag "$tag"
    if [[ $operation == add ]]; then
        wireguard_parse_peer_input "$3" || return 1
        peer=$wireguard_relay_key
        requested_slot=$wireguard_slot
        host=${wireguard_endpoint%:*}
    else
        peer=$(wireguard_normalize_public_key "$3") || die '无效的 WireGuard 对端公钥'
    fi
    server=$(wireguard_server_public "$tag") || die '无法读取 WireGuard 落地入站'
    [[ -z $wireguard_exit_key || $wireguard_exit_key == "$server" ]] || die '此配对链接属于其他 WireGuard 落地节点'
    [[ $server != "$peer" ]] || die '不能将落地机的 WireGuard 公钥用作对端公钥'
    if [[ $operation == add ]]; then
        if [[ -z $host ]]; then host=$(jq -r --arg tag "$tag" '.advertise[$tag] // ""' "$STATE") || return 1; fi
        egress=$(wireguard_egress_ip "$host") || return 1
    fi
    change_state node_mutate "$WIREGUARD_JSON_FILTERS"'
        (.config.inbounds | tag_index($tag)) as $index
        # jq 1.6 mis-evaluates this validation inside an update assignment.
        | if (.config.inbounds[$index] | wg_inbound_valid | not) then error("此入站须由 WireGuard 落地模板创建或与模板一致")
          elif $requested != 0 and (.config.inbounds[$index].port | tostring) != $port
          then error("此回传链接的 UDP 端口与落地节点不一致，请重新导出配对链接") else . end
        | .config.inbounds[$index].settings.peers |= (
            (first(.[] | select(.publicKey == $peer)) // null) as $existing
            | if $operation == "remove" then
                if $existing != null then map(select(.publicKey != $peer)) else error("找不到此 WireGuard 对端") end
              elif $existing != null then
                if $requested == 0 then error("此 WireGuard 对端已存在。更新出口请在线路机选 1 → 10 导出回传链接，再到落地机登记")
                elif ($existing | wg_slot) == $requested then .
                else error("此 WireGuard 对端已使用其他隧道地址") end
              else
                (if $requested == 0 then wg_next_slot
                 elif any(.[]; wg_slot == $requested) then error("此隧道地址已被其他对端使用，请重新导出邀请")
                 else $requested end) as $slot
                | . + [{publicKey: $peer, allowedIPs: wg_addresses($slot)}]
              end
        )
        | set_relay_label($tag; $peer; $label)
        | if $egress != "" then .wireguard_egress[$tag][$peer] = $egress
          else del(.wireguard_egress[$tag][$peer])
            | if (.wireguard_egress[$tag] | length) == 0 then del(.wireguard_egress[$tag]) else . end
            | if (.wireguard_egress | length) == 0 then del(.wireguard_egress) else . end
          end
    ' --arg tag "$tag" --arg peer "$peer" --arg operation "$operation" --argjson requested "$requested_slot" \
        --argjson label "$label" --arg egress "$egress" --arg port "${wireguard_endpoint##*:}" || return 1
    if [[ -n $egress ]]; then printf '已将该线路机的出口 IP 配置为 %s。此地址须能在落地机本地绑定。\n' "$egress"
    elif [[ $operation == add && -n $host ]]; then printf '%s\n' '域名链接默认使用 IPv4 出网，由落地机选择源 IPv4。'; fi
}

wireguard_list() {
    node_jq '
        . as $state | [
          (.config.inbounds[] | select(.protocol == "wireguard") | . as $inbound
            | . + {direction: "inbound", enabled: ($state.disabled_nodes | index($inbound.tag) == null)}),
          (.config.outbounds | to_entries[] | select(.value.protocol == "wireguard")
            | .value + {direction: "outbound", default: (.key == 0)})
        ] | redact
    ' "$STATE"
}

system_wireguard_tools() {
    local task=$1 ip_package=iproute2
    local -a packages=()
    if ! command -v wg >/dev/null || { [[ $task != key ]] && ! command -v wg-quick >/dev/null; }; then
        packages+=(wireguard-tools)
    fi
    if [[ $task != key ]] && ! command -v ip >/dev/null; then
        case $(dependency_package_manager) in
            dnf|yum) ip_package=iproute ;;
        esac
        packages+=("$ip_package")
    fi
    install_dependency_packages "${packages[@]}" >&2
    need wg
    if [[ $task != key ]]; then need wg-quick ip; fi
}

system_wireguard_public() {
    local key_file=$BASE/wireguard-system.key mode key
    if [[ ! -e $key_file && ! -L $key_file ]]; then
        wg genkey > "$WORK/wireguard-system.key" &&
            atomic_copy "$WORK/wireguard-system.key" "$key_file" 0600 ||
            die '无法保存系统 WireGuard 私钥'
    fi
    [[ -f $key_file && ! -L $key_file ]] && mode=$(stat -c '%u:%a' -- "$key_file") &&
        [[ $mode == 0:600 || $mode == 0:400 ]] || die '系统 WireGuard 私钥必须为 root 持有的私有文件'
    key=$(wg pubkey < "$key_file") || die '无法读取系统 WireGuard 公钥'
    wireguard_normalize_public_key "$key" || die '系统 WireGuard 公钥无效'
}

system_wireguard_base64() {
    local key=${1//-/+}
    printf '%s=\n' "${key//_/\/}"
}

system_wireguard_check_directory() {
    local directory=$1 owner mode
    [[ ! -L $directory ]] || die "拒绝使用符号链接目录：$directory"
    if [[ ! -e $directory ]]; then return 0; fi
    [[ -d $directory ]] && IFS=: read -r owner mode < <(stat -c '%u:%a' -- "$directory") &&
        [[ $owner == 0 && $mode =~ ^[0-7]{3,4}$ ]] && (( (8#$mode & 022) == 0 )) ||
        die "配置目录必须由 root 持有且仅 root 可写：$directory"
}

# Only edit wg-quick files generated by this template. All callers hold the state lock.
system_wireguard_check_config() {
    local role=$1 directory=${SYSTEM_WG_CONFIG%/*} marker mode
    system_wireguard_check_directory "$directory"
    if [[ ! -e $SYSTEM_WG_CONFIG && ! -L $SYSTEM_WG_CONFIG ]]; then return 0; fi
    [[ -f $SYSTEM_WG_CONFIG && ! -L $SYSTEM_WG_CONFIG ]] &&
        mode=$(stat -c '%u:%a' -- "$SYSTEM_WG_CONFIG") && [[ $mode == 0:600 ]] &&
        IFS= read -r marker < "$SYSTEM_WG_CONFIG" && [[ $marker == "# xrayctl: system WireGuard $role" ]] ||
        die '系统 WireGuard 接口已有其他配置或角色，拒绝覆盖'
}

system_wireguard_check_addresses() {
    local address entries
    for address; do
        entries=$(ip -o -4 addr show to "$address/32") || return 1
        if awk -v device="$SYSTEM_WG_INTERFACE" 'NF && $2 != device { other = 1 } END { exit !other }' <<< "$entries"; then
            die "隧道地址 $address 已由其他接口使用"
        fi
        entries=$(ip -4 route show match "$address/32") || return 1
        if awk -v device="$SYSTEM_WG_INTERFACE" 'NF && $1 != "default" && $1 != "0.0.0.0/0" {
              for (i = 1; i < NF; ++i) if ($i == "dev" && $(i + 1) == device) next
              other = 1
            } END { exit !other }' <<< "$entries"; then
            die "隧道地址 $address 与现有路由冲突"
        fi
    done
}

system_wireguard_apply() (
    local role=$1 candidate=$2 local_address=$3 addresses old="$WORK/system-wireguard-old.conf"
    local order="$WORK/system-wireguard-order" order_dir=${SYSTEM_WG_ORDER%/*}
    local active=no enabled=no changed=yes order_created=no installed=no
    system_wireguard_check_config "$role"
    systemctl cat "$SYSTEM_WG_SERVICE" >/dev/null || die '找不到 wg-quick 的 systemd 服务'
    if systemctl is-active --quiet "$SYSTEM_WG_SERVICE"; then active=yes; fi
    if systemctl is-enabled --quiet "$SYSTEM_WG_SERVICE"; then enabled=yes; fi
    if [[ -e $SYSTEM_WG_CONFIG ]]; then
        cp -- "$SYSTEM_WG_CONFIG" "$old" || return 1
        if cmp -s -- "$old" "$candidate"; then changed=no; fi
    elif [[ $enabled == yes || $active == yes ]]; then
        die '系统 WireGuard 服务已有配置，拒绝覆盖'
    fi
    if [[ $active == no ]] && ip link show dev "$SYSTEM_WG_INTERFACE" >/dev/null 2>&1; then
        die '系统 WireGuard 接口已由其他服务使用'
    fi
    wg-quick strip "$candidate" >/dev/null || die '无法验证系统 WireGuard 配置'
    if [[ $role == listener ]]; then
        printf '[Unit]\nBefore=xray.service\n' > "$order" || return 1
        system_wireguard_check_directory "$order_dir"
        if [[ -e $SYSTEM_WG_ORDER || -L $SYSTEM_WG_ORDER ]]; then
            [[ -f $SYSTEM_WG_ORDER && ! -L $SYSTEM_WG_ORDER ]] && cmp -s -- "$order" "$SYSTEM_WG_ORDER" ||
                die '系统 WireGuard 启动顺序已有外部配置，拒绝覆盖'
        fi
    fi

    trap '
        result=$?
        trap - EXIT
        if [[ $installed == no ]]; then
            systemctl stop "$SYSTEM_WG_SERVICE" || print_error "无法停止系统 WireGuard 服务"
            if [[ $enabled == no ]]; then
                systemctl disable "$SYSTEM_WG_SERVICE" >/dev/null 2>&1 || print_error "无法恢复系统 WireGuard 开机启动状态"
            fi
            if [[ $changed == yes ]]; then
                if [[ -f $old ]]; then
                    atomic_copy "$old" "$SYSTEM_WG_CONFIG" 0600 || print_error "无法恢复原系统 WireGuard 配置"
                else
                    rm -f -- "$SYSTEM_WG_CONFIG" || print_error "无法移除未完成的系统 WireGuard 配置"
                fi
            fi
            if [[ $order_created == yes ]]; then
                rm -f -- "$SYSTEM_WG_ORDER" && systemctl daemon-reload || print_error "无法恢复 systemd 启动顺序"
            fi
            if [[ $active == yes ]]; then
                systemctl start "$SYSTEM_WG_SERVICE" || print_error "无法恢复原系统 WireGuard 服务"
            fi
        fi
        exit "$result"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ $changed == yes ]]; then
        if [[ $active == yes ]]; then systemctl stop "$SYSTEM_WG_SERVICE" || die '无法停止原系统 WireGuard 服务'; fi
        mkdir -p -m 700 -- "${SYSTEM_WG_CONFIG%/*}" &&
            atomic_copy "$candidate" "$SYSTEM_WG_CONFIG" 0600 || die '无法写入系统 WireGuard 配置'
    fi
    if [[ $role == listener && ! -e $SYSTEM_WG_ORDER ]]; then
        mkdir -p -- "$order_dir" || die '无法创建 systemd 配置目录'
        order_created=yes
        atomic_copy "$order" "$SYSTEM_WG_ORDER" 0644 && systemctl daemon-reload || die '无法设置系统 WireGuard 启动顺序'
    fi
    systemctl enable --now "$SYSTEM_WG_SERVICE" && systemctl is-active --quiet "$SYSTEM_WG_SERVICE" ||
        die "系统 WireGuard 启动失败，请用 journalctl -u $SYSTEM_WG_SERVICE 查看详情"
    addresses=$(ip -o -4 addr show dev "$SYSTEM_WG_INTERFACE" to "$local_address/32") && [[ -n $addresses ]] ||
        die "系统 WireGuard 接口没有配置隧道地址 $local_address"
    installed=yes
)

system_wireguard_listen() {
    local peer=$1 host=$2 requested_port=$3 candidate="$WORK/$SYSTEM_WG_INTERFACE.conf"
    local public port=51820 peer64 peer_address
    peer=$(wireguard_normalize_public_key "$peer") || die '无效的线路机系统 WireGuard 公钥'
    wireguard_host_valid "$host" || die '请输入线路机可访问的落地机 IP 或域名'
    if [[ -n $requested_port ]]; then require_port "$requested_port"; requested_port=$((10#$requested_port)); fi
    system_wireguard_check_config listener
    system_wireguard_tools listen
    public=$(system_wireguard_public) || return 1
    [[ $public != "$peer" ]] || die '对端公钥不能与本机相同'
    peer64=$(system_wireguard_base64 "$peer") || return 1
    if [[ -f $SYSTEM_WG_CONFIG ]]; then
        port=$(awk '$1 == "ListenPort" { print $3 }' "$SYSTEM_WG_CONFIG") || return 1
        require_port "$port"
        [[ -z $requested_port || $requested_port == "$port" ]] || die '请沿用已有的系统 WireGuard 监听端口'
        [[ $(wg pubkey < <(awk '$1 == "PrivateKey" { print $3 }' "$SYSTEM_WG_CONFIG")) == "$(system_wireguard_base64 "$public")" ]] ||
            die '本机密钥与现有系统 WireGuard 监听配置不匹配'
        cp -- "$SYSTEM_WG_CONFIG" "$candidate" || return 1
    else
        port=${requested_port:-$port}
        {
            printf '# xrayctl: system WireGuard listener\n[Interface]\nAddress = 10.50.0.2/32\nListenPort = %d\nPrivateKey = ' "$port"
            cat -- "$BASE/wireguard-system.key"
        } > "$candidate" || return 1
    fi
    peer_address=$(awk -v peer="$peer64" '
        $1 == "PublicKey" { key = $3 }
        $1 == "AllowedIPs" && $3 ~ /^10\.50\.0\.[0-9]+\/32$/ {
            split($3, fields, /[.\/]/)
            used[fields[4]] = 1
            if (key == peer) found = fields[4]
        }
        END {
            if (found) { print "10.50.0." found; exit }
            for (i = 1; i <= 254; ++i) if (i != 2 && !(i in used)) { print "+10.50.0." i; exit }
        }
    ' "$candidate") || return 1
    [[ -n $peer_address ]] || die '系统 WireGuard 的对端地址已用完'
    if [[ $peer_address == +* ]]; then
        peer_address=${peer_address#+}
        printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = %s/32\n' "$peer64" "$peer_address" >> "$candidate" || return 1
    fi
    system_wireguard_check_addresses 10.50.0.2 "$peer_address" || return 1
    system_wireguard_apply listener "$candidate" 10.50.0.2 >&2 || return 1
    if [[ $host == *:* ]]; then host="[$host]"; fi
    printf 'wireguard-system://%s@%s:%d?peer=%s&ip=%s\n' "$public" "$host" "$port" "$peer" "$peer_address"
}

system_wireguard_connect() {
    local link=$1 candidate="$WORK/$SYSTEM_WG_INTERFACE.conf" address octet public
    local wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot
    [[ $link == wireguard-system://*\&ip=* && ${link##*&ip=} =~ ^10\.50\.0\.([1-9][0-9]{0,2})$ ]] ||
        die '无效的系统 WireGuard 配对链接'
    address=${link##*&ip=}
    octet=${BASH_REMATCH[1]}
    link=${link%&ip=*}
    (( octet != 2 && octet <= 254 )) && [[ $link != *'&slot='* ]] &&
        wireguard_parse_link "wireguard://${link#wireguard-system://}" || die '无效的系统 WireGuard 配对链接'
    system_wireguard_check_config client
    [[ -e $BASE/wireguard-system.key || -L $BASE/wireguard-system.key ]] || die '请先在线路机生成系统 WireGuard 公钥'
    system_wireguard_tools connect
    public=$(system_wireguard_public) || return 1
    [[ $wireguard_relay_key == "$public" ]] || die '该配对链接与本机系统 WireGuard 公钥不匹配'
    {
        printf '# xrayctl: system WireGuard client\n[Interface]\nAddress = %s/32\nPrivateKey = ' "$address"
        cat -- "$BASE/wireguard-system.key"
        printf '\n[Peer]\nPublicKey = %s\nEndpoint = %s\nAllowedIPs = 10.50.0.2/32\nPersistentKeepalive = 25\n' \
            "$(system_wireguard_base64 "$wireguard_exit_key")" "$wireguard_endpoint"
    } > "$candidate" || return 1
    system_wireguard_check_addresses "$address" 10.50.0.2 || return 1
    system_wireguard_apply client "$candidate" "$address" >&2 || return 1
    printf '系统 WireGuard 已启动。本机隧道 IP 为 %s，落地机为 10.50.0.2。\n' "$address"
}

system_wireguard_command() {
    case "${1:-}/$#" in
        key/1)
            system_wireguard_tools key
            system_wireguard_public
            ;;
        listen/3|listen/4)
            require_install_system
            system_wireguard_listen "$2" "$3" "${4:-}"
            ;;
        connect/2)
            require_install_system
            system_wireguard_connect "$2"
            ;;
        status/1)
            [[ -f $SYSTEM_WG_CONFIG && ! -L $SYSTEM_WG_CONFIG ]] || die '本机尚未配置系统 WireGuard'
            need ip wg
            ip -brief address show dev "$SYSTEM_WG_INTERFACE" || die '系统 WireGuard 接口未运行'
            WG_HIDE_KEYS=always wg show "$SYSTEM_WG_INTERFACE"
            ;;
        *) usage_error '用法：wireguard system {key|listen PEER_KEY HOST [PORT]|connect LINK|status}' ;;
    esac
}

reality_target_port() {
    local target=$1 port=443
    deployment_domain_valid "${target%%:*}" || die 'REALITY 目标须为 TLS 域名，可加 :PORT'
    if [[ $target == *:* ]]; then port=${target#*:}; fi
    require_port "$port"
    printf '%d\n' "$((10#$port))"
}

reality_server_settings() {
    local target=$1 name=${1%%:*} port private_key short_id
    port=$(reality_target_port "$target") || return 1
    need openssl
    private_key=$(openssl genpkey -algorithm X25519 -outform DER | x25519_encode_key) ||
        die '无法生成 REALITY 密钥'
    [[ $private_key =~ ^[A-Za-z0-9_-]{43}$ ]] || die '无效的 X25519 私钥输出'
    short_id=$(openssl rand -hex 8) || die '无法生成 REALITY Short ID'
    printf '%s' "$private_key" > "$WORK/reality-private" || return 1
    jq -n --arg target "$name:$port" --arg name "$name" --arg short_id "$short_id" \
        --rawfile private_key "$WORK/reality-private" \
        '{target: $target, serverNames: [$name], privateKey: $private_key, shortIds: [$short_id]}'
}

IFS= read -r -d '' WIZARD_ROUTING_FILTERS <<'JQ' || true
def wizard_applies_to($tag): (.inboundTag // [] | index($tag)) != null;
def wizard_blanket_route:
  (.type // "field") == "field" and
  (.network | if type == "string" then (split(",") | sort) == ["tcp", "udp"] else false end) and
  (del(.type, .inboundTag, .network, .outboundTag, .balancerTag, .ruleTag) | length) == 0;
def wizard_landing_rule($config; $tag):
  .outboundTag as $outbound
  | (first($config.outbounds[] | select(.tag == $outbound) | .protocol) // "") as $protocol
  | .inboundTag == [$tag] and (.type // "field") == "field" and
    (if has("sourceIP") or has("source") then
        $protocol == "freedom" and (has("sourceIP") != has("source")) and
        ((.sourceIP // .source) | type == "array" and length > 0) and
        (del(.type, .inboundTag, .outboundTag, .sourceIP, .source, .ruleTag) | length) == 0
      else $protocol == "blackhole" and plain_field_route end);
def wizard_guarded_exit($tag):
  .config as $config
  | (node($tag).protocol | IN("socks", "trojan")) and
    ((.wizard_roles[$tag] // "") as $role
     | $role == "exit" or any($config.routing.rules[]?;
         wizard_landing_rule($config; $tag) and ($role != "relay" or has("sourceIP") or has("source"))));
def wizard_default_routes($tag):
  if (.config.routing.script // "") != "" then error("此节点使用自定义路由脚本，请先在路由菜单检查")
  elif wizard_guarded_exit($tag) then error("请使用落地机的来源地址设置，以保留访问限制")
  elif any(.config.routing.rules[]?; wizard_applies_to($tag) and (plain_field_route | not))
  then error("此节点包含条件路由或负载均衡，请先在路由菜单检查")
  else . end;
def wizard_route_entry($tag; $outbound):
  {type: "field", inboundTag: [$tag], outboundTag: $outbound};
def wizard_shared_outbound($tag; $outbound):
  .config.outbounds[0].tag == $outbound or
  any(.config.routing.rules[]?; .outboundTag == $outbound and .inboundTag != [$tag]) or
  any(.config.outbounds[]; .proxySettings.tag == $outbound or .streamSettings.sockopt.dialerProxy == $outbound) or
  selected_by_balancer($outbound);
def wizard_pending_target($tag):
  (.wizard_upstreams[$tag] // "") as $pending
  | if .wizard_roles[$tag] == "relay" and
      any(.config.outbounds[]; .tag == $pending and .protocol == "blackhole") then $pending else null end;
def wizard_clear_pending_route($tag):
  wizard_pending_target($tag) as $pending
  | if $pending != null then
      .config.routing.rules |= ((. // []) |
        map(select(.inboundTag != [$tag] or .outboundTag != $pending or (plain_field_route | not))))
    else . end;
def wizard_release_pending($tag):
  wizard_pending_target($tag) as $pending
  | if $pending != null and (.config.routing.script // "") == "" and
       (wizard_shared_outbound($tag; $pending) | not)
    then .config.outbounds |= map(select(.tag != $pending)) else . end;
def wizard_set_route($tag; $outbound):
  wizard_default_routes($tag)
  | wizard_clear_pending_route($tag)
  | (.config.routing.rules // []) as $rules
  | (first($rules | to_entries[] | select(.value | .inboundTag == [$tag] and plain_field_route)) // {}) as $existing
  | (first($rules | to_entries[] | select(.value |
       (plain_field_route and wizard_applies_to($tag)) or
       (wizard_blanket_route and (.inboundTag == null or wizard_applies_to($tag))))) // {}) as $anchor
  | ($anchor.key // ($rules | length)) as $index
  # Preserve global access controls and direct/DNS exceptions in their
  # original order, but do not silently select a second relay or a balancer.
  | [.config.outbounds[] | select(relay_outbound) | .tag] as $relays
  | if ($relays | index($outbound)) != null and
       any($rules[:$index][]; .inboundTag == null and (.balancerTag != null or
         (.outboundTag as $other | $other != $outbound and ($relays | index($other)) != null)))
    then error("前置全局路由可能转发到其他落地机，请先在路由菜单检查") else . end
  | (($existing.value // wizard_route_entry($tag; $outbound)) | .outboundTag = $outbound) as $rule
  # Split shared rules and discard superseded routes for this node only.
  | .config.routing.rules = ($rules[:$index] + [$rule] +
      [$rules[$index:][] | without_node($tag)]);
def wizard_free_tag($base):
  (.config.outbounds | map(.tag)) as $tags
  | if ($tags | index($base)) == null then $base
    else first(range(2; ($tags | length) + 3) | ("-" + tostring) as $suffix
      | $base[:64 - ($suffix | length)] + $suffix | . as $next | select(($tags | index($next)) == null)) end;
def wizard_builtin_type($protocol):
  .protocol == $protocol and (.settings.redirect // "") == "" and
  (.proxySettings // {} | length) == 0 and (.streamSettings // {} | length) == 0;
def wizard_route_to_existing($tag; $outbound; $relay_only):
  node($tag) as $inbound
  | (.config.outbounds | .[tag_index($outbound)]) as $target
  | if ($target | relay_outbound | not) and ($relay_only or $target.protocol != "freedom")
      then error("请选择可转发流量的落地机出站")
    elif $target.protocol == "freedom" and ($target | wizard_builtin_type("freedom") | not)
      then error("此出站包含自定义转发或代理链，请在路由菜单检查")
    elif $inbound.protocol == "wireguard" and $target.protocol != "freedom"
      then error("WireGuard 落地节点应使用直连出站")
    else wizard_set_route($tag; $outbound)
      | wizard_release_pending($tag)
      | .wizard_roles[$tag] = (if $inbound.protocol == "wireguard" then "exit"
          elif $target.protocol == "freedom" then "standalone" else "relay" end)
      | bind_direct($tag; false)
      # Reusing an outbound does not give this node permission to replace it on a later link import.
      | if (.wizard_upstreams[$tag] // $outbound) != $outbound then del(.wizard_upstreams[$tag]) else . end
    end;
def wizard_replaced_landing_rule($config; $tag):
  .outboundTag as $outbound
  | wizard_landing_rule($config; $tag) or (.inboundTag == [$tag] and plain_field_route and
      any($config.outbounds[]; .tag == $outbound and wizard_builtin_type("freedom")));
# Only manage a dedicated allow-list followed by its deny rule. A block
# on its own is a managed empty list only after an explicit exit designation.
def wizard_tcp_sources($tag):
  .config as $c
  | node($tag) as $node
  | [$c.routing.rules[]? | select(wizard_applies_to($tag))] as $rules
  | [$c.routing.rules[]? | select(.inboundTag == null or wizard_applies_to($tag))] as $effective
  | if ([$node.protocol, ($node.streamSettings.security // "none")]
        | IN(["socks","none"], ["socks","tls"], ["trojan","tls"]) | not) or
       (.wizard_roles[$tag] // "exit") != "exit" or ($c.routing.script // "") != "" or
       $effective[:($rules|length)] != $rules or
       any($rules[]; .ruleTag != null or (wizard_landing_rule($c; $tag) | not)) or
       ($rules[-1] | plain_field_route | not) or
       any($c.outbounds[]; .tag == $rules[0].outboundTag and .protocol == "freedom" and
           (wizard_builtin_type("freedom") | not))
    then error("仅支持标准 TCP 落地节点，请先核对来源和阻断规则")
    elif ($rules|length) == 1 and .wizard_roles[$tag] == "exit" then []
    elif ($rules|length) == 2 and ($rules[0].sourceIP // $rules[0].source) != null then
      ($rules[0].sourceIP // $rules[0].source)
      | if all(.[]; type == "string" and test("^[0-9A-Fa-f:.]+(/[0-9]+)?\\z")) then .
        else error("此节点使用自定义来源，请先在路由菜单检查") end
    else error("请选择已配置来源限制的 TCP 落地节点") end;
def wizard_builtin($preferred_tag; $protocol):
  first(.config.outbounds[] | select(.tag == $preferred_tag and wizard_builtin_type($protocol)) | .tag)
  // first(.config.outbounds[] | select(wizard_builtin_type($protocol)) | .tag) // null;
def wizard_ensure_builtin($preferred_tag; $protocol):
  wizard_builtin($preferred_tag; $protocol) as $tag
  | if $tag != null then . else
      wizard_free_tag($preferred_tag) as $tag
      | .config.outbounds += [{tag: $tag, protocol: $protocol}]
    end;
# The caller has verified the dedicated ACL with wizard_tcp_sources. Keep
# existing outbound tags, the deny rule and the order of unrelated routes.
def wizard_update_tcp_sources($tag; $sources):
  (.config.routing.rules | map(.inboundTag == [$tag]) | index(true)) as $i
  | if (.config.routing.rules[$i] | has("sourceIP") or has("source")) then
      if ($sources | length) == 0 then del(.config.routing.rules[$i])
      else .config.routing.rules[$i] |= (del(.source) | .sourceIP = $sources) end
    else
      wizard_ensure_builtin("direct"; "freedom")
      | wizard_builtin("direct"; "freedom") as $direct
      | .config.routing.rules |= (.[:$i] + [wizard_route_entry($tag; $direct) + {sourceIP:$sources}] + .[$i:])
    end
  | .wizard_roles[$tag] = "exit";
def wizard_set_exit_source($tag; $sources):
  .config as $config
  | if (.config.routing.script // "") != "" then error("此节点使用自定义路由脚本，请先在路由菜单检查")
    elif any($config.routing.rules[]?;
      wizard_applies_to($tag) and (.ruleTag != null or (wizard_replaced_landing_rule($config; $tag) | not)))
    then error("此节点包含其他条件或共享路由，请先在路由菜单检查") else . end
  | wizard_ensure_builtin("direct"; "freedom")
  | wizard_ensure_builtin("block"; "blackhole")
  | wizard_builtin("direct"; "freedom") as $direct
  | wizard_builtin("block"; "blackhole") as $block
  # No sources means deny all. Never emit an empty sourceIP matcher.
  | .config.routing.rules |= ([
      (if ($sources | length) > 0 then wizard_route_entry($tag; $direct) + {sourceIP: $sources} else empty end),
      wizard_route_entry($tag; $block)] + [(. // [])[] | select(wizard_replaced_landing_rule($config; $tag) | not)])
  | .wizard_roles[$tag] = "exit"
  | bind_direct($tag; false);
def wizard_relay_outbound($tag; $base; $settings):
  wizard_default_routes($tag)
  | wizard_clear_pending_route($tag)
  | (.wizard_upstreams[$tag] // "") as $owned
  | (if $owned != "" and any(.config.outbounds[]; .tag == $owned) and
         (wizard_shared_outbound($tag; $owned) | not)
    then $owned else wizard_free_tag($base) end) as $outbound
  | if selected_by_balancer($outbound) then error("落地出站名与负载均衡选择器冲突：" + $outbound) else . end
  | ($settings | .tag = $outbound) as $entry
  | .config.outbounds |= (if any(.[]; .tag == $outbound)
      then map(if .tag == $outbound then $entry else . end) else . + [$entry] end)
  | .wizard_upstreams[$tag] = $outbound
  | .wizard_roles[$tag] = "relay"
  | bind_direct($tag; false)
  | if $settings.protocol == "blackhole" then
      .config.routing.rules |= ([wizard_route_entry($tag; $outbound)] + (. // []))
    else wizard_set_route($tag; $outbound) end;
JQ

wizard_upstream_tag() {
    local tag=$1 digest
    if (( ${#tag} <= 55 )); then
        printf 'upstream-%s\n' "$tag"
    else
        digest=$(printf '%s' "$tag" | sha256sum) || return 1
        printf 'upstream-%s-%s\n' "${tag:0:38}" "${digest:0:16}"
    fi
}

node_configure() {
    local mode=$1 entrypoint=$2
    shift 2
    local -a operands=()
    local -A options=()
    local -a upstream_arg=(--argjson upstream '[]') reality_arg=(--argjson reality null)
    local -a ss_key_arg=(--arg ss_server_key '')
    local ss_method=2022-blake3-aes-128-gcm
    local node_tag protocol port listen user transport vision cert domain path service_name host input disabled source= source_protocol
    local value_options='--protocol --port --listen --user --transport --cert --domain --path --service-name --json --host'
    local switches='--vision --allow-cleartext --disabled'
    local security socks_tls wireguard_peer_key= upstream_tag=upstream
    case "$mode" in
        relay)
            value_options+=' --upstream --wireguard-link --exit-link'
            if [[ $entrypoint == wizard ]]; then value_options+=' --outbound'; fi
            ;;
        exit)
            value_options='--listen --port --user --source --cert --domain --host --wireguard-peer-key --wireguard-peer-link'
            switches='--wireguard --socks-tls'
            ;;
    esac
    if [[ $mode != exit ]]; then value_options+=' --security --target'; fi
    parse_options "$value_options" "$switches" "$@"
    if [[ ${#operands[@]} != 1 ]]; then
        if [[ $mode == add ]]; then die '用法：add TAG [选项]'; fi
        usage_error '请指定一个节点名，详见 bash xrayctl.sh help init'
    fi
    node_tag=${operands[0]}
    require_tag "$node_tag"
    if [[ $entrypoint == wizard && $mode == relay ]]; then
        upstream_tag=$(wizard_upstream_tag "$node_tag") || return 1
    fi
    protocol=${options[--protocol]-vless}
    port=${options[--port]-443}
    listen=${options[--listen]-127.0.0.1}
    user=${options[--user]-default}
    transport=${options[--transport]-raw}
    vision=${options[--vision]-false}
    cert=${options[--cert]-}
    domain=${options[--domain]-}
    path=${options[--path]-/}
    service_name=${options[--service-name]-$node_tag}
    host=${options[--host]:-$domain}
    input=${options[--json]-}
    disabled=${options[--disabled]-false}
    security=${options[--security]-tls}
    socks_tls=${options[--socks-tls]-false}
    case "$security" in tls|reality) ;; *) die '安全层须为 tls 或 reality' ;; esac
    if [[ ${options[--target]+set} && $security != reality ]]; then die '--target 仅用于 REALITY'; fi
    # Check the client endpoint before an upstream invite can create a relay key.
    if [[ -n $input ]]; then
        [[ ! ${options[--listen]+set} ]] || die '原生 JSON 请在文件内设置 listen'
        [[ ! ${options[--security]+set} && ! ${options[--target]+set} ]] ||
            die '原生 JSON 已包含安全层设置'
        [[ ! ${options[--service-name]+set} ]] || die '--service-name 仅用于 gRPC 模板'
        load_private_json "$input" > "$WORK/node.json" || return 1
        listen=$(node_client_listen "$node_tag" "$WORK/node.json") || return 1
        if [[ -n $listen ]]; then require_client_addresses "$listen" "$host"; fi
    elif [[ $mode != exit ]]; then
        if [[ -z ${options[--host]-} ]] && ! client_uses_local_tls "$listen" "$domain"; then host=$listen; fi
        require_client_addresses "$listen" "$host"
    fi
    case "$mode" in
        relay)
            if [[ ${options[--outbound]+set} ]]; then
                [[ ! ${options[--upstream]+set} && ! ${options[--exit-link]+set} && ! ${options[--wireguard-link]+set} ]] ||
                    usage_error '--outbound 不能与 --upstream、--exit-link 或 --wireguard-link 同用'
                require_tag "${options[--outbound]}"
            elif [[ ${options[--exit-link]+set} ]]; then
                [[ ! ${options[--upstream]+set} && ! ${options[--wireguard-link]+set} ]] ||
                    usage_error '--exit-link、--upstream 和 --wireguard-link 只能选一个'
                deployment_read_upstream "${options[--exit-link]}" > "$WORK/init-upstream.json" || return 1
            elif [[ ${options[--wireguard-link]+set} ]]; then
                [[ ! ${options[--upstream]+set} ]] || usage_error '--wireguard-link 与 --upstream 只能选一个'
                wireguard_write_upstream "${options[--wireguard-link]}" > "$WORK/init-upstream.json" || return 1
            elif [[ ${options[--upstream]+set} ]]; then
                [[ -n ${options[--upstream]-} ]] || usage_error '线路机初始化需要 --exit-link FILE、--upstream FILE 或 --wireguard-link FILE'
                load_private_json "${options[--upstream]}" > "$WORK/init-upstream.json"
                node_jq 'relay_outbound' \
                    -- "$WORK/init-upstream.json" >/dev/null || die '上游文件须定义一个可转发流量的 Xray 出站'
            elif [[ $entrypoint == wizard ]]; then
                printf '%s\n' '{"protocol":"blackhole"}' > "$WORK/init-upstream.json" || return 1
            else
                usage_error '线路机初始化需要 --exit-link FILE、--upstream FILE 或 --wireguard-link FILE'
            fi
            if [[ ! ${options[--outbound]+set} ]]; then
                upstream_arg=(--slurpfile upstream "$WORK/init-upstream.json")
            fi
            ;;
        exit)
            if [[ ${options[--wireguard]+set} || ${options[--wireguard-peer-key]+set} || ${options[--wireguard-peer-link]+set} ]]; then
                [[ $socks_tls == false ]] || usage_error '--socks-tls 与 WireGuard 选项不能同时使用'
                [[ ! ${options[--source]+set} && ! ${options[--cert]+set} && ! ${options[--domain]+set} &&
                   ! ${options[--user]+set} ]] ||
                    usage_error 'WireGuard 落地机接受 --wireguard、--wireguard-peer-key 或 --wireguard-peer-link、--listen、--port 和 --host'
                [[ ! ${options[--wireguard-peer-key]+set} || -n ${options[--wireguard-peer-key]} ]] ||
                    usage_error '--wireguard-peer-key 需要非空公钥，可省略此选项稍后添加对端'
                wireguard_peer_key=${options[--wireguard-peer-key]-}
                if [[ ${options[--wireguard-peer-link]+set} ]]; then
                    [[ ! ${options[--wireguard-peer-key]+set} ]] || usage_error '只能指定一种 WireGuard 对端参数'
                    wireguard_peer_key=$(wireguard_parse_identity "${options[--wireguard-peer-link]}") ||
                        die '请提供线路机未绑定落地机的 WireGuard 配对链接'
                fi
                if [[ ${options[--host]+set} ]]; then
                    wireguard_host_valid "$host" || die '请输入有效的落地机 IP 或域名'
                fi
                protocol=wireguard
                if [[ $host == *:* ]]; then listen=${options[--listen]-::}
                else listen=${options[--listen]-0.0.0.0}; fi
                port=${options[--port]-51820}
            else
                [[ ! ${options[--host]+set} ]] || usage_error '落地机 --host 仅适用于原生 WireGuard'
                [[ -n ${options[--listen]-} && -n ${options[--source]-} ]] ||
                    usage_error 'Trojan 或 SOCKS5 落地机需要 --listen IP 和 --source IP/CIDR'
                if [[ $socks_tls == true || ${options[--cert]+set} || ${options[--domain]+set} ]]; then
                    [[ -n $cert && -n $domain ]] || usage_error 'TLS 落地机需要同时指定 --cert 和 --domain'
                    require_deployment_certificate "$cert" "$domain" || return 1
                    if [[ $socks_tls == true ]]; then protocol=socks
                    else protocol=trojan; fi
                else
                    protocol=socks
                    port=${options[--port]-1080}
                    host=$listen
                fi
                source_protocol=$protocol
                if [[ $socks_tls == true ]]; then source_protocol=socks-tls; fi
                source=$(exit_allowed_sources "$listen" "${options[--source]}" "$source_protocol") || return 1
            fi
            ;;
    esac
    case $protocol in
        vless|trojan|vmess|socks|http|shadowsocks) ;;
        wireguard) [[ $mode == exit ]] || die '客户端 WireGuard 入站需要通过 JSON 导入' ;;
        *) die '协议需要通过 JSON 导入' ;;
    esac
    case $transport in raw|xhttp|ws|grpc) ;; *) die '不支持此传输方式' ;; esac
    require_port "$port"

    if [[ $protocol == wireguard ]]; then
        wireguard_write_inbound "$listen" "$port" "$wireguard_peer_key" > "$WORK/node.json" || return 1
    elif [[ -z $input ]]; then
        require_tag "$user"
        if [[ $security == reality ]]; then
            [[ $protocol == vless && $transport == raw ]] || die 'REALITY 模板使用 VLESS RAW + Vision'
            [[ -n ${options[--target]-} && -z $cert && -z $domain ]] ||
                die 'REALITY 需要 --target，证书和 TLS 域名选项留给 TLS 模板'
            [[ ! ${options[--path]+set} ]] || die 'REALITY RAW 模板不使用 --path'
            reality_server_settings "${options[--target]}" > "$WORK/reality.json" || return 1
            reality_arg=(--slurpfile reality "$WORK/reality.json")
            vision=true
        fi
        if [[ $transport == grpc ]]; then
            case $protocol in
                vless|trojan|vmess) ;;
                *) die 'gRPC 模板仅支持 VLESS、Trojan 或 VMess' ;;
            esac
            [[ ! ${options[--path]+set} ]] || die '为 gRPC 指定服务名请使用 --service-name'
            require_tag "$service_name"
        elif [[ ${options[--service-name]+set} ]]; then
            die '--service-name 仅用于 gRPC 模板'
        fi
        case "$transport" in
            ws|xhttp) require_transport_path "$path" ;;
            raw) [[ ! ${options[--path]+set} ]] || die '--path 仅用于 WebSocket 或 XHTTP 模板' ;;
        esac
        case $protocol in
            shadowsocks)
                [[ $transport == raw && $vision == false && -z $cert && -z $domain &&
                   ! ${options[--path]+set} && ! ${options[--security]+set} ]] ||
                    die 'Shadowsocks 2022 模板仅支持原生 TCP'
                node_generate_credential "$protocol" "$WORK/ss-server-key" "$ss_method"
                ss_key_arg=(--rawfile ss_server_key "$WORK/ss-server-key")
                ;;
            socks|http)
                if [[ $mode != exit ]]; then
                    [[ $transport == raw && $vision == false && ! ${options[--cert]+set} &&
                       ! ${options[--domain]+set} && ! ${options[--security]+set} ]] ||
                        die 'SOCKS5 和 HTTP 客户端入站模板只支持原生明文代理'
                    if [[ ! ${options[--allow-cleartext]+set} ]] && ! ip_is_loopback "$listen"; then
                        die '明文代理仅默认允许回环；私网或加密隧道地址需 --allow-cleartext'
                    fi
                fi
                ;;
            *)
                if [[ $transport == xhttp && ($protocol != vless || $vision == true) ]]; then
                    die 'XHTTP 模板仅支持无 Vision 的 VLESS'
                fi
                if [[ $vision == true && ($protocol != vless || $transport != raw) ]]; then
                    die 'Vision 模板仅允许 VLESS RAW'
                fi
                if [[ $security == tls && $mode != exit ]]; then
                    [[ -n $cert && -n $domain ]] || die 'TLS 节点需要 --cert 证书名及 --domain'
                    require_deployment_certificate "$cert" "$domain" || return 1
                fi
                ;;
        esac
        node_generate_credential "$protocol" "$WORK/credential" "$ss_method"
        node_jq '
            def tls_stream:
              {network: $transport, security: "tls", tlsSettings: {
                certificates: [{certificateFile: ($cert + "/fullchain.pem"),
                                keyFile: ($cert + "/privkey.pem")}]
              }}
              | if $host != $domain then .tlsSettings.serverName = $domain else . end;
            member_portion($protocol; $member; ($credential | rtrimstr("\n")); $vision) as $user
            | {listen: $listen, port: ($port | tonumber), protocol: $protocol}
            | if $protocol == "socks" then
                .settings = {accounts: [$user], auth: "password", udp: false}
                | if $socks_tls then .streamSettings = tls_stream else . end
              elif $protocol == "http" then .settings = {accounts: [$user]}
              elif $protocol == "shadowsocks" then
                .settings = {method: $ss_method, password: ($ss_server_key | rtrimstr("\n")),
                             network: "tcp", clients: [$user]}
              else
                .settings = {clients: [$user]}
                | if $protocol == "vless" then .settings.decryption = "none" else . end
                | .streamSettings = if $reality != null then
                    {network: "raw", security: "reality", realitySettings: $reality[0]}
                  else tls_stream end
                | if $transport == "xhttp" then .streamSettings.xhttpSettings = {path: $path, mode: "auto"}
                  elif $transport == "ws" then
                    .streamSettings.wsSettings = {path: $path}
                    | .streamSettings.tlsSettings.alpn = ["http/1.1"]
                  elif $transport == "grpc" then
                    .streamSettings.grpcSettings = {serviceName: $service_name}
                    | .streamSettings.tlsSettings.alpn = ["h2"]
                  else . end
              end
            | if $mode != "exit" then client_listen($listen) else . end
        ' -n --arg mode "$mode" --arg listen "$listen" --arg port "$port" --arg protocol "$protocol" \
            --arg member "$user" --rawfile credential "$WORK/credential" --argjson vision "$vision" --argjson socks_tls "$socks_tls" \
            --arg transport "$transport" --arg cert "$CONF_DIR/certs/$cert" --arg path "$path" \
            --arg host "$host" --arg domain "$domain" --arg service_name "$service_name" --arg ss_method "$ss_method" "${ss_key_arg[@]}" \
            "${reality_arg[@]}" > "$WORK/node.json" || return 1
    fi

    local egress=
    if [[ $mode == exit && $protocol == wireguard && -n $wireguard_peer_key ]]; then
        egress=$(wireguard_egress_ip "$host") || return 1
    fi
    change_state node_mutate "$WIZARD_ROUTING_FILTERS"'
        if any(.config.inbounds[]; .tag == $tag) then error("节点名已存在：" + $tag)
        else .config.inbounds += [($inbound[0] | .tag = $tag)] end
        | if $egress != "" then .wireguard_egress[$tag][$inbound[0].settings.peers[0].publicKey] = $egress else . end
        | if $host != "" then .advertise[$tag] = $host else . end
        | if $disabled then .disabled_nodes += [$tag] else . end
        | if $entrypoint == "wizard" then
            .wizard_roles[$tag] = $mode
            | if $mode == "relay" and $reuse != "" then wizard_route_to_existing($tag; $reuse; true)
              elif $mode == "relay" then wizard_relay_outbound($tag; $upstream_tag; $upstream[0])
              elif $mode == "exit" and $inbound[0].protocol != "wireguard" then wizard_set_exit_source($tag; $source | split(" "))
              else wizard_ensure_builtin("direct"; "freedom")
                | wizard_builtin("direct"; "freedom") as $direct | wizard_set_route($tag; $direct)
              end
          elif $mode == "relay" then
            .config.outbounds += [($upstream[0] | .tag = "upstream")]
            | .config.routing.rules += [{type: "field", inboundTag: [$tag], outboundTag: "upstream"}]
          elif $mode == "exit" and $inbound[0].protocol == "wireguard" then
            .config.routing.rules += [{type: "field", inboundTag: [$tag], outboundTag: "direct"}]
          elif $mode == "exit" then
            .config.routing.rules += [
              {type: "field", inboundTag: [$tag], sourceIP: ($source | split(" ")), outboundTag: "direct"},
              {type: "field", inboundTag: [$tag], outboundTag: "block"}
            ]
          else . end
        | if $mode == "standalone" or $mode == "add" then bind_direct($tag; false) else . end
    ' --arg tag "$node_tag" --slurpfile inbound "$WORK/node.json" --arg host "$host" --argjson disabled "$disabled" \
        --arg mode "$mode" --arg source "$source" --arg entrypoint "$entrypoint" --arg upstream_tag "$upstream_tag" \
        --arg egress "$egress" --arg reuse "${options[--outbound]-}" "${upstream_arg[@]}"
}

wizard_probe_config() {
    local tag=$1 address=$2 port=$3 password=$WORK/wizard-proxy-password reality_public=$WORK/wizard-reality-public
    : > "$reality_public" || return 1
    if node_jq 'node($tag).streamSettings.security == "reality"' --arg tag "$tag" "$STATE" >/dev/null; then
        reality_client_key "$tag" > "$reality_public" || die '无法读取 REALITY 客户端密钥'
    fi
    node_jq '
        def probe_stream($host; $public):
          . as $stream | stream_network as $network
          | (.security // "none" | ascii_downcase) as $security
          | if $security == "tls" then
              {network: $network, security: "tls", tlsSettings: {
                serverName: ($stream | tls_server_name($host)),
                useSystemCA: true}}
              | ($stream | tls_alpn($network)) as $alpn
              | if ($alpn | length) > 0 then .tlsSettings.alpn = $alpn else . end
            elif $security == "reality" and ($network | IN("raw", "tcp")) and $public != "" then
              {network: $network, security: "reality", realitySettings: {
                serverName: ($stream.realitySettings.serverNames[0] // error("REALITY 缺少服务器名称")),
                fingerprint: "chrome", password: $public, shortId: ($stream.realitySettings.shortIds[0] // "")}}
            elif $security == "none" then {network: $network}
            else error("此安全层需要使用外部客户端测试") end
          | if $network == "ws" then
              .wsSettings = {path: ($stream.wsSettings.path // "/"), host: ($stream | ws_host($host))}
            elif $network == "grpc" then
              .grpcSettings = {serviceName: ($stream.grpcSettings.serviceName // error("gRPC 缺少服务名")),
                               multiMode: ($stream.grpcSettings.multiMode // false),
                               authority: ($stream.grpcSettings.authority // "")}
            elif $network == "xhttp" then
              ($stream.xhttpSettings // $stream.splithttpSettings // {}) as $http
              | .xhttpSettings = {path: ($http.path // "/"), mode: ($http.mode // "auto"),
                host: (first(($http.host, $stream.tlsSettings.serverName) | strings | select(length > 0)) // $host)}
            elif $network | IN("raw", "tcp") then .
            else error("此传输需要使用外部客户端测试") end;
        (.disabled_users[$tag] // []) as $disabled
        | if (.disabled_nodes | index($tag)) != null then error("节点已禁用") else . end
        | (.advertise[$tag] // "") as $host
        | node($tag) as $node | $node.protocol as $protocol
        | if $protocol | IN("vless", "vmess", "trojan", "shadowsocks", "socks", "http") then .
          else error("此入站需要从线路机或外部客户端测试") end
        | ($node | user_field) as $field
        | ($node.settings[$field] | map(select((user_name // "") as $member | ($disabled | index($member)) == null))) as $users
        | (first($users[] | select(user_name == "default")) // $users[0] // error("没有已启用的用户")) as $user
        | {address: $address, port: $node.port} as $server
        | (if $protocol == "vless" then
            {vnext: [$server + {users: [{id: $user.id, encryption: "none", flow: ($user.flow // "")}]}]}
          elif $protocol == "vmess" then {vnext: [$server + {users: [{id: $user.id, security: "auto"}]}]}
          elif $protocol == "trojan" then $server + {password: $user.password}
          elif $protocol == "shadowsocks" then
            if ($node.settings.method | IN("2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm")) and $user.address == null
            then $server + {method: $node.settings.method, password: ($node.settings.password + ":" + $user.password)}
            else error("此 Shadowsocks 配置需要使用外部客户端测试") end
          else {servers: [$server + {users: [{user: $user.user, pass: $user.pass}]}]} end) as $settings
        | ($node.streamSettings // {})
        | if (.security // "none" | ascii_downcase) == "tls" and tls_server_name($host) == ""
          then error("请先填写 TLS 节点的连接域名") else . end
        | {log: {loglevel: "info"},
           inbounds: [{listen: "127.0.0.1", port: $port, protocol: "socks",
                       settings: {auth: "password", accounts: [{user: "probe", pass: $password}]}}],
           outbounds: [{protocol: $protocol, settings: $settings, streamSettings: probe_stream($host; $public)}]}
    ' --arg tag "$tag" --arg address "$address" --argjson port "$port" \
        --rawfile password "$password" --rawfile public "$reality_public" "$STATE"
}

wizard_probe_client_detail() {
    # Report known reasons without printing log lines containing connection URLs or credentials.
    LC_ALL=C awk '
        /x509: certificate signed by unknown authority/ { untrusted = 1 }
        /x509: certificate (has expired|is not yet valid)/ { expired = 1 }
        /x509: certificate is valid for|x509: cannot validate certificate for|x509: certificate relies on legacy Common Name/ { name = 1 }
        /x509: |tls: failed to verify certificate/ { certificate = 1 }
        /remote error: tls:|tls: handshake failure|tls: first record does not look like a TLS handshake/ { handshake = 1 }
        match($0, /transport\/internet\/splithttp: unexpected status [1-5][0-9][0-9]/) { xhttp = substr($0, RSTART + RLENGTH - 3, 3) }
        /connect: connection refused/ { refused = 1 }
        /connect: network is unreachable|connect: no route to host/ { unreachable = 1 }
        END {
            if (untrusted) print "入站 TLS 证书颁发机构不受信任，请检查完整证书链和系统 CA。"
            else if (expired) print "入站 TLS 证书已过期或尚未生效，请检查证书和本机时间。"
            else if (name) print "入站 TLS 证书与节点连接域名不匹配，请核对证书覆盖的域名。"
            else if (certificate) print "入站 TLS 证书校验失败，请检查证书链和节点的连接域名。"
            else if (handshake) print "临时 Xray 客户端连接入站时 TLS 握手失败。"
            else if (xhttp) printf "XHTTP 入站返回 HTTP %s，请核对节点的 Host 和传输路径。\n", xhttp
            else if (refused) print "临时 Xray 客户端连接入站时被拒绝，请核对节点监听地址和端口。"
            else if (unreachable) print "临时 Xray 客户端无法到达节点的入站地址。"
        }
    ' "$WORK/wizard-client.log"
}

wizard_probe_request_error() {
    local status=$1 detail=$2 message socks_reply
    case "$status" in
        1|2|4) message='curl 无法运行本次测试，请检查 curl 的版本和功能。' ;;
        3) message='测试地址格式无效。' ;;
        6) message='无法解析测试地址的域名。' ;;
        7) message='无法建立连接，请检查临时测试代理和转发链路。' ;;
        28) message='请求超时，请检查落地链路和测试地址是否可达。' ;;
        35) message='测试请求在 TLS 握手阶段中断，转发链路提前断开也会引发此错误。' ;;
        51|60) message='测试站点的 TLS 证书校验失败。' ;;
        52) message='连接关闭前未收到 HTTP 响应。' ;;
        55|56) message='发送或接收数据时连接中断。' ;;
        77) message='curl 无法读取 CA 证书文件。' ;;
        97)
            message='SOCKS5 代理握手或到测试站点的连接失败。'
            if [[ $(<"$WORK/wizard-curl.log") =~ cannot\ complete\ SOCKS5\ connection.*\(([1-8])\) ]]; then
                socks_reply=${BASH_REMATCH[1]}
                message+=" SOCKS5 应答码 $socks_reply。"
            fi
            ;;
        *) message='未能完成测试请求。' ;;
    esac
    print_error "测试请求失败（curl 退出码 $status）。$message"
    if [[ -n $detail ]]; then print_error "$detail"; fi
}

wizard_probe_http_request() {
    local url=$1 proxy_port=$2 connect_timeout=$3 max_time=$4
    shift 4
    LC_ALL=C curl --disable --config "$WORK/wizard-curl.conf" --silent --show-error --noproxy '' \
        --proxy "socks5h://127.0.0.1:$proxy_port" \
        --proto '=http,https' --globoff --disallow-username-in-url \
        --connect-timeout "$connect_timeout" --max-time "$max_time" \
        --output /dev/null --write-out '%{http_code}' "$@" -- "$url"
}

wizard_probe_ipv4_comparison() {
    local url=$1 proxy_port=$2 facts=$3 host addresses ipv4 result status upstream
    if jq -e '.egress_family == "ipv6"' <<< "$facts" >/dev/null; then
        print_error '此节点仅用 IPv6 直连，请检查目标域名的 AAAA 记录和本机 IPv6 出网。'
        return 0
    fi
    if jq -e '.wireguard_mode == "ipv6"' <<< "$facts" >/dev/null; then
        print_error 'WireGuard 出站仅使用 IPv6，请检查目标域名的 AAAA 记录和落地机 IPv6 出网。'
        return 0
    fi
    host=${url#*://}
    host=${host%%[/?#]*}
    host=${host%%:*}
    deployment_domain_valid "${host%.}" || return 0
    command -v timeout >/dev/null && command -v getent >/dev/null || return 0
    if ! addresses=$(LC_ALL=C timeout -k 1 3 getent -- ahostsv4 "$host" 2>/dev/null) ||
       ! read -r ipv4 _ <<< "$addresses" || ! ipv4_valid "$ipv4"; then
        print_error '本机未取得测试域名的 IPv4 地址，无法进行对照。'
        return 0
    fi

    # Keep the request hostname and certificate verification while sending the resolved IP through SOCKS5.
    if result=$(wizard_probe_http_request "$url" "$proxy_port" 4 6 --connect-to "::$ipv4:" 2>/dev/null); then
        if [[ $result =~ ^[1-5][0-9]{2}$ ]]; then
            if jq -e '.egress_family == "ipv4"' <<< "$facts" >/dev/null; then
                printf 'IPv4 对照成功（HTTP %s）。此节点仅用 IPv4 直连，请检查 Xray 的 DNS 能否取得目标域名的 A 记录。\n' "$result" >&2
                return 0
            fi
            printf 'IPv4 对照成功（HTTP %s）。同一站点经本机解析得到的 IPv4 可达。请核对落地链路的 DNS 返回地址和 IPv6 出网。\n' "$result" >&2
            upstream=$(jq -r 'select(.wireguard_mode == "dual" and .wireguard_default != "ipv6") | .upstream' <<< "$facts") || return 0
            if [[ -n $upstream ]]; then
                printf '若落地机已关闭 IPv6，在线路机的「连接与路由」中将 WireGuard 出站 %s 切换为仅 IPv4，再重新测试。\n' "$upstream" >&2
            fi
        else
            print_error 'IPv4 对照未收到有效的 HTTP 状态码。'
        fi
    else
        status=$?
        if [[ $status == 28 && $result =~ ^[1-5][0-9]{2}$ ]]; then
            print_error "IPv4 对照收到 HTTP $result，但响应读取超时。"
        else
            print_error "IPv4 对照也失败（curl 退出码 $status）。请核对落地链路和目标 IPv4 的连通性。"
        fi
    fi
}

wizard_connection_probe() (
    local facts=$1 tag=$2 url=${3:-https://example.com/} directory client_pid= address port attempt result listeners
    local password status detail
    require_tag "$tag"
    require_probe_url "$url"
    need curl setpriv ss
    [[ -x $CORE ]] || die '未安装 Xray 内核'
    ensure_no_drift
    service_active || die '请先启动 Xray 服务'
    address=$(node_jq 'node($tag).listen // "0.0.0.0"' -r --arg tag "$tag" "$STATE") || return 1
    case "$address" in
        0.0.0.0) address=127.0.0.1 ;;
        ::)
            if [[ -r $IPV6_SYSCTL_DIR/lo/disable_ipv6 && $(<"$IPV6_SYSCTL_DIR/lo/disable_ipv6") == 0 ]]; then
                address=::1
            elif node_jq 'node($tag).streamSettings.sockopt | (.v6only // .V6Only) == true' \
                --arg tag "$tag" "$STATE" >/dev/null; then
                die '此节点只监听 IPv6，本机回环接口的 IPv6 不可用'
            else
                address=127.0.0.1
            fi
            ;;
    esac
    require_ip "$address"
    directory=$(mktemp -d /tmp/xrayctl-probe.XXXXXXXX) || die '无法创建测试目录'
    trap 'if [[ -n $client_pid ]]; then kill "$client_pid" 2>/dev/null || true; wait "$client_pid" 2>/dev/null || true; fi
          rm -rf -- "$directory"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    chgrp xray "$directory" && chmod 0710 "$directory" || die '无法准备测试客户端权限'
    for ((attempt=0; attempt<12; attempt++)); do
        port=$((49152 + RANDOM % 16384))
        listeners=$(ss -H -ltn "sport = :$port") || die '无法检查本机测试端口'
        [[ -z $listeners ]] && break
    done
    [[ -z $listeners ]] || die '没有可用的本机测试端口'
    password=$(uuid) || die '无法生成测试客户端密码'
    printf '%s' "$password" > "$WORK/wizard-proxy-password" || return 1
    printf 'proxy-user = "probe:%s"\n' "$password" > "$WORK/wizard-curl.conf" || return 1
    wizard_probe_config "$tag" "$address" "$port" > "$WORK/wizard-client.json" || return 1
    install -g xray -m 0640 "$WORK/wizard-client.json" "$directory/config.json" || die '无法写入测试客户端配置'
    XRAY_LOCATION_ASSET=$ASSETS setpriv --reuid xray --regid xray --init-groups --no-new-privs \
        "$CORE" run -c "$directory/config.json" </dev/null > "$WORK/wizard-client.log" 2>&1 &
    client_pid=$!
    for ((attempt=0; attempt<30; attempt++)); do
        kill -0 "$client_pid" 2>/dev/null || die '测试客户端启动失败，请检查该节点的协议和传输设置'
        listeners=$(ss -H -ltn "sport = :$port") || die '无法检查本机测试端口'
        [[ -n $listeners ]] && break
        sleep 0.1
    done
    [[ -n $listeners ]] || die '测试客户端启动超时'
    if result=$(wizard_probe_http_request "$url" "$port" 5 15 2> "$WORK/wizard-curl.log"); then
        [[ $result =~ ^[1-5][0-9]{2}$ ]] || die '测试请求没有收到有效的 HTTP 状态码'
    else
        status=$?
        detail=$(wizard_probe_client_detail) || detail=
        wizard_probe_request_error "$status" "$detail"
        if [[ $status == 28 && $result =~ ^[1-5][0-9]{2}$ ]]; then
            print_error "测试站点已返回 HTTP $result，但响应读取超时。"
        elif [[ ( $status == 28 || $status == 35 ) && -z $detail && ( -z $result || $result == 000 ) ]]; then
            wizard_probe_ipv4_comparison "$url" "$port" "$facts"
        fi
        return 1
    fi
    printf '联通正常。节点 %s 通过本机入站访问测试地址，HTTP %s。\n' "$tag" "$result"
)

wizard_probe_hmac() {
    local key_file=$1 proof=$2 expected=${3:-}
    python3 - "$key_file" "$proof" "$expected" <<'PY'
import hashlib
import hmac
import json
import pathlib
import sys

key_file, proof, expected = sys.argv[1:]
keys = pathlib.Path(key_file).read_bytes()
if key_file.endswith(".json"):
    keys = [key.encode("utf-8") for key in json.loads(keys)]
else:
    keys = [keys]
signatures = [hmac.new(key, proof.encode("ascii"), hashlib.sha256).hexdigest() for key in keys]
if expected:
    sys.exit(0 if any(hmac.compare_digest(signature, expected) for signature in signatures) else 1)
print(signatures[0])
PY
}

wizard_wg_receipt_key() {
    local public=$1
    {
        printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x6e\x03\x21\x00'
        printf '%s=' "$public" | tr '_-' '/+' | base64 -d
    } > "$WORK/wizard-receipt-public.der" || return 1
    openssl pkeyutl -derive -keyform DER -inkey "$WORK/wizard-receipt-private.der" \
        -peerform DER -peerkey "$WORK/wizard-receipt-public.der" -out "$WORK/wizard-receipt-key" 2>/dev/null
}

wizard_export_probe_receipt() {
    local tag=$1 upstream=${2:-upstream} wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot
    local reply payload timestamp signature kind host port user password egress
    require_tag "$tag"
    require_tag "$upstream"
    kind=$(node_jq '.config.outbounds | .[tag_index($tag)].protocol' -r --arg tag "$upstream" "$STATE") || return 1
    timestamp=$(date +%s) || return 1
    case $kind in
        wireguard)
            need openssl python3
            reply=$(wireguard_export_reply "$upstream") || return 1
            wireguard_parse_link "$reply" || return 1
            openssl pkey -in "$BASE/wireguard-relay.pem" -passin pass: -outform DER \
                > "$WORK/wizard-receipt-private.der" 2>/dev/null || return 1
            wizard_wg_receipt_key "$wireguard_exit_key" || return 1
            egress=$(wireguard_egress_ip "${wireguard_endpoint%:*}") || return 1
            payload="xrayctl-check://wireguard/$wireguard_relay_key?exit=$wireguard_exit_key&slot=$wireguard_slot&port=${wireguard_endpoint##*:}${egress:+&ip=$egress}&time=$timestamp"
            ;;
        trojan|socks)
            reply=$(node_jq '
                (.config.outbounds | .[tag_index($tag)]) as $outbound
                | ($outbound.streamSettings.security // "none") as $security
                | if $outbound.protocol == "trojan" and $security == "tls" then
                    $outbound.settings | ["trojan", .address, .port, "-", .password]
                  elif $outbound.protocol == "socks" and ($security | IN("none","tls")) and
                       ($outbound.settings.servers | length) == 1 and ($outbound.settings.servers[0].users | length) == 1 then
                    $outbound.settings.servers[0]
                    | [(if $security == "tls" then "socks-tls" else "socks" end), .address, .port, .users[0].user, .users[0].pass]
                  else empty end | @tsv
            ' -r --arg tag "$upstream" "$STATE") || return 0
            IFS=$'\t' read -r kind host port user password <<< "$reply"
            wireguard_host_valid "$host" && [[ $password =~ ^([A-Za-z0-9_-]{32}|[A-Za-z0-9_-]{43})$ ]] || return 0
            [[ $user == - || $user =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$ ]] || return 0
            require_port "$port"
            need python3
            if [[ $host == *:* ]]; then host="[$host]"; fi
            printf '%s' "$password" > "$WORK/wizard-receipt-key" || return 1
            payload="xrayctl-check://$kind/$host:$((10#$port))?user=$user&time=$timestamp"
            ;;
        *) return 0 ;;
    esac
    signature=$(wizard_probe_hmac "$WORK/wizard-receipt-key" "$payload") || return 1
    if [[ $kind == wireguard ]]; then
        printf '%s\n' '如需登记对端或更新出口，请在线路机选 1 → 10 导出 wireguard:// 回传链接，交给落地机 1 → 3。'
    fi
    printf '线路机联通验证凭据。请在 5 分钟内粘贴到落地机 9 → 3 → 连接与路由 → 测试实际联通。\n%s&mac=%s\n' "$payload" "$signature"
}

wizard_wg_verify_receipt() {
    local tag=$1 relay_key=$2 exit_key=$3 slot=$4 port=$5 server
    need openssl
    wireguard_public_key_valid "$relay_key" && wireguard_public_key_valid "$exit_key" || die '联通验证凭据的公钥无效'
    server=$(wireguard_server_public "$tag") || return 1
    [[ $server == "$exit_key" ]] || die '联通验证凭据对应其他落地节点'
    if ! wireguard_jq '
        wg_managed_node($tag) | (.port | tonumber) == $port and
            any(.settings.peers[]; .publicKey == $peer and wg_slot == $slot)
    ' --arg tag "$tag" --arg peer "$relay_key" --argjson port "$port" --argjson slot "$slot" "$STATE" >/dev/null; then
        die '联通验证凭据与本机端口或已登记的线路机不匹配'
    fi
    {
        printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'
        { wireguard_jq 'wg_managed_node($tag).settings.secretKey' -rj --arg tag "$tag" "$STATE" && printf '='; } |
            tr '_-' '/+' | base64 -d
    } > "$WORK/wizard-receipt-private.der" || return 1
    wizard_wg_receipt_key "$relay_key"
}

wizard_tcp_verify_receipt() {
    local tag=$1 kind=$2 host=$3 port=$4 user=$5 facts=$6 address
    wireguard_link_host_valid "$host" || die '联通验证凭据中的地址无效'
    host=${host#\[} host=${host%\]}
    address=$(jq -r '.host // ""' <<< "$facts") || return 1
    if [[ ${address,,} != "${host,,}" ]]; then
        if [[ $host == *:* && $address == *:* ]]; then
            [[ $(normalize_cidr "$address") == "$(normalize_cidr "$host")" ]] || die '联通验证凭据对应其他落地地址'
        else
            die '联通验证凭据对应其他落地地址'
        fi
    fi
    node_jq '
        (.disabled_users[$tag] // []) as $disabled
        | node($tag) as $inbound
        | ($inbound.streamSettings.security // "none") as $security
        | select($inbound.port == $port and (($inbound.protocol == "trojan" and $kind == "trojan" and $security == "tls") or
          ($inbound.protocol == "socks" and (($kind == "socks" and $security == "none") or ($kind == "socks-tls" and $security == "tls")))))
        | [$inbound | user_field as $field | .settings[$field][]
           | user_name as $member | select(($disabled | index($member)) == null and ($kind == "trojan" or $member == $user))
           | (.password // .pass) | strings | select(test("^([A-Za-z0-9_-]{32}|[A-Za-z0-9_-]{43})$"))]
        | select(length > 0)
    ' --arg tag "$tag" --arg user "$user" --arg kind "$kind" --argjson port "$port" "$STATE" > "$WORK/wizard-receipt-keys.json" ||
        die '联通验证凭据与落地节点的协议、端口或启用用户不匹配'
}

wizard_import_probe_receipt() {
    local tag=${1:-} proof=${2:-} payload timestamp signature now fingerprint facts key_file
    local wg_peer= wg_ip=
    local wg_pattern='^xrayctl-check://wireguard/([A-Za-z0-9_-]{43})\?exit=([A-Za-z0-9_-]{43})&slot=([1-9][0-9]{0,2})&port=([1-9][0-9]{0,4})(&ip=([A-Fa-f0-9:.]+))?$'
    local tcp_pattern='^xrayctl-check://(trojan|socks|socks-tls)/(\[[A-Fa-f0-9:.]+\]|[A-Za-z0-9.-]+):([1-9][0-9]{0,4})\?user=(-|[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63})$'
    (( $# == 2 )) || usage_error '用法：wizard verify TAG RECEIPT'
    require_tag "$tag"
    if [[ $proof == wireguard://* ]]; then
        die '请在落地机 1 → 3 登记线路机回传链接。此处需要线路机测试通过后生成的 xrayctl-check:// 联通验证凭据'
    fi
    [[ $proof =~ ^(.+)\&time=([1-9][0-9]{9})\&mac=([a-f0-9]{64})$ ]] || die '请输入线路机测试通过后生成的 xrayctl-check:// 联通验证凭据'
    payload=${BASH_REMATCH[1]} timestamp=${BASH_REMATCH[2]} signature=${BASH_REMATCH[3]}
    need python3
    now=$(date +%s) || return 1
    (( timestamp >= now - 300 && timestamp <= now + 60 )) || die '联通验证凭据已过期或时间不同步，请在线路机重新测试'
    ensure_no_drift
    fingerprint=$(wizard_probe_fingerprint) || die '请先启动 Xray 服务'
    facts=$(wizard_node_status "$tag") || return 1
    if ! jq -e '.role == "exit" and .enabled and .route == "ready" and .pairing != "waiting"' <<< "$facts" >/dev/null; then
        die '请先完成该落地节点的配置和配对'
    fi
    if [[ $payload =~ $wg_pattern ]]; then
        wg_peer=${BASH_REMATCH[1]} wg_ip=${BASH_REMATCH[6]:-}
        wizard_wg_verify_receipt "$tag" "${BASH_REMATCH[@]:1:4}" || die '无法核对 WireGuard 对端'
        key_file=$WORK/wizard-receipt-key
    elif [[ $payload =~ $tcp_pattern ]]; then
        wizard_tcp_verify_receipt "$tag" "${BASH_REMATCH[@]:1:4}" "$facts" || return 1
        key_file=$WORK/wizard-receipt-keys.json
    else
        die '这条凭据的落地链路类型无效'
    fi
    wizard_probe_hmac "$key_file" "${proof%&mac=*}" "$signature" || die '联通验证凭据校验失败'
    if [[ -n $wg_peer ]] && ! jq -e --arg tag "$tag" --arg peer "$wg_peer" --arg ip "$wg_ip" \
        '(.wireguard_egress[$tag][$peer] // "") == $ip' "$STATE" >/dev/null; then
        die '联通验证凭据与当前出口 IP 绑定不符，请在落地机登记最新的线路机回传链接后重新测试'
    fi
    wizard_record_probe "$tag" "$fingerprint" || die '无法保存联通结果，请重新检查配置状态'
    printf '联通正常。已验证线路机的实际转发测试。\n'
}

node_cleartext_needs_confirmation() {
    local tag=$1 listen=$2 current
    ip_is_loopback "$listen" && return 1
    current=$(wireguard_jq "$WIZARD_STATUS_FILTERS"'
        . as $state
        | first(.config.inbounds[] | select(.tag == $tag and (.protocol | IN("socks", "http")) and
                  (.streamSettings.security // "none" | ascii_downcase) == "none" and
                  wizard_facts($state).route_kind != "exit") | .listen) // ""
    ' -r --arg tag "$tag" "$STATE") || return 1
    ip_is_loopback "$current"
}

node_edit() {
    local -a operands=()
    local -A options=()
    local input host port listen path service_name client_ip= previous_host=
    parse_options '--json --host --port --listen --path --service-name' '--allow-cleartext --bind-egress' "$@"
    [[ ${#operands[@]} == 1 ]] || usage_error '用法：edit TAG [--json FILE] [--host HOST] [--port PORT] [--listen IP] [--bind-egress] [--path PATH] [--service-name NAME] [--allow-cleartext]'
    require_tag "${operands[0]}"
    input=${options[--json]-}
    host=${options[--host]-}
    port=${options[--port]-}
    listen=${options[--listen]-}
    path=${options[--path]-}
    service_name=${options[--service-name]-}
    if [[ ${options[--port]+set} ]]; then require_port "$port"; fi
    if [[ -n $input ]]; then
        load_private_json "$input" > "$WORK/node.json" || return 1
    else
        printf '%s\n' null > "$WORK/node.json"
    fi
    if [[ -n $listen$host$input || ${options[--bind-egress]+set} ]]; then
        client_ip=$(node_client_listen "${operands[0]}" "$WORK/node.json" "$listen") || return 1
        if [[ -n $client_ip ]]; then
            host=${host:-$listen}
            if [[ -z $host ]]; then
                previous_host=$(jq -r --arg tag "${operands[0]}" '.advertise[$tag] // ""' "$STATE") || return 1
            fi
            require_client_addresses "$client_ip" "${host:-$previous_host}"
        fi
    fi
    if [[ ${options[--listen]+set} ]]; then
        require_ip "$listen"
        if [[ -z $input && ! ${options[--allow-cleartext]+set} ]] && ! ip_is_loopback "$listen"; then
            recover_transactions || die '无法恢复中断事务'
            if node_cleartext_needs_confirmation "${operands[0]}" "$listen"; then
                die '将明文代理移出回环地址需确认使用可信网络，并指定 --allow-cleartext'
            fi
        fi
    fi
    if [[ ${options[--path]+set} ]]; then require_transport_path "$path"; fi
    if [[ ${options[--service-name]+set} ]]; then require_tag "$service_name"; fi
    [[ -n $input$host$port$listen$path$service_name || ${options[--bind-egress]+set} ]] || die '请指定要修改的字段'
    change_state node_mutate '
        (.config.inbounds | tag_index($tag)) as $index
        | if $inbound[0] != null then
            .config.inbounds[$index] = ($inbound[0] | .tag = $tag) | del(.disabled_users[$tag], .bindings[$tag], .account_ids[$tag])
            | if .wireguard_egress[$tag] != null then
                [$inbound[0] | select(.protocol == "wireguard") | .settings.peers[]?.publicKey] as $keys
                | .wireguard_egress[$tag] |= with_entries(select(.key as $key | ($keys | index($key)) != null))
                | if (.wireguard_egress[$tag] | length) == 0 then del(.wireguard_egress[$tag]) else . end
                | if (.wireguard_egress | length) == 0 then del(.wireguard_egress) else . end
              else . end
          else . end
        | .config.inbounds[$index] |= (
            if $port != "" then .port = ($port | tonumber) else . end
            | if $listen == "" then .
              elif $client_ip != "" then client_listen($listen)
              else .listen = $listen end
            | (.streamSettings | stream_network) as $transport
            | if $path == "" then .
              elif $transport == "ws" then .streamSettings.wsSettings.path = $path
              elif $transport == "xhttp" then
                if .streamSettings.xhttpSettings != null or .streamSettings.splithttpSettings == null then
                  .streamSettings.xhttpSettings.path = $path
                else .streamSettings.splithttpSettings.path = $path end
              else error("传输路径仅适用于 WebSocket 或 XHTTP") end
            | if $service_name == "" then .
              elif $transport == "grpc" then .streamSettings.grpcSettings.serviceName = $service_name
              else error("服务名仅适用于 gRPC") end)
        | update_node_host($index; $tag; $host; $client_ip)
        | if $bind or $listen != "" or $inbound[0] != null then bind_direct($tag; $bind) else . end
    ' --arg tag "${operands[0]}" --slurpfile inbound "$WORK/node.json" --arg host "$host" \
        --arg port "$port" --arg listen "$listen" --arg path "$path" --arg service_name "$service_name" \
        --arg client_ip "$client_ip" --argjson bind "${options[--bind-egress]-false}"
}

node_tls_name() {
    local tag=$1 host=${2:-}
    node_jq '
        (if $host == "" then .advertise[$tag] // "" else $host end) as $address
        | node($tag).streamSettings | tls_server_name($address)
    ' -r --arg tag "$tag" --arg host "$host" "$STATE"
}

wizard_check_node_tls() {
    local tag=$1 host=$2 cert=$3 chain
    if [[ -n $cert ]]; then
        require_deployment_certificate "$cert" "$host"
        return
    fi
    deployment_domain_valid "$host" || die 'TLS 节点需要完整域名，请填写对外连接地址'
    need openssl
    while IFS= read -r chain; do
        if [[ -f $chain ]] && deployment_certificate_matches "$chain" "$host"; then return 0; fi
    done < <(node_jq 'node($tag).streamSettings.tlsSettings.certificates[]? | .certificateFile // empty' -r \
        --arg tag "$tag" "$STATE")
    die '当前证书已过期或不匹配该域名，请同时选择匹配的证书'
}

wizard_relay_list() {
    wireguard_jq "$WIZARD_ROUTING_FILTERS"'
        if node($tag).protocol == "wireguard" then wg_peers($tag) | map(. + {id:.publicKey})
        else [wizard_tcp_sources($tag)[] as $ip | {id:$ip,source:$ip} + relay_label($tag; $ip)] end
    ' --arg tag "$1" "$STATE"
}

wizard_relays_command() {
    local operation=${1:-} tag=${2:-} id=${3:-} protocol security listen entries sources label='{}'
    case "$operation" in
        list) (( $# == 2 )) || usage_error '用法：wizard relays list TAG' ;;
        add|edit) (( $# >= 3 )) || usage_error "用法：wizard relays $operation TAG ID [--name 名称] [--remark 备注]" ;;
        remove) [[ $# == 4 && $4 == --yes ]] || usage_error '用法：wizard relays remove TAG ID --yes' ;;
        *) usage_error '用法：wizard relays list|add|edit|remove TAG ...' ;;
    esac
    require_tag "$tag"
    if [[ $operation == list ]]; then wizard_relay_list "$tag"; return; fi
    protocol=$(node_jq 'node($tag).protocol' -r --arg tag "$tag" "$STATE") || return 1
    if [[ $protocol == wireguard ]]; then
        if [[ $operation != edit ]]; then wireguard_peer_command "$@"; return; fi
        id=$(wireguard_normalize_public_key "$id") || die '无效的 WireGuard 对端公钥'
    else
        exit_tcp_settings "$tag" || return 1
    fi
    if [[ $operation != remove ]]; then label=$(relay_label_options "${@:4}") || return 1; fi
    # The manager lock covers both this read and change_state. Use the actual
    # key or CIDR, never a row number from a potentially outdated menu.
    entries=$(wizard_relay_list "$tag") || return 1
    if [[ $protocol != wireguard ]] && ! jq -e --arg id "$id" 'any(.[]; .id == $id)' <<< "$entries" >/dev/null; then
        id=$(exit_allowed_source "$listen" "$id" "$protocol") || return 1
    fi
    if [[ $operation == add ]]; then
        sources=$(jq -r --arg id "$id" 'map(.source) + [$id] | join(" ")' <<< "$entries") || return 1
        exit_allowed_sources "$listen" "$sources" "$protocol" >/dev/null || return 1
    else
        jq -e --arg id "$id" 'any(.[]; .id == $id)' <<< "$entries" >/dev/null || die '该落地节点未登记此线路机'
        if [[ $operation == edit ]]; then
            [[ $label != '{}' ]] || usage_error '请提供 --name 或 --remark'
            change_state node_mutate 'set_relay_label($tag; $id; $label)' \
                --arg tag "$tag" --arg id "$id" --argjson label "$label"
            return
        fi
        sources=$(jq -r --arg id "$id" 'map(.source | select(. != $id)) | join(" ")' <<< "$entries") || return 1
    fi
    change_state node_mutate "$WIZARD_ROUTING_FILTERS"'
        wizard_update_tcp_sources($tag; $sources | split(" ")) | set_relay_label($tag; $id; $label)
    ' --arg tag "$tag" --arg id "$id" --arg sources "$sources" --argjson label "$label"
}

wizard_configure_command() {
    local operation=${1:-} tag port= host= cert= domain= source= outbound= security effective_host listen protocol client_ip=
    local -a operands=()
    local -A options=()
    [[ $# -gt 0 ]] || usage_error '用法：wizard node|relay|route|relays|exit-source ...'
    shift
    lock_manager
    case "$operation" in
        relays) wizard_relays_command "$@" ;;
        node)
            parse_options '--port --host --cert --domain' '' "$@"
            [[ ${#operands[@]} == 1 && ${#options[@]} -gt 0 ]] ||
                usage_error '用法：wizard node TAG [--port PORT] [--host HOST] [--cert NAME] [--domain DOMAIN]'
            tag=${operands[0]}
            require_tag "$tag"
            if [[ ${options[--port]+set} ]]; then
                require_port "${options[--port]}"
                port=${options[--port]}
            fi
            if [[ ${options[--host]+set} || ${options[--domain]+set} ]]; then
                client_ip=$(node_client_listen "$tag") || return 1
            fi
            if [[ ${options[--domain]+set} ]]; then
                domain=${options[--domain]}
                [[ -n $client_ip ]] && deployment_domain_valid "$domain" || die '请指定客户端入站的 TLS 域名'
            fi
            if [[ ${options[--host]+set} ]]; then
                host=${options[--host]}
                if [[ -n $client_ip ]]; then
                    require_client_ip "$client_ip"
                    require_client_host "$client_ip" "$host"
                else
                    wireguard_host_valid "$host" || die '请输入可用的连接 IP 或域名'
                fi
            fi
            if [[ ${options[--cert]+set} ]]; then
                cert=${options[--cert]}
                require_tag "$cert"
            fi
            if [[ -n $cert$host$domain ]]; then
                security=$(node_jq 'node($tag).streamSettings.security // "none"' -r --arg tag "$tag" "$STATE") || return 1
                if [[ $security == tls ]]; then
                    if [[ -n $domain ]]; then
                        effective_host=$domain
                    elif [[ -n $client_ip ]] && ! deployment_domain_valid "$host"; then
                        effective_host=$(node_tls_name "$tag") || return 1
                    else
                        effective_host=$(node_tls_name "$tag" "$host") || return 1
                    fi
                    wizard_check_node_tls "$tag" "$effective_host" "$cert" || return 1
                elif [[ -n $cert$domain ]]; then
                    die '证书和证书域名仅适用于 TLS 节点'
                fi
            fi
            change_state node_mutate '
                (.config.inbounds | tag_index($tag)) as $index
                | if $port != "" then .config.inbounds[$index].port = ($port | tonumber) else . end
                | update_node_host($index; $tag; $host; $client_ip)
                | if $domain != "" then .config.inbounds[$index].streamSettings.tlsSettings.serverName = $domain else . end
                | if $cert != "" then .config.inbounds[$index].streamSettings.tlsSettings.certificates |=
                    (if length > 1 then error("此节点有多份证书，请在节点配置中编辑")
                     else [((.[0] // {}) | del(.certificate, .key) |
                       .certificateFile = ($cert + "/fullchain.pem") | .keyFile = ($cert + "/privkey.pem"))] end)
                  else . end
            ' --arg tag "$tag" --arg port "$port" --arg host "$host" --arg cert "${cert:+$CONF_DIR/certs/$cert}" \
                --arg client_ip "$client_ip" --arg domain "$domain"
            ;;
        relay)
            parse_options '--exit-link' '' "$@"
            [[ ${#operands[@]} == 1 && -n ${options[--exit-link]-} ]] || usage_error '用法：wizard relay TAG --exit-link FILE'
            tag=${operands[0]}
            require_tag "$tag"
            outbound=$(wizard_upstream_tag "$tag") || return 1
            node_jq "$WIZARD_ROUTING_FILTERS"'
                if node($tag).protocol == "wireguard" then error("WireGuard 落地节点不能作为线路机入站")
                else wizard_default_routes($tag) | true end
            ' --arg tag "$tag" "$STATE" >/dev/null || return 1
            source=${options[--exit-link]}
            deployment_read_upstream "$source" > "$WORK/wizard-upstream.json" || return 1
            change_state node_mutate "$WIZARD_ROUTING_FILTERS"'
                if node($tag).protocol == "wireguard" then error("WireGuard 落地节点不能作为线路机入站")
                else wizard_relay_outbound($tag; $base; $upstream[0]) end
            ' --arg tag "$tag" --arg base "$outbound" --slurpfile upstream "$WORK/wizard-upstream.json" || return 1
            if jq -e '.protocol == "wireguard"' "$WORK/wizard-upstream.json" >/dev/null; then
                outbound=$(node_jq '.wizard_upstreams[$tag]' -r --arg tag "$tag" "$STATE") || return 1
                wireguard_show_reply "$outbound"
            fi
            ;;
        route)
            [[ $# == 2 ]] || usage_error '用法：wizard route TAG OUTBOUND'
            require_tag "$1"
            require_tag "$2"
            change_state node_mutate "$WIZARD_ROUTING_FILTERS"'
                wizard_route_to_existing($tag; $outbound; false)
            ' --arg tag "$1" --arg outbound "$2"
            ;;
        exit-source)
            (( $# >= 2 )) || usage_error '用法：wizard exit-source TAG IP/CIDR [IP/CIDR ...]'
            tag=$1
            require_tag "$tag"
            exit_tcp_settings "$tag" || return 1
            shift
            source=$(IFS=,; exit_allowed_sources "$listen" "$*" "$protocol") || return 1
            change_state node_mutate "$WIZARD_ROUTING_FILTERS"'wizard_set_exit_source($tag; $source | split(" "))' \
                --arg tag "$tag" --arg source "$source"
            ;;
        *) usage_error '用法：wizard node|relay|route|relays|exit-source ...' ;;
    esac
}

node_toggle_or_delete() {
    local operation=$1
    shift
    [[ $# == 1 ]] || die "用法：$operation TAG"
    require_tag "$1"
    change_state node_mutate "$WIZARD_ROUTING_FILTERS"'
        (.config.inbounds | tag_index($tag)) as $index
        | if $operation == "delete" then
            .config.routing.rules |= ((. // []) | map(without_node($tag)))
            | wizard_release_pending($tag)
            | del(.config.inbounds[$index], .disabled_users[$tag], .advertise[$tag],
                .wizard_roles[$tag], .wizard_upstreams[$tag], .wireguard_egress[$tag], .direct_egress[$tag])
            | if (.wireguard_egress | length) == 0 then del(.wireguard_egress) else . end
            | if (.direct_egress | length) == 0 then del(.direct_egress) else . end
            | .disabled_nodes -= [$tag]
          elif $operation == "enable" then .disabled_nodes -= [$tag]
          elif (.disabled_nodes | index($tag)) == null then .disabled_nodes += [$tag]
          else . end
    ' --arg tag "$1" --arg operation "$operation"
}

node_info() {
    local -a operands=()
    local -A options=()
    parse_options '' '--show-secret' "$@"
    [[ ${#operands[@]} == 1 ]] || die '用法：info TAG [--show-secret]'
    require_tag "${operands[0]}"
    node_jq 'node($tag) | if $show then . else redact end' \
        --arg tag "${operands[0]}" --argjson show "${options[--show-secret]-false}" "$STATE"
}

reality_client_key() {
    local tag=$1
    need openssl
    node_jq 'node($tag).streamSettings.realitySettings.privateKey
      | select(type == "string" and test("^[A-Za-z0-9_-]{43}\\z"))' \
        -rj --arg tag "$tag" "$STATE" | x25519_public_key
}

qr_encode() {
    # Keep credentials off the command line and exclude the terminating newline.
    printf '%s' "$1" | qrencode -t ANSIUTF8 -m "$2"
}

qr_present() {
    local link=$1 code=$2 rows cols height width link_width link_rows choice prompt
    local mode=${3:-cli} view=link margin=4 compact
    if [[ $mode == cli && ! -t 1 ]]; then
        printf '%s\n%s\n' "$link" "$code"
        return
    fi
    link_width=$(printf '%s' "$link" | LC_ALL=C.UTF-8 wc -L) || return 1
    while :; do
        read -r rows cols < <(stty size 2>/dev/null) || true
        [[ $rows =~ ^[1-9][0-9]*$ ]] || rows=24
        [[ $cols =~ ^[1-9][0-9]*$ ]] || cols=80
        link_rows=$(((link_width + cols - 1) / cols))
        # One terminal row holds two rows of modules. Never wrap or page the symbol.
        read -r height width < <(printf '%s\n' "$code" | strip_terminal_escapes | LC_ALL=C.UTF-8 wc -lL) || return 1
        # Odd margins in ANSIUTF8 can drop the white strip at the top on dark terminals.
        if (( margin > 2 && (width > cols || height + link_rows + 1 > rows) )); then
            margin=2
            if compact=$(qr_encode "$link" "$margin" 2>/dev/null) && [[ -n $compact ]]; then
                code=$compact
                continue
            fi
        fi
        menu_clear_screen
        prompt='[0] 返回  [r] 刷新'
        if (( width > cols || height + 1 > rows )); then
            printf '%s\n' "$link"
            printf '二维码至少需要 %d 列 × %d 行，请放大终端或缩小字体。\n' "$width" "$((height + 1))"
        elif [[ $mode == cli ]] || (( height + link_rows + 1 <= rows )); then
            printf '%s\n%s\n' "$link" "$code"
        elif [[ $view == link ]]; then
            printf '%s\n' "$link"
            prompt='[1] 查看二维码  [0] 返回'
        else
            printf '%s\n' "$code"
            prompt='[1] 查看链接  [0] 返回'
        fi
        [[ $mode == menu ]] || return 0
        menu_read "$prompt" choice || return 1
        case "$choice" in
            1|１) if [[ $view == link ]]; then view=qr; else view='link'; fi ;;
            r|R) code=$2 margin=4 ;;
            *) return 0 ;;
        esac
    done
}

node_url() {
    local operation=$1
    shift
    local filter='advertised_uri($tag; $member; $reality_public; $mihomo)' switches= usage="$operation TAG USER"
    local -a operands=()
    local -A options=()
    local -a reality_arg=(--arg reality_public '')
    if [[ $operation == url ]]; then
        switches='--base64 --mihomo'
        usage+=' [--base64|--mihomo]'
    fi
    parse_options '' "$switches" "$@"
    [[ ${#operands[@]} == 2 ]] || die "用法：$usage"
    if [[ ${options[--base64]+set} && ${options[--mihomo]+set} ]]; then
        usage_error '--base64 与 --mihomo 只能选一个'
    fi
    local tag=${operands[0]} member=${operands[1]}
    require_tag "$tag"
    if node_jq 'any(.config.inbounds[]; .tag == $tag and .protocol == "vless" and .streamSettings.security == "reality")' \
        --arg tag "$tag" "$STATE" >/dev/null; then
        reality_client_key "$tag" > "$WORK/reality-public" || die '无法导出 REALITY 客户端密钥'
        reality_arg=(--rawfile reality_public "$WORK/reality-public")
    fi
    if [[ $operation == qr ]]; then
        local link code
        link=$(node_jq "$filter" -rj --arg tag "$tag" --arg member "$member" --argjson mihomo false "${reality_arg[@]}" "$STATE") || return 1
        [[ -n $link && $link != *[[:cntrl:]]* ]] || die '未生成有效的分享链接'
        if ! command -v qrencode >/dev/null; then
            require_root
            if ! (install_dependency_packages qrencode) </dev/null > "$WORK/qr-install.log" 2>&1; then
                printf '%s\n' "$link"
                tail -n 5 -- "$WORK/qr-install.log" >&2
                die '安装 qrencode 失败，可先复制标准分享链接。'
            fi
        fi
        if ! code=$(qr_encode "$link" 4) || [[ -z $code ]]; then
            printf '%s\n' "$link"
            die '生成二维码失败，可先复制标准分享链接。'
        fi
        # Measure the output terminal even with redirected standard input.
        qr_present "$link" "$code" <&1
    else
        if [[ ${options[--base64]+set} ]]; then filter+=' | @base64'; fi
        node_jq "$filter" -r --arg tag "$tag" --arg member "$member" --argjson mihomo "${options[--mihomo]-false}" \
            "${reality_arg[@]}" "$STATE"
    fi
}

# Generate one private account object per node, shared by individual and batch adds.
new_account() {
    local state=$1 tag=$2 user=$3 protocol method
    protocol=$(node_jq 'node($tag).protocol' -r --arg tag "$tag" "$state") || return 1
    method=$(node_jq '
        node($tag) | user_field as $field
        | if .protocol == "shadowsocks" and any(.settings[$field][]; .address != null)
          then error("Shadowsocks 中继配置仅支持 JSON 编辑") else .settings.method // "" end
    ' -r --arg tag "$tag" "$state") || return 1
    node_generate_credential "$protocol" "$WORK/credential" "$method" || return 1
    node_jq '
        node($tag) | user_field as $field
        | if (.settings[$field] | user_index($user)) != null then error("用户已存在：" + $tag + "/" + $user) else . end
        | member_portion(.protocol; $user; ($credential | rtrimstr("\n"));
            (.protocol == "vless" and any(.settings[$field][]; .flow == "xtls-rprx-vision")))
    ' --arg tag "$tag" --arg user "$user" --rawfile credential "$WORK/credential" "$state"
}

member_provision() {
    local state=$1 name=$2 tag user
    shift 2
    cp -- "$state" "$WORK/batch" || return 1
    for tag; do
        require_tag "$tag"
        user=$(node_jq "$ACCOUNT_FILTERS"'
          . as $s | node($tag)
          | if client_entry($s) | not then error("请选择客户端入站：" + $tag) else . end
          | if any($s.bindings[$tag][]?; . == $name) then error("该成员已有节点账号：" + $tag)
            elif login_protocol then
              [$s | account_rows | select(.login) | .user] as $taken
              | first(range(1; ($taken|length)+3) as $i
                  | (if $i == 1 then "" else "-" + ($i|tostring) end) as $suffix
                  | ($name[:64-($suffix|length)] + $suffix) as $new
                  | select(($taken|index($new)) == null) | $new)
            else $name end
        ' -r --arg tag "$tag" --arg name "$name" "$WORK/batch") || return 1
        new_account "$WORK/batch" "$tag" "$user" > "$WORK/new-account" || return 1
        node_jq '
          (.config.inbounds | tag_index($tag)) as $idx
          | (node($tag) | user_field) as $field
          | .config.inbounds[$idx].settings[$field] += $account
          | .bindings[$tag][$user] = $name
        ' --arg tag "$tag" --arg name "$name" --arg user "$user" --slurpfile account "$WORK/new-account" \
          "$WORK/batch" > "$WORK/batch-next" && mv -- "$WORK/batch-next" "$WORK/batch" || return 1
    done
    cat -- "$WORK/batch"
}

member_command() {
    local op=${1-} name=${2-} tag= user= note= identifier=
    case "$op/$#" in
        list/1|show/2)
            if [[ $op == show ]]; then require_tag "$name"; fi
            node_jq "$ACCOUNT_FILTERS"'
              . as $s
              | if $name != "" and .members[$name] == null then error("成员不存在") else . end
              | [(.members // {} | to_entries[]) as $m | select($name == "" or $name == $m.key)
                 | {name:$m.key,remark:$m.value.remark,accounts:[$s | account_rows
                    | select($s.bindings[.tag][.user] == $m.key) | {tag,user,enabled}]}]
            ' --arg name "$name" "$STATE"
            return ;;
        add/2|add/4)
            if (( $# == 4 )); then [[ $3 == --remark ]] || usage_error '请使用 --remark 备注'; note=$4; fi
            identifier=$(uuid) ;;
        remark/3) note=$3 ;;
        delete/2|enable/2|disable/2) ;;
        bind/4|unbind/4) tag=$3; user=$4; require_tag "$tag"; [[ -n $user ]] || usage_error '缺少用户名' ;;
        provision/*)
            local readable=no
            if [[ ${3-} == --text ]]; then
                readable=yes
                set -- "$op" "$name" "${@:4}"
            fi
            (( $# >= 3 )) || usage_error '用法：member provision NAME [--text] TAG [TAG ...]'
            require_tag "$name"
            jq -e --arg name "$name" '.members[$name] != null' "$STATE" >/dev/null || die '成员不存在'
            [[ -z $(printf '%s\n' "${@:3}" | sort | uniq -d) ]] || die '节点重复'
            change_state member_provision "$name" "${@:3}" || return 1
            if [[ $readable == yes ]]; then
                member_command show "$name" | format_config_details
            else
                member_command show "$name"
            fi
            return ;;
        *) show_help member; usage_error '成员操作或参数无效' ;;
    esac
    require_tag "$name"
    [[ ! $note =~ [[:cntrl:]] ]] || die '备注不能包含控制字符'
    change_state node_mutate "$ACCOUNT_FILTERS"'
      . as $s
      | [account_rows | select($s.bindings[.tag][.user] == $name)] as $owned
      | if $op == "add" then
          if .members[$name] != null then error("成员已存在") else .members[$name] = {id:$id,remark:$note} end
        elif .members[$name] == null then error("成员不存在")
        elif $op == "remark" then .members[$name].remark = $note
        elif $op == "delete" then
          if ($owned|length) > 0 then error("请先解除该成员的全部关联") else del(.members[$name]) end
        elif $op == "bind" or $op == "unbind" then
          if (any(account_rows; .entry and .tag == $tag and .user == $user) | not)
             then error("客户端账号不存在")
          elif $op == "unbind" then
            if .bindings[$tag][$user] != $name then error("此账号未关联该成员") else del(.bindings[$tag][$user]) end
          elif .bindings[$tag][$user] != null then error("账号已关联，请先解绑")
          else .bindings[$tag][$user] = $name end
        else
          if ($owned|length) == 0 then error("成员没有关联账号") else . end
          | reduce $owned[] as $a (.;
              .disabled_users[$a.tag] = (((.disabled_users[$a.tag] // []) - [$a.user]) +
                (if $op == "disable" then [$a.user] else [] end)))
          | . as $after
          | [$owned[].tag as $t | select(($after.disabled_nodes|index($t)) == null)
             | select(any($after | account_rows; .tag == $t and .enabled) | not) | $t] | unique
          | if length > 0 then error("整批取消，以下节点将没有可用账号：" + join(", ")) else $after end
        end
    ' --arg name "$name" --arg op "$op" --arg note "$note" --arg id "$identifier" --arg tag "$tag" --arg user "$user"
}

user_directory() {
    node_jq "$ACCOUNT_FILTERS"'
        . as $s | INDEX(.config.inbounds[]; .tag) as $nodes
        | [account_rows | select(.user != "" and (.user | index("\u0000")) == null)
           | {tag,user,protocol:$nodes[.tag].protocol,enabled,node_enabled,account_enabled}] as $accounts
        | [((.members // {} | to_entries[]) as $m
            | {user:$m.key,member:$m.key,remark:$m.value.remark,
               accounts:[$accounts[] | select($s.bindings[.tag][.user] == $m.key)]}),
           ($accounts[] | select($s.bindings[.tag][.user] == null)
            | {user,member:null,remark:"",accounts:[.]})]
    ' "$STATE"
}

node_user() {
    local operation=${1-} node_tag member
    if [[ $operation == list && $# == 1 ]]; then user_directory; return; fi
    (($# >= 2)) || die '用法：user list [TAG] 或 user {add|delete|enable|disable} TAG USER'
    shift
    node_tag=$1
    require_tag "$node_tag"
    if [[ $operation == list ]]; then
        [[ $# == 1 ]] || die '用法：user list [TAG]'
        node_jq '
            (.disabled_users[$tag] // []) as $disabled
            | node($tag) | user_field as $field
            | .settings[$field] | map(user_name as $name |
              {user: $name, enabled: (($disabled | index($name)) == null)})
        ' --arg tag "$node_tag" "$STATE"
        return
    fi
    [[ $# == 2 ]] || die "用法：user $operation TAG USER"
    member=$2
    case $operation in
        add)
            require_tag "$member"
            new_account "$STATE" "$node_tag" "$member" > "$WORK/new-account" || return 1
            ;;
        delete|enable|disable) : > "$WORK/new-account" ;;
        *) die '无效用户操作' ;;
    esac
    change_state node_mutate '
        (.config.inbounds | tag_index($tag)) as $index
        | .config.inbounds[$index] as $node
        | ($node | user_field) as $field
        | $node.settings[$field] as $users
        | ($users | user_index($member)) as $user_index
        | .disabled_users[$tag] //= []
        | if $operation == "add" then
            if $user_index != null then error("用户已存在") else . end
            | .config.inbounds[$index].settings[$field] += $account
          elif $user_index == null then error("用户不存在")
          elif $operation == "delete" then
            del(.config.inbounds[$index].settings[$field][$user_index])
            | .disabled_users[$tag] -= [$member]
          elif $operation == "enable" then .disabled_users[$tag] -= [$member]
          elif (.disabled_users[$tag] | index($member)) == null then .disabled_users[$tag] += [$member]
          else . end
    ' --arg tag "$node_tag" --arg member "$member" --arg operation "$operation" \
        --slurpfile account "$WORK/new-account"
}

node_outbound() {
    local operation=${1-}
    (($#)) || die '用法：outbound add|list|edit|delete|default|remove-upstream'
    shift
    case $operation in
        list)
            [[ $# -le 1 ]] || die '用法：outbound list [TAG]'
            if (( $# )); then require_tag "$1"; fi
            node_jq '.config.outbounds | map(select($tag == "" or .tag == $tag)) | redact' \
                --arg tag "${1-}" "$STATE"
            ;;
        add|edit)
            local -a operands=()
            local -A options=()
            local input template
            parse_options '--json --type --exit-link' '' "$@"
            [[ ${#operands[@]} == 1 ]] || { show_help outbound; usage_error '请指定一个出站名'; }
            require_tag "${operands[0]}"
            input=${options[--json]-}
            template=${options[--type]-}
            if [[ ${options[--exit-link]+set} ]]; then
                [[ $operation == add && ${#options[@]} == 1 && -n ${options[--exit-link]} ]] ||
                    usage_error '用法：outbound add TAG --exit-link FILE'
                # Reject conflicts before a WireGuard invite can create a local key.
                node_jq '
                    if any(.config.outbounds[]; .tag == $tag) then error("出站名已存在：" + $tag)
                    elif selected_by_balancer($tag) then error("落地出站名与负载均衡选择器冲突：" + $tag)
                    else true end
                ' --arg tag "${operands[0]}" "$STATE" >/dev/null || return 1
                deployment_read_upstream "${options[--exit-link]}" > "$WORK/outbound.json" || return 1
            else
                [[ (-n $input && -z $template) || (-z $input && -n $template) ]] ||
                    die '必须且只能指定 --json 或 --type'
                case $template in
                    '') load_private_json "$input" > "$WORK/outbound.json" ;;
                    direct) printf '%s\n' '{"protocol":"freedom"}' > "$WORK/outbound.json" ;;
                    block) printf '%s\n' '{"protocol":"blackhole"}' > "$WORK/outbound.json" ;;
                    *) die '出站模板必须为 direct 或 block' ;;
                esac
            fi
            change_state node_mutate '
                ($outbound[0] | .tag = $tag) as $item
                | if $operation == "add" then .config.outbounds += [$item]
                  else .config.outbounds |= (tag_index($tag) as $index | .[$index] = $item) end
            ' --arg tag "${operands[0]}" --arg operation "$operation" --slurpfile outbound "$WORK/outbound.json" || return 1
            if [[ ${options[--exit-link]+set} ]] && jq -e '.protocol == "wireguard"' "$WORK/outbound.json" >/dev/null; then
                wireguard_show_reply "${operands[0]}"
            fi
            ;;
        delete|default)
            [[ $# == 1 ]] || die "用法：outbound $operation TAG"
            require_tag "$1"
            change_state node_mutate '
                .config.outbounds |= (tag_index($tag) as $index | .[$index] as $item
                    | del(.[$index]) | if $operation == "default" then [$item] + . else . end)
                | if $operation == "delete" then forget_upstream($tag) else . end
            ' --arg tag "$1" --arg operation "$operation"
            ;;
        remove-upstream)
            [[ $# -le 1 ]] || die '用法：outbound remove-upstream [TAG]'
            local tag=${1-upstream}
            require_tag "$tag"
            change_state node_mutate '
                (.config.outbounds | tag_index($tag)) as $index
                | . as $state
                | if (.config.outbounds[$index] | landing_outbound($state) | not)
                  then error("此出站未登记为落地机：" + $tag)
                  elif $index == 0 then error("请先将默认出站切换为其他出站") else . end
                | del(.config.outbounds[$index])
                | if any(.config.outbounds[];
                    .proxySettings.tag == $tag or .streamSettings.sockopt.dialerProxy == $tag)
                  then error("请先移除代理链对 " + $tag + " 的引用") else . end
                | if selected_by_balancer($tag)
                  then error("请先移除负载均衡对 " + $tag + " 的引用") else . end
                | if (.config.routing.script // "") != ""
                  then error("当前由自定义路由脚本选择出站，请先在脚本中调整上游路由") else . end
                | if any(.config.routing.rules[]?; .outboundTag == $tag) and
                    (any(.config.outbounds[]; .tag == "block" and .protocol == "blackhole") | not)
                  then error("请先配置 blackhole 类型的 block 出站") else . end
                # init relay and older configs infer the role from the route.
                # Preserve it so a blocked SOCKS/Trojan relay can be rebound.
                | reduce (.config.routing.rules[]? | select(.outboundTag == $tag and plain_field_route)
                          | .inboundTag[]?) as $node (.;
                    if .wizard_roles[$node] == null and ($state | node($node) | client_entry($state))
                    then .wizard_roles[$node] = "relay" else . end)
                | (.config.routing.rules[]? | select(.outboundTag == $tag) | .outboundTag) = "block"
                | forget_upstream($tag)
            ' --arg tag "$tag"
            ;;
        *) die '无效出站操作' ;;
    esac
}

node_route_mutate() {
    local original=$1 expected=$2 current
    shift 2
    if [[ -n $expected ]]; then
        current=$(sha256sum -- "$original") || return 1
        [[ $current == "$expected" ]] || die '配置已变化，请重新选择路由规则'
    fi
    node_mutate "$original" "$@"
}

node_route() {
    local operation=${1-}
    (($#)) || die '用法：route add|list|edit|delete|move'
    shift
    if [[ $operation == list ]]; then
        [[ $# == 0 ]] || die '用法：route list'
        node_jq '(.config.routing.rules // []) | to_entries
                 | map({index: (.key + 1), rule: (.value | redact)})' "$STATE"
        return
    fi
    local -a operands=()
    local -A options=()
    local index=1 destination=1 input
    case $operation in
        add|edit)
            parse_options '--json' '' "$@"
            if [[ $operation == edit ]]; then
                [[ ${#operands[@]} == 1 ]] || die '用法：route edit INDEX --json FILE'
                index=${operands[0]}
            else
                [[ ${#operands[@]} == 0 ]] || die '用法：route add --json FILE'
            fi
            input=${options[--json]-}
            [[ -n $input ]] || die '需要 --json FILE'
            load_private_json "$input" > "$WORK/route.json"
            ;;
        delete|move)
            if [[ $operation == delete ]]; then
                [[ $# == 1 ]] || die '用法：route delete INDEX'
            else
                [[ $# == 2 ]] || die '用法：route move INDEX TO'
                destination=$2
            fi
            index=$1
            printf '%s\n' null > "$WORK/route.json"
            ;;
        *) die '无效路由操作' ;;
    esac
    [[ $index =~ ^[0-9]+$ && $destination =~ ^[0-9]+$ ]] || die '规则序号必须为正整数'
    change_state node_route_mutate "${menu_route_fingerprint:-}" '
        .config.routing.rules //= []
        | .config.routing.rules |=
          (if $operation == "add" then . + [$rule[0]]
           else
             (($position | tonumber) - 1) as $index
             | if $index < 0 or $index >= length then error("规则序号越界")
               elif $operation == "edit" then .[$index] = $rule[0]
               elif $operation == "delete" then del(.[$index])
               else
                 (($destination | tonumber) - 1) as $to
                 | if $to < 0 or $to >= length then error("目标序号越界") else . end
                 | .[$index] as $item | del(.[$index]) | .[:$to] + [$item] + .[$to:]
               end
           end)
    ' --arg operation "$operation" --arg position "$index" --arg destination "$destination" \
        --slurpfile rule "$WORK/route.json"
}

node_config() {
    local scope=$1 operation=${2-}
    (($# >= 2)) || die "用法：$scope show|$([[ $scope == dns ]] && printf edit || printf import)"
    shift 2
    local -a operands=()
    local -A options=()
    case "$scope/$operation" in
        dns/show)
            [[ $# == 0 ]] || die '用法：dns show'
            node_jq '(.config.dns // {}) | redact' "$STATE"
            ;;
        config/show)
            parse_options '' '--show-secret' "$@"
            [[ ${#operands[@]} == 0 ]] || die '用法：config show [--show-secret]'
            node_jq '.config | if $show then . else redact end' \
                --argjson show "${options[--show-secret]-false}" "$STATE"
            ;;
        dns/edit|config/import)
            parse_options '--json' '' "$@"
            [[ ${#operands[@]} == 0 && -n ${options[--json]-} ]] || die "用法：$scope $operation --json FILE"
            load_private_json "${options[--json]}" > "$WORK/config-input.json"
            change_state node_mutate '
                if $scope == "dns" then .config.dns = $input[0]
                else {schema: 1, config: $input[0], disabled_nodes: [], disabled_users: {}, advertise: {}} end
            ' --arg scope "$scope" --slurpfile input "$WORK/config-input.json"
            ;;
        *) die '无效配置操作' ;;
    esac
}

node_command() {
    local action=$1
    shift
    case $action in
        add) node_add "$@" ;;
        list)
            [[ $# == 0 ]] || die '用法：list'
            node_jq '
                . as $state | .config.inbounds
                | map(.tag as $tag | {tag, protocol, listen, listen_family: listen_family, port,
                    enabled: (($state.disabled_nodes | index($tag)) == null)} + direct_status($state))
            ' "$STATE"
            ;;
        info) node_info "$@" ;;
        edit) node_edit "$@" ;;
        delete|enable|disable) node_toggle_or_delete "$action" "$@" ;;
        url|qr) node_url "$action" "$@" ;;
        user) node_user "$@" ;;
        member) member_command "$@" ;;
        traffic) traffic_command "$@" ;;
        outbound) node_outbound "$@" ;;
        route) node_route "$@" ;;
        dns|config) node_config "$action" "$@" ;;
        *) die '无效节点操作' ;;
    esac
}

show_help() {
    local topic=${1:-}
    case "$topic" in
        '')
            printf 'Xrayctl %s  Linux Xray 管理工具\n项目来源  %s\n' "$VERSION" "$PROJECT_SOURCE_URL"
            cat <<'HELP'
用法：bash xrayctl.sh [命令 [参数]]

  内核部署     install update uninstall
  角色与向导   init wizard
  节点与用户   add list info edit delete enable disable user url qr member traffic
  配置与网络   outbound route dns config firewall wireguard ipv6
  证书与 Certbot  cert
  服务与日志   start stop restart status test log
  备份与恢复   backup backups restore rollback
  诊断与工具   doctor version port uuid key core
  帮助与菜单   help menu

在终端运行 bash xrayctl.sh 或 bash xrayctl.sh menu 可进入交互菜单。
在 help 后加上命令名可查看用法，例如 bash xrayctl.sh help add。
HELP
            ;;
        install) printf '用法：bash xrayctl.sh install --version TAG [--archive ZIP] [--sha256 HEX]\n' ;;
        ipv6)
            printf '%s\n' '用法：bash xrayctl.sh ipv6 show' \
                '用法：bash xrayctl.sh ipv6 {enable|disable} --yes' \
                '启用或禁用本机所有网络接口的 IPv6，即时生效并写入开机设置。禁用会中断本机的 IPv6 连接。'
            ;;
        wizard)
            cat <<'HELP'
用法：bash xrayctl.sh wizard host
用法：bash xrayctl.sh wizard nodes
用法：bash xrayctl.sh wizard inspect TAG
用法：bash xrayctl.sh wizard create {standalone|relay|exit} TAG [init 选项]
用法：bash xrayctl.sh wizard create relay TAG --outbound OUTBOUND [add 选项]
用法：bash xrayctl.sh wizard node TAG [--port PORT] [--host HOST] [--cert NAME] [--domain DOMAIN]
用法：bash xrayctl.sh wizard relay TAG --exit-link FILE
用法：bash xrayctl.sh wizard route TAG OUTBOUND
用法：bash xrayctl.sh wizard relays list TAG
用法：bash xrayctl.sh wizard relays add TAG {IP[/CIDR]|PEER_KEY|RELAY_LINK} [--name 名称] [--remark 备注]
用法：bash xrayctl.sh wizard relays edit TAG ID [--name 名称] [--remark 备注]
用法：bash xrayctl.sh wizard relays remove TAG ID --yes
用法：bash xrayctl.sh wizard exit-source TAG IP[/CIDR] [IP[/CIDR] ...]
用法：bash xrayctl.sh wizard probe TAG [测试 URL]
用法：bash xrayctl.sh wizard verify TAG RECEIPT
用法：bash xrayctl.sh wizard recover
用法：bash xrayctl.sh wizard repair [--version TAG] [--archive ZIP --sha256 HEX]

菜单 9 根据现有配置推荐下一步。create 可在已管理的 Xray 上增设节点，init 用于初始配置。
已有线路节点时，菜单 9 先列出节点和落地机。按节点序号直接管理，按 a 新建。1、2、3 仍可选择部署角色。
限制入站ip或域名
  用 edit TAG --listen IP 绑定本机 IPv4 或 IPv6。--host 设置链接里的 IP 或域名，--domain 设置 TLS 证书域名。
限制出网ip
  独立节点普通直连跟随监听 IP。旧节点可用 edit TAG --bind-egress 同步。线路机经落地机出网。
每个线路节点固定使用一个落地机出站，多个节点可共用同一出站。nodes 显示各节点的 upstream 和 upstream_endpoint。
可先用 outbound add OUTBOUND --exit-link FILE 添加落地机，再用 create relay 的 --outbound 指定已有出站。
--outbound 与导入链接或上游文件的选项互斥。route TAG OUTBOUND 只切换指定节点的路由。
省略上游时会阻断此入口的流量，稍后可用 route TAG OUTBOUND 选择已有出站，或用 relay 导入链接。
导入原生 WireGuard 链接后，请在落地机登记回传链接。IP 地址将绑定为出口，域名默认走 IPv4。
落地机在 9 → 3 或 3 → 4 选中节点后按 5 管理线路机。relays list 的 id 是 TCP 来源 CIDR 或原生 WireGuard 对端公钥。
relays add 和 remove 每次增删一项。移除最后一个 TCP 来源后保留阻断规则。edit 可用空字符串清除名称或备注。
exit-source 会替换该节点的全部 TCP 来源，未列出的地址和对应备注都会移除。
probe 从本机通过选中的入站请求 HTTP(S) 地址，默认 https://example.com/。
verify 在线路机测试成功后，导入属于本落地节点的 xrayctl-check:// 联通验证凭据。它不能用于登记对端。
repair 补齐已管理实例的缺失文件，缺少内核或 Geo 数据时需要固定版本。
HELP
            ;;
        update) printf '用法：bash xrayctl.sh update {core|geo} --version TAG [--archive ZIP] [--sha256 HEX]\n' ;;
        uninstall) printf '用法：bash xrayctl.sh uninstall --yes\n' ;;
        init)
            cat <<'HELP'
用法：bash xrayctl.sh init standalone TAG [add 选项]
用法：bash xrayctl.sh init relay TAG {--upstream FILE|--exit-link FILE|--wireguard-link FILE} [add 选项]
用法：bash xrayctl.sh init exit TAG --listen IP --source IP[/CIDR] [--source IP[/CIDR] ...] [--cert NAME --domain DOMAIN] [--port PORT] [--user USER]
用法：bash xrayctl.sh init exit TAG --socks-tls --listen IP --source IP[/CIDR] [--source IP[/CIDR] ...] --cert NAME --domain DOMAIN [--port PORT] [--user USER]
用法：bash xrayctl.sh init exit TAG --wireguard [--host HOST] [--listen IP] [--port PORT]
     [--wireguard-peer-link LINK | --wireguard-peer-key KEY]

安装内核后，在初始配置上任选一种模板。
限制入站ip或域名
  standalone 和 relay 用 --listen 绑定本机 IPv4 或 IPv6，默认 127.0.0.1。
  --host 设置分享链接里的同版本 IP 或域名。域名不参与访问控制。
限制出网ip
  standalone 普通直连使用监听 IP 出网，回环监听只限定 IP 版本。relay 的出网 IP 由落地机决定。

客户端入站选项见 help add。
relay 创建入站和上游出站，只将该入站的流量发往上游。
      首个落地机出站名为 upstream。后续用 wizard create relay TAG --outbound OUTBOUND 复用，或用 --exit-link FILE 接入其他落地机。
      --upstream 接受权限不宽于 600 的原生出站 JSON，普通 SOCKS 上游须经加密隧道。
      --exit-link 读取权限不宽于 600 的落地机链接文件，可用 SOCKS5 + TLS、Trojan + TLS、私网 SOCKS5 或 WireGuard 链接。
      --wireguard-link 读取落地机 WireGuard 链接文件。地址为 IP 时仅使用对应地址族，域名默认使用 IPv4。
      部署后用 wireguard relay-link upstream 取回传链接，在落地机用 wireguard peer add TAG LINK 同步出口。
exit 提供证书名和域名时创建 Trojan TLS，默认 TCP 443。
     --socks-tls 使用 Xray 加密 SOCKS5 的 TCP 连接，默认 TCP 443，需要域名及线路机信任的匹配证书。
     普通 SOCKS5 模板默认 TCP 1080。账号密码和流量由已有 VPN 或加密隧道保护。
     普通 SOCKS5 的 --listen 填落地机自己的隧道 IP。--source 填线路机的隧道 IP 或 CIDR。
     TLS 的 --domain 填线路机可访问的落地机域名。TCP 模板的 --source 填落地机实际看到的线路机来源 IP 或 CIDR。
     多台线路机可重复指定 --source，来源须与监听地址同一 IP 版本，不能重复或重叠。部署后用 wizard relays 单独管理。
     可用 firewall apply 同时限制主机 TCP 连接。
     --wireguard 创建原生 WireGuard 入站，默认 UDP 51820。--host 为 IPv6 时默认监听 ::，否则监听 0.0.0.0。
     --host 填落地机自己的 IP 或域名，须能从线路机访问，供 wireguard invite TAG 使用。
     预填未绑定链接或对端公钥时按 --host 设置出口。部署后可登记线路机回传链接以更新出口。
HELP
            ;;
        wireguard)
            cat <<'HELP'
用法：bash xrayctl.sh wireguard key
用法：bash xrayctl.sh wireguard relay-link [OUTBOUND]
用法：bash xrayctl.sh wireguard list
用法：bash xrayctl.sh wireguard mode OUTBOUND {ipv4|ipv6|dual}
用法：bash xrayctl.sh wireguard invite TAG [HOST]
用法：bash xrayctl.sh wireguard peer list TAG
用法：bash xrayctl.sh wireguard peer add TAG {PEER_KEY|RELAY_LINK} [--name 名称] [--remark 备注]
用法：bash xrayctl.sh wireguard peer remove TAG PEER_KEY --yes
用法：bash xrayctl.sh wireguard {link|profile} TAG HOST [PEER_KEY]
用法：bash xrayctl.sh wireguard system key
用法：bash xrayctl.sh wireguard system listen PEER_KEY HOST [UDP_PORT]
用法：bash xrayctl.sh wireguard system connect LINK
用法：bash xrayctl.sh wireguard system status

key 在本机生成或查看 xrayctl 线路机公钥。relay-link 可在安装 Xray 前导出线路机的未绑定配对链接。
invite 导出落地机待配对链接，供线路机 init relay 导入。随后在线路机用 relay-link upstream 导出回传链接，
在落地机用 peer add 登记。更换地址后重新登记回传链接即可替换同一公钥的绑定。peer list 的 sendThrough 显示绑定。
多台线路机请逐台邀请、登记。可用 wizard relays edit TAG PEER_KEY 修改名称或备注。
回传链接以 wireguard:// 开头，含 ?peer=。测试生成的 xrayctl-check:// 凭据仅供 wizard verify 使用。

限制出网ip
线路机导入 IP 链接时仅走对应地址族，落地机以该 IP 为源地址，须能在本机绑定。域名须有 A 记录，默认走 IPv4，
由落地机自动选择源 IPv4。使用未绑定链接或公钥添加新对端时按节点的连接地址设置出口。
mode 用于调整已有出站，ipv4 适用于 IPv4 地址或域名，ipv6 适用于 IPv6 地址。dual 仅适合未绑定单个 IP 的双栈落地机。
切换影响共用该出站的所有节点，保留密钥和配对。list 查看 WireGuard 入站和出站。

HOST 填落地机自己的 IPv4、IPv6 或域名，须能从线路机访问。同一节点有多个对端时，导出须指定对端公钥。
link 导出的配对链接供 xrayctl 线路机使用。profile 导出标准 WireGuard 配置模板，私钥在对应客户端本机填写。
system 由 Linux 创建可供 SOCKS5 监听的 WireGuard 接口，可在安装 Xray 前使用。线路机运行 key，
落地机运行 listen，提供线路机公钥和落地机自己的 IP 或域名。线路机用 connect 导入生成的 wireguard-system:// 链接。
HELP
            ;;
        add)
            cat <<'HELP'
用法：bash xrayctl.sh add TAG --json FILE [--host HOST] [--disabled]
用法：bash xrayctl.sh add TAG --protocol PROTOCOL [--port PORT] [--listen IP] [--host HOST] [--user NAME] [--disabled]

限制入站ip或域名
  --listen 绑定本机 IPv4 或 IPv6，仅接受该 IP 上的连接。默认 127.0.0.1，端口默认 443。
  客户端入站不接受 0.0.0.0、:: 或 IPv4 映射的 IPv6。IPv6 直接填写，无需方括号。
  分享链接默认使用监听 IP，回环 TLS 默认用证书域名。--host 可指定同版本 IP 或域名。
限制出网ip
  普通直连使用监听 IP 出网，回环监听只限定 IP 版本。自定义路由与线路机上游保持原样。

用 --json 导入客户端节点时，在文件内设置 listen。Unix 套接字不受 IP 选择影响。
VLESS、Trojan、VMess TLS 需要 --cert NAME --domain DOMAIN。
传输层用 --transport {raw|ws|grpc}，VLESS 另支持 xhttp。
WS 和 XHTTP 可用 --path PATH（以 / 开头），gRPC 可用 --service-name NAME（默认节点名）。
--vision 适用于 VLESS RAW。REALITY 使用 --security reality --target TLS_DOMAIN[:PORT]，自动启用 Vision。
Shadowsocks 2022 使用 --protocol shadowsocks，自动生成服务器密钥和用户密钥。
SOCKS5、HTTP 客户端入站模板只支持原生明文代理，默认监听回环。在可信网络使用其他地址时需 --allow-cleartext。
HELP
            ;;
        edit)
            printf '%s\n' '用法：bash xrayctl.sh edit TAG [--json FILE] [--host HOST] [--port PORT] [--listen IP] [--bind-egress] [--path PATH] [--service-name NAME] [--allow-cleartext]' \
                '限制入站ip或域名' \
                '  --listen 绑定本机 IPv4 或 IPv6，并同步更新链接地址。NAT 或域名请同时指定 --host。' \
                '  单独使用 --host 只修改链接中的同版本 IP 或域名，保留监听和出网设置。' \
                '限制出网ip' \
                '  独立节点普通直连跟随 --listen 出网。旧节点单独用 --bind-egress 绑定现有监听 IP，保留链接。' \
                '  回环仅限定出网 IP 版本。--bind-egress 不适用于线路机、落地机或自定义路由。' \
                '将明文 SOCKS5 或 HTTP 代理移出回环地址时，需用 --allow-cleartext 确认使用可信网络。'
            ;;
        list)
            printf '%s\n' '用法：bash xrayctl.sh list' \
                '限制入站ip或域名 · listen 和 listen_family 显示监听地址和 IP 版本。链接地址见 wizard inspect TAG 的 host。' \
                '限制出网ip · egress_family 和 egress_ip 显示普通直连限制。回环只显示 IP 版本。线路机请核对落地机。'
            ;;
        info) printf '用法：bash xrayctl.sh info TAG [--show-secret]\n' ;;
        delete|enable|disable) printf '用法：bash xrayctl.sh %s TAG\n' "$topic" ;;
        url)
            printf '%s\n' '用法：bash xrayctl.sh url TAG USER [--base64|--mihomo]' \
                '默认输出标准分享链接。' \
                '--mihomo 用于 VLESS，保留 vless://，将服务器地址和端口做 Base64 编码。' \
                '--base64 将整条标准分享链接编码为 Base64 文本。'
            ;;
        qr) printf '%s\n' '用法：bash xrayctl.sh qr TAG USER' '同时输出标准分享链接和二维码。' ;;
        user)
            printf '%s\n' '用法：bash xrayctl.sh user list [TAG]' \
                '用法：bash xrayctl.sh user {add|delete|enable|disable} TAG USER' \
                '省略 TAG 时按成员列出关联账号，未关联的同名账号各自列出。指定 TAG 时仅列出该节点的账号。'
            ;;
        member)
            cat <<'HELP'
用法：bash xrayctl.sh member list
      member add NAME [--remark 备注] | member remark NAME 备注
      member {show|delete|enable|disable} NAME
      member {bind|unbind} NAME TAG USER
      member provision NAME [--text] TAG [TAG ...]
成员名采用节点名规则。批量启停作用于所有关联账号，删除成员前先解绑。
批量创建时加 --text 可按字段阅读结果。
HELP
            ;;
        traffic)
            cat <<'HELP'
用法：bash xrayctl.sh traffic {enable|disable|status|collect|speed|history|gaps}
      traffic billing-day [1-31]
      traffic {month|members|nodes|accounts} [YYYY-MM]
      traffic {member NAME|node TAG} [YYYY-MM]
按服务器本地时间每小时保存。默认每月 1 日零点结算，遇短月取月末。
billing-day 不加参数查看月结日，修改后在下一结算日切换账期。
YYYY-MM 按账期起始月份查询，省略时查看当前账期。speed 每两秒刷新，按 q 退出。
HELP
            ;;
        outbound)
            printf '%s\n' '用法：bash xrayctl.sh outbound {add|edit} TAG {--json FILE|--type direct|--type block}' \
                '用法：bash xrayctl.sh outbound add TAG --exit-link FILE' \
                '用法：bash xrayctl.sh outbound {delete|default} TAG' '用法：bash xrayctl.sh outbound list [TAG]' \
                '用法：bash xrayctl.sh outbound remove-upstream [TAG]' \
                '用 --exit-link 从权限不宽于 600 的单行链接文件添加落地机，不修改现有节点路由。' \
                '用 wizard route NODE TAG 为节点选择此出站。多个节点可选择同一出站，编辑或删除出站会影响所有共用节点。' \
                'remove-upstream 删除指定的落地出站，并阻断原本发往该出站的流量。省略 TAG 时使用 upstream。'
            ;;
        route)
            printf '%s\n' '用法：bash xrayctl.sh route {list|add --json FILE|edit INDEX --json FILE|delete INDEX|move INDEX TO}'
            ;;
        dns) printf '用法：bash xrayctl.sh dns {show|edit --json FILE}\n' ;;
        config) printf '用法：bash xrayctl.sh config {show [--show-secret]|import --json FILE|recover}\n' ;;
        cert)
            printf '%s\n' '用法：bash xrayctl.sh cert list' \
                '用法：bash xrayctl.sh cert import NAME --chain FILE --key FILE' \
                '用法：bash xrayctl.sh cert issue DOMAIN --email EMAIL [--name NAME]' \
                '用法：bash xrayctl.sh cert renew [--dry-run]' \
                '用法：bash xrayctl.sh cert sync' \
                '用法：bash xrayctl.sh cert track DOMAIN' \
                'issue 使用 Certbot 独立验证，请将域名解析到本机并预留公网 TCP 80。' \
                '数字菜单 6 → 3 可签发、导入证书，并为使用中的证书启用自动续期。' \
                'renew 检查 Certbot 续期并同步自动管理的证书。sync 直接应用 Certbot 已续期的证书。' \
                'track 按域名导入并接管一键部署签发的 Certbot 证书。'
            ;;
        firewall)
            printf '%s\n' '用法：bash xrayctl.sh firewall {show|remove --yes}' \
                '用法：bash xrayctl.sh firewall apply PORT --allow CIDR [--allow CIDR]' \
                '用法：bash xrayctl.sh firewall wireguard show PORT' \
                '用法：bash xrayctl.sh firewall wireguard apply PORT --allow IP/CIDR [--allow IP/CIDR]' \
                '用法：bash xrayctl.sh firewall wireguard remove PORT --yes' \
                'wireguard 管理指定 UDP 端口的本机临时来源限制。重启或防火墙重载后请核对。'
            ;;
        log) printf '用法：bash xrayctl.sh log [--lines N] [--follow]\n' ;;
        restore) printf '用法：bash xrayctl.sh restore BACKUP_ID\n' ;;
        core) printf '用法：bash xrayctl.sh core {version|help|uuid|x25519|vlessenc} [参数]\n' ;;
        key) printf '用法：bash xrayctl.sh key {x25519|password|shortid}\n' ;;
        port) printf '用法：bash xrayctl.sh port PORT\n' ;;
        help) printf '用法：bash xrayctl.sh help [命令]\n' ;;
        menu|version|doctor|start|stop|restart|status|test|backup|backups|rollback|uuid)
            printf '用法：bash xrayctl.sh %s\n' "$topic"
            ;;
        *) usage_error "未知命令 $topic" ;;
    esac
}

command_name() {
    case "$1" in
        h) printf 'help\n' ;;
        m) printf 'menu\n' ;;
        v) printf 'version\n' ;;
        a) printf 'add\n' ;;
        ls) printf 'list\n' ;;
        i) printf 'info\n' ;;
        e) printf 'edit\n' ;;
        d) printf 'delete\n' ;;
        s) printf 'status\n' ;;
        t) printf 'test\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}

doctor() {
    local utility location system_label=
    if [[ -r /etc/os-release ]]; then
        system_label=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release)
        system_label=${system_label#\"}
        system_label=${system_label%\"}
    fi
    printf '系统：%s / %s\n' "$(uname -m)" "${system_label:-$(uname -s)}"
    for utility in bash jq curl unzip systemctl runuser openssl ss nft certbot qrencode; do
        location=$(command -v -- "$utility") || location=未安装
        printf '%s: %s\n' "$utility" "$location"
    done
    if [[ -f $STATE ]]; then printf '管理状态：存在\n'; else printf '管理状态：无\n'; fi
    if [[ -f $JOURNAL || -f $UPDATE_JOURNAL ]]; then
        printf '中断事务：True\n'
    else
        printf '中断事务：False\n'
    fi
    if [[ -f $CONFIG ]]; then printf '运行配置：True\n'; else printf '运行配置：False\n'; fi
}

require_no_arguments() {
    local name=$1
    shift
    (( $# == 0 )) || usage_error "用法：bash xrayctl.sh $name"
}

install_or_update() {
    local action=$1 component= option version= archive= digest=
    shift
    if [[ $action == update ]]; then
        component=${1:-}
        [[ $component == core || $component == geo ]] ||
            usage_error '用法：bash xrayctl.sh update {core|geo} --version TAG'
        shift
    fi
    while (( $# )); do
        option=$1
        local value
        if [[ $option == *=* ]]; then
            value=${option#*=}
            option=${option%%=*}
            shift
        else
            (( $# >= 2 )) || usage_error "$option 缺少参数"
            value=$2
            shift 2
        fi
        case "$option" in
            --version) version=$value ;;
            --archive) archive=$value ;;
            --sha256) digest=$value ;;
            *) usage_error "未知选项 $option" ;;
        esac
    done
    [[ -n $version ]] || usage_error '请用 --version 指定固定内核版本'
    if [[ $action == install ]]; then
        install_core "$version" "$archive" "$digest"
    else
        update_core "$component" "$version" "$archive" "$digest"
    fi
}

show_logs() {
    local lines=50
    local -a flags=()
    while (( $# )); do
        case "$1" in
            --follow) flags=(-f); shift ;;
            --lines)
                (( $# >= 2 )) || usage_error '--lines 缺少行数'
                lines=$2
                shift 2
                ;;
            --lines=*) lines=${1#*=}; shift ;;
            *) usage_error "未知选项 $1" ;;
        esac
    done
    [[ $lines =~ ^0*([0-9]{1,5})$ ]] &&
        (( 10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 10000 )) ||
        die '日志行数范围 1–10000'
    journalctl -u xray.service --no-pager -n "$((10#$lines))" "${flags[@]}"
}

menu_arguments() {
    local input=$1 index character word= quote= active=no
    menu_args=()
    for (( index=0; index<${#input}; index++ )); do
        character=${input:index:1}
        if [[ $character == \\ && $quote != "'" ]]; then
            index=$((index + 1))
            (( index < ${#input} )) || return 1
            word+=${input:index:1}
            active=yes
        elif [[ -n $quote ]]; then
            if [[ $character == "$quote" ]]; then
                quote=
            else
                word+=$character
            fi
        elif [[ $character == "'" || $character == '"' ]]; then
            quote=$character
            active=yes
        elif [[ $character == [[:space:]] ]]; then
            if [[ $active == yes ]]; then
                menu_args+=("$word")
                word=
                active=no
            fi
        else
            word+=$character
            active=yes
        fi
    done
    [[ -z $quote ]] || return 1
    if [[ $active == yes ]]; then
        menu_args+=("$word")
    fi
}

menu_heading() {
    local title=$1 path=${2:-} rows columns
    menu_columns=80
    if [[ -t 0 ]] && read -r rows columns < <(stty size 2>/dev/null) &&
       [[ $columns =~ ^[1-9][0-9]*$ ]] && (( columns < menu_columns )); then
        menu_columns=$columns
    fi
    if [[ -z ${menu_output:-} ]]; then printf '\n'; fi
    if [[ -n $path ]]; then menu_text "$path" 0 '' '' "${menu_muted:-}"; fi
    menu_text "$title" 0 '' '' "${menu_accent:-}"
    menu_rule
}

menu_rule() {
    local rule
    printf -v rule '%*s' "${menu_columns:-80}" ''
    printf '%s%s%s\n' "${menu_muted:-}" "${rule// /─}" "${menu_reset:-}"
}

menu_clear_screen() {
    if [[ -n ${menu_output:-} ]]; then printf '\033[2J\033[H'; fi
}

menu_screen() {
    menu_clear_screen
    menu_heading "$1" "${menu_path:-}"
}

menu_text() {
    local line=$1 indent=$2 prefix=$3 continuation=${4:-$3} style=${5:-}
    local available=$(( ${menu_columns:-80} - indent )) width low high middle segment ascii_tail probe=中
    if (( ${#probe} != 1 )); then
        local -x LC_ALL=C.UTF-8 2>/dev/null
    fi
    if (( available < 2 )); then available=2; fi
    # Bash slices by character in a UTF-8 locale, while wc measures terminal columns.
    while (( ${#probe} == 1 && ${#line} * 2 > available )); do
        width=$(printf '%s' "$line" | wc -L)
        if (( width <= available )); then break; fi
        low=1
        high=${#line}
        while (( low < high )); do
            middle=$(((low + high + 1) / 2))
            width=$(printf '%s' "${line:0:middle}" | wc -L)
            if (( width <= available )); then low=$middle; else high=$((middle - 1)); fi
        done
        if (( low > 1 )) && [[ ${line:low:1} == [，。！？；：、）】] ]]; then low=$((low - 1)); fi
        segment=${line:0:low}
        if [[ ${line:low:1} == [a-zA-Z0-9] ]]; then
            ascii_tail=${segment##*[!a-zA-Z0-9]}
            if (( ${#ascii_tail} < low )); then low=$((low - ${#ascii_tail})); fi
        fi
        segment=${line:0:low}
        printf '%s%s%s%s\n' "$prefix" "$style" "${segment%"${segment##*[! ]}"}" "${menu_reset:-}"
        line=${line:low}
        line=${line#"${line%%[! ]*}"}
        prefix=$continuation
    done
    printf '%s%s%s%s\n' "$prefix" "$style" "$line" "${menu_reset:-}"
}

menu_item() {
    local number=$1 label=$2 description=${3:-} badge prefix continuation
    printf -v badge '[%d]' "$number"
    printf -v prefix '  %s%-4s%s%s│%s ' "${menu_accent:-}" "$badge" "${menu_reset:-}" \
        "${menu_muted:-}" "${menu_reset:-}"
    printf -v continuation '      %s│%s ' "${menu_muted:-}" "${menu_reset:-}"
    menu_text "$label" 8 "$prefix" "$continuation" "${menu_label:-}"
    if [[ -n $description ]]; then menu_text "$description" 8 "$continuation"; fi
}

menu_read() {
    local label_text=$1 remember=no
    local -a editing=()
    shift
    if [[ $1 == --remember ]]; then remember=yes; shift; fi
    if [[ -t 0 ]]; then
        editing=(-e)
        if terminal_color_enabled 2 && [[ -n ${menu_accent:-} ]]; then
            # Mark colour escapes as zero-width so Readline can position the cursor.
            label_text=$'\001'"$menu_accent"$'\002'"$label_text"$'\001'"$menu_reset"$'\002'
        fi
    fi
    if ! read -r "${editing[@]}" -p "$label_text " "$@"; then
        menu_eof=yes
        return 1
    fi
    # Only explicitly marked settings enter this process's Readline history.
    if [[ -t 0 && $remember == yes && $# == 1 && -n ${!1} && ${!1} != *://* && ${!1} != *[[:cntrl:]]* ]]; then
        history -s -- "${!1}" || true
    fi
}

menu_confirm() {
    local menu_accent=${menu_warn:-}
    local -n confirmed=$2
    while menu_read "$@"; do
        case ${confirmed,,} in
            yes) confirmed=yes; return 0 ;;
            ''|n|no|0) confirmed=no; return 0 ;;
            *) print_error '请输入 yes 确认，或按 Enter 取消。' ;;
        esac
    done
    return 1
}

# CLI validators can exit. Isolate them so an invalid answer only repeats its field.
menu_validate_field() (
    case "$1" in
        port) require_port "$2" ;;
        tag|service-name) require_tag "$2" ;;
        path) require_transport_path "$2" ;;
        target) reality_target_port "$2" >/dev/null ;;
        domain) deployment_domain_valid "$2" || die '请输入完整的 TLS 域名' ;;
        email) certificate_email_valid "$2" || die '请输入有效邮箱' ;;
        version) require_core_version "$2" ;;
        period) require_traffic_period "$2" ;;
        probe) require_probe_url "$2" ;;
        json) load_private_json "$2" >/dev/null ;;
        listen) require_ip "$2" ;;
        client-ip) require_client_ip "$2" ;;
        client-host) require_client_host "$3" "$2" ;;
        connect|advertise)
            [[ $1 == advertise && $2 == localhost ]] || wireguard_host_valid "$2" || die '请输入有效的 IP 或域名'
            ;;
        tunnel)
            require_ip "$2"
            if [[ $2 == *%* ]] || ! private_network_prefix "$2" >/dev/null; then die '请填写加密隧道的私网 IP'; fi
            ;;
        wireguard) wireguard_host_valid "$2" || die '请输入有效的落地机 IP 或域名' ;;
        *) die "未知输入类型：$1" ;;
    esac
)

# A blank value without a default is returned to the caller (cancel or optional).
menu_read_field() {
    local -n field_value=$1
    local field_prompt=$2 kind=$3 fallback=${4:-}
    while menu_read "$field_prompt" --remember field_value; do
        if [[ ${5:-} == zero && $field_value == 0 ]]; then field_value=; return 0; fi
        field_value=${field_value:-$fallback}
        if [[ -z $field_value ]] || menu_validate_field "$kind" "$field_value"; then return 0; fi
    done
    return 1
}

IFS= read -r -d '' MENU_PICK_FILTER <<'JQ' || true
def menu_rows($offset; $limit; rows):
  limit($limit; foreach rows as $row (0; . + 1; select(. > $offset) | $row));
def menu_next_tag($base):
  . as $tags
  | first(($base, (range(2; ($tags | length) + 2) | "\($base)-\(.)")) as $candidate
    | select(($tags | index($candidate)) == null) | $candidate);
JQ

menu_read_new_tag() {
    local -n new_tag_value=$1
    local prompt=$2 collection=$3 suggested=$4 entered
    if [[ -e $STATE || -L $STATE ]]; then
        suggested=$(node_jq "$MENU_PICK_FILTER$ACCOUNT_FILTERS"'
            if $collection == "members" then (.members // {} | keys)
            elif $collection == "users" then [account_rows | .user] + (.members // {} | keys)
            else .config[$collection] | map(.tag) end
            | menu_next_tag($base)
        ' -r --arg collection "$collection" --arg base "$suggested" "$STATE") || return 1
    fi
    while menu_read "$prompt [$suggested]（0 返回）：" --remember entered; do
        [[ $entered != 0 ]] || return 2
        entered=${entered:-$suggested}
        (require_tag "$entered") || continue
        if [[ $collection != users && -f $STATE ]] && jq -e --arg name "$entered" --arg collection "$collection" '
            if $collection == "members" then .members[$name] != null
            else any(.config[$collection][]; .tag == $name) end
        ' "$STATE" >/dev/null; then
            print_error "${prompt}已存在，请换一个名称。"
            continue
        fi
        new_tag_value=$entered
        return 0
    done
    return 1
}

# Compact picker rows keep both ends of long names and descriptions visible.
menu_pick_fit() {
    local line=${1//[[:cntrl:]]/?} columns=$2 width low high mid edge length probe=中
    if (( ${#probe} != 1 )); then local -x LC_ALL=C.UTF-8; fi
    if (( ${#line} * 2 <= columns )) || (( $(wc -L <<< "$line") <= columns )); then
        printf '%s' "$line"
        return
    fi
    if (( columns < 3 )); then printf '…'; return; fi
    length=${#line}
    low=0 high=$((length - 1))
    while (( low < high )); do
        mid=$(((low + high + 1) / 2))
        edge=$((length - mid / 2))
        width=$(wc -L <<< "${line:0:$(((mid + 1) / 2))}…${line:edge}")
        if (( width <= columns )); then low=$mid; else high=$((mid - 1)); fi
    done
    edge=$((length - low / 2))
    printf '%s…%s' "${line:0:$(((low + 1) / 2))}" "${line:edge}"
}

menu_pick_footer() {
    local previous=$1 following=$2 create=$3 piece line= combined number=1
    local -a controls=()
    shift 3
    for piece; do
        controls+=("[$number] $piece")
        number=$((number + 1))
    done
    controls+=('[0] 返回')
    if [[ $previous == yes ]]; then controls+=('[p] 上一页'); fi
    if [[ $following == yes ]]; then controls+=('[n] 下一页'); fi
    if [[ -n $create ]]; then controls+=("[a] $create"); fi
    for piece in "${controls[@]}"; do
        piece=$(menu_pick_fit "$piece" "$((menu_columns - 2))")
        combined=${line:+$line  }$piece
        if [[ -n $line ]] && (( $(wc -L <<< "$combined") > menu_columns - 2 )); then
            printf '  %s\n' "$line"
            line=$piece
        else
            line=$combined
        fi
    done
    printf '  %s\n' "$line"
}

# Providers receive an offset and a limit, and return key, label and optional detail as TSV.
# The extra row tells the picker whether another page is available.
# Shortcuts reserve the first numbers on every page. Return 4 with the chosen
# shortcut number so even a node named "1" is unambiguous.
menu_pick_page() {
    local -n picked_value=$1
    local title=$2 empty_message='没有可选择的项目。' guide= create= provider
    local page_size offset=0 rows status choice index name detail notice='' terminal_rows terminal_cols inspect=''
    local menu_columns=80 reserved=5 path=${menu_path:-} previous following combined probe=中
    local -a entries=() shortcuts=() footer_lines guide_lines=() fullwidth=(０ １ ２ ３ ４ ５ ６ ７ ８ ９)
    shift 2
    while :; do
        case "$1" in
            --empty) empty_message=$2; shift 2 ;;
            --guide) guide=$2; shift 2 ;;
            --create) create=$2; shift 2 ;;
            --shortcut) shortcuts+=("$2"); shift 2 ;;
            --inspect) inspect=$2; shift 2 ;;
            *) break ;;
        esac
    done
    provider=$1
    shift
    if (( ${#probe} != 1 )); then local -x LC_ALL=C.UTF-8; fi
    read -r terminal_rows terminal_cols < <(stty size 2>/dev/null) || true
    [[ $terminal_rows =~ ^[1-9][0-9]*$ ]] || terminal_rows=24
    if [[ $terminal_cols =~ ^[1-9][0-9]*$ ]] && (( terminal_cols < menu_columns )); then
        menu_columns=$terminal_cols
    fi
    if (( terminal_rows < 15 )); then path=; fi
    if [[ -n $path ]]; then reserved=$((reserved + 1)); fi
    if [[ -n $guide && $terminal_rows -ge 30 ]]; then
        mapfile -t guide_lines <<< "$guide"
    fi
    mapfile -t footer_lines < <(menu_pick_footer yes yes "$create" "${shortcuts[@]}")
    page_size=$(((terminal_rows - reserved - ${#guide_lines[@]} - ${#footer_lines[@]}) / 2))
    if (( page_size < 1 )); then page_size=1; elif (( page_size > 10 )); then page_size=10; fi
    while :; do
        rows=$("$provider" "$offset" "$((page_size + 1))" "$@") || {
            status=$?
            [[ $status == 4 && -z $rows ]] || return 1
        }
        entries=()
        if [[ -n $rows ]]; then mapfile -t entries <<< "$rows"; fi
        if (( ${#entries[@]} == 0 && offset > 0 )); then
            offset=$((offset - page_size))
            continue
        fi
        menu_clear_screen
        if [[ -n $path ]]; then
            printf '%s%s%s\n' "${menu_muted:-}" "$(menu_pick_fit "$path" "$menu_columns")" "${menu_reset:-}"
        fi
        printf '%s%s%s\n' "${menu_accent:-}" "$(menu_pick_fit "$title" "$menu_columns")" "${menu_reset:-}"
        for detail in "${guide_lines[@]}"; do printf '%s\n' "$(menu_pick_fit "$detail" "$menu_columns")"; done
        printf '  第 %s 页\n' "$((offset / page_size + 1))"
        if (( ${#entries[@]} == 0 )); then printf '  %s\n' "$(menu_pick_fit "$empty_message" "$((menu_columns - 2))")"; fi
        for ((index=0; index<${#entries[@]} && index<page_size; index++)); do
            IFS=$'\t' read -r _ name detail <<< "${entries[index]}"
            combined="$name   $detail"
            if [[ -n $detail ]] && (( $(wc -L <<< "$combined") <= menu_columns - 8 )); then
                menu_item "$((index + 1 + ${#shortcuts[@]}))" "$combined"
            else
                name=$(menu_pick_fit "$name" "$((menu_columns - 8))")
                detail=$(menu_pick_fit "$detail" "$((menu_columns - 8))")
                menu_item "$((index + 1 + ${#shortcuts[@]}))" "$name" "$detail"
            fi
        done
        menu_rule
        previous=no following=no
        if (( offset > 0 )); then previous=yes; fi
        if (( ${#entries[@]} > page_size )); then following=yes; fi
        menu_pick_footer "$previous" "$following" "$create" "${shortcuts[@]}"
        if [[ -n $notice ]]; then print_error "$(menu_pick_fit "$notice" "$((menu_columns - 6))")"; notice=; fi
        menu_read 'xrayctl>' choice || return 1
        for index in "${!fullwidth[@]}"; do choice=${choice//"${fullwidth[index]}"/$index}; done
        case "$choice" in
            ''|0|00|q|exit|quit) return 2 ;;
            p|P) if (( offset > 0 )); then offset=$((offset - page_size)); continue; fi ;;
            n|N) if (( ${#entries[@]} > page_size )); then offset=$((offset + page_size)); continue; fi ;;
            a|A) if [[ -n $create ]]; then return 3; fi ;;
            [1-9]|[1-9][0-9])
                index=$((10#$choice - 1 - ${#shortcuts[@]}))
                if (( index < 0 )); then picked_value=$choice; return 4; fi
                if (( index < page_size && index < ${#entries[@]} )); then
                    picked_value=${entries[index]%%$'\t'*}
                    if [[ -n $inspect ]]; then
                        "$inspect" "$picked_value" || return 1
                        continue
                    fi
                    return 0
                fi
                ;;
        esac
        notice='请选择本页列出的操作。'
    done
}

menu_local_ip_rows() {
    local offset=$1 limit=$2
    local -a rows=()
    if [[ -n $3 ]]; then
        mapfile -t rows <<< "$3"
        if (( offset < ${#rows[@]} )); then printf '%s\n' "${rows[@]:offset:limit}"; fi
    fi
}

menu_pick_local_ip() {
    local destination=$1 purpose=$2 filter=${3:-} interfaces candidate device family scope description rows=
    if ! interfaces=$(LC_ALL=C ip -o address show up 2>/dev/null); then
        print_error '无法读取本机网卡地址。'
        return 3
    fi
    while IFS=$'\t' read -r candidate device family scope; do
        [[ -n $candidate ]] || continue
        if [[ -n $filter && $filter != "$family" ]]; then continue; fi
        if [[ $purpose != listen && $purpose != client-ip && $scope != global ]]; then continue; fi
        if [[ $purpose == tunnel ]] && ! private_network_prefix "$candidate" >/dev/null; then continue; fi
        description="$family · $device"
        if [[ $scope == host ]]; then description+=' · 仅本机'; fi
        printf -v rows '%s%s\t%s\t%s\n' "$rows" "$candidate" "$candidate" "$description"
    done < <(LC_ALL=C awk '
        $3 == "inet" || $3 == "inet6" {
            scope = ""
            usable = 1
            for (i = 5; i <= NF; i++) {
                if ($i == "scope") scope = $(i+1)
                if ($i ~ /^(tentative|dadfailed|deprecated)$/) usable = 0
            }
            if (!usable || (scope != "global" && scope != "host")) next
            split($4, address, "/")
            device = $2
            sub(/@.*/, "", device)
            family = ($3 == "inet" ? "IPv4" : "IPv6")
            printf "%s\t%s\t%s\t%s\n", address[1], device, family, scope
        }
    ' <<< "$interfaces")
    menu_pick_page "$destination" '选择本机 IP' --empty '未找到可用的本机 IP，按 0 返回。' \
        menu_local_ip_rows "${rows%$'\n'}"
}

menu_read_local_address() {
    local prompt=$1 purpose=$3 entered selected filter
    local -n result_address=$2
    while :; do
        filter=
        if [[ $purpose == client-ip ]]; then
            menu_text '限制入站ip或域名 · 先选本机监听 IP。输入 4 选 IPv4，6 选 IPv6，i 查看全部，也可直接填 IP。' 0 ''
        elif [[ $purpose == client-host ]]; then
            menu_text '限制入站ip或域名 · 填写分享链接中的地址。域名由客户端解析，不作访问限制。输入 i 可选本机 IP。' 0 ''
        else
            menu_text '[i] 查询并选择本机 IP，也可直接输入地址。' 0 ''
        fi
        menu_read "$prompt" --remember entered || return 1
        if [[ $purpose == client-ip && $entered == [46] ]]; then
            filter=IPv$entered
        elif [[ $entered != i && $entered != I ]]; then
            if [[ -n $entered && ! ( $entered == 0 && ( ${4:-} == zero || $purpose == client-* ) ) ]]; then
                menu_validate_field "$purpose" "$entered" "${4:-}" || continue
            fi
            result_address=$entered
            return 0
        elif [[ $purpose == client-host ]]; then
            if [[ $4 == *:* ]]; then filter=IPv6; else filter=IPv4; fi
        fi
        if menu_pick_local_ip selected "$purpose" "$filter"; then
            menu_validate_field "$purpose" "$selected" "${4:-}" || continue
            printf '已选择本机 IP %s。\n' "$selected"
            result_address=$selected
            return 0
        else
            case $? in 2|3) ;; *) return 1 ;; esac
        fi
    done
}

menu_client_host() {
    local -n client_host=$1
    local ip=$2
    menu_read_local_address "客户端连接地址（同版本 IP 或域名，0 返回）[$ip]：" client_host client-host "$ip" || return 1
    client_host=${client_host:-$ip}
}

menu_direct_hint() {
    local ip=$1 family=IPv4
    if [[ $ip == *:* ]]; then family=IPv6; fi
    if ip_is_loopback "$ip"; then
        printf '限制出网ip · 普通直连仅使用 %s，源地址由系统选择。\n' "$family"
    else
        printf '限制出网ip · 普通直连仅使用 %s，源地址为 %s。\n' "$family" "$ip"
    fi
}

menu_client_summary() {
    local ip=$1 host=$2 role=$3 family=IPv4
    if [[ $ip == *:* ]]; then family=IPv6; fi
    printf '限制入站ip或域名 · 仅 %s，监听 %s，链接地址 %s。\n' "$family" "$ip" "$host"
    if [[ $role == relay ]]; then
        printf '限制出网ip · 出网 IP 由落地机决定，修改线路机监听 IP 不会改变出口。\n'
    else
        menu_direct_hint "$ip"
    fi
    if deployment_domain_valid "$host"; then
        printf '请确认该域名指向此入口，避免客户端解析到其他 IP。\n'
    fi
}

menu_show_local_ips() {
    local selected
    if menu_pick_local_ip selected listen; then
        menu_screen '本机 IP'
        printf '%s\n' "$selected"
    else
        case $? in 2) return 0 ;; 3) ;; *) return 1 ;; esac
    fi
    menu_read '按 Enter 返回：' selected
}

menu_tls_transport() {
    local protocol=$1 default_vision=$2 preset=${4:-} transport= path service_name answer
    local -n transport_options=$3
    if [[ $preset == xhttp ]]; then
        transport=4
    else
        menu_screen '传输方式'
        menu_item 1 RAW
        menu_item 2 WebSocket
        menu_item 3 gRPC
        if [[ $protocol == vless ]]; then menu_item 4 XHTTP; fi
        menu_rule
        menu_item 0 返回
    fi
    while :; do
        if [[ -z $transport ]]; then
            menu_read '传输方式 [1]：' transport || return 1
        fi
        case "${transport:-1}" in
            1)
                if [[ $protocol == vless ]]; then
                    while :; do
                        menu_read "启用 Vision？[默认 $default_vision]：" answer || return 1
                        answer=${answer:-$default_vision}
                        case ${answer,,} in
                            y|yes) transport_options+=(--vision); break ;;
                            n|no) break ;;
                            0) return 2 ;;
                            *) print_error '请输入 yes 或 no。' ;;
                        esac
                    done
                fi
                return 0
                ;;
            2|4)
                if [[ $transport != 4 || $protocol == vless ]]; then
                    menu_read_field path '传输路径（以 / 开头）[/]：' path / || return 1
                    if [[ $transport == 2 ]]; then transport=ws; else transport=xhttp; fi
                    transport_options+=(--transport "$transport" --path "$path")
                    return 0
                fi
                ;;
            3)
                menu_read_field service_name 'gRPC 服务名 [节点名]：' tag || return 1
                transport_options+=(--transport grpc)
                [[ -z $service_name ]] || transport_options+=(--service-name "$service_name")
                return 0
                ;;
            0) return 2 ;;
        esac
        print_error '请选择列出的传输方式。'
        transport=
    done
}

menu_add_protocol() {
    local protocol=$1 security=${2:-tls} preset=${3:-} name port address cert domain= host= answer target result
    local -a args transport_args=()
    menu_screen '节点设置'
    if menu_read_new_tag name '节点名' inbounds node1; then :; else [[ $? == 2 ]]; return; fi
    menu_read_field port '端口 [443]：' port 443 || return 1
    menu_read_local_address '客户端监听 IP（0 返回）[127.0.0.1]：' address client-ip || return 1
    [[ $address != 0 ]] || return 0
    address=${address:-127.0.0.1}
    args=(--protocol "$protocol" --port "$port" --listen "$address")
    case "$protocol/$security" in
        vless/reality)
            menu_read_field target 'REALITY 目标 TLS 域名（可附端口，留空返回）：' target || return 1
            [[ -n $target ]] || return 0
            args+=(--security reality --target "$target")
            ;;
        shadowsocks/*) ;;
        socks/*|http/*)
            if ! ip_is_loopback "$address"; then
                menu_confirm '只在可信网络中使用明文代理？[yes/N]：' answer || return 1
                [[ $answer == yes ]] || return 0
                args+=(--allow-cleartext)
            fi
            ;;
        *)
            menu_tls_transport "$protocol" no transport_args "$preset" || {
                result=$?
                [[ $result == 2 ]]
                return
            }
            menu_read_field domain 'TLS 域名（留空返回）：' domain || return 1
            [[ -n $domain ]] || return 0
            menu_pick_certificate cert domain editable || {
                result=$?
                [[ $result == 2 ]]
                return
            }
            args+=("${transport_args[@]}" --cert "$cert" --domain "$domain")
            ;;
    esac
    if ! client_uses_local_tls "$address" "$domain"; then
        menu_client_host host "$address" || return 1
        [[ $host != 0 ]] || return 0
        args+=(--host "$host")
    fi
    menu_client_summary "$address" "${host:-$domain}" add
    menu_confirm '确认创建？[yes/N]：' answer || return 1
    if [[ $answer == yes ]]; then
        menu_deploy_wizard add "$name" "$protocol" "${host:-$domain}" "${args[@]}"
    fi
}

menu_add() {
    menu_page '创建节点 · 选择协议' '返回' \
        'VLESS + TLS|menu_add_protocol vless' \
        'VLESS REALITY + Vision|menu_add_protocol vless reality' \
        'Shadowsocks 2022|menu_add_protocol shadowsocks' \
        'Trojan + TLS|menu_add_protocol trojan' \
        'VMess + TLS|menu_add_protocol vmess' \
        'SOCKS5|menu_add_protocol socks' \
        'HTTP|menu_add_protocol http' \
        'VLESS + XHTTP + TLS|menu_add_protocol vless tls xhttp'
}

menu_empty_list() {
    local subject=$1 context=$2 classifier=个 deployment=no choice
    case $subject in
        落地机|落地节点的对端) classifier=台 ;;
        路由规则) classifier=条 ;;
        证书|备份) classifier=份 ;;
    esac
    menu_screen "列出$subject"
    printf '\n  0 %s%s\n' "$classifier" "$subject"
    if [[ $context == fresh ]]; then
        printf '  首次使用请在运行 systemd 的 Linux 主机上部署 Xray。\n\n'
    elif [[ $subject == 节点 ]]; then
        printf '  当前配置尚未添加入站节点。\n\n'
    fi
    if [[ $context == fresh || $subject == 节点 ]]; then
        deployment=yes
        menu_item 9 一键部署
    fi
    menu_rule
    menu_item 0 返回
    while menu_read 'xrayctl>' choice; do
        case "$deployment/$choice" in
            yes/9|yes/09|yes/９) menu_deploy || return 1; return 0 ;;
            */|*/0|*/00|*/０|*/q|*/exit|*/quit) return 0 ;;
            *) print_error '请选择本页列出的操作。' ;;
        esac
    done
    return 1
}

menu_list_rows() {
    local subject=$1 headers filter input=''
    case $subject in
        节点)
            headers='["节点", "协议", "入站", "监听地址", "直连出网", "端口", "状态"]'
            filter='.[] | [.tag, .protocol, ({"ipv4":"IPv4","ipv6":"IPv6","wildcard":"通配","mapped":"映射"}[.listen_family] // "—"),
                           .listen, ({"ipv4":"IPv4","ipv6":"IPv6"}[.egress_family] // "—"), .port, (.enabled | status)]'
            ;;
        用户)
            headers='["用户", "状态"]'
            filter='.[] | [.user, (.enabled | status)]'
            ;;
        落地机|出站)
            headers='["出站", "协议", "传输", "安全", "目标地址"]'
            filter='.[] | [.tag, .protocol, .streamSettings.network, .streamSettings.security,
                ([((.settings, .settings.servers?[]?, .settings.vnext?[]?) | endpoint), peer_endpoints]
                 | join(", "))]'
            ;;
        路由规则)
            headers='["序号", "目标", "匹配条件"]'
            filter='.[] | [.index, (.rule.outboundTag // (.rule.balancerTag | strings | "负载均衡 " + .) // null),
                (.rule | del(.type, .outboundTag, .balancerTag) | detail)]'
            ;;
        证书)
            headers='["证书", "主体", "到期时间"]'
            input=-Rs
            # cert list prints the name followed by OpenSSL's subject and expiry lines.
            filter='(split("\n") | .[:-1]) as $lines | range(0; $lines | length; 3) as $i
                | [$lines[$i], ($lines[$i + 1] | ltrimstr("subject=")),
                   ($lines[$i + 2] | ltrimstr("notAfter="))]'
            ;;
        备份)
            headers='["备份编号"]'
            input=-Rs
            filter='split("\n") | .[:-1][] | [.]'
            ;;
        'WireGuard 节点与出站')
            headers='["方向", "名称", "状态", "地址"]'
            filter='.[] | if .direction == "inbound" then ["入站", .tag, (.enabled | status),
                    ({address: (.listen // "0.0.0.0"), port} | endpoint)]
                else ["出站", .tag, (if .default then "默认" else "—" end),
                    ([peer_endpoints] | join(", "))] end'
            ;;
        落地节点的对端)
            headers='["序号", "对端公钥", "允许的 IP"]'
            filter='.[] | [.slot, .publicKey, ((.allowedIPs // []) | join(", "))]'
            ;;
    esac
    jq -r ${input:+"$input"} --argjson headers "$headers" '
        def status: if . then "启用" else "禁用" end;
        def endpoint:
            objects | select(.address | type == "string") | .address as $address
            | if .port == null then $address
              elif ($address | contains(":")) then "[\($address)]:\(.port)"
              else "\($address):\(.port)" end;
        def peer_endpoints: .settings.peers?[]? | objects | .endpoint | strings;
        def detail:
            if type == "object" then to_entries | map("\(.key)=\(.value | detail)") | join("; ")
            elif type == "array" then map(detail) | join(", ")
            else tostring end;
        ($headers, ('"$filter"'))
        | map(if . == null or . == "" then "—" else tostring | gsub("[[:cntrl:]]"; "?") end)
        | join("\t")
    '
}

menu_list_table() {
    local subject=$1 table row cell width total separator= i line more probe=中
    local -a rows cells headers widths minimum remaining
    local menu_reset=
    if (( ${#probe} != 1 )); then local -x LC_ALL=C.UTF-8 2>/dev/null; fi
    table=$(menu_list_rows "$subject") || return 1
    mapfile -t rows <<< "$table"
    IFS=$'\t' read -r -a headers <<< "${rows[0]}"
    for i in "${!headers[@]}"; do
        minimum[i]=$(printf '%s' "${headers[i]}" | wc -L)
        widths[i]=${minimum[i]}
    done
    for row in "${rows[@]:1}"; do
        IFS=$'\t' read -r -a cells <<< "$row"
        for i in "${!cells[@]}"; do
            cell=${cells[i]}
            width=${#cell}
            if [[ $cell == *[^\ -~]* ]]; then width=$(printf '%s' "$cell" | wc -L); fi
            if (( width > widths[i] )); then widths[i]=$width; fi
        done
    done
    total=$(( (${#headers[@]} - 1) * 3 ))
    for width in "${widths[@]}"; do total=$((total + width)); done
    for (( i=${#headers[@]}-1; i>=0 && total>${menu_columns:-80}; i-- )); do
        width=$((widths[i] - total + ${menu_columns:-80}))
        if (( width < minimum[i] )); then width=${minimum[i]}; fi
        total=$((total - widths[i] + width))
        widths[i]=$width
    done
    for width in "${widths[@]}"; do
        printf -v cell '%*s' "$width" ''
        separator+=${separator:+─┼─}${cell// /─}
    done
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r -a cells <<< "$row"
        remaining=()
        for i in "${!cells[@]}"; do
            cell=${cells[i]}
            if (( ${#cell} * 2 > widths[i] )); then
                cell=$(menu_columns=${widths[i]} menu_text "$cell" 0 '')
            fi
            remaining[i]=$cell
        done
        more=yes
        while [[ $more == yes ]]; do
            more=no
            for i in "${!remaining[@]}"; do
                line=${remaining[i]%%$'\n'*}
                case ${remaining[i]} in
                    *$'\n'*) remaining[i]=${remaining[i]#*$'\n'}; more=yes ;;
                    *) remaining[i]= ;;
                esac
                if (( i == ${#remaining[@]} - 1 )); then
                    printf '%s\n' "$line"
                else
                    width=${#line}
                    if [[ $line == *[^\ -~]* ]]; then width=$(printf '%s' "$line" | wc -L); fi
                    printf '%s%*s │ ' "$line" "$((widths[i] - width))" ''
                fi
            done
        done
        if [[ -n $separator ]]; then printf '%s\n' "$separator"; separator=; fi
    done
}

format_config_details() {
    jq -r '
        def clean: gsub("[[:cntrl:]]"; "?");
        def caption:
            . as $key | ({
                tag:"名称", protocol:"协议", listen:"监听地址", port:"端口", address:"地址",
                inbounds:"入站", outbounds:"出站", outboundTag:"目标出站", balancerTag:"负载均衡",
                inboundTag:"匹配入站", routing:"路由", rules:"规则", balancers:"负载均衡组", ruleTag:"规则名称",
                type:"类型", domain:"匹配域名", ip:"匹配目标 IP", sourceIP:"匹配来源 IP", source:"匹配来源 IP",
                dns:"DNS", servers:"服务器", hosts:"地址映射", queryStrategy:"查询策略",
                domains:"域名列表", expectIPs:"预期 IP", skipFallback:"跳过备用查询", disableCache:"禁用缓存",
                log:"日志", loglevel:"日志级别", settings:"连接设置", streamSettings:"传输设置",
                network:"网络", security:"安全", serverName:"服务器名称", domainStrategy:"域名策略",
                flow:"流控", method:"加密方式", auth:"认证方式", udp:"允许 UDP",
                clients:"客户端", accounts:"账号", user:"用户", email:"账号标识",
                name:"名称", remark:"备注", enabled:"启用", peers:"对端", endpoint:"对端地址",
                publicKey:"公钥", privateKey:"私钥", secretKey:"密钥", slot:"隧道编号",
                allowedIPs:"允许的 IP", sendThrough:"源地址", password:"密码", pass:"密码", id:"UUID"
            }[$key] // $key) | clean;
        def value:
            if . == null then "未设置"
            elif . == true then "是"
            elif . == false then "否"
            elif . == "***" then "已隐藏"
            elif . == "" then "（空）"
            else tostring | clean end;
        def collection: type == "object" or type == "array";
        def group: collection and length > 0;
        def ordered_fields:
            to_entries | sort_by(.key as $key | (["tag", "protocol", "listen", "port"] | index($key)) // 4);
        def render($indent):
            if type == "object" and length > 0 then
                ordered_fields[] | .value as $value | ($indent + (.key | caption)) as $label
                | if $value | group then $label, ($value | render($indent + "  "))
                  elif $value | collection then $label + "  无"
                  else $label + "  " + ($value | value) end
            elif type == "array" and length > 0 then
                to_entries[] | .value as $value
                | if $value | group then "\($indent)[\(.key + 1)]", ($value | render($indent + "  "))
                  elif $value | collection then $indent + "- 无"
                  else $indent + "- " + ($value | value) end
            elif collection then $indent + "无记录"
            else $indent + value end;
        (if type == "array" and length == 1 and (.[0] | type) == "object" then .[0] else . end)
        | render("")
    ' "$@"
}

menu_detail_result() {
    local kind=$1 output=$2
    case "$kind/$output" in
        host/*) menu_wizard_host_guide "$output" full ;;
        dns/'{}') printf '%s\n' '未设置自定义 DNS。' ;;
        *) format_config_details <<< "$output" ;;
    esac
}

menu_show_result() {
    local title=$1 status=$2 action=$3 term_rows term_cols available offset index used width height choice line
    local page=0 direction=1 first=0 start end previous next pair_tag=${5:-}
    local -a lines=() boundaries=(0)
    mapfile -t lines < <(
        # Keep readable output if sed fails, but never pass raw controls to the terminal.
        { strip_terminal_escapes "$menu_output" || cat -- "$menu_output"; } |
            LC_ALL=C tr -d '\000-\010\013-\037\177' ||
            printf '%s\n' '无法完整显示命令输出，请先核对执行结果。'
    )
    rm -f -- "$menu_output"
    if (( status == 0 && ${#lines[@]} == 0 )); then
        case "$action" in
            deploy) lines=('未收到部署结果。请先在 2 → 1 核对节点，已创建的节点可从 2 → 8 导出链接。') ;;
            url|qr) lines=('未收到分享链接，请检查节点的连接地址和用户状态。') ;;
        esac
    fi
    if [[ ${4:-} == last ]]; then
        direction=-1
        boundaries[0]=${#lines[@]}
    fi
    while :; do
        read -r term_rows term_cols < <(stty size 2>/dev/null) || true
        if [[ ! $term_rows =~ ^[1-9][0-9]*$ ]]; then term_rows=24; fi
        if [[ ! $term_cols =~ ^[1-9][0-9]*$ ]]; then term_cols=80; fi
        available=$((term_rows > 8 ? term_rows - 7 : 1))
        menu_screen "$title"
        if (( status )) && [[ $action != cert-issue ]]; then
            printf '%s执行失败（退出码 %d）%s\n\n' "$menu_bad" "$status" "$menu_reset"
            available=$((available > 2 ? available - 2 : 1))
        elif (( status == 0 && ${#lines[@]} == 0 )); then
            printf '%s操作完成%s\n\n' "$menu_ok" "$menu_reset"
        fi
        offset=${boundaries[page]}
        if [[ $action == table && $status == 0 && ${#lines[@]} -ge 2 ]]; then
            printf '%s\n' "${lines[@]:0:2}"
            first=2
            if (( offset < first )); then offset=$first; fi
            width=$(printf '%s' "${lines[1]}" | wc -L)
            height=$((width > 0 ? 2 * ((width + term_cols - 1) / term_cols) : 2))
            available=$((available > height ? available - height : 1))
        fi
        used=0
        index=$offset
        if (( direction < 0 )); then index=$((index - 1)); fi
        for (( ; index >= first && index < ${#lines[@]}; index += direction )); do
            line=${lines[index]}
            width=$(printf '%s\n' "$line" | wc -L)
            height=$((width > 0 ? (width + term_cols - 1) / term_cols : 1))
            if (( used > 0 && used + height > available )); then break; fi
            used=$((used + height))
        done
        if (( direction > 0 )); then
            start=$offset end=$index
            previous=$((page > 0)) next=$((end < ${#lines[@]}))
        else
            start=$((index + 1)) end=$offset
            previous=$((start > first)) next=$((page > 0))
        fi
        if (( end > start )); then printf '%s\n' "${lines[@]:start:end-start}"; fi
        printf '\n  [0] 返回'
        if (( previous )); then printf '  [p] 上一页'; fi
        if (( next )); then printf '  [n] 下一页'; fi
        if [[ $action == cert-issue ]]; then printf '  [e] 更正域名或邮箱后重试'; fi
        if [[ -n $pair_tag ]]; then printf '  [a] 登记线路机'; fi
        printf '\n'
        menu_read 'xrayctl>' choice || return 1
        case "$choice" in
            ''|0|00|０|q|exit|quit) return 0 ;;
            e|E) if [[ $action == cert-issue ]]; then return 3; fi ;;
            a|A)
                if [[ -n $pair_tag ]]; then
                    menu_pair_wireguard "$pair_tag"
                    return
                fi
                ;;
            n)
                if (( next )); then
                    page=$((page + direction))
                    if (( direction > 0 )); then boundaries[page]=$end; fi
                fi
                ;;
            p)
                if (( previous )); then
                    page=$((page - direction))
                    if (( direction < 0 )); then boundaries[page]=$start; fi
                fi
                ;;
        esac
    done
}

menu_execute() {
    local title=$1 action status=0 arg term_rows term_cols plain_output list_subject= details= next_step= result_page=first
    shift
    action=$(command_name "$1")
    case "$action/${2-}/${3-}/$#" in
        menu///1) return 0 ;;
        list///1) list_subject=节点 ;;
        user/list/*/3) if (require_tag "$3") 2>/dev/null; then list_subject=用户; fi ;;
        outbound/list/*/3|info/*/*/2|info/*/*/3|config/show/*/2|config/show/*/3) details=config ;;
        dns/show/*/2) details=dns ;;
        wizard/host/*/2) details=host ;;
        outbound/list//2) list_subject=出站 ;;
        route/list//2) list_subject=路由规则 ;;
        cert/list//2) list_subject=证书 ;;
        backups///1) list_subject=备份 ;;
        wireguard/list//2) list_subject='WireGuard 节点与出站' ;;
        wireguard/peer/list/4) if (require_tag "$4") 2>/dev/null; then list_subject='落地节点的对端'; fi ;;
        wireguard/key//2) next_step='可在落地机用 1 → 3 登记此公钥。' ;;
        wireguard/peer/add/5)
            if [[ $5 == wireguard://*@* ]]; then
                next_step='WireGuard 配对已完成，可以使用线路机生成的客户端连接链接。'
            else
                next_step='为这个对端选择 1 → 5 导出 xrayctl 配对链接，或选 1 → 6 导出标准 WireGuard 配置模板。'
            fi
            ;;
        wireguard/link/*/4|wireguard/link/*/5) next_step='此配对链接供对应线路机在 9 → 2 配置 WireGuard 上游时导入。' ;;
        wireguard/invite/*/3|wireguard/invite/*/4) next_step='在线路机从 9 → 2 导入待配对链接，再回落地机用 1 → 3 登记回传链接。' ;;
        url/*/*/3|url/--/*/4)
            if [[ $title == '落地机连接链接' ]]; then next_step='此链接供线路机在 9 → 2 配置落地上游时导入。'; fi
            ;;
        wireguard/relay-link//2) next_step='可在部署落地机时填入此线路机配对链接。' ;;
        wireguard/relay-link/*/3) next_step='在落地机用 1 → 3 登记此线路机回传链接。' ;;
        wizard/probe/*/3|wizard/probe/*/4|wizard/relay/*/5|outbound/add/*/5|cert/issue/*/*|cert/renew/*/*) result_page=last ;;
        wireguard/profile/*/4|wireguard/profile/*/5) next_step='在对应设备的 WireGuard 客户端填入这些参数，PrivateKey 使用该设备自己的私钥。' ;;
        wireguard/system/key/3) next_step='复制上面的系统 WireGuard 公钥，在落地机选 1 → 8 → 2。' ;;
        wireguard/system/listen/5|wireguard/system/listen/6)
            result_page=last
            next_step='在线路机从 1 → 8 → 3 粘贴系统配对链接。两端通过隧道互通后，在落地机选 9 → 3 → 2 → 2。'
            ;;
        wireguard/system/connect/4)
            result_page=last
            next_step='确认隧道 IP 能互通后，在落地机选 9 → 3 → 2 → 2。'
            ;;
    esac
    if [[ -n $details || -n $list_subject ]]; then
        for arg; do
            [[ $arg != -- ]] || break
            if [[ $arg == --help || $arg == -h ]]; then
                details= list_subject=
                break
            fi
        done
    fi
    if [[ -n $list_subject ]]; then
        title="列出$list_subject"
        if [[ $(management_state) == fresh ]]; then
            menu_empty_list "$list_subject" fresh
            return
        fi
    fi
    if [[ $action == qr && -t 1 ]]; then
        menu_screen "$title"
        printf '正在生成二维码…\n'
        # The CLI emits the exact URI on line one and the intact symbol after it.
        plain_output=$(
            if [[ -n ${menu_output:-} ]]; then exec 2> "$menu_output"; fi
            NO_COLOR=1 "$BASH" "$SCRIPT_PATH" "$@" </dev/null
        ) || status=$?
        if (( status == 0 )) && [[ ${plain_output%%$'\n'*} == *://* && $plain_output == *$'\n'* ]]; then
            if [[ -n ${menu_output:-} ]]; then rm -f -- "$menu_output"; fi
            qr_present "${plain_output%%$'\n'*}" "${plain_output#*$'\n'}" menu
        elif [[ -n ${menu_output:-} ]]; then
            if [[ -n $plain_output ]]; then printf '%s\n' "$plain_output" >> "$menu_output"; fi
            menu_show_result "$title" "$status" qr last
        else
            printf '%s\n' "$plain_output"
            menu_read '按 Enter 返回：' arg
        fi
        return
    fi
    if [[ -z ${menu_output:-} ]]; then
        if [[ -n $list_subject ]]; then
            if plain_output=$("$BASH" "$SCRIPT_PATH" "$@"); then
                if [[ -z $plain_output || $plain_output == '[]' ]]; then
                    menu_empty_list "$list_subject" managed
                else
                    menu_list_table "$list_subject" <<< "$plain_output"
                fi
            fi
        elif [[ -n $details ]]; then
            if plain_output=$("$BASH" "$SCRIPT_PATH" "$@"); then
                menu_detail_result "$details" "$plain_output"
            fi
        elif "$BASH" "$SCRIPT_PATH" "$@" && [[ -n $next_step ]]; then
            printf '\n%s\n' "$next_step"
        fi
        return
    fi
    if [[ $action == log ]]; then
        for arg; do
            if [[ $arg == --follow ]]; then
                menu_screen '实时日志'
                printf '按 Ctrl+C 停止查看并返回菜单。\n'
                read -r term_rows term_cols < <(stty size 2>/dev/null) || true
                if [[ $term_rows =~ ^[1-9][0-9]*$ ]] && (( term_rows >= 10 )); then
                    printf '\033[6;%dr\033[6;1H' "$term_rows"
                fi
                trap ':' INT
                "$BASH" "$SCRIPT_PATH" "$@" || status=$?
                trap 'exit 130' INT
                printf '\033[r'
                if (( status != 130 )); then menu_read '按 Enter 返回菜单：' arg || return 1; fi
                return 0
            fi
        done
    fi
    menu_screen "$title"
    printf '正在执行…\n'
    if [[ -n $list_subject ]]; then
        plain_output=$(NO_COLOR=1 SYSTEMD_COLORS=0 "$BASH" "$SCRIPT_PATH" "$@" </dev/null 2> "$menu_output.stderr") || status=$?
        if (( status == 0 )) && [[ ( -z $plain_output || $plain_output == '[]' ) && ! -s $menu_output.stderr ]]; then
            rm -f -- "$menu_output.stderr"
            menu_empty_list "$list_subject" managed
            return
        fi
        if (( status == 0 )); then
            if menu_list_table "$list_subject" <<< "$plain_output" > "$menu_output" 2>&1; then
                action=table
            else
                status=$?
            fi
        else
            if [[ -n $plain_output ]]; then printf '%s\n' "$plain_output"; fi > "$menu_output"
        fi
        cat -- "$menu_output.stderr" >> "$menu_output"
        rm -f -- "$menu_output.stderr"
    elif [[ -n $details ]]; then
        if plain_output=$(NO_COLOR=1 SYSTEMD_COLORS=0 "$BASH" "$SCRIPT_PATH" "$@" </dev/null 2> "$menu_output"); then
            menu_detail_result "$details" "$plain_output" >> "$menu_output" 2>&1 || status=$?
        else
            status=$?
            printf '%s\n' "$plain_output" >> "$menu_output"
        fi
    elif [[ $result_page == last && $action == wireguard && ${3-} == listen ]]; then
        plain_output=$(NO_COLOR=1 SYSTEMD_COLORS=0 "$BASH" "$SCRIPT_PATH" "$@" </dev/null 2> "$menu_output") || status=$?
        if (( status == 0 )); then printf '\n%s\n' "$next_step" >> "$menu_output"; fi
        if [[ -n $plain_output ]]; then printf '%s\n' "$plain_output" >> "$menu_output"; fi
    else
        NO_COLOR=1 SYSTEMD_COLORS=0 "$BASH" "$SCRIPT_PATH" "$@" </dev/null > "$menu_output" 2>&1 || status=$?
        if (( status == 0 )) && [[ -n $next_step ]]; then
            printf '\n%s\n' "$next_step" >> "$menu_output"
        fi
    fi
    menu_show_result "$title" "$status" "$action" "$result_page"
}

menu_read_relay_label() {
    local -n label_args=$1
    local name note
    IFS= menu_read '线路机名称（可留空，0 返回）：' name || return 1
    [[ $name != 0 ]] || return 2
    IFS= menu_read '线路机备注（可留空，0 返回）：' note || return 1
    [[ $note != 0 ]] || return 2
    if [[ -n $name ]]; then label_args+=("--name=$name"); fi
    if [[ -n $note ]]; then label_args+=("--remark=$note"); fi
    return 0
}

menu_pair_wireguard() {
    local tag=$1 allow_key=${2:-no} link wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot
    local title='登记线路机' prompt='线路机回传链接（留空稍后登记）：'
    local -a label=()
    if [[ $allow_key == yes ]]; then
        title='登记线路机或添加对端'
        prompt='线路机回传链接或对端公钥（留空返回）：'
    fi
    menu_screen "$title"
    menu_text '更新出口请在线路机选 1 → 10，只复制含 ?peer= 的 wireguard:// 回传链接。' 0 ''
    if [[ ${3:-} == named ]]; then menu_text '尚未配对时，输入 i 为新线路机导出待配对链接。' 0 ''; fi
    while IFS= menu_read "$prompt" link; do
        [[ -n $link && $link != 0 ]] || return 0
        if [[ ${3:-} == named && $link == i ]]; then menu_wizard_do invite "$tag" exit; return; fi
        if ! wireguard_parse_peer_input "$link" "$allow_key"; then
            # A wrapped link can leave a bare 43-character key on the next line.
            allow_key=no
            prompt='请重新粘贴完整回传链接（留空返回）：'
            continue
        fi
        if [[ ${3:-} == named ]]; then
            menu_read_relay_label label || { [[ $? == 2 ]]; return; }
        fi
        if [[ -n $wireguard_endpoint ]]; then
            link=$(wireguard_bound_link "$wireguard_exit_key" "$wireguard_endpoint" "$wireguard_relay_key" "$wireguard_slot")
            menu_wizard_change "落地节点 $tag 的隧道编号 $wireguard_slot 将使用$(wireguard_egress_hint "$wireguard_endpoint")。若已有出口绑定将替换，Xray 可能短暂重启。" \
                wireguard peer add "$tag" "$link" "${label[@]}"
        elif [[ ${3:-} == named ]]; then
            menu_wizard_change "为落地节点 $tag 登记线路机公钥 $wireguard_relay_key。Xray 可能短暂重启。" \
                wireguard peer add "$tag" "$wireguard_relay_key" "${label[@]}"
        else
            menu_execute "$title" wireguard peer add "$tag" "$wireguard_relay_key"
        fi
        return
    done
    return 1
}

menu_read_arguments() {
    local prompt=$1 action=$2 input
    while IFS= menu_read "$prompt（留空取消）：" --remember input; do
        [[ $input =~ [^[:space:]] ]] || return 2
        if [[ $action == *' --json' && -f $input ]]; then
            menu_args=("$input")
        elif ! menu_arguments "$input"; then
            print_error '输入中的引号或转义符不完整。'
            continue
        fi
        case $action in
            port|'traffic month'|*' --json')
                if (( ${#menu_args[@]} != 1 )); then print_error "请只输入一个$prompt。"; continue; fi
                case $action in
                    port) menu_validate_field port "${menu_args[0]}" || continue ;;
                    'traffic month') menu_validate_field period "${menu_args[0]}" || continue ;;
                    *) menu_validate_field json "${menu_args[0]}" || continue ;;
                esac
                ;;
            *' --version') menu_validate_field version "${menu_args[0]}" || continue ;;
        esac
        return 0
    done
    return 1
}

menu_service_summary() {
    local label color
    color=${menu_warn:-}
    if [[ -e $BASE/uninstalled || -L $BASE/uninstalled ]]; then
        label='已卸载'
    elif [[ -e $JOURNAL || -L $JOURNAL || -e $UPDATE_JOURNAL || -L $UPDATE_JOURNAL ]]; then
        label='配置待恢复'
    elif [[ -f $STATE && ! -L $STATE ]]; then
        case "$(service show --property=ActiveState --value 2>/dev/null)" in
            active) label='运行中'; color=${menu_ok:-} ;;
            inactive) label='已停止' ;;
            activating) label='启动中' ;;
            deactivating) label='停止中' ;;
            failed) label='启动或运行失败'; color=${menu_bad:-} ;;
            *) label='无法读取服务状态' ;;
        esac
    elif [[ -e $STATE || -L $STATE ]]; then
        label='管理状态无效'
        color=${menu_bad:-}
    elif command -v xray >/dev/null || xray_installation_exists; then
        label='未由 xrayctl 管理'
    else
        label='尚未部署'
        color=${menu_muted:-}
    fi
    printf '  Xray 服务  %s%s%s\n\n' "$color" "$label" "${menu_reset:-}"
}

menu_show_page() {
    local title=$1 back=$2 parent_path=$3 guide=$4 item label description hint number=1
    shift 4
    menu_clear_screen
    menu_heading "$title" "$parent_path"
    if [[ -z $parent_path ]]; then
        if (( menu_columns < ${#PROJECT_SOURCE_URL} + 12 )); then
            printf '  项目来源\n  %s\n' "$PROJECT_SOURCE_URL"
        else
            printf '  项目来源  %s\n' "$PROJECT_SOURCE_URL"
        fi
        menu_service_summary
    fi
    if [[ -n $guide ]]; then
        while IFS= read -r hint; do
            menu_text "$hint" 2 '  '
        done <<< "$guide"
        printf '\n'
    fi
    for item; do
        IFS='|' read -r label _ _ _ description <<< "$item"
        menu_item "$number" "$label" "$description"
        if [[ -n $description ]] && (( number < $# )); then printf '\n'; fi
        number=$((number + 1))
    done
    menu_rule
    menu_item 0 "$back"
    menu_text '[?] 重显菜单 · 输入选项编号或命令' 2 '  '
    printf '\n'
}

# Entries specify the label, action, optional prompt, confirmation, and description.
menu_page() {
    local title=$1 back=$2 input choice digit index action label prompt confirm answer notice='' guide='' step=no
    local parent_path=${menu_path:-}
    local menu_path=${parent_path:+$parent_path / }$title
    shift 2
    if [[ ${1:-} == --step ]]; then
        step=yes
        shift
    fi
    if [[ ${1:-} == --guide ]]; then
        guide=$2
        shift 2
    fi
    local -a items=("$@") command_args menu_args
    local -a fullwidth=(０ １ ２ ３ ４ ５ ６ ７ ８ ９)
    while :; do
        menu_show_page "$title" "$back" "$parent_path" "$guide" "${items[@]}"
        if [[ -n $notice ]]; then print_error "$notice"; notice=; fi
        menu_read 'xrayctl>' input || return 1
        choice=$input
        if [[ $step == yes && -z $choice ]]; then choice=1; fi
        for digit in "${!fullwidth[@]}"; do
            choice=${choice//"${fullwidth[digit]}"/$digit}
        done
        case "$choice" in
            0|00|exit|quit) if [[ $step == yes ]]; then return 2; else return 0; fi ;;
            '?') ;;
            [1-9]|0[1-9]|[1-9][0-9])
                index=$((10#$choice - 1))
                if (( index >= ${#items[@]} )); then
                    notice='请选择菜单中的数字。'
                    continue
                fi
                IFS='|' read -r label action prompt confirm _ <<< "${items[index]}"
                IFS=' ' read -r -a command_args <<< "$action"
                if [[ ${command_args[0]} == menu_* ]]; then
                    if ! "${command_args[@]}"; then
                        [[ ${menu_eof:-no} != yes ]] || return 1
                        menu_read '按 Enter 返回：' answer || return 1
                    fi
                    if [[ $step == yes ]]; then return 0; fi
                    continue
                fi
                if [[ -n $prompt || $confirm == yes ]]; then menu_screen "$label"; fi
                if [[ -n $prompt ]]; then
                    menu_read_arguments "$prompt" "$action" || { [[ $? == 2 ]] && continue; return 1; }
                    command_args+=("${menu_args[@]}")
                fi
                if [[ $confirm == yes ]]; then
                    menu_confirm "确认执行「$label」？[yes/N]：" answer || return 1
                    [[ $answer == yes ]] || continue
                fi
                menu_execute "$label" "${command_args[@]}" || return 1
                if [[ $step == yes ]]; then return 0; fi
                ;;
            [0-9]*) notice='请选择菜单中的数字。' ;;
            *)
                if ! menu_arguments "$input"; then notice='输入中的引号或转义符不完整。'; continue; fi
                if (( ${#menu_args[@]} )); then menu_execute '命令结果' "${menu_args[@]}" || return 1; fi
                if [[ $step == yes ]]; then return 0; fi
                ;;
        esac
    done
}

menu_diagnostics() {
    menu_page '基础与诊断' '返回' \
        '查看版本|version' \
        '运行诊断|doctor'
}

menu_node_rows() {
    local offset=$1 limit=$2 scope=$3 login=${4:-}
    if [[ ! -e $STATE && ! -L $STATE ]]; then return 0; fi
    node_jq "$MENU_PICK_FILTER"'
        .disabled_nodes as $disabled
        | menu_rows($offset; $limit;
            .config.inbounds[]
            | select(if $scope == "all" then true
                     elif $scope == "link" then
                        (.tag as $tag | ($disabled | index($tag)) == null) and
                        (.protocol | IN("vless", "vmess", "trojan", "shadowsocks", "socks", "http"))
                     else true end)
            | select($scope == "all" or (try (user_field | true) catch false))
            | select($scope != "add-user" or (user_field as $field | (.settings[$field] | user_index($login)) == null)))
        | .tag as $tag | (.listen // "0.0.0.0") as $ip
        | [$tag, "\($tag) · \(.protocol // "未知")",
           "\(if ($ip | contains(":")) then "[\($ip)]" else $ip end):\(.port // "—") · \(if ($disabled | index($tag)) == null then "启用" else "禁用" end)"]
        | map(gsub("[[:cntrl:]]"; "?")) | @tsv
    ' -r --argjson offset "$offset" --argjson limit "$limit" --arg scope "$scope" --arg login "$login" "$STATE"
}

menu_link_user_rows() {
    local offset=$1 limit=$2 tag=$3
    node_jq "$MENU_PICK_FILTER"'
        (.disabled_users[$tag] // []) as $disabled
        | node($tag) | user_field as $field
        | menu_rows($offset; $limit;
            .settings[$field][] | user_name | strings | select(length > 0 and index("\u0000") == null)
            | . as $member | select(($disabled | index($member)) == null)
            | [($member | @base64), ($member | gsub("[[:cntrl:]]"; "?")), "启用"])
        | @tsv
    ' -r --argjson offset "$offset" --argjson limit "$limit" --arg tag "$tag" "$STATE"
}

menu_pick_link_user() {
    local -n picked_user=$1
    local tag=$2 identity
    menu_pick_page identity "选择用户 · $tag" --empty '此节点没有可用的用户。' menu_link_user_rows "$tag" || return $?
    picked_user=$(jq -nrj --arg value "$identity" '$value | @base64d' && printf '.') || return 1
    picked_user=${picked_user%.}
}

# Keep both pickers on the same snapshot. Repeated unbound logins are separate
# identities, even when several nodes use the suggested name "default".
menu_directory_rows() {
    jq -r "$MENU_PICK_FILTER"'
        def accounts:
            .accounts[] | select(if $operation == "enable" then (.account_enabled | not)
                                 elif $operation == "disable" then .account_enabled else true end);
        def status: (if .account_enabled then "启用" else "禁用" end)
                    + (if .node_enabled then "" else "（节点已禁用）" end);
        if $person == null then
            to_entries
            | ([.[] | select(.value.member == null)] | group_by(.value.user)
               | map(select(length > 1) | to_entries[]
                     | {key:(.value.key|tostring),value:(" #" + ((.key + 1)|tostring))})
               | from_entries) as $suffix
            | menu_rows($offset;$limit; .[] | (.key|tostring) as $i | .value
                | [accounts] as $available
                | select($operation == "list" or ($available|length) > 0)
                | [$i, .user + ($suffix[$i] // "") + (if .remark == "" then "" else " · " + .remark end),
                   if .member == null then "未关联 · " + ($available[0]|status)
                   else ($available|map(.tag)|unique|length|tostring) + " 个节点" end])
        else
            menu_rows($offset;$limit; .[$person] | accounts |
                [.tag + " " + (.user|@base64), .tag + " · " + .protocol, .user + " · " + status])
        end
        | map(gsub("[[:cntrl:]]"; "?")) | @tsv
    ' --argjson offset "$1" --argjson limit "$2" --arg operation "$3" --argjson person "${5:-null}" <<< "$4"
}

menu_user_directory() {
    local operation=$1 heading empty directory person account display action=
    case $operation in
        list)    heading='列出用户'; empty='还没有用户。' ;;
        enable)  action='启用'; empty='没有已禁用的账号。' ;;
        disable) action='禁用'; empty='没有已启用的账号。' ;;
        delete)  action='删除'; empty='没有可删除的账号。' ;;
    esac
    if [[ -n $action ]]; then heading="选择要${action}的用户"; fi
    if [[ $(management_state) == fresh ]]; then menu_empty_list 用户 fresh; return; fi
    directory=$("$BASH" "$SCRIPT_PATH" user list) || return 1
    while :; do
        if menu_pick_page person "$heading" --empty "$empty" menu_directory_rows "$operation" "$directory"; then :
        else [[ $? == 2 ]]; return; fi
        display=$(jq -r --argjson i "$person" '.[$i].user | gsub("[[:cntrl:]]"; "?")' <<< "$directory") || return 1
        if menu_pick_page account "用户节点 · $display${action:+ · 选择要${action}的账号}" --empty '此成员尚未关联账号。' \
            menu_directory_rows "$operation" "$directory" "$person"; then
            menu_user_action "$operation" "${account%% *}" "${account#* }"
            return
        else
            [[ $? == 2 ]] || return 1
        fi
    done
}

menu_add_user() {
    local member tag
    menu_screen '添加用户'
    menu_text '回车使用建议名，输入 0 返回。新账号不会自动关联到同名成员。' 0 ''
    if menu_read_new_tag member '新用户名' users default; then :; else [[ $? == 2 ]]; return; fi
    if menu_pick_page tag "为 $member 选择节点" --empty '没有可添加此用户的节点，已隐藏同名账号所在的节点。' \
        menu_node_rows add-user "$member"; then
        menu_execute '添加用户' user add "$tag" "$member"
    else
        [[ $? == 2 ]]
    fi
}

menu_user_action() {
    local operation=$1 tag=$2 encoded=$3 member display status
    member=$(jq -nrj --arg value "$encoded" '$value | @base64d' && printf '.') || return 1
    member=${member%.}
    display=$(jq -nr --arg value "$member" '$value | gsub("[[:cntrl:]]"; "?")') || return 1
    case "$operation" in
        list)
            status=$(node_jq '
                (.disabled_users[$tag] // []) as $disabled | node($tag) | user_field as $field
                | if any(.settings[$field][]; user_name == $member) then
                    if ($disabled | index($member)) == null then "启用" else "禁用" end
                  else error("用户不存在") end
            ' -r --arg tag "$tag" --arg member "$member" "$STATE") || return 1
            menu_page "用户 · $display / $tag" '返回' --step --guide "状态：$status" \
                "启用用户|menu_user_action enable $tag $encoded" \
                "禁用用户|menu_user_action disable $tag $encoded" \
                "删除用户|menu_user_action delete $tag $encoded" \
                "查看节点|menu_node_action info $tag" || [[ $? == 2 ]]
            ;;
        delete) menu_wizard_change "删除用户 $display 在节点 $tag 上的账号。" user delete "$tag" "$member" ;;
        *) menu_execute '用户配置结果' user "$operation" "$tag" "$member" ;;
    esac
}

# Use the effective route from wizard_facts even when a node is opened from
# another role's wizard. A relay's listen IP says nothing about its exit IP.
menu_ip_limits() {
    jq -r '
        select(.role != "exit" and .listen_family != "other" and .listen_family != null)
        | ({"ipv4":"仅 IPv4","ipv6":"仅 IPv6","wildcard":"通配监听","mapped":"IPv4 映射地址"}[.listen_family]) as $family
        | (if .host_status == "invalid" then "地址无效（\(.host)）"
           elif .host == "" then "待配置" else .host end) as $host
        | (if .egress_family == "ipv4" or .egress_family == "ipv6" then
              (if .egress_family == "ipv4" then "仅 IPv4" else "仅 IPv6" end)
              + (if .egress_ip == "" then "，源地址由系统选择" else "，源地址 \(.egress_ip)" end)
           elif .role == "relay" and .route_kind == "blocked" then "已阻断，待配置落地机"
           elif .route == "ready" and .route_kind == "upstream" then
              ({"ipv4":"WireGuard 仅 IPv4，","ipv6":"WireGuard 仅 IPv6，","dual":"WireGuard 双栈，"}[.wireguard_mode] // "")
              + "出网 IP 由落地机决定"
           elif .can_bind_egress then "普通直连未绑定监听 IP"
           else "请核对当前路由和出站配置" end) as $egress
        | ("限制入站ip或域名 · \($family)，监听 \(.listen)，链接地址 \($host)",
           "限制出网ip · \($egress)")
        | gsub("[[:cntrl:]]"; "?")
    '
}

menu_node_ip_limits() {
    wireguard_jq "$WIZARD_STATUS_FILTERS"'
        . as $state | node($tag)
        | if client_entry($state) then wizard_facts($state) else {} end
    ' --arg tag "$1" "$STATE" | menu_ip_limits
}

menu_node_action() {
    local operation=$1 tag=${2:-} scope=all member format
    if [[ $operation == @(url|qr) ]]; then scope=link; fi
    if [[ -z $tag ]]; then
        if menu_pick_page tag '选择节点' menu_node_rows "$scope"; then :; else [[ $? == 2 ]]; return; fi
    fi
    case "$operation" in
        list)
            local limits
            limits=$(menu_node_ip_limits "$tag") || return 1
            menu_page "节点 · $tag" '返回' --step --guide "$limits" \
                "查看节点|menu_node_action info $tag" \
                "编辑节点|menu_node_action edit $tag" \
                "启用节点|menu_node_action enable $tag" \
                "禁用节点|menu_node_action disable $tag" \
                "删除节点|menu_node_action delete $tag" \
                "分享链接|menu_node_action url $tag" \
                "生成二维码|menu_node_action qr $tag" || [[ $? == 2 ]]
            ;;
        info) menu_execute '查看节点' info "$tag" ;;
        edit) menu_node_edit "$tag" ;;
        delete) menu_wizard_change "删除节点 $tag。" delete "$tag" ;;
        url|qr)
            if menu_pick_link_user member "$tag"; then :; else [[ $? == 2 ]]; return; fi
            if [[ $operation == qr ]]; then
                menu_execute '生成二维码' qr -- "$tag" "$member"
                return
            fi
            local alternate='整条链接 Base64' detail='需客户端支持 Base64 导入' flag=--base64 protocol
            protocol=$(node_jq 'node($tag).protocol' -r --arg tag "$tag" "$STATE") || return 1
            if [[ $protocol == vless ]]; then
                alternate='Mihomo 链接'
                detail='保留 vless://，对地址和端口做 Base64 编码'
                flag=--mihomo
            fi
            menu_screen '分享链接 · 选择格式'
            menu_item 1 '标准分享链接'
            menu_item 2 "$alternate" "$detail"
            menu_rule
            menu_item 0 '返回'
            while menu_read '分享格式 [1]：' format; do
                case "$format" in
                    ''|1|１) menu_execute '单条分享链接' url -- "$tag" "$member"; return ;;
                    2|２) menu_execute "$alternate" url "$flag" -- "$tag" "$member"; return ;;
                    0|０) return 0 ;;
                    *) print_error '请选择 1、2 或 0。' ;;
                esac
            done
            return 1
            ;;
        *) menu_execute '节点配置结果' "$operation" "$tag" ;;
    esac
}

menu_node_edit() {
    local tag=$1 details guide transport security bind limits
    local -a items=(
        "修改连接地址|menu_node_edit_field host $tag"
        "修改监听地址|menu_node_edit_field listen $tag"
        "修改端口|menu_node_edit_field port $tag"
    )
    limits=$(menu_node_ip_limits "$tag") || return 1
    if [[ -n $limits ]]; then
        items[0]="只修改链接地址（IP 或域名）|menu_node_edit_field host $tag"
        items[1]="限制入站ip或域名（监听 IP 和链接地址）|menu_node_edit_field listen $tag"
    fi
    details=$(node_jq '
        . as $state | (.advertise[$tag] // "") as $host
        | node($tag)
        | direct_binding($state) as $direct
        | (.streamSettings | stream_network) as $transport
        | (.streamSettings.security // "none") as $security
        | $transport, $security, (($direct != null and $state.direct_egress[$tag] != true) | tostring),
          "字段       │ 当前值",
          "协议       │ \(.protocol)",
          "传输       │ \($transport)",
          "安全层     │ \($security)",
          (if $limits == "" then
              "连接地址   │ \(if $host == "" then "未设置" else $host end)",
              "监听地址   │ \(.listen // "任意地址")"
           else empty end),
          "端口       │ \(.port)",
          (if $transport == "ws" then "传输路径   │ \(.streamSettings.wsSettings.path // "/")"
           elif $transport == "xhttp" then "传输路径   │ \((.streamSettings.xhttpSettings // .streamSettings.splithttpSettings).path // "/")"
           elif $transport == "grpc" then "服务名     │ \(.streamSettings.grpcSettings.serviceName // "未设置")"
           else empty end),
          (if $security == "tls" then
             "证书       │ \([.streamSettings.tlsSettings.certificates[]? |
                             if .certificateFile then (.certificateFile | split("/") | .[-2] // .[-1])
                             else "内嵌证书" end] | join(", ") | if . == "" then "未设置" else . end)"
           else empty end)
        | gsub("[[:cntrl:]]"; "?")
    ' -r --arg tag "$tag" --arg limits "$limits" "$STATE") || return 1
    transport=${details%%$'\n'*}
    guide=${details#*$'\n'}
    security=${guide%%$'\n'*}
    guide=${guide#*$'\n'}
    bind=${guide%%$'\n'*}
    guide=${guide#*$'\n'}
    case "$transport" in
        ws|xhttp) items+=("修改传输路径|menu_node_edit_field path $tag") ;;
        grpc) items+=("修改 gRPC 服务名|menu_node_edit_field service-name $tag") ;;
    esac
    if [[ $security == tls ]]; then items+=("更换 TLS 证书|menu_node_edit_field cert $tag"); fi
    if [[ -n $limits ]]; then guide+=$'\n'"$limits"; fi
    if [[ $bind == true ]]; then items+=("限制出网ip（直连跟随监听 IP）|menu_node_edit_field egress $tag"); fi
    menu_page "编辑节点 · $tag" '返回' --step --guide "$guide" "${items[@]}" || [[ $? == 2 ]]
}

menu_node_edit_field() {
    local field=$1 tag=$2 value prompt host answer client_ip= hint=
    local -a edit_options=()
    menu_screen "编辑节点 · $tag"
    if [[ $field == host || $field == listen || $field == egress ]]; then
        client_ip=$(node_client_listen "$tag") || return 1
    fi
    case "$field" in
        host)
            if [[ -n $client_ip ]]; then
                menu_read_local_address '客户端可访问的同版本 IP 或域名（留空取消）：' value client-host "$client_ip" || return 1
                [[ $value != 0 ]] || return 0
            else
                menu_read_local_address '客户端可访问的 IP 或域名（留空取消）：' value advertise || return 1
            fi
            ;;
        egress)
            menu_wizard_change "节点 $tag 将保留现有链接和账号。$(menu_direct_hint "$client_ip")Xray 可能短暂重启。" \
                edit "$tag" --bind-egress
            return
            ;;
        listen)
            if [[ -n $client_ip ]]; then
                menu_read_local_address '新的客户端监听 IP（留空取消）：' value client-ip || return 1
                [[ -n $value && $value != 0 ]] || return 0
            else
                menu_read_local_address '新的监听 IP（留空取消）：' value listen || return 1
            fi
            if [[ -n $value ]] && node_cleartext_needs_confirmation "$tag" "$value"; then
                menu_confirm '只在可信网络中使用明文代理？[yes/N]：' answer || return 1
                [[ $answer == yes ]] || return 0
                edit_options+=(--allow-cleartext)
            fi
            if [[ -n $client_ip ]]; then
                menu_client_host host "$value" || return 1
                [[ $host != 0 ]] || return 0
                if node_jq '. as $s | node($tag) | .listen = $ip | direct_binding($s) != null' \
                    --arg tag "$tag" --arg ip "$value" "$STATE" >/dev/null; then
                    hint=$(menu_direct_hint "$value")
                    edit_options+=(--bind-egress)
                else
                    hint='限制出网ip · 保留当前路由和出网设置。'
                fi
                menu_wizard_change "限制入站ip或域名 · 节点 $tag 将从 $client_ip 改为仅监听 $value，链接地址为 $host。${hint}请重新导出客户端链接。Xray 可能短暂重启。" \
                    edit "$tag" --listen "$value" --host "$host" "${edit_options[@]}"
                return
            fi
            ;;
        cert)
            host=$(node_tls_name "$tag") || return 1
            if menu_pick_certificate value host; then
                menu_execute '更换 TLS 证书' wizard node "$tag" "--cert=$value"
            else
                [[ $? == 2 ]]
            fi
            return
            ;;
        port|path|service-name)
            case "$field" in
                port) prompt='新端口 1–65535' ;;
                path) prompt='新的传输路径，以 / 开头' ;;
                service-name) prompt='新的 gRPC 服务名' ;;
            esac
            IFS= menu_read_field value "$prompt（留空取消）：" "$field" || return 1
            ;;
    esac
    if [[ -n $value ]]; then menu_execute '编辑节点' edit "$tag" "--$field=$value" "${edit_options[@]}"; fi
}

menu_node_import() {
    local tag file
    menu_screen '导入节点 JSON'
    IFS= menu_read_field file '节点 JSON 文件路径（留空取消）：' json || return 1
    [[ -n $file ]] || return 0
    if menu_read_new_tag tag '节点名' inbounds node1; then :; else [[ $? == 2 ]]; return; fi
    menu_execute '导入节点 JSON' add "$tag" "--json=$file"
}

menu_nodes() {
    menu_page '节点管理' '返回' --guide $'限制入站ip或域名 · 客户端连接节点时使用的地址。\n限制出网ip · 访问网站时使用的源 IP。线路机由落地机出网。' \
        '列出节点|menu_node_action list' \
        '导入节点 JSON|menu_node_import' \
        '查看节点|menu_node_action info' \
        '编辑节点|menu_node_action edit' \
        '启用节点|menu_node_action enable' \
        '禁用节点|menu_node_action disable' \
        '删除节点|menu_node_action delete' \
        '分享链接|menu_node_action url' \
        '生成二维码|menu_node_action qr' \
        '添加节点|menu_wizard_role add'
}

menu_member_rows() {
    jq -r "$MENU_PICK_FILTER$CLIENT_FILTERS$ACCOUNT_FILTERS"'
      . as $s
      | menu_rows($offset;$limit;
          if $mode == "members" then
            (.members // {} | to_entries[]) as $m
            | [$m.key, $m.key + " · " + $m.value.remark,
               (([$s | account_rows | select($s.bindings[.tag][.user] == $m.key)] | length | tostring) + " 个账号")]
          elif $mode == "provision" then
            .config.inbounds[] | select(client_entry($s) and (.tag as $t | ($chosen|index($t)) == null
                and (any($s.bindings[$t][]?; . == $name) | not)))
            | [.tag,.tag,.protocol]
          else
            account_rows | select(.entry)
            | select(if $mode == "bind" then $s.bindings[.tag][.user] == null
                     else $s.bindings[.tag][.user] == $name end)
            | [([.tag,.user]|@base64),.user + " / " + .tag, (if .enabled then "启用" else "禁用" end)]
          end)
      | map(gsub("[[:cntrl:]]";"?")) | @tsv
    ' --argjson offset "$1" --argjson limit "$2" --arg mode "$3" --arg name "${4-}" \
      --argjson chosen "${5:-[]}" "$STATE"
}

menu_member_provision() {
    local person=$1 selected result chosen='[]'
    local -a tags=() footer=()
    while :; do
        if menu_pick_page selected "为 $person 创建账号 · 已选 ${#tags[@]} 个节点" "${footer[@]}" \
           --empty '没有其他客户端节点。' menu_member_rows provision "$person" "$chosen"; then
            tags+=("$selected")
            chosen=$(jq -nc --args '$ARGS.positional' "${tags[@]}") || return 1
            footer=(--create '完成选择')
        else
            result=$?
            if [[ $result == 3 ]]; then break; fi
            [[ $result == 2 ]]; return
        fi
    done
    menu_wizard_change "为 $person 在 ${tags[*]} 创建独立账号。Xray 可能短暂重启。" member provision "$person" --text "${tags[@]}"
}

menu_member_action() {
    local op=$1 person=${2-} note selected tag login result
    case $op in
        add)
            if menu_read_new_tag person '成员名' members member; then :; else [[ $? == 2 ]]; return; fi
            IFS= menu_read '成员备注（可留空）：' note || return 1
            menu_execute '添加成员' member add "$person" --remark "$note" ;;
        remark)
            IFS= menu_read '新备注（留空清除，0 返回）：' note || return 1
            if [[ $note != 0 ]]; then menu_execute '修改备注' member remark "$person" "$note"; fi ;;
        pick)
            if menu_pick_page person '成员管理' --create '添加成员' --empty '还没有成员，按 a 创建。' menu_member_rows members; then
                menu_page "成员 · $person" '返回' --step \
                    "批量添加节点账号|menu_member_provision $person" \
                    "关联已有账号|menu_member_action bind $person" \
                    "解除账号关联|menu_member_action unbind $person" \
                    "查看账号、链接和二维码|menu_member_action links $person" \
                    "启用全部账号|member enable $person||yes" \
                    "禁用全部账号|member disable $person||yes" \
                    "查看成员流量|menu_member_action report $person" \
                    "修改备注|menu_member_action remark $person" \
                    "删除空成员|member delete $person||yes" || [[ $? == 2 ]]
            else
                result=$?
                if [[ $result == 3 ]]; then menu_member_action add; else [[ $result == 2 ]]; fi
            fi ;;
        report)
            while menu_read '账期起始月份 YYYY-MM（回车查看本期，0 返回）：' --remember selected; do
                [[ $selected != 0 ]] || return 0
                (require_traffic_period "$selected") || continue
                menu_execute '成员流量' traffic member "$person" "$selected"
                return
            done
            return 1 ;;
        links|bind|unbind)
            if menu_pick_page selected "选择账号 · $person" --empty '没有可选账号。' menu_member_rows "$op" "$person"; then :
            else [[ $? == 2 ]]; return; fi
            tag=$(jq -nr --arg data "$selected" '$data|@base64d|fromjson|.[0]') || return 1
            login=$(jq -nr --arg data "$selected" '$data|@base64d|fromjson|.[1]') || return 1
            if [[ $op == links ]]; then
                menu_page "账号 · ${login//[[:cntrl:]]/?} / $tag" '返回' --step \
                    "分享链接|menu_member_link url $selected" "生成二维码|menu_member_link qr $selected" || [[ $? == 2 ]]
            else
                menu_execute '成员关联' member "$op" "$person" "$tag" "$login"
            fi ;;
    esac
}

menu_member_link() {
    local tag login
    tag=$(jq -nr --arg data "$2" '$data|@base64d|fromjson|.[0]') || return 1
    login=$(jq -nr --arg data "$2" '$data|@base64d|fromjson|.[1]') || return 1
    menu_execute '连接信息' "$1" -- "$tag" "$login"
}

menu_traffic() {
    menu_page '流量统计' '返回' \
        '本期成员流量|traffic members' \
        '本期节点流量|traffic nodes' \
        '本期账号明细|traffic accounts' \
        '历史账期|traffic history' \
        '跨账期未分摊和统计缺口|traffic gaps' \
        '立即刷新|traffic month' \
        '指定账期明细|traffic month|账期起始月份 YYYY-MM'
}

menu_traffic_billing_day() {
    local day current
    current=$(traffic_billing_day) || return 1
    menu_screen '设置每月结算日'
    menu_text "当前每月 $current 日零点结算。短月份按当月最后一天结算。" 0 ''
    while menu_read '新结算日（1–31，留空或 0 返回）：' --remember day; do
        [[ -n $day && $day != 0 ]] || return 0
        if [[ $day =~ ^(0?[1-9]|[12][0-9]|3[01])$ ]]; then
            menu_wizard_change "改为每月 $((10#$day)) 日零点结算。当前用量保留至下一个结算日，历史账期不变。" \
                traffic billing-day "$day"
            return
        fi
        print_error '请输入 1–31 的整数。'
    done
    return 1
}

menu_traffic_settings() {
    menu_page '统计设置' '返回' --guide '每小时整点自动采集。开启或关闭时 Xray 可能短暂重启。' \
        '查看采集状态|traffic status' \
        '开启统计或修复定时任务|traffic enable||yes' \
        '关闭统计，保留历史|traffic disable||yes' \
        '设置每月结算日|menu_traffic_billing_day'
}

menu_traffic_speed() {
    local answer
    menu_screen '实时速率 · 每两秒刷新，按 q 返回'
    if ! "$BASH" "$SCRIPT_PATH" traffic speed; then
        if [[ -n ${menu_output:-} ]]; then menu_read '按 Enter 返回菜单：' answer || return 1; fi
    fi
    return 0
}

menu_users() {
    menu_page '用户与流量管理' '返回' \
        '列出用户|menu_user_directory list' \
        '添加用户|menu_add_user' \
        '启用用户|menu_user_directory enable' \
        '禁用用户|menu_user_directory disable' \
        '删除用户|menu_user_directory delete' \
        '成员管理|menu_member_action pick' \
        '流量统计|menu_traffic' \
        '实时速率|menu_traffic_speed' \
        '统计设置|menu_traffic_settings'
}

menu_has_relay_outbound() {
    [[ -f $STATE && ! -L $STATE ]] && node_jq 'any(.config.outbounds[]; relay_outbound)' "$STATE" >/dev/null
}

menu_outbound_rows() {
    local offset=$1 limit=$2 role=${3:-all} preferred=${4:-}
    [[ -r $STATE && ! -L $STATE ]] || return 0
    wireguard_jq "$MENU_PICK_FILTER$WIZARD_STATUS_FILTERS"'
        . as $state | .config.outbounds as $outbounds
        | ($role | IN("relay","landing","landing-edit")) as $landing
        | (if $landing then
             reduce (.config.inbounds[] | wizard_facts($state)
               | select(.role == "relay" and .route == "ready")) as $node
               ({}; .[$node.upstream] += [$node.tag])
           else {} end) as $nodes
        | menu_rows($offset; $limit; range($outbounds | length) as $index
          | $outbounds[$index] as $outbound | $outbound.tag as $tag
          | select(if $role == "all" then true
                   elif $role == "landing-edit" then ($outbound | landing_outbound($state))
                   elif $landing then ($outbound | relay_outbound)
                   else $outbound.protocol == "freedom" end)
          | [(if $landing then $outbound | relay_endpoint | select(length > 0) else empty end),
             (if $nodes[$tag] then "节点 " + ($nodes[$tag] | join("、")) else empty end),
             (if $role == "landing-edit" and $outbound.protocol == "blackhole" then "等待导入上游"
              elif $tag == $preferred then "建议出站" elif $index == 0 then "默认出站" else empty end)] as $details
          | [$tag, "\($tag) (\($outbound.protocol))", ($details | join(" "))]) | @tsv
    ' -r --argjson offset "$offset" --argjson limit "$limit" --arg role "$role" --arg preferred "$preferred" "$STATE"
}

menu_configure_outbound() {
    local operation=$1 title=$2 tag=$3
    menu_page "$title · $tag" '返回' --step \
        "直连|outbound $operation $tag --type direct" \
        "阻断|outbound $operation $tag --type block" \
        "导入 JSON|outbound $operation $tag --json|JSON 文件路径" || [[ $? == 2 ]]
}

menu_add_outbound() {
    local tag
    menu_screen '添加出站'
    if menu_read_new_tag tag '出站名' outbounds outbound; then :; else [[ $? == 2 ]]; return; fi
    menu_configure_outbound add '添加出站' "$tag"
}

menu_manage_outbound() {
    local operation=$1 title=$2 role=${3:-all} selected_outbound input
    if menu_pick_page selected_outbound "$title" --empty '没有可选出站。' menu_outbound_rows "$role"; then :
    else [[ $? == 2 ]]; return; fi
    case "$operation" in
        list) menu_execute "$title" outbound list "$selected_outbound" ;;
        edit) menu_configure_outbound edit "$title" "$selected_outbound" ;;
        replace)
            menu_screen "$title · $selected_outbound"
            IFS= menu_read_field input '落地出站 JSON 文件路径（留空返回）：' json || return 1
            [[ -n $input ]] || return 0
            menu_wizard_change "替换出站 $selected_outbound 将影响共用它的所有节点。只调整一个节点时，请在主菜单 9 选择该节点。" \
                outbound edit "$selected_outbound" --json "$input"
            ;;
        delete) menu_wizard_change "删除出站 $selected_outbound。" outbound delete "$selected_outbound" ;;
        default) menu_wizard_change "将 $selected_outbound 设为默认出站。" outbound default "$selected_outbound" ;;
        remove-upstream)
            menu_wizard_change "删除落地出站 $selected_outbound，并阻断原本发往该出站的流量。" \
                outbound remove-upstream "$selected_outbound"
            ;;
    esac
}

menu_outbounds() {
    menu_page '出站与落地机' '返回' \
        '列出落地机|menu_manage_outbound list 列出落地机 landing' \
        '更换落地机|menu_manage_outbound replace 更换落地机 landing-edit' \
        '删除落地机并阻断相关流量|menu_manage_outbound remove-upstream 删除落地机 landing-edit' \
        '部署本机为落地机|menu_wizard_role exit' \
        '列出出站|menu_manage_outbound list 列出出站' \
        '添加出站|menu_add_outbound' \
        '编辑出站|menu_manage_outbound edit 编辑出站' \
        '删除出站|menu_manage_outbound delete 删除出站' \
        '设置默认出站|menu_manage_outbound default 设置默认出站' \
        '通过链接添加落地机|menu_import_landing'
}

menu_route_rows() {
    local offset=$1 limit=$2 excluded=${3:-0}
    [[ -r $STATE && ! -L $STATE ]] || return 0
    node_jq "$MENU_PICK_FILTER"'
        (.config.routing.rules // []) as $rules
        | menu_rows($offset; $limit; range($rules | length) as $index
          | ($index + 1) as $number | select($number != $excluded)
          | $rules[$index]
          | (.outboundTag // (.balancerTag | strings | "负载均衡 " + .) // "其他目标") as $target
          | [$number, "规则 \($number) · \($target)"]) | @tsv
    ' -r --argjson offset "$offset" --argjson limit "$limit" --argjson excluded "$excluded" "$STATE"
}

menu_selected_route() (
    local menu_route_fingerprint=$1
    shift
    [[ -n $menu_route_fingerprint ]] || die '配置已变化，请重新选择路由规则'
    main route "$@"
)

menu_manage_route() {
    local operation=$1 title=$2 selected_rule destination_rule file fingerprint= answer status=0
    local detail_filter='(.config.routing.rules // [])[($index - 1)] | if . != null then redact else error("路由规则不存在") end'
    local -a args=()
    if [[ $operation != list && -r $STATE && ! -L $STATE ]]; then
        fingerprint=$(sha256sum -- "$STATE") || return 1
    fi
    if menu_pick_page selected_rule "$title" --empty '没有可选路由规则。' menu_route_rows; then :
    else [[ $? == 2 ]]; return; fi
    case "$operation" in
        list)
            if [[ -n ${menu_output:-} ]]; then
                {
                    node_jq "$detail_filter" --argjson index "$selected_rule" "$STATE" | format_config_details
                } > "$menu_output" 2>&1 || status=$?
                menu_show_result "路由规则 $selected_rule" "$status" route
            else
                node_jq "$detail_filter" --argjson index "$selected_rule" "$STATE" | format_config_details
            fi
            return
            ;;
        edit)
            menu_screen "$title · 规则 $selected_rule"
            IFS= menu_read_field file 'JSON 文件路径（留空返回）：' json || return 1
            [[ -n $file ]] || return 0
            args+=(--json "$file")
            ;;
        move)
            if menu_pick_page destination_rule '选择目标位置的路由规则' --empty '没有其他可选路由规则。' \
                menu_route_rows "$selected_rule"; then :
            else [[ $? == 2 ]]; return; fi
            args+=("$destination_rule")
            ;;
    esac
    menu_screen "$title · 规则 $selected_rule"
    if [[ $operation == move ]]; then printf '移动到规则 %s 的位置。\n' "$destination_rule"; fi
    menu_confirm '应用此更改？[yes/N]：' answer || return 1
    [[ $answer == yes ]] || return 0
    if [[ -n ${menu_output:-} ]]; then
        menu_selected_route "$fingerprint" "$operation" "$selected_rule" "${args[@]}" > "$menu_output" 2>&1 || status=$?
        menu_show_result '路由配置结果' "$status" route
    else
        menu_selected_route "$fingerprint" "$operation" "$selected_rule" "${args[@]}"
    fi
}

menu_routes() {
    menu_page '路由' '返回' \
        '列出路由规则|menu_manage_route list 列出路由规则' \
        '添加路由规则|route add --json|JSON 文件路径' \
        '编辑路由规则|menu_manage_route edit 编辑路由规则' \
        '删除路由规则|menu_manage_route delete 删除路由规则' \
        '调整路由顺序|menu_manage_route move 调整路由顺序'
}

menu_dns() {
    menu_page 'DNS' '返回' \
        '查看 DNS|dns show' \
        '导入 DNS 配置|dns edit --json|JSON 文件路径'
}

menu_config() {
    menu_page '配置' '返回' \
        '查看配置|config show' \
        '导入完整配置|config import --json|JSON 文件路径|yes' \
        '恢复中断事务|config recover'
}

menu_certs() {
    menu_page '证书与 Certbot' '返回' \
        '列出证书|menu_find_certificates' \
        '导入证书|menu_manage_certificate import' \
        '使用 Certbot 签发新域名证书|menu_manage_certificate issue' \
        '检查 Certbot 续期并应用|cert renew' \
        '模拟 Certbot 续期|cert renew --dry-run' \
        '应用已续期的 Certbot 证书|cert sync' \
        '接管一键部署签发的证书|menu_manage_certificate track'
}

menu_firewall() {
    menu_page '防火墙' '返回' \
        '查看防火墙规则|firewall show' \
        '应用防火墙规则|firewall apply|端口 --allow CIDR（可重复指定 --allow）|yes' \
        '移除防火墙规则|firewall remove --yes||yes' \
        '限制 WireGuard UDP 来源|menu_wireguard_firewall'
}

menu_network() {
    menu_page '配置与网络' '返回' \
        '路由|menu_routes' \
        'DNS|menu_dns' \
        '配置|menu_config' \
        '防火墙|menu_firewall' \
        '本机 IPv6|menu_ipv6' \
        '查询本机 IP|menu_show_local_ips'
}

menu_ipv6() {
    local guide='启用或禁用本机所有网络接口的 IPv6。设置即时生效，并在开机时应用。'
    menu_page '本机 IPv6' '返回' --guide "$guide" \
        '查看 IPv6 状态|ipv6 show' \
        '启用本机 IPv6|menu_ipv6_change enable' \
        '禁用本机 IPv6|menu_ipv6_change disable'
}

menu_ipv6_change() {
    if [[ $1 == enable ]]; then
        menu_wizard_change '启用本机所有网络接口的 IPv6，并保存开机设置。' ipv6 enable --yes
    else
        menu_wizard_change '禁用本机 IPv6 会中断所有 IPv6 连接，包括 IPv6 SSH。请通过 IPv4 或本机控制台操作。' ipv6 disable --yes
    fi
}

menu_service() {
    menu_page '服务与日志' '返回' \
        '查看服务状态|status' \
        '启动服务|start' \
        '停止服务|stop' \
        '重启服务|restart' \
        '查看最近 50 行日志|log' \
        '验证运行配置|test'
}

menu_backup_rows() {
    local offset=$1 limit=$2 file backup_id seen=0 count=0
    for file in "$BACKUPS"/*.json; do
        [[ -f $file && ! -L $file ]] || continue
        backup_id=${file##*/}
        backup_id=${backup_id%.json}
        [[ $backup_id =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$ ]] || continue
        seen=$((seen + 1))
        if (( seen <= offset )); then continue; fi
        printf '%s\t%s\n' "$backup_id" "$backup_id"
        count=$((count + 1))
        if (( count >= limit )); then break; fi
    done
}

menu_manage_backup() {
    local operation=$1 title=$2 selected_backup file counts answer
    if menu_pick_page selected_backup "$title" --empty '没有配置备份。' menu_backup_rows; then :
    else [[ $? == 2 ]]; return; fi
    if [[ $operation == restore ]]; then
        menu_wizard_change "从备份 $selected_backup 恢复配置。Xray 可能短暂重启。" restore "$selected_backup"
        return
    fi
    file=$BACKUPS/$selected_backup.json
    [[ -f $file && ! -L $file ]] || { print_error '备份不存在'; return 1; }
    counts=$(jq -r '.config | "入站 \((.inbounds // []) | length)，出站 \((.outbounds // []) | length)，路由规则 \((.routing.rules // []) | length)"' \
        -- "$file") || return 1
    menu_screen "配置备份 · $selected_backup"
    printf '%s\n' "$counts"
    menu_read '按 Enter 返回：' answer
}

menu_maintenance() {
    local version_prompt='固定版本号（例如 vX.Y.Z，离线可追加 --archive ZIP --sha256 HEX）'
    menu_page '内核安装、更新与备份' '返回' \
        "安装 Xray 内核|install --version|$version_prompt" \
        "更新 Xray 内核|update core --version|$version_prompt" \
        "更新 Geo 数据|update geo --version|$version_prompt" \
        '创建配置备份|backup' \
        '列出备份|menu_manage_backup list 列出备份' \
        '从指定备份恢复|menu_manage_backup restore 从指定备份恢复' \
        '回滚到最近备份|rollback||yes' \
        '卸载 Xray|uninstall --yes||yes'
}

menu_tools() {
    menu_page '工具' '返回' \
        '生成 UUID|uuid' \
        '查询端口|port|端口' \
        '生成密码|key password' \
        '生成 Short ID|key shortid' \
        '生成 X25519 密钥|key x25519' \
        '查看 Xray 内核版本|core version' \
        '查看 Xray 内核帮助|core help' \
        '生成 VLESS 加密配置|core vlessenc' \
        '基础与诊断|menu_diagnostics' \
        '服务与日志|menu_service'
}

deployment_domain_valid() {
    local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
    [[ ${#1} -le 253 && $1 == *[A-Za-z]* && $1 =~ ^$label(\.$label)+$ ]]
}

deployment_parse_link() {
    local link=$1 query
    local trojan='^trojan://([A-Za-z0-9_-]+)@([A-Za-z0-9.-]+):([0-9]+)\?([^#]+)(#[A-Za-z0-9_.-]+)?$'
    local socks='^socks5://([A-Za-z0-9_.-]+):([A-Za-z0-9_-]+)@(\[[0-9A-Fa-f:.]+\]|[0-9.]+):([0-9]+)$'
    local socks_tls='^socks5tls://([A-Za-z0-9_.-]+):([A-Za-z0-9_-]+)@([A-Za-z0-9.-]+):([0-9]{1,5})$'
    if [[ $link =~ $trojan ]]; then
        upstream_protocol=trojan
        upstream_password=${BASH_REMATCH[1]}
        upstream_host=${BASH_REMATCH[2]}
        upstream_port=${BASH_REMATCH[3]}
        query="&${BASH_REMATCH[4]}&"
        deployment_domain_valid "$upstream_host" &&
            [[ $query == *'&security=tls&'* && $query == *'&type=tcp&'* && $query == *"&sni=$upstream_host&"* ]] || return 1
    elif [[ $link =~ $socks_tls ]]; then
        upstream_protocol=socks-tls
        upstream_user=${BASH_REMATCH[1]}
        upstream_password=${BASH_REMATCH[2]}
        upstream_host=${BASH_REMATCH[3]}
        upstream_port=${BASH_REMATCH[4]}
        deployment_domain_valid "$upstream_host" || return 1
    elif [[ $link =~ $socks ]]; then
        upstream_protocol=socks
        upstream_user=${BASH_REMATCH[1]}
        upstream_password=${BASH_REMATCH[2]}
        upstream_host=${BASH_REMATCH[3]}
        upstream_port=${BASH_REMATCH[4]}
        upstream_host=${upstream_host#\[}
        upstream_host=${upstream_host%\]}
        private_network_prefix "$upstream_host" >/dev/null || return 1
        (require_ip "$upstream_host") || return 1
    else
        return 1
    fi
    (require_port "$upstream_port") || return 1
    upstream_port=$((10#$upstream_port))
}

deployment_write_upstream() {
    local protocol=$1 address=$2 port=$3 user=$4
    jq -n --arg protocol "$protocol" --arg address "$address" --argjson port "$port" \
        --arg user "$user" --rawfile password "$WORK/upstream-password" '
        if $protocol == "trojan" then
          {protocol: "trojan", settings: {address: $address, port: $port, password: $password},
           streamSettings: {network: "raw", security: "tls", tlsSettings: {
             serverName: $address, useSystemCA: true}}}
        else
          {protocol: "socks", settings: {servers: [{address: $address, port: $port,
            users: [{user: $user, pass: $password}]}]}}
          | if $protocol == "socks-tls" then
              .streamSettings = {network: "raw", security: "tls", tlsSettings: {
                serverName: $address, useSystemCA: true}}
            elif $protocol == "socks" then . else error("不支持的落地协议") end
        end
    ' > "$WORK/upstream.json"
}

deployment_read_upstream() {
    local file=$1 descriptor mode link=
    local upstream_protocol upstream_host upstream_port upstream_user= upstream_password
    [[ -f $file ]] || die '落地机链接须保存为普通文件，权限不宽于 600'
    exec {descriptor}<"$file" || die '无法打开落地机链接文件'
    [[ -f /proc/self/fd/$descriptor ]] && mode=$(stat -Lc %a -- "/proc/self/fd/$descriptor") &&
        (( (8#$mode & 077) == 0 )) || die '落地机链接须保存为普通文件，权限不宽于 600'
    if IFS= read -r -d '' -n 1025 link <&"$descriptor"; then
        die '落地机链接文件须只包含一行链接'
    fi
    exec {descriptor}<&-
    link=${link%$'\n'}
    if [[ $link == wireguard://* ]]; then
        printf '%s\n' "$link" > "$WORK/exit-wireguard-link" || return 1
        wireguard_write_upstream "$WORK/exit-wireguard-link"
        return
    fi
    deployment_parse_link "$link" || die '无效的落地机链接，请使用向导生成的 SOCKS5 + TLS、Trojan + TLS、私网 SOCKS5 或 WireGuard 链接'
    printf '%s' "$upstream_password" > "$WORK/upstream-password" || return 1
    deployment_write_upstream "$upstream_protocol" "$upstream_host" "$upstream_port" "$upstream_user" || return 1
    rm -f -- "$WORK/upstream-password" || return 1
    cat -- "$WORK/upstream.json"
}

deployment_certificate_matches() {
    local chain=$1 domain=$2 match
    [[ -f $chain ]] && openssl x509 -in "$chain" -noout -checkend 0 >/dev/null &&
        match=$(LC_ALL=C openssl x509 -in "$chain" -noout -checkhost "$domain") &&
        [[ $match == *' does match certificate' ]]
}

require_deployment_certificate() {
    local cert=$1 domain=$2 directory=$CONF_DIR/certs/$1 chain public_key private_public
    deployment_domain_valid "$domain" || die '请输入完整的 TLS 域名'
    require_tag "$cert"
    need openssl
    chain=$directory/fullchain.pem
    [[ -r $chain && -r $directory/privkey.pem ]] || die '找不到证书或私钥，请先导入证书'
    deployment_certificate_matches "$chain" "$domain" || die '证书已过期或不匹配该域名'
    public_key=$(openssl x509 -in "$chain" -noout -pubkey) || return 1
    private_public=$(openssl pkey -in "$directory/privkey.pem" -passin pass: -pubout) || return 1
    [[ $public_key == "$private_public" ]] || die '证书和私钥不匹配'
}

menu_certificate_rows() {
    local offset=$1 limit=$2 domain=${3:-}
    local chain directory alias metadata start expiry issuer serial key before after now field value cert_public key_public
    local subject names description
    local -a fields=(-subject -enddate -ext subjectAltName)
    if [[ -n $domain ]]; then fields=(-dates -issuer -serial -checkhost "$domain"); fi
    now=$(date +%s) || return 1
    for chain in "$CONF_DIR"/certs/*/fullchain.pem; do
        directory=${chain%/*}
        alias=${directory##*/}
        [[ $alias =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$ && -f $chain && -r $chain ]] || continue
        key=$directory/privkey.pem
        if [[ -z $domain && $offset -gt 0 ]]; then
            offset=$((offset - 1))
            continue
        fi
        if ! metadata=$(LC_ALL=C openssl x509 -in "$chain" -noout "${fields[@]}" 2>/dev/null); then
            [[ -z $domain ]] || continue
            metadata=
        fi
        start='' expiry='' issuer='' serial='' subject='' names=''
        while IFS='=' read -r field value; do
            case "$field" in
                notBefore) start=$value ;;
                notAfter) expiry=$value ;;
                issuer) issuer=${value//[[:cntrl:]]/ } ;;
                serial) serial=$value ;;
                subject) subject=${value//[[:cntrl:]]/ } ;;
                *DNS:*) names=${field//DNS:/}; names=${names#"${names%%[![:space:]]*}"} ;;
            esac
        done <<<"$metadata"
        if [[ -n $domain ]]; then
            [[ -f $key && -r $key && $metadata == *' does match certificate' ]] || continue
            before=$(LC_ALL=C date -d "$start" +%s 2>/dev/null) || continue
            after=$(LC_ALL=C date -d "$expiry" +%s 2>/dev/null) || continue
            (( before <= now && now < after )) || continue
            cert_public=$(openssl x509 -in "$chain" -noout -pubkey 2>/dev/null) || continue
            key_public=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) || continue
            [[ $cert_public == "$key_public" ]] || continue
            if (( offset > 0 )); then
                offset=$((offset - 1))
                continue
            fi
            printf '%s\t%s · 到期 %s\t签发者 %s，序列号 %s\n' "$alias" "$domain" "$expiry" "$issuer" "$serial"
        else
            description="到期 ${expiry:-未知}"
            if [[ -z $metadata ]]; then description='无法读取证书'
            elif [[ ! -f $key || ! -r $key ]]; then description="缺少私钥 · $description"
            elif after=$(LC_ALL=C date -d "$expiry" +%s 2>/dev/null) && (( now >= after )); then
                description="已过期 · $expiry"
            fi
            printf '%s\t%s\t%s · %s\n' "$alias" "${names:-${subject:-$alias}}" "$alias" "$description"
        fi
        limit=$((limit - 1))
        (( limit > 0 )) || break
    done
}

menu_pick_certificate() {
    local -n cert_domain=$2
    local result replacement
    local -a cert_controls=()
    if [[ ${3:-} == editable ]]; then cert_controls=(--create '更正域名'); fi
    if ! (need openssl); then return 1; fi
    while :; do
        if [[ -n $cert_domain ]]; then
            if menu_pick_page "$1" "查找 TLS 证书 · $cert_domain" "${cert_controls[@]}" \
                --empty '没有可用的证书覆盖该域名。' menu_certificate_rows "$cert_domain"; then
                return 0
            else
                result=$?
                [[ $result == 3 ]] || return "$result"
            fi
        elif [[ ${3:-} != editable ]]; then
            print_error '请先为节点设置 TLS 域名。'
            return 1
        fi
        menu_read_field replacement 'TLS 域名（留空返回）：' domain || return 1
        [[ -n $replacement ]] || return 2
        cert_domain=$replacement
    done
}

menu_find_certificates() {
    local cert answer
    if ! (require_root; need openssl); then
        menu_read '按 Enter 返回：' answer
        return
    fi
    menu_pick_page cert '列出证书' --empty '暂无已导入证书。可用 6 → 3 签发新证书。' \
        --inspect menu_certificate_details menu_certificate_rows || [[ $? == 2 ]]
}

menu_certificate_details() {
    local cert=$1 answer details status=0
    details=$(LC_ALL=C openssl x509 -in "$CONF_DIR/certs/$cert/fullchain.pem" -noout \
        -dates -subject -issuer -serial -ext subjectAltName 2>&1) || status=$?
    if [[ -n ${menu_output:-} ]]; then
        printf '%s\n' "$details" > "$menu_output"
        menu_show_result "证书 · $cert" "$status" cert
        return
    fi
    menu_screen "证书 · $cert"
    printf '%s\n' "$details"
    menu_read '按 Enter 返回：' answer
}

menu_read_certificate_choice() {
    local -n certificate_choice=$1
    while menu_read '证书 [1]：' certificate_choice; do
        case $certificate_choice in
            '') certificate_choice=1; return 0 ;;
            0|1|2|3) return 0 ;;
            *) print_error '请选择 1、2、3 或 0 返回。' ;;
        esac
    done
    return 1
}

menu_read_certificate_email() {
    menu_text '请将 DNS 的 A 记录和已配置的 AAAA 记录指向本机。签发和续期时，公网 TCP 80 须可达且未被占用。' 0 ''
    menu_read_field "$1" "Let's Encrypt 联系邮箱（留空返回）：" email
}

menu_read_certificate_files() {
    local -n import_domain=$1 chain_path=$2 key_path=$3
    local cert_public key_public previous='' replacement
    while :; do
        IFS= menu_read '完整证书链文件路径（留空返回）：' --remember chain_path || return 1
        [[ -n $chain_path ]] || return 2
        if [[ -n $previous && $chain_path == a ]]; then
            menu_read_field replacement 'TLS 域名（留空返回）：' domain || return 1
            [[ -n $replacement ]] || return 2
            import_domain=$replacement
            chain_path=$previous
        fi
        previous=
        if [[ ! -f $chain_path || ! -r $chain_path ]]; then
            print_error '请输入可读取的证书链文件路径'
        elif command -v openssl >/dev/null && ! deployment_certificate_matches "$chain_path" "$import_domain" 2>/dev/null; then
            previous=$chain_path
            print_error "证书无效、已过期或不匹配 $import_domain。可重新填写路径，或按 a 更正域名。"
        else
            break
        fi
    done
    while :; do
        IFS= menu_read '私钥文件路径（留空返回）：' --remember key_path || return 1
        [[ -n $key_path ]] || return 2
        if [[ ! -f $key_path || ! -r $key_path ]]; then
            print_error '请输入可读取的私钥文件路径'
        elif command -v openssl >/dev/null && {
            ! cert_public=$(openssl x509 -in "$chain_path" -noout -pubkey 2>/dev/null) ||
            ! key_public=$(openssl pkey -in "$key_path" -passin pass: -pubout 2>/dev/null) ||
            [[ $cert_public != "$key_public" ]]
        }; then
            print_error '无法读取私钥或私钥与证书不匹配'
        else
            return 0
        fi
    done
}

# Certificate management and the node wizard use the same issuance and import path.
menu_manage_certificate() {
    local mode=$1 domain=${2:-} tag=${3:-} domain_option=${4:---host} title question packages answer status=0
    local cert_name='' email='' chain='' key='' output=${menu_output:-/dev/stdout}
    local -a needed=()
    case $mode in
        issue) title='使用 Certbot 签发新域名证书' ;;
        import) title='导入证书' ;;
        track) title='接管一键部署签发的证书' ;;
    esac
    menu_screen "$title"
    if [[ -z $domain ]]; then
        menu_read_field domain 'TLS 域名（留空返回）：' domain || return 1
        [[ -n $domain ]] || return 0
    fi
    case $mode in
        issue)
            menu_read_certificate_email email || return 1
            [[ -n $email ]] || return 0
            menu_text "继续即同意 Let's Encrypt 服务条款。证书将自动导入，节点使用后自动续期并应用。" 0 ''
            question="为 $domain 签发证书"
            ;;
        import)
            menu_read_certificate_files domain chain key || { [[ $? == 2 ]]; return; }
            question="导入覆盖 $domain 的证书"
            ;;
        track) menu_execute "$title" cert track "$domain"; return ;;
    esac
    packages=$(deployment_packages "$mode" no) || return 1
    if [[ -n $packages ]]; then
        mapfile -t needed <<< "$packages"
        printf '将安装缺少的软件包：%s\n' "${needed[*]}"
    fi
    if [[ -n $tag ]]; then question+="并应用到节点 $tag（Xray 可能短暂重启）"; fi
    menu_confirm "$question？[yes/N]：" answer || return 1
    [[ $answer == yes ]] || return 0
    printf '正在准备证书…\n'
    (
        {
            require_root
            require_managed
            if (( ${#needed[@]} )); then install_dependency_packages "${needed[@]}" || exit 1; fi
        } </dev/null >> "$output" 2>&1
        menu_prepare_certificate "$mode" domain email "$chain" "$key" || exit $?
        {
            printf '域名 %s 的证书已保存为 %s。可用 6 → 1 查看。\n' "$domain" "$cert_name"
            if [[ -n $tag ]]; then
                "$BASH" "$SCRIPT_PATH" wizard node "$tag" "$domain_option" "$domain" --cert "$cert_name"
            fi
        } </dev/null >> "$output" 2>&1
    ) || status=$?
    if [[ -n ${menu_output:-} && -f $menu_output ]]; then menu_show_result "$title" "$status" cert last; fi
}

# Keep the rest of the deployment in memory when a syntactically valid name
# fails ACME validation. Only an explicit confirmation starts another request.
menu_prepare_certificate() {
    local -n requested_domain=$2 contact=$3
    local output=${menu_output:-/dev/stdout} status answer
    while :; do
        if deployment_prepare_certificate "$1" "$requested_domain" "$contact" "$4" "$5" </dev/null >> "$output" 2>&1; then
            return 0
        else
            status=$?
        fi
        [[ $status == 2 && $1 == issue ]] || return 1
        if [[ -n ${menu_output:-} ]]; then
            if menu_show_result "Certbot 签发失败 · $requested_domain" 1 cert-issue last; then return 2
            else [[ $? == 3 ]] || return 1; fi
        elif [[ -t 0 ]]; then
            menu_read '[e] 更正域名或邮箱后重试  [0] 返回：' answer || return 1
            [[ $answer == e || $answer == E ]] || return 2
        else
            return 1
        fi
        menu_screen '重新申请证书'
        menu_read_field requested_domain "TLS 域名 [$requested_domain]（0 返回）：" domain "$requested_domain" zero || return 1
        [[ -n $requested_domain ]] || return 2
        menu_read_field contact "联系邮箱 [$contact]（0 返回）：" email "$contact" zero || return 1
        [[ -n $contact ]] || return 2
        menu_confirm "为 $requested_domain 重新申请并继续？[yes/N]：" answer || return 1
        [[ $answer == yes ]] || return 2
        printf '正在重新申请证书…\n'
    done
}

deployment_prepare_certificate() {
    local mode=$1 domain=$2 email=$3 chain=$4 key=$5 digest managed_dir lineage
    case "$mode" in
        reuse)
            managed_dir=$CONF_DIR/certs/$cert_name
            [[ -f $managed_dir/privkey.pem ]] && deployment_certificate_matches "$managed_dir/fullchain.pem" "$domain" ||
                die '已导入的证书不匹配该域名、已过期或缺少私钥'
            return 0
            ;;
        issue)
            lineage=$(certificate_acme_lineage "$domain") || die '无法生成证书名称'
            "$BASH" "$SCRIPT_PATH" cert issue "$domain" --email "$email" --name "$lineage" || return 2
            cert_name=$("$BASH" "$SCRIPT_PATH" cert track "$domain") || {
                print_error "Certbot 已完成签发检查，但导入或启用续期失败。请排查后从 6 → 7 接管 $domain 的证书。"
                return 1
            }
            return 0
            ;;
    esac

    deployment_certificate_matches "$chain" "$domain" || die '证书不匹配该域名或已过期'
    digest=$(sha256sum < "$chain") || die '无法读取证书链'
    cert_name=deploy-${digest:0:24}
    managed_dir=$CONF_DIR/certs/$cert_name
    if [[ -d $managed_dir ]]; then
        [[ -f $managed_dir/privkey.pem ]] && cmp -s -- "$chain" "$managed_dir/fullchain.pem" &&
            cmp -s -- "$key" "$managed_dir/privkey.pem" || die '已导入的同名证书与当前文件不一致'
    else
        "$BASH" "$SCRIPT_PATH" cert import "$cert_name" "--chain=$chain" "--key=$key" || return 1
    fi
}

menu_deployed_connection() {
    local name=$1 protocol=$2 host=$3 role=$4 link
    if [[ $role != exit ]]; then
        printf '主菜单 4 → 6 管理成员，4 → 9 可开启每小时流量统计。\n'
    fi
    if link=$("$BASH" "$SCRIPT_PATH" url "$name" default); then
        if [[ $role == exit ]]; then
            printf '落地机连接链接。在线路机选 9 → 2，按提示粘贴。\n'
        else
            printf '客户端分享链接。请导入应用并妥善保管凭据。\n'
        fi
        printf '%s\n' "$link"
    elif [[ $protocol == vmess ]]; then
        printf 'VMess 客户端地址为 %s。用 bash xrayctl.sh info %s --show-secret 查看端口、UUID 和传输参数。\n' \
            "$host" "$name"
    else
        printf '可在 2 → 4 修改连接地址，再从 2 → 8 为用户 default 重新导出链接。\n' >&2
    fi
}

menu_create_node() (
    local name=$1 protocol=$2 host=$3
    shift 3
    if [[ -n ${menu_output:-} ]]; then
        menu_screen '正在创建节点'
        exec </dev/null > "$menu_output" 2>&1
    fi
    "$BASH" "$SCRIPT_PATH" add "$name" "$@" || return
    menu_deployed_connection "$name" "$protocol" "$host" add
)

menu_exit_source_hint() {
    if [[ $1 == socks ]]; then
        menu_text '填写线路机在加密隧道里的 IP，例如 10.50.0.3/32。' 0 ''
    else
        menu_text '填写落地机实际看到的线路机来源 IP。公网直连通常填写线路机的公网出口 IP，例如 203.0.113.10/32。' 0 ''
    fi
    menu_text '单台可直接填 IP。多台用空格或逗号分隔同一 IP 版本的地址或网段。IPv4 单地址用 /32，IPv6 用 /128。' 0 ''
}

menu_exit_address_hint() {
    case "$1" in
        tls) menu_text '填写线路机能访问的落地机域名，TLS 证书须匹配这个域名。' 0 '' ;;
        socks) menu_text '填写这台落地机自己的隧道 IP，例如 10.50.0.2。' 0 '' ;;
        wireguard)
            menu_text '填写线路机能访问的落地机地址。填写 IP 时将绑定该 IP 出网，地址须在本机可用。填写域名时默认走 IPv4，须有 A 记录。' 0 ''
            ;;
        *)
            menu_text '填写这台落地机自己的 IP 或域名，线路机将通过这个地址连接。' 0 ''
            menu_text '公网连接用落地机的公网 IP 或解析到它的域名。走私网可用落地机的私网 IP。' 0 ''
            ;;
    esac
}

menu_read_exit_link() {
    local -n entered_link=$1
    local upstream_password
    while :; do
        IFS= menu_read "落地机连接链接（输入不回显，留空$2）：" -s entered_link || return 1
        printf '\n'
        if [[ -z $entered_link ]]; then
            upstream_protocol=
            return 0
        fi
        # deployment_read_upstream accepts at most 1024 characters including the newline.
        if (( ${#entered_link} > 1023 )) || [[ $entered_link == *[[:cntrl:]]* ]]; then
            print_error '落地机连接链接过长或包含控制字符，请重新粘贴单行链接。'
            continue
        fi
        if [[ $entered_link == wireguard://* ]]; then
            if wireguard_parse_invite "$entered_link"; then
                wireguard_pending=yes
            elif wireguard_parse_link "$entered_link"; then
                (wireguard_require_relay_key "$wireguard_relay_key") || continue
            else
                print_error '无效的 WireGuard 落地机配对链接'
                continue
            fi
            upstream_protocol=wireguard
            return 0
        fi
        if deployment_parse_link "$entered_link"; then return 0; fi
        print_error '无效的落地机连接链接，请重新粘贴完整链接。'
    done
}

menu_deploy_role() (
    local role=$1 protocol=$2 security=${3:-tls} preset=${4:-} title default_name selection name port listen source= domain= version=
    local target host= result
    local cert_mode=none cert_name= email= cert_chain= cert_key= answer packages install_needed=no exit_link= deferred_relay=no
    local upstream_protocol='' upstream_host='' upstream_port='' upstream_user=''
    local wireguard_relay_key= wireguard_exit_key= wireguard_endpoint= wireguard_host= wireguard_slot=
    local pairing_link relay_link= wireguard_pending=no upstream_tag selected_outbound=
    local socks_listen_prompt='本机系统 VPN 的隧道 IP（留空返回）：' socks_source_prompt='允许连接的线路机来源 IP 或 CIDR：' socks_default= wg_sources=
    local -a args package_list=() node_args=() transport_args=()
    case "$role" in
        standalone) title='独立节点'; default_name=node1 ;;
        relay) title='线路机'; default_name=entry ;;
        exit) title='落地机'; default_name=exit-node ;;
    esac
    if [[ $protocol == wireguard ]]; then title='WireGuard 落地机'; fi
    if [[ $protocol == socks-tls ]]; then title='SOCKS5 + TLS 落地机'; fi
    menu_screen "${title}一键部署"
    if [[ $protocol == wireguard ]]; then
        printf '%s\n\n' '先部署落地机。线路机导入落地机链接后会生成回传链接，用于完成配对。'
        menu_text 'WireGuard 使用线路机公钥配对。若还要限制 UDP 来源，填写落地机实际看到的线路机出口 IP，可在 1 → 11 设置。部署预览会给出一键命令。' 0 ''
    elif [[ $role == exit && $protocol == socks ]]; then
        printf '%s\n' '可先用主菜单 1 → 8 在两台主机配对系统 WireGuard，再填写该 VPN 的隧道 IP。其他已有加密 VPN 也可使用。'
    elif [[ $protocol == socks-tls ]]; then
        printf '%s\n' 'Xray 使用 TLS 加密这段 SOCKS5 连接。请准备落地机域名、证书和线路机允许的来源 IP。'
        printf '%s\n' '使用原生 WireGuard 时，在落地机选 9 → 3 → 3。已有落地节点可用 1 → 9 导出待配对链接。'
        printf '%s\n\n' '在线路机选 9 → 2 → 2 并粘贴 wireguard:// 链接。SOCKS5 入口在线路机，流量通过 WireGuard 到落地机。'
    fi
    deployment_preflight || return 1
    if [[ ! -e $STATE ]]; then
        install_needed=yes
        menu_read_field version 'Xray 内核固定版本 [v26.11.9]（0 返回）：' version v26.11.9 zero || return 1
        [[ -n $version ]] || return 0
    fi
    if menu_read_new_tag name '节点名' inbounds "$default_name"; then :; else [[ $? == 2 ]]; return; fi

    if [[ $role == relay ]] && menu_has_relay_outbound; then
        if menu_pick_page selected_outbound '线路机 · 选择已有落地机出站' \
            --create '粘贴新链接或稍后配置' menu_outbound_rows relay; then
            printf '将复用落地机出站 %s。\n' "$selected_outbound"
        else
            case $? in
                2) return 0 ;;
                3) ;;
                *) return 1 ;;
            esac
        fi
    fi
    if [[ $role == relay && -z $selected_outbound ]]; then
        printf '%s\n' '粘贴落地机生成的连接链接。支持 SOCKS5 + TLS、Trojan + TLS、私网 SOCKS5 和 WireGuard。'
        menu_read_exit_link exit_link 稍后配置 || return 1
        if [[ -z $exit_link ]]; then deferred_relay=yes; fi
    fi
    if [[ $role == exit && $protocol == wireguard ]]; then
        listen=::
        menu_exit_address_hint wireguard
        menu_read_local_address '线路机可访问的落地机 IP 或域名（留空返回）：' wireguard_host wireguard || return 1
        [[ -n $wireguard_host ]] || return 0
        menu_read_field port 'WireGuard UDP 端口 [51820]：' port 51820 || return 1
        while :; do
            IFS= menu_read '线路机 WireGuard 配对链接（可留空）：' relay_link || return 1
            [[ -n $relay_link ]] || break
            if wireguard_relay_key=$(wireguard_parse_identity "$relay_link"); then break; fi
            print_error '请提供线路机未绑定落地机的 WireGuard 配对链接'
        done
    elif [[ $role == exit ]]; then
        if [[ $protocol == socks ]]; then
            if [[ -f $SYSTEM_WG_CONFIG ]] && systemctl is-active --quiet "$SYSTEM_WG_SERVICE" &&
               [[ -n $(ip -o -4 addr show dev "$SYSTEM_WG_INTERFACE" to 10.50.0.2/32 2>/dev/null) ]]; then
                socks_default=10.50.0.2
                socks_listen_prompt="本机系统 VPN 的隧道 IP [$socks_default]："
            fi
            menu_exit_address_hint socks
            menu_read_local_address "$socks_listen_prompt" listen tunnel || return 1
            listen=${listen:-$socks_default}
            [[ -n $listen ]] || return 0
            if [[ -n $socks_default && $listen == "$socks_default" ]]; then
                wg_sources=$(wg show "$SYSTEM_WG_INTERFACE" allowed-ips 2>/dev/null | awk '{print $2}') || wg_sources=
                if [[ $wg_sources == *$'\n'* ]]; then
                    printf '可填写以下一个或多个已配对的线路机隧道地址：\n%s\n' "$wg_sources"
                    wg_sources=
                elif [[ $wg_sources =~ ^10\.50\.0\.[0-9]{1,3}/32$ ]]; then
                    socks_source_prompt="允许连接的线路机来源 IP 或 CIDR [$wg_sources]："
                else
                    wg_sources=
                fi
            fi
        fi
        menu_exit_source_hint "$protocol"
        while :; do
            menu_read "$socks_source_prompt" --remember source || return 1
            source=${source:-$wg_sources}
            [[ -n $source ]] || return 0
            if [[ $protocol == trojan || $protocol == socks-tls ]]; then
                case "$source" in
                    *:*) listen=:: ;;
                    *) listen=0.0.0.0 ;;
                esac
            fi
            if source=$(exit_allowed_sources "$listen" "$source" "$protocol"); then break; fi
        done
    else
        case "$protocol" in
            socks|http) listen=127.0.0.1 ;;
            *)
                menu_read_local_address '客户端入站监听 IP（留空或 0 返回）：' listen client-ip || return 1
                [[ -n $listen && $listen != 0 ]] || return 0
                ;;
        esac
    fi

    if [[ $protocol == vless && $security == reality ]]; then
        menu_read_field port '监听端口 [443]：' port 443 || return 1
        menu_read_field target 'REALITY 目标 TLS 域名（可附端口，留空返回）：' target || return 1
        [[ -n $target ]] || return 0
        node_args+=(--security reality --target "$target")
    elif [[ $protocol == shadowsocks ]]; then
        menu_read_field port '监听端口 [443]：' port 443 || return 1
    elif [[ $protocol == socks || $protocol == http ]]; then
        local default_port=1080
        if [[ $protocol == http ]]; then default_port=8080; fi
        if [[ $role == exit ]]; then
            menu_read_field port "监听端口 [$default_port]：" port "$default_port" || return 1
        else
            while :; do
                menu_read "本机 $listen 监听端口 [$default_port]（v4 / v6 切换回环 IP，0 返回）：" --remember port || return 1
                case ${port,,} in
                    v4) listen=127.0.0.1 ;;
                    v6) listen=::1 ;;
                    0) return 0 ;;
                    *) port=${port:-$default_port}; menu_validate_field port "$port" && break ;;
                esac
            done
            host=$listen
        fi
    elif [[ $protocol != wireguard ]]; then
        if [[ $role != exit ]]; then
            menu_tls_transport "$protocol" yes transport_args "$preset" || {
                result=$?
                [[ $result == 2 ]]
                return
            }
            node_args+=("${transport_args[@]}")
        fi
        menu_read_field port 'TLS 监听端口 [443]：' port 443 || return 1
        if [[ $role == exit ]]; then menu_exit_address_hint tls; fi
        menu_read_field domain 'TLS 域名（留空返回）：' domain || return 1
        [[ -n $domain ]] || return 0
        while :; do
            menu_screen "TLS 证书 · $domain"
            menu_item 1 '自动签发和续期'
            menu_item 2 '导入文件'
            menu_item 3 '使用已导入证书'
            menu_item 0 返回
            menu_read_certificate_choice selection || return 1
            case $selection in
                1)
                    cert_mode=issue
                    while [[ $port =~ ^0*80$ ]]; do
                        print_error '自动签发和续期需要预留 TCP 80，请为 TLS 节点选择其他端口'
                        menu_read_field port 'TLS 监听端口 [443]：' port 443 || return 1
                    done
                    menu_read_certificate_email email || return 1
                    [[ -n $email ]] || continue
                    ;;
                2)
                    cert_mode=import
                    menu_read_certificate_files domain cert_chain cert_key || { [[ $? == 2 ]] && continue; return 1; }
                    ;;
                3)
                    cert_mode=reuse
                    menu_pick_certificate cert_name domain editable || { [[ $? == 2 ]] && continue; return 1; }
                    ;;
                0) return 0 ;;
            esac
            break
        done
    fi

    if [[ $role != exit && -z $host ]] && ! client_uses_local_tls "$listen" "$domain"; then
        menu_client_host host "$listen" || return 1
        [[ $host != 0 ]] || return 0
        node_args+=(--host "$host")
    fi

    menu_screen '部署预览'
    packages=$(deployment_packages "$cert_mode" "$install_needed") || return 1
    if [[ -n $packages ]]; then
        mapfile -t package_list <<< "$packages"
        printf '缺少的软件包：%s\n' "${package_list[*]}"
    fi
    if [[ $install_needed == yes ]]; then
        printf '将部署 Xray 内核 %s 并启用服务。\n' "$version"
    fi
    if [[ $cert_mode == issue ]]; then
        printf '%s注意：%s继续即同意 Let’s Encrypt 服务条款。脚本会申请证书并启用自动续期。\n' "${menu_warn:-}" "${menu_reset:-}"
    fi
    if [[ $protocol == wireguard ]]; then
        printf '将创建 WireGuard 落地节点 %s，监听 %s 的 UDP %s 端口。\n' "$name" "$listen" "$port"
        printf '线路机连接地址 %s。\n' "$wireguard_host"
        menu_text '请放行对应 UDP 端口。若要启用本机来源限制，可在落地机的另一终端执行下面的命令，再输入线路机的实际来源 IP 或 CIDR。重启后请重新检查。' 0 ''
        wireguard_firewall_command_line "$((10#$port))"
        printf '部署完成后将显示落地机 WireGuard 配对链接。\n'
    else
        printf '将创建节点 %s，监听 %s 的 TCP %s 端口。\n' "$name" "$listen" "$port"
        if [[ $role == exit ]]; then
            if [[ -n $domain ]]; then printf '客户端连接地址 %s。\n' "$domain"; fi
            printf '仅转发来自线路机来源 %s 的流量。\n' "$source"
        else
            menu_client_summary "$listen" "${host:-$domain}" "$role"
        fi
        if [[ $role == exit && $protocol == socks ]]; then
            printf '认证方式为 SOCKS5 账号密码。请确保线路机经已有加密隧道访问该端口。\n'
        fi
    fi
    if [[ -n $selected_outbound ]]; then
        printf '节点 %s 将复用落地机出站 %s，保留原出站配置。\n' "$name" "$selected_outbound"
    elif [[ $upstream_protocol == wireguard ]]; then
        printf '上游将使用原生 WireGuard，落地地址为 %s（UDP）。\n' "$wireguard_endpoint"
        printf '登记回传链接后使用%s。\n' "$(wireguard_egress_hint "$wireguard_endpoint")"
    elif [[ $upstream_protocol == socks ]]; then
        printf '上游将使用认证 SOCKS5，经已有加密隧道访问 %s 的 TCP %s 端口。\n' "$upstream_host" "$upstream_port"
    elif [[ $upstream_protocol == socks-tls ]]; then
        printf '上游将使用 SOCKS5 + TLS，并验证 %s 的证书。落地端口为 TCP %s。\n' "$upstream_host" "$upstream_port"
    elif [[ $deferred_relay == yes ]]; then
        printf '%s\n' '本次只配置客户端入口。配置落地机出站前，此节点的流量会被阻断。'
    fi
    menu_confirm '开始部署？[yes/N]：' answer || return 1
    [[ $answer == yes ]] || return 0

    if [[ -n ${menu_output:-} ]]; then
        menu_screen '正在部署'
        printf '正在安装或配置 Xray，完成后将显示结果。\n'
    fi
    {
        if (( ${#package_list[@]} )); then
            install_dependency_packages "${package_list[@]}" || return 1
        fi
        deployment_preflight || return 1
        if [[ ! -e $STATE ]]; then
            "$BASH" "$SCRIPT_PATH" install --version "$version" || return 1
        fi
    } </dev/null >> "${menu_output:-/dev/stdout}" 2>&1
    if [[ $cert_mode != none ]]; then
        menu_prepare_certificate "$cert_mode" domain email "$cert_chain" "$cert_key" || { [[ $? == 2 ]]; return; }
    fi
    if [[ -n ${menu_output:-} ]]; then exec </dev/null >> "$menu_output" 2>&1; fi
    if [[ $deferred_relay == no && -z $selected_outbound ]] && initial_configuration; then
        args=(init "$role" "$name")
        if ! service_active; then "$BASH" "$SCRIPT_PATH" start || return 1; fi
    else
        args=(wizard create "$role" "$name")
    fi
    args+=(--port "$port" --listen "$listen")
    if [[ $role == exit && $protocol == wireguard ]]; then
        args+=(--wireguard --host "$wireguard_host")
        if [[ -n $relay_link ]]; then args+=(--wireguard-peer-link "$relay_link"); fi
    elif [[ $role == exit ]]; then
        args+=(--source "$source")
        if [[ $protocol == socks-tls ]]; then args+=(--socks-tls); fi
    else
        args+=(--protocol "$protocol" "${node_args[@]}")
    fi
    if [[ $cert_mode != none ]]; then args+=(--cert "$cert_name" --domain "$domain"); fi
    if [[ -n $selected_outbound ]]; then
        args+=(--outbound "$selected_outbound")
    elif [[ $role == relay && -n $exit_link ]]; then
        new_workdir
        printf '%s\n' "$exit_link" > "$WORK/exit-link" || return 1
        unset exit_link
        args+=(--exit-link "$WORK/exit-link")
    fi
    "$BASH" "$SCRIPT_PATH" "${args[@]}" || return 1
    if [[ $protocol == wireguard ]]; then
        printf 'WireGuard 落地节点 %s 已部署。\n' "$name"
        printf '如需限制 UDP %s 来源，返回配置向导或选主菜单 1 → 11。\n' "$port"
        if [[ -z $wireguard_relay_key ]]; then
            if pairing_link=$("$BASH" "$SCRIPT_PATH" wireguard invite "$name"); then
                printf '落地机配对链接。在线路机选 9 → 2，导入后回这里登记线路机。\n%s\n' "$pairing_link"
                if [[ -n ${menu_output:-} ]]; then
                    printf '%s\n' "$name" > "$menu_output.pairing"
                else
                    menu_pair_wireguard "$name"
                fi
            else
                printf '可在落地机选 1 → 9 重新导出待配对链接。\n' >&2
            fi
        elif pairing_link=$("$BASH" "$SCRIPT_PATH" wireguard link "$name" "$wireguard_host" "$wireguard_relay_key"); then
            printf 'WireGuard 配对链接。在线路机选 9 → 2，按提示粘贴。\n%s\n' "$pairing_link"
        else
            printf '可在落地机选择 1 → 5 重新导出配对链接。\n' >&2
        fi
        return
    fi
    printf '%s部署完成。%s\n' "${menu_ok:-}" "${menu_reset:-}"
    if [[ $role == relay ]]; then
        if [[ -n $selected_outbound ]]; then
            printf '已复用落地机出站 %s。可在节点进度页测试实际联通。\n' "$selected_outbound"
        elif [[ $deferred_relay == yes ]]; then
            printf '%s\n' '请先在节点进度页的「连接与路由」中选择已有落地机出站或导入链接。'
        elif [[ $wireguard_pending == yes ]]; then
            printf '%s\n' '请先在落地机登记下方的 WireGuard 回传链接，再连接客户端。'
        fi
        if ip_is_loopback "$listen"; then
            printf '此入口监听 %s，仅供线路机本机应用连接。\n' "$listen"
        fi
        if ! service_active; then
            printf '%s\n' '请在节点进度页启动 Xray 服务。'
        fi
    fi
    menu_deployed_connection "$name" "$protocol" "${host:-$domain}" "$role"
    if [[ $upstream_protocol == wireguard ]]; then
        upstream_tag=$(jq -r --arg tag "$name" '.wizard_upstreams[$tag] // "upstream"' -- "$STATE") || return 1
        if pairing_link=$("$BASH" "$SCRIPT_PATH" wireguard relay-link "$upstream_tag"); then
            printf '\n线路机回传链接。请在落地机按 a 或选 1 → 3 登记，以同步出口 IP。\n%s\n' "$pairing_link"
        else
            printf '可在线路机选 1 → 10 重新导出回传链接。\n' >&2
        fi
    fi
)

menu_deploy_wizard() {
    local status=0 choice title=部署结果 pair_tag=
    if [[ $1 == add ]]; then
        title=创建节点
        menu_create_node "${@:2}" || status=$?
    else
        menu_deploy_role "$@" || status=$?
    fi
    if [[ -n ${menu_output:-} ]]; then
        if [[ -f $menu_output.pairing ]]; then
            IFS= read -r pair_tag < "$menu_output.pairing" || return 1
            rm -f -- "$menu_output.pairing"
        fi
        if [[ -f $menu_output ]]; then
            menu_show_result "$title" "$status" deploy last "$pair_tag" || return 1
        elif (( status )); then
            menu_read '按 Enter 返回菜单：' choice || return 1
        fi
    fi
    return 0
}

menu_exit_socks() {
    local -a options=()
    if [[ ${protocol_step:-no} == yes ]]; then options+=(--step); fi
    menu_page 'SOCKS5 落地机 · 选择加密方式' '返回' "${options[@]}" \
        'SOCKS5 + TLS|menu_deploy_wizard exit socks-tls|||Xray 直接加密线路机到落地机的连接，需要域名和 TLS 证书。' \
        'SOCKS5（使用已有系统 VPN）|menu_deploy_wizard exit socks|||在已有的加密隧道 IP 上监听，可在主菜单 1 → 8 配对系统 WireGuard。' || [[ $? == 2 ]]
}

menu_deploy_protocol() {
    local role=$1 title guide=${2:-} protocol_step=${4:-no}
    local -a extra=() options=()
    if [[ $protocol_step == yes ]]; then options+=(--step); fi
    if [[ ${3:-} == inspect ]]; then
        extra+=("选择已有节点|menu_wizard_choose_node $role")
    fi
    case "$role" in
        standalone) title='独立节点 · 选择入站' ;;
        relay)
            title='线路机 · 选择客户端连接协议'
            guide+=${guide:+$'\n'}'先选应用连接线路机时使用的协议，再选择已有落地机出站或粘贴落地机链接。'
            ;;
        exit)
            menu_page '落地机 · 选择链路' '返回' "${options[@]}" --guide "$guide" \
                'Trojan + TLS|menu_deploy_wizard exit trojan' \
                'SOCKS5（落地机监听）|menu_exit_socks|||可用 Xray 的 TLS 加密，或通过已有系统 VPN 连接。' \
                'WireGuard（由 Xray 建立隧道）|menu_deploy_wizard exit wireguard' "${extra[@]}"
            return
            ;;
    esac
    menu_page "$title" '返回' "${options[@]}" --guide "$guide" \
        "VLESS + TLS|menu_deploy_wizard $role vless" \
        "本机 SOCKS5|menu_deploy_wizard $role socks" \
        "VLESS REALITY + Vision|menu_deploy_wizard $role vless reality" \
        "Shadowsocks 2022|menu_deploy_wizard $role shadowsocks" \
        "Trojan + TLS|menu_deploy_wizard $role trojan" \
        "VMess + TLS|menu_deploy_wizard $role vmess" \
        "本机 HTTP 代理|menu_deploy_wizard $role http" \
        "VLESS + XHTTP + TLS|menu_deploy_wizard $role vless tls xhttp" "${extra[@]}"
}

wireguard_firewall_command_line() {
    local port=$1
    shift
    if (( $# )); then
        printf 'sudo bash %q firewall wireguard apply %s' "$SCRIPT_PATH" "$port"
        printf ' %q' "$@"
        printf '\n'
    else
        printf 'read -r -p "线路机来源 IP 或 CIDR: " xrayctl_wg_source && sudo bash %q firewall wireguard apply %s --allow "$xrayctl_wg_source"\n' \
            "$SCRIPT_PATH" "$port"
    fi
}

menu_wireguard_firewall_action() (
    local operation=$1 default_port=$2 port= value cidr answer package
    local -a sources=() flags=() networks=()
    menu_screen '限制 WireGuard UDP 来源'
    while :; do
        menu_read "落地机 UDP 端口 [$default_port]（0 返回）：" port || return 1
        [[ $port != 0 ]] || return 0
        port=${port:-$default_port}
        if (require_port "$port"); then break; fi
    done
    port=$((10#$port))
    case "$operation" in
        show) menu_execute 'WireGuard UDP 来源限制' firewall wireguard show "$port"; return ;;
        remove)
            menu_wizard_change "移除 Xrayctl 为 UDP $port 设置的本机来源限制。" firewall wireguard remove "$port" --yes
            return
            ;;
    esac
    menu_text '填写落地机看到的线路机出口 IP 或 CIDR。单台线路机可以直接填 IP，多个来源用空格分开。' 0 ''
    while IFS= menu_read '允许的线路机来源 IP 或 CIDR（留空返回）：' value; do
        IFS=$' \t' read -r -a sources <<< "$value"
        (( ${#sources[@]} )) || return 0
        flags=() networks=()
        for value in "${sources[@]}"; do
            cidr=$(firewall_wireguard_source "$value") || break
            networks+=("${cidr#* }")
            flags+=(--allow "${cidr#* }")
        done
        if (( ${#networks[@]} == ${#sources[@]} )); then break; fi
    done
    (( ${#flags[@]} && ${#networks[@]} == ${#sources[@]} )) || return 1
    if [[ $operation == command ]]; then
        printf '\n%s\n' '在落地机的另一终端运行以下命令。已登录 root 时可省略 sudo。'
        wireguard_firewall_command_line "$port" "${flags[@]}"
        menu_read '按 Enter 返回：' answer
        return
    fi
    menu_text "UDP $port 将只允许来源 ${networks[*]}。请核对线路机的出口 IP，已有的云安全组和其他防火墙规则仍需放行。" 0 ''
    menu_confirm '应用此来源限制？[yes/N]：' answer || return 1
    [[ $answer == yes ]] || return 0
    if ! command -v nft >/dev/null; then
        menu_confirm '缺少 nft，请安装 nftables？[yes/N]：' package || return 1
        [[ $package == yes ]] || return 0
        install_dependency_packages nftables || return 1
    fi
    menu_execute 'WireGuard UDP 来源限制' firewall wireguard apply "$port" "${flags[@]}"
)

menu_wireguard_firewall() {
    local port=${1:-51820}
    local guide=$'填写落地机实际看到的线路机来源 IP。该限制适用于所选 UDP 端口。\n本机规则即时生效，重启或防火墙重载后请重新检查。'
    if ! (require_port "$port") 2>/dev/null; then port=51820; fi
    menu_page 'WireGuard UDP 来源限制' '返回' --guide "$guide" \
        "应用来源限制|menu_wireguard_firewall_action apply $port" \
        "生成一键命令|menu_wireguard_firewall_action command $port" \
        "查看当前限制|menu_wireguard_firewall_action show $port" \
        "移除来源限制|menu_wireguard_firewall_action remove $port"
}

menu_wireguard_target_rows() {
    local offset=$1 limit=$2 direction=$3
    [[ -r $STATE && ! -L $STATE ]] || return 0
    node_jq "$MENU_PICK_FILTER"'
        . as $state
        | menu_rows($offset; $limit;
          (select($direction != "outbound") | .config.inbounds[] | select(.protocol == "wireguard")
           | .tag as $tag | ["inbound/\($tag)", "\($tag)（落地入站）",
             "UDP \(.port)" + (if ($state.disabled_nodes | index($tag)) != null then " · 已停用" else "" end)]),
          (select($direction != "inbound") | .config.outbounds[] | select(.protocol == "wireguard")
           | ["outbound/\(.tag)", "\(.tag)（WireGuard 出站）",
             ((.settings.peers[0].endpoint // "") | tostring | gsub("[[:cntrl:]]"; "?"))]))
        | @tsv
    ' -r --arg direction "$direction" --argjson offset "$offset" --argjson limit "$limit" "$STATE"
}

menu_wireguard_peer_rows() {
    local offset=$1 limit=$2 tag=$3
    [[ -r $STATE && ! -L $STATE ]] || return 0
    wireguard_jq "$MENU_PICK_FILTER"'
        wg_peers($tag)
        | menu_rows($offset; $limit; .[]
          | [.publicKey, (if .name == "" then "" else .name + " · " end) + "隧道编号 \(.slot) · \(.publicKey)",
             "出口 " + (.sendThrough // "系统选择") + " · " + (.allowedIPs | join("、")) +
             (if .remark == "" then "" else " · " + .remark end)])
        | @tsv
    ' -r --arg tag "$tag" --argjson offset "$offset" --argjson limit "$limit" "$STATE"
}

menu_wireguard_peer_action() {
    local operation=$1 tag=$2 public_key=$3
    if [[ $operation == remove ]]; then
        menu_wizard_change "移除 $tag 的 WireGuard 对端 $public_key。Xray 可能短暂重启。" \
            wireguard peer remove "$tag" "$public_key" --yes
    else
        menu_wireguard_export_selected "$operation" "$tag" "$public_key"
    fi
}

menu_wireguard_export_selected() {
    local operation=$1 tag=$2 public_key=${3:-} host saved_host title
    local -a export_args
    saved_host=$(node_jq '.advertise[$tag] // ""' -r --arg tag "$tag" "$STATE") || return 1
    if ! wireguard_host_valid "$saved_host"; then saved_host=; fi
    case "$operation" in
        invite) title='落地机待配对链接' ;;
        link) title='落地机已配对链接' ;;
        profile) title='标准 WireGuard 配置模板' ;;
    esac
    menu_screen "$title"
    menu_exit_address_hint wireguard
    menu_read_local_address "线路机可访问的落地机 IP 或域名${saved_host:+ [$saved_host]}（0 返回）：" host wireguard zero || return 1
    [[ $host != 0 ]] || return 0
    host=${host:-$saved_host}
    [[ -n $host ]] || return 0
    export_args=("$tag" "$host")
    if [[ -n $public_key ]]; then export_args+=("$public_key"); fi
    menu_execute "$title" wireguard "$operation" "${export_args[@]}"
}

menu_wireguard_landing_action() {
    local operation=$1 tag=${2:-} wg_landing_row wg_chosen_peer status
    if [[ -z $tag ]]; then
        menu_pick_page wg_landing_row '选择 WireGuard 落地节点' --empty '没有 WireGuard 落地节点。' \
            menu_wireguard_target_rows inbound || { status=$?; [[ $status == 2 ]]; return; }
        tag=${wg_landing_row#*/}
    fi
    case "$operation" in
        add) menu_pair_wireguard "$tag" yes ;;
        invite) menu_wireguard_export_selected invite "$tag" ;;
        *)
            menu_pick_page wg_chosen_peer "选择 WireGuard 对端 · $tag" --empty '此落地节点没有已登记的对端。' \
                menu_wireguard_peer_rows "$tag" || { status=$?; [[ $status == 2 ]]; return; }
            if [[ $operation == list ]]; then
                menu_page "WireGuard 对端 · $wg_chosen_peer" '返回' --step \
                    "导出配对链接|menu_wireguard_peer_action link $tag $wg_chosen_peer" \
                    "导出标准 WireGuard 配置模板|menu_wireguard_peer_action profile $tag $wg_chosen_peer" \
                    "移除该对端|menu_wireguard_peer_action remove $tag $wg_chosen_peer" || [[ $? == 2 ]]
            else
                menu_wireguard_peer_action "$operation" "$tag" "$wg_chosen_peer"
            fi
            ;;
    esac
}

menu_wireguard_choose_target() {
    local direction=$1 wg_target_row tag status
    menu_pick_page wg_target_row '选择 WireGuard 节点与出站' --empty '没有匹配的 WireGuard 节点或出站。' \
        menu_wireguard_target_rows "$direction" || { status=$?; [[ $status == 2 ]]; return; }
    tag=${wg_target_row#*/}
    if [[ $direction == outbound ]]; then
        menu_execute '线路机回传链接' wireguard relay-link "$tag"
    elif [[ $wg_target_row == inbound/* ]]; then
        menu_page "WireGuard 落地机 · $tag" '返回' --step \
            "查看节点参数|info $tag" \
            "选择对端|menu_wireguard_landing_action list $tag" \
            "登记线路机或添加对端|menu_wireguard_landing_action add $tag" \
            "导出待配对链接|menu_wireguard_landing_action invite $tag" || [[ $? == 2 ]]
    else
        menu_page "WireGuard 出站 · $tag" '返回' --step \
            "查看出站参数|outbound list $tag" \
            "导出线路机回传链接|wireguard relay-link $tag" || [[ $? == 2 ]]
    fi
}

menu_wireguard() {
    local guide=$'落地机部署后，在线路机导入待配对链接，再回落地机用 3 登记回传链接。\n用 11 限制 WireGuard UDP 来源，或生成一键命令。'
    menu_page 'WireGuard 管理' '返回' --guide "$guide" \
        '列出 WireGuard 节点与出站|menu_wireguard_choose_target all' \
        '列出落地节点的对端|menu_wireguard_landing_action list' \
        '登记线路机或添加对端|menu_wireguard_landing_action add' \
        '移除对端|menu_wireguard_landing_action remove' \
        '导出 xrayctl 配对链接|menu_wireguard_landing_action link' \
        '导出标准 WireGuard 配置模板|menu_wireguard_landing_action profile' \
        '生成或导出线路机未绑定配对链接|wireguard relay-link||yes' \
        '系统 WireGuard（供 SOCKS5 使用）|menu_system_wireguard' \
        '导出落地机待配对链接|menu_wireguard_landing_action invite' \
        '导出线路机回传链接|menu_wireguard_choose_target outbound' \
        '限制 WireGuard UDP 来源|menu_wireguard_firewall'
}

menu_system_wireguard_firewall() {
    local port=
    if [[ -f $SYSTEM_WG_CONFIG && ! -L $SYSTEM_WG_CONFIG ]]; then
        port=$(awk '$1 == "ListenPort" && $2 == "=" {print $3; exit}' "$SYSTEM_WG_CONFIG") || port=
    fi
    menu_wireguard_firewall "${port:-51820}"
}

menu_system_wireguard_listen() {
    local input peer endpoint port
    local -a menu_args options=()
    menu_screen '在落地机启动系统 WireGuard'
    while IFS= menu_read '线路机公钥（也可输入 公钥 IP或域名 [端口]，留空返回）：' input; do
        [[ -n $input && $input != 0 ]] || return 0
        if ! menu_arguments "$input" || (( ${#menu_args[@]} < 1 || ${#menu_args[@]} > 3 )); then
            print_error '请输入线路机公钥，可在后面加落地机地址和端口。'
            continue
        fi
        peer=${menu_args[0]} endpoint=${menu_args[1]-} port=${menu_args[2]-}
        if ! wireguard_normalize_public_key "$peer" >/dev/null; then
            print_error '无效的线路机系统 WireGuard 公钥'
            continue
        fi
        if [[ -n $endpoint ]] && ! menu_validate_field wireguard "$endpoint"; then endpoint=; fi
        if [[ -z $endpoint ]]; then
            menu_read_local_address '线路机可访问的落地机 IP 或域名（留空返回）：' endpoint wireguard || return 1
            [[ -n $endpoint ]] || return 0
        fi
        if (( ${#menu_args[@]} == 1 )) || { [[ -n $port ]] && ! (require_port "$port"); }; then
            menu_read_field port 'UDP 端口（回车使用已配置端口或 51820）：' port || return 1
        fi
        if [[ -n $port ]]; then options+=("$port"); fi
        menu_wizard_change "将启动系统 WireGuard，并用 $endpoint 导出落地机的配对链接。" \
            wireguard system listen "$peer" "$endpoint" "${options[@]}"
        return
    done
    return 1
}

menu_system_wireguard() {
    local guide=$'先在线路机取公钥，再在落地机填公钥并导出配对链接，最后回到线路机导入。\n确认两台主机通过隧道 IP 互通后，在落地机选 9 → 3 → 2 → 2 部署 SOCKS5。\n请放行所用 UDP 端口。若需限制来源，选 5 设置或生成一键命令。'
    menu_page '系统 WireGuard（供 SOCKS5 使用）' '返回' --guide "$guide" \
        '在线路机生成或查看公钥|wireguard system key||yes' \
        '在落地机启动隧道并导出配对链接|menu_system_wireguard_listen' \
        '在线路机导入配对链接|wireguard system connect|wireguard-system:// 配对链接|yes' \
        '查看系统 WireGuard 状态|wireguard system status' \
        '限制系统 WireGuard UDP 来源|menu_system_wireguard_firewall'
}

wizard_host_status() (
    local state core=missing assets=missing unit=missing config=missing service_state=unknown
    local system=unsupported dependencies=missing rendered load lockfd
    if (require_install_system) >/dev/null 2>&1; then
        system=ready
        load=$(service show --property=LoadState --value 2>/dev/null) || load=
        if [[ $load == not-found ]]; then
            service_state=missing
        else
            service_state=$(service show --property=ActiveState --value 2>/dev/null) || service_state=unknown
            case $service_state in
                active|inactive|failed|activating|deactivating|reloading) ;;
                *) service_state=unknown ;;
            esac
        fi
    fi
    if command -v jq >/dev/null && command -v flock >/dev/null; then dependencies=ready; fi
    if [[ -f $CORE && -x $CORE && ! -L $CORE ]]; then core=ready; fi
    if [[ -f $UNIT && ! -L $UNIT ]]; then unit=ready; fi
    if [[ -d $ASSETS && ! -L $ASSETS &&
          -f $ASSETS/geoip.dat && ! -L $ASSETS/geoip.dat &&
          -f $ASSETS/geosite.dat && ! -L $ASSETS/geosite.dat ]]; then assets=ready; fi
    if [[ -e $CONFIG || -L $CONFIG ]]; then config=unchecked; fi
    if [[ $dependencies == ready && -z ${MANAGER_LOCK_FD:-} && -f $BASE/lock && ! -L $BASE/lock && ! -L $BASE ]]; then
        if exec {lockfd}<"$BASE/lock"; then flock -s "$lockfd" || return 1; fi
    fi
    if [[ -L $BASE || ( -e $BASE && ! -d $BASE ) ||
          -L $BASE/lock || ( -e $BASE/lock && ! -f $BASE/lock ) ]]; then
        state=invalid
    elif [[ -e $JOURNAL || -L $JOURNAL || -e $UPDATE_JOURNAL || -L $UPDATE_JOURNAL ]]; then
        state=pending
    elif [[ -e $BASE/uninstalled || -L $BASE/uninstalled ]]; then
        state=uninstalled
    else
        state=$(management_state)
    fi
    if [[ $state == managed ]]; then
        if [[ $core != ready || $unit != ready || $assets != ready || ! -f $CONFIG ||
              -L $CONFIG || -L $CONF_DIR || -L $BASE ]]; then state=partial; fi
        if [[ $dependencies == ready ]]; then
            if ! rendered=$(render_state "$STATE" 2>/dev/null); then
                state=invalid
                config=invalid
            else
                if [[ $state == managed ]] && initial_configuration 2>/dev/null; then state=initial; fi
                if [[ -L $CONFIG || ( -e $CONFIG && ! -f $CONFIG ) ]]; then
                    config=invalid
                elif [[ -f $CONFIG ]]; then
                    if ! engine_json_equal "$CONFIG" <(printf '%s\n' "$rendered") 2>/dev/null; then
                        config=drift
                    elif [[ $state != partial && $EUID == 0 ]] && getent passwd xray >/dev/null; then
                        if runuser -u xray -- test -r "$CONFIG" >/dev/null 2>&1 &&
                           validate_config "$CONFIG" >/dev/null 2>&1; then
                            config=valid
                        else
                            config=invalid
                        fi
                    fi
                fi
            fi
        fi
    fi
    printf '{"state":"%s","system":"%s","dependencies":"%s","core":"%s","assets":"%s","unit":"%s","config":"%s","service":"%s"}\n' \
        "$state" "$system" "$dependencies" "$core" "$assets" "$unit" "$config" "$service_state"
)

IFS= read -r -d '' WIZARD_STATUS_FILTERS <<'JQ' || true
def wizard_display_text:
  if type == "string" then gsub("[[:cntrl:]]"; "?") else "" end;
def wizard_target($state; $tag):
  first($state.config.outbounds[] | select(.tag == $tag)) // {};
def wizard_applies($tag):
  .inboundTag == null or ((.inboundTag | type) == "array" and (.inboundTag | index($tag)) != null);
def wizard_exit_source($state; $tag):
  .inboundTag == [$tag] and
  ((.sourceIP // .source) as $source
    | ($source | type == "array" and length > 0)
      and (del(.sourceIP, .source) | plain_field_route)
      and (wizard_target($state; .outboundTag) |
           .protocol == "freedom" and (.settings.redirect // "") == "" and
           (.proxySettings.tag // .streamSettings.sockopt.dialerProxy // "") == ""));
def wizard_exit_block($state; $tag):
  .inboundTag == [$tag] and plain_field_route and wizard_target($state; .outboundTag).protocol == "blackhole";
def wizard_exit_acl($state; $tag):
  (.[0] | wizard_exit_source($state; $tag)) and (.[1] | wizard_exit_block($state; $tag));
def wizard_target_kind:
  if .protocol == "freedom" then "direct"
  elif .protocol == "blackhole" then "blocked"
  elif .protocol == null or (.protocol | IN("dns","loopback")) then "unknown"
  else "upstream" end;
def wizard_facts($state):
  . as $inbound | .tag as $tag
  | ($state.config.routing.rules // []) as $rules
  | ($rules | map(select(wizard_applies($tag)))) as $applicable
  | ($rules | map(select(.inboundTag == [$tag]))) as $scoped
  | ($applicable[0] // {}) as $first
  | (if ($applicable | length) == 0 then $state.config.outbounds[0] // {}
     elif $first | plain_field_route then wizard_target($state; $first.outboundTag)
     else {} end) as $target
  | ($target | wizard_target_kind) as $kind
  | (if (try $state.wizard_roles[$tag] catch null) | IN("standalone","relay","exit") then $state.wizard_roles[$tag]
     elif .protocol == "wireguard" or
          ((.protocol | IN("trojan","socks")) and any($scoped[]; wizard_exit_source($state; $tag)))
       then "exit"
     elif $kind == "upstream" or any($scoped[]; plain_field_route and (wizard_target($state; .outboundTag) | wizard_target_kind) == "upstream")
       then "relay"
     elif $kind == "direct" then "standalone"
     else "unknown" end) as $role
  | (if $role == "exit" and ($applicable | wizard_exit_acl($state; $tag)) then "exit" else $kind end) as $actual_kind
  | (if ($state.config.routing.script // "") != "" then "ambiguous"
     elif $actual_kind == "exit" then "ready"
     elif ($applicable | length) > 0 and ($first | plain_field_route | not) then "ambiguous"
     elif $target.protocol == null then "invalid"
     elif ($target.proxySettings.tag // $target.streamSettings.sockopt.dialerProxy // $target.settings.redirect // "") != ""
       then "ambiguous"
     elif $role == "relay" and ($kind != "upstream" or ($applicable | length) == 0) then "missing"
     elif $role == "exit" and ($inbound.protocol != "wireguard" or $kind != "direct" or $first.inboundTag != [$tag])
       then "missing"
     elif $role == "standalone" and $kind != "direct" then "invalid"
     elif $kind | IN("unknown","blocked") then "invalid"
     else "ready" end) as $route
  | (($state.disabled_nodes | index($tag)) == null) as $enabled
  | ($state.disabled_users[$tag] // []) as $disabled_users
  | ([try (user_field as $field | .settings[$field][] | user_name | select(type == "string" and (test("[[:cntrl:]]") | not)) |
           . as $name | select(($disabled_users | index($name)) == null)) catch empty]) as $users
  | direct_status($state) + {tag: $tag, role: $role, protocol: (.protocol // ""), listen: (.listen // "0.0.0.0"), listen_family: listen_family, port,
     enabled: $enabled, transport: (.streamSettings | stream_network), security: (.streamSettings.security // "none" | ascii_downcase),
     host: ($state.advertise[$tag] // ""), user: (first($users[] | select(. == "default")) // $users[0] // ""),
     route: $route, route_kind: $actual_kind, route_scoped: ($first.inboundTag == [$tag]),
     upstream: (if $kind == "upstream" then $target.tag else "" end),
     upstream_endpoint: (if $kind == "upstream" then $target | relay_endpoint else "" end),
     upstream_protocol: (if $kind == "upstream" then $target.protocol else "" end),
     upstream_security: (if $kind == "upstream" then ($target.streamSettings.security // "none") else "" end),
     wireguard_mode: (if $target.protocol == "wireguard" then (try ($target | wg_mode_info.mode) catch "manual") else "" end),
     wireguard_default: (if $target.protocol == "wireguard" then (try ($target.settings.peers[0].endpoint | wg_endpoint_mode) catch "") else "" end),
     peers: (if .protocol == "wireguard" and (.settings.peers | type) == "array" then (.settings.peers | length) else 0 end),
     pairing: (if .protocol == "wireguard" then
       if wg_inbound_valid then
         if (.settings.peers | length) > 0 then "registered" else "waiting" end
       else "manual" end
       else "none" end),
     sources: (if ($scoped | wizard_exit_acl($state; $tag)) then ($scoped[0].sourceIP // $scoped[0].source) else [] end)}
  | .source = (.sources | join(", "))
  | .relay_count = (if .protocol == "wireguard" then .peers else (.sources | length) end)
  | . as $facts
  | (if $facts.security == "reality" and ($inbound.streamSettings.realitySettings.privateKey | wg_key)
      then "present" else "" end) as $reality
  | . + {link: (if .enabled | not then "disabled"
      elif .host == "" and (.protocol | IN("wireguard","vless","vmess","trojan","shadowsocks","socks","http")) then "missing_host"
      elif .protocol == "wireguard" then if .pairing == "manual" then "manual" else "ready" end
      elif .user == "" then "unsupported"
      elif (try ($state | advertised_uri($tag; $facts.user; $reality; false)) catch null) != null then "ready"
      elif .protocol == "vmess" then "manual"
      else "unsupported" end)}
  | (.protocol, .listen, .transport, .security, .host, .upstream_protocol, .upstream_security, .source) |= wizard_display_text;
JQ

wizard_nodes() {
    wireguard_jq "$WIZARD_STATUS_FILTERS"'
        . as $state | [.config.inbounds[] | wizard_facts($state)]
    ' "$STATE"
}

wizard_listener_matches() {
    local expected=$1 exposed=$2 comparison
    [[ $expected == "$exposed" ]] && return 0
    if [[ $exposed == '*' ]]; then
        [[ $expected == 0.0.0.0 || $expected == :: ]]
        return
    fi
    if [[ $expected == *:* && $exposed == *:* ]]; then
        comparison=$(normalize_cidr "$expected") && [[ $comparison == "$(normalize_cidr "$exposed")" ]]
        return
    fi
    return 1
}

wizard_listener_status() {
    local protocol=$1 listen=$2 port=$3 enabled=$4 socket_type=-t sockets pid local_address owner
    local result=missing queue1 queue2 connection state
    if [[ $enabled != true ]]; then printf '%s\n' disabled; return; fi
    case $protocol in
        wireguard) socket_type=-u ;;
        vless|vmess|trojan|socks|http|shadowsocks) ;;
        *) printf '%s\n' unknown; return ;;
    esac
    if ! (require_port "$port" && require_ip "$listen") 2>/dev/null ||
       ! sockets=$(ss -H -l -n -p "$socket_type" "sport = :$port" 2>/dev/null); then
        printf '%s\n' unknown
        return
    fi
    pid=$(service show --property=MainPID --value 2>/dev/null) || pid=
    while read -r state queue1 queue2 local_address connection owner; do
        [[ -n $local_address ]] || continue
        local_address=${local_address%:*}
        local_address=${local_address#\[}
        local_address=${local_address%\]}
        if wizard_listener_matches "$listen" "$local_address"; then
            if [[ $pid =~ ^[1-9][0-9]*$ && $owner == *"pid=$pid,"* ]]; then
                printf '%s\n' ready
                return
            fi
            if [[ $owner == *pid=* ]]; then
                result=conflict
            elif [[ $result != conflict ]]; then
                result=unknown
            fi
        elif [[ $owner == *pid=* ]] &&
             [[ ! $pid =~ ^[1-9][0-9]*$ || $owner != *"pid=$pid,"* ]]; then
            if [[ $local_address == '*' || ( $local_address == 0.0.0.0 && $listen != *:* ) ||
                  ( $local_address == :: && $listen == *:* ) ]]; then
                result=conflict
            fi
        fi
    done <<< "$sockets"
    printf '%s\n' "$result"
}

wizard_certificate_status() {
    local tag=$1 security=$2 host=$3 certificates item chain key public private_public starts now match
    local result=missing matching_option=-checkhost invalid=0 expired=0 mismatch=0 manual=0
    if [[ $security != tls ]]; then printf '%s\n' none; return; fi
    if ! command -v openssl >/dev/null; then printf '%s\n' unchecked; return; fi
    certificates=$(node_jq '[
        node($tag).streamSettings.tlsSettings.certificates // []
        | .[] | select((.usage // "encipherment") == "encipherment")
        | {chain: (.certificateFile // ""), key: (.keyFile // ""), embedded: has("certificate")}
    ]' -c --arg tag "$tag" "$STATE") || { printf '%s\n' unchecked; return; }
    if ipv4_valid "$host" || [[ $host == *:* ]]; then matching_option=-checkip; fi
    now=$(date +%s)
    while IFS= read -r item; do
        [[ -n $item ]] || continue
        chain=$(jq -r .chain <<< "$item")
        key=$(jq -r .key <<< "$item")
        if [[ $(jq -r .embedded <<< "$item") == true ]]; then
            manual=1
            continue
        fi
        [[ -f $chain && -r $chain && -f $key && -r $key ]] || continue
        if ! public=$(openssl x509 -in "$chain" -noout -pubkey 2>/dev/null) ||
           ! private_public=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) ||
           [[ $public != "$private_public" ]]; then
            invalid=1
        elif ! starts=$(openssl x509 -in "$chain" -noout -startdate 2>/dev/null) ||
             ! starts=$(date -d "${starts#notBefore=}" +%s 2>/dev/null) || (( starts > now )); then
            invalid=1
        elif ! openssl x509 -in "$chain" -noout -checkend 0 >/dev/null 2>&1; then
            expired=1
        elif [[ -z $host ]]; then
            printf '%s\n' missing_host
            return
        elif ! match=$(LC_ALL=C openssl x509 -in "$chain" -noout "$matching_option" "$host" 2>/dev/null) ||
             [[ $match != *' does match certificate' ]]; then
            mismatch=1
        else
            printf '%s\n' ready
            return
        fi
    done < <(jq -c '.[]' <<< "$certificates")
    if (( mismatch )); then result=mismatch
    elif (( expired )); then result=expired
    elif (( invalid )); then result=invalid
    elif (( manual )); then result=unchecked
    fi
    printf '%s\n' "$result"
}

wizard_node_status() {
    local tag=$1 node protocol listen port enabled security host tls_name certificate listener host_status=missing suggested=
    local -a wizard_fields
    require_tag "$tag"
    node=$(wireguard_jq "$WIZARD_STATUS_FILTERS"'
        . as $state | node($tag) | wizard_facts($state)
    ' --arg tag "$tag" "$STATE") || return 1
    mapfile -t wizard_fields < <(jq -r '.protocol,.listen,((.port // "") | tostring | gsub("[[:cntrl:]]"; "?")),.enabled,.security,.host' <<< "$node")
    protocol=${wizard_fields[0]}
    listen=${wizard_fields[1]}
    port=${wizard_fields[2]}
    enabled=${wizard_fields[3]}
    security=${wizard_fields[4]}
    host=${wizard_fields[5]}
    if [[ -n $host ]]; then
        if wireguard_link_host_valid "$host" || [[ $host == localhost ]]; then host_status=ready
        else host_status=invalid
        fi
    fi
    if [[ $security == tls ]]; then tls_name=$(node_tls_name "$tag") || return 1; fi
    certificate=$(wizard_certificate_status "$tag" "$security" "${tls_name:-$host}") || return 1
    listener=$(wizard_listener_status "$protocol" "$listen" "$port" "$enabled") || return 1
    if declare -F wizard_upstream_tag >/dev/null; then
        suggested=$(wizard_upstream_tag "$tag") || return 1
        suggested=$(node_jq '
            ((try .wizard_upstreams[$tag] catch null) // $candidate) as $hint
            | .config as $config
            | ($config.outbounds | map(select(.protocol | IN("wireguard","trojan","socks")))) as $upstreams
            | (first($upstreams[] | select(.tag == $hint))
               // (if ($config.inbounds | length) == 1 then first($upstreams[] | select(.tag == "upstream")) else empty end)
               // {}) | .tag // ""
        ' -r --arg candidate "$suggested" --arg tag "$tag" "$STATE") || suggested=
    fi
    jq --arg certificate "$certificate" --arg listener "$listener" \
       --arg host_status "$host_status" --arg suggested "$suggested" '
        . + {certificate: $certificate, listener: $listener, host_status: $host_status, suggested_upstream: $suggested}
    ' <<< "$node"
}

wizard_probe_fingerprint() {
    local invocation hash
    service_active || return 1
    invocation=$(service show --property=InvocationID --value 2>/dev/null) || return 1
    [[ $invocation =~ ^[0-9a-fA-F]{32}$ && $invocation != 00000000000000000000000000000000 ]] || return 1
    if jq -e 'has("members") or has("billing_day") or has("relay_labels")' "$STATE" >/dev/null; then
        hash=$(jq 'del(.members,.bindings,.billing_day,.relay_labels)' "$STATE" | sha256sum) || return 1
    else
        hash=$(sha256sum < "$STATE") || return 1
    fi
    printf '%s %s\n' "${hash%% *}" "$invocation"
}

wizard_probe_verified() {
    local tag=$1 fingerprint
    [[ -f $BASE/wizard-checks/$tag && ! -L $BASE/wizard-checks && ! -L $BASE/wizard-checks/$tag ]] || return 1
    fingerprint=$(wizard_probe_fingerprint) || return 1
    [[ $(<"$BASE/wizard-checks/$tag") == "$fingerprint" ]]
}

wizard_record_probe() {
    local tag=$1 fingerprint=$2 directory=$BASE/wizard-checks
    [[ -n $fingerprint && $fingerprint == "$(wizard_probe_fingerprint)" ]] || return 1
    [[ ! -L $directory && ( ! -e $directory || -d $directory ) && ! -L $directory/$tag ]] || return 1
    mkdir -p -m 700 -- "$directory" &&
        printf '%s\n' "$fingerprint" > "$WORK/probe-result" &&
        atomic_copy "$WORK/probe-result" "$directory/$tag" 0600
}

wizard_run_probe() {
    (( $# == 1 || $# == 2 )) || usage_error '用法：wizard probe TAG [URL]'
    local tag=$1 directory=$BASE/wizard-checks fingerprint= facts upstream
    require_tag "$tag"
    ensure_no_drift
    service_active || die '请先启动 Xray，再测试联通'
    facts=$(wizard_node_status "$tag") || return 1
    if jq -e '.role == "relay" and (.route != "ready" or .route_kind != "upstream")' <<< "$facts" >/dev/null; then
        die '请先确认此线路节点的上游和转发路由'
    fi
    [[ ! -L $directory && ( ! -e $directory || -d $directory ) && ! -L $directory/$tag ]] ||
        die '联通记录目录无效'
    rm -f -- "$directory/$tag" || return 1
    fingerprint=$(wizard_probe_fingerprint) || fingerprint=
    wizard_connection_probe "$facts" "$@" || return
    if ! wizard_record_probe "$tag" "$fingerprint"; then
        print_error '本次联通测试已通过，结果未保存到当前配置'
    fi
    upstream=$(jq -r 'select(.role == "relay" and .route == "ready" and .route_kind == "upstream") | .upstream' <<< "$facts") || return 1
    if [[ -n $upstream ]]; then
        (wizard_export_probe_receipt "$tag" "$upstream") || print_error '本次联通测试已通过，未生成落地机验证凭据'
    fi
}

wizard_recover() {
    require_no_arguments 'wizard recover' "$@"
    require_root
    need jq flock
    new_workdir
    lock_manager
    [[ ! -L $JOURNAL && ! -L $UPDATE_JOURNAL && ! -L $STATE && ! -L $CONFIG && ! -L $BASE/uninstalled &&
       ! -e $BASE/uninstalled ]] || die '存在无效文件或已卸载状态，无法自动恢复'
    if [[ ! -e $JOURNAL && ! -e $UPDATE_JOURNAL ]]; then
        printf '%s\n' '没有待恢复的事务。'
        return
    fi
    if [[ -e $UPDATE_JOURNAL ]]; then require_managed; fi
    recover_transactions || die '无法恢复中断事务，已保留恢复记录'
    printf '%s\n' '恢复检查完成。'
}

wizard_repair_installation() (
    local file mode member candidate=$WORK/repair-config.json result
    local need_bundle=no created_dir= created_assets= unit_changed=no
    local -a operands=() created_files=()
    local -A options=()
    parse_options '--version --archive --sha256' '' "$@"
    [[ ${#operands[@]} == 0 ]] || usage_error '用法：wizard repair [--version TAG] [--archive ZIP --sha256 HEX]'
    require_install_system
    for file in "$CONF_DIR" "$ASSETS"; do
        [[ ! -L $file && ( ! -e $file || -d $file ) ]] || die "无法恢复该目录：$file"
    done
    for file in "$CORE" "$CONFIG" "$UNIT" "$ASSETS/geoip.dat" "$ASSETS/geosite.dat"; do
        [[ ! -L $file && ( ! -e $file || -f $file ) ]] || die "无法恢复该文件：$file"
    done
    [[ ! -e $CORE || -x $CORE ]] || die '已存在的内核缺少执行权限，请检查文件权限'
    render_state "$STATE" > "$candidate" || die '管理配置无效，无法重建运行配置'
    if [[ -e $CONFIG ]]; then
        engine_json_equal "$CONFIG" "$candidate" || die '运行配置与管理记录不一致，先处理外部修改'
    fi
    if [[ ! -f $CORE || ! -f $ASSETS/geoip.dat || ! -f $ASSETS/geosite.dat ]]; then
        need_bundle=yes
        [[ -n ${options[--version]-} ]] || usage_error '修复内核或 Geo 数据需要 --version TAG'
        verify_core_bundle "${options[--version]}" "$WORK" "${options[--archive]-}" "${options[--sha256]-}"
    fi
    getent group xray >/dev/null && getent passwd xray >/dev/null || die '缺少 Xray 服务账户，请先恢复安装环境'
    trap '
        result=$?
        trap - EXIT
        if (( result )); then
            for file in "${created_files[@]}"; do rm -f -- "$file"; done
            if [[ -n $created_dir ]]; then rmdir -- "$created_dir" 2>/dev/null || true; fi
            if [[ -n $created_assets ]]; then rmdir -- "$created_assets" 2>/dev/null || true; fi
            if [[ $unit_changed == yes ]]; then systemctl daemon-reload >&2 || true; fi
        fi
        exit "$result"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    if [[ ! -d $CONF_DIR ]]; then
        install -d -m 0750 -o root -g xray -- "$CONF_DIR" || return 1
        created_dir=$CONF_DIR
    fi
    if [[ $need_bundle == yes ]]; then
        if [[ ! -d $ASSETS ]]; then
            install -d -m 0755 -- "$ASSETS" || return 1
            created_assets=$ASSETS
        fi
        for member in xray geoip.dat geosite.dat; do
            file=$(core_update_target "$member") || return 1
            [[ ! -e $file ]] || continue
            if [[ $member == xray ]]; then mode=0755; else mode=0644; fi
            created_files+=("$file")
            atomic_copy "$WORK/$member" "$file" "$mode" || return 1
        done
    fi
    validate_config "$candidate" || die '配置校验未通过，补齐操作已撤回'
    if [[ ! -e $CONFIG ]]; then
        created_files+=("$CONFIG")
        atomic_copy "$candidate" "$CONFIG" 0640 xray || return 1
    fi
    if [[ ! -e $UNIT ]]; then
        write_service_unit > "$WORK/repair-unit" || return 1
        created_files+=("$UNIT")
        atomic_copy "$WORK/repair-unit" "$UNIT" 0644 || return 1
        unit_changed=yes
        systemctl daemon-reload || return 1
    fi
    if (( ${#created_files[@]} )); then
        printf '已补齐文件\n%s\n' "$(printf '  %s\n' "${created_files[@]}")"
    else
        printf '%s\n' '管理文件齐全，配置校验通过。'
    fi
)

menu_wizard_row() {
    local title=$1 width
    width=$(printf '%s' "$title" | LC_ALL=C.UTF-8 wc -L) || return 1
    printf '%s%*s │ %s\n' "$title" "$((8 - width))" '' "$2"
}

menu_wizard_host_guide() {
    local summary=$1 detail=${2:-}
    local -A labels=(
        [ready]='已就绪' [missing]='缺失' [valid]='校验通过' [invalid]='校验失败'
        [drift]='与管理配置不一致' [unchecked]='待校验' [unsupported]='无法连接 systemd'
        [active]='已启动' [inactive]='已停止' [failed]='启动失败' [unknown]='待检查'
        [fresh]='尚未部署' [initial]='等待配置' [managed]='已管理' [partial]='文件缺失'
        [external]='由外部管理' [uninstalled]='已卸载' [pending]='等待恢复'
        [activating]='启动中' [deactivating]='停止中' [reloading]='重新加载中'
    )
    local field value label
    local -a fields=(core assets config service) titles=(内核 Geo数据 配置 服务)
    if [[ $detail == full ]]; then
        fields=(state system dependencies core assets unit config service)
        titles=(部署状态 系统环境 依赖 内核 Geo数据 服务文件 配置 服务)
    fi
    menu_wizard_row '检查项目' '状态'
    for field in "${!fields[@]}"; do
        value=$(jq -r --arg key "${fields[field]}" '.[$key] // "unknown"' <<< "$summary") || return 1
        label=${labels[$value]:-状态变化中}
        menu_wizard_row "${titles[field]}" "$label"
    done
}

menu_wizard_change() {
    local description=$1 answer
    shift
    menu_screen '确认修改'
    menu_text "$description" 0 ''
    menu_confirm '应用此更改？[yes/N]：' answer || return 1
    if [[ $answer == yes ]]; then menu_execute '配置结果' "$@"; fi
}

menu_wizard_certificate() {
    local tag=$1 current=$2 domain choice cert domain_prompt=节点域名 domain_option=--host
    menu_screen '配置 TLS 证书'
    if [[ ${3:-} == exit ]]; then
        menu_exit_address_hint tls
        domain_prompt='落地机 TLS 域名'
    elif [[ -n $current ]]; then
        domain_option=--domain
        current=$(node_tls_name "$tag") || return 1
        domain_prompt='证书域名（保留连接地址）'
    fi
    menu_read_field domain "$domain_prompt${current:+ [$current]}（0 返回）：" domain "$current" zero || return 1
    [[ -n $domain ]] || return 0
    menu_item 1 '使用已导入证书'
    menu_item 2 '导入证书链和私钥'
    menu_item 3 '自动签发并续期'
    menu_item 0 '返回'
    menu_read_certificate_choice choice || return 1
    case $choice in
        1)
            menu_pick_certificate cert domain editable || { [[ $? == 2 ]]; return; }
            menu_wizard_change "节点 $tag 将使用为域名 $domain 选中的证书。应用时 Xray 可能短暂重启。" \
                wizard node "$tag" "$domain_option" "$domain" --cert "$cert"
            ;;
        2) menu_manage_certificate import "$domain" "$tag" "$domain_option" ;;
        3) menu_manage_certificate issue "$domain" "$tag" "$domain_option" ;;
    esac
}

menu_import_landing() (
    local tag=${1:-} link previous=${2:-} target= port= type= wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot
    local upstream_protocol upstream_host upstream_port upstream_user wireguard_pending
    menu_screen '导入落地机链接'
    if [[ -z $tag ]]; then
        if menu_read_new_tag tag '落地机出站名' outbounds upstream; then :; else [[ $? == 2 ]]; return; fi
    fi
    menu_read_exit_link link 返回 || return 1
    [[ -n $link ]] || return 0
    if [[ $link == wireguard://* ]]; then
        type=WireGuard target="$wireguard_endpoint。登记回传链接后使用$(wireguard_egress_hint "$wireguard_endpoint")"
    else
        type=$upstream_protocol target=$upstream_host port=$upstream_port
        if [[ $target == *:* ]]; then target="[$target]"; fi
    fi
    new_workdir
    printf '%s\n' "$link" > "$WORK/link" || return 1
    if (( $# == 0 )); then
        menu_wizard_change "添加落地机出站 $tag，使用 $type $target${port:+:$port}。保留现有节点的路由。保存后可在 9 → 2 为节点选择此出站。Xray 可能短暂重启。" \
            outbound add "$tag" --exit-link "$WORK/link"
    else
        menu_wizard_change "节点 $tag 将转发到 $type $target${port:+:$port}。${previous:+当前上游为 $previous。}只修改此节点，Xray 可能短暂重启。" \
            wizard relay "$tag" --exit-link "$WORK/link"
    fi
)

menu_wizard_route() {
    local tag=$1 role=$2 preferred=$3 selected_outbound
    if menu_pick_page selected_outbound "设置节点路由 · $tag" --empty '没有可选出站。线路机请先导入落地机链接。' \
        menu_outbound_rows "$role" "$preferred"; then :
    else [[ $? == 2 ]]; return; fi
    menu_wizard_change "节点 $tag 将使用出站 $selected_outbound。Xray 可能短暂重启。" \
        wizard route "$tag" "$selected_outbound"
}

menu_wizard_test_tools() {
    local role=$1 manager socket_pkg=iproute2 package answer
    local -a needed=()
    if [[ $role != exit ]]; then
        if ! command -v curl >/dev/null; then needed+=(curl); fi
        if ! command -v setpriv >/dev/null; then needed+=(util-linux); fi
        if ! command -v ss >/dev/null; then
            manager=$(dependency_package_manager)
            case "$manager" in dnf|yum) socket_pkg=iproute ;; esac
            needed+=("$socket_pkg")
        fi
    fi
    if [[ $role != standalone ]] && ! command -v python3 >/dev/null; then needed+=(python3); fi
    (( ${#needed[@]} )) || return 0
    menu_confirm "安装联通测试所需工具 ${needed[*]}？[yes/N]：" answer || return 2
    [[ $answer == yes ]] || return 2
    install_dependency_packages "${needed[@]}" || return 1
    for package in "${needed[@]}"; do
        case "$package" in
            util-linux) package=setpriv ;;
            iproute|iproute2) package=ss ;;
        esac
        command -v "$package" >/dev/null || return 1
    done
}

menu_wizard_exit_link() {
    local tag=$1 node=$2 mode=$3 protocol host user peers wg_chosen_peer status
    local -a fields
    mapfile -t fields < <(jq -r '.protocol, .host, .peers' <<< "$node")
    protocol=${fields[0]} host=${fields[1]} peers=${fields[2]}
    if [[ $protocol == wireguard ]]; then
        if ! wireguard_host_valid "$host"; then
            menu_screen '落地机连接链接'
            menu_exit_address_hint wireguard
            menu_read_local_address '线路机可访问的落地机 IP 或域名（仅用于本次导出，留空返回）：' host wireguard || return 1
            [[ -n $host ]] || return 0
        fi
        if [[ $mode == invite ]] || (( peers == 0 )); then
            menu_execute '落地机待配对链接' wireguard invite "$tag" "$host"
        elif (( peers == 1 )); then
            menu_execute '落地机已配对链接' wireguard link "$tag" "$host"
        else
            menu_pick_page wg_chosen_peer '选择已登记的线路机' --empty '此落地节点没有已登记的对端。' \
                menu_wireguard_peer_rows "$tag" || { status=$?; [[ $status == 2 ]]; return; }
            menu_execute '落地机已配对链接' wireguard link "$tag" "$host" "$wg_chosen_peer"
        fi
    else
        if [[ -z $host ]]; then
            menu_wizard_do host "$tag" exit || return 1
            node=$("$BASH" "$SCRIPT_PATH" wizard inspect "$tag") || return 1
            [[ -n $(jq -r .host <<< "$node") ]] || return 0
        fi
        if menu_pick_link_user user "$tag"; then :; else [[ $? == 2 ]]; return; fi
        menu_execute '落地机连接链接' url -- "$tag" "$user"
    fi
}

menu_exit_relay_rows() {
    local offset=$1 limit=$2 tag=$3
    wizard_relay_list "$tag" | jq -r "$MENU_PICK_FILTER"'
        menu_rows($offset; $limit; .[])
        | [.id, ((if .name == "" then "" else .name + " · " end) +
                (.source // "隧道 \(.slot) · \(.publicKey)")),
           ([(if .slot then "出口 " + (.sendThrough // "系统选择") else empty end),
             (.remark | select(length > 0))] | join(" · "))]
        | map(gsub("[[:cntrl:]]"; "?")) | @tsv
    ' --argjson offset "$offset" --argjson limit "$limit"
}

menu_add_exit_relay() {
    local tag=$1 protocol security listen ip source
    local -a label=()
    if [[ $2 == wireguard ]]; then menu_pair_wireguard "$tag" yes named; return; fi
    exit_tcp_settings "$tag" || return 1
    menu_screen "添加线路机 · $tag"
    menu_text '填写落地机实际看到的一个来源 IP 或 CIDR。加密隧道内填线路机的隧道 IP。' 0 ''
    while menu_read '线路机来源 IP 或 CIDR（留空返回）：' --remember ip; do
        [[ -n $ip ]] || return 0
        source=$(exit_allowed_source "$listen" "$ip" "$protocol") || continue
        menu_read_relay_label label || { [[ $? == 2 ]]; return; }
        menu_wizard_change "落地节点 $tag 将新增允许来源 $source，保留其他来源。Xray 可能短暂重启。" \
            wizard relays add "$tag" "$source" "${label[@]}"
        return
    done
    return 1
}

menu_exit_relay_action() {
    local operation=$1 tag=$2 id=$3 field value
    case $operation in
        name|remark)
            if [[ $operation == name ]]; then field=名称; else field=备注; fi
            IFS= menu_read "新$field（留空清除，0 返回）：" value || return 1
            [[ $value != 0 ]] || return 0
            menu_execute "修改线路机$field" wizard relays edit "$tag" "$id" "--$operation=$value" ;;
        remove)
            menu_wizard_change "从落地节点 $tag 移除线路机 $id 和对应备注。移除最后一项后，该节点将不再接受线路机转发。Xray 可能短暂重启。" \
                wizard relays remove "$tag" "$id" --yes ;;
    esac
}

menu_exit_relays() {
    local tag=$1 protocol selected entry guide status
    local -a choices
    protocol=$(node_jq 'node($tag).protocol' -r --arg tag "$tag" "$STATE") || return 1
    while :; do
        if menu_pick_page selected "线路机管理 · $tag" --create '添加线路机' \
            --empty '还没有线路机，按 a 添加。' menu_exit_relay_rows "$tag"; then
            entry=$(wizard_relay_list "$tag" | jq -e --arg id "$selected" '.[] | select(.id == $id)') || return 1
            guide=$(jq -r '
                ("名称  " + (if .name == "" then "未设置" else .name end),
                 "备注  " + (if .remark == "" then "未设置" else .remark end),
                 (if .slot then "公钥  " + .publicKey, "隧道  " + (.allowedIPs | join("、")),
                     "出口  " + (.sendThrough // "系统选择") else "来源  " + .source end))
                | gsub("[[:cntrl:]]"; "?")
            ' <<< "$entry") || return 1
            choices=("修改名称|menu_exit_relay_action name $tag $selected"
                     "修改备注|menu_exit_relay_action remark $tag $selected"
                     "移除该线路机|menu_exit_relay_action remove $tag $selected")
            if [[ $protocol == wireguard ]]; then
                choices+=("导出该线路机的配对链接|menu_wireguard_peer_action link $tag $selected"
                          "导出标准 WireGuard 配置模板|menu_wireguard_peer_action profile $tag $selected")
            else
                choices+=("导出落地节点连接链接|menu_wizard_do exit-link $tag exit")
            fi
            menu_page "线路机详情 · $tag" '返回' --step --guide "$guide" "${choices[@]}" || [[ $? == 2 ]] || return 1
        else
            status=$?
            case $status in
                2) return 0 ;;
                3) menu_add_exit_relay "$tag" "$protocol" || return 1 ;;
                *) return 1 ;;
            esac
        fi
    done
}

menu_wizard_exit_source() {
    local tag=$1 node=$2 protocol security listen current value source removed
    local -a fields
    mapfile -t fields < <(jq -r '.protocol, .security, .listen, .source' <<< "$node")
    protocol=${fields[0]} security=${fields[1]} listen=${fields[2]} current=${fields[3]}
    if [[ $protocol == socks && $security == tls ]]; then protocol=socks-tls; fi
    menu_screen '替换全部线路机来源'
    menu_exit_source_hint "$protocol"
    if [[ -n $current ]]; then printf '当前允许的来源 %s\n' "$current"; fi
    menu_text '这里会替换整个来源列表。只增删一台时，请返回落地节点的「线路机管理」。' 0 ''
    while menu_read '允许的线路机来源 IP 或 CIDR（留空返回）：' --remember value; do
        [[ -n $value ]] || return 0
        if source=$(exit_allowed_sources "$listen" "$value" "$protocol"); then
            removed=$(jq -r --arg source "$source" '(.sources - ($source | split(" "))) | join("、")' <<< "$node") || return 1
            menu_wizard_change "落地节点 $tag 将只转发来自 $source 的流量。${removed:+将移除 $removed。}Xray 可能短暂重启。" wizard exit-source "$tag" "$source"
            return
        fi
    done
    return 1
}

menu_wizard_do() {
    local operation=$1 tag=$2 role=$3 node value answer host security protocol port user upstream suggested status link
    local address_prompt='客户端可访问的服务器 IP 或域名' address_purpose=connect
    local -a fields
    node=$("$BASH" "$SCRIPT_PATH" wizard inspect "$tag") || return 1
    mapfile -t fields < <(jq -r '.host, .security, .protocol, (.port // ""), .user, .upstream, .suggested_upstream, .link' <<< "$node")
    host=${fields[0]} security=${fields[1]} protocol=${fields[2]} port=${fields[3]}
    user=${fields[4]} upstream=${fields[5]} suggested=${fields[6]} link=${fields[7]}
    case "$operation" in
        check) ;;
        listen) menu_node_edit_field listen "$tag" ;;
        port)
            menu_screen '修改端口'
            menu_read_field value "节点 $tag 的新端口（当前 $port，留空返回）：" port || return 1
            if [[ -n $value ]]; then
                menu_wizard_change "节点 $tag 的端口将从 $port 改为 $value。请同步检查客户端和防火墙，Xray 可能短暂重启。" \
                    wizard node "$tag" --port "$value"
            fi
            ;;
        host)
            if [[ $security == tls && $role == exit ]]; then menu_wizard_certificate "$tag" "$host" "$role"; return; fi
            menu_screen '设置连接地址'
            if [[ $role == exit ]]; then
                menu_exit_address_hint "$protocol"
                if [[ $protocol == socks ]]; then
                    address_prompt='落地机自己的隧道 IP'
                    address_purpose=tunnel
                else
                    address_prompt='线路机可访问的落地机 IP 或域名'
                    address_purpose=wireguard
                fi
            fi
            if [[ $role != exit ]]; then address_purpose=client-host; fi
            menu_read_local_address "$address_prompt${host:+ [当前 $host]}（留空返回）：" value "$address_purpose" \
                "$(jq -r .listen <<< "$node")" || return 1
            [[ $value != 0 ]] || return 0
            if [[ -n $value ]]; then
                menu_wizard_change "只更新节点 $tag 的对外地址为 $value，后续使用此地址导出链接。" \
                    wizard node "$tag" --host "$value"
            fi
            ;;
        cert) menu_wizard_certificate "$tag" "$host" "$role" ;;
        enable) menu_wizard_change "启用节点 $tag。Xray 可能短暂重启。" enable "$tag" ;;
        start) menu_wizard_change '启动本机 Xray 服务，启用的节点将开始监听。' start ;;
        restart) menu_wizard_change '重启本机 Xray 服务，当前连接可能短暂中断。' restart ;;
        log) menu_execute '查看 Xray 日志' log ;;
        parameters) menu_execute '查看节点参数' info "$tag" ;;
        export)
            if [[ $protocol == vmess && $link != ready ]]; then
                menu_wizard_change "VMess 地址为 ${host:-待配置}。显示节点 $tag 的客户端凭据。" info "$tag" --show-secret
            elif [[ -n $user ]]; then
                menu_node_action url "$tag"
            else
                menu_execute '查看节点参数' info "$tag"
            fi
            ;;
        upstream) menu_import_landing "$tag" "$upstream" ;;
        route) menu_wizard_route "$tag" "$role" "${upstream:-$suggested}" ;;
        routes) menu_manage_route list '核对路由规则' ;;
        reply)
            if [[ -n $upstream ]]; then menu_execute '线路机回传链接' wireguard relay-link "$upstream"; fi
            ;;
        wg-ipv4|wg-ipv6|wg-dual)
            if [[ $operation == wg-ipv4 ]]; then value='仅 IPv4，无法访问纯 IPv6 目标'
            elif [[ $operation == wg-ipv6 ]]; then value='仅 IPv6，无法访问纯 IPv4 目标'
            else value='双栈，请先确认落地机未绑定单个出口 IP 且有双栈出网能力'; fi
            menu_wizard_change "WireGuard 出站 $upstream 将使用$value。所有共用此出站的节点都会受影响。保留现有配对，Xray 可能短暂重启。" \
                wireguard mode "$upstream" "${operation#wg-}"
            ;;
        exit-link|invite) menu_wizard_exit_link "$tag" "$node" "$operation" ;;
        pair) menu_pair_wireguard "$tag" ;;
        wg-firewall) menu_wireguard_firewall "$port" ;;
        source) menu_wizard_exit_source "$tag" "$node" ;;
        relays) menu_exit_relays "$tag" ;;
        probe)
            menu_screen '测试实际联通'
            if [[ $role == exit ]]; then
                printf '%s\n' '在线路机测试实际联通，复制测试通过后生成的 xrayctl-check:// 验证凭据。'
                menu_read '线路机的联通验证凭据（留空返回）：' value || return 1
                [[ -n $value ]] || return 0
                if menu_wizard_test_tools "$role"; then
                    menu_execute '核对联通凭据' wizard verify "$tag" "$value"
                else
                    status=$?
                    [[ $status == 2 ]] || return "$status"
                fi
                return
            fi
            if [[ $role == relay ]] && ! jq -e '.route == "ready" and .route_kind == "upstream"' <<< "$node" >/dev/null; then
                printf '%s\n' '请先为此节点配置落地机上游与转发路由。'
                menu_read '按 Enter 返回：' value
                return
            fi
            printf '%s\n' '测试从本机通过此入站发起一次请求，使用当前路由。公网接入仍需从客户端验证。'
            menu_read_field value '测试 HTTP(S) 地址 [https://example.com/]（0 返回）：' probe https://example.com/ zero || return 1
            [[ -n $value ]] || return 0
            menu_confirm '发起测试请求？[yes/N]：' answer || return 1
            [[ $answer == yes ]] || return 0
            if menu_wizard_test_tools "$role"; then
                menu_execute '测试结果' wizard probe "$tag" "$value"
            else
                status=$?
                [[ $status == 2 ]] || return "$status"
            fi
            ;;
    esac
}

menu_wizard_settings() {
    local role=$1 tag=$2 node
    local -a choices=(
        "连接地址或域名|menu_wizard_do host $tag $role"
        "监听端口|menu_wizard_do port $tag $role"
        "启用节点|menu_wizard_do enable $tag $role"
        "启动服务|menu_wizard_do start $tag $role"
        "重启服务|menu_wizard_do restart $tag $role"
        "查看服务日志|menu_wizard_do log $tag $role"
    )
    node=$("$BASH" "$SCRIPT_PATH" wizard inspect "$tag") || return 1
    if jq -e '.security == "tls"' <<< "$node" >/dev/null; then
        choices+=("配置 TLS 证书|menu_wizard_do cert $tag $role")
    fi
    if [[ $role != exit ]]; then
        choices[0]="只修改链接地址（IP 或域名）|menu_wizard_do host $tag $role"
        choices+=("限制入站ip或域名（监听 IP 和链接地址）|menu_wizard_do listen $tag $role")
    fi
    choices+=('本机 IPv6（影响整台机器）|menu_ipv6')
    menu_page "配置 $tag" '返回' --step --guide '选择要单独修改的项目。确认后才会应用。' "${choices[@]}" || [[ $? == 2 ]]
}

menu_wizard_links() {
    local role=$1 tag=$2 node guide='' share='分享链接'
    local -a choices=()
    node=$("$BASH" "$SCRIPT_PATH" wizard inspect "$tag") || return 1
    if [[ $role != exit ]] && ! jq -e '.link == "ready"' <<< "$node" >/dev/null; then
        share='查看客户端连接信息'
    fi
    case "$role" in
        relay)
            choices+=("导入或更换落地机链接|menu_wizard_do upstream $tag $role"
                      "选择已有落地机出站（补齐或调整转发路由）|menu_wizard_do route $tag $role")
            if jq -e '.upstream_protocol == "wireguard"' <<< "$node" >/dev/null; then
                choices+=("重新导出线路机回传链接|menu_wizard_do reply $tag $role")
            fi
            ;;
        exit)
            choices+=("导出落地机链接（供线路机导入）|menu_wizard_do exit-link $tag $role")
            if jq -e '.protocol == "wireguard"' <<< "$node" >/dev/null; then
                choices+=("粘贴线路机回传链接|menu_wizard_do pair $tag $role"
                          "为新线路机导出待配对链接|menu_wizard_do invite $tag $role"
                          "限制 WireGuard UDP 来源|menu_wizard_do wg-firewall $tag $role"
                          "设置直连出站|menu_wizard_do route $tag $role")
            else
                choices+=("替换全部线路机来源 IP 或 CIDR|menu_wizard_do source $tag $role")
            fi
            choices+=("线路机管理|menu_exit_relays $tag")
            ;;
        standalone)
            choices+=("$share|menu_wizard_do export $tag $role"
                      "设置直连出站|menu_wizard_do route $tag $role")
            ;;
    esac
    if [[ $role == relay ]]; then choices+=("$share|menu_wizard_do export $tag $role"); fi
    choices+=("测试实际联通|menu_wizard_do probe $tag $role")
    if [[ $role == standalone ]] && jq -e '.can_bind_egress and .egress_family == ""' <<< "$node" >/dev/null; then
        choices+=("限制出网ip（直连跟随监听 IP）|menu_node_edit_field egress $tag")
    fi
    if [[ $role == relay ]]; then
        case $(jq -r '.wireguard_mode + "/" + .wireguard_default' <<< "$node") in
            dual/ipv6) choices+=("限制出网ip · WireGuard 出站改为仅 IPv6|menu_wizard_do wg-ipv6 $tag $role") ;;
            dual/ipv4) choices+=("限制出网ip · WireGuard 出站改为仅 IPv4|menu_wizard_do wg-ipv4 $tag $role") ;;
            ipv4/*|ipv6/*) choices+=("限制出网ip · WireGuard 出站恢复双栈（IPv4 和 IPv6）|menu_wizard_do wg-dual $tag $role") ;;
        esac
    fi
    if [[ $role != exit ]]; then
        guide=$(menu_ip_limits <<< "$node") || return 1
        if jq -e '.egress_family | IN("ipv4","ipv6")' <<< "$node" >/dev/null; then
            guide+=$'\n直连出网跟随监听 IP。如需更换，请返回「修改节点参数或服务」。'
        fi
    fi
    menu_page "连接与路由 · $tag" '返回' --step --guide "$guide" "${choices[@]}" || [[ $? == 2 ]]
}

menu_wizard_progress() {
    local role=$1 tag=$2 host_state=$3 node=$4
    local node_status cert_status transport port route_label pairing_label= route_ok=no config_valid upstream_label
    local -a data
    mapfile -t data < <(jq -r '[.protocol, .listen, (.port // ""), .transport, .security, .host,
        .certificate, .listener, .route, .route_kind, .upstream, .upstream_protocol, .pairing, .source,
        .host_status, .suggested_upstream, .listen_family, .upstream_endpoint, .relay_count]
        | .[] | tostring | gsub("[[:cntrl:]]"; "?")' <<< "$node")
    local protocol=${data[0]} listen=${data[1]} security=${data[4]} address=${data[5]}
    local cert=${data[6]} listener=${data[7]} route=${data[8]} kind=${data[9]} upstream=${data[10]} upstream_protocol=${data[11]}
    local pairing=${data[12]} source=${data[13]}
    port=${data[2]}
    transport=${data[3]}
    config_valid=$(jq -r .config <<< "$host_state") || return 1
    case "$listener" in
        ready) node_status=已监听 ;;
        missing) node_status=待监听 ;;
        conflict) node_status=端口被占用 ;;
        disabled) node_status=已停用 ;;
        *) node_status=待核对监听 ;;
    esac
    case "$cert" in
        ready) cert_status=证书有效 ;;
        missing_host) cert_status=待配置证书域名 ;;
        expired) cert_status=证书已过期 ;;
        mismatch) cert_status=证书与域名不匹配 ;;
        invalid) cert_status=证书或私钥无效 ;;
        missing) cert_status=缺少证书 ;;
        *) cert_status=待核对证书 ;;
    esac
    case "$role/$route/$kind" in
        relay/ready/upstream) route_ok=yes; route_label="已指向 $upstream" ;;
        standalone/ready/direct|exit/ready/direct) route_ok=yes; route_label=已直连 ;;
        exit/ready/exit)
            route_ok=yes
            if (( data[18] > 1 )); then route_label="已允许 ${data[18]} 个来源"
            else route_label="已限制来源 $source"; fi ;;
        exit/missing/blocked) route_label='已阻断，等待添加线路机' ;;
        */ambiguous/*) route_label='存在条件或自定义路由，需核对' ;;
        *) route_label='待配置此节点的路由' ;;
    esac
    menu_wizard_host_guide "$host_state"
    if [[ $role == exit || ${data[16]} == other ]]; then
        menu_wizard_row 入站 "$protocol / $transport，$listen 端口 ${port:-待配置}，$node_status"
        if [[ ${data[14]} == invalid ]]; then address="地址无效（$address）"; fi
        menu_wizard_row 地址 "${address:-待配置}"
    else
        menu_wizard_row 入站 "$protocol / $transport，端口 ${port:-待配置}，$node_status"
        menu_ip_limits <<< "$node" || return 1
    fi
    if [[ $security == tls ]]; then menu_wizard_row 证书 "$cert_status"; fi
    if [[ $role == relay ]]; then
        if [[ -n $upstream ]]; then upstream_label="$upstream ($upstream_protocol)${data[17]:+ ${data[17]}}"
        elif [[ -n ${data[15]} ]]; then upstream_label="已配置 ${data[15]}，待连接路由"
        else upstream_label='待选择已有出站或导入落地机链接'; fi
        menu_wizard_row 上游 "$upstream_label"
    fi
    menu_wizard_row 路由 "$route_label"
    if [[ $role == exit ]]; then menu_wizard_row 线路机 "已登记 ${data[18]} 项"; fi
    if [[ $role == exit && $protocol == wireguard ]]; then
        case "$pairing" in
            waiting) pairing_label='等待线路机回传' ;;
            registered)
                if [[ $route_ok == yes && $config_valid == valid ]] && wizard_probe_verified "$tag"; then
                    pairing_label='配对已登记 · 联通正常（最近一次双机测试通过）'
                else
                    pairing_label='配对已登记 · 联通待验证（在线路机测试）'
                fi
                ;;
            *) pairing_label='需核对现有 WireGuard 对端' ;;
        esac
        menu_wizard_row 配对 "$pairing_label"
    elif [[ $route_ok == yes && $config_valid == valid ]] && wizard_probe_verified "$tag"; then
        if [[ $role == exit ]]; then menu_wizard_row 联通 '联通正常（最近一次双机测试通过）'
        else menu_wizard_row 联通 '联通正常（最近一次本机测试通过）'; fi
    elif [[ $role == exit ]]; then
        menu_wizard_row 联通 '待线路机验证'
    else
        menu_wizard_row 联通 '待验证'
    fi
}

menu_wizard_node() {
    local settings_title='修改节点参数或服务' links_title='连接与路由'
    if [[ $1 != exit ]]; then
        settings_title+=' · 限制入站ip或域名'
        links_title+=' · 限制出网ip'
    fi
    local role=$1 tag=$2 title host_state facts guide operation next status protocol security cert listener address_state route suggested enabled pairing service_state config link
    local -a fields choices
    title="$(menu_wizard_role_name "$role") · $tag"
    while :; do
        host_state=$(wizard_host_status) || return 1
        if ! jq -e '.state == "managed" and .config != "drift" and .dependencies == "ready"' <<< "$host_state" >/dev/null; then
            if menu_wizard_host_problem "$host_state"; then continue; else status=$?; fi
            [[ $status == 2 ]]
            return
        fi
        facts=$("$BASH" "$SCRIPT_PATH" wizard inspect "$tag") || return 1
        mapfile -t fields < <(jq -r '.protocol, .security, .certificate, .listener, .host_status, .route, .route_kind,
            .suggested_upstream, .enabled, .pairing, .link' <<< "$facts")
        protocol=${fields[0]} security=${fields[1]} cert=${fields[2]} listener=${fields[3]} address_state=${fields[4]}
        route=${fields[5]}/${fields[6]} suggested=${fields[7]} enabled=${fields[8]} pairing=${fields[9]} link=${fields[10]}
        service_state=$(jq -r .service <<< "$host_state") || return 1
        config=$(jq -r .config <<< "$host_state") || return 1
        if [[ $role != exit ]] && jq -e '.listen_family | IN("wildcard","mapped")' <<< "$facts" >/dev/null; then
            operation=listen next='限制入站ip或域名'
        elif [[ $security == tls && $cert != ready && $cert != unchecked ]]; then
            operation=cert next='配置证书和域名'
        elif [[ $enabled != true ]]; then
            operation=enable next='启用节点'
        elif [[ $listener == conflict ]]; then
            operation=port next='更换被占用的端口'
        elif [[ $config == invalid || $service_state == failed ]]; then
            operation=log next='查看配置或服务错误'
        elif [[ $address_state != ready ]]; then
            operation=host next='配置连接地址'
        elif [[ $route == ambiguous/* ]]; then
            operation=routes next='核对现有路由规则'
        elif [[ $role == relay && $route != ready/upstream ]]; then
            if [[ -n $suggested ]] || menu_has_relay_outbound; then operation=route next='选择已有落地机出站'
            else operation=upstream next='导入落地机链接'; fi
        elif [[ $role == exit && $protocol != wireguard && $route == missing/blocked ]]; then
            operation=relays next='添加线路机'
        elif [[ $role == exit && $protocol != wireguard && $route != ready/exit ]]; then
            operation=source next='设置允许的线路机来源'
        elif [[ $role != relay && $route != ready/direct && $route != ready/exit ]]; then
            operation=route next='核对节点出站路由'
        elif [[ $service_state != active ]]; then
            operation=start next='启动 Xray 服务'
        elif [[ $listener == missing ]]; then
            operation=restart next='重启服务并检查监听'
        elif [[ $role == exit && $pairing == waiting ]]; then
            operation=pair next='粘贴线路机回传链接'
        elif wizard_probe_verified "$tag"; then
            if [[ $role == exit ]]; then operation=exit-link next='导出落地机链接（供线路机导入）'
            elif [[ $link == ready ]]; then operation=export next='分享链接'
            else operation=export next='查看客户端连接信息'; fi
        else
            operation=probe next='测试实际联通'
        fi
        guide=$(menu_wizard_progress "$role" "$tag" "$host_state" "$facts") || return 1
        if [[ $operation == @(export|exit-link) ]]; then
            guide+=$'\n按 Enter 可查看连接信息。'
        else
            next="下一步 · $next"
            guide+=$'\n按 Enter 执行建议的下一步。'
        fi
        choices=("$next|menu_wizard_do $operation $tag $role"
                 "$settings_title|menu_wizard_settings $role $tag"
                 "$links_title|menu_wizard_links $role $tag"
                 "重新检查|menu_wizard_do check $tag $role")
        if [[ $role == exit ]]; then
            choices+=("线路机管理（列表、名称、备注、添加和移除）|menu_exit_relays $tag")
            if [[ $protocol == wireguard && $operation != pair ]]; then choices+=("粘贴线路机回传链接|menu_wizard_do pair $tag $role"); fi
            if [[ $operation != exit-link ]]; then
                choices+=("导出落地机链接（供线路机导入）|menu_wizard_do exit-link $tag $role")
            fi
            if [[ $protocol == wireguard ]]; then choices+=("限制 WireGuard UDP 来源|menu_wizard_do wg-firewall $tag $role")
            else choices+=("替换全部线路机来源 IP 或 CIDR|menu_wizard_do source $tag $role"); fi
        fi
        choices+=("创建其他$(menu_wizard_role_name "$role")|menu_wizard_new_role $role")
        if menu_page "$title" '返回' --step --guide "$guide" "${choices[@]}"; then continue; else status=$?; fi
        [[ $status == 2 ]]
        return
    done
}

menu_wizard_role_name() {
    case "$1" in
        standalone) printf '%s' '独立节点' ;;
        relay) printf '%s' '线路机' ;;
        exit) printf '%s' '落地机' ;;
        add) printf '%s' '添加节点' ;;
    esac
}

menu_wizard_host_problem() {
    local summary=$1 state config system dependencies guide status
    local -a actions=('重新检查|menu_wizard_refresh' '运行基础诊断|doctor')
    state=$(jq -r .state <<< "$summary") || return 1
    config=$(jq -r .config <<< "$summary") || return 1
    system=$(jq -r .system <<< "$summary") || return 1
    dependencies=$(jq -r .dependencies <<< "$summary") || return 1
    if [[ $dependencies != ready ]]; then
        guide='缺少配置管理工具。安装所需工具后可继续。'
        actions=('安装缺失的依赖|menu_wizard_dependencies' "${actions[@]}")
    elif [[ $state == pending ]]; then
        guide='发现中断事务。先恢复上一份配置或内核，再继续。'
        actions=('恢复中断事务|wizard recover||yes' "${actions[@]}")
    elif [[ $system != ready ]]; then
        guide='无法连接 systemd。请在运行 systemd 的 Linux 主机上使用配置向导。'
    elif [[ $state == external ]]; then
        guide='发现由其他工具部署的 Xray。请先通过原部署方式检查服务并备份配置，再安排迁移。'
        actions+=('查看现有 Xray 服务|menu_wizard_external_status')
    elif [[ $state == uninstalled ]]; then
        guide='发现保留的卸载配置。可先查看备份，迁移后再配置。'
        actions+=('查看备份|menu_manage_backup list 查看备份')
    elif [[ $config == drift ]]; then
        guide='运行配置与 Xrayctl 的管理记录不一致。请核对外部修改，再从原修改入口处理。'
        actions+=('查看管理配置|config show' '校验当前运行配置|test')
    elif [[ $state == invalid ]]; then
        guide='管理记录损坏。请先检查备份和状态文件。'
        actions+=('查看备份|menu_manage_backup list 查看备份')
    else
        guide='内核、运行配置或服务文件有缺失。请检查明细，再恢复缺失文件。'
        actions=('补齐缺失文件|menu_wizard_repair' "${actions[@]}" '显示检查明细|wizard host')
    fi
    guide+=$'\n'$(menu_wizard_host_guide "$summary")
    if menu_page '主机检查' '返回' --step --guide "$guide" "${actions[@]}"; then return 0; else status=$?; fi
    [[ $status == 2 ]] && return 2
    return 1
}

menu_wizard_external_status() {
    menu_screen '现有 Xray 服务'
    service status --no-pager || true
    local choice
    menu_read '按 Enter 返回：' choice
}

menu_wizard_refresh() { return 0; }

menu_wizard_dependencies() (
    local packages answer
    local -a needed=()
    require_root
    packages=$(deployment_packages none no) || return 1
    [[ -n $packages ]] || return 0
    mapfile -t needed <<< "$packages"
    menu_screen '安装缺失的依赖'
    menu_confirm "安装 ${needed[*]}？[yes/N]：" answer || return 1
    if [[ $answer == yes ]]; then install_dependency_packages "${needed[@]}"; fi
)

menu_wizard_repair() {
    local summary version
    local -a args=()
    summary=$(wizard_host_status) || return 1
    if jq -e '.core != "ready" or .assets != "ready"' <<< "$summary" >/dev/null; then
        menu_screen '补齐缺失文件'
        menu_read_field version '获取内核和 Geo 数据的固定版本 [v26.11.9]（0 返回）：' version v26.11.9 zero || return 1
        [[ -n $version ]] || return 0
        args+=(--version "$version")
    fi
    menu_wizard_change '从已保存的配置和验证过的安装包补齐缺失文件。保留现有节点、证书和端口。' wizard repair "${args[@]}"
}

menu_wizard_node_rows() {
    local offset=$1 limit=$2 role=$3 scope=$4
    wireguard_jq "$MENU_PICK_FILTER$WIZARD_STATUS_FILTERS"'
        def choices($state):
            .config.inbounds[] | wizard_facts($state)
            | select(if $role == "exit" then
                     if $scope == "existing" then (.protocol | IN("wireguard", "socks")) or
                        (.protocol == "trojan" and .security == "tls") else .role == "exit" end
                     elif $role == "relay" or $scope == "existing" then .role != "exit"
                     else .role == "standalone" or .role == "unknown" end);
        . as $state
        | menu_rows($offset; $limit;
            (choices($state) | select(.role == $role)),
            (if $scope != "current" then choices($state) | select(.role != $role) else empty end))
        | [.tag, ("\(.tag) · \(.protocol)" +
             (if $role == "relay" then
                " · " + (if (.listen | contains(":")) then "[\(.listen)]" else .listen end) +
                ":\(.port // "—")" + (if .enabled then "" else " · 已禁用" end)
              else "" end)),
           (if .role != $role then "可继续配置"
            elif $role == "exit" then "\(.host) · 已登记 \(.relay_count) 项"
            elif $role != "relay" then .host
            elif .route == "ready" then "→ \(.upstream) \(.upstream_endpoint)"
            elif .route_kind == "blocked" then "已阻断，待选择落地机"
            else "待核对路由" end)] | @tsv
    ' -r --argjson offset "$offset" --argjson limit "$limit" --arg role "$role" --arg scope "$scope" "$STATE"
}

menu_wizard_choose_node() {
    local role=$1 tag facts
    if menu_pick_page tag '选择已有节点' menu_wizard_node_rows "$role" existing; then :; else [[ $? == 2 ]]; return; fi
    facts=$("$BASH" "$SCRIPT_PATH" wizard inspect "$tag") || return 1
    if [[ $role == exit ]] && ! jq -e '.protocol == "wireguard" or .protocol == "socks" or (.protocol == "trojan" and .security == "tls")' <<< "$facts" >/dev/null; then
        print_error '落地机向导支持 WireGuard、Trojan + TLS 和 SOCKS5 节点。'
        menu_read '按 Enter 返回：' tag
        return
    fi
    if [[ $role != exit ]] && jq -e '.role == "exit"' <<< "$facts" >/dev/null; then
        print_error '请通过落地机向导检查此节点。'
        menu_read '按 Enter 返回：' tag
        return
    fi
    menu_wizard_node "$role" "$tag"
}

menu_wizard_new_role() { menu_deploy_protocol "$1" '' inspect; }

menu_wizard_install() (
    local version answer packages
    local -a needed=()
    menu_screen '安装 Xray'
    menu_read_field version 'Xray 内核固定版本 [v26.11.9]（0 返回）：' version v26.11.9 zero || return 1
    [[ -n $version ]] || return 0
    menu_confirm "安装内核 $version 和所需依赖？[yes/N]：" answer || return 1
    [[ $answer == yes ]] || return 0
    deployment_preflight || return 1
    packages=$(deployment_packages none yes) || return 1
    if [[ -n $packages ]]; then
        mapfile -t needed <<< "$packages"
        install_dependency_packages "${needed[@]}" || return 1
    fi
    menu_execute '安装 Xray' install --version "$version"
)

menu_wizard_role() {
    local role=$1 title summary state status config guide system rows tag
    local -a selected
    title=$(menu_wizard_role_name "$role")
    if [[ $EUID != 0 ]]; then
        print_error '请用 sudo 运行 Xrayctl，再进入配置向导。'
        menu_read '按 Enter 返回：' status
        return
    fi
    while :; do
        summary=$(wizard_host_status) || return 1
        if ! command -v jq >/dev/null; then
            if [[ $summary == *'"state":"fresh","system":"ready"'* ]]; then
                if [[ $role == add ]]; then menu_wizard_install; else menu_deploy_protocol "$role" '先安装所需依赖和 Xray 内核。'; fi
                return
            fi
            if menu_page '主机检查' '返回' --step --guide '缺少配置管理工具。安装所需工具后可继续。' \
                         '安装缺失的依赖|menu_wizard_dependencies'; then
                command -v jq >/dev/null && continue
                return 0
            else status=$?; fi
            [[ $status == 2 ]]
            return
        fi
        state=$(jq -r .state <<< "$summary") || return 1
        config=$(jq -r .config <<< "$summary") || return 1
        system=$(jq -r .system <<< "$summary") || return 1
        if [[ $system != ready || $state != @(fresh|initial|managed) || $config == drift ]] ||
           jq -e '.dependencies != "ready" and .state != "fresh"' <<< "$summary" >/dev/null; then
            if menu_wizard_host_problem "$summary"; then continue; else status=$?; fi
            [[ $status == 2 ]]
            return
        fi
        guide=$(menu_wizard_host_guide "$summary") || return 1
        case "$state/$role" in
            fresh/add)
                if menu_page "$title" '返回' --step --guide "$guide" '下一步 · 安装 Xray|menu_wizard_install'; then continue; else status=$?; fi
                [[ $status == 2 ]]
                return
                ;;
            */add) menu_add; return ;;
            fresh/*|initial/*)
                if menu_deploy_protocol "$role" "$guide" '' yes; then continue; else status=$?; fi
                [[ $status == 2 ]]
                return
                ;;
        esac
        rows=$(menu_wizard_node_rows 0 2 "$role" matched) || { [[ $? == 4 ]] || return 1; }
        selected=()
        if [[ -n $rows ]]; then mapfile -t selected <<< "$rows"; fi
        case ${#selected[@]} in
            0)
                if menu_deploy_protocol "$role" "$guide" inspect yes; then continue; else status=$?; fi
                [[ $status == 2 ]]
                return
                ;;
            1)
                tag=${selected[0]%%$'\t'*}
                menu_wizard_node "$role" "$tag"
                return
                ;;
        esac
        if menu_pick_page tag "$title · 选择节点" --guide "$guide" --create "创建$title" \
            menu_wizard_node_rows "$role" matched; then
            menu_wizard_node "$role" "$tag" || return 1
        else
            case $? in
                2) return 0 ;;
                3) menu_deploy_protocol "$role" '' inspect || return 1 ;;
                *) return 1 ;;
            esac
        fi
    done
}

menu_deploy_relay_node() { menu_wizard_node relay "$1"; }

menu_deploy() {
    local selection summary status
    local -a roles=(standalone relay exit)
    while :; do
        # Only offer direct access to managed relay entries. Other hosts and
        # incomplete installations still go through the regular role checks.
        if (( EUID == 0 )) && [[ -f $STATE && ! -L $STATE ]] && command -v jq >/dev/null &&
           summary=$(wizard_host_status) &&
           jq -e '.state == "managed" and .system == "ready" and .dependencies == "ready" and .config != "drift"' \
               <<< "$summary" >/dev/null && menu_wizard_node_rows 0 1 relay current >/dev/null; then
            # Keep the current page and refresh its routes after editing a node.
            status=0
            menu_pick_page selection '一键部署 · 选择线路节点' \
                --shortcut '独立节点' --shortcut '线路机' --shortcut '落地机' --create '新建线路节点' \
                --inspect menu_deploy_relay_node menu_wizard_node_rows relay current || status=$?
            case $status in
                2) return 0 ;;
                3) menu_deploy_protocol relay '' inspect yes || [[ $? == 2 ]] || return 1 ;;
                4) menu_wizard_role "${roles[selection-1]}" || return 1 ;;
                *) return 1 ;;
            esac
        else
            menu_page '部署向导' '返回' --step --guide '选本机的用途。向导会检查当前配置并推荐下一步。' \
                '独立节点|menu_wizard_role standalone' \
                '线路机|menu_wizard_role relay' \
                '落地机|menu_wizard_role exit' || { [[ $? == 2 ]]; return; }
        fi
    done
}

menu_restore_terminal() {
    if [[ -n $screen_mode ]]; then stty "$screen_mode" 2>/dev/null || true; fi
    printf '\033[0m\033[r%s' "$screen_leave"
    rm -rf -- "$menu_workspace"
}

interactive_menu() {
    if [[ ! -t 0 ]]; then
        show_help
        return
    fi
    local menu_path= menu_accent= menu_label= menu_muted= menu_warn= menu_ok= menu_bad= menu_reset= menu_output=
    local menu_columns=80 menu_eof=no HISTFILE=/dev/null HISTSIZE=100
    local screen_enter screen_leave screen_mode menu_workspace
    if terminal_color_enabled 1; then
        menu_accent=$'\e[1;36m'
        menu_label=$'\e[1m'
        menu_muted=$'\e[2m'
        menu_warn=$'\e[33m'
        menu_ok=$'\e[32m'
        menu_bad=$'\e[1;31m'
        menu_reset=$'\e[0m'
    fi
    if [[ -t 1 && -t 2 && -n ${TERM:-} && $TERM != dumb ]] &&
       screen_enter=$(tput smcup 2>/dev/null) && [[ -n $screen_enter ]] &&
       screen_leave=$(tput rmcup 2>/dev/null) && [[ -n $screen_leave ]] &&
       menu_workspace=$(mktemp -d /tmp/xrayctl-menu.XXXXXXXX); then
        screen_mode=$(stty -g 2>/dev/null) || screen_mode=
        menu_output=$menu_workspace/output
        trap menu_restore_terminal EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
        trap 'exit 129' HUP
        printf '%s' "$screen_enter"
    fi
    menu_page "Xrayctl $VERSION" '退出' \
        'WireGuard 管理|menu_wireguard' \
        '节点管理|menu_nodes' \
        '出站与落地机|menu_outbounds' \
        '用户与流量管理|menu_users' \
        '配置与网络|menu_network' \
        '证书与 Certbot|menu_certs' \
        '内核安装、更新与备份|menu_maintenance' \
        '工具|menu_tools' \
        '一键部署|menu_deploy' || true
    if [[ -n $menu_output ]]; then
        menu_restore_terminal
        trap - EXIT INT TERM HUP
    fi
}

main() {
    local action arg
    if (( $# == 0 )); then
        interactive_menu
        return
    fi
    case "$1" in
        -h|--help) show_help; return ;;
        -v|--version) printf 'xrayctl %s\n' "$VERSION"; return ;;
    esac
    action=$(command_name "$1")
    shift
    if [[ $action == help ]]; then
        show_help "$(command_name "${1:-}")"
        return
    fi
    if [[ $action != core || ${1:-} == --help || ${1:-} == -h ]]; then
        for arg; do
            if [[ $arg == -- ]]; then break; fi
            if [[ $arg == --help || $arg == -h ]]; then
                show_help "$action"
                return
            fi
        done
    fi
    case "$action" in
        menu)
            require_no_arguments "$action" "$@"
            interactive_menu
            return
            ;;
        version)
            require_no_arguments "$action" "$@"
            printf 'xrayctl %s\n' "$VERSION"
            if [[ -f $CORE ]]; then "$CORE" version; fi
            return
            ;;
        doctor)
            require_no_arguments "$action" "$@"
            doctor
            return
            ;;
        ipv6)
            ipv6_command "$@"
            return
            ;;
        wizard)
            case "${1:-}" in
                host) require_no_arguments 'wizard host' "${@:2}"; wizard_host_status; return ;;
                recover) wizard_recover "${@:2}"; return ;;
                nodes|inspect|create|node|relay|route|relays|exit-source|probe|verify|repair) ;;
                *) show_help wizard; usage_error '无效的配置向导操作' ;;
            esac
            ;;
        uuid)
            require_no_arguments "$action" "$@"
            uuid
            return
            ;;
        port)
            (( $# == 1 )) || usage_error '用法：bash xrayctl.sh port PORT'
            require_port "$1"
            need ss
            ss -lntu sport = ":$((10#$1))"
            return
            ;;
        key)
            (( $# == 1 )) || usage_error '用法：bash xrayctl.sh key {password|shortid|x25519}'
            case "$1" in
                password) random_password 32; return ;;
                shortid) need openssl; openssl rand -hex 8; return ;;
                x25519) ;;
                *) usage_error "未知密钥类型 $1" ;;
            esac
            ;;
        firewall)
            if [[ ${1:-} == wireguard ]]; then
                require_root
                need flock
                new_workdir
                lock_manager
                firewall_wireguard_command "${@:2}"
                return
            fi
            ;;
        wireguard)
            case "${1:-}/$#" in
                system/*)
                    require_root
                    need flock
                    new_workdir
                    lock_manager
                    system_wireguard_command "${@:2}"
                    return
                    ;;
                key/1|relay-link/1)
                    require_root
                    need flock
                    new_workdir
                    lock_manager
                    if [[ $1 == key ]]; then wireguard_key; else wireguard_export_reply; fi
                    return
                    ;;
                list/1|mode/3|peer/*|link/3|link/4|profile/3|profile/4|invite/2|invite/3) ;;
                relay-link/2) require_tag "$2" ;;
                *) show_help wireguard; usage_error '无效的 WireGuard 操作或参数' ;;
            esac
            ;;
        install|update|uninstall|init|backup|backups|restore|rollback|start|stop|restart|status|test|log|core|\
        list|add|info|edit|delete|disable|enable|url|qr|user|member|traffic|outbound|route|dns|config|cert) ;;
        *) usage_error "未知命令 $action" ;;
    esac

    require_root
    if [[ $action != install ]]; then require_managed; fi
    need jq flock
    new_workdir
    if [[ $action == install ]]; then
        install_or_update "$action" "$@"
        return
    fi
    if [[ $action == log ]]; then
        [[ ! -e $BASE/uninstalled ]] || die "服务已卸载，配置保留；重新安装需手动迁移"
        show_logs "$@"
        return
    fi
    if [[ $action == cert ]]; then
        # Certbot can run hooks that also need the manager lock.
        case "${1:-}" in
            issue|renew|auto-renew)
                [[ ! -e $BASE/uninstalled && ! -L $BASE/uninstalled ]] ||
                    die '服务已卸载，配置保留；重新安装需手动迁移'
                case "$1" in
                    issue) certificate_command "$@" ;;
                    *) certificate_renew "$@" ;;
                esac
                return
                ;;
        esac
    fi
    lock_manager
    if [[ -e $BASE/uninstalled && $action != backups && $action != backup ]]; then
        [[ $action == config && ${1:-} == show ]] || die '服务已卸载，配置保留；重新安装需手动迁移'
    fi

    case "$action" in
        update) install_or_update "$action" "$@" ;;
        uninstall)
            (( $# == 1 )) && [[ $1 == --yes ]] || usage_error '用法：bash xrayctl.sh uninstall --yes'
            uninstall_core
            ;;
        start|stop|restart)
            require_no_arguments "$action" "$@"
            recover_transactions
            if [[ $action != start ]]; then traffic_before_stop; fi
            service "$action"
            if [[ $action != stop ]]; then service_healthy || die '服务未保持 active'; fi
            ;;
        status)
            require_no_arguments "$action" "$@"
            service status --no-pager
            ;;
        test)
            require_no_arguments "$action" "$@"
            validate_config "$CONFIG" || die '配置验证失败'
            printf '%s\n' '配置验证通过'
            ;;
        core)
            case "${1:-}" in
                version|help|uuid|x25519|vlessenc) "$CORE" "$@" ;;
                *) die '仅允许 version/help/uuid/x25519/vlessenc' ;;
            esac
            ;;
        key) "$CORE" x25519 ;;
        cert) certificate_command "$@" ;;
        firewall) firewall_command "$@" ;;
        *)
            if [[ $action == config && ${1:-} == recover ]]; then
                (( $# == 1 )) || usage_error '用法：bash xrayctl.sh config recover'
                recover_transactions
                printf '%s\n' '恢复检查完成'
                return
            fi
            [[ ! -e $JOURNAL && ! -e $UPDATE_JOURNAL ]] ||
                die '存在中断事务，先执行 config recover'
            case "$action" in
                init) initialize_role "$@" ;;
                wizard)
                    case "$1" in
                        nodes) require_no_arguments 'wizard nodes' "${@:2}"; wizard_nodes ;;
                        inspect) (( $# == 2 )) || usage_error '用法：wizard inspect TAG'; wizard_node_status "$2" ;;
                        create) configure_role "${@:2}" ;;
                        probe) wizard_run_probe "${@:2}" ;;
                        verify) (( $# == 3 )) || usage_error '用法：wizard verify TAG RECEIPT'; wizard_import_probe_receipt "$2" "$3" ;;
                        repair) wizard_repair_installation "${@:2}" ;;
                        *) wizard_configure_command "$@" ;;
                    esac
                    ;;
                wireguard)
                    case "$1" in
                        list) wireguard_list ;;
                        mode) wireguard_set_mode "$2" "$3" ;;
                        peer) wireguard_peer_command "${@:2}" ;;
                        link) wireguard_export_link "${@:2}" ;;
                        invite) wireguard_export_invite "${@:2}" ;;
                        relay-link) wireguard_export_reply "${@:2}" ;;
                        profile) wireguard_export_profile "${@:2}" ;;
                    esac
                    ;;
                backup)
                    require_no_arguments "$action" "$@"
                    create_backup "$STATE"
                    ;;
                backups)
                    require_no_arguments "$action" "$@"
                    local backup_path
                    for backup_path in "$BACKUPS"/*.json; do
                        [[ -f $backup_path ]] || continue
                        backup_path=${backup_path##*/}
                        printf '%s\n' "${backup_path%.json}"
                    done
                    ;;
                restore)
                    (( $# == 1 )) || usage_error '用法：bash xrayctl.sh restore BACKUP_ID'
                    restore_backup "$1"
                    ;;
                rollback)
                    require_no_arguments "$action" "$@"
                    rollback_config
                    ;;
                *) node_command "$action" "$@" ;;
            esac
            ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi

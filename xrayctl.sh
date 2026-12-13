#!/bin/bash
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

VERSION=1.0.0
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
CERTBOT_ROOT=/etc/letsencrypt
CERT_RENEW_SERVICE=xrayctl-cert-renew.service
CERT_RENEW_TIMER=xrayctl-cert-renew.timer
CERT_RENEW_WORKER=$BASE/cert-renew.sh
CERT_RENEW_MARKER='# Managed by xrayctl for Certbot renewal'
SYSTEM_WG_INTERFACE=xrayctl-wg
SYSTEM_WG_CONFIG=/etc/wireguard/$SYSTEM_WG_INTERFACE.conf
SYSTEM_WG_SERVICE=wg-quick@$SYSTEM_WG_INTERFACE.service
SYSTEM_WG_ORDER=/etc/systemd/system/$SYSTEM_WG_SERVICE.d/xrayctl.conf
WORK=

terminal_color_enabled() {
    [[ -t $1 && -z ${NO_COLOR:-} && -n ${TERM:-} && $TERM != dumb ]]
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
            [[ $domain =~ ^[A-Za-z0-9][A-Za-z0-9.-]+$ ]] || die '无效域名'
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
            certbot certonly --standalone --non-interactive --agree-tos --email "$email" -d "$domain" "${issue_args[@]}" || return 1
            printf '%s\n' 'Certbot 签发检查完成。'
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

render_state() {
    jq -es '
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
            | if has("inboundTag") then
                if (.inboundTag | type) != "array" or ((.inboundTag - $in) | length) != 0
                then error("路由引用不存在的入站") else . end
                | .inboundTag -= $state.disabled_nodes
                | select(.inboundTag | length > 0)
              else . end
          ))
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
        fresh) die '当前主机尚未部署 Xray。请在运行 systemd 的 Linux 主机上选择主菜单 9「一键部署」。' ;;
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
            certbot renew --config-dir "$CERTBOT_ROOT" --dry-run
            return
        fi
        certbot renew --config-dir "$CERTBOT_ROOT" --non-interactive || result=1
    else
        require_no_arguments 'cert auto-renew' "$@"
        targets=$("$BASH" "$SCRIPT_PATH" cert targets) || return 1
        [[ -n $targets ]] || return 0
        need certbot
        while IFS=$'\t' read -r lineage domain; do
            if ! certbot renew --config-dir "$CERTBOT_ROOT" --non-interactive --cert-name "$lineage"; then
                print_error "Certbot 检查或续期失败：$domain"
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
    render_state "$candidate" >"$candidate_config" || return
    validate_config "$candidate_config" || return
    if engine_json_equal "$STATE" "$candidate"; then
        return 0
    fi
    backup_id=$(create_backup "$STATE") || die '无法备份当前配置'
    if service_active; then active=true; fi
    jq -e --argjson active "$active" '{old: ., active: $active}' -- "$STATE" >"$pending" &&
        atomic_copy "$pending" "$JOURNAL" 0600 || die '无法持久化配置事务'
    if atomic_copy "$candidate_config" "$CONFIG" 0640 xray &&
        atomic_copy "$candidate" "$STATE" 0600 &&
        { [[ $active == false ]] || { service restart && service_healthy; }; }; then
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

    [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-\.][A-Za-z0-9.]+)?$ ]] ||
        die '必须指定 vX.Y.Z 格式的固定版本'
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
        engine_json_equal "$STATE" <(initial_state) ||
            die '部署向导仅适用于初始配置。已有配置可用 9 → 4 添加节点，或从主菜单管理 WireGuard、出站和路由'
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
def user_field:
  (if .protocol == "socks" or .protocol == "http" then "accounts" else "clients" end) as $field
  | if (.settings[$field] | type) == "array" then $field
    else error("不支持此协议的结构化用户管理，请使用 JSON 编辑") end;
def user_name: .email // .user;
def user_index($member): map(user_name == $member) | index(true);
def member_portion($protocol; $member; $credential; $vision):
  if $protocol == "vless" or $protocol == "vmess" then
    {email: $member, id: $credential}
    | if $vision then .flow = "xtls-rprx-vision" else . end
  elif $protocol == "trojan" or $protocol == "shadowsocks" then {email: $member, password: $credential}
  elif $protocol == "socks" or $protocol == "http" then {user: $member, pass: $credential}
  else error("此协议仅支持 JSON 编辑") end;
def advertised_uri($tag; $member; $reality_public):
  . as $state | node($tag) as $node
  | ($node | user_field) as $field
  | ($node.settings[$field] | user_index($member) // error("用户不存在")) as $index
  | $node.settings[$field][$index] as $user
  | if ($state.disabled_nodes | index($tag)) != null or
       (($state.disabled_users[$tag] // []) | index($member)) != null
    then error("节点或用户已禁用") else . end
  | ($state.advertise[$tag] // error("先通过 edit --host 设置对外域名/IP")) as $host
  | if ($host | length) == 0 or ($host | test("[/@?#[:space:]]"))
    then error("无效主机") else . end
  | (if ($host | contains(":")) and ($host | startswith("[") | not)
     then "[" + $host + "]" else $host end) as $endpoint
  | ($node.port | tostring) as $port
  | $node.protocol as $protocol
  | if $protocol == "vless" or $protocol == "trojan" then
      $node.streamSettings as $stream
      | ($stream.network // "raw") as $network
      | if $stream.security == "tls" then
          {security: "tls", type: (if $network == "raw" then "tcp" else $network end), sni: $host}
        elif $stream.security == "reality" and $protocol == "vless" and ($network | IN("raw", "tcp")) and
             ($stream.realitySettings.mldsa65Seed // "") == "" and $reality_public != "" then
          {security: "reality", type: "tcp", fp: "chrome", pbk: $reality_public,
           sni: ($stream.realitySettings.serverNames[0] // error("REALITY 缺少 SNI")),
           sid: ($stream.realitySettings.shortIds[0] // error("REALITY 缺少 Short ID"))}
        else error("此安全层请手动导出客户端配置") end
      | if $protocol == "vless" then .encryption = "none" else . end
      | if $user.flow then .flow = $user.flow else . end
      | if $network == "ws" then .path = ($stream.wsSettings.path // "/")
        elif $network == "xhttp" then
          .path = ($stream.xhttpSettings.path // "/") | .mode = ($stream.xhttpSettings.mode // "auto")
        elif $network == "grpc" then
          .serviceName = ($stream.grpcSettings.serviceName | if type == "string" and length > 0 then .
                          else error("gRPC 缺少服务名，请使用客户端 JSON") end)
          | .mode = (if $stream.grpcSettings.multiMode then "multi" else "gun" end)
          | .alpn = "h2"
        else . end
      | (to_entries | map((.key | @uri) + "=" + (.value | tostring | @uri)) | join("&")) as $query
      | $protocol + "://" + (($user.id // $user.password // "") | @uri) + "@" +
        $endpoint + ":" + $port + "?" + $query + "#" + (($tag + "-" + $member) | @uri)
    elif $protocol == "shadowsocks" then
      $node.settings.method as $method
      | if (($method == "2022-blake3-aes-128-gcm" or $method == "2022-blake3-aes-256-gcm") and
            ($node.streamSettings.network // "raw" | IN("raw", "tcp")) and
            ($node.streamSettings.security // "none") == "none" and $user.address == null)
        then "ss://" + ($method | @uri) + ":" + (($node.settings.password + ":" + $user.password) | @uri) +
          "@" + $endpoint + ":" + $port + "#" + (($tag + "-" + $member) | @uri)
        else error("此 Shadowsocks 配置请手动导出客户端配置") end
    elif $protocol == "socks" or $protocol == "http" then
      (if $protocol == "http" then "http"
       elif ($node.streamSettings.security // "none") == "none" then "socks5"
       elif $node.streamSettings.security == "tls" and
            ($node.streamSettings.network // "raw" | IN("raw", "tcp")) then "socks5tls"
       else error("此 SOCKS 传输请手动导出客户端配置") end) + "://" +
      ($user.user | @uri) + ":" + ($user.pass | @uri) + "@" + $endpoint + ":" + $port
    else error("此协议未提供标准 URL 导出，请使用客户端 JSON") end;
JQ

node_jq() {
    local filter=$1
    shift
    jq -e "$NODE_JSON_FILTERS
$filter" "$@"
}

node_mutate() {
    local original=$1 filter=$2
    shift 2
    node_jq "$filter" "$@" "$original"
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
    node_configure add "$@"
}

initialize_role() {
    local role=${1:-}
    case "$role" in
        standalone|relay|exit) ;;
        *) show_help init; usage_error '请选择初始化模式 standalone、relay 或 exit' ;;
    esac
    shift
    initial_state > "$WORK/initial-state.json"
    engine_json_equal "$STATE" "$WORK/initial-state.json" ||
        die '初始化模板仅适用于初始配置；请用节点、出站和路由命令管理已有配置'
    node_configure "$role" "$@"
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
        [[ $host == *[A-Za-z]* ]] && deployment_domain_valid "$host"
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
    # Brackets delimit an IPv6 address in the URI and are not part of the IP itself.
    if [[ $host == \[*\] ]]; then
        [[ $host == *:* ]] || return 1
        local unbracketed=${host#\[}
        wireguard_host_valid "${unbracketed%\]}" || return 1
    else
        wireguard_host_valid "$host" || return 1
    fi
    wireguard_exit_key=$exit_key
    wireguard_relay_key=$relay_key
    wireguard_endpoint="$host:$((10#$port))"
    wireguard_slot=$slot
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

IFS= read -r -d '' WIREGUARD_JSON_FILTERS <<'JQ' || true
def wg_key:
  type == "string" and test("^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]\\z") and (test("^A{43}\\z") | not);
def wg_addresses($slot):
  "0123456789abcdef" as $hex
  | ($slot / 16 | floor) as $hi | ($slot % 16) as $lo
  | (if $hi == 0 then "" else $hex[$hi:$hi + 1] end) + $hex[$lo:$lo + 1] as $suffix
  | ["10.66.66.\($slot)/32", "fd64:0:0:66::\($suffix)/128"];
def wg_slot:
  .allowedIPs[0] | capture("^10\\.66\\.66\\.(?<slot>[1-9][0-9]{0,2})/32\\z").slot | tonumber;
def wg_inbound_valid:
  try (
    .protocol == "wireguard" and keys == ["listen", "port", "protocol", "settings", "tag"] and
    (.settings | keys == ["address", "peers", "secretKey"] and (.secretKey | wg_key) and
      .address == ["10.66.66.1", "fd64:0:0:66::1"] and
      (.peers | type == "array" and
        all(.[]; keys == ["allowedIPs", "publicKey"] and (.publicKey | wg_key) and
          ((wg_slot // 0) as $slot | $slot >= 2 and $slot <= 254 and .allowedIPs == wg_addresses($slot))) and
        (map(.publicKey) | length == (unique | length)) and
        (map(wg_slot) | length == (unique | length))))
  ) catch false;
def wg_managed_node($tag):
  node($tag) | if wg_inbound_valid then . else error("此入站须由 WireGuard 落地模板创建或与模板一致") end;
JQ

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
    wireguard_parse_link "${link%$'\n'}" || die '无效的 WireGuard 上游链接'
    wireguard_require_relay_key "$wireguard_relay_key"
    openssl pkey -in "$BASE/wireguard-relay.pem" -passin pass: -outform DER | x25519_encode_key > "$WORK/wireguard-private" ||
        die '无法读取线路机 WireGuard 私钥'
    wireguard_jq '
        {protocol: "wireguard", settings: {
          secretKey: $secret, address: (wg_addresses($slot) | map(split("/")[0])), noKernelTun: true,
          peers: [{publicKey: $peer, endpoint: $endpoint, allowedIPs: ["0.0.0.0/0", "::/0"]}]
        }}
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

wireguard_export_link() {
    local wireguard_exit_key wireguard_relay_key wireguard_endpoint wireguard_slot suffix=
    wireguard_export_peer "$@" || return 1
    if (( wireguard_slot != 2 )); then suffix="&slot=$wireguard_slot"; fi
    printf 'wireguard://%s@%s?peer=%s%s\n' "$wireguard_exit_key" "$wireguard_endpoint" "$wireguard_relay_key" "$suffix"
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

wireguard_peer_command() {
    local operation=${1-} tag peer server
    case "$operation" in
        list)
            (( $# == 2 )) || usage_error '用法：wireguard peer list TAG'
            require_tag "$2"
            wireguard_jq 'wg_managed_node($tag).settings.peers | map(. + {slot: wg_slot}) | sort_by(.slot)' \
                --arg tag "$2" "$STATE"
            return
            ;;
        add)
            (( $# == 3 )) || usage_error '用法：wireguard peer add TAG KEY'
            ;;
        remove)
            (( $# == 4 )) && [[ $2 == --yes || $4 == --yes ]] ||
                usage_error '用法：wireguard peer remove TAG KEY --yes'
            if [[ $2 == --yes ]]; then shift; fi
            ;;
        *) usage_error '用法：wireguard peer {list|add|remove} TAG [KEY] [--yes]' ;;
    esac
    tag=$2
    require_tag "$tag"
    peer=$(wireguard_normalize_public_key "$3") || die '无效的 WireGuard 对端公钥'
    server=$(wireguard_server_public "$tag") || die '无法读取 WireGuard 落地入站'
    [[ $server != "$peer" ]] || die '不能将落地机的 WireGuard 公钥用作对端公钥'
    change_state node_mutate "$WIREGUARD_JSON_FILTERS"'
        (.config.inbounds | tag_index($tag)) as $index
        | .config.inbounds[$index] |= (
            if wg_inbound_valid then . else error("此入站须由 WireGuard 落地模板创建或与模板一致") end
            | .settings.peers |= (
                any(.[]; .publicKey == $peer) as $exists
                | if $operation == "remove" then
                    if $exists then map(select(.publicKey != $peer)) else error("找不到此 WireGuard 对端") end
                  elif $exists then error("此 WireGuard 对端已存在")
                  else
                    map(wg_slot) as $taken
                    | (first(range(2; 255) as $candidate | select(($taken | index($candidate)) == null) | $candidate)
                        // error("WireGuard 对端地址已用完")) as $slot
                    | . + [{publicKey: $peer, allowedIPs: wg_addresses($slot)}]
                  end
            )
        )
    ' --arg tag "$tag" --arg peer "$peer" --arg operation "$operation"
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

node_configure() {
    local mode=$1
    shift
    local -a operands=()
    local -A options=()
    local -a upstream_arg=(--argjson upstream '[]') reality_arg=(--argjson reality null)
    local -a ss_key_arg=(--arg ss_server_key '')
    local ss_method=2022-blake3-aes-128-gcm
    local node_tag protocol port listen user transport vision cert domain path service_name host input disabled source= source_protocol
    local value_options='--protocol --port --listen --user --transport --cert --domain --path --service-name --json --host'
    local switches='--vision --allow-cleartext --disabled'
    local security socks_tls
    case "$mode" in
        relay) value_options+=' --upstream --wireguard-link --exit-link' ;;
        exit) value_options='--listen --port --user --source --cert --domain --wireguard-peer-key'; switches='--wireguard --socks-tls' ;;
    esac
    if [[ $mode != exit ]]; then value_options+=' --security --target'; fi
    parse_options "$value_options" "$switches" "$@"
    if [[ ${#operands[@]} != 1 ]]; then
        if [[ $mode == add ]]; then die '用法：add TAG [选项]'; fi
        usage_error '请指定一个节点名，详见 bash xrayctl.sh help init'
    fi
    node_tag=${operands[0]}
    require_tag "$node_tag"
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
    case "$mode" in
        relay)
            if [[ ${options[--exit-link]+set} ]]; then
                [[ ! ${options[--upstream]+set} && ! ${options[--wireguard-link]+set} ]] ||
                    usage_error '--exit-link、--upstream 和 --wireguard-link 只能选一个'
                deployment_read_upstream "${options[--exit-link]}" > "$WORK/init-upstream.json" || return 1
            elif [[ ${options[--wireguard-link]+set} ]]; then
                [[ ! ${options[--upstream]+set} ]] || usage_error '--wireguard-link 与 --upstream 只能选一个'
                wireguard_write_upstream "${options[--wireguard-link]}" > "$WORK/init-upstream.json" || return 1
            else
                [[ -n ${options[--upstream]-} ]] || usage_error '线路机初始化需要 --exit-link FILE、--upstream FILE 或 --wireguard-link FILE'
                load_private_json "${options[--upstream]}" > "$WORK/init-upstream.json"
                jq -e '.protocol | strings | select(length > 0 and . != "freedom" and . != "blackhole" and . != "dns" and . != "loopback")' \
                    -- "$WORK/init-upstream.json" >/dev/null || die '上游文件须定义一个可转发流量的 Xray 出站'
            fi
            upstream_arg=(--slurpfile upstream "$WORK/init-upstream.json")
            ;;
        exit)
            if [[ ${options[--wireguard]+set} || ${options[--wireguard-peer-key]+set} ]]; then
                [[ $socks_tls == false ]] || usage_error '--socks-tls 与 WireGuard 选项不能同时使用'
                [[ ! ${options[--source]+set} && ! ${options[--cert]+set} && ! ${options[--domain]+set} &&
                   ! ${options[--user]+set} ]] ||
                    usage_error 'WireGuard 落地机接受 --wireguard、--wireguard-peer-key、--listen 和 --port'
                [[ ! ${options[--wireguard-peer-key]+set} || -n ${options[--wireguard-peer-key]} ]] ||
                    usage_error '--wireguard-peer-key 需要非空公钥，可省略此选项稍后添加对端'
                protocol=wireguard
                listen=${options[--listen]-0.0.0.0}
                port=${options[--port]-51820}
                host=
            else
                [[ -n ${options[--listen]-} && -n ${options[--source]-} ]] ||
                    usage_error 'Trojan 或 SOCKS5 落地机需要 --listen IP 和 --source IP/CIDR'
                if [[ $socks_tls == true ]]; then
                    [[ -n $cert && -n $domain ]] || usage_error 'SOCKS5 + TLS 落地机需要 --cert 和 --domain'
                    deployment_domain_valid "$domain" || die '请输入完整的 TLS 域名'
                    require_tag "$cert"
                    need openssl
                    [[ -f $CONF_DIR/certs/$cert/privkey.pem ]] &&
                        deployment_certificate_matches "$CONF_DIR/certs/$cert/fullchain.pem" "$domain" ||
                        die '已导入的证书不匹配该域名、已过期或缺少私钥'
                    protocol=socks
                elif [[ ${options[--cert]+set} || ${options[--domain]+set} ]]; then
                    [[ -n $cert && -n $domain ]] || usage_error 'TLS 落地机需要同时指定 --cert 和 --domain'
                    [[ $domain =~ ^[A-Za-z0-9][A-Za-z0-9.-]+$ ]] || die '无效域名'
                    protocol=trojan
                else
                    protocol=socks
                    port=${options[--port]-1080}
                    host=$listen
                fi
                source_protocol=$protocol
                if [[ $socks_tls == true ]]; then source_protocol=socks-tls; fi
                source=$(exit_allowed_source "$listen" "${options[--source]}" "$source_protocol") || return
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
        wireguard_write_inbound "$listen" "$port" "${options[--wireguard-peer-key]-}" > "$WORK/node.json" || return 1
    elif [[ -n $input ]]; then
        [[ ! ${options[--security]+set} && ! ${options[--target]+set} ]] ||
            die '原生 JSON 已包含安全层设置'
        [[ ! ${options[--service-name]+set} ]] || die '--service-name 仅用于 gRPC 模板'
        load_private_json "$input" > "$WORK/node.json"
    else
        require_tag "$user"
        require_ip "$listen"
        if [[ $security == reality ]]; then
            [[ $protocol == vless && $transport == raw ]] || die 'REALITY 模板使用 VLESS RAW + Vision'
            [[ -n ${options[--target]-} && -n $host && -z $cert && -z $domain ]] ||
                die 'REALITY 需要 --target 和 --host，证书和 TLS 域名选项留给 TLS 模板'
            [[ ! ${options[--path]+set} ]] || die 'REALITY RAW 模板不使用 --path'
            if ! deployment_domain_valid "$host"; then require_ip "$host"; fi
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
        case $protocol in
            shadowsocks)
                [[ $transport == raw && $vision == false && -z $cert && -z $domain &&
                   ! ${options[--path]+set} && ! ${options[--security]+set} ]] ||
                    die 'Shadowsocks 2022 模板仅支持原生 TCP'
                if [[ -z $host ]] && ip_is_loopback "$listen"; then host=$listen; fi
                node_generate_credential "$protocol" "$WORK/ss-server-key" "$ss_method"
                ss_key_arg=(--rawfile ss_server_key "$WORK/ss-server-key")
                ;;
            socks|http)
                if [[ $mode != exit && ! ${options[--allow-cleartext]+set} ]] && ! ip_is_loopback "$listen"; then
                    die '明文代理仅默认允许回环；私网或加密隧道地址需 --allow-cleartext'
                fi
                ;;
            *)
                if [[ $transport == xhttp && ($protocol != vless || $vision == true) ]]; then
                    die 'XHTTP 模板仅支持无 Vision 的 VLESS'
                fi
                if [[ $vision == true && ($protocol != vless || $transport != raw) ]]; then
                    die 'Vision 模板仅允许 VLESS RAW'
                fi
                if [[ $security == tls ]]; then
                    [[ -n $cert && -n $domain ]] || die 'TLS 节点需要 --cert 证书名及 --domain'
                    require_tag "$cert"
                fi
                ;;
        esac
        node_generate_credential "$protocol" "$WORK/credential" "$ss_method"
        node_jq '
            def tls_stream:
              {network: $transport, security: "tls", tlsSettings: {
                certificates: [{certificateFile: ($cert + "/fullchain.pem"),
                                keyFile: ($cert + "/privkey.pem")}]
              }};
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
                  elif $transport == "ws" then .streamSettings.wsSettings = {path: $path}
                  elif $transport == "grpc" then
                    .streamSettings.grpcSettings = {serviceName: $service_name}
                    | .streamSettings.tlsSettings.alpn = ["h2"]
                  else . end
              end
        ' -n --arg listen "$listen" --arg port "$port" --arg protocol "$protocol" \
            --arg member "$user" --rawfile credential "$WORK/credential" --argjson vision "$vision" --argjson socks_tls "$socks_tls" \
            --arg transport "$transport" --arg cert "$CONF_DIR/certs/$cert" --arg path "$path" \
            --arg service_name "$service_name" --arg ss_method "$ss_method" "${ss_key_arg[@]}" \
            "${reality_arg[@]}" > "$WORK/node.json" || return 1
    fi

    change_state node_mutate '
        .config.inbounds += [($inbound[0] | .tag = $tag)]
        | if $host != "" then .advertise[$tag] = $host else . end
        | if $disabled then .disabled_nodes += [$tag] else . end
        | if $mode == "relay" then
            .config.outbounds += [($upstream[0] | .tag = "upstream")]
            | .config.routing.rules += [{type: "field", inboundTag: [$tag], outboundTag: "upstream"}]
          elif $mode == "exit" and $inbound[0].protocol == "wireguard" then
            .config.routing.rules += [{type: "field", inboundTag: [$tag], outboundTag: "direct"}]
          elif $mode == "exit" then
            .config.routing.rules += [
              {type: "field", inboundTag: [$tag], sourceIP: [$source], outboundTag: "direct"},
              {type: "field", inboundTag: [$tag], outboundTag: "block"}
            ]
          else . end
    ' --arg tag "$node_tag" --slurpfile inbound "$WORK/node.json" --arg host "$host" --argjson disabled "$disabled" \
        --arg mode "$mode" --arg source "$source" "${upstream_arg[@]}"
}

node_edit() {
    local -a operands=()
    local -A options=()
    local input host
    parse_options '--json --host' '' "$@"
    [[ ${#operands[@]} == 1 ]] || die '用法：edit TAG --json FILE 或 --host HOST'
    require_tag "${operands[0]}"
    input=${options[--json]-}
    host=${options[--host]-}
    [[ -n $input || -n $host ]] || die '需要 --json 或 --host'
    if [[ -n $input ]]; then
        load_private_json "$input" > "$WORK/node.json"
    else
        printf '%s\n' null > "$WORK/node.json"
    fi
    change_state node_mutate '
        (.config.inbounds | tag_index($tag)) as $index
        | if $inbound[0] != null then
            .config.inbounds[$index] = ($inbound[0] | .tag = $tag) | del(.disabled_users[$tag])
          else . end
        | if $host != "" then .advertise[$tag] = $host else . end
    ' --arg tag "${operands[0]}" --slurpfile inbound "$WORK/node.json" --arg host "$host"
}

node_toggle_or_delete() {
    local operation=$1
    shift
    [[ $# == 1 ]] || die "用法：$operation TAG"
    require_tag "$1"
    change_state node_mutate '
        (.config.inbounds | tag_index($tag)) as $index
        | if $operation == "delete" then
            del(.config.inbounds[$index], .disabled_users[$tag], .advertise[$tag])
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

node_url() {
    local operation=$1
    shift
    [[ $# == 2 ]] || die "用法：$operation TAG USER"
    require_tag "$1"
    local -a reality_arg=(--arg reality_public '')
    if node_jq 'any(.config.inbounds[]; .tag == $tag and .protocol == "vless" and .streamSettings.security == "reality")' \
           --arg tag "$1" "$STATE" >/dev/null; then
        reality_client_key "$1" > "$WORK/reality-public" || die '无法导出 REALITY 客户端密钥'
        reality_arg=(--rawfile reality_public "$WORK/reality-public")
    fi
    if [[ $operation == qr ]]; then
        need qrencode
        node_jq 'advertised_uri($tag; $member; $reality_public)' -rj --arg tag "$1" --arg member "$2" "${reality_arg[@]}" "$STATE" |
            qrencode -t ANSIUTF8
    else
        node_jq 'advertised_uri($tag; $member; $reality_public)' -r --arg tag "$1" --arg member "$2" "${reality_arg[@]}" "$STATE"
    fi
}

node_user() {
    local operation=${1-} node_tag protocol member method=
    (($# >= 2)) || die '用法：user add|list|delete|enable|disable TAG [USER]'
    shift
    node_tag=$1
    require_tag "$node_tag"
    if [[ $operation == list ]]; then
        [[ $# == 1 ]] || die '用法：user list TAG'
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
            protocol=$(node_jq 'node($tag) | .protocol' -r --arg tag "$node_tag" "$STATE")
            if [[ $protocol == shadowsocks ]]; then
                method=$(node_jq '
                    node($tag) | . as $node | user_field as $field
                    | if any(.settings[$field][]; .address != null) then
                        error("Shadowsocks 中继配置仅支持 JSON 编辑")
                      else .settings.method // "" end
                ' -r --arg tag "$node_tag" "$STATE")
            fi
            node_generate_credential "$protocol" "$WORK/credential" "$method"
            ;;
        delete|enable|disable) : > "$WORK/credential" ;;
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
            | ($node.protocol == "vless" and any($users[]; .flow == "xtls-rprx-vision")) as $vision
            | .config.inbounds[$index].settings[$field] += [
                member_portion($node.protocol; $member; ($credential | rtrimstr("\n")); $vision)]
          elif $user_index == null then error("用户不存在")
          elif $operation == "delete" then
            del(.config.inbounds[$index].settings[$field][$user_index])
            | .disabled_users[$tag] -= [$member]
          elif $operation == "enable" then .disabled_users[$tag] -= [$member]
          elif (.disabled_users[$tag] | index($member)) == null then .disabled_users[$tag] += [$member]
          else . end
    ' --arg tag "$node_tag" --arg member "$member" --arg operation "$operation" \
        --rawfile credential "$WORK/credential"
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
            parse_options '--json --type' '' "$@"
            [[ ${#operands[@]} == 1 ]] || die "用法：outbound $operation TAG --json FILE 或 --type direct|block"
            require_tag "${operands[0]}"
            input=${options[--json]-}
            template=${options[--type]-}
            [[ (-n $input && -z $template) || (-z $input && -n $template) ]] ||
                die '必须且只能指定 --json 或 --type'
            case $template in
                '') load_private_json "$input" > "$WORK/outbound.json" ;;
                direct) printf '%s\n' '{"protocol":"freedom"}' > "$WORK/outbound.json" ;;
                block) printf '%s\n' '{"protocol":"blackhole"}' > "$WORK/outbound.json" ;;
                *) die '出站模板必须为 direct 或 block' ;;
            esac
            change_state node_mutate '
                ($outbound[0] | .tag = $tag) as $item
                | if $operation == "add" then .config.outbounds += [$item]
                  else .config.outbounds |= (tag_index($tag) as $index | .[$index] = $item) end
            ' --arg tag "${operands[0]}" --arg operation "$operation" --slurpfile outbound "$WORK/outbound.json"
            ;;
        delete|default)
            [[ $# == 1 ]] || die "用法：outbound $operation TAG"
            require_tag "$1"
            change_state node_mutate '
                .config.outbounds |= (tag_index($tag) as $index | .[$index] as $item
                    | del(.[$index]) | if $operation == "default" then [$item] + . else . end)
            ' --arg tag "$1" --arg operation "$operation"
            ;;
        remove-upstream)
            [[ $# == 0 ]] || die '用法：outbound remove-upstream'
            change_state node_mutate '
                (.config.outbounds | tag_index("upstream")) as $index
                | if $index == 0 then error("请先将默认出站切换为其他出站") else . end
                | del(.config.outbounds[$index])
                | if any(.config.outbounds[];
                    .proxySettings.tag == "upstream" or .streamSettings.sockopt.dialerProxy == "upstream")
                  then error("请先移除代理链对 upstream 的引用") else . end
                | if any(.config.routing.balancers[]?;
                    .fallbackTag == "upstream" or any(.selector[]?; . as $prefix | "upstream" | startswith($prefix)))
                  then error("请先移除负载均衡对 upstream 的引用") else . end
                | if (.config.routing.script // "") != ""
                  then error("当前由自定义路由脚本选择出站，请先在脚本中调整上游路由") else . end
                | if any(.config.routing.rules[]?; .outboundTag == "upstream") and
                    (any(.config.outbounds[]; .tag == "block" and .protocol == "blackhole") | not)
                  then error("请先配置 blackhole 类型的 block 出站") else . end
                | (.config.routing.rules[]? | select(.outboundTag == "upstream") | .outboundTag) = "block"
            '
            ;;
        *) die '无效出站操作' ;;
    esac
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
    change_state node_mutate '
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
                .disabled_nodes as $disabled | .config.inbounds
                | map(.tag as $tag | {tag, protocol, listen, port,
                    enabled: (($disabled | index($tag)) == null)})
            ' "$STATE"
            ;;
        info) node_info "$@" ;;
        edit) node_edit "$@" ;;
        delete|enable|disable) node_toggle_or_delete "$action" "$@" ;;
        url|qr) node_url "$action" "$@" ;;
        user) node_user "$@" ;;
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
  角色初始化   init
  节点与用户   add list info edit delete enable disable user url qr
  配置与网络   outbound route dns config cert firewall wireguard
  服务与日志   start stop restart status test log
  备份与恢复   backup backups restore rollback
  诊断与工具   doctor version port uuid key core
  帮助与菜单   help menu

在终端运行 bash xrayctl.sh 或 bash xrayctl.sh menu 可进入交互菜单。
在 help 后加上命令名可查看用法，例如 bash xrayctl.sh help add。
HELP
            ;;
        install) printf '用法：bash xrayctl.sh install --version TAG [--archive ZIP] [--sha256 HEX]\n' ;;
        update) printf '用法：bash xrayctl.sh update {core|geo} --version TAG [--archive ZIP] [--sha256 HEX]\n' ;;
        uninstall) printf '用法：bash xrayctl.sh uninstall --yes\n' ;;
        init)
            cat <<'HELP'
用法：bash xrayctl.sh init standalone TAG [add 选项]
用法：bash xrayctl.sh init relay TAG {--upstream FILE|--exit-link FILE|--wireguard-link FILE} [add 选项]
用法：bash xrayctl.sh init exit TAG --listen IP --source IP/CIDR [--cert NAME --domain DOMAIN] [--port PORT] [--user USER]
用法：bash xrayctl.sh init exit TAG --socks-tls --listen IP --source IP/CIDR --cert NAME --domain DOMAIN [--port PORT] [--user USER]
用法：bash xrayctl.sh init exit TAG --wireguard [--wireguard-peer-key KEY] [--listen IP] [--port PORT]

安装内核后，在初始配置上任选一种模板。
standalone 创建入站，沿用默认直连出站。add 选项见 help add。
relay 创建入站和上游出站，只将该入站的流量发往上游。
      --upstream 接受权限不宽于 600 的原生出站 JSON，普通 SOCKS 上游须经加密隧道。
      --exit-link 读取权限不宽于 600 的落地机链接文件，可用 SOCKS5 + TLS、Trojan + TLS、私网 SOCKS5 或 WireGuard 链接。
      --wireguard-link 读取落地机配对链接文件，使用本机 wireguard key 生成的密钥。
exit 提供证书名和域名时创建 Trojan TLS，默认 TCP 443。
     --socks-tls 使用 Xray 加密 SOCKS5 的 TCP 连接，默认 TCP 443，需要域名及线路机信任的匹配证书。
     普通 SOCKS5 模板默认 TCP 1080。账号密码和流量由已有 VPN 或加密隧道保护。
     可先用 wireguard system 配对系统 VPN，再用隧道 IP 配置 --listen 和 --source。
     上述 TCP 模板使用 --source 限制来源。可用 firewall apply 同时限制主机 TCP 连接。
     --wireguard 创建原生 WireGuard 入站，默认 0.0.0.0、UDP 51820。可以同时指定首个对端的公钥，
     或部署后通过 wireguard peer add 添加。单独传入 --wireguard-peer-key 也会选择 WireGuard 模板。
HELP
            ;;
        wireguard)
            cat <<'HELP'
用法：bash xrayctl.sh wireguard key
用法：bash xrayctl.sh wireguard list
用法：bash xrayctl.sh wireguard peer list TAG
用法：bash xrayctl.sh wireguard peer add TAG PEER_KEY
用法：bash xrayctl.sh wireguard peer remove TAG PEER_KEY --yes
用法：bash xrayctl.sh wireguard {link|profile} TAG HOST [PEER_KEY]
用法：bash xrayctl.sh wireguard system key
用法：bash xrayctl.sh wireguard system listen PEER_KEY HOST [UDP_PORT]
用法：bash xrayctl.sh wireguard system connect LINK
用法：bash xrayctl.sh wireguard system status

key 在本机生成或查看 xrayctl 线路机公钥，可在安装 Xray 前运行。其他 WireGuard 客户端使用各自应用生成的公钥。
list 查看 WireGuard 入站和出站。peer 管理落地节点的对端，添加时分配独立的 IPv4 和 IPv6 隧道地址。
HOST 为对端可访问的落地机 IPv4、IPv6 或域名。同一节点有多个对端时，导出须指定对端公钥。
link 导出的配对链接供 xrayctl 线路机使用。profile 导出标准 WireGuard 配置模板，私钥在对应客户端本机填写。
system 由 Linux 创建可供 SOCKS5 监听的 WireGuard 接口，可在安装 Xray 前使用。线路机运行 key，
落地机运行 listen 并提供线路机公钥与可访问的地址，线路机用 connect 导入生成的 wireguard-system:// 链接。
HELP
            ;;
        add)
            cat <<'HELP'
用法：bash xrayctl.sh add TAG --json FILE [--host HOST] [--disabled]
用法：bash xrayctl.sh add TAG --protocol PROTOCOL [--port PORT] [--listen IP] [--user NAME] [--disabled]

VLESS、Trojan、VMess TLS 需要 --cert NAME --domain DOMAIN。
传输层用 --transport {raw|ws|grpc}，VLESS 另支持 xhttp。
WS 和 XHTTP 可用 --path PATH，gRPC 可用 --service-name NAME（默认节点名）。
--vision 适用于 VLESS RAW。REALITY 使用 --security reality --target TLS_DOMAIN[:PORT] --host HOST，自动启用 Vision。
Shadowsocks 2022 使用 --protocol shadowsocks，自动生成服务器密钥和用户密钥。
SOCKS5、HTTP 默认监听回环，在可信网络使用其他地址时需 --allow-cleartext。
监听地址默认 127.0.0.1，端口默认 443。可用 --host HOST 设置连接链接中的服务器地址。
HELP
            ;;
        edit) printf '用法：bash xrayctl.sh edit TAG [--json FILE] [--host HOST]\n' ;;
        info) printf '用法：bash xrayctl.sh info TAG [--show-secret]\n' ;;
        delete|enable|disable) printf '用法：bash xrayctl.sh %s TAG\n' "$topic" ;;
        url|qr) printf '用法：bash xrayctl.sh %s TAG USER\n' "$topic" ;;
        user)
            printf '%s\n' '用法：bash xrayctl.sh user list TAG' \
                '用法：bash xrayctl.sh user {add|delete|enable|disable} TAG USER'
            ;;
        outbound)
            printf '%s\n' '用法：bash xrayctl.sh outbound {add|edit} TAG {--json FILE|--type direct|--type block}' \
                '用法：bash xrayctl.sh outbound {delete|default} TAG' '用法：bash xrayctl.sh outbound list [TAG]' \
                '用法：bash xrayctl.sh outbound remove-upstream' '删除线路机的落地出站 upstream，并阻断原本发往该出站的流量。'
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
                'renew 检查 Certbot 续期并同步自动管理的证书。sync 直接应用 Certbot 已续期的证书。' \
                'track 按域名导入并接管一键部署签发的 Certbot 证书。'
            ;;
        firewall)
            printf '%s\n' '用法：bash xrayctl.sh firewall {show|remove --yes}' \
                '用法：bash xrayctl.sh firewall apply PORT --allow CIDR [--allow CIDR]'
            ;;
        log) printf '用法：bash xrayctl.sh log [--lines N] [--follow]\n' ;;
        restore) printf '用法：bash xrayctl.sh restore BACKUP_ID\n' ;;
        core) printf '用法：bash xrayctl.sh core {version|help|uuid|x25519|vlessenc} [参数]\n' ;;
        key) printf '用法：bash xrayctl.sh key {x25519|password|shortid}\n' ;;
        port) printf '用法：bash xrayctl.sh port PORT\n' ;;
        help) printf '用法：bash xrayctl.sh help [命令]\n' ;;
        menu|version|doctor|list|start|stop|restart|status|test|backup|backups|rollback|uuid)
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
    local label_text=$1 output_color= reset_color=
    shift
    if terminal_color_enabled 2; then
        output_color=${menu_accent:-}
        reset_color=${menu_reset:-}
    fi
    read -r -p "${output_color}${label_text}${reset_color} " "$@"
}

menu_confirm() {
    local menu_accent=${menu_warn:-}
    menu_read "$@"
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
                    menu_read "启用 Vision？[默认 $default_vision]：" answer || return 1
                    [[ ${answer:-$default_vision} != yes ]] || transport_options+=(--vision)
                fi
                return 0
                ;;
            2|4)
                if [[ $transport != 4 || $protocol == vless ]]; then
                    menu_read '传输路径 [/]：' path || return 1
                    if [[ $transport == 2 ]]; then transport=ws; else transport=xhttp; fi
                    transport_options+=(--transport "$transport" --path "${path:-/}")
                    return 0
                fi
                ;;
            3)
                menu_read 'gRPC 服务名 [节点名]：' service_name || return 1
                if [[ -n $service_name ]] && ! (require_tag "$service_name"); then
                    transport=
                    continue
                fi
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
    local protocol=$1 security=${2:-tls} preset=${3:-} name port address cert domain host answer target result
    local -a args transport_args=()
    menu_screen '节点设置'
    menu_read '节点名：' name || return 1
    menu_read '端口 [443]：' port || return 1
    menu_read '监听地址 [127.0.0.1]：' address || return 1
    address=${address:-127.0.0.1}
    args=(add "$name" --protocol "$protocol" --port "${port:-443}" --listen "$address")
    case "$protocol/$security" in
        vless/reality)
            menu_read 'REALITY 目标 TLS 域名（可附端口）：' target || return 1
            menu_read '客户端连接的服务器域名或 IP：' host || return 1
            args+=(--security reality --target "$target" --host "$host")
            ;;
        shadowsocks/*)
            menu_read '用于生成链接的服务器域名或 IP（可留空）：' host || return 1
            [[ -z $host ]] || args+=(--host "$host")
            ;;
        socks/*|http/*)
            if ! ip_is_loopback "$address"; then
                menu_confirm '只在可信网络中使用明文代理？[yes/N]：' answer || return 1
                [[ $answer != yes ]] || args+=(--allow-cleartext)
            fi
            menu_read '用于生成链接的地址（可留空）：' host || return 1
            [[ -z $host ]] || args+=(--host "$host")
            ;;
        *)
            menu_tls_transport "$protocol" no transport_args "$preset" || {
                result=$?
                [[ $result == 2 ]]
                return
            }
            menu_read '已导入的证书名：' cert || return 1
            menu_read '域名：' domain || return 1
            args+=("${transport_args[@]}" --cert "$cert" --domain "$domain")
            ;;
    esac
    menu_confirm '确认创建？[yes/N]：' answer || return 1
    if [[ $answer == yes ]]; then
        menu_execute '创建节点' "${args[@]}"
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
        落地机) classifier=台 ;;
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

menu_show_result() {
    local title=$1 status=$2 action=$3 term_rows term_cols available offset index used width height choice page=0 line
    local -a lines=() starts=(0)
    if [[ $action == qr ]]; then
        mapfile -t lines < "$menu_output"
    else
        mapfile -t lines < <(sed -E $'s/\x1b\\[[0-?]*[ -/]*[@-~]//g' "$menu_output" |
            LC_ALL=C tr -d '\000-\010\013-\037\177')
    fi
    rm -f -- "$menu_output"
    while :; do
        read -r term_rows term_cols < <(stty size 2>/dev/null) || true
        if [[ ! $term_rows =~ ^[1-9][0-9]*$ ]]; then term_rows=24; fi
        if [[ ! $term_cols =~ ^[1-9][0-9]*$ ]]; then term_cols=80; fi
        available=$((term_rows > 8 ? term_rows - 7 : 1))
        menu_screen "$title"
        if (( status )); then
            printf '%s执行失败（退出码 %d）%s\n\n' "$menu_bad" "$status" "$menu_reset"
        elif (( ${#lines[@]} == 0 )); then
            printf '%s操作完成%s\n\n' "$menu_ok" "$menu_reset"
        fi
        offset=${starts[page]}
        used=0
        for (( index=offset; index<${#lines[@]}; index++ )); do
            line=${lines[index]}
            if [[ $action == qr ]]; then
                width=$(printf '%s\n' "$line" | sed -E $'s/\x1b\\[[0-9;]*m//g' | wc -L)
            else
                width=$(printf '%s\n' "$line" | wc -L)
            fi
            height=$((width > 0 ? (width + term_cols - 1) / term_cols : 1))
            if (( used > 0 && used + height > available )); then break; fi
            printf '%s\n' "$line"
            used=$((used + height))
        done
        printf '\n  [0] 返回'
        if (( page > 0 )); then printf '  [p] 上一页'; fi
        if (( index < ${#lines[@]} )); then printf '  [n] 下一页'; fi
        printf '\n'
        menu_read 'xrayctl>' choice || return 1
        case "$choice" in
            ''|0|00|０|q|exit|quit) return 0 ;;
            n) if (( index < ${#lines[@]} )); then page=$((page + 1)); starts[page]=$index; fi ;;
            p) if (( page )); then page=$((page - 1)); fi ;;
        esac
    done
}

menu_execute() {
    local title=$1 action status=0 arg term_rows term_cols plain_output list_subject= next_step=
    shift
    action=$(command_name "$1")
    case "$action/${2-}/${3-}/$#" in
        menu///1) return 0 ;;
        list///1) list_subject=节点 ;;
        user/list/*/3) if (require_tag "$3") 2>/dev/null; then list_subject=用户; fi ;;
        outbound/list/upstream/3) list_subject=落地机 ;;
        outbound/list//2) list_subject=出站 ;;
        route/list//2) list_subject=路由规则 ;;
        cert/list//2) list_subject=证书 ;;
        backups///1) list_subject=备份 ;;
        wireguard/list//2) list_subject='WireGuard 节点与出站' ;;
        wireguard/key//2) next_step='复制上面的公钥。首次部署时在落地机选 9 → 3 → 3，向现有节点添加时选 1 → 3。' ;;
        wireguard/peer/add/5) next_step='为这个对端选择 1 → 5 导出 xrayctl 配对链接，或选 1 → 6 导出标准 WireGuard 配置模板。' ;;
        wireguard/link/*/4|wireguard/link/*/5) next_step='复制上面的 wireguard:// 配对链接，在线路机选 9 → 2，选好入站协议后粘贴。' ;;
        wireguard/profile/*/4|wireguard/profile/*/5) next_step='在对应设备的 WireGuard 客户端填入这些参数，PrivateKey 使用该设备自己的私钥。' ;;
        wireguard/system/key/3) next_step='复制上面的系统 WireGuard 公钥，在落地机选 1 → 8 → 2。' ;;
        wireguard/system/listen/5|wireguard/system/listen/6) next_step='在线路机从 1 → 8 → 3 粘贴系统配对链接。两端通过隧道互通后，在落地机选 9 → 3 → 2 → 2。' ;;
        wireguard/system/connect/4) next_step='确认隧道 IP 能互通后，在落地机选 9 → 3 → 2 → 2。' ;;
    esac
    if [[ -n $list_subject ]]; then
        title="列出$list_subject"
        if [[ $(management_state) == fresh ]]; then
            menu_empty_list "$list_subject" fresh
            return
        fi
    fi
    if [[ -z ${menu_output:-} ]]; then
        if [[ -n $list_subject ]]; then
            if plain_output=$("$BASH" "$SCRIPT_PATH" "$@"); then
                if [[ -z $plain_output || $plain_output == '[]' ]]; then
                    menu_empty_list "$list_subject" managed
                else
                    printf '%s\n' "$plain_output"
                fi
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
    NO_COLOR=1 SYSTEMD_COLORS=0 "$BASH" "$SCRIPT_PATH" "$@" </dev/null > "$menu_output" 2>&1 || status=$?
    if (( status == 0 )) && [[ -n $next_step ]]; then
        printf '\n%s\n' "$next_step" >> "$menu_output"
    fi
    if [[ -n $list_subject && $status == 0 ]]; then
        plain_output=$(<"$menu_output")
        if [[ -z $plain_output || $plain_output == '[]' ]]; then
            rm -f -- "$menu_output"
            menu_empty_list "$list_subject" managed
            return
        fi
    fi
    menu_show_result "$title" "$status" "$action"
}

menu_run_input() {
    local heading=$1 input=$2
    shift 2
    local -a menu_args
    if ! menu_arguments "$input"; then
        print_error '输入中的引号或转义符不完整。'
        if [[ -n ${menu_output:-} ]]; then menu_read '按 Enter 返回菜单：' input || return 1; fi
    elif (( $# + ${#menu_args[@]} )); then
        menu_execute "$heading" "$@" "${menu_args[@]}"
    fi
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
    local title=$1 back=$2 input choice digit index action label prompt confirm arguments answer nodes notice= guide=
    local parent_path=${menu_path:-}
    local menu_path=${parent_path:+$parent_path / }$title
    shift 2
    if [[ ${1:-} == --guide ]]; then
        guide=$2
        shift 2
    fi
    local -a items=("$@") command_args
    local -a fullwidth=(０ １ ２ ３ ４ ５ ６ ７ ８ ９)
    while :; do
        menu_show_page "$title" "$back" "$parent_path" "$guide" "${items[@]}"
        if [[ -n $notice ]]; then print_error "$notice"; notice=; fi
        menu_read 'xrayctl>' input || return 1
        choice=$input
        for digit in "${!fullwidth[@]}"; do
            choice=${choice//"${fullwidth[digit]}"/$digit}
        done
        case "$choice" in
            0|00|exit|quit) return 0 ;;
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
                    "${command_args[@]}" || return 1
                    continue
                fi
                if [[ $action == 'user list' ]]; then
                    case $(management_state) in
                        fresh) menu_empty_list 用户 fresh || return 1; continue ;;
                        managed)
                            if nodes=$("$BASH" "$SCRIPT_PATH" list 2>/dev/null) && [[ $nodes == '[]' ]]; then
                                menu_empty_list 用户 managed || return 1
                                continue
                            fi
                            ;;
                    esac
                fi
                arguments=
                if [[ -n $prompt || $confirm == yes ]]; then menu_screen "$label"; fi
                if [[ -n $prompt ]]; then
                    IFS= menu_read "$prompt（留空取消）：" arguments || return 1
                    [[ $arguments =~ [^[:space:]] ]] || continue
                fi
                if [[ $confirm == yes ]]; then
                    menu_confirm "确认执行「$label」？[yes/N]：" answer || return 1
                    [[ $answer == yes ]] || continue
                fi
                menu_run_input "$label" "$arguments" "${command_args[@]}" || return 1
                ;;
            [0-9]*) notice='请选择菜单中的数字。' ;;
            *) menu_run_input '命令结果' "$input" || return 1 ;;
        esac
    done
}

menu_diagnostics() {
    menu_page '基础与诊断' '返回' \
        '查看版本|version' \
        '运行诊断|doctor'
}

menu_nodes() {
    menu_page '节点' '返回' \
        '列出节点|list' \
        '导入节点 JSON|add|节点名 --json FILE' \
        '查看节点|info|节点名' \
        '编辑节点|edit|节点名与选项（--host HOST 或 --json FILE）' \
        '启用节点|enable|节点名' \
        '禁用节点|disable|节点名' \
        '删除节点|delete|节点名|yes' \
        '生成连接链接|url|节点名 用户名' \
        '生成二维码|qr|节点名 用户名'
}

menu_users() {
    menu_page '用户' '返回' \
        '列出用户|user list|节点名' \
        '添加用户|user add|节点名 用户名' \
        '启用用户|user enable|节点名 用户名' \
        '禁用用户|user disable|节点名 用户名' \
        '删除用户|user delete|节点名 用户名|yes'
}

menu_outbounds() {
    menu_page '出站与落地机' '返回' \
        '列出落地机|outbound list upstream' \
        '更换落地机|outbound edit upstream --json|落地出站 JSON 文件路径' \
        '删除落地机并阻断相关流量|outbound remove-upstream||yes' \
        '部署本机为落地机|menu_deploy_protocol exit' \
        '列出出站|outbound list' \
        '添加出站|outbound add|出站名与选项（--type direct、--type block 或 --json FILE）' \
        '编辑出站|outbound edit|出站名与选项（--type direct、--type block 或 --json FILE）' \
        '删除出站|outbound delete|出站名|yes' \
        '设置默认出站|outbound default|出站名'
}

menu_routes() {
    menu_page '路由' '返回' \
        '列出路由规则|route list' \
        '添加路由规则|route add --json|JSON 文件路径' \
        '编辑路由规则|route edit|规则序号 --json FILE' \
        '删除路由规则|route delete|规则序号|yes' \
        '调整路由顺序|route move|规则序号 目标序号'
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
    menu_page '证书' '返回' \
        '列出证书|cert list' \
        '导入证书|cert import|证书名 --chain FILE --key FILE' \
        '签发证书|cert issue|域名 --email EMAIL' \
        '检查 Certbot 续期并应用|cert renew' \
        '模拟 Certbot 续期|cert renew --dry-run' \
        '应用已续期的 Certbot 证书|cert sync' \
        '接管一键部署签发的证书|cert track|TLS 域名'
}

menu_firewall() {
    menu_page '防火墙' '返回' \
        '查看防火墙规则|firewall show' \
        '应用防火墙规则|firewall apply|端口 --allow CIDR（可重复指定 --allow）|yes' \
        '移除防火墙规则|firewall remove --yes||yes'
}

menu_network() {
    menu_page '配置与网络' '返回' \
        '路由|menu_routes' \
        'DNS|menu_dns' \
        '配置|menu_config' \
        '证书|menu_certs' \
        '防火墙|menu_firewall'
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

menu_maintenance() {
    local version_prompt='固定版本号（例如 vX.Y.Z，离线可追加 --archive ZIP --sha256 HEX）'
    menu_page '内核安装、更新与备份' '返回' \
        "安装 Xray 内核|install --version|$version_prompt" \
        "更新 Xray 内核|update core --version|$version_prompt" \
        "更新 Geo 数据|update geo --version|$version_prompt" \
        '创建配置备份|backup' \
        '列出备份|backups' \
        '从指定备份恢复|restore|备份编号|yes' \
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
        '基础与诊断|menu_diagnostics'
}

deployment_domain_valid() {
    local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
    [[ ${#1} -le 253 && $1 =~ ^$label(\.$label)+$ ]] && ! ipv4_valid "$1"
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
           streamSettings: {network: "raw", security: "tls", tlsSettings: {serverName: $address}}}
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
    local chain=$1 domain=$2
    [[ -f $chain ]] && openssl x509 -in "$chain" -noout -checkend 0 >/dev/null &&
        openssl x509 -in "$chain" -noout -checkhost "$domain" >/dev/null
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
            "$BASH" "$SCRIPT_PATH" cert issue "$domain" --email "$email" --name "$lineage" || return 1
            cert_name=$("$BASH" "$SCRIPT_PATH" cert track "$domain") || return 1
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

menu_deploy_role() (
    local role=$1 protocol=$2 security=${3:-tls} preset=${4:-} title default_name selection name port listen source= domain= version=
    local target host result
    local cert_mode=none cert_name= email= cert_chain= cert_key= answer packages install_needed=no exit_link
    local upstream_protocol= upstream_host= upstream_port= upstream_user= upstream_password=
    local wireguard_relay_key= wireguard_exit_key= wireguard_endpoint= wireguard_host= wireguard_slot=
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
        printf '%s\n\n' '线路机在主菜单 1 → 7 生成或查看公钥。可现在登记首个对端，也可部署后在落地机从 1 → 3 添加。'
    elif [[ $role == exit && $protocol == socks ]]; then
        printf '%s\n' '可先用主菜单 1 → 8 在两台主机配对系统 WireGuard，再填写该 VPN 的隧道 IP。其他已有加密 VPN 也可使用。'
    elif [[ $protocol == socks-tls ]]; then
        printf '%s\n' 'Xray 使用 TLS 加密这段 SOCKS5 连接。请准备落地机域名、证书和线路机允许的来源 IP。'
        printf '%s\n' '使用脚本的 WireGuard 配对时，在落地机选 9 → 3 → 3。已有 WireGuard 节点可用 1 → 5 导出配对链接。'
        printf '%s\n\n' '在线路机选 9 → 2 → 2 并粘贴 wireguard:// 链接。SOCKS5 入口在线路机，流量通过 WireGuard 到落地机。'
    fi
    deployment_preflight || return 1
    if [[ ! -e $STATE ]]; then
        install_needed=yes
        menu_read 'Xray 内核固定版本 [v26.11.9]：' version || return 1
        version=${version:-v26.11.9}
        [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]] || die '请输入固定版本标签'
    fi
    menu_read "节点名 [$default_name]：" name || return 1
    name=${name:-$default_name}
    require_tag "$name"

    if [[ $role == relay ]]; then
        printf '%s\n' '粘贴落地机生成的连接链接。支持 SOCKS5 + TLS、Trojan + TLS、私网 SOCKS5 和 WireGuard。'
        IFS= menu_read '落地机连接链接（输入不回显）：' -s exit_link || return 1
        printf '\n'
        if [[ $exit_link == wireguard://* ]]; then
            wireguard_parse_link "$exit_link" || die '无效的 WireGuard 配对链接'
            wireguard_require_relay_key "$wireguard_relay_key"
            upstream_protocol=wireguard
        else
            deployment_parse_link "$exit_link" || die '无效的落地机连接链接'
        fi
        unset upstream_password
    fi
    if [[ $role == exit && $protocol == wireguard ]]; then
        menu_read '首个对端的 WireGuard 公钥（可留空，稍后添加）：' wireguard_relay_key || return 1
        listen=::
        if [[ -n $wireguard_relay_key ]]; then
            wireguard_relay_key=$(wireguard_normalize_public_key "$wireguard_relay_key") || die '无效的对端 WireGuard 公钥'
            menu_read '对端可访问的落地机 IP 或域名（可留空，稍后导出）：' wireguard_host || return 1
            if [[ -n $wireguard_host ]]; then
                wireguard_host_valid "$wireguard_host" || die '请输入有效的落地机 IP 或域名'
            fi
        fi
    elif [[ $role == exit ]]; then
        if [[ $protocol == socks ]]; then
            if [[ -f $SYSTEM_WG_CONFIG ]] && systemctl is-active --quiet "$SYSTEM_WG_SERVICE" &&
               [[ -n $(ip -o -4 addr show dev "$SYSTEM_WG_INTERFACE" to 10.50.0.2/32 2>/dev/null) ]]; then
                socks_default=10.50.0.2
                socks_listen_prompt="本机系统 VPN 的隧道 IP [$socks_default]："
            fi
            menu_read "$socks_listen_prompt" listen || return 1
            listen=${listen:-$socks_default}
            [[ -n $listen ]] || return 0
            if [[ -n $socks_default && $listen == "$socks_default" ]]; then
                wg_sources=$(wg show "$SYSTEM_WG_INTERFACE" allowed-ips 2>/dev/null | awk '{print $2}') || wg_sources=
                if [[ $wg_sources == *$'\n'* ]]; then
                    printf '可选择一个已配对的线路机隧道地址：\n%s\n' "$wg_sources"
                    wg_sources=
                elif [[ $wg_sources =~ ^10\.50\.0\.[0-9]{1,3}/32$ ]]; then
                    socks_source_prompt="允许连接的线路机来源 IP 或 CIDR [$wg_sources]："
                else
                    wg_sources=
                fi
            fi
        fi
        menu_read "$socks_source_prompt" source || return 1
        source=${source:-$wg_sources}
        if [[ $protocol == trojan || $protocol == socks-tls ]]; then
            case "$source" in
                *:*) listen=:: ;;
                *) listen=0.0.0.0 ;;
            esac
        fi
        exit_allowed_source "$listen" "$source" "$protocol" >/dev/null || return 1
    else
        case "$protocol" in
            socks|http) listen=127.0.0.1 ;;
            *)
                menu_read '客户端入站监听地址 [0.0.0.0]：' listen || return 1
                listen=${listen:-0.0.0.0}
                require_ip "$listen"
                ;;
        esac
    fi

    if [[ $protocol == wireguard ]]; then
        menu_read 'WireGuard UDP 端口 [51820]：' port || return 1
        port=${port:-51820}
    elif [[ $protocol == vless && $security == reality ]]; then
        menu_read '监听端口 [443]：' port || return 1
        port=${port:-443}
        menu_read 'REALITY 目标 TLS 域名（可附端口）：' target || return 1
        reality_target_port "$target" >/dev/null || return 1
        menu_read '客户端连接的服务器域名或 IP：' host || return 1
        if ! deployment_domain_valid "$host"; then require_ip "$host"; fi
        node_args+=(--security reality --target "$target" --host "$host")
    elif [[ $protocol == shadowsocks ]]; then
        menu_read '监听端口 [443]：' port || return 1
        port=${port:-443}
        if ip_is_loopback "$listen"; then
            menu_read "客户端连接的服务器域名或 IP [$listen]：" host || return 1
            host=${host:-$listen}
        else
            menu_read '客户端连接的服务器域名或 IP：' host || return 1
        fi
        if ! deployment_domain_valid "$host"; then require_ip "$host"; fi
        node_args+=(--host "$host")
    elif [[ $protocol == socks || $protocol == http ]]; then
        local default_port=1080
        if [[ $protocol == http ]]; then default_port=8080; fi
        menu_read "监听端口 [$default_port]：" port || return 1
        port=${port:-$default_port}
        if [[ $role != exit ]]; then node_args+=(--host "$listen"); fi
    else
        if [[ $role != exit ]]; then
            menu_tls_transport "$protocol" yes transport_args "$preset" || {
                result=$?
                [[ $result == 2 ]]
                return
            }
            node_args+=("${transport_args[@]}")
        fi
        menu_read 'TLS 监听端口 [443]：' port || return 1
        port=${port:-443}
        menu_read 'TLS 域名：' domain || return 1
        deployment_domain_valid "$domain" || die '请输入完整的 TLS 域名'
        menu_screen 'TLS 证书'
        menu_item 1 '自动签发和续期'
        menu_item 2 '导入文件'
        menu_item 3 '使用已导入证书'
        printf '\n'
        menu_read '证书 [1]：' selection || return 1
        case "${selection:-1}" in
            1)
                cert_mode=issue
                printf '%s\n' '使用 Certbot 签发和续期 Let’s Encrypt 证书，续期后自动应用到 Xray。' \
                    '域名须解析到本机。签发和续期时，公网 TCP 80 须可达且可供 Certbot 使用。'
                menu_read 'Let’s Encrypt 联系邮箱：' email || return 1
                [[ $email =~ ^[A-Za-z0-9][^[:space:]@]*@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die '请输入有效邮箱'
                ;;
            2)
                cert_mode=import
                IFS= menu_read '完整证书链文件路径：' cert_chain || return 1
                IFS= menu_read '私钥文件路径：' cert_key || return 1
                [[ -f $cert_chain && -r $cert_chain && -f $cert_key && -r $cert_key ]] || die '请输入可读取的证书链和私钥文件'
                ;;
            3)
                cert_mode=reuse
                menu_read '已导入证书的名称：' cert_name || return 1
                require_tag "$cert_name"
                [[ -f $CONF_DIR/certs/$cert_name/fullchain.pem && -f $CONF_DIR/certs/$cert_name/privkey.pem ]] ||
                    die '找不到该名称的已导入证书'
                ;;
            *) die '请选择 1、2 或 3' ;;
        esac
    fi
    require_port "$port"
    if [[ $cert_mode == issue && $port =~ ^0*80$ ]]; then
        die '自动签发和续期需要预留 TCP 80，请为 TLS 节点选择其他端口'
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
        printf '请确保对端能访问本机 UDP %s。经互联网接入时检查防火墙、云安全组或路由器端口转发。\n' "$port"
    else
        printf '将创建节点 %s，监听 %s 的 TCP %s 端口。\n' "$name" "$listen" "$port"
        if [[ $role == exit && $protocol == socks ]]; then
            printf '认证方式为 SOCKS5 账号密码。请确保线路机经已有加密隧道访问该端口。\n'
        fi
    fi
    if [[ $upstream_protocol == wireguard ]]; then
        printf '上游将使用原生 WireGuard，落地地址为 %s（UDP）。\n' "$wireguard_endpoint"
    elif [[ $upstream_protocol == socks ]]; then
        printf '上游将使用认证 SOCKS5，经已有加密隧道访问 %s 的 TCP %s 端口。\n' "$upstream_host" "$upstream_port"
    elif [[ $upstream_protocol == socks-tls ]]; then
        printf '上游将使用 SOCKS5 + TLS，并验证 %s 的证书。落地端口为 TCP %s。\n' "$upstream_host" "$upstream_port"
    fi
    menu_confirm '开始部署？[yes/N]：' answer || return 1
    [[ $answer == yes ]] || return 0

    if [[ -n ${menu_output:-} ]]; then
        menu_screen '正在部署'
        printf '正在安装或配置 Xray，完成后将显示结果。\n'
        exec </dev/null > "$menu_output" 2>&1
    fi
    if (( ${#package_list[@]} )); then
        install_dependency_packages "${package_list[@]}" || return 1
    fi
    deployment_preflight || return 1
    if [[ ! -e $STATE ]]; then
        "$BASH" "$SCRIPT_PATH" install --version "$version" || return 1
    fi
    if [[ $cert_mode != none ]]; then
        deployment_prepare_certificate "$cert_mode" "$domain" "$email" "$cert_chain" "$cert_key" || return 1
    fi
    args=(init "$role" "$name" --port "$port" --listen "$listen")
    if [[ $role == exit && $protocol == wireguard ]]; then
        args+=(--wireguard)
        if [[ -n $wireguard_relay_key ]]; then args+=("--wireguard-peer-key=$wireguard_relay_key"); fi
    elif [[ $role == exit ]]; then
        args+=(--source "$source")
        if [[ $protocol == socks-tls ]]; then args+=(--socks-tls); fi
    else
        args+=(--protocol "$protocol" "${node_args[@]}")
    fi
    if [[ $cert_mode != none ]]; then args+=(--cert "$cert_name" --domain "$domain"); fi
    if [[ $role == relay ]]; then
        new_workdir
        printf '%s\n' "$exit_link" > "$WORK/exit-link" || return 1
        unset exit_link
        args+=(--exit-link "$WORK/exit-link")
    fi
    if ! service_active; then "$BASH" "$SCRIPT_PATH" start || return 1; fi
    "$BASH" "$SCRIPT_PATH" "${args[@]}" || return 1
    if [[ $protocol == wireguard ]]; then
        printf 'WireGuard 落地节点 %s 已部署。可在主菜单 1 → 3 添加其他对端。\n' "$name"
        if [[ -z $wireguard_relay_key ]]; then
            printf '请先登记对端公钥，再为对应设备导出连接配置。\n'
        else
            printf 'xrayctl 线路机使用 1 → 5 导出的配对链接，其他 WireGuard 客户端使用 1 → 6 导出的配置模板。\n'
            if [[ -n $wireguard_host ]]; then
                printf '在线路机选 9 → 2 并选择客户端入站协议，再粘贴下面的配对链接。若应用用本机 SOCKS5，选 9 → 2 → 2。\n'
                "$BASH" "$SCRIPT_PATH" wireguard link "$name" "$wireguard_host" "$wireguard_relay_key" ||
                    printf '可在落地机选择 1 → 5 重新导出配对链接。\n' >&2
            fi
        fi
        return
    fi
    if [[ $protocol == vmess ]]; then
        printf '%s部署完成。%s用 bash xrayctl.sh info %s --show-secret 查看 VMess 参数，再手动填入手机或电脑的客户端。\n' \
            "${menu_ok:-}" "${menu_reset:-}" "$name"
        return 0
    fi
    printf '%s部署完成。%s连接链接含认证凭据，请妥善保管。\n' "${menu_ok:-}" "${menu_reset:-}"
    if [[ $upstream_protocol == wireguard ]]; then
        printf '将下面的客户端连接链接导入手机或电脑。\n'
    fi
    "$BASH" "$SCRIPT_PATH" url "$name" default || printf '%s\n' '可在节点菜单中重新导出连接链接。' >&2
)

menu_deploy_wizard() {
    local status=0 choice
    menu_deploy_role "$@" || status=$?
    if [[ -n ${menu_output:-} ]]; then
        if [[ -f $menu_output ]]; then
            menu_show_result '部署结果' "$status" deploy || return 1
        elif (( status )); then
            menu_read '按 Enter 返回菜单：' choice || return 1
        fi
    fi
    return 0
}

menu_exit_socks() {
    menu_page 'SOCKS5 落地机 · 选择加密方式' '返回' \
        'SOCKS5 + TLS|menu_deploy_wizard exit socks-tls|||Xray 直接加密线路机到落地机的连接，需要域名和 TLS 证书。' \
        'SOCKS5（使用已有系统 VPN）|menu_deploy_wizard exit socks|||在已有的加密隧道 IP 上监听，可在主菜单 1 → 8 配对系统 WireGuard。'
}

menu_deploy_protocol() {
    local role=$1 title guide=
    case "$role" in
        standalone) title='独立节点 · 选择入站' ;;
        relay)
            title='线路机 · 选择客户端连接协议'
            guide=$'选应用连接线路机时使用的协议，下一步再粘贴落地机生成的连接链接。\n线路机到落地机的连接方式由该链接决定。'
            ;;
        exit)
            menu_page '落地机 · 选择链路' '返回' \
                'Trojan + TLS|menu_deploy_wizard exit trojan' \
                'SOCKS5（落地机监听）|menu_exit_socks|||可用 Xray 的 TLS 加密，或通过已有系统 VPN 连接。' \
                'WireGuard（由 Xray 建立隧道）|menu_deploy_wizard exit wireguard'
            return
            ;;
    esac
    menu_page "$title" '返回' --guide "$guide" \
        "VLESS + TLS|menu_deploy_wizard $role vless" \
        "本机 SOCKS5|menu_deploy_wizard $role socks" \
        "VLESS REALITY + Vision|menu_deploy_wizard $role vless reality" \
        "Shadowsocks 2022|menu_deploy_wizard $role shadowsocks" \
        "Trojan + TLS|menu_deploy_wizard $role trojan" \
        "VMess + TLS|menu_deploy_wizard $role vmess" \
        "本机 HTTP 代理|menu_deploy_wizard $role http" \
        "VLESS + XHTTP + TLS|menu_deploy_wizard $role vless tls xhttp"
}

menu_wireguard() {
    local guide=$'线路机用 7 取得公钥。落地机为每台线路机或设备登记各自的公钥。\n新增对端后，选 5 导出 xrayctl 配对链接，或选 6 导出标准 WireGuard 配置模板。'
    local export_prompt='节点名 落地地址 [对端公钥]（用空格分隔，多对端时须填公钥）'
    menu_page 'WireGuard 管理' '返回' --guide "$guide" \
        '列出 WireGuard 节点与出站|wireguard list' \
        '列出落地节点的对端|wireguard peer list|节点名' \
        '添加对端|wireguard peer add|节点名 对端公钥' \
        '移除对端|wireguard peer remove --yes|节点名 对端公钥|yes' \
        "导出 xrayctl 配对链接|wireguard link|$export_prompt" \
        "导出标准 WireGuard 配置模板|wireguard profile|$export_prompt" \
        '生成或查看线路机 WireGuard 公钥|wireguard key||yes' \
        '系统 WireGuard（供 SOCKS5 使用）|menu_system_wireguard'
}

menu_system_wireguard() {
    local guide=$'先在线路机取公钥，再在落地机填公钥并导出配对链接，最后回到线路机导入。\n确认两台主机通过隧道 IP 互通后，在落地机选 9 → 3 → 2 → 2 部署 SOCKS5。\n请在落地机的防火墙或云安全组放行所用 UDP 端口，默认 51820。'
    menu_page '系统 WireGuard（供 SOCKS5 使用）' '返回' --guide "$guide" \
        '在线路机生成或查看公钥|wireguard system key||yes' \
        '在落地机启动隧道并导出配对链接|wireguard system listen|线路机公钥 落地地址 [UDP 端口]（用空格分隔）|yes' \
        '在线路机导入配对链接|wireguard system connect|wireguard-system:// 配对链接|yes' \
        '查看系统 WireGuard 状态|wireguard system status'
}

menu_deploy() {
    local guide=$'选项 1–3 只适用于首次部署，或 Xray 已安装但仍处于初始配置的主机。\n已有配置时，选 4 添加节点。管理现有 WireGuard 对端请到主菜单 1。'
    menu_page '一键部署' '返回' --guide "$guide" \
        '独立节点|menu_deploy_protocol standalone' \
        '线路机|menu_deploy_protocol relay' \
        '落地机|menu_deploy_protocol exit' \
        '引导创建节点（已部署主机）|menu_add'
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
    local menu_columns=80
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
        '节点|menu_nodes' \
        '出站与落地机|menu_outbounds' \
        '用户|menu_users' \
        '配置与网络|menu_network' \
        '服务与日志|menu_service' \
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
                key/1)
                    require_root
                    need flock
                    new_workdir
                    lock_manager
                    wireguard_key
                    return
                    ;;
                list/1|peer/*|link/3|link/4|profile/3|profile/4) ;;
                *) show_help wireguard; usage_error '无效的 WireGuard 操作或参数' ;;
            esac
            ;;
        install|update|uninstall|init|backup|backups|restore|rollback|start|stop|restart|status|test|log|core|\
        list|add|info|edit|delete|disable|enable|url|qr|user|outbound|route|dns|config|cert|firewall) ;;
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
                wireguard)
                    case "$1" in
                        list) wireguard_list ;;
                        peer) wireguard_peer_command "${@:2}" ;;
                        link) wireguard_export_link "${@:2}" ;;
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

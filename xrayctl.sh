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
        command -v -- "$executable" >/dev/null || die "缺少命令 $executable，请先安装相应的 Debian 软件包"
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

certificate_command() {
    local operation=${1:-} name base=$CONF_DIR/certs directory chain= key= stage path email
    local public_key private_public_key cert_names domain
    local -a operands=() issue_args=()
    local -A options=()
    [[ -n $operation ]] || usage_error '用法：bash xrayctl.sh cert {list|import|issue|renew}'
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
            need openssl
            parse_options '--chain --key' '' "$@"
            (( ${#operands[@]} == 1 )) || usage_error '用法：bash xrayctl.sh cert import NAME --chain FILE --key FILE'
            name=${operands[0]}
            require_tag "$name"
            chain=${options[--chain]-}
            key=${options[--key]-}
            [[ -f $chain && -f $key ]] || die '请输入可读取的证书链和私钥文件'
            directory=$base/$name
            [[ ! -e $directory && ! -L $directory ]] ||
                die '证书名已存在；续期后导入新名称并修改节点 JSON'
            install -m 600 -- "$chain" "$WORK/chain.pem"
            install -m 600 -- "$key" "$WORK/key.pem"
            openssl x509 -in "$WORK/chain.pem" -noout -checkend 0 >/dev/null
            public_key=$(openssl x509 -in "$WORK/chain.pem" -noout -pubkey)
            private_public_key=$(openssl pkey -in "$WORK/key.pem" -passin pass: -pubout)
            [[ $public_key == "$private_public_key" ]] || die '证书和私钥不匹配'
            install -d -m 750 -o root -g xray -- "$base"
            stage=$(mktemp -d "$base/.xrayctl.XXXXXXXX")
            if ! chown root:xray -- "$stage" || ! chmod 750 -- "$stage" ||
               ! atomic_copy "$WORK/chain.pem" "$stage/fullchain.pem" 640 xray ||
               ! atomic_copy "$WORK/key.pem" "$stage/privkey.pem" 640 xray ||
               ! mv -T -- "$stage" "$directory"; then
                rm -rf -- "$stage"
                die '证书导入失败'
            fi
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
                directory=/etc/letsencrypt/live/$name
                path=/etc/letsencrypt/renewal/$name.conf
                if [[ -e $directory || -L $directory || -e $path || -L $path ]]; then
                    need openssl
                    cert_names=$(openssl x509 -in "$directory/cert.pem" -noout -ext subjectAltName) ||
                        die '已有同名 Certbot 证书但无法读取，请选择其他名称'
                    read -r cert_names <<< "${cert_names##*$'\n'}"
                    [[ ${cert_names,,} == "dns:${domain,,}" ]] ||
                        die '已有同名 Certbot 证书的域名不同，请选择其他名称'
                fi
                issue_args=(--config-dir /etc/letsencrypt --cert-name "$name" --keep-until-expiring)
            fi
            certbot certonly --standalone --non-interactive --agree-tos --email "$email" -d "$domain" "${issue_args[@]}"
            printf '%s\n' '使用 cert import 导入签发结果。'
            ;;
        renew)
            (( $# == 0 )) || { (( $# == 1 )) && [[ $1 == --dry-run ]]; } ||
                usage_error '用法：bash xrayctl.sh cert renew [--dry-run]'
            need certbot
            certbot renew "$@"
            printf '%s\n' '导入已续期的证书后可更新节点。'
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
        fresh) die '当前主机尚未部署 Xray。请在运行 systemd 的 Debian 13 主机上选择主菜单 9「一键部署」。' ;;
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
    grep -Eq '^ID=(debian|"debian")$' /etc/os-release && grep -Eq '^VERSION_ID=(13|"13")$' /etc/os-release ||
        die '本安装器仅支持 Debian 13'
    [[ -d /run/systemd/system ]] || die '需要运行中的 systemd'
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
    need systemctl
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
            die '部署向导仅适用于初始配置；请用节点、出站和路由命令管理已有配置'
        engine_json_equal "$CONFIG" <(render_state "$STATE") ||
            die '运行配置被外部修改或无效，拒绝覆盖'
    fi
)

deployment_packages() {
    local cert_mode=$1 install_needed=$2
    if ! command -v jq >/dev/null; then printf 'jq\n'; fi
    if ! command -v flock >/dev/null || ! command -v runuser >/dev/null; then printf 'util-linux\n'; fi
    if ! command -v openssl >/dev/null; then printf 'openssl\n'; fi
    if [[ $install_needed == yes ]]; then
        if ! command -v curl >/dev/null; then printf 'curl\n'; fi
        if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then printf 'ca-certificates\n'; fi
        if ! command -v unzip >/dev/null; then printf 'unzip\n'; fi
    fi
    if [[ $cert_mode == issue ]] && ! command -v certbot >/dev/null; then printf 'certbot\n'; fi
}

install_core() (
    local version=$1 archive=${2:-} digest=${3:-}
    local account uid shell group_gid created_conf= created_assets=
    local created_core= created_state= created_unit= installed=

    require_root
    need getent systemctl useradd
    require_install_system
    lock_manager
    [[ ! -e $STATE && ! -L $STATE ]] || die '已经安装；请使用 update'
    require_unused_install_paths
    verify_core_bundle "$version" "$WORK" "$archive" "$digest"

    if ! account=$(getent passwd xray); then
        useradd --system --user-group --no-create-home --shell /usr/sbin/nologin xray ||
            die '无法创建 xray 服务账户'
        account=$(getent passwd xray) || die '找不到 xray 服务账户'
    fi
    IFS=: read -r _ _ uid _ _ _ shell <<<"$account"
    [[ $uid =~ ^[1-9][0-9]*$ ]] || die '现有 xray 用户不是专用服务账户'
    case $shell in
        /usr/sbin/nologin|/sbin/nologin|/bin/false) ;;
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
      | if ["id","password","pass","privatekey","psk","shortids","shortid",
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
      (if $protocol == "socks" then "socks5" else "http" end) + "://" +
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
    private_key=$(openssl genpkey -algorithm X25519 -outform DER | tail -c 32 | base64 | tr '/+' '_-' | tr -d '=\n') ||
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
    local node_tag protocol port listen user transport vision cert domain path service_name host input disabled source=
    local value_options='--protocol --port --listen --user --transport --cert --domain --path --service-name --json --host'
    local switches='--vision --allow-cleartext --disabled'
    local security
    case "$mode" in
        relay) value_options+=' --upstream' ;;
        exit) value_options='--listen --port --user --source --cert --domain'; switches= ;;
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
    case "$security" in tls|reality) ;; *) die '安全层须为 tls 或 reality' ;; esac
    if [[ ${options[--target]+set} && $security != reality ]]; then die '--target 仅用于 REALITY'; fi
    case "$mode" in
        relay)
            [[ -n ${options[--upstream]-} ]] || usage_error '线路机初始化需要 --upstream FILE'
            load_private_json "${options[--upstream]}" > "$WORK/init-upstream.json"
            jq -e '.protocol | strings | select(length > 0 and . != "freedom" and . != "blackhole" and . != "dns" and . != "loopback")' \
                -- "$WORK/init-upstream.json" >/dev/null || die '上游文件须定义一个可转发流量的 Xray 出站'
            upstream_arg=(--slurpfile upstream "$WORK/init-upstream.json")
            ;;
        exit)
            [[ -n ${options[--listen]-} && -n ${options[--source]-} ]] ||
                usage_error '落地机初始化需要 --listen IP 和 --source IP/CIDR'
            if [[ ${options[--cert]+set} || ${options[--domain]+set} ]]; then
                [[ -n $cert && -n $domain ]] || usage_error 'TLS 落地机需要同时指定 --cert 和 --domain'
                [[ $domain =~ ^[A-Za-z0-9][A-Za-z0-9.-]+$ ]] || die '无效域名'
                protocol=trojan
            else
                protocol=socks
                port=${options[--port]-1080}
                host=$listen
            fi
            source=$(exit_allowed_source "$listen" "${options[--source]}" "$protocol") || return
            ;;
    esac
    case $protocol in vless|trojan|vmess|socks|http|shadowsocks) ;; *) die '协议需要通过 JSON 导入' ;; esac
    case $transport in raw|xhttp|ws|grpc) ;; *) die '不支持此传输方式' ;; esac
    require_port "$port"

    if [[ -n $input ]]; then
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
            member_portion($protocol; $member; ($credential | rtrimstr("\n")); $vision) as $user
            | {listen: $listen, port: ($port | tonumber), protocol: $protocol}
            | if $protocol == "socks" then
                .settings = {accounts: [$user], auth: "password", udp: false}
              elif $protocol == "http" then .settings = {accounts: [$user]}
              elif $protocol == "shadowsocks" then
                .settings = {method: $ss_method, password: ($ss_server_key | rtrimstr("\n")),
                             network: "tcp", clients: [$user]}
              else
                .settings = {clients: [$user]}
                | if $protocol == "vless" then .settings.decryption = "none" else . end
                | .streamSettings = if $reality != null then
                    {network: "raw", security: "reality", realitySettings: $reality[0]}
                  else
                    {network: $transport, security: "tls", tlsSettings: {
                      certificates: [{certificateFile: ($cert + "/fullchain.pem"),
                                      keyFile: ($cert + "/privkey.pem")}]
                    }}
                  end
                | if $transport == "xhttp" then .streamSettings.xhttpSettings = {path: $path, mode: "auto"}
                  elif $transport == "ws" then .streamSettings.wsSettings = {path: $path}
                  elif $transport == "grpc" then
                    .streamSettings.grpcSettings = {serviceName: $service_name}
                    | .streamSettings.tlsSettings.alpn = ["h2"]
                  else . end
              end
        ' -n --arg listen "$listen" --arg port "$port" --arg protocol "$protocol" \
            --arg member "$user" --rawfile credential "$WORK/credential" --argjson vision "$vision" \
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
    # Wrap the raw X25519 key in the RFC 8410 PKCS#8 header. Keep the private key on stdin.
    {
        printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'
        node_jq 'node($tag).streamSettings.realitySettings.privateKey
          | select(type == "string" and test("^[A-Za-z0-9_-]{43}\\z")) | . + "="' \
            -rj --arg tag "$tag" "$STATE" | tr '_-' '/+' | base64 -d
    } | openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64 | tr '/+' '_-' | tr -d '=\n'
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
            printf 'Xrayctl %s  Debian 13 Xray 管理工具\n项目来源  %s\n' "$VERSION" "$PROJECT_SOURCE_URL"
            cat <<'HELP'
用法：bash xrayctl.sh [命令 [参数]]

  内核部署     install update uninstall
  角色初始化   init
  节点与用户   add list info edit delete enable disable user url qr
  配置与网络   outbound route dns config cert firewall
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
用法：bash xrayctl.sh init relay TAG --upstream FILE [add 选项]
用法：bash xrayctl.sh init exit TAG --listen IP --source IP/CIDR [--cert NAME --domain DOMAIN] [--port PORT] [--user USER]

安装内核后，在初始配置上任选一种模板。
standalone 创建入站，沿用默认直连出站。add 选项见 help add。
relay 创建入站和上游出站，只将该入站的流量发往上游。
      FILE 为权限不宽于 600 的原生出站 JSON。普通 SOCKS 上游须经加密隧道。
exit 设定源地址限制。提供证书名和域名时创建 Trojan TLS，默认 TCP 443。
     不提供证书时，在加密隧道的私网地址创建认证 SOCKS5，默认 TCP 1080。
     可用 firewall apply 同时限制主机 TCP 连接。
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
                '用法：bash xrayctl.sh cert issue DOMAIN --email EMAIL [--name NAME]' '用法：bash xrayctl.sh cert renew [--dry-run]'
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
    local utility location system_label
    IFS= read -r system_label </etc/os-release
    printf '系统：%s / %s\n' "$(uname -m)" "$system_label"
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
    printf '\n%s%s%s\n' "${menu_accent:-}" "$1" "${menu_reset:-}"
    printf '%s────────────────────────────────────────%s\n' "${menu_muted:-}" "${menu_reset:-}"
}

menu_clear_screen() {
    if [[ -n ${menu_output:-} ]]; then printf '\033[2J\033[H'; fi
}

menu_screen() {
    menu_clear_screen
    if [[ -n ${menu_path:-} ]]; then
        printf '%s%s%s' "${menu_muted:-}" "$menu_path" "${menu_reset:-}"
    fi
    menu_heading "$1"
}

menu_item() {
    printf '  %s%2d.%s %s\n' "${menu_accent:-}" "$1" "${menu_reset:-}" "$2"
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
        printf '  首次使用请在运行 systemd 的 Debian 13 主机上部署 Xray。\n\n'
    elif [[ $subject == 节点 ]]; then
        printf '  当前配置尚未添加入站节点。\n\n'
    fi
    if [[ $context == fresh || $subject == 节点 ]]; then
        deployment=yes
        menu_item 9 一键部署
    fi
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
    local title=$1 action status=0 arg term_rows term_cols plain_output list_subject=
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
        else
            "$BASH" "$SCRIPT_PATH" "$@" || true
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
    local title=$1 back=$2 parent_path=$3 item number=1
    shift 3
    menu_clear_screen
    if [[ -n $parent_path ]]; then
        printf '\n%s%s%s' "${menu_muted:-}" "$parent_path" "${menu_reset:-}"
    fi
    menu_heading "$title"
    if [[ -z $parent_path ]]; then
        printf '  项目来源  %s\n' "$PROJECT_SOURCE_URL"
        menu_service_summary
    fi
    for item; do
        menu_item "$number" "${item%%|*}"
        number=$((number + 1))
    done
    printf '\n'
    menu_item 0 "$back"
    printf '  %s[?] 重显菜单 · 输入数字或命令%s\n\n' "${menu_muted:-}" "${menu_reset:-}"
}

# Each entry specifies the label, action, optional argument prompt, and confirmation.
menu_page() {
    local title=$1 back=$2 input choice digit index action label prompt confirm arguments answer nodes notice=
    local parent_path=${menu_path:-}
    local menu_path=${parent_path:+$parent_path / }$title
    shift 2
    local -a items=("$@") command_args
    local -a fullwidth=(０ １ ２ ３ ４ ５ ６ ７ ８ ９)
    while :; do
        menu_show_page "$title" "$back" "$parent_path" "${items[@]}"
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
                IFS='|' read -r label action prompt confirm <<< "${items[index]}"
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
        '续期证书|cert renew' \
        '模拟证书续期|cert renew --dry-run'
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
        '生成 VLESS 加密配置|core vlessenc'
}

deployment_domain_valid() {
    local label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
    [[ ${#1} -le 253 && $1 =~ ^$label(\.$label)+$ ]] && ! ipv4_valid "$1"
}

deployment_parse_link() {
    local link=$1 query
    local trojan='^trojan://([A-Za-z0-9_-]+)@([A-Za-z0-9.-]+):([0-9]+)\?([^#]+)(#[A-Za-z0-9_.-]+)?$'
    local socks='^socks5://([A-Za-z0-9_.-]+):([A-Za-z0-9_-]+)@(\[[0-9A-Fa-f:.]+\]|[0-9.]+):([0-9]+)$'
    if [[ $link =~ $trojan ]]; then
        upstream_protocol=trojan
        upstream_password=${BASH_REMATCH[1]}
        upstream_host=${BASH_REMATCH[2]}
        upstream_port=${BASH_REMATCH[3]}
        query="&${BASH_REMATCH[4]}&"
        deployment_domain_valid "$upstream_host" &&
            [[ $query == *'&security=tls&'* && $query == *'&type=tcp&'* && $query == *"&sni=$upstream_host&"* ]] || return 1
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
        end
    ' > "$WORK/upstream.json"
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
            digest=$(sha256sum <<< "${domain,,}") || die '无法生成证书名称'
            lineage=deploy-${digest:0:24}
            "$BASH" "$SCRIPT_PATH" cert issue "$domain" --email "$email" --name "$lineage" || return 1
            chain="/etc/letsencrypt/live/$lineage/fullchain.pem"
            key="/etc/letsencrypt/live/$lineage/privkey.pem"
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
    local cert_mode=none cert_name= email= cert_chain= cert_key= answer packages install_needed=no link
    local upstream_protocol= upstream_host= upstream_port= upstream_user= upstream_password=
    local -a args package_list=() node_args=() transport_args=()
    case "$role" in
        standalone) title='独立节点'; default_name=node1 ;;
        relay) title='线路机'; default_name=entry ;;
        exit) title='落地机'; default_name=exit-node ;;
    esac
    menu_screen "${title}一键部署"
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
        printf '%s\n' '先在落地机完成部署，再粘贴它输出的连接链接。'
        IFS= menu_read '落地机连接链接（输入不回显）：' -s link || return 1
        printf '\n'
        deployment_parse_link "$link" || die '请输入落地机向导生成的 Trojan TLS 或私网 SOCKS5 链接'
        unset link
    fi
    if [[ $role == exit ]]; then
        if [[ $protocol == socks ]]; then
            menu_read '本机隧道监听地址：' listen || return 1
        fi
        menu_read '允许连接的线路机来源 IP 或 CIDR：' source || return 1
        if [[ $protocol == trojan ]]; then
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

    if [[ $protocol == vless && $security == reality ]]; then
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
        menu_read '证书 [1 自动签发 / 2 导入文件 / 3 使用已导入证书，默认 1]：' selection || return 1
        case "${selection:-1}" in
            1)
                cert_mode=issue
                printf '%s\n' '自动签发使用 Let’s Encrypt。域名须解析到本机，TCP 80 须可达且可供 Certbot 使用。'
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

    menu_screen '部署预览'
    packages=$(deployment_packages "$cert_mode" "$install_needed") || return 1
    if [[ -n $packages ]]; then
        mapfile -t package_list <<< "$packages"
        printf '将安装缺少的 Debian 软件包：%s\n' "${package_list[*]}"
    fi
    if [[ $install_needed == yes ]]; then
        printf '将部署 Xray 内核 %s 并启用服务。\n' "$version"
    fi
    if [[ $cert_mode == issue ]]; then
        printf '%s注意：%s继续即同意 Let’s Encrypt 服务条款并申请证书。\n' "${menu_warn:-}" "${menu_reset:-}"
    fi
    printf '将创建节点 %s，监听 %s 的 TCP %s 端口。\n' "$name" "$listen" "$port"
    menu_confirm '开始部署？[yes/N]：' answer || return 1
    [[ $answer == yes ]] || return 0

    if [[ -n ${menu_output:-} ]]; then
        menu_screen '正在部署'
        printf '正在安装或配置 Xray，完成后将显示结果。\n'
        exec </dev/null > "$menu_output" 2>&1
    fi
    if (( ${#package_list[@]} )); then
        need apt-get
        apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y -- "${package_list[@]}" ||
            die '依赖安装失败，修复 APT 后可重新运行向导'
    fi
    deployment_preflight || return 1
    if [[ ! -e $STATE ]]; then
        "$BASH" "$SCRIPT_PATH" install --version "$version" || return 1
    fi
    if [[ $cert_mode != none ]]; then
        deployment_prepare_certificate "$cert_mode" "$domain" "$email" "$cert_chain" "$cert_key" || return 1
    fi
    args=(init "$role" "$name" --port "$port" --listen "$listen")
    if [[ $role == exit ]]; then
        args+=(--source "$source")
    else
        args+=(--protocol "$protocol" "${node_args[@]}")
    fi
    if [[ $cert_mode != none ]]; then args+=(--cert "$cert_name" --domain "$domain"); fi
    if [[ $role == relay ]]; then
        new_workdir
        printf '%s' "$upstream_password" > "$WORK/upstream-password" || return 1
        unset upstream_password
        deployment_write_upstream "$upstream_protocol" "$upstream_host" "$upstream_port" "$upstream_user" || return 1
        rm -f -- "$WORK/upstream-password" || return 1
        args+=(--upstream "$WORK/upstream.json")
    fi
    if ! service_active; then "$BASH" "$SCRIPT_PATH" start || return 1; fi
    "$BASH" "$SCRIPT_PATH" "${args[@]}" || return 1
    if [[ $protocol == vmess ]]; then
        printf '%s部署完成。%sVMess 的客户端参数可通过 bash xrayctl.sh info %s --show-secret 查看。\n' \
            "${menu_ok:-}" "${menu_reset:-}" "$name"
        return 0
    fi
    printf '%s部署完成。%s连接链接含认证凭据，请妥善保管。\n' "${menu_ok:-}" "${menu_reset:-}"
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

menu_deploy_protocol() {
    local role=$1 title
    case "$role" in
        standalone) title='独立节点 · 选择入站' ;;
        relay) title='线路机 · 选择入站' ;;
        exit)
            menu_page '落地机 · 选择链路' '返回' \
                'Trojan + TLS|menu_deploy_wizard exit trojan' \
                'SOCKS5（已有加密隧道）|menu_deploy_wizard exit socks'
            return
            ;;
    esac
    menu_page "$title" '返回' \
        "VLESS + TLS|menu_deploy_wizard $role vless" \
        "本机 SOCKS5|menu_deploy_wizard $role socks" \
        "VLESS REALITY + Vision|menu_deploy_wizard $role vless reality" \
        "Shadowsocks 2022|menu_deploy_wizard $role shadowsocks" \
        "Trojan + TLS|menu_deploy_wizard $role trojan" \
        "VMess + TLS|menu_deploy_wizard $role vmess" \
        "本机 HTTP 代理|menu_deploy_wizard $role http" \
        "VLESS + XHTTP + TLS|menu_deploy_wizard $role vless tls xhttp"
}

menu_deploy() {
    menu_page '一键部署' '返回' \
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
    local menu_path= menu_accent= menu_muted= menu_warn= menu_ok= menu_bad= menu_reset= menu_output=
    local screen_enter screen_leave screen_mode menu_workspace
    if terminal_color_enabled 1; then
        menu_accent=$'\e[1;36m'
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
        '基础与诊断|menu_diagnostics' \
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

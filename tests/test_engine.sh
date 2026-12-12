#!/bin/bash
set -euo pipefail
cd "$(dirname -- "$0")/.."
source ./xrayctl.sh
need jq zip unzip

expect_failure() {
    if ("$@") >"$WORK/rejected.log" 2>&1; then
        printf '意外成功：%s\n' "$1" >&2
        return 1
    fi
}

# Keep service simulation and every managed path inside the fixture.
prepare_fixture() {
    WORK=$(mktemp -d)
    trap 'rm -rf -- "$WORK"' EXIT
    BASE=$WORK/state
    CONF_DIR=$WORK/config
    CONFIG=$CONF_DIR/config.json
    STATE=$BASE/state.json
    JOURNAL=$BASE/pending.json
    UPDATE_JOURNAL=$BASE/update-pending.json
    BACKUPS=$BASE/backups
    CORE=$WORK/bin/xray
    ASSETS=$WORK/share
    UNIT=$WORK/xray.service
    mkdir -p -- "$BASE" "$CONF_DIR" "$ASSETS" "${CORE%/*}"
    touch -- "$WORK/running"
    initial_state >"$WORK/initial.json"
    write_state "$WORK/initial.json"
}

chgrp() {
    if [[ $# == 3 && $1 == -- && $2 == xray ]]; then
        command chgrp -- "$(id -g)" "$3"
    else
        command chgrp "$@"
    fi
}

service() {
    case $1 in
        is-active) [[ -e $WORK/running ]] ;;
        stop) rm -f -- "$WORK/running" ;;
        restart)
            if [[ -e $WORK/restart-fails ]]; then
                rm -f -- "$WORK/running" "$WORK/restart-fails"
                return 1
            fi
            touch -- "$WORK/running" "$WORK/restarted"
            ;;
        *) return 1 ;;
    esac
}

service_healthy() {
    service_active
}

validate_config() {
    [[ ! -e $WORK/invalid ]]
}

create_node_fixture() {
    jq '.config.inbounds += [{
           tag: "sample", protocol: "socks", listen: "127.0.0.1", port: 1080,
           settings: {auth: "password", accounts: [{user: "alice", pass: "fixture-password"}]}
        }] | .advertise.sample = "127.0.0.1"' -- "$1"
}

test_commit() {
    change_state create_node_fixture >/dev/null
    jq -e '.inbounds[0].tag == "sample"' "$CONFIG" >/dev/null
    local backups=("$BACKUPS"/*.json)
    [[ ${#backups[@]} == 1 && -f ${backups[0]} && ! -e $JOURNAL && -e $WORK/restarted ]]
}

test_invalid_config() {
    touch -- "$WORK/invalid"
    expect_failure change_state create_node_fixture
    cmp -s -- "$STATE" "$WORK/initial.json"
    [[ ! -e $JOURNAL && ! -e $WORK/restarted ]]
}

test_restart_failure() {
    touch -- "$WORK/restart-fails"
    expect_failure change_state create_node_fixture
    engine_json_equal "$STATE" "$WORK/initial.json"
    jq -e '.inbounds == []' "$CONFIG" >/dev/null
    [[ ! -e $JOURNAL && -e $WORK/running && -e $WORK/restarted ]]
}

test_config_recovery() {
    create_node_fixture "$STATE" >"$WORK/changed.json"
    jq '{old: ., active: true}' "$STATE" >"$JOURNAL"
    write_state "$WORK/changed.json"
    recover_transactions
    engine_json_equal "$STATE" "$WORK/initial.json"
    [[ ! -e $JOURNAL && -e $WORK/restarted ]]
}

test_drift() {
    printf '{}\n' >"$CONFIG"
    expect_failure change_state create_node_fixture
    cmp -s -- "$STATE" "$WORK/initial.json"
    [[ $(cat -- "$CONFIG") == '{}' ]]
}

test_duplicate_tag() {
    create_node_fixture "$STATE" | jq '.config.inbounds += .config.inbounds' >"$WORK/duplicate.json"
    expect_failure render_state "$WORK/duplicate.json"
}

test_route_references() {
    jq '.config.routing.rules += [{outboundTag: "missing"}]' "$STATE" >"$WORK/missing-outbound.json"
    jq '.config.routing.rules += [{inboundTag: ["missing"], outboundTag: "block"}]' "$STATE" >"$WORK/missing-inbound.json"
    expect_failure render_state "$WORK/missing-outbound.json"
    expect_failure render_state "$WORK/missing-inbound.json"
}

test_disabled_node_rules() {
    create_node_fixture "$STATE" |
        jq '.disabled_nodes = ["sample"] |
            .config.routing.rules = [{inboundTag: ["sample"], outboundTag: "block"}]' >"$WORK/disabled.json"
    render_state "$WORK/disabled.json" |
        jq -e '.inbounds == [] and .routing.rules == []' >/dev/null
}

test_last_user() {
    create_node_fixture "$STATE" | jq '.disabled_users.sample = ["alice"]' >"$WORK/no-enabled-user.json"
    expect_failure render_state "$WORK/no-enabled-user.json"
}

test_stopped_service() {
    service stop
    change_state create_node_fixture >/dev/null
    jq -e '.inbounds[0].tag == "sample"' "$CONFIG" >/dev/null
    [[ ! -e $WORK/running && ! -e $WORK/restarted ]]
}

test_restore() {
    change_state create_node_fixture >/dev/null
    local backups=("$BACKUPS"/*.json) backup_id
    backup_id=${backups[0]##*/}
    restore_backup "${backup_id%.json}" >/dev/null
    engine_json_equal "$STATE" "$WORK/initial.json"
    jq -e '.inbounds == []' "$CONFIG" >/dev/null
}

test_permissions() {
    [[ $(stat -c %a -- "$STATE") == 600 && $(stat -c %a -- "$CONFIG") == 640 ]]
    load_private_json "$STATE" >/dev/null
    chmod 0644 -- "$STATE"
    expect_failure load_private_json "$STATE"
}

test_public_cleartext() {
    expect_failure node_add sample --protocol socks --listen 0.0.0.0 --port 1080
    jq -e '.inbounds == []' "$CONFIG" >/dev/null
}

test_url_and_redaction() {
    change_state create_node_fixture >/dev/null
    [[ $(node_url url sample alice) == 'socks5://alice:fixture-password@127.0.0.1:1080' ]]
    node_info sample | jq -e '.settings.accounts[0].pass == "***"' >/dev/null
}

test_archive() {
    local source=$WORK/archive-source/archive-data
    local payload=$WORK/xray-release.zip hash
    mkdir -p -- "$source" "$WORK/extracted" "$WORK/rejected"
    printf 'fixture\n' >"$source/xray"
    cp -- "$source/xray" "$source/geoip.dat"
    cp -- "$source/xray" "$source/geosite.dat"
    printf 'ignored\n' >"$source/../ignored"
    (cd "$source" && zip -q "$payload" xray geoip.dat geosite.dat ../ignored)
    unzip -Z1 "$payload" | grep -Fx -- "../ignored" >/dev/null
    hash=$(sha256sum <"$payload")
    verify_core_bundle v1.2.3 "$WORK/extracted" "$payload" "${hash%% *}" >/dev/null
    cmp -s -- "$source/xray" "$WORK/extracted/xray"
    [[ -x $WORK/extracted/xray && ! -e $WORK/ignored && ! -e $WORK/extracted/ignored ]]
    expect_failure verify_core_bundle v1.2.3 "$WORK/rejected" "$payload" \
        0000000000000000000000000000000000000000000000000000000000000000
    [[ ! -e $WORK/rejected/xray ]]
}

test_update_recovery() {
    mkdir -p -- "$BASE/versions/old"
    printf 'old\n' >"$BASE/versions/old/xray"
    printf 'new\n' >"$CORE"
    printf '{"backup":"old","files":["xray"],"active":true}\n' >"$UPDATE_JOURNAL"
    recover_transactions
    [[ $(cat -- "$CORE") == old && ! -e $UPDATE_JOURNAL && -e $WORK/restarted ]]
}

test_tags() {
    local tag
    for tag in '../invalid' 'a b' 'a;rm' ''; do
        expect_failure require_tag "$tag"
    done
    require_tag 'node.a-1'
}

test_start_limit_retry() (
    local fixture=$WORK
    source ./xrayctl.sh
    WORK=$fixture
    systemctl() {
        case "$1" in
            restart) [[ -e $WORK/reset ]] ;;
            show) printf '%s\n' start-limit-hit ;;
            reset-failed) touch -- "$WORK/reset" ;;
            *) return 1 ;;
        esac
    }
    service restart
    [[ -e $WORK/reset ]]
)

tests=(
    test_commit test_invalid_config test_restart_failure test_config_recovery
    test_drift test_duplicate_tag test_route_references test_disabled_node_rules
    test_last_user test_stopped_service test_restore test_permissions
    test_public_cleartext test_url_and_redaction test_archive test_update_recovery test_tags
    test_start_limit_retry
)

for test in "${tests[@]}"; do
    printf '%s ... ' "$test"
    (prepare_fixture; "$test")
    printf 'ok\n'
done
printf '%s tests passed\n' "${#tests[@]}"

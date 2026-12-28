#!/bin/bash
# Run with TEST_XRAY=/path/to/xray bash tests/client-ip-live.sh on a dual-stack Linux host.
# Only temporary configs and loopback sockets are used. No systemd or root required.
set -euo pipefail
source "$(dirname -- "$0")/../xrayctl.sh"
CORE=${TEST_XRAY:?set TEST_XRAY to an Xray executable}
"$CORE" version
new_workdir
BASE=$WORK CONF_DIR=$WORK CONFIG=$WORK/server.json STATE=$WORK/state.json
BACKUPS=$WORK/backups JOURNAL=$WORK/pending UPDATE_JOURNAL=$WORK/update
pids=()
cleanup() {
    local pid result=$?
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait || true
    if (( result )); then tail -n 18 "$WORK"/*.log >&2 || true; fi
    rm -rf -- "$WORK"
}
trap cleanup EXIT
chgrp() { :; }
service_active() { return 1; }
validate_config() { "$CORE" run -test -c "$1" >/dev/null; }

# Reserve distinct ephemeral ports that are free on both loopbacks.
read -r web socks v4 v6 shared local4 local6 xhttp grpc < <(python3 - <<'PY'
import errno, socket
ports, sockets = [], []
while len(ports) < 9:
    s = socket.socket()
    s.bind(('127.0.0.1', 0))
    port = s.getsockname()[1]
    v = socket.socket(socket.AF_INET6)
    try:
        v.bind(('::1', port))
    except OSError as error:
        if error.errno == errno.EADDRINUSE:
            continue
        raise
    sockets.extend([s, v])
    ports.append(port)
print(*ports)
PY
)
mkdir "$WORK/www"
echo test > "$WORK/www/index.html"
python3 -m http.server "$web" --bind 127.0.0.1 --directory "$WORK/www" >"$WORK/http.log" 2>&1 &
pids+=("$!")

# The test target is deliberately local. Only allow this fixture's HTTP port.
initial_state | jq --argjson port "$web" '
    .config.log.loglevel="info"
    | .config.outbounds[0].settings.finalRules = [
        {action:"allow", network:"tcp", ip:["127.0.0.1/32"], port:$port}, {action:"block"}]
' > "$STATE"
render_state "$STATE" > "$CONFIG"
configure_role standalone node4 --protocol shadowsocks --listen 127.0.0.1 --port "$v4"
# Use a separate IPv4 SOCKS inbound as the IPv6 relay's local upstream.
node_add upstream-in --protocol socks --listen 127.0.0.1 --port "$socks"
jq '.inbounds[1] | {protocol,settings:{servers:[{address:.listen,port,users:.settings.accounts}]}}' \
    "$CONFIG" > "$WORK/upstream"
configure_role relay node6 --protocol shadowsocks --listen ::1 --port "$v6" --upstream "$WORK/upstream"

# Two TLS nodes can share a port across families. Trust the temporary test
# certificate only in this process and keep its DNS name separate from the IPs.
mkdir -p "$CONF_DIR/certs/live"
export SSL_CERT_FILE=$CONF_DIR/certs/live/fullchain.pem
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=site.test \
    -addext subjectAltName=DNS:site.test -keyout "$CONF_DIR/certs/live/privkey.pem" -out "$SSL_CERT_FILE" 2>/dev/null
tls=(--protocol vless --cert live --domain site.test --port "$shared")
configure_role standalone web4 "${tls[@]}" --listen 127.0.0.1 --host 127.0.0.1 --transport xhttp --path /test
configure_role relay web6 "${tls[@]}" --listen ::1 --host ::1 --transport grpc --outbound upstream-node6
"$CORE" run -c "$CONFIG" >"$WORK/server.log" 2>&1 &
pids+=("$!")

password=$(uuid)
printf '%s' "$password" > "$WORK/wizard-proxy-password"
printf 'proxy-user = "probe:%s"\n' "$password" > "$WORK/wizard-curl.conf"
declare -A ports=([node4]=$local4 [node6]=$local6 [web4]=$xhttp [web6]=$grpc)
for tag in "${!ports[@]}"; do
    address=$(jq -r --arg tag "$tag" '.advertise[$tag]' "$STATE")
    wizard_probe_config "$tag" "$address" "${ports[$tag]}" > "$WORK/$tag.json"
    "$CORE" run -c "$WORK/$tag.json" >"$WORK/$tag.log" 2>&1 &
    pids+=("$!")
done

python3 - "$v4" "$v6" "$web" "$socks" "${ports[@]}" <<'PY'
import socket, sys, time
v4, v6, *other = map(int, sys.argv[1:])
for port in [v4, v6, *other]:
    for attempt in range(50):
        try:
            socket.create_connection(('::1' if port == v6 else '127.0.0.1', port), 1).close()
            break
        except ConnectionRefusedError:
            if attempt == 49:
                raise
            time.sleep(0.1)
for addr in [('::1', v4), ('127.0.0.2', v4), ('127.0.0.1', v6)]:
    try:
        socket.create_connection(addr, 1).close()
    except ConnectionRefusedError:
        print('Refused as expected:', addr)
    else:
        raise SystemExit(f'Unexpected listener at {addr}')
PY
for tag in node4 node6 web4 web6; do
    echo "Checking Xray via $tag"
    [[ $(wizard_probe_http_request "http://127.0.0.1:$web/" "${ports[$tag]}" 3 8) == 200 ]]
done
echo 'Xray IPv4 and IPv6 clients passed (Shadowsocks 2022, XHTTP TLS, gRPC TLS)'

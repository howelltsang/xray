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
    for pid in "${pids[@]}" "${server_pid:-}"; do kill "$pid" 2>/dev/null || true; done
    wait || true
    if (( result )); then tail -n 18 "$WORK"/*.log >&2 || true; fi
    rm -rf -- "$WORK"
}
trap cleanup EXIT
chgrp() { :; }
service_active() { return 1; }
validate_config() { "$CORE" run -test -c "$1" >/dev/null; }

# Reserve distinct ephemeral ports that are free on both loopbacks.
read -r web socks v4 v6 shared local4 local6 xhttp grpc standalone6 client6 < <(python3 - <<'PY'
import errno, socket
ports, sockets = [], []
while len(ports) < 11:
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
# A dual-stack IP check site. Each response reports the actual TCP peer.
python3 - "$web" >"$WORK/http.log" 2>&1 <<'PY' &
import http.server, socket, sys, threading
class IP(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(self.client_address[0].encode())
class IPv6(http.server.HTTPServer):
    address_family = socket.AF_INET6
port = int(sys.argv[1])
v6 = IPv6(('::1', port), IP)
threading.Thread(target=v6.serve_forever, daemon=True).start()
http.server.HTTPServer(('127.0.0.1', port), IP).serve_forever()
PY
pids+=("$!")

initial_state | jq '.config.log.loglevel = "info"' > "$STATE"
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
configure_role standalone web4 "${tls[@]}" --listen 192.0.2.8 --transport xhttp --path /test
configure_role relay web6 "${tls[@]}" --listen ::1 --host ::1 --transport grpc --outbound upstream-node6
configure_role standalone direct6 --protocol shadowsocks --listen ::1 --port "$standalone6"

# Recreate an existing IPv4 listener from before direct egress binding.
jq 'del(.direct_egress.node4)' "$STATE" > "$WORK/legacy"
cp "$WORK/legacy" "$STATE"
render_state "$STATE" > "$CONFIG"

# Emulate the selected non-loopback NIC as 127.0.0.2 without assigning any IP
# to the host. Keep the family guard first, then allow only this HTTP fixture.
start_server() {
    jq -e --argjson port "$web" --arg phase "$1" '
    (.routing.rules[] | select(.inboundTag==["web4"]).outboundTag) as $out
    | select(any(.outbounds[]; .tag == $out and .sendThrough == "192.0.2.8"))
    | (.inbounds[] | select(.tag == "web4").listen) = "127.0.0.2"
    | (.outbounds[] | select(.tag == $out).sendThrough) = "127.0.0.2"
    | (.outbounds[] | select(.protocol == "freedom").settings.finalRules) += [
        {action:"allow", network:"tcp", ip:["127.0.0.1/32","::1/128"], port:$port}, {action:"block"}]
    | if $phase == "bound" then .dns.hosts["dual.test"] = ["::1","127.0.0.1"] else . end
    ' "$CONFIG" > "$WORK/loopback.json"
    "$CORE" run -c "$WORK/loopback.json" >"$WORK/$1.log" 2>&1 &
    server_pid=$!
}
start_server legacy

password=$(uuid)
printf '%s' "$password" > "$WORK/wizard-proxy-password"
printf 'proxy-user = "probe:%s"\n' "$password" > "$WORK/wizard-curl.conf"
declare -A ports=([node4]=$local4 [node6]=$local6 [web4]=$xhttp [web6]=$grpc [direct6]=$client6)
for tag in "${!ports[@]}"; do
    address=$(jq -r --arg tag "$tag" '.advertise[$tag]' "$STATE")
    if [[ $tag == web4 ]]; then address=127.0.0.2; fi
    wizard_probe_config "$tag" "$address" "${ports[$tag]}" > "$WORK/$tag.json"
    "$CORE" run -c "$WORK/$tag.json" >"$WORK/$tag.log" 2>&1 &
    pids+=("$!")
done

wait_ready() {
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
}
check_ip() {
    local tag=$1 target=$2 expected=$3 actual
    actual=$(curl --disable --config "$WORK/wizard-curl.conf" --noproxy '' --silent --show-error --fail \
        --proxy "socks5h://127.0.0.1:${ports[$tag]}" --globoff --max-time 6 "http://$target:$web/")
    echo "$tag -> $target saw $actual"
    [[ $actual == "$expected" ]]
}
wait_ready
echo 'Legacy IPv4 listener with unrestricted direct egress'
check_ip node4 '[::1]' ::1
# The stock resolver must also work without a custom Xray DNS configuration.
check_ip web4 localhost 127.0.0.2
kill "$server_pid"
wait "$server_pid" || true
server_pid=
node_edit node4 --bind-egress
start_server bound
wait_ready
for tag in node4 node6 web4 web6; do
    echo "Checking Xray via $tag"
    [[ $(wizard_probe_http_request "http://127.0.0.1:$web/" "${ports[$tag]}" 3 8) == 200 ]]
done
check_ip node4 dual.test 127.0.0.1
check_ip web4 dual.test 127.0.0.2
check_ip direct6 dual.test ::1
check_ip direct6 '[::1]' ::1
check_ip node6 dual.test 127.0.0.1
for pair in 'node4 [::1]' 'web4 [::1]' 'direct6 127.0.0.1'; do
    read -r tag target <<< "$pair"
    if wizard_probe_http_request "http://$target:$web/" "${ports[$tag]}" 2 3 >/dev/null 2>&1; then
        echo "Unexpected cross-family connection from $tag to $target" >&2
        exit 1
    fi
done
echo 'Xray IP checks passed (Shadowsocks 2022, XHTTP TLS, gRPC TLS, direct and relay)'

#!/bin/bash
# Requires the AmneziaWG kernel module and unprivileged user/network namespaces.
set -euo pipefail
umask 077
if [[ "${1:-}" != --inside ]]; then
    exec unshare --user --map-root-user --net bash "$0" --inside
fi
[[ "$(readlink /proc/self/ns/net)" != "$(readlink /proc/1/ns/net)" ]] || exit 1
project=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
nodes=()
manager=
service=
probe=
phone='' gateway='' exit_node='' service_node=''
cleanup() {
    local pid
    for pid in "$manager" "$service" "$probe" "${nodes[@]}"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
    done
    wait 2>/dev/null || true
    rm -rf -- "$work"
}
trap cleanup EXIT

new_node() {
    unshare --net sleep infinity &
    local pid=$! own_ns attempt
    nodes+=("$pid")
    own_ns=$(readlink /proc/self/ns/net)
    for ((attempt=0; attempt<100; attempt++)); do
        if [[ "$(readlink "/proc/$pid/ns/net")" != "$own_ns" ]]; then
            nsenter --net="/proc/$pid/ns/net" ip link set lo up
            printf -v "$1" '%s' "$pid"
            return
        fi
        sleep .02
    done
    return 1
}

at() { local node="$1"; shift; nsenter --net="/proc/$node/ns/net" "$@"; }
pair() {
    local left="$1" left_if="$2" left_ip="$3" right="$4" right_if="$5" right_ip="$6"
    ip link add "$left_if" type veth peer name "$right_if"
    ip link set "$left_if" netns "$left"
    ip link set "$right_if" netns "$right"
    at "$left" ip addr add "$left_ip" dev "$left_if"
    at "$right" ip addr add "$right_ip" dev "$right_if"
    at "$left" ip link set "$left_if" up
    at "$right" ip link set "$right_if" up
}

# The test is already root in a fresh user namespace.
sudo() { if [[ "$1" == -n ]]; then shift; fi; "$@"; }
export -f sudo
export AMNEZIA_PROXY_RUNTIME_DIR="$work/runtime" AMNEZIA_PROXY_STATE_DIR="$work/state"
export AMNEZIA_PROXY_CACHE_DIR="$work/cache" AMNEZIA_PROXY_CONFIG="$work/apm.conf" NO_COLOR=1
new_node phone
new_node gateway
new_node exit_node
new_node service_node
at "$gateway" sysctl -qw 'net.ipv4.ping_group_range=0 0'
pair "$phone" wifi 100.64.0.1/30 "$gateway" ingress 100.64.0.2/30
pair "$gateway" transit 100.64.1.1/30 "$exit_node" uplink 100.64.1.2/30
pair "$gateway" wan 192.0.2.1/24 "$service_node" from_gateway 192.0.2.2/24
pair "$exit_node" wan 198.51.100.1/24 "$service_node" from_exit 198.51.100.2/24
at "$gateway" ip route add default via 192.0.2.2
at "$exit_node" ip route add default via 198.51.100.2
for address in 203.0.113.{10,11,20} 1.1.1.1 8.8.8.8; do
    at "$service_node" ip addr add "$address/32" dev lo
done
for node in "$gateway" "$exit_node"; do
    at "$node" sysctl -qw net.ipv4.ip_forward=1
    at "$node" sysctl -qw net.ipv4.conf.all.rp_filter=0
    at "$node" sysctl -qw net.ipv4.conf.default.rp_filter=0
done
for who in phone ingress apm exit; do
    awg genkey > "$work/$who.key"
    awg pubkey < "$work/$who.key" > "$work/$who.pub"
done
at "$gateway" ip link add awg-in type amneziawg
at "$gateway" ip addr add 10.10.0.1/24 dev awg-in
at "$gateway" ip -6 addr add fd00:10::1/64 dev awg-in nodad
at "$gateway" awg set awg-in listen-port 51820 private-key "$work/ingress.key" \
    peer "$(< "$work/phone.pub")" allowed-ips 10.10.0.2/32,fd00:10::2/128
at "$gateway" ip link set awg-in up
at "$phone" ip link add vpn type amneziawg
at "$phone" ip addr add 10.10.0.2/24 dev vpn
at "$phone" ip -6 addr add fd00:10::2/64 dev vpn nodad
at "$phone" awg set vpn private-key "$work/phone.key" peer "$(< "$work/ingress.pub")" \
    allowed-ips 0.0.0.0/0,::/0 endpoint 100.64.0.2:51820
at "$phone" ip link set vpn up
at "$phone" ip route add default dev vpn
at "$phone" ip -6 route add default dev vpn
at "$gateway" ip -6 addr add fd00:20::1/64 dev wan nodad
at "$service_node" ip -6 addr add fd00:20::2/64 dev from_gateway nodad
at "$service_node" ip -6 route add fd00:10::/64 via fd00:20::1
at "$gateway" sysctl -qw net.ipv6.conf.all.forwarding=1
at "$exit_node" ip link add awg-vps type amneziawg
at "$exit_node" ip addr add 10.20.0.1/24 dev awg-vps
at "$exit_node" awg set awg-vps listen-port 51821 private-key "$work/exit.key" \
    peer "$(< "$work/apm.pub")" allowed-ips 10.20.0.2/32
at "$exit_node" ip link set awg-vps up
at "$exit_node" nft -f - <<'EOF'
table ip exit_nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        iifname "awg-vps" oifname "wan" masquerade
    }
}
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=dns.google \
    -addext subjectAltName=DNS:dns.google,DNS:api.ipify.org -keyout "$work/probe.key" -out "$work/probe.crt" >/dev/null 2>&1
nsenter --net="/proc/$service_node/ns/net" python3 - "$work" <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from socketserver import BaseRequestHandler, UDPServer
from ssl import PROTOCOL_TLS_SERVER, SSLContext
import sys
from threading import Thread

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(self.client_address[0].encode())

class DatagramHandler(BaseRequestHandler):
    def handle(self):
        _, sock = self.request
        sock.sendto(self.client_address[0].encode(), self.client_address)

class DNSHandler(BaseRequestHandler):
    def handle(self):
        query, sock = self.request
        answer = b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x01"
        header = query[:2] + b"\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00"
        sock.sendto(header + query[12:] + answer, self.client_address)

for address in ('203.0.113.10', '203.0.113.11', '203.0.113.20'):
    datagrams = UDPServer((address, 8000), DatagramHandler)
    Thread(target=datagrams.serve_forever, daemon=True).start()
dns = UDPServer(('1.1.1.1', 53), DNSHandler)
Thread(target=dns.serve_forever, daemon=True).start()
data = Path(sys.argv[1])
context = SSLContext(PROTOCOL_TLS_SERVER)
context.load_cert_chain(data / 'probe.crt', data / 'probe.key')
https = HTTPServer(('8.8.8.8', 443), Handler)
https.socket = context.wrap_socket(https.socket, server_side=True)
Thread(target=https.serve_forever, daemon=True).start()
HTTPServer(('0.0.0.0', 8000), Handler).serve_forever()
PY
service=$!

write_config() {
    local vpn_on=off cidrs="${3:-203.0.113.10}" forced="${4:-}" forced_urls="${5:-}"
    if [[ "$1" == tunnel || "$2" == tunnel || -n "$forced$forced_urls" ]]; then vpn_on=on; fi
    cat > "$AMNEZIA_PROXY_CONFIG" <<EOF
VPN_ON=$vpn_on
PROXY_ON=off
GATEWAY_ON=on
GATEWAY_INGRESS_IF=awg-in
GATEWAY_WAN_IF=wan
GATEWAY_INGRESS_HOST=100.64.0.2
GATEWAY_INGRESS_CONFIG=$work/awg-in.conf
GATEWAY_CIDRS=$cidrs
GATEWAY_MATCH_ACTION=$1
GATEWAY_DEFAULT_ACTION=$2
GATEWAY_FORCE_TUNNEL_CIDRS=$forced
GATEWAY_FORCE_TUNNEL_CIDR_URLS=$forced_urls
WG_INTERFACE=awg-out
PRIVATE_KEY=$(< "$work/apm.key")
PUBLIC_KEY=$(< "$work/exit.pub")
ADDRESS=10.20.0.2/32
ENDPOINT=100.64.1.2:51821
VPN_CONNECT_TIMEOUT=6
EOF
    chmod 600 "$AMNEZIA_PROXY_CONFIG"
}

apm() { at "$gateway" "$project/apm" "$@"; }
start_gateway() {
    local attempt
    nsenter --net="/proc/$gateway/ns/net" "$project/apm" start > "$work/manager.log" 2>&1 &
    manager=$!
    for ((attempt=0; attempt<180; attempt++)); do
        if grep -Fq 'Система готова' "$work/manager.log"; then return 0; fi
        if ! kill -0 "$manager" 2>/dev/null; then break; fi
        sleep .1
    done
    cat "$work/manager.log" >&2
    return 1
}

request() { at "$phone" curl -qfsS --noproxy '*' --max-time 2 "http://203.0.113.$1:8000/"; }
datagram() {
    at "$phone" python3 - "$1" <<'PY'
import socket
import sys

with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
    s.settimeout(2)
    s.connect((f'203.0.113.{sys.argv[1]}', 8000))
    s.send(b'probe')
    print(s.recv(1024).decode())
PY
}
expect_exit() {
    local observed
    if ! observed=$(request "$1") || [[ "$observed" != "$2" ]]; then
        echo "203.0.113.$1: ожидался IP $2, получен ${observed:-нет ответа}" >&2
        return 1
    fi
}
blocked() {
    if request "$1" >/dev/null 2>&1; then
        echo "Утечка трафика к 203.0.113.$1" >&2
        return 1
    fi
}

write_config direct direct 203.0.113.10 203.0.113.11
apm gateway firewall | at "$gateway" nft -f -
blocked 10
# Adaptive MTU is selected before transit opens. Exercise a real DF black hole
# behind the VPN exit, a filtered ICMP target and an unrestricted path.
write_config direct tunnel
echo WG_MTU=adaptive >> "$AMNEZIA_PROXY_CONFIG"
for outcome in limited unverified confirmed; do
    case "$outcome" in
        limited) threshold=1300 ;;
        unverified) threshold=0 ;;
        confirmed) threshold=9000 ;;
    esac
    at "$exit_node" nft -f - <<EOF
table ip mtu_test {
    chain forward {
        type filter hook forward priority 0; policy accept;
        iifname "awg-vps" ip daddr 1.1.1.1 ip protocol icmp ip length > $threshold drop
    }
}
EOF
    start_gateway
    apm gateway snapshot | python3 -c '
import json, sys
vpn = json.load(sys.stdin)["vpn"]
result = vpn["mtuResult"]
actual = vpn["link"]["mtu"]
print("Adaptive MTU", result, actual)
assert vpn["mtuMode"] == "adaptive" and result["status"] == sys.argv[1]
assert (1284 <= actual <= 1300) if sys.argv[1] == "limited" else actual == result["limit"]
' "$outcome"
    expect_exit 20 198.51.100.1
    apm stop
    wait "$manager" || true
    manager=
    apm cleanup --check
    at "$exit_node" nft delete table ip mtu_test
done
# Keep the same session through transient loss, degradation, recovery and
# a smaller endpoint route. MTU changes must preserve real client forwarding.
mtu_filter() {
    at "$exit_node" nft -f - <<RULES
flush chain ip background forward
add rule ip background forward iifname "awg-vps" ip daddr 1.1.1.1 ip protocol icmp ip length > $1 counter drop
RULES
}
mtu_actual() {
    at "$gateway" ip -o link show dev awg-out | awk '{print $5}'
}
mtu_wait() {
    local timeout=$((SECONDS + $1)) value
    while (( SECONDS < timeout )); do
        value=$(mtu_actual)
        if (( value >= $2 && value <= $3 )); then echo "$SECONDS: mtu $value"; return 0; fi
        sleep 1
    done
    cat "$work/manager.log" >&2
    return 1
}
at "$exit_node" nft 'add table ip background; add chain ip background forward {type filter hook forward priority 0; policy accept;}'
start_gateway
mtu_wait 3 1420 1420
mtu_filter 1300
for ((i=0;i<25;i++)); do
    if grep -Fq 'требуется повторная проверка' "$work/manager.log"; then break; fi
    sleep 1
done
grep -F 'требуется повторная проверка' "$work/manager.log"
mtu_filter 9000
sleep 14
[[ $(mtu_actual) == 1420 ]]
mtu_filter 1300
mtu_wait 40 1284 1300
expect_exit 20 198.51.100.1
mtu_filter 9000
for ((i=0;i<50;i++)); do
    [[ $(mtu_actual) -le 1300 ]]
    sleep 1
done
mtu_wait 40 1420 1420
sleep 3
[[ $(mtu_actual) == 1420 ]]
at "$gateway" ip link set transit mtu 1400
mtu_wait 20 1320 1320
expect_exit 20 198.51.100.1
mtu_filter 0
sleep 16
grep -Fx 'MTU_RESULT=unverified:1320' "$work/runtime/session.state"
[[ $(mtu_actual) == 1320 ]]
expect_exit 20 198.51.100.1
grep MTU "$work/manager.log"
apm stop
wait "$manager" || true
manager=
apm cleanup --check
at "$exit_node" nft delete table ip background
at "$gateway" ip link set transit mtu 1500
echo 'OK: background MTU, transient loss, cooldown, recovery and network change'
write_config direct direct 203.0.113.10 203.0.113.11
# Transparent ISP connections must never fall back to the reachable direct path.
nsenter --net="/proc/$service_node/ns/net" python3 - "$work" <<'PY' &
import ssl
import sys
from socketserver import ThreadingTCPServer, StreamRequestHandler
from threading import Thread

tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(sys.argv[1] + '/probe.crt', sys.argv[1] + '/probe.key')

class Proxy(StreamRequestHandler):
    def handle(self):
        read = self.rfile.read
        if self.server.server_address[1] == 8080:
            line = self.rfile.readline()
            probe = line == b"CONNECT api.ipify.org:443 HTTP/1.1\r\n"
            target = b"api.ipify.org:443" if probe else b"203.0.113.10:8000"
            assert line == b"CONNECT " + target + b" HTTP/1.1\r\n"
            assert self.rfile.readline() == b"Host: " + target + b"\r\n"
            assert self.rfile.readline() == b"Proxy-Authorization: Basic dTpw\r\n"
            assert self.rfile.readline() == b"\r\n"
            self.wfile.write(b"HTTP/1.1 200 OK\r\n\r\n")
        else:
            assert read(3) == bytes([5,1,0])
            self.wfile.write(bytes([5,0]))
            header = read(4)
            probe = header == bytes([5,1,0,3])
            if probe:
                assert read(16) == bytes([13]) + b"api.ipify.org" + bytes([1,187])
            else:
                assert header + read(6) == bytes([5,1,0,1,203,0,113,20,31,64])
            self.wfile.write(bytes([5,0,0,1,0,0,0,0,0,0]))
        if probe:
            with tls.wrap_socket(self.request, server_side=True) as conn:
                assert conn.recv(4096).startswith(b"GET / HTTP/")
                ip = b"192.0.2.11" if self.server.server_address[1] == 8080 else b"192.0.2.12"
                conn.sendall(b"HTTP/1.0 200 OK\r\n\r\n" + ip)
            return
        assert self.rfile.readline().startswith(b"GET ")
        while self.rfile.readline() not in (b"", b"\r\n"):
            pass
        self.wfile.write(b"HTTP/1.0 200 OK\r\n\r\nISP-%d" % self.server.server_address[1])

http = ThreadingTCPServer(("192.0.2.2", 8080), Proxy)
Thread(target=http.serve_forever, daemon=True).start()
ThreadingTCPServer(("192.0.2.2", 1080), Proxy).serve_forever()
PY
isp=$!
nodes+=("$isp")
cat >> "$AMNEZIA_PROXY_CONFIG" <<'EOF'
GATEWAY_ISP_ROUTES=[{"name":"ISP Test","protocol":"HTTP","host":"192.0.2.2","port":8080,"user":"u","password":"p","cidrs":"203.0.113.10/31"},{"protocol":"SOCKS5","host":"192.0.2.2","port":1080,"cidrs":"203.0.113.20"}]
EOF
SSL_CERT_FILE="$work/probe.crt" start_gateway
apm gateway snapshot | python3 -c 'import json,sys;s=json.load(sys.stdin);assert s["policy"]["verified"] and s["policy"]["ispCount"]==2 and "password" not in str(s)'
apm gateway diff | python3 -c 'import json,sys; assert not json.load(sys.stdin)["rows"]'
cp "$AMNEZIA_PROXY_CONFIG" "$work/draft.conf"
echo 'GATEWAY_BLOCK_CIDRS=203.0.113.10' >> "$work/draft.conf"
apm --config "$work/draft.conf" gateway diff | python3 -c '
import json,sys
diff = json.load(sys.stdin)
assert diff["rows"] == [dict(destination="203.0.113.10", before=["ISP #1","BLOCK"],
                             after=["BLOCK","BLOCK"], blocked=True)], diff'
apm gateway explain 203.0.113.10 --json | python3 -c '
import json,sys
r=json.load(sys.stdin)
assert r["tcp"]=="ISP #1" and r["udp"]=="BLOCK" and r["isp"]==1 and r["policyId"]'
apm gateway explain 203.0.113.10 | grep -F 'ISP #1'
apm gateway explain 203.0.113.20 | grep -F 'ISP #2'
expect_exit 10 ISP-8080
expect_exit 20 ISP-1080
apm gateway snapshot > "$work/pre-isp.json"
apm gateway probe-isp all
apm gateway snapshot | python3 -c '
import json,sys
before = json.load(open(sys.argv[1]))["isp"]
after = json.load(sys.stdin)["isp"]
assert after[0]["name"] == "ISP Test"
for n, (old, route) in enumerate(zip(before, after), 1):
    assert route["connected"] == 1 and route["active"] == 0 and not route["failed"]
    assert route["rx"] == old["rx"] > 0 and route["tx"] == old["tx"] > 0
    assert route["checks"][0]["ip"] == f"192.0.2.1{n}"
' "$work/pre-isp.json"
expect_exit 11 198.51.100.1
if datagram 10 2>/dev/null; then echo 'ISP UDP leak'; exit 1; fi
kill "$isp"
wait "$isp" || true
blocked 10
blocked 20
if apm gateway probe-isp 1; then exit 1; else [[ $? == 1 ]]; fi
apm gateway snapshot | python3 -c '
import json,sys
a,b=json.load(sys.stdin)["isp"]
assert a["failed"] == b["failed"] == 1
assert a["checks"][0]["ip"] is None and a["checks"][1]["ip"] == "192.0.2.11"
assert len(b["checks"]) == 1 and b["checks"][0]["ip"] == "192.0.2.12"
'
expect_exit 11 198.51.100.1
at "$gateway" nft flush chain inet apm_gateway isp_nat
blocked 10
apm gateway snapshot | python3 -c 'import json,sys; assert not json.load(sys.stdin)["policy"]["verified"]'
apm stop
wait "$manager" || true
manager=
blocked 10
echo 'OK: two ISP routes, HTTP auth, SOCKS5, forced VPN and closed fallback'
write_config direct tunnel 203.0.113.8/29 203.0.113.11/32
start_gateway
# Issue a second profile on the running gateway, then use its actual credentials.
cat > "$work/awg-in.conf" <<EOF
[Interface]
Address = 10.10.0.1/24, fd00:10::1/64
PrivateKey = $(< "$work/ingress.key")
ListenPort = 51820
[Peer]
PublicKey = $(< "$work/phone.pub")
AllowedIPs = 10.10.0.2/32, fd00:10::2/128
EOF
mkdir "$work/fail-set"
cat > "$work/fail-set/awg" <<EOF
#!/bin/bash
[[ "\$1" != set && "\$1" != addconf ]] || exit 1
exec "$(command -v awg)" "\$@"
EOF
chmod 700 "$work/fail-set/awg"
cp "$work/awg-in.conf" "$work/before"
if PATH="$work/fail-set:$PATH" apm create link failed > "$work/failed" 2> "$work/error"; then exit 1; fi
grep -q 'Ошибка awg set' "$work/error"
[[ ! -s "$work/failed" ]]
cmp "$work/awg-in.conf" "$work/before"
apm create link "Планшет" > "$work/profile"
if apm create link "планшет" >/dev/null 2>&1; then exit 1; fi
apm create link laptop > "$work/laptop"
grep -q '10.10.0.4/32, fd00:10::4/128' "$work/laptop"
[[ $(at "$gateway" awg show awg-in peers | wc -l) == 3 ]]
python3 -B - "$work" "$project" <<'PY'
import io
import json
from pathlib import Path
import sys
import qrcode

work = Path(sys.argv[1])
sys.path.insert(0, sys.argv[2] + '/lib')
from vpn_link import decode_link, find_awg, parse_conf

lines = (work / 'profile').read_text().splitlines(keepends=True)
link = next(line.strip() for line in lines if line.startswith('vpn://'))
qr = qrcode.QRCode(error_correction=qrcode.constants.ERROR_CORRECT_L)
qr.add_data(link, optimize=0)
output = io.StringIO()
qr.print_ascii(out=output, invert=True)
assert (work / 'profile').read_text().endswith(output.getvalue())
config = json.loads(find_awg(decode_link(link))['last_config'])['config']
fields = parse_conf(config)
assert fields['Address'] == '10.10.0.3/32, fd00:10::3/128'
assert fields['Endpoint'] == '100.64.0.2:51820'
assert fields['PrivateKey'] not in (work / 'awg-in.conf').read_text()
assert (work / 'ingress.key').read_text().strip() not in str(decode_link(link))
(work / 'tablet.conf').write_text(config)
PY
at "$phone" ip link add tablet type amneziawg
awg-quick strip "$work/tablet.conf" | at "$phone" awg setconf tablet /dev/stdin
at "$phone" ip addr add 10.10.0.3/32 dev tablet
at "$phone" ip link set tablet up
at "$phone" ip route add 203.0.113.20/32 dev tablet
expect_exit 20 198.51.100.1
apm devices > "$work/devices"
grep -Eq '^Планшет +10[.]10[.]0[.]3, fd00:10::3 +[0-9]{4}-.* +[1-9][0-9.]* [^ ]+ +[1-9][0-9.]* ' "$work/devices"
grep -Eq '^laptop .*никогда +0 Б +0 Б' "$work/devices"
grep -Fq '[вручную]' "$work/devices"
if grep -Eq 'vpn://|[A-Za-z0-9+/]{43}=' "$work/devices"; then exit 1; fi
apm devices adopt 10.10.0.2 "Main phone"
apm devices rename "Main phone" phone
if apm devices rename phone LAPTOP; then exit 1; fi
apm devices pause Планшет
blocked 20
expect_exit 10 192.0.2.1
# Paused peer stays out of the config that awg-quick passes to the kernel.
at "$gateway" ip link add test-persist type amneziawg
awg-quick strip "$work/awg-in.conf" | at "$gateway" awg setconf test-persist /dev/stdin
[[ $(at "$gateway" awg show test-persist peers | wc -l) == 2 ]]
at "$gateway" ip link del test-persist
apm devices rename Планшет tablet
apm devices --json > "$work/list.json"
python3 - "$work/list.json" <<'PY'
import json,sys
data=json.load(open(sys.argv[1]))
assert [d["name"] for d in data["devices"]] == ["phone","tablet","laptop"]
assert data["devices"][1]["paused"] and data["devices"][1]["rx"] is None
assert data["devices"][0]["handshake"] > 0
PY
apm create link spare > "$work/spare"
grep -q '10.10.0.5/32' "$work/spare"
apm devices pause spare
apm revoke link spare
# Reject an old browser action after the file changed.
if echo '{"action":"revoke","target":"tablet","revision":"outdated"}' | apm devices --request > "$work/stale"; then exit 1; fi
cp "$work/awg-in.conf" "$work/paused"
if PATH="$work/fail-set:$PATH" apm devices resume tablet; then exit 1; fi
cmp "$work/paused" "$work/awg-in.conf"
apm devices resume tablet
apm devices rename tablet Планшет
at "$phone" awg set tablet peer "$(< "$work/ingress.pub")" remove
awg-quick strip "$work/tablet.conf" | at "$phone" awg setconf tablet /dev/stdin
expect_exit 20 198.51.100.1
cp "$work/awg-in.conf" "$work/before"
if PATH="$work/fail-set:$PATH" apm revoke link Планшет 2> "$work/error"; then exit 1; fi
grep -q 'Ошибка awg set' "$work/error"
cmp "$work/awg-in.conf" "$work/before"
expect_exit 20 198.51.100.1
apm revoke link планшет
blocked 20
if apm revoke link Планшет >/dev/null 2>&1; then exit 1; fi
if apm revoke link вручную >/dev/null 2>&1; then exit 1; fi
apm devices > "$work/remaining"
grep -q '^laptop ' "$work/remaining"
if grep -q 'Планшет' "$work/remaining" "$work/awg-in.conf"; then exit 1; fi
[[ $(at "$gateway" awg show awg-in peers | wc -l) == 2 ]]
at "$phone" ip link del tablet
# Import a real gateway link on a client with a smaller local uplink.
(
    export AMNEZIA_PROXY_RUNTIME_DIR="$work/client-runtime" AMNEZIA_PROXY_STATE_DIR="$work/client-state"
    export AMNEZIA_PROXY_CACHE_DIR="$work/client-cache" AMNEZIA_PROXY_CONFIG="$work/client.conf"
    at "$phone" sysctl -qw 'net.ipv4.ping_group_range=0 0'
    at "$phone" ip link set wifi mtu 1400
    client=
    trap 'if [[ -n "$client" ]]; then kill "$client" 2>/dev/null || true; wait "$client" || true; fi' EXIT
    for status in confirmed unrouted; do
        routes=203.0.113.20
        if [[ "$status" == confirmed ]]; then routes+=,1.1.1.1; fi
        printf '%s\n' PROXY_ON=off WG_INTERFACE=laptop WG_MTU=adaptive "ALLOWED_IPS=$routes" \
            "VPN_LINK=$(grep '^vpn://' "$work/laptop")" > "$AMNEZIA_PROXY_CONFIG"
        nsenter --net="/proc/$phone/ns/net" "$project/apm" start > "$work/client.log" 2>&1 &
        client=$!
        for ((i=0;i<180;i++)); do
            if grep -Fq 'Система готова' "$work/client.log"; then break; fi
            kill -0 "$client" 2>/dev/null || break
            sleep .1
        done
        grep -Fq 'Система готова' "$work/client.log" || { cat "$work/client.log"; exit 1; }
        grep -Fx "MTU_RESULT=$status:1320" "$AMNEZIA_PROXY_RUNTIME_DIR/session.state"
        at "$phone" ip -o link show dev laptop | grep 'mtu 1320 '
        expect_exit 20 198.51.100.1
        at "$phone" "$project/apm" stop
        wait "$client" || true
        client=
    done
    at "$phone" ip link set wifi mtu 1500
)
expect_exit 20 198.51.100.1
echo 'OK: independent CLI profile, terminal QR, original peer and VPN exit'
at "$exit_node" ping -4 -q -I awg-vps -c 3 -W 1 10.20.0.2 >/dev/null
snapshot=$(apm status) || { echo "$snapshot" >&2; exit 1; }
grep -F 'Транзит: правила IPv4 загружены' <<< "$snapshot"
grep -F 'Принудительный VPN: правило активно' <<< "$snapshot"
[[ "$(apm gateway explain 203.0.113.10)" == *'→ DIRECT (обычный список,'* ]]
[[ "$(apm gateway explain 203.0.113.11)" == *'→ VPN (принудительный VPN,'* ]]
[[ "$(apm gateway explain 203.0.113.20)" == *'→ VPN (действие по умолчанию)' ]]
[[ "$(apm gateway explain 169.254.1.1)" == *'→ BLOCK (link-local'* ]]
if apm gateway explain 2001:db8::1 >/dev/null 2>&1; then exit 1; fi

SSL_CERT_FILE="$work/probe.crt" apm diagnose --watch 1 | grep -F 'DNS=OK  HTTPS=OK'
# Large IPv4 probes disappear while small echoes and application requests succeed.
at "$exit_node" nft -f - <<'EOF'
table ip test_df {
    chain forward {
        type filter hook forward priority 0; policy accept;
        iifname "awg-vps" ip daddr 1.1.1.1 ip protocol icmp ip length > 576 drop
    }
}
EOF
# Exercise iputils independently of the namespace's ping socket permissions.
at "$gateway" python3 -B - "$project/lib" <<'PYTHON'
import socket
import sys
sys.path.insert(0, sys.argv[1])
from gateway_diagnostics import system_echo

index = socket.if_nametoindex("awg-out")
assert isinstance(system_echo("awg-out", index, 84), float)
assert system_echo("awg-out", index, 1280) == "timeout"
PYTHON
SSL_CERT_FILE="$work/probe.crt" apm diagnose --watch 5 | grep -F 'нет ответа на крупные пакеты'
at "$exit_node" nft delete table ip test_df
apm gateway snapshot | python3 -c 'import json, sys; q=json.load(sys.stdin)["vpn"]["history"][0]["quality"]; assert q["sent"]>=2 and not q["lost"] and q["mtuStatus"]=="no-reply"'
at "$exit_node" nft -f - <<'EOF'
table ip test_probes {
    chain forward {
        type filter hook forward priority 0; policy accept;
        iifname "awg-vps" ip daddr { 1.1.1.1, 8.8.8.8 } drop
    }
}
EOF
SSL_CERT_FILE="$work/probe.crt" apm diagnose --watch 8 > "$work/watch.log" &
probe=$!
for ((attempt=0; attempt<80; attempt++)); do
    if grep -Fq 'DNS=таймаут  HTTPS=таймаут' "$work/watch.log"; then break; fi
    sleep .05
done
grep -F 'DNS=таймаут  HTTPS=таймаут' "$work/watch.log"
# The same HTTPS target remains reachable through the gateway host's WAN.
[[ "$(at "$gateway" curl -qfsS --noproxy '*' --max-time 2 --cacert "$work/probe.crt" \
    --resolve dns.google:443:8.8.8.8 https://dns.google/)" == 192.0.2.1 ]]
at "$exit_node" nft delete table ip test_probes
probe_result=0
wait "$probe" || probe_result=$?
probe=
[[ "$probe_result" == 1 ]]
grep -F 'DNS=OK  HTTPS=OK' "$work/watch.log"
history=$(apm gateway history)
[[ "$(grep -c 'Сбой:' <<< "$history")" == 2 ]]
[[ "$history" != *'до конца проверки'* ]]
apm gateway snapshot > "$work/snapshot.json"
python3 - "$work/snapshot.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    snapshot = json.load(source)
assert snapshot["phase"] == "ready"
assert len(snapshot["policyId"]) == 16
assert snapshot["policy"] == {"verified": True, "match": "direct", "default": "tunnel"}
assert snapshot["ingress"]["interface"] == "awg-in"
assert snapshot["wan"]["interface"] == "wan"
vpn = snapshot["vpn"]
assert vpn["routeVerified"] and vpn["handshake"] and vpn["link"]["mtu"] > 0
record = vpn["history"][0]
assert record["currentSession"]
quality = record["quality"]
assert quality["sent"] >= 2 and 0 < quality["lost"] < quality["sent"], quality
assert quality["rttMs"] is not None and quality["mtuStatus"] == "confirmed", quality
assert quality["samples"][0]["echo"] == "timeout"
assert quality["samples"][0]["dnsMs"] is None
assert quality["samples"][-1]["httpsMs"] is not None
assert quality["samples"][-1]["rxBps"] > 0
for probe in record["checks"].values():
    assert 0 < probe["ok"] < probe["total"]
    assert probe["incidents"][0]["recovered"] > probe["incidents"][0]["start"]
PY

expect_exit 10 192.0.2.1
expect_exit 11 198.51.100.1
expect_exit 20 198.51.100.1
[[ "$(datagram 10)" == 192.0.2.1 ]]
[[ "$(datagram 11)" == 198.51.100.1 ]]
[[ "$(datagram 20)" == 198.51.100.1 ]]
[[ "$(at "$gateway" curl -qfsS --noproxy '*' --max-time 2 http://203.0.113.11:8000/)" == 192.0.2.1 ]]
if at "$phone" ping -6 -q -c 1 -W 1 fd00:20::2 >/dev/null; then echo 'Обнаружен транзит IPv6' >&2; exit 1; fi

# Losing one forwarding rule must invalidate readiness even while VPN still carries traffic.
direct_handle=$(at "$gateway" nft -a list chain inet apm_gateway permit |
    awk '/meta mark 0x41504d02.*accept .*# handle/ {print $NF}')
at "$gateway" nft delete rule inet apm_gateway permit handle "$direct_handle"
apm gateway snapshot | python3 -c 'import json, sys; s = json.load(sys.stdin); assert s["phase"] == "ready" and not s["policy"]["verified"]'
blocked 10
expect_exit 11 198.51.100.1
at "$gateway" nft insert rule inet apm_gateway permit meta nfproto ipv4 iif awg-in oif wan meta mark 0x41504d02 counter accept
apm gateway snapshot | python3 -c 'import json, sys; assert json.load(sys.stdin)["policy"]["verified"]'

at "$gateway" ip link del awg-out
apm gateway snapshot | python3 -c 'import json, sys; vpn = json.load(sys.stdin)["vpn"]; assert not vpn["routeVerified"] and vpn["link"] is None'
expect_exit 10 192.0.2.1
blocked 11
blocked 20
apm stop
wait "$manager" || true
manager=
[[ -z "$(at "$gateway" ip -4 rule show pref 11001)" ]]
[[ -z "$(at "$gateway" ip -4 rule show pref 11002)" ]]
if apm gateway explain 203.0.113.10 >/dev/null 2>&1; then exit 1; fi
apm gateway history | grep -F 'Последний handshake'
blocked 10

write_config tunnel direct
echo 'GATEWAY_BLOCK_CIDRS=203.0.113.11/32' >> "$AMNEZIA_PROXY_CONFIG"
start_gateway
apm gateway explain 203.0.113.11 --json | python3 -c '
import json,sys
r=json.load(sys.stdin)
assert r["tcp"]==r["udp"]=="BLOCK" and r["prefix"]=="203.0.113.11"'

blocked 11
if datagram 11 2>/dev/null; then echo 'BLOCK UDP leak'; exit 1; fi
[[ "$(apm gateway explain 203.0.113.10)" == *'→ VPN (обычный список,'* ]]
[[ "$(apm gateway explain 203.0.113.20)" == *'→ DIRECT (действие по умолчанию)' ]]
expect_exit 10 198.51.100.1
expect_exit 20 192.0.2.1
at "$gateway" ip -4 rule del pref 11000
blocked 10
expect_exit 20 192.0.2.1
if apm status > "$work/status"; then echo 'Диагностика пропустила удалённое правило маршрутизации' >&2; exit 1; fi
grep -F 'Маршрут шлюза: FAIL' "$work/status"
block_handle=$(at "$gateway" nft -a list chain inet apm_gateway classify |
    awk '/ip daddr @blocked drop .*# handle/ {print $NF}')
at "$gateway" nft delete rule inet apm_gateway classify handle "$block_handle"
if apm gateway explain 203.0.113.11 >/dev/null 2>&1; then exit 1; fi
apm stop
wait "$manager" || true
manager=

write_config block tunnel
start_gateway
[[ "$(apm gateway explain 203.0.113.10)" == *'→ BLOCK (обычный список,'* ]]
blocked 10
expect_exit 20 198.51.100.1
kill -KILL "$manager"
wait "$manager" 2>/dev/null || true
manager=
for ((i=0;i<100;i++)); do
    [[ -e "$work/runtime/session.state" ]] || break
    sleep .1
done
blocked 20
apm cleanup --check
apm stop

write_config tunnel block
start_gateway
expect_exit 10 198.51.100.1
blocked 20
apm stop
wait "$manager" || true
manager=
blocked 10

write_config direct block
start_gateway
expect_exit 10 192.0.2.1
blocked 20
apm status | grep -F 'Транзит: правила IPv4 загружены'
at "$gateway" nft flush chain inet apm_gateway permit
apm gateway snapshot | python3 -c 'import json, sys; assert not json.load(sys.stdin)["policy"]["verified"]'
blocked 10
apm stop
wait "$manager" || true
manager=

printf '\nGATEWAY_CIDR_URLS=https://lists.example.test/networks\n' >> "$AMNEZIA_PROXY_CONFIG"
curl() { printf '203.0.113.0/24\nmalformed\n'; }
export -f curl
if at "$gateway" timeout 5 "$project/apm" start > "$work/invalid-list.log" 2>&1; then
    echo 'Шлюз принял список с невалидным префиксом' >&2
    exit 1
fi
grep -F 'содержит невалидный IPv4/CIDR' "$work/invalid-list.log"
blocked 10

write_config direct direct 203.0.113.10/32 '' https://lists.example.test/forced
curl() { :; }
export -f curl
if at "$gateway" timeout 5 "$project/apm" start > "$work/empty-list.log" 2>&1; then
    echo 'Шлюз принял пустой список принудительного VPN' >&2
    exit 1
fi
grep -F 'Не удалось подготовить список принудительного VPN' "$work/empty-list.log"
blocked 10

curl() { printf '203.0.113.10/32\n'; }
export -f curl
start_gateway
expect_exit 10 198.51.100.1
expect_exit 20 192.0.2.1
apm stop
wait "$manager" || true
manager=
blocked 10
echo 'OK: two AWG tunnels, policy explanation, pinned probes and recovery history, forced VPN, TCP/UDP, IPv6, link/rule loss, SIGKILL, stop and invalid lists'

# Compare kernel state across repeated full-tunnel teardown, including a
# missing device/table and a crash before awg-quick returns to the manager.
unset -f curl
write_config direct tunnel
sed -i '/^GATEWAY_/d' "$AMNEZIA_PROXY_CONFIG"
printf 'ALLOWED_IPS=0.0.0.0/0\nDIRECT_IPS=203.0.113.10\n' >> "$AMNEZIA_PROXY_CONFIG"
at "$gateway" sysctl -qw net.ipv4.conf.all.src_valid_mark=0
at "$gateway" ip -4 rule add pref 9000 table main suppress_prefixlength 0
at "$gateway" ip -6 rule add pref 9000 table main suppress_prefixlength 0
at "$gateway" ip -4 rule add pref 8999 fwmark 77 table main
snapshot_policy() {
    at "$gateway" ip -4 -N rule list
    at "$gateway" ip -6 -N rule list
    at "$gateway" ip -4 route list table all
    at "$gateway" nft -s list ruleset
    at "$gateway" sysctl net.ipv4.conf.all.src_valid_mark net.ipv4.ip_forward
}
snapshot_policy > "$work/before"
check_cleanup() {
    apm cleanup
    apm cleanup --check
    [[ ! -e "$work/runtime/awg-out.conf" ]]
    snapshot_policy > "$work/after"
    diff -u "$work/before" "$work/after"
}
start_gateway
at "$gateway" ip -4 route get 203.0.113.20 | grep 'dev awg-out'
at "$gateway" ip -4 route get 203.0.113.10 | grep 'dev wan'
apm stop
wait "$manager" || true
manager=
check_cleanup

# Refuse to take over another application's priority.
at "$gateway" ip -4 rule add pref 32765 lookup main
if apm start > "$work/conflict.log" 2>&1; then exit 1; fi
grep -F 'приоритеты полного VPN заняты' "$work/conflict.log"
at "$gateway" ip -4 rule del pref 32765 lookup main
check_cleanup

# A new fwmark user may rely on the global sysctl. Keep the owner record
# until a later cleanup is safe.
start_gateway
at "$gateway" ip -4 rule add pref 8998 fwmark 78 lookup main
if apm stop; then echo 'Ignored new fwmark user'; exit 1; fi
wait "$manager" || true
manager=
[[ -e "$work/runtime/full.owner" ]]
[[ $(at "$gateway" sysctl -n net.ipv4.conf.all.src_valid_mark) == 1 ]]
at "$gateway" ip -4 rule del pref 8998 fwmark 78 lookup main
check_cleanup

start_gateway
kill -KILL "$manager"
wait "$manager" 2>/dev/null || true
manager=
at "$gateway" ip link del awg-out
at "$gateway" nft delete table ip "$(awk 'NR == 1 {print $1}' "$work/runtime/full.owner")"
if apm cleanup --check; then echo 'Missing residual policy'; exit 1; fi
check_cleanup

sudo() {
    if [[ "$1" == -n ]]; then shift; fi
    if [[ "$1 $2" == 'awg-quick up' ]]; then return 1; fi
    "$@"
}
export -f sudo
if apm start > "$work/fail.log" 2>&1; then exit 1; fi
grep -F 'awg-quick up' "$work/fail.log"
[[ ! -e "$work/runtime/awg-out.conf" ]]
check_cleanup

sudo() {
    if [[ "$1" == -n ]]; then shift; fi
    "$@" || return 1
    if [[ "$1 $2" == 'awg-quick up' ]]; then
        touch "$AMNEZIA_PROXY_RUNTIME_DIR/up-done"
        sleep 1
    fi
}
export -f sudo
nsenter --net="/proc/$gateway/ns/net" "$project/apm" start > "$work/manager.log" 2>&1 &
manager=$!
for ((i=0;i<100;i++)); do
    [[ ! -e "$work/runtime/up-done" ]] || break
    sleep .05
done
[[ -e "$work/runtime/up-done" && ! -e "$work/runtime/tunnel.owner" ]]
kill -KILL "$manager"
wait "$manager" 2>/dev/null || true
manager=
sleep 1.2
check_cleanup
echo 'OK: full VPN cleanup preserves foreign policy and recovers interrupted up'

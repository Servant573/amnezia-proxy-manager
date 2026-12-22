#!/bin/bash
# Runs only in a fresh user/network namespace; never changes the host network.
set -euo pipefail
if [[ "${1:-}" == --container ]]; then
    [[ -f /.dockerenv ]] || { echo 'Container mode requires Docker' >&2; exit 1; }
elif [[ "${1:-}" != --inside ]]; then
    exec unshare --user --map-root-user --net bash "$0" --inside
elif [[ "$(readlink /proc/self/ns/net)" == "$(readlink /proc/1/ns/net)" ]]; then
    echo 'Refusing to run in host network namespace' >&2; exit 1;
fi
PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf -- "$TEST_TMP"' EXIT
export AMNEZIA_PROXY_RUNTIME_DIR="$TEST_TMP"
source "$PROJECT_ROOT/bin/amnezia-proxy"
LOG_FILE="$TEST_TMP/manager.log"
sudo() { [[ "$1" != -n ]] || shift; "$@"; }
WG_INTERFACE=vpn-audit
PROXY_CONNECT_HOST=198.18.0.1
PROXY_PORT=3128
ip link add vpn-audit type dummy
ip link add wan-audit type dummy
ip link set vpn-audit up
ip link set wan-audit up
ip addr add 198.18.0.2/24 dev vpn-audit
ip addr add 198.19.0.2/24 dev wan-audit
start_guard
table=$(<"$GUARD_FILE")
guard_is_active || { nft -j list table inet "$table"; echo 'Valid firewall not recognized'; exit 1; }
probe() { timeout 1 bash -c 'exec 3<>/dev/tcp/198.18.0.1/3128' 2>/dev/null || true; }
packets() { nft list table inet "$table" | sed -nE 's/.*counter packets ([0-9]+).*/\1/p'; }
probe
[[ "$(packets)" == 0 ]] || { echo 'VPN traffic blocked'; exit 1; }
ip route replace 198.18.0.1/32 dev wan-audit
probe
[[ "$(packets)" -gt 0 ]] || { echo 'Underlay traffic not blocked'; exit 1; }
before=$(packets)
ip link delete vpn-audit
ip link add vpn-audit type dummy
ip link set vpn-audit up
ip addr add 198.18.0.2/24 dev vpn-audit
ip route replace 198.18.0.1/32 dev vpn-audit
if guard_is_active; then echo 'Guard for replaced interface accepted'; exit 1; fi
probe
[[ "$(packets)" -gt "$before" ]] || { echo 'Replacement interface not blocked'; exit 1; }
nft flush chain inet "$table" output
if guard_is_active; then echo 'Empty firewall accepted'; exit 1; fi
nft delete table inet "$table"
status=0; guard_is_active || status=$?
[[ "$status" == 1 ]] || { echo 'Deleted table not classified as failure'; exit 1; }
stop_guard
[[ ! -e "$GUARD_FILE" ]] || exit 1
echo 'OK: kernel blocks underlay and replacement interface; permits VPN output'

# Verify the actual nft serialization, including queue zero and stale comments.
(
    ENDPOINT_CONNECT_HOST=198.51.100.1
    ENDPOINT_PORT=51820
    gateway_zapret2_listener() { return 0; }
    peer_a=$'peer-a\t198.51.100.1:51820'
    peer_b=$'peer-b\t198.51.100.2:51820'
    run_privileged() {
        case "$*" in
            "awg show $WG_INTERFACE listen-port") echo 40001 ;;
            "awg show $WG_INTERFACE endpoints") echo "$peers" ;;
            *) "$@" ;;
        esac
    }
    for GATEWAY_ZAPRET2_QUEUE in 0 200; do
        nft add table inet apm_gateway
        gateway_start_zapret2
        rules=$(nft -s -y -t list table inet apm_gateway)
        peers="$peer_a"
        gateway_zapret2_rules_ready "$rules"
        for peers in "" "$peer_b" "$peer_a"$'\n'"$peer_b" "$peer_b"$'\n'"$peer_a"; do
            if gateway_zapret2_rules_ready "$rules"; then echo 'Missing, wrong or multiple peers accepted'; exit 1; fi
        done
        peers="$peer_a"
        if gateway_zapret2_rules_ready "${rules/queue flags bypass to $GATEWAY_ZAPRET2_QUEUE /queue flags bypass to 201 }"; then
            echo 'Wrong NFQUEUE accepted with original comment'; exit 1
        fi
        if gateway_zapret2_rules_ready "${rules/udp dport 40001/udp dport 40002}"; then
            echo 'Wrong inbound port accepted'; exit 1
        fi
        nft delete table inet apm_gateway
    done
)

# Reproduce awg-quick full-tunnel policy routing using dummy interfaces.
WG_TMP_CONF="$TEST_TMP/full.conf"
printf 'AllowedIPs = 0.0.0.0/0\n' > "$WG_TMP_CONF"
ip -4 route add default dev wan-audit
ip -4 route add default dev vpn-audit table 51820
ip -4 rule add priority 100 not fwmark 51820 table 51820
ip -4 rule add priority 99 table main suppress_prefixlength 0
run_privileged() {
    if [[ "$*" == "awg show $WG_INTERFACE fwmark" ]]; then echo 0xca6c; else sudo -n timeout --kill-after=2 10 "$@"; fi
}
route=$(route_for_ipv4 192.0.2.10)
route_uses_interface "$route" vpn-audit || { echo 'Unmarked traffic missed full VPN'; exit 1; }
route=$(route_for_endpoint 192.0.2.10)
route_uses_interface "$route" wan-audit || { echo 'Marked endpoint missed underlay'; exit 1; }
ENDPOINT_IPS=192.0.2.10
verify_tunnel_routes >/dev/null

# DIRECT exceptions keep the per-destination main lookup and never fall into the VPN.
(
    ip link add direct-audit type dummy
    ip link set direct-audit up
    ip addr add 198.20.0.2/24 dev direct-audit
    ip -4 route add 203.0.113.0/32 dev direct-audit proto static
    original_routes=$(ip -4 route show table main)
    DIRECT_IPS=203.0.113.0/24
    boot=$(< /proc/sys/kernel/random/boot_id)
    guard="apm_direct_${UID}_${boot//-/}"
    # A failed awg-quick must already be guarded, even before tunnel ownership.
    if (
        SESSION_ID="$boot"
        WG_INTERFACE=vpn-failed
        ALLOWED_IPS=0.0.0.0/0
        generate_wg_config() { :; }
        awg-quick() {
            nft list table ip "$guard" > "$TEST_TMP/before-up"
            return 1
        }
        start_tunnel >/dev/null
    ); then echo 'Failed awg-quick accepted'; exit 1; fi
    grep -Fq 'oifname "vpn-failed"' "$TEST_TMP/before-up"
    stop_tunnel
    [[ ! -e "$DIRECT_RULES_FILE" ]]
    (
        SESSION_ID="$boot"
        start_full_policy() { :; }
        WG_INTERFACE=vpn-connected
        WG_TMP_CONF="$RUNTIME_DIR/$WG_INTERFACE.conf"
        ALLOWED_IPS=0.0.0.0/0
        PROXY_ON=0
        generate_wg_config() { printf 'AllowedIPs = 0.0.0.0/0\n' > "$WG_TMP_CONF"; }
        run_privileged() {
            case "$*" in
                "awg show $WG_INTERFACE fwmark") echo 0xca6c ;;
                "awg-quick down $WG_TMP_CONF") ip link delete "$WG_INTERFACE" ;;
                *) "$@" ;;
            esac
        }
        awg-quick() {
            ip link add "$WG_INTERFACE" type dummy
            ip link set "$WG_INTERFACE" up
            ip addr add 203.0.113.2/25 dev "$WG_INTERFACE"
            echo test > /dev/udp/203.0.113.50/53 2>/dev/null || true
        }
        if (interface_index() { return 1; }; start_tunnel >/dev/null); then
            echo 'Failed interface lookup accepted'; exit 1
        fi
        [[ ! -e "$TUNNEL_OWNER_FILE" ]]
        if (WG_INTERFACE=other; stop_tunnel >/dev/null); then echo 'Live unowned tunnel unguarded'; exit 1; fi
        nft list table ip "$guard" | grep -q 'counter packets 1 '
        ip link delete "$WG_INTERFACE"
        if (ip() { return 1; }; stop_tunnel >/dev/null); then echo 'Failed link inspection ignored'; exit 1; fi
        nft list table ip "$guard" >/dev/null
        stop_tunnel
        [[ ! -e "$DIRECT_RULES_FILE" ]]

        start_tunnel >/dev/null
        route_uses_interface "$(route_for_ipv4 203.0.113.50)" "$WG_INTERFACE"
        route_uses_interface "$(route_for_ipv4 203.0.113.150)" wan-audit
        echo test > /dev/udp/203.0.113.50/53 2>/dev/null || true
        echo test > /dev/udp/203.0.113.150/53
        nft list table ip "$guard" | grep -q 'counter packets 2 '
        stop_tunnel >/dev/null
        [[ ! -e "$DIRECT_RULES_FILE" && ! -e "$TUNNEL_OWNER_FILE" ]]
        if nft list table ip "$guard" &>/dev/null; then echo 'Stale DIRECT guard'; exit 1; fi
    )
    start_direct_rules "$boot"
    route_uses_interface "$(route_for_ipv4 203.0.113.0)" direct-audit
    route_uses_interface "$(route_for_ipv4 203.0.113.50)" wan-audit
    route_uses_interface "$(route_for_ipv4 203.0.114.50)" vpn-audit
    [[ "$(ip -4 route show table main)" == "$original_routes" ]]
    ip -4 route del default dev wan-audit
    if route_for_ipv4 203.0.113.50; then echo 'DIRECT fell back to the VPN' >&2; exit 1; fi
    ip -4 route add default dev wan-audit
    stop_direct_rules
    route_uses_interface "$(route_for_ipv4 203.0.113.50)" vpn-audit

    # A foreign rule arrives after planning and the next add fails.
    # Cleanup must remove only the first rule that APM managed to install.
    (
        run_privileged() {
            case "$*" in
                "awg show $WG_INTERFACE fwmark") echo 0xca6c ;;
                "ip -4 rule add pref 97 to $DIRECT_IPS lookup main protocol 243")
                    ip -4 rule add pref 97 to "$DIRECT_IPS" lookup main protocol static
                    return 1 ;;
                *) "$@" ;;
            esac
        }
        if start_direct_rules "$boot"; then echo 'Partial DIRECT install reported success' >&2; exit 1; fi
    )
    grep -Eq ' proto 243( |$)' <<< "$(ip -4 -N rule show pref 98 to "$DIRECT_IPS")"
    stop_direct_rules
    if grep -Eq ' proto 243( |$)' <<< "$(ip -4 -N rule show)"; then exit 1; fi
    grep -Eq ' proto static( |$)' <<< "$(ip -4 rule show pref 97 to "$DIRECT_IPS")"
    [[ "$(ip -4 route show table main)" == "$original_routes" ]]
    ip -4 rule del pref 97 to "$DIRECT_IPS" lookup main protocol static
    ip link del direct-audit
)
echo 'OK: DIRECT policy preserves per-destination routes and foreign rules during rollback'

ip -4 route replace default dev vpn-audit
if (verify_tunnel_routes >/dev/null 2>&1); then echo 'Full-mode endpoint loop accepted'; exit 1; fi
ip -4 rule delete priority 99
ip -4 rule delete priority 100
ip -4 route flush table 51820
ip -4 route delete default dev vpn-audit
echo 'OK: full VPN policy routing and marked endpoint loop checks passed'

# A local reply has a source address but no socket bound to the tunnel.
(
    SESSION_ID=$(cat /proc/sys/kernel/random/uuid)
    GATEWAY_INGRESS_IF=in-audit
    GATEWAY_WAN_IF=wan-audit
    GATEWAY_MATCH_ACTION=tunnel
    GATEWAY_DEFAULT_ACTION=tunnel
    VPN_ON=1
    ADDRESS=198.18.0.2/24,10.8.1.4/32
    ip link add in-audit type dummy
    ip link set in-audit up
    ip addr add 192.0.2.1/24 dev in-audit
    ip addr add 10.8.1.4/32 dev vpn-audit
    ip route add default dev wan-audit
    gateway_firewall | nft -f -
    gateway_prepare
    gateway_activate "" ""
    gateway_vpn_route >/dev/null
    for src in 198.18.0.2 10.8.1.4; do
        route_uses_interface "$(ip -4 route get 10.8.1.0 from "$src")" vpn-audit
    done
    route_uses_interface "$(ip -4 route get 10.8.1.0)" wan-audit
    route_uses_interface "$(ip -4 route get 10.8.1.0 from 192.0.2.5 iif in-audit mark 0x41504d02)" wan-audit
    ip -4 rule del pref 11002 from 10.8.1.4 iif lo lookup 28642 protocol 242
    ip -4 rule add pref 11002 from 10.8.1.4 iif lo lookup 28642 protocol static
    if gateway_vpn_route >/dev/null; then echo 'Missing APM reply rule accepted'; exit 1; fi
    ip link del vpn-audit
    stop_gateway
    [[ -z "$(gateway_reply_rules)" ]]
    ip -4 rule show pref 11002 | grep -q 'from 10.8.1.4'
    ip -4 rule del pref 11002 from 10.8.1.4 iif lo lookup 28642 protocol static
    ip link del in-audit
    ip route del default dev wan-audit
    nft delete table inet apm_gateway
)
echo 'OK: gateway replies use only tunnel sources and preserve foreign rules'

# IPv6 has a real route before blocking; failure cannot be attributed to an
# absent AAAA answer or absent IPv6 connectivity. Everything stays in this netns.
ip link set lo up
ip -6 addr add 2001:db8:1::2/64 dev wan-audit nodad
ip -6 route get 2001:db8:1::1 >/dev/null
probe6() {
    python3 -c 'import socket; s=socket.socket(socket.AF_INET6, socket.SOCK_DGRAM); s.sendto(b"audit", ("2001:db8:1::1", 3128))' 2>/dev/null
}
probe6 || { echo 'IPv6 baseline unavailable'; exit 1; }
nft add table ip6 audit_unrelated
BLOCK_IPV6=on
block_ipv6
ipv6_table=$(<"$IPV6_GUARD_FILE")
ipv6_block_active || { nft -n -j list table ip6 "$ipv6_table"; echo 'IPv6 rule not recognized'; exit 1; }
if probe6; then echo 'IPv6 bypassed block'; exit 1; fi
python3 -c '
import socket
with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as server:
    server.bind(("::1", 0)); server.settimeout(1)
    with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as client:
        client.sendto(b"loopback", server.getsockname())
    assert server.recv(100) == b"loopback"
'
BLOCK_IPV6=off
unblock_ipv6  # changing the config must not disable cleanup of an owned rule
probe6 || { echo 'IPv6 was not restored'; exit 1; }
nft list table ip6 audit_unrelated >/dev/null

# A killed installer leaves recoverable protection, not a silently open path.
BLOCK_IPV6=on
(
    block_ipv6 >/dev/null
    kill -KILL "$BASHPID"
) &
installer=$!
result=0; wait "$installer" 2>/dev/null || result=$?
[[ "$result" == 137 ]] || exit 1
ipv6_block_active
if probe6; then echo 'SIGKILL removed IPv6 protection'; exit 1; fi
ipv6_table=$(<"$IPV6_GUARD_FILE")
nft flush chain ip6 "$ipv6_table" output
if ipv6_block_active; then echo 'Empty IPv6 table accepted'; exit 1; fi
unblock_ipv6
probe6
BLOCK_IPV6=off
block_ipv6
[[ ! -e "$IPV6_GUARD_FILE" ]] || exit 1
nft list table ip6 audit_unrelated >/dev/null
echo 'OK: IPv6 REJECT, loopback, SIGKILL recovery, opt-out and unrelated rules verified'

#!/bin/bash
set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="${PROJECT_ROOT}/bin/amnezia-proxy"
LAUNCHER="${PROJECT_ROOT}/amnezia-proxy-manager"
TEST_TMP=$(mktemp -d)
trap 'rm -rf -- "$TEST_TMP"' EXIT

export AMNEZIA_PROXY_RUNTIME_DIR="${TEST_TMP}/runtime"
export AMNEZIA_PROXY_STATE_DIR="${TEST_TMP}/state"
export AMNEZIA_PROXY_CACHE_DIR="${TEST_TMP}/cache"
export AMNEZIA_PROXY_CONFIG="${TEST_TMP}/config"
export NO_COLOR=1

# shellcheck source=../bin/amnezia-proxy
source "$SCRIPT"
init_paths

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    local expected="$1" actual="$2" message="$3"
    [[ "$actual" == "$expected" ]] || fail "$message: ожидалось '$expected', получено '$actual'"
}

assert_file_missing() {
    [[ ! -e "$1" ]] || fail "файл не должен существовать: $1"
}

assert_eq "value with spaces" "$(trim '  value with spaces  ')" "trim"
assert_eq "quoted value" "$(strip_quotes '"quoted value"')" "двойные кавычки"
assert_eq "quoted value" "$(strip_quotes "'quoted value'")" "одинарные кавычки"
is_ipv4 "203.0.113.7" || fail "валидный IPv4 отклонён"
is_ipv4 "999.0.0.1" && fail "невалидный IPv4 принят"
is_ipv4_cidr "203.0.113.0/24" || fail "валидный CIDR отклонён"
is_ipv4_cidr "203.0.113.0/42" && fail "невалидная маска CIDR принята"

printf '%s\n' \
    'WG_INTERFACE=amn-test' \
    'PRIVATE_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' \
    'ADDRESS=10.0.0.2/32' \
    'PUBLIC_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' \
    'PRESHARED_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' \
    'ENDPOINT=198.51.100.1:51820' \
    'PROXY_STRING="203.0.113.1:3128:user:pa:ss"' \
    'WG_MTU=1280' \
    'IPLIST_URLS=' > "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"

load_config >/dev/null
assert_eq "1280" "$WG_MTU" "WG_MTU из конфига"
assert_eq "pa:ss" "$PROXY_PASS" "двоеточие в пароле"
assert_eq "amn-test" "$WG_INTERFACE" "имя интерфейса"

(
    gateway="$TEST_TMP/zapret-gateway.conf"
    cp "$CONFIG_FILE" "$gateway"
    printf '%s\n' GATEWAY_ON=on PROXY_ON=off GATEWAY_INGRESS_IF=awg-in GATEWAY_WAN_IF=eth0 \
        GATEWAY_MATCH_ACTION=tunnel GATEWAY_DEFAULT_ACTION=tunnel GATEWAY_ZAPRET2_QUEUE=0 >> "$gateway"
    CONFIG_FILE="$gateway"
    load_config >/dev/null
    generate_wg_config >/dev/null
    grep -Fxq 'PersistentKeepalive = 0' "$WG_TMP_CONF" || fail 'AWG может отправить handshake до подключения очереди'
    assert_eq 25 "$PERSISTENTKEEPALIVE" 'настройка keepalive сохранена для vpn_wait_connected'
    rm "$WG_TMP_CONF"
    session_write ready
    unset GATEWAY_ZAPRET2_QUEUE
    session_load || fail 'не прочитана сессия с очередью запущенного шлюза'
    assert_eq 0 "$GATEWAY_ZAPRET2_QUEUE" 'очередь NFQUEUE 0 сохранена'
    rm "$SESSION_FILE"
    printf 'DIRECT_IPS=192.0.2.1\n' >> "$gateway"
    if (load_config) >/dev/null 2>&1; then fail 'DIRECT_IPS принят в режиме шлюза'; fi
    sed -i '/^DIRECT_IPS=/d' "$gateway"

    ENDPOINT_CONNECT_HOST=198.51.100.1
    ENDPOINT_PORT=51820
    gateway_zapret2_listener() { return "${listener_status:-0}"; }
    run_privileged() {
        case "$1" in
            awg) echo 40001 ;;
            nft) cat > "$TEST_TMP/zapret-rules" ;;
            *) fail "неожиданная команда: $*" ;;
        esac
    }
    listener_status=1
    gateway_start_zapret2 >/dev/null && fail 'принята очередь без слушателя'
    assert_file_missing "$TEST_TMP/zapret-rules"
    listener_status=0
    gateway_start_zapret2
    grep -Fq 'hook output' "$TEST_TMP/zapret-rules"
    grep -Fq 'hook input' "$TEST_TMP/zapret-rules"
    grep -Fq 'ip daddr 198.51.100.1 udp sport 40001 udp dport 51820' "$TEST_TMP/zapret-rules"
    grep -Fq 'ip saddr 198.51.100.1 udp sport 51820 udp dport 40001' "$TEST_TMP/zapret-rules"
    assert_eq 2 "$(grep -cF 'meta mark & 0x40000000 == 0x00000000 counter queue flags bypass to 0' "$TEST_TMP/zapret-rules")" 'отбор обоих направлений'
    sed -i 's/GATEWAY_ZAPRET2_QUEUE=0/GATEWAY_ZAPRET2_QUEUE=65536/' "$gateway"
    if (load_config) >/dev/null; then fail 'принят номер NFQUEUE вне диапазона'; fi
    sed -i 's/GATEWAY_ZAPRET2_QUEUE=65536/GATEWAY_ZAPRET2_QUEUE=200/;s/GATEWAY_ON=on/GATEWAY_ON=off/' "$gateway"
    if (load_config) >/dev/null; then fail 'принят профиль zapret2 вне режима шлюза'; fi
)

DNS="1.1.1.1"
ALLOWED_IPS="203.0.113.1/32"
generate_wg_config >/dev/null
grep -q '^MTU = 1280$' "$WG_TMP_CONF" || fail "WG_MTU не попал во временный конфиг"
grep -q '^DNS = 1.1.1.1$' "$WG_TMP_CONF" || fail "DNS не попал во временный конфиг"

WG_MTU=auto
generate_wg_config >/dev/null
if grep -q '^MTU = ' "$WG_TMP_CONF"; then
    fail "WG_MTU=auto должен оставить расчёт MTU awg-quick"
fi
WG_MTU=1280

PROXY_CONNECT_HOST=203.0.113.77
PROXY_MAXSEG=1350
threeproxy_version() { echo 0.9.6; }
generate_proxy_config
grep -q '^timeouts 1 5 30 60 180 1800 15 60 15 5$' "$PROXY_CFG" || fail "неполный набор timeout 3proxy"
grep -q '^parent 1000 http 203.0.113.77 ' "$PROXY_CFG" || fail "HTTP parent не закреплён за IPv4"
grep -q '^fakeresolve$' "$PROXY_CFG" || fail "SOCKS DNS не переведён на upstream"
grep -q '^allow \* 127.0.0.1 \* \* CONNECT$' "$PROXY_CFG" || fail "SOCKS должен разрешать только TCP CONNECT"
grep -q '^parent 1000 connect+ 203.0.113.77 ' "$PROXY_CFG" || fail "SOCKS не использует CONNECT+ parent"
grep -q '^maxseg 1350$' "$PROXY_CFG" || fail "PROXY_MAXSEG не попал в конфиг"
PROXY_MAXSEG=""
threeproxy_version_at_least 0 9 6 || fail "сравнение версии 3proxy отклонило равную версию"
threeproxy_version_at_least 0 9 7 && fail "сравнение версии 3proxy приняло старую версию"

ss() { printf '%s\n' 'LISTEN 0 128 127.0.0.1:8081 0.0.0.0:*'; }
is_tcp_port_listening 8081 || fail "listening HTTP-порт не обнаружен"
is_tcp_port_listening 8080 && fail "свободный SOCKS-порт принят за занятый"
unset -f ss

MOCK_BIN="${TEST_TMP}/mock-bin"
mkdir -p "$MOCK_BIN"
printf '%s\n' \
    '#!/bin/bash' \
    'printf "203.0.113.10 STREAM host\\n203.0.113.11 STREAM host\\n203.0.113.10 STREAM host\\n"' \
    > "${MOCK_BIN}/getent"
chmod 755 "${MOCK_BIN}/getent"
assert_eq "203.0.113.10 203.0.113.11" "$(PATH="${MOCK_BIN}:${PATH}" resolve_ipv4_host proxy.test)" "резолвинг hostname"

curl() {
    printf '%s\n' '198.51.100.0/24' '999.1.1.1/24' '192.0.2.0/99' ' # comment'
}
PROXY_IPS="203.0.113.10 203.0.113.11"
IPLIST_URLS="https://lists.example.test/ipv4"
build_allowed_ips >/dev/null
[[ ",$ALLOWED_IPS," == *",203.0.113.10/31,"* ]] || fail "IPv4 прокси не объединены в AllowedIPs"
[[ ",$ALLOWED_IPS," == *",1.1.1.1/32,"* ]] || fail "туннельный DNS не добавлен в AllowedIPs"
[[ ",$ALLOWED_IPS," == *",198.51.100.0/24,"* ]] || fail "валидный CIDR списка потерян"
[[ "$ALLOWED_IPS" != *"999.1.1.1"* ]] || fail "невалидный IPv4 попал в AllowedIPs"
[[ "$ALLOWED_IPS" != *"/99"* ]] || fail "невалидная маска попала в AllowedIPs"
unset -f curl

# DIRECT_IPS: нормализация и вычитание из выборочного туннеля.
(
    PROXY_IPS=""
    DIRECT_IPS="192.0.2.1, 198.51.100.0/24"
    ALLOWED_IPS=""
    IPLIST_URLS=""
    DNS=""
    normalize_direct_ips
    build_allowed_ips "" >/dev/null
    assert_eq "0.0.0.0/0" "$ALLOWED_IPS" "полный туннель сохраняет 0.0.0.0/0 при DIRECT_IPS"
    assert_eq "192.0.2.1/32,198.51.100.0/24" "$DIRECT_IPS" "DIRECT_IPS нормализован"
)
(
    PROXY_IPS=""
    DIRECT_IPS="192.0.2.128/25"
    ALLOWED_IPS="192.0.2.0/24,198.51.100.0/24"
    IPLIST_URLS=""
    DNS=""
    build_allowed_ips "" >/dev/null
    assert_eq "192.0.2.0/25,198.51.100.0/24" "$ALLOWED_IPS" "DIRECT_IPS исключён из AllowedIPs"
)
if (
    PROXY_IPS=""; DIRECT_IPS="192.0.2.0/24"; ALLOWED_IPS="192.0.2.0/24"; IPLIST_URLS=""; DNS=""
    build_allowed_ips "" >/dev/null 2>&1
); then
    fail "пустой AllowedIPs после DIRECT_IPS принят"
fi
if (
    PROXY_IPS=""; DIRECT_IPS="203.0.113.0/24"; ALLOWED_IPS="198.51.100.0/24"; IPLIST_URLS=""; DNS=""
    build_allowed_ips "203.0.113.10" >/dev/null 2>&1
); then
    fail "пересечение DIRECT_IPS с upstream принято"
fi
WG_INTERFACE=amn-test
PROXY_CONNECT_HOST=203.0.113.10
ENDPOINT_IPS="192.0.2.10"
route_for_ipv4() {
    case "$1" in
        192.0.2.10) echo "192.0.2.10 via 192.0.2.1 dev eth0" ;;
        *) echo "$1 dev amn-test" ;;
    esac
}
verify_tunnel_routes >/dev/null
underlay_mtu_for_ipv4() { echo 1500; }
assert_eq "1420" "$(recommended_awg_mtu)" "автоматическая рекомендация MTU"

route_for_ipv4() { echo "$1 dev amn-test"; }
if (verify_tunnel_routes >/dev/null 2>&1); then
    fail "VPN-петля endpoint не обнаружена"
fi

log INFO "plain log" >/dev/null
if LC_ALL=C grep -q $'\033' "$LOG_FILE"; then
    fail "ANSI-последовательность попала в лог-файл"
fi

printf '%s\n' "$$" > "$PID_FILE"
if is_proxy_running; then
    fail "посторонний PID распознан как 3proxy"
fi

CONFIG_FILE="${TEST_TMP}/missing-config"
status_output=""
if status_output=$(do_status 2>&1); then
    fail "status без конфига должен возвращать ошибку"
fi
[[ "$status_output" == *"Конфиг: НЕ НАЙДЕН"* ]] || fail "status не объяснил отсутствие конфига"

assert_eq "apm ${VERSION}" "$(main --version)" "версия CLI"
assert_eq "apm ${VERSION}" "$("$LAUNCHER" --version)" "совместимый launcher"
main --help | grep -q 'diagnose' || fail "в help отсутствует diagnose"
main --help | grep -q 'logs' || fail "в help отсутствует logs"

tail() { printf '%s\n' "$*" > "${TEST_TMP}/tail.args"; }
logs_output=$(main logs)
[[ "$logs_output" == *"$LOG_FILE"* && "$logs_output" == *"$PROXY_LOG_FILE"* && "$logs_output" == *"$SANDBOX_LOG_FILE"* ]] \
    || fail "logs не показал пути файлов"
assert_eq "-n 100 -F -- $LOG_FILE $PROXY_LOG_FILE $SANDBOX_LOG_FILE" "$(cat "${TEST_TMP}/tail.args")" \
    "аргументы tail для logs"
[[ -f "$PROXY_LOG_FILE" && "$(stat -c %a "$PROXY_LOG_FILE")" == 600 ]] \
    || fail "logs не подготовил приватный лог 3proxy"
[[ -f "$SANDBOX_LOG_FILE" && "$(stat -c %a "$SANDBOX_LOG_FILE")" == 600 ]] \
    || fail "logs не подготовил приватный лог sandbox"
unset -f tail

# A dangling log symlink must not create or overwrite its target.
ln -s "${TEST_TMP}/must-not-create" "${TEST_TMP}/dangling-log"
if prepare_log_for_follow "${TEST_TMP}/dangling-log"; then
    fail "prepare_log_for_follow принял dangling symlink"
fi
[[ ! -e "${TEST_TMP}/must-not-create" ]] || fail "log preparation записал через symlink"

printf 'keep\n' > "${TEST_TMP}/hardlink-source"
ln "${TEST_TMP}/hardlink-source" "${TEST_TMP}/hardlink-log"
if prepare_log_for_follow "${TEST_TMP}/hardlink-log"; then
    fail "prepare_log_for_follow принял hardlink"
fi
[[ "$(cat "${TEST_TMP}/hardlink-source")" == keep ]] || fail "log preparation повредил hardlink target"

custom_status=""
if custom_status=$(main --config "${TEST_TMP}/explicit-config" status 2>&1); then
    fail "status с отсутствующим --config должен возвращать ошибку"
fi
[[ "$custom_status" == *"${TEST_TMP}/explicit-config"* ]] || fail "--config не переопределил путь"

# Проверяем XDG-пути; файлы прежнего расположения не выбираются автоматически.
XDG_RESULT=$(env -u AMNEZIA_PROXY_CONFIG \
    -u AMNEZIA_PROXY_RUNTIME_DIR \
    -u AMNEZIA_PROXY_STATE_DIR \
    -u AMNEZIA_PROXY_CACHE_DIR \
    -u XDG_CONFIG_HOME \
    -u XDG_CACHE_HOME \
    -u XDG_STATE_HOME \
    -u XDG_RUNTIME_DIR \
    HOME="${TEST_TMP}/xdg-home" \
    bash -c 'source "$1"; printf "%s|%s|%s|%s" "$CONFIG_FILE" "$STATE_DIR" "$CACHE_DIR" "$RUNTIME_DIR"' \
    _ "$SCRIPT")
assert_eq "${TEST_TMP}/xdg-home/.config/amnezia-proxy-manager/config|${TEST_TMP}/xdg-home/.local/state/amnezia-proxy-manager|${TEST_TMP}/xdg-home/.cache/amnezia-proxy-manager|/tmp/amnezia-proxy-manager-${UID}" \
    "$XDG_RESULT" "XDG-пути по умолчанию"

passwd_home=$(getent passwd "$UID" | cut -d: -f6)
CONFIG_RESULT=$(env -u HOME -u AMNEZIA_PROXY_CONFIG -u XDG_CONFIG_HOME \
    bash -c 'source "$1"; printf "%s|%s" "$(printenv HOME)" "$CONFIG_FILE"' \
    _ "$SCRIPT")
assert_eq "$passwd_home|$passwd_home/.config/amnezia-proxy-manager/config" "$CONFIG_RESULT" \
    "CLI без HOME использует домашний каталог по UID"

mkdir -p "${TEST_TMP}/legacy-home"
touch "${TEST_TMP}/legacy-home/.amnezia-proxy.conf"
CONFIG_RESULT=$(env -u AMNEZIA_PROXY_CONFIG \
    -u XDG_CONFIG_HOME \
    HOME="${TEST_TMP}/legacy-home" \
    bash -c 'source "$1"; printf "%s" "$CONFIG_FILE"' \
    _ "$SCRIPT")
assert_eq "${TEST_TMP}/legacy-home/.config/amnezia-proxy-manager/config" "$CONFIG_RESULT" "старый конфиг не используется"

# Проверяем, что TERM завершает foreground-цикл, вызывает cleanup и удаляет PID.
LIFECYCLE_RUNTIME="${TEST_TMP}/lifecycle"
AMNEZIA_PROXY_RUNTIME_DIR="$LIFECYCLE_RUNTIME" \
AMNEZIA_PROXY_STATE_DIR="${TEST_TMP}/lifecycle-state" \
AMNEZIA_PROXY_CACHE_DIR="${TEST_TMP}/lifecycle-cache" \
AMNEZIA_PROXY_CONFIG="${TEST_TMP}/unused" \
bash -c '
    set -euo pipefail
    source "$1"
    init_paths
    do_start() { CONFIG_LOADED=1; TUNNEL_OWNED=1; }
    stop_tunnel() { printf cleanup > "$RUNTIME_DIR/cleaned"; }
    log() { :; }
    run_manager
' _ "$SCRIPT" &
manager_process=$!

for (( attempt=0; attempt<50; attempt++ )); do
    [[ -f "${LIFECYCLE_RUNTIME}/manager.pid" ]] && break
    sleep 0.05
done
[[ -f "${LIFECYCLE_RUNTIME}/manager.pid" ]] || fail "manager.pid не создан"
kill -TERM "$manager_process"
set +e
wait "$manager_process"
manager_status=$?
set -e
assert_eq "143" "$manager_status" "код завершения по TERM"
[[ -f "${LIFECYCLE_RUNTIME}/cleaned" ]] || fail "cleanup не вызван"
assert_file_missing "${LIFECYCLE_RUNTIME}/manager.pid"

# TERM during an external startup step is acted on after ownership is recorded.
AMNEZIA_PROXY_RUNTIME_DIR="${TEST_TMP}/startup-runtime" \
AMNEZIA_PROXY_STATE_DIR="${TEST_TMP}/startup-state" \
AMNEZIA_PROXY_CACHE_DIR="${TEST_TMP}/startup-cache" \
bash -c '
    source "$1"
    init_paths
    do_start() {
        CONFIG_LOADED=1
        touch "$RUNTIME_DIR/starting"
        sleep 0.5
        TUNNEL_OWNED=1
    }
    stop_tunnel() { touch "$RUNTIME_DIR/cleaned"; }
    log() { :; }
    run_manager
' _ "$SCRIPT" &
startup_process=$!
for (( attempt=0; attempt<50; attempt++ )); do
    [[ -f "${TEST_TMP}/startup-runtime/starting" ]] && break
    sleep 0.02
done
kill -TERM "$startup_process"
startup_status=0
wait "$startup_process" || startup_status=$?
assert_eq 143 "$startup_status" "TERM during startup"
[[ -f "${TEST_TMP}/startup-runtime/cleaned" ]] || fail "startup resource ownership was lost on TERM"
assert_file_missing "${TEST_TMP}/startup-runtime/manager.pid"

# VPN_LINK: туннель настраивается из ссылки vpn://, ручные VPN-поля игнорируются.
VPRIV="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
VPUB="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE="
VPSK="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAI="
make_vpn_link() {
    python3 - "$1" "${2:-1280}" "${3:-legacy}" <<'PY'
import sys, json, base64, zlib, struct
mode, mtu, version = sys.argv[1:]
priv = base64.b64encode(b"\x00" * 31 + b"\x00").decode()
pub = base64.b64encode(b"\x00" * 31 + b"\x01").decode()
psk = base64.b64encode(b"\x00" * 31 + b"\x02").decode()
container = "amnezia-awg"
awg = {
    "Jc": "6", "Jmin": "10", "Jmax": "50",
    "S1": "17", "S2": "134", "S3": "46", "S4": "1",
    "H1": "1", "H2": "2", "H3": "3", "H4": "4",
    "port": "51820",
}
client = {
    "client_priv_key": priv, "server_pub_key": pub, "psk_key": psk,
    "client_ip": "10.8.0.2", "allowed_ips": ["0.0.0.0/0", "::/0"],
    "hostName": "198.51.100.1", "port": 51820, "persistent_keep_alive": "25",
}
native = ""
if version in ("3.1", "bool"):
    container = "amnezia-awg2"
    awg.update(protocol_version="3.1", S4="12", RandomTrailers="off", DisableCookies="on")
    client.update(
        HeaderProtectionKey=base64.b64encode(b"\xff" * 32).decode(),
        RandomTrailers="1", RekeyAfterTime="100-120", RekeyTimeout="3-7",
        RejectAfterTime="150-180", KeepaliveTimeout="5-15", MaxHandshakeAttempts="15-20",
    )
    native = "ContentPaddingAddition = 12-36\n"
if version == "bool":
    client["RandomTrailers"] = False
    awg["DisableCookies"] = True
if mtu == "native":
    native += "MTU = 1376\n"
else:
    client["mtu"] = mtu
client["config"] = f"""[Interface]
Address = 10.8.0.2/32
PrivateKey = {priv}
{native}
[Peer]
PublicKey = {pub}
PresharedKey = {psk}
Endpoint = 198.51.100.1:51820
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
"""
awg["last_config"] = json.dumps(client)
cfg = {
    "containers": [{"container": container, "awg": awg}],
    "defaultContainer": container,
    "dns1": "1.1.1.1", "dns2": "1.0.0.1",
}
raw = json.dumps(cfg).encode()
payload = struct.pack(">I", len(raw)) + zlib.compress(raw) if mode == "compressed" else raw
print("vpn://" + base64.urlsafe_b64encode(payload).decode().rstrip("="))
PY
}
VPN_COMPRESSED=$(make_vpn_link compressed 1280 3.1)
VPN_PLAIN=$(make_vpn_link plain)

printf '%s\n' \
    'WG_INTERFACE=amn-test' \
    'VPN_LINK='"$VPN_COMPRESSED" \
    'PRIVATE_KEY='"$VPSK" \
    'ADDRESS=10.9.9.9/32' \
    'PUBLIC_KEY='"$VPSK" \
    'PRESHARED_KEY=' \
    'ENDPOINT=203.0.113.99:51820' \
    'DNS=8.8.8.8' \
    'WG_MTU=auto' \
    'PERSISTENTKEEPALIVE=15' \
    'ALLOWED_IPS=192.0.2.0/24' \
    'PROXY_STRING=203.0.113.1:3128:user:pa:ss' > "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"
load_config >/dev/null
assert_eq "$VPRIV" "$PRIVATE_KEY" "VPN_LINK PRIVATE_KEY"
assert_eq "$VPUB" "$PUBLIC_KEY" "VPN_LINK PUBLIC_KEY"
assert_eq "$VPSK" "$PRESHARED_KEY" "VPN_LINK PRESHARED_KEY"
assert_eq "10.8.0.2/32" "$ADDRESS" "VPN_LINK ADDRESS"
assert_eq "198.51.100.1:51820" "$ENDPOINT" "VPN_LINK ENDPOINT"
# Jc is populated dynamically by load_config from VPN_LINK.
# shellcheck disable=SC2154
assert_eq "6" "$Jc" "VPN_LINK Jc"
assert_eq "17" "$S1" "VPN_LINK S1"
assert_eq "192.0.2.0/24" "$ALLOWED_IPS" "VPN_LINK не переопределяет ALLOWED_IPS"
assert_eq "8.8.8.8" "$DNS" "VPN_LINK не переопределяет DNS"
assert_eq "auto" "$WG_MTU" "VPN_LINK не переопределяет WG_MTU"
assert_eq "15" "$PERSISTENTKEEPALIVE" "VPN_LINK не переопределяет PERSISTENTKEEPALIVE"
generate_wg_config >/dev/null
for line in \
    'HeaderProtectionKey = //////////////////////////////////////////8=' \
    'ContentPaddingAddition = 12-36' \
    'RandomTrailers = 1' \
    'DisableCookies = on' \
    'RekeyAfterTime = 100-120' \
    'RekeyTimeout = 3-7' \
    'RejectAfterTime = 150-180' \
    'KeepaliveTimeout = 5-15' \
    'MaxHandshakeAttempts = 15-20'; do
    grep -Fqx "$line" "$WG_TMP_CONF" || fail "параметр 3.1 не попал во временный конфиг: $line"
done
rm -f -- "$WG_TMP_CONF"

(
    printf '%s\n' WG_INTERFACE=amn-test PROXY_ON=off "VPN_LINK=$(make_vpn_link compressed 1280 bool)" > "$CONFIG_FILE"
    load_config >/dev/null
    generate_wg_config >/dev/null
    grep -Fxq 'RandomTrailers = 0' "$WG_TMP_CONF" || fail 'JSON false потерян'
    grep -Fxq 'DisableCookies = 1' "$WG_TMP_CONF" || fail 'JSON true потерян'
    rm -f -- "$WG_TMP_CONF"
)

printf '%s\n' \
    'WG_INTERFACE=amn-test' \
    'VPN_LINK='"$VPN_PLAIN" \
    'ContentPaddingAddition=12-36' \
    'PROXY_STRING=203.0.113.1:3128:user:pa:ss' > "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"
load_config >/dev/null
assert_eq "$VPRIV" "$PRIVATE_KEY" "VPN_LINK (plain) PRIVATE_KEY"
assert_eq "198.51.100.1:51820" "$ENDPOINT" "VPN_LINK (plain) ENDPOINT"
assert_eq "1280" "$WG_MTU" "VPN_LINK задаёт MTU по умолчанию"
ALLOWED_IPS=0.0.0.0/0 generate_wg_config >/dev/null
grep -q '^MTU = 1280$' "$WG_TMP_CONF" || fail "MTU из VPN_LINK не попал во временный конфиг"
grep -Fxq 'S4 = 1' "$WG_TMP_CONF" || fail "изменился S4 старого профиля"
if grep -Eq '^(HeaderProtectionKey|ContentPaddingAddition|RandomTrailers|DisableCookies|RekeyAfterTime|RekeyTimeout|RejectAfterTime|KeepaliveTimeout|MaxHandshakeAttempts) =' "$WG_TMP_CONF"; then
    fail "в старый профиль попали поля AmneziaWG 3.1"
fi
rm -f -- "$WG_TMP_CONF"

printf '%s\n' 'WG_MTU=1390' >> "$CONFIG_FILE"
load_config >/dev/null
assert_eq "1390" "$WG_MTU" "явный MTU имеет приоритет над VPN_LINK"

for mode in profile auto adaptive; do
    printf '%s\n' WG_INTERFACE=amn-test PROXY_ON=off "VPN_LINK=$VPN_PLAIN" "WG_MTU=$mode" > "$CONFIG_FILE"
    load_config >/dev/null
    assert_eq "$mode" "$WG_MTU" "режим MTU"
    assert_eq 1280 "$WG_PROFILE_MTU" "предел профиля"
    generate_wg_config >/dev/null
    if [[ "$mode" == profile ]]; then
        grep -Fxq 'MTU = 1280' "$WG_TMP_CONF" || fail 'profile не применил MTU ссылки'
    elif grep -q '^MTU =' "$WG_TMP_CONF"; then
        fail "$mode должен начать с расчёта awg-quick"
    fi
    rm -f -- "$WG_TMP_CONF"
done

for mtu_source in native 0; do
    printf '%s\n' 'WG_INTERFACE=amn-test' "VPN_LINK=$(make_vpn_link plain "$mtu_source")" \
        'PROXY_STRING=203.0.113.1:3128:user:pa:ss' > "$CONFIG_FILE"
    load_config >/dev/null
    if [[ "$mtu_source" == native ]]; then
        assert_eq "1376" "$WG_MTU" "VPN_LINK использует MTU нативного конфига"
    else
        assert_eq "auto" "$WG_MTU" "VPN_LINK с MTU вне диапазона оставляет auto"
    fi
done

printf '%s\n' \
    'WG_INTERFACE=amn-test' \
    'VPN_LINK=vpn://aGVsbG8=' \
    'PROXY_STRING=203.0.113.1:3128:user:pa:ss' > "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"
if ( load_config ) >/dev/null 2>&1; then fail "VPN_LINK с невалидным payload принят"; fi

NO_AWG_LINK=$(python3 - <<'PY'
import base64, json
raw = json.dumps({"containers": [{"container": "amnezia-openvpn", "openvpn": {}}]}).encode()
print("vpn://" + base64.urlsafe_b64encode(raw).decode().rstrip("="))
PY
)
printf '%s\n' \
    'WG_INTERFACE=amn-test' \
    'VPN_LINK='"$NO_AWG_LINK" \
    'PROXY_STRING=203.0.113.1:3128:user:pa:ss' > "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"
if ( load_config ) >/dev/null 2>&1; then fail "VPN_LINK без amnezia-awg принят"; fi

echo "OK: все тесты пройдены"

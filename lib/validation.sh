#!/bin/bash

valid_wg_mtu() {
    [[ "$1" == auto || "$1" == profile || "$1" == adaptive ]] || is_uint_between "$1" 576 9000
}

is_uint_between() {
    local value="$1" lower="$2" upper="$3"
    [[ "$value" =~ ^(0|[1-9][0-9]{0,9})$ ]] && (( value >= lower && value <= upper ))
}

is_ipv6() {
    local value="$1" group left right compressed=0
    local -a groups
    [[ "$value" == *:* && "$value" != *:::* ]] || return 1
    if [[ "$value" == *.* ]]; then
        is_ipv4 "${value##*:}" || return 1
        value="${value%:*}:0:0"
    fi
    if [[ "$value" == *::* ]]; then
        compressed=1
        left="${value%%::*}"; right="${value#*::}"
        [[ "$right" != *::* ]] || return 1
        value="${left}${left:+:}${right}"
        value="${value%:}"
    else
        [[ "$value" != :* && "$value" != *: ]] || return 1
    fi
    IFS=: read -r -a groups <<< "$value"
    for group in "${groups[@]}"; do
        [[ "$group" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
    done
    if (( compressed )); then (( ${#groups[@]} < 8 )); else (( ${#groups[@]} == 8 )); fi
}

is_host() {
    local value="$1" label
    local -a labels
    if [[ "$value" =~ ^[0-9.]+$ ]]; then is_ipv4 "$value"; return; fi
    [[ ${#value} -le 253 ]] || return 1
    value="${value%.}"
    [[ -n "$value" && "$value" != .* && "$value" != *..* && "$value" != *. ]] || return 1
    IFS=. read -r -a labels <<< "$value"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || return 1
    done
}

is_https_url() {
    local value="$1" authority host port
    [[ "$value" == https://* && "$value" != *[[:space:][:cntrl:]]* ]] || return 1
    authority="${value#https://}"; authority="${authority%%[/?#]*}"
    [[ -n "$authority" && "$authority" != *@* ]] || return 1
    if [[ "$authority" =~ ^\[([^]]+)\](:([0-9]+))?$ ]]; then
        host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[3]:-443}"
        is_ipv6 "$host" || return 1
    else
        host="${authority%%:*}"; port=443
        [[ "$authority" != *:* ]] || port="${authority#*:}"
        is_host "$host" || return 1
    fi
    is_uint_between "$port" 1 65535
}

validate_config_values() {
    local key value item lo hi other
    local -a lows=() highs=()
    (( VPN_ON || PROXY_ON || ${GATEWAY_ON:-0} )) || die "VPN_ON и PROXY_ON выключены: запускать нечего"
    if [[ -n "${GATEWAY_ISP_ROUTES:-}" ]]; then
        (( GATEWAY_ON )) || die 'GATEWAY_ISP_ROUTES требует режим шлюза'
        ISP_PREFIXES=$(python3 -B "$PROJECT_ROOT/lib/isp.py" <<< "$GATEWAY_ISP_ROUTES") \
            || die "${ISP_PREFIXES:-Не удалось проверить маршруты ISP}"
    fi
    if [[ -n "${GATEWAY_ZAPRET2_QUEUE:-}" ]]; then
        (( GATEWAY_ON && VPN_ON )) || die 'GATEWAY_ZAPRET2_QUEUE требует шлюз с исходящим VPN'
        is_uint_between "$GATEWAY_ZAPRET2_QUEUE" 0 65535 || die 'GATEWAY_ZAPRET2_QUEUE: ожидается номер NFQUEUE от 0 до 65535'
    fi
    if (( VPN_ON )); then validate_vpn_config; fi
    if (( PROXY_ON )); then validate_proxy_config; fi
    [[ "$BLOCK_IPV6" == on || "$BLOCK_IPV6" == off ]] || die "BLOCK_IPV6: ожидается on или off"
    if (( PROXY_ON )); then validate_sandbox_config; fi
    if (( ${GATEWAY_ON:-0} )); then validate_gateway_config; fi
}

valid_interface_name() {
    [[ "$1" =~ ^[a-zA-Z0-9_=+.-]{1,15}$ && "$1" != . && "$1" != .. ]]
}

validate_gateway_cidr_sources() {
    local cidr_key="$1" url_key="$2" item value
    local -a cidrs=() urls=()
    value=${!cidr_key}
    read -ra cidrs <<< "${value//,/ }"
    read -ra urls <<< "${!url_key}"
    for item in "${cidrs[@]}"; do
        is_ipv4 "$item" || is_ipv4_cidr "$item" || die "$cidr_key: ожидаются IPv4-адреса или CIDR"
    done
    for item in "${urls[@]}"; do is_https_url "$item" || die "$url_key: ожидаются HTTPS URL"; done
    printf -v "$cidr_key" '%s' "${cidrs[*]}"
    printf -v "$url_key" '%s' "${urls[*]}"
}

validate_gateway_config() {
    local item
    (( ! PROXY_ON )) || die 'Режим шлюза требует PROXY_ON=off'
    valid_interface_name "${GATEWAY_INGRESS_IF:-}" || die 'GATEWAY_INGRESS_IF: задайте имя входящего VPN-интерфейса'
    valid_interface_name "${GATEWAY_WAN_IF:-}" || die 'GATEWAY_WAN_IF: задайте имя публичного интерфейса'
    [[ "$GATEWAY_INGRESS_IF" != "$GATEWAY_WAN_IF" && "$GATEWAY_INGRESS_IF" != lo && "$GATEWAY_WAN_IF" != lo ]] \
        || die 'Входящий VPN и WAN должны быть разными интерфейсами, отличными от lo'
    for item in "${GATEWAY_MATCH_ACTION:-}" "${GATEWAY_DEFAULT_ACTION:-}"; do
        [[ "$item" == direct || "$item" == tunnel || "$item" == block ]] || die 'Действия шлюза: direct, tunnel или block'
    done
    validate_gateway_cidr_sources GATEWAY_BLOCK_CIDRS GATEWAY_BLOCK_CIDR_URLS
    validate_gateway_cidr_sources GATEWAY_CIDRS GATEWAY_CIDR_URLS
    validate_gateway_cidr_sources GATEWAY_FORCE_TUNNEL_CIDRS GATEWAY_FORCE_TUNNEL_CIDR_URLS
    if [[ "$GATEWAY_MATCH_ACTION" == tunnel || "$GATEWAY_DEFAULT_ACTION" == tunnel ||
        -n "$GATEWAY_FORCE_TUNNEL_CIDRS$GATEWAY_FORCE_TUNNEL_CIDR_URLS" ]]; then
        (( VPN_ON )) || die 'Действие tunnel и список принудительного VPN требуют VPN_ON=on'
        [[ "$WG_INTERFACE" != "$GATEWAY_INGRESS_IF" && "$WG_INTERFACE" != "$GATEWAY_WAN_IF" && "$WG_INTERFACE" != lo ]] \
            || die 'WG_INTERFACE должен отличаться от входящего VPN, WAN и lo'
    else
        (( ! VPN_ON )) || die 'Политика шлюза без действия tunnel требует VPN_ON=off'
    fi
    [[ -z "$ALLOWED_IPS" && -z "$IPLIST_URLS" && -z "$DNS" ]] || die 'В режиме шлюза оставьте ALLOWED_IPS, IPLIST_URLS и DNS пустыми'
    [[ -z "$DIRECT_IPS" ]] || die 'DIRECT_IPS не применяется в режиме шлюза'
    [[ "$GATEWAY_MATCH_ACTION" == "$GATEWAY_DEFAULT_ACTION" || -n "$GATEWAY_CIDRS$GATEWAY_CIDR_URLS" ]] \
        || die 'Для разных действий шлюза задайте список IPv4/CIDR'
}

validate_vpn_config() {
    is_uint_between "$VPN_CONNECT_TIMEOUT" 1 300 || die "VPN_CONNECT_TIMEOUT должен быть от 1 до 300 секунд"
    local key value item lo hi other
    local -a lows=() highs=()
    for key in WG_INTERFACE PRIVATE_KEY ADDRESS PUBLIC_KEY ENDPOINT; do
        [[ -n "${!key:-}" ]] || die "$key не задан"
    done
    valid_interface_name "$WG_INTERFACE" || die "Недопустимое имя WG_INTERFACE"
    for key in PRIVATE_KEY PUBLIC_KEY PRESHARED_KEY HeaderProtectionKey; do
        value="${!key}"
        [[ -n "$value" ]] || continue
        [[ "$value" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]] || die "$key: ожидается Base64-ключ длиной 32 байта"
    done
    [[ "$ADDRESS" != ,* && "$ADDRESS" != *, && "$ADDRESS" != *,,* ]] || die "Некорректный список ADDRESS"
    for item in ${ADDRESS//,/ }; do
        is_ipv4_cidr "$item" || die "ADDRESS: поддерживаются только IPv4 CIDR"
    done
    [[ "$DNS" != ,* && "$DNS" != *, && "$DNS" != *,,* ]] || die "Некорректный список DNS"
    for item in ${DNS//,/ }; do
        is_ipv4 "$item" || die "DNS: поддерживаются только IPv4-адреса (или пустое значение)"
    done
    parse_endpoint
    [[ "$ENDPOINT" != \[* && "$ENDPOINT_HOST" != *:* ]] || die "IPv6 ENDPOINT не поддерживается: используйте IPv4 или hostname с A-записью"
    is_host "$ENDPOINT_HOST" || die "Некорректный адрес ENDPOINT"
    is_uint_between "$ENDPOINT_PORT" 1 65535 || die "ENDPOINT: порт должен быть от 1 до 65535"
    is_uint_between "$PERSISTENTKEEPALIVE" 0 65535 || die "PERSISTENTKEEPALIVE должен быть от 0 до 65535"
    for key in Jc Jmin Jmax S1 S2 S3 S4; do
        is_uint_between "${!key}" 0 65535 || die "$key должен быть от 0 до 65535"
    done
    # Assigned dynamically by load_config and checked in the loop above.
    # shellcheck disable=SC2154
    (( Jmin <= Jmax )) || die "Jmin не должен превышать Jmax"
    for key in H1 H2 H3 H4; do
        value="${!key}"; lo="${value%%-*}"; hi="${value##*-}"
        is_uint_between "$lo" 0 4294967295 && is_uint_between "$hi" 0 4294967295 && (( lo <= hi )) || die "$key: ожидается uint32 или диапазон min-max"
        [[ "$value" == "$lo" || "$value" == "$lo-$hi" ]] || die "$key: некорректный диапазон"
        for other in "${!lows[@]}"; do
            (( hi < lows[other] || lo > highs[other] )) || die "Диапазоны H1–H4 не должны пересекаться"
        done
        lows+=("$lo"); highs+=("$hi")
    done
    if [[ -n "$HeaderProtectionKey" ]]; then
        for key in S1 S2 S3 S4; do
            (( ${!key} >= 12 )) || die "$key должен быть не меньше 12 при HeaderProtectionKey"
        done
    fi
    for key in RandomTrailers DisableCookies; do
        value="${!key}"
        case "${value,,}" in
            ''|on|off|0|1) ;;
            *) die "$key: ожидается on/off или 0/1" ;;
        esac
    done
    for key in ContentPaddingAddition RekeyAfterTime RekeyTimeout RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts; do
        value="${!key}"
        [[ -n "$value" ]] || continue
        lo="${value%%-*}"; hi="${value##*-}"
        is_uint_between "$lo" 0 65535 && is_uint_between "$hi" 0 65535 && (( lo <= hi )) || die "$key: ожидается число 0–65535 или диапазон min-max"
        [[ "$value" == "$lo" || "$value" == "$lo-$hi" ]] || die "$key: некорректный диапазон"
    done
    valid_wg_mtu "$WG_MTU" || die "WG_MTU должен быть profile, auto, adaptive или от 576 до 9000"
    for item in $IPLIST_URLS; do is_https_url "$item" || die "IPLIST_URLS: ожидаются HTTPS URL"; done
    value="${ALLOWED_IPS//[[:space:]]/}"
    [[ "$value" != ,* && "$value" != *, && "$value" != *,,* ]] || die "Некорректный список ALLOWED_IPS"
    for item in ${ALLOWED_IPS//,/ }; do
        is_ipv4 "$item" || is_ipv4_cidr "$item" || die "ALLOWED_IPS: ожидаются IPv4-адреса или CIDR"
    done
    value="${DIRECT_IPS//[[:space:]]/}"
    [[ "$value" != ,* && "$value" != *, && "$value" != *,,* ]] || die "Некорректный список DIRECT_IPS"
    for item in ${DIRECT_IPS//,/ }; do
        is_ipv4 "$item" && continue
        is_ipv4_cidr "$item" || die "DIRECT_IPS: ожидаются IPv4-адреса или CIDR"
    done
    normalize_direct_ips
}

validate_proxy_config() {
    local key
    [[ -n "$PROXY_STRING" ]] || die "PROXY_STRING не задан"
    IFS=: read -r PROXY_HOST PROXY_PORT PROXY_USER PROXY_PASS <<< "$PROXY_STRING"
    is_host "$PROXY_HOST" || die "Некорректный адрес upstream (IPv4 или hostname)"
    is_uint_between "$PROXY_PORT" 1 65535 || die "Порт upstream должен быть от 1 до 65535"
    [[ -n "$PROXY_USER" && -n "$PROXY_PASS" ]] || die "PROXY_STRING: ожидается host:port:user:password"
    for key in LOCAL_HTTP_PORT LOCAL_SOCKS_PORT; do
        is_uint_between "${!key}" 1 65535 || die "$key должен быть от 1 до 65535"
    done
    [[ "$LOCAL_HTTP_PORT" != "$LOCAL_SOCKS_PORT" ]] || die "HTTP и SOCKS должны использовать разные порты"
    is_uint_between "$PROXY_PARENT_RETRIES" 1 10 || die "PROXY_PARENT_RETRIES должен быть от 1 до 10"
    [[ -z "$PROXY_MAXSEG" ]] || is_uint_between "$PROXY_MAXSEG" 536 8960 || die "PROXY_MAXSEG должен быть от 536 до 8960"
}

validate_sandbox_config() {
    local item
    [[ "$STARTUP_HEALTHCHECK" == off || "$STARTUP_HEALTHCHECK" == warn || "$STARTUP_HEALTHCHECK" == strict ]] || die "STARTUP_HEALTHCHECK: ожидается off, warn или strict"
    is_https_url "$HEALTHCHECK_URL" || die "HEALTHCHECK_URL: ожидается корректный HTTPS URL без userinfo"
    [[ "$SANDBOX_NETNS_NAME" =~ ^[a-zA-Z0-9_=+.-]{1,15}$ && "$SANDBOX_NETNS_NAME" != . && "$SANDBOX_NETNS_NAME" != .. ]] || die "Недопустимое имя SANDBOX_NETNS_NAME"
    [[ "${SANDBOX_VETH_SUBNET##*/}" == 30 ]] && is_ipv4 "${SANDBOX_VETH_SUBNET%/*}" || die "SANDBOX_VETH_SUBNET: ожидается IPv4 CIDR /30"
    local sandbox_base sandbox_last
    sandbox_base=${SANDBOX_VETH_SUBNET%/*}
    sandbox_last=${sandbox_base##*.}
    (( sandbox_last % 4 == 0 )) || die "SANDBOX_VETH_SUBNET: адрес сети должен быть выровнен на /30"
    for item in $SANDBOX_HIDE_PATHS; do
        [[ "$item" == /* && "$item" != *..* ]] || die "SANDBOX_HIDE_PATHS: ожидаются абсолютные пути без .."
    done
    [[ "$SANDBOX_NO_PROXY" != *[[:space:]]* ]] || die "SANDBOX_NO_PROXY: без пробелов, через запятую"
    [[ -z "$SANDBOX_EXPECTED_EXIT_IP" ]] || is_ipv4 "$SANDBOX_EXPECTED_EXIT_IP" || die "SANDBOX_EXPECTED_EXIT_IP: ожидается IPv4-адрес"
}

#!/bin/bash

# Commands return 0 verified, 1 unhealthy, 2 incomplete/invalid, 3 stopped.
do_status() { diagnose_runtime status; }

do_diagnose() {
    if (( $# == 0 )); then
        diagnose_runtime diagnose
        return
    fi
    local seconds="${2-90}" rule
    if [[ "$1" != --watch || $# -gt 2 ]] || ! is_uint_between "$seconds" 1 300; then
        echo 'Использование: apm diagnose [--watch [секунды, 1–300]]' >&2
        return 2
    fi
    # Exit 1 is reserved for completed watch windows with failed probes.
    diagnose_runtime diagnose || {
        [[ $? == 3 ]] && return 3
        return 2
    }
    if (( ! GATEWAY_ON || ! VPN_ON )); then
        echo 'Для --watch нужен активный шлюз с исходящим VPN' >&2
        return 2
    fi
    rule=$(gateway_probe_rule "$WG_INTERFACE") || return 2
    if [[ -z "$rule" ]]; then
        echo 'Маршрут диагностики отсутствует. Перезапустите APM, чтобы применить правила текущей версии.' >&2
        return 2
    fi
    python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" watch "$WG_INTERFACE" "$seconds" "$GATEWAY_HEALTH_FILE" "$SESSION_ID"
}

do_gateway_probe_isp() {
    if ! session_load || (( ! ISP_COUNT )) || [[ "$SESSION_PHASE" != ready ]] ||
        ! is_manager_running || ! gateway_active_rules >/dev/null; then
        echo 'Активные маршруты ISP не подтверждены' >&2
        return 2
    fi
    if [[ "$1" != all ]] && ! is_uint_between "$1" 1 "$ISP_COUNT"; then
        echo 'Укажите номер активного ISP или all' >&2
        return 2
    fi
    python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" probe-isp "$SESSION_ID" "$1"
}

do_gateway_diff() (
    LOG_TO_FILE=0
    load_config >/dev/null
    (( GATEWAY_ON )) || return 2
    local match="$GATEWAY_MATCH_ACTION" fallback="$GATEWAY_DEFAULT_ACTION" external=0
    if [[ -n "$GATEWAY_BLOCK_CIDR_URLS$GATEWAY_FORCE_TUNNEL_CIDR_URLS$GATEWAY_CIDR_URLS" ]]; then external=1; fi
    if ! session_load || (( ! GATEWAY_ON )) || [[ "$SESSION_PHASE" != ready ]] ||
        ! is_manager_running || ! gateway_active_rules >/dev/null; then
        echo 'Активная политика шлюза не подтверждена' >&2
        return 2
    fi
    # Session metadata contains active actions, but no destination lists or proxy secrets.
    run_privileged nft -j list table inet apm_gateway |
        python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" diff "$SESSION_ID" "$GATEWAY_MATCH_ACTION" "$GATEWAY_DEFAULT_ACTION" \
            "$match" "$fallback" "$external" 3<<EOF
$GATEWAY_BLOCK_CIDRS
$GATEWAY_FORCE_TUNNEL_CIDRS
$GATEWAY_CIDRS
${ISP_PREFIXES:-}
EOF
)

do_gateway_explain() {
    if ! is_ipv4 "$1"; then
        echo 'Укажите один IPv4-адрес назначения' >&2
        return 2
    fi
    if ! session_load || (( ! GATEWAY_ON )) || [[ "$SESSION_PHASE" != ready ]] || ! gateway_active_rules >/dev/null; then
        echo 'Активная политика шлюза не подтверждена' >&2
        return 2
    fi
    run_privileged nft -j list table inet apm_gateway | \
        python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" explain "$1" "$SESSION_ID" "$GATEWAY_MATCH_ACTION" "$GATEWAY_DEFAULT_ACTION" "${2:-}"
}

gateway_vpn_route() {
    local route rule sources source replies
    read -r _ _ _ _ _ sources < "$GATEWAY_FILE" || return 1
    [[ -n "$sources" ]] || return 1
    replies=$(gateway_reply_rules) || return 1
    for source in $sources; do
        grep -Fxq -- "$source" <<< "$replies" || return 1
    done
    route=$(ip -4 route show table "$GATEWAY_ROUTE_TABLE" dev "$WG_INTERFACE" 2>/dev/null) || return 1
    rule=$(gateway_policy_rule "$GATEWAY_INGRESS_IF" 2>/dev/null) || return 1
    [[ -n "$rule" && "${route%% *}" == default && "$route" != *linkdown* ]] || return 1
    printf '%s\n' "$route"
}

do_gateway_snapshot() (
    LOG_TO_FILE=0
    local phase=unconfigured policy=0 route=0 tunnel=0 zapret_rules=0 zapret_listener=0 session="" owner_iface index boot action rules
    GATEWAY_ON=0
    GATEWAY_ZAPRET2_QUEUE=""
    if [[ -e "$SESSION_FILE" ]]; then
        session_load || die 'Повреждено состояние сессии'
        if (( GATEWAY_ON )); then
            phase=stopped
            if is_manager_running; then phase="$SESSION_PHASE"; fi
        fi
    elif [[ -f "$CONFIG_FILE" ]]; then
        load_config >/dev/null
        if (( GATEWAY_ON )); then phase=stopped; fi
    fi
    if (( GATEWAY_ON )); then
        valid_interface_name "$GATEWAY_INGRESS_IF" && valid_interface_name "$GATEWAY_WAN_IF" ||
            die 'Некорректные интерфейсы шлюза'
        if (( VPN_ON )); then valid_interface_name "$WG_INTERFACE" || die 'Некорректный интерфейс VPN'; fi
        for action in "$GATEWAY_MATCH_ACTION" "$GATEWAY_DEFAULT_ACTION"; do
            case "$action" in direct|tunnel|block) ;; *) die 'Некорректное действие шлюза' ;; esac
        done
    fi
    if [[ "$phase" == ready ]]; then
        session="$SESSION_ID"
        if [[ -r "$GATEWAY_FILE" ]] && rules=$(gateway_active_rules 2>/dev/null); then
            policy=1
            if [[ -n "$GATEWAY_ZAPRET2_QUEUE" ]] && gateway_zapret2_rules_ready "$rules" 2>/dev/null; then
                zapret_rules=1
            fi
        fi
        if [[ -n "$GATEWAY_ZAPRET2_QUEUE" ]] && gateway_zapret2_listener 2>/dev/null; then
            zapret_listener=1
        fi
        if (( VPN_ON )) && [[ -r "$TUNNEL_OWNER_FILE" ]] &&
            read -r owner_iface index boot < "$TUNNEL_OWNER_FILE" &&
            [[ "$owner_iface" == "$WG_INTERFACE" && "$boot" == "$(< /proc/sys/kernel/random/boot_id)" &&
               "$index" =~ ^[1-9][0-9]*$ && "$(interface_index "$WG_INTERFACE" 2>/dev/null)" == "$index" ]]; then
            tunnel=1
            if (( policy )) && gateway_vpn_route >/dev/null; then route=1; fi
        fi
    fi
    if (( ! GATEWAY_ON )); then
        GATEWAY_INGRESS_IF="" GATEWAY_WAN_IF="" WG_INTERFACE="" GATEWAY_MATCH_ACTION="" GATEWAY_DEFAULT_ACTION=""
    elif (( ! VPN_ON )); then
        WG_INTERFACE=""
    fi
    python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" snapshot "$GATEWAY_HEALTH_FILE" "$phase" "$session" \
        "$policy" "$tunnel" "$route" "$GATEWAY_INGRESS_IF" "$GATEWAY_WAN_IF" "$WG_INTERFACE" \
        "$GATEWAY_MATCH_ACTION" "$GATEWAY_DEFAULT_ACTION" "$GATEWAY_ZAPRET2_QUEUE" "$zapret_rules" "$zapret_listener" "$ISP_COUNT" "${WG_MTU:-}" "${MTU_RESULT:-}"
)

do_test() {
    load_config
    (( ${PROXY_ON:-1} )) || { echo "test неприменим: proxy выключен"; return 2; }
    command -v curl >/dev/null || die "curl не найден"
    local host
    host=$(proxy_configured_parent_host || true)
    if ! is_proxy_running || ! is_ipv4 "$host"; then
        host=$(resolve_ipv4_host "$PROXY_HOST") || die "Не удалось разрешить upstream"
        host="${host%% *}"
    fi
    log INFO "Проверка доступности upstream (сама по себе не подтверждает VPN)..."
    if proxy_health_request --proxy "http://$host:$PROXY_PORT" --proxy-user "$PROXY_USER:$PROXY_PASS"; then
        log OK "Upstream вернул успешный HTTP-ответ"
    else
        die "Upstream не прошёл проверку"
    fi
}

diagnose_runtime() {
    local mode="$1" failures=0 unknown=0 config_result owner_iface owner_index owner_boot
    local route actual_endpoint latest now age endpoint_output owned=0 proxy_ready=0 guard_status
    local actual recommended line gateway_rules
    # Endpoint is filled only by successful inspection of the running peer.
    ENDPOINT_IPS=""
    PUBLIC_KEY=""
    if [[ -e "$SESSION_FILE" ]]; then
        session_load || { echo "Сессия: UNKNOWN — повреждено состояние"; return 2; }
    else
        if [[ ! -f "$CONFIG_FILE" ]]; then
            echo "Конфиг: НЕ НАЙДЕН ($CONFIG_FILE)"
            return 2
        fi
        if ! config_result=$( (LOG_TO_FILE=0; load_config) 2>&1); then
            printf '%s\n' "$config_result"
            return 2
        fi
        load_config >/dev/null
    fi
    echo '=== Состояние VPN/proxy ==='
    [[ ! -e "$SESSION_FILE" ]] || echo "Сессия: $SESSION_ID ($SESSION_PHASE), VPN=$VPN_ON proxy=$PROXY_ON"
    if ! is_manager_running && ! is_proxy_running && { (( ! ${VPN_ON:-1} )) || ! is_tunnel_up; } &&
        [[ ! -e "$MANAGER_PID_FILE" && ! -e "$PID_FILE" && ! -e "$TUNNEL_PENDING_FILE" && ! -e "$FULL_OWNER_FILE" && ! -e "$TUNNEL_OWNER_FILE" && ! -e "$DIRECT_RULES_FILE" && ! -e "$GUARD_FILE" && ! -e "$IPV6_GUARD_FILE" && ! -e "$GATEWAY_FILE" ]]; then
        echo 'Менеджер: STOPPED; туннель: DOWN; 3proxy: STOPPED'
        return 3
    fi
    if is_manager_running; then echo 'Менеджер: RUNNING'; else echo 'Менеджер: STOPPED/UNKNOWN'; failures=$((failures + 1)); fi

    if (( ${VPN_ON:-1} )); then
        # Use the active snapshot; edits to the user's config take effect on restart.
        if [[ -r "$TUNNEL_OWNER_FILE" ]] && read -r owner_iface owner_index owner_boot < "$TUNNEL_OWNER_FILE" &&
            [[ "$owner_iface" =~ ^[a-zA-Z0-9_=+.-]{1,15}$ && "$owner_iface" != . && "$owner_iface" != .. && "$owner_index" =~ ^[1-9][0-9]*$ ]]; then
            [[ "$WG_INTERFACE" == "$owner_iface" ]] || echo "Конфиг изменён: проверяю активный интерфейс $owner_iface"
            WG_INTERFACE="$owner_iface"
            WG_TMP_CONF="$RUNTIME_DIR/$owner_iface.conf"
            if [[ "$owner_boot" == "$(cat /proc/sys/kernel/random/boot_id)" ]] &&
                [[ "$(interface_index "$WG_INTERFACE" 2>/dev/null || true)" == "$owner_index" ]]; then
                owned=1
            fi
        fi
        if (( owned )); then
            echo "Туннель: UP, принадлежность подтверждена ($WG_INTERFACE)"
        else
            echo 'Туннель: DOWN или принадлежность не подтверждена'
            failures=$((failures + 1))
        fi
        # Only read non-secret fields; do not source generated configuration.
        if [[ -r "$WG_TMP_CONF" ]]; then
            while IFS= read -r line; do
                if [[ "$(trim "${line%%=*}")" == PublicKey ]]; then
                    PUBLIC_KEY=$(trim "${line#*=}")
                fi
            done < "$WG_TMP_CONF"
        fi
    else
        echo "VPN: DISABLED"
    fi
    if (( ${PROXY_ON:-1} )); then
        if read_active_proxy_state; then
            echo "Активный upstream: $PROXY_CONNECT_HOST:$PROXY_PORT"
        else
            echo 'Активная конфигурация 3proxy: отсутствует/повреждена'
            failures=$((failures + 1))
            PROXY_CONNECT_HOST=""
        fi
        if is_proxy_ready; then
            echo '3proxy: RUNNING, оба loopback-listener принадлежат процессу'
            proxy_ready=1
        else
            echo '3proxy: STOPPED/BROKEN — PID или принадлежность listeners не подтверждены'
            failures=$((failures + 1))
        fi
    else
        echo "Proxy: DISABLED"
    fi
    if (( ${VPN_ON:-1} && ${PROXY_ON:-1} )); then
        route=$(route_for_ipv4 "$PROXY_CONNECT_HOST" || true)
        if (( owned )) && [[ -n "$route" ]] && route_uses_interface "$route" "$WG_INTERFACE"; then
            echo "Маршрут upstream: OK — $route"
        else
            echo 'Маршрут upstream: FAIL'
            failures=$((failures + 1))
        fi
        if guard_is_active; then
            echo 'Firewall: OK — правило проверено'
        else
            guard_status=$?
            if (( guard_status == 2 )); then
                echo 'Firewall: UNKNOWN — проверьте nft, python3 и sudo -v'
                unknown=$((unknown + 1))
            else
                echo 'Firewall: FAIL — правило отсутствует, изменено или относится к другому интерфейсу'
                failures=$((failures + 1))
            fi
        fi

    else
        echo "Transport: системная маршрутизация / неприменим"
    fi
    if (( GATEWAY_ON )); then
        echo "Шлюз: вход $GATEWAY_INGRESS_IF, WAN $GATEWAY_WAN_IF, список=$GATEWAY_MATCH_ACTION остальные=$GATEWAY_DEFAULT_ACTION"
        if [[ -e "$SESSION_FILE" && "$SESSION_PHASE" == ready ]] && gateway_rules=$(gateway_active_rules); then
            echo 'Транзит: правила IPv4 загружены, IPv6 закрыт'
            if [[ "$gateway_rules" == *'set force_tunnel {'* ]]; then
                if [[ "$gateway_rules" == *"ip daddr @force_tunnel meta mark set $GATEWAY_TUNNEL_MARK return"* ]]; then
                    echo 'Принудительный VPN: правило активно'
                else
                    echo 'Принудительный VPN: FAIL — правило отсутствует или изменено'
                    failures=$((failures + 1))
                fi
            fi
            if (( VPN_ON )); then
                if route=$(gateway_vpn_route); then echo "Маршрут шлюза: $route"
                else echo 'Маршрут шлюза: FAIL'; failures=$((failures + 1)); fi
            fi
        else
            echo 'Транзит: активная политика не подтверждена'
            failures=$((failures + 1))
        fi
    fi
    if (( GATEWAY_ON )) && [[ "$BLOCK_IPV6" == off && ! -e "$IPV6_GUARD_FILE" ]]; then
        echo 'IPv6 хоста: системная политика'
    elif [[ "$BLOCK_IPV6" == off && ! -e "$IPV6_GUARD_FILE" ]]; then
        echo 'IPv6: OFF — менеджер не обеспечивает блокировку прямого IPv6'
        unknown=$((unknown + 1))
    elif ipv6_block_active; then
        echo 'IPv6: BLOCKED — правило REJECT вне loopback проверено'
    else
        guard_status=$?
        if (( guard_status == 2 )); then
            echo 'IPv6: UNKNOWN — проверка nftables недоступна'
            unknown=$((unknown + 1))
        else
            echo 'IPv6: FAIL — блокировка отсутствует или изменена'
            failures=$((failures + 1))
        fi
    fi

    if (( ${VPN_ON:-1} )); then
        # Inspect the peer's actual endpoint, not a fresh DNS answer.
        if (( owned )) && endpoint_output=$(run_privileged awg show "$WG_INTERFACE" endpoints 2>/dev/null); then
            actual_endpoint=$(awk -v key="$PUBLIC_KEY" '$1 == key {print $2; exit}' <<< "$endpoint_output")
            if [[ "$actual_endpoint" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
                echo 'Endpoint: IPv6 не поддерживается; перезапустите соединение с IPv4'
                route=""
                ENDPOINT_IPS=""
            elif [[ "$actual_endpoint" =~ ^([0-9.]+):([0-9]+)$ ]]; then
                ENDPOINT_HOST="${BASH_REMATCH[1]}"; ENDPOINT_PORT="${BASH_REMATCH[2]}"
                ENDPOINT_IPS="$ENDPOINT_HOST"
                route=$(route_for_endpoint "$ENDPOINT_HOST" || true)
            else
                route=""
            fi
            if [[ -n "$route" ]] && ! route_uses_interface "$route" "$WG_INTERFACE"; then
                echo "Endpoint: OK — $actual_endpoint, $route"
            else
                echo 'Endpoint: FAIL — отсутствует или маршрут ведёт в VPN'
                failures=$((failures + 1))
            fi
        else
            echo 'Endpoint: UNKNOWN — фактический endpoint недоступен'
            unknown=$((unknown + 1))
        fi
        if [[ "$mode" == diagnose ]] && (( owned )); then
            actual=$(effective_tunnel_mtu || true)
            echo "MTU: настроено=$WG_MTU, фактически=${actual:-UNKNOWN}"
            if [[ -n "${MTU_RESULT:-}" ]]; then
                echo "MTU: текущий предел=${MTU_RESULT#*:}, результат=${MTU_RESULT%:*}"
            fi
            if recommended=$(recommended_awg_mtu); then
                echo "MTU: оценка underlay минус 80 = $recommended; это не измерение PMTU"
                if is_uint_between "$actual" 1 65535 && (( actual > recommended )); then
                    echo 'MTU: WARN — фактическое значение выше оценки'
                fi
            else
                echo 'MTU: оценка underlay UNKNOWN — фактический endpoint или маршрут недоступен'
            fi
        fi
    fi
    if (( ${PROXY_ON:-1} )); then
        if (( proxy_ready )) && http_proxy_healthy; then echo 'HTTP proxy: OK (2xx)'; else echo 'HTTP proxy: FAIL'; failures=$((failures + 1)); fi
        if (( proxy_ready )) && socks_proxy_healthy; then echo 'SOCKS proxy: OK (2xx)'; else echo 'SOCKS proxy: FAIL'; failures=$((failures + 1)); fi
    fi
    if (( ${VPN_ON:-1} )); then
        # Check after traffic: an idle peer can legitimately have an old handshake.
        if (( owned )) && latest=$(run_privileged awg show "$WG_INTERFACE" latest-handshakes 2>/dev/null); then
            latest=$(awk -v key="$PUBLIC_KEY" '$1 == key {print $2; exit}' <<< "$latest")
            now=$(date +%s)
            if is_uint_between "$latest" 1 4294967295 && (( latest <= now )); then
                age=$((now - latest))
                echo "Handshake: $age секунд назад"
                if (( ${PROXY_ON:-1} && age > 180 )); then echo 'Handshake: FAIL — устарел после проверки трафиком'; failures=$((failures + 1)); fi
            else
                echo 'Handshake: FAIL — отсутствует или некорректная отметка времени'
                failures=$((failures + 1))
            fi
        else
            echo 'Handshake: UNKNOWN — недоступен'
            unknown=$((unknown + 1))
        fi
    fi
    (( failures == 0 )) || return 1
    (( unknown == 0 )) || return 2
    return 0
}

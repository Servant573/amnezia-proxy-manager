#!/bin/bash

TUNNEL_OWNED=0
DIRECT_RULE_PROTO=243

interface_index() {
    local line index
    line=$(ip -o link show dev "$1") || return 1
    index="${line%%:*}"
    [[ "$index" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$index"
}

check_tunnel_deps() {
    command -v awg-quick >/dev/null 2>&1 || die "awg-quick не найден. Установи amneziawg-tools"
    command -v awg       >/dev/null 2>&1 || die "awg не найден. Установи amneziawg-tools"
    command -v ip       >/dev/null 2>&1 || die "iproute2 не найден"
    command -v sudo     >/dev/null 2>&1 || die "sudo не найден"
}

is_tunnel_up() {
    ip link show "$WG_INTERFACE" &>/dev/null
}

generate_wg_config() {
    log INFO "Генерирую временный конфиг AmneziaWG"
    local endpoint_ip="${ENDPOINT_CONNECT_HOST:-${ENDPOINT_HOST:-}}"
    local keepalive="$PERSISTENTKEEPALIVE" key
    is_ipv4 "$endpoint_ip" || die "IPv4 endpoint не подготовлен; генерация AWG-конфига запрещена"
    # vpn_wait_connected enables keepalive after the endpoint's queue rules are installed.
    if [[ -n "${GATEWAY_ZAPRET2_QUEUE:-}" ]]; then keepalive=0; fi

    {
        cat <<EOF
[Interface]
PrivateKey = ${PRIVATE_KEY}
Address = ${ADDRESS}
EOF
        local mtu="$WG_MTU"
        if [[ "$mtu" == profile ]]; then mtu="${WG_PROFILE_MTU:-}"; fi
        if [[ "$mtu" =~ ^[0-9]+$ ]]; then echo "MTU = $mtu"; fi
        if (( ${GATEWAY_ON:-0} )); then
            echo 'Table = off'
        elif [[ "$ALLOWED_IPS" == 0.0.0.0/0 ]]; then
            echo 'Table = off'
            echo "FwMark = $FULL_TABLE"
        fi
        if [[ -n "${SESSION_ID:-}" ]]; then
            echo "PostUp = ip link set dev %i alias apm-$SESSION_ID"
        fi
        [[ -n "$DNS" ]] && echo "DNS = ${DNS}"
        # Jc/Jmin/Jmax are assigned dynamically by load_config.
        # shellcheck disable=SC2154
        cat <<EOF
Jc = ${Jc}
Jmin = ${Jmin}
Jmax = ${Jmax}
S1 = ${S1}
S2 = ${S2}
S3 = ${S3}
S4 = ${S4}
H1 = ${H1}
H2 = ${H2}
H3 = ${H3}
H4 = ${H4}
EOF

        [[ -n "${I1:-}" ]] && echo "I1 = ${I1}"
        [[ -n "${I2:-}" ]] && echo "I2 = ${I2}"
        [[ -n "${I3:-}" ]] && echo "I3 = ${I3}"
        [[ -n "${I4:-}" ]] && echo "I4 = ${I4}"
        [[ -n "${I5:-}" ]] && echo "I5 = ${I5}"

        for key in HeaderProtectionKey ContentPaddingAddition RandomTrailers DisableCookies \
            RekeyAfterTime RekeyTimeout RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts; do
            if [[ -n "${!key}" ]]; then printf '%s = %s\n' "$key" "${!key}"; fi
        done

        cat <<EOF

[Peer]
PublicKey = ${PUBLIC_KEY}
Endpoint = ${endpoint_ip}:${ENDPOINT_PORT}
AllowedIPs = ${ALLOWED_IPS}
PersistentKeepalive = ${keepalive}
EOF
        [[ -z "$PRESHARED_KEY" ]] || printf 'PresharedKey = %s\n' "$PRESHARED_KEY"
    } > "$WG_TMP_CONF"

    chmod 600 "$WG_TMP_CONF"
}

route_for_ipv4() {
    ip -4 route get "$1" 2>/dev/null | head -1
}

tunnel_fwmark() {
    local mark
    mark=$(run_privileged awg show "$WG_INTERFACE" fwmark) || return 1
    [[ "$mark" =~ ^(0x[0-9a-fA-F]{1,8}|[1-9][0-9]{0,9})$ ]] || return 1
    (( mark > 0 && mark <= 4294967295 )) || return 1
    printf '%s\n' "$mark"
}

route_for_endpoint() {
    local ip="$1" mark
    # Default routes use policy routing. Outer UDP packets carry the
    # interface's fwmark; an unmarked lookup instead follows the VPN default.
    if (( ! ${GATEWAY_ON:-0} )) && [[ -r "$WG_TMP_CONF" ]] &&
        grep -Eq '^AllowedIPs = (.*,[[:space:]]*)?0\.0\.0\.0/0([[:space:]]*,.*)?$' "$WG_TMP_CONF"; then
        mark=$(tunnel_fwmark) || return 1
        ip -4 route get "$ip" mark "$mark" 2>/dev/null | head -1
    else
        route_for_ipv4 "$ip"
    fi
}

route_uses_interface() {
    local route="$1" interface="$2"
    [[ " $route " == *" dev $interface "* ]]
}

verify_tunnel_routes() {
    local ip route
    [[ -n "${ENDPOINT_IPS:-}" ]] || die "IPv4 endpoint не определён; проверку маршрута нельзя пропустить"
    for ip in ${ENDPOINT_IPS:-}; do
        is_ipv4 "$ip" || die "Проверка маршрута требует IPv4 endpoint"
        route=$(route_for_endpoint "$ip") || die "Нет проверенного маршрута к endpoint $ip (включая fwmark для полного VPN)"
        if route_uses_interface "$route" "$WG_INTERFACE"; then
            die "Маршрут к endpoint $ip попал в $WG_INTERFACE — обнаружена VPN-петля"
        fi
    done

    if (( ${PROXY_ON:-1} )); then transport_verify_route; fi

}

underlay_mtu_for_ipv4() {
    local ip="$1" route dev mtu
    route=${2:-}
    if [[ -z "$route" ]]; then route=$(route_for_endpoint "$ip") || return 1; fi
    mtu=$(awk '{for (i=1; i<=NF; i++) if ($i == "mtu") {print $(i+1); exit}}' <<< "$route")
    if [[ "$mtu" =~ ^[0-9]+$ ]]; then
        printf '%s' "$mtu"
        return 0
    fi
    dev=$(awk '{for (i=1; i<=NF; i++) if ($i == "dev") {print $(i+1); exit}}' <<< "$route")
    [[ -n "$dev" ]] || return 1
    mtu=$(ip -o link show dev "$dev" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "mtu") {print $(i+1); exit}}')
    [[ "$mtu" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$mtu"
}

recommended_awg_mtu() {
    local ip underlay
    ip="${ENDPOINT_IPS:-}"
    ip="${ip%% *}"
    [[ -n "$ip" ]] || return 1
    underlay=$(underlay_mtu_for_ipv4 "$ip") || return 1
    (( underlay > 80 )) || return 1
    printf '%s' "$((underlay - 80))"
}

mtu_limit() {
    local limit="$1"
    if (( limit > 9000 )); then limit=9000; fi
    if [[ -n "$WG_PROFILE_MTU" ]] && (( WG_PROFILE_MTU < limit )); then limit=$WG_PROFILE_MTU; fi
    printf '%s' "$limit"
}

mtu_probe_routed() {
    local route
    route=$(route_for_ipv4 1.1.1.1) && route_uses_interface "$route" "$WG_INTERFACE"
}

adapt_tunnel_mtu() {
    local owner index boot current limit result status selected
    read -r owner index boot < "$TUNNEL_OWNER_FILE" || return 1
    [[ "$owner" == "$WG_INTERFACE" && "$(interface_index "$owner")" == "$index" ]] || return 1
    current=$(effective_tunnel_mtu) && is_uint_between "$current" 576 65535 || return 1
    MTU_INDEX=$index
    limit=$(mtu_limit "$current")

    # Never send a measurement outside the configured routes on a split client.
    if (( ! GATEWAY_ON )) && ! mtu_probe_routed; then
        result="unrouted $limit"
    else
        result=$(python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" mtu "$owner" "$index" "$limit") || return 1
    fi
    read -r status selected <<< "$result"
    is_uint_between "$selected" 576 "$limit" || return 1
    [[ "$(interface_index "$owner")" == "$index" ]] || return 1
    if (( current != selected )); then
        run_privileged ip link set dev "$owner" mtu "$selected" || return 1
        [[ "$(effective_tunnel_mtu)" == "$selected" ]] || return 1
    fi
    MTU_RESULT="$status:$limit"
    case "$status" in
        confirmed|limited) log OK "MTU $owner: выбран $selected, предел $limit, DF подтверждён" ;;
        unrouted) log WARN "MTU $owner: $selected без проверки, 1.1.1.1 вне маршрутов VPN" ;;
        unverified) log WARN "MTU $owner: $selected без подтверждения ICMP" ;;
        *) return 1 ;;
    esac
}

effective_tunnel_mtu() {
    ip -o link show dev "$WG_INTERFACE" 2>/dev/null \
        | awk '{for (i=1; i<=NF; i++) if ($i == "mtu") {print $(i+1); exit}}'
}

# Install the guard before bringing up the link and changing routing.
# Keep the guard until teardown: main can itself route connected subnets via AWG.
# Priority zero means the guard was recorded before policy rule installation.
start_direct_guard() {
    local boot="$1" table="$2"
    printf '%s 0 %s %s %s\n' "$boot" "$DIRECT_IPS" "$table" "$WG_INTERFACE" > "$DIRECT_RULES_FILE" || return 1
    TUNNEL_OWNED=1
    run_privileged nft -f - <<EOF
create table ip $table
add chain ip $table protect { type filter hook postrouting priority 0; policy accept; }
add rule ip $table protect oifname "$WG_INTERFACE" ip daddr { $DIRECT_IPS } counter drop
EOF
}

stop_direct_guard() {
    local table="$1" tables
    [[ "$table" =~ ^apm_direct_${UID}_[0-9a-f]{32}$ ]] || return 1
    tables=$(run_privileged nft list tables) || return 1
    if grep -Fxq "table ip $table" <<< "$tables"; then
        run_privileged nft delete table ip "$table" || return 1
    fi
}

start_direct_rules() {
    local boot="$1" guard="${2:-}" mark rules priority prefix tmp
    local -a prefixes
    mark=$(tunnel_fwmark) || return 1
    rules=$(ip -4 -N rule show) || return 1
    # Keep both rules ahead of the VPN lookup. A failed main lookup
    # must terminate instead of falling through to that VPN rule.
    priority=$(awk -v table="$((mark))" -v mark="$(printf '0x%x' "$((mark))")" -v proto="$DIRECT_RULE_PROTO" '
        $0 ~ (" proto " proto "($| )") { owned = 1 }
        { used[$1 + 0] = 1 }
        $2 == "not" && $5 == "fwmark" && $6 == mark && $7 == "lookup" && $8 == table { vpn = $1 + 0 }
        END {
            if (owned || !vpn) exit 1
            for (p = vpn - 2; p > 0; p--) {
                if (!used[p] && !used[p + 1]) { print p; exit }
            }
            exit 1
        }
    ' <<< "$rules") || {
        log ERR 'Не найдены свободные приоритеты DIRECT_IPS перед правилом VPN или занят протокол APM'
        return 1
    }

    tmp=$(mktemp "${DIRECT_RULES_FILE}.XXXXXX") || return 1
    if ! printf '%s %s %s %s %s\n' "$boot" "$priority" "$DIRECT_IPS" "$guard" "${guard:+$WG_INTERFACE}" > "$tmp" ||
        ! mv -f -- "$tmp" "$DIRECT_RULES_FILE"; then
        rm -f -- "$tmp"
        return 1
    fi
    IFS=',' read -r -a prefixes <<< "$DIRECT_IPS"
    for prefix in "${prefixes[@]}"; do
        run_privileged ip -4 rule add pref "$((priority + 1))" to "$prefix" unreachable protocol "$DIRECT_RULE_PROTO" &&
            run_privileged ip -4 rule add pref "$priority" to "$prefix" lookup main protocol "$DIRECT_RULE_PROTO" || return 1
    done
    log INFO "DIRECT_IPS: добавлены правила для ${#prefixes[@]} префиксов"
}

stop_direct_rules() {
    [[ -e "$DIRECT_RULES_FILE" ]] || return 0
    local boot priority list guard interface links prefix current owned=" proto $DIRECT_RULE_PROTO([[:space:]]|$)"
    local -a prefixes
    read -r boot priority list guard interface < "$DIRECT_RULES_FILE" || return 1
    if [[ "$boot" == "$(< /proc/sys/kernel/random/boot_id)" ]]; then
        if [[ -n "$guard" ]]; then
            # A failed index lookup can leave a live interface without tunnel.owner.
            valid_interface_name "$interface" || return 1
            if ! links=$(ip -o link show) || ! awk -v dev="$interface" '
                { sub(/[@:].*/, "", $2); if ($2 == dev) exit 1 }
            ' <<< "$links"; then
                log ERR "Удаление интерфейса $interface не подтверждено; защита DIRECT_IPS сохранена"
                return 1
            fi
            stop_direct_guard "$guard" || return 1
            if [[ "$priority" == 0 ]]; then rm -f -- "$DIRECT_RULES_FILE" || return 1; return 0; fi
        fi
        is_uint_between "$priority" 1 4294967294 || return 1
        IFS=',' read -r -a prefixes <<< "$list"
        for prefix in "${prefixes[@]}"; do
            is_ipv4_cidr "$prefix" && [[ "$prefix" != */0 ]] || return 1
            current=$(ip -4 -N rule show pref "$priority" to "$prefix") || return 1
            if [[ "$current" =~ $owned ]]; then
                run_privileged ip -4 rule del pref "$priority" to "$prefix" lookup main protocol "$DIRECT_RULE_PROTO" || return 1
            fi
            current=$(ip -4 -N rule show pref "$((priority + 1))" to "$prefix") || return 1
            if [[ "$current" =~ $owned ]]; then
                run_privileged ip -4 rule del pref "$((priority + 1))" to "$prefix" unreachable protocol "$DIRECT_RULE_PROTO" || return 1
            fi
        done
    fi
    rm -f -- "$DIRECT_RULES_FILE"
}

start_tunnel() {
    [[ ! -e "$TUNNEL_OWNER_FILE" ]] || die "Осталось состояние туннеля; сначала выполните stop"
    [[ ! -e "$DIRECT_RULES_FILE" ]] || die "Осталось состояние DIRECT_IPS; сначала выполните stop"
    if is_tunnel_up; then
        die "Интерфейс $WG_INTERFACE уже существует и не будет изменён"
    fi

    local index boot guard="" tmp
    boot=$(cat /proc/sys/kernel/random/boot_id)
    [[ "$SESSION_ID" =~ ^[0-9a-f-]{36}$ && ! -e "$TUNNEL_PENDING_FILE" && ! -e "$FULL_OWNER_FILE" ]] ||
        die "Требуется очистка предыдущего туннеля"
    WG_TMP_CONF="$RUNTIME_DIR/$WG_INTERFACE.conf"
    [[ ! -e "$WG_TMP_CONF" ]] || die "Временный конфиг уже существует. Проверьте $WG_TMP_CONF"
    # Persist intent before creating secrets or a device. PostUp tags the link
    # before awg-quick returns, including when the manager dies during up.
    printf '%s %s %s\n' "$WG_INTERFACE" "$SESSION_ID" "$boot" > "$TUNNEL_PENDING_FILE"
    TUNNEL_OWNED=1
    generate_wg_config
    if (( ! ${GATEWAY_ON:-0} )) && [[ "$ALLOWED_IPS" == "0.0.0.0/0" && -n "${DIRECT_IPS:-}" ]]; then
        guard="apm_direct_${UID}_${SESSION_ID//-/}"
        start_direct_guard "$boot" "$guard" || die "Не удалось защитить DIRECT_IPS при запуске"
    fi
    log INFO "Поднимаю AmneziaWG ($WG_INTERFACE)..."
    if ! sudo awg-quick up "$WG_TMP_CONF"; then
        die "awg-quick up завершился с ошибкой"
    fi
    index=$(interface_index "$WG_INTERFACE") || die "Не удалось определить индекс $WG_INTERFACE"
    tmp=$(mktemp "$RUNTIME_DIR/tunnel.XXXXXX")
    printf '%s %s %s\n' "$WG_INTERFACE" "$index" "$boot" > "$tmp"
    mv -f -- "$tmp" "$TUNNEL_OWNER_FILE"
    if (( ! ${GATEWAY_ON:-0} )) && [[ "$ALLOWED_IPS" == 0.0.0.0/0 ]]; then
        start_full_policy || die "Не удалось установить маршруты полного VPN"
    fi
    if [[ -n "$guard" ]]; then
        start_direct_rules "$boot" "$guard" || die "Не удалось применить правила DIRECT_IPS"
    fi

    sleep 1
    if is_tunnel_up; then
        log INFO "Интерфейс $WG_INTERFACE поднят; VPN handshake ещё не подтверждён"
        verify_tunnel_routes
    else
        die "Интерфейс $WG_INTERFACE не появился"
    fi
}

stop_tunnel() {
    local owned_interface owned_index="" owned_boot current_index token="" links alias
    if [[ -f "$TUNNEL_OWNER_FILE" ]]; then
        read -r owned_interface owned_index owned_boot < "$TUNNEL_OWNER_FILE" || return 1
        [[ "$owned_index" =~ ^[1-9][0-9]*$ ]] || return 1
    elif [[ -f "$TUNNEL_PENDING_FILE" ]]; then
        read -r owned_interface token owned_boot < "$TUNNEL_PENDING_FILE" || return 1
        [[ "$token" =~ ^[0-9a-f-]{36}$ ]] || return 1
    else
        [[ ! -e "$FULL_OWNER_FILE" ]] || return 1
        stop_direct_rules || return 1
        return 0
    fi
    valid_interface_name "$owned_interface" || return 1
    [[ "$owned_boot" == "$(cat /proc/sys/kernel/random/boot_id)" ]] || {
        log ERR "Состояние туннеля от другой загрузки; интерфейс не тронут"; return 1;
    }
    WG_INTERFACE="$owned_interface"
    WG_TMP_CONF="${RUNTIME_DIR}/${owned_interface}.conf"
    if is_tunnel_up; then
        current_index=$(interface_index "$WG_INTERFACE") || return 1
        if [[ -n "$token" ]]; then
            alias=$(ip -j link show dev "$WG_INTERFACE" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0].get("ifalias",""))') || return 1
            [[ "$alias" == "apm-$token" ]] || {
                log ERR "Принадлежность незарегистрированного интерфейса не подтверждена"; return 1;
            }
        elif [[ "$current_index" != "$owned_index" ]]; then
            log ERR "Интерфейс $WG_INTERFACE заменён другим; удаление запрещено"
            return 1
        fi
        [[ -r "$WG_TMP_CONF" ]] || { log ERR "Конфиг туннеля утрачен; автоматическая очистка небезопасна"; return 1; }
        log INFO "Останавливаю туннель $WG_INTERFACE..."
        if [[ -f "$TUNNEL_PENDING_FILE" ]]; then
            # APM manages DNS and policy itself. Removing the link also drops
            # split routes and avoids awg-quick sweeping unrelated nft tables.
            run_privileged ip link del dev "$WG_INTERFACE" || return 1
        else
            run_privileged awg-quick down "$WG_TMP_CONF" || return 1
        fi
    fi
    if [[ -e "$TUNNEL_PENDING_FILE" ]]; then
        links=$(ip -o link show) || return 1
        awk -v dev="$WG_INTERFACE" '{ sub(/[@:].*/, "", $2); if ($2 == dev) exit 1 }' <<< "$links" || return 1
    elif is_tunnel_up; then
        return 1
    fi
    stop_full_policy || { log ERR "Не удалось очистить правила полного VPN"; return 1; }
    stop_direct_rules || {
        log ERR "Не удалось удалить правила DIRECT_IPS; состояние сохранено для повторного stop"
        return 1
    }
    if [[ ! -e "$WG_TMP_CONF" ]]; then
        [[ -n "$token" ]] || return 1
        rm -f -- "$TUNNEL_PENDING_FILE" || return 1
        return 0
    fi
    # awg-quick suppresses errors from unset_dns/remove_firewall. Check them
    # ourselves, including a retry after the interface has already disappeared.
    local saved_dns prefix="" tables
    saved_dns=$(awk -F= '$1 ~ /^[[:space:]]*DNS[[:space:]]*$/ {print $2}' "$WG_TMP_CONF")
    if [[ -n "$(trim "$saved_dns")" ]]; then
        if [[ -r /etc/resolvconf/interface-order ]]; then
            prefix=$(awk '/^[A-Za-z0-9-]+\*$/ {sub(/\*$/, "."); print; exit}' /etc/resolvconf/interface-order)
        fi
        run_privileged resolvconf -d "$prefix$WG_INTERFACE" -f || {
            log ERR "DNS не очищен; состояние сохранено для повторного stop"; return 1;
        }
    fi
    if [[ ! -e "$TUNNEL_PENDING_FILE" ]]; then
        tables=$(run_privileged nft list tables) || return 1
        if grep -Fxq -e "table ip wg-quick-$WG_INTERFACE" -e "table ip6 wg-quick-$WG_INTERFACE" <<< "$tables"; then
            log ERR "Остались правила awg-quick; требуется проверка администратора, состояние сохранено"
            return 1
        fi
    fi
    rm -f -- "$TUNNEL_OWNER_FILE" "$WG_TMP_CONF" "$TUNNEL_PENDING_FILE" || return 1
    TUNNEL_OWNED=0
    log OK "Туннель остановлен"
}

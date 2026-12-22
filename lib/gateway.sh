#!/bin/bash

GATEWAY_OWNED=0
ISP_PORT=0
ISP_COUNT=0
ISP_PID=""
GATEWAY_ISP_MARK=0x41504d03
GATEWAY_ROUTE_TABLE=28642
GATEWAY_RULE_PRIORITY=11000
GATEWAY_PROBE_PRIORITY=11001
GATEWAY_REPLY_PRIORITY=11002
GATEWAY_ROUTE_PROTO=242
GATEWAY_TUNNEL_MARK=0x41504d01
GATEWAY_DIRECT_MARK=0x41504d02
GATEWAY_ZAPRET2_MARK=0x40000000

gateway_firewall() {
    cat <<EOF
table inet apm_gateway {
    chain permit {
    }
    chain input {
        type filter hook input priority 0; policy accept;
        iifname "$GATEWAY_INGRESS_IF" drop
    }
    chain forward {
        type filter hook forward priority 0; policy accept;
        iifname "$GATEWAY_INGRESS_IF" jump permit
        iifname "$GATEWAY_INGRESS_IF" drop
        oifname "$GATEWAY_INGRESS_IF" jump permit
        oifname "$GATEWAY_INGRESS_IF" drop
    }
}
EOF
}

gateway_cidrs() {
    local source raw line item count
    local -a items urls=() cidrs=()
    read -ra urls <<< "$2"
    for source in inline "${urls[@]}"; do
        if [[ "$source" == inline ]]; then
            raw="$1"
        else
            raw=$(curl -q -fsSL --proto '=https' --proto-redir '=https' --max-time 45 --connect-timeout 10 -- "$source") \
                || die "Не удалось загрузить список шлюза $source" >&2
        fi
        count=0
        while IFS= read -r line; do
            line="${line%$'\r'}"
            line="${line%%#*}"
            read -ra items <<< "${line//,/ }"
            for item in "${items[@]}"; do
                if is_ipv4 "$item"; then item="$item/32"; fi
                is_ipv4_cidr "$item" || die "Список шлюза ($source) содержит невалидный IPv4/CIDR" >&2
                cidrs+=("$item")
                count=$((count + 1))
            done
        done <<< "$raw"
        [[ "$source" == inline || "$count" -gt 0 ]] || die "Список шлюза $source пуст" >&2
    done
    if (( ${#cidrs[@]} )); then
        printf '%s\n' "${cidrs[@]}" | python3 "$PROJECT_ROOT/lib/collapse_routes.py" | paste -sd, -
    fi
}

gateway_routes() {
    ip -o -N -4 route show table all | awk -v table="$GATEWAY_ROUTE_TABLE" '
        { for (i=1; i<NF; i++) if ($i == "table" && $(i+1) == table) print }
    '
}

gateway_policy_rule() {
    ip -N -4 rule show pref "$GATEWAY_RULE_PRIORITY" iif "$1" fwmark "$GATEWAY_TUNNEL_MARK" \
        lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO"
}

gateway_probe_rule() {
    ip -N -4 rule show pref "$GATEWAY_PROBE_PRIORITY" iif lo oif "$1" \
        lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO"
}

gateway_reply_rules() {
    # Some iproute2 versions ignore the protocol filter on rule show.
    ip -N -4 rule show pref "$GATEWAY_REPLY_PRIORITY" | awk -v table="$GATEWAY_ROUTE_TABLE" -v proto="$GATEWAY_ROUTE_PROTO" '
        $2 == "from" && $4 == "iif" && $5 == "lo" && $6 == "lookup" && $7 == table &&
        $8 == "proto" && $9 == proto { print $3 }
    '
}

gateway_record() {
    local tmp
    tmp=$(mktemp "$RUNTIME_DIR/gateway.XXXXXX") || return 1
    if ! printf '%s %s %s %s%s\n' "$SESSION_ID" "$gateway_boot" "$GATEWAY_INGRESS_IF" "$1" "${2:+ $2}${3:+ $3}" > "$tmp" ||
        ! mv -f -- "$tmp" "$GATEWAY_FILE"; then
        rm -f -- "$tmp"
        return 1
    fi
}

gateway_prepare() {
    local actual expected gateway_boot
    [[ $(< /proc/sys/net/ipv4/ip_forward) == 1 ]] || die 'Включите net.ipv4.ip_forward на сервере шлюза'
    interface_index "$GATEWAY_INGRESS_IF" >/dev/null || die "Входящий интерфейс $GATEWAY_INGRESS_IF отсутствует"
    interface_index "$GATEWAY_WAN_IF" >/dev/null || die "WAN-интерфейс $GATEWAY_WAN_IF отсутствует"
    actual=$(run_privileged nft -s -n -y list table inet apm_gateway) \
        || die 'Загрузите базовые правила из apm gateway firewall'
    expected=$(gateway_firewall)
    [[ "${actual//[[:space:]]/}" == "${expected//[[:space:]]/}" ]] \
        || die 'Таблица apm_gateway занята или отличается от базовых правил apm gateway firewall'
    gateway_boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
    gateway_record 0 || return 1
    GATEWAY_OWNED=1
    run_privileged nft -f - <<EOF
create chain inet apm_gateway apm_session { comment "apm-$SESSION_ID"; }
EOF
}

gateway_classify_rule() {
    local match="$1" verdict
    case "$2" in
        block) verdict='drop' ;;
        direct) verdict="meta mark set $GATEWAY_DIRECT_MARK return" ;;
        tunnel) verdict="meta mark set $GATEWAY_TUNNEL_MARK return" ;;
    esac
    printf 'add rule inet apm_gateway classify meta iif %s %s %s\n' "$gateway_ingress_index" "$match" "$verdict"
}

gateway_egress_rules() {
    local ingress="$1" interface="$2" mark="$3" action="$4" reply_match=''
    local i
    local reply_rule="add rule inet apm_gateway permit meta nfproto ipv4 iif $interface oif $ingress ct direction reply ct state established,related"
    cat <<EOF
add rule inet apm_gateway permit meta nfproto ipv4 iif $ingress oif $interface meta mark $mark counter accept
add rule inet apm_gateway source_nat iif $ingress oif $interface meta mark $mark masquerade
EOF
    if [[ -n "$force_prefixes" && "$action" == tunnel ]]; then
        printf '%s ct original ip daddr @force_tunnel counter accept\n' "$reply_rule"
    fi
    if [[ "$action" == "$GATEWAY_MATCH_ACTION" || "$action" == "$GATEWAY_DEFAULT_ACTION" ]]; then
        if [[ "$GATEWAY_MATCH_ACTION" != "$GATEWAY_DEFAULT_ACTION" ]]; then
            if [[ "$action" == "$GATEWAY_MATCH_ACTION" ]]; then reply_match='ct original ip daddr @destinations'
            else reply_match='ct original ip daddr != @destinations'; fi
        fi
        # A reply on the previous egress must not keep an old DIRECT flow open.
        if [[ -n "$force_prefixes" ]]; then reply_match+=' ct original ip daddr != @force_tunnel'; fi
        for ((i=1; i<=ISP_COUNT; i++)); do reply_match+=" ct original ip daddr != @isp_$i"; done
        printf '%s %s counter accept\n' "$reply_rule" "$reply_match"
    fi
}

gateway_egress_policy() {
    local ingress="$1" wan="$2" tunnel="$3"
    if [[ -n "$block_prefixes" ]]; then
        echo "add rule inet apm_gateway permit meta nfproto ipv4 oif $ingress ct direction reply ct original ip daddr @blocked drop"
    fi
    if [[ "$GATEWAY_MATCH_ACTION" == direct || "$GATEWAY_DEFAULT_ACTION" == direct ]]; then
        gateway_egress_rules "$ingress" "$wan" "$GATEWAY_DIRECT_MARK" direct
    fi
    if (( VPN_ON )); then gateway_egress_rules "$ingress" "$tunnel" "$GATEWAY_TUNNEL_MARK" tunnel; fi
}

gateway_start_isp() {
    local manager=$$
    coproc ISP_RELAY { exec python3 -B "$PROJECT_ROOT/lib/isp.py" "$GATEWAY_INGRESS_IF" "$GATEWAY_WAN_IF" "$manager" "$SESSION_ID" <<< "$GATEWAY_ISP_ROUTES"; }
    ISP_PID=$ISP_RELAY_PID
    read -r -t 10 ISP_PORT <&"${ISP_RELAY[0]}" || return 1
    is_uint_between "$ISP_PORT" 1 65535 || return 1
    mapfile -t ISP_LISTS <<< "$ISP_PREFIXES"
    ISP_COUNT=${#ISP_LISTS[@]}
}

gateway_isp_rules() {
    local i
    for ((i=1; i<=ISP_COUNT; i++)); do
        echo "create set inet apm_gateway isp_$i { type ipv4_addr; flags interval; }"
        echo "add element inet apm_gateway isp_$i { ${ISP_LISTS[i-1]} }"
        echo "add rule inet apm_gateway classify meta iif $gateway_ingress_index ip daddr @isp_$i meta l4proto tcp meta mark set $GATEWAY_ISP_MARK return"
        gateway_classify_rule "ip daddr @isp_$i" block
    done
    cat <<EOF
create chain inet apm_gateway isp_nat { type nat hook prerouting priority -101; policy accept; }
add rule inet apm_gateway isp_nat meta iif $gateway_ingress_index meta nfproto ipv4 meta mark $GATEWAY_ISP_MARK meta l4proto tcp redirect to :$ISP_PORT
insert rule inet apm_gateway input meta iif $gateway_ingress_index meta mark $GATEWAY_ISP_MARK ct status dnat tcp dport $ISP_PORT counter accept
EOF
}

gateway_activate() {
    local sources="" source cidr priority=-90
    if [[ -n "${GATEWAY_ISP_ROUTES:-}" ]]; then
        gateway_start_isp || return 1
        priority=-110
    fi
    local gateway_ingress_index wan_index tunnel_index gateway_boot rules probe_rules routes prefixes="$1" force_prefixes="$2" block_prefixes="${3:-}"
    gateway_ingress_index=$(interface_index "$GATEWAY_INGRESS_IF") || return 1
    wan_index=$(interface_index "$GATEWAY_WAN_IF") || return 1
    if (( VPN_ON )); then
        tunnel_index=$(interface_index "$WG_INTERFACE") || return 1
        rules=$(ip -4 rule show pref "$GATEWAY_RULE_PRIORITY") || return 1
        probe_rules=$(ip -4 rule show pref "$GATEWAY_PROBE_PRIORITY") || return 1
        local reply_rules
        reply_rules=$(ip -4 rule show pref "$GATEWAY_REPLY_PRIORITY") || return 1
        routes=$(gateway_routes) || return 1
        [[ -z "$rules$probe_rules$reply_rules$routes" ]] || die 'Таблица или приоритет маршрутизации шлюза уже заняты'
        gateway_boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
        for cidr in ${ADDRESS//,/ }; do
            sources+="${sources:+ }${cidr%/*}"
        done
        gateway_record 1 "$WG_INTERFACE" "$sources" || return 1
        run_privileged ip -4 route add unreachable default metric 32767 table "$GATEWAY_ROUTE_TABLE" proto "$GATEWAY_ROUTE_PROTO" || return 1
        run_privileged ip -4 route add default dev "$WG_INTERFACE" table "$GATEWAY_ROUTE_TABLE" proto "$GATEWAY_ROUTE_PROTO" || return 1
        run_privileged ip -4 rule add pref "$GATEWAY_RULE_PRIORITY" iif "$GATEWAY_INGRESS_IF" fwmark "$GATEWAY_TUNNEL_MARK" \
            lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO" || return 1
        # Local diagnostic sockets are bound to this interface before connect.
        run_privileged ip -4 rule add pref "$GATEWAY_PROBE_PRIORITY" iif lo oif "$WG_INTERFACE" \
            lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO" || return 1
        # Kernel replies have the tunnel source address but no bound output device.
        for source in $sources; do
            run_privileged ip -4 rule add pref "$GATEWAY_REPLY_PRIORITY" iif lo from "$source/32" \
                lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO" || return 1
        done
        if [[ "${WG_MTU:-}" == adaptive ]]; then
            adapt_tunnel_mtu || return 1
            check_stop_requested
        fi
    fi
    {
        cat <<EOF
create set inet apm_gateway destinations { type ipv4_addr; flags interval; }
create chain inet apm_gateway classify { type filter hook prerouting priority $priority; policy accept; }
create chain inet apm_gateway source_nat { type nat hook postrouting priority 95; policy accept; }
add rule inet apm_gateway classify meta iif $gateway_ingress_index ip daddr 169.254.0.0/16 drop
EOF
        if [[ -n "$block_prefixes" ]]; then
            echo 'create set inet apm_gateway blocked { type ipv4_addr; flags interval; }'
            printf 'add element inet apm_gateway blocked { %s }\n' "$block_prefixes"
            gateway_classify_rule 'ip daddr @blocked' block
        fi
        if [[ -n "$force_prefixes" ]]; then
            echo 'create set inet apm_gateway force_tunnel { type ipv4_addr; flags interval; }'
            printf 'add element inet apm_gateway force_tunnel { %s }\n' "$force_prefixes"
            gateway_classify_rule 'ip daddr @force_tunnel' tunnel
        fi
        if (( ISP_COUNT )); then gateway_isp_rules; fi
        if [[ -n "$prefixes" ]]; then
            printf 'add element inet apm_gateway destinations { %s }\n' "$prefixes"
            gateway_classify_rule 'ip daddr @destinations' "$GATEWAY_MATCH_ACTION"
        fi
        gateway_classify_rule 'meta nfproto ipv4' "$GATEWAY_DEFAULT_ACTION"
        gateway_egress_policy "$gateway_ingress_index" "$wan_index" "${tunnel_index:-}"
    } | run_privileged nft -f -
}

gateway_chain_body() {
    awk -v chain="$1" '
        $1 == "chain" && $2 == chain && $3 == "{" { inside = 1; next }
        inside && $1 == "}" { complete = 1; exit }
        inside { print }
        END { if (!complete) exit 1 }
    '
}

gateway_zapret2_listener() {
    run_privileged awk -v "queue=$GATEWAY_ZAPRET2_QUEUE" '
        $1 == queue && $2 > 0 { found = 1 }
        END { exit !found }
    ' /proc/net/netfilter/nfnetlink_queue
}

gateway_zapret2_rule() {
    local direction="$1" peer="$2" remote="$3" port="$4" queue="$GATEWAY_ZAPRET2_QUEUE"
    if [[ "$direction" == out ]]; then
        printf 'ip daddr %s udp sport %s udp dport %s ' "$peer" "$port" "$remote"
    else
        printf 'ip saddr %s udp sport %s udp dport %s ' "$peer" "$remote" "$port"
    fi
    printf 'meta mark & %s == 0x00000000 counter queue flags bypass to %s comment "apm-zapret2-%s"' "$GATEWAY_ZAPRET2_MARK" "$queue" "$queue"
}

gateway_start_zapret2() {
    local port queue="$GATEWAY_ZAPRET2_QUEUE" peer="$ENDPOINT_CONNECT_HOST"
    if ! gateway_zapret2_listener; then
        log ERR "Очередь NFQUEUE $queue не подключена. Запустите настроенный nfqws2 перед APM."
        return 1
    fi
    port=$(run_privileged awg show "$WG_INTERFACE" listen-port) || return 1
    is_uint_between "$port" 1 65535 || return 1
    is_ipv4 "$peer" && is_uint_between "$ENDPOINT_PORT" 1 65535 || return 1
    # These are local outer UDP packets. The client transit hooks are separate.
    run_privileged nft -f - <<EOF
create chain inet apm_gateway zapret2_out { type filter hook output priority mangle; policy accept; }
create chain inet apm_gateway zapret2_in { type filter hook input priority mangle; policy accept; }
add rule inet apm_gateway zapret2_out $(gateway_zapret2_rule out "$peer" "$ENDPOINT_PORT" "$port")
add rule inet apm_gateway zapret2_in $(gateway_zapret2_rule in "$peer" "$ENDPOINT_PORT" "$port")
EOF
}

gateway_zapret2_rules_ready() {
    local table="$1" direction body expected port endpoint peer remote
    port=$(run_privileged awg show "$WG_INTERFACE" listen-port) || return 1
    endpoint=$(run_privileged awg show "$WG_INTERFACE" endpoints) || return 1
    # The gateway profile has exactly one outgoing peer.
    [[ "$endpoint" =~ ^[^[:space:]]+[[:blank:]]+([^[:space:]]+)$ ]] || return 1
    endpoint="${BASH_REMATCH[1]}"
    peer="${endpoint%:*}"; remote="${endpoint##*:}"
    is_ipv4 "$peer" && is_uint_between "$remote" 1 65535 && is_uint_between "$port" 1 65535 || return 1
    for direction in out in; do
        body=$(gateway_chain_body "zapret2_$direction" <<< "$table") || return 1
        expected="type filter hook ${direction}put priority -150; policy accept;"
        expected+=$(gateway_zapret2_rule "$direction" "$peer" "$remote" "$port")
        [[ "${body//[[:space:]]/}" == "${expected//[[:space:]]/}" ]] || return 1
    done
}

gateway_forwarding_rules_active() {
    local table="$1" actual expected force_prefixes='' block_prefixes=''
    actual=$(gateway_chain_body forward <<< "$table") || return 1
    expected=$(gateway_firewall | gateway_chain_body forward) || return 1
    [[ "${actual//[[:space:]]/}" == "${expected//[[:space:]]/}" ]] || return 1

    if [[ "$table" == *'set force_tunnel {'* ]] ||
        { (( VPN_ON )) && [[ "$GATEWAY_MATCH_ACTION" != tunnel && "$GATEWAY_DEFAULT_ACTION" != tunnel ]]; }; then
        force_prefixes=1
    fi
    if [[ "$table" == *'set blocked {'* ]]; then
        [[ "$(gateway_chain_body classify <<< "$table")" == *'ip daddr @blocked drop'* ]] || return 1
        block_prefixes=1
    fi
    actual=$(gateway_chain_body permit <<< "$table") || return 1
    expected=$(gateway_egress_policy "\"$GATEWAY_INGRESS_IF\"" "\"$GATEWAY_WAN_IF\"" "\"$WG_INTERFACE\"" |
        sed -n 's/^add rule inet apm_gateway permit //p') || return 1
    [[ "${actual//[[:space:]]/}" == "${expected//[[:space:]]/}" ]]
}

gateway_active_rules() {
    local owner table
    read -r owner _ < "$GATEWAY_FILE" || return 1
    [[ "$owner" == "$SESSION_ID" ]] || return 1
    table=$(run_privileged nft -s -y -t list table inet apm_gateway) || return 1
    [[ "$table" == *"comment \"apm-$owner\""* && "$table" == *'chain classify {'* && "$table" == *'chain source_nat {'* ]] || return 1
    if (( ISP_COUNT )); then
        [[ "$table" == *"chain isp_nat {"* && "$table" == *"redirect to :$ISP_PORT"* &&
           "$table" == *"ct status dnat tcp dport $ISP_PORT"* ]] || return 1
        local i
        for ((i=1; i<=ISP_COUNT; i++)); do
            [[ "$table" == *"ip daddr @isp_$i meta l4proto tcp meta mark set $GATEWAY_ISP_MARK return"* &&
               "$table" == *"ip daddr @isp_$i drop"* ]] || return 1
        done
    fi
    gateway_forwarding_rules_active "$table" || return 1
    printf '%s\n' "$table"
}

stop_gateway() {
    [[ -e "$GATEWAY_FILE" ]] || return 0
    if [[ -n "$ISP_PID" && "$ISP_PID" == "${ISP_RELAY_PID:-}" ]]; then
        kill "$ISP_PID" 2>/dev/null || true
        wait "$ISP_PID" 2>/dev/null || true
        ISP_PID=""
    fi
    local owner boot ingress routed egress sources source current_boot tables table rules routes
    read -r owner boot ingress routed egress sources < "$GATEWAY_FILE" || return 1
    [[ "$owner" =~ ^[0-9a-f-]{36}$ && "$boot" =~ ^[0-9a-f-]{36}$ && "$routed" =~ ^[01]$ ]] && valid_interface_name "$ingress" || return 1
    [[ -z "$egress" ]] || valid_interface_name "$egress" || return 1
    current_boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
    if [[ "$boot" == "$current_boot" ]]; then
        tables=$(run_privileged nft list tables) || return 1
        if grep -Fxq 'table inet apm_gateway' <<< "$tables"; then
            table=$(run_privileged nft -t list table inet apm_gateway) || return 1
            if [[ "$table" == *"comment \"apm-$owner\""* ]]; then
                {
                    echo 'flush chain inet apm_gateway permit'
                    if [[ "$table" == *'chain isp_nat {'* ]]; then
                        echo 'flush chain inet apm_gateway input'
                        echo "add rule inet apm_gateway input iifname \"$ingress\" drop"
                        echo 'delete chain inet apm_gateway isp_nat'
                    fi
                    if [[ "$table" == *'chain classify {'* ]]; then echo 'delete chain inet apm_gateway classify'; fi
                    if [[ "$table" == *'chain source_nat {'* ]]; then echo 'delete chain inet apm_gateway source_nat'; fi
                    if [[ "$table" == *'chain zapret2_out {'* ]]; then echo 'delete chain inet apm_gateway zapret2_out'; fi
                    if [[ "$table" == *'chain zapret2_in {'* ]]; then echo 'delete chain inet apm_gateway zapret2_in'; fi
                    awk '$1 == "set" && $2 ~ /^isp_[0-9]+$/ { print "delete set inet apm_gateway " $2 }' <<< "$table"
                    if [[ "$table" == *'set blocked {'* ]]; then echo 'delete set inet apm_gateway blocked'; fi
                    if [[ "$table" == *'set destinations {'* ]]; then echo 'delete set inet apm_gateway destinations'; fi
                    if [[ "$table" == *'set force_tunnel {'* ]]; then echo 'delete set inet apm_gateway force_tunnel'; fi
                } | run_privileged nft -f - || return 1
            elif [[ "$table" == *'chain apm_session {'* ]]; then
                # An exclusive claim that lost the race owns no host resources.
                (( ! routed )) || return 1
                rm -f -- "$GATEWAY_FILE" || return 1
                return 0
            fi
        fi
        if (( routed )); then
            if [[ -n "$sources" ]]; then
                rules=$(gateway_reply_rules) || return 1
                for source in $sources; do
                    is_ipv4 "$source" || return 1
                    if grep -Fxq "$source" <<< "$rules"; then
                        run_privileged ip -4 rule del pref "$GATEWAY_REPLY_PRIORITY" iif lo from "$source/32" \
                            lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO" || return 1
                    fi
                done
            fi
            if [[ -n "$egress" ]]; then
                rules=$(gateway_probe_rule "$egress") || return 1
                if [[ -n "$rules" ]]; then
                    run_privileged ip -4 rule del pref "$GATEWAY_PROBE_PRIORITY" iif lo oif "$egress" \
                        lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO" || return 1
                fi
            fi
            rules=$(gateway_policy_rule "$ingress") || return 1
            if [[ -n "$rules" ]]; then
                run_privileged ip -4 rule del pref "$GATEWAY_RULE_PRIORITY" iif "$ingress" fwmark "$GATEWAY_TUNNEL_MARK" \
                    lookup "$GATEWAY_ROUTE_TABLE" protocol "$GATEWAY_ROUTE_PROTO" || return 1
            fi
            routes=$(gateway_routes) || return 1
            if [[ -n "$routes" ]]; then
                run_privileged ip -4 route flush table "$GATEWAY_ROUTE_TABLE" proto "$GATEWAY_ROUTE_PROTO" || return 1
            fi
        fi
        if [[ "${table:-}" == *"comment \"apm-$owner\""* ]]; then
            run_privileged nft delete chain inet apm_gateway apm_session || return 1
        fi
    fi
    rm -f -- "$GATEWAY_FILE" || return 1
    GATEWAY_OWNED=0
}

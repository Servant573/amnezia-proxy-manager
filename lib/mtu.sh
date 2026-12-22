#!/bin/bash

# Only the manager changes the link or publishes a session. The short-lived
# probe has a read-only role and returns one line over a private pipe.
MTU_PROBE_PID=""
MTU_PROBE_FD=""
MTU_PATH=""
MTU_BAD=0
MTU_GOOD=0
MTU_DELAY=60
MTU_NEXT=0
MTU_RAISE_AT=0

mtu_path() {
    local route outer probe=1
    local -a mark=()
    if (( ! GATEWAY_ON )) && [[ "$ALLOWED_IPS" == 0.0.0.0/0 ]]; then mark=(mark "$FULL_TABLE"); fi
    route=$(ip -4 route get "$ENDPOINT_CONNECT_HOST" "${mark[@]}" 2>/dev/null) || return 1
    if route_uses_interface "$route" "$WG_INTERFACE"; then return 1; fi
    outer=$(underlay_mtu_for_ipv4 "$ENDPOINT_CONNECT_HOST" "$route") || return 1
    is_uint_between "$outer" 656 65535 || return 1
    if (( ! GATEWAY_ON )) && ! mtu_probe_routed; then probe=0; fi
    # Ignore cache expiry, but notice a different gateway, device or source.
    printf '%s %s %s\n' "$(mtu_limit "$((outer - 80))")" "$probe" "${route%%$'\n'*}"
}

mtu_owned() {
    local owner index boot
    read -r owner index boot < "$TUNNEL_OWNER_FILE" || return 1
    [[ "$owner" == "$WG_INTERFACE" && "$index" == "$MTU_INDEX" &&
        "$boot" == "$(< /proc/sys/kernel/random/boot_id)" &&
        "$(interface_index "$owner")" == "$index" ]]
}

mtu_publish() {
    local result="$1:$2"
    [[ "$result" != "$MTU_RESULT" ]] || return 0
    MTU_RESULT=$result
    session_write ready || die 'Не удалось сохранить результат проверки MTU'
}

mtu_set() {
    mtu_owned && [[ "$(effective_tunnel_mtu)" == "$1" ]] || return 1
    run_privileged ip link set dev "$WG_INTERFACE" mtu "$2" &&
        [[ "$(effective_tunnel_mtu)" == "$2" ]]
}

mtu_recover() {
    local current="$1" limit="$2"
    # Linux cannot send a DF packet above the current device MTU. Keep the
    # trial short and restore the old value unless both replies arrive.
    MTU_GOOD=0
    MTU_RAISE_AT=$((SECONDS + MTU_DELAY))
    if ! mtu_set "$current" "$limit"; then
        log WARN "MTU: не удалось проверить повышение до $limit"
        return 0
    fi
    if timeout 2 python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" mtu-confirm "$WG_INTERFACE" "$MTU_INDEX" "$limit" &&
        [[ "$(mtu_path)" == "$MTU_PATH" ]] && mtu_owned; then
        log OK "MTU $WG_INTERFACE: восстановлен $current → $limit"
        MTU_DELAY=60
        mtu_publish confirmed "$limit"
    else
        mtu_set "$limit" "$current" || die 'Не удалось откатить пробное повышение MTU'
        if (( MTU_DELAY < 900 )); then MTU_DELAY=$((MTU_DELAY * 2)); fi
        if (( MTU_DELAY > 900 )); then MTU_DELAY=900; fi
        MTU_RAISE_AT=$((SECONDS + MTU_DELAY))
        log WARN "MTU $WG_INTERFACE: оставлен $current, следующая попытка повышения через $MTU_DELAY с"
    fi
}

mtu_sample() {
    local current="$1" limit="$2" status="$3" selected="$4"
    if [[ "$status" == limited ]]; then
        MTU_GOOD=0
        MTU_BAD=$((MTU_BAD + 1))
        if (( MTU_BAD < 2 )); then
            log INFO "MTU $WG_INTERFACE: крупные пакеты не проходят, требуется повторная проверка"
            return 0
        fi
        MTU_BAD=0
        if ! mtu_set "$current" "$selected"; then
            log WARN "MTU: не удалось применить $selected"
            return 0
        fi
        log OK "MTU $WG_INTERFACE: два замера подтвердили снижение $current → $selected"
        MTU_RAISE_AT=$((SECONDS + MTU_DELAY))
        mtu_publish limited "$limit"
    else
        MTU_BAD=0
        if [[ "$status" != confirmed ]]; then
            MTU_GOOD=0
            mtu_publish unverified "$limit"
        elif (( current < limit )); then
            MTU_GOOD=$((MTU_GOOD + 1))
            mtu_publish limited "$limit"
            if (( MTU_GOOD >= 3 && SECONDS >= MTU_RAISE_AT )); then
                mtu_recover "$current" "$limit"
            fi
        else
            MTU_GOOD=0
            mtu_publish confirmed "$limit"
        fi
    fi
}

mtu_probe_running() {
    # Bash process substitutions do not appear in jobs -p.
    local key value
    while read -r key value; do
        if [[ "$key" == PPid: ]]; then
            [[ "$value" == "$BASHPID" ]] || return 1
            return 0
        fi
    done 2>/dev/null < "/proc/$MTU_PROBE_PID/status"
    return 1
}

mtu_stop_probe() {
    [[ -n "$MTU_PROBE_PID" ]] || return 0
    if mtu_probe_running; then kill "$MTU_PROBE_PID" 2>/dev/null || true; fi
    wait "$MTU_PROBE_PID" 2>/dev/null || true
    exec {MTU_PROBE_FD}<&-
    MTU_PROBE_PID=""
}

mtu_tick() {
    local path limit routed rest current status selected
    if [[ -n "$MTU_PROBE_PID" ]]; then
        if mtu_probe_running; then return 0; fi
        if ! read -r status selected <&"$MTU_PROBE_FD"; then status=unverified; selected=$MTU_CURRENT; fi
        mtu_stop_probe
        if ! mtu_owned || [[ "$(mtu_path)" != "$MTU_PATH" || "$(effective_tunnel_mtu)" != "$MTU_CURRENT" ]]; then
            MTU_BAD=0 MTU_GOOD=0
            return 0
        fi
        is_uint_between "$selected" 576 "$MTU_CURRENT" || return 1
        mtu_sample "$MTU_CURRENT" "${MTU_PATH%% *}" "$status" "$selected"
        return 0
    fi
    if (( SECONDS < MTU_NEXT )); then return 0; fi
    MTU_NEXT=$((SECONDS + 10))
    if ! mtu_owned || ! path=$(mtu_path); then
        MTU_PATH="" MTU_BAD=0 MTU_GOOD=0
        return 0
    fi
    if [[ "$path" != "$MTU_PATH" ]]; then
        MTU_PATH=$path
        MTU_BAD=0 MTU_GOOD=0 MTU_DELAY=60
        MTU_RAISE_AT=$((SECONDS + 60))
        MTU_NEXT=$((SECONDS + 3))
        return 0
    fi
    read -r limit routed rest <<< "$path"
    current=$(effective_tunnel_mtu) && is_uint_between "$current" 576 9000 || return 0
    if (( current > limit )); then
        if ! mtu_set "$current" "$limit"; then
            log WARN "MTU: не удалось применить предел маршрута $limit"
            return 0
        fi
        log OK "MTU $WG_INTERFACE: уменьшен по маршруту $current → $limit"
        current=$limit
    fi
    if (( ! routed )); then
        mtu_publish unrouted "$limit"
        return 0
    fi
    MTU_CURRENT=$current
    exec {MTU_PROBE_FD}< <(exec python3 -B "$PROJECT_ROOT/lib/gateway_diagnostics.py" mtu "$WG_INTERFACE" "$MTU_INDEX" "$current")
    MTU_PROBE_PID=$!
}

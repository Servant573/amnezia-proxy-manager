#!/bin/bash

CLEANUP_DONE=0
STOP_REQUESTED=0

check_stop_requested() {
    (( STOP_REQUESTED == 0 )) || exit "$STOP_REQUESTED"
}

check_deps() {
    if (( ${VPN_ON:-1} )); then check_tunnel_deps; fi
    if (( ${PROXY_ON:-1} )); then command -v 3proxy >/dev/null 2>&1 || die "3proxy не найден"; fi
    command -v curl   >/dev/null 2>&1 || die "curl не найден"
    if (( ${VPN_ON:-1} || ${GATEWAY_ON:-0} )) || [[ "${BLOCK_IPV6:-on}" == on ]]; then
        command -v python3 >/dev/null 2>&1 || die "Python 3 не найден; нужен для маршрутов и firewall"
    fi
    command -v flock  >/dev/null 2>&1 || die "flock не найден (обычно входит в util-linux)"
    command -v getent >/dev/null 2>&1 || die "getent не найден (обычно входит в libc-bin)"
    if (( ${PROXY_ON:-1} )); then command -v ss     >/dev/null 2>&1 || die "ss не найден (обычно входит в iproute2)"; fi
    if [[ "${BLOCK_IPV6:-on}" == on ]] || (( ${GATEWAY_ON:-0} || (${VPN_ON:-1} && ${PROXY_ON:-1}) )); then
        command -v sudo >/dev/null || die "sudo не найден"
        command -v nft    >/dev/null 2>&1 || die "nft не найден; установите nftables"
    fi
    command -v timeout >/dev/null 2>&1 || die "timeout не найден (coreutils)"
    if (( ${VPN_ON:-1} )) && [[ -n "$DNS" ]]; then
        command -v resolvconf >/dev/null 2>&1 || die "DNS задан, но resolvconf не найден"
    fi
}

http_proxy_healthy() {
    proxy_health_request --proxy "http://127.0.0.1:${LOCAL_HTTP_PORT}"
}

socks_proxy_healthy() {
    proxy_health_request --socks5-hostname "127.0.0.1:${LOCAL_SOCKS_PORT}"
}

run_startup_healthcheck() {
    [[ "$STARTUP_HEALTHCHECK" != "off" ]] || return 0
    log INFO "Проверяю HTTP и SOCKS через локальные прокси..."
    local failures=0
    http_proxy_healthy || failures=$((failures + 1))
    socks_proxy_healthy || failures=$((failures + 1))
    if (( failures == 0 )); then
        log OK "HTTP и SOCKS прошли стартовую проверку"
    elif [[ "$STARTUP_HEALTHCHECK" == "strict" ]]; then
        die "HTTP/SOCKS не прошли стартовую проверку"
    else
        log WARN "HTTP/SOCKS не прошли проверку; запусти diagnose для детализации"
    fi
}

do_start() {
    local gateway_networks gateway_force_tunnel gateway_block
    log INFO "========== ЗАПУСК =========="
    load_config
    check_stop_requested
    check_deps
    [[ ! -e "$SESSION_FILE" && ! -e "$TUNNEL_PENDING_FILE" && ! -e "$FULL_OWNER_FILE" && ! -e "$TUNNEL_OWNER_FILE" && ! -e "$DIRECT_RULES_FILE" && ! -e "$GUARD_FILE" && ! -e "$PID_FILE" && ! -e "$IPV6_GUARD_FILE" && ! -e "$GATEWAY_FILE" ]] \
        || die "Осталось состояние предыдущего запуска; сначала выполните stop"
    SESSION_ID=""
    session_write || die "Не удалось сохранить режим сессии"
    if (( GATEWAY_ON )); then
        if [[ -n "${LOCK_FD:-}" ]]; then
            watch_gateway </dev/null >/dev/null 2>&1 &
        fi
        gateway_prepare || die 'Не удалось подготовить шлюз'
        gateway_block=$(gateway_cidrs "$GATEWAY_BLOCK_CIDRS" "$GATEWAY_BLOCK_CIDR_URLS") \
            || die 'Не удалось подготовить список блокировки'
        gateway_networks=$(gateway_cidrs "$GATEWAY_CIDRS" "$GATEWAY_CIDR_URLS") \
            || die 'Не удалось подготовить список шлюза'
        gateway_force_tunnel=$(gateway_cidrs "$GATEWAY_FORCE_TUNNEL_CIDRS" "$GATEWAY_FORCE_TUNNEL_CIDR_URLS") \
            || die 'Не удалось подготовить список принудительного VPN'
    fi
    if (( ! GATEWAY_ON )) || [[ "$BLOCK_IPV6" == on ]]; then
        block_ipv6 || die "Не удалось установить обязательную IPv6-защиту"
    fi
    check_stop_requested
    prepare_network_targets
    check_stop_requested
    if (( PROXY_ON )); then ensure_proxy_ports_available; fi
    if (( PROXY_ON )) && [[ -n "$PROXY_MAXSEG" ]]; then
        supports_proxy_maxseg || die "PROXY_MAXSEG требует 3proxy 0.9.6+"
    fi
    if (( VPN_ON )); then
        if (( GATEWAY_ON )); then ALLOWED_IPS=0.0.0.0/0; else build_allowed_ips "$(transport_extra_routes)"; fi
        check_stop_requested
        VPN_STARTED_AT=$(date +%s)
        start_tunnel
        check_stop_requested
        if [[ -n "${GATEWAY_ZAPRET2_QUEUE:-}" ]]; then
            gateway_start_zapret2 || die 'Не удалось подключить профиль zapret2 для исходящего VPN'
            check_stop_requested
        fi
        vpn_wait_connected || die "Запуск отменён: VPN-соединение не установлено"
        check_stop_requested
        if (( ! GATEWAY_ON )) && [[ "${WG_MTU:-}" == adaptive ]]; then
            adapt_tunnel_mtu || die "Не удалось настроить адаптивный MTU"
        fi
        check_stop_requested
    fi
    if (( GATEWAY_ON )); then
        gateway_activate "$gateway_networks" "$gateway_force_tunnel" "$gateway_block" || die 'Не удалось активировать правила шлюза'
        check_stop_requested
    fi
    if (( VPN_ON && PROXY_ON )); then
        start_guard || die "Не удалось установить обязательную сетевую защиту"
        check_stop_requested
    fi
    if (( PROXY_ON )); then
        start_proxy
        check_stop_requested
        run_startup_healthcheck
        check_stop_requested

    fi
    session_write ready || die "Не удалось подтвердить готовность сессии"
    log OK "Система готова"
    if (( PROXY_ON )); then
        echo
        if colors_enabled; then
            printf '%bИспользуй:%b\n' "$GREEN" "$NC"
        else
            echo "Используй:"
        fi
        echo "  export HTTP_PROXY=http://127.0.0.1:${LOCAL_HTTP_PORT}"
        echo "  export HTTPS_PROXY=http://127.0.0.1:${LOCAL_HTTP_PORT}"
        echo "  export ALL_PROXY=socks5h://127.0.0.1:${LOCAL_SOCKS_PORT}"
        echo
    fi
}

stop_components() {
    log INFO "========== ОСТАНОВКА =========="
    sandbox_stop || return 1
    stop_gateway || return 1
    stop_proxy || return 1
    stop_tunnel || return 1
    stop_guard || return 1
    unblock_ipv6 || return 1
    rm -f -- "$SESSION_FILE" || return 1
    SESSION_OWNED=0
    log OK "Всё остановлено"
}

cleanup_check() {
    local file found=0
    secure_directory "$RUNTIME_DIR" check || return 2
    for file in "$MANAGER_PID_FILE" "$SESSION_FILE" "$PID_FILE" "$PROXY_CFG" "$TUNNEL_PENDING_FILE" \
        "$TUNNEL_OWNER_FILE" "$FULL_OWNER_FILE" "$DIRECT_RULES_FILE" "$GUARD_FILE" "$GATEWAY_FILE" \
        "$IPV6_GUARD_FILE" "$SANDBOX_FILE" "$FW_PID_FILE"; do
        [[ -e "$file" || -L "$file" ]] || continue
        printf 'APM: %s\n' "${file##*/}"
        found=1
    done
    # Older releases could leave a private key without an ownership record.
    for file in "$RUNTIME_DIR"/*.conf; do
        [[ -f "$file" && ! -L "$file" ]] || continue
        if grep -q '^PrivateKey = ' "$file"; then
            printf 'APM: %q (временный конфиг VPN)\n' "${file##*/}"
            found=1
        fi
    done
    if (( ! found )); then
        echo "В каталоге runtime нет признаков сессии APM"
    elif [[ ! -L "$MANAGER_PID_FILE" && -f "$MANAGER_PID_FILE" ]] && is_manager_running; then
        echo "Менеджер работает. Для остановки используйте apm stop"
    fi
    return "$found"
}

# A separate process survives SIGKILL of the manager. Never unlock the
# parent's shared file description, or touch a subsequent session.
watch_gateway() {
    trap - EXIT INT TERM
    exec {LOCK_FD}>&-
    LOCK_FD=""
    python3 -c '
import os, select, sys
pid = int(sys.argv[1])
poller = select.poll()
poller.register(os.pidfd_open(pid), select.POLLIN)
poller.poll()
' "$$" || while kill -0 "$$" 2>/dev/null; do sleep 1; done
    local attempt
    for attempt in {1..10}; do
        grep -Fxq "SESSION_ID=$SESSION_ID" "$SESSION_FILE" || return 0
        sleep 0.3
        do_stop cleanup "$SESSION_ID" && return 0
    done
    log ERR "Не удалось очистить шлюз после аварии"
}

do_stop() (
    # Serialize the whole operation, including signalling the manager: its
    # EXIT cleanup would otherwise stop the proxy before checking active run.
    sandbox_acquire_lock || die "Сначала завершите активный run"
    trap sandbox_release_lock EXIT
    do_stop_locked "$@"
)

do_stop_locked() {
    local manager_pid=""
    if is_manager_running; then
        [[ ${1:-} != cleanup ]] || die "Менеджер работает. Используйте apm stop"
        manager_pid=$(read_pid "$MANAGER_PID_FILE")
    else
        local unverified_pid
        if unverified_pid=$(read_pid "$MANAGER_PID_FILE") && kill -0 "$unverified_pid" 2>/dev/null; then
            if ! process_record_matches "$MANAGER_PID_FILE" "$unverified_pid" ||
                same_process_alive "$unverified_pid" "$(process_identity "$unverified_pid")"; then
                release_lock
                die "Живой PID менеджера не удалось идентифицировать; остановка запрещена"
            fi
        fi
    fi

    if [[ -n "$manager_pid" && "$manager_pid" != "$$" ]]; then
        log INFO "Останавливаю менеджер (PID $manager_pid)..."
        local identity
        identity=$(process_identity "$manager_pid") || { release_lock; return 1; }
        kill -TERM "$manager_pid" 2>/dev/null || { ! same_process_alive "$manager_pid" "$identity" || { release_lock; return 1; }; }
        if ! wait_for_process_exit "$manager_pid" "$identity" 600; then
            release_lock
            die "Менеджер не завершился за 60 секунд; состояние сохранено"
        fi
    fi

    acquire_lock
    if is_manager_running; then
        release_lock
        die "Во время остановки запущен новый менеджер; повторите stop"
    fi
    if [[ -n "${2:-}" ]] && ! grep -Fxq "SESSION_ID=$2" "$SESSION_FILE"; then
        release_lock
        return 0
    fi
    rm -f "$MANAGER_PID_FILE"
    stop_components || { release_lock; die "Остановка не завершена; состояние сохранено для повторного stop"; }
    release_lock
}


cleanup() {
    if [[ "$CLEANUP_DONE" == "1" ]]; then
        return
    fi
    CLEANUP_DONE=1
    mtu_stop_probe
    if [[ "$CONFIG_LOADED" == "1" ]]; then
        log WARN "Менеджер завершает работу, останавливаю сервисы..."
        # Startup failure must not adopt resources from a previous session.
        # Keep the guard if the process cannot be confirmed stopped.
        if (( GATEWAY_OWNED )) && ! stop_gateway; then
            log ERR 'Не удалось закрыть транзит шлюза; повторите stop'
        elif [[ "$PROXY_OWNED" == 0 ]] || stop_proxy; then
            if [[ "$TUNNEL_OWNED" == 0 ]] || stop_tunnel; then
                if [[ "$GUARD_OWNED" == 0 ]] || stop_guard; then
                    if [[ "$IPV6_OWNED" == 1 ]]; then
                        unblock_ipv6 || log ERR "IPv6-защита сохранена; повторите stop"
                    fi
                else
                    log ERR "Сетевая защита сохранена; повторите stop"
                fi
            else
                log ERR "Очистка туннеля не завершена; состояние и защита сохранены"
            fi
        else
            log ERR "3proxy не остановлен; сетевая защита сохранена"
        fi
    fi
    if [[ "$(read_pid "$MANAGER_PID_FILE" 2>/dev/null || true)" == "$$" ]]; then
        rm -f "$MANAGER_PID_FILE"
    fi
    if (( ${SESSION_OWNED:-0} )) && [[ ! -e "$PID_FILE" && ! -e "$TUNNEL_PENDING_FILE" && ! -e "$FULL_OWNER_FILE" && ! -e "$TUNNEL_OWNER_FILE" && ! -e "$DIRECT_RULES_FILE" && ! -e "$GUARD_FILE" && ! -e "$IPV6_GUARD_FILE" && ! -e "$GATEWAY_FILE" ]]; then
        rm -f -- "$SESSION_FILE"
    fi
    release_lock
}

run_manager() {
    acquire_lock
    if is_manager_running; then
        local pid
        pid=$(read_pid "$MANAGER_PID_FILE")
        release_lock
        die "Менеджер уже запущен (PID $pid)"
    fi
    local unverified_pid
    if unverified_pid=$(read_pid "$MANAGER_PID_FILE") && kill -0 "$unverified_pid" 2>/dev/null; then
        release_lock
        die "Живой PID менеджера не удалось идентифицировать; состояние сохранено"
    fi

    rm -f "$MANAGER_PID_FILE"
    write_process_record "$MANAGER_PID_FILE" "$$"
    trap cleanup EXIT
    # Complete each resource's ownership record before acting on a signal.
    STOP_REQUESTED=0
    trap 'STOP_REQUESTED=130' INT
    trap 'STOP_REQUESTED=143' TERM

    do_start
    check_stop_requested
    trap 'exit 130' INT
    trap 'exit 143' TERM
    release_lock
    log INFO "Менеджер работает. Нажми Ctrl+C для остановки."
    local active_index
    while true; do
        sleep 1
        if [[ -n "${ISP_PID:-}" && "$ISP_PID" != "${ISP_RELAY_PID:-}" ]]; then die 'Остановлен перенаправитель ISP'; fi
        if (( PROXY_ON )); then is_proxy_ready || die "Потерян активный proxy"; fi
        if (( VPN_ON && ! GATEWAY_ON )); then
            active_index=$(interface_index "$WG_INTERFACE" 2>/dev/null) || die "Потерян собственный VPN"
            [[ "$active_index" == "$(awk '{print $2}' "$TUNNEL_OWNER_FILE")" ]] || die "Потерян собственный VPN"
        fi
        if (( VPN_ON && PROXY_ON )); then guard_is_active || die "Потерян обязательный transport guard"; fi
        if (( VPN_ON )) && [[ "${WG_MTU:-}" == adaptive ]]; then mtu_tick; fi
    done
}

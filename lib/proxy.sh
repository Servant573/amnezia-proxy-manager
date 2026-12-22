#!/bin/bash

PROXY_OWNED=0

is_proxy_running() {
    local pid
    pid=$(read_pid "$PID_FILE") || return 1
    kill -0 "$pid" 2>/dev/null \
        && process_record_matches "$PID_FILE" "$pid" \
        && process_cmdline_contains "$pid" "3proxy" \
        && process_cmdline_contains "$pid" "$PROXY_CFG"
}

proxy_configured_parent_host() {
    [[ -r "$PROXY_CFG" ]] || return 1
    awk '$1 == "parent" { print $4; exit }' "$PROXY_CFG"
}

threeproxy_version() {
    3proxy --version 2>&1 \
        | sed -nE 's/.*3proxy-([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' \
        | head -1
}

threeproxy_version_at_least() {
    local required_major="$1" required_minor="$2" required_patch="$3"
    local version major minor patch
    version=$(threeproxy_version)
    [[ "$version" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
    major="${BASH_REMATCH[1]}"
    minor="${BASH_REMATCH[2]}"
    patch="${BASH_REMATCH[3]}"
    (( major > required_major \
        || (major == required_major && minor > required_minor) \
        || (major == required_major && minor == required_minor && patch >= required_patch) ))
}

supports_proxy_maxseg() {
    threeproxy_version_at_least 0 9 6
}

is_tcp_port_listening() {
    local port="$1"
    ss -H -ltn 2>/dev/null \
        | awk -v suffix=":${port}" '$4 ~ (suffix "$") { found=1 } END { exit !found }'
}

proxy_ports_listening() {
    local pid listeners port
    pid=$(read_pid "$PID_FILE") || return 1
    listeners=$(ss -H -ltnp 2>/dev/null) || return 1
    for port in "$LOCAL_HTTP_PORT" "$LOCAL_SOCKS_PORT"; do
        awk -v address="127.0.0.1:$port" -v owner="pid=$pid," \
            '$4 == address && index($0, owner) {found=1} END {exit !found}' <<< "$listeners" || return 1
    done
}

proxy_health_request() {
    local code
    code=$(curl -q -fsS --globoff --noproxy '' --connect-timeout 3 --max-time 10 \
        --output /dev/null --write-out '%{http_code}' "$@" -- "$HEALTHCHECK_URL") || return 1
    [[ "$code" =~ ^2[0-9][0-9]$ ]]
}

is_proxy_ready() {
    is_proxy_running && proxy_ports_listening
}

ensure_proxy_ports_available() {
    local port
    for port in "$LOCAL_HTTP_PORT" "$LOCAL_SOCKS_PORT"; do
        if is_tcp_port_listening "$port"; then
            die "Локальный TCP-порт $port уже занят"
        fi
    done
}

quote_3proxy() {
    local value="$1"
    value="${value//\"/\"\"}"
    printf '"%s"' "$value"
}

generate_proxy_config() {
    local parent_host="${PROXY_CONNECT_HOST:-$PROXY_HOST}"
    local socket_options=""
    if [[ -n "$PROXY_MAXSEG" ]]; then
        [[ "$PROXY_MAXSEG" =~ ^[0-9]+$ ]] || die "PROXY_MAXSEG должен быть целым числом"
        supports_proxy_maxseg \
            || die "PROXY_MAXSEG требует 3proxy 0.9.6+; установлена версия $(threeproxy_version || echo unknown)"
        socket_options=" -OcTCP_NODELAY,TCP_MAXSEG -OsTCP_NODELAY,TCP_MAXSEG"
    fi

    ( umask 077
      cat > "$PROXY_CFG" <<EOF
nscache 65536
timeouts 1 5 30 60 180 1800 15 60 15 5
log $(quote_3proxy "$PROXY_LOG_FILE")
parentretries ${PROXY_PARENT_RETRIES}
EOF
      [[ -n "$PROXY_MAXSEG" ]] && echo "maxseg ${PROXY_MAXSEG}" >> "$PROXY_CFG"
      cat >> "$PROXY_CFG" <<EOF
auth iponly
allow * 127.0.0.1
parent 1000 http ${parent_host} ${PROXY_PORT} $(quote_3proxy "$PROXY_USER") $(quote_3proxy "$PROXY_PASS")
proxy -p${LOCAL_HTTP_PORT} -i127.0.0.1${socket_options}

flush
fakeresolve
auth iponly
allow * 127.0.0.1 * * CONNECT
parent 1000 connect+ ${parent_host} ${PROXY_PORT} $(quote_3proxy "$PROXY_USER") $(quote_3proxy "$PROXY_PASS")
socks -p${LOCAL_SOCKS_PORT} -i127.0.0.1${socket_options}
EOF
    )
    chmod 600 "$PROXY_CFG"
}

start_proxy() {
    if is_proxy_running; then
        die "3proxy уже запущен; сначала выполните stop"
    fi
    rm -f "$PID_FILE"

    ensure_proxy_ports_available
    [[ ! -e "$PROXY_CFG" ]] || die "Сначала проверьте остатки 3proxy через apm cleanup"
    PROXY_OWNED=1
    generate_proxy_config
    log INFO "Запускаю 3proxy..."
    3proxy "$PROXY_CFG" &
    local proxy_pid=$!
    if ! write_process_record "$PID_FILE" "$proxy_pid"; then
        # It is our own child, not a PID recovered from disk.
        kill "$proxy_pid" 2>/dev/null || true
        wait "$proxy_pid" 2>/dev/null || true
        die "Не удалось сохранить идентификатор процесса 3proxy"
    fi
    sleep 1.2

    if is_proxy_ready; then
        log OK "3proxy запущен (HTTP :${LOCAL_HTTP_PORT}, SOCKS :${LOCAL_SOCKS_PORT})"
    else
        stop_proxy
        die "Не удалось запустить 3proxy"
    fi
}

remove_proxy_config() {
    [[ -e "$PROXY_CFG" ]] || return 0
    if [[ "$PROXY_OWNED" == 1 ]] || {
        grep -Fxq 'nscache 65536' "$PROXY_CFG" && grep -q '^parent 1000 http ' "$PROXY_CFG" &&
        grep -q '^parent 1000 connect+ ' "$PROXY_CFG"
    }; then
        rm -f -- "$PROXY_CFG"
    else
        log ERR "Неизвестный 3proxy.cfg сохранён"
        return 1
    fi
}

stop_proxy() {
    if is_proxy_running; then
        local pid identity
        pid=$(read_pid "$PID_FILE")
        identity=$(process_identity "$pid") || return 1
        kill -TERM "$pid" 2>/dev/null || { ! same_process_alive "$pid" "$identity" || return 1; }
        if ! wait_for_process_exit "$pid" "$identity" 30; then
            log ERR "3proxy не завершился; PID и сетевая защита сохранены"
            return 1
        fi
        wait "$pid" 2>/dev/null || true
        rm -f "$PID_FILE"
        log OK "3proxy остановлен"
    else
        local unverified_pid
        if unverified_pid=$(read_pid "$PID_FILE") && kill -0 "$unverified_pid" 2>/dev/null; then
            if process_record_matches "$PID_FILE" "$unverified_pid" &&
                ! same_process_alive "$unverified_pid" "$(process_identity "$unverified_pid")"; then
                rm -f "$PID_FILE"
                remove_proxy_config || return 1
                PROXY_OWNED=0
                return 0
            fi
            log ERR "PID $unverified_pid существует, но принадлежность не подтверждена; процесс не тронут"
            return 1
        fi
        rm -f "$PID_FILE"
    fi
    remove_proxy_config || return 1
    PROXY_OWNED=0
}

proxy_prepare_upstream() {
    if ! PROXY_IPS=$(resolve_ipv4_host "$PROXY_HOST"); then
        die "Не удалось получить IPv4-адрес upstream-прокси: $PROXY_HOST"
    fi
    PROXY_CONNECT_HOST="${PROXY_IPS%% *}"

    if [[ "$PROXY_CONNECT_HOST" != "$PROXY_HOST" ]]; then
        log INFO "Upstream $PROXY_HOST закреплён за IPv4 $PROXY_CONNECT_HOST на время запуска"
    fi
}

# Restore only non-secret active fields, independent of user configuration.
read_active_proxy_state() {
    local http socks parent port
    [[ -r "$PROXY_CFG" ]] || return 1
    http=$(awk '$1 == "proxy" {for(i=2;i<=NF;i++) if ($i ~ /^-p[0-9]+$/) {print substr($i,3); exit}}' "$PROXY_CFG") || return 1
    socks=$(awk '$1 == "socks" {for(i=2;i<=NF;i++) if ($i ~ /^-p[0-9]+$/) {print substr($i,3); exit}}' "$PROXY_CFG") || return 1
    parent=$(proxy_configured_parent_host) || return 1
    port=$(awk '$1 == "parent" {print $5; exit}' "$PROXY_CFG") || return 1
    is_uint_between "$http" 1 65535 && is_uint_between "$socks" 1 65535 &&
        [[ "$http" != "$socks" ]] && is_ipv4 "$parent" && is_uint_between "$port" 1 65535 || return 1
    LOCAL_HTTP_PORT="$http"; LOCAL_SOCKS_PORT="$socks"
    PROXY_CONNECT_HOST="$parent"; PROXY_PORT="$port"
}

#!/bin/bash

APP_NAME="amnezia-proxy-manager"

if [[ -z "${HOME:-}" ]]; then
    if ! IFS=: read -r _ _ _ _ _ HOME _ < <(getent passwd "$UID") || [[ "$HOME" != /* ]]; then
        printf 'Не удалось определить домашний каталог для UID %s. Задайте HOME.\n' "$UID" >&2
        exit 1
    fi
    export HOME
fi

CONFIG_HOME="${XDG_CONFIG_HOME:-${HOME}/.config}"
CACHE_HOME="${XDG_CACHE_HOME:-${HOME}/.cache}"
STATE_HOME="${XDG_STATE_HOME:-${HOME}/.local/state}"
DEFAULT_CONFIG_FILE="${CONFIG_HOME}/${APP_NAME}/config"
CONFIG_FILE="${AMNEZIA_PROXY_CONFIG:-$DEFAULT_CONFIG_FILE}"

STATE_DIR="${AMNEZIA_PROXY_STATE_DIR:-${STATE_HOME}/${APP_NAME}}"
CACHE_DIR="${AMNEZIA_PROXY_CACHE_DIR:-${CACHE_HOME}/${APP_NAME}}"
if [[ -n "${AMNEZIA_PROXY_RUNTIME_DIR:-}" ]]; then
    RUNTIME_DIR="$AMNEZIA_PROXY_RUNTIME_DIR"
elif [[ -n "${XDG_RUNTIME_DIR:-}" ]]; then
    RUNTIME_DIR="${XDG_RUNTIME_DIR}/${APP_NAME}"
else
    RUNTIME_DIR="${TMPDIR:-/tmp}/${APP_NAME}-${UID}"
fi

PROXY_CFG="${RUNTIME_DIR}/3proxy.cfg"
LOG_FILE="${STATE_DIR}/manager.log"
PROXY_LOG_FILE="${STATE_DIR}/3proxy.log"
SANDBOX_LOG_FILE="${STATE_DIR}/sandbox.log"
GATEWAY_HEALTH_FILE="${STATE_DIR}/gateway-health.json"
PID_FILE="${RUNTIME_DIR}/3proxy.pid"
MANAGER_PID_FILE="${RUNTIME_DIR}/manager.pid"
LOCK_FILE="${RUNTIME_DIR}/manager.lock"
ALLOWED_IPS_CACHE="${CACHE_DIR}/allowed_ips.txt"
TUNNEL_PENDING_FILE="${RUNTIME_DIR}/tunnel.pending"
FULL_OWNER_FILE="${RUNTIME_DIR}/full.owner"
TUNNEL_OWNER_FILE="${RUNTIME_DIR}/tunnel.owner"
DIRECT_RULES_FILE="${RUNTIME_DIR}/direct-rules.owner"
GUARD_FILE="${RUNTIME_DIR}/guard.owner"
GATEWAY_FILE="${RUNTIME_DIR}/gateway.owner"
IPV6_GUARD_FILE="${RUNTIME_DIR}/ipv6.owner"
SANDBOX_FILE="${RUNTIME_DIR}/sandbox.owner"
SESSION_FILE="${RUNTIME_DIR}/session.state"
FW_PID_FILE="${RUNTIME_DIR}/sandbox-forwarder.pid"

secure_directory() {
    local path="$1" current="/" part owner mode root_owner
    root_owner=$(stat -c %u /) || return 1
    [[ "$path" == /* && "$path" != / ]] || { echo "Требуется абсолютный путь каталога: $path" >&2; return 1; }
    local -a parts
    IFS=/ read -r -a parts <<< "$path"
    for part in "${parts[@]}"; do
        [[ -n "$part" ]] || continue
        [[ "$part" != . && "$part" != .. ]] || return 1
        current="${current%/}/$part"
        [[ ! -L "$current" ]] || { echo "Симлинк в пути запрещён: $current" >&2; return 1; }
        if [[ ! -e "$current" ]]; then
            [[ ${2:-} != check ]] || return 0
            mkdir -m 700 -- "$current" || return 1
        fi
        [[ -d "$current" ]] || return 1
        owner=$(stat -c %u -- "$current") || return 1
        mode=$(stat -c %a -- "$current") || return 1
        [[ "$owner" == "$UID" || "$owner" == "$root_owner" ]] || { echo "Чужой владелец: $current" >&2; return 1; }
        # Shared parents such as /tmp must be root-owned and sticky.
        if (( (8#$mode & 0022) != 0 )); then
            [[ "$current" != "${path%/}" && "$owner" == "$root_owner" ]] && (( (8#$mode & 01000) != 0 )) || {
                echo "Небезопасные права каталога: $current" >&2; return 1;
            }
        fi
    done
    [[ "$(stat -c %u -- "$path")" == "$UID" ]] || return 1
    [[ ${2:-} != check ]] || return 0
    chmod 700 -- "$path" || return 1
}

init_paths() {
    local path entry
    for path in "$RUNTIME_DIR" "$STATE_DIR" "$CACHE_DIR"; do
        secure_directory "$path" || return 1
        # These directories are private; reject pre-existing links/devices and
        # hard-linked files before any redirection can overwrite their targets.
        while IFS= read -r -d '' entry; do
            [[ ! -L "$entry" && -f "$entry" && -O "$entry" ]] &&
                [[ "$(stat -c %h -- "$entry" 2>/dev/null)" == 1 ]] || {
                    # A concurrent atomic write can rename an entry during the scan.
                    [[ -e "$entry" || -L "$entry" ]] || continue
                    echo "Небезопасный файл: $entry" >&2; return 1;
                }
        done < <(find "$path" -mindepth 1 -maxdepth 1 -print0)
    done
}

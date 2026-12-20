#!/bin/bash

SESSION_OWNED=0
SESSION_KEYS='SESSION_ID SESSION_PHASE VPN_ON PROXY_ON BLOCK_IPV6 WG_INTERFACE WG_MTU HEALTHCHECK_URL SANDBOX_NETNS_NAME SANDBOX_VETH_SUBNET SANDBOX_HIDE_PATHS SANDBOX_NO_PROXY SANDBOX_EXPECTED_EXIT_IP'
GATEWAY_SESSION_KEYS='GATEWAY_INGRESS_IF GATEWAY_WAN_IF GATEWAY_MATCH_ACTION GATEWAY_DEFAULT_ACTION'

session_write() {
    local tmp key version=1 keys="$SESSION_KEYS"
    if (( ${GATEWAY_ON:-0} )); then version=2; keys+=" $GATEWAY_SESSION_KEYS"; fi
    if [[ -n "${GATEWAY_ZAPRET2_QUEUE:-}" ]]; then version=3; keys+=" GATEWAY_ZAPRET2_QUEUE"; fi
    if (( ${ISP_COUNT:-0} )); then
        version=4
        keys="$SESSION_KEYS $GATEWAY_SESSION_KEYS GATEWAY_ZAPRET2_QUEUE ISP_COUNT ISP_PORT"
    fi
    SESSION_PHASE=${1:-starting}
    SESSION_ID=${SESSION_ID:-$(cat /proc/sys/kernel/random/uuid)}
    tmp=$(mktemp "$RUNTIME_DIR/session.XXXXXX") || return 1
    ( umask 077
      printf 'version=%s\n' "$version"
      for key in $keys; do printf '%s=%s\n' "$key" "${!key-}"; done
    ) > "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f -- "$tmp" "$SESSION_FILE" || { rm -f "$tmp"; return 1; }
    SESSION_OWNED=1
}

# Parse data, never shell source. Commit globals only after full validation.
session_load() {
    local line key value keys="$SESSION_KEYS" gateway=0
    local -A values=()
    [[ -f "$SESSION_FILE" && ! -L "$SESSION_FILE" && -O "$SESSION_FILE" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* && "$line" != *[[:cntrl:]]* ]] || return 1
        key=${line%%=*}; value=${line#*=}
        [[ " version $SESSION_KEYS $GATEWAY_SESSION_KEYS GATEWAY_ZAPRET2_QUEUE ISP_COUNT ISP_PORT " == *" $key "* && -z "${values[$key]+set}" ]] || return 1
        values[$key]=$value
    done < "$SESSION_FILE"
    case "${values[version]:-}" in
        1) ;;
        2) gateway=1; keys+=" $GATEWAY_SESSION_KEYS" ;;
        3)
            gateway=1; keys+=" $GATEWAY_SESSION_KEYS GATEWAY_ZAPRET2_QUEUE"
            [[ "${values[VPN_ON]:-}" == 1 ]] && is_uint_between "${values[GATEWAY_ZAPRET2_QUEUE]:-}" 0 65535 || return 1
            ;;
        4)
            gateway=1; keys+=" $GATEWAY_SESSION_KEYS GATEWAY_ZAPRET2_QUEUE ISP_COUNT ISP_PORT"
            is_uint_between "${values[ISP_COUNT]:-}" 1 32 && is_uint_between "${values[ISP_PORT]:-}" 1 65535 || return 1
            if [[ -n "${values[GATEWAY_ZAPRET2_QUEUE]:-}" ]]; then
                [[ "${values[VPN_ON]:-}" == 1 ]] && is_uint_between "${values[GATEWAY_ZAPRET2_QUEUE]}" 0 65535 || return 1
            fi
            ;;
        *) return 1 ;;
    esac
    set -- $keys
    [[ "${#values[@]}" -eq $(($# + 1)) ]] || return 1
    [[ "${values[VPN_ON]:-}" =~ ^[01]$ && "${values[PROXY_ON]:-}" =~ ^[01]$ ]] || return 1
    [[ "${values[BLOCK_IPV6]:-}" == on || "${values[BLOCK_IPV6]:-}" == off ]] || return 1
    for key in "$@"; do [[ -n "${values[$key]+set}" ]] || return 1; done
    [[ "${values[SESSION_ID]}" =~ ^[0-9a-f-]{36}$ ]] || return 1
    [[ "${values[SESSION_PHASE]}" == starting || "${values[SESSION_PHASE]}" == ready ]] || return 1
    (( values[VPN_ON] || values[PROXY_ON] || gateway )) || return 1
    if (( values[VPN_ON] )); then
        [[ "${values[WG_INTERFACE]}" =~ ^[a-zA-Z0-9_=+.-]{1,15}$ && "${values[WG_INTERFACE]}" != . && "${values[WG_INTERFACE]}" != .. ]] || return 1
    fi
    (
        for key in "$@"; do printf -v "$key" '%s' "${values[$key]}"; done
        LOG_TO_FILE=0
        STARTUP_HEALTHCHECK=off
        if (( PROXY_ON )); then validate_sandbox_config; fi
        if (( VPN_ON )); then
            [[ "$WG_MTU" == auto ]] || is_uint_between "$WG_MTU" 576 9000 || exit 1
        fi
    ) || return 1
    for key in "$@"; do printf -v "$key" '%s' "${values[$key]}"; done
    GATEWAY_ON=$gateway
    GATEWAY_ZAPRET2_QUEUE="${values[GATEWAY_ZAPRET2_QUEUE]:-}"
    WG_TMP_CONF="$RUNTIME_DIR/$WG_INTERFACE.conf"
}

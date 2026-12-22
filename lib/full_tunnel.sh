#!/bin/bash

# APM owns the full IPv4 policy. awg-quick's automatic teardown also
# removes other programs' "lookup main suppress_prefixlength 0" rules.
FULL_TABLE=28643
FULL_PROTO=244
FULL_MAIN=32764
FULL_VPN=32765

start_full_policy() {
    local table="apm4_${UID}_${SESSION_ID//-/}" rules routes address previous
    command -v nft >/dev/null && command -v sysctl >/dev/null || {
        log ERR "Полный VPN требует nft и sysctl"
        return 1
    }
    rules=$(ip -4 -N rule show) || return 1
    routes=$(ip -4 -N route show table all) || return 1
    if grep -Eq "^($FULL_MAIN|$FULL_VPN):| lookup $FULL_TABLE( |$)| fwmark $(printf '0x%x' "$FULL_TABLE")( |$)" <<< "$rules" ||
        grep -Eq " table $FULL_TABLE( |$)" <<< "$routes"; then
        log ERR "Таблица $FULL_TABLE, метка или приоритеты полного VPN заняты"
        return 1
    fi
    previous=$(< /proc/sys/net/ipv4/conf/all/src_valid_mark) || return 1
    {
        printf '%s %s\n' "$table" "$previous"
        awk '/ fwmark /' <<< "$rules"
    } > "$FULL_OWNER_FILE" || return 1
    # Match the reverse-path and UDP connection marking used by awg-quick.
    {
        echo "create table ip $table"
        echo "add chain ip $table preraw { type filter hook prerouting priority -300; }"
        echo "add chain ip $table premangle { type filter hook prerouting priority -150; }"
        echo "add chain ip $table postmangle { type filter hook postrouting priority -150; }"
        for address in ${ADDRESS//,/ }; do
            echo "add rule ip $table preraw iifname != \"$WG_INTERFACE\" ip daddr ${address%/*} fib saddr type != local drop"
        done
        echo "add rule ip $table postmangle meta l4proto udp meta mark $FULL_TABLE ct mark set meta mark"
        echo "add rule ip $table premangle meta l4proto udp meta mark set ct mark"
    } | run_privileged nft -f - || return 1
    if [[ "$previous" == 0 ]]; then
        run_privileged sysctl -q net.ipv4.conf.all.src_valid_mark=1 || return 1
    fi
    run_privileged ip -4 route add default dev "$WG_INTERFACE" table "$FULL_TABLE" proto "$FULL_PROTO" || return 1
    run_privileged ip -4 rule add pref "$FULL_MAIN" lookup main suppress_prefixlength 0 protocol "$FULL_PROTO" || return 1
    run_privileged ip -4 rule add pref "$FULL_VPN" not fwmark "$FULL_TABLE" lookup "$FULL_TABLE" protocol "$FULL_PROTO"
}

stop_full_policy() {
    [[ -f "$FULL_OWNER_FILE" ]] || return 0
    local table previous rules routes tables
    read -r table previous < "$FULL_OWNER_FILE" || return 1
    [[ "$table" =~ ^apm4_${UID}_[0-9a-f]{32}$ && "$previous" =~ ^[01]$ ]] || return 1
    rules=$(ip -4 -N rule show protocol "$FULL_PROTO") || return 1
    if grep -q "^$FULL_VPN:" <<< "$rules"; then
        run_privileged ip -4 rule del pref "$FULL_VPN" not fwmark "$FULL_TABLE" lookup "$FULL_TABLE" protocol "$FULL_PROTO" || return 1
    fi
    if grep -q "^$FULL_MAIN:" <<< "$rules"; then
        run_privileged ip -4 rule del pref "$FULL_MAIN" lookup main suppress_prefixlength 0 protocol "$FULL_PROTO" || return 1
    fi
    # The kernel removes the device route when the link is deleted.
    rules=$(ip -4 -N rule show protocol "$FULL_PROTO") || return 1
    routes=$(ip -4 -N route show table all proto "$FULL_PROTO") || return 1
    if grep -Eq "^($FULL_MAIN|$FULL_VPN):" <<< "$rules" || grep -Eq " table $FULL_TABLE( |$)" <<< "$routes"; then
        log ERR "Остались маршруты полного VPN"
        return 1
    fi
    tables=$(run_privileged nft list tables) || return 1
    if grep -Fxq "table ip $table" <<< "$tables"; then
        run_privileged nft delete table ip "$table" || return 1
    fi
    if [[ "$previous" == 0 && $(< /proc/sys/net/ipv4/conf/all/src_valid_mark) == 1 ]]; then
        rules=$(ip -4 -N rule show) || return 1
        if ! awk 'NR == FNR { original[$0]=1; next } / fwmark / && !($0 in original) { exit 1 }' "$FULL_OWNER_FILE" - <<< "$rules"; then
            log WARN "Появились новые правила fwmark. Проверьте src_valid_mark и повторите cleanup"
            return 1
        else
            run_privileged sysctl -q net.ipv4.conf.all.src_valid_mark=0 || return 1
        fi
    fi
    rm -f -- "$FULL_OWNER_FILE"
}

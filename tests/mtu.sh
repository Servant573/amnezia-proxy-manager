#!/bin/bash
set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$PROJECT_ROOT/bin/amnezia-proxy"

WG_INTERFACE=awg-test
MTU_INDEX=11
MTU_PATH="1420 1 via test"
MTU_RESULT=confirmed:1420
current_link=1420
writes=0
changes=0
log() { :; }
mtu_owned() { return 0; }
mtu_path() { echo "$MTU_PATH"; }
mtu_set() {
    [[ "$1" == "$current_link" ]] || return 1
    current_link=$2
    changes=$((changes + 1))
}
session_write() { [[ "$1" == ready ]]; writes=$((writes + 1)); }
timeout() { return 1; }

# An isolated failure, missing ICMP, or a successful packet breaks the streak.
mtu_sample 1420 1420 limited 1300
mtu_sample 1420 1420 unverified 1420
mtu_sample 1420 1420 limited 1300
mtu_sample 1420 1420 confirmed 1420
mtu_sample 1420 1420 limited 1300
[[ "$current_link" == 1420 && "$changes" == 0 ]]
mtu_sample 1420 1420 limited 1300
[[ "$current_link" == 1300 && "$MTU_RESULT" == limited:1420 && "$changes" == 1 ]]

# A stable link alone is not enough during cooldown.
for i in {1..5}; do mtu_sample 1300 1420 confirmed 1300; done
[[ "$changes" == 1 && "$writes" == 3 ]]
for delay in 120 240 480 900 900; do
    SECONDS=$MTU_RAISE_AT
    MTU_GOOD=0
    before=$changes
    mtu_sample 1300 1420 confirmed 1300
    mtu_sample 1300 1420 confirmed 1300
    [[ "$changes" == "$before" ]]
    mtu_sample 1300 1420 confirmed 1300
    [[ "$current_link" == 1300 && "$MTU_DELAY" == "$delay" ]]
    (( changes == before + 2 && MTU_RAISE_AT > SECONDS ))
done
timeout() { return 0; }
SECONDS=$MTU_RAISE_AT
for i in {1..3}; do mtu_sample 1300 1420 confirmed 1300; done
[[ "$current_link" == 1420 && "$MTU_DELAY" == 60 && "$MTU_RESULT" == confirmed:1420 ]]

# A new route needs two matching observations. Do not send through DIRECT.
mtu_path() { echo "1320 0 via wifi"; }
effective_tunnel_mtu() { echo "$current_link"; }
MTU_NEXT=0
mtu_tick
[[ "$current_link" == 1420 && -z "$MTU_PROBE_PID" ]]
SECONDS=$MTU_NEXT
mtu_tick
[[ "$current_link" == 1320 && "$MTU_RESULT" == unrouted:1320 && -z "$MTU_PROBE_PID" ]]

# Never apply a stale result obtained before the network changed.
MTU_BAD=1
MTU_CURRENT=1320
exec {MTU_PROBE_FD}< <(echo 'limited 1200')
MTU_PROBE_PID=$!
wait "$MTU_PROBE_PID"
mtu_path() { echo "1320 1 via mobile"; }
mtu_tick
[[ "$current_link" == 1320 && "$MTU_BAD" == 0 && -z "$MTU_PROBE_PID" ]]

# An in-flight probe cannot hold stop open.
exec {MTU_PROBE_FD}< <(exec sleep 30)
MTU_PROBE_PID=$!
mtu_probe_running
start=$SECONDS
mtu_stop_probe
(( SECONDS - start < 3 ))
echo 'OK: background MTU hysteresis, recovery backoff, route change and probe shutdown'

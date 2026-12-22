#!/bin/bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
image=amnezia-proxy-manager-tests:local
docker build -f "$PROJECT_ROOT/tests/Dockerfile" -t "$image" "$PROJECT_ROOT"
# Exercise the real root installation paths without touching the host.
docker run --rm -i --network none --read-only --tmpfs /root:exec --tmpfs /usr/local/bin:exec \
    --tmpfs /tmp "$image" bash -eu <<'TEST'
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
cli=/usr/local/bin/apm
make install DESTDIR=/tmp/stage
test ! -L "$cli"
make install
test "$(command -v apm)" = "$cli"
test "$(apm --version)" = "$(/root/.local/bin/apm --version)"
lib=/root/.local/libexec/amnezia-proxy-manager/current/lib
apm gateway history
apm gateway snapshot >/dev/null
test ! -e "$lib/__pycache__"
# Reproduce a legacy diagnostic invocation without -B.
python3 "$lib/gateway_diagnostics.py" history /tmp/no-history
test -f "$lib"/__pycache__/isp.*.pyc
make install
test -z "$(find "$lib/__pycache__" -name '*.pyc')"
apm gateway history
echo 'OK: reinstall after legacy diagnostics'
unlink "$cli"
make install
make install
apm --version
make uninstall
test ! -L "$cli"
echo foreign > "$cli"
if make install; then exit 1; fi
test "$(cat "$cli")" = foreign
echo 'OK: root SSH PATH, upgrade, uninstall and command collision'
TEST
docker run --rm --network none --cap-drop ALL --cap-add NET_ADMIN \
    --sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.default.disable_ipv6=0 \
    --security-opt no-new-privileges --read-only \
    --tmpfs /tmp:rw,exec,nosuid,nodev,size=64m "$image"

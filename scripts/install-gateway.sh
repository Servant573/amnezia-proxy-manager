#!/bin/bash
set -euo pipefail
shopt -s nullglob

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
packages=(bash ca-certificates coreutils curl dkms gcc iproute2 iputils-ping kmod libc-bin make nftables python3 python3-qrcode sudo util-linux
    amneziawg-dkms amneziawg-tools)
ppa_fingerprint=75C9DD72C799870E310542E24166F2C257290828
scratch=''
staged_bundle=''

fail() { printf '%s\n' "$*" >&2; exit 1; }

require_ubuntu() (
    # This file is provided by the target operating system.
    source /etc/os-release
    [[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 24.04 && "$(dpkg --print-architecture)" == amd64 ]] \
        || fail 'Установщик шлюза рассчитан на Ubuntu 24.04 amd64'
)

as_root() {
    if (( EUID == 0 )); then "$@"; else sudo -- "$@"; fi
}

require_source() {
    [[ -f "$script_dir/../Makefile" ]] || fail 'Запустите установщик из checkout или распакованного архива APM'
}

cleanup() {
    if [[ -n "$scratch" ]]; then rm -rf -- "$scratch"; fi
    if [[ -n "$staged_bundle" ]]; then rm -rf -- "$staged_bundle"; fi
}

prepare_scratch() {
    scratch=$(mktemp -d /tmp/apm-gateway.XXXXXX)
    trap cleanup EXIT
    mkdir "$scratch/no-sources" "$scratch/install-lists"
    touch "$scratch/no-sources.list"
}

read_kernel() {
    IFS= read -r kernel < "$1" || fail "Не удалось прочитать версию ядра из $1"
    [[ "$kernel" =~ ^[0-9][a-z0-9.+-]+$ ]] || fail 'Некорректная версия ядра Ubuntu'
}

download_packages() {
    local status="$1" kernel="$2" fingerprints
    [[ -s "$status" ]] || fail "Отсутствует снимок пакетов $status"
    mkdir -p "$scratch/lists/partial" "$scratch/archives/partial" "$scratch/gnupg"
    chmod 700 "$scratch/gnupg"
    cp -- "$status" "$scratch/dpkg.status"
    curl -q --proto '=https' --proto-redir '=https' -fLsS --retry 2 --connect-timeout 10 --max-time 60 \
        "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$ppa_fingerprint" -o "$scratch/amnezia.asc"
    fingerprints=$(gpg --batch --homedir "$scratch/gnupg" --with-colons --show-keys "$scratch/amnezia.asc" |
        awk -F: '$1 == "pub" { primary=1 } primary && $1 == "fpr" { print $10; primary=0 }')
    [[ "$fingerprints" == "$ppa_fingerprint" ]] || fail 'Ключ PPA AmneziaWG не совпадает с опубликованным отпечатком'

    cat > "$scratch/sources.list" <<EOF
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://archive.ubuntu.com/ubuntu noble main restricted universe multiverse
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://archive.ubuntu.com/ubuntu noble-updates main restricted universe multiverse
deb [arch=amd64 signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://security.ubuntu.com/ubuntu noble-security main restricted universe multiverse
deb [arch=amd64 signed-by=$scratch/amnezia.asc] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu noble main
EOF
    # Keep index downloads, the target package database and APT hooks isolated from the builder.
    cat > "$scratch/apt.conf" <<EOF
Dir::Etc::parts "$scratch/no-sources";
Dir::Etc::main "$scratch/no-sources.list";
Dir::Etc::sourcelist "$scratch/sources.list";
Dir::Etc::sourceparts "$scratch/no-sources";
Dir::State::status "$scratch/dpkg.status";
Dir::State::lists "$scratch/lists";
Dir::State::extended_states "$scratch/extended_states";
Dir::Cache::archives "$scratch/archives";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Acquire::Languages "none";
APT::Update::Error-Mode "any";
Debug::NoLocking "true";
EOF
    APT_CONFIG="$scratch/apt.conf" apt-get update
    APT_CONFIG="$scratch/apt.conf" apt-get --yes --no-remove --no-install-recommends --download-only \
        install "${packages[@]}" "linux-headers-$kernel"
}

install_packages() {
    local package_dir="$1" header_package="linux-headers-$2"
    local -a debs=("$package_dir"/*.deb)
    # Keep the file acquisition method available, with an empty set of package repositories.
    as_root apt-get -o "Dir::Etc::sourcelist=$scratch/no-sources.list" -o "Dir::Etc::sourceparts=$scratch/no-sources" \
        -o "Dir::State::lists=$scratch/install-lists" --yes --no-remove --no-install-recommends \
        install "${debs[@]}" "${packages[@]}" "$header_package"
}

install_apm() {
    local source="$1" config
    as_root unshare --net bash -ec 'ip link add apm-probe type amneziawg; awg show apm-probe >/dev/null' \
        || fail 'Не удалось создать AmneziaWG-интерфейс. Проверьте DKMS и загруженное ядро VPS'
    env -u BINDIR -u LIBEXECDIR -u DATADIR -u DESTDIR make -C "$source" install PREFIX="$HOME/.local"
    config=${AMNEZIA_PROXY_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/amnezia-proxy-manager/config}
    if [[ -e "$config" || -L "$config" ]]; then
        printf 'Используется существующий конфиг %s\n' "$config"
    else
        "$HOME/.local/bin/apm" --config "$config" config init --gateway
    fi
    printf 'Инструкция настройки двух VPS находится в %s\n' \
        "$HOME/.local/share/doc/amnezia-proxy-manager/docs/CONFIGURATION.md"
}

bundle_manifest() (
    cd -- "$1"
    export LC_ALL=C
    local -a debs=(packages/*.deb)
    sha256sum -- apm.tar.gz install-gateway.sh kernel "${debs[@]}"
)

case "${1:-}" in
    online)
        [[ $# == 1 ]] || fail 'Использование: install-gateway.sh online'
        require_ubuntu
        require_source
        prepare_scratch
        if ! command -v curl >/dev/null || ! command -v gpg >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
            as_root apt-get -o APT::Update::Error-Mode=any update
            as_root apt-get --yes --no-remove --no-install-recommends install ca-certificates curl gpg
        fi
        kernel=$(uname -r)
        download_packages /var/lib/dpkg/status "$kernel"
        install_packages "$scratch/archives" "$kernel"
        install_apm "$script_dir/.."
        ;;
    snapshot)
        [[ $# == 2 ]] || fail 'Использование: install-gateway.sh snapshot КАТАЛОГ'
        require_ubuntu
        mkdir -- "$2"
        cp -- /var/lib/dpkg/status "$2/dpkg.status"
        uname -r > "$2/kernel"
        ;;
    bundle)
        [[ $# == 3 ]] || fail 'Использование: install-gateway.sh bundle СНИМОК КОМПЛЕКТ'
        require_ubuntu
        require_source
        for tool in curl gpg make python3; do command -v "$tool" >/dev/null || fail "Для сборки комплекта требуется $tool"; done
        read_kernel "$2/kernel"
        [[ ! -e "$3" && ! -L "$3" ]] || fail "Каталог комплекта уже существует $3"
        prepare_scratch
        staged_bundle=$(mktemp -d -- "$(dirname -- "$3")/.apm-gateway.XXXXXX")
        download_packages "$2/dpkg.status" "$kernel"
        make -C "$script_dir/.." dist DISTDIR="$scratch/dist"
        archive=("$scratch/dist/"apm-*-linux.tar.gz)
        mv -- "${archive[0]}" "$staged_bundle/apm.tar.gz"
        cp -- "$script_dir/install-gateway.sh" "$staged_bundle/install-gateway.sh"
        printf '%s\n' "$kernel" > "$staged_bundle/kernel"
        mkdir -- "$staged_bundle/packages"
        debs=("$scratch/archives/"*.deb)
        if (( ${#debs[@]} )); then mv -- "${debs[@]}" "$staged_bundle/packages/"; fi
        bundle_manifest "$staged_bundle" > "$staged_bundle/SHA256SUMS"
        mv -T --no-clobber -- "$staged_bundle" "$3"
        [[ ! -e "$staged_bundle" ]] || fail "Каталог комплекта уже существует $3"
        staged_bundle=''
        printf 'Комплект готов в %s\n' "$3"
        ;;
    offline)
        [[ $# == 1 ]] || fail 'Использование: install-gateway.sh offline'
        require_ubuntu
        manifest=$(bundle_manifest "$script_dir") || fail 'Комплект неполный'
        [[ "$manifest" == "$(< "$script_dir/SHA256SUMS")" ]] || fail 'Контрольные суммы комплекта не совпадают'
        read_kernel "$script_dir/kernel"
        [[ "$kernel" == "$(uname -r)" ]] || fail "Комплект собран для другого ядра $kernel"
        prepare_scratch
        tar -xzf "$script_dir/apm.tar.gz" -C "$scratch"
        source_tree=("$scratch/"apm-*-linux)
        [[ ${#source_tree[@]} == 1 && -f "${source_tree[0]}/Makefile" ]] || fail 'Некорректный архив APM в комплекте'
        install_packages "$script_dir/packages" "$kernel"
        install_apm "${source_tree[0]}"
        ;;
    *) fail 'Команды установщика шлюза: online, snapshot КАТАЛОГ, bundle СНИМОК КОМПЛЕКТ, offline' ;;
esac

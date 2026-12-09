#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

readonly OPENVPN_REPO="OpenVPN/openvpn"
readonly OPENSSL_REPO="openssl/openssl"
readonly BASE_DIR="/opt/pq-openvpn"
readonly OPENSSL_LINK="${BASE_DIR}/openssl"
readonly OPENSSL_MODE_FILE="${BASE_DIR}/openssl.mode"
readonly OPENVPN_MODE_FILE="${BASE_DIR}/openvpn.mode"
readonly OPENVPN_SOURCE_BIN="/usr/local/sbin/openvpn"
readonly CONFIG_DIR="/etc/openvpn/server"
readonly SERVER_CONFIG="${CONFIG_DIR}/server.conf"
readonly SETTINGS_FILE="${CONFIG_DIR}/manager.env"
readonly PKI_DIR="${CONFIG_DIR}/pki"
readonly AUTH_DB="/var/lib/openvpn-pq/users.json"
readonly SYSCTL_STATE="/var/lib/openvpn-pq/sysctl.previous"
readonly AUTH_HELPER="/usr/local/libexec/openvpn-pq-auth"
readonly FIREWALL_HELPER="/usr/local/sbin/openvpn-pq-firewall"
readonly SERVICE_NAME="openvpn-pq-server"
readonly PROFILE_SUBDIR="openvpn-client-profiles"
readonly TUN_IPV4="10.8.0.0/24"
readonly TUN_IPV6="fd42:42:42:42::/64"
readonly GROUP_NAME="nogroup"

OPENSSL_MODE=""
OPENSSL_BIN=""
OPENSSL_LIB_DIR=""
OPENSSL_VERSION=""
OPENVPN_MODE=""
OPENVPN_BIN=""
OPENVPN_VERSION=""
PROFILE_DIR=""
PROFILE_OWNER=""
EASYRSA_BIN=""
REMOTE_HOST=""
VPN_PORT="1194"
DNS_IPV4="1.1.1.1"
DNS_IPV6="2606:4700:4700::1111"
WAN_IF4=""
WAN_IF6=""

if [[ -t 1 && -t 2 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    UI_RESET=$'\033[0m'
    UI_BOLD=$'\033[1m'
    UI_CYAN=$'\033[38;5;45m'
    UI_YELLOW=$'\033[38;5;220m'
    UI_RED=$'\033[38;5;203m'
    UI_DIM=$'\033[2m'
else
    UI_RESET=""
    UI_BOLD=""
    UI_CYAN=""
    UI_YELLOW=""
    UI_RED=""
    UI_DIM=""
fi

die() {
    printf '%b[error]%b %s\n' "$UI_RED" "$UI_RESET" "$*" >&2
    exit 1
}

info() {
    printf '\n%b[>]%b %s\n' "$UI_CYAN" "$UI_RESET" "$*"
}

warn() {
    printf '%b[! ]%b %s\n' "$UI_YELLOW" "$UI_RESET" "$*" >&2
}

ui_header() {
    local title="$1" subtitle="${2:-}"
    printf '\n%b◆ %s%b\n' "${UI_BOLD}${UI_CYAN}" "$title" "$UI_RESET"
    [[ -z "$subtitle" ]] || printf '  %b%s%b\n' "$UI_DIM" "$subtitle" "$UI_RESET"
    printf '  %b────────────────────────────────────────────────────────%b\n' "$UI_DIM" "$UI_RESET"
}

ui_option() {
    printf '  %b[%s]%b  %s\n' "${UI_BOLD}${UI_CYAN}" "$1" "$UI_RESET" "$2"
}

confirm() {
    local answer
    read -r -p "$1 [y/N]: " answer
    [[ "${answer,,}" == "y" || "${answer,,}" == "yes" ]]
}

require_root() {
    if (( EUID != 0 )); then
        command -v sudo >/dev/null 2>&1 || die "Run this script as root (sudo is not installed)."
        exec sudo -E bash "$(readlink -f "${BASH_SOURCE[0]}")" "$@"
    fi
}

check_os() {
    [[ -r /etc/os-release ]] || die "This installer supports Debian and Ubuntu."
    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == "debian" || "${ID:-}" == "ubuntu" ]] ||
        die "Unsupported distribution: ${PRETTY_NAME:-unknown}. Use Debian or Ubuntu."
    command -v apt-get >/dev/null 2>&1 || die "apt-get is required."
}

profile_location() {
    local entry owner_home
    PROFILE_OWNER="${SUDO_USER:-root}"
    entry="$(getent passwd "$PROFILE_OWNER")" || die "Could not resolve home for $PROFILE_OWNER."
    owner_home="$(cut -d: -f6 <<<"$entry")"
    [[ -n "$owner_home" && "$owner_home" == /* ]] || die "Invalid home directory for $PROFILE_OWNER."
    PROFILE_DIR="${owner_home}/${PROFILE_SUBDIR}"
}

install_prerequisites() {
    info "Installing build and runtime prerequisites"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y \
        autoconf automake build-essential ca-certificates curl easy-rsa \
        libcap-ng-dev liblz4-dev liblzo2-dev libnl-genl-3-dev libpam0g-dev \
        libsystemd-dev libtool iproute2 iptables pkg-config python3 \
        openssl libssl-dev zlib1g-dev
    unset DEBIAN_FRONTEND

    command -v python3 >/dev/null 2>&1 || die "python3 was not installed."
    command -v iptables >/dev/null 2>&1 || die "iptables was not installed."
    command -v ip6tables >/dev/null 2>&1 || die "ip6tables is required for dual-stack VPN forwarding."
    ip6tables -t nat -S >/dev/null 2>&1 ||
        die "The installed ip6tables does not support IPv6 NAT (MASQUERADE)."
    getent group "$GROUP_NAME" >/dev/null || die "Required system group '$GROUP_NAME' is missing."

    resolve_easyrsa
}

resolve_easyrsa() {
    EASYRSA_BIN="$(command -v easyrsa || true)"
    if [[ -z "$EASYRSA_BIN" && -x /usr/share/easy-rsa/easyrsa ]]; then
        EASYRSA_BIN="/usr/share/easy-rsa/easyrsa"
    fi
    [[ -x "$EASYRSA_BIN" ]] || die "Easy-RSA was not installed."
}

release_metadata() {
    local repo="$1"
    local prefix="$2"
    python3 - "$repo" "$prefix" <<'PY'
import json
import html
import re
import sys
import urllib.request

repo, prefix = sys.argv[1:3]
headers = {"Accept": "application/vnd.github+json", "User-Agent": "pq-openvpn-builder"}
if repo == "openssl/openssl":
    request = urllib.request.Request("https://openssl-library.org/source/", headers=headers)
    with urllib.request.urlopen(request, timeout=30) as response:
        page = response.read().decode("utf-8")
    rows = re.findall(r"<tr\b[^>]*>.*?</tr>", page, re.I | re.S)
    lts_versions = []
    for row in rows:
        text = html.unescape(re.sub(r"<[^>]+>", " ", row))
        if not re.search(r"\bLTS\b", text, re.I):
            continue
        lts_versions.extend(re.findall(r"openssl-(\d+\.\d+\.\d+)\.tar\.gz", row))
    if not lts_versions:
        raise SystemExit("Could not identify the current OpenSSL LTS release on the official downloads page.")
    version = max(lts_versions, key=lambda value: tuple(map(int, value.split("."))))
    request = urllib.request.Request(
        f"https://api.github.com/repos/{repo}/releases/tags/openssl-{version}",
        headers=headers,
    )
else:
    request = urllib.request.Request(
        f"https://api.github.com/repos/{repo}/releases/latest",
        headers=headers,
    )
with urllib.request.urlopen(request, timeout=30) as response:
    release = json.load(response)
tag = release.get("tag_name", "")
version = tag.removeprefix("v").removeprefix("openssl-")
asset_name = f"{prefix}{version}.tar.gz"
asset = next((item for item in release.get("assets", []) if item.get("name") == asset_name), None)
digest = asset.get("digest", "") if asset else ""
url = asset.get("browser_download_url", "") if asset else ""
if not tag or not asset or not url or not digest.startswith("sha256:"):
    raise SystemExit(f"Latest release for {repo} does not expose a SHA-256-verified {asset_name} asset.")
print(tag)
print(version)
print(asset_name)
print(url)
print(digest.split(":", 1)[1])
PY
}

supported_openssl_lts_versions() {
    python3 - <<'PY'
import html
import re
import urllib.request

request = urllib.request.Request(
    "https://openssl-library.org/source/",
    headers={"User-Agent": "pq-openvpn-builder"},
)
with urllib.request.urlopen(request, timeout=30) as response:
    page = response.read().decode("utf-8")

versions = []
for row in re.findall(r"<tr\b[^>]*>.*?</tr>", page, re.I | re.S):
    text = html.unescape(re.sub(r"<[^>]+>", " ", row))
    if re.search(r"\bLTS\b", text, re.I):
        versions.extend(re.findall(r"openssl-(\d+\.\d+\.\d+)\.tar\.gz", row))
if not versions:
    raise SystemExit("Could not identify the current OpenSSL LTS release on the official downloads page.")
for version in sorted(set(versions), key=lambda value: tuple(map(int, value.split("."))), reverse=True):
    print(version)
PY
}

download_release() {
    local repo="$1"
    local prefix="$2"
    local destination="$3"
    local -a metadata
    mapfile -t metadata < <(release_metadata "$repo" "$prefix") ||
        die "Could not read verified release metadata for $repo."
    (( ${#metadata[@]} == 5 )) || die "Malformed release metadata for $repo."

    local tag="${metadata[0]}"
    local version="${metadata[1]}"
    local asset_name="${metadata[2]}"
    local url="${metadata[3]}"
    local digest="${metadata[4]}"

    mkdir -p "$destination"
    local archive="${destination}/${asset_name}"
    curl --fail --location --silent --show-error --retry 3 "$url" -o "$archive"
    printf '%s  %s\n' "$digest" "$archive" | sha256sum --check --status ||
        die "SHA-256 verification failed for $asset_name."

    printf '%s\n%s\n%s\n' "$tag" "$version" "$archive"
}

save_openssl_selection() {
    printf '%s\n%s\n' "$OPENSSL_MODE" "$OPENSSL_VERSION" >"$OPENSSL_MODE_FILE"
    chmod 0644 "$OPENSSL_MODE_FILE"
}

save_openvpn_selection() {
    printf '%s\n%s\n' "$OPENVPN_MODE" "$OPENVPN_VERSION" >"$OPENVPN_MODE_FILE"
    printf '%s\n' "$OPENVPN_VERSION" >"${BASE_DIR}/openvpn.version"
    chmod 0644 "$OPENVPN_MODE_FILE" "${BASE_DIR}/openvpn.version"
}

load_openssl_selection() {
    local stored_mode stored_version
    stored_mode="$(sed -n '1p' "$OPENSSL_MODE_FILE" 2>/dev/null || true)"
    stored_version="$(sed -n '2p' "$OPENSSL_MODE_FILE" 2>/dev/null || true)"
    if [[ -z "$stored_mode" && -x "${OPENSSL_LINK}/bin/openssl" ]]; then
        stored_mode="custom"
        stored_version="$(cat "${BASE_DIR}/openssl.version" 2>/dev/null || true)"
    fi

    case "$stored_mode" in
        system)
            OPENSSL_MODE="system"
            OPENSSL_BIN="/usr/bin/openssl"
            OPENSSL_LIB_DIR="$(pkg-config --variable=libdir openssl 2>/dev/null || true)"
            ;;
        custom)
            OPENSSL_MODE="custom"
            OPENSSL_BIN="${OPENSSL_LINK}/bin/openssl"
            OPENSSL_LIB_DIR="${OPENSSL_LINK}/lib"
            ;;
        *)
            return 1
            ;;
    esac

    [[ -x "$OPENSSL_BIN" ]] || return 1
    OPENSSL_VERSION="$stored_version"
    [[ -n "$OPENSSL_VERSION" ]] || OPENSSL_VERSION="$("$OPENSSL_BIN" version | awk '{print $2}')"
    [[ -n "$OPENSSL_VERSION" ]]
}

repo_openvpn_path() {
    local path
    while IFS= read -r path; do
        [[ "$path" =~ ^/(usr/)?(sbin|bin)/openvpn$ && -x "$path" ]] || continue
        printf '%s\n' "$path"
        return 0
    done < <(dpkg-query -L openvpn 2>/dev/null)
    return 1
}

load_openvpn_selection() {
    local stored_mode stored_version
    stored_mode="$(sed -n '1p' "$OPENVPN_MODE_FILE" 2>/dev/null || true)"
    stored_version="$(sed -n '2p' "$OPENVPN_MODE_FILE" 2>/dev/null || true)"

    if [[ -z "$stored_mode" && -x "$OPENVPN_SOURCE_BIN" &&
          -f "${BASE_DIR}/openvpn.version" ]]; then
        stored_mode="source"
    fi

    case "$stored_mode" in
        repo)
            OPENVPN_MODE="repo"
            OPENVPN_BIN="$(repo_openvpn_path)" || return 1
            ;;
        source)
            OPENVPN_MODE="source"
            OPENVPN_BIN="$OPENVPN_SOURCE_BIN"
            ;;
        *)
            return 1
            ;;
    esac

    [[ -x "$OPENVPN_BIN" ]] || return 1
    OPENVPN_VERSION="$stored_version"
    [[ -n "$OPENVPN_VERSION" ]] ||
        OPENVPN_VERSION="$("$OPENVPN_BIN" --version 2>/dev/null | awk 'NR == 1 {print $2}')"
    [[ -n "$OPENVPN_VERSION" ]]
}

openssl_supports_hybrid_group() {
    [[ -x "$OPENSSL_BIN" ]] &&
        "$OPENSSL_BIN" list -tls1_3 -tls-groups 2>/dev/null |
            tr ':' '\n' |
            sed 's/^[[:space:]]*//; s/[[:space:]]*$//' |
            grep -Fxq 'X25519MLKEM768'
}

build_openssl_lts() {
    local tmpdir tag version archive source_dir install_dir jobs
    local -a release_info
    tmpdir="$(mktemp -d "${BASE_DIR}/openssl-build.XXXXXX")"
    mapfile -t release_info < <(download_release "$OPENSSL_REPO" "openssl-" "$tmpdir") ||
        die "Could not download verified OpenSSL source."
    (( ${#release_info[@]} == 3 )) || die "Malformed OpenSSL release data."
    tag="${release_info[0]}"
    version="${release_info[1]}"
    archive="${release_info[2]}"
    install_dir="${BASE_DIR}/openssl-${version}"

    if [[ -x "${OPENSSL_LINK}/bin/openssl" ]] &&
       "${OPENSSL_LINK}/bin/openssl" version | grep -Fq "OpenSSL ${version}"; then
        OPENSSL_BIN="${OPENSSL_LINK}/bin/openssl"
        openssl_supports_hybrid_group ||
            die "The installed OpenSSL build does not expose X25519MLKEM768."
        rm -rf -- "$tmpdir"
        info "OpenSSL ${version} is already installed."
        OPENSSL_MODE="custom"
        OPENSSL_LIB_DIR="${OPENSSL_LINK}/lib"
        OPENSSL_VERSION="$version"
        return
    fi

    info "Building OpenSSL ${version} (${tag})"
    mkdir -p "$install_dir"
    tar -xzf "$archive" -C "$tmpdir"
    source_dir="$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type d ! -name 'openssl-build.*' -print -quit)"
    [[ -n "$source_dir" && -x "${source_dir}/Configure" ]] || die "OpenSSL source archive layout was unexpected."

    jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '2')"
    (( jobs > 4 )) && jobs=4
    (
        cd "$source_dir"
        ./Configure --prefix="$install_dir" --libdir=lib --openssldir="${install_dir}/ssl" shared zlib
        make -j"$jobs"
        make install_sw
    )
    ln -sfn "$install_dir" "$OPENSSL_LINK"
    printf '%s\n' "$version" >"${BASE_DIR}/openssl.version"
    rm -rf -- "$tmpdir"

    [[ -x "${OPENSSL_LINK}/bin/openssl" ]] || die "OpenSSL installation did not produce its command-line tool."
    OPENSSL_MODE="custom"
    OPENSSL_BIN="${OPENSSL_LINK}/bin/openssl"
    OPENSSL_LIB_DIR="${OPENSSL_LINK}/lib"
    OPENSSL_VERSION="$version"
    "$OPENSSL_BIN" version
    openssl_supports_hybrid_group ||
        die "This OpenSSL build does not expose the X25519MLKEM768 TLS group; refusing a classical fallback."
}

select_openssl() {
    local lts_versions lts_version lts_series system_version
    lts_versions="$(supported_openssl_lts_versions)" ||
        die "Could not identify supported OpenSSL LTS releases."
    lts_series=""

    if [[ -x /usr/bin/openssl ]]; then
        OPENSSL_BIN="/usr/bin/openssl"
        system_version="$(/usr/bin/openssl version 2>/dev/null | awk '{print $2}')"
        while IFS= read -r lts_version; do
            [[ -n "$lts_version" ]] || continue
            if [[ "$system_version" == "${lts_version%.*}."* ]]; then
                lts_series="${lts_version%.*}"
                break
            fi
        done <<<"$lts_versions"

        if [[ -n "$lts_series" ]] && openssl_supports_hybrid_group; then
            OPENSSL_MODE="system"
            OPENSSL_LIB_DIR="$(pkg-config --variable=libdir openssl 2>/dev/null || true)"
            OPENSSL_VERSION="$system_version"
            info "Using ${PRETTY_NAME:-${ID:-Linux}} system OpenSSL ${system_version}: supported LTS series with X25519MLKEM768 support."
            return
        fi

        if [[ -z "$system_version" ]]; then
            warn "Could not read the installed distro OpenSSL version."
        elif [[ -z "$lts_series" ]]; then
            info "Distro OpenSSL ${system_version} is not in a currently supported LTS series; building the latest LTS."
        else
            info "Distro OpenSSL ${system_version} does not expose X25519MLKEM768; building the latest LTS."
        fi
    else
        info "No distro OpenSSL binary was found; building the latest LTS."
    fi

    build_openssl_lts
}

openvpn_uses_selected_openssl() {
    local openvpn_bin="${1:-$OPENVPN_BIN}"
    local openvpn_dependencies openssl_dependencies openvpn_ssl openssl_ssl
    local openvpn_crypto openssl_crypto
    [[ -x "$openvpn_bin" ]] || return 1
    if [[ "$OPENSSL_MODE" == "custom" ]]; then
        openvpn_dependencies="$(LD_LIBRARY_PATH="${OPENSSL_LIB_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" ldd "$openvpn_bin" 2>/dev/null)" ||
            return 1
        grep -F 'libssl.so' <<<"$openvpn_dependencies" | grep -Fq "${BASE_DIR}/openssl-" &&
            grep -F 'libcrypto.so' <<<"$openvpn_dependencies" | grep -Fq "${BASE_DIR}/openssl-"
        return
    fi

    openvpn_dependencies="$(env -u LD_LIBRARY_PATH ldd "$openvpn_bin" 2>/dev/null)" || return 1
    openssl_dependencies="$(env -u LD_LIBRARY_PATH ldd "$OPENSSL_BIN" 2>/dev/null)" || return 1
    openvpn_ssl="$(awk '$1 ~ /^libssl\.so/ {print $3; exit}' <<<"$openvpn_dependencies")"
    openssl_ssl="$(awk '$1 ~ /^libssl\.so/ {print $3; exit}' <<<"$openssl_dependencies")"
    openvpn_crypto="$(awk '$1 ~ /^libcrypto\.so/ {print $3; exit}' <<<"$openvpn_dependencies")"
    openssl_crypto="$(awk '$1 ~ /^libcrypto\.so/ {print $3; exit}' <<<"$openssl_dependencies")"
    [[ -n "$openvpn_ssl" && -n "$openssl_ssl" &&
       -n "$openvpn_crypto" && -n "$openssl_crypto" &&
       -f "$openvpn_ssl" && -f "$openssl_ssl" &&
       -f "$openvpn_crypto" && -f "$openssl_crypto" &&
       "$(readlink -f "$openvpn_ssl")" == "$(readlink -f "$openssl_ssl")" &&
       "$(readlink -f "$openvpn_crypto")" == "$(readlink -f "$openssl_crypto")" ]]
}

openvpn_accepts_hybrid_group_option() {
    local openvpn_bin="${1:-$OPENVPN_BIN}"
    local test_config
    # --show-groups exits after parsing; its output is not a PQ capability check.
    test_config="$(mktemp "${BASE_DIR}/openvpn-options.XXXXXX")" || return 1
    if ! printf 'tls-groups X25519MLKEM768\n' >"$test_config"; then
        rm -f -- "$test_config"
        return 1
    fi
    if [[ "$OPENSSL_MODE" == "custom" ]]; then
        if ! env LD_LIBRARY_PATH="$OPENSSL_LIB_DIR${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
            "$openvpn_bin" --config "$test_config" --show-groups >/dev/null 2>&1; then
            rm -f -- "$test_config"
            return 1
        fi
    elif ! env -u LD_LIBRARY_PATH "$openvpn_bin" --config "$test_config" --show-groups >/dev/null 2>&1; then
        rm -f -- "$test_config"
        return 1
    fi
    rm -f -- "$test_config"
}

try_repo_openvpn() {
    local candidate version_output
    openssl_supports_hybrid_group || {
        warn "The selected system OpenSSL no longer exposes X25519MLKEM768."
        return 1
    }
    candidate="$(repo_openvpn_path)" || {
        warn "The distro OpenVPN package did not provide a usable OpenVPN executable."
        return 1
    }

    version_output="$(env -u LD_LIBRARY_PATH "$candidate" --version 2>/dev/null)" || {
        warn "The distro OpenVPN executable could not report its version."
        return 1
    }
    if ! grep -Fq '[SSL (OpenSSL)]' <<<"$version_output"; then
        warn "The distro OpenVPN package is not using the OpenSSL TLS backend."
        return 1
    fi

    if ! openvpn_uses_selected_openssl "$candidate"; then
        warn "The distro OpenVPN package is not linked to the selected system OpenSSL."
        return 1
    fi

    if ! openvpn_accepts_hybrid_group_option "$candidate"; then
        warn "The distro OpenVPN package rejected the tls-groups directive."
        return 1
    fi

    OPENVPN_MODE="repo"
    OPENVPN_BIN="$candidate"
    OPENVPN_VERSION="$(awk 'NR == 1 {print $2}' <<<"$version_output")"
    [[ "$OPENVPN_VERSION" =~ ^[0-9]+(\.[0-9]+)+$ ]] || {
        warn "Could not parse the distro OpenVPN version."
        return 1
    }
    info "Using distro OpenVPN ${OPENVPN_VERSION}; OpenSSL linkage and hybrid TLS-group configuration checks passed."
}

build_openvpn_from_source() {
    local tmpdir tag version archive source_dir jobs configure_help
    local -a release_info
    OPENVPN_MODE="source"
    OPENVPN_BIN="$OPENVPN_SOURCE_BIN"
    tmpdir="$(mktemp -d "${BASE_DIR}/openvpn-build.XXXXXX")"
    mapfile -t release_info < <(download_release "$OPENVPN_REPO" "openvpn-" "$tmpdir") ||
        die "Could not download verified OpenVPN source."
    (( ${#release_info[@]} == 3 )) || die "Malformed OpenVPN release data."
    tag="${release_info[0]}"
    version="${release_info[1]}"
    archive="${release_info[2]}"

    if [[ -x "$OPENVPN_BIN" ]] &&
       "$OPENVPN_BIN" --version 2>/dev/null | head -n 1 | grep -Fq "OpenVPN ${version}"; then
        if openvpn_uses_selected_openssl; then
            openvpn_accepts_hybrid_group_option ||
                die "The source-built OpenVPN does not accept the required tls-groups directive."
            OPENVPN_VERSION="$version"
            save_openvpn_selection
            rm -rf -- "$tmpdir"
            info "OpenVPN ${version} is already installed and linked to the selected OpenSSL."
            return
        fi
        info "Rebuilding OpenVPN to link it to the selected OpenSSL."
    fi

    info "Building OpenVPN ${version} (${tag}) against the selected OpenSSL"
    tar -xzf "$archive" -C "$tmpdir"
    source_dir="$(find "$tmpdir" -mindepth 1 -maxdepth 1 -type d ! -name 'openvpn-build.*' -print -quit)"
    [[ -n "$source_dir" && -x "${source_dir}/configure" ]] || die "OpenVPN source archive layout was unexpected."

    jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '2')"
    (( jobs > 4 )) && jobs=4
    (
        if [[ "$OPENSSL_MODE" == "custom" ]]; then
            export PKG_CONFIG_PATH="${OPENSSL_LIB_DIR}/pkgconfig"
            export CPPFLAGS="-I${OPENSSL_LINK}/include"
            export LDFLAGS="-L${OPENSSL_LIB_DIR} -Wl,-rpath,${OPENSSL_LIB_DIR}"
            export LD_LIBRARY_PATH="${OPENSSL_LIB_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
        else
            unset PKG_CONFIG_PATH CPPFLAGS LDFLAGS LD_LIBRARY_PATH
        fi
        cd "$source_dir"
        configure_help="$(./configure --help)"
        local -a configure_args
        configure_args=(
            --prefix=/usr/local
            --sbindir=/usr/local/sbin
            --sysconfdir=/etc
            --localstatedir=/var
            --with-crypto-library=openssl
        )
        grep -q -- '--enable-systemd' <<<"$configure_help" && configure_args+=(--enable-systemd)
        ./configure "${configure_args[@]}"
        make -j"$jobs"
        make install
    )
    rm -rf -- "$tmpdir"

    "$OPENVPN_BIN" --version | head -n 3
    openvpn_uses_selected_openssl ||
        die "OpenVPN is not dynamically linked to the selected OpenSSL build; refusing to continue."
    openvpn_accepts_hybrid_group_option ||
        die "The source-built OpenVPN does not accept the required tls-groups directive."
    OPENVPN_VERSION="$version"
    save_openvpn_selection
}

select_openvpn() {
    local previous_mode=""
    if load_openvpn_selection; then
        previous_mode="$OPENVPN_MODE"
    fi

    if [[ "$OPENSSL_MODE" == "system" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        if apt-get install -y openvpn; then
            unset DEBIAN_FRONTEND
            if try_repo_openvpn; then
                if [[ "$previous_mode" == "source" ]]; then
                    rm -f -- "$OPENVPN_SOURCE_BIN"
                fi
                save_openvpn_selection
                return
            fi
        else
            unset DEBIAN_FRONTEND
            warn "Could not install the distro OpenVPN package; falling back to a source build."
        fi
    else
        info "The selected OpenSSL was built separately; the distro OpenVPN binary cannot be used with it."
    fi

    info "Building OpenVPN from source against the selected OpenSSL as the fail-closed fallback."
    build_openvpn_from_source
}

create_auth_helper() {
    info "Installing the password verifier"
    install -d -o root -g "$GROUP_NAME" -m 0750 /var/lib/openvpn-pq
    if [[ ! -e "$AUTH_DB" ]]; then
        printf '{"users":{}}\n' >"$AUTH_DB"
    fi
    chown root:"$GROUP_NAME" "$AUTH_DB"
    chmod 0640 "$AUTH_DB"

    install -d -o root -g root -m 0755 /usr/local/libexec
    cat >"$AUTH_HELPER" <<'PY'
#!/usr/bin/python3
import grp
import hashlib
import hmac
import json
import os
import pathlib
import secrets
import sys
import tempfile

DB = pathlib.Path("/var/lib/openvpn-pq/users.json")
GROUP = "nogroup"
ITERATIONS = 600_000
KEY_BYTES = 64

def valid_name(value):
    import re
    return bool(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,31}", value))

def read_db():
    data = json.loads(DB.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or not isinstance(data.get("users"), dict):
        raise ValueError("invalid auth database")
    return data

def write_db(data):
    fd, temp_name = tempfile.mkstemp(prefix=".users.", dir=str(DB.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(data, output, separators=(",", ":"), sort_keys=True)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.chown(temp_name, 0, grp.getgrnam(GROUP).gr_gid)
        os.chmod(temp_name, 0o640)
        os.replace(temp_name, DB)
    finally:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass

def hash_password(password, salt):
    return hashlib.pbkdf2_hmac(
        "sha512", password.encode("utf-8"), salt, ITERATIONS, dklen=KEY_BYTES
    )

def set_password(mode, name, password):
    if not valid_name(name) or not password or len(password) > 1024:
        raise ValueError("invalid username or password")
    data = read_db()
    users = data["users"]
    if mode == "add" and name in users:
        raise ValueError("client already exists")
    if mode == "set" and name not in users:
        raise ValueError("client does not exist")
    salt = secrets.token_bytes(16)
    users[name] = {
        "salt": salt.hex(),
        "hash": hash_password(password, salt).hex(),
        "scheme": "pbkdf2-sha512",
        "cert_cn": name,
    }
    write_db(data)

def authenticate(path):
    raw = pathlib.Path(path).read_bytes().splitlines()
    if len(raw) != 2:
        return 1
    try:
        name, password = (part.decode("utf-8") for part in raw)
        common_name = os.environ.get("common_name", "")
        if not valid_name(name) or name != common_name:
            return 1
        record = read_db()["users"].get(name)
        if (not record or record.get("cert_cn") != common_name or
                record.get("scheme") != "pbkdf2-sha512"):
            return 1
        salt = bytes.fromhex(record["salt"])
        expected = bytes.fromhex(record["hash"])
        actual = hash_password(password, salt)
        return 0 if hmac.compare_digest(actual, expected) else 1
    except Exception:
        print("OpenVPN password verification failed.", file=sys.stderr)
        return 1

def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "auth":
        if len(sys.argv) != 3:
            return 1
        return authenticate(sys.argv[2])
    if len(sys.argv) == 2 and sys.argv[1] not in ("list", "add", "set"):
        return authenticate(sys.argv[1])
    if len(sys.argv) >= 2 and sys.argv[1] in ("add", "set"):
        values = sys.stdin.buffer.read().splitlines()
        if len(values) != 2:
            print("Expected username and password on standard input.", file=sys.stderr)
            return 1
        try:
            name, password = (item.decode("utf-8") for item in values)
            set_password(sys.argv[1], name, password)
            return 0
        except Exception as error:
            print(f"Could not update client password: {error}", file=sys.stderr)
            return 1
    if len(sys.argv) == 3 and sys.argv[1] == "remove":
        try:
            data = read_db()
            data["users"].pop(sys.argv[2], None)
            write_db(data)
            return 0
        except Exception as error:
            print(f"Could not remove client: {error}", file=sys.stderr)
            return 1
    if len(sys.argv) == 2 and sys.argv[1] == "list":
        try:
            for name in sorted(read_db()["users"]):
                print(name)
            return 0
        except Exception as error:
            print(f"Could not list clients: {error}", file=sys.stderr)
            return 1
    print("Usage: openvpn-pq-auth auth FILE | add | set | remove USER | list", file=sys.stderr)
    return 2

if __name__ == "__main__":
    raise SystemExit(main())
PY
    chown root:"$GROUP_NAME" "$AUTH_HELPER"
    chmod 0750 "$AUTH_HELPER"
}

configure_easyrsa() {
    resolve_easyrsa
    export EASYRSA_PKI="$PKI_DIR"
    export EASYRSA_BATCH=1
    export EASYRSA_ALGO=rsa
    export EASYRSA_KEY_SIZE=3072
    export EASYRSA_DIGEST=sha384
    export EASYRSA_CA_EXPIRE=3650
    export EASYRSA_CERT_EXPIRE=825
}

initialize_pki() {
    if [[ -s "${PKI_DIR}/issued/server.crt" && -s "${PKI_DIR}/private/server.key" ]]; then
        return
    fi
    info "Creating an RSA-3072 certificate authority and server certificate"
    install -d -o root -g root -m 0700 "$PKI_DIR"
    configure_easyrsa
    export EASYRSA_REQ_CN="OpenVPN-PQ-CA"
    "$EASYRSA_BIN" --batch init-pki
    "$EASYRSA_BIN" --batch build-ca nopass
    export EASYRSA_REQ_CN="server"
    "$EASYRSA_BIN" --batch gen-req server nopass
    "$EASYRSA_BIN" --batch sign-req server server
    "$EASYRSA_BIN" --batch gen-crl
    chmod 0600 "${PKI_DIR}/private/ca.key" "${PKI_DIR}/private/server.key"
}

select_dns_provider() {
    local choice
    ui_header "DNS PROVIDER" "Choose the resolver used by generated client profiles"
    ui_option 1 "Cloudflare         1.1.1.1 / 2606:4700:4700::1111"
    ui_option 2 "Google             8.8.8.8 / 2001:4860:4860::8888"
    ui_option 3 "Quad9 Secure       9.9.9.9 / 2620:fe::fe  (malware blocking)"
    ui_option 4 "AdGuard            94.140.14.14 / 2a10:50c0::ad1:ff"
    ui_option 5 "AdGuard Family     94.140.14.15 / 2a10:50c0::bad1:ff"
    ui_option 6 "CleanBrowsing Security  185.228.168.9 / 2a0d:2a00:1::2"
    ui_option 7 "CleanBrowsing Adult     185.228.168.10 / 2a0d:2a00:1::1"
    ui_option 8 "CleanBrowsing Family    185.228.168.168 / 2a0d:2a00:1::"
    ui_option 9 "OpenDNS            208.67.222.222 / 2620:119:35::35"
    ui_option 10 "OpenDNS FamilyShield 208.67.222.123 / 2620:119:35::123"
    ui_option 11 "Enter custom IPv4 and IPv6 resolver addresses"
    read -r -p "Select DNS provider [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) DNS_IPV4="1.1.1.1"; DNS_IPV6="2606:4700:4700::1111" ;;
        2) DNS_IPV4="8.8.8.8"; DNS_IPV6="2001:4860:4860::8888" ;;
        3) DNS_IPV4="9.9.9.9"; DNS_IPV6="2620:fe::fe" ;;
        4) DNS_IPV4="94.140.14.14"; DNS_IPV6="2a10:50c0::ad1:ff" ;;
        5) DNS_IPV4="94.140.14.15"; DNS_IPV6="2a10:50c0::bad1:ff" ;;
        6) DNS_IPV4="185.228.168.9"; DNS_IPV6="2a0d:2a00:1::2" ;;
        7) DNS_IPV4="185.228.168.10"; DNS_IPV6="2a0d:2a00:1::1" ;;
        8) DNS_IPV4="185.228.168.168"; DNS_IPV6="2a0d:2a00:1::" ;;
        9) DNS_IPV4="208.67.222.222"; DNS_IPV6="2620:119:35::35" ;;
        10) DNS_IPV4="208.67.222.123"; DNS_IPV6="2620:119:35::123" ;;
        11)
            read -r -p "Custom IPv4 DNS resolver: " DNS_IPV4
            read -r -p "Custom IPv6 DNS resolver: " DNS_IPV6
            ;;
        *) die "Select a DNS provider from 1 to 11." ;;
    esac
}

validate_dns_addresses() {
    python3 - "$DNS_IPV4" "$DNS_IPV6" <<'PY' || die "Enter valid IPv4 and IPv6 DNS resolvers."
import ipaddress, sys
ipaddress.IPv4Address(sys.argv[1])
ipaddress.IPv6Address(sys.argv[2])
PY
}

validate_server_routes() {
    command -v ip >/dev/null 2>&1 || die "iproute2 is required to validate the server's default routes."
    ip -4 route show default dev "$WAN_IF4" | grep -q '^default' ||
        die "No IPv4 default route was found on $WAN_IF4."
    ip -6 route show default dev "$WAN_IF6" | grep -q '^default' ||
        die "No IPv6 default route was found on $WAN_IF6."
}

lookup_public_ip() {
    local family="$1" url curl_family address
    case "$family" in
        4) url="https://api.ipify.org"; curl_family="--ipv4" ;;
        6) url="https://api6.ipify.org"; curl_family="--ipv6" ;;
        *) return 1 ;;
    esac

    if command -v curl >/dev/null 2>&1; then
        address="$(curl "$curl_family" --fail --silent --connect-timeout 4 --max-time 8 "$url" 2>/dev/null)" ||
            return 1
    elif command -v python3 >/dev/null 2>&1; then
        address="$(python3 - "$family" "$url" <<'PY' 2>/dev/null
import ipaddress, sys, urllib.request

with urllib.request.urlopen(sys.argv[2], timeout=8) as response:
    value = response.read(128).decode("ascii").strip()
address = ipaddress.ip_address(value)
if address.version != int(sys.argv[1]):
    raise SystemExit(1)
print(address)
PY
)" || return 1
    else
        return 2
    fi

    if command -v python3 >/dev/null 2>&1; then
        python3 - "$family" "$address" <<'PY' >/dev/null 2>&1 || return 1
import ipaddress, sys
if ipaddress.ip_address(sys.argv[2]).version != int(sys.argv[1]):
    raise SystemExit(1)
PY
    elif [[ "$family" == 4 ]]; then
        [[ "$address" =~ ^[0-9.]+$ ]] || return 1
    else
        [[ "$address" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
    fi
    printf '%s\n' "$address"
}

address_is_in_list() {
    local wanted="$1" address
    shift
    for address in "$@"; do
        [[ "$address" == "$wanted" ]] && return 0
    done
    return 1
}

validate_server_endpoint() {
    local family address public_address needs_public resolved_any=0 is_ipv4_literal=0
    local -a endpoint_addresses local_addresses
    command -v getent >/dev/null 2>&1 || return 2
    [[ "$REMOTE_HOST" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && is_ipv4_literal=1

    for family in 4 6; do
        if [[ "$family" == 6 && "$is_ipv4_literal" == 1 ]]; then
            continue
        fi
        mapfile -t endpoint_addresses < <(
            getent "ahostsv${family}" "$REMOTE_HOST" 2>/dev/null |
                awk -v family="$family" '
                    family == 6 && tolower($1) ~ /^::ffff:/ {next}
                    !seen[$1]++ {print $1}
                '
        )
        ((${#endpoint_addresses[@]})) || continue
        resolved_any=1

        local_addresses=()
        if command -v ip >/dev/null 2>&1; then
            mapfile -t local_addresses < <(
                ip "-${family}" -o addr show scope global 2>/dev/null |
                    awk '{address=$4; sub(/\/.*/, "", address); if (address != "") print address}' |
                    sort -u
            )
        fi

        needs_public=0
        for address in "${endpoint_addresses[@]}"; do
            if ! address_is_in_list "$address" "${local_addresses[@]}"; then
                needs_public=1
                break
            fi
        done

        public_address=""
        if (( needs_public )); then
            public_address="$(lookup_public_ip "$family")" || return 2
        fi

        for address in "${endpoint_addresses[@]}"; do
            address_is_in_list "$address" "${local_addresses[@]}" && continue
            [[ "$address" == "$public_address" ]] || return 1
        done
    done

    (( resolved_any )) || return 1
}

prompt_server_settings() {
    local detected_if4 detected_if6 endpoint_status
    detected_if4=""
    detected_if6=""
    if command -v ip >/dev/null 2>&1; then
        detected_if4="$(ip -4 route show default 2>/dev/null | awk 'NR==1 {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
        detected_if6="$(ip -6 route show default 2>/dev/null | awk 'NR==1 {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
        [[ -n "$detected_if4" ]] || die "No IPv4 default route was found."
        [[ -n "$detected_if6" ]] || die "Full dual-stack VPN service requires an IPv6 default route on the server."
    else
        warn "iproute2 is not installed yet; enter both WAN interfaces manually. Routes will be validated after prerequisites are installed."
    fi
    while true; do
        read -r -p "Public IPv4 address or DNS name: " REMOTE_HOST
        [[ "$REMOTE_HOST" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$ ]] ||
            die "Enter a hostname or IPv4 address containing only letters, digits, dots, and hyphens."
        if validate_server_endpoint; then
            break
        else
            endpoint_status=$?
        fi
        if (( endpoint_status == 1 )); then
            if [[ "$REMOTE_HOST" =~ [A-Za-z] ]]; then
                warn "The DNS name does not currently point to this server's detected public address. Wait for DNS propagation or cross-check the DNS name, then try again."
            else
                warn "The supplied IP address does not match this server's detected public address. Check it and try again."
            fi
        else
            warn "Could not verify the endpoint. The server may not have working outbound HTTPS, or the required lookup tools may be unavailable."
        fi
        if confirm "Proceed with this endpoint despite failed validation?"; then
            break
        fi
        info "Enter the endpoint again, or choose to proceed when prompted."
    done
    read -r -p "OpenVPN UDP port [1194]: " VPN_PORT
    VPN_PORT="${VPN_PORT:-1194}"
    [[ "$VPN_PORT" =~ ^[0-9]{1,5}$ ]] && (( VPN_PORT >= 1 && VPN_PORT <= 65535 )) ||
        die "Port must be from 1 to 65535."
    select_dns_provider
    if command -v python3 >/dev/null 2>&1; then
        validate_dns_addresses
    else
        warn "Python 3 is not installed yet; DNS addresses will be validated after prerequisites are installed."
    fi
    read -r -p "IPv4 internet-facing interface [${detected_if4}]: " WAN_IF4
    WAN_IF4="${WAN_IF4:-$detected_if4}"
    read -r -p "IPv6 internet-facing interface [${detected_if6}]: " WAN_IF6
    WAN_IF6="${WAN_IF6:-$detected_if6}"
    [[ "$WAN_IF4" =~ ^[A-Za-z0-9_.:-]{1,32}$ ]] || die "Invalid IPv4 interface name."
    [[ "$WAN_IF6" =~ ^[A-Za-z0-9_.:-]{1,32}$ ]] || die "Invalid IPv6 interface name."
    if command -v ip >/dev/null 2>&1; then
        validate_server_routes
    fi
}

save_manager_settings() {
    printf '%s\n%s\n%s\n%s\n%s\n%s\n' \
        "$REMOTE_HOST" "$VPN_PORT" "$DNS_IPV4" "$DNS_IPV6" "$WAN_IF4" "$WAN_IF6" >"$SETTINGS_FILE"
    chmod 0600 "$SETTINGS_FILE"
}

load_manager_settings() {
    local -a values
    local detected_if6
    mapfile -t values <"$SETTINGS_FILE"
    (( ${#values[@]} == 4 || ${#values[@]} == 6 )) || die "Managed server settings are incomplete."
    REMOTE_HOST="${values[0]}"
    VPN_PORT="${values[1]}"
    if (( ${#values[@]} == 6 )); then
        DNS_IPV4="${values[2]}"
        DNS_IPV6="${values[3]}"
        WAN_IF4="${values[4]}"
        WAN_IF6="${values[5]}"
    else
        DNS_IPV4="${values[2]}"
        DNS_IPV6="2606:4700:4700::1111"
        WAN_IF4="${values[3]}"
        detected_if6="$(ip -6 route show default 2>/dev/null | awk 'NR==1 {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
        WAN_IF6="${detected_if6:-$WAN_IF4}"
    fi
    [[ "$REMOTE_HOST" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$ ]] ||
        die "Managed server hostname setting is invalid."
    [[ "$VPN_PORT" =~ ^[0-9]{1,5}$ ]] && (( VPN_PORT >= 1 && VPN_PORT <= 65535 )) ||
        die "Managed server port setting is invalid."
    python3 - "$DNS_IPV4" "$DNS_IPV6" <<'PY' || die "Managed DNS settings are invalid."
import ipaddress, sys
ipaddress.IPv4Address(sys.argv[1])
ipaddress.IPv6Address(sys.argv[2])
PY
    [[ "$WAN_IF4" =~ ^[A-Za-z0-9_.:-]{1,32}$ ]] || die "Managed IPv4 interface setting is invalid."
    [[ "$WAN_IF6" =~ ^[A-Za-z0-9_.:-]{1,32}$ ]] || die "Managed IPv6 interface setting is invalid."
}

install_firewall_helper() {
    local -a previous_values
    cat >"$FIREWALL_HELPER" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
WAN_IF4='${WAN_IF4}'
WAN_IF6='${WAN_IF6}'
VPN4='${TUN_IPV4}'
VPN6='${TUN_IPV6}'
rule() {
    local family="\$1" table="\$2" chain="\$3"
    shift 3
    if [[ "\$table" == "filter" ]]; then
        if ! "\$family" -C "\$chain" "\$@" 2>/dev/null; then
            "\$family" -I "\$chain" "\$@"
        fi
    elif ! "\$family" -t "\$table" -C "\$chain" "\$@" 2>/dev/null; then
        "\$family" -t "\$table" -A "\$chain" "\$@"
    fi
}

remove_rule() {
    local family="\$1" table="\$2" chain="\$3"
    shift 3
    if [[ "\$table" == "filter" ]]; then
        while "\$family" -C "\$chain" "\$@" 2>/dev/null; do
            "\$family" -D "\$chain" "\$@"
        done
    else
        while "\$family" -t "\$table" -C "\$chain" "\$@" 2>/dev/null; do
            "\$family" -t "\$table" -D "\$chain" "\$@"
        done
    fi
}

case "\${1:-}" in
    start)
        rule iptables filter FORWARD -i tun0 -o "\$WAN_IF4" -s "\$VPN4" -j ACCEPT
        rule iptables filter FORWARD -i "\$WAN_IF4" -o tun0 -d "\$VPN4" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        rule iptables nat POSTROUTING -s "\$VPN4" -o "\$WAN_IF4" -j MASQUERADE
        rule ip6tables filter FORWARD -i tun0 -o "\$WAN_IF6" -s "\$VPN6" -j ACCEPT
        rule ip6tables filter FORWARD -i "\$WAN_IF6" -o tun0 -d "\$VPN6" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        rule ip6tables nat POSTROUTING -s "\$VPN6" -o "\$WAN_IF6" -j MASQUERADE
        ;;
    stop)
        remove_rule iptables filter FORWARD -i tun0 -o "\$WAN_IF4" -s "\$VPN4" -j ACCEPT
        remove_rule iptables filter FORWARD -i "\$WAN_IF4" -o tun0 -d "\$VPN4" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        remove_rule iptables nat POSTROUTING -s "\$VPN4" -o "\$WAN_IF4" -j MASQUERADE
        if command -v ip6tables >/dev/null 2>&1; then
            remove_rule ip6tables filter FORWARD -i tun0 -o "\$WAN_IF6" -s "\$VPN6" -j ACCEPT
            remove_rule ip6tables filter FORWARD -i "\$WAN_IF6" -o tun0 -d "\$VPN6" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
            remove_rule ip6tables nat POSTROUTING -s "\$VPN6" -o "\$WAN_IF6" -j MASQUERADE
        fi
        ;;
    *)
        echo "Usage: \$0 start|stop" >&2
        exit 2
        ;;
esac
EOF
    chmod 0750 "$FIREWALL_HELPER"

    if [[ ! -e "$SYSCTL_STATE" ]]; then
        printf '%s\n%s\n%s\n%s\n' \
            "$(sysctl -n net.ipv4.ip_forward)" \
            "$(sysctl -n net.ipv6.conf.all.forwarding)" \
            "$(sysctl -n "net.ipv6.conf.${WAN_IF6}.accept_ra")" \
            "$WAN_IF6" >"$SYSCTL_STATE"
        chmod 0600 "$SYSCTL_STATE"
    fi
    cat > /etc/sysctl.d/90-openvpn-pq.conf <<EOF
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.${WAN_IF6}.accept_ra=2
EOF
    if ! sysctl --system >/dev/null; then
        mapfile -t previous_values <"$SYSCTL_STATE"
        sysctl -w "net.ipv4.ip_forward=${previous_values[0]}" >/dev/null || true
        sysctl -w "net.ipv6.conf.all.forwarding=${previous_values[1]}" >/dev/null || true
        sysctl -w "net.ipv6.conf.${WAN_IF6}.accept_ra=${previous_values[2]}" >/dev/null || true
        rm -f /etc/sysctl.d/90-openvpn-pq.conf
        die "Could not enable packet forwarding."
    fi

    cat >"/etc/systemd/system/openvpn-pq-firewall.service" <<EOF
[Unit]
Description=Firewall rules for OpenVPN PQ server
Before=${SERVICE_NAME}.service

[Service]
Type=oneshot
ExecStart=${FIREWALL_HELPER} start
ExecStop=${FIREWALL_HELPER} stop
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
}

write_server_config() {
    install -d -o root -g root -m 0750 "$CONFIG_DIR"
    "$OPENVPN_BIN" --genkey tls-crypt-v2-server "${CONFIG_DIR}/tls-crypt-v2.key"
    chmod 0600 "${CONFIG_DIR}/tls-crypt-v2.key"

    cat >"$SERVER_CONFIG" <<EOF
port ${VPN_PORT}
proto udp
dev tun0
topology subnet
server 10.8.0.0 255.255.255.0
server-ipv6 ${TUN_IPV6}

ca ${PKI_DIR}/ca.crt
cert ${PKI_DIR}/issued/server.crt
key ${PKI_DIR}/private/server.key
dh none
crl-verify ${PKI_DIR}/crl.pem
verify-client-cert require
remote-cert-tls client

tls-version-min 1.3
tls-groups X25519MLKEM768
tls-ciphersuites TLS_AES_256_GCM_SHA384
data-ciphers AES-256-GCM
tls-crypt-v2 ${CONFIG_DIR}/tls-crypt-v2.key

auth-user-pass-verify ${AUTH_HELPER} via-file
script-security 2

keepalive 10 60
persist-key
persist-tun
user nobody
group ${GROUP_NAME}
status /run/openvpn-pq/status.log 10
status-version 3
verb 3
explicit-exit-notify 1
EOF
    chmod 0640 "$SERVER_CONFIG"
}

install_server_unit() {
    local openssl_runtime_env=""
    if [[ "$OPENSSL_MODE" == "custom" ]]; then
        openssl_runtime_env="Environment=LD_LIBRARY_PATH=${OPENSSL_LIB_DIR}"
    fi
    cat >"/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=OpenVPN Community Edition (hybrid PQ profile)
After=network-online.target openvpn-pq-firewall.service
Wants=network-online.target
Requires=openvpn-pq-firewall.service

[Service]
Type=simple
RuntimeDirectory=openvpn-pq
RuntimeDirectoryMode=0750
${openssl_runtime_env}
ExecStartPre=/bin/chown nobody:${GROUP_NAME} /run/openvpn-pq
ExecStart=${OPENVPN_BIN} --config ${SERVER_CONFIG}
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable openvpn-pq-firewall.service >/dev/null
    systemctl enable "${SERVICE_NAME}.service" >/dev/null
}

password_prompt() {
    local first second
    while true; do
        read -r -s -p "Password (minimum 14 characters): " first
        printf '\n'
        read -r -s -p "Confirm password: " second
        printf '\n'
        if [[ "$first" != "$second" ]]; then
            warn "Passwords do not match."
            continue
        fi
        if (( ${#first} < 14 || ${#first} > 1024 )); then
            warn "Use a password between 14 and 1024 characters."
            continue
        fi
        PASSWORD_VALUE="$first"
        unset first second
        return
    done
}

write_client_profile() {
    local name="$1"
    local profile="${PROFILE_DIR}/${name}.ovpn"
    local cert="${PKI_DIR}/issued/${name}.crt"
    local key="${PKI_DIR}/private/${name}.key"
    local tls_key="${CONFIG_DIR}/tls-crypt-v2-${name}.key"

    "$OPENVPN_BIN" --tls-crypt-v2 "${CONFIG_DIR}/tls-crypt-v2.key" \
        --genkey tls-crypt-v2-client "$tls_key"
    chmod 0600 "$tls_key"

    umask 077
    {
        cat <<EOF
client
dev tun
proto udp
remote ${REMOTE_HOST} ${VPN_PORT}
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
verify-x509-name server name
auth-nocache
tls-version-min 1.3
tls-groups X25519MLKEM768
tls-ciphersuites TLS_AES_256_GCM_SHA384
data-ciphers AES-256-GCM
redirect-gateway def1 ipv6
dhcp-option DNS ${DNS_IPV4}
dhcp-option DNS ${DNS_IPV6}
setenv opt block-outside-dns
verb 3

<auth-user-pass>
${name}
</auth-user-pass>
<ca>
EOF
        cat "${PKI_DIR}/ca.crt"
        printf '</ca>\n<cert>\n'
        cat "$cert"
        printf '</cert>\n<key>\n'
        cat "$key"
        printf '</key>\n<tls-crypt-v2>\n'
        cat "$tls_key"
        printf '</tls-crypt-v2>\n'
    } >"$profile"
    chmod 0600 "$profile"
    if [[ "$PROFILE_OWNER" != "root" ]]; then
        chown "$PROFILE_OWNER":"$(id -gn "$PROFILE_OWNER")" "$profile"
    fi
    printf 'Created client profile: %s\n' "$profile"
}

register_client() {
    local name="$1"
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] ||
        die "Client name must be 1-32 letters, digits, dots, underscores, or hyphens; it must start with a letter or digit."
    [[ ! -e "${PKI_DIR}/issued/${name}.crt" && ! -e "${PKI_DIR}/private/${name}.key" ]] ||
        die "A certificate for '$name' already exists."

    [[ -n "${PASSWORD_VALUE:-}" ]] || password_prompt
    configure_easyrsa
    export EASYRSA_REQ_CN="$name"
    "$EASYRSA_BIN" --batch gen-req "$name" nopass
    "$EASYRSA_BIN" --batch sign-req client "$name"
    printf '%s\n%s\n' "$name" "$PASSWORD_VALUE" | "$AUTH_HELPER" add
    unset PASSWORD_VALUE
    write_client_profile "$name"
}

create_client() {
    local name
    read -r -p "Client name / username: " name
    if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]]; then
        warn "Client name must be 1-32 letters, digits, dots, underscores, or hyphens and start with a letter or digit."
        return
    fi
    if "$AUTH_HELPER" list | grep -Fxq "$name"; then
        warn "Client '$name' already exists."
        return
    fi
    register_client "$name"
}

reset_client_password() {
    local name
    read -r -p "Client username: " name
    if ! "$AUTH_HELPER" list | grep -Fxq "$name"; then
        warn "No client named '$name'."
        return
    fi
    password_prompt
    printf '%s\n%s\n' "$name" "$PASSWORD_VALUE" | "$AUTH_HELPER" set
    unset PASSWORD_VALUE
    systemctl restart "${SERVICE_NAME}.service"
    info "Password updated. The client will be prompted for the new password on its next authentication."
}

remove_client() {
    local name
    read -r -p "Client username to revoke: " name
    if ! "$AUTH_HELPER" list | grep -Fxq "$name"; then
        warn "No client named '$name'."
        return
    fi
    confirm "Revoke '$name', remove its password login, and delete its exported profile?" || return
    configure_easyrsa
    "$EASYRSA_BIN" --batch revoke "$name"
    "$EASYRSA_BIN" --batch gen-crl
    "$AUTH_HELPER" remove "$name"
    rm -f -- "${PROFILE_DIR}/${name}.ovpn" \
        "${CONFIG_DIR}/tls-crypt-v2-${name}.key" \
        "${PKI_DIR}/private/${name}.key" \
        "${PKI_DIR}/reqs/${name}.req"
    systemctl restart "${SERVICE_NAME}.service"
    info "Client '$name' has been revoked."
}

clients_menu() {
    local choice name
    while true; do
        ui_header "CLIENT MANAGEMENT" "Identities, credentials and profile exports"
        ui_option 1 "Create a client"
        ui_option 2 "Revoke and remove a client"
        ui_option 3 "Reset a client password"
        ui_option 4 "List clients"
        ui_option 5 "Re-export a client profile"
        ui_option 0 "Back to the main menu"
        printf '\n'
        read -r -p "Select an option: " choice
        case "$choice" in
            1) create_client ;;
            2) remove_client ;;
            3) reset_client_password ;;
            4) "$AUTH_HELPER" list ;;
            5)
                read -r -p "Client username: " name
                if ! "$AUTH_HELPER" list | grep -Fxq "$name"; then
                    warn "No client named '$name'."
                    continue
                fi
                write_client_profile "$name"
                ;;
            0) return ;;
            *) warn "Choose one of the listed options." ;;
        esac
    done
}

update_openvpn() {
    export DEBIAN_FRONTEND=noninteractive
    if ! apt-get update; then
        warn "Could not refresh apt package indexes; testing the currently available distro OpenVPN candidate."
    fi
    unset DEBIAN_FRONTEND
    select_openvpn
    install_server_unit
    systemctl restart "${SERVICE_NAME}.service"
    systemctl --no-pager --full status "${SERVICE_NAME}.service" || true
}

update_server() {
    confirm "Update Debian/Ubuntu packages, select a supported OpenSSL LTS, update OpenVPN, then restart the VPN?" || return
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get upgrade -y
    apt-get install -y openssl libssl-dev pkg-config
    unset DEBIAN_FRONTEND
    select_openssl
    select_openvpn
    install_server_unit
    save_openssl_selection
    systemctl daemon-reload
    systemctl restart "${SERVICE_NAME}.service"
}

show_connections() {
    systemctl --no-pager --full status "${SERVICE_NAME}.service" || true
    printf '\nRecent OpenVPN status file:\n'
    if [[ -r /run/openvpn-pq/status.log ]]; then
        cat /run/openvpn-pq/status.log
    else
        printf 'No status file is available; is the service running?\n'
    fi
}

uninstall_server() {
    local answer name client_names openvpn_mode
    printf '\nThis stops and removes the managed service and firewall rules. Client profiles are retained.\n'
    confirm "Continue with OpenVPN PQ server uninstall?" || return
    client_names="$("$AUTH_HELPER" list 2>/dev/null || true)"
    systemctl disable --now "${SERVICE_NAME}.service" 2>/dev/null || true
    systemctl disable --now openvpn-pq-firewall.service 2>/dev/null || true
    "$FIREWALL_HELPER" stop 2>/dev/null || true
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        warn "The installer did not change UFW; review its UDP/${VPN_PORT} rule yourself."
    fi
    rm -f -- \
        "/etc/systemd/system/${SERVICE_NAME}.service" \
        /etc/systemd/system/openvpn-pq-firewall.service \
        /etc/sysctl.d/90-openvpn-pq.conf \
        "$FIREWALL_HELPER" "$AUTH_HELPER" \
        "$SERVER_CONFIG" "$SETTINGS_FILE" "${CONFIG_DIR}/tls-crypt-v2.key"
    while IFS= read -r name; do
        [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] || continue
        rm -f -- "${CONFIG_DIR}/tls-crypt-v2-${name}.key"
    done <<<"$client_names"
    if [[ -r "$SYSCTL_STATE" ]]; then
        local -a previous_values
        mapfile -t previous_values <"$SYSCTL_STATE"
        if (( ${#previous_values[@]} == 2 )) &&
           [[ "${previous_values[0]}" =~ ^[01]$ && "${previous_values[1]}" =~ ^[01]$ ]]; then
            sysctl -w "net.ipv4.ip_forward=${previous_values[0]}" >/dev/null
            sysctl -w "net.ipv6.conf.all.forwarding=${previous_values[1]}" >/dev/null
        elif (( ${#previous_values[@]} == 4 )) &&
             [[ "${previous_values[0]}" =~ ^[01]$ &&
                "${previous_values[1]}" =~ ^[01]$ &&
                "${previous_values[2]}" =~ ^[0-2]$ &&
                "${previous_values[3]}" =~ ^[A-Za-z0-9_.:-]{1,32}$ ]]; then
            sysctl -w "net.ipv4.ip_forward=${previous_values[0]}" >/dev/null
            sysctl -w "net.ipv6.conf.all.forwarding=${previous_values[1]}" >/dev/null
            sysctl -w "net.ipv6.conf.${previous_values[3]}.accept_ra=${previous_values[2]}" >/dev/null
        fi
        rm -f -- "$SYSCTL_STATE"
    fi
    systemctl daemon-reload
    systemctl reset-failed "${SERVICE_NAME}.service" openvpn-pq-firewall.service

    read -r -p "Also remove server certificates, passwords, and the managed OpenVPN build? Type REMOVE to confirm: " answer
    if [[ "$answer" == "REMOVE" ]]; then
        local openssl_version
        openvpn_mode=""
        load_openvpn_selection && openvpn_mode="$OPENVPN_MODE"
        openssl_version="$(cat "${BASE_DIR}/openssl.version" 2>/dev/null || true)"
        rm -rf -- "$PKI_DIR" /var/lib/openvpn-pq
        rm -f -- "$OPENSSL_MODE_FILE" "${BASE_DIR}/openssl.version"
        if [[ "$openssl_version" =~ ^[0-9][A-Za-z0-9._-]*$ ]]; then
            rm -f -- "$OPENSSL_LINK"
            rm -rf -- "${BASE_DIR}/openssl-${openssl_version}"
        fi
        if [[ "$openvpn_mode" == "source" ]]; then
            rm -f -- "$OPENVPN_SOURCE_BIN"
        fi
        rm -f -- "$OPENVPN_MODE_FILE" "${BASE_DIR}/openvpn.version"
    fi
    info "Managed server removed. Exported profiles remain in ${PROFILE_DIR}."
}

server_menu() {
    local choice
    while true; do
        ui_header "SERVER CONTROL" "Service, updates, health and diagnostics"
        ui_option 1 "Update OpenVPN Community Edition"
        ui_option 2 "Update OS packages, OpenSSL and OpenVPN"
        ui_option 3 "Restart the VPN service"
        ui_option 4 "View service status and connections"
        ui_option 5 "Follow live service logs"
        ui_option 6 "Uninstall the managed server"
        ui_option 0 "Back to the main menu"
        printf '\n'
        read -r -p "Select an option: " choice
        case "$choice" in
            1) update_openvpn ;;
            2) update_server ;;
            3) systemctl restart "${SERVICE_NAME}.service" ;;
            4) show_connections ;;
            5) journalctl -fu "${SERVICE_NAME}.service" ;;
            6) uninstall_server; return ;;
            0) return ;;
            *) warn "Choose one of the listed options." ;;
        esac
    done
}

is_hybrid_pq_configured() {
    load_openssl_selection || return 1
    load_openvpn_selection || return 1
    [[ -x "$OPENSSL_BIN" &&
       -x "$OPENVPN_BIN" &&
       -f "$SERVER_CONFIG" &&
       -f "$SETTINGS_FILE" &&
       -f "/etc/systemd/system/${SERVICE_NAME}.service" ]] || return 1
    openvpn_uses_selected_openssl &&
        openvpn_accepts_hybrid_group_option || return 1
    grep -Fxq "ExecStart=${OPENVPN_BIN} --config ${SERVER_CONFIG}" \
        "/etc/systemd/system/${SERVICE_NAME}.service" || return 1
    [[ "$(grep -c '^tls-groups ' "$SERVER_CONFIG")" -eq 1 ]] || return 1
    grep -Fxq 'tls-version-min 1.3' "$SERVER_CONFIG" &&
        grep -Fxq 'tls-groups X25519MLKEM768' "$SERVER_CONFIG" &&
        grep -Fxq 'tls-ciphersuites TLS_AES_256_GCM_SHA384' "$SERVER_CONFIG" &&
        grep -Fxq 'data-ciphers AES-256-GCM' "$SERVER_CONFIG" &&
        grep -Fxq "server-ipv6 ${TUN_IPV6}" "$SERVER_CONFIG" &&
        grep -Fxq "auth-user-pass-verify ${AUTH_HELPER} via-file" "$SERVER_CONFIG" &&
        grep -Fxq 'verify-client-cert require' "$SERVER_CONFIG" &&
        [[ -s "${PKI_DIR}/issued/server.crt" && -s "${PKI_DIR}/crl.pem" ]] &&
        [[ -x "$AUTH_HELPER" && -r "$AUTH_DB" ]] &&
        openssl_supports_hybrid_group
}

install_new_server() {
    [[ ! -e "$SERVER_CONFIG" ]] ||
        die "An unmanaged OpenVPN server config already exists at $SERVER_CONFIG. Back it up and remove it explicitly before installing."
    if systemctl list-units --type=service --state=active --no-legend 'openvpn*' 2>/dev/null | grep -q .; then
        die "An OpenVPN service is already active. Stop or migrate it before installing this managed server."
    fi
    [[ ! -e /usr/local/sbin/openvpn || -f "${BASE_DIR}/openvpn.version" ]] ||
        die "An unmanaged /usr/local/sbin/openvpn already exists. Remove or migrate it explicitly before installing."

    install_prerequisites
    validate_dns_addresses
    validate_server_routes
    install -d -o root -g root -m 0755 "$BASE_DIR"
    select_openssl
    select_openvpn
    save_openssl_selection
    openssl_supports_hybrid_group ||
        die "Required hybrid TLS group is not available."

    install -d -o root -g root -m 0750 "$CONFIG_DIR"
    save_manager_settings
    initialize_pki
    create_auth_helper
    install_firewall_helper
    write_server_config
    install_server_unit

    install -d -o "$(id -u "$PROFILE_OWNER")" -g "$(id -gn "$PROFILE_OWNER")" -m 0700 "$PROFILE_DIR"
    info "Create the initial 'default' client"
    if "$AUTH_HELPER" list | grep -Fxq default; then
        printf 'default\n%s\n' "$PASSWORD_VALUE" | "$AUTH_HELPER" set
        unset PASSWORD_VALUE
        write_client_profile default
    else
        register_client default
    fi
    systemctl daemon-reload
    systemctl enable --now openvpn-pq-firewall.service
    systemctl enable --now "${SERVICE_NAME}.service"

    if [[ "${PROFILE_OWNER}" != "root" ]]; then
        chmod 0600 "${PROFILE_DIR}/default.ovpn"
    fi
    info "Hybrid PQ OpenVPN server installed."
    printf 'Client profile: %s/default.ovpn\n' "$PROFILE_DIR"
    printf 'Allow incoming UDP/%s over IPv4 and IPv6 in the host/cloud firewall as needed.\n' "$VPN_PORT"
    printf 'Full IPv6 egress depends on the configured IPv6 WAN interface and its upstream route.\n'
    printf 'Use an OpenVPN client with OpenSSL support for X25519MLKEM768 and TLS 1.3.\n'
    printf 'Hybrid key exchange is enforced; RSA certificates are classical authentication, not PQ signatures.\n'
    systemctl --no-pager --full status "${SERVICE_NAME}.service" || true
}

main_menu() {
    local choice
    while true; do
        ui_header "PQ OPENVPN // CONTROL PANEL" "Hybrid PQ key exchange  |  TLS 1.3  |  Dual-stack tunnel"
        ui_option 1 "Client management"
        ui_option 2 "Server control"
        ui_option 0 "Exit"
        printf '\n'
        read -r -p "Select an option: " choice
        case "$choice" in
            1) clients_menu ;;
            2) server_menu ;;
            0) exit 0 ;;
            *) warn "Choose one of the listed options." ;;
        esac
    done
}

main() {
    require_root "$@"
    check_os
    exec 9>/run/lock/pq-openvpn-manager.lock
    flock -n 9 || die "Another OpenVPN PQ manager operation is running."

    if is_hybrid_pq_configured; then
        load_manager_settings
        profile_location
        main_menu
        return
    fi

    if [[ -e "$SERVER_CONFIG" ]]; then
        die "An OpenVPN config exists but is not verified as this script's hybrid-PQ setup. No files were changed."
    fi

    ui_header "INSTALL // HYBRID PQ VPN" "${PRETTY_NAME:-${ID:-Linux}}  |  OpenVPN Community Edition"
    printf '  %bKey exchange%b  X25519MLKEM768 only; classical fallback disabled\n' "$UI_BOLD" "$UI_RESET"
    printf '  %bTransport%b     TLS 1.3; certificate + username/password auth\n' "$UI_BOLD" "$UI_RESET"
    printf '  %bRouting%b       Full-tunnel IPv4 and IPv6, dual-stack DNS\n' "$UI_BOLD" "$UI_RESET"
    printf '  %bPrerequisite%b  Server needs IPv4 and IPv6 default routes\n\n' "$UI_BOLD" "$UI_RESET"
    profile_location
    prompt_server_settings
    info "Collecting the initial 'default' client password"
    password_prompt
    ui_header "INSTALL REVIEW" "Confirm these settings before system changes begin"
    printf '  Distribution       %s\n' "${PRETTY_NAME:-${ID:-Linux}}"
    printf '  VPN endpoint       %s\n' "$REMOTE_HOST"
    printf '  OpenVPN transport  UDP/%s\n' "$VPN_PORT"
    printf '  DNS resolvers      %s  |  %s\n' "$DNS_IPV4" "$DNS_IPV6"
    printf '  IPv4 WAN           %s\n' "$WAN_IF4"
    printf '  IPv6 WAN           %s\n' "$WAN_IF6"
    printf '  Initial client     default (password collected; not displayed)\n'
    printf '  Client profile     %s/default.ovpn\n\n' "$PROFILE_DIR"
    if ! confirm "Proceed with package installation, source builds, and server setup?"; then
        unset PASSWORD_VALUE
        info "Installation cancelled; no packages or server configuration were changed."
        exit 0
    fi
    install_new_server
    ui_header "INSTALLATION SUCCESSFUL" "Hybrid PQ OpenVPN server is ready"
    printf '  Client profiles folder: %s\n\n' "$PROFILE_DIR"
    printf 'Run this script again to open the CONTROL PANEL.\n'
    exit 0
}

main "$@"

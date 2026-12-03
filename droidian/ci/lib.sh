# shellcheck shell=bash
# Shared helpers for droidian/ci/*.sh (sourced, not executed).
#
# SPDX-License-Identifier: Apache-2.0

CI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$CI_DIR/../.." && pwd)"

# shellcheck source=/dev/null
source "$CI_DIR/pins.env"

die() { echo "error: $*" >&2; exit 1; }
info() { echo ">> $*"; }

# Path of $1 relative to the repository root; dies if it is outside of it.
# (The build containers only see the repository, mounted at /buildd/sources.)
rel_to_root() {
    local abs rel
    abs="$(realpath -m "$1")"
    case "$abs" in
        "$ROOT") rel=. ;;
        "$ROOT"/*) rel="${abs#"$ROOT"/}" ;;
        *) die "$1 must be inside the repository ($ROOT): the build container only sees that" ;;
    esac
    printf '%s\n' "$rel"
}

# Run the calling script ("$1", then its arguments) inside the Droidian
# build-essential container, unless that is where we already are. Path
# arguments must already be repository-relative (see rel_to_root).
reexec_in_container() {
    local script="$1"
    shift
    [[ -z "${DROIDIAN_IN_CONTAINER:-}" ]] || return 0
    exec "$CI_DIR/run-in-container.sh" "$(rel_to_root "$script")" "$@"
}

# Hand ownership of $@ back to the user that started the container.
give_back() {
    [[ -n "${HOST_UID:-}" ]] || return 0
    chown -R "${HOST_UID}:${HOST_GID:-$HOST_UID}" "$@"
}

# Download the pinned droidian-archive-keyring .deb to $1 (a directory) and
# check its SHA-256. Runs on the host, which has curl; the containers may not.
# Prints only the path of the .deb on stdout (callers capture it).
fetch_droidian_keyring() {
    local dir="$1" deb
    deb="$dir/$(basename "$DROIDIAN_KEYRING_DEB_URL")"
    mkdir -p "$dir"
    if [[ ! -f "$deb" ]]; then
        info "Downloading $(basename "$deb")" >&2
        curl -fsSL --retry 3 -o "$deb.part" "$DROIDIAN_KEYRING_DEB_URL"
        mv "$deb.part" "$deb"
    fi
    echo "$DROIDIAN_KEYRING_DEB_SHA256  $deb" | sha256sum -c --quiet - \
        || { rm -f "$deb"; die "checksum mismatch for $deb"; }
    printf '%s\n' "$deb"
}

# Install the keyring fetched by fetch_droidian_keyring (path in
# $DROIDIAN_KEYRING_DEB, relative to the repository) inside a container.
install_droidian_keyring() {
    local deb="${DROIDIAN_KEYRING_DEB:-}"
    [[ -n "$deb" ]] || die "DROIDIAN_KEYRING_DEB is not set (run through run-in-container.sh)"
    deb="$ROOT/$deb"
    echo "$DROIDIAN_KEYRING_DEB_SHA256  $deb" | sha256sum -c --quiet - || die "checksum mismatch for $deb"
    info "Installing $(basename "$deb")"
    dpkg -i "$deb"
}

# The build container has foreign architectures (armhf, i386) with packages
# from 2023 installed. Nothing here is built for them, and they keep apt from
# upgrading shared libraries such as libc6, so remove them.
drop_foreign_architectures() {
    local arch
    local -a pkgs
    for arch in $(dpkg --print-foreign-architectures); do
        mapfile -t pkgs < <(dpkg-query -W -f '${binary:Package}\n' "*:$arch" 2>/dev/null)
        if ((${#pkgs[@]})); then
            info "Removing ${#pkgs[@]} $arch packages"
            dpkg --purge --force-depends --force-remove-essential --force-remove-protected "${pkgs[@]}"
        fi
        dpkg --remove-architecture "$arch"
    done
}

# The container's glibc (2.37, from the Droidian repository) is pinned above
# everything else by Droidian's apt preferences, while current Debian trixie
# packages (cpio, kmod, lz4, ...) need glibc >= 2.38, so apt finds no
# installable version of them. Let glibc follow Debian trixie.
allow_glibc_upgrade() {
    cat > /etc/apt/preferences.d/99-devonf-ci-glibc <<'PREF'
Package: libc6 libc6-dev libc-bin libc-dev-bin libc-l10n locales libc-gconv-modules-extra
Pin: release o=Debian,n=trixie
Pin-Priority: 1010
PREF
}

# Install the build dependencies of the source package in the current
# directory, the way releng-build-package does.
install_build_deps() {
    local pkg
    pkg="$(head -n 1 debian/changelog | awk '{ print $1 }')"
    install_droidian_keyring
    drop_foreign_architectures
    allow_glibc_upgrade
    apt-get update -q
    mk-build-deps --remove --install \
        --tool "apt-get -o Debug::pkgProblemResolver=yes --no-install-recommends --yes" \
        debian/control
    rm -f "${pkg}"-build-deps_*.*
}

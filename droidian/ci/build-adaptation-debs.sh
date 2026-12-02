#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Build adaptation-motorola-devonf and adaptation-motorola-devonf-configs.
# halium/common/ (shared with the Ubuntu Touch port) is copied into the
# package's sparse/ tree in a scratch copy first. Runs inside Droidian's
# build-essential container (it starts one itself when called on the host).
#
# Usage:
#   build-adaptation-debs.sh <out-dir>
#
set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
(($# == 1)) || { usage >&2; exit 1; }
OUT="$1"

reexec_in_container "${BASH_SOURCE[0]}" "$(rel_to_root "$OUT")"

# ---- inside the container (cwd is the repository root) ----
OUT="$(realpath -m "$OUT")"
((EUID == 0)) || die "must run as root inside the build container"
PKG_SRC="$ROOT/droidian/adaptation-motorola-devonf"
COMMON="$ROOT/halium/common"
[[ -d "$COMMON" ]] || die "$COMMON not found"

WORK="$(mktemp -d /tmp/devonf-adaptation-deb.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
cp -a "$PKG_SRC" "$WORK/pkg"
cd "$WORK/pkg"
cp -a "$COMMON"/. sparse/
[[ -x sparse/usr/libexec/devonf-halium/wlan-enable.sh ]] \
    || die "halium/common looks incomplete (wlan-enable.sh missing or not executable)"

install_build_deps

info "Building packages"
dpkg-buildpackage -b -d --no-sign

mkdir -p "$OUT"
cp -v "$WORK"/adaptation-motorola-devonf*.deb "$OUT"/
give_back "$OUT"

info "Result"
for deb in "$OUT"/adaptation-motorola-devonf*.deb; do
    dpkg-deb -I "$deb" | grep -E '^ (Package|Version|Depends|Recommends):'
    dpkg-deb -c "$deb" | grep -v '/$' || true
done

#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Build the linux-image-*/linux-bootimage-* Debian packages from the prebuilt
# halium kernel artifact (devonf-kernel-halium). Runs inside Droidian's
# build-essential container (it starts one itself when called on the host).
#
# Usage:
#   build-kernel-debs.sh <kernel-artifact-dir> <out-dir>
#
# <kernel-artifact-dir> holds devonf-kernel-Image.gz, devonf-kernel.release,
# devonf-kernel-config, devonf-kernel-System.map and
# devonf-kernel-modules.tar.xz (kernel.yml; the modules include the
# out-of-tree vendor modules built with build-kernel.sh -V). Both
# directories must be inside the repository.
#
# Environment:
#   DROIDIAN_BOOTIMAGE_PATCH_LEVEL  optional boot image os_patch_level (YYYY-MM)
#                                   of your own device, e.g. 2025-01
#
set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
(($# == 2)) || { usage >&2; exit 1; }
KDIR="$1" OUT="$2"

reexec_in_container "${BASH_SOURCE[0]}" "$(rel_to_root "$KDIR")" "$(rel_to_root "$OUT")"

# ---- inside the container (cwd is the repository root) ----
KDIR="$(realpath "$KDIR")" OUT="$(realpath -m "$OUT")"
((EUID == 0)) || die "must run as root inside the build container"
PKG_SRC="$ROOT/droidian/linux-android-motorola-devonf"

for f in devonf-kernel-Image.gz devonf-kernel.release devonf-kernel-config devonf-kernel-System.map \
         devonf-kernel-modules.tar.xz; do
    [[ -f "$KDIR/$f" ]] || die "$KDIR/$f not found (is this the devonf-kernel-halium artifact?)"
done

WORK="$(mktemp -d /tmp/devonf-kernel-deb.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
cp -a "$PKG_SRC" "$WORK/pkg"
cd "$WORK/pkg"
rm -rf prebuilt out
mkdir prebuilt
cp "$KDIR/devonf-kernel-Image.gz"       prebuilt/Image.gz
cp "$KDIR/devonf-kernel.release"        prebuilt/kernel.release
cp "$KDIR/devonf-kernel-config"         prebuilt/config
cp "$KDIR/devonf-kernel-System.map"     prebuilt/System.map
cp "$KDIR/devonf-kernel-modules.tar.xz" prebuilt/modules.tar.xz

if [[ -n "${DROIDIAN_BOOTIMAGE_PATCH_LEVEL:-}" ]]; then
    [[ "$DROIDIAN_BOOTIMAGE_PATCH_LEVEL" =~ ^[0-9]{4}-[0-9]{2}$ ]] \
        || die "DROIDIAN_BOOTIMAGE_PATCH_LEVEL must look like 2025-01"
    echo "KERNEL_BOOTIMAGE_PATCH_LEVEL = $DROIDIAN_BOOTIMAGE_PATCH_LEVEL" > debian/kernel-info.local.mk
fi

info "Kernel release: $(tr -d '\n' < prebuilt/kernel.release)"
make -f debian/rules debian/control
install_build_deps

info "Building packages"
dpkg-buildpackage -b -d --no-sign

mkdir -p "$OUT"
cp -v "$WORK"/linux-*.deb "$OUT"/
give_back "$OUT"

info "Result"
for deb in "$OUT"/linux-*.deb; do
    dpkg-deb -I "$deb" | grep -E '^ (Package|Version|Pre-Depends|Depends):'
    dpkg-deb -c "$deb" | grep -v '/$' || true
done

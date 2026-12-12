#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Build the Droidian fastboot-flashable image for the devonf with the upstream
# droidian-images pipeline (debos in the rootfs-builder container), using the
# .debs of build-kernel-debs.sh and build-adaptation-debs.sh as an internal
# apt repository, then verify that the image holds no proprietary blobs.
#
# Runs on the host (an arm64 Linux machine with docker and sudo; the CI uses a
# GitHub ubuntu-24.04-arm runner). Needs: git docker dpkg-dev apt-utils
# android-sdk-libsparse-utils lvm2 unzip.
#
# Usage:
#   build-image.sh <debs-dir> <out-dir>
#
# <debs-dir> holds the linux-*.deb and adaptation-*.deb files. The result in
# <out-dir>: the droidian-*.zip, boot.img and vbmeta.img taken from it, and
# SHA256SUMS. Scratch space is droidian/work/image (or $DROIDIAN_WORK/image).
#
set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
(($# == 2)) || { usage >&2; exit 1; }
DEBS="$(realpath "$1")" OUT="$(realpath -m "$2")"

for cmd in git docker dpkg-scanpackages apt-ftparchive unzip curl sha256sum; do
    command -v "$cmd" >/dev/null || die "$cmd not found"
done
compgen -G "$DEBS/linux-bootimage-*.deb" >/dev/null || die "no linux-bootimage-*.deb in $DEBS"
compgen -G "$DEBS/adaptation-motorola-devonf_*.deb" >/dev/null || die "no adaptation-motorola-devonf_*.deb in $DEBS"
compgen -G "$DEBS/adaptation-motorola-devonf-configs_*.deb" >/dev/null || die "no adaptation-motorola-devonf-configs_*.deb in $DEBS"

SUDO=""
((EUID == 0)) || SUDO="sudo"

WORK="${DROIDIAN_WORK:-$ROOT/droidian/work}/image"
SRC="$WORK/droidian-images"
CID=""
cleanup() {
    set +e
    [[ -z "$CID" ]] || docker rm -f "$CID" >/dev/null 2>&1
}
trap cleanup EXIT

rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"

# ---- droidian-images at the pinned revision ----
info "Cloning droidian-images @ $DROIDIAN_IMAGES_SHA"
git clone --quiet --no-checkout "$DROIDIAN_IMAGES_REPO" "$SRC"
git -C "$SRC" checkout --quiet --detach "$DROIDIAN_IMAGES_SHA"
[[ "$(git -C "$SRC" rev-parse HEAD)" == "$DROIDIAN_IMAGES_SHA" ]] || die "unexpected droidian-images revision"
git -C "$SRC" submodule update --init --recursive --quiet
check_submodule() {
    local got
    got="$(git -C "$SRC" rev-parse "HEAD:$1")"
    [[ "$got" == "$2" ]] || die "submodule $1 is at $got, expected $2 (update droidian/ci/pins.env)"
}
check_submodule rootfs-templates "$DROIDIAN_ROOTFS_TEMPLATES_SHA"
check_submodule android-image-flashing-template "$DROIDIAN_IMAGE_FLASHING_TEMPLATE_SHA"

# ---- device entry and internal apt repository ----
cp "$ROOT/droidian/images/community_devices.yml" "$SRC/community_devices.yml"

info "Creating the internal apt repository"
mkdir -p "$SRC/apt"
cp "$DEBS"/linux-*.deb "$DEBS"/adaptation-motorola-devonf*.deb "$SRC/apt/"
while read -r path sha; do
    [[ -n "$path" ]] || continue
    deb="$SRC/apt/$(basename "$path")"
    info "Fetching $(basename "$path")"
    curl -fsSL --retry 3 -o "$deb" "$DROIDIAN_EXTRA_DEBS_BASE/$path"
    echo "$sha  $deb" | sha256sum -c --quiet - || die "checksum mismatch for $deb"
done <<<"$DROIDIAN_EXTRA_DEBS"
(
    cd "$SRC/apt"
    dpkg-scanpackages --multiversion . /dev/null > Packages
    gzip -9kf Packages
    apt-ftparchive -o APT::FTPArchive::Release::Origin=devonf-internal release . > Release
    ls -l
)
# droidian-apt-config pins o=Droidian at 1002, which would make apt take the
# snapshot's adaptation-hybris-common over the newer one added above. Pin the
# internal repository higher (the file does nothing once the build removes
# the repository).
mkdir -p "$SRC/pre-overlay/etc/apt/preferences.d"
cat > "$SRC/pre-overlay/etc/apt/preferences.d/99-devonf-internal-repository" <<'PREF'
Package: *
Pin: release o=devonf-internal
Pin-Priority: 1003
PREF

# ---- debos in the rootfs-builder container (flags of the upstream workflow) ----
info "Pulling $DROIDIAN_ROOTFS_BUILDER_IMAGE"
docker pull "$DROIDIAN_ROOTFS_BUILDER_IMAGE"
mkdir -p "$WORK/results"
CID="$(docker run --detach --privileged --cgroupns=host \
    -v "$WORK/results":/buildd/out \
    -v /dev:/host-dev \
    -v /sys/fs/cgroup:/sys/fs/cgroup \
    -v "$SRC":/buildd/sources \
    --security-opt seccomp:unconfined \
    "$DROIDIAN_ROOTFS_BUILDER_IMAGE" sleep infinity)"

info "Building the rootfs and the image (this takes a while)"
docker exec -e DROIDIAN_VERSION="$DROIDIAN_VERSION" "$CID" /bin/sh -c \
    'cd /buildd/sources && ./generate_device_recipe.py motorola_devonf arm64 phosh phone 34 && debos --disable-fakemachine generated/droidian.yaml'

docker exec "$CID" chown -R "$(id -u):$(id -g)" /buildd/sources
docker rm -f "$CID" >/dev/null
CID=""
# the debos rootfs is several GB and not needed any more
rm -rf "$SRC"/.debos-*

compgen -G "$SRC/out/droidian-*.zip" >/dev/null || die "debos produced no droidian-*.zip in $SRC/out"
ZIP="$(ls "$SRC"/out/droidian-*.zip)"
[[ "$(wc -l <<<"$ZIP")" == 1 ]] || die "more than one image zip: $ZIP"
info "Image: $(basename "$ZIP") ($(du -h "$ZIP" | cut -f1))"

# ---- no proprietary blobs ----
info "Checking the image for firmware blobs and non-free packages"
unzip -q -o "$ZIP" 'data/*' -d "$WORK/unzipped"
$SUDO "$ROOT/halium/scripts/check-image-blobs.sh" "$WORK/unzipped/data/userdata.img"
rm -f "$WORK/unzipped/data/userdata.img"

# ---- result ----
cp "$ZIP" "$OUT"/
for f in boot.img vbmeta.img device-configuration.conf; do
    if [[ -f "$WORK/unzipped/data/$f" ]]; then cp "$WORK/unzipped/data/$f" "$OUT"/; fi
done
(cd "$OUT" && sha256sum -- * | grep -v ' SHA256SUMS$' > SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS)
info "Done"
ls -l "$OUT"

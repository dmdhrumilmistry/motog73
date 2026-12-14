#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Build Ubuntu Touch (Halium 14) artifacts for the moto g73 5G from the
# prebuilt "halium" kernel, with the upstream halium-generic-adaptation-build-tools.
#
# Usage:
#   ubuntu-touch/build.sh --kernel-dir DIR --out DIR [--rootfs] [--stock-info FILE]
#
#   --kernel-dir  directory holding the kernel artifact (devonf-kernel-Image.gz or Image.gz
#                 and devonf-kernel-modules.tar.xz: the modules are installed into the
#                 root filesystem, the stock vendor modules do not match this kernel)
#   --out         output directory
#   --rootfs      also build the root filesystem image (downloads the Ubuntu Touch
#                 rootfs and the Halium GSI, needs sudo, fakeroot, mke2fs, img2simg, zstd)
#   --stock-info  optional stock-info.env (see halium/scripts/stock-boot-info.sh)
#
# Output: boot.img, vbmeta-disabled.img, device_devonf.tar.xz and, with --rootfs,
# ubuntu.img.zst (zstd of the raw ext4 image flashed to system_a) and SHA256SUMS.
# Everything generated lives in ubuntu-touch/build/ (git-ignored) and --out.
#
set -euo pipefail

# Pinned inputs. Update deliberately and record the new hash.
TOOLS_URL="https://gitlab.com/ubports/porting/community-ports/halium-generic-adaptation-build-tools.git"
TOOLS_REV="585716f65a0fd5dc46efe7a552e4b5213fdbfb0d"
UT_RAMDISK_URL="https://github.com/halium/initramfs-tools-halium/releases/download/dynparts/initrd.img-touch-arm64"
# The "dynparts" release is a moving tag: if upstream republishes it this check
# fails on purpose; review the new ramdisk, then update the hash.
UT_RAMDISK_SHA256="da1073d025e3ffca88b70463841509260e364771ce0733ed76a0b6eaf7eedc8e"
AVB_URL="https://android.googlesource.com/platform/external/avb"
AVB_REV="942983b07e1f926ddf5277aba191b4bbf2486144" # android14-gsi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
BUILD="$HERE/build"

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

KERNEL_DIR="" OUT="" ROOTFS=0 STOCK_INFO=""
while (($#)); do
    case "$1" in
        --kernel-dir) KERNEL_DIR="${2:?missing value for --kernel-dir}"; shift 2 ;;
        --out)        OUT="${2:?missing value for --out}"; shift 2 ;;
        --rootfs)     ROOTFS=1; shift ;;
        --stock-info) STOCK_INFO="$(realpath "${2:?missing value for --stock-info}")"; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        *)            echo "error: unknown option $1" >&2; usage >&2; exit 1 ;;
    esac
done
[[ -n "$KERNEL_DIR" && -n "$OUT" ]] || { usage >&2; exit 1; }

KERNEL=""
for f in "$KERNEL_DIR/devonf-kernel-Image.gz" "$KERNEL_DIR/Image.gz"; do
    [[ -f "$f" ]] && { KERNEL="$(realpath "$f")"; break; }
done
[[ -n "$KERNEL" ]] || { echo "error: no kernel Image.gz in $KERNEL_DIR" >&2; exit 1; }
MODULES="$KERNEL_DIR/devonf-kernel-modules.tar.xz"
[[ -f "$MODULES" ]] || { echo "error: $MODULES not found (is this the devonf-kernel-halium artifact?)" >&2; exit 1; }
MODULES="$(realpath "$MODULES")"
mkdir -p "$OUT"
OUT="$(realpath "$OUT")"

# deviceinfo is a plain KEY="value" file shipped in this repository.
# shellcheck source=/dev/null
. "$HERE/deviceinfo"
# shellcheck disable=SC2154
CODENAME="$deviceinfo_codename"

fetch_git() { # url rev dir
    if [[ ! -d "$3/.git" ]]; then
        mkdir -p "$3"
        git -C "$3" init -q
        git -C "$3" remote add origin "$1"
    fi
    if [[ "$(git -C "$3" rev-parse -q --verify HEAD 2>/dev/null || true)" != "$2" ]]; then
        git -C "$3" fetch -q --depth 1 origin "$2"
        git -C "$3" checkout -q --detach FETCH_HEAD
    fi
    [[ "$(git -C "$3" rev-parse HEAD)" == "$2" ]] || { echo "error: $1 is not at $2" >&2; exit 1; }
}

mkdir -p "$BUILD/downloads"
WORK="$BUILD/work"
rm -rf "$WORK"
mkdir -p "$WORK/tmp/partitions" "$WORK/tmp/system"

echo ">> Fetching adaptation build tools @ ${TOOLS_REV:0:12}"
fetch_git "$TOOLS_URL" "$TOOLS_REV" "$BUILD/tools"
TOOLS="$BUILD/tools"

echo ">> Fetching Halium ramdisk"
RAMDISK="$BUILD/downloads/initrd.img-touch-arm64"
if ! { [[ -f "$RAMDISK" ]] && echo "$UT_RAMDISK_SHA256  $RAMDISK" | sha256sum -c --quiet - 2>/dev/null; }; then
    curl -fsSL --retry 5 --retry-all-errors -o "$RAMDISK" "$UT_RAMDISK_URL"
fi
echo "$UT_RAMDISK_SHA256  $RAMDISK" | sha256sum -c -

echo ">> Building boot.img"
# shellcheck disable=SC2154
mkimg_args=(-k "$KERNEL" -r "$RAMDISK" -c "$deviceinfo_kernel_cmdline" -o "$WORK/tmp/partitions/boot.img")
[[ -n "$STOCK_INFO" ]] && mkimg_args+=(-e "$STOCK_INFO")
"$ROOT/halium/scripts/mkbootimg-halium.sh" "${mkimg_args[@]}"

echo ">> Assembling the device tarball"
# Shared device files (Wi-Fi, firmware path, boot-successful) go in first; the
# upstream script then merges ubuntu-touch/overlay/ and moves lib/ to usr/lib.
cp -a "$ROOT/halium/common/." "$WORK/tmp/system/"
chmod 755 "$WORK/tmp/system/usr/libexec/devonf-halium/"*.sh "$WORK/tmp/system/usr/bin/droid/"*.sh
# Our kernel modules (in-tree and out-of-tree vendor modules, lib/modules/<release>).
tar -xJf "$MODULES" -C "$WORK/tmp/system" --no-same-owner \
    --exclude='lib/modules/*/build' --exclude='lib/modules/*/source'
mapfile -t kvers < <(find "$WORK/tmp/system/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n')
((${#kvers[@]} == 1)) || { echo "error: $MODULES must hold exactly one lib/modules/<release>" >&2; exit 1; }
if [[ -f "$KERNEL_DIR/devonf-kernel.release" \
      && "$(tr -d '\n' < "$KERNEL_DIR/devonf-kernel.release")" != "${kvers[0]}" ]]; then
    echo "error: modules are for ${kvers[0]}, kernel.release says $(tr -d '\n' < "$KERNEL_DIR/devonf-kernel.release")" >&2
    exit 1
fi
echo "   kernel modules for ${kvers[0]} installed"
# The images are built offline, so enable the units here (WantedBy= is not applied).
wants="$WORK/tmp/system/etc/systemd/system/multi-user.target.wants"
mkdir -p "$wants"
for unit in "$WORK/tmp/system/lib/systemd/system/"devonf-*.service; do
    ln -sf "/usr/lib/systemd/system/$(basename "$unit")" "$wants/$(basename "$unit")"
done
# Both upstream scripts read ./deviceinfo and ./overlay from the working directory.
(cd "$HERE" && "$TOOLS/build-tarball-mainline.sh" "$CODENAME" "$OUT" "$WORK/tmp" usrmerge)
cp "$WORK/tmp/partitions/boot.img" "$OUT/boot.img"

echo ">> Building vbmeta-disabled.img"
fetch_git "$AVB_URL" "$AVB_REV" "$BUILD/avb"
python3 "$BUILD/avb/avbtool.py" make_vbmeta_image --flags 2 --padding_size 4096 \
    --output "$OUT/vbmeta-disabled.img"

if ((ROOTFS)); then
    echo ">> Preparing the fake OTA (downloads the rootfs and the Halium GSI)"
    OTA="$WORK/ota"
    (cd "$HERE" && "$TOOLS/prepare-fake-ota.sh" "$OUT/device_$CODENAME.tar.xz" "$OTA")
    echo ">> Building the root filesystem image"
    (cd "$HERE" && "$TOOLS/system-image-from-ota.sh" "$OTA/ubuntu_command" "$WORK/img")
    [[ -f "$WORK/img/rootfs.img" ]] || { echo "error: rootfs.img was not produced" >&2; exit 1; }

    echo ">> Checking for proprietary blobs"
    if ((EUID == 0)); then
        "$ROOT/halium/scripts/check-image-blobs.sh" "$WORK/img/rootfs.img"
    else
        sudo "$ROOT/halium/scripts/check-image-blobs.sh" "$WORK/img/rootfs.img"
    fi

    echo ">> Compressing ubuntu.img"
    mv "$WORK/img/rootfs.img" "$OUT/ubuntu.img"
    zstd -19 -T0 -f --rm "$OUT/ubuntu.img" -o "$OUT/ubuntu.img.zst"
fi

sums=(boot.img vbmeta-disabled.img "device_$CODENAME.tar.xz")
((ROOTFS)) && sums+=(ubuntu.img.zst)
(cd "$OUT" && sha256sum "${sums[@]}" > SHA256SUMS)
echo ">> Done:"
ls -lh "$OUT"

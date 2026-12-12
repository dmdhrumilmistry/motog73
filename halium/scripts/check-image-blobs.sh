#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Verify that a built image carries no proprietary blobs: nothing in
# /usr/lib/firmware or /lib/firmware except regulatory.db*, and no
# "Section: non-free*" package in the dpkg status file.
# Needs root (loop devices and mounts).
#
# Usage:
#   check-image-blobs.sh <image>
#
#   <image> can be an ext4 image, an Android sparse image (needs simg2img)
#   or a Droidian userdata image holding an LVM volume group "droidian"
#   (logical volume droidian-rootfs, device droidian-droidian--rootfs).
#
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
(($# == 1)) || { usage >&2; exit 1; }
IMAGE="$(realpath "$1" 2>/dev/null || true)"
[[ -f "$IMAGE" ]] || { echo "error: $1 not found" >&2; exit 1; }
if ((EUID != 0)); then
    echo "error: check-image-blobs.sh must run as root (loop devices and mounts)" >&2
    exit 1
fi

WORK="$(mktemp -d)"
MNT="$WORK/mnt"
LOOP="" VG_ACTIVE=0 MOUNTED=0
mkdir -p "$MNT"

cleanup() {
    set +e
    if ((MOUNTED)); then umount "$MNT"; fi
    if ((VG_ACTIVE)); then vgchange -an droidian >/dev/null 2>&1; fi
    if [[ -n "$LOOP" ]]; then losetup -d "$LOOP"; fi
    rm -rf "$WORK"
}
trap cleanup EXIT

SRC="$IMAGE"
if [[ "$(head -c 4 "$IMAGE" | od -An -tx1 | tr -d ' \n')" == "3aff26ed" ]]; then
    command -v simg2img >/dev/null || { echo "error: simg2img not found (sparse image)" >&2; exit 1; }
    echo ">> Converting sparse image"
    simg2img "$IMAGE" "$WORK/raw.img"
    SRC="$WORK/raw.img"
fi

LOOP="$(losetup -f --show -P "$SRC")"
TARGET="$LOOP"
if [[ "$(blkid -o value -s TYPE "$LOOP" 2>/dev/null || true)" == "LVM2_member" ]] \
    || compgen -G "${LOOP}p*" >/dev/null; then
    echo ">> Looking for LVM volume group 'droidian'"
    for p in "${LOOP}"p*; do
        if [[ -b "$p" ]]; then
            pvscan --cache "$p" >/dev/null 2>&1 || true
        fi
    done
    pvscan --cache "$LOOP" >/dev/null 2>&1 || true
    if vgchange -ay droidian >/dev/null 2>&1; then
        VG_ACTIVE=1
        # The logical volume is called "droidian-rootfs" in the volume group
        # "droidian" (rootfs-templates genimage.sh), so device-mapper names it
        # droidian-droidian--rootfs. Create the nodes if udev has not.
        udevadm settle >/dev/null 2>&1 || true
        vgmknodes droidian >/dev/null 2>&1 || true
        TARGET=""
        for dev in /dev/mapper/droidian-droidian--rootfs /dev/droidian/droidian-rootfs \
            /dev/mapper/droidian-rootfs /dev/droidian/rootfs; do
            if [[ -b "$dev" ]]; then TARGET="$dev"; break; fi
        done
        if [[ -z "$TARGET" ]]; then
            echo "error: no rootfs logical volume in volume group 'droidian'" >&2
            lvs droidian >&2 2>/dev/null || true
            exit 1
        fi
        echo ">> Root filesystem: $TARGET"
    elif [[ "$(blkid -o value -s TYPE "$LOOP" 2>/dev/null || true)" != ext4 ]]; then
        echo "error: no ext4 filesystem or 'droidian' volume group found in $IMAGE" >&2
        exit 1
    fi
fi

mount -o ro "$TARGET" "$MNT"
MOUNTED=1

fail=0
for d in usr/lib/firmware lib/firmware; do
    [[ -d "$MNT/$d" ]] || continue
    # lib may be a symlink to usr/lib (usrmerge); resolve inside the mount
    real="$(cd "$MNT/$d" && pwd -P)"
    case "$real" in "$MNT"/*) ;; *) continue ;; esac
    while IFS= read -r f; do
        case "$(basename "$f")" in
            regulatory.db|regulatory.db.*) ;;
            *) echo "BLOB: ${f#"$MNT"} (firmware)"; fail=1 ;;
        esac
    done < <(find "$real" \( -type f -o -type l \) | LC_ALL=C sort)
done

status="$MNT/var/lib/dpkg/status"
if [[ -f "$status" ]]; then
    bad="$(awk -v RS= -F'\n' '
        { pkg = ""; nf = 0
          for (i = 1; i <= NF; i++) {
              if ($i ~ /^Package: /) pkg = substr($i, 10)
              if ($i ~ /^Section: (.*\/)?non-free/) nf = 1
          }
          if (nf) print pkg }' "$status")"
    if [[ -n "$bad" ]]; then
        while IFS= read -r p; do echo "BLOB: non-free package $p"; done <<<"$bad"
        fail=1
    fi
fi

if ((fail)); then
    echo "FAIL: proprietary blobs found in $IMAGE" >&2
    exit 1
fi
echo "OK: no firmware blobs or non-free packages in $IMAGE"

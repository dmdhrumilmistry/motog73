#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Build a header v4 boot.img for a Halium port (kernel + Halium ramdisk).
# The DTB, board cmdline and vendor ramdisk come from the stock vendor_boot,
# so none of them is part of this image.
#
# Usage:
#   mkbootimg-halium.sh -k Image.gz -r ramdisk(.gz|.lz4) -c "cmdline" -o boot.img [-e stock-info.env]
#
#   -k  kernel (Image.gz)
#   -r  ramdisk; a gzip ramdisk is recompressed to lz4 (lz4 -l -9)
#   -c  boot image command line (distro specific options only)
#   -o  output image
#   -e  optional env file (see stock-boot-info.sh); only OS_VERSION and
#       OS_PATCH_LEVEL are taken from it
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOLS="${TOOLS:-$ROOT/src/tools}"

KERNEL="" RAMDISK="" CMDLINE="" OUTPUT="" ENVFILE=""
usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
while getopts "k:r:c:o:e:h" opt; do
    case "$opt" in
        k) KERNEL="$(realpath "$OPTARG")" ;;
        r) RAMDISK="$(realpath "$OPTARG")" ;;
        c) CMDLINE="$OPTARG" ;;
        o) OUTPUT="$(realpath -m "$OPTARG")" ;;
        e) ENVFILE="$(realpath "$OPTARG")" ;;
        h) usage; exit 0 ;;
        *) usage; exit 1 ;;
    esac
done
[[ -n "$KERNEL" && -n "$RAMDISK" && -n "$OUTPUT" ]] || { usage; exit 1; }
for f in "$KERNEL" "$RAMDISK" ${ENVFILE:+"$ENVFILE"}; do
    [[ -f "$f" ]] || { echo "error: $f not found" >&2; exit 1; }
done

# shellcheck source=/dev/null
. "$ROOT/halium/boot-layout.env"
if [[ -n "$ENVFILE" ]]; then
    # only take the two fields we need, never execute the file
    v="$(sed -n 's/^OS_VERSION=//p' "$ENVFILE" | tail -n1 | tr -d "\"'")"
    [[ -n "$v" ]] && OS_VERSION="$v"
    v="$(sed -n 's/^OS_PATCH_LEVEL=//p' "$ENVFILE" | tail -n1 | tr -d "\"'")"
    [[ -n "$v" ]] && OS_PATCH_LEVEL="$v"
fi

"$ROOT/scripts/fetch-tools.sh" --quiet

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Normalise the ramdisk to lz4 (legacy format, as the Android kernel expects).
case "$(head -c 4 "$RAMDISK" | od -An -tx1 | tr -d ' \n')" in
    1f8b*)    gzip -dc "$RAMDISK" | lz4 -l -9 -q -c > "$WORK/ramdisk.lz4" ;;
    02214c18) cp "$RAMDISK" "$WORK/ramdisk.lz4" ;;
    *)        echo "error: $RAMDISK is neither gzip nor lz4 (legacy) data" >&2; exit 1 ;;
esac

args=(--header_version "$HEADER_VERSION" --pagesize "$PAGESIZE" --base "$BASE"
      --kernel_offset "$KERNEL_OFFSET" --ramdisk_offset "$RAMDISK_OFFSET"
      --tags_offset "$TAGS_OFFSET" --dtb_offset "$DTB_OFFSET"
      --os_version "$OS_VERSION"
      --kernel "$KERNEL" --ramdisk "$WORK/ramdisk.lz4" --cmdline "$CMDLINE")
[[ -n "$OS_PATCH_LEVEL" ]] && args+=(--os_patch_level "$OS_PATCH_LEVEL")

python3 "$TOOLS/mkbootimg/mkbootimg.py" "${args[@]}" --output "$OUTPUT"

size="$(stat -c %s "$OUTPUT")"
if ((size > BOOT_PARTITION_SIZE)); then
    echo "error: result ($size bytes) is larger than the boot partition ($BOOT_PARTITION_SIZE bytes)" >&2
    rm -f "$OUTPUT"
    exit 1
fi
echo ">> Wrote $OUTPUT ($size bytes)"
python3 "$TOOLS/mkbootimg/unpack_bootimg.py" --boot_img "$OUTPUT" --out "$WORK/unpacked"
echo "   Test:  fastboot boot $OUTPUT"

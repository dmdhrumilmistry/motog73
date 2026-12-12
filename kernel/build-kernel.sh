#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Build the moto g73 5G (devonf) kernel from Motorola's open source release.
#
# Produces in $OUT/dist:
#   Image.gz            kernel image (boot.img payload)
#   mt6855.dtb          SoC device tree (the vendor_boot DTB)
#   modules/            in-tree kernel modules (stripped); with -V also the
#                       out-of-tree Motorola/MediaTek modules (extra/) and a
#                       depmod run over the whole tree
#   config              final kernel .config
#   kernel.release      kernel release string
#   Module.symvers      exported symbol CRCs (KMI comparison), when built
#   System.map          kernel symbol map, when built
#   vendor-modules.txt  with -V: which vendor module groups were built or failed
#
# The board overlay (dtbo) is NOT built here: MediaTek generates its DTS
# includes (devonf_evb/cust.dtsi) with a proprietary DCT tool during the
# Android build. Keep using the stock dtbo.img.
#
# The default GKI config uses full LTO: linking vmlinux needs ~16 GB of RAM
# (add swap on smaller machines).
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

TAG="${TAG:-MMI-U1TNS34.82-12-7-26}"
REPO_URL="${REPO_URL:-https://github.com/MotorolaMobilityLLC/kernel-mtk}"
SRC="${SRC:-$ROOT/src/kernel-5.10}"
OUT="${OUT:-$ROOT/out/kernel}"
VARIANT="${VARIANT:-user}"
JOBS="${JOBS:-$(nproc)}"
CLANG_DIR="${CLANG_DIR:-}"
FRAGMENTS=()
NEW_CLANG=0
HALIUM=0
VENDOR=0
# Out-of-tree module repositories carry the same tag as the kernel.
VENDOR_REPO_BASE="${VENDOR_REPO_BASE:-https://github.com/MotorolaMobilityLLC}"
VENDOR_REPOS=(motorola-kernel-modules
              vendor-mediatek-kernel_modules-connectivity-common
              vendor-mediatek-kernel_modules-connectivity-connfem
              vendor-mediatek-kernel_modules-connectivity-wlan-adaptor
              vendor-mediatek-kernel_modules-connectivity-wlan-core-gen4m
              vendor-mediatek-kernel_modules-connectivity-bt-mt66xx
              vendor-mediatek-kernel_modules-connectivity-gps
              vendor-mediatek-kernel_modules-gpu)
# Warnings that clang 14-18 report in this tree and that MediaTek driver
# Makefiles (or CONFIG_WERROR) turn into errors. Found with clang 18 and
# `make -k`; see docs/kernel.md.
NEW_CLANG_WARNINGS=(implicit-int unused-but-set-variable strict-prototypes
                    deprecated-non-prototype single-bit-bitfield-constant-conversion
                    bitwise-instead-of-logical)
TARGETS=(Image.gz modules mediatek/mt6855.dtb)

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  -t TAG        Motorola kernel tag to build (default: $TAG)
  -s DIR        kernel source directory (default: src/kernel-5.10, cloned if missing)
  -o DIR        output directory (default: out/kernel)
  -v VARIANT    user | userdebug (userdebug adds Motorola debug fragments)
  -f FILE       extra config fragment to merge (repeatable)
  -p            merge kernel/configs/postmarketos.config (Linux flavor)
  -H            merge kernel/configs/halium.config (shared Droidian/Ubuntu Touch
                flavor) and build with an empty LOCALVERSION
  -V            also build the out-of-tree vendor modules (touch, backlight,
                Wi-Fi, Bluetooth; best effort GPS and GPU) from the repositories
                at the same tag, install them into dist/modules/.../extra and run
                depmod. Needed when the stock vendor modules cannot load
                (Halium flavor, see docs/halium.md). Needs git and network access
  -g            merge kernel/configs/g73open.config (custom ROM flavor)
  -L            merge kernel/configs/thinlto.config (ThinLTO, far less RAM)
  -W            build with a newer clang: merge configs/no-werror.config and
                pass -Wno-error=<w> for the warnings MediaTek drivers trip on
  -c DIR        clang toolchain directory (e.g. AOSP clang-r416183b);
                use kernel/fetch-clang.sh to download it
  -k            only generate the .config (no compile)
  -j N          parallel jobs (default: $JOBS)
  -h            show this help
EOF
}

CONFIG_ONLY=0
while getopts "t:s:o:v:f:pgHVWLc:kj:h" opt; do
    case "$opt" in
        t) TAG="$OPTARG" ;;
        s) SRC="$OPTARG" ;;
        o) OUT="$OPTARG" ;;
        v) VARIANT="$OPTARG" ;;
        f) FRAGMENTS+=("$(realpath "$OPTARG")") ;;
        p) FRAGMENTS+=("$ROOT/kernel/configs/postmarketos.config") ;;
        g) FRAGMENTS+=("$ROOT/kernel/configs/g73open.config") ;;
        H) FRAGMENTS+=("$ROOT/kernel/configs/halium.config"); HALIUM=1 ;;
        V) VENDOR=1 ;;
        W) FRAGMENTS+=("$ROOT/kernel/configs/no-werror.config"); NEW_CLANG=1 ;;
        L) FRAGMENTS+=("$ROOT/kernel/configs/thinlto.config") ;;
        c) CLANG_DIR="$OPTARG" ;;
        k) CONFIG_ONLY=1 ;;
        j) JOBS="$OPTARG" ;;
        h) usage; exit 0 ;;
        *) usage; exit 1 ;;
    esac
done

case "$VARIANT" in
    user|userdebug) ;;
    *) echo "error: VARIANT must be 'user' or 'userdebug'" >&2; exit 1 ;;
esac

if [[ -n "$CLANG_DIR" ]]; then
    CLANG_DIR="$(realpath "$CLANG_DIR")"
    export PATH="$CLANG_DIR/bin:$PATH"
fi

for tool in clang ld.lld llvm-ar make bc flex bison perl; do
    command -v "$tool" >/dev/null || { echo "error: '$tool' not found in PATH" >&2; exit 1; }
done

if [[ ! -f "$SRC/Makefile" ]]; then
    echo ">> Cloning $REPO_URL ($TAG) into $SRC"
    git clone --depth 1 --branch "$TAG" "$REPO_URL" "$SRC"
fi

mkdir -p "$OUT"
OUT="$(realpath "$OUT")"

MAKE=(make -C "$SRC" O="$OUT" ARCH=arm64 LLVM=1 LLVM_IAS=1
      CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_COMPAT=arm-linux-gnueabi-
      KBUILD_BUILD_USER=builder KBUILD_BUILD_HOST=motog73
      -j"$JOBS")

if [[ "$HALIUM" == 1 ]]; then
    # No suffix on the release string (the Halium flavor sets none).
    MAKE+=(LOCALVERSION=)
fi

if [[ "$NEW_CLANG" == 1 ]]; then
    MAKE+=(KCFLAGS="$(printf -- '-Wno-error=%s ' "${NEW_CLANG_WARNINGS[@]}")")
fi

EXT="$SRC/arch/arm64/configs/ext_config"
# Same order MediaTek's scripts/gen_build_config.py uses:
#   gki_defconfig + mgk_64_k510_defconfig + Motorola overlays (+ debug overlays)
CONFIGS=("$SRC/arch/arm64/configs/mgk_64_k510_defconfig"
         "$EXT/moto-mgk_64_k510.config" "$EXT/moto-mgk_64_k510-devonf.config")
if [[ "$VARIANT" == "userdebug" ]]; then
    CONFIGS+=("$EXT/debug-mgk_64_k510.config" "$EXT/debug-mgk_64_k510-devonf.config"
              "$SRC/kernel/configs/userdebug.config")
fi
CONFIGS+=("${FRAGMENTS[@]}")

for f in "${CONFIGS[@]}"; do
    [[ -f "$f" ]] || { echo "error: config fragment not found: $f" >&2; exit 1; }
done

echo ">> Generating base config (gki_defconfig)"
"${MAKE[@]}" gki_defconfig

echo ">> Merging fragments:"
printf '     %s\n' "${CONFIGS[@]}"
(cd "$SRC" && ARCH=arm64 scripts/kconfig/merge_config.sh -m -O "$OUT" "$OUT/.config" "${CONFIGS[@]}")
"${MAKE[@]}" olddefconfig

# Warn about requested options that Kconfig dropped (missing dependencies).
for frag in "${FRAGMENTS[@]}"; do
    name="$(basename "$frag")"
    while IFS= read -r line; do
        [[ "$line" =~ ^CONFIG_[A-Za-z0-9_]+= ]] || continue
        if ! grep -qxF "$line" "$OUT/.config"; then
            echo "   warning: $name: '$line' not applied" >&2
        fi
    done < "$frag"
done

if [[ "$CONFIG_ONLY" == 1 ]]; then
    echo ">> Config written to $OUT/.config"
    exit 0
fi

echo ">> Building ${TARGETS[*]} with $JOBS jobs"
# One target at a time: the full-LTO vmlinux link needs ~16 GB on its own and
# must not run next to parallel module compiles.
for target in "${TARGETS[@]}"; do
    "${MAKE[@]}" "$target"
done

DIST="$OUT/dist"
rm -rf "$DIST"
mkdir -p "$DIST/modules"
cp "$OUT/arch/arm64/boot/Image.gz" "$DIST/"
cp "$OUT/arch/arm64/boot/dts/mediatek/mt6855.dtb" "$DIST/"
cp "$OUT/.config" "$DIST/config"
cp "$OUT/include/config/kernel.release" "$DIST/kernel.release"
for f in Module.symvers System.map; do
    [[ -f "$OUT/$f" ]] && cp "$OUT/$f" "$DIST/$f"
done
"${MAKE[@]}" INSTALL_MOD_PATH="$DIST/modules" INSTALL_MOD_STRIP=1 modules_install
rm -f "$DIST"/modules/lib/modules/*/build "$DIST"/modules/lib/modules/*/source


if [[ "$VENDOR" == 1 ]]; then
    KREL="$(cat "$DIST/kernel.release")"
    VSRC="$OUT/vendor-src"
    TOP="$OUT/vendor-top"
    CONN=vendor/mediatek/kernel_modules/connectivity
    MOT=motorola/kernel/modules
    GPU=vendor/mediatek/kernel_modules/gpu
    command -v git >/dev/null || { echo "error: -V needs git" >&2; exit 1; }

    echo ">> Fetching out-of-tree module sources ($TAG)"
    mkdir -p "$VSRC"
    for repo in "${VENDOR_REPOS[@]}"; do
        if [[ ! -d "$VSRC/$repo/.git" ]]; then
            git clone -q --depth 1 --branch "$TAG" "$VENDOR_REPO_BASE/$repo" "$VSRC/$repo" \
                || { rm -rf "${VSRC:?}/$repo"; echo "warning: could not fetch $repo" >&2; }
        fi
    done

    # Android-style tree the modules expect ($TOP/kernel-5.10, $TOP/vendor/...),
    # as in linux/postmarketos/linux-motorola-devonf/APKBUILD.
    rm -rf "$TOP"
    mkdir -p "$TOP/motorola/kernel" "$TOP/$CONN/wlan/core" "$TOP/$CONN/bt"
    ln -sfn "$SRC" "$TOP/kernel-5.10"
    link_repo() { # repo path-inside-TOP
        if [[ -d "$VSRC/$1" ]]; then
            ln -sfn "$VSRC/$1" "$TOP/$2"
        fi
    }
    link_repo motorola-kernel-modules "$MOT"
    link_repo vendor-mediatek-kernel_modules-connectivity-common "$CONN/common"
    link_repo vendor-mediatek-kernel_modules-connectivity-connfem "$CONN/connfem"
    link_repo vendor-mediatek-kernel_modules-connectivity-wlan-adaptor "$CONN/wlan/adaptor"
    link_repo vendor-mediatek-kernel_modules-connectivity-wlan-core-gen4m "$CONN/wlan/core/gen4m"
    link_repo vendor-mediatek-kernel_modules-connectivity-bt-mt66xx "$CONN/bt/mt66xx"
    link_repo vendor-mediatek-kernel_modules-connectivity-gps "$CONN/gps"
    link_repo vendor-mediatek-kernel_modules-gpu "$GPU"

    # The out-of-tree sources build with -Werror, which breaks on newer clang
    # (same fix as the postmarketOS package).
    for repo in "${VENDOR_REPOS[@]}"; do
        [[ -d "$VSRC/$repo" ]] || continue
        find "$VSRC/$repo" \( -name 'Makefile*' -o -name Kbuild -o -name '*.mk' \) \
            -exec sed -i 's/-Werror-/-W/g;s/-Werror=/-W/g;s/-Werror//g' {} +
    done

    # oot DIR [make variables...]: run $OOT_TARGET (plus $OOT_EXTRA) for one
    # module directory, given relative to $TOP.
    OOT_TARGET=modules
    OOT_EXTRA=()
    oot() {
        local dir="$1"
        shift
        [[ -d "$TOP/$dir" ]] || { echo "error: $dir is missing" >&2; return 1; }
        "${MAKE[@]}" TOP="$TOP" ANDROID_BUILD_TOP="$TOP" M="$TOP/$dir" \
            "$@" "$OOT_TARGET" "${OOT_EXTRA[@]}"
    }

    # Groups. Build order matters: later modules use the Module.symvers of
    # earlier ones. Every command must end in "|| return 1" (errexit is off
    # while a group runs inside "if").
    group_touch_backlight() {
        oot "$MOT/drivers/input/touchscreen/nova_0flash_mmi_v2" || return 1
        oot "$MOT/drivers/regulator/ocp2138" || return 1
        oot "$MOT/drivers/backlight/ktd3136" || return 1
        oot "$MOT/drivers/backlight/aw99703" || return 1
    }
    group_connectivity() {
        local common="$TOP/$CONN/common/Module.symvers"
        local adaptor="$TOP/$CONN/wlan/adaptor/Module.symvers"
        local connfem="$TOP/$CONN/connfem/Module.symvers"
        oot "$CONN/common" MTK_PLATFORM_WMT=mt6855 TARGET_BOARD_PLATFORM_WMT=mt6855 || return 1
        oot "$CONN/connfem" || return 1
        oot "$CONN/wlan/adaptor" CONNAC_VER=1_0 MODULE_NAME=wmt_chrdev_wifi \
            KBUILD_EXTRA_SYMBOLS="$common" || return 1
        oot "$CONN/wlan/core/gen4m" CONFIG_MTK_COMBO_WIFI_HIF=axi MODULE_NAME=wlan_drv_gen4m_6855 \
            MTK_COMBO_CHIP=SOC2_1X1 WLAN_CHIP_ID=6855 MTK_ANDROID_WMT=y \
            WIFI_IP_SET=1 MTK_ANDROID_EMI=y MTK_WLAN_SERVICE=yes \
            KBUILD_EXTRA_SYMBOLS="$common $adaptor $connfem" || return 1
        oot "$CONN/bt/mt66xx/wmt" BT_PLATFORM=connac1x LOG_TAG='[BT_Drv][wmt]' \
            BT_ENABLE_LOW_POWER_DEBUG=y KBUILD_EXTRA_SYMBOLS="$common" || return 1
    }
    # gps_stp/Makefile and Kbuild: AUTOCONF_H is mandatory, the symbols of the
    # WMT common module come in through KBUILD_EXTRA_SYMBOLS.
    group_gps() {
        oot "$CONN/gps/gps_stp" AUTOCONF_H="$OUT/include/generated/autoconf.h" \
            KBUILD_EXTRA_SYMBOLS="$TOP/$CONN/common/Module.symvers" || return 1
    }
    # gpu/Makefile (PARAMS for mt6855 and build_kernel_modules_img): the two
    # IMG DDK variants, plain and with protected content support (_TD).
    group_gpu() {
        local ddk=m1.15RTM26133109
        oot "$GPU/mt6855/$ddk" MTK_PLATFORM=mt6855 DDK_VERSION="$ddk" \
            LOCAL_MTK_GPU_PROTECTED_SUPPORT=n BUILD_RULE=OOT || return 1
        oot "$GPU/mt6855/${ddk}_TD" MTK_PLATFORM=mt6855 DDK_VERSION="${ddk}_TD" \
            LOCAL_MTK_GPU_PROTECTED_SUPPORT=y BUILD_RULE=OOT || return 1
    }

    : > "$DIST/vendor-modules.txt"
    # run_group NAME required|optional FUNCTION: build everything first, then
    # install, so a failed optional group does not leave half its modules.
    run_group() {
        local name="$1" kind="$2" fn="$3" ok=0
        echo ">> Vendor modules: $name ($kind)"
        OOT_TARGET=modules
        OOT_EXTRA=()
        if "$fn"; then
            OOT_TARGET=modules_install
            OOT_EXTRA=(INSTALL_MOD_PATH="$DIST/modules" INSTALL_MOD_STRIP=1 INSTALL_MOD_DIR=extra)
            if "$fn"; then ok=1; fi
        fi
        if [[ "$ok" == 1 ]]; then
            echo "built $name $kind" >> "$DIST/vendor-modules.txt"
        elif [[ "$kind" == required ]]; then
            echo "error: required vendor module group '$name' failed to build" >&2
            exit 1
        else
            echo "warning: optional vendor module group '$name' failed, continuing without it" >&2
            echo "failed $name $kind" >> "$DIST/vendor-modules.txt"
        fi
    }
    run_group touch-backlight required group_touch_backlight
    run_group connectivity required group_connectivity
    run_group gps optional group_gps
    run_group gpu optional group_gpu

    if command -v depmod >/dev/null; then
        echo ">> depmod for $KREL"
        depmod -b "$DIST/modules" "$KREL"
    else
        echo "warning: depmod not found, modules.dep of $DIST/modules is incomplete" >&2
    fi
    echo ">> Vendor modules:"
    sed 's/^/     /' "$DIST/vendor-modules.txt"
fi

echo ">> Done: $DIST (kernel $(cat "$DIST/kernel.release"))"

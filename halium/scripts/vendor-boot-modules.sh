#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Put OUR kernel modules into the vendor ramdisk of YOUR stock vendor_boot.img.
#
# The stock first stage modules (lib/modules in the vendor ramdisk) were built
# against the stock kernel and do not load on the Halium kernel, because the
# symbol CRCs differ (docs/halium.md, KMI section). This script swaps each
# stock .ko for the module of the same name built from our tree
# (devonf-kernel-modules.tar.xz, in-tree and extra/), keeps everything else of
# the image (DTB, command lines, the vendor ramdisk table, all other ramdisk
# content) and regenerates the module lists so they match.
#
# Run it locally with your own stock image: the stock vendor_boot is device
# firmware and is never shipped here, CI cannot run this step.
#
# Usage:
#   vendor-boot-modules.sh <stock vendor_boot.img> <devonf-kernel-modules.tar.xz> <out vendor_boot.img>
#
#   modules.load* : stock modules we do not ship are dropped (and printed),
#                   dependencies that we have but the stock set lacks are added
#                   in front of their first user
#   modules.dep   : regenerated from the modules.dep of our tree, restricted to
#                   the modules of the ramdisk, in the path format the stock
#                   file uses (absolute /lib/modules/x.ko or relative x.ko)
#   modules.alias : filtered from ours (only if the stock ramdisk has one)
#   modules.softdep : stock lines, minus those that name a dropped module
#
#   Only the flat Android layout (all .ko directly in lib/modules) is handled.
#   A ramdisk with device nodes needs root (cpio cannot create them otherwise).
#   The output must differ from the input. Flash the result to vendor_boot.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOLS="${TOOLS:-$ROOT/src/tools}"

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
die() { echo "error: $*" >&2; exit 1; }

case "${1:-}" in -h|--help) usage; exit 0 ;; esac
(($# == 3)) || { usage >&2; exit 1; }
[[ -f "$1" ]] || die "$1 not found"
[[ -f "$2" ]] || die "$2 not found"
STOCK="$(realpath "$1")"
MODULES_TAR="$(realpath "$2")"
OUTPUT="$(realpath -m "$3")"
if [[ "$OUTPUT" == "$STOCK" ]] || [[ -e "$OUTPUT" && "$OUTPUT" -ef "$STOCK" ]]; then
    die "the output must not be the input image"
fi
[[ "$(head -c 8 "$STOCK" | tr -d '\0')" == "VNDRBOOT" ]] || die "$STOCK is not a vendor_boot image"

for tool in python3 lz4 cpio tar xz gzip find sort; do
    command -v "$tool" >/dev/null || die "'$tool' not found in PATH"
done
"$ROOT/scripts/fetch-tools.sh" --quiet
MKBOOTIMG=(python3 "$TOOLS/mkbootimg/mkbootimg.py")
UNPACK=(python3 "$TOOLS/mkbootimg/unpack_bootimg.py")

umask 022
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Module names compare equal when they differ only in - versus _.
key() { local k="${1##*/}"; k="${k%.ko}"; printf '%s' "${k//-/_}"; }

# ---- our module set ------------------------------------------------------

mkdir "$WORK/ours"
tar -xJf "$MODULES_TAR" -C "$WORK/ours" --no-same-owner 2>/dev/null \
    || die "cannot unpack $MODULES_TAR"
mapfile -t kdirs < <(find "$WORK/ours/lib/modules" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)
((${#kdirs[@]} == 1)) || die "$MODULES_TAR must hold exactly one lib/modules/<release>"
OURS_DIR="${kdirs[0]}"
[[ -f "$OURS_DIR/modules.dep" ]] || die "no modules.dep in $MODULES_TAR (run depmod on the module tree first)"

declare -A OURS=() DEPS=()     # key -> path of our .ko / key -> dependency keys
while IFS= read -r -d '' f; do
    k="$(key "$f")"
    [[ -z "${OURS[$k]:-}" ]] || die "two modules named $(basename "$f") in $MODULES_TAR"
    OURS[$k]="$f"
done < <(find "$OURS_DIR" -type f -name '*.ko' -print0)
((${#OURS[@]})) || die "no .ko files in $MODULES_TAR"

# Read the dependency lists of a depmod modules.dep (text only) into DEPS.
read_ours_deps() { # modules.dep
    local line left rest d
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *:* ]] || continue
        left="${line%%:*}"
        rest="${line#*:}"
        [[ -n "${OURS[$(key "$left")]:-}" ]] || continue
        DEPS[$(key "$left")]=""
        for d in $rest; do
            [[ -n "${OURS[$(key "$d")]:-}" ]] || die "modules.dep names $d, which is not in $MODULES_TAR"
            DEPS[$(key "$left")]+="$(key "$d") "
        done
    done < "$1"
}
read_ours_deps "$OURS_DIR/modules.dep"

# emit_module KEY: append KEY to EMIT behind its dependencies, once (SEEN).
declare -A SEEN=()
EMIT=()
emit_module() {
    local m="$1" d
    if [[ -n "${SEEN[$m]:-}" ]]; then return 0; fi
    SEEN[$m]=1
    for d in ${DEPS[$m]:-}; do emit_module "$d"; done
    EMIT+=("$m")
}

# ---- ramdisk helpers -----------------------------------------------------

frag_kind() { # file -> lz4l | lz4f | gz | cpio
    case "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" in
        02214c18) echo lz4l ;;
        04224d18) echo lz4f ;;
        1f8b*)    echo gz ;;
        30373037) echo cpio ;;
        *)        die "unknown ramdisk format in $1" ;;
    esac
}
unpack_frag() { # kind file
    case "$1" in
        lz4l|lz4f) lz4 -dc -q "$2" ;;
        gz)        gzip -dc "$2" ;;
        cpio)      cat "$2" ;;
    esac
}
pack_frag() { # kind (stdin -> stdout)
    case "$1" in
        lz4l) lz4 -l -9 -q -c ;;
        lz4f) lz4 -9 -q -c ;;
        gz)   gzip -9 -n -c ;;
        cpio) cat ;;
    esac
}

# ---- unpack vendor_boot --------------------------------------------------

stock_args=()
while IFS= read -r -d '' a; do stock_args+=("$a"); done \
    < <("${UNPACK[@]}" --boot_img "$STOCK" --out "$WORK/stock" --format=mkbootimg -0)

total_replaced=0
total_dropped=()
total_added=()
frag_no=0

process_modules_dir() { # MD: the lib/modules directory of one fragment
    local md="$1" f k base line left first rest prefix lf name
    declare -A FILE=()        # key -> file name inside the ramdisk
    local -a dropped=() added=() comments=() entries=()
    local depprefix="/lib/modules/" dep_style="absolute (default)"

    # Stock layout must be flat.
    while IFS= read -r -d '' f; do
        [[ "$(dirname "$f")" == "$md" ]] || die "stock modules are not flat ($f); only the flat Android layout is handled"
        base="$(basename "$f")"
        FILE[$(key "$base")]="$base"
    done < <(find "$md" -type f -name '*.ko' -print0)

    # Path format of the stock modules.dep.
    if [[ -s "$md/modules.dep" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" == *:* ]] || continue
            left="${line%%:*}"
            depprefix="${left%"${left##*/}"}"
            if [[ "$depprefix" == /* ]]; then dep_style="absolute"; else dep_style="relative"; fi
            break
        done < "$md/modules.dep"
    fi

    # 1. Swap every stock module for ours; drop the ones we do not have.
    for k in "${!FILE[@]}"; do
        base="${FILE[$k]}"
        if [[ -n "${OURS[$k]:-}" ]]; then
            cp "${OURS[$k]}" "$md/$base"
            chmod 644 "$md/$base"
            total_replaced=$((total_replaced + 1))
        else
            rm -f "$md/$base"
            dropped+=("$base")
            unset 'FILE[$k]'
        fi
    done

    # 2. Pull in dependencies of our modules that the stock set lacks.
    local changed=1 d
    while ((changed)); do
        changed=0
        for k in "${!FILE[@]}"; do
            for d in ${DEPS[$k]:-}; do
                if [[ -z "${FILE[$d]:-}" ]]; then
                    base="$(basename "${OURS[$d]}")"
                    cp "${OURS[$d]}" "$md/$base"
                    chmod 644 "$md/$base"
                    FILE[$d]="$base"
                    added+=("$base")
                    changed=1
                fi
            done
        done
    done

    # 3. modules.load*: stock order, dropped modules removed, dependencies first.
    for lf in "$md"/modules.load*; do
        [[ -f "$lf" ]] || continue
        comments=()
        entries=()
        prefix="" first=1
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                '') continue ;;
                '#'*) comments+=("$line"); continue ;;
            esac
            if ((first)); then prefix="${line%"${line##*/}"}"; first=0; fi
            k="$(key "$line")"
            [[ -n "${FILE[$k]:-}" ]] && entries+=("$k")
        done < "$lf"
        SEEN=()
        EMIT=()
        for k in "${entries[@]}"; do emit_module "$k"; done
        {
            for line in "${comments[@]}"; do printf '%s\n' "$line"; done
            for k in "${EMIT[@]}"; do printf '%s%s\n' "$prefix" "${FILE[$k]}"; done
        } > "$lf.new"
        mv "$lf.new" "$lf"
    done

    # 4. modules.dep: ours, restricted to the modules of this ramdisk.
    while IFS= read -r k; do
        printf '%s%s:' "$depprefix" "${FILE[$k]}"
        for d in ${DEPS[$k]:-}; do printf ' %s%s' "$depprefix" "${FILE[$d]}"; done
        printf '\n'
    done < <(for k in "${!FILE[@]}"; do printf '%s\t%s\n' "${FILE[$k]}" "$k"; done \
                 | LC_ALL=C sort | cut -f2) > "$md/modules.dep.new"
    mv "$md/modules.dep.new" "$md/modules.dep"

    # 5. modules.alias (only when the stock ramdisk has one) and modules.softdep.
    if [[ -f "$md/modules.alias" && -f "$OURS_DIR/modules.alias" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            case "$line" in
                '#'*|'') printf '%s\n' "$line"; continue ;;
            esac
            read -r _ _ name <<<"$line"
            [[ -n "$name" && -n "${FILE[$(key "$name")]:-}" ]] && printf '%s\n' "$line"
        done < "$OURS_DIR/modules.alias" > "$md/modules.alias.new" || true
        mv "$md/modules.alias.new" "$md/modules.alias"
    fi
    if [[ -f "$md/modules.softdep" && ${#dropped[@]} -gt 0 ]]; then
        declare -A GONE=()
        for base in "${dropped[@]}"; do GONE[$(key "$base")]=1; done
        while IFS= read -r line || [[ -n "$line" ]]; do
            rest=""
            for name in $line; do
                case "$name" in softdep|pre:|post:) continue ;; esac
                [[ -n "${GONE[$(key "$name")]:-}" ]] && rest=drop
            done
            [[ -z "$rest" ]] && printf '%s\n' "$line"
        done < "$md/modules.softdep" > "$md/modules.softdep.new" || true
        mv "$md/modules.softdep.new" "$md/modules.softdep"
    fi
    # Binary indexes of the stock tree would be stale.
    for f in "$md"/modules.*.bin; do
        [[ -e "$f" ]] || continue
        echo "   removing stale $(basename "$f")"
        rm -f "$f"
    done

    echo "   modules.dep format: $dep_style, ${#FILE[@]} modules in the ramdisk"
    if ((${#dropped[@]})); then
        echo "   stock modules without a counterpart in our set (dropped):"
        printf '     %s\n' "${dropped[@]}"
    fi
    if ((${#added[@]})); then
        echo "   dependencies added from our set:"
        printf '     %s\n' "${added[@]}"
    fi
    total_dropped+=("${dropped[@]}")
    total_added+=("${added[@]}")
}

# ---- rewrite the fragments that carry lib/modules -------------------------

new_args=()
modified=0
for ((i = 0; i < ${#stock_args[@]}; i++)); do
    a="${stock_args[i]}"
    case "$a" in
        --vendor_ramdisk_fragment|--vendor_ramdisk)
            frag="${stock_args[i+1]}"
            i=$((i + 1))
            new_args+=("$a" "$frag")
            [[ -s "$frag" ]] || continue
            kind="$(frag_kind "$frag")"
            frag_no=$((frag_no + 1))
            dir="$WORK/rd$frag_no"
            mkdir "$dir"
            unpack_frag "$kind" "$frag" > "$WORK/rd$frag_no.cpio"
            cpio -itv --quiet < "$WORK/rd$frag_no.cpio" > "$WORK/rd$frag_no.list" 2>/dev/null || true
            if grep -q '^[cb]' "$WORK/rd$frag_no.list"; then
                ((EUID == 0)) || die "$(basename "$frag") has device nodes: run this script as root"
            fi
            (cd "$dir" && cpio -idm --quiet --no-absolute-filenames < "$WORK/rd$frag_no.cpio") \
                || die "cannot extract $(basename "$frag")"
            if [[ ! -d "$dir/lib/modules" ]] \
                || ! { [[ -f "$dir/lib/modules/modules.load" ]] || compgen -G "$dir/lib/modules/*.ko" >/dev/null; }; then
                echo ">> $(basename "$frag"): no vendor modules, kept as is"
                continue
            fi
            echo ">> $(basename "$frag"): replacing vendor modules"
            process_modules_dir "$dir/lib/modules"
            (cd "$dir" && find . | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet) \
                | pack_frag "$kind" > "$WORK/rd$frag_no.new"
            new_args[${#new_args[@]}-1]="$WORK/rd$frag_no.new"
            modified=$((modified + 1))
            ;;
        *)
            new_args+=("$a") ;;
    esac
done

((modified)) || die "no vendor ramdisk fragment with lib/modules found in $STOCK"
((total_replaced)) || die "none of the stock modules exists in $MODULES_TAR: wrong module tarball?"

"${MKBOOTIMG[@]}" "${new_args[@]}" --vendor_boot "$WORK/out.img"

size="$(stat -c %s "$WORK/out.img")"
if ((size > 64 * 1024 * 1024)); then
    die "result ($size bytes) is larger than the 64 MiB vendor_boot partition"
fi
mv "$WORK/out.img" "$OUTPUT"

echo ">> Wrote $OUTPUT ($size bytes, stock was $(stat -c %s "$STOCK") bytes)"
echo "   $total_replaced modules replaced, ${#total_dropped[@]} dropped, ${#total_added[@]} dependencies added"
echo "   kernel release of the modules: $(basename "$OURS_DIR")"

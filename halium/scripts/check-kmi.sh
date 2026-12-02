#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Compare kernel module ABI (symbol CRCs) between kernel builds, or between
# prebuilt stock modules and a kernel build. Writes a markdown report to stdout.
#
# Usage:
#   check-kmi.sh [--strict] --symvers A B
#   check-kmi.sh [--strict] --modules DIR --symvers B
#
#   --symvers A B     compare two Module.symvers files (A = reference, B = candidate);
#                     reports symbols whose CRC changed and symbols removed in B
#   --modules DIR     read the modversions (__versions) of every .ko below DIR and
#                     compare them with the Module.symvers B: reports CRC mismatches
#                     and symbols missing from B (a missing symbol may also be
#                     exported by another module of DIR)
#   --strict          exit 1 if any CRC differs (default: always exit 0)
#
# Module.symvers lines: 0xCRC<TAB>symbol<TAB>module<TAB>export_type[<TAB>namespace]
#
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

STRICT=0 A="" B="" MODDIR="" MODE=""
while (($#)); do
    case "$1" in
        --strict)  STRICT=1; shift ;;
        --symvers)
            if [[ -n "$MODDIR" ]]; then
                (($# >= 2)) || { usage >&2; exit 1; }
                B="$2"; shift 2
            else
                (($# >= 3)) || { usage >&2; exit 1; }
                A="$2" B="$3"; shift 3
            fi
            MODE="${MODE:-symvers}" ;;
        --modules) (($# >= 2)) || { usage >&2; exit 1; }
                   MODDIR="$2"; MODE=modules; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done
if [[ "$MODE" == modules ]]; then
    [[ -n "$MODDIR" && -n "$B" && -z "$A" ]] || { usage >&2; exit 1; }
    [[ -d "$MODDIR" ]] || { echo "error: $MODDIR is not a directory" >&2; exit 1; }
else
    [[ -n "$A" && -n "$B" ]] || { usage >&2; exit 1; }
    [[ -f "$A" ]] || { echo "error: $A not found" >&2; exit 1; }
fi
[[ -f "$B" ]] || { echo "error: $B not found" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# normalise a Module.symvers to "symbol<TAB>crc" (lower-case CRC), sorted
norm() {
    awk -F'\t' 'NF >= 2 && $1 ~ /^0x/ { print $2 "\t" tolower($1) }' "$1" | LC_ALL=C sort -u -k1,1
}

# print "symbol<TAB>crc" for every import of every module below $1;
# prints "#skip<TAB>file" for files that cannot be parsed
module_versions() {
    python3 -I - "$1" <<'PY'
import os, struct, sys

def versions(path):
    d = open(path, "rb").read()
    if d[:4] != b"\x7fELF" or d[4] != 2 or d[5] != 1:
        raise ValueError("not a 64-bit little endian ELF")
    shoff, = struct.unpack_from("<Q", d, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", d, 0x3A)
    def sh(i):
        return struct.unpack_from("<IIQQQQIIQQ", d, shoff + i * shentsize)
    stroff = sh(shstrndx)[4]
    for i in range(shnum):
        s = sh(i)
        name = d[stroff + s[0]:d.index(b"\0", stroff + s[0])]
        if name == b"__versions":
            off, size = s[4], s[5]
            for p in range(off, off + size - 63, 64):
                crc, = struct.unpack_from("<Q", d, p)
                sym = d[p + 8:p + 64].split(b"\0")[0].decode()
                yield sym, "0x%08x" % (crc & 0xFFFFFFFF)
            return

for root, _, files in sorted(os.walk(sys.argv[1])):
    for f in sorted(files):
        if not f.endswith(".ko"):
            continue
        p = os.path.join(root, f)
        try:
            for sym, crc in versions(p):
                print("%s\t%s\t%s" % (sym, crc, f))
        except (ValueError, struct.error, OSError):
            print("#skip\t%s" % p)
PY
}

changed=0
if [[ "$MODE" == symvers ]]; then
    norm "$A" > "$WORK/a"
    norm "$B" > "$WORK/b"
    join -t $'\t' -j1 "$WORK/a" "$WORK/b" | awk -F'\t' '$2 != $3' > "$WORK/changed"
    join -t $'\t' -j1 -v1 "$WORK/a" "$WORK/b" > "$WORK/removed"
    join -t $'\t' -j1 -v2 "$WORK/a" "$WORK/b" > "$WORK/added"
    changed="$(wc -l < "$WORK/changed")"
    echo "# KMI report: Module.symvers comparison"
    echo
    echo "| | symbols |"
    echo "|---|---|"
    echo "| reference | $(wc -l < "$WORK/a") |"
    echo "| candidate | $(wc -l < "$WORK/b") |"
    echo "| CRC changed | $changed |"
    echo "| removed in candidate | $(wc -l < "$WORK/removed") |"
    echo "| added in candidate | $(wc -l < "$WORK/added") |"
    echo
    if ((changed)); then
        echo "## CRC changes (reference -> candidate)"
        echo
        echo "| symbol | reference | candidate |"
        echo "|---|---|---|"
        awk -F'\t' '{ printf "| `%s` | %s | %s |\n", $1, $2, $3 }' "$WORK/changed"
        echo
    fi
    if [[ -s "$WORK/removed" ]]; then
        echo "## Removed symbols"
        echo
        awk -F'\t' '{ printf "- `%s`\n", $1 }' "$WORK/removed"
        echo
    fi
    if ((changed)); then
        echo "**Result: KMI drift detected.**"
    else
        echo "**Result: no CRC differences.**"
    fi
else
    norm "$B" > "$WORK/b"
    module_versions "$MODDIR" > "$WORK/imports"
    grep -v '^#skip' "$WORK/imports" > "$WORK/imports.ok" || true
    grep '^#skip' "$WORK/imports" | cut -f2 > "$WORK/skipped" || true
    modules="$(cut -f3 "$WORK/imports.ok" | sort -u | wc -l)"
    # sym crc module, joined with candidate crc
    LC_ALL=C sort -t $'\t' -k1,1 "$WORK/imports.ok" > "$WORK/imports.sorted"
    join -t $'\t' -j1 -o 1.1,1.3,1.2,2.2 "$WORK/imports.sorted" "$WORK/b" \
        | awk -F'\t' '$3 != $4' > "$WORK/mismatch"
    join -t $'\t' -j1 -v1 -o 1.1,1.3,1.2 "$WORK/imports.sorted" "$WORK/b" > "$WORK/missing"
    changed="$(wc -l < "$WORK/mismatch")"
    echo "# KMI report: stock modules vs Module.symvers"
    echo
    echo "| | count |"
    echo "|---|---|"
    echo "| modules scanned | $modules |"
    echo "| imports checked | $(wc -l < "$WORK/imports.ok") |"
    echo "| CRC mismatches | $changed |"
    echo "| symbols missing from Module.symvers | $(wc -l < "$WORK/missing") |"
    echo "| files skipped (not parseable) | $(wc -l < "$WORK/skipped") |"
    echo
    if ((changed)); then
        echo "## CRC mismatches"
        echo
        echo "| symbol | module | module CRC | kernel CRC |"
        echo "|---|---|---|---|"
        awk -F'\t' '{ printf "| `%s` | %s | %s | %s |\n", $1, $2, $3, $4 }' "$WORK/mismatch"
        echo
    fi
    if [[ -s "$WORK/missing" ]]; then
        echo "## Missing symbols"
        echo
        echo "(may be exported by another module of the set)"
        echo
        echo "| symbol | module |"
        echo "|---|---|"
        awk -F'\t' '{ printf "| `%s` | %s |\n", $1, $2 }' "$WORK/missing"
        echo
    fi
    if ((changed)); then
        echo "**Result: modules would fail to load (CRC mismatch).**"
    else
        echo "**Result: no CRC mismatches.**"
    fi
fi

if ((STRICT && changed)); then
    exit 1
fi
exit 0

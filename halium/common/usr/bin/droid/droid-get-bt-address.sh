#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Provide the Bluetooth address of a MediaTek device to bluebinder.
#
# bluebinder (Android Bluetooth HAL to vhci bridge, used by Droidian and
# Ubuntu Touch) runs bluebinder_post.sh after it starts. That script first
# calls /usr/bin/droid/droid-get-bt-address.sh if it is executable, then stops
# if /var/lib/bluetooth/board-address exists, and otherwise looks for the
# address in Android properties, which MediaTek does not set. MediaTek keeps
# the address in nvram: the first 6 raw bytes of
# /mnt/vendor/nvdata/APCFG/APRDEB/BT_Addr, which is only valid once the
# Android property vendor.service.nvram_init is "Ready".
#
# The file comes from the vendor partition and is untrusted input: exactly 6
# bytes are read and checked, nothing is evaluated. An address that is
# all-zero, all-FF or multicast is rejected (the nvram holds a placeholder on
# a device that was never provisioned), and the next candidate is tried. An
# existing valid board-address is kept so that the user can override it.
# Never fatal: always exits 0, bluebinder_post.sh then falls back to its own
# methods.
#
# Environment: DEVONF_BT_WAIT (seconds to wait for nvram, default 20, 0 = do
# not wait; bluebinder.service has TimeoutStartSec=60 and this script runs in
# its ExecStartPost, so the wait must stay well below that), and for tests DEVONF_BT_ADDR_SOURCES (space separated files,
# replaces the candidates) and DEVONF_BT_ADDR_OUT (replaces the output path).
set -euo pipefail
set -E

log() { echo "devonf-bt-address: $*"; }
trap 'log "warning: unexpected error near line $LINENO, giving up"; exit 0' ERR

OUT="${DEVONF_BT_ADDR_OUT:-/var/lib/bluetooth/board-address}"
WAIT="${DEVONF_BT_WAIT:-20}"
REL=mnt/vendor/nvdata/APCFG/APRDEB/BT_Addr

# Read the first 6 bytes of $1 and print AA:BB:CC:DD:EE:FF if it is a usable
# unicast address; otherwise print the reason to stderr and fail.
parse_addr() {
	local -a b
	local hex
	hex="$(od -An -tx1 -v -N6 -- "$1" 2>/dev/null)" || { echo "cannot read" >&2; return 1; }
	read -r -a b <<<"$hex" || true
	if ((${#b[@]} != 6)); then
		echo "file is shorter than 6 bytes" >&2
		return 1
	fi
	local addr
	addr="$(IFS=:; echo "${b[*]}")"
	addr="${addr^^}"
	if [[ ! "$addr" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]]; then
		echo "not an address" >&2
		return 1
	fi
	case "$addr" in
	00:00:00:00:00:00) echo "all-zero address" >&2; return 1 ;;
	FF:FF:FF:FF:FF:FF) echo "all-FF address" >&2; return 1 ;;
	esac
	if ((0x${b[0]} & 1)); then
		echo "multicast address $addr" >&2
		return 1
	fi
	echo "$addr"
}

if [[ -s "$OUT" ]]; then
	existing="$(head -c 64 -- "$OUT" 2>/dev/null | tr -d '[:space:]' || true)"
	if [[ "${existing^^}" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]]; then
		hex="${existing^^}"
		first=$((0x${hex:0:2}))
		if [[ "$hex" != "00:00:00:00:00:00" && "$hex" != "FF:FF:FF:FF:FF:FF" ]] && ((!(first & 1))); then
			log "keeping existing $OUT ($hex)"
			exit 0
		fi
	fi
	log "existing $OUT is not a valid address, replacing it"
fi

# Wait for the nvram service of the Android vendor side (bounded).
if [[ "$WAIT" =~ ^[0-9]+$ ]] && ((WAIT > 0)) && command -v getprop >/dev/null 2>&1; then
	waited=0
	while [[ "$(getprop vendor.service.nvram_init 2>/dev/null || true)" != Ready ]]; do
		if ((waited >= WAIT)); then
			log "warning: vendor.service.nvram_init not Ready after ${WAIT}s, trying anyway"
			break
		fi
		sleep 1
		waited=$((waited + 1))
	done
fi

sources=()
if [[ -v DEVONF_BT_ADDR_SOURCES ]]; then
	read -r -a sources <<<"$DEVONF_BT_ADDR_SOURCES" || true
else
	sources+=("/$REL")
	# The nvdata partition may be mounted only inside the Android container.
	if command -v lxc-info >/dev/null 2>&1; then
		pid="$(lxc-info -n android -p -H 2>/dev/null | head -n1 || true)"
		if [[ "$pid" =~ ^[0-9]+$ ]] && ((pid > 0)); then
			sources+=("/proc/$pid/root/$REL")
		fi
	fi
fi

for src in "${sources[@]}"; do
	if [[ ! -r "$src" ]]; then
		log "$src not readable, skipped"
		continue
	fi
	if addr="$(parse_addr "$src" 2>&1)" && [[ "$addr" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]]; then
		mkdir -p -- "$(dirname -- "$OUT")"
		tmp="$(mktemp -- "$OUT.XXXXXX")"
		echo "$addr" >"$tmp"
		chmod 644 -- "$tmp"
		mv -f -- "$tmp" "$OUT"
		log "wrote $addr from $src to $OUT"
		exit 0
	fi
	log "$src rejected: $addr"
done

log "no valid Bluetooth address found, $OUT not written"
exit 0

#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# devonf-torch - flashlight CLI for the moto g73 5G (devonf).
#
# Drives the MediaTek flashlight core (drivers/misc/mediatek/flashlight/
# flashlight-core.c, flashlight_torch_store): write "TYPE CT PART STATUS" to
# /sys/class/flashlight_core/flashlight/flashlight_torch.
#
# Usage: devonf-torch on|off|status
# Env:   TORCH_ID="TYPE CT PART" (default "0 0 0")

NODE=/sys/class/flashlight_core/flashlight/flashlight_torch
ID=${TORCH_ID:-0 0 0}

die() {
	echo "devonf-torch: $*" >&2
	exit 1
}

usage() {
	echo "usage: devonf-torch on|off|status" >&2
	exit 2
}

[ $# -eq 1 ] || usage

if [ ! -e "$NODE" ]; then
	die "$NODE not found (flashlight core not loaded or no flashlight device)"
fi

case "$1" in
on) val=1 ;;
off) val=0 ;;
status)
	cat "$NODE" || die "cannot read $NODE"
	exit 0
	;;
*) usage ;;
esac

if [ ! -w "$NODE" ]; then
	die "cannot write $NODE (run as root)"
fi
# The kernel rejects a write (EPERM-style -1) for unknown indices or no device.
if ! echo "$ID $val" > "$NODE"; then
	die "write '$ID $val' to $NODE failed (bad TORCH_ID or no such flashlight)"
fi

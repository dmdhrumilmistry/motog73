#!/bin/sh
# Mount stock vendor (erofs, from super) and nvdata read-only, point the
# kernel firmware loader at the stock vendor firmware. Never fatal.
set -eu

log() { echo "devonf-stock-partitions: $*"; }

slot=""
for f in /proc/bootconfig /proc/cmdline; do
	[ -r "$f" ] || continue
	s=$(sed -n 's/.*androidboot\.slot_suffix[ =]*"\{0,1\}\(_[ab]\).*/\1/p' "$f" | head -n 1) || s=""
	if [ -n "$s" ]; then
		slot=$s
		log "slot $slot from $f"
		break
	fi
done
if [ -z "$slot" ]; then
	for s in _a _b; do
		if [ -e "/dev/mapper/vendor$s" ]; then
			slot=$s
			log "slot $slot from existing mapping"
			break
		fi
	done
fi
if [ -z "$slot" ]; then
	slot=_a
	log "slot unknown, assuming $slot"
fi

vendor="/dev/mapper/vendor$slot"
if [ ! -e "$vendor" ]; then
	log "$vendor missing, running make-dynpart-mappings"
	if [ -b /dev/disk/by-partlabel/super ]; then
		n=0
		[ "$slot" = "_b" ] && n=1
		make-dynpart-mappings /dev/disk/by-partlabel/super "$n" ||
			log "make-dynpart-mappings failed"
	else
		log "super partition not found"
	fi
fi

if [ -e "$vendor" ]; then
	blockdev --setro "$vendor" || log "setro $vendor failed"
	mkdir -p /run/stock/vendor
	if mountpoint -q /run/stock/vendor; then
		log "vendor already mounted"
	else
		if mount -t erofs -o ro "$vendor" /run/stock/vendor; then
			log "mounted $vendor at /run/stock/vendor"
		else
			log "mounting $vendor failed"
		fi
	fi
else
	log "no vendor mapping available"
fi

nvdata=/dev/disk/by-partlabel/nvdata
if [ -e "$nvdata" ]; then
	blockdev --setro "$nvdata" || log "setro nvdata failed"
	mkdir -p /run/stock/nvdata
	if mountpoint -q /run/stock/nvdata; then
		log "nvdata already mounted"
	else
		if mount -t ext4 -o ro,noload "$nvdata" /run/stock/nvdata; then
			log "mounted nvdata at /run/stock/nvdata"
		else
			log "mounting nvdata failed"
		fi
	fi
else
	log "nvdata partition not found"
fi

if [ -d /run/stock/vendor/firmware ]; then
	if echo /run/stock/vendor/firmware > /sys/module/firmware_class/parameters/path; then
		log "firmware path set to /run/stock/vendor/firmware"
	else
		log "setting firmware path failed"
	fi
else
	log "/run/stock/vendor/firmware missing, firmware path unchanged"
fi

if modprobe nova_0flash_mmi_v2; then
	log "touch driver loaded"
else
	log "loading nova_0flash_mmi_v2 failed"
fi
exit 0

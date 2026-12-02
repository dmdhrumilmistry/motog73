#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Power on the MT6855 combo chip Wi-Fi once the stock wlan_drv (loaded by the
# vendor init inside the Android container) has created /dev/wmtWifi.
# Never fatal: always exits 0 so the boot is not held up. Verify on device.
#
# Optional NVRAM: set DEVONF_WIFI_NVRAM=/path/to/file in
# /etc/default/devonf-halium (default: unset, nothing is written).

CONF=/etc/default/devonf-halium
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"
NVRAM="${DEVONF_WIFI_NVRAM:-}"

log() { echo "devonf-wlan: $*"; }

i=0
while [ ! -c /dev/wmtWifi ] && [ "$i" -lt 60 ]; do
	sleep 1
	i=$((i + 1))
done
if [ ! -c /dev/wmtWifi ]; then
	log "/dev/wmtWifi did not appear within 60 s, giving up"
	exit 0
fi
log "/dev/wmtWifi is present"

if [ -n "$NVRAM" ] && [ -r "$NVRAM" ]; then
	size=$(wc -c < "$NVRAM")
	# driver passes the length as u16 after the 12-byte "WR-BUF:NVRAM" header
	if [ "$size" -gt 0 ] && [ "$size" -le 65535 ]; then
		mkdir -p /run/devonf
		tmp=$(mktemp /run/devonf/nvram.XXXXXX)
		{ printf 'WR-BUF:NVRAM'; cat "$NVRAM"; } > "$tmp"
		total=$((size + 12))
		if dd if="$tmp" of=/dev/wmtWifi bs="$total" count=1 2>/dev/null; then
			log "wrote $size bytes of NVRAM from $NVRAM"
		else
			log "writing NVRAM failed"
		fi
		rm -f "$tmp"
	else
		log "NVRAM file has unusable size $size, skipping"
	fi
elif [ -n "$NVRAM" ]; then
	log "NVRAM file $NVRAM is not readable, skipping"
fi

if echo 1 > /dev/wmtWifi; then
	log "Wi-Fi function powered on"
else
	log "powering on Wi-Fi failed"
fi

i=0
while [ ! -e /sys/class/net/wlan0 ] && [ "$i" -lt 20 ]; do
	sleep 1
	i=$((i + 1))
done
if [ -e /sys/class/net/wlan0 ]; then
	log "wlan0 is present"
else
	log "wlan0 did not appear within 20 s"
fi
exit 0

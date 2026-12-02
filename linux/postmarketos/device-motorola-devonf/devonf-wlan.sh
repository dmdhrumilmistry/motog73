#!/bin/sh
# Bring up the MT6855 combo chip Wi-Fi once the WMT launcher is ready.
set -eu

log() { echo "devonf-wlan: $*"; }

ready=/run/devonf/wmt-ready
i=0
while [ ! -e "$ready" ] && [ "$i" -lt 30 ]; do
	sleep 1
	i=$((i + 1))
done
if [ ! -e "$ready" ]; then
	log "$ready did not appear within 30 s, giving up"
	exit 1
fi
log "WMT is ready"

modprobe -a wmt_chrdev_wifi wlan_drv_gen4m_6855 bt_drv_connac1x ||
	log "modprobe of wifi/bt modules reported an error"

i=0
while [ ! -c /dev/wmtWifi ] && [ "$i" -lt 10 ]; do
	sleep 1
	i=$((i + 1))
done
if [ ! -c /dev/wmtWifi ]; then
	log "/dev/wmtWifi missing"
	exit 1
fi

nv=/run/stock/nvdata/APCFG/APRDEB/WIFI
if [ -f "$nv" ]; then
	size=$(wc -c < "$nv")
	# driver passes the length as u16 after the 12-byte "WR-BUF:NVRAM" header
	if [ "$size" -gt 0 ] && [ "$size" -le 65535 ]; then
		mkdir -p /run/devonf
		tmp=$(mktemp /run/devonf/nvram.XXXXXX)
		{ printf 'WR-BUF:NVRAM'; cat "$nv"; } > "$tmp"
		total=$((size + 12))
		if dd if="$tmp" of=/dev/wmtWifi bs="$total" count=1 2>/dev/null; then
			log "wrote $size bytes of NVRAM from $nv"
		else
			log "writing NVRAM failed"
		fi
		rm -f "$tmp"
	else
		log "NVRAM file has unusable size $size, skipping"
	fi
else
	log "$nv not found, skipping NVRAM"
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
	exit 1
fi

#!/bin/sh
# Load the MT6855/MT6369 audio driver chain after devonf-stock-partitions has
# made aw87xxx_acf.bin (speaker PA firmware) reachable. Best effort: logs
# everything, never fails.
set -u

log() { echo "devonf-audio: $*"; }

fw=/run/stock/vendor/firmware/aw87xxx_acf.bin
if [ -f "$fw" ]; then
	log "PA firmware present: $fw"
else
	log "PA firmware $fw missing, speaker PA will stay off"
fi

# Order matters little (modprobe resolves dependencies); each is logged.
for m in snd-soc-mt6855-afe snd-soc-mt6369 mt6855-mt6369; do
	if modprobe "$m"; then
		log "loaded $m"
	else
		log "modprobe $m failed"
	fi
done

i=0
while [ "$i" -lt 20 ]; do
	if grep -q mt6855 /proc/asound/cards 2>/dev/null; then
		break
	fi
	sleep 1
	i=$((i + 1))
done
if grep -q mt6855 /proc/asound/cards 2>/dev/null; then
	log "sound card registered after ${i} s"
else
	log "no mt6855 sound card within 20 s (see dmesg)"
fi

# The PA driver loads its firmware 3 s after probe and retries for ~9 s.
sleep 12

for d in /sys/bus/i2c/drivers/aw87xxx_pa/*/; do
	[ -d "$d" ] || continue
	name=$(basename "$d")
	case "$name" in
	*-00*) ;;
	*) continue ;;
	esac
	prof=$(cat "${d}profile" 2>/dev/null) || prof="unreadable"
	hwen=$(cat "${d}hwen" 2>/dev/null) || hwen="unreadable"
	log "PA $name profile: $(echo "$prof" | tr '\n' ' ')"
	log "PA $name hwen: $(echo "$hwen" | tr '\n' ' ')"
done
exit 0

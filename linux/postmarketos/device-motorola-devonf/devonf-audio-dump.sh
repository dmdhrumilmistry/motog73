#!/bin/sh
# Collect audio diagnostics (ALSA state, driver state, stock audio config) into
# a tarball under /tmp. Everything is written below /tmp; the script changes
# to / first so it can never drop files into a source checkout.
# Best effort: individual failures are logged and skipped.
set -u

log() { echo "devonf-audio-dump: $*"; }

cd / || exit 0

if [ "$(id -u)" != "0" ]; then
	log "warning: not running as root, debugfs and stock files will be incomplete"
fi

stock=/run/stock/vendor
umask 077
work=$(mktemp -d /tmp/devonf-audio-dump.XXXXXX) || {
	log "cannot create a temporary directory"
	exit 0
}
name=devonf-audio-$(date +%Y%m%d-%H%M%S)
dir=$work/$name
mkdir -p "$dir/stock" || exit 0

# run <outfile> <command...>: capture output of a command if it exists
run() {
	out=$1
	shift
	command -v "$1" >/dev/null 2>&1 || return 0
	"$@" > "$dir/$out" 2>&1 || log "$1 reported an error (output kept)"
}

# --- ALSA --------------------------------------------------------------
mkdir -p "$dir/asound"
for f in /proc/asound/*; do
	[ -f "$f" ] && cat "$f" > "$dir/asound/$(basename "$f").txt" 2>&1
done
run aplay-l.txt aplay -l
run arecord-l.txt arecord -l
run amixer-contents.txt amixer -c 0 contents
run amixer-scontents.txt amixer -c 0 scontents
run tinymix.txt tinymix
run alsaucm-list.txt alsaucm listcards
if command -v alsaucm >/dev/null 2>&1; then
	card=$(sed -n 's/^ *[0-9][0-9]* \[\([^ ]*\) *\].*/\1/p' /proc/asound/cards | head -n 1)
	if [ -n "$card" ]; then
		alsaucm -c "$card" dump text > "$dir/alsaucm-dump.txt" 2>&1 ||
			log "alsaucm dump failed (no UCM installed?)"
	fi
fi

# --- kernel ------------------------------------------------------------
lsmod 2>/dev/null | grep -Ei 'snd|mt6855|mt6369|aw87|afe|accdet' > "$dir/lsmod.txt"
dmesg 2>/dev/null | grep -Ei 'snd|asoc|alsa|mt6855|mt6369|aw87|accdet|audio|firmware' > "$dir/dmesg.txt"
if [ -d /sys/kernel/debug/asoc ]; then
	find /sys/kernel/debug/asoc -maxdepth 3 > "$dir/asoc-debugfs.txt" 2>&1
else
	log "/sys/kernel/debug/asoc not available"
fi

# --- AW87xxx PA --------------------------------------------------------
for d in /sys/bus/i2c/drivers/aw87xxx_pa/*/; do
	[ -d "$d" ] || continue
	n=$(basename "$d")
	case "$n" in
	*-00*) ;;
	*) continue ;;
	esac
	{
		for a in profile hwen drv_ver; do
			printf '%s: ' "$a"
			cat "${d}$a" 2>&1 | tr '\n' ' '
			echo
		done
	} > "$dir/aw87xxx-$n.txt"
done

# --- firmware file names only ------------------------------------------
{
	for f in "$stock"/firmware/*aw87* "$stock"/firmware/*aw88* \
		"$stock"/firmware/*audio* "$stock"/firmware/*acf* \
		"$stock"/firmware/*rt5512* "$stock"/etc/*audio* \
		"$stock"/etc/*aurisys*; do
		[ -e "$f" ] && ls -ld "$f"
	done
} > "$dir/audio-firmware-names.txt" 2>&1

# --- stock audio configuration (private data) --------------------------
if [ -d "$stock/etc" ]; then
	for f in "$stock"/etc/audio_device.xml \
		"$stock"/etc/audio_policy_configuration*.xml \
		"$stock"/etc/audio_em.xml \
		"$stock"/etc/aurisys_config*.xml; do
		[ -f "$f" ] && cp "$f" "$dir/stock/"
	done
	if [ -d "$stock/etc/audio_param" ]; then
		kb=$(du -sk "$stock/etc/audio_param" | cut -f1)
		if [ "${kb:-99999}" -lt 20480 ]; then
			cp -R "$stock/etc/audio_param" "$dir/stock/"
		else
			log "audio_param is ${kb} kB (limit 20480), skipped"
		fi
	fi
	mkdir -p "$dir/stock/init"
	for f in "$stock"/etc/init/*audio*.rc; do
		[ -f "$f" ] && cp "$f" "$dir/stock/init/"
	done
else
	log "$stock/etc not found, stock audio config not collected"
fi

out=/tmp/$name.tar.gz
if tar -C "$work" -czf "$out" "$name"; then
	log "wrote $out"
else
	log "creating $out failed, files stay in $dir"
	exit 0
fi
rm -rf "$work"

cat <<NOTICE

PRIVACY NOTICE
$out contains Motorola/MediaTek configuration files copied from your
phone (stock audio_device.xml, audio policy, audio parameters, ...) plus
kernel logs. Send it privately to the maintainer only. NEVER commit it to
the repository or attach it to a public issue.
NOTICE
exit 0

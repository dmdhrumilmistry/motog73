#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Translate the ueventd.rc files of the Android system, vendor and odm
# partitions into udev rules and sysfs permissions.
#
# On Droidian and Ubuntu Touch the Android container uses the HOST's /dev,
# which the host udev creates, so the permissions that the Android ueventd
# would apply are never set and the vendor HALs (camera, vibrator, lights,
# fingerprint, NFC, GPS, audio) cannot open their nodes. This script runs at
# every boot (the vendor partitions may change with an OTA), writes the rules
# to /run (nothing persistent), reloads udev so that nodes created later
# match, and applies the same permissions directly to the nodes that already
# exist (no global udev trigger: replaying change events for every device has
# side effects on network, power supply and block devices).
#
# The files come from the vendor partition and are untrusted input: every
# field is validated, nothing is evaluated. Never fatal: always exits 0.
#
# Environment (tests): DEVONF_UEVENTD_FILES (space separated, replaces the
# search), DEVONF_PASSWD_FILE / DEVONF_GROUP_FILE (colon separated passwd /
# group format files instead of getent), DEVONF_UDEV_RULES_DIR,
# DEVONF_SYSFS_ROOT (prefix for the /dev and /sys paths), DEVONF_DRY_RUN=1
# (no udevadm, print the chown/chmod instead of running them).
set -euo pipefail
set -E

log() { echo "devonf-ueventd: $*"; }
trap 'log "warning: unexpected error near line $LINENO, giving up"; exit 0' ERR

RULES_DIR="${DEVONF_UDEV_RULES_DIR:-/run/udev/rules.d}"
OUT="$RULES_DIR/70-devonf-ueventd.rules"
SYSROOT="${DEVONF_SYSFS_ROOT:-}"
DRY="${DEVONF_DRY_RUN:-0}"

# Later files override earlier ones (the last udev assignment wins): GSI
# system first, then vendor, then odm.
files=()
declare -A seen=()
add_file() {
	local real
	[[ -f "$1" ]] || return 0
	real="$(readlink -f -- "$1")"
	[[ -z "${seen[$real]:-}" ]] || return 0
	seen[$real]=1
	files+=("$real")
}
if [[ -n "${DEVONF_UEVENTD_FILES:-}" ]]; then
	for f in $DEVONF_UEVENTD_FILES; do add_file "$f"; done
else
	for r in / /android /var/lib/lxc/android/rootfs; do
		for rel in system/etc/ueventd.rc ueventd.rc; do add_file "${r%/}/$rel"; done
	done
	for part in vendor odm; do
		for r in / /android; do
			for rel in etc/ueventd.rc ueventd.rc; do add_file "${r%/}/$part/$rel"; done
		done
	done
fi

if ((${#files[@]} == 0)); then
	rm -f -- "$OUT"
	log "no ueventd.rc found, nothing to do"
	exit 0
fi

# Does <name> exist as a user (passwd) or group (group)?
declare -A known=()
exists() {
	local db="$1" name="$2" key="$1:$2" var files file n
	if [[ -z "${known[$key]:-}" ]]; then
		known[$key]=no
		if [[ "$db" == passwd ]]; then var="${DEVONF_PASSWD_FILE:-}"; else var="${DEVONF_GROUP_FILE:-}"; fi
		if [[ -n "$var" ]]; then
			IFS=: read -r -a files <<<"$var"
			for file in "${files[@]}"; do
				[[ -r "$file" ]] || continue
				while IFS=: read -r n _; do
					[[ "$n" == "$name" ]] && known[$key]=yes
				done <"$file"
			done
		elif getent "$db" "$name" >/dev/null 2>&1; then
			known[$key]=yes
		fi
	fi
	[[ "${known[$key]}" == yes ]]
}

# Droidian's android-base-passwd keeps Android user names, but prefixes the
# Android groups with android_ (except root, system and radio), because Debian
# already has groups such as audio or video with different GIDs.
map_user() {
	if exists passwd "$1"; then echo "$1"
	elif exists passwd "android_$1"; then echo "android_$1"
	else echo root; fi
}
map_group() {
	case "$1" in
	root | system | radio) if exists group "$1"; then echo "$1"; return; fi ;;
	esac
	if exists group "android_$1"; then echo "android_$1"
	elif exists group "$1"; then echo "$1"
	else echo root; fi
}

rules=()
devs=()
sysfs=()
skipped=0
valid_path() { # path must be under $2, no .. component, safe characters only
	[[ "$1" == "$2"?* && "/$1/" != */../* && "$1" =~ ^[A-Za-z0-9_./*:@+,-]+$ ]]
}
for file in "${files[@]}"; do
	if [[ ! -r "$file" ]]; then
		log "warning: cannot read $file, skipped"
		continue
	fi
	while IFS= read -r line || [[ -n "$line" ]]; do
		line="${line//$'\r'/}"
		line="${line%%#*}"
		read -r -a f <<<"$line" || true
		case "${f[0]:-}" in
		/dev/block/by-name/* | /dev/block/platform/* | /dev/block/bootdevice/*) continue ;; # symlinks
		/dev/*)
			if ((${#f[@]} >= 4)) && valid_path "${f[0]}" /dev/ && [[ "${f[1]}" =~ ^[0-7]{3,4}$ ]] \
				&& [[ "${f[2]}" =~ ^[a-z_][a-z0-9_-]*$ && "${f[3]}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
				# DEVNAME is the full node path (a KERNEL match would fail for
				# /dev/snd/* or /dev/dma_heap/*). ACTION!=remove so that the
				# rules also apply to change events sent by the kernel later.
				u="$(map_user "${f[2]}")" g="$(map_group "${f[3]}")"
				rules+=("ENV{DEVNAME}==\"${f[0]}\", ACTION!=\"remove\", OWNER=\"$u\", GROUP=\"$g\", MODE=\"${f[1]}\"")
				devs+=("${f[0]} ${f[1]} $u $g")
			else
				log "skipped invalid line: ${line:0:80}"
				skipped=$((skipped + 1))
			fi
			;;
		/sys/*)
			if ((${#f[@]} >= 5)) && valid_path "${f[0]}" /sys/ && [[ "${f[1]}" =~ ^[A-Za-z0-9_.@:,+-]+$ ]] \
				&& [[ "${f[2]}" =~ ^[0-7]{3,4}$ ]] \
				&& [[ "${f[3]}" =~ ^[a-z_][a-z0-9_-]*$ && "${f[4]}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
				sysfs+=("${f[0]} ${f[1]} ${f[2]} $(map_user "${f[3]}") $(map_group "${f[4]}")")
			else
				log "skipped invalid line: ${line:0:80}"
				skipped=$((skipped + 1))
			fi
			;;
		esac
	done <"$file"
done

mkdir -p -- "$RULES_DIR"
tmp="$(mktemp -- "$OUT.XXXXXX")"
{
	echo "# Generated at boot by devonf-ueventd-rules.sh from the ueventd.rc files below."
	echo "# Do not edit; regenerated on every boot."
	printf '# input: %s\n' "${files[@]}"
	((${#rules[@]} == 0)) || printf '%s\n' "${rules[@]}"
} >"$tmp"
chmod 644 -- "$tmp"
mv -f -- "$tmp" "$OUT"

if [[ "$DRY" != 1 ]]; then
	udevadm control --reload || true
fi

# Apply <owner> <group> <mode> to <file>, or print what would be done.
apply() {
	if [[ "$DRY" == 1 ]]; then
		echo "chown $2:$3 $1"
		echo "chmod $4 $1"
	else
		chown -- "$2:$3" "$1" || log "warning: chown $1 failed"
		chmod -- "$4" "$1" || log "warning: chmod $1 failed"
	fi
}

# The glob of a validated path is the only unquoted expansion. Entries are
# applied in file order, so the vendor and odm files still win.
nodes_done=0
applied=0
shopt -s nullglob
for entry in "${devs[@]}"; do
	read -r path mode user group <<<"$entry"
	# shellcheck disable=SC2206
	nodes=("$SYSROOT"$path)
	for n in "${nodes[@]}"; do
		[[ -c "$n" || -b "$n" ]] || continue # device nodes only, never symlinks to files
		[[ ! -L "$n" ]] || continue
		nodes_done=$((nodes_done + 1))
		apply "$n" "$user" "$group" "$mode"
	done
done
# sysfs attributes are not covered by udev rules for a path glob: apply them
# directly.
for entry in "${sysfs[@]}"; do
	read -r path attr mode user group <<<"$entry"
	# shellcheck disable=SC2206
	dirs=("$SYSROOT"$path)
	for d in "${dirs[@]}"; do
		[[ -e "$d/$attr" ]] || continue
		applied=$((applied + 1))
		apply "$d/$attr" "$user" "$group" "$mode"
	done
done
shopt -u nullglob

log "${#files[@]} input files, ${#rules[@]} udev rules written to $OUT, $nodes_done device nodes, $applied sysfs entries, $skipped lines skipped"
exit 0

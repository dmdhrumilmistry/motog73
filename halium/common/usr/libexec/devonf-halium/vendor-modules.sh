#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Load the vendor modules of the Android container from OUR module set
# (/lib/modules/$(uname -r), built from the same tree as the kernel).
#
# The stock vendor modules do not match this kernel's symbol versions, so the
# Android vendor init must find the modules already loaded: libmodprobe treats
# EEXIST from init_module() as success. The load order is taken from the
# stock second stage list (modules.load) of the vendor partitions. Modules we
# do not ship are logged and skipped. Never fatal.

kver="$(uname -r)"
moddir="/lib/modules/$kver"

if [ ! -d "$moddir" ]; then
	echo "devonf-vendor-modules: $moddir missing, nothing to do"
	exit 0
fi

list=""
for f in /vendor_dlkm/lib/modules/modules.load \
	/android/vendor_dlkm/lib/modules/modules.load \
	/vendor/lib/modules/modules.load \
	/android/vendor/lib/modules/modules.load \
	/system/vendor/lib/modules/modules.load; do
	if [ -f "$f" ]; then
		list="$f"
		break
	fi
done
if [ -z "$list" ]; then
	echo "devonf-vendor-modules: no stock modules.load found, nothing to do"
	exit 0
fi
echo "devonf-vendor-modules: using $list"

loaded=0
failed=0
missing=0
while IFS= read -r line || [ -n "$line" ]; do
	case "$line" in
	'' | '#'*) continue ;;
	esac
	name="${line##*/}"
	name="${name%.ko}"
	[ -n "$name" ] || continue
	# modprobe knows nothing about a module without a file in our tree
	if ! modprobe -n -q "$name" 2>/dev/null; then
		echo "devonf-vendor-modules: $name is not part of our module set, skipped"
		missing=$((missing + 1))
		continue
	fi
	if out="$(modprobe "$name" 2>&1)"; then
		loaded=$((loaded + 1))
	else
		echo "devonf-vendor-modules: modprobe $name failed: $out"
		failed=$((failed + 1))
	fi
done < "$list"

echo "devonf-vendor-modules: $loaded loaded or already present, $failed failed, $missing not shipped"
exit 0

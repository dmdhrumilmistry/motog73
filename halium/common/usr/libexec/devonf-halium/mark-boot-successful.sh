#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Tell the Android boot control HAL that this boot succeeded, so the slot is
# not rolled back. Guarded: only runs if the Android container is up and
# bootctl exists. Never fatal.

if ! command -v lxc-attach >/dev/null 2>&1; then
	echo "devonf-boot-ok: lxc-attach not found, skipping"
	exit 0
fi
if ! lxc-attach -n android -- test -x /system/bin/bootctl 2>/dev/null; then
	echo "devonf-boot-ok: /system/bin/bootctl not available in container, skipping"
	exit 0
fi
if lxc-attach -n android -- /system/bin/bootctl mark-boot-successful; then
	echo "devonf-boot-ok: marked boot successful"
else
	echo "devonf-boot-ok: bootctl mark-boot-successful failed"
fi
exit 0

#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Point the kernel firmware loader at the vendor firmware of the Android
# container (/vendor/firmware). Never fatal.

dir=/vendor/firmware
param=/sys/module/firmware_class/parameters/path

if [ ! -d "$dir" ]; then
	echo "devonf-firmware-path: $dir missing, nothing to do"
	exit 0
fi
if echo "$dir" > "$param"; then
	echo "devonf-firmware-path: firmware path set to $dir"
else
	echo "devonf-firmware-path: could not write $param"
fi
exit 0

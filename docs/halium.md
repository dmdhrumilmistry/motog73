# Halium based ports (shared notes)

Droidian and Ubuntu Touch use the same kernel (`kernel/build-kernel.sh -H`,
CI flavor `halium`) and the shared tooling in [`halium/`](../halium/README.md).
Both are untested on hardware. Expect iterations before anything boots.

## Boot layout

The stock boot is a header v4 `boot.img` plus a `vendor_boot.img`. Each
distro builds its own `boot.img` (kernel + Halium ramdisk) with
`halium/scripts/mkbootimg-halium.sh`; `vendor_boot` stays stock and supplies the
DTB, the board command line, first-stage modules and recovery. The layout
values live in `halium/boot-layout.env`. The image must fit the 64 MiB partition.

Shared kernel options are compiled in through `CONFIG_CMDLINE`; only
distro specific options go into the `boot.img` command line.

If the bootloader ignores the v4 boot command line, append to the stock
command lines instead:

```
scripts/repack-boot.sh -s stock_boot.img -k Image.gz -r ramdisk.lz4 -a "console=tty0 ..." -o boot.img
scripts/repack-vendor-boot.sh -s stock_vendor_boot.img -r recovery.cpio.lz4 -a "console=tty0 ..." -o vendor_boot.img
```

`-a "ARGS"` appends to the existing command line. Use
`halium/scripts/stock-boot-info.sh` to read the stock values locally.

## Prerequisites

- Unlocked bootloader, a complete stock backup (`scripts/extract-stock-images.sh`,
  boot, vendor_boot, vbmeta, dtbo, and nvdata/nvram/proinfo/seccfg/md1img backups).
- Virtual A/B must be in a settled state:
  `fastboot getvar snapshot-update-status` has to report `none` before flashing.
  A pending merge makes the slots and `super` inconsistent.
- vbmeta with verification disabled on both slots (the Halium boot image is unsigned).
- Never flash or erase `vendor_boot`, `dtbo`, `super`, `vendor*`, `nvram`, `nvdata`,
  `proinfo`, `seccfg` or `md*` as part of a Halium install. Do not format `nvdata` or `protect*`.

## KMI (module compatibility)

The stock vendor modules (loaded by the Android vendor init in the container)
must load into our kernel. Their symbol CRCs have to match the kernel build.
Halium needs options (`SYSVIPC`, `PID_NS`, `USER_NS`, ...) that can change
struct layouts and therefore CRCs.

```
halium/scripts/check-kmi.sh --symvers g73open/Module.symvers halium/Module.symvers
halium/scripts/check-kmi.sh --modules stock-vendor_dlkm/lib/modules --symvers halium/Module.symvers
```

The first form compares two kernel builds, the second compares the stock
`.ko` files (their `__versions` section) with our Module.symvers. Both print a
markdown report; `--strict` makes CRC differences an error. `Module.symvers`
lines are `0xCRC<TAB>symbol<TAB>module<TAB>export_type[<TAB>namespace]`.
"Missing" symbols in the modules report may be exported by another module.

If the report shows drift, the fallback is to ship our own module set, built
from the same tree, in a repacked `vendor_boot` ramdisk. This is decided after
the first CI report.

## Image checks

`halium/scripts/check-image-blobs.sh <image>` (as root) mounts an ext4, sparse
or Droidian LVM userdata image read-only and fails if `/usr/lib/firmware` or
`/lib/firmware` contain anything but `regulatory.db*`, or if the dpkg status
lists a `Section: non-free*` package. It always detaches loop devices, the
volume group and the mount on exit.

## Debugging

- Droidian/Ubuntu Touch initramfs debug shell over USB: `telnet 192.168.2.15`
  (appears shortly after the USB gadget comes up).
- After a crash or reboot, read the previous kernel log from pstore:
  `cat /sys/fs/pstore/console-ramoops-0` (needs `PSTORE_RAM`, enabled in `halium.config`).
- `fastboot boot boot.img` tests an image without flashing it.
- Wi-Fi: check `journalctl -u devonf-wlan-enable` and that `/dev/wmtWifi` exists.

## Pitfalls

- KMI drift (see above); firmware path timing (`devonf-firmware-path.service`).
- Virtual A/B merge state; restoring vbmeta on both slots when rolling back.
- The bootloader may ignore the v4 boot command line (use the `-a` fallbacks).
- BTI is disabled and SELinux is off (`selinux=0`) for Halium.
- The radio HAL may be AIDL rather than HIDL; PowerVR GPU quirks under libhybris;
  off-mode charging; release assets must stay below 2 GiB.

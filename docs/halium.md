# Halium based ports (shared notes)

Droidian and Ubuntu Touch use the same kernel (`kernel/build-kernel.sh -H`,
CI flavor `halium`) and the shared tooling in [`halium/`](../halium/README.md).
Both are untested on hardware. Expect iterations before anything boots.

## Boot layout

The stock boot is a header v4 `boot.img` plus a `vendor_boot.img`. Each
distro builds its own `boot.img` (kernel + Halium ramdisk) with
`halium/scripts/mkbootimg-halium.sh`. `vendor_boot` supplies the DTB, the board
command line, the first-stage modules and recovery; it is your own stock image
with only its kernel modules swapped for ours
(`halium/scripts/vendor-boot-modules.sh`, see KMI below). The layout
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
- Never flash or erase `dtbo`, `super`, `vendor*`, `nvram`, `nvdata`,
  `proinfo`, `seccfg` or `md*` as part of a Halium install. `vendor_boot` is only
  ever flashed with the image you repacked from your own stock one
  (`vendor-boot-modules.sh`, below). Do not format `nvdata` or `protect*`.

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

The first CI report (default against `halium` build) showed 10944 of 17949
exported symbol CRCs changed: the Halium options change `task_struct` and
friends, so the **stock vendor modules do not load** on the Halium kernel. The
fallback is therefore in place: we ship our own module set, built from the same
tree.

- `kernel/build-kernel.sh -V` (CI flavor `halium`) also builds the out-of-tree
  Motorola/MediaTek modules (touch, backlight, Wi-Fi, Bluetooth, and best
  effort GPS and GPU) next to the in-tree ones and runs `depmod`.
  `devonf-kernel-modules.tar.xz` holds all of it; `dist/vendor-modules.txt`
  (artifact file `devonf-kernel-vendor-modules.txt`) lists which groups were built
  or failed.
- Second stage (Android vendor init in the container): the modules are in
  `/lib/modules/<release>` of the Droidian kernel package or the Ubuntu Touch
  root filesystem. `devonf-vendor-modules.service` (from `halium/common/`) runs
  before `lxc@android.service` and `modprobe`s every module of the stock
  `modules.load` of the vendor partitions, in that order, from our tree. Android's
  `modprobe` then finds them already loaded (`EEXIST` counts as success in
  libmodprobe); modules we do not ship are logged and skipped. udev on the Linux
  side loads the in-tree ones by modalias anyway.
- First stage (the ramdisk of `vendor_boot`): run this on your own stock image
  and flash the result (the stock `vendor_boot` is firmware, so CI cannot do it):

  ```
  halium/scripts/vendor-boot-modules.sh stock/vendor_boot.img devonf-kernel-modules.tar.xz vendor_boot-halium.img
  ```

  Every stock `.ko` in the vendor ramdisk's `lib/modules` is replaced by ours
  with the same name. Stock modules we do not have are dropped from
  `modules.load*` and printed, dependencies we have but the stock set lacks are
  copied in, and `modules.dep` is regenerated in the stock path format from our
  `modules.dep`. DTB, command lines, the ramdisk table and all other content are
  kept. The tool never overwrites its input.

Modules built from this tree only match this exact kernel build: always flash
the `vendor_boot` that goes with the `boot.img` of the same CI run.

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

## Vendor ueventd permissions (udev rules)

On Droidian and Ubuntu Touch the Android container runs on the HOST's `/dev`,
which the host udev creates. The vendor `ueventd.rc`, which on Android sets the
owner, group and mode of the device nodes and of some sysfs attributes, is
therefore never applied, and the vendor HALs (camera, torch, vibrator, lights,
fingerprint, NFC, GPS, audio) fail to open their nodes. Droidian's generic
adaptation converts the files once into a persistent rules file;
`devonf-ueventd-rules.service` does it at every boot instead, so that an OTA
that changes the vendor partition is followed automatically and nothing is
written persistently.

- Input (later files override earlier ones): `system/etc/ueventd.rc`,
  `ueventd.rc`, then `vendor/etc/ueventd.rc`, `vendor/ueventd.rc`, then the
  `odm` equivalents, under `/`, `/android` (and `/var/lib/lxc/android/rootfs`
  for system). The files are untrusted: every field is validated and invalid
  lines are counted and skipped.
- `/dev/<path> <mode> <user> <group>` becomes
  `ENV{DEVNAME}=="/dev/<path>", ACTION!="remove", OWNER=…, GROUP=…, MODE=…`
  (DEVNAME, not KERNEL, because nodes such as `/dev/snd/*` or
  `/dev/dma_heap/*` live in subdirectories; `ACTION!="remove"` so the rules
  also apply to later `change` events). `/dev/block/by-name` style symlink
  paths are skipped. The same owner, group and mode are applied directly to
  the matching device nodes that already exist (character and block devices
  only, never symlinks), so no global `udevadm trigger` is needed: replaying
  change events for every device would disturb network, battery and block
  devices.
- `/sys/<path> <attr> <mode> <user> <group>` (for example the vibrator
  `activate` attribute) cannot be expressed as a rule for a path glob, so the
  script expands the glob and runs `chown`/`chmod` itself.
- Name mapping follows Droidian's android-base-passwd: Android users keep
  their names; Android groups are prefixed `android_`, except `root`, `system`
  and `radio`, because Debian already has groups such as `audio` or `video`
  with other GIDs. A user or group that does not exist maps to `root`.
- Output: `/run/udev/rules.d/70-devonf-ueventd.rules`, followed by
  `udevadm control --reload` so that nodes created later (modules loaded
  after boot) match. Never fatal.

Inspect with `cat /run/udev/rules.d/70-devonf-ueventd.rules`,
`journalctl -u devonf-ueventd-rules` (one line summary: files, rules, device
nodes, sysfs entries, skipped lines) and `udevadm info /dev/<node>`; `ls -l` shows the
resulting owner and mode. This is untested on hardware.

## Pitfalls

- Module/kernel mismatch (flash the matching `boot` and repacked `vendor_boot`, see KMI above); firmware path timing (`devonf-firmware-path.service`).
- Virtual A/B merge state; restoring vbmeta on both slots when rolling back.
- Optional vendor module groups (GPS, GPU) may fail to build; check `vendor-modules.txt`.
- The bootloader may ignore the v4 boot command line (use the `-a` fallbacks).
- BTI is disabled and SELinux is off (`selinux=0`) for Halium.
- The radio HAL may be AIDL rather than HIDL; PowerVR GPU quirks under libhybris;
  off-mode charging; release assets must stay below 2 GiB.

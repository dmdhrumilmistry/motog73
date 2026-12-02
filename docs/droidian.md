# Droidian (Halium 14, API 34)

Droidian (Debian trixie with Phosh) on the moto g73 5G, built from open
sources only. **Nothing here has been tested on hardware.** Expect several
iterations before it boots. Background shared with Ubuntu Touch:
[halium.md](halium.md).

How it fits together:

- The kernel is the shared `halium` flavor of [kernel.md](kernel.md)
  (artifact `devonf-kernel-halium`).
- Droidian runs the **stock Android 14 vendor** in an LXC container (libhybris
  / Halium), so `super`, `vendor_boot` and `dtbo` stay untouched.
- The root file system is an LVM volume group (`droidian`) inside `userdata`,
  so installing Droidian erases the Android data.
- No proprietary blobs are built or shipped. Firmware and HALs come from your
  own device's vendor partitions at run time. CI fails an image that contains
  firmware files or non-free packages (`halium/scripts/check-image-blobs.sh`).

No official Droidian API 34 device exists yet. The port uses Droidian's
`adaptation-hybris-api34-phone-dual-sim` from the trixie archive.

## Status

| Area | Expectation |
|---|---|
| Boot to initramfs, USB networking | likely after a few iterations |
| Display, GPU (PowerVR BXM via libhybris) | medium to low |
| Touch | likely |
| Wi-Fi | likely (needs `/dev/wmtWifi`, see `devonf-wlan-enable.service`) |
| Bluetooth | medium |
| Calls, SMS, mobile data | medium (radio HAL may be AIDL, see below) |
| VoLTE | low |
| Audio | medium |
| Camera | medium to low |
| GPS | medium |
| Fingerprint | low to medium |
| Sensors | medium |
| Suspend | low |

## What gets built

| Piece | Where | Output |
|---|---|---|
| Kernel `.debs` | `droidian/linux-android-motorola-devonf/` | `linux-image-<release>`, `linux-bootimage-<release>` (header v4 `boot.img` with Halium's generic initramfs, empty `vbmeta.img`, flash-bootimage config) and the two "latest" metapackages |
| Adaptation `.debs` | `droidian/adaptation-motorola-devonf/` | `adaptation-motorola-devonf`, `adaptation-motorola-devonf-configs` (Phosh scale, oFono binder settings, the shared files of `halium/common/`) |
| Device entry | `droidian/images/community_devices.yml` | `motorola_devonf`: API 34, phosh, phone, `use_internal_repository: true` |
| Image | `droidian/ci/build-image.sh` | `droidian-UNOFFICIAL-phosh-phone-motorola_devonf-api34-arm64-next_<date>.zip`, `boot.img`, `vbmeta.img`, `SHA256SUMS` |

The kernel package follows `droidian/linux-packaging-snippets` (same variable
names in `debian/kernel-info.mk`) but packages a **prebuilt** kernel instead of
building one, and builds no `vendor_boot`, `dtbo` or headers package.

### CI

`.github/workflows/droidian.yml` (manual, or called from `build.yml`) on
`ubuntu-24.04-arm` runners:

1. `kernel`: builds the `halium` kernel through `kernel.yml`. Skipped when the
   input `kernel_artifact` names an existing artifact (optionally from another
   run via `kernel_run_id`).
2. `kernel-debs`: downloads the artifact and runs `droidian/ci/build-kernel-debs.sh`
   in `quay.io/droidian/build-essential:trixie-arm64`.
3. `adaptation-debs`: runs `droidian/ci/build-adaptation-debs.sh` in the same
   container (independent of the kernel).
4. `image`: runs `droidian/ci/build-image.sh`. It clones
   `droidian-images` at a pinned commit, adds the device entry and the `.debs`
   as a flat apt repository (`apt/`), runs `generate_device_recipe.py
   motorola_devonf arm64 phosh phone 34` and `debos --disable-fakemachine` in
   `quay.io/droidian/rootfs-builder:next-arm64` (flags as in the upstream
   workflow), checks the image for blobs and uploads the artifact
   `devonf-droidian`.

The optional input `bootimage_patch_level` (`YYYY-MM`) sets the boot image
`os_patch_level`; it is empty by default. Pinned upstream revisions and
container tags are in `droidian/ci/pins.env`.

### Local build

On an arm64 Linux machine with docker (the scripts use the same containers as
CI; paths must be inside the repository):

```
droidian/ci/build-kernel-debs.sh <dir with the devonf-kernel-halium files> droidian/work/kernel-debs
droidian/ci/build-adaptation-debs.sh droidian/work/adaptation-debs
mkdir -p droidian/work/debs && cp droidian/work/*-debs/*.deb droidian/work/debs/
droidian/ci/build-image.sh droidian/work/debs droidian/work/out    # needs sudo for the blob check
```

`build-image.sh` also needs `git dpkg-dev apt-utils android-sdk-libsparse-utils
lvm2 unzip`. `droidian/work/` is git-ignored. Your device's boot image patch
level can be put into `droidian/linux-android-motorola-devonf/debian/kernel-info.local.mk`
(git-ignored) or passed as `DROIDIAN_BOOTIMAGE_PATCH_LEVEL=2025-01`. Never
commit values read from your own device.

## Install

Prerequisites ([halium.md](halium.md)): unlocked bootloader, a complete stock
backup (`scripts/extract-stock-images.sh`), both slots on the same Android
version.

1. Check that Virtual A/B is settled; it must print `none`:

   ```
   fastboot getvar snapshot-update-status
   ```

2. Unpack the `droidian-*.zip` and flash. `./flash_all.sh` from the zip does
   the following (it checks `fastboot getvar product` against `devonf`):

   ```
   fastboot flash boot_a  boot.img
   fastboot flash boot_b  boot.img
   fastboot flash vbmeta_a vbmeta.img     # empty vbmeta: verification off
   fastboot flash vbmeta_b vbmeta.img
   fastboot flash userdata userdata.img   # erases all Android data
   fastboot reboot
   ```

   Do **not** flash or erase `vendor_boot`, `dtbo`, `super`, `vendor*`,
   `nvram`, `nvdata`, `proinfo`, `seccfg` or `md*`.

3. The first boot resizes the LVM volume, which takes a while.

Log in over USB networking:

```
ssh droidian@10.15.19.82
```

The default password is `1234`. **Change it** (`passwd`). The Phosh unlock
code is the same default.

## Debugging and fallbacks

- Initramfs debug shell: `telnet 192.168.2.15` shortly after the USB gadget
  appears. Previous kernel log after a crash: `/sys/fs/pstore/console-ramoops-0`.
- `fastboot boot boot.img` tests an image without flashing it.
- Kernel does not boot or the board command line is ignored: see the
  `repack-boot.sh -a` / `repack-vendor-boot.sh -a` fallbacks in
  [halium.md](halium.md).
- Vendor modules do not load: compare symbol CRCs with
  `halium/scripts/check-kmi.sh` (KMI section of [halium.md](halium.md)).
- Container: `systemctl status lxc@android`, `lxc-info -n android`,
  `journalctl -u lxc@android`.
- Wi-Fi: `journalctl -u devonf-wlan-enable` and `ls /dev/wmtWifi`.
- Modem: oFono needs the right radio HAL. `/etc/ofono/binder.d/devonf.conf`
  assumes the HIDL `IRadio` 1.6 (`radioInterface = 1.6`); if the vendor only
  has the AIDL radio HAL, use the commented AIDL variant. Verify with
  `lshal | grep radio` inside the container.
- Kernel upgrades inside Droidian are flashed by `flash-bootimage` and only if
  `getprop ro.product.vendor.manufacturer` / `ro.product.vendor.model` equal
  `motorola` / `moto g73 5G` (guesses, see `debian/kernel-info.mk`). Fix the
  values for your device if flashing is refused.

## Rollback to stock

Droidian reformats userdata, so a rollback needs a data wipe:

```
fastboot flash boot_a  stock-boot.img
fastboot flash boot_b  stock-boot.img
fastboot flash vbmeta_a stock-vbmeta.img
fastboot flash vbmeta_b stock-vbmeta.img
fastboot -w
fastboot reboot
```

Use your own backups of `boot` and `vbmeta` (both slots). A full restore is in
[restore-stock.md](restore-stock.md).

## Unverified values

Marked "verify on device" in the sources:

- `FLASH_INFO_MODEL`, `FLASH_INFO_DEVICE_IDS` (`devonf`) in `kernel-info.mk`.
- Phosh scale 2.5 in `etc/phosh/phoc.ini`.
- oFono `radioInterface = 1.6`.
- Whether the bootloader honours the header v4 boot command line.
- `KERNEL_BASE_VERSION = 5.10.240` must be a prefix of the built kernel's
  release; the package build fails otherwise.

## Deviations from upstream Droidian

- The kernel package installs an empty `/lib/modules/<release>` only: the
  vendor modules come from the Android vendor partition.
- No `vendor_boot`, `dtbo` or recovery image, no headers package.
- Images are built with `rootfs-builder:next-arm64`, as the upstream workflow
  at the pinned `droidian-images` commit does, and the device entry lives in
  `community_devices.yml` so the result is an UNOFFICIAL image.
- Container tags are not pinned by digest (quay.io drops old manifests); the
  `droidian-images` commit and its submodule revisions are pinned and checked.
- Licenses: the kernel is GPL-2.0, the packaging Apache-2.0
  (`debian/rules` re-implements parts of `kernel-snippet.mk`, BSD-3-clause,
  see `debian/copyright`).

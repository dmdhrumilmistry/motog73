# Ubuntu Touch on the moto g73 5G (Halium 14)

This is a **bring-up port** of [Ubuntu Touch](https://ubports.com) 24.04-2.x on
Halium 14 (Android 14 GSI container), using Motorola's own 5.10 kernel.

**Nothing here has been tested on real hardware.** Expect several iterations
before it boots. Read [`halium.md`](halium.md) first: it explains the boot
layout, the Virtual A/B prerequisites and the KMI (module compatibility) risk
that both Halium ports share.

## What the build produces

| File | Contents |
| :--- | :--- |
| `boot.img` | Header v4 boot image: the shared `halium` kernel and the Halium `initrd.img-touch-arm64` ramdisk. No DTB, vendor_boot or dtbo: your `vendor_boot` (stock, with our modules, see Install) supplies them. Command line: `systempart=/dev/mapper/system security=apparmor apparmor=1`. |
| `vbmeta-disabled.img` | An AVB vbmeta image with verification disabled (flags 2). |
| `ubuntu.img.zst` | The Ubuntu Touch root filesystem as a raw ext4 image (3584 MB, 4096 byte sectors), zstd compressed. It is flashed to `system_a` inside `super`. |
| `device_devonf.tar.xz` | The device tarball (boot image, overlay, shared device files and our kernel modules in `/lib/modules/<release>`) that the upstream tools merge into the root filesystem. |
| `SHA256SUMS` | Checksums of the files above. |

The files come from the GitHub Actions workflow `Ubuntu Touch build`
(artifact `devonf-ubuntu-touch`), or locally from
`ubuntu-touch/build.sh --kernel-dir DIR --out DIR --rootfs` with the kernel
artifact `devonf-kernel-halium` in `DIR`. The image contains no firmware: CI
runs `halium/scripts/check-image-blobs.sh` and fails on any firmware file
other than `regulatory.db*` or any `non-free` package. Wi-Fi and other
firmware are read from your own stock `vendor` partition at run time.

## Install

Requirements: unlocked bootloader, a complete stock backup (see
[`halium.md`](halium.md#prerequisites)), `fastboot` from a recent platform-tools.

```sh
sha256sum -c SHA256SUMS                  # verify the downloads first
unzstd ubuntu.img.zst                    # produces ubuntu.img (3.5 GiB)

# The stock vendor modules do not load on this kernel (docs/halium.md, KMI).
# Put our modules (devonf-kernel-modules.tar.xz of the SAME CI run, artifact
# devonf-kernel-halium) into a copy of YOUR OWN stock vendor_boot:
halium/scripts/vendor-boot-modules.sh stock-vendor_boot.img devonf-kernel-modules.tar.xz vendor_boot-halium.img

# The phone must be in the bootloader. This must print "none":
fastboot getvar snapshot-update-status

fastboot flash boot_a boot.img
fastboot flash boot_b boot.img
fastboot flash vbmeta_a vbmeta-disabled.img
fastboot flash vbmeta_b vbmeta-disabled.img
fastboot flash vendor_boot_a vendor_boot-halium.img
fastboot flash vendor_boot_b vendor_boot-halium.img

fastboot reboot fastboot                 # userspace fastboot (fastbootd)
fastboot delete-logical-partition product_a
fastboot delete-logical-partition system_ext_a
# Only if space is still missing (also remove leftover snapshot partitions
# such as system_a-cow, product_a-cow):
#   fastboot delete-logical-partition product_b
#   fastboot delete-logical-partition system_ext_b
fastboot flash system_a ubuntu.img
fastboot set_active a

fastboot reboot bootloader
fastboot format:ext4 userdata            # or: fastboot -w
fastboot reboot
```

Never flash or erase `dtbo`, `super` as a whole, `vendor*` (other than the
repacked `vendor_boot` above), `nvram`, `nvdata`, `proinfo`, `seccfg` or `md*`. The Halium container runs the
stock `vendor` partition from `super`, so it must stay intact.

To test a boot image without flashing it: `fastboot boot boot.img`.

## First boot and debugging

- The initramfs opens a debug shell over USB: `telnet 192.168.2.15`.
- The Ubuntu Touch rootfs built by the upstream "fake OTA" tooling is a
  **development image**: it starts `sshd` with password login and empty
  passwords allowed and disables secure adbd. USB networking uses
  `10.15.19.82` (`ssh phablet@10.15.19.82`). Do not connect such an image to
  an untrusted network, and set a password early (`passwd`).
- After a crash, read the previous kernel log: `cat /sys/fs/pstore/console-ramoops-0`.
- Vendor modules: `journalctl -u devonf-vendor-modules`; the kernel, the rootfs
  modules and the repacked `vendor_boot` must come from the same CI run.
- Wi-Fi: `journalctl -u devonf-wlan-enable`. Firmware path:
  `journalctl -u devonf-firmware-path`.
- If the initramfs cannot find the root filesystem, try adding
  `systempart=/dev/mapper/system_a`: the ramdisk appends the A/B slot suffix
  only when it finds `androidboot.slot_suffix=` on `/proc/cmdline`, and a
  header v4 bootloader may pass it through bootconfig instead
  (see the fallbacks in [`halium.md`](halium.md)).

## Rollback

Return to stock with the full restore described in
[`restore-stock.md`](restore-stock.md) (`scripts/flash.sh restore <firmware-dir>`).
It restores `boot`, `vendor_boot` (replacing the repacked one), `vbmeta*` and `super` on both slots. Flashing
only the stock `boot`/`vbmeta` is not enough: `system_a` and the deleted
`product_a`/`system_ext_a` logical partitions are gone from `super`.

## Device configuration

Files in [`ubuntu-touch/overlay/system`](../ubuntu-touch/overlay/system):

- `etc/deviceinfo/devices/devonf.yaml`: phone profile (GridUnit 20, binder oFono,
  no IMS, no filesystem encryption).
- `etc/gbinder.conf`: `ApiLevel = 34`.
- `etc/ofono/binder.d/mtk.conf`, `etc/ofono/ril_subscription.d/mtk.conf`:
  dual-SIM MediaTek setup with `extPlugin = mtk`, copied from the Volla Phone X23
  port. `radioInterface 1.6` is a guess; the radio HAL may be AIDL.
- `etc/environment.d/hybris-ld-path.conf`, `etc/default/usb-moded.d/`,
  `etc/ubuntu-touch-session.d/android.conf`.

The shared `halium/common/` files (Wi-Fi enable, firmware path, vendor module
loading, mark boot successful, NetworkManager) are added by `build.sh` and enabled in the image.
The vendor `ueventd.rc` permissions are applied the same way as on Droidian:
`devonf-ueventd-rules.service` generates `/run/udev/rules.d/70-devonf-ueventd.rules`
at every boot (see [halium.md](halium.md)).
The Bluetooth address is provided the same way as on Droidian:
`/usr/bin/droid/droid-get-bt-address.sh` (run by bluebinder's
`bluebinder_post.sh`) writes `/var/lib/bluetooth/board-address` from the
MediaTek nvdata. Check `cat /var/lib/bluetooth/board-address` and
`journalctl -u bluebinder`. Untested on hardware.

`deviceinfo` follows the upstream
[halium-generic-adaptation-build-tools](https://gitlab.com/ubports/porting/community-ports/halium-generic-adaptation-build-tools)
format; its kernel fields are documentation for a future upstream submission,
CI uses the prebuilt kernel.

## Status

| Feature | Expectation | Notes |
| :--- | :--- | :--- |
| Boot, USB networking | Likely after iterations | Depends on KMI and the bootloader taking the v4 command line |
| Display / GPU (PowerVR via libhybris) | Medium to low | |
| Touch, Wi-Fi | Likely | Wi-Fi needs `wlan_drv` from our module set (loaded by `devonf-vendor-modules` or the vendor init) |
| Bluetooth | Medium | |
| Calls, SMS, mobile data | Medium | oFono binder plugin; HAL version unverified |
| VoLTE / IMS | Low | `OfonoImplementsIms: false` |
| Audio | Medium | |
| Camera | Medium to low | |
| GPS | Medium | |
| Fingerprint | Low to medium | |
| Sensors | Medium | |
| Suspend | Low | |

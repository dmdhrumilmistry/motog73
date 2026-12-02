# Linux on the moto g73 5G (postmarketOS port)

This is a **bring-up port** of [postmarketOS](https://postmarketos.org)
(Alpine-based mobile Linux). It runs a regular GNU/Linux userspace (Phosh,
Plasma Mobile, SXMO or console-only) on Motorola's own 5.10 kernel.

**Nothing here has been tested on real hardware.** Everything below describes
intent, not verified behavior.

The packages are in [`linux/postmarketos`](../linux/postmarketos):

| Package | Contents |
| :--- | :--- |
| `linux-motorola-devonf` | Kernel from Motorola's source tag `MMI-U1TNS34.82-12-7-26` with [`kernel/configs/postmarketos.config`](../kernel/configs/postmarketos.config) merged in. Also builds the SoC DTB `mediatek/mt6855.dtb` from source. |
| `device-motorola-devonf` | `deviceinfo` (boot header v4 layout, flash offsets, partitions), `kernel-cmdline.conf`, the initramfs module list, an open-source WMT launcher (`mtk-wmt-launcher.c`) and the systemd units that start Wi-Fi and Bluetooth. |

The kernel package also builds the Motorola and MediaTek out-of-tree drivers
from the same source tag: Novatek touch (`nova_0flash_mmi_v2`), display bias
and backlight (`ocp2138`, `ktd3136_bl`, `leds_aw99703`) and the connectivity
stack (`wmt_drv`, `connfem`, `wmt_chrdev_wifi`, `wlan_drv_gen4m_6855`,
`bt_drv_connac1x`). They go into `/lib/modules/<release>/extra`.

## Firmware: read from your phone, never shipped

This repository and the images it builds contain **no firmware**. CI fails
the build if a firmware file ends up in the rootfs.

At boot, `devonf-stock-partitions.service` maps the stock `vendor` partition
out of `super`, mounts it **read-only** at `/run/stock/vendor`, and points the
kernel firmware loader at `/run/stock/vendor/firmware`. The Wi-Fi, Bluetooth
and touch drivers then load the firmware that is already on your phone. The
`nvdata` partition (Wi-Fi calibration and MAC address) is mounted read-only
with `noload` at `/run/stock/nvdata`. Nothing is ever written to `super`,
`nvdata`, `nvram` or `persist`.

So **keep the stock `super` partition**: flash only `boot`, `vendor_boot` and
`userdata`.

## Status

**Nothing here has been confirmed on real hardware yet.** The "Implemented"
column says what the image tries to do; the last column says how to check it.

| Feature | Implemented | How to check |
| :--- | :--- | :--- |
| Boot, USB networking, SSH | Yes | `ssh user@172.16.42.1` |
| Display (MediaTek DRM, Tianma NT36672C panel) | Panel, display bias and backlight modules in the initramfs | Text console or UI on screen; `modetest -M mediatek` |
| Backlight | `ktd3136_bl` / `leds_aw99703` | `ls /sys/class/backlight`, write to `brightness` |
| Touchscreen | Novatek `nova_0flash_mmi_v2`, loaded after the stock vendor firmware is mounted | `evtest` |
| Storage (UFS), microSD | In-tree drivers | `lsblk` |
| USB gadget / OTG, Type-C | MUSB + MT6375 TCPC modules in the initramfs | USB networking works |
| Buttons | `mtk-pmic-keys`, `mtk-kpd` | `evtest` |
| Wi-Fi | WMT launcher + `wlan_drv_gen4m_6855` + stock firmware and NVRAM | `iw dev`, `iw dev wlan0 scan`, `nmcli dev wifi` |
| Bluetooth | `mtk-bt-vhci` bridges the MediaTek `/dev/stpbt` device to BlueZ as `hci0`; BD address from the stock nvdata partition | `bluetoothctl show`, `journalctl -u devonf-bluetooth`, `btmon`. Headset call audio (HFP/SCO) is not supported. |
| Battery / charging info | In-tree MT6375 charger; the fuel gauge uses MediaTek's GPL in-kernel algorithm (kernel patch 0002) instead of the closed-source daemon | `cat /sys/class/power_supply/battery/capacity`, `dmesg \| grep -i gauge` |
| Vibration | `devonf-vibrator` turns the vibrator into a force-feedback input device for feedbackd | `fbcli -E phone-incoming-call` |
| Sensors (accelerometer, light, proximity) | `devonf_hf_iio` kernel module exposes the SCP sensor hub to iio-sensor-proxy (experimental) | `devonf-hfm-dump`, `monitor-sensor` |
| Flashlight | Command-line only (`devonf-torch on\|off`); no UI toggle | `devonf-torch on` |
| Notification LED | No (the phone most likely has none) | |
| Audio | Best effort: in-tree MT6855/MT6369 drivers, AW87xxx speaker amplifiers with their tuning file read from the stock vendor partition, and an ALSA UCM profile derived from the kernel sources. Routing is unverified, so the speaker may stay silent until it is tuned on hardware. No call audio. | `aplay -l`, `speaker-test -c2`, then send the output of `devonf-audio-dump` |
| GPU acceleration | No. The IMG BXM GPU has no open-source userspace driver for this kernel; rendering is done in software. | |
| Modem (calls, SMS, data), camera, fingerprint, GPS | No. These need proprietary Android HALs. Use the experimental [Droidian](droidian.md) or [Ubuntu Touch](ubuntu-touch.md) ports, which run the stock Android parts in a container. | |

## Build and flash

You need [pmbootstrap](https://wiki.postmarketos.org/wiki/Pmbootstrap) and an
[unlocked bootloader](unlock-bootloader.md).

```sh
pmbootstrap init                      # pick any device for now, e.g. qemu-aarch64

# Copy both packages into your pmaports checkout and update checksums
linux/postmarketos/pmaports-import.sh --build

pmbootstrap init                      # vendor: motorola, device: devonf, UI: e.g. console or phosh
pmbootstrap install                   # builds the kernel if needed (needs ~30 GB and time)

adb reboot bootloader
scripts/flash.sh check
pmbootstrap flasher flash_rootfs      # writes the rootfs to userdata (wipes Android data)
pmbootstrap flasher flash_kernel      # writes boot + vendor_boot for the active slot
fastboot reboot
```

Usage of the helper:

```
pmaports-import.sh [--pmaports DIR] [--category downstream] [--force] [--dry-run] [--build] [--install] [--kconfig-check]
```

It copies both package directories into the pmaports checkout (default `DIR`
from `pmbootstrap config aports`), runs `pmbootstrap checksum` for both
packages, and optionally runs the kconfig check, builds, or installs. Use
`--dry-run` first to see what it would do.

Manual alternative:

```sh
PMAPORTS="$(pmbootstrap config aports)"
mkdir -p "$PMAPORTS/device/downstream"
cp -r linux/postmarketos/device-motorola-devonf "$PMAPORTS/device/downstream/"
cp -r linux/postmarketos/linux-motorola-devonf  "$PMAPORTS/device/downstream/"
pmbootstrap checksum device-motorola-devonf linux-motorola-devonf
```

Packages belong in the `device/downstream` category (vendor/downstream
kernels), not `device/testing`.

Then connect over USB networking:

```sh
ssh user@172.16.42.1
```

## Prebuilt image (from CI)

Once a release exists (none yet, and untested on hardware), download from the
[Releases page](https://github.com/dmdhrumilmistry/motog73/releases)
`devonf-pmos-<ui>-rootfs.img.xz` (default UI `console`), `devonf-pmos-boot.img`
and, if present, `devonf-pmos-vendor_boot.img`. Check them with
`sha256sum -c SHA256SUMS`, then:

```sh
unxz devonf-pmos-console-rootfs.img.xz
adb reboot bootloader
scripts/flash.sh check
fastboot flash userdata devonf-pmos-console-rootfs.img   # wipes Android data
fastboot flash boot devonf-pmos-boot.img
fastboot flash vendor_boot devonf-pmos-vendor_boot.img   # only if the file exists
fastboot reboot
```

Flashing `vendor_boot` replaces your stock one; keep your stock images
(see [Going back to Android](#going-back-to-android)).

The default login is `user` / `147147`. **Change it right after first boot**
(`passwd`), and do not expose SSH before that.

To reproduce the CI build locally, run
`linux/postmarketos/ci-build.sh <ui> <outdir>` (see
[ci.md](ci.md)).

## Testing on hardware

Please report results with the "Device report" issue template. Remove serial
numbers, MAC addresses, IMEI and Wi-Fi network names from logs before sharing.

1. **Back up first.** Keep your stock `boot.img`, `vendor_boot.img` and
   `dtbo.img` (from `scripts/extract-stock-images.sh`).
2. Flash `boot`, `vendor_boot` and `userdata` as shown above. Leave `dtbo`,
   `super`, `vbmeta` and everything else stock.
3. **Does it boot?** Connect USB and run `ssh user@172.16.42.1`. If nothing
   appears, flash `devonf-pmos-vendor_boot-debug.img` instead and try
   `telnet 172.16.42.1` to reach the initramfs debug shell.
4. **Logs** (over SSH, as root):

   ```sh
   dmesg > dmesg.txt
   journalctl -b > journal.txt
   systemctl status 'devonf-*'
   ls /sys/fs/pstore     # kernel log of the previous boot, if it crashed
   ```

5. **Display:** `modetest -M mediatek` (lists connectors and modes) and
   `ls /sys/class/backlight`.
6. **Touch and buttons:** `evtest`, then pick the touchscreen or key device.
7. **Wi-Fi:** `iw dev`, then `iw dev wlan0 scan | grep SSID`. Connect with
   `nmcli dev wifi connect <name> --ask`.
8. **Bluetooth:** `bluetoothctl show`, then `bluetoothctl scan on`.
   If the address looks wrong, compare it with Android's and set `BDADDR`
   or `BDADDR_ORDER=asis` in `/etc/default/devonf-bt`.
9. **Audio:** `aplay -l` and `speaker-test -c2 -t wav`. Then run
   `sudo devonf-audio-dump` and send the tarball privately: it contains
   configuration files from your phone and must never be committed here.
10. **Battery, vibration, sensors, flashlight:**
    `cat /sys/class/power_supply/battery/capacity`,
    `fbcli -E phone-incoming-call`, `sudo devonf-hfm-dump`,
    `monitor-sensor`, `sudo devonf-torch on`.
11. **Firmware source:** `ls /run/stock/vendor/firmware` and
   `cat /sys/module/firmware_class/parameters/path`.

If Wi-Fi does not start, the launcher log
(`journalctl -u devonf-wmt-launcher`) shows the detected A-die chip id. You
can force the firmware flavor with `FLAVOR=b` or `FLAVOR=c` in
`/etc/default/devonf-wmt`.

## Going back to Android

Flash the stock images back (or the full firmware, see
[restore-stock.md](restore-stock.md)):

```sh
fastboot flash boot stock/devonf/images/boot.img
fastboot flash vendor_boot stock/devonf/images/vendor_boot.img
fastboot -w
```

## Notes for porters

- The kernel package uses pmaports' `downstreamkernel_prepare` (which strips
  `-Werror` from the kernel Makefiles, so newer clang warnings do not break
  MediaTek drivers) and `downstreamkernel_package`. It is built with
  Alpine's `clang18` package (`LLVM=1`, `/usr/lib/llvm18/bin` on `PATH`):
  clang 23 from Alpine edge rejects a `double` passed to `printk` in the
  MediaTek display driver. The package also carries a one-line patch for
  that spot, so newer clang releases get further.
- `postmarketos.config` disables `CONFIG_WERROR`, LTO (`CONFIG_LTO_NONE`) and
  `CFI_CLANG`. That is acceptable because postmarketOS does not load the stock
  GKI vendor modules.
- The kernel command line lives in `kernel-cmdline.conf`, the pmaports
  convention, instead of `deviceinfo_kernel_cmdline`. Obsolete deviceinfo keys
  were removed.
- The SoC DTB `mediatek/mt6855.dtb` is built from source. The board overlay
  (`dtbo` partition) stays stock.
- There is no `soc-*` package: pmaports has nothing reusable for MT6855 (no
  `soc-mediatek-mt6855`, no Motorola MediaTek device).
- There is no firmware package, since this repository ships no proprietary
  blobs. A future one could follow `firmware-motorola-dubai`, pointing at a
  separate repository.
- Kernel messages go to `tty0` with a 4 MB log buffer (`log_buf_len=4M`).
  To debug the initramfs, flash `devonf-pmos-vendor_boot-debug.img`: its
  cmdline adds `pmos.debug-shell rd.info`, which starts the
  [initramfs debug shell](https://wiki.postmarketos.org/wiki/Inspecting_the_initramfs)
  (reach it with `telnet 172.16.42.1`) and verbose init logging. The debug
  shell is a root shell without a password, so do not leave it flashed.

## Upstreaming to pmaports

- [ ] The port boots on real hardware first.
- [ ] Check `maintainer=` in both APKBUILDs (abuild refuses to build without a valid name and email).
- [ ] `pmbootstrap checksum device-motorola-devonf linux-motorola-devonf`
- [ ] `pmbootstrap lint`
- [ ] Lint `deviceinfo` with `dint`.
- [ ] Commit subject `motorola-devonf: new device`, following pmaports
      `docs/merge-requests/commitstyle.md` ("manufacturer-codename: new
      device").
- [ ] Open a merge request on <https://gitlab.postmarketos.org/postmarketOS/pmaports>.

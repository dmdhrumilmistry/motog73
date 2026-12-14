# Shared Halium tooling

Files shared by the Droidian and Ubuntu Touch ports of the moto g73 5G.
See [docs/halium.md](../docs/halium.md) for the background and pitfalls.

| Path | Purpose |
|---|---|
| `boot-layout.env` | Header v4 boot image layout (offsets, page size, OS version, 64 MiB limit) |
| `scripts/mkbootimg-halium.sh` | Build a v4 `boot.img` from kernel + Halium ramdisk |
| `scripts/stock-boot-info.sh` | Read cmdlines / OS version from the stock images (local only) |
| `scripts/check-kmi.sh` | Compare Module.symvers CRCs, or stock modules against a kernel build |
| `scripts/vendor-boot-modules.sh` | Swap the modules in the vendor ramdisk of YOUR stock `vendor_boot.img` for ours and rewrite `modules.load*`/`modules.dep` (local only) |
| `scripts/check-image-blobs.sh` | Fail if an image contains firmware blobs or non-free packages (root) |
| `common/` | Files installed by both distros, laid out at their install paths |

## Scripts

```
mkbootimg-halium.sh -k Image.gz -r ramdisk(.gz|.lz4) -c "cmdline" -o boot.img [-e stock-info.env]
stock-boot-info.sh <stock boot.img> [<stock vendor_boot.img>] > stock-info.env
check-kmi.sh [--strict] --symvers A B
check-kmi.sh [--strict] --modules DIR --symvers B
vendor-boot-modules.sh <stock vendor_boot.img> <devonf-kernel-modules.tar.xz> <out vendor_boot.img>
check-image-blobs.sh <image>            # root; ext4, sparse or Droidian LVM userdata
```

`stock-info.env` and `*.local.env` hold the board command line of your own
device and must never be committed.

## common/

| File | Purpose |
|---|---|
| `usr/libexec/devonf-halium/wlan-enable.sh` + `devonf-wlan-enable.service` | Wait for `/dev/wmtWifi`, optional NVRAM write, power Wi-Fi on. Never fatal. NVRAM file is only used if `DEVONF_WIFI_NVRAM` is set in `/etc/default/devonf-halium` |
| `usr/libexec/devonf-halium/firmware-path.sh` + `devonf-firmware-path.service` | Point the firmware loader at `/vendor/firmware` |
| `usr/libexec/devonf-halium/vendor-modules.sh` + `devonf-vendor-modules.service` | Before `lxc@android.service`: `modprobe` every module of the stock `modules.load` (vendor partitions) from our own `/lib/modules/$(uname -r)`, so the Android vendor init finds them loaded. Missing modules are logged, never fatal |
| `usr/libexec/devonf-halium/ueventd-rules.sh` + `devonf-ueventd-rules.service` | Before `lxc@android.service`: turn the `ueventd.rc` files of system/vendor/odm into udev rules (`/run/udev/rules.d/70-devonf-ueventd.rules`) and apply the sysfs permissions, so the HALs can open their nodes on the host `/dev`. Invalid lines are skipped, never fatal |
| `usr/bin/droid/droid-get-bt-address.sh` | Run by bluebinder's `bluebinder_post.sh` before its own address lookup: read the Bluetooth address (first 6 bytes of `/mnt/vendor/nvdata/APCFG/APRDEB/BT_Addr`, host or through the Android container) after `vendor.service.nvram_init` is `Ready` (bounded wait, `DEVONF_BT_WAIT`), validate it and write `/var/lib/bluetooth/board-address`. Keeps an existing valid file. Never fatal |
| `usr/libexec/devonf-halium/mark-boot-successful.sh` + `devonf-mark-boot-successful.service` | `bootctl mark-boot-successful` inside the Android container, if present |
| `etc/NetworkManager/conf.d/devonf-unmanaged.conf` | Keep NetworkManager off `p2p0`, `ap0`, `wlan1` |

All of this is untested on hardware and has to be verified on a device.

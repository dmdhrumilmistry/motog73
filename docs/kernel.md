# Building the kernel from source

Motorola publishes the kernel for every g73 release. Build
`U1TNS34.82-12-7-26` matches tag `MMI-U1TNS34.82-12-7-26` in
[MotorolaMobilityLLC/kernel-mtk](https://github.com/MotorolaMobilityLLC/kernel-mtk).

## Quick build

```sh
kernel/fetch-clang.sh                             # AOSP clang r416183b (LLVM 12)
kernel/build-kernel.sh -c src/clang-r416183b      # stock config
kernel/build-kernel.sh -c src/clang-r416183b -g   # + G73 Open fragment
kernel/build-kernel.sh -c src/clang-r416183b -p   # + postmarketOS fragment
```

Output goes to `out/kernel/dist/`: `Image.gz`, `mt6855.dtb`, `modules/`,
`config` and `kernel.release`.

The script reproduces MediaTek's config logic (`scripts/gen_build_config.py`):

```
gki_defconfig
 + arch/arm64/configs/mgk_64_k510_defconfig
 + ext_config/moto-mgk_64_k510.config
 + ext_config/moto-mgk_64_k510-devonf.config
 [+ debug-*.config, kernel/configs/userdebug.config]   # -v userdebug
 [+ your fragments]                                     # -f / -g / -p
```

Options: `-k` writes the config only, `-f file` merges your own fragment,
`-v userdebug` adds Motorola's debug fragments, `-V` also builds the
out-of-tree vendor modules (below).

**Compiler:** the tree is written for AOSP clang 12. Newer clang releases
report extra warnings in MediaTek's drivers, and both GKI's `CONFIG_WERROR=y`
and several MediaTek driver Makefiles turn them into errors. A clang 18 build
of this tag (`make -k`) fails on six warnings: `implicit-int`,
`unused-but-set-variable`, `strict-prototypes`, `deprecated-non-prototype`,
`single-bit-bitfield-constant-conversion` and `bitwise-instead-of-logical`.

Use `fetch-clang.sh` (recommended), or pass `-W` to build with a newer host
clang. `-W` merges [`configs/no-werror.config`](../kernel/configs/no-werror.config)
and adds `-Wno-error=<warning>` for those six. It only changes compiler
flags, not the KMI.

**Memory:** the stock config uses full LTO. Linking `vmlinux` needs about
16 GB of RAM. On smaller machines pass `-L` to use ThinLTO
([`configs/thinlto.config`](../kernel/configs/thinlto.config)), which links
in parallel with much less memory. LTO mode does not change the module ABI,
and CFI stays on. The GitHub Actions builds use `-L`, because a free runner
has only 16 GB.

## Halium flavor (Droidian and Ubuntu Touch)

```sh
kernel/build-kernel.sh -c src/clang-r416183b -L -H
```

`-H` merges [`configs/halium.config`](../kernel/configs/halium.config) (the
options Droidian's and Ubuntu Touch's Halium container needs: SysV IPC,
namespaces, cgroups, squashfs, extra binder devices, AppArmor, VT, and a
`CONFIG_CMDLINE` with the shared boot options) and builds with an empty
`LOCALVERSION`. The CI flavor `halium` uploads the artifact
`devonf-kernel-halium`; other flavors upload `devonf-kernel`. Every build also
ships `Module.symvers` and `System.map` (in `dist/`).

**Out-of-tree vendor modules (`-V`):** the CI flavor `halium` passes `-V`. After
the kernel it clones, at the same tag, `motorola-kernel-modules` and the
MediaTek `vendor-mediatek-kernel_modules-*` repositories (shallow, from
`github.com/MotorolaMobilityLLC`, override with `VENDOR_REPO_BASE`) into
`$OUT/vendor-src`, builds them against the kernel output with the make
variables of the postmarketOS package, installs them with `INSTALL_MOD_DIR=extra`
into `dist/modules` and runs `depmod -b dist/modules <release>` (a warning if
`depmod` is missing). Required groups, which fail the build: touchscreen
(`nova_0flash_mmi_v2`), `ocp2138`, `ktd3136`, `aw99703`, and connectivity
(`common`, `connfem`, `wlan/adaptor`, `wlan/core/gen4m`, `bt/mt66xx/wmt`).
Best effort groups, which only print a warning when they fail: `gps`
(`gps_stp`, MT6855 uses the STP/WMT path) and `gpu` (the IMG DDK
`m1.15RTM26133109` and its `_TD` variant). `dist/vendor-modules.txt` lists
`built` or `failed` for every group. The pmOS-only `devonf/hf_iio` module is
not part of it. Needs `git`, network access and `kmod`.

**KMI compatibility:** the stock vendor modules must still load on this kernel.
Options that change struct layouts can change module CRCs and make the modules
fail to load with "disagrees about version of symbol". Compare
`Module.symvers` of a `halium` build with a `g73open` build (CRC column);
any difference in a symbol the stock modules use is a break. The first CI
report showed 10944 of 17949 CRCs changed, so the Halium flavor ships its own
module set (`-V`, see [halium.md](halium.md#kmi-module-compatibility)). Options in
`halium.config` that are new compared to the stock config and may affect
layouts: `SYSVIPC`, `IPC_NS`, `USER_NS`, `PID_NS`, `CGROUP_DEVICE`, `VT`,
`SECURITY_APPARMOR`, `SECURITY_PATH`. Options already enabled in the stock
config (`NAMESPACES`, `UTS_NS`, `NET_NS`, `MEMCG_KMEM`, `BLK_CGROUP`,
`CPUSETS`) do not change anything. `ARM64_BTI` is disabled to match the
Halium userspace; it does not change CRCs. `DEVPTS_MULTIPLE_INSTANCES` does
not exist in 5.10 and is left as a comment.

## Full source tree (with out-of-tree modules)

Wi-Fi, Bluetooth, GPS, GPU, touch and other Motorola drivers live in separate
repositories that carry the same tag. Sync them all with `repo`:

```sh
mkdir devonf-kernel && cd devonf-kernel
repo init -u https://github.com/dmdhrumilmistry/motog73 -b main \
     -m kernel/manifests/devonf-U1TNS34.82-12-7-26.xml
repo sync -c -j"$(nproc)"
```

Each module has its own Kbuild under `vendor/mediatek/kernel_modules/` and
`motorola/kernel/modules/`. Build them against your kernel output with
`make -C kernel-5.10 O=<out> M=<module dir> ...`.

## Prebuilt kernel (from CI)

Once a release exists (none yet, and untested on hardware), download
`devonf-kernel-Image.gz`, `devonf-kernel-mt6855.dtb`,
`devonf-kernel-modules.tar.xz` and `devonf-kernel.release` from the
[Releases page](https://github.com/dmdhrumilmistry/motog73/releases) and
verify them with `sha256sum -c SHA256SUMS`. The `Image.gz` goes into your own
stock `boot.img`; try it with `fastboot boot` before flashing anything:

```sh
scripts/repack-boot.sh -s stock/devonf/images/boot.img \
    -k devonf-kernel-Image.gz -o boot-ci.img
fastboot boot boot-ci.img
```

The modules tarball and DTB are for reference and for the TWRP and
postmarketOS builds. For the `halium` flavor the tarball also carries the
out-of-tree vendor modules and goes into the Droidian/Ubuntu Touch images and,
through `halium/scripts/vendor-boot-modules.sh`, into your `vendor_boot`.
See the warning on KMI compatibility above.

## Using a custom kernel on Android

Because of GKI, the stock `vendor_boot` and `vendor_dlkm` modules only load if
the kernel keeps the same KMI. Keep config changes small. The `g73open.config`
fragment only changes `LOCALVERSION`. To test a kernel:

```sh
# Put your Image.gz into the stock boot.img (keeps header v4, OS version, patch level)
scripts/repack-boot.sh -s stock/devonf/images/boot.img \
    -k out/kernel/dist/Image.gz -o out/kernel/boot-custom.img

fastboot boot out/kernel/boot-custom.img      # one-time test boot, if your bootloader allows it
scripts/flash.sh kernel out/kernel/boot-custom.img
```

The DTB/DTBO for the board overlay are generated by MediaTek's proprietary
DCT tool during Motorola's build, so keep using the stock `dtbo.img`.

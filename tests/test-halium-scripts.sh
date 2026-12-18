#!/usr/bin/env bash
#
# SPDX-License-Identifier: Apache-2.0
#
# Offline tests for halium/scripts using synthetic images only.
#
# shellcheck disable=SC2016  # backticks in grep patterns are literal markdown
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS="${TOOLS:-$ROOT/src/tools}"
export TOOLS
H="$ROOT/halium/scripts"
"$ROOT/scripts/fetch-tools.sh" --quiet
MKBOOTIMG=(python3 "$TOOLS/mkbootimg/mkbootimg.py")
UNPACK=(python3 "$TOOLS/mkbootimg/unpack_bootimg.py")

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
cd "$T"

pass=0
ok()   { echo "PASS: $*"; pass=$((pass + 1)); }
fail() { echo "FAIL: $*" >&2; exit 1; }

head -c 5000 /dev/urandom > Image.gz
mkdir rd
echo hello > rd/marker
(cd rd && find . | cpio -o -H newc --quiet) > rd.cpio
gzip -9 -c rd.cpio > rd.cpio.gz
lz4 -l -9 -q -c rd.cpio > rd.cpio.lz4

# 1. mkbootimg-halium: header v4, cmdline, lz4 ramdisk, layout from boot-layout.env.
"$H/mkbootimg-halium.sh" -k Image.gz -r rd.cpio.gz -c "systempart=/dev/mapper/system security=apparmor" \
    -o boot.img >/dev/null
"${UNPACK[@]}" --boot_img boot.img --out u1 > info1.txt
grep -q "boot image header version: 4" info1.txt || fail "not header v4"
grep -q "command line args: systempart=/dev/mapper/system security=apparmor" info1.txt || fail "cmdline wrong"
grep -q "os version: 14.0.0" info1.txt || fail "os version wrong"
cmp -s u1/kernel Image.gz || fail "kernel differs"
[[ "$(head -c 4 u1/ramdisk | od -An -tx1 | tr -d ' \n')" == "02214c18" ]] || fail "ramdisk is not lz4"
[[ "$(lz4 -dc u1/ramdisk | cpio -i --to-stdout marker --quiet 2>/dev/null)" == hello ]] || fail "ramdisk content lost"
ok "mkbootimg-halium builds a v4 image with cmdline and lz4 ramdisk (from gzip)"

# 2. lz4 ramdisk input and the env file override.
printf "OS_VERSION='13.0.0'\nOS_PATCH_LEVEL='2025-09'\nSTOCK_BOOT_CMDLINE='secret=1'\n" > info.env
"$H/mkbootimg-halium.sh" -k Image.gz -r rd.cpio.lz4 -c "a=b" -e info.env -o boot2.img >/dev/null
"${UNPACK[@]}" --boot_img boot2.img --out u2 > info2.txt
grep -q "os version: 13.0.0" info2.txt || fail "env os version ignored"
grep -q "os patch level: 2025-09" info2.txt || fail "env patch level ignored"
grep -q "secret=1" info2.txt && fail "stock cmdline leaked into image"
cmp -s u2/ramdisk rd.cpio.lz4 || fail "lz4 ramdisk modified"
ok "mkbootimg-halium honours the env file and keeps lz4 ramdisks"

# 3. Bad input is rejected.
if "$H/mkbootimg-halium.sh" -k Image.gz -r Image.gz -c x -o bad.img 2>/dev/null; then
    fail "accepted a non-ramdisk"
fi
ok "mkbootimg-halium rejects an invalid ramdisk"

# 4. stock-boot-info parses a synthetic boot and vendor_boot.
"${MKBOOTIMG[@]}" --header_version 4 --kernel Image.gz --ramdisk rd.cpio.lz4 \
    --cmdline "stock boot=1" --os_version 14.0.0 --os_patch_level 2025-09 --output sboot.img
head -c 1024 /dev/urandom > dtb
"${MKBOOTIMG[@]}" --header_version 4 --dtb dtb --vendor_cmdline "bootopt=64S3,32N2,64N2" \
    --ramdisk_type platform --ramdisk_name "" --vendor_ramdisk_fragment rd.cpio.lz4 \
    --vendor_boot svb.img
"$H/stock-boot-info.sh" sboot.img svb.img > stock-info.env
grep -q "^STOCK_BOOT_CMDLINE='stock boot=1'$" stock-info.env || fail "boot cmdline not parsed"
grep -q "^STOCK_VENDOR_CMDLINE='bootopt=64S3,32N2,64N2'$" stock-info.env || fail "vendor cmdline not parsed"
grep -q "^OS_VERSION='14.0.0'$" stock-info.env || fail "os version not parsed"
grep -q "^OS_PATCH_LEVEL='2025-09'$" stock-info.env || fail "patch level not parsed"
# the env file must be usable with -e
"$H/mkbootimg-halium.sh" -k Image.gz -r rd.cpio.lz4 -c "a=b" -e stock-info.env -o boot3.img >/dev/null
"$H/stock-boot-info.sh" sboot.img > only-boot.env
grep -q "^STOCK_VENDOR_CMDLINE=''$" only-boot.env || fail "vendor cmdline should be empty"
if "$H/stock-boot-info.sh" rd.cpio.lz4 2>/dev/null; then fail "accepted a non-boot image"; fi
ok "stock-boot-info parses synthetic boot and vendor_boot images"

# 5. check-kmi: symvers comparison.
printf '0x11111111\tsym_a\tvmlinux\tEXPORT_SYMBOL\n0x22222222\tsym_b\tvmlinux\tEXPORT_SYMBOL_GPL\n0x33333333\tsym_c\tdrivers/x\tEXPORT_SYMBOL_GPL\tMY_NS\n' > symA
printf '0x11111111\tsym_a\tvmlinux\tEXPORT_SYMBOL\n0x2222AAAA\tsym_b\tvmlinux\tEXPORT_SYMBOL_GPL\n0x33333333\tsym_c\tdrivers/x\tEXPORT_SYMBOL_GPL\tMY_NS\n0x44444444\tsym_d\tvmlinux\tEXPORT_SYMBOL\n' > symB
"$H/check-kmi.sh" --symvers symA symB > kmi.md || fail "check-kmi exited non-zero without --strict"
grep -q '`sym_b` | 0x22222222 | 0x2222aaaa' kmi.md || fail "changed CRC not reported"
grep -q '| CRC changed | 1 |' kmi.md || fail "wrong changed count"
grep -q 'sym_a\|sym_c' <(sed -n '/## CRC changes/,$p' kmi.md) && fail "unchanged symbol reported"
if "$H/check-kmi.sh" --strict --symvers symA symB >/dev/null; then fail "--strict did not fail on drift"; fi
"$H/check-kmi.sh" --strict --symvers symA symA > kmi-same.md || fail "--strict failed without drift"
grep -q 'no CRC differences' kmi-same.md || fail "no-drift result missing"
ok "check-kmi detects a single changed CRC (namespace column handled)"

# 6. check-kmi: stock .ko modversions against Module.symvers.
mkdir mods
python3 -I - mods/fake.ko <<'PY'
import struct, sys
imports = [("sym_a", 0x11111111), ("sym_b", 0x22222222), ("sym_gone", 0x55555555)]
vers = b"".join(struct.pack("<Q", c) + n.encode().ljust(56, b"\0") for n, c in imports)
shstr = b"\0__versions\0.shstrtab\0"
off_v = 64
off_s = off_v + len(vers)
off_sh = (off_s + len(shstr) + 7) & ~7
ehdr = b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8)
ehdr += struct.pack("<HHIQQQIHHHHHH", 1, 183, 1, 0, 0, off_sh, 0, 64, 0, 0, 64, 3, 2)
def sh(name, typ, off, size):
    return struct.pack("<IIQQQQIIQQ", name, typ, 0, 0, off, size, 0, 0, 1, 0)
shdrs = bytes(64) + sh(1, 1, off_v, len(vers)) + sh(11, 3, off_s, len(shstr))
data = ehdr + vers + shstr
data += bytes(off_sh - len(data)) + shdrs
open(sys.argv[1], "wb").write(data)
PY
echo "not an elf" > mods/junk.ko
"$H/check-kmi.sh" --modules mods --symvers symB > kmi-mod.md || fail "check-kmi --modules failed"
grep -q '`sym_b` | fake.ko | 0x22222222 | 0x2222aaaa' kmi-mod.md || fail "module CRC mismatch not reported"
grep -q '`sym_gone` | fake.ko' kmi-mod.md || fail "missing symbol not reported"
grep -q '| imports checked | 3 |' kmi-mod.md || fail "import count wrong"
grep -q '| files skipped (not parseable) | 1 |' kmi-mod.md || fail "junk module not skipped"
if "$H/check-kmi.sh" --strict --modules mods --symvers symB >/dev/null; then fail "--strict --modules did not fail"; fi
"$H/check-kmi.sh" --strict --modules mods --symvers symA >/dev/null \
    || fail "--strict --modules failed for matching symvers"
ok "check-kmi --modules compares .ko modversions with Module.symvers"

# 7. check-image-blobs refuses to run without root / without input.
if ((EUID != 0)); then
    out="$("$H/check-image-blobs.sh" sboot.img 2>&1 || true)"
    grep -q "must run as root" <<<"$out" || fail "non-root run not rejected clearly"
    ok "check-image-blobs fails clearly when not root"
else
    if "$H/check-image-blobs.sh" does-not-exist.img 2>/dev/null; then fail "accepted a missing image"; fi
    ok "check-image-blobs rejects a missing image"
    if command -v mkfs.ext4 >/dev/null && command -v losetup >/dev/null \
        && losetup -f >/dev/null 2>&1; then
        mkdir -p blobs/good/usr/lib/firmware blobs/good/var/lib/dpkg
        : > blobs/good/usr/lib/firmware/regulatory.db
        : > blobs/good/usr/lib/firmware/regulatory.db.p7s
        printf 'Package: foo\nSection: net\n\nPackage: bar\nSection: misc\n' > blobs/good/var/lib/dpkg/status
        cp -r blobs/good blobs/fw
        : > blobs/fw/usr/lib/firmware/wifi.bin
        cp -r blobs/good blobs/nonfree
        printf 'Package: blob\nSection: non-free-firmware/kernel\n' > blobs/nonfree/var/lib/dpkg/status
        loops_before="$(losetup -a | wc -l)"
        built=1
        for n in good fw nonfree; do
            truncate -s 16M "$n.ext4"
            mkfs.ext4 -q -d "blobs/$n" "$n.ext4" 2>/dev/null || built=0
        done
        if ((built)); then
            if "$H/check-image-blobs.sh" good.ext4 >blobs.log 2>&1; then
                if "$H/check-image-blobs.sh" fw.ext4 >/dev/null 2>&1; then fail "firmware blob not detected"; fi
                if "$H/check-image-blobs.sh" nonfree.ext4 >/dev/null 2>&1; then fail "non-free package not detected"; fi
                [[ "$(losetup -a | wc -l)" == "$loops_before" ]] || fail "loop device leaked"
                ok "check-image-blobs accepts a clean ext4, flags blobs, cleans up"
            else
                echo "SKIP: loop mounts unavailable here ($(tail -n1 blobs.log))"
            fi
        fi
    fi
fi

# 9. vendor-boot-modules: swap stock modules for ours and regenerate the lists.
mkdir -p vbm/ours/lib/modules/5.10.240/kernel/drivers vbm/ours/lib/modules/5.10.240/extra
mkdir -p vbm/ours/lib/modules/5.10.240/kernel/lib
for m in kernel/drivers/a kernel/drivers/b-x kernel/lib/dep1 extra/wifi; do
    echo "our $m" > "vbm/ours/lib/modules/5.10.240/$m.ko"
done
cat > vbm/ours/lib/modules/5.10.240/modules.dep <<'DEP'
kernel/drivers/a.ko: kernel/lib/dep1.ko
kernel/drivers/b-x.ko:
kernel/lib/dep1.ko:
extra/wifi.ko: kernel/drivers/a.ko kernel/lib/dep1.ko
DEP
printf 'alias of:N*C*Ca a\nalias pci:v1 b_x\nalias pci:v2 gone\n' > vbm/ours/lib/modules/5.10.240/modules.alias
tar -C vbm/ours -cJf vbm-modules.tar.xz lib

mkdir -p vbm/stock/lib/modules vbm/stock/first_stage_ramdisk
for m in a b_x gone; do echo "stock $m" > "vbm/stock/lib/modules/$m.ko"; done
printf 'a.ko\nb_x.ko\ngone.ko\n' > vbm/stock/lib/modules/modules.load
printf 'b_x.ko\ngone.ko\n' > vbm/stock/lib/modules/modules.load.recovery
printf '/lib/modules/a.ko:\n/lib/modules/b_x.ko:\n/lib/modules/gone.ko:\n' > vbm/stock/lib/modules/modules.dep
printf 'alias old a\n' > vbm/stock/lib/modules/modules.alias
printf 'softdep a pre: gone\nsoftdep b_x pre: a\n' > vbm/stock/lib/modules/modules.softdep
echo "fstab" > vbm/stock/first_stage_ramdisk/fstab
mkcpio() { (cd "$1" && find . | cpio -o -H newc --quiet | lz4 -l -q -c); }
mkcpio vbm/stock > vbm-stock.lz4
mkdir vbm/rec && echo rec > vbm/rec/marker
mkcpio vbm/rec > vbm-rec.lz4
"${MKBOOTIMG[@]}" --header_version 4 --pagesize 4096 --dtb dtb --vendor_cmdline "bootopt=64S3,32N2,64N2" \
    --ramdisk_type platform --ramdisk_name "" --vendor_ramdisk_fragment vbm-stock.lz4 \
    --ramdisk_type recovery --ramdisk_name recovery --vendor_ramdisk_fragment vbm-rec.lz4 \
    --vendor_boot vbm-stock.img
"$H/vendor-boot-modules.sh" vbm-stock.img vbm-modules.tar.xz vbm-out.img > vbm.log \
    || { cat vbm.log >&2; fail "vendor-boot-modules failed"; }
"${UNPACK[@]}" --boot_img vbm-out.img --out vbu > vbinfo.txt
cmp -s vbu/dtb dtb || fail "vendor-boot-modules changed the dtb"
grep -q "bootopt=64S3,32N2,64N2" vbinfo.txt || fail "vendor-boot-modules lost the vendor cmdline"
grep -q "name: recovery" vbinfo.txt || fail "vendor-boot-modules lost the recovery fragment"
cmp -s vbu/vendor_ramdisk01 vbm-rec.lz4 || fail "vendor-boot-modules changed the recovery fragment"
mkdir vbu/rd && (cd vbu/rd && lz4 -dc ../vendor_ramdisk00 | cpio -id --quiet)
md=vbu/rd/lib/modules
[[ "$(cat $md/a.ko)" == "our kernel/drivers/a" ]] || fail "a.ko not replaced"
[[ "$(cat $md/b_x.ko)" == "our kernel/drivers/b-x" ]] || fail "b_x.ko (b-x.ko in our set) not replaced"
[[ ! -e $md/gone.ko ]] || fail "module without counterpart kept"
[[ "$(cat $md/dep1.ko)" == "our kernel/lib/dep1" ]] || fail "dependency not added"
[[ ! -e $md/wifi.ko ]] || fail "unrelated module of ours added"
[[ "$(cat $md/modules.load)" == "$(printf 'dep1.ko\na.ko\nb_x.ko')" ]] || fail "modules.load wrong: $(cat $md/modules.load)"
[[ "$(cat $md/modules.load.recovery)" == "b_x.ko" ]] || fail "modules.load.recovery wrong"
[[ "$(cat $md/modules.dep)" == "$(printf '/lib/modules/a.ko: /lib/modules/dep1.ko\n/lib/modules/b_x.ko:\n/lib/modules/dep1.ko:')" ]] \
    || fail "modules.dep wrong: $(cat $md/modules.dep)"
[[ "$(cat $md/modules.alias)" == "$(printf 'alias of:N*C*Ca a\nalias pci:v1 b_x')" ]] || fail "modules.alias wrong"
[[ "$(cat $md/modules.softdep)" == "softdep b_x pre: a" ]] || fail "modules.softdep wrong"
[[ "$(cat vbu/rd/first_stage_ramdisk/fstab)" == fstab ]] || fail "other ramdisk content lost"
grep -q "gone.ko" vbm.log || fail "dropped module not reported"
if "$H/vendor-boot-modules.sh" vbm-stock.img vbm-modules.tar.xz vbm-stock.img 2>/dev/null; then
    fail "vendor-boot-modules accepted output == input"
fi
if "$H/vendor-boot-modules.sh" rd.cpio.lz4 vbm-modules.tar.xz vbm-bad.img 2>/dev/null; then
    fail "vendor-boot-modules accepted a non vendor_boot image"
fi
"$H/vendor-boot-modules.sh" --help | grep -q "Usage:" || fail "--help missing"
# relative modules.dep entries keep their format
printf 'a.ko:\nb_x.ko:\ngone.ko:\n' > vbm/stock/lib/modules/modules.dep
mkcpio vbm/stock > vbm-stock2.lz4
"${MKBOOTIMG[@]}" --header_version 4 --pagesize 4096 --dtb dtb --ramdisk_type platform --ramdisk_name "" \
    --vendor_ramdisk_fragment vbm-stock2.lz4 --vendor_boot vbm-stock2.img
"$H/vendor-boot-modules.sh" vbm-stock2.img vbm-modules.tar.xz vbm-out2.img >/dev/null
"${UNPACK[@]}" --boot_img vbm-out2.img --out vbu2 >/dev/null
mkdir vbu2/rd && (cd vbu2/rd && lz4 -dc ../vendor_ramdisk00 | cpio -id --quiet)
[[ "$(cat vbu2/rd/lib/modules/modules.dep)" == "$(printf 'a.ko: dep1.ko\nb_x.ko:\ndep1.ko:')" ]] \
    || fail "relative modules.dep format not kept"
ok "vendor-boot-modules swaps modules, drops/adds modules and rewrites modules.dep and lists"

# 8. common files: scripts are valid sh, units reference existing scripts.
for s in "$ROOT"/halium/common/usr/libexec/devonf-halium/*.sh; do
    if head -n1 "$s" | grep -q bash; then bash -n "$s" || fail "syntax error in $s"; else sh -n "$s" || fail "syntax error in $s"; fi
done
for s in "$ROOT"/halium/common/usr/bin/droid/*.sh; do
    [[ -x "$s" ]] || fail "$s is not executable"
    bash -n "$s" || fail "syntax error in $s"
done
for u in "$ROOT"/halium/common/lib/systemd/system/*.service; do
    p="$(sed -n 's/^ExecStart=//p' "$u" | head -n1)"
    [[ -x "$ROOT/halium/common$p" ]] || fail "$u: $p missing or not executable"
done
grep -q 'unmanaged-devices=interface-name:p2p0' "$ROOT/halium/common/etc/NetworkManager/conf.d/devonf-unmanaged.conf" \
    || fail "NetworkManager config wrong"
ok "halium/common files are consistent"

# 11. ueventd-rules: synthetic ueventd.rc files become udev rules and sysfs actions.
mkdir -p ue/sys/devices/platform/a-vibrator ue/sys/devices/platform/b-vibrator ue/rules
: > ue/sys/devices/platform/a-vibrator/activate
{
    printf '# comment only\n/dev/null 0666 root root\r\n/dev/dma_heap/system 0444 system system  # trailing\n'
    printf '/dev/camera-isp 0666 system camera\n/dev/snd/* 0660 system audio\n'
    printf '/dev/block/by-name/boot 0640 root system\n/dev/bad-mode 9999 root root\n/dev/../etc/shadow 0666 root root\n'
    printf '/dev/mystery 0600 nobody nogroup\n'
    printf 'subsystem sound\n    devname uevent_devname\n    dirname /dev/snd\n'
    printf '/sys/devices/platform/*vibrator* activate 0660 system system\n'
} > ue/system.rc
printf '/dev/camera-isp 0660 system camera\n' > ue/vendor.rc
printf 'root:x:0:0:::\nsystem:x:1000:1000:::\nradio:x:1001:1001:::\n' > ue/passwd
printf 'root:x:0:\nsystem:x:1000:\nradio:x:1001:\nandroid_camera:x:3001:\nandroid_audio:x:3002:\naudio:x:29:\n' > ue/group
ue_run() {
    DEVONF_UEVENTD_FILES="$T/ue/system.rc $T/ue/vendor.rc $T/ue/system.rc" DEVONF_PASSWD_FILE="$T/ue/passwd" \
        DEVONF_GROUP_FILE="$T/ue/group" DEVONF_UDEV_RULES_DIR="$T/ue/rules" DEVONF_SYSFS_ROOT="$T/ue/sys-root" \
        DEVONF_DRY_RUN=1 "$ROOT/halium/common/usr/libexec/devonf-halium/ueventd-rules.sh"
}
mkdir -p ue/sys-root/dev && cp -a ue/sys ue/sys-root/
: > ue/sys-root/dev/null # a regular file, not a device node: must be left alone
ue_mknod=0
mknod ue/sys-root/dev/camera-isp c 1 3 2>/dev/null && ue_mknod=1 # needs root
ue_run > ue.out || fail "ueventd-rules failed"
R=ue/rules/70-devonf-ueventd.rules
rule() { echo "ENV{DEVNAME}==\"$1\", ACTION!=\"remove\", OWNER=\"$2\", GROUP=\"$3\", MODE=\"$4\""; }
grep -qxF "$(rule /dev/null root root 0666)" $R || fail "/dev/null rule missing or CRLF not stripped"
grep -qxF "$(rule /dev/dma_heap/system system system 0444)" $R || fail "dma_heap rule missing"
grep -qxF "$(rule '/dev/snd/*' system android_audio 0660)" $R || fail "audio group not mapped to android_audio"
grep -qxF "$(rule /dev/camera-isp system android_camera 0666)" $R || fail "camera rule missing"
grep -qxF "$(rule /dev/mystery root root 0600)" $R || fail "unknown user/group not mapped to root"
grep -q 'by-name\|bad-mode\|shadow\|devname\|dirname' $R && fail "skipped line leaked into the rules"
[[ "$(grep -c 'camera-isp' $R)" == 2 ]] || fail "camera-isp not emitted twice (system + vendor)"
[[ "$(grep -n 'camera-isp' $R | tail -n1)" == *'MODE="0660"'* ]] || fail "vendor file does not come last"
[[ "$(grep -c '^# input: ' $R)" == 2 ]] || fail "duplicate input file not removed"
grep -q 'ACTION=="add"\|KERNEL==' $R && fail "rules use ACTION==add or KERNEL=="
grep -q '2 input files, 6 udev rules.*1 sysfs entries, 2 lines skipped' ue.out || fail "summary wrong: $(tail -n1 ue.out)"
grep -qx "chown system:system $T/ue/sys-root/sys/devices/platform/a-vibrator/activate" ue.out || fail "sysfs chown missing"
grep -qx "chmod 0660 $T/ue/sys-root/sys/devices/platform/a-vibrator/activate" ue.out || fail "sysfs chmod missing"
grep -q 'b-vibrator' ue.out && fail "sysfs dir without the attribute was touched"
grep -q "$T/ue/sys-root/dev/null" ue.out && fail "regular file under /dev was touched"
if ((ue_mknod)); then
    N="$T/ue/sys-root/dev/camera-isp"
    grep -qx "chown system:android_camera $N" ue.out || fail "device node chown missing"
    [[ "$(grep "^chmod .* $N\$" ue.out | tail -n1)" == "chmod 0660 $N" ]] || fail "vendor mode not applied last to the node"
    grep -q ', 2 device nodes, ' ue.out || fail "device node count wrong: $(tail -n1 ue.out)"
fi
# no input at all: stale output is removed, exit 0
DEVONF_UEVENTD_FILES="$T/ue/nothing.rc" DEVONF_UDEV_RULES_DIR="$T/ue/rules" DEVONF_DRY_RUN=1 \
    "$ROOT/halium/common/usr/libexec/devonf-halium/ueventd-rules.sh" >/dev/null || fail "failed without input"
[[ ! -e $R ]] || fail "stale rules kept"
ok "ueventd-rules builds udev rules and sysfs actions with name mapping and ordering"

# 12. droid-get-bt-address: nvram fixtures become a bluebinder board-address.
BT="$ROOT/halium/common/usr/bin/droid/droid-get-bt-address.sh"
mkdir -p bt
printf '\x00\x11\x22\xaa\xbb\xcc\x99\x99' > bt/good          # trailing bytes are ignored
printf '\x00\x00\x00\x00\x00\x00' > bt/zero
printf '\xff\xff\xff\xff\xff\xff' > bt/ff
printf '\x01\x11\x22\x33\x44\x55' > bt/multicast
printf '\x00\x11\x22' > bt/short
bt_run() { # <out> <sources...>
    local out="$1"; shift
    DEVONF_BT_WAIT=0 DEVONF_BT_ADDR_OUT="$out" DEVONF_BT_ADDR_SOURCES="$*" "$BT"
}
bt_run bt/out1/board-address "$T/bt/good" > bt.log || fail "bt script failed on a valid address"
[[ "$(cat bt/out1/board-address)" == "00:11:22:AA:BB:CC" ]] || fail "address wrong: $(cat bt/out1/board-address)"
[[ "$(stat -c %a bt/out1/board-address)" == 644 ]] || fail "board-address mode not 644"
[[ -z "$(find bt/out1 -name 'board-address.*')" ]] || fail "temp file left behind"
bt_run bt/out2 "$T/bt/zero" "$T/bt/ff" "$T/bt/multicast" "$T/bt/short" "$T/bt/missing" "$T/bt/good" > bt.log \
    || fail "bt script failed with bad candidates"
[[ "$(cat bt/out2)" == "00:11:22:AA:BB:CC" ]] || fail "did not fall back to the valid candidate"
for why in all-zero all-FF multicast shorter; do
    grep -q "$why" bt.log || fail "rejection '$why' not logged: $(cat bt.log)"
done
printf '\x02\x00\x00\x00\x00\x01' > bt/second
echo "AA:BB:CC:DD:EE:00" > bt/keep
bt_run bt/keep "$T/bt/second" > bt.log || fail "bt script failed with an existing address"
[[ "$(cat bt/keep)" == "AA:BB:CC:DD:EE:00" ]] || fail "existing valid address was overwritten"
echo "garbage" > bt/stale
bt_run bt/stale "$T/bt/second" > bt.log || fail "bt script failed with a stale address"
[[ "$(cat bt/stale)" == "02:00:00:00:00:01" ]] || fail "invalid existing address not replaced"
bt_run bt/none "$T/bt/zero" "$T/bt/short" > bt.log || fail "bt script not fatal-free without a valid address"
[[ ! -e bt/none ]] || fail "output written without a valid address"
grep -q 'no valid Bluetooth address' bt.log || fail "no-address message missing"
ok "droid-get-bt-address formats, validates and falls back between nvram candidates"

echo "All $pass halium tests passed."

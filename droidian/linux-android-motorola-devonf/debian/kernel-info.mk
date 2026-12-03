# Device description for the prebuilt devonf kernel package.
#
# Variable names follow droidian/linux-packaging-snippets (kernel-info.mk.example)
# and droidian-devices/linux-android-volla-vidofnir (MediaTek, header v4).
# Only the variables debian/rules uses are active; the kernel *build* settings
# of the upstream snippet are kept as comments, because here the kernel comes
# prebuilt from .github/workflows/kernel.yml (flavor "halium").

########################################################################
# Kernel settings
########################################################################

# 'android' for downstream kernels
VARIANT = android

# Must be the prefix of the prebuilt kernel's release (prebuilt/kernel.release)
KERNEL_BASE_VERSION = 5.10.240

# Distro-only options. The shared ones (stock GKI cmdline, console=tty0,
# selinux=0, ...) are compiled into the kernel by kernel/configs/halium.config;
# the board cmdline (bootopt=...) comes from the vendor_boot. Both
# droidian options are repeated here so a kernel without CONFIG_CMDLINE still
# finds the rootfs.
KERNEL_BOOTIMAGE_CMDLINE = console=tty0 droidian.lvm.prefer datapart=/dev/disk/by-partlabel/userdata

DEVICE_VENDOR = motorola
DEVICE_MODEL = devonf
DEVICE_FULL_NAME = Motorola moto g73 5G

########################################################################
# Boot image (header v4, GKI style: no DTB, no vendor_boot, no dtbo)
########################################################################

KERNEL_BOOTIMAGE_VERSION = 4

# Images are 64 MiB at most (boot_a/boot_b size); debian/rules refuses more.
KERNEL_BOOTIMAGE_PARTITION_SIZE = 67108864

# Only used with header versions below 3, kept to document the stock layout
KERNEL_BOOTIMAGE_PAGE_SIZE = 4096
KERNEL_BOOTIMAGE_BASE_OFFSET = 0x00000000
KERNEL_BOOTIMAGE_KERNEL_OFFSET = 0x40000000
KERNEL_BOOTIMAGE_INITRAMFS_OFFSET = 0x66f00000
KERNEL_BOOTIMAGE_SECONDIMAGE_OFFSET = 0x00000000
KERNEL_BOOTIMAGE_TAGS_OFFSET = 0x47c80000
KERNEL_BOOTIMAGE_DTB_OFFSET = 0x47c80000

# Boot image OS version; the patch level is left empty on purpose. Put the
# value of your own device into debian/kernel-info.local.mk (git-ignored):
#   KERNEL_BOOTIMAGE_PATCH_LEVEL = 2025-01
KERNEL_BOOTIMAGE_OS_VERSION = 14.0.0
KERNEL_BOOTIMAGE_PATCH_LEVEL =

# Halium initramfs compression (lz4 or gz). The stock ramdisk is lz4.
KERNEL_INITRAMFS_COMPRESSION = lz4

# The user's own stock vendor_boot (DTB, board cmdline) is reused; its first
# stage modules are replaced by ours with halium/scripts/vendor-boot-modules.sh.
KERNEL_BOOTIMAGE_GENERATE_VENDOR_BOOT = 0
KERNEL_IMAGE_WITH_DTB = 0
KERNEL_IMAGE_WITH_DTB_OVERLAY = 0
KERNEL_BUILD_TARGET = Image.gz

########################################################################
# Android verified boot
########################################################################

# Empty vbmeta (verification disabled), flashed to vbmeta_a/vbmeta_b
DEVICE_VBMETA_REQUIRED = 1
DEVICE_VBMETA_IS_SAMSUNG = 0

########################################################################
# Automatic flashing on package upgrades (flash-bootimage)
########################################################################

FLASH_ENABLED = 1
FLASH_IS_AONLY = 0
FLASH_IS_LEGACY_DEVICE = 0
FLASH_IS_EXYNOS = 0
FLASH_USE_TELNET = 0

# Compared against ro.product.vendor.manufacturer / ro.product.vendor.model
# by flash-bootimage. VERIFY ON DEVICE: "getprop ro.product.vendor.model".
FLASH_INFO_MANUFACTURER = motorola
FLASH_INFO_MODEL = moto g73 5G
FLASH_INFO_CPU =

# Space separated "fastboot getvar product" values (used by flash_all.sh).
# VERIFY ON DEVICE.
FLASH_INFO_DEVICE_IDS = devonf

########################################################################
# Upstream kernel build settings (documentation only, not used here)
########################################################################

# KERNEL_DEFCONFIG = gki_defconfig
# KERNEL_CONFIG_USE_FRAGMENTS = 1
# KERNEL_CONFIG_COMMON_FRAGMENTS = <halium.config + this repo's kernel/configs>
# BUILD_CROSS = 1
# BUILD_CC = clang
# BUILD_LLVM = 1
# CLANG_VERSION = 12.0-r416183b
# KERNEL_ARCH = arm64
# DEB_BUILD_FOR = arm64

# Local overrides (git-ignored)
-include $(CURDIR)/debian/kernel-info.local.mk

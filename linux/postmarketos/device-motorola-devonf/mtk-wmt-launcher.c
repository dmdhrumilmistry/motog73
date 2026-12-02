// SPDX-License-Identifier: Apache-2.0
/*
 * mtk-wmt-launcher - minimal open replacement for MediaTek's closed
 * wmt_loader + wmt_launcher, for the Motorola moto g73 5G (devonf, MT6855,
 * CONNAC1x SoC combo with MT6631/MT6635 A-die) on postmarketOS.
 *
 * Phase 1 (what wmt_loader does), on /dev/wmtdetect:
 *   get SoC chip id -> set chip id -> CONNSYS SoC HW init -> get A-die chip id
 *   -> module init (creates /dev/stpwmt).
 * Phase 2 (what wmt_launcher does), on /dev/stpwmt:
 *   set WMT cfg name, set STP mode, signal readiness, then serve the commands
 *   the kernel WMT core sends to userspace ("srh_rom_patch", ...).
 *
 * All ioctl numbers / structs below were checked against the connectivity
 * "common" kernel module sources (vendor-mediatek-kernel_modules-
 * connectivity-common, cited as common/...). The source is authoritative.
 *
 * Config (optional) /etc/default/devonf-wmt, simple KEY=VALUE lines:
 *   FLAVOR=b|c      override firmware flavor chosen from the A-die chip id
 *   FWDIR=/path     override firmware directory (default below)
 *
 * Build: cc -std=c99 -D_DEFAULT_SOURCE -O2 -o mtk-wmt-launcher mtk-wmt-launcher.c
 */

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define DETECT_DEV   "/dev/wmtdetect"
#define STPWMT_DEV   "/dev/stpwmt"
#define CONF_FILE    "/etc/default/devonf-wmt"
#define RUN_DIR      "/run/devonf"
#define READY_FILE   "/run/devonf/wmt-ready"
#define DEF_FWDIR    "/run/stock/vendor/firmware"
#define NODE_WAIT_MS 10000

/* ------------------------------------------------------------------ */
/* /dev/wmtdetect ioctls                                               */
/* common/common_detect/wmt_detect.h:81  WMT_DETECT_IOC_MAGIC 'w'      */
/* Handlers: common/common_detect/wmt_detect.c:83-134. Return values   */
/* come back as the ioctl() return value; SET_CHIP_ID takes the value  */
/* itself as arg (not a pointer).                                      */
/* ------------------------------------------------------------------ */
#define WMT_DETECT_IOC_MAGIC 'w'
/* wmt_detect.h:83, handler wmt_detect.c:91 (arg = chip id by value) */
#define COMBO_IOCTL_SET_CHIP_ID         _IOW(WMT_DETECT_IOC_MAGIC, 1, int)
/* wmt_detect.h:85, handler wmt_detect.c:117 -> wmt_plat_get_soc_chipid() */
#define COMBO_IOCTL_GET_SOC_CHIP_ID     _IOR(WMT_DETECT_IOC_MAGIC, 3, int)
/* wmt_detect.h:86, handler wmt_detect.c:130 -> mtk_wcn_common_drv_init() */
#define COMBO_IOCTL_DO_MODULE_INIT      _IOR(WMT_DETECT_IOC_MAGIC, 4, int)
/* wmt_detect.h:91, handler wmt_detect.c:122 -> wmt_plat_get_adie_chipid() */
#define COMBO_IOCTL_GET_ADIE_CHIP_ID    _IOR(WMT_DETECT_IOC_MAGIC, 9, int)
/* wmt_detect.h:92, handler wmt_detect.c:113 -> wmt_plat_consys_hw_init() */
#define COMBO_IOCTL_CONNSYS_SOC_HW_INIT _IOR(WMT_DETECT_IOC_MAGIC, 10, int)

/* A-die ids: common/common_main/platform/include/mt6855.h:19-20
 * (PRIMARY_ADIE 0x6631, SECONDARY_ADIE 0x6635); flavor letters:
 * wlan-core-gen4m/os/linux/plat/mt6855/plat_priv.c:247-253
 * (kalGetFwFlavorByPlat: 0x6635 -> 'c', 0x6631 -> 'b'). */
#define ADIE_MT6631 0x6631
#define ADIE_MT6635 0x6635

/* ------------------------------------------------------------------ */
/* /dev/stpwmt ioctls                                                  */
/* common/common_main/linux/wmt_dev.c:99  WMT_IOC_MAGIC 0xa0           */
/* Pointer-type args are declared char* in the kernel, so the encoded  */
/* size is sizeof(char *); the compat variants (wmt_dev.c:84-96) use   */
/* compat_uptr_t = 4 bytes, which equals sizeof(char *) for a 32-bit   */
/* userspace build, so this is correct for both.                       */
/* ------------------------------------------------------------------ */
#define WMT_IOC_MAGIC 0xa0
/* wmt_dev.c:101, handler wmt_dev.c:880 (arg = value) */
#define WMT_IOCTL_SET_STP_MODE      _IOW(WMT_IOC_MAGIC, 5, int)
/* wmt_dev.c:110, handler wmt_dev.c:1129; kernel copy_from_user()s
 * NAME_MAX (255) bytes from arg, so the buffer must be >= 255 bytes. */
#define WMT_IOCTL_WMT_CFG_NAME      _IOWR(WMT_IOC_MAGIC, 21, char *)
/* wmt_dev.c:106, handler wmt_dev.c:1141 (arg = 1: launcher going away) */
#define WMT_IOCTL_SET_LAUNCHER_KILL _IOW(WMT_IOC_MAGIC, 13, int)
/* wmt_dev.c:119, handler wmt_dev.c:1330 (arg = struct wmt_rom_patch_info *) */
#define WMT_IOCTL_SET_ROM_PATCH_INFO _IOW(WMT_IOC_MAGIC, 31, char *)

/* STP mode word, common/common_main/core/wmt_lib.c:634-672
 * (wmt_lib_set_hif): low nibble = HIF type, bits 7:4 = FM mode.
 * STP_BTIF_FULL = 0x03 (common/common_main/linux/include/wmt_dev.h:21),
 * WMT_FM_COMM   = 2    (common/common_main/core/include/wmt_core.h:115)
 * -> 0x03 | (2 << 4) = 0x23. */
#define STP_BTIF_FULL 0x03
#define WMT_FM_COMM   0x02
#define STP_MODE_VAL  (STP_BTIF_FULL | (WMT_FM_COMM << 4))

/* common/common_main/core/include/wmt_lib.h:175-179 (struct layout; the
 * kernel does copy_from_user(sizeof(struct wmt_rom_patch_info)) at
 * wmt_dev.c:1335). */
struct wmt_rom_patch_info {
	uint32_t type;
	uint8_t addr[4];
	uint8_t name[256];
};

/* ENUM_WMTDRV_TYPE_T: common/common_main/include/wmt_exp.h:107-113.
 * The kernel asks for every type < WMTDRV_TYPE_ANT(5) in
 * mtk_wcn_soc_rom_patch_dwn (core/wmt_ic_soc.c:3534); types with no info
 * registered (FM=1, GPS=2) are skipped by wmt_ctrl_get_rom_patch_info
 * (core/wmt_ctrl.c:647-690, "no need to download"). Types >= ANT are
 * rejected at wmt_dev.c:1337. So BT, WIFI and WMT(mcu) are the ones needed. */
#define WMTDRV_TYPE_BT   0
#define WMTDRV_TYPE_WIFI 3
#define WMTDRV_TYPE_WMT  4

/* ROM patch file header: common/common_main/core/include/wmt_core.h:441-449
 * struct wmt_rom_patch { u8 ucDateTime[16]; u8 ucPLat[4]; u16 u2HwVer;
 * u16 u2SwVer; u32 u4PatchAddr; u32 u4PatchType; u32 u4CRC[4]; };
 * -> u4PatchAddr at byte offset 16+4+2+2 = 24, header size 48. The kernel
 * uses the first 3 bytes of addressByte as little-endian EMI offset
 * (wmt_ic_soc.c:3598 patchEmiOffset), so we copy the 4 raw bytes. */
#define PATCH_HDR_SIZE      48
#define PATCH_ADDR_OFF      24

/* Commands the kernel sends to userspace: wmt_ctrl_ul_cmd() core/wmt_ctrl.c:448
 * (6 s timeout for our answer -> keep handling fast). Strings sent:
 * "srh_rom_patch" (wmt_ctrl.c:664), "srh_patch" (:598), "close_stp" (:519),
 * "open_stp" (:554), "update_patch_version" (:699), "baud_%d_%d" (:959).
 * Read side: WMT_read() wmt_dev.c:804 returns the command string (0 bytes if
 * none pending); WMT_poll() wmt_dev.c:837 reports POLLIN when one is pending
 * (and always POLLOUT, so only ask for POLLIN).
 * Answer side: WMT_write() wmt_dev.c:772: the string must equal "ok"
 * (case-insensitive, no newline); anything else signals failure (-1). */
#define CMD_SRH_ROM_PATCH "srh_rom_patch"

static volatile sig_atomic_t g_stop;

static void on_signal(int sig)
{
	(void)sig;
	g_stop = 1;
}

static void msleep(unsigned int ms)
{
	struct timespec ts;

	ts.tv_sec = ms / 1000;
	ts.tv_nsec = (long)(ms % 1000) * 1000000L;
	while (nanosleep(&ts, &ts) < 0 && errno == EINTR && !g_stop)
		;
}

/* Open a node, waiting for it to show up (ENOENT) or for the driver to
 * finish init (EIO from WMT_open, wmt_dev.c:1502-1507). */
static int open_wait(const char *path, int flags, unsigned int timeout_ms)
{
	unsigned int waited = 0;
	int fd;

	for (;;) {
		fd = open(path, flags);
		if (fd >= 0)
			return fd;
		if ((errno != ENOENT && errno != EIO && errno != ENODEV &&
		     errno != ENXIO && errno != EINTR && errno != EBUSY) ||
		    waited >= timeout_ms || g_stop) {
			fprintf(stderr, "mtk-wmt-launcher: open %s failed: %s\n",
				path, strerror(errno));
			return -1;
		}
		msleep(100);
		waited += 100;
	}
}

/* ioctl wrapper retrying on EINTR and logging the result. */
static long do_ioctl(int fd, unsigned long req, unsigned long arg,
		     const char *name)
{
	long ret;

	do {
		ret = ioctl(fd, (int)req, arg);
	} while (ret < 0 && errno == EINTR);

	if (ret < 0)
		fprintf(stderr, "mtk-wmt-launcher: %s -> %ld (errno %d: %s)\n",
			name, ret, errno, strerror(errno));
	else
		fprintf(stderr, "mtk-wmt-launcher: %s -> %ld (0x%lx)\n",
			name, ret, (unsigned long)ret);
	return ret;
}

/* ------------------------------------------------------------------ */
/* config                                                              */
/* ------------------------------------------------------------------ */
struct config {
	char flavor;		/* 0 = auto */
	char fwdir[256];
};

static void trim(char *s)
{
	size_t n = strlen(s);
	char *p = s;

	while (n && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' ||
		     s[n - 1] == '\t'))
		s[--n] = '\0';
	while (*p == ' ' || *p == '\t')
		p++;
	if (p != s)
		memmove(s, p, strlen(p) + 1);
}

static void unquote(char *v)
{
	size_t n = strlen(v);

	if (n >= 2 && (v[0] == '"' || v[0] == '\'') && v[n - 1] == v[0]) {
		memmove(v, v + 1, n - 2);
		v[n - 2] = '\0';
	}
}

static void load_config(struct config *c)
{
	char line[512];
	FILE *f;

	c->flavor = 0;
	snprintf(c->fwdir, sizeof(c->fwdir), "%s", DEF_FWDIR);

	f = fopen(CONF_FILE, "r");
	if (!f) {
		fprintf(stderr, "mtk-wmt-launcher: no %s, using defaults\n",
			CONF_FILE);
		return;
	}
	while (fgets(line, sizeof(line), f)) {
		char *eq, *key, *val;

		trim(line);
		if (line[0] == '#' || line[0] == '\0')
			continue;
		eq = strchr(line, '=');
		if (!eq)
			continue;
		*eq = '\0';
		key = line;
		val = eq + 1;
		trim(key);
		trim(val);
		unquote(val);
		if (!strcmp(key, "FLAVOR")) {
			if ((val[0] == 'b' || val[0] == 'c') && !val[1])
				c->flavor = val[0];
			else
				fprintf(stderr,
					"mtk-wmt-launcher: ignoring bad FLAVOR '%s'\n",
					val);
		} else if (!strcmp(key, "FWDIR") && val[0] == '/') {
			snprintf(c->fwdir, sizeof(c->fwdir), "%s", val);
		}
	}
	fclose(f);
	if (c->flavor)
		fprintf(stderr, "mtk-wmt-launcher: config override FLAVOR=%c\n",
			c->flavor);
}

/* ------------------------------------------------------------------ */
/* phase 1: wmt_loader                                                 */
/* ------------------------------------------------------------------ */
static int run_loader(char *flavor_out)
{
	long soc, adie;
	char flavor;
	int fd;

	fd = open_wait(DETECT_DEV, O_RDWR, NODE_WAIT_MS);
	if (fd < 0)
		return -1;

	soc = do_ioctl(fd, COMBO_IOCTL_GET_SOC_CHIP_ID, 0, "GET_SOC_CHIP_ID");
	if (soc <= 0) {
		fprintf(stderr, "mtk-wmt-launcher: bad SoC chip id\n");
		close(fd);
		return -1;
	}
	if (do_ioctl(fd, COMBO_IOCTL_SET_CHIP_ID, (unsigned long)soc,
		     "SET_CHIP_ID") < 0) {
		close(fd);
		return -1;
	}
	if (do_ioctl(fd, COMBO_IOCTL_CONNSYS_SOC_HW_INIT, 0,
		     "CONNSYS_SOC_HW_INIT") != 0) {
		close(fd);
		return -1;
	}
	adie = do_ioctl(fd, COMBO_IOCTL_GET_ADIE_CHIP_ID, 0, "GET_ADIE_CHIP_ID");
	if (adie == ADIE_MT6631)
		flavor = 'b';
	else if (adie == ADIE_MT6635)
		flavor = 'c';
	else
		flavor = 0;
	fprintf(stderr, "mtk-wmt-launcher: A-die 0x%lx -> flavor '%c'\n", adie,
		flavor ? flavor : '?');
	*flavor_out = flavor;

	if (do_ioctl(fd, COMBO_IOCTL_DO_MODULE_INIT, 0, "DO_MODULE_INIT") != 0) {
		close(fd);
		return -1;
	}
	close(fd);
	return 0;
}

/* ------------------------------------------------------------------ */
/* phase 2: wmt_launcher                                               */
/* ------------------------------------------------------------------ */
static int write_all_ok(int fd, const char *s)
{
	size_t len = strlen(s);	/* exactly "ok" / "fail", no newline */
	ssize_t n;

	do {
		n = write(fd, s, len);
	} while (n < 0 && errno == EINTR);
	if (n != (ssize_t)len) {
		fprintf(stderr, "mtk-wmt-launcher: write reply failed: %s\n",
			n < 0 ? strerror(errno) : "short write");
		return -1;
	}
	return 0;
}

/* Fill info->addr from the patch file header; 0 on success. */
static int read_patch_addr(const char *dir, const char *name,
			   struct wmt_rom_patch_info *info)
{
	char path[512];
	uint8_t hdr[PATCH_HDR_SIZE];
	size_t got = 0;
	int fd;

	snprintf(path, sizeof(path), "%s/%s", dir, name);
	fd = open(path, O_RDONLY);
	if (fd < 0) {
		fprintf(stderr, "mtk-wmt-launcher: open %s: %s\n", path,
			strerror(errno));
		return -1;
	}
	while (got < sizeof(hdr)) {
		ssize_t n = read(fd, hdr + got, sizeof(hdr) - got);

		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			break;
		got += (size_t)n;
	}
	close(fd);
	if (got < sizeof(hdr)) {
		fprintf(stderr, "mtk-wmt-launcher: %s: short header (%zu)\n",
			path, got);
		return -1;
	}
	memcpy(info->addr, hdr + PATCH_ADDR_OFF, 4);
	return 0;
}

static int send_rom_patch(int fd, const struct config *cfg, char flavor,
			  uint32_t type, const char *fmt_part)
{
	struct wmt_rom_patch_info info;
	char name[sizeof(info.name)];
	int n;

	memset(&info, 0, sizeof(info));
	n = snprintf(name, sizeof(name), "soc2_2_ram_%s_1%c_1_hdr.bin",
		     fmt_part, flavor);
	if (n < 0 || (size_t)n >= sizeof(name))
		return -1;
	info.type = type;
	memcpy(info.name, name, (size_t)n + 1);
	if (read_patch_addr(cfg->fwdir, name, &info) < 0)
		return -1;
	fprintf(stderr,
		"mtk-wmt-launcher: rom patch type %u %s addr %02x %02x %02x %02x\n",
		type, name, info.addr[0], info.addr[1], info.addr[2],
		info.addr[3]);
	if (do_ioctl(fd, WMT_IOCTL_SET_ROM_PATCH_INFO,
		     (unsigned long)(uintptr_t)&info,
		     "SET_ROM_PATCH_INFO") < 0)
		return -1;
	return 0;
}

static int handle_srh_rom_patch(int fd, const struct config *cfg, char flavor)
{
	if (send_rom_patch(fd, cfg, flavor, WMTDRV_TYPE_WMT, "mcu") < 0 ||
	    send_rom_patch(fd, cfg, flavor, WMTDRV_TYPE_BT, "bt") < 0 ||
	    send_rom_patch(fd, cfg, flavor, WMTDRV_TYPE_WIFI, "wifi") < 0)
		return -1;
	return 0;
}

static int run_launcher(const struct config *cfg, char flavor)
{
	char cfgname[256];	/* kernel reads NAME_MAX (255) bytes */
	struct pollfd pfd;
	int fd, rfd;
	int rc = 0;

	fd = open_wait(STPWMT_DEV, O_RDWR, NODE_WAIT_MS);
	if (fd < 0)
		return 1;

	memset(cfgname, 0, sizeof(cfgname));
	snprintf(cfgname, sizeof(cfgname), "%s", "WMT_SOC.cfg");
	if (do_ioctl(fd, WMT_IOCTL_WMT_CFG_NAME,
		     (unsigned long)(uintptr_t)cfgname, "WMT_CFG_NAME") < 0) {
		close(fd);
		return 1;
	}
	if (do_ioctl(fd, WMT_IOCTL_SET_STP_MODE, STP_MODE_VAL,
		     "SET_STP_MODE") < 0) {
		close(fd);
		return 1;
	}

	if (mkdir(RUN_DIR, 0755) < 0 && errno != EEXIST) {
		fprintf(stderr, "mtk-wmt-launcher: mkdir %s: %s\n", RUN_DIR,
			strerror(errno));
		close(fd);
		return 1;
	}
	rfd = open(READY_FILE, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (rfd < 0) {
		fprintf(stderr, "mtk-wmt-launcher: create %s: %s\n", READY_FILE,
			strerror(errno));
		close(fd);
		return 1;
	}
	close(rfd);
	fprintf(stderr, "mtk-wmt-launcher: ready, serving commands\n");

	pfd.fd = fd;
	pfd.events = POLLIN;
	while (!g_stop) {
		char buf[257];
		ssize_t n;
		int pr;

		pfd.revents = 0;
		pr = poll(&pfd, 1, -1);
		if (pr < 0) {
			if (errno == EINTR)
				continue;
			fprintf(stderr, "mtk-wmt-launcher: poll: %s\n",
				strerror(errno));
			rc = 1;
			break;
		}
		if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
			fprintf(stderr, "mtk-wmt-launcher: poll revents 0x%x\n",
				pfd.revents);
			rc = 1;
			break;
		}
		if (!(pfd.revents & POLLIN))
			continue;

		memset(buf, 0, sizeof(buf));
		n = read(fd, buf, sizeof(buf) - 1);
		if (n < 0) {
			if (errno == EINTR || errno == EAGAIN)
				continue;
			fprintf(stderr, "mtk-wmt-launcher: read: %s\n",
				strerror(errno));
			rc = 1;
			break;
		}
		if (n == 0)	/* nothing pending (spurious wake) */
			continue;
		buf[n] = '\0';
		while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r'))
			buf[--n] = '\0';

		fprintf(stderr, "mtk-wmt-launcher: cmd '%s'\n", buf);
		if (!strcmp(buf, CMD_SRH_ROM_PATCH)) {
			if (handle_srh_rom_patch(fd, cfg, flavor) < 0) {
				fprintf(stderr,
					"mtk-wmt-launcher: rom patch setup failed\n");
				if (write_all_ok(fd, "fail") < 0) {
					rc = 1;
					break;
				}
				continue;
			}
		} else if (!strcmp(buf, "srh_patch") ||
			   !strcmp(buf, "open_stp") ||
			   !strcmp(buf, "close_stp") ||
			   !strcmp(buf, "update_patch_version") ||
			   !strncmp(buf, "baud_", 5)) {
			/* nothing to do on BTIF/CONNAC1x; just ack */
		} else {
			fprintf(stderr,
				"mtk-wmt-launcher: unknown cmd '%s', acking\n",
				buf);
		}
		if (write_all_ok(fd, "ok") < 0) {
			rc = 1;
			break;
		}
	}

	/* tell the driver we are going away (wmt_dev.c:1141) */
	(void)ioctl(fd, (int)WMT_IOCTL_SET_LAUNCHER_KILL, 1UL);
	close(fd);
	return rc;
}

int main(void)
{
	struct sigaction sa;
	struct config cfg;
	char flavor = 0;

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigemptyset(&sa.sa_mask);
	/* no SA_RESTART: poll() must return EINTR so we notice g_stop */
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	load_config(&cfg);

	if (run_loader(&flavor) < 0)
		return 1;
	if (cfg.flavor)
		flavor = cfg.flavor;
	if (!flavor) {
		fprintf(stderr,
			"mtk-wmt-launcher: unknown A-die and no FLAVOR override\n");
		return 1;
	}
	fprintf(stderr, "mtk-wmt-launcher: using flavor '%c', fwdir %s\n",
		flavor, cfg.fwdir);

	return run_launcher(&cfg, flavor);
}

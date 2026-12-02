// SPDX-License-Identifier: Apache-2.0
/*
 * mtk-bt-vhci - bridge between MediaTek's /dev/stpbt character device and
 * the kernel's /dev/vhci, so BlueZ can drive the CONNAC1x (MT6631/MT6635)
 * Bluetooth controller of the Motorola moto g73 5G (devonf, MT6855) on
 * postmarketOS.
 *
 * What the vendor driver offers (bt-mt66xx = vendor-mediatek-kernel_modules-
 * connectivity-bt-mt66xx, cited as bt/..., common = ...-connectivity-common,
 * cited as common/...; the sources are authoritative):
 *  - /dev/stpbt carries plain H4: the packet type byte comes first, there is
 *    no MediaTek header. STP framing/CRC is added inside the kernel
 *    (common/common_main/core/stp_core.c:2654-2658 header, :2714).
 *  - write(): at most 2048 bytes per call (bt/wmt/stp_chrdev_bt.c:33,
 *    BT_write :537-571), one or more whole H4 packets. Returns -EIO while a
 *    whole-chip reset is in progress (:546-549), -EAGAIN if the STP queue is
 *    full (__bt_write :455-475).
 *  - read(): a plain byte stream out of a ring buffer
 *    (stp_core.c:2839-2890), so one read may hold half a packet or several
 *    packets. This program re-frames the stream into H4 packets.
 *  - BT_read waits uninterruptibly (wait_event, :640), so we always poll()
 *    first (BT_poll :423-453). The node is NOT opened O_NONBLOCK because
 *    the driver logs an error on every empty non-blocking read (:634-637).
 *  - open() powers Bluetooth on and returns -EIO if it is already open
 *    (BT_open :775-852); close() powers it off (:893).
 *  - On a whole-chip reset writes fail with -EIO, read() delivers a single
 *    synthesized HW Error event {04 10 01 00} (:81, :604-607) and poll()
 *    never signals again (rstflag == 3, :428-429). We therefore exit 1 on
 *    HW Error and let systemd restart us.
 *  - Optional ioctls (:26-31, handlers :712-723): COMBO_IOCTL_BT_IC_HW_VER
 *    and _FW_VER, arg = pointer to a uint32_t.
 *
 * What /dev/vhci (kernel drivers/bluetooth/hci_vhci.c, 5.10.240) expects:
 *  - Write {0xff, 0x00} first to create a primary controller (otherwise one
 *    is auto-created after one second, vhci_open :330). The reply is the
 *    vendor packet {0xff, opcode, id_lo, id_hi} (__vhci_create_device).
 *    Do not use the 0x40 "external config" bit: 5.10 vhci has no
 *    set_bdaddr hook.
 *  - Each write() is exactly one H4 packet, 2..HCI_MAX_FRAME_SIZE (1028)
 *    bytes including the type byte (vhci_get_user). Each read() returns one
 *    packet with its type byte (vhci_put_user).
 *
 * The BD address is set the way upstream btmtk_set_bdaddr does it: vendor
 * command 0xFC1A with the 6 address bytes in little-endian (reversed
 * display) order. It is verified with Read_BD_ADDR (0x1009). Some stacks
 * (BlueZ) send HCI_Reset after the controller appears; the chip is assumed
 * to forget the address on reset, so with REAPPLY_AFTER_RESET=1 the bridge
 * re-sends 0xFC1A right after the Command Complete of a host-initiated
 * HCI_Reset. SCO/HFP voice does not work (voice goes through the AFE, not
 * the HCI transport).
 *
 * Config (optional) /etc/default/devonf-bt, simple KEY=VALUE lines:
 *   BDADDR=AA:BB:CC:DD:EE:FF   address override, display order
 *   BDADDR_FILE=/path          file whose first 6 bytes are the address
 *                              (default below, stock nvdata BT_Addr)
 *   BDADDR_ORDER=reverse|asis  byte order of the file / BDADDR as sent to
 *                              the chip (default reverse: display order in,
 *                              little-endian on the wire)
 *   REAPPLY_AFTER_RESET=1|0    re-send the address after HCI_Reset (1)
 *   DEBUG=0|1                  hexdump all traffic, periodic counters
 * `-v` on the command line is the same as DEBUG=1.
 *
 * Build: cc -std=c99 -D_DEFAULT_SOURCE -O2 -o mtk-bt-vhci mtk-bt-vhci.c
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

#define STPBT_DEV     "/dev/stpbt"
#define VHCI_DEV      "/dev/vhci"
#define CONF_FILE     "/etc/default/devonf-bt"
#define READY_FILE    "/run/devonf/wmt-ready"
#define DEF_BDADDR_FILE "/run/stock/nvdata/APCFG/APRDEB/BT_Addr"

#define READY_WAIT_MS  60000
#define NODE_WAIT_MS   20000
#define OPEN_TRIES     10
#define SYNC_TIMEOUT_MS 2000
#define REAPPLY_TIMEOUT_MS 1000
#define COUNTER_PERIOD_MS 300000

/* ioctls: bt/wmt/stp_chrdev_bt.c:26-31 (magic 0xb0), arg = uint32_t * */
#define COMBO_IOC_MAGIC          0xb0
#define COMBO_IOCTL_BT_IC_HW_VER _IOR(COMBO_IOC_MAGIC, 2, void *)
#define COMBO_IOCTL_BT_IC_FW_VER _IOR(COMBO_IOC_MAGIC, 3, void *)

/* H4 packet types */
#define H4_CMD 0x01
#define H4_ACL 0x02
#define H4_SCO 0x03
#define H4_EVT 0x04
#define H4_ISO 0x05
#define H4_VENDOR 0xff

#define EVT_CMD_COMPLETE 0x0e
#define EVT_CMD_STATUS   0x0f
#define EVT_HW_ERROR     0x10

#define OP_RESET        0x0c03
#define OP_READ_BD_ADDR 0x1009
#define OP_MTK_SET_BDADDR 0xfc1a

/* stpbt: BT_BUFFER_SIZE 2048 (stp_chrdev_bt.c:33) */
#define STPBT_IO_SIZE 2048
/* vhci: HCI_MAX_FRAME_SIZE = 1024 + 4 (include/net/bluetooth/hci.h:28,32) */
#define VHCI_MAX_WRITE 1028
/* largest packet we accept from the controller: type + 4 + 1024 ACL */
#define H4_MAX_PKT 1029
#define FRAMER_BUF 4096

static volatile sig_atomic_t g_stop;
static int g_sigpipe[2] = { -1, -1 };

static int g_debug;
static int g_fatal;	/* set when the main loop must exit 1 */

struct config {
	char bdaddr_str[32];		/* empty = use file */
	char bdaddr_file[256];
	int reverse;			/* BDADDR_ORDER=reverse (default) */
	int reapply;
	int debug;
};

struct stats {
	unsigned long stp_rx_bytes, stp_rx_pkts, stp_tx_pkts;
	unsigned long vh_rx_pkts, vh_tx_pkts, vh_drop;
};

static struct stats g_st;

/* ------------------------------------------------------------------ */
/* helpers                                                             */
/* ------------------------------------------------------------------ */

static void on_signal(int sig)
{
	int saved = errno;

	(void)sig;
	g_stop = 1;
	if (g_sigpipe[1] >= 0) {
		char c = 1;
		ssize_t w = write(g_sigpipe[1], &c, 1);

		(void)w;	/* a full pipe already means "stop" */
	}
	errno = saved;
}

static uint64_t now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static void msleep(unsigned int ms)
{
	struct timespec ts;

	ts.tv_sec = ms / 1000;
	ts.tv_nsec = (long)(ms % 1000) * 1000000L;
	while (nanosleep(&ts, &ts) < 0 && errno == EINTR && !g_stop)
		;
}

static void hexdump(const char *tag, const uint8_t *b, size_t n)
{
	char line[3 * 128 + 8];
	size_t i, m = n > 128 ? 128 : n;
	size_t o = 0;

	for (i = 0; i < m; i++)
		o += (size_t)snprintf(line + o, sizeof(line) - o, "%02x ", b[i]);
	if (n > m)
		snprintf(line + o, sizeof(line) - o, "...");
	else if (o)
		line[o - 1] = '\0';
	else
		line[0] = '\0';
	fprintf(stderr, "mtk-bt-vhci: %s [%zu] %s\n", tag, n, line);
}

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

	c->bdaddr_str[0] = '\0';
	snprintf(c->bdaddr_file, sizeof(c->bdaddr_file), "%s", DEF_BDADDR_FILE);
	c->reverse = 1;
	c->reapply = 1;
	c->debug = 0;

	f = fopen(CONF_FILE, "r");
	if (!f) {
		fprintf(stderr, "mtk-bt-vhci: no %s, using defaults\n",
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
		if (!strcmp(key, "BDADDR")) {
			snprintf(c->bdaddr_str, sizeof(c->bdaddr_str), "%s", val);
		} else if (!strcmp(key, "BDADDR_FILE") && val[0] == '/') {
			snprintf(c->bdaddr_file, sizeof(c->bdaddr_file), "%s", val);
		} else if (!strcmp(key, "BDADDR_ORDER")) {
			if (!strcmp(val, "reverse"))
				c->reverse = 1;
			else if (!strcmp(val, "asis"))
				c->reverse = 0;
			else
				fprintf(stderr,
					"mtk-bt-vhci: ignoring bad BDADDR_ORDER '%s'\n",
					val);
		} else if (!strcmp(key, "REAPPLY_AFTER_RESET")) {
			c->reapply = (val[0] != '0');
		} else if (!strcmp(key, "DEBUG")) {
			c->debug = (val[0] != '0' && val[0] != '\0');
		}
	}
	fclose(f);
}

/* ------------------------------------------------------------------ */
/* H4 framer                                                           */
/* ------------------------------------------------------------------ */

struct framer {
	uint8_t buf[FRAMER_BUF];
	size_t len;
};

/* Return value of the packet callback: 0 = continue, <0 = stop feeding. */
typedef int (*pkt_cb)(void *ctx, const uint8_t *pkt, size_t len);

/*
 * Total length of the H4 packet starting at b (n bytes available).
 * Returns 0 if more bytes are needed to know, -1 for an unknown type.
 *   EVT: 1 type + 2 hdr + plen            = 3 + b[2]
 *   ACL: 1 type + 4 hdr + le16 dlen       = 5 + le16(b[3])
 *   SCO: 1 type + 3 hdr + dlen            = 4 + b[3]
 *   ISO: 1 type + 4 hdr + 14-bit dlen     = 5 + (le16(b[3]) & 0x3fff)
 */
static int h4_pkt_len(const uint8_t *b, size_t n)
{
	switch (b[0]) {
	case H4_EVT:
		return n >= 3 ? 3 + b[2] : 0;
	case H4_ACL:
		return n >= 5 ? 5 + (b[3] | (b[4] << 8)) : 0;
	case H4_SCO:
		return n >= 4 ? 4 + b[3] : 0;
	case H4_ISO:
		return n >= 5 ? 5 + ((b[3] | (b[4] << 8)) & 0x3fff) : 0;
	default:
		return -1;
	}
}

/* Feed raw bytes; call cb for every complete packet. Returns the first
 * negative cb result, else 0. */
static int framer_feed(struct framer *f, const uint8_t *data, size_t n,
		       pkt_cb cb, void *ctx)
{
	size_t pos = 0;
	int ret = 0;

	if (n > sizeof(f->buf) - f->len) {
		fprintf(stderr,
			"mtk-bt-vhci: framer overflow (%zu+%zu), dropping buffer\n",
			f->len, n);
		f->len = 0;
		if (n > sizeof(f->buf))
			return 0;
	}
	memcpy(f->buf + f->len, data, n);
	f->len += n;

	while (pos < f->len) {
		int want = h4_pkt_len(f->buf + pos, f->len - pos);

		if (want < 0) {
			fprintf(stderr,
				"mtk-bt-vhci: unknown H4 type 0x%02x, dropping 1 byte\n",
				f->buf[pos]);
			hexdump("  context", f->buf + pos,
				f->len - pos > 16 ? 16 : f->len - pos);
			pos++;
			continue;
		}
		if (want == 0)
			break;		/* need more header bytes */
		if (want > H4_MAX_PKT) {
			fprintf(stderr,
				"mtk-bt-vhci: oversized packet (%d bytes), dropping buffer\n",
				want);
			pos = f->len;
			break;
		}
		if ((size_t)want > f->len - pos)
			break;		/* need more payload */
		ret = cb(ctx, f->buf + pos, (size_t)want);
		pos += (size_t)want;
		if (ret < 0)
			break;
	}
	if (pos >= f->len) {
		f->len = 0;
	} else if (pos) {
		memmove(f->buf, f->buf + pos, f->len - pos);
		f->len -= pos;
	}
	return ret < 0 ? ret : 0;
}

/* ------------------------------------------------------------------ */
/* stpbt I/O                                                           */
/* ------------------------------------------------------------------ */

/* Open a node, waiting for it to appear. */
static int wait_for_path(const char *path, unsigned int timeout_ms)
{
	unsigned int waited = 0;

	while (access(path, F_OK) != 0) {
		if (waited >= timeout_ms || g_stop)
			return -1;
		msleep(250);
		waited += 250;
	}
	return 0;
}

/* Write a buffer to stpbt in one write(). Returns 0 / -1 (errno set). */
static int stp_write(int fd, const uint8_t *b, size_t n)
{
	int tries;

	for (tries = 0; tries < 50; tries++) {
		ssize_t w = write(fd, b, n);

		if (w == (ssize_t)n)
			return 0;
		if (w >= 0) {
			fprintf(stderr,
				"mtk-bt-vhci: partial write to stpbt (%zd of %zu)\n",
				w, n);
			if (w == 0) {
				msleep(10);
				continue;
			}
			return 0;
		}
		if (errno == EINTR && !g_stop)
			continue;
		if (errno == EAGAIN) {
			msleep(10);
			continue;
		}
		return -1;
	}
	errno = EAGAIN;
	return -1;
}

/* poll one fd for input, honoring g_stop. Returns >0 readable, 0 timeout,
 * -1 error/hangup/stop. */
static int wait_readable(int fd, int timeout_ms)
{
	struct pollfd p;
	int r;

	p.fd = fd;
	p.events = POLLIN;
	p.revents = 0;
	r = poll(&p, 1, timeout_ms);
	if (r < 0)
		return errno == EINTR && !g_stop ? 0 : -1;
	if (r == 0)
		return 0;
	if (p.revents & (POLLERR | POLLHUP | POLLNVAL))
		return -1;
	return (p.revents & POLLIN) ? 1 : 0;
}

/* ------------------------------------------------------------------ */
/* synchronous HCI command on stpbt (pre-init, reapply)                */
/* ------------------------------------------------------------------ */

struct sync_ctx {
	uint16_t op;
	int done;
	int status;		/* HCI status of the matching event */
	uint8_t rsp[64];	/* matching event, truncated */
	size_t rsp_len;
	/* if non-NULL, other packets are forwarded instead of dropped */
	int (*other)(const uint8_t *pkt, size_t len);
};

static int sync_cb(void *vctx, const uint8_t *p, size_t n)
{
	struct sync_ctx *c = vctx;
	int match = 0, status = 0;

	if (n >= 7 && p[0] == H4_EVT && p[1] == EVT_CMD_COMPLETE &&
	    (uint16_t)(p[4] | (p[5] << 8)) == c->op) {
		match = 1;
		status = p[6];
	} else if (n >= 7 && p[0] == H4_EVT && p[1] == EVT_CMD_STATUS &&
		   p[3] != 0 && (uint16_t)(p[5] | (p[6] << 8)) == c->op) {
		match = 1;
		status = p[3];
	}
	if (match) {
		c->done = 1;
		c->status = status;
		c->rsp_len = n < sizeof(c->rsp) ? n : sizeof(c->rsp);
		memcpy(c->rsp, p, c->rsp_len);
		return -1;
	}
	if (g_debug)
		hexdump("sync: dropping", p, n);
	if (c->other)
		return c->other(p, n);
	return 0;
}

/* Send [01 op_lo op_hi plen params] in one write and wait for the matching
 * Command Complete / failing Command Status. Returns the HCI status (0 =
 * success), or -1 on timeout / I/O error. */
static int sync_cmd(int fd, uint16_t op, const uint8_t *params, size_t plen,
		    unsigned int timeout_ms, struct sync_ctx *out,
		    int (*other)(const uint8_t *, size_t))
{
	uint8_t cmd[4 + 255];
	struct framer fr;
	struct sync_ctx ctx;
	uint64_t deadline = now_ms() + timeout_ms;

	if (plen > 255)
		return -1;
	cmd[0] = H4_CMD;
	cmd[1] = op & 0xff;
	cmd[2] = op >> 8;
	cmd[3] = (uint8_t)plen;
	if (plen)
		memcpy(cmd + 4, params, plen);

	memset(&ctx, 0, sizeof(ctx));
	ctx.op = op;
	ctx.other = other;
	fr.len = 0;

	if (g_debug)
		hexdump("stpbt TX", cmd, 4 + plen);
	if (stp_write(fd, cmd, 4 + plen) < 0) {
		fprintf(stderr, "mtk-bt-vhci: write cmd 0x%04x failed: %s\n",
			op, strerror(errno));
		return -1;
	}

	while (!ctx.done && !g_stop) {
		uint64_t t = now_ms();
		uint8_t buf[STPBT_IO_SIZE];
		ssize_t r;
		int w;

		if (t >= deadline)
			break;
		w = wait_readable(fd, (int)(deadline - t));
		if (w < 0) {
			fprintf(stderr, "mtk-bt-vhci: stpbt poll failed in cmd 0x%04x\n",
				op);
			return -1;
		}
		if (w == 0)
			continue;
		r = read(fd, buf, sizeof(buf));
		if (r < 0) {
			if (errno == EINTR || errno == EAGAIN)
				continue;
			fprintf(stderr, "mtk-bt-vhci: read failed in cmd 0x%04x: %s\n",
				op, strerror(errno));
			return -1;
		}
		if (r == 0)
			continue;
		if (g_debug)
			hexdump("stpbt RX", buf, (size_t)r);
		framer_feed(&fr, buf, (size_t)r, sync_cb, &ctx);
	}
	if (!ctx.done) {
		fprintf(stderr, "mtk-bt-vhci: timeout waiting for cmd 0x%04x\n", op);
		return -1;
	}
	if (out)
		*out = ctx;
	return ctx.status;
}

/* ------------------------------------------------------------------ */
/* BD address                                                          */
/* ------------------------------------------------------------------ */

static int addr_valid(const uint8_t a[6])
{
	int i, all0 = 1, allff = 1;

	for (i = 0; i < 6; i++) {
		if (a[i] != 0x00)
			all0 = 0;
		if (a[i] != 0xff)
			allff = 0;
	}
	return !all0 && !allff;
}

static int parse_bdaddr(const char *s, uint8_t out[6])
{
	unsigned int v[6];
	char tail;

	if (sscanf(s, "%2x:%2x:%2x:%2x:%2x:%2x%c", &v[0], &v[1], &v[2], &v[3],
		   &v[4], &v[5], &tail) != 6)
		return -1;
	for (int i = 0; i < 6; i++)
		out[i] = (uint8_t)v[i];
	return 0;
}

/* Resolve the address in display order. Returns 0 on success. */
static int resolve_bdaddr(const struct config *c, uint8_t disp[6])
{
	FILE *f;

	if (c->bdaddr_str[0]) {
		if (parse_bdaddr(c->bdaddr_str, disp) < 0) {
			fprintf(stderr, "mtk-bt-vhci: bad BDADDR in config\n");
			return -1;
		}
		return addr_valid(disp) ? 0 : -1;
	}
	f = fopen(c->bdaddr_file, "rb");
	if (!f) {
		fprintf(stderr, "mtk-bt-vhci: cannot open %s: %s\n",
			c->bdaddr_file, strerror(errno));
		return -1;
	}
	if (fread(disp, 1, 6, f) != 6) {
		fprintf(stderr, "mtk-bt-vhci: %s shorter than 6 bytes\n",
			c->bdaddr_file);
		fclose(f);
		return -1;
	}
	fclose(f);
	if (!addr_valid(disp)) {
		fprintf(stderr, "mtk-bt-vhci: address in %s is all-00/all-FF\n",
			c->bdaddr_file);
		return -1;
	}
	return 0;
}

static void log_addr(const char *what, const uint8_t disp[6])
{
	if (g_debug)
		fprintf(stderr, "mtk-bt-vhci: %s %02x:%02x:%02x:%02x:%02x:%02x\n",
			what, disp[0], disp[1], disp[2], disp[3], disp[4],
			disp[5]);
	else
		fprintf(stderr, "mtk-bt-vhci: %s xx:xx:xx:xx:%02x:%02x\n",
			what, disp[4], disp[5]);
}

/* ------------------------------------------------------------------ */
/* bridge state                                                        */
/* ------------------------------------------------------------------ */

static int g_stp = -1;
static int g_vh = -1;
static struct config g_cfg;
static uint8_t g_chip_addr[6];	/* bytes for 0xFC1A, wire order */
static int g_have_addr;
static int g_reset_pending;

static int vhci_write_pkt(const uint8_t *p, size_t n)
{
	ssize_t w;

	if (n > VHCI_MAX_WRITE) {
		fprintf(stderr,
			"mtk-bt-vhci: packet of %zu bytes exceeds vhci limit %d, dropped\n",
			n, VHCI_MAX_WRITE);
		g_st.vh_drop++;
		return 0;
	}
	do {
		w = write(g_vh, p, n);
	} while (w < 0 && errno == EINTR && !g_stop);
	if (w == (ssize_t)n) {
		g_st.vh_tx_pkts++;
		return 0;
	}
	if (w < 0) {
		fprintf(stderr, "mtk-bt-vhci: vhci write failed (type 0x%02x): %s\n",
			p[0], strerror(errno));
		g_st.vh_drop++;
		/* a vanished controller is not recoverable here */
		if (errno == EBADFD || errno == EIO)
			return -1;
		return 0;
	}
	fprintf(stderr, "mtk-bt-vhci: partial write to vhci (%zd of %zu)\n", w, n);
	return 0;
}

/* Re-send the BD address after a host-initiated reset. Other events that
 * arrive meanwhile are forwarded. */
static int forward_other(const uint8_t *p, size_t n)
{
	if (p[0] == H4_EVT && n >= 3 && p[1] == EVT_HW_ERROR) {
		fprintf(stderr, "mtk-bt-vhci: HW Error event during reapply\n");
		g_fatal = 1;
	}
	return vhci_write_pkt(p, n) < 0 ? -1 : 0;
}

static void reapply_addr(void)
{
	int st;

	st = sync_cmd(g_stp, OP_MTK_SET_BDADDR, g_chip_addr, 6,
		      REAPPLY_TIMEOUT_MS, NULL, forward_other);
	if (st == 0)
		fprintf(stderr, "mtk-bt-vhci: BD address re-applied after reset\n");
	else
		fprintf(stderr, "mtk-bt-vhci: BD address re-apply failed (%d)\n", st);
}

/* Packet from the controller -> vhci. */
static int on_stp_packet(void *ctx, const uint8_t *p, size_t n)
{
	(void)ctx;
	g_st.stp_rx_pkts++;
	if (g_debug)
		hexdump("stpbt->vhci", p, n);

	if (p[0] == H4_EVT && n >= 3 && p[1] == EVT_HW_ERROR) {
		fprintf(stderr,
			"mtk-bt-vhci: controller HW Error event (chip reset), exiting\n");
		vhci_write_pkt(p, n);
		g_fatal = 1;
		return -1;
	}
	/* Hold the Command Complete of the host's HCI_Reset until the address
	 * has been re-applied, so the host never sees an unconfigured chip. */
	if (g_reset_pending && n >= 7 && p[0] == H4_EVT &&
	    p[1] == EVT_CMD_COMPLETE &&
	    (uint16_t)(p[4] | (p[5] << 8)) == OP_RESET) {
		g_reset_pending = 0;
		if (g_cfg.reapply && g_have_addr)
			reapply_addr();
		if (g_fatal)
			return -1;
	}
	return vhci_write_pkt(p, n) < 0 ? -1 : 0;
}

/* One packet from vhci -> stpbt. Returns <0 if the bridge must exit. */
static int pump_vhci(void)
{
	uint8_t buf[STPBT_IO_SIZE];
	ssize_t r;

	r = read(g_vh, buf, sizeof(buf));
	if (r < 0) {
		if (errno == EAGAIN || errno == EINTR)
			return 0;
		fprintf(stderr, "mtk-bt-vhci: vhci read failed: %s\n", strerror(errno));
		return -1;
	}
	if (r == 0)
		return 0;
	g_st.vh_rx_pkts++;
	if (g_debug)
		hexdump("vhci->stpbt", buf, (size_t)r);
	if (buf[0] != H4_CMD && buf[0] != H4_ACL && buf[0] != H4_SCO &&
	    buf[0] != H4_ISO) {
		fprintf(stderr, "mtk-bt-vhci: ignoring vhci packet type 0x%02x\n",
			buf[0]);
		g_st.vh_drop++;
		return 0;
	}
	if (buf[0] == H4_CMD && r >= 3 &&
	    (uint16_t)(buf[1] | (buf[2] << 8)) == OP_RESET)
		g_reset_pending = 1;
	if (stp_write(g_stp, buf, (size_t)r) < 0) {
		fprintf(stderr, "mtk-bt-vhci: stpbt write failed: %s\n", strerror(errno));
		if (errno == EIO)
			return -1;	/* chip reset in progress (:546-549) */
		g_st.vh_drop++;
		return 0;
	}
	g_st.stp_tx_pkts++;
	return 0;
}

/* ------------------------------------------------------------------ */
/* setup                                                               */
/* ------------------------------------------------------------------ */

static int open_stpbt(void)
{
	int i, fd;

	for (i = 0; i < OPEN_TRIES && !g_stop; i++) {
		/* blocking on purpose, see header */
		fd = open(STPBT_DEV, O_RDWR | O_CLOEXEC);
		if (fd >= 0)
			return fd;
		if (errno != EIO && errno != EBUSY && errno != ENOENT &&
		    errno != ENODEV && errno != ENXIO && errno != EINTR)
			break;
		fprintf(stderr, "mtk-bt-vhci: open %s: %s (try %d/%d)\n",
			STPBT_DEV, strerror(errno), i + 1, OPEN_TRIES);
		msleep(1000);
	}
	fprintf(stderr, "mtk-bt-vhci: open %s failed: %s\n", STPBT_DEV,
		strerror(errno));
	return -1;
}

static void log_versions(int fd)
{
	uint32_t ver = 0;

	if (ioctl(fd, (int)COMBO_IOCTL_BT_IC_HW_VER, &ver) == 0)
		fprintf(stderr, "mtk-bt-vhci: BT HW version 0x%x\n", ver);
	else
		fprintf(stderr, "mtk-bt-vhci: HW_VER ioctl: %s\n", strerror(errno));
	ver = 0;
	if (ioctl(fd, (int)COMBO_IOCTL_BT_IC_FW_VER, &ver) == 0)
		fprintf(stderr, "mtk-bt-vhci: BT FW version 0x%x\n", ver);
	else
		fprintf(stderr, "mtk-bt-vhci: FW_VER ioctl: %s\n", strerror(errno));
}

static int pre_init(void)
{
	uint8_t disp[6];
	struct sync_ctx rsp;
	int st;

	st = sync_cmd(g_stp, OP_RESET, NULL, 0, SYNC_TIMEOUT_MS, NULL, NULL);
	if (st != 0) {
		fprintf(stderr, "mtk-bt-vhci: HCI_Reset failed (%d)\n", st);
		return -1;
	}
	fprintf(stderr, "mtk-bt-vhci: controller answered HCI_Reset\n");

	if (resolve_bdaddr(&g_cfg, disp) < 0) {
		fprintf(stderr,
			"mtk-bt-vhci: no usable BD address, leaving the chip default\n");
		return 0;
	}
	log_addr("BD address (configured)", disp);
	if (g_cfg.reverse) {
		for (int i = 0; i < 6; i++)
			g_chip_addr[i] = disp[5 - i];
	} else {
		memcpy(g_chip_addr, disp, 6);
	}

	st = sync_cmd(g_stp, OP_MTK_SET_BDADDR, g_chip_addr, 6,
		      SYNC_TIMEOUT_MS, NULL, NULL);
	if (st != 0) {
		fprintf(stderr, "mtk-bt-vhci: set BD address (0xFC1A) failed (%d)\n",
			st);
		return 0;	/* non-fatal: Bluetooth still works */
	}
	g_have_addr = 1;

	st = sync_cmd(g_stp, OP_READ_BD_ADDR, NULL, 0, SYNC_TIMEOUT_MS, &rsp, NULL);
	if (st == 0 && rsp.rsp_len >= 13) {
		uint8_t shown[6];

		for (int i = 0; i < 6; i++)
			shown[i] = rsp.rsp[12 - i];
		log_addr("BD address (controller)", shown);
		if (memcmp(rsp.rsp + 7, g_chip_addr, 6))
			fprintf(stderr,
				"mtk-bt-vhci: controller address differs from the one set; check BDADDR_ORDER\n");
	} else {
		fprintf(stderr, "mtk-bt-vhci: Read_BD_ADDR failed (%d)\n", st);
	}
	return 0;
}

static int open_vhci(void)
{
	static const uint8_t create[2] = { H4_VENDOR, 0x00 };
	uint8_t reply[16];
	uint64_t deadline = now_ms() + 2000;
	ssize_t r = -1;

	g_vh = open(VHCI_DEV, O_RDWR | O_NONBLOCK | O_CLOEXEC);
	if (g_vh < 0) {
		fprintf(stderr, "mtk-bt-vhci: open %s failed: %s\n", VHCI_DEV,
			strerror(errno));
		return -1;
	}
	if (write(g_vh, create, sizeof(create)) != (ssize_t)sizeof(create)) {
		fprintf(stderr, "mtk-bt-vhci: vhci create failed: %s\n",
			strerror(errno));
		return -1;
	}
	while (!g_stop) {
		uint64_t t = now_ms();
		int w;

		if (t >= deadline)
			break;
		w = wait_readable(g_vh, (int)(deadline - t));
		if (w < 0)
			break;
		if (w == 0)
			continue;
		r = read(g_vh, reply, sizeof(reply));
		if (r >= 0 || (errno != EAGAIN && errno != EINTR))
			break;
	}
	if (r != 4 || reply[0] != H4_VENDOR) {
		fprintf(stderr, "mtk-bt-vhci: bad vhci create reply (%zd bytes)\n", r);
		return -1;
	}
	fprintf(stderr, "mtk-bt-vhci: created hci%u\n", reply[2] | (reply[3] << 8));
	return 0;
}

static void shutdown_fds(void)
{
	/* vhci first so BlueZ drops the controller, then power off the chip */
	if (g_vh >= 0)
		close(g_vh);
	g_vh = -1;
	if (g_stp >= 0)
		close(g_stp);
	g_stp = -1;
}

static int main_loop(void)
{
	struct framer fr;
	uint64_t next_stat = now_ms() + COUNTER_PERIOD_MS;

	fr.len = 0;
	while (!g_stop && !g_fatal) {
		struct pollfd p[3];
		uint8_t buf[STPBT_IO_SIZE];
		uint64_t t;
		int r;

		p[0].fd = g_stp;
		p[0].events = POLLIN;
		p[1].fd = g_vh;
		p[1].events = POLLIN;
		p[2].fd = g_sigpipe[0];
		p[2].events = POLLIN;
		p[0].revents = p[1].revents = p[2].revents = 0;

		r = poll(p, 3, g_debug ? 10000 : -1);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			fprintf(stderr, "mtk-bt-vhci: poll failed: %s\n", strerror(errno));
			return 1;
		}
		if (g_stop)
			break;
		if (p[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
			fprintf(stderr, "mtk-bt-vhci: stpbt error/hangup\n");
			return 1;
		}
		if (p[1].revents & (POLLERR | POLLHUP | POLLNVAL)) {
			fprintf(stderr, "mtk-bt-vhci: vhci error/hangup\n");
			return 1;
		}
		if (p[0].revents & POLLIN) {
			ssize_t n = read(g_stp, buf, sizeof(buf));

			if (n < 0) {
				if (errno != EINTR && errno != EAGAIN) {
					fprintf(stderr,
						"mtk-bt-vhci: stpbt read failed: %s\n",
						strerror(errno));
					return 1;
				}
			} else if (n > 0) {
				g_st.stp_rx_bytes += (unsigned long)n;
				if (g_debug)
					hexdump("stpbt RX", buf, (size_t)n);
				if (framer_feed(&fr, buf, (size_t)n,
						on_stp_packet, NULL) < 0 &&
				    !g_fatal) {
					fprintf(stderr,
						"mtk-bt-vhci: vhci lost, exiting\n");
					return 1;
				}
			}
		}
		if (!g_fatal && (p[1].revents & POLLIN) && pump_vhci() < 0)
			return 1;
		if (g_debug && (t = now_ms()) >= next_stat) {
			next_stat = t + COUNTER_PERIOD_MS;
			fprintf(stderr,
				"mtk-bt-vhci: stats stp rx %lu B/%lu pkts tx %lu pkts, vhci rx %lu tx %lu drop %lu\n",
				g_st.stp_rx_bytes, g_st.stp_rx_pkts,
				g_st.stp_tx_pkts, g_st.vh_rx_pkts,
				g_st.vh_tx_pkts, g_st.vh_drop);
		}
	}
	return g_fatal ? 1 : 0;
}

int main(int argc, char **argv)
{
	struct sigaction sa;
	int rc = 1, i;

	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-v")) {
			g_cfg.debug = 1;
		} else {
			fprintf(stderr, "usage: %s [-v]\n", argv[0]);
			return 2;
		}
	}
	{
		int cli_debug = g_cfg.debug;

		load_config(&g_cfg);
		g_debug = g_cfg.debug || cli_debug;
	}

	if (pipe(g_sigpipe) < 0) {
		perror("mtk-bt-vhci: pipe");
		return 1;
	}
	for (i = 0; i < 2; i++) {
		int fl = fcntl(g_sigpipe[i], F_GETFL);

		fcntl(g_sigpipe[i], F_SETFD, FD_CLOEXEC);
		fcntl(g_sigpipe[i], F_SETFL, fl | O_NONBLOCK);
	}
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;	/* no SA_RESTART: interrupt blocking calls */
	sigemptyset(&sa.sa_mask);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);

	/* the WMT launcher signals readiness once the firmware is loaded */
	if (wait_for_path(READY_FILE, READY_WAIT_MS) < 0) {
		fprintf(stderr, "mtk-bt-vhci: %s did not appear\n", READY_FILE);
		return g_stop ? 0 : 1;
	}
	if (wait_for_path(STPBT_DEV, NODE_WAIT_MS) < 0) {
		fprintf(stderr, "mtk-bt-vhci: %s did not appear\n", STPBT_DEV);
		return g_stop ? 0 : 1;
	}
	g_stp = open_stpbt();
	if (g_stp < 0)
		return g_stop ? 0 : 1;
	log_versions(g_stp);

	if (pre_init() < 0 || g_stop)
		goto out;
	if (open_vhci() < 0 || g_stop)
		goto out;
	fprintf(stderr, "mtk-bt-vhci: bridge running%s\n", g_debug ? " (debug)" : "");
	rc = main_loop();
out:
	if (g_stop)
		rc = 0;
	shutdown_fds();
	fprintf(stderr, "mtk-bt-vhci: exiting (%d)\n", rc);
	return rc;
}

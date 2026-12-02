// SPDX-License-Identifier: Apache-2.0
/*
 * devonf-hfm-dump - inspect the MediaTek hf_manager sensor hub interface
 * (/dev/hf_manager) on the moto g73 5G (devonf, MT6855).
 *
 *   devonf-hfm-dump                     list registered sensor types (name,
 *                                       vendor, gain) and READY_STATUS
 *   devonf-hfm-dump -e TYPE [-n N] [-d ms]
 *                                       enable TYPE at ms interval (default
 *                                       200), print N events (default 10)
 *                                       with word[0..2] and word/gain, then
 *                                       disable
 *
 * Struct layouts are copied from the kernel tree (cited as kernel/...):
 *   kernel/drivers/misc/mediatek/sensor/2.0/core/hf_sensor_io.h
 *   kernel/drivers/misc/mediatek/sensor/2.0/core/hf_manager.c
 *   kernel/drivers/misc/mediatek/sensor/2.0/core/hf_sensor_type.h
 * The source is authoritative; sizes are asserted below.
 *
 * Build: cc -std=c99 -D_DEFAULT_SOURCE -O2 -o devonf-hfm-dump devonf-hfm-dump.c
 */

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define HFM_DEV "/dev/hf_manager"

/* hf_sensor_type.h:10-19,86: INVALID 0, ACCELEROMETER 1, MAGNETIC_FIELD 2,
 * GYROSCOPE 4, LIGHT 5, PRESSURE 6, PROXIMITY 8; SENSOR_MAX follows TAP=124,
 * so valid types are 1..124 (hf_manager.c:1394 rejects type >= SENSOR_MAX). */
#define SENSOR_TYPE_SENSOR_MAX 125

/* hf_sensor_io.h:12-21 (HF_MANAGER_SENSOR_DISABLE=0, _ENABLE=1) */
#define HF_MANAGER_SENSOR_DISABLE 0
#define HF_MANAGER_SENSOR_ENABLE  1

/* hf_sensor_io.h:23-32: event.action DATA_ACTION=0, FLUSH_ACTION=1, ... */
#define DATA_ACTION 0

/* hf_sensor_io.h:34-37 (packed, aligned 4) */
struct hf_manager_batch {
	int64_t delay;
	int64_t latency;
} __attribute__((packed, aligned(4)));

/* hf_sensor_io.h:39-46. Original has "uint8_t action : 4; uint8_t
 * down_sample : 1;" sharing one byte; on little-endian GCC action is the low
 * nibble, so the byte is written here as a plain uint8_t. */
struct hf_manager_cmd {
	uint8_t sensor_type;
	uint8_t action_flags;   /* action in bits 0-3, down_sample in bit 4 */
	uint8_t length;
	uint8_t padding[1];
	int8_t data[48] __attribute__((aligned(4)));
} __attribute__((packed, aligned(4)));

/* hf_sensor_io.h:48-58 ("accurancy" is the kernel's spelling) */
struct hf_manager_event {
	int64_t timestamp;
	uint8_t sensor_type;
	uint8_t accurancy;
	uint8_t action;
	uint8_t padding[1];
	int32_t word[16];
} __attribute__((packed, aligned(4)));

/* hf_sensor_io.h:60-66 */
struct sensor_info {
	uint8_t sensor_type;
	uint8_t padding[3];
	uint32_t gain;
	char name[16];
	char vendor[16];
} __attribute__((packed, aligned(4)));

/* hf_sensor_io.h:80-87 (union of bool status / int8_t byte[64]) */
struct ioctl_packet {
	uint8_t sensor_type;
	uint8_t padding[3];
	int8_t byte[64];        /* status is byte[0] */
} __attribute__((packed, aligned(4)));

_Static_assert(sizeof(struct hf_manager_batch) == 16, "hf_manager_batch size");
_Static_assert(sizeof(struct hf_manager_cmd) == 52, "hf_manager_cmd size");
_Static_assert(offsetof(struct hf_manager_cmd, data) == 4, "cmd data offset");
_Static_assert(sizeof(struct hf_manager_event) == 76, "hf_manager_event size");
_Static_assert(offsetof(struct hf_manager_event, word) == 12, "event word off");
_Static_assert(sizeof(struct sensor_info) == 40, "sensor_info size");
_Static_assert(sizeof(struct ioctl_packet) == 68, "ioctl_packet size");

/* hf_sensor_io.h:89,94,96 */
#define HF_MANAGER_REQUEST_REGISTER_STATUS _IOWR('a', 1, struct ioctl_packet)
#define HF_MANAGER_REQUEST_SENSOR_INFO     _IOWR('a', 6, struct ioctl_packet)
#define HF_MANAGER_REQUEST_READY_STATUS    _IOWR('a', 8, struct ioctl_packet)

static void usage(void)
{
	fprintf(stderr,
		"usage: devonf-hfm-dump                  list sensors\n"
		"       devonf-hfm-dump -e TYPE [-n N] [-d ms]\n"
		"                                        enable TYPE, print N events\n");
	exit(2);
}

static int packet_ioctl(int fd, unsigned long req, int type,
			struct ioctl_packet *p)
{
	memset(p, 0, sizeof(*p));
	p->sensor_type = (uint8_t)type;
	return ioctl(fd, req, p);
}

static int get_info(int fd, int type, struct sensor_info *si)
{
	struct ioctl_packet p;

	/* hf_manager.c:1415-1426: EINVAL if the type is not registered */
	if (packet_ioctl(fd, HF_MANAGER_REQUEST_SENSOR_INFO, type, &p) < 0)
		return -1;
	memcpy(si, p.byte, sizeof(*si));
	si->name[sizeof(si->name) - 1] = '\0';
	si->vendor[sizeof(si->vendor) - 1] = '\0';
	return 0;
}

static int send_cmd(int fd, int type, int action, int64_t delay_ns)
{
	struct hf_manager_cmd cmd;
	struct hf_manager_batch batch;

	memset(&cmd, 0, sizeof(cmd));
	memset(&batch, 0, sizeof(batch));
	batch.delay = delay_ns;
	batch.latency = 0;
	cmd.sensor_type = (uint8_t)type;
	cmd.action_flags = (uint8_t)(action & 0x0f);
	cmd.length = sizeof(batch);
	memcpy(cmd.data, &batch, sizeof(batch));
	/* hf_manager.c:1341-1356: write must be exactly sizeof(cmd) */
	if (write(fd, &cmd, sizeof(cmd)) != (ssize_t)sizeof(cmd)) {
		fprintf(stderr, "devonf-hfm-dump: write cmd (type %d action %d): %s\n",
			type, action, strerror(errno));
		return -1;
	}
	return 0;
}

static int do_list(int fd)
{
	struct ioctl_packet p;
	int t, n = 0;

	if (packet_ioctl(fd, HF_MANAGER_REQUEST_READY_STATUS, 0, &p) < 0)
		fprintf(stderr, "devonf-hfm-dump: READY_STATUS: %s\n",
			strerror(errno));
	else
		printf("ready: %s\n", p.byte[0] ? "yes" : "no");

	for (t = 1; t < SENSOR_TYPE_SENSOR_MAX; t++) {
		struct sensor_info si;

		if (packet_ioctl(fd, HF_MANAGER_REQUEST_REGISTER_STATUS, t, &p) < 0)
			continue;
		if (!p.byte[0])
			continue;
		if (get_info(fd, t, &si) < 0) {
			printf("type %3d  (registered, SENSOR_INFO failed: %s)\n",
			       t, strerror(errno));
			n++;
			continue;
		}
		printf("type %3d  name=%-15s vendor=%-15s gain=%u\n",
		       t, si.name, si.vendor, si.gain);
		n++;
	}
	printf("%d sensor type(s) registered\n", n);
	return 0;
}

static int do_events(int fd, int type, int count, int delay_ms)
{
	struct sensor_info si;
	struct pollfd pfd;
	int got = 0, idle = 0, rc = 0;
	double gain = 1.0;

	if (get_info(fd, type, &si) < 0) {
		fprintf(stderr, "devonf-hfm-dump: type %d not registered\n", type);
		return 1;
	}
	if (si.gain)
		gain = (double)si.gain;
	printf("type %d name=%s vendor=%s gain=%u\n", type, si.name, si.vendor,
	       si.gain);

	if (send_cmd(fd, type, HF_MANAGER_SENSOR_ENABLE,
		     (int64_t)delay_ms * 1000000LL) < 0)
		return 1;

	pfd.fd = fd;
	pfd.events = POLLIN;
	while (got < count && idle < 10) {
		struct hf_manager_event ev;
		int pr = poll(&pfd, 1, 1000);

		if (pr < 0) {
			if (errno == EINTR)
				continue;
			fprintf(stderr, "devonf-hfm-dump: poll: %s\n", strerror(errno));
			rc = 1;
			break;
		}
		if (pr == 0) {
			idle++;
			continue;
		}
		idle = 0;
		/* hf_manager.c:1313-1339: reads return whole events, 0 if empty */
		while (got < count &&
		       read(fd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
			if (ev.sensor_type != type || ev.action != DATA_ACTION)
				continue;
			printf("ts=%lld acc=%u raw=[%d %d %d] val=[%.3f %.3f %.3f]\n",
			       (long long)ev.timestamp, ev.accurancy,
			       ev.word[0], ev.word[1], ev.word[2],
			       ev.word[0] / gain, ev.word[1] / gain,
			       ev.word[2] / gain);
			got++;
		}
	}
	if (got < count) {
		fprintf(stderr, "devonf-hfm-dump: only %d of %d events\n", got, count);
		rc = rc ? rc : 1;
	}
	send_cmd(fd, type, HF_MANAGER_SENSOR_DISABLE, 0);
	return rc;
}

int main(int argc, char **argv)
{
	int fd, i, rc;
	int type = -1, count = 10, delay_ms = 200;

	for (i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-e") && i + 1 < argc)
			type = atoi(argv[++i]);
		else if (!strcmp(argv[i], "-n") && i + 1 < argc)
			count = atoi(argv[++i]);
		else if (!strcmp(argv[i], "-d") && i + 1 < argc)
			delay_ms = atoi(argv[++i]);
		else
			usage();
	}
	if (argc > 1 && type < 0)
		usage();
	if (argc > 1 && (type < 1 || type >= SENSOR_TYPE_SENSOR_MAX ||
			 count < 1 || delay_ms < 1))
		usage();

	fd = open(HFM_DEV, O_RDWR | O_NONBLOCK);
	if (fd < 0) {
		fprintf(stderr, "devonf-hfm-dump: open %s: %s (modprobe sensorhub?)\n",
			HFM_DEV, strerror(errno));
		return 1;
	}
	rc = type < 0 ? do_list(fd) : do_events(fd, type, count, delay_ms);
	close(fd);
	return rc;
}

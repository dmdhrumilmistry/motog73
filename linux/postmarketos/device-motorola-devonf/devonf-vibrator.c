// SPDX-License-Identifier: Apache-2.0
/*
 * devonf-vibrator - force-feedback bridge for the moto g73 5G (devonf) on
 * postmarketOS.
 *
 * The kernel exposes the motor as an LED-class device (drivers/leds/
 * regulator-vibrator.c): /sys/class/leds/vibrator/brightness, where
 * brightness > 0 enables the regulator (regulator_vibrator_set(), line 136)
 * and 0 disables it. The driver has no intensity control, so every effect is
 * rendered as "on for N ms".
 *
 * feedbackd wants an input device with force feedback, so this daemon creates
 * one through /dev/uinput ("devonf-vibrator"), stores uploaded effects, and on
 * EV_FF play events switches the LED on and arms a timer that switches it off.
 *
 * Fails soft: if the LED device never appears within 10 s, log and exit 0.
 *
 * Build: cc -std=c99 -D_DEFAULT_SOURCE -O2 -o devonf-vibrator devonf-vibrator.c
 */

#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/uinput.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>

#define LED_DIR      "/sys/class/leds/vibrator"
#define LED_BRIGHT   LED_DIR "/brightness"
#define LED_MAXFILE      LED_DIR "/max_brightness"
#define UINPUT_DEV   "/dev/uinput"
#define DEV_NAME     "devonf-vibrator"
#define WAIT_MS      10000
#define MAX_EFFECTS  16
#define DEF_LEN_MS   1000
#define CAP_LEN_MS   5000

static int sig_pipe[2] = { -1, -1 };

static void logmsg(const char *msg, const char *arg)
{
	if (arg)
		fprintf(stderr, "devonf-vibrator: %s: %s\n", msg, arg);
	else
		fprintf(stderr, "devonf-vibrator: %s\n", msg);
}

static void logerr(const char *what)
{
	fprintf(stderr, "devonf-vibrator: %s: %s\n", what, strerror(errno));
}

static void on_signal(int sig)
{
	int saved = errno;
	unsigned char b = (unsigned char)sig;

	if (write(sig_pipe[1], &b, 1) < 0) {
		/* nothing sensible to do in a handler */
	}
	errno = saved;
}

static void msleep(int ms)
{
	struct timespec ts;

	ts.tv_sec = ms / 1000;
	ts.tv_nsec = (long)(ms % 1000) * 1000000L;
	nanosleep(&ts, NULL);
}

static int write_str(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY);
	ssize_t n;

	if (fd < 0)
		return -1;
	n = write(fd, val, strlen(val));
	close(fd);
	return n < 0 ? -1 : 0;
}

static int read_int(const char *path, int def)
{
	char buf[32];
	ssize_t n;
	int fd = open(path, O_RDONLY);

	if (fd < 0)
		return def;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0)
		return def;
	buf[n] = '\0';
	return atoi(buf);
}

static int motor_set(int level)
{
	char buf[16];

	snprintf(buf, sizeof(buf), "%d", level);
	if (write_str(LED_BRIGHT, buf) < 0) {
		logerr("write " LED_BRIGHT);
		return -1;
	}
	return 0;
}

static int timer_arm(int tfd, int ms)
{
	struct itimerspec its;

	memset(&its, 0, sizeof(its));
	its.it_value.tv_sec = ms / 1000;
	its.it_value.tv_nsec = (long)(ms % 1000) * 1000000L;
	/* all-zero it_value disarms; never pass that for a real arm */
	if (ms > 0 && its.it_value.tv_sec == 0 && its.it_value.tv_nsec == 0)
		its.it_value.tv_nsec = 1;
	return timerfd_settime(tfd, 0, &its, NULL);
}

/* Stored effects, indexed by effect id (uinput ff_effects_max). */
struct slot {
	int used;
	int strength;   /* 0..0xffff */
	int length_ms;  /* already defaulted and capped */
};

static struct slot effects[MAX_EFFECTS];
static int gain = 0xffff;

static int effect_strength(const struct ff_effect *e)
{
	int a, b;

	switch (e->type) {
	case FF_RUMBLE:
		a = e->u.rumble.strong_magnitude;
		b = e->u.rumble.weak_magnitude;
		return a > b ? a : b;
	case FF_PERIODIC:
		a = e->u.periodic.magnitude;
		return a < 0 ? -a : a;
	case FF_CONSTANT:
		a = e->u.constant.level;
		return a < 0 ? -a : a;
	default:
		return 0;
	}
}

static void handle_upload(int ufd, int request_id)
{
	struct uinput_ff_upload up;

	memset(&up, 0, sizeof(up));
	up.request_id = request_id;
	if (ioctl(ufd, UI_BEGIN_FF_UPLOAD, &up) < 0) {
		logerr("UI_BEGIN_FF_UPLOAD");
		return;
	}
	up.retval = 0;
	if (up.effect.id < 0 || up.effect.id >= MAX_EFFECTS) {
		up.retval = -EINVAL;
	} else {
		struct slot *s = &effects[up.effect.id];
		int len = up.effect.replay.length;

		if (len <= 0)
			len = DEF_LEN_MS;
		if (len > CAP_LEN_MS)
			len = CAP_LEN_MS;
		s->used = 1;
		s->strength = effect_strength(&up.effect);
		s->length_ms = len;
	}
	if (ioctl(ufd, UI_END_FF_UPLOAD, &up) < 0)
		logerr("UI_END_FF_UPLOAD");
}

static void handle_erase(int ufd, int request_id)
{
	struct uinput_ff_erase er;

	memset(&er, 0, sizeof(er));
	er.request_id = request_id;
	if (ioctl(ufd, UI_BEGIN_FF_ERASE, &er) < 0) {
		logerr("UI_BEGIN_FF_ERASE");
		return;
	}
	er.retval = 0;
	if (er.effect_id < MAX_EFFECTS)
		memset(&effects[er.effect_id], 0, sizeof(effects[0]));
	if (ioctl(ufd, UI_END_FF_ERASE, &er) < 0)
		logerr("UI_END_FF_ERASE");
}

static void handle_play(int tfd, int max_level, int id, int value)
{
	struct slot *s;
	int strength;

	if (id < 0 || id >= MAX_EFFECTS || !effects[id].used)
		return;
	if (value <= 0) {
		timer_arm(tfd, 0);
		motor_set(0);
		return;
	}
	s = &effects[id];
	strength = (int)((long)s->strength * gain / 0xffff);
	if (strength <= 0) {
		timer_arm(tfd, 0);
		motor_set(0);
		return;
	}
	if (motor_set(max_level) == 0)
		timer_arm(tfd, s->length_ms);
}

static int setup_uinput(void)
{
	struct uinput_setup us;
	static const int ffbits[] = {
		FF_RUMBLE, FF_PERIODIC, FF_SINE, FF_SQUARE, FF_TRIANGLE,
		FF_CONSTANT, FF_GAIN
	};
	size_t i;
	int fd = open(UINPUT_DEV, O_RDWR | O_NONBLOCK);

	if (fd < 0) {
		logerr("open " UINPUT_DEV);
		return -1;
	}
	if (ioctl(fd, UI_SET_EVBIT, EV_FF) < 0) {
		logerr("UI_SET_EVBIT");
		goto fail;
	}
	for (i = 0; i < sizeof(ffbits) / sizeof(ffbits[0]); i++) {
		if (ioctl(fd, UI_SET_FFBIT, ffbits[i]) < 0) {
			logerr("UI_SET_FFBIT");
			goto fail;
		}
	}
	memset(&us, 0, sizeof(us));
	us.id.bustype = BUS_HOST;
	us.id.vendor = 0x0001;
	us.id.product = 0x0001;
	us.id.version = 1;
	snprintf(us.name, sizeof(us.name), "%s", DEV_NAME);
	us.ff_effects_max = MAX_EFFECTS;
	if (ioctl(fd, UI_DEV_SETUP, &us) < 0) {
		logerr("UI_DEV_SETUP");
		goto fail;
	}
	if (ioctl(fd, UI_DEV_CREATE) < 0) {
		logerr("UI_DEV_CREATE");
		goto fail;
	}
	return fd;
fail:
	close(fd);
	return -1;
}

int main(void)
{
	struct sigaction sa;
	struct pollfd pfd[3];
	int ufd, tfd, max_level, waited = 0, running = 1;

	while (access(LED_BRIGHT, W_OK) != 0 && waited < WAIT_MS) {
		msleep(250);
		waited += 250;
	}
	if (access(LED_BRIGHT, W_OK) != 0) {
		logmsg("no " LED_BRIGHT " after 10 s (regulator-vibrator "
		       "not bound?); nothing to do", NULL);
		return 0;
	}
	max_level = read_int(LED_MAXFILE, 255);
	if (max_level < 1)
		max_level = 1;

	if (pipe(sig_pipe) < 0) {
		logerr("pipe");
		return 1;
	}
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigemptyset(&sa.sa_mask);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);

	tfd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
	if (tfd < 0) {
		logerr("timerfd_create");
		return 1;
	}
	ufd = setup_uinput();
	if (ufd < 0)
		return 1;
	motor_set(0);
	logmsg("ready (input device " DEV_NAME ")", NULL);

	pfd[0].fd = ufd;
	pfd[0].events = POLLIN;
	pfd[1].fd = tfd;
	pfd[1].events = POLLIN;
	pfd[2].fd = sig_pipe[0];
	pfd[2].events = POLLIN;

	while (running) {
		if (poll(pfd, 3, -1) < 0) {
			if (errno == EINTR)
				continue;
			logerr("poll");
			break;
		}
		if (pfd[2].revents & POLLIN)
			break;
		if (pfd[1].revents & POLLIN) {
			uint64_t exp;

			if (read(tfd, &exp, sizeof(exp)) < 0 && errno != EAGAIN)
				logerr("read timerfd");
			motor_set(0);
		}
		if (pfd[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
			logmsg("uinput closed", NULL);
			break;
		}
		if (pfd[0].revents & POLLIN) {
			struct input_event ev;

			while (read(ufd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
				if (ev.type == EV_UINPUT && ev.code == UI_FF_UPLOAD)
					handle_upload(ufd, ev.value);
				else if (ev.type == EV_UINPUT &&
					 ev.code == UI_FF_ERASE)
					handle_erase(ufd, ev.value);
				else if (ev.type == EV_FF && ev.code == FF_GAIN)
					gain = ev.value & 0xffff;
				else if (ev.type == EV_FF)
					handle_play(tfd, max_level, ev.code,
						    ev.value);
			}
		}
	}

	motor_set(0);
	ioctl(ufd, UI_DEV_DESTROY);
	close(ufd);
	return 0;
}

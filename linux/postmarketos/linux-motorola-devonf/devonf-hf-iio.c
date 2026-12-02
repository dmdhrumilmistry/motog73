// SPDX-License-Identifier: GPL-2.0
/*
 * devonf-hf-iio: expose MediaTek "hf_manager" (sensor 2.0) sensors as IIO
 * devices so that iio-sensor-proxy works on the moto g73 5G (devonf).
 *
 * The stock sensor stack hands accelerometer / light / proximity data to
 * Android through /dev/hf_manager and a closed HAL. This module is a small
 * in-kernel hf_manager client: one client and one kthread cache the latest
 * DATA_ACTION event for each supported sensor type. Three IIO devices are
 * registered once the sensorhub reports the sensor:
 *
 *   hf-accel      in_accel_{x,y,z}_raw, in_accel_scale (SI units, m/s^2)
 *   hf-light      in_illuminance_input (lux)
 *   hf-proximity  in_proximity_raw (100 = near, 0 = far)
 *
 * Sensors are enabled on demand in read_raw() and disabled again after
 * IDLE_TIMEOUT_MS without a read, so the sensorhub sleeps when nobody
 * looks at the sensors.
 *
 * Derived from the usage in drivers/misc/mediatek/sensor/2.0/test/test_app2.c
 *
 * Copyright (C) 2025 postmarketOS devonf port
 */

#define pr_fmt(fmt) "devonf_hf_iio: " fmt

#include <linux/completion.h>
#include <linux/err.h>
#include <linux/iio/iio.h>
#include <linux/jiffies.h>
#include <linux/kernel.h>
#include <linux/kthread.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/workqueue.h>

#include "hf_manager.h"

#define PROBE_PERIOD_MS		2000
#define PROBE_TIMEOUT_MS	60000
#define POLL_TIMEOUT_MS		500
#define BATCH_DELAY_NS		(200LL * NSEC_PER_MSEC)
#define SAMPLE_WAIT_MS		300
#define IDLE_TIMEOUT_MS		5000
#define IDLE_CHECK_MS		1000
#define PROX_NEAR_RAW		100

static bool prox_invert;
module_param(prox_invert, bool, 0444);
MODULE_PARM_DESC(prox_invert, "Invert proximity: word[0] != 0 means near");

static unsigned int accel_negate;
module_param(accel_negate, uint, 0444);
MODULE_PARM_DESC(accel_negate, "Bitmask of accelerometer axes to negate (1=X 2=Y 4=Z)");

enum devonf_sensor {
	DEVONF_ACCEL,
	DEVONF_LIGHT,
	DEVONF_PROX,
	DEVONF_NUM,
};

struct devonf_sensor_desc {
	u8 hf_type;
	const char *name;
	const struct iio_chan_spec *channels;
	int num_channels;
};

/* Per-sensor state; also the iio_priv() of the registered device. */
struct devonf_sensor_state {
	enum devonf_sensor idx;
	struct iio_dev *indio_dev;
	u32 gain;

	/* data cache, written by the poll kthread */
	spinlock_t lock;
	bool valid;
	s32 word[3];
	struct completion done;

	/* protected by devonf.ctl_lock */
	bool enabled;
	unsigned long last_use;
};

static struct {
	struct platform_device *pdev;
	struct hf_client *client;
	struct task_struct *poll_task;
	struct mutex ctl_lock;
	struct delayed_work probe_work;
	struct delayed_work idle_work;
	unsigned long probe_deadline;
	struct devonf_sensor_state *sensor[DEVONF_NUM];
} devonf;

#define ACCEL_CHAN(_axis, _mod) {					\
	.type = IIO_ACCEL,						\
	.modified = 1,							\
	.channel2 = (_mod),						\
	.address = (_axis),						\
	.info_mask_separate = BIT(IIO_CHAN_INFO_RAW),			\
	.info_mask_shared_by_type = BIT(IIO_CHAN_INFO_SCALE),		\
}

static const struct iio_chan_spec devonf_accel_channels[] = {
	ACCEL_CHAN(0, IIO_MOD_X),
	ACCEL_CHAN(1, IIO_MOD_Y),
	ACCEL_CHAN(2, IIO_MOD_Z),
};

static const struct iio_chan_spec devonf_light_channels[] = {
	{
		.type = IIO_LIGHT,
		.info_mask_separate = BIT(IIO_CHAN_INFO_PROCESSED),
	},
};

static const struct iio_chan_spec devonf_prox_channels[] = {
	{
		.type = IIO_PROXIMITY,
		.info_mask_separate = BIT(IIO_CHAN_INFO_RAW),
	},
};

static const struct devonf_sensor_desc devonf_desc[DEVONF_NUM] = {
	[DEVONF_ACCEL] = {
		SENSOR_TYPE_ACCELEROMETER, "hf-accel",
		devonf_accel_channels, ARRAY_SIZE(devonf_accel_channels),
	},
	[DEVONF_LIGHT] = {
		SENSOR_TYPE_LIGHT, "hf-light",
		devonf_light_channels, ARRAY_SIZE(devonf_light_channels),
	},
	[DEVONF_PROX] = {
		SENSOR_TYPE_PROXIMITY, "hf-proximity",
		devonf_prox_channels, ARRAY_SIZE(devonf_prox_channels),
	},
};

/* ---- hf_manager control ------------------------------------------------ */

static int devonf_hf_command(struct devonf_sensor_state *st, bool enable)
{
	struct hf_manager_cmd cmd;
	struct hf_manager_batch *batch = (struct hf_manager_batch *)cmd.data;

	memset(&cmd, 0, sizeof(cmd));
	cmd.sensor_type = devonf_desc[st->idx].hf_type;
	cmd.action = enable ? HF_MANAGER_SENSOR_ENABLE :
			      HF_MANAGER_SENSOR_DISABLE;
	if (enable) {
		batch->delay = BATCH_DELAY_NS;
		batch->latency = 0;
	}
	return hf_client_control_sensor(devonf.client, &cmd);
}

/* Caller holds devonf.ctl_lock. */
static void devonf_set_enabled(struct devonf_sensor_state *st, bool enable)
{
	int ret;

	if (st->enabled == enable)
		return;

	if (enable) {
		spin_lock_bh(&st->lock);
		st->valid = false;
		spin_unlock_bh(&st->lock);
		reinit_completion(&st->done);
	}

	ret = devonf_hf_command(st, enable);
	if (ret < 0) {
		pr_warn("%s %s failed: %d\n", devonf_desc[st->idx].name,
			enable ? "enable" : "disable", ret);
		if (enable)
			return;
	}
	st->enabled = enable;
	if (enable)
		schedule_delayed_work(&devonf.idle_work,
				      msecs_to_jiffies(IDLE_CHECK_MS));
}

static void devonf_idle_work(struct work_struct *work)
{
	bool any = false;
	int i;

	mutex_lock(&devonf.ctl_lock);
	for (i = 0; i < DEVONF_NUM; i++) {
		struct devonf_sensor_state *st = devonf.sensor[i];

		if (!st || !st->enabled)
			continue;
		if (time_after(jiffies, st->last_use +
				msecs_to_jiffies(IDLE_TIMEOUT_MS)))
			devonf_set_enabled(st, false);
		if (st->enabled)
			any = true;
	}
	mutex_unlock(&devonf.ctl_lock);

	if (any)
		schedule_delayed_work(&devonf.idle_work,
				      msecs_to_jiffies(IDLE_CHECK_MS));
}

/* ---- event cache -------------------------------------------------------- */

static int devonf_poll_thread(void *arg)
{
	struct hf_manager_event ev[4];
	int n, i, k;

	while (!kthread_should_stop()) {
		memset(ev, 0, sizeof(ev));
		/* must use the timeout variant so kthread_stop() can't hang */
		n = hf_client_poll_sensor_timeout(devonf.client, ev,
				ARRAY_SIZE(ev),
				msecs_to_jiffies(POLL_TIMEOUT_MS));
		if (n <= 0)
			continue;
		for (i = 0; i < n; i++) {
			if (ev[i].action != DATA_ACTION)
				continue;
			for (k = 0; k < DEVONF_NUM; k++) {
				struct devonf_sensor_state *st =
					READ_ONCE(devonf.sensor[k]);

				if (!st || ev[i].sensor_type !=
						devonf_desc[k].hf_type)
					continue;
				spin_lock_bh(&st->lock);
				st->word[0] = ev[i].word[0];
				st->word[1] = ev[i].word[1];
				st->word[2] = ev[i].word[2];
				st->valid = true;
				spin_unlock_bh(&st->lock);
				complete_all(&st->done);
			}
		}
	}
	return 0;
}

/* ---- IIO ---------------------------------------------------------------- */

static int devonf_get_sample(struct devonf_sensor_state *st, s32 *word)
{
	long ret;

	mutex_lock(&devonf.ctl_lock);
	st->last_use = jiffies;
	devonf_set_enabled(st, true);
	if (!st->enabled) {
		mutex_unlock(&devonf.ctl_lock);
		return -EIO;
	}
	mutex_unlock(&devonf.ctl_lock);

	if (!READ_ONCE(st->valid)) {
		ret = wait_for_completion_interruptible_timeout(&st->done,
				msecs_to_jiffies(SAMPLE_WAIT_MS));
		if (ret < 0)
			return ret;
	}

	spin_lock_bh(&st->lock);
	if (!st->valid) {
		spin_unlock_bh(&st->lock);
		return -EAGAIN;
	}
	memcpy(word, st->word, sizeof(st->word));
	spin_unlock_bh(&st->lock);
	return 0;
}

static int devonf_read_raw(struct iio_dev *indio_dev,
			   struct iio_chan_spec const *chan,
			   int *val, int *val2, long mask)
{
	struct devonf_sensor_state *st = iio_priv(indio_dev);
	u32 gain = st->gain ? st->gain : 1;
	s32 word[3];
	int ret;

	switch (mask) {
	case IIO_CHAN_INFO_SCALE:
		/* accelerometer: raw / gain = m/s^2 */
		if (gain == 1) {
			*val = 1;
			*val2 = 0;
		} else {
			*val = 0;
			*val2 = div_u64(NSEC_PER_SEC, gain);
		}
		return IIO_VAL_INT_PLUS_NANO;

	case IIO_CHAN_INFO_RAW:
		ret = devonf_get_sample(st, word);
		if (ret)
			return ret;
		if (st->idx == DEVONF_ACCEL) {
			s32 v = word[chan->address];

			if (accel_negate & BIT(chan->address))
				v = -v;
			*val = v;
		} else {
			/* proximity: word[0] == 0 means near */
			bool near = word[0] == 0;

			if (prox_invert)
				near = !near;
			*val = near ? PROX_NEAR_RAW : 0;
		}
		return IIO_VAL_INT;

	case IIO_CHAN_INFO_PROCESSED: {
		u64 rem;

		ret = devonf_get_sample(st, word);
		if (ret)
			return ret;
		if (word[0] < 0)
			word[0] = 0;
		*val = word[0] / gain;
		rem = (u64)(word[0] % gain) * USEC_PER_SEC;
		*val2 = div_u64(rem, gain);
		return IIO_VAL_INT_PLUS_MICRO;
	}
	default:
		return -EINVAL;
	}
}

static const struct iio_info devonf_iio_info = {
	.read_raw = devonf_read_raw,
};

static int devonf_register_sensor(enum devonf_sensor idx)
{
	const struct devonf_sensor_desc *d = &devonf_desc[idx];
	struct devonf_sensor_state *st;
	struct sensor_info info;
	struct iio_dev *indio_dev;
	int ret;

	ret = hf_client_find_sensor(devonf.client, d->hf_type);
	if (ret < 0)
		return ret;

	memset(&info, 0, sizeof(info));
	ret = hf_client_get_sensor_info(devonf.client, d->hf_type, &info);
	if (ret < 0)
		return ret;

	indio_dev = iio_device_alloc(&devonf.pdev->dev, sizeof(*st));
	if (!indio_dev)
		return -ENOMEM;

	st = iio_priv(indio_dev);
	st->idx = idx;
	st->indio_dev = indio_dev;
	st->gain = info.gain ? info.gain : 1;
	spin_lock_init(&st->lock);
	init_completion(&st->done);

	indio_dev->name = d->name;
	indio_dev->modes = INDIO_DIRECT_MODE;
	indio_dev->info = &devonf_iio_info;
	indio_dev->channels = d->channels;
	indio_dev->num_channels = d->num_channels;

	ret = iio_device_register(indio_dev);
	if (ret) {
		iio_device_free(indio_dev);
		return ret;
	}

	WRITE_ONCE(devonf.sensor[idx], st);
	pr_info("registered %s (hf type %u, name '%.16s', gain %u)\n",
		d->name, d->hf_type, info.name, st->gain);
	return 0;
}

static void devonf_probe_work(struct work_struct *work)
{
	bool missing = false;
	int i;

	for (i = 0; i < DEVONF_NUM; i++) {
		if (devonf.sensor[i])
			continue;
		if (devonf_register_sensor(i) < 0)
			missing = true;
	}

	if (missing && time_before(jiffies, devonf.probe_deadline))
		schedule_delayed_work(&devonf.probe_work,
				      msecs_to_jiffies(PROBE_PERIOD_MS));
	else if (missing)
		pr_warn("some sensors never appeared in hf_manager; giving up\n");
}

/* ---- module ------------------------------------------------------------- */

static int __init devonf_hf_iio_init(void)
{
	int ret;

	mutex_init(&devonf.ctl_lock);
	INIT_DELAYED_WORK(&devonf.probe_work, devonf_probe_work);
	INIT_DELAYED_WORK(&devonf.idle_work, devonf_idle_work);

	devonf.pdev = platform_device_register_simple("devonf-hf-iio", -1,
						      NULL, 0);
	if (IS_ERR(devonf.pdev))
		return PTR_ERR(devonf.pdev);

	devonf.client = hf_client_create();
	if (!devonf.client) {
		ret = -ENOMEM;
		goto err_pdev;
	}

	devonf.poll_task = kthread_run(devonf_poll_thread, NULL,
				       "devonf_hf_iio");
	if (IS_ERR(devonf.poll_task)) {
		ret = PTR_ERR(devonf.poll_task);
		goto err_client;
	}

	devonf.probe_deadline = jiffies + msecs_to_jiffies(PROBE_TIMEOUT_MS);
	schedule_delayed_work(&devonf.probe_work, 0);
	return 0;

err_client:
	hf_client_destroy(devonf.client);
err_pdev:
	platform_device_unregister(devonf.pdev);
	return ret;
}

static void __exit devonf_hf_iio_exit(void)
{
	int i;

	cancel_delayed_work_sync(&devonf.probe_work);

	/* stop readers first; iio_device_unregister() waits for them */
	for (i = 0; i < DEVONF_NUM; i++)
		if (devonf.sensor[i])
			iio_device_unregister(devonf.sensor[i]->indio_dev);

	cancel_delayed_work_sync(&devonf.idle_work);
	mutex_lock(&devonf.ctl_lock);
	for (i = 0; i < DEVONF_NUM; i++)
		if (devonf.sensor[i])
			devonf_set_enabled(devonf.sensor[i], false);
	mutex_unlock(&devonf.ctl_lock);

	kthread_stop(devonf.poll_task);

	for (i = 0; i < DEVONF_NUM; i++) {
		struct devonf_sensor_state *st = devonf.sensor[i];

		if (!st)
			continue;
		WRITE_ONCE(devonf.sensor[i], NULL);
		iio_device_free(st->indio_dev);
	}

	hf_client_destroy(devonf.client);
	platform_device_unregister(devonf.pdev);
}

module_init(devonf_hf_iio_init);
module_exit(devonf_hf_iio_exit);

MODULE_DESCRIPTION("IIO front end for MediaTek hf_manager sensors (moto g73 5G)");
MODULE_LICENSE("GPL");

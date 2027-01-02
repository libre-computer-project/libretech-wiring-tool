// SPDX-License-Identifier: MIT
/*
 * Copyright (c) 2026 Libre Computer Project contributors
 *
 * Node-API binding for the Linux GPIO character device, uAPI v2 (Linux 5.10+).
 *
 *   chipInfo(path)                 -> { name, label, lines }
 *   lineInfo(path, offset)         -> { name, consumer, flags }
 *   request(path, offset, flags, debounceUs, value, consumer, onEvent|null) -> handle
 *   get(handle)                    -> 0 | 1
 *   set(handle, value)
 *   configure(handle, flags, debounceUs)
 *   close(handle)
 *
 * `flags` are the kernel's GPIO_V2_LINE_FLAG_* bits. onEvent(value, resync) runs
 * on the JavaScript thread. When events come faster than JavaScript takes them,
 * the surplus is dropped and one resync event reports the level that followed.
 *
 * Only Node-API is used, so one build serves every Node.js version.
 */
#define NAPI_VERSION 8
#include <node_api.h>

#include <errno.h>
#include <fcntl.h>
#include <linux/gpio.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#define EVENT_QUEUE_MAX	256	/* events waiting for JavaScript, per line */
#define KERNEL_EVENTS	64	/* events the kernel holds, per line */
#define RESYNC_MS	20	/* retry interval after dropped events */

struct line {
	int fd;
	int stop_fd;
	bool open;
	bool threaded;
	pthread_t thread;
	napi_threadsafe_function tsfn;
};

struct event {
	int value;
	bool resync;
};

static napi_value throw_errno(napi_env env, const char *what, int err)
{
	napi_value code, msg, error, num;
	char text[256];
	const char *name;

	switch (err) {
	case EACCES: name = "EACCES"; break;
	case EPERM: name = "EPERM"; break;
	case EBUSY: name = "EBUSY"; break;
	case ENOENT: name = "ENOENT"; break;
	case EINVAL: name = "EINVAL"; break;
	case ENXIO: name = "ENXIO"; break;
	case ENODEV: name = "ENODEV"; break;
	case ENOSPC: name = "ENOSPC"; break;
	case ENOTTY: name = "ENOTTY"; break;
	case EBADF: name = "EBADF"; break;
	default: name = "EGPIO"; break;
	}
	snprintf(text, sizeof(text), "%s: %s", what, strerror(err));
	napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &code);
	napi_create_string_utf8(env, text, NAPI_AUTO_LENGTH, &msg);
	napi_create_error(env, code, msg, &error);
	napi_create_int32(env, err, &num);
	napi_set_named_property(env, error, "errno", num);
	napi_throw(env, error);
	return NULL;
}

static napi_value throw_type(napi_env env, const char *msg)
{
	napi_throw_type_error(env, NULL, msg);
	return NULL;
}

static bool get_args(napi_env env, napi_callback_info info, size_t want, napi_value *argv)
{
	size_t argc = want;

	if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc < want) {
		throw_type(env, "missing argument");
		return false;
	}
	return true;
}

static bool get_string(napi_env env, napi_value v, char *buf, size_t size)
{
	size_t len;

	if (napi_get_value_string_utf8(env, v, buf, size, &len) != napi_ok) {
		throw_type(env, "expected a string");
		return false;
	}
	return true;
}

static bool get_u32(napi_env env, napi_value v, uint32_t *out)
{
	if (napi_get_value_uint32(env, v, out) != napi_ok) {
		throw_type(env, "expected a number");
		return false;
	}
	return true;
}

static void set_string(napi_env env, napi_value obj, const char *key, const char *s)
{
	napi_value v;

	napi_create_string_utf8(env, s, NAPI_AUTO_LENGTH, &v);
	napi_set_named_property(env, obj, key, v);
}

static void set_number(napi_env env, napi_value obj, const char *key, double n)
{
	napi_value v;

	napi_create_double(env, n, &v);
	napi_set_named_property(env, obj, key, v);
}

static napi_value chip_info(napi_env env, napi_callback_info info)
{
	struct gpiochip_info ci = { 0 };
	napi_value argv[1], obj;
	char path[128];
	int fd, err;

	if (!get_args(env, info, 1, argv) || !get_string(env, argv[0], path, sizeof(path)))
		return NULL;
	fd = open(path, O_RDWR | O_CLOEXEC);
	if (fd < 0)
		return throw_errno(env, path, errno);
	err = ioctl(fd, GPIO_GET_CHIPINFO_IOCTL, &ci) < 0 ? errno : 0;
	close(fd);
	if (err)
		return throw_errno(env, path, err);
	napi_create_object(env, &obj);
	set_string(env, obj, "name", ci.name);
	set_string(env, obj, "label", ci.label);
	set_number(env, obj, "lines", ci.lines);
	return obj;
}

static napi_value line_info(napi_env env, napi_callback_info info)
{
	struct gpio_v2_line_info li = { 0 };
	napi_value argv[2], obj;
	char path[128];
	int fd, err;

	if (!get_args(env, info, 2, argv) || !get_string(env, argv[0], path, sizeof(path)) ||
	    !get_u32(env, argv[1], &li.offset))
		return NULL;
	fd = open(path, O_RDWR | O_CLOEXEC);
	if (fd < 0)
		return throw_errno(env, path, errno);
	err = ioctl(fd, GPIO_V2_GET_LINEINFO_IOCTL, &li) < 0 ? errno : 0;
	close(fd);
	if (err)
		return throw_errno(env, path, err);
	napi_create_object(env, &obj);
	set_string(env, obj, "name", li.name);
	set_string(env, obj, "consumer", li.consumer);
	set_number(env, obj, "flags", (double)li.flags);
	return obj;
}

static void fill_config(struct gpio_v2_line_config *cfg, uint32_t flags, uint32_t debounce_us,
			int value)
{
	cfg->flags = flags;
	if (debounce_us) {
		cfg->attrs[cfg->num_attrs].attr.id = GPIO_V2_LINE_ATTR_ID_DEBOUNCE;
		cfg->attrs[cfg->num_attrs].attr.debounce_period_us = debounce_us;
		cfg->attrs[cfg->num_attrs].mask = 1;
		cfg->num_attrs++;
	}
	if (flags & GPIO_V2_LINE_FLAG_OUTPUT) {
		cfg->attrs[cfg->num_attrs].attr.id = GPIO_V2_LINE_ATTR_ID_OUTPUT_VALUES;
		cfg->attrs[cfg->num_attrs].attr.values = value ? 1 : 0;
		cfg->attrs[cfg->num_attrs].mask = 1;
		cfg->num_attrs++;
	}
}

static int read_level(int fd)
{
	struct gpio_v2_line_values v = { .mask = 1 };

	if (ioctl(fd, GPIO_V2_LINE_GET_VALUES_IOCTL, &v) < 0)
		return -errno;
	return v.bits & 1;
}

/* Runs on the JavaScript thread; env is NULL while the function is torn down. */
static void deliver(napi_env env, napi_value cb, void *ctx, void *data)
{
	struct event *ev = data;
	napi_value argv[2], recv;

	(void)ctx;
	if (env && cb) {
		napi_create_int32(env, ev->value, &argv[0]);
		napi_get_boolean(env, ev->resync, &argv[1]);
		napi_get_undefined(env, &recv);
		napi_call_function(env, recv, cb, 2, argv, NULL);
	}
	free(ev);
}

/* False when the event could not be queued. */
static bool post(struct line *l, int value, bool resync)
{
	struct event *ev = malloc(sizeof(*ev));

	if (!ev)
		return false;
	ev->value = value;
	ev->resync = resync;
	if (napi_call_threadsafe_function(l->tsfn, ev, napi_tsfn_nonblocking) != napi_ok) {
		free(ev);
		return false;
	}
	return true;
}

static int64_t monotonic_ms(void)
{
	struct timespec ts;

	if (clock_gettime(CLOCK_MONOTONIC, &ts) < 0)
		return 0;
	return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void *event_thread(void *arg)
{
	struct line *l = arg;
	struct gpio_v2_line_event evs[16];
	struct pollfd p[2] = {
		{ .fd = l->fd, .events = POLLIN },
		{ .fd = l->stop_fd, .events = POLLIN },
	};
	bool lost = false;
	int64_t resync_at = 0;
	ssize_t n;
	size_t i;
	int r, timeout;

	for (;;) {
		timeout = -1;
		if (lost) {
			int64_t rem = resync_at - monotonic_ms();
			timeout = rem > 0 ? (int)rem : 0;
		}
		r = poll(p, 2, timeout);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			break;
		}
		if (p[1].revents)
			break;
		if (r > 0) {
			if (p[0].revents & (POLLERR | POLLHUP | POLLNVAL))
				break;
			n = read(l->fd, evs, sizeof(evs));
			if (n <= 0) {
				if (n < 0 && (errno == EINTR || errno == EAGAIN))
					continue;
				break;
			}
			for (i = 0; i < (size_t)n / sizeof(evs[0]); i++) {
				if (!lost && !post(l, evs[i].id == GPIO_V2_LINE_EVENT_RISING_EDGE, false)) {
					lost = true;
					resync_at = monotonic_ms() + RESYNC_MS;
				}
			}
		}
		if (lost && (r == 0 || monotonic_ms() >= resync_at)) {
			r = read_level(l->fd);
			if (r < 0)
				break;
			if (post(l, r, true))
				lost = false;
			else
				resync_at = monotonic_ms() + RESYNC_MS;
		}
	}
	return NULL;
}

static void line_close(struct line *l)
{
	uint64_t one = 1;

	if (!l->open)
		return;
	l->open = false;
	if (l->threaded) {
		/* The thread never blocks on JavaScript, so this join is short. */
		while (write(l->stop_fd, &one, sizeof(one)) < 0 && errno == EINTR)
			;
		pthread_join(l->thread, NULL);
		napi_release_threadsafe_function(l->tsfn, napi_tsfn_abort);
	}
	if (l->stop_fd >= 0)
		close(l->stop_fd);
	close(l->fd);
}

static void line_finalize(napi_env env, void *data, void *hint)
{
	(void)env;
	(void)hint;
	line_close(data);
	free(data);
}

static int start_events(napi_env env, struct line *l, napi_value cb)
{
	pthread_attr_t attr;
	napi_value name;
	int err;

	l->stop_fd = eventfd(0, EFD_CLOEXEC);
	if (l->stop_fd < 0)
		return errno;
	napi_create_string_utf8(env, "lc-gpio", NAPI_AUTO_LENGTH, &name);
	if (napi_create_threadsafe_function(env, cb, NULL, name, EVENT_QUEUE_MAX, 1, NULL, NULL,
					    NULL, deliver, &l->tsfn) != napi_ok)
		return ENOMEM;
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 256 * 1024);
	err = pthread_create(&l->thread, &attr, event_thread, l);
	pthread_attr_destroy(&attr);
	if (err) {
		napi_release_threadsafe_function(l->tsfn, napi_tsfn_abort);
		return err;
	}
	l->threaded = true;
	return 0;
}

static napi_value request(napi_env env, napi_callback_info info)
{
	struct gpio_v2_line_request req = { .num_lines = 1 };
	uint32_t offset, flags, debounce, value;
	napi_value argv[7], handle;
	napi_valuetype type;
	struct line *l;
	char path[128];
	int fd, err;

	if (!get_args(env, info, 7, argv) || !get_string(env, argv[0], path, sizeof(path)) ||
	    !get_u32(env, argv[1], &offset) || !get_u32(env, argv[2], &flags) ||
	    !get_u32(env, argv[3], &debounce) || !get_u32(env, argv[4], &value) ||
	    !get_string(env, argv[5], req.consumer, sizeof(req.consumer)))
		return NULL;
	napi_typeof(env, argv[6], &type);

	req.offsets[0] = offset;
	req.event_buffer_size = KERNEL_EVENTS;
	fill_config(&req.config, flags, debounce, value);

	fd = open(path, O_RDWR | O_CLOEXEC);
	if (fd < 0)
		return throw_errno(env, path, errno);
	err = ioctl(fd, GPIO_V2_GET_LINE_IOCTL, &req) < 0 ? errno : 0;
	close(fd);
	if (err)
		return throw_errno(env, path, err);

	l = calloc(1, sizeof(*l));
	if (!l) {
		close(req.fd);
		return throw_errno(env, path, ENOMEM);
	}
	l->fd = req.fd;
	l->stop_fd = -1;
	l->open = true;
	if (type == napi_function) {
		err = start_events(env, l, argv[6]);
		if (err) {
			line_close(l);
			free(l);
			return throw_errno(env, path, err);
		}
	}
	if (napi_create_external(env, l, line_finalize, NULL, &handle) != napi_ok) {
		line_close(l);
		free(l);
		return throw_errno(env, path, ENOMEM);
	}
	return handle;
}

static struct line *get_line(napi_env env, napi_value v)
{
	struct line *l = NULL;
	napi_valuetype type;

	if (napi_typeof(env, v, &type) != napi_ok || type != napi_external ||
	    napi_get_value_external(env, v, (void **)&l) != napi_ok || !l) {
		throw_type(env, "expected a line handle");
		return NULL;
	}
	if (!l->open) {
		throw_errno(env, "line is closed", EBADF);
		return NULL;
	}
	return l;
}

static napi_value line_get(napi_env env, napi_callback_info info)
{
	napi_value argv[1], out;
	struct line *l;
	int v;

	if (!get_args(env, info, 1, argv) || !(l = get_line(env, argv[0])))
		return NULL;
	v = read_level(l->fd);
	if (v < 0)
		return throw_errno(env, "read", -v);
	napi_create_int32(env, v, &out);
	return out;
}

static napi_value line_set(napi_env env, napi_callback_info info)
{
	struct gpio_v2_line_values v = { .mask = 1 };
	napi_value argv[2];
	struct line *l;
	uint32_t value;

	if (!get_args(env, info, 2, argv) || !(l = get_line(env, argv[0])) ||
	    !get_u32(env, argv[1], &value))
		return NULL;
	v.bits = value ? 1 : 0;
	if (ioctl(l->fd, GPIO_V2_LINE_SET_VALUES_IOCTL, &v) < 0)
		return throw_errno(env, "write", errno);
	return NULL;
}

static napi_value line_configure(napi_env env, napi_callback_info info)
{
	struct gpio_v2_line_config cfg = { 0 };
	uint32_t flags, debounce;
	napi_value argv[3];
	struct line *l;

	if (!get_args(env, info, 3, argv) || !(l = get_line(env, argv[0])) ||
	    !get_u32(env, argv[1], &flags) || !get_u32(env, argv[2], &debounce))
		return NULL;
	fill_config(&cfg, flags, debounce, 0);
	if (ioctl(l->fd, GPIO_V2_LINE_SET_CONFIG_IOCTL, &cfg) < 0)
		return throw_errno(env, "configure", errno);
	return NULL;
}

static napi_value line_close_js(napi_env env, napi_callback_info info)
{
	napi_value argv[1];
	struct line *l = NULL;

	if (!get_args(env, info, 1, argv))
		return NULL;
	if (napi_get_value_external(env, argv[0], (void **)&l) != napi_ok || !l)
		return throw_type(env, "expected a line handle");
	line_close(l);
	return NULL;
}

NAPI_MODULE_INIT()
{
	static const struct {
		const char *name;
		napi_callback cb;
	} fns[] = {
		{ "chipInfo", chip_info },
		{ "lineInfo", line_info },
		{ "request", request },
		{ "get", line_get },
		{ "set", line_set },
		{ "configure", line_configure },
		{ "close", line_close_js },
	};
	napi_value fn;
	size_t i;

	for (i = 0; i < sizeof(fns) / sizeof(fns[0]); i++) {
		napi_create_function(env, fns[i].name, NAPI_AUTO_LENGTH, fns[i].cb, NULL, &fn);
		napi_set_named_property(env, exports, fns[i].name, fn);
	}
	return exports;
}

// SPDX-License-Identifier: GPL-3.0-or-later
//
// kwe-capture-worker: game mode's screen source.
//
// Asks KWin (zkde_screencast_unstable_v1, region stream) for a PipeWire
// feed of the whole workspace, scaled down by the compositor, and
// publishes every frame into a frame file (docs/FRAME_PROTOCOL_V1.md) that
// kwe-led-worker samples exactly like a renderer's. The daemon starts it
// while a fullscreen window covers every display and stops it afterwards.
//
// Bounds: one stream, shared-memory buffers only, frames at most
// MAX_SIDE x MAX_SIDE, one frame file of two slots created once. Anything
// unexpected (stream closed, size change, compositor gone) ends the process
// with a non-zero status; the daemon restarts it within its budget.
//
// Exit status: 0 stopped by a signal, 2 usage, 3 no compositor support,
// 4 stream failed or closed, 5 frame file, 6 PipeWire.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <wayland-client.h>

#include "xdg-output-client.h"
#include "zkde-screencast-client.h"

#define MAX_OUTPUTS 16
#define MAX_SIDE 1024
#define DEFAULT_WIDTH 256
#define MIN_WIDTH 32
#define MAX_RATE_HZ 30

// Frame protocol v1 (crates/kwe-frame-protocol).
#define HEADER_BYTES 64
#define SLOT_COUNT 2
#define OFFSET_VERSION 8
#define OFFSET_HEADER_BYTES 12
#define OFFSET_FILE_BYTES 16
#define OFFSET_WIDTH 24
#define OFFSET_HEIGHT 28
#define OFFSET_STRIDE 32
#define OFFSET_PIXEL_FORMAT 36
#define OFFSET_SLOT_COUNT 40
#define OFFSET_GENERATION 48
#define OFFSET_ACTIVE_SLOT 56
#define OFFSET_PRODUCER_STATE 60
#define PIXEL_FORMAT_BGRA8888_PREMULTIPLIED 1
#define STATE_STARTING 1
#define STATE_RUNNING 2
#define STATE_STOPPING 3

struct output {
    struct wl_output *wl;
    struct zxdg_output_v1 *xdg;
    int32_t x, y, w, h;
    bool positioned, sized;
};

static struct {
    // Wayland
    struct wl_display *display;
    struct zkde_screencast_unstable_v1 *screencast;
    struct zxdg_output_manager_v1 *xdg_manager;
    struct output outputs[MAX_OUTPUTS];
    int output_count;
    struct zkde_screencast_stream_unstable_v1 *cast;
    uint32_t node;
    bool cast_failed, cast_closed;

    // PipeWire
    struct pw_main_loop *loop;
    struct pw_stream *stream;
    struct spa_video_info_raw format;
    bool have_format;
    int rate_hz;

    // Frame file
    const char *path;
    uint8_t *map;
    size_t map_bytes;
    uint32_t width, height;
    bool created;
    uint64_t published;

    int exit_code;
    bool stopping;
} g;

static void fail(int code, const char *why) {
    fprintf(stderr, "event=capture.failed detail=%s\n", why);
    if (g.exit_code == 0) {
        g.exit_code = code;
    }
    if (g.loop) {
        pw_main_loop_quit(g.loop);
    }
}

// ---------------------------------------------------------------- Wayland

static void xdg_position(void *data, struct zxdg_output_v1 *xdg, int32_t x, int32_t y) {
    struct output *o = data;
    (void)xdg;
    o->x = x;
    o->y = y;
    o->positioned = true;
}
static void xdg_size(void *data, struct zxdg_output_v1 *xdg, int32_t w, int32_t h) {
    struct output *o = data;
    (void)xdg;
    o->w = w;
    o->h = h;
    o->sized = true;
}
static void xdg_done(void *data, struct zxdg_output_v1 *xdg) { (void)data; (void)xdg; }
static void xdg_name(void *data, struct zxdg_output_v1 *xdg, const char *name) { (void)data; (void)xdg; (void)name; }
static void xdg_description(void *data, struct zxdg_output_v1 *xdg, const char *text) { (void)data; (void)xdg; (void)text; }
static const struct zxdg_output_v1_listener xdg_listener = {
    .logical_position = xdg_position,
    .logical_size = xdg_size,
    .done = xdg_done,
    .name = xdg_name,
    .description = xdg_description,
};

static void registry_global(void *data, struct wl_registry *registry, uint32_t name, const char *interface, uint32_t version) {
    (void)data;
    if (strcmp(interface, zkde_screencast_unstable_v1_interface.name) == 0) {
        // Region streams need 3. Stay below 6: from there the node id comes
        // as an object serial instead of the `created` event.
        if (version >= 3) {
            g.screencast = wl_registry_bind(registry, name, &zkde_screencast_unstable_v1_interface, version < 5 ? version : 5);
        }
    } else if (strcmp(interface, zxdg_output_manager_v1_interface.name) == 0) {
        g.xdg_manager = wl_registry_bind(registry, name, &zxdg_output_manager_v1_interface, version < 2 ? version : 2);
    } else if (strcmp(interface, wl_output_interface.name) == 0 && g.output_count < MAX_OUTPUTS) {
        g.outputs[g.output_count++].wl = wl_registry_bind(registry, name, &wl_output_interface, 1);
    }
}
static void registry_remove(void *data, struct wl_registry *registry, uint32_t name) { (void)data; (void)registry; (void)name; }
static const struct wl_registry_listener registry_listener = { registry_global, registry_remove };

static void cast_closed(void *data, struct zkde_screencast_stream_unstable_v1 *cast) {
    (void)data;
    (void)cast;
    g.cast_closed = true;
}
static void cast_created(void *data, struct zkde_screencast_stream_unstable_v1 *cast, uint32_t node) {
    (void)data;
    (void)cast;
    g.node = node;
}
static void cast_failed(void *data, struct zkde_screencast_stream_unstable_v1 *cast, const char *error) {
    (void)data;
    (void)cast;
    fprintf(stderr, "event=capture.compositor_refused detail=%.200s\n", error ? error : "");
    g.cast_failed = true;
}
static void cast_serial(void *data, struct zkde_screencast_stream_unstable_v1 *cast, uint32_t hi, uint32_t lo) {
    (void)data; (void)cast; (void)hi; (void)lo;
}
static const struct zkde_screencast_stream_unstable_v1_listener cast_listener = {
    .closed = cast_closed,
    .created = cast_created,
    .failed = cast_failed,
    .serial = cast_serial,
};

// The logical bounding box of every output.
static bool workspace(int32_t *x, int32_t *y, int32_t *w, int32_t *h) {
    int64_t left = INT32_MAX, top = INT32_MAX, right = INT32_MIN, bottom = INT32_MIN;
    for (int i = 0; i < g.output_count; i++) {
        const struct output *o = &g.outputs[i];
        if (!o->positioned || !o->sized || o->w <= 0 || o->h <= 0) {
            continue;
        }
        if (o->x < left) left = o->x;
        if (o->y < top) top = o->y;
        if ((int64_t)o->x + o->w > right) right = (int64_t)o->x + o->w;
        if ((int64_t)o->y + o->h > bottom) bottom = (int64_t)o->y + o->h;
    }
    if (right <= left || bottom <= top || right - left > 65535 || bottom - top > 65535) {
        return false;
    }
    *x = (int32_t)left;
    *y = (int32_t)top;
    *w = (int32_t)(right - left);
    *h = (int32_t)(bottom - top);
    return true;
}

// ------------------------------------------------------------- frame file

static void put32(uint32_t offset, uint32_t value) { memcpy(g.map + offset, &value, 4); }
static void put64(uint32_t offset, uint64_t value) { memcpy(g.map + offset, &value, 8); }

static bool create_frame_file(uint32_t width, uint32_t height) {
    size_t slot = (size_t)width * height * 4;
    size_t bytes = HEADER_BYTES + slot * SLOT_COUNT;
    int fd = open(g.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) {
        return false;
    }
    if (ftruncate(fd, (off_t)bytes) != 0) {
        close(fd);
        unlink(g.path);
        return false;
    }
    void *map = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (map == MAP_FAILED) {
        unlink(g.path);
        return false;
    }
    g.created = true;
    g.map = map;
    g.map_bytes = bytes;
    g.width = width;
    g.height = height;
    memcpy(g.map, "KWEFRM1\0", 8);
    put32(OFFSET_VERSION, 1);
    put32(OFFSET_HEADER_BYTES, HEADER_BYTES);
    put64(OFFSET_FILE_BYTES, bytes);
    put32(OFFSET_WIDTH, width);
    put32(OFFSET_HEIGHT, height);
    put32(OFFSET_STRIDE, width * 4);
    put32(OFFSET_PIXEL_FORMAT, PIXEL_FORMAT_BGRA8888_PREMULTIPLIED);
    put32(OFFSET_SLOT_COUNT, SLOT_COUNT);
    put64(OFFSET_GENERATION, 0);
    put32(OFFSET_ACTIVE_SLOT, 0);
    put32(OFFSET_PRODUCER_STATE, STATE_STARTING);
    return true;
}

// Seqlock publish, the same order as SharedFrameWriter::publish: odd
// generation, write the inactive slot, switch, even generation.
static void publish(const uint8_t *pixels, uint32_t stride, bool opaque) {
    uint64_t *generation = (uint64_t *)(g.map + OFFSET_GENERATION);
    uint32_t *active = (uint32_t *)(g.map + OFFSET_ACTIVE_SLOT);
    uint32_t *state = (uint32_t *)(g.map + OFFSET_PRODUCER_STATE);

    uint64_t starting = __atomic_load_n(generation, __ATOMIC_ACQUIRE);
    uint64_t odd = (starting % 2 == 0) ? starting + 1 : starting + 2;
    __atomic_store_n(generation, odd, __ATOMIC_SEQ_CST);

    uint32_t next = (__atomic_load_n(active, __ATOMIC_RELAXED) + 1) % SLOT_COUNT;
    size_t row = (size_t)g.width * 4;
    uint8_t *slot = g.map + HEADER_BYTES + (size_t)next * row * g.height;
    for (uint32_t y = 0; y < g.height; y++) {
        uint8_t *out = slot + (size_t)y * row;
        memcpy(out, pixels + (size_t)y * stride, row);
        if (opaque) {
            // BGRx: the fourth byte is padding, the frame file wants alpha.
            for (size_t i = 3; i < row; i += 4) {
                out[i] = 0xff;
            }
        }
    }
    __atomic_store_n(active, next, __ATOMIC_RELAXED);
    __atomic_store_n(state, STATE_RUNNING, __ATOMIC_RELAXED);
    __atomic_store_n(generation, odd + 1, __ATOMIC_SEQ_CST);
    g.published++;
}

// --------------------------------------------------------------- PipeWire

static void on_param_changed(void *data, uint32_t id, const struct spa_pod *param) {
    (void)data;
    if (!param || id != SPA_PARAM_Format) {
        return;
    }
    struct spa_video_info_raw format;
    if (spa_format_video_raw_parse(param, &format) < 0) {
        fail(6, "unreadable stream format");
        return;
    }
    if (format.format != SPA_VIDEO_FORMAT_BGRx && format.format != SPA_VIDEO_FORMAT_BGRA) {
        fail(6, "unexpected pixel format");
        return;
    }
    uint32_t width = format.size.width, height = format.size.height;
    if (width == 0 || height == 0 || width > MAX_SIDE || height > MAX_SIDE) {
        fail(6, "stream size out of bounds");
        return;
    }
    if (!g.created) {
        if (!create_frame_file(width, height)) {
            fprintf(stderr, "event=capture.frame_file_failed errno=%d\n", errno);
            fail(5, "cannot create the frame file");
            return;
        }
        fprintf(stderr, "event=capture.streaming width=%u height=%u rate_hz=%d\n", width, height, g.rate_hz);
    } else if (width != g.width || height != g.height) {
        // The file's size is fixed at creation; a fresh process follows.
        fail(4, "stream size changed");
        return;
    }
    g.format = format;
    g.have_format = true;

    // Shared memory only: the frame is a few hundred pixels wide and is
    // read on the CPU anyway.
    uint8_t buffer[256];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
    const struct spa_pod *params[1];
    params[0] = spa_pod_builder_add_object(&builder, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
                                           SPA_PARAM_BUFFERS_dataType,
                                           SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemPtr) | (1 << SPA_DATA_MemFd)));
    pw_stream_update_params(g.stream, params, 1);
}

static void on_state_changed(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    (void)data;
    (void)old;
    if (state == PW_STREAM_STATE_ERROR) {
        fprintf(stderr, "event=capture.stream_error detail=%.200s\n", error ? error : "");
        fail(6, "stream error");
    } else if (state == PW_STREAM_STATE_UNCONNECTED && g.have_format && !g.stopping) {
        fail(4, "stream disconnected");
    }
}

static void on_process(void *data) {
    (void)data;
    // Only the newest buffer matters.
    struct pw_buffer *buffer = NULL;
    for (;;) {
        struct pw_buffer *next = pw_stream_dequeue_buffer(g.stream);
        if (!next) {
            break;
        }
        if (buffer) {
            pw_stream_queue_buffer(g.stream, buffer);
        }
        buffer = next;
    }
    if (!buffer) {
        return;
    }
    const struct spa_data *d = &buffer->buffer->datas[0];
    if (g.have_format && g.map && buffer->buffer->n_datas >= 1 && d->data && d->chunk) {
        uint32_t stride = d->chunk->stride > 0 ? (uint32_t)d->chunk->stride : g.width * 4;
        uint64_t needed = (uint64_t)stride * (g.height - 1) + (uint64_t)g.width * 4;
        uint64_t offset = d->chunk->offset;
        if (stride >= g.width * 4 && d->chunk->size > 0 && offset + needed <= d->maxsize) {
            publish((const uint8_t *)d->data + offset, stride, g.format.format == SPA_VIDEO_FORMAT_BGRx);
        }
    }
    pw_stream_queue_buffer(g.stream, buffer);
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .param_changed = on_param_changed,
    .state_changed = on_state_changed,
    .process = on_process,
};

static void on_wayland(void *data, int fd, uint32_t mask) {
    (void)data;
    (void)fd;
    if (mask & (SPA_IO_ERR | SPA_IO_HUP)) {
        fail(4, "compositor connection lost");
        return;
    }
    if (wl_display_dispatch(g.display) < 0) {
        fail(4, "compositor connection lost");
        return;
    }
    if (g.cast_closed || g.cast_failed) {
        fail(4, "the compositor closed the stream");
    }
}

static void on_signal(void *data, int number) {
    (void)data;
    (void)number;
    pw_main_loop_quit(g.loop);
}

// -------------------------------------------------------------------- main

static int usage(void) {
    fprintf(stderr, "usage: kwe-capture-worker --output PATH [--width %d..%d] [--rate-hz 1..%d]\n", MIN_WIDTH, MAX_SIDE, MAX_RATE_HZ);
    return 2;
}

int main(int argc, char **argv) {
    int target_width = DEFAULT_WIDTH;
    g.rate_hz = 20;
    for (int i = 1; i < argc; i++) {
        const char *value = i + 1 < argc ? argv[i + 1] : NULL;
        if (strcmp(argv[i], "--output") == 0 && value) {
            g.path = value;
        } else if (strcmp(argv[i], "--width") == 0 && value) {
            target_width = atoi(value);
        } else if (strcmp(argv[i], "--rate-hz") == 0 && value) {
            g.rate_hz = atoi(value);
        } else {
            return usage();
        }
        i++;
    }
    if (!g.path || g.path[0] != '/' || target_width < MIN_WIDTH || target_width > MAX_SIDE || g.rate_hz < 1 || g.rate_hz > MAX_RATE_HZ) {
        return usage();
    }

    g.display = wl_display_connect(NULL);
    if (!g.display) {
        fprintf(stderr, "event=capture.failed detail=no Wayland display\n");
        return 3;
    }
    struct wl_registry *registry = wl_display_get_registry(g.display);
    wl_registry_add_listener(registry, &registry_listener, NULL);
    if (wl_display_roundtrip(g.display) < 0 || !g.screencast || !g.xdg_manager || g.output_count == 0) {
        fprintf(stderr, "event=capture.failed detail=the compositor offers no region screencast\n");
        return 3;
    }
    for (int i = 0; i < g.output_count; i++) {
        g.outputs[i].xdg = zxdg_output_manager_v1_get_xdg_output(g.xdg_manager, g.outputs[i].wl);
        zxdg_output_v1_add_listener(g.outputs[i].xdg, &xdg_listener, &g.outputs[i]);
    }
    int32_t x, y, w, h;
    if (wl_display_roundtrip(g.display) < 0 || !workspace(&x, &y, &w, &h)) {
        fprintf(stderr, "event=capture.failed detail=no output geometry\n");
        return 3;
    }
    double scale = (double)target_width / (double)w;
    if (scale > 1.0) {
        scale = 1.0;
    }
    // Keep the scaled height inside the bound for a very tall workspace.
    if ((double)h * scale > MAX_SIDE) {
        scale = (double)MAX_SIDE / (double)h;
    }
    g.cast = zkde_screencast_unstable_v1_stream_region(g.screencast, x, y, (uint32_t)w, (uint32_t)h, wl_fixed_from_double(scale),
                                                         ZKDE_SCREENCAST_UNSTABLE_V1_POINTER_HIDDEN);
    zkde_screencast_stream_unstable_v1_add_listener(g.cast, &cast_listener, NULL);
    while (!g.node && !g.cast_failed && !g.cast_closed) {
        if (wl_display_dispatch(g.display) < 0) {
            fprintf(stderr, "event=capture.failed detail=compositor connection lost\n");
            return 4;
        }
    }
    if (!g.node) {
        return 4;
    }
    fprintf(stderr, "event=capture.region x=%d y=%d width=%d height=%d scale=%.4f node=%u\n", x, y, w, h, scale, g.node);

    pw_init(NULL, NULL);
    g.loop = pw_main_loop_new(NULL);
    if (!g.loop) {
        return 6;
    }
    struct pw_loop *loop = pw_main_loop_get_loop(g.loop);
    pw_loop_add_signal(loop, SIGTERM, on_signal, NULL);
    pw_loop_add_signal(loop, SIGINT, on_signal, NULL);
    pw_loop_add_io(loop, wl_display_get_fd(g.display), SPA_IO_IN | SPA_IO_ERR | SPA_IO_HUP, false, on_wayland, NULL);

    g.stream = pw_stream_new_simple(loop, "kwe-capture-worker",
                                    pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture",
                                                      PW_KEY_MEDIA_ROLE, "Screen", NULL),
                                    &stream_events, NULL);
    if (!g.stream) {
        return 6;
    }
    uint8_t buffer[1024];
    struct spa_pod_builder builder = SPA_POD_BUILDER_INIT(buffer, sizeof(buffer));
    const struct spa_pod *params[1];
    params[0] = spa_pod_builder_add_object(
        &builder, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(3, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRA),
        SPA_FORMAT_VIDEO_size, SPA_POD_CHOICE_RANGE_Rectangle(&SPA_RECTANGLE(DEFAULT_WIDTH, 144), &SPA_RECTANGLE(1, 1), &SPA_RECTANGLE(MAX_SIDE, MAX_SIDE)),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(0, 1)),
        SPA_FORMAT_VIDEO_maxFramerate,
        SPA_POD_CHOICE_RANGE_Fraction(&SPA_FRACTION(g.rate_hz, 1), &SPA_FRACTION(1, 1), &SPA_FRACTION(g.rate_hz, 1)));
    if (pw_stream_connect(g.stream, PW_DIRECTION_INPUT, g.node, PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params, 1) < 0) {
        fprintf(stderr, "event=capture.failed detail=cannot connect to the stream\n");
        return 6;
    }
    wl_display_flush(g.display);

    pw_main_loop_run(g.loop);
    g.stopping = true;

    if (g.map) {
        uint32_t *state = (uint32_t *)(g.map + OFFSET_PRODUCER_STATE);
        __atomic_store_n(state, STATE_STOPPING, __ATOMIC_RELEASE);
    }
    if (g.created) {
        unlink(g.path);
    }
    fprintf(stderr, "event=capture.stopped frames=%llu status=%d\n", (unsigned long long)g.published, g.exit_code);
    pw_stream_destroy(g.stream);
    pw_main_loop_destroy(g.loop);
    if (!g.cast_closed && !g.cast_failed) {
        zkde_screencast_stream_unstable_v1_close(g.cast);
        wl_display_roundtrip(g.display);
    }
    wl_display_disconnect(g.display);
    return g.exit_code;
}

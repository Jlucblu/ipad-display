// Screen capture straight from PipeWire (the GStreamer source drops what we need): frames plus the
// cursor as metadata (its real image, also when only the cursor moves or the laptop's own mouse
// moves it), the cursor blended in here, and at most one frame per frame time handed to the host.
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <spa/buffer/meta.h>
#include <spa/utils/result.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct ipd_pw;
typedef void (*ipd_emit_fn)(void *ctx, struct ipd_pw *pw, int w, int h);

#define CURSOR_META_SIZE(w, h) \
    ((int)(sizeof(struct spa_meta_cursor) + sizeof(struct spa_meta_bitmap) + (w) * (h) * 4))

struct ipd_pw {
    struct pw_thread_loop *loop;
    struct pw_context *context;
    struct pw_core *core;
    struct spa_hook core_listener;
    struct pw_stream *stream;
    struct spa_hook stream_listener;
    struct spa_source *timer;
    ipd_emit_fn emit;
    void *ctx;
    uint64_t interval_ns, idle_ns;
    int want_w, want_h, fps;

    int w, h;          // negotiated size
    uint8_t *frame;    // last frame, BGRx, stride w*4
    int have_frame;

    int cur_visible, cx, cy, hx, hy, cw, ch;
    uint8_t *cbits; // cursor image, premultiplied BGRA, stride cw*4
    size_t cbits_cap;

    int dirty;
    uint64_t last_emit;
    int failed;
    int state;
    char err[256];
};

static int debug(void) {
    static int d = -1;
    if (d < 0) d = getenv("IPD_PW_DEBUG") != NULL;
    return d;
}

static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + t.tv_nsec;
}

static void arm(struct ipd_pw *p, uint64_t in_ns) {
    struct timespec v = { .tv_sec = in_ns / 1000000000ull, .tv_nsec = in_ns % 1000000000ull };
    if (v.tv_sec == 0 && v.tv_nsec == 0) v.tv_nsec = 1;
    pw_loop_update_timer(pw_thread_loop_get_loop(p->loop), p->timer, &v, NULL, false);
}

static void emit_now(struct ipd_pw *p, uint64_t now) {
    if (debug()) fprintf(stderr, "pw: emit have=%d cur=%d %d,%d %dx%d\n", p->have_frame, p->cur_visible, p->cx, p->cy, p->cw, p->ch);
    p->dirty = 0;
    p->last_emit = now;
    if (p->have_frame && p->emit) p->emit(p->ctx, p, p->w, p->h);
    arm(p, p->idle_ns); // a still screen is re-sent now and then (a requested keyframe needs a frame)
}

// something changed: send it now, or when the frame time since the last one is up
static void schedule(struct ipd_pw *p) {
    p->dirty = 1;
    uint64_t now = now_ns(), since = now - p->last_emit;
    if (since >= p->interval_ns) emit_now(p, now);
    else arm(p, p->interval_ns - since);
}

static void on_timer(void *data, uint64_t expirations) {
    (void)expirations;
    struct ipd_pw *p = data;
    if (debug()) fprintf(stderr, "pw: timer dirty=%d\n", p->dirty);
    uint64_t now = now_ns();
    if (p->dirty || now - p->last_emit >= p->idle_ns) emit_now(p, now);
    else arm(p, p->idle_ns - (now - p->last_emit));
}

static void fail(struct ipd_pw *p, const char *what) {
    if (!p->failed) snprintf(p->err, sizeof p->err, "%s", what);
    p->failed = 1;
    pw_thread_loop_signal(p->loop, false);
}

static void on_state_changed(void *data, enum pw_stream_state old, enum pw_stream_state state, const char *error) {
    (void)old;
    struct ipd_pw *p = data;
    if (debug()) fprintf(stderr, "pw: state %s -> %s %s\n", pw_stream_state_as_string(old), pw_stream_state_as_string(state), error ? error : "");
    p->state = state;
    if (state == PW_STREAM_STATE_ERROR) fail(p, error ? error : "stream error");
    else if (state == PW_STREAM_STATE_UNCONNECTED && old != PW_STREAM_STATE_UNCONNECTED) fail(p, "stream disconnected");
    pw_thread_loop_signal(p->loop, false);
}

static void on_param_changed(void *data, uint32_t id, const struct spa_pod *param) {
    struct ipd_pw *p = data;
    if (param == NULL || id != SPA_PARAM_Format) return;
    struct spa_video_info_raw info;
    uint32_t mt, mst;
    if (spa_format_parse(param, &mt, &mst) < 0 || mt != SPA_MEDIA_TYPE_video || mst != SPA_MEDIA_SUBTYPE_raw) return;
    if (spa_format_video_raw_parse(param, &info) < 0) return;
    int w = info.size.width, h = info.size.height;
    if (debug()) fprintf(stderr, "pw: format %ux%u fmt %u\n", w, h, info.format);
    if (w != p->w || h != p->h || !p->frame) {
        free(p->frame);
        p->frame = calloc((size_t)w * h, 4);
        p->w = w;
        p->h = h;
        p->have_frame = 0;
    }
    uint8_t buf[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
    const struct spa_pod *params[3];
    params[0] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(4, 2, 8),
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int((1 << SPA_DATA_MemFd) | (1 << SPA_DATA_MemPtr)));
    params[1] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
        SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Header),
        SPA_PARAM_META_size, SPA_POD_Int(sizeof(struct spa_meta_header)));
    params[2] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_ParamMeta, SPA_PARAM_Meta,
        SPA_PARAM_META_type, SPA_POD_Id(SPA_META_Cursor),
        SPA_PARAM_META_size, SPA_POD_CHOICE_RANGE_Int(CURSOR_META_SIZE(256, 256), CURSOR_META_SIZE(1, 1), CURSOR_META_SIZE(512, 512)));
    pw_stream_update_params(p->stream, params, 3);
}

// cursor image → premultiplied BGRA
static void take_bitmap(struct ipd_pw *p, const struct spa_meta_bitmap *bm) {
    int w = bm->size.width, h = bm->size.height;
    if (w <= 0 || h <= 0 || w > 1024 || h > 1024) return;
    size_t need = (size_t)w * h * 4;
    if (need > p->cbits_cap) {
        uint8_t *n = realloc(p->cbits, need);
        if (!n) return;
        p->cbits = n;
        p->cbits_cap = need;
    }
    int ri, gi, bi, ai;
    switch (bm->format) {
    case SPA_VIDEO_FORMAT_RGBA: ri = 0; gi = 1; bi = 2; ai = 3; break;
    case SPA_VIDEO_FORMAT_BGRA: ri = 2; gi = 1; bi = 0; ai = 3; break;
    case SPA_VIDEO_FORMAT_ARGB: ri = 1; gi = 2; bi = 3; ai = 0; break;
    case SPA_VIDEO_FORMAT_ABGR: ri = 3; gi = 2; bi = 1; ai = 0; break;
    default: return;
    }
    const uint8_t *src = SPA_PTROFF(bm, bm->offset, const uint8_t);
    int stride = bm->stride ? bm->stride : w * 4;
    for (int y = 0; y < h; y++) {
        const uint8_t *s = src + (size_t)y * stride;
        uint8_t *d = p->cbits + (size_t)y * w * 4;
        for (int x = 0; x < w; x++, s += 4, d += 4) {
            d[0] = s[bi]; d[1] = s[gi]; d[2] = s[ri]; d[3] = s[ai];
        }
    }
    p->cw = w;
    p->ch = h;
}

static int read_cursor(struct ipd_pw *p, struct spa_buffer *buf) {
    struct spa_meta_cursor *mc = spa_buffer_find_meta_data(buf, SPA_META_Cursor, sizeof *mc);
    if (!mc) return 0;
    int changed = 0;
    if (!spa_meta_cursor_is_valid(mc)) {
        changed = p->cur_visible;
        p->cur_visible = 0;
        return changed;
    }
    if (mc->bitmap_offset >= sizeof *mc) {
        const struct spa_meta_bitmap *bm = SPA_PTROFF(mc, mc->bitmap_offset, const struct spa_meta_bitmap);
        if (bm->format != 0 && bm->size.width > 0) {
            take_bitmap(p, bm);
            changed = 1;
        }
    }
    if (!p->cur_visible || mc->position.x != p->cx || mc->position.y != p->cy || mc->hotspot.x != p->hx || mc->hotspot.y != p->hy)
        changed = 1;
    p->cur_visible = 1;
    p->cx = mc->position.x;
    p->cy = mc->position.y;
    p->hx = mc->hotspot.x;
    p->hy = mc->hotspot.y;
    return changed;
}

static int read_frame(struct ipd_pw *p, struct spa_buffer *buf) {
    struct spa_meta_header *hdr = spa_buffer_find_meta_data(buf, SPA_META_Header, sizeof *hdr);
    if (hdr && (hdr->flags & SPA_META_HEADER_FLAG_CORRUPTED)) return 0;
    if (buf->n_datas < 1 || !p->frame) return 0;
    struct spa_data *d = &buf->datas[0];
    if (!d->data || !d->chunk || d->chunk->size == 0 || (d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED)) return 0; // cursor-only update
    int stride = d->chunk->stride ? d->chunk->stride : p->w * 4;
    const uint8_t *src = SPA_PTROFF(d->data, d->chunk->offset, const uint8_t);
    size_t row = (size_t)p->w * 4;
    if ((size_t)stride * (p->h - 1) + row > d->maxsize - d->chunk->offset) return 0;
    if (stride == (int)row) memcpy(p->frame, src, row * p->h);
    else
        for (int y = 0; y < p->h; y++) memcpy(p->frame + y * row, src + (size_t)y * stride, row);
    p->have_frame = 1;
    return 1;
}

static void on_process(void *data) {
    struct ipd_pw *p = data;
    struct pw_buffer *b;
    int changed = 0;
    int dbg = debug();
    while ((b = pw_stream_dequeue_buffer(p->stream))) {
        if (dbg) {
            struct spa_data *d = &b->buffer->datas[0];
            struct spa_meta_cursor *mc = spa_buffer_find_meta_data(b->buffer, SPA_META_Cursor, sizeof *mc);
            fprintf(stderr, "pw: buffer size %u metas %u cursor %p id %u pos %d,%d bmoff %u\n", d->chunk ? d->chunk->size : 0, b->buffer->n_metas, (void*)mc, mc ? mc->id : 0, mc ? mc->position.x : 0, mc ? mc->position.y : 0, mc ? mc->bitmap_offset : 0);
        }
        changed |= read_frame(p, b->buffer);
        changed |= read_cursor(p, b->buffer);
        pw_stream_queue_buffer(p->stream, b);
    }
    if (changed) {
        if (p->have_frame && p->state != PW_STREAM_STATE_STREAMING) p->state = PW_STREAM_STATE_STREAMING;
        pw_thread_loop_signal(p->loop, false);
        schedule(p);
    }
}

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .state_changed = on_state_changed,
    .param_changed = on_param_changed,
    .process = on_process,
};

static void on_core_error(void *data, uint32_t id, int seq, int res, const char *message) {
    (void)seq;
    struct ipd_pw *p = data;
    if (id == PW_ID_CORE || res == -EPIPE) fail(p, message ? message : spa_strerror(res));
}

static const struct pw_core_events core_events = {
    PW_VERSION_CORE_EVENTS,
    .error = on_core_error,
};

// Copies the last frame to dst (BGRx, stride dst_stride) and draws the cursor on it. Called from
// the emit callback only (the PipeWire thread).
void ipd_pw_compose(struct ipd_pw *p, uint8_t *dst, int dst_stride) {
    size_t row = (size_t)p->w * 4;
    if ((size_t)dst_stride == row) memcpy(dst, p->frame, row * p->h);
    else
        for (int y = 0; y < p->h; y++) memcpy(dst + (size_t)y * dst_stride, p->frame + y * row, row);
    if (!p->cur_visible || !p->cbits || p->cw == 0) return;
    int ox = p->cx - p->hx, oy = p->cy - p->hy;
    for (int y = 0; y < p->ch; y++) {
        int ty = oy + y;
        if (ty < 0 || ty >= p->h) continue;
        const uint8_t *s = p->cbits + (size_t)y * p->cw * 4;
        uint8_t *d = dst + (size_t)ty * dst_stride;
        for (int x = 0; x < p->cw; x++, s += 4) {
            int tx = ox + x;
            if (tx < 0 || tx >= p->w || s[3] == 0) continue;
            uint8_t *q = d + tx * 4;
            unsigned ia = 255 - s[3];
            q[0] = (uint8_t)(s[0] + (q[0] * ia + 127) / 255);
            q[1] = (uint8_t)(s[1] + (q[1] * ia + 127) / 255);
            q[2] = (uint8_t)(s[2] + (q[2] * ia + 127) / 255);
        }
    }
}

void ipd_pw_stop(struct ipd_pw *p) {
    if (!p) return;
    if (p->loop) pw_thread_loop_stop(p->loop);
    if (p->stream) pw_stream_destroy(p->stream);
    if (p->timer) pw_loop_destroy_source(pw_thread_loop_get_loop(p->loop), p->timer);
    if (p->core) pw_core_disconnect(p->core);
    if (p->context) pw_context_destroy(p->context);
    if (p->loop) pw_thread_loop_destroy(p->loop);
    free(p->frame);
    free(p->cbits);
    free(p);
}

// Connects to node and waits (up to timeout_ms) for the first frame. NULL and err on failure.
struct ipd_pw *ipd_pw_start(uint32_t node, int w, int h, int fps, ipd_emit_fn emit, void *ctx, int timeout_ms, char *err, size_t errlen) {
    static int inited;
    if (!inited) {
        pw_init(NULL, NULL);
        inited = 1;
    }
    struct ipd_pw *p = calloc(1, sizeof *p);
    p->emit = emit;
    p->ctx = ctx;
    p->want_w = w;
    p->want_h = h;
    p->fps = fps > 0 ? fps : 60;
    p->interval_ns = 1000000000ull / p->fps;
    p->idle_ns = 500000000ull;
    p->loop = pw_thread_loop_new("ipd-pipewire", NULL);
    if (!p->loop) goto fail_msg;
    pw_thread_loop_lock(p->loop);
    p->context = pw_context_new(pw_thread_loop_get_loop(p->loop), NULL, 0);
    p->core = p->context ? pw_context_connect(p->context, NULL, 0) : NULL;
    if (!p->core) {
        pw_thread_loop_unlock(p->loop);
        snprintf(err, errlen, "cannot connect to PipeWire");
        ipd_pw_stop(p);
        return NULL;
    }
    pw_core_add_listener(p->core, &p->core_listener, &core_events, p);
    p->timer = pw_loop_add_timer(pw_thread_loop_get_loop(p->loop), on_timer, p);
    p->stream = pw_stream_new(p->core, "ipd-video",
        pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY, "Capture", PW_KEY_MEDIA_ROLE, "Screen", NULL));
    pw_stream_add_listener(p->stream, &p->stream_listener, &stream_events, p);
    uint8_t buf[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof buf);
    const struct spa_pod *params[1];
    // the virtual monitor takes the size we ask for
    params[0] = spa_pod_builder_add_object(&b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(3, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRA),
        SPA_FORMAT_VIDEO_size, SPA_POD_Rectangle(&SPA_RECTANGLE(w, h)),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_Fraction(&SPA_FRACTION(0, 1)),
        SPA_FORMAT_VIDEO_maxFramerate,
        SPA_POD_CHOICE_RANGE_Fraction(&SPA_FRACTION(p->fps, 1), &SPA_FRACTION(0, 1), &SPA_FRACTION(p->fps, 1)));
    int r = pw_stream_connect(p->stream, PW_DIRECTION_INPUT, node,
        PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS, params, 1);
    if (r < 0) {
        pw_thread_loop_unlock(p->loop);
        snprintf(err, errlen, "cannot connect the stream: %s", spa_strerror(r));
        ipd_pw_stop(p);
        return NULL;
    }
    if (pw_thread_loop_start(p->loop) < 0) {
        pw_thread_loop_unlock(p->loop);
        snprintf(err, errlen, "cannot start the PipeWire thread");
        ipd_pw_stop(p);
        return NULL;
    }
    struct timespec deadline;
    pw_thread_loop_get_time(p->loop, &deadline, (int64_t)timeout_ms * SPA_NSEC_PER_MSEC);
    while (!p->have_frame && !p->failed) {
        if (pw_thread_loop_timed_wait_full(p->loop, &deadline) < 0) break;
    }
    int ok = p->have_frame && !p->failed;
    if (!ok) snprintf(err, errlen, "%s", p->failed ? p->err : "no frame from the virtual monitor");
    pw_thread_loop_unlock(p->loop);
    if (!ok) {
        ipd_pw_stop(p);
        return NULL;
    }
    return p;
fail_msg:
    snprintf(err, errlen, "cannot create the PipeWire thread");
    free(p);
    return NULL;
}

// the stream died (target gone, PipeWire restarted)
int ipd_pw_failed(struct ipd_pw *p) {
    return p->failed;
}

// send the current picture as soon as the frame time allows (a keyframe was asked for)
void ipd_pw_kick(struct ipd_pw *p) {
    pw_thread_loop_lock(p->loop);
    schedule(p);
    pw_thread_loop_unlock(p->loop);
}

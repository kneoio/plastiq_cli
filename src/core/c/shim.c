#define MA_NO_ENCODING
#define MA_NO_GENERATION
#define MA_NO_ENGINE
#define MA_NO_NODE_GRAPH
#define MA_NO_RESOURCE_MANAGER
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"
#include <opusfile.h>
#include <opusenc.h>
#include <stdlib.h>
#include <string.h>
#include "shim.h"
#include <time.h>

#define PQ_RATE 44100

struct pq_dec {
    int kind;
    ma_decoder ma;
    OggOpusFile *op;
    ma_resampler rs;
    int rs_ready;
    int64_t total;
};

static int is_ogg(const char *path) {
    FILE *f = fopen(path, "rb");
    char tag[4] = {0};
    if (!f) return 0;
    size_t n = fread(tag, 1, 4, f);
    fclose(f);
    return n == 4 && memcmp(tag, "OggS", 4) == 0;
}

int pq_dec_open(const char *path, pq_dec **out) {
    pq_dec *d = calloc(1, sizeof *d);
    if (!d) return 2;
    d->total = -1;
    if (is_ogg(path)) {
        int err = 0;
        d->op = op_open_file(path, &err);
        if (!d->op) { free(d); return 1; }
        ma_resampler_config rc = ma_resampler_config_init(ma_format_s16, 2, 48000, PQ_RATE, ma_resample_algorithm_linear);
        if (ma_resampler_init(&rc, NULL, &d->rs) != MA_SUCCESS) { op_free(d->op); free(d); return 2; }
        d->rs_ready = 1;
        d->kind = 1;
        ogg_int64_t t = op_pcm_total(d->op, -1);
        if (t >= 0) d->total = (int64_t)((t * (int64_t)PQ_RATE + 47999) / 48000);
        *out = d;
        return 0;
    }
    ma_decoder_config dc = ma_decoder_config_init(ma_format_s16, 2, PQ_RATE);
    ma_decoding_backend_vtable *none[1];
    (void)none;
    if (ma_decoder_init_file(path, &dc, &d->ma) != MA_SUCCESS) { free(d); return 1; }
    d->kind = 0;
    ma_uint64 len = 0;
    if (ma_decoder_get_length_in_pcm_frames(&d->ma, &len) == MA_SUCCESS && len > 0) d->total = (int64_t)len;
    *out = d;
    return 0;
}

int64_t pq_dec_total_frames(pq_dec *d) { return d->total; }

int pq_dec_read(pq_dec *d, int16_t *out, uint32_t frames, uint32_t *got) {
    *got = 0;
    if (d->kind == 0) {
        ma_uint64 n = 0;
        ma_result r = ma_decoder_read_pcm_frames(&d->ma, out, frames, &n);
        *got = (uint32_t)n;
        if (r != MA_SUCCESS && r != MA_AT_END) return 1;
        return 0;
    }
    ma_uint64 need = 0;
    if (ma_resampler_get_required_input_frame_count(&d->rs, frames, &need) != MA_SUCCESS) return 1;
    int16_t *in = malloc((size_t)need * 4 + 16);
    if (!in) return 2;
    size_t have = 0;
    while (have < need) {
        int n = op_read_stereo(d->op, in + have * 2, (int)((need - have) * 2));
        if (n < 0) { free(in); return 1; }
        if (n == 0) break;
        have += (size_t)n;
    }
    ma_uint64 in_n = have, out_n = frames;
    if (have == 0) { free(in); return 0; }
    ma_result r = ma_resampler_process_pcm_frames(&d->rs, in, &in_n, out, &out_n);
    free(in);
    if (r != MA_SUCCESS) return 1;
    *got = (uint32_t)out_n;
    return 0;
}

void pq_dec_close(pq_dec *d) {
    if (!d) return;
    if (d->kind == 0) ma_decoder_uninit(&d->ma);
    else { op_free(d->op); if (d->rs_ready) ma_resampler_uninit(&d->rs, NULL); }
    free(d);
}

struct pq_dev {
    ma_context ctx;
    int ctx_ready;
    ma_device dev;
    pq_audio_cb cb;
    void *user;
};

static void data_cb(ma_device *dev, void *out, const void *in, ma_uint32 frames) {
    (void)in;
    pq_dev *d = (pq_dev *)dev->pUserData;
    d->cb(d->user, (int16_t *)out, frames);
}

int pq_dev_open(pq_audio_cb cb, void *user, int use_null, pq_dev **out) {
    pq_dev *d = calloc(1, sizeof *d);
    if (!d) return 2;
    d->cb = cb;
    d->user = user;
    ma_device_config c = ma_device_config_init(ma_device_type_playback);
    c.playback.format = ma_format_s16;
    c.playback.channels = 2;
    c.sampleRate = PQ_RATE;
    c.dataCallback = data_cb;
    c.pUserData = d;
    ma_context *ctx = NULL;
    if (use_null) {
        ma_backend b[1] = {ma_backend_null};
        if (ma_context_init(b, 1, NULL, &d->ctx) != MA_SUCCESS) { free(d); return 1; }
        d->ctx_ready = 1;
        ctx = &d->ctx;
    }
    if (ma_device_init(ctx, &c, &d->dev) != MA_SUCCESS) {
        if (d->ctx_ready) ma_context_uninit(&d->ctx);
        free(d);
        return 1;
    }
    *out = d;
    return 0;
}

int pq_dev_start(pq_dev *d) { return ma_device_start(&d->dev) == MA_SUCCESS ? 0 : 1; }
int pq_dev_stop(pq_dev *d) { return ma_device_stop(&d->dev) == MA_SUCCESS ? 0 : 1; }

void pq_dev_close(pq_dev *d) {
    if (!d) return;
    ma_device_uninit(&d->dev);
    if (d->ctx_ready) ma_context_uninit(&d->ctx);
    free(d);
}

struct pq_enc {
    OggOpusEnc *enc;
    OggOpusComments *comments;
};

int pq_enc_open(const char *path, int bitrate, pq_enc **out) {
    pq_enc *e = calloc(1, sizeof *e);
    if (!e) return 2;
    int err = 0;
    e->comments = ope_comments_create();
    e->enc = ope_encoder_create_file(path, e->comments, PQ_RATE, 2, 0, &err);
    if (!e->enc) { ope_comments_destroy(e->comments); free(e); return 1; }
    ope_encoder_ctl(e->enc, OPUS_SET_BITRATE_REQUEST, (opus_int32)bitrate);
    *out = e;
    return 0;
}

int pq_enc_write(pq_enc *e, const int16_t *pcm, uint32_t frames) {
    return ope_encoder_write(e->enc, pcm, (int)frames) == OPE_OK ? 0 : 1;
}

int pq_enc_close(pq_enc *e) {
    int r = ope_encoder_drain(e->enc);
    ope_encoder_destroy(e->enc);
    ope_comments_destroy(e->comments);
    free(e);
    return r == OPE_OK ? 0 : 1;
}

int64_t pq_probe_frames(const char *path) {
    pq_dec *d = NULL;
    if (pq_dec_open(path, &d) != 0) return -1;
    int64_t t = d->total;
    pq_dec_close(d);
    return t;
}

int pq_local_hms(int64_t unix_s, int *h, int *m, int *s) {
    time_t t = (time_t)unix_s;
    struct tm tmv;
#ifdef _WIN32
    if (localtime_s(&tmv, &t) != 0) return 1;
#else
    if (!localtime_r(&t, &tmv)) return 1;
#endif
    *h = tmv.tm_hour;
    *m = tmv.tm_min;
    *s = tmv.tm_sec;
    return 0;
}

#ifndef _WIN32
#include <termios.h>
#include <sys/ioctl.h>
#include <unistd.h>

void *pq_tty_raw(void) {
    struct termios *saved = malloc(sizeof(struct termios));
    if (!saved) return NULL;
    if (tcgetattr(STDIN_FILENO, saved) != 0) {
        free(saved);
        return NULL;
    }
    struct termios raw = *saved;
    raw.c_lflag &= ~(ICANON | ECHO | ISIG);
    raw.c_cc[VMIN] = 0;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0) {
        free(saved);
        return NULL;
    }
    return saved;
}

int pq_tty_cols(void) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) != 0 || ws.ws_col == 0) return 0;
    return ws.ws_col;
}

void pq_tty_restore(void *saved) {
    if (!saved) return;
    tcsetattr(STDIN_FILENO, TCSAFLUSH, (struct termios *)saved);
    free(saved);
}
#else
int pq_tty_cols(void) { return 0; }
void *pq_tty_raw(void) { return NULL; }
void pq_tty_restore(void *saved) { (void)saved; }
#endif

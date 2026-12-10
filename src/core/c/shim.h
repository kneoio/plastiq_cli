#ifndef PQ_SHIM_H
#define PQ_SHIM_H
#include <stdint.h>

typedef struct pq_dec pq_dec;
typedef struct pq_dev pq_dev;
typedef struct pq_enc pq_enc;

int pq_dec_open(const char *path, pq_dec **out);
int64_t pq_dec_total_frames(pq_dec *d);
int pq_dec_read(pq_dec *d, int16_t *out, uint32_t frames, uint32_t *got);
void pq_dec_close(pq_dec *d);

typedef void (*pq_audio_cb)(void *user, int16_t *out, uint32_t frames);
int pq_dev_open(pq_audio_cb cb, void *user, int use_null, pq_dev **out);
int pq_dev_start(pq_dev *d);
int pq_dev_stop(pq_dev *d);
void pq_dev_close(pq_dev *d);

int pq_enc_open(const char *path, int bitrate, pq_enc **out);
int pq_enc_write(pq_enc *e, const int16_t *pcm, uint32_t frames);
int pq_enc_close(pq_enc *e);
int64_t pq_probe_frames(const char *path);
int pq_local_hms(int64_t unix_s, int *h, int *m, int *s);
int pq_tty_cols(void);
void *pq_tty_raw(void);
void pq_tty_restore(void *saved);
#endif

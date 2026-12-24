#ifndef CPLEAT_H
#define CPLEAT_H
#include <stddef.h>
#include <stdint.h>

enum pl_format { PL_RAW, PL_GZIP };
enum pl_status { PL_OK, PL_CORRUPT, PL_TRUNCATED, PL_CRC, PL_UNSUPPORTED, PL_NOMEM, PL_STOPPED };

/* Receives decoded bytes. Return nonzero to stop. When `ordered` is 0 it is called
 * from several threads at once, in any order. */
typedef int (*pl_sink)(void *ctx, const uint8_t *data, size_t n, uint64_t offset);

struct pl_stats {
	uint64_t chunks, adopted, markers, serial_bytes;
};

/* Decodes one DEFLATE stream (or a whole multi-member gzip file) on many threads.
 * `size_hint` is the decoded size if known, else 0. For PL_RAW the caller checks
 * *crc; for PL_GZIP each member's trailer is checked here. */
enum pl_status pl_inflate_parallel(const uint8_t *in, size_t in_len, enum pl_format format,
				   int threads, uint64_t size_hint, int ordered,
				   pl_sink sink, void *ctx,
				   uint64_t *out_len, uint32_t *crc, struct pl_stats *stats);

/* The same contract on one thread with the system zlib. Used for streams whose
 * blocks are too large to buffer, and as the reference in tests. */
enum pl_status pl_inflate_serial(const uint8_t *in, size_t in_len, enum pl_format format,
				 pl_sink sink, void *ctx, uint64_t *out_len, uint32_t *crc);

/* Whole-buffer decode of a raw stream. `out` must hold exactly out_len bytes. */
struct pl_decoder;
struct pl_decoder *pl_decoder_new(void);
void pl_decoder_free(struct pl_decoder *d);
enum pl_status pl_inflate(struct pl_decoder *d, const uint8_t *in, size_t in_len,
			  uint8_t *out, size_t out_len);

/* Raw DEFLATE of one piece of a file. `dict_len` bytes before `in` prime the window.
 * Pieces concatenate into one stream; only the last has `final` set.
 * Returns the size, or 0 if it does not fit in `cap`. */
struct pl_encoder;
struct pl_encoder *pl_encoder_new(int level);
void pl_encoder_free(struct pl_encoder *e);
size_t pl_deflate(struct pl_encoder *e, const uint8_t *in, size_t in_len, size_t dict_len,
		  int final, uint8_t *out, size_t cap);
size_t pl_deflate_bound(size_t in_len);

uint32_t pl_crc32(uint32_t crc, const void *p, size_t n);
uint32_t pl_crc32_combine(uint32_t a, uint32_t b, uint64_t len_b);
#endif

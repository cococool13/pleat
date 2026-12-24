#ifndef CPLEAT_H
#define CPLEAT_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum pl_format { PL_RAW, PL_GZIP };
enum pl_status { PL_OK, PL_CORRUPT, PL_TRUNCATED, PL_CRC, PL_NOMEM, PL_STOPPED, PL_READ, PL_WRITE };

/* A file mapped as a whole. `fd` is -1 when it is only memory. */
struct pl_file {
	const uint8_t *bytes;
	uint64_t size;
	int fd;
	uint64_t passed, asked;
};
/* Reading has come to `p`. What lies well before it stays readable, but stops using memory. */
void pl_pass(struct pl_file *, const uint8_t *p);

/* Starts reading a part of a file from disk. */
void pl_read_ahead(int fd, uint64_t from, uint64_t to);

/* Starts writing a part of a file to disk. */
void pl_settle(int fd, uint64_t offset, uint64_t n);

/* Receives decoded bytes. Return nonzero to stop. With several threads there are also calls
 * without `data`, to say that all of those bytes were handed on. */
typedef int (*pl_sink)(void *ctx, const uint8_t *data, size_t n, uint64_t offset);

struct pl_inflated {
	uint64_t length;
	uint32_t crc;			/* of a raw stream, for the caller to check */
	uint64_t slices, adopted;	/* parts, and how many were decoded in parallel */
};

/* Decodes one DEFLATE stream (or a whole multi-member gzip file, trailers checked) that is
 * part of `file`. With one thread the sink gets the bytes in order. With more, it is
 * called from all of them at once, in any order. */
enum pl_status pl_inflate(struct pl_file *file, const uint8_t *in, size_t in_len, enum pl_format format,
			  int threads, pl_sink sink, void *ctx, struct pl_inflated *result);

/* The same for one raw stream after another on this thread, without the setup. */
struct pl_decoder;
struct pl_decoder *pl_decoder_new(void);
void pl_decoder_free(struct pl_decoder *);
enum pl_status pl_inflate_small(struct pl_decoder *, const uint8_t *in, size_t in_len,
				pl_sink sink, void *ctx, struct pl_inflated *result);

/* Raw DEFLATE of whole files, one after another, on many threads and in little memory.
 * Calls come from any thread. `next` is called once at a time, the others whenever. */
struct pl_source {
	int fd;			/* a regular file that is not empty */
	uint64_t size;
	uint32_t lead;		/* bytes to leave free before the data, for a header */
	void *info;
};
struct pl_callbacks {
	int (*next)(void *ctx, struct pl_source *);	/* 1: got one, 0: no more, -1: stop */
	/* The file is written: `lead` bytes at `start`, then `packed` bytes. Nonzero stops. */
	int (*done)(void *ctx, struct pl_source *, uint64_t start, uint64_t packed, uint32_t crc);
	void (*drop)(void *ctx, struct pl_source *);	/* given up after an error */
	int (*progress)(void *ctx, uint64_t bytes);	/* nonzero stops */
};
/* Writes to `fd` from *at, which moves to the end. `fast` saves half the time and costs 1% of
 * size. The output depends on it, but not on `threads`. On PL_READ and PL_WRITE, *error is an
 * errno. */
enum pl_status pl_deflate_files(const struct pl_callbacks *, void *ctx, int fd, uint64_t *at,
				int threads, bool fast, int *error);

/* Raw DEFLATE of a small file. Returns 0 if it does not fit in `cap`. */
#define PL_SMALL 32768
struct pl_small;
struct pl_small *pl_small_new(void);
void pl_small_free(struct pl_small *);
size_t pl_deflate_small(struct pl_small *, const uint8_t *in, size_t n, uint8_t *out, size_t cap);

/* The local date and time of ZIPs: the date in the high 16 bits, the time in the low. */
uint32_t pl_to_dos(int64_t seconds);
int64_t pl_from_dos(uint32_t dos);

/* Starts this program over with a smaller malloc, unless it has one. */
void pl_be_frugal(char **arguments);

/* Text and disk space, as Foundation sees them. Free what is returned; NULL and 0 mean it
 * could not tell. Encodings are NSStringEncoding. */
char *pl_compose(const char *utf8);	/* Unicode normalization form C */
char *pl_decode_text(const void *bytes, size_t n, unsigned long encoding);
unsigned long pl_guess_encoding(const void *bytes, size_t n);
uint64_t pl_free_space(const char *path);	/* with what macOS can clear on demand */

uint32_t pl_crc32(uint32_t crc, const void *p, size_t n);
uint32_t pl_crc32_combine(uint32_t a, uint32_t b, uint64_t len_b);
#endif

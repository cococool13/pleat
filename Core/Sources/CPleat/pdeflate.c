/*
 * One piece of a DEFLATE stream at a time, so a large file can be compressed on many
 * threads. Each piece is primed with the 32 KB before it, which keeps the ratio of a
 * single-threaded encoder, and ends byte-aligned so pieces simply concatenate.
 */
#include "libdeflate/deflate_compress.c"
#include "include/CPleat.h"

struct pl_encoder *pl_encoder_new(int level)
{
	return (struct pl_encoder *)libdeflate_alloc_compressor(level);
}

void pl_encoder_free(struct pl_encoder *e)
{
	libdeflate_free_compressor((struct libdeflate_compressor *)e);
}

size_t pl_deflate_bound(size_t n) { return libdeflate_deflate_compress_bound(NULL, n) + 16; }

size_t pl_deflate(struct pl_encoder *e, const uint8_t *in, size_t in_len, size_t dict_len,
		  int final, uint8_t *out, size_t cap)
{
	struct libdeflate_compressor *c = (struct libdeflate_compressor *)e;
	struct deflate_output_bitstream os = { .next = out, .end = out + cap };

	if (final && in_len <= c->max_passthrough_size)
		return deflate_compress_none(in, in_len, out, cap);
	c->pl_dict = MIN(dict_len, MATCHFINDER_WINDOW_SIZE);
	c->pl_more = !final;
	c->impl(c, in, in_len, &os);
	c->pl_dict = 0;
	c->pl_more = false;
	if (os.overflow || os.end - os.next < 8)
		return 0;
	if (!final) {
		/* An empty stored block: 3 zero bits, padding, then LEN and NLEN. */
		os.bitcount += 3;
		while (os.bitcount > 0) {
			*os.next++ = (u8)os.bitbuf;
			os.bitbuf >>= 8;
			os.bitcount = os.bitcount > 8 ? os.bitcount - 8 : 0;
		}
		memcpy(os.next, "\0\0\xff\xff", 4);
		os.next += 4;
	} else if (os.bitcount) {
		*os.next++ = (u8)os.bitbuf;
	}
	return os.next - out;
}

/*
 * Parallel decoding of a single DEFLATE stream.
 *
 * A DEFLATE block can copy from the 32 KB before it, so a thread that starts in the
 * middle of a stream lacks its history. Following pugz (Kerbiriou & Chikhi, 2019) and
 * rapidgzip (Knespel & Brunst, 2023), each thread:
 *   1. finds a plausible dynamic block header inside its slice of the input,
 *   2. decodes into 16-bit symbols, writing "byte i of the unknown window" markers
 *      for anything it cannot know yet.
 * An in-order step then accepts a slice only if the previous slice ended on exactly
 * the bit where it began, which makes a wrongly guessed start harmless. The accepted
 * slice's window is now known, so its markers are replaced, again in parallel.
 */
#include "libdeflate/deflate_decompress.c"
#include <arm_neon.h>
#include <stdlib.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <sys/mman.h>
#include <zlib.h>
#include "include/CPleat.h"

#define WINDOW 32768
#define MARKER 0x8000
#define SLICE_OUT (1536u << 10)		/* target decoded bytes per slice */
#define SLICE_CAP (3u << 20)		/* symbols a slice can hold */
#define GAPS 4
#define GAP_CAP ((size_t)4 << 20)
#define GAP_MAX ((size_t)256 << 20)

enum pi_stop { PI_BOUNDARY = 100, PI_FINAL, PI_NOSPACE };
#define PI_CHECK(expr) if (unlikely(!(expr))) return (enum pi_stop)LIBDEFLATE_BAD_DATA
#undef SAFETY_CHECK
#define SAFETY_CHECK PI_CHECK
#define EXTRACT_VARBITS(word, count)	((word) & BITMASK(count))
#define EXTRACT_VARBITS8(word, count)	((word) & BITMASK((u8)(count)))

static forceinline void widen(u16 *out, const u8 *in, size_t n)
{
	size_t i = 0;
	for (; i + 16 <= n; i += 16) {
		uint8x16_t v = vld1q_u8(in + i);
		vst1q_u16(out + i, vmovl_u8(vget_low_u8(v)));
		vst1q_u16(out + i + 8, vmovl_high_u8(v));
	}
	for (; i < n; i++)
		out[i] = in[i];
}

#define FUNCNAME run8
#define ELEM u8
#define COPY_LITERALS(d, s, n) memcpy(d, s, n)
#define SPLAT_T uint8x16_t
#define SPLAT(x) vdupq_n_u8(x)
#include "kernel.h"

#define FUNCNAME run16
#define ELEM u16
#define COPY_LITERALS(d, s, n) widen(d, s, n)
#define SPLAT_T uint8x16_t
#define SPLAT(x) vreinterpretq_u8_u16(vdupq_n_u16(x))
#include "kernel.h"

/* ---- Finding a block start ------------------------------------------------ */

static forceinline u64 peek(const u8 *in, size_t len, u64 bit)
{
	size_t p = bit >> 3;
	u64 v = 0;
	if (likely(p + 8 <= len))
		memcpy(&v, in + p, 8);
	else if (p < len)
		memcpy(&v, in + p, len - p);
	return v >> (bit & 7);	/* at least 57 valid bits */
}

/* Can a dynamic block header start here? Checks the counts, then that the precode
 * is complete. About 1 bit offset in 2000 passes and is left to the real decoder. */
static forceinline bool plausible(const u8 *in, size_t len, u64 bit, u64 v)
{
	unsigned n, sum = 0;
	u64 lens;

	if (((v >> 3) & 31) > 29 || ((v >> 8) & 31) > 29)
		return false;
	n = 4 + ((v >> 13) & 15);
	lens = peek(in, len, bit + 17) & BITMASK(3 * MIN(n, 19));
	/* A precode of length L uses 2^(7-L) of 128 slots. */
	while (lens) {
		unsigned l = lens & 7;
		if (l)
			sum += 128 >> l;
		lens >>= 3;
	}
	return sum == 128;
}

static u64 find_block(const u8 *in, size_t len, u64 bit, u64 end)
{
	while (bit < end) {
		u64 v = peek(in, len, bit);
		/* BFINAL=0, BTYPE=10: bits 0,0,1. Find it among the next 48 offsets. */
		u64 m = ~v & ~(v >> 1) & (v >> 2) & BITMASK(48);
		while (m) {
			unsigned i = __builtin_ctzll(m);
			if (bit + i >= end)
				return end;
			if (plausible(in, len, bit + i, peek(in, len, bit + i)))
				return bit + i;
			m &= m - 1;
		}
		bit += 48;
	}
	return end;
}

/* ---- Engine --------------------------------------------------------------- */

enum slot_state { FREE, DECODING, DECODED, QUEUED, FINISHING, DONE };

/* One slice of input (or a serially decoded gap) on its way to the sink. */
struct piece {
	enum slot_state state;
	u16 *sym;		/* WINDOW markers, then the symbols */
	size_t n16, n8;		/* symbols, then plain bytes that follow them */
	u8 *bytes;		/* the plain bytes */
	u8 *mem;		/* gap buffers: window, then the bytes */
	size_t mem_cap;
	u64 start_bit, end_bit;
	bool found, final, member_end;
	u32 want_crc, want_size;
	u8 window[WINDOW];
	u64 offset;
	u32 crc;
	u64 slice;
};

struct engine {
	const u8 *in;
	size_t in_len;
	enum pl_format format;
	int threads, nslots, ordered;
	pl_sink sink;
	void *ctx;
	size_t slice_bytes;
	u64 nslices;

	pthread_mutex_t mu;
	pthread_cond_t cv;
	enum pl_status err;

	struct piece *slots;
	struct piece gaps[GAPS];
	struct libdeflate_decompressor *gapd;

	u64 next_spec;		/* next slice to decode ahead */
	u64 next_slice;		/* next slice the in-order step looks at */
	u64 bit;		/* where the in-order step stands */
	bool advancing, ended;
	u8 window[WINDOW];
	size_t window_len;	/* history that exists so far, up to WINDOW */
	u64 out_off;

	/* Pieces in stream order: accepted, not yet committed. */
	struct piece **fifo;
	u64 fifo_cap, fifo_head, fifo_finish, fifo_tail;
	bool committing;
	u32 crc;
	u64 member_len;
	struct pl_stats st;
};

static void fail(struct engine *e, enum pl_status s)
{
	if (e->err == PL_OK)
		e->err = s;
}

static void spec_decode(struct engine *e, struct libdeflate_decompressor *d, struct piece *p)
{
	const u64 begin = p->slice * e->slice_bytes * 8;
	const u64 end = MIN(begin + (u64)e->slice_bytes * 8, (u64)e->in_len * 8);
	u16 *out = p->sym + WINDOW;
	u64 at = begin;

	p->found = p->final = false;
	for (unsigned i = 0; i < WINDOW; i++)
		p->sym[i] = MARKER + i;
	while ((at = find_block(e->in, e->in_len, at, end)) < end) {
		u64 bit = at;
		size_t n = 0, clean_from = 0;
		int r;

		/* One block at a time until a full window holds no markers. */
		do {
			size_t got = 0, i;
			r = run16(d, e->in, e->in_len, &bit, bit + 1, p->sym,
				  out + n, SLICE_CAP - n, &got);
			if (r == LIBDEFLATE_BAD_DATA)
				break;
			for (i = got; i >= 16; i -= 16) {
				uint16x8_t v = vorrq_u16(vld1q_u16(out + n + i - 16),
							 vld1q_u16(out + n + i - 8));
				if (vmaxvq_u16(v) >= MARKER)
					break;
			}
			if (i >= 16)
				clean_from = n + i;
			else
				while (i > 0) {
					if (out[n + i - 1] >= MARKER) {
						clean_from = n + i;
						break;
					}
					i--;
				}
			n += got;
		} while (r == PI_BOUNDARY && bit < end && n - clean_from < WINDOW);
		if (r == LIBDEFLATE_BAD_DATA || n == 0) {
			at++;
			continue;
		}
		p->found = true;
		p->start_bit = at;
		p->n16 = n;
		p->n8 = 0;
		p->bytes = (u8 *)(out + n) + WINDOW;
		if (r == PI_BOUNDARY && bit < end &&
		    SLICE_CAP - n > WINDOW / 2 + 1024) {
			/* The history is known now, so switch to plain bytes. */
			size_t cap = (SLICE_CAP - n) * 2 - WINDOW;
			for (size_t i = 0; i < WINDOW; i++)
				p->bytes[(long)i - WINDOW] = out[n - WINDOW + i];
			r = run8(d, e->in, e->in_len, &bit, end, p->bytes - WINDOW,
				 p->bytes, cap, &p->n8);
			if (r == LIBDEFLATE_BAD_DATA) {
				p->found = false;
				at++;
				continue;
			}
		}
		p->final = r == PI_FINAL;
		p->end_bit = bit;
		return;
	}
}

static forceinline u8 resolve1(const u8 *window, u16 s)
{
	return s < MARKER ? (u8)s : window[s - MARKER];
}

/* Turns symbols into bytes in place: byte i is written at or before symbol i. */
static void resolve(u8 *out, const u16 *sym, size_t n, const u8 *window)
{
	size_t i = 0;
	for (; i + 16 <= n; i += 16) {
		uint16x8_t a = vld1q_u16(sym + i), b = vld1q_u16(sym + i + 8);
		if (likely(vmaxvq_u16(vorrq_u16(a, b)) < MARKER)) {
			vst1q_u8(out + i, vcombine_u8(vmovn_u16(a), vmovn_u16(b)));
		} else {
			u8 t[16];
			for (int k = 0; k < 16; k++)
				t[k] = resolve1(window, sym[i + k]);
			memcpy(out + i, t, 16);
		}
	}
	for (; i < n; i++)
		out[i] = resolve1(window, sym[i]);
}

/* Slides the engine's window over a piece that was just accepted. */
static void slide(struct engine *e, const struct piece *p)
{
	const size_t n = p->n16 + p->n8, k = MIN(n, WINDOW);
	memmove(e->window, e->window + k, WINDOW - k);
	for (size_t i = n - k; i < p->n16; i++)
		e->window[WINDOW - n + i] = resolve1(p->window, p->sym[WINDOW + i]);
	if (p->n8) {
		size_t m = MIN(p->n8, k);
		memcpy(e->window + WINDOW - m, p->bytes + p->n8 - m, m);
	}
	e->window_len = MIN(e->window_len + n, WINDOW);
}

static void finish(struct piece *p)
{
	u8 *out;
	if (p->n16) {
		out = (u8 *)p->sym;
		resolve(out, p->sym + WINDOW, p->n16, p->window);
		memmove(out + p->n16, p->bytes, p->n8);
		p->bytes = out;
	}
	p->crc = libdeflate_crc32(0, p->bytes, p->n16 + p->n8);
}

/* Parses a gzip header at byte `pos`. Returns its length, 0 if there is none. */
static size_t gzip_header(const u8 *in, size_t len, size_t pos)
{
	size_t p = pos;
	u8 flags;
	if (len - p < 18 || in[p] != 0x1f || in[p + 1] != 0x8b || in[p + 2] != 8)
		return 0;
	flags = in[p + 3];
	if (flags & 0xe0)
		return 0;
	p += 10;
	if (flags & 4) {
		if (len - p < 2)
			return 0;
		size_t x = in[p] | in[p + 1] << 8;
		p += 2;
		if (len - p < x)
			return 0;
		p += x;
	}
	for (int f = 8; f <= 16; f <<= 1) {
		if (!(flags & f))
			continue;
		const u8 *z = memchr(in + p, 0, len - p);
		if (!z)
			return 0;
		p = z + 1 - in;
	}
	if (flags & 2)
		p += 2;
	return p < len ? p - pos : 0;
}

/* The stream (or member) ended at e->bit: read the trailer, look for another member. */
static enum pl_status end_member(struct engine *e, struct piece *p)
{
	size_t pos = (e->bit + 7) >> 3, h;
	if (e->format == PL_RAW) {
		e->ended = true;
		return PL_OK;
	}
	if (e->in_len - pos < 8)
		return PL_TRUNCATED;
	p->member_end = true;
	p->want_crc = get_unaligned_le32(e->in + pos);
	p->want_size = get_unaligned_le32(e->in + pos + 4);
	pos += 8;
	h = pos < e->in_len ? gzip_header(e->in, e->in_len, pos) : 0;
	/* Like gzip, ignore zero padding or trailing bytes that are not a member. */
	if (!h)
		e->ended = true;
	e->bit = (u64)(pos + h) * 8;
	e->window_len = 0;
	return PL_OK;
}

/* Decodes from e->bit until `stop` on the known window. */
static enum pl_status decode_gap(struct engine *e, struct piece *g, u64 stop)
{
	for (;;) {
		size_t n = 0;
		u64 bit = e->bit;
		memcpy(g->mem, e->window, WINDOW);
		int r = run8(e->gapd, e->in, e->in_len, &bit, stop,
			     g->mem + WINDOW - e->window_len, g->mem + WINDOW,
			     g->mem_cap - WINDOW, &n);
		if (r == LIBDEFLATE_BAD_DATA)
			return bit + 64 * 8 >= (u64)e->in_len * 8 ? PL_TRUNCATED : PL_CORRUPT;
		if (r == PI_NOSPACE && n == 0) {
			size_t cap = g->mem_cap * 4;
			if (cap > GAP_MAX)
				return PL_UNSUPPORTED;
			free(g->mem);
			g->mem = malloc(cap);
			g->mem_cap = cap;
			if (!g->mem)
				return PL_NOMEM;
			continue;
		}
		g->n16 = 0;
		g->n8 = n;
		g->bytes = g->mem + WINDOW;
		g->final = r == PI_FINAL;
		e->bit = bit;
		e->st.serial_bytes += n;
		return PL_OK;
	}
}

static void accept(struct engine *e, struct piece *p)
{
	p->offset = e->out_off;
	p->member_end = false;
	e->out_off += p->n16 + p->n8;
	slide(e, p);
	if (p->final) {
		enum pl_status s = end_member(e, p);
		if (s)
			fail(e, s);
	}
	p->state = QUEUED;
	e->fifo[e->fifo_tail++ % e->fifo_cap] = p;
}

/* The in-order step. Called with the lock held, releases it to decode a gap.
 * Returns whether it made progress. */
static bool advance(struct engine *e)
{
	bool moved = false;
	e->advancing = true;
	while (!e->ended && !e->err) {
		u64 stop = ~(u64)0;
		if (e->next_slice < e->nslices) {
			struct piece *p = &e->slots[e->next_slice % e->nslots];
			if (p->slice != e->next_slice || p->state != DECODED)
				break;
			if (!p->found || p->start_bit < e->bit ||
			    (p->start_bit == e->bit && e->window_len < WINDOW &&
			     e->window_len != 0)) {
				p->state = FREE;
				e->next_slice++;
				moved = true;
				continue;
			}
			if (p->start_bit == e->bit && e->window_len == WINDOW) {
				memcpy(p->window, e->window, WINDOW);
				e->bit = p->end_bit;
				e->next_slice++;
				e->st.adopted++;
				e->st.markers += p->n16;
				accept(e, p);
				moved = true;
				continue;
			}
			stop = p->start_bit;
			if (stop == e->bit) {	/* a new member: no history to resolve against */
				p->state = FREE;
				e->next_slice++;
				moved = true;
				continue;
			}
		}
		struct piece *g = NULL;
		for (int i = 0; i < GAPS; i++)
			if (e->gaps[i].state == FREE)
				g = &e->gaps[i];
		if (!g)
			break;
		g->state = DECODING;
		if (moved)
			pthread_cond_broadcast(&e->cv);
		pthread_mutex_unlock(&e->mu);
		enum pl_status s = decode_gap(e, g, stop);
		pthread_mutex_lock(&e->mu);
		moved = true;
		if (s) {
			fail(e, s);
			break;
		}
		accept(e, g);
	}
	e->advancing = false;
	return moved;
}

/* Hands finished pieces on in stream order and checks gzip trailers. */
static void commit(struct engine *e)
{
	e->committing = true;
	while (!e->err && e->fifo_head < e->fifo_tail) {
		struct piece *p = e->fifo[e->fifo_head % e->fifo_cap];
		const size_t n = p->n16 + p->n8;
		if (p->state != DONE)
			break;
		if (e->ordered && n) {
			pthread_mutex_unlock(&e->mu);
			int stop = e->sink(e->ctx, p->bytes, n, p->offset);
			pthread_mutex_lock(&e->mu);
			if (stop)
				fail(e, PL_STOPPED);
		}
		e->crc = e->member_len ? pl_crc32_combine(e->crc, p->crc, n) : p->crc;
		e->member_len += n;
		if (p->member_end) {
			if (e->crc != p->want_crc || (u32)e->member_len != p->want_size)
				fail(e, PL_CRC);
			e->member_len = 0;
		}
		p->state = FREE;
		e->fifo_head++;
		pthread_cond_broadcast(&e->cv);
	}
	e->committing = false;
}

static void *worker(void *arg)
{
	struct engine *e = arg;
	struct libdeflate_decompressor *d = libdeflate_alloc_decompressor();

	pthread_mutex_lock(&e->mu);
	if (!d)
		fail(e, PL_NOMEM);
	for (;;) {
		if (e->err || (e->ended && e->fifo_head == e->fifo_tail))
			break;
		if (!e->committing && e->fifo_head < e->fifo_tail &&
		    e->fifo[e->fifo_head % e->fifo_cap]->state == DONE) {
			commit(e);
			continue;
		}
		if (e->fifo_finish < e->fifo_tail) {
			struct piece *p = e->fifo[e->fifo_finish++ % e->fifo_cap];
			p->state = FINISHING;
			pthread_mutex_unlock(&e->mu);
			finish(p);
			int stop = !e->ordered && p->n16 + p->n8 &&
				e->sink(e->ctx, p->bytes, p->n16 + p->n8, p->offset);
			pthread_mutex_lock(&e->mu);
			p->state = DONE;
			if (stop)
				fail(e, PL_STOPPED);
			continue;
		}
		if (!e->advancing && !e->ended && advance(e)) {
			pthread_cond_broadcast(&e->cv);
			continue;
		}
		if (!e->ended && e->next_spec < e->nslices &&
		    e->slots[e->next_spec % e->nslots].state == FREE) {
			struct piece *p = &e->slots[e->next_spec % e->nslots];
			p->slice = e->next_spec++;
			p->state = DECODING;
			e->st.chunks++;
			pthread_mutex_unlock(&e->mu);
			spec_decode(e, d, p);
			pthread_mutex_lock(&e->mu);
			p->state = DECODED;
			continue;
		}
		pthread_cond_wait(&e->cv, &e->mu);
	}
	pthread_cond_broadcast(&e->cv);
	pthread_mutex_unlock(&e->mu);
	libdeflate_free_decompressor(d);
	return NULL;
}

static void *worker_main(void *arg)
{
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
	return worker(arg);
}

enum pl_status pl_inflate_parallel(const uint8_t *in, size_t in_len, enum pl_format format,
				   int threads, uint64_t size_hint, int ordered,
				   pl_sink sink, void *ctx,
				   uint64_t *out_len, uint32_t *crc, struct pl_stats *stats)
{
	const size_t slot_bytes = (WINDOW + (size_t)SLICE_CAP) * sizeof(u16) + 16384;
	struct engine *e = calloc(1, sizeof(*e));
	pthread_t tids[64];
	int started = 0;
	enum pl_status err;

	if (!e)
		return PL_NOMEM;
	e->in = in;
	e->in_len = in_len;
	e->format = format;
	e->threads = MAX(1, MIN(threads, 64));
	e->ordered = ordered;
	e->sink = sink;
	e->ctx = ctx;
	pthread_mutex_init(&e->mu, NULL);
	pthread_cond_init(&e->cv, NULL);

	if (format == PL_GZIP) {
		size_t h = gzip_header(in, in_len, 0);
		if (!h) {
			free(e);
			return PL_CORRUPT;
		}
		e->bit = (u64)h * 8;
	}
	if (!size_hint)
		size_hint = (u64)in_len * 4;
	e->slice_bytes = (size_t)MIN(MAX((double)in_len * SLICE_OUT / size_hint, 32 << 10),
				     512 << 10);
	e->nslices = DIV_ROUND_UP(in_len, e->slice_bytes);
	e->nslots = e->threads + e->threads / 2 + 2;
	e->slots = calloc(e->nslots, sizeof(*e->slots));
	e->fifo_cap = e->nslots + GAPS;
	e->fifo = calloc(e->fifo_cap, sizeof(*e->fifo));
	e->gapd = libdeflate_alloc_decompressor();
	if (!e->slots || !e->fifo || !e->gapd)
		fail(e, PL_NOMEM);
	for (int i = 0; !e->err && i < e->nslots; i++) {
		void *m = mmap(NULL, slot_bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
		if (m == MAP_FAILED) {
			fail(e, PL_NOMEM);
			break;
		}
		e->slots[i].sym = m;
		e->slots[i].slice = ~(u64)0;
	}
	for (int i = 0; !e->err && i < GAPS; i++) {
		e->gaps[i].mem_cap = GAP_CAP;
		if (!(e->gaps[i].mem = malloc(GAP_CAP)))
			fail(e, PL_NOMEM);
	}

	if (!e->err) {
		while (started < e->threads - 1 &&
		       !pthread_create(&tids[started], NULL, worker_main, e))
			started++;
		worker(e);
		for (int i = 0; i < started; i++)
			pthread_join(tids[i], NULL);
	}

	err = e->err;
	if (out_len)
		*out_len = e->out_off;
	if (crc)
		*crc = e->crc;
	if (stats)
		*stats = e->st;
	for (int i = 0; e->slots && i < e->nslots; i++)
		if (e->slots[i].sym)
			munmap(e->slots[i].sym, slot_bytes);
	for (int i = 0; i < GAPS; i++)
		free(e->gaps[i].mem);
	libdeflate_free_decompressor(e->gapd);
	pthread_mutex_destroy(&e->mu);
	pthread_cond_destroy(&e->cv);
	free(e->fifo);
	free(e->slots);
	free(e);
	return err;
}

/* ---- One thread, system zlib ----------------------------------------------- */

enum pl_status pl_inflate_serial(const uint8_t *in, size_t in_len, enum pl_format format,
				 pl_sink sink, void *ctx, uint64_t *out_len, uint32_t *crc)
{
	enum { CAP = 1 << 20 };
	enum pl_status s = PL_OK;
	uint64_t off = 0;
	size_t used = 0;
	uint32_t c = 0;
	uint8_t *buf = malloc(CAP);
	z_stream z = {0};
	int r = Z_OK;

	if (!buf || inflateInit2(&z, format == PL_GZIP ? 31 : -15) != Z_OK) {
		free(buf);
		return PL_NOMEM;
	}
	while (s == PL_OK) {
		uInt give = (uInt)MIN(in_len - used, 1u << 30);
		z.next_in = (Bytef *)in + used;
		z.avail_in = give;
		z.next_out = buf;
		z.avail_out = CAP;
		r = inflate(&z, Z_NO_FLUSH);
		used += give - z.avail_in;
		size_t n = CAP - z.avail_out;
		c = libdeflate_crc32(c, buf, n);
		if (n && sink(ctx, buf, n, off))
			s = PL_STOPPED;
		off += n;
		if (r == Z_STREAM_END) {
			if (format == PL_RAW || !gzip_header(in, in_len, used))
				break;
			inflateReset(&z);
		} else if (r == Z_BUF_ERROR || (r == Z_OK && used == in_len && z.avail_out)) {
			s = PL_TRUNCATED;
		} else if (r != Z_OK) {
			s = z.msg && strstr(z.msg, "check") ? PL_CRC : PL_CORRUPT;
		}
	}
	inflateEnd(&z);
	free(buf);
	if (out_len)
		*out_len = off;
	if (crc)
		*crc = c;
	return s;
}

/* ---- Whole buffers --------------------------------------------------------- */

struct pl_decoder *pl_decoder_new(void) { return (struct pl_decoder *)libdeflate_alloc_decompressor(); }
void pl_decoder_free(struct pl_decoder *d) { libdeflate_free_decompressor((void *)d); }

enum pl_status pl_inflate(struct pl_decoder *d, const uint8_t *in, size_t in_len,
			  uint8_t *out, size_t out_len)
{
	size_t used;
	return libdeflate_deflate_decompress_ex((void *)d, in, in_len, out, out_len, &used, NULL)
		== LIBDEFLATE_SUCCESS ? PL_OK : PL_CORRUPT;
}

/* libdeflate picks its CRC routine on first use. Do that before any threads start. */
__attribute__((constructor)) static void pick_crc32(void) { libdeflate_crc32(0, "", 1); }

uint32_t pl_crc32(uint32_t crc, const void *p, size_t n) { return libdeflate_crc32(crc, p, n); }

uint32_t pl_crc32_combine(uint32_t a, uint32_t b, uint64_t len_b)
{
	return (uint32_t)crc32_combine(a, b, (z_off_t)len_b);
}

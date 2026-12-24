/*
 * Decoding a single DEFLATE stream on many threads, in about 140 KB each.
 *
 * A DEFLATE block can copy from the 32 KB before it, so a thread that starts in the
 * middle of a stream lacks its history. Building on pugz (Kerbiriou & Chikhi, 2019) and
 * rapidgzip (Knespel & Brunst, 2023), each thread takes a slice of the input and
 *   1. finds a plausible dynamic block header in it,
 *   2. skims the slice: decodes it to 16-bit symbols, writing "byte i of the unknown
 *      window" markers for anything it cannot know yet, and keeps only the last 32 KB,
 *   3. waits until the slice before it knows where it ended. If that is exactly the bit
 *      where this one began, the last 32 KB are resolved and handed to the next slice,
 *   4. decodes the slice again, now with its history, and hands on the bytes as they come.
 * A wrongly guessed start is harmless: that slice is decoded once, in its turn. Decoding
 * twice costs time on paper, but the other designs keep whole slices in memory, and
 * filling that memory takes longer.
 */
#include <arm_neon.h>
#include <fcntl.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <sys/mman.h>
#include "common.h"

#define WINDOW		32768
#define MARKER		0x8000
#define BUFFER		(80u << 10)	/* a window, then room for what is decoded */
#define PARTS		128		/* slices between the newest and the oldest unchecked */

enum pi_stop { PI_BOUNDARY, PI_FINAL, PI_STOPPED, PI_BAD };
#define PI_CHECK(expr) if (unlikely(!(expr))) return PI_BAD
#define SLACK		(2 * 34 + 258 + 64)	/* elements that two steps or a match may write */

#include "tables.h"

struct out {
	void *base;		/* WINDOW elements of history, then the output */
	size_t room;		/* elements at `base` */
	size_t history;		/* how much of the window is real */
	u64 total;
	u32 crc;
	u64 at;			/* where `total` started in the whole output */
	pl_sink sink;
	void *ctx;
	const _Atomic int *stop;
};

/* Hands on what was decoded and moves the last 32 KB to the front. */
static bool spill8(struct out *o, const u8 *end)
{
	u8 *start = (u8 *)o->base + WINDOW;
	const size_t n = end - start;

	if (!n)
		return true;
	o->crc = pl_crc32(o->crc, start, n);
	if (o->sink(o->ctx, start, n, o->at + o->total))
		return false;
	o->total += n;
	o->history = MIN(o->history + n, WINDOW);
	memmove(o->base, (u8 *)o->base + n, WINDOW);
	return !o->stop || !*o->stop;
}

static bool spill16(struct out *o, const u16 *end)
{
	const size_t n = end - ((u16 *)o->base + WINDOW);

	o->total += n;
	memmove(o->base, (u16 *)o->base + n, WINDOW * 2);
	return !*o->stop;
}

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
#define PUT_TWO(d, low) memcpy(d, &(u16){ low }, 2)
#define COPY_SHORT(d, s) vst1q_u8_x2(d, vld1q_u8_x2(s))
#define COPY_LITERALS(d, s, n) memcpy(d, s, n)
#define SPLAT_T uint8x16_t
#define SPLAT(x) vdupq_n_u8(x)
#define SPILL() do {							\
	if (!spill8(o, out))					\
		return PI_STOPPED;					\
	out = (ELEM *)o->base + WINDOW;				\
	hist = out - o->history;					\
} while (0)
#include "kernel.h"
#undef SPILL

#define FUNCNAME run16
#define ELEM u16
#define PUT_TWO(d, low) memcpy(d, &(u32){ ((low) & 255) | (u32)((low) >> 8) << 16 }, 4)
#define COPY_SHORT(d, s) vst1q_u16_x4(d, vld1q_u16_x4(s))
#define COPY_LITERALS(d, s, n) widen(d, s, n)
#define SPLAT_T uint8x16_t
#define SPLAT(x) vreinterpretq_u8_u16(vdupq_n_u16(x))
#define SPILL() do {							\
	if (!spill16(o, out))					\
		return PI_STOPPED;					\
	out = (ELEM *)o->base + WINDOW;				\
} while (0)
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

/* ---- Mapped files ---------------------------------------------------------- */

/* Has macOS read from the disk what comes next, which mapped memory alone does too late. */
void pl_read_ahead(int fd, uint64_t from, uint64_t to)
{
	struct radvisory part = { .ra_offset = from, .ra_count = to - from };

	fcntl(fd, F_RDADVISE, &part);
}

/* Mapping a part of the file again, over itself, changes nothing for anyone reading it,
 * but frees the memory that kept track of its pages. */
void pl_pass(struct pl_file *f, const uint8_t *p)
{
	const u64 step = 1u << 20, keep = 4u << 20, at = p - f->bytes;
	u64 from = __atomic_load_n(&f->passed, __ATOMIC_RELAXED);
	const u64 to = at < keep ? 0 : (at - keep) & ~(step - 1);

	u64 asked = __atomic_load_n(&f->asked, __ATOMIC_RELAXED);
	const u64 ask = MIN(at + (32u << 20), f->size), start = asked < at || asked > ask + step ? at : asked;

	if (f->fd >= 0 && (ask >= start + 4 * step || (ask == f->size && ask > start)) &&
	    __atomic_compare_exchange_n(&f->asked, &asked, ask, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED))
		pl_read_ahead(f->fd, start, ask);

	/* Going back to a part that was read or skipped before starts over there. */
	if (f->fd >= 0 && (to > from || at < from) &&
	    __atomic_compare_exchange_n(&f->passed, &from, to, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED) && to > from)
		mmap((void *)(f->bytes + from), to - from, PROT_READ,
		     MAP_PRIVATE | MAP_FIXED | MAP_RESILIENT_MEDIA, f->fd, from);
}

/* Pieces of a file that several threads write are not in order, and macOS then puts off
 * all of the disk work until close(), which does it on one thread. So each thread starts it
 * for what it wrote. Only mapped memory can ask for that; nothing here touches the pages. */
void pl_settle(int fd, uint64_t offset, uint64_t n)
{
	const u64 page = 16384, from = offset & ~(page - 1), size = offset + n - from;
	void *p = n ? mmap(NULL, size, PROT_READ, MAP_SHARED, fd, from) : MAP_FAILED;

	if (p == MAP_FAILED)
		return;
	msync(p, size, MS_ASYNC);
	munmap(p, size);
}

/* ---- Engine --------------------------------------------------------------- */

/* What a finished slice adds to the checksum. */
struct part {
	bool done;
	bool ends;		/* a gzip member, which should come to these: */
	u32 want_crc, want_size;
	u32 crc;
	u64 n;
};

struct engine {
	struct pl_file *file;
	const u8 *in;
	size_t in_len, slice_bytes;
	enum pl_format format;
	bool alone;
	pl_sink sink;
	void *ctx;
	u64 nslices;

	pthread_mutex_t mu;
	pthread_cond_t cv;
	_Atomic int err;

	/* Slices, counted up: handed out, decoded or resolved in order, checked in order. */
	u64 next, turn, checked;
	_Atomic bool ended;	/* set by whoever has the turn */

	/* These belong to whoever has the turn. */
	u64 bit, out_off, adopted;
	u8 window[WINDOW];
	size_t window_len;	/* history that exists so far, up to WINDOW */

	struct part parts[PARTS];
	u32 crc;		/* of the member so far, or of the last one */
	u64 member_len;
};

static void fail(struct engine *e, enum pl_status s)
{
	pthread_mutex_lock(&e->mu);
	if (!e->err)
		e->err = s;
	pthread_cond_broadcast(&e->cv);
	pthread_mutex_unlock(&e->mu);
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

static void add_part(struct engine *e, const struct part *p)
{
	e->crc = e->member_len ? pl_crc32_combine(e->crc, p->crc, p->n) : p->crc;
	e->member_len += p->n;
	if (!p->ends)
		return;
	if (e->crc != p->want_crc || (u32)e->member_len != p->want_size)
		e->err = PL_CRC;
	e->member_len = 0;
}

/* Reports a finished slice and checks all that can be checked in order. */
static void finish(struct engine *e, u64 slice, struct part p)
{
	p.done = true;
	pthread_mutex_lock(&e->mu);
	e->parts[slice % PARTS] = p;
	while (!e->err && e->parts[e->checked % PARTS].done) {
		struct part *q = &e->parts[e->checked++ % PARTS];
		add_part(e, q);
		q->done = false;
	}
	pthread_cond_broadcast(&e->cv);
	pthread_mutex_unlock(&e->mu);
}

/* The stream or member ended at e->bit: reads the trailer and looks for another member. */
static bool end_member(struct engine *e, struct part *p)
{
	size_t pos = (e->bit + 7) >> 3, h;

	if (e->format == PL_RAW) {
		e->ended = true;
		return true;
	}
	if (e->in_len - pos < 8) {
		fail(e, PL_TRUNCATED);
		return false;
	}
	p->ends = true;
	p->want_crc = load32(e->in + pos);
	p->want_size = load32(e->in + pos + 4);
	pos += 8;
	h = pos < e->in_len ? gzip_header(e->in, e->in_len, pos) : 0;
	/* Like gzip, ignore zero padding or trailing bytes that are not a member. */
	if (!h)
		e->ended = true;
	e->bit = (u64)(pos + h) * 8;
	e->window_len = 0;
	return true;
}

/* Gives the turn to the next slice. */
static void pass_turn(struct engine *e)
{
	pthread_mutex_lock(&e->mu);
	e->turn++;
	pthread_cond_broadcast(&e->cv);
	pthread_mutex_unlock(&e->mu);
}

static bool failed(struct engine *e, int result)
{
	if (result == PI_BOUNDARY || result == PI_FINAL)
		return false;
	if (result == PI_STOPPED)
		fail(e, PL_STOPPED);
	else
		fail(e, e->bit + 64 * 8 >= (u64)e->in_len * 8 ? PL_TRUNCATED : PL_CORRUPT);
	return true;
}

/* Decodes up to the end of a slice on the known window, while holding the turn. */
static void decode_directly(struct engine *e, struct decoder *d, u8 *buffer, u64 slice, u64 end)
{
	struct part p = { 0 };
	const u64 began = e->out_off;

	while (!e->ended && e->bit < end) {
		struct out o = {
			.base = buffer, .room = BUFFER, .history = e->window_len, .at = e->out_off,
			.sink = e->sink, .ctx = e->ctx, .stop = &e->err,
		};
		memcpy(buffer, e->window, WINDOW);
		if (p.ends) {
			/* A second member. The checks have to catch up with the first. */
			pthread_mutex_lock(&e->mu);
			while (!e->err && e->checked != slice)
				pthread_cond_wait(&e->cv, &e->mu);
			add_part(e, &p);
			pthread_mutex_unlock(&e->mu);
			p = (struct part){ 0 };
		}
		int r = run8(d, e->in, e->in_len, &e->bit, end, &o);
		if (failed(e, r))
			return;
		e->out_off += o.total;
		e->window_len = o.history;
		memcpy(e->window, buffer, WINDOW);
		p.crc = o.crc;
		p.n = o.total;
		if (r == PI_FINAL && !end_member(e, &p))
			return;
	}
	const u64 total = e->out_off - began;
	pass_turn(e);
	if (!e->alone)
		e->sink(e->ctx, NULL, total, began);
	finish(e, slice, p);
}

/* Decodes ahead for the bits where a slice's first and last blocks begin and end, how much
 * they hold, and which 32 KB they end on. */
static int skim(struct engine *e, struct decoder *d, u8 *buffer, u64 end,
		u64 *from, u64 *to, u64 *total)
{
	u16 *window = (u16 *)buffer;

	while ((*from = find_block(e->in, e->in_len, *from, end)) < end) {
		struct out o = { .base = buffer, .room = BUFFER / 2, .history = WINDOW, .stop = &e->err };
		for (unsigned i = 0; i < WINDOW; i++)
			window[i] = MARKER + i;
		*to = *from;
		int r = run16(d, e->in, e->in_len, to, end, &o);
		*total = o.total;
		if (r != PI_BAD)
			return r;
		++*from;
	}
	return PI_BAD;
}

/* Leaves the window that this slice ends on for the next one, and takes the one this
 * slice starts with. */
static void trade_windows(struct engine *e, u8 *buffer)
{
	const u16 *symbols = (const u16 *)buffer;
	u8 *own = buffer + WINDOW;

	/* Byte i is written at or before symbol i, but symbol i + 1 sits beyond it. */
	for (unsigned i = 0; i < WINDOW; i++)
		buffer[i] = symbols[i] < MARKER ? (u8)symbols[i] : e->window[symbols[i] - MARKER];
	memcpy(own, e->window, WINDOW);
	memcpy(e->window, buffer, WINDOW);
	memcpy(buffer, own, WINDOW);
}

static void work(struct engine *e, u8 *buffer)
{
	struct decoder d;

	d.fixed = false;
	for (;;) {
		pthread_mutex_lock(&e->mu);
		while (!e->err && e->next < e->nslices && e->next >= e->checked + PARTS)
			pthread_cond_wait(&e->cv, &e->mu);
		const u64 slice = e->next;
		const bool early = e->turn != slice && !e->alone;
		if (e->err || e->ended || slice == e->nslices) {
			pthread_mutex_unlock(&e->mu);
			return;
		}
		e->next++;
		pthread_mutex_unlock(&e->mu);

		u64 from = slice * e->slice_bytes * 8, to = 0, total = 0;
		const u64 end = MIN(from + (u64)e->slice_bytes * 8, (u64)e->in_len * 8);
		pl_pass(e->file, e->in + (from >> 3));
		int r = early ? skim(e, &d, buffer, end, &from, &to, &total) : PI_BAD;

		pthread_mutex_lock(&e->mu);
		while (!e->err && !e->ended && e->turn != slice)
			pthread_cond_wait(&e->cv, &e->mu);
		const bool over = e->err || e->ended;
		pthread_mutex_unlock(&e->mu);
		if (over)
			return;
		if ((r != PI_BOUNDARY && r != PI_FINAL) || from != e->bit || e->window_len < WINDOW) {
			decode_directly(e, &d, buffer, slice, end);
			continue;
		}

		struct part p = { 0 };
		struct out o = {
			.base = buffer, .room = BUFFER, .history = WINDOW, .at = e->out_off,
			.sink = e->sink, .ctx = e->ctx, .stop = &e->err,
		};
		trade_windows(e, buffer);
		e->bit = to;
		e->out_off += total;
		e->adopted++;
		if (r == PI_FINAL && !end_member(e, &p))
			return;
		pass_turn(e);
		r = run8(&d, e->in, e->in_len, &from, to, &o);
		if (failed(e, r))
			return;
		e->sink(e->ctx, NULL, total, o.at);
		p.crc = o.crc;
		p.n = total;
		finish(e, slice, p);
	}
}

static void *worker(void *arg)
{
	struct engine *e = arg;
	u8 *buffer = mmap(NULL, BUFFER, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);

	pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
	if (buffer == MAP_FAILED) {
		fail(e, PL_NOMEM);
		return NULL;
	}
	work(e, buffer);
	munmap(buffer, BUFFER);
	return NULL;
}

enum pl_status pl_inflate(struct pl_file *file, const uint8_t *in, size_t in_len, enum pl_format format,
			  int threads, pl_sink sink, void *ctx, struct pl_inflated *result)
{
	struct engine *e = mmap(NULL, sizeof(*e), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	pthread_t tids[64];
	int started = 0;
	enum pl_status err;

	if (e == MAP_FAILED)
		return PL_NOMEM;
	e->file = file;
	e->in = in;
	e->in_len = in_len;
	e->format = format;
	e->sink = sink;
	e->ctx = ctx;
	if (format == PL_GZIP) {
		size_t h = gzip_header(in, in_len, 0);
		if (!h) {
			munmap(e, sizeof(*e));
			return PL_CORRUPT;
		}
		e->bit = (u64)h * 8;
	}
	e->slice_bytes = MIN(MAX(in_len / (MAX(threads, 1) * 4), 64 << 10), 512 << 10);
	e->nslices = DIV_ROUND_UP(in_len, e->slice_bytes);
	threads = MIN(MIN(threads, 64), (int)MIN(e->nslices, 64));
	e->alone = threads <= 1;
	pthread_mutex_init(&e->mu, NULL);
	pthread_cond_init(&e->cv, NULL);
	while (started < threads - 1 && !pthread_create(&tids[started], NULL, worker, e))
		started++;
	worker(e);
	for (int i = 0; i < started; i++)
		pthread_join(tids[i], NULL);
	pthread_mutex_destroy(&e->mu);
	pthread_cond_destroy(&e->cv);

	err = e->err ? e->err : e->ended ? PL_OK : PL_TRUNCATED;
	*result = (struct pl_inflated){ .length = e->out_off, .crc = e->crc, .slices = e->nslices, .adopted = e->adopted };
	munmap(e, sizeof(*e));
	return err;
}

/* ---- One small stream ------------------------------------------------------ */

struct pl_decoder {
	u8 buffer[BUFFER];
	struct decoder d;
};

struct pl_decoder *pl_decoder_new(void)
{
	void *p = mmap(NULL, sizeof(struct pl_decoder), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	return p == MAP_FAILED ? NULL : p;
}

void pl_decoder_free(struct pl_decoder *d) { if (d) munmap(d, sizeof(*d)); }

enum pl_status pl_inflate_small(struct pl_decoder *d, const uint8_t *in, size_t in_len,
				pl_sink sink, void *ctx, struct pl_inflated *result)
{
	struct out o = { .base = d->buffer, .room = BUFFER, .sink = sink, .ctx = ctx };
	u64 bit = 0;
	const int r = run8(&d->d, in, in_len, &bit, ~(u64)0, &o);

	*result = (struct pl_inflated){ .length = o.total, .crc = o.crc };
	return r == PI_FINAL ? PL_OK : r == PI_STOPPED ? PL_STOPPED : PL_CORRUPT;
}


/*
 * DEFLATE on many threads in about a megabyte.
 *
 * Finding matches normally takes a private set of tables on every thread. Here all
 * threads share one index: for each position, how far back the same 4 bytes (and the
 * same 3 bytes) last occurred. Building it takes 0.5 ns per byte, so threads take turns,
 * and the slow part, choosing between the matches, runs everywhere at once:
 *   1. The input is mapped 256 KB at a time and cut into pieces of 4 KB.
 *   2. Each piece is parsed on its own thread for the cheapest path through its
 *      matches, priced with statistics from a fixed distance back in the file.
 *   3. In order, pieces are merged into blocks for as long as that saves space. A
 *      finished block's exact size gives the next one its place in the file.
 *   4. Blocks are encoded in parallel, straight to their place.
 * Nothing depends on timing, so the same input always gives the same output.
 */
#include "libdeflate/lib_common.h"
#include "libdeflate.h"
#include "libdeflate/huffman.h"
#include <arm_neon.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#include "include/CPleat.h"

#define noinline	__attribute__((noinline))

#define WINDOW		32768u
#define PIECE		4096u
#define CHUNK		(256u << 10)
#define FLAT_PIECE	(64u << 10)	/* when there are no matches to find */
#define NODES		512		/* positions weighed against each other at once */
#define MAX_MATCH	258
#define PRICE		32		/* price of one bit */
#define END_OF_BLOCK	256
#define NLITLEN		286
#define NOFFSET		30
#define NSYMS		(NLITLEN + NOFFSET)

#define DEPTH		48		/* earlier occurrences to look at */
#define NICE		64		/* a match this long is taken at once */
#define MAX_AHEAD	20		/* pieces between the newest and the last in order */
#define EPOCH		16		/* units that share one set of prices */
#define MAX_TOKENS	10240		/* in a block */
#define TOKENS		(PIECE / 3 + 2)	/* in a piece */

/* A run of literals, then a match: run << 23 | (length - 3) << 15 | (offset - 1).
 * The literals themselves stay in the input. LONG_RUN means that many and no match. */
#define LONG_RUN	511u

struct index {
	u16 *four, *three;		/* distance back to the same bytes, 0 for none */
	u32 nfour, nthree;		/* both are rings */
};

struct prices {
	u32 length[MAX_MATCH + 5];
	u16 literal[256];
	u16 offset[32];
};

struct counts { u16 n[NSYMS]; };

static forceinline u32 load32(const u8 *p) { u32 v; memcpy(&v, p, 4); return v; }
static forceinline u64 load64(const u8 *p) { u64 v; memcpy(&v, p, 8); return v; }

/* ---- Index ----------------------------------------------------------------- */

/* Positions count up across files, and tables hold their low 16 bits. An entry from long
 * ago can look recent. That is harmless: matches are always compared byte by byte. */
static void add_to_index(const struct index *x, u16 *heads4, unsigned bits4, u16 *heads3, unsigned bits3,
			 u64 at, const u8 *in, size_t n, size_t readable)
{
	u16 *four = x->four + at % x->nfour, *three = x->three + at % x->nthree;
	size_t i = 0;

	for (; i < n && i + 4 <= readable; i++) {
		u32 v = load32(in + i), a = v * 0x9E3779B1u >> (32 - bits4), b = (v << 8) * 0x9E3779B1u >> (32 - bits3);
		four[i] = (u16)(at + i - heads4[a]);
		three[i] = (u16)(at + i - heads3[b]);
		heads4[a] = heads3[b] = (u16)(at + i);
	}
	for (; i < n; i++)
		four[i] = three[i] = 0;
}

/* ---- Prices ---------------------------------------------------------------- */

static void set_prices(struct prices *p, const u32 *n)
{
	float all = 20, offsets = 3, bits;

	for (int i = 0; i < NLITLEN; i++)
		all += n[i];
	for (int i = 0; i < NOFFSET; i++)
		offsets += n[NLITLEN + i];
	all = log2f(all);
	offsets = log2f(offsets);
	for (int i = 0; i < 256; i++) {
		bits = all - log2f(n[i] + 0.07f);
		p->literal[i] = MIN(MAX(bits, 1), 14) * PRICE;
	}
	for (int slot = 0, l = 3; slot < 29; slot++) {
		bits = all - log2f(n[257 + slot] + 0.07f);
		bits = MIN(MAX(bits, 1), 14) + deflate_extra_length_bits[slot];
		for (; l <= MAX_MATCH && deflate_length_slot[l] == slot; l++)
			p->length[l] = bits * PRICE;
	}
	for (int i = 0; i < NOFFSET; i++) {
		bits = offsets - log2f(n[NLITLEN + i] + 0.1f);
		p->offset[i] = (MIN(MAX(bits, 1), 14) + deflate_extra_offset_bits[i]) * PRICE;
	}
}

static void default_prices(struct prices *p)
{
	for (int i = 0; i < 256; i++)
		p->literal[i] = 7 * PRICE;
	for (int l = 3; l <= MAX_MATCH; l++)
		p->length[l] = (5.5f + deflate_extra_length_bits[deflate_length_slot[l]]) * PRICE;
	for (int i = 0; i < NOFFSET; i++)
		p->offset[i] = (4.5f + deflate_extra_offset_bits[i]) * PRICE;
}

/* ---- Parsing --------------------------------------------------------------- */

struct match { u16 length, offset; };

static forceinline unsigned extend(const u8 *a, const u8 *b, unsigned n, unsigned max)
{
	while (n + 8 <= max) {
		u64 x = load64(a + n) ^ load64(b + n);
		if (x)
			return n + (__builtin_ctzll(x) >> 3);
		n += 8;
	}
	while (n < max && a[n] == b[n])
		n++;
	return n;
}

/* Longer and longer matches at `p`, each at its nearest. `max` is at least 4. */
static forceinline unsigned find_matches(const struct index *x, u32 four, u32 three, const u8 *p,
					 unsigned max, u32 back, struct match *m)
{
	const u32 v = load32(p);
	unsigned found = 0, best = 3;
	u32 d = x->three[three], far = 0;

	if (d - 1 < back && (load32(p - d) ^ v) << 8 == 0)
		m[found++] = (struct match){ 3, d };
	for (int tries = DEPTH; tries; tries--) {
		d = x->four[four];
		far += d;
		if (d == 0 || far > back)
			break;
		const u8 *q = p - far;
		if (load32(q + best - 3) == load32(p + best - 3) && load32(q) == v) {
			unsigned n = extend(p, q, 4, max);
			if (n > best) {
				best = n;
				m[found++] = (struct match){ n, far };
				if (n >= NICE || n == max)
					break;
			}
		}
		four = four >= d ? four - d : four + x->nfour - d;
	}
	return found;
}

/* Finds the cheapest way to spell in[0..n) and returns its tokens. `back` bytes before
 * `in` may be referred to, `at` is the position of `in` in the index. */
static noinline unsigned parse(const struct index *x, u64 at, const u8 *in, u32 n, u32 back,
			       const struct prices *price, u32 *token, struct counts *count)
{
	u32 cost[NODES + NICE + 4], how[NODES + NICE + 4];
	struct match m[NICE];
	u32 base = 0, run = 0;
	unsigned ntokens = 0;
	const u32 four = at % x->nfour, three = at % x->nthree;

	memset(count, 0, sizeof(*count));
	while (base < n) {
		struct match taken = { 0, 0 };
		unsigned i, end = 0;

		cost[0] = 0;
		for (i = 0; i < NODES && base + i < n; i++) {
			const u32 p = base + i;
			const u32 here = cost[i];
			const unsigned max = MIN(n - p, MAX_MATCH);

			if (i == end) {
				/* No match reaches past this point. */
				if (i >= NODES / 2)
					break;
				cost[++end] = ~0u;
			}
			u32 c = here + price->literal[in[p]], old = cost[i + 1];
			cost[i + 1] = MIN(c, old);
			how[i + 1] = c < old ? 1u << 16 : how[i + 1];
			/* A match that got here for free will not be beaten from here. */
			if (max < 4 || (i + 1 < end && cost[i + 1] <= here))
				continue;
			unsigned found = find_matches(x, four + p, three + p, in + p, max,
						      MIN(back + p, WINDOW), m);
			if (!found)
				continue;
			const unsigned longest = m[found - 1].length;
			if (longest >= NICE) {
				taken = m[found - 1];
				break;
			}
			while (end < i + longest)
				cost[++end] = ~0u;
			for (unsigned k = 0, l = 3; k < found; k++) {
				const unsigned last = m[k].length;
				const uint32x4_t to = vdupq_n_u32(here + price->offset[deflate_get_offset_slot(m[k].offset)]);
				const uint32x4_t offset = vdupq_n_u32(m[k].offset), limit = vdupq_n_u32(last);
				uint32x4_t length = { l, l + 1, l + 2, l + 3 };
				for (; l <= last; l += 4, length = vaddq_u32(length, vdupq_n_u32(4))) {
					uint32x4_t new = vaddq_u32(to, vld1q_u32(price->length + l));
					uint32x4_t old = vld1q_u32(cost + i + l);
					uint32x4_t better = vandq_u32(vcltq_u32(new, old), vcleq_u32(length, limit));
					vst1q_u32(cost + i + l, vbslq_u32(better, new, old));
					vst1q_u32(how + i + l, vbslq_u32(better, vorrq_u32(offset, vshlq_n_u32(length, 16)),
									 vld1q_u32(how + i + l)));
				}
				l = last + 1;
			}
		}
		/* Turn the path around, then walk it. */
		for (unsigned j = i; j; ) {
			u32 step = how[j];
			j -= step >> 16;
			cost[j] = step;
		}
		for (unsigned j = 0; ; ) {
			struct match s = taken;
			if (j < i) {
				s = (struct match){ cost[j] >> 16, cost[j] };
				if (s.length == 1) {
					count->n[in[base + j++]]++;
					if (++run == LONG_RUN) {
						token[ntokens++] = LONG_RUN << 23;
						run = 0;
					}
					continue;
				}
			}
			if (s.length) {
				count->n[257 + deflate_length_slot[s.length]]++;
				count->n[NLITLEN + deflate_get_offset_slot(s.offset)]++;
				token[ntokens++] = run << 23 | (u32)(s.length - 3) << 15 | (s.offset - 1);
				run = 0;
			}
			if (j >= i)
				break;
			j += s.length;
		}
		base += i + taken.length;
	}
	return ntokens;
}

/* Without statistics to go by, parse twice and price the second try with the first. */
static noinline unsigned parse_blind(const struct index *x, u64 at, const u8 *in, u32 n, u32 back,
				     struct prices *price, u32 *token, struct counts *count)
{
	u32 sums[NSYMS];

	default_prices(price);
	parse(x, at, in, n, back, price, token, count);
	for (int i = 0; i < NSYMS; i++)
		sums[i] = count->n[i];
	set_prices(price, sums);
	return parse(x, at, in, n, back, price, token, count);
}

/* ---- Blocks ---------------------------------------------------------------- */

struct slot { u8 *map; u32 pending; };	/* a mapped part of the input, and pieces in it */

struct piece { const u8 *in; u32 n, tokens; struct slot *slot; };

enum kind { DYNAMIC, FIXED, STORED };

/* What it takes to write a block. */
struct plan {
	enum kind kind;
	bool final;
	u8 lens[288 + 32];
	u64 size;			/* bytes, everything included */
};

struct header { u32 bits, nlitlen, noffset, nprecode, nitems; u32 codes[19]; u8 lens[19]; unsigned items[NSYMS + 4]; };

static void plan_header(struct header *h, const u8 *lens)
{
	u8 all[NSYMS + 4];
	u32 freqs[19];

	for (h->nlitlen = NLITLEN; h->nlitlen > 257 && !lens[h->nlitlen - 1]; h->nlitlen--);
	for (h->noffset = NOFFSET; h->noffset > 1 && !lens[288 + h->noffset - 1]; h->noffset--);
	memcpy(all, lens, h->nlitlen);
	memcpy(all + h->nlitlen, lens + 288, h->noffset);
	h->nitems = deflate_compute_precode_items(all, h->nlitlen + h->noffset, freqs, h->items);
	deflate_make_huffman_code(19, MAX_PRE_CODEWORD_LEN, freqs, h->lens, h->codes);
	for (h->nprecode = 19; h->nprecode > 4 && !h->lens[deflate_precode_lens_permutation[h->nprecode - 1]]; h->nprecode--);
	h->bits = 14 + 3 * h->nprecode;
	for (int i = 0; i < 19; i++)
		h->bits += freqs[i] * (h->lens[i] + deflate_extra_precode_bits[i]);
}

static u8 fixed_length(unsigned symbol) { return symbol < 144 ? 8 : symbol < 256 ? 9 : symbol < 280 ? 7 : symbol < 288 ? 8 : 5; }

/* Picks the smallest kind of block for `n` bytes with these symbol counts. */
static noinline void make_plan(struct plan *plan, u32 *freqs, u64 n, bool final)
{
	u32 codes[288];
	struct header h;
	u64 dynamic = 3, fixed = 3, stored;

	freqs[END_OF_BLOCK] = 1;
	memset(plan->lens, 0, sizeof(plan->lens));
	deflate_make_huffman_code(NLITLEN, MAX_LITLEN_CODEWORD_LEN, freqs, plan->lens, codes);
	deflate_make_huffman_code(NOFFSET, MAX_OFFSET_CODEWORD_LEN, freqs + NLITLEN, plan->lens + 288, codes);
	plan_header(&h, plan->lens);
	dynamic += h.bits;
	for (int i = 0; i < NSYMS; i++) {
		unsigned extra = i < 257 ? 0 : i < NLITLEN ? deflate_extra_length_bits[i - 257] : deflate_extra_offset_bits[i - NLITLEN];
		unsigned at = i < NLITLEN ? i : i + 2;
		dynamic += (u64)freqs[i] * (plan->lens[at] + extra);
		fixed += (u64)freqs[i] * (fixed_length(at) + extra);
	}
	/* Blocks that are not the last end in an empty stored one, on a byte boundary. */
	dynamic = final ? (dynamic + 7) >> 3 : ((dynamic + 10) >> 3) + 4;
	fixed = final ? (fixed + 7) >> 3 : ((fixed + 10) >> 3) + 4;
	stored = n + 5 * DIV_ROUND_UP(MAX(n, 1), 65535);
	plan->final = final;
	plan->size = MIN(MIN(dynamic, fixed), stored);
	plan->kind = plan->size == stored ? STORED : plan->size == fixed ? FIXED : DYNAMIC;
	if (plan->kind == FIXED)
		for (int i = 0; i < 288 + 32; i++)
			plan->lens[i] = fixed_length(i);
}

struct output {
	u64 bits;
	unsigned nbits;
	u8 *next, *start, *end;
	int fd;			/* -1 when it all has to fit in memory */
	u64 at;
	int error;
};

static void write_out(struct output *o, const u8 *p, size_t left)
{
	while (left && !o->error) {
		ssize_t n = pwrite(o->fd, p, left, o->at);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0) {
			o->error = n ? errno : EIO;
			break;
		}
		p += n;
		left -= n;
		o->at += n;
	}
}

static noinline void flush(struct output *o)
{
	if (o->fd < 0)
		o->error = ENOSPC;
	else
		write_out(o, o->start, o->next - o->start);
	o->next = o->start;
}

static forceinline void put(struct output *o, u64 bits, unsigned n)
{
	o->bits |= bits << o->nbits;
	o->nbits += n;
}

/* Makes room for 56 more bits. */
static forceinline void settle(struct output *o)
{
	if (unlikely(o->end - o->next < 8))
		flush(o);
	memcpy(o->next, &o->bits, 8);
	o->next += o->nbits >> 3;
	o->bits >>= o->nbits & 56;
	o->nbits &= 7;
}

static void put_bytes(struct output *o, const u8 *p, size_t n)
{
	if (o->fd >= 0 && n >= (size_t)(o->end - o->start)) {
		flush(o);
		write_out(o, p, n);
		return;
	}
	while (n) {
		size_t k = MIN(n, (size_t)(o->end - o->next));
		memcpy(o->next, p, k);
		o->next += k;
		p += k;
		n -= k;
		if (o->next == o->end && (n || o->fd >= 0))
			flush(o);
		if (o->error)
			return;
	}
}

/* The canonical code with these lengths, as code | length << 24. */
static void make_codes(const u8 *lens, unsigned n, u32 *codes)
{
	u32 next[16] = { 0 }, count[16] = { 0 };

	for (unsigned i = 0; i < n; i++)
		count[lens[i]]++;
	count[0] = 0;
	for (int l = 1; l < 16; l++)
		next[l] = (next[l - 1] + count[l - 1]) << 1;
	for (unsigned i = 0; i < n; i++)
		codes[i] = lens[i] ? reverse_codeword(next[lens[i]]++, lens[i]) | (u32)lens[i] << 24 : 0;
}

static noinline void write_header(struct output *o, const struct plan *plan)
{
	struct header h;

	plan_header(&h, plan->lens);
	put(o, h.nlitlen - 257, 5);
	put(o, h.noffset - 1, 5);
	put(o, h.nprecode - 4, 4);
	settle(o);
	for (u32 i = 0; i < h.nprecode; i++) {
		put(o, h.lens[deflate_precode_lens_permutation[i]], 3);
		settle(o);
	}
	for (u32 i = 0; i < h.nitems; i++) {
		unsigned symbol = h.items[i] & 31;
		put(o, h.codes[symbol], h.lens[symbol]);
		put(o, h.items[i] >> 5, deflate_extra_precode_bits[symbol]);
		settle(o);
	}
}

#define PUT_LITERAL(c) do { u32 e_ = litlen[c]; put(o, e_ & 0xFFFFFF, e_ >> 24); } while (0)

/* Where a block's pieces and tokens are. Both live in rings. */
struct span {
	const struct piece *pieces;
	const u32 *tokens;
	u32 first, npieces, max_pieces, token, max_tokens;
};

static noinline void write_codes(struct output *o, const struct plan *plan, const struct span *b)
{
	u32 litlen[288], offsets[32];

	make_codes(plan->lens, 288, litlen);
	make_codes(plan->lens + 288, 32, offsets);
	for (u32 k = 0, at = b->token; k < b->npieces && !o->error; k++) {
		const struct piece *s = &b->pieces[(b->first + k) % b->max_pieces];
		const u8 *in = s->in, *const end = in + s->n;
		for (u32 t = 0; t <= s->tokens; t++) {
			const u32 v = t < s->tokens ? b->tokens[at] : 0;
			size_t run = t < s->tokens ? v >> 23 : end - in;
			for (; run >= 4; run -= 4, in += 4) {
				PUT_LITERAL(in[0]);
				PUT_LITERAL(in[1]);
				PUT_LITERAL(in[2]);
				PUT_LITERAL(in[3]);
				settle(o);
			}
			for (; run; run--, in++)
				PUT_LITERAL(*in);
			settle(o);
			if (t == s->tokens)
				break;
			at = at + 1 == b->max_tokens ? 0 : at + 1;
			if (v >> 23 == LONG_RUN)
				continue;
			const u32 length = (v >> 15 & 255) + 3, offset = (v & 32767) + 1;
			const unsigned l = deflate_length_slot[length], d = deflate_get_offset_slot(offset);
			PUT_LITERAL(257 + l);
			put(o, length - deflate_length_slot_base[l], deflate_extra_length_bits[l]);
			put(o, offsets[d] & 0xFFFFFF, offsets[d] >> 24);
			put(o, offset - deflate_offset_slot_base[d], deflate_extra_offset_bits[d]);
			settle(o);
			in += length;
		}
	}
	PUT_LITERAL(END_OF_BLOCK);
	settle(o);
}

static void write_stored(struct output *o, const struct plan *plan, const struct span *b)
{
	u64 left = 0, room = 0;

	for (u32 k = 0; k < b->npieces; k++)
		left += b->pieces[(b->first + k) % b->max_pieces].n;
	for (u32 k = 0; k < b->npieces; k++) {
		const struct piece *s = &b->pieces[(b->first + k) % b->max_pieces];
		for (size_t done = 0; done < s->n; ) {
			if (!room) {
				u32 size = MIN(left, 65535);
				u8 head[5] = { plan->final && size == left, size, size >> 8, ~size, ~size >> 8 };
				put_bytes(o, head, 5);
				room = size;
			}
			size_t m = MIN(s->n - done, room);
			put_bytes(o, s->in + done, m);
			done += m;
			room -= m;
			left -= m;
		}
	}
}

static void write_block(struct output *o, const struct plan *plan, const struct span *b)
{
	if (plan->kind == STORED) {
		write_stored(o, plan, b);
		return;
	}
	put(o, plan->final | (plan->kind == DYNAMIC ? 2 : 1) << 1, 3);
	if (plan->kind == DYNAMIC)
		write_header(o, plan);
	write_codes(o, plan, b);
	if (!plan->final) {
		put(o, 0, 3);
		o->nbits = (o->nbits + 7) & ~7u;
		settle(o);
		put(o, 0xFFFF0000u, 32);
	} else {
		o->nbits = (o->nbits + 7) & ~7u;
	}
	settle(o);
}

/* The symbols of the block being put together, and what they cost at best. */
struct tally {
	u32 n[NSYMS];
	float litlen, offset;		/* sums of n log2 n */
	u32 nlitlen, noffset, used;
};

static forceinline float weight(u32 n) { return n * log2f(n); }

static float price_of(float litlen, float offset, u32 nlitlen, u32 noffset, u32 used)
{
	return (nlitlen ? weight(nlitlen) : 0) - litlen + (noffset ? weight(noffset) : 0) - offset + 60 + 4 * used;
}

/* Adds a piece to the block if one block for both is smaller than two. */
static bool merge(struct tally *t, const struct counts *c, bool must)
{
	struct { float sum, with; u32 n, used, with_used; } s[2] = { { 0 } };

	for (int i = 0; i < NSYMS; i++) {
		const u32 n = c->n[i], was = t->n[i];
		if (!n)
			continue;
		const int k = i >= NLITLEN;
		s[k].n += n;
		s[k].sum += weight(n);
		s[k].used++;
		s[k].with += weight(n + was) - (was ? weight(was) : 0);
		s[k].with_used += !was;
	}
	if (!must &&
	    price_of(t->litlen + s[0].with, t->offset + s[1].with, t->nlitlen + s[0].n, t->noffset + s[1].n,
		     t->used + s[0].with_used + s[1].with_used) >
	    price_of(t->litlen, t->offset, t->nlitlen, t->noffset, t->used) +
	    price_of(s[0].sum, s[1].sum, s[0].n, s[1].n, s[0].used + s[1].used))
		return false;
	for (int i = 0; i < NSYMS; i++)
		t->n[i] += c->n[i];
	t->litlen += s[0].with;
	t->offset += s[1].with;
	t->nlitlen += s[0].n;
	t->noffset += s[1].n;
	t->used += s[0].with_used + s[1].with_used;
	return true;
}

/* ---- Many threads ---------------------------------------------------------- */

#define MAPPED		(1u << 20)	/* bytes of input mapped at once */
#define SLOTS(ahead)	((ahead) + 8)
#define SLOT_BYTES	(WINDOW + MAPPED + 32768)
#define LINE		128		/* bytes that move between processors at once */
#define SPIN		2000		/* looks before going to sleep */
#define STOCK		4		/* pieces to keep ready for parsing */
#define JOBS		32
#define PIECES		256		/* in blocks that are not written yet */
#define FILES(ahead)	((ahead) + JOBS + 2)
#define WIDE		(32u << 10)	/* to write parts without matches with */
#define BITS4		14		/* of the hash of 4 bytes, where chains start */
#define BITS3		16		/* of the hash of 3 bytes, which has no chains */

struct file {
	struct pl_source source;
	u64 indexed;			/* bytes cut into units */
	u64 start, packed;		/* place in the output */
	u32 crc, pending;		/* units and blocks not finished */
	bool open, placed, closed;	/* closed: its last block has a place */
};

/* What parsing a piece leaves behind: its symbols, or how to write one without matches. */
struct parsed {
	u32 ntokens;
	union { struct counts counts; struct plan plan; };
};

/* A few pieces in a row, or a longer one without matches that needs only a Huffman code. */
struct unit {
	enum { EMPTY, READY, BUSY, PARSED } state;
	bool flat, blind, last;
	struct file *file;
	struct slot *slot;
	const u8 *in;
	u32 n, back, number;		/* number: of its first piece */
	u64 at;
	struct parsed *parsed;
};

struct job {
	struct plan plan;
	struct file *file;
	u64 at, bytes;
	u32 first, npieces, token, ntokens;
	bool done;
};

struct pipe {
	/* What every thread reads all the time and nobody changes. It and the prices share no
	 * cache line with what does change. */
	const struct pl_callbacks *calls;
	void *ctx;
	int fd;
	u32 ahead, batch;		/* units on the way, and pieces in each */
	u32 epoch, ring;		/* pieces between new prices, and room for tokens */
	struct index index;
	u16 *heads4, *heads3;
	u32 *scratch, *tokens;
	u8 *maps;
	struct unit *unit;

	_Alignas(LINE) struct prices prices[3];

	_Alignas(LINE) pthread_mutex_t lock;
	pthread_cond_t changed;
	_Atomic u32 events;
	u32 sleeping;
	int status, error;

	/* Each counts up. A unit or job lives at its number modulo the array size. */
	u32 units, parsing, committed;
	u32 jobs, writing, retired;
	u32 npieces, pieces_free;
	u32 tokens_used, token;		/* token: the ring's next free place */
	u32 epochs_ready;
	bool building, committing, no_more;

	/* These belong to whoever is building. */
	_Alignas(LINE) struct file *current;
	struct slot *slot;		/* what is being cut up */
	u32 chunk_left, header, history, normal;
	u64 position;
	bool flat;

	/* These belong to whoever is committing. */
	_Alignas(LINE) u64 at;		/* end of the output so far */
	struct tally tally;
	u32 block_first, block_pieces, block_token, block_tokens;
	u64 block_bytes;
	u32 sums[NSYMS], epoch_pieces, epochs;

	struct job job[JOBS];
	struct piece piece[PIECES];
	struct slot slots[SLOTS(MAX_AHEAD)];
	struct file files[FILES(MAX_AHEAD)];
};

static void stop(struct pipe *p, enum pl_status status, int error)
{
	if (!p->status) {
		p->status = status;
		p->error = error;
	}
}

/* No repeats and almost random bytes, like photos and archives. */
static bool is_flat(const u8 *in, size_t back, size_t n)
{
	u16 seen[2048] = { 0 };
	u32 count[256] = { 0 }, repeats = 0;
	const size_t test = MIN(n, 4096) & ~7u, from = (n - test) / 2 & ~7u;
	const size_t before = MIN(from + back, 24576) & ~7u;
	const u8 *p = in + from;
	float bits = 0;

	if (n < 8192)
		return false;
	for (size_t i = 0; i < test; i++)
		count[p[i]]++;
	for (int i = 0; i < 256; i++)
		bits -= count[i] ? weight(count[i]) : 0;
	if (bits + weight(test) < 7.4f * test)
		return false;
	for (size_t i = 8; i <= before; i += 8)
		seen[load32(p - i) * 0x9E3779B1u >> 21] = i;
	for (size_t i = 0; i + 8 <= test; i++) {
		size_t d = seen[load32(p + i) * 0x9E3779B1u >> 21];
		repeats += d && load64(p + i) == load64(p - d);
	}
	return repeats < 4;
}

/* How far into a file its header goes: at most 64 KB, up to where every sample looks random. */
static u32 header_size(const u8 *in, size_t n)
{
	size_t at = MIN(n, 65536) & ~1023u;

	while (at) {
		u8 seen[256] = { 0 };
		u32 different = 0;
		at -= 1024;
		for (int i = 0; i < 256; i++) {
			different += !seen[in[at + i]];
			seen[in[at + i]] = 1;
		}
		if (different < 128)
			return (at / PIECE + 1) * PIECE;
	}
	return PIECE;
}

/* Cuts the next unit off the input. Runs without the lock, on one thread at a time. */
static void build(struct pipe *p, struct unit *u)
{
	struct file *f = p->current;

	if (f->indexed % MAPPED == 0) {
		const u64 at = f->indexed, back = MIN(at, WINDOW);
		const size_t want = MIN(back + (f->source.size - at), WINDOW + MAPPED + 16384);
		u8 *to = p->maps + (p->slot - p->slots) * (size_t)SLOT_BYTES;

		if (mmap(to, want, PROT_READ, MAP_PRIVATE | MAP_FIXED | MAP_RESILIENT_MEDIA, f->source.fd, at - back) == MAP_FAILED) {
			u->n = 0;
			return;
		}
		p->slot->map = to + back;
	}
	const u8 *in = p->slot->map + f->indexed % MAPPED;
	const u64 left = f->source.size - f->indexed;
	if (!p->chunk_left) {
		p->chunk_left = MIN(left, CHUNK - f->indexed % CHUNK);
		p->flat = is_flat(in, MIN(f->indexed, WINDOW), p->chunk_left);
		p->header = p->flat && !f->indexed ? header_size(in, left) : 0;
	}
	/* Even photos start with a header that shrinks. */
	u->flat = p->flat && f->indexed >= p->header;
	u32 n = MIN(p->chunk_left, u->flat ? FLAT_PIECE - f->indexed % FLAT_PIECE : p->batch * PIECE);
	if (f->indexed < p->header)
		n = MIN(n, p->header - f->indexed);
	if (u->flat)
		p->history = 0;

	u->in = in;
	u->n = n;
	u->last = n == left;
	u->at = p->position;
	u->back = p->history;
	f->crc = pl_crc32(f->crc, in, n);
	if (!u->flat) {
		add_to_index(&p->index, p->heads4, BITS4, p->heads3, BITS3, p->position, in, n, MIN(left, n + 8));
		/* Always a whole unit, so that none wraps around the end of the index. */
		p->position += p->batch * PIECE;
		p->history = MIN(p->history + n, WINDOW);
		u->number = p->normal;
		p->normal += DIV_ROUND_UP(n, PIECE);
	}
	p->chunk_left -= n;
	f->indexed += n;
}

/* Gets hold of what the next unit needs and builds it. Returns whether it did anything. */
static bool try_build(struct pipe *p)
{
	struct unit *u = &p->unit[p->units % p->ahead];
	struct slot *slot = NULL;
	struct file *file = NULL;

	if (p->building || p->units - p->committed == p->ahead || (p->no_more && !p->current))
		return false;
	if (!p->current)
		for (int i = 0; i < FILES(p->ahead) && !file; i++)
			if (!p->files[i].open)
				file = &p->files[i];
	const bool map = !p->current || p->current->indexed % MAPPED == 0;
	if (map)
		for (int i = 0; i < SLOTS(p->ahead) && !slot; i++)
			if (!p->slots[i].pending)
				slot = &p->slots[i];
	if ((!p->current && !file) || (map && !slot))
		return false;
	p->building = true;
	pthread_mutex_unlock(&p->lock);
	if (file) {
		struct pl_source source = { .fd = -1 };
		int more = p->calls->next(p->ctx, &source);
		if (more > 0) {
			memset(file, 0, sizeof(*file));
			file->source = source;
			file->open = true;
			p->current = file;
			p->history = 0;
		}
		pthread_mutex_lock(&p->lock);
		if (more <= 0) {
			p->no_more = true;
			if (more < 0)
				stop(p, PL_STOPPED, 0);
			p->building = false;
			return true;
		}
		pthread_mutex_unlock(&p->lock);
	}
	if (slot)
		p->slot = slot;
	build(p, u);
	pthread_mutex_lock(&p->lock);
	p->building = false;
	if (!u->n) {
		stop(p, PL_READ, errno);
		return true;
	}
	u->state = READY;
	u->file = p->current;
	u->slot = p->slot;
	u->file->pending++;
	u->slot->pending += u->flat ? 1 : DIV_ROUND_UP(u->n, PIECE);
	p->units++;
	if (u->last)
		p->current = NULL;
	return true;
}

/* A block's place and size are final. Hands it to whichever thread writes it. */
static void place(struct pipe *p, struct file *f)
{
	struct job *j = &p->job[p->jobs % JOBS];

	j->file = f;
	j->at = p->at;
	j->done = false;
	p->at += j->plan.size;
	f->packed = p->at - f->start - f->source.lead;
}

static void end_block(struct pipe *p, struct file *f, bool last)
{
	struct job *j = &p->job[p->jobs % JOBS];

	make_plan(&j->plan, p->tally.n, p->block_bytes, last);
	place(p, f);
	j->bytes = p->block_bytes;
	j->first = p->block_first;
	j->npieces = p->block_pieces;
	j->token = p->block_token;
	j->ntokens = p->block_tokens;
	p->block_first += p->block_pieces;
	p->block_token = (p->block_token + p->block_tokens) % p->ring;
	p->block_pieces = p->block_tokens = p->block_bytes = 0;
	memset(&p->tally, 0, sizeof(p->tally));
	pthread_mutex_lock(&p->lock);
	f->pending++;
	f->closed |= last;
	p->jobs++;
	pthread_mutex_unlock(&p->lock);
}

/* Adds a piece to the block, or starts a new block with it. */
static void commit_piece(struct pipe *p, struct file *f, const struct parsed *r, const u32 *from)
{
	if (p->block_pieces && (p->block_tokens + r->ntokens > MAX_TOKENS || p->block_pieces == PIECES / 4 ||
				!merge(&p->tally, &r->counts, false)))
		end_block(p, f, false);
	if (!p->block_pieces)
		merge(&p->tally, &r->counts, true);
	const u32 fits = MIN(r->ntokens, p->ring - p->token);
	memcpy(p->tokens + p->token, from, fits * 4);
	memcpy(p->tokens, from + fits, (r->ntokens - fits) * 4);
	p->token = (p->token + r->ntokens) % p->ring;
	p->block_tokens += r->ntokens;

	for (int i = 0; i < NSYMS; i++)
		p->sums[i] += r->counts.n[i];
	if (++p->epoch_pieces == p->epoch) {
		/* These prices are for the epoch after the next. */
		set_prices(&p->prices[(p->epochs + 2) % 3], p->sums);
		for (int i = 0; i < NSYMS; i++)
			p->sums[i] /= 2;
		p->epoch_pieces = 0;
		p->epochs++;
	}
}

static void add_piece(struct pipe *p, struct unit *u, const u8 *in, u32 n, u32 ntokens)
{
	p->piece[p->npieces % PIECES] = (struct piece){ in, n, ntokens, u->slot };
	p->npieces++;
	p->block_pieces++;
	p->block_bytes += n;
}

/* Takes the next unit in order. Runs without the lock, one at a time. */
static void commit(struct pipe *p, struct unit *u)
{
	struct file *f = u->file;

	if (!f->placed) {
		f->placed = true;
		f->start = p->at;
		p->at += f->source.lead;
	}
	if (u->flat) {
		if (p->block_pieces)
			end_block(p, f, false);
		add_piece(p, u, u->in, u->n, 0);
		struct job *j = &p->job[p->jobs % JOBS];
		j->plan = u->parsed->plan;
		place(p, f);
		j->bytes = u->n;
		j->first = p->block_first;
		j->npieces = 1;
		j->token = p->block_token;
		j->ntokens = 0;
		p->block_first++;
		p->block_pieces = p->block_bytes = 0;
		pthread_mutex_lock(&p->lock);
		f->pending++;
		f->closed |= u->last;
		p->jobs++;
		pthread_mutex_unlock(&p->lock);
		return;
	}
	const u32 *token = p->scratch + (u - p->unit) * (size_t)(p->batch * TOKENS);
	for (u32 k = 0, at = 0; at < u->n; k++, at += PIECE) {
		commit_piece(p, f, &u->parsed[k], token + k * TOKENS);
		add_piece(p, u, u->in + at, MIN(u->n - at, PIECE), u->parsed[k].ntokens);
	}
	if (u->last)
		end_block(p, f, true);
}

/* Drops one hold on a file. The last one, after all of it is written, reports it. */
static void release(struct pipe *p, struct file *f)
{
	if (--f->pending || !f->closed)
		return;
	pthread_mutex_unlock(&p->lock);
	int bad = p->calls->done(p->ctx, &f->source, f->start, f->packed, f->crc);
	pthread_mutex_lock(&p->lock);
	f->open = false;
	if (bad)
		stop(p, PL_STOPPED, 0);
}

static bool try_commit(struct pipe *p)
{
	struct unit *u = &p->unit[p->committed % p->ahead];

	if (p->committing || p->committed == p->units || u->state != PARSED ||
	    p->jobs + p->batch + 1 - p->retired > JOBS || p->npieces + p->batch - p->pieces_free > PIECES ||
	    p->tokens_used + p->batch * TOKENS > p->ring)
		return false;
	p->committing = true;
	pthread_mutex_unlock(&p->lock);
	commit(p, u);
	pthread_mutex_lock(&p->lock);
	p->committing = false;
	for (u32 k = 0; !u->flat && k * PIECE < u->n; k++)
		p->tokens_used += u->parsed[k].ntokens;
	p->epochs_ready = p->epochs;
	u->state = EMPTY;
	p->committed++;
	release(p, u->file);
	return true;
}

static bool try_write(struct pipe *p, u8 **wide)
{
	u8 buffer[4096];
	struct output o = { .next = buffer, .start = buffer, .end = buffer + sizeof(buffer), .fd = p->fd };
	struct job *j;

	if (p->writing == p->jobs)
		return false;
	j = &p->job[p->writing++ % JOBS];
	pthread_mutex_unlock(&p->lock);
	o.at = j->at;
	if (!j->ntokens && j->bytes > sizeof(buffer) && j->plan.kind != STORED) {
		/* Photos leave the processor little to do, so here many small writes would show. */
		if (!*wide)
			*wide = mmap(NULL, WIDE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
		if (*wide == MAP_FAILED)
			*wide = NULL;
		else {
			o.next = o.start = *wide;
			o.end = *wide + WIDE;
		}
	}
	write_block(&o, &j->plan, &(struct span){
		.pieces = p->piece, .first = j->first, .npieces = j->npieces, .max_pieces = PIECES,
		.tokens = p->tokens, .token = j->token, .max_tokens = p->ring });
	flush(&o);
	int bad = p->calls->progress(p->ctx, j->bytes);
	pthread_mutex_lock(&p->lock);
	if (o.error)
		stop(p, PL_WRITE, o.error);
	else if (bad)
		stop(p, PL_STOPPED, 0);
	for (u32 k = 0; k < j->npieces; k++)
		p->piece[(j->first + k) % PIECES].slot->pending--;
	j->done = true;
	/* Space is given back in the order it was taken. */
	while (p->retired < p->writing && p->job[p->retired % JOBS].done) {
		struct job *old = &p->job[p->retired++ % JOBS];
		old->done = false;
		p->tokens_used -= old->ntokens;
		p->pieces_free += old->npieces;
	}
	release(p, j->file);
	return true;
}

static void parse_unit(struct pipe *p, struct unit *u)
{
	if (u->flat) {
		u32 freqs[NSYMS] = { 0 }, more[256] = { 0 };
		const u8 *in = u->in, *const end = in + u->n;
		for (; end - in >= 2; in += 2) {
			freqs[in[0]]++;
			more[in[1]]++;
		}
		if (in < end)
			freqs[*in]++;
		for (int i = 0; i < 256; i++)
			freqs[i] += more[i];
		make_plan(&u->parsed->plan, freqs, u->n, u->last);
		return;
	}
	u32 *token = p->scratch + (u - p->unit) * (size_t)(p->batch * TOKENS);
	for (u32 k = 0, at = 0; at < u->n; k++, at += PIECE, token += TOKENS) {
		const u32 n = MIN(u->n - at, PIECE), back = MIN(u->back + at, WINDOW), epoch = (u->number + k) / p->epoch;
		struct parsed *r = &u->parsed[k];
		if (epoch < 2) {
			struct prices prices;
			r->ntokens = parse_blind(&p->index, u->at + at, u->in + at, n, back, &prices, token, &r->counts);
		} else {
			r->ntokens = parse(&p->index, u->at + at, u->in + at, n, back, &p->prices[epoch % 3], token, &r->counts);
		}
	}
}

static bool try_parse(struct pipe *p)
{
	struct unit *u;

	if (p->parsing == p->units)
		return false;
	u = &p->unit[p->parsing % p->ahead];
	/* The first two epochs find their own prices. */
	if (!u->flat) {
		const u32 epoch = (u->number + (u->n - 1) / PIECE) / p->epoch;
		if (epoch >= 2 && p->epochs_ready + 1 < epoch)
			return false;
	}
	p->parsing++;
	u->state = BUSY;
	pthread_mutex_unlock(&p->lock);
	parse_unit(p, u);
	pthread_mutex_lock(&p->lock);
	u->state = PARSED;
	return true;
}

static void *pipe_thread(void *arg)
{
	struct pipe *p = arg;
	u8 *wide = NULL;

	pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
	pthread_mutex_lock(&p->lock);
	for (;;) {
		if (p->status || (p->no_more && !p->current && !p->building && p->committed == p->units &&
				  !p->committing && p->retired == p->jobs))
			break;
		if (try_write(p, &wide) || try_commit(p) || (p->units - p->parsing < STOCK && try_build(p)) ||
		    try_parse(p) || try_build(p)) {
			p->events++;
			if (p->sleeping)
				pthread_cond_signal(&p->changed);
			continue;
		}
		/* Work usually turns up within microseconds, and sleeping costs more than that. */
		const u32 seen = p->events;
		pthread_mutex_unlock(&p->lock);
		for (int i = 0; i < SPIN && p->events == seen; i++)
			__asm__ volatile("yield");
		pthread_mutex_lock(&p->lock);
		if (p->events == seen) {
			p->sleeping++;
			pthread_cond_wait(&p->changed, &p->lock);
			p->sleeping--;
		}
	}
	p->events++;
	pthread_cond_broadcast(&p->changed);
	pthread_mutex_unlock(&p->lock);
	if (wide)
		munmap(wide, WIDE);
	return NULL;
}

enum pl_status pl_deflate_files(const struct pl_callbacks *calls, void *ctx, int fd, uint64_t *at, int threads, int batch, int *error)
{
	const u32 ahead = MIN(MAX(threads, 1) + 2, MAX_AHEAD), room = ahead * batch;
	const u32 ring = MAX_TOKENS + batch * TOKENS + room * TOKENS / 2;
	const size_t own = sizeof(struct pipe), units = (ahead * sizeof(struct unit) + room * sizeof(struct parsed) + 63) & ~63ul;
	const size_t four = (WINDOW + room * PIECE) * 2, three = room * PIECE * 2;
	const size_t bytes = own + units + four + three + (2u << BITS4) + (2u << BITS3) + (room * TOKENS + ring) * 4;
	const size_t maps = (size_t)SLOTS(ahead) * SLOT_BYTES;
	pthread_t thread[64];
	pthread_attr_t attr;
	int started = 0;
	u8 *memory = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	/* Lined up with what one page table covers, so the maps share it. */
	const size_t table = 32u << 20;
	u8 *space = mmap(NULL, maps + table, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);

	if (memory == MAP_FAILED || space == MAP_FAILED)
		return PL_NOMEM;
	u8 *next = memory;
	#define TAKE(n) (next += (n), (void *)(next - (n)))
	struct pipe *p = TAKE(own);
	p->ahead = ahead;
	p->batch = batch;
	p->epoch = EPOCH * batch;
	p->ring = ring;
	p->unit = TAKE(units);
	for (u32 i = 0; i < ahead; i++)
		p->unit[i].parsed = (struct parsed *)(p->unit + ahead) + i * batch;
	p->index = (struct index){ .nfour = WINDOW + room * PIECE, .nthree = room * PIECE };
	p->index.four = TAKE(four);
	p->index.three = TAKE(three);
	p->heads4 = TAKE(2u << BITS4);
	p->heads3 = TAKE(2u << BITS3);
	p->scratch = TAKE(room * TOKENS * 4);
	p->tokens = TAKE(ring * 4);
	p->maps = (u8 *)(((uintptr_t)space + table - 1) & ~(table - 1));
	p->calls = calls;
	p->ctx = ctx;
	p->fd = fd;
	p->at = *at;
	pthread_mutex_init(&p->lock, NULL);
	pthread_cond_init(&p->changed, NULL);
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 128 << 10);
	while (started < MIN(threads, 64) - 1 && !pthread_create(&thread[started], &attr, pipe_thread, p))
		started++;
	pipe_thread(p);
	for (int i = 0; i < started; i++)
		pthread_join(thread[i], NULL);
	pthread_attr_destroy(&attr);
	pthread_mutex_destroy(&p->lock);
	pthread_cond_destroy(&p->changed);

	enum pl_status status = p->status;
	*error = p->error;
	*at = p->at;
	for (int i = 0; i < FILES(p->ahead); i++)
		if (p->files[i].open)
			calls->drop(ctx, &p->files[i].source);
	munmap(space, maps + table);
	munmap(memory, bytes);
	return status;
}

/* ---- One small file -------------------------------------------------------- */

struct pl_small {
	u16 four[PL_SMALL], three[PL_SMALL], heads4[1 << 13], heads3[1 << 13];
	u32 token[PL_SMALL / 3 + 16];
};

struct pl_small *pl_small_new(void)
{
	void *p = mmap(NULL, sizeof(struct pl_small), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
	return p == MAP_FAILED ? NULL : p;
}

void pl_small_free(struct pl_small *s) { if (s) munmap(s, sizeof(*s)); }

size_t pl_deflate_small(struct pl_small *s, const uint8_t *in, size_t n, uint8_t *out, size_t cap)
{
	const unsigned bits = n <= 8192 ? 11 : 13;
	const struct index x = { s->four, s->three, PL_SMALL, PL_SMALL };
	struct output o = { .next = out, .start = out, .end = out + cap, .fd = -1 };
	struct piece pieces[PL_SMALL / PIECE];
	struct span span = { .pieces = pieces, .tokens = s->token, .max_pieces = PL_SMALL / PIECE, .max_tokens = PL_SMALL };
	struct tally tally = { { 0 } };
	struct prices prices;
	struct counts counts;
	struct plan plan;
	u32 sums[NSYMS] = { 0 }, ntokens = 0;
	u64 bytes = 0;

	if (!n || n > PL_SMALL || cap < 16)
		return 0;
	memset(s->heads4, 0, 2u << bits);
	memset(s->heads3, 0, 2u << bits);
	add_to_index(&x, s->heads4, bits, s->heads3, bits, 0, in, n, n);
	for (u32 at = 0, k = 0; at < n; k++) {
		const u32 size = MIN(n - at, PIECE);
		u32 made = k ? parse(&x, at, in + at, size, at, &prices, s->token + ntokens, &counts)
			     : parse_blind(&x, at, in, size, 0, &prices, s->token, &counts);
		if (k && !merge(&tally, &counts, false)) {
			make_plan(&plan, tally.n, bytes, false);
			write_block(&o, &plan, &span);
			span.token = ntokens;
			span.first = k;
			span.npieces = bytes = 0;
			memset(&tally, 0, sizeof(tally));
		}
		if (!span.npieces)
			merge(&tally, &counts, true);
		pieces[k] = (struct piece){ in + at, size, made };
		span.npieces++;
		bytes += size;
		ntokens += made;
		at += size;
		for (int i = 0; i < NSYMS; i++)
			sums[i] += counts.n[i];
		set_prices(&prices, sums);
	}
	make_plan(&plan, tally.n, bytes, true);
	write_block(&o, &plan, &span);
	return o.error ? 0 : o.next - o.start;
}

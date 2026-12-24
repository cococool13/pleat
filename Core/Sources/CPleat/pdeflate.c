/*
 * DEFLATE on many threads in one to three megabytes.
 *
 * Finding matches normally takes a private set of tables on every thread. Here all
 * threads share one index: for each position, how far back the same 4 bytes (and the
 * same 3 bytes) last occurred. Building it takes 0.5 ns per byte, so threads take turns,
 * and the slow part, choosing between the matches, runs everywhere at once:
 *   1. The input is mapped 1 MB at a time and cut into pieces of 4 KB.
 *   2. Each piece is parsed on its own thread for the cheapest path through its
 *      matches, priced with statistics from a fixed distance back in the file.
 *      With thousands of files, `parse_fast` takes a shortcut.
 *   3. In order, pieces are merged into blocks for as long as that saves space. A
 *      finished block's exact size gives the next one its place in the file, to the
 *      bit: a block's last bits are always those of the code that ends it, so the
 *      next one can write the byte they share.
 *   4. Blocks are encoded in parallel, straight to their place.
 * There are no locks. Each step is a turn that any idle thread can take.
 * Nothing depends on timing, so the same input always gives the same output.
 */
#include <arm_neon.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>
#include "common.h"
#include "libdeflate/huffman.h"

#define WINDOW		32768u
#define PIECE		4096u
#define CHUNK		(256u << 10)
#define FLAT_PIECE	(64u << 10)	/* when there are no matches to find */
#define NODES		256		/* positions weighed against each other at once */
#define MAX_MATCH	258
#define PRICE		32		/* price of one bit */
#define END_OF_BLOCK	256
#define NLITLEN		286
#define NOFFSET		30
#define NSYMS		(NLITLEN + NOFFSET)

#define DEPTH		48		/* earlier places to look at */
#define NICE		64		/* a match this long is taken at once */
#define MAX_AHEAD	44		/* pieces between the newest and the last in order */
#define EPOCH		40		/* units that share one set of prices */
#define MAX_TOKENS	14336		/* in a block */
#define TOKENS		(PIECE / 3 + 2)	/* in a piece */
#define FEW		768		/* enough for most pieces */

/* A run of literals, then a match: run << 23 | (length - 3) << 15 | (offset - 1).
 * The literals themselves stay in the input. LONG_RUN means that many and no match. */
#define LONG_RUN	511u

struct index {
	u16 *four, *three;		/* distance back to the same bytes, 0 for none */
	u32 nfour, nthree;		/* both are rings */
};

struct prices {
	u16 length[MAX_MATCH + 9];
	u16 literal[256];
	u16 offset[32];
};

struct counts { u16 n[NSYMS]; };

/* ---- Index ----------------------------------------------------------------- */

/* Positions count up across files, and tables hold their low 16 bits. An entry from long
 * ago can look recent. That is harmless: matches are always compared byte by byte. */
static void add_threes(const struct index *x, u16 *heads, unsigned bits, u64 at, const u8 *in, size_t n, size_t readable)
{
	u16 *three = x->three + at % x->nthree;
	size_t i = 0;

	for (; i < n && i + 4 <= readable; i++) {
		const u32 h = (load32(in + i) << 8) * 0x9E3779B1u >> (32 - bits);
		three[i] = (u16)(at + i - heads[h]);
		heads[h] = (u16)(at + i);
	}
	for (; i < n; i++)
		three[i] = 0;
}

static void add_to_index(const struct index *x, u16 *heads4, unsigned bits4,
			 u64 at, const u8 *in, size_t n, size_t readable)
{
	u16 *four = x->four + at % x->nfour;
	size_t i = 0;

	for (; i < n && i + 4 <= readable; i++) {
		u32 v = load32(in + i), a = v * 0x9E3779B1u >> (32 - bits4);
		four[i] = (u16)(at + i - heads4[a]);
		heads4[a] = (u16)(at + i);
	}
	for (; i < n; i++)
		four[i] = 0;
}

/* ---- Prices ---------------------------------------------------------------- */

static noinline void set_prices(struct prices *p, const u32 *n, const u16 *few)
{
	/* From one or the other. */
	#define N(i) (few ? few[i] : n[i])
	float all = 20, offsets = 3, bits;

	for (int i = 0; i < NLITLEN; i++)
		all += N(i);
	for (int i = 0; i < NOFFSET; i++)
		offsets += N(NLITLEN + i);
	all = log2f(all);
	offsets = log2f(offsets);
	for (int i = 0; i < 256; i++) {
		bits = all - log2f(N(i) + 0.07f);
		p->literal[i] = MIN(MAX(bits, 1), 14) * PRICE;
	}
	for (int slot = 0, l = 3; slot < 29; slot++) {
		bits = all - log2f(N(257 + slot) + 0.07f);
		bits = MIN(MAX(bits, 1), 14) + deflate_extra_length_bits[slot];
		for (; l <= MAX_MATCH && deflate_length_slot[l] == slot; l++)
			p->length[l] = bits * PRICE;
	}
	for (int i = 0; i < NOFFSET; i++) {
		bits = offsets - log2f(N(NLITLEN + i) + 0.1f);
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

#define LOOK		48		/* positions looked up at once */
#define NEAR		4096		/* how far back matches of 3 are looked for */
#define NEAR_BITS	11
#define ENOUGH		16
#define SIDE		4		/* walks next to each other, so none waits for memory alone */
#define KNOWN		16		/* lengths compared at once */

/* For each position, the longest match (up to KNOWN) and the nearest offset for each length
 * from 1 on, 0 if there is none. */
struct found { u16 offset[LOOK][16]; u8 longest[LOOK]; };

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

#define HERE		4096		/* more than any step costs */
#define NEVER		45000		/* and far more than KNOWN steps */
#define FAR_OFF		(1 << 30)

static forceinline u8 offset_slot(u32 offset)
{
	const u32 v = offset - 1, e = 31 - __builtin_clz(v | 2);
	return v < 2 ? v : 2 * e + (v >> (e - 1) & 1);
}

static forceinline uint16x8_t offset_prices(const struct prices *price, uint16x8_t offsets)
{
	const uint16x8_t w = vsubq_u16(offsets, vdupq_n_u16(1));
	const int16x8_t e = vsubq_s16(vdupq_n_s16(15), vreinterpretq_s16_u16(vclzq_u16(vorrq_u16(w, vdupq_n_u16(2)))));
	const uint16x8_t odd = vandq_u16(vshlq_u16(w, vsubq_s16(vdupq_n_s16(1), e)), vdupq_n_u16(1));
	const uint16x8_t slot = vbslq_u16(vcltq_u16(w, vdupq_n_u16(2)), w, vaddq_u16(vreinterpretq_u16_s16(vaddq_s16(e, e)), odd));
	const uint8x16_t bytes = vreinterpretq_u8_u16(vmlaq_n_u16(vdupq_n_u16(0x0100), slot, 0x0202));

	return vreinterpretq_u16_u8(vqtbl4q_u8(vld1q_u8_x4((const u8 *)price->offset), bytes));
}

static forceinline u32 hash3(const u8 *p) { return (load32(p) << 8) * 0x9E3779B1u >> (32 - NEAR_BITS); }

/* Whatever eight places in a row at `at` have in common with `text`, up to 16 bytes each. */
static noinline uint8x8_t compare16(const u8 *base, const u16 *at, uint8x16_t text)
{
	u64 sizes = 0;

	#pragma clang loop unroll(full)
	for (int k = 0; k < 8; k++) {
		const uint8x16_t same = vceqq_u8(text, vld1q_u8(base + at[k]));
		const u64 bits = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(same), 4)), 0);
		sizes |= (u64)((__builtin_ctzll(~bits | 1ull << 63) + 1) >> 2) << 8 * k;
	}
	return vcreate_u8(sizes);
}

/* Notes the nearest offset for each length that one of the eight places reaches first. */
static forceinline unsigned note(struct found *f, unsigned pos, const u8 *base, const u16 *places, uint8x8_t sizes, const u8 *p)
{
	static const uint8x16_t lanes = { 255, 255, 4, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
	const unsigned before = f->longest[pos];
	const uint16x8_t at = vld1q_u16(places), offsets = vsubq_u16(vdupq_n_u16(p - base), at);
	/* An offset of zero means there are no more. */
	uint8x8_t most = vand_u8(sizes, vmovn_u16(vtstq_u16(offsets, offsets)));

	#define SPREAD(n) most = vmax_u8(most, vreinterpret_u8_u64(vshl_n_u64(vreinterpret_u64_u8(most), n)))
	SPREAD(8);
	SPREAD(16);
	SPREAD(32);
	const unsigned top = vget_lane_u8(most, 7);
	/* For each length, how many to skip until one reaches it. */
	uint8x16_t skip = vcgtq_u8(lanes, vdupq_lane_u8(most, 0));
	#define SKIP(k) skip = vaddq_u8(skip, vcgtq_u8(lanes, vdupq_lane_u8(most, k)))
	SKIP(1); SKIP(2); SKIP(3); SKIP(4); SKIP(5); SKIP(6); SKIP(7);
	/* Twice minus that, and one more: where the two bytes of the offset are. */
	const uint8x16_t low = vreinterpretq_u8_s8(vnegq_s8(vreinterpretq_s8_u8(vaddq_u8(skip, skip))));
	const uint8x16_t high = vaddq_u8(low, vdupq_n_u8(1));
	/* Length 3 goes with length 4 unless it was found before. */
	const uint8x16_t have = vdupq_n_u8(before);
	const uint8x16_t new = vcgtq_u8(lanes, vsetq_lane_u8(before ? 255 : 0, have, 2));
	const uint8x16_t better = vandq_u8(new, vcleq_u8(lanes, vdupq_n_u8(top)));
	const uint8x16_t o8 = vreinterpretq_u8_u16(offsets);
	u16 *out = f->offset[pos];
	vst1q_u16(out, vbslq_u16(vreinterpretq_u16_u8(vzip1q_u8(better, better)),
				 vreinterpretq_u16_u8(vqtbl1q_u8(o8, vzip1q_u8(low, high))), vld1q_u16(out)));
	if (top > 8)
		vst1q_u16(out + 8, vbslq_u16(vreinterpretq_u16_u8(vzip2q_u8(better, better)),
					     vreinterpretq_u16_u8(vqtbl1q_u8(o8, vzip2q_u8(low, high))), vld1q_u16(out + 8)));
	const unsigned longest = top > 3 ? MAX(before, top) : before;
	f->longest[pos] = longest;
	return longest;
}

/* Fills `f` for `n` positions from `in`, all with KNOWN readable bytes. Looks at 8 earlier
 * places for each, and then at 8 more for those that have more. A processor is quick at this
 * only while it can tell what comes next, so several positions are walked side by side, and
 * those that need something else are listed for a loop of their own. */
static forceinline void look_with(const u16 *four, const u16 *three, u16 *last, u32 now, const u8 *in, unsigned n, u32 back,
				  struct found *f, const u16 *first, const u32 ring)
{
	const u8 *const base = in - WINDOW;
	const u16 *const links = four - WINDOW;
	u16 at[LOOK + SIDE], place[LOOK + SIDE], places[LOOK + SIDE][8];
	u64 sizes[LOOK + SIDE];
	u8 list[LOOK + 1], more[LOOK + SIDE];
	unsigned waiting = n, listed = 0, still = 0;

	/* To the place before, unless that is too far back. */
	#define STEP(s) do { \
		const u16 *l_ = links + to[s]; \
		if (ring) \
			l_ = l_ < first ? l_ + ring : l_; \
		const s32 next_ = (s32)to[s] - *l_; \
		was[s] = to[s]; \
		to[s] = next_ >= least[s] ? next_ : to[s]; \
		out[s][k] = to[s]; \
	} while (0)
	#define EACH _Pragma("clang loop unroll(full)") for (int s = 0; s < SIDE; s++)

	for (unsigned i = 0; i < n; i++) {
		u32 d;
		if (three) {
			d = three[i];
		} else {
			u16 *const same = last + hash3(in + i);
			d = (u16)(now + i - *same);
			*same = now + i;
		}
		const u32 near = d - 1 < MIN(back + i, three ? WINDOW : NEAR) ? d : 0;
		const bool ok = near && (load32(in + i - near) ^ load32(in + i)) << 8 == 0;
		vst1q_u16(f->offset[i], vsetq_lane_u16(ok ? d : 0, vdupq_n_u16(0), 2));
		vst1q_u16(f->offset[i] + 8, vdupq_n_u16(0));
		f->longest[i] = ok ? 3 : 0;
	}
	for (unsigned i = 0; i < n; i += SIDE) {
		u16 (*const out)[8] = places + i;
		u64 same[SIDE] = { 0 }, text[SIDE];
		u32 to[SIDE], was[SIDE];
		s32 least[SIDE];
		EACH {
			const u32 pos = MIN(i + s, n - 1);
			to[s] = WINDOW + pos;
			least[s] = to[s] - MIN(back + pos, WINDOW);
			text[s] = load64(in + pos);
		}
		#pragma clang loop unroll(full)
		for (int k = 0; k < 8; k++)
			EACH {
				STEP(s);
				/* The number of bits that are the same, 64 at most. */
				const u64 x = load64(base + to[s]) ^ text[s];
				same[s] |= (u64)(x ? __builtin_ctzll(x) : 64) << 8 * k;
			}
		EACH {
			sizes[i + s] = same[s];
			place[i + s] = to[s];
			more[i + s] = to[s] != was[s];
		}
	}
	for (unsigned i = 0; i < n; i++) {
		const uint8x8_t none = vmovn_u16(vceqq_u16(vld1q_u16(places[i]), vdupq_n_u16(WINDOW + i)));
		const uint8x8_t bytes = vbic_u8(vshr_n_u8(vcreate_u8(sizes[i]), 3), none);
		sizes[i] = vget_lane_u64(vreinterpret_u64_u8(bytes), 0);
		list[listed] = i;
		listed += vmaxv_u8(bytes) == 8;
	}
	for (unsigned i = 0; i < listed; i++)
		sizes[list[i]] = vget_lane_u64(vreinterpret_u64_u8(compare16(base, places[list[i]], vld1q_u8(in + list[i]))), 0);
	for (unsigned i = 0; i < n; i++) {
		const unsigned longest = note(f, i, base, places[i], vcreate_u8(sizes[i]), in + i);
		at[still] = i;
		place[still] = place[i];
		still += more[i] & (longest < ENOUGH);
	}
	waiting = still;

	for (int tries = DEPTH - 8; waiting && tries > 0; tries -= 8) {
		EACH {
			at[waiting + s] = at[waiting - 1];
			place[waiting + s] = place[waiting - 1];
		}
		listed = still = 0;
		for (unsigned i = 0; i < waiting; i += SIDE) {
			u16 (*const out)[8] = places + i;
			u32 to[SIDE], was[SIDE], tail[SIDE], hits[SIDE] = { 0 };
			s32 least[SIDE];
			const u8 *end[SIDE];
			EACH {
				/* Only what is longer than the longest so far matters. */
				const u32 pos = at[i + s], longer = MAX(f->longest[pos], 3) - 3;
				to[s] = place[i + s];
				least[s] = WINDOW + pos - MIN(back + pos, WINDOW);
				end[s] = base + longer;
				tail[s] = load32(in + pos + longer);
			}
			#pragma clang loop unroll(full)
			for (int k = 0; k < 8; k++)
				EACH {
					STEP(s);
					hits[s] += load32(end[s] + to[s]) == tail[s];
				}
			EACH {
				place[i + s] = to[s];
				more[i + s] = to[s] != was[s];
				list[listed] = i + s;
				listed += (hits[s] != 0) & (i + s < waiting);
			}
		}
		for (unsigned i = 0; i < listed; i++) {
			const unsigned k = list[i], pos = at[k];
			note(f, pos, base, places[k], compare16(base, places[k], vld1q_u8(in + pos)), in + pos);
		}
		for (unsigned i = 0; i < waiting; i++) {
			at[still] = at[i];
			place[still] = place[i];
			still += more[i] & (f->longest[at[i]] < ENOUGH);
		}
		waiting = still;
	}
}

static noinline void look(const u16 *four, const u16 *three, u16 *last, u32 now, const u8 *in, unsigned n, u32 back, struct found *f)
{
	look_with(four, three, last, now, in, n, back, f, NULL, 0);
}

static noinline void look_wrapped(const u16 *four, const u16 *three, u16 *last, u32 now, const u8 *in, unsigned n, u32 back, struct found *f,
				  const u16 *first, u32 ring)
{
	look_with(four, three, last, now, in, n, back, f, first, ring);
}

/* One by one, for the last few positions, where there is less to compare. */
static noinline unsigned look_at_end(const struct index *x, const u16 *link, u32 d, const u8 *p, unsigned max, u32 reach, u16 *near)
{
	unsigned longest = 0;
	u32 far = 0;

	if (d - 1 < reach && !memcmp(p - d, p, 3))
		near[(longest = 3) - 1] = d;
	for (int tries = DEPTH; tries; tries--) {
		d = *link;
		far += d;
		if (d == 0 || far > reach)
			break;
		link -= d;
		if (link < x->four)
			link += x->nfour;
		const unsigned l = extend(p, p - far, 0, max);
		if (l > 3 && l > longest) {
			for (unsigned k = MAX(longest, 2); k < MIN(l, KNOWN); k++)
				near[k] = far;
			longest = l;
		}
	}
	return longest;
}

/* What a position is reached by from further away than KNOWN. */
struct distant { s32 cost[2 * NICE]; u16 from[2 * NICE]; u8 size[2 * NICE]; };
#define SPOT(i)		((i) % (2 * NICE))

/* Matches longer than KNOWN, from the first that long. Returns one of at least NICE at once. */
static noinline struct match look_further(const struct index *x, const u16 *link, const u8 *p, unsigned max, u32 reach, u32 far,
					  const struct prices *price, struct distant *w, s32 here, unsigned i, unsigned *end)
{
	unsigned best = KNOWN;

	link -= far;
	if (link < x->four)
		link += x->nfour;
	for (int tries = 2 * DEPTH; tries; tries--) {
		const u8 *q = p - far;
		if (load32(q + best - 3) == load32(p + best - 3) && load64(q) == load64(p)) {
			const unsigned l = extend(p, q, 8, max);
			if (l > best) {
				if (l >= NICE)
					return (struct match){ l, far };
				while (*end < i + l)
					++*end, w->cost[SPOT(*end)] = FAR_OFF;
				const s32 to = here + price->offset[offset_slot(far)];
				for (unsigned k = best + 1; k <= l; k++)
					if (to + price->length[k] < w->cost[SPOT(i + k)]) {
						w->cost[SPOT(i + k)] = to + price->length[k];
						w->from[SPOT(i + k)] = far;
						w->size[SPOT(i + k)] = k;
					}
				best = l;
				if (l == max)
					break;
			}
		}
		const u32 d = *link;
		far += d;
		if (d == 0 || far > reach)
			break;
		link -= d;
		if (link < x->four)
			link += x->nfour;
	}
	return (struct match){ 0, 0 };
}

/* Finds the cheapest way to spell in[0..n) and returns its tokens. `back` bytes before
 * `in` may be referred to, `at` is the position of `in` in the index. `threes` tells whether
 * that has matches of 3. Without, only near ones are found. Tokens after the first FEW go to `more`. */
static noinline unsigned parse(const struct index *x, bool threes, u64 at, const u8 *in, u32 n, u32 back,
			       const struct prices *price, u32 *token, u32 *more, struct counts *count)
{
	u16 from[NODES + NICE + 1];
	u8 size[NODES + NICE + 1];
	struct distant distant;
	struct found f;
	u32 base = 0, run = 0, looked = 0, from_look = 0;
	unsigned ntokens = 0;
	#define PUT_TOKEN(v) (*(ntokens < FEW ? token + ntokens : more + ntokens - FEW) = (v), ntokens++)
	const u16 *const four = x->four + at % x->nfour, *const three = threes ? x->three + at % x->nthree : NULL;
	const uint16x8_t steps0 = { 1, 2, 3, 4, 5, 6, 7, 8 }, steps1 = { 9, 10, 11, 12, 13, 14, 15, 16 };
	const uint16x8_t here = vdupq_n_u16(HERE), never = vdupq_n_u16(NEVER);
	const uint16x8_t length0 = vaddq_u16(vld1q_u16(price->length + 1), here), length1 = vaddq_u16(vld1q_u16(price->length + 9), here);

	/* Where the last NEAR bytes had which 3. */
	u16 last[1 << NEAR_BITS];
	memset(last, 0, sizeof(last));
	for (u32 i = NEAR - MIN(back, NEAR); !three && i < NEAR; i++)
		last[hash3(in + i - NEAR)] = i;

	memset(count, 0, sizeof(*count));
	while (base < n) {
		struct match taken = { 0, 0 };
		unsigned i, end = 0, far_end = KNOWN;
		s32 spent = 0;
		u32 same = 0;
		/* The next KNOWN positions: what it costs to get there, at best, and how. HERE stands for
		 * the cost of the current position. A later one can cost less. */
		uint16x8_t cost0 = never, cost1 = never, from0 = never, from1 = never, size0 = never, size1 = never;

		for (i = 0; i < NODES && base + i < n; i++) {
			const u32 pos = base + i;
			const u8 *const p = in + pos;
			const unsigned max = MIN(n - pos, MAX_MATCH);
			u16 near[16];
			const u16 *offset = near;
			unsigned longest = 0;

			if (i >= NODES / 2 && i == end)
				break;		/* No match reaches past this point. */
			if (likely(max >= KNOWN)) {
				if (pos >= looked) {
					from_look = pos;
					looked = MIN(pos + LOOK, n - KNOWN + 1);
					if (at % x->nfour + pos < MIN(back + pos, WINDOW))
						look_wrapped(four + pos, three ? three + pos : NULL, last, NEAR + pos, in + pos, looked - pos, back + pos, &f, x->four, x->nfour);
					else
						look(four + pos, three ? three + pos : NULL, last, NEAR + pos, in + pos, looked - pos, back + pos, &f);
				}
				longest = f.longest[pos - from_look];
				offset = f.offset[pos - from_look];
				/* The end of a match that started before this has nothing new. */
				if (unlikely(longest == KNOWN && max > KNOWN) && offset[KNOWN - 1] != same) {
					same = offset[KNOWN - 1];
					taken = look_further(x, four + pos, p, max, MIN(back + pos, WINDOW), offset[KNOWN - 1],
							     price, &distant, spent, i, &far_end);
					if (taken.length)
						break;
					end = MAX(end, far_end);
				} else if (longest != KNOWN) {
					same = 0;
				}
			} else {
				memset(near, 0, sizeof(near));
				if (max >= 4)
					longest = look_at_end(x, four + pos, three ? three[pos] : 0, p, max, MIN(back + pos, WINDOW), near);
			}
			end = MAX(end, i + MAX(longest, 1));

			const uint16x8_t offset0 = vld1q_u16(offset), offset1 = vld1q_u16(offset + 8);
			uint16x8_t new0 = vaddq_u16(length0, offset_prices(price, offset0)), new1 = vaddq_u16(length1, offset_prices(price, offset1));
			new0 = vbslq_u16(vceqzq_u16(offset0), never, new0);
			new1 = vbslq_u16(vceqzq_u16(offset1), never, new1);
			new0 = vsetq_lane_u16(price->literal[*p] + HERE, new0, 0);
			const uint16x8_t better0 = vcltq_u16(new0, cost0), better1 = vcltq_u16(new1, cost1);
			cost0 = vminq_u16(cost0, new0);
			cost1 = vminq_u16(cost1, new1);
			from0 = vbslq_u16(better0, offset0, from0);
			from1 = vbslq_u16(better1, offset1, from1);
			size0 = vbslq_u16(better0, steps0, size0);
			size1 = vbslq_u16(better1, steps1, size1);
			/* Go to the next position. */
			const uint16x8_t step = vdupq_laneq_u16(cost0, 0);
			spent += vgetq_lane_u16(cost0, 0) - HERE;
			vst1q_lane_u16(&from[i + 1], from0, 0);
			vst1q_lane_u8(&size[i + 1], vreinterpretq_u8_u16(size0), 0);
			uint16x8_t next = never;
			if (unlikely(far_end > i + KNOWN)) {
				/* Someone jumped to the position that comes into view. */
				const unsigned k = SPOT(i + 1 + KNOWN);
				if (distant.cost[k] != FAR_OFF) {
					next = vdupq_n_u16(distant.cost[k] - spent + vgetq_lane_u16(cost0, 0));
					from1 = vextq_u16(from1, from1, 0);
					from0 = vextq_u16(from0, from1, 1);
					from1 = vextq_u16(from1, vdupq_n_u16(distant.from[k]), 1);
					size0 = vextq_u16(size0, size1, 1);
					size1 = vextq_u16(size1, vdupq_n_u16(distant.size[k]), 1);
					cost0 = vsubq_u16(vaddq_u16(vextq_u16(cost0, cost1, 1), here), step);
					cost1 = vsubq_u16(vaddq_u16(vextq_u16(cost1, next, 1), here), step);
					continue;
				}
			} else {
				far_end = i + 1 + KNOWN;
			}
			cost0 = vsubq_u16(vaddq_u16(vextq_u16(cost0, cost1, 1), here), step);
			cost1 = vsubq_u16(vaddq_u16(vextq_u16(cost1, never, 1), here), step);
			from0 = vextq_u16(from0, from1, 1);
			from1 = vextq_u16(from1, from1, 1);
			size0 = vextq_u16(size0, size1, 1);
			size1 = vextq_u16(size1, size1, 1);
		}
		/* Turn the path around, then walk it. */
		for (unsigned j = i, step = size[i], offset = from[i]; j; ) {
			const unsigned to = j - step, step2 = size[to], offset2 = from[to];
			size[to] = step;
			from[to] = offset;
			j = to;
			step = step2;
			offset = offset2;
		}
		for (unsigned j = 0; ; ) {
			struct match s = taken;
			if (j < i) {
				s = (struct match){ size[j], from[j] };
				if (s.length == 1) {
					count->n[in[base + j++]]++;
					if (unlikely(++run == LONG_RUN)) {
						PUT_TOKEN(LONG_RUN << 23);
						run = 0;
					}
					continue;
				}
			}
			if (s.length) {
				count->n[257 + deflate_length_slot[s.length]]++;
				count->n[NLITLEN + offset_slot(s.offset)]++;
				PUT_TOKEN(run << 23 | (u32)(s.length - 3) << 15 | (s.offset - 1));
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

#define FAST_DEPTH	100
#define FAST_NICE	128

/* The longest match at `p` that is longer than `best`, or the nearest of those. `link` is where
 * the index holds `p`. Going from match to match is all this waits for, and adding up indexes
 * takes a processor less time than moving a pointer. */
static forceinline unsigned longest_match(const struct index *x, const u32 link, const u8 *p, unsigned max, u32 reach,
					  unsigned best, u32 *offset, const bool wraps)
{
	/* Seen from the start of the index. Before it, the ring goes on at its end. */
	const u8 *const base = p - link;
	const s64 least = (s64)link - reach;
	const u16 *const four = x->four, *const wrapped = four + x->nfour;
	const u32 head = load32(p);
	u32 tail = load32(p + best - 3);
	s64 at = link;

	if (best >= max)
		return best;
	for (int tries = FAST_DEPTH; tries; tries--) {
		const u32 d = wraps && at < 0 ? wrapped[at] : four[at];
		at -= d;
		if (!d || at < least)
			break;
		const u8 *q = base + at;
		if (load32(q + best - 3) != tail || load32(q) != head)
			continue;
		const unsigned l = extend(p, q, 4, max);
		if (l > best) {
			best = l;
			*offset = link - at;
			if (l >= FAST_NICE || l == max)
				break;
			tail = load32(p + best - 3);
		}
	}
	return best;
}

/* The same as `parse`, in half the time, for a bit less: takes the longest match unless the
 * next two positions have one that is clearly better. Its rules are libdeflate's. */
static forceinline unsigned parse_fast_with(const struct index *x, bool threes, u64 at, const u8 *in, u32 n, u32 back,
					    u32 *token, u32 *more, struct counts *count, const bool wraps)
{
	const u16 *const three = threes ? x->three + at % x->nthree : NULL;
	const u32 first = at % x->nfour;
	u32 pos = 0, run = 0;
	unsigned ntokens = 0;

	memset(count, 0, sizeof(*count));
	while (pos < n) {
		u32 offset = 0, offset2 = 0;
		unsigned length = 3, left = n - pos;
		if (left >= 4) {
			length = longest_match(x, first + pos, in + pos, MIN(left, MAX_MATCH), MIN(back + pos, WINDOW), 3, &offset, wraps);
			if (length == 3) {
				const u32 d = three ? three[pos] : 0;
				if (d - 1 < MIN(back + pos, 1024) && !((load32(in + pos - d) ^ load32(in + pos)) << 8))
					offset = d;
			}
		}
		while (offset) {
			/* Is there something better one or two bytes on? */
			unsigned skip = 0;
			for (unsigned k = 1; k <= 2 && length < FAST_NICE && left > k + 4; k++) {
				const u8 *p = in + pos + k;
				const unsigned l = longest_match(x, first + pos + k, p, MIN(left - k, MAX_MATCH), MIN(back + pos + k, WINDOW),
								 MAX(length - 1, 3), &offset2, wraps);
				if (offset2 && l >= length &&
				    4 * (int)(l - length) + (__builtin_clz(offset2) - __builtin_clz(offset)) > (k == 1 ? 1 : 5)) {
					length = l;
					offset = offset2;
					skip = k;
					break;
				}
				offset2 = 0;
			}
			if (!skip)
				break;
			offset2 = 0;
			left -= skip;
			for (; skip; skip--) {
				count->n[in[pos++]]++;
				if (unlikely(++run == LONG_RUN)) {
					PUT_TOKEN(LONG_RUN << 23);
					run = 0;
				}
			}
		}
		if (offset) {
			count->n[257 + deflate_length_slot[length]]++;
			count->n[NLITLEN + offset_slot(offset)]++;
			PUT_TOKEN(run << 23 | (u32)(length - 3) << 15 | (offset - 1));
			run = 0;
			pos += length;
		} else {
			count->n[in[pos++]]++;
			if (unlikely(++run == LONG_RUN)) {
				PUT_TOKEN(LONG_RUN << 23);
				run = 0;
			}
		}
	}
	return ntokens;
}

static noinline unsigned parse_fast(const struct index *x, bool threes, u64 at, const u8 *in, u32 n, u32 back,
				    u32 *token, u32 *more, struct counts *count)
{
	return parse_fast_with(x, threes, at, in, n, back, token, more, count, false);
}

static noinline unsigned parse_fast_wrapped(const struct index *x, bool threes, u64 at, const u8 *in, u32 n, u32 back,
					    u32 *token, u32 *more, struct counts *count)
{
	return parse_fast_with(x, threes, at, in, n, back, token, more, count, true);
}

/* Without statistics to go by, parse twice and price the second try with the first. */
static noinline unsigned parse_blind(const struct index *x, bool threes, u64 at, const u8 *in, u32 n, u32 back,
				     u32 *token, u32 *more, struct counts *count)
{
	struct prices prices;

	default_prices(&prices);
	parse(x, threes, at, in, n, back, &prices, token, more, count);
	set_prices(&prices, NULL, count->n);
	return parse(x, threes, at, in, n, back, &prices, token, more, count);
}

/* ---- Blocks ---------------------------------------------------------------- */

struct slot { u8 *map, *space; _Atomic u32 pending; _Atomic bool used; };	/* a mapped part of the input, and pieces in it */

struct piece { const u8 *in; u32 n, tokens; struct slot *slot; };

enum kind { DYNAMIC, FIXED, STORED };

/* What it takes to write a block. */
struct plan {
	enum kind kind;
	bool final;
	bool pads;			/* ends in an empty stored block, on a byte boundary */
	u8 end, end_bits;		/* the last bits of the code that ends the block, at most 7 */
	u8 lens[288 + 32];
	u64 bits;			/* without those of a stored block that depend on where it starts */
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
	stored = 8 * n + 40 * DIV_ROUND_UP(MAX(n, 1), 65535);
	plan->final = final;
	plan->bits = MIN(MIN(dynamic, fixed), stored);
	plan->kind = plan->bits == stored ? STORED : plan->bits == fixed ? FIXED : DYNAMIC;
	plan->pads = false;
	plan->end_bits = 0;
	if (plan->kind == STORED)
		return;
	if (plan->kind == FIXED)
		for (int i = 0; i < 288 + 32; i++)
			plan->lens[i] = fixed_length(i);
	/* The next block can start in the middle of a byte, since its first bits are known. */
	const unsigned l = plan->lens[END_OF_BLOCK];
	u32 code = 0;
	for (int i = 0; i < 288; i++)
		if (plan->lens[i] && (plan->lens[i] < l || (plan->lens[i] == l && i < END_OF_BLOCK)))
			code += 1 << (15 - plan->lens[i]);
	plan->end_bits = MIN(l, 7);
	plan->end = reverse_codeword(code >> (15 - l), l) >> (l - plan->end_bits);
	plan->pads = !final && l < 7;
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

static void align(struct output *o)
{
	o->nbits = (o->nbits + 7) & ~7u;
	settle(o);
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

static noinline void write_stored(struct output *o, const struct plan *plan, const struct span *b)
{
	u64 left = 0, room = 0;
	bool begun = false;

	for (u32 k = 0; k < b->npieces; k++)
		left += b->pieces[(b->first + k) % b->max_pieces].n;
	for (u32 k = 0; k < b->npieces; k++) {
		const struct piece *s = &b->pieces[(b->first + k) % b->max_pieces];
		for (size_t done = 0; done < s->n; ) {
			if (!room) {
				u32 size = MIN(left, 65535);
				const u8 head[5] = { plan->final && size == left, size, size >> 8, ~size, ~size >> 8 };
				if (!begun) {
					put(o, head[0], 3);
					align(o);
				}
				put_bytes(o, head + !begun, 5 - !begun);
				begun = true;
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
	if (plan->pads) {
		put(o, 0, 3);
		align(o);
		put(o, 0xFFFF0000u, 32);
		settle(o);
	} else if (plan->final) {
		align(o);
	}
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
	return (nlitlen ? weight(nlitlen) : 0) - litlen + (noffset ? weight(noffset) : 0) - offset + 60 + 3.8f * used;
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
#define READ_AHEAD	(16u << 20)
#define SLOTS(ahead)	MIN((ahead) + 8, 28)	/* one page table is enough for these */
#define SLOT_BYTES	(WINDOW + MAPPED + 32768)
#define LINE		128		/* bytes that move between processors at once */
#define SPIN		2000		/* looks before going to sleep */
#define STOCK		4		/* pieces to keep ready for parsing */
#define JOBS		32
#define PIECES		256		/* in blocks that are not written yet */
#define FILES(ahead)	((ahead) + JOBS + 2)
#define WIDE		(32u << 10)	/* to write photos with */
#define BITS4		15		/* of the hash of 4 bytes, where chains start */
#define BITS3		17		/* of the hash of 3 bytes, which has no chains */

#define CLOSED		(1u << 31)	/* the last block has a place */

struct file {
	struct pl_source source;
	u64 indexed;			/* bytes cut into units */
	u64 start, packed;		/* place in the output */
	u32 crc;
	_Atomic u32 pending;		/* units and blocks not finished, and CLOSED */
	_Atomic bool open;
	bool placed;
};

/* What parsing a piece leaves behind: its symbols, or how to write one without matches. */
struct parsed {
	u32 ntokens;
	union { struct counts counts; struct plan plan; };
};

/* A few pieces in a row, or a longer one without matches that needs only a Huffman code. */
struct unit {
	_Atomic u32 needs;		/* epochs that have to be over before it is parsed */
	_Atomic bool parsed_all;
	bool flat, threes, last;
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
	u8 bits, nbits;			/* the end of the block before, in the same byte */
	u32 first, npieces, token, ntokens;
	_Atomic bool done;
};

struct pipe {
	/* What every thread reads all the time and nobody changes. It and the prices share no
	 * cache line with what does change. */
	const struct pl_callbacks *calls;
	void *ctx;
	int fd;
	pthread_t builder;
	bool alone, fast;
	u32 ahead, batch;		/* units on the way, and pieces in each */
	u32 epoch, ring;		/* pieces between new prices, and room for tokens */
	struct index index;
	u16 *heads4, *heads3;
	u32 *scratch, *more, *tokens;	/* more: past the first FEW of a piece */
	u8 *maps;
	struct unit *unit;

	_Alignas(LINE) struct prices prices[3];

	/* Counts everything that happens, for those with nothing to do. */
	_Alignas(LINE) _Atomic u32 events;
	_Atomic u32 sleeping;
	_Atomic bool builder_sleeps;
	_Atomic int status, error;

	/* Each counts up. A unit or job lives at its number modulo the array size. */
	_Alignas(LINE) _Atomic u32 units, epochs_ready;
	_Atomic bool drained;		/* no more units will come */
	_Alignas(LINE) _Atomic u32 parsing;
	_Alignas(LINE) _Atomic u32 committed;
	_Atomic u32 jobs;
	_Alignas(LINE) _Atomic u32 writing;
	_Alignas(LINE) _Atomic u32 retired, pieces_free, tokens_free;
	/* One thread at a time does each of these. */
	_Alignas(LINE) _Atomic bool building;
	_Alignas(LINE) _Atomic bool committing;
	_Alignas(LINE) _Atomic bool retiring;

	/* These belong to whoever is building. */
	_Alignas(LINE) struct file *current;
	struct slot *slot;		/* what is being cut up */
	u32 chunk_left, header, history, normal;
	u64 position;
	bool flat, threes;

	/* These belong to whoever is committing. */
	_Alignas(LINE) u64 at;		/* end of the output so far, but for these bits: */
	u8 bits, nbits;
	struct tally tally;
	u32 npieces, ntokens, token;	/* ntokens counts up, token is the ring's next free place */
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
	int none = PL_OK;

	p->error = error;
	atomic_compare_exchange_strong(&p->status, &none, status);
}

/* No repeats and almost random bytes, like photos and archives. */
static noinline bool is_flat(const u8 *in, size_t back, size_t n)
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

/* Programs and data are full of zeros, and text has none. */
static bool is_binary(const u8 *in, size_t n)
{
	const size_t test = MIN(n, 4096);
	const u8 *p = in + (n - test) / 2;
	u32 zeros = 0;

	for (size_t i = 0; i < test; i++)
		zeros += !p[i];
	return zeros > 8;
}

/* How far into a file its header goes: at most 64 KB, up to where every sample looks random. */
static noinline u32 header_size(const u8 *in, size_t n)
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

		p->slot->space = to;
		if (mmap(to, want, PROT_READ, MAP_PRIVATE | MAP_FIXED | MAP_RESILIENT_MEDIA, f->source.fd, at - back) == MAP_FAILED) {
			u->n = 0;
			return;
		}
		p->slot->map = to + back;
		if (f->source.size - at > MAPPED) {
			const u64 next = at ? at + READ_AHEAD : MAPPED;
			if (next < f->source.size)
				pl_read_ahead(f->source.fd, next, MIN(at + READ_AHEAD + MAPPED, f->source.size));
		}
	}
	const u8 *in = p->slot->map + f->indexed % MAPPED;
	const u64 left = f->source.size - f->indexed;
	if (!p->chunk_left) {
		p->chunk_left = MIN(left, CHUNK - f->indexed % CHUNK);
		p->flat = is_flat(in, MIN(f->indexed, WINDOW), p->chunk_left);
		p->threes = !p->flat && is_binary(in, p->chunk_left);
		p->header = p->flat && !f->indexed ? header_size(in, left) : 0;
	}
	/* Even photos start with a header that shrinks. */
	u->flat = p->flat && f->indexed >= p->header;
	u->threes = p->threes;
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
		add_to_index(&p->index, p->heads4, BITS4, p->position, in, n, MIN(left, n + 8));
		/* Text repeats 3 bytes nearby or not to any gain, so there the table costs nothing. */
		if (p->threes)
			add_threes(&p->index, p->heads3, BITS3, p->position, in, n, MIN(left, n + 8));
		/* Always a whole unit, so that none wraps around the end of the index. */
		p->position += p->batch * PIECE;
		p->history = MIN(p->history + n, WINDOW);
		u->number = p->normal;
		p->normal += DIV_ROUND_UP(n, PIECE);
	}
	p->chunk_left -= n;
	f->indexed += n;
}

/* Turns are taken by whoever finds one free. */
static forceinline bool take(_Atomic bool *turn)
{
	return !atomic_load_explicit(turn, memory_order_relaxed) && !atomic_exchange_explicit(turn, true, memory_order_acquire);
}

static forceinline void give(_Atomic bool *turn) { atomic_store_explicit(turn, false, memory_order_release); }

/* The last one to need a part of the input unmaps it, since that takes a while. */
static void leave(struct slot *s)
{
	if (atomic_fetch_sub(&s->pending, 1) != 1)
		return;
	mmap(s->space, SLOT_BYTES, PROT_NONE, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
	s->used = false;
}

/* Gets hold of what the next unit needs and builds it. Returns whether it did anything. */
static noinline bool build_next(struct pipe *p)
{
	struct unit *u = &p->unit[p->units % p->ahead];
	struct slot *slot = NULL;
	struct file *file = NULL;

	if (p->units - p->committed == p->ahead || p->drained)
		return false;
	if (!p->current)
		for (u32 i = 0; i < FILES(p->ahead) && !file; i++)
			if (!p->files[i].open)
				file = &p->files[i];
	const bool map = !p->current || p->current->indexed % MAPPED == 0;
	if (map)
		for (u32 i = 0; i < SLOTS(p->ahead) && !slot; i++)
			if (!p->slots[i].used)
				slot = &p->slots[i];
	if ((!p->current && !file) || (map && !slot))
		return false;
	if (file) {
		struct pl_source source = { .fd = -1 };
		int more = p->calls->next(p->ctx, &source);
		if (more <= 0) {
			if (more < 0)
				stop(p, PL_STOPPED, 0);
			p->drained = true;
			return true;
		}
		file->source = source;
		file->indexed = file->start = file->packed = 0;
		file->crc = 0;
		file->pending = 0;
		file->placed = false;
		file->open = true;
		p->current = file;
		p->history = 0;
	}
	if (slot) {
		if (p->slot)
			leave(p->slot);
		p->slot = slot;
		slot->pending = 1;	/* while more is cut from it */
		slot->used = true;
	}
	build(p, u);
	if (!u->n) {
		stop(p, PL_READ, errno);
		return true;
	}
	/* The first two epochs find their own prices. */
	const u32 epoch = u->flat ? 0 : (u->number + (u->n - 1) / PIECE) / p->epoch;
	atomic_store_explicit(&u->needs, epoch < 2 ? 0 : epoch - 1, memory_order_relaxed);
	u->parsed_all = false;
	u->file = p->current;
	u->slot = p->slot;
	u->file->pending++;
	u->slot->pending += u->flat ? 1 : DIV_ROUND_UP(u->n, PIECE);
	if (u->last)
		p->current = NULL;
	p->units++;
	return true;
}

static bool try_build(struct pipe *p)
{
	if (p->units - p->committed == p->ahead || p->drained || !take(&p->building))
		return false;
	const bool did = build_next(p);
	give(&p->building);
	return did;
}

/* A block's place and size are final. Hands it to whichever thread writes it. */
static void place(struct pipe *p, struct file *f)
{
	struct job *j = &p->job[p->jobs % JOBS];
	const struct plan *plan = &j->plan;
	u64 end = p->nbits;

	j->file = f;
	j->at = p->at;
	j->bits = p->bits;
	j->nbits = p->nbits;
	atomic_store_explicit(&j->done, false, memory_order_relaxed);
	if (plan->kind == STORED)
		end = ((end + 3 + 7) & ~7ull) + plan->bits - 8;
	else if (plan->pads)
		end = ((end + plan->bits + 3 + 7) & ~7ull) + 32;
	else
		end += plan->bits + (plan->final ? 7 : 0);
	p->at += end >> 3;
	p->nbits = plan->final ? 0 : end & 7;
	p->bits = p->nbits ? plan->end >> (plan->end_bits - p->nbits) : 0;
	if (plan->final)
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
	f->pending += last ? CLOSED + 1 : 1;
	p->jobs++;
}

static void put_tokens(struct pipe *p, const u32 *from, u32 n)
{
	const u32 fits = MIN(n, p->ring - p->token);

	memcpy(p->tokens + p->token, from, fits * 4);
	memcpy(p->tokens, from + fits, (n - fits) * 4);
	p->token = (p->token + n) % p->ring;
}

/* Adds a piece to the block, or starts a new block with it. */
static void commit_piece(struct pipe *p, struct file *f, const struct parsed *r, const u32 *token, const u32 *more)
{
	if (p->block_pieces && (p->block_tokens + r->ntokens > MAX_TOKENS || p->block_pieces == PIECES / 4 ||
				!merge(&p->tally, &r->counts, false)))
		end_block(p, f, false);
	if (!p->block_pieces)
		merge(&p->tally, &r->counts, true);
	put_tokens(p, token, MIN(r->ntokens, FEW));
	put_tokens(p, more, r->ntokens - MIN(r->ntokens, FEW));
	p->block_tokens += r->ntokens;
	p->ntokens += r->ntokens;

	for (int i = 0; i < NSYMS; i++)
		p->sums[i] += r->counts.n[i];
	if (++p->epoch_pieces == p->epoch) {
		/* These prices are for the epoch after the next. */
		set_prices(&p->prices[(p->epochs + 2) % 3], p->sums, NULL);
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
		f->pending += u->last ? CLOSED + 1 : 1;
		p->jobs++;
		return;
	}
	const size_t first = (u - p->unit) * (size_t)p->batch;
	for (u32 k = 0, at = 0; at < u->n; k++, at += PIECE) {
		commit_piece(p, f, &u->parsed[k], p->scratch + (first + k) * FEW, p->more + (first + k) * (TOKENS - FEW));
		add_piece(p, u, u->in + at, MIN(u->n - at, PIECE), u->parsed[k].ntokens);
	}
	if (u->last)
		end_block(p, f, true);
}

/* Drops one hold on a file. The last one, after all of it is written, reports it. */
static void release(struct pipe *p, struct file *f)
{
	if (atomic_fetch_sub(&f->pending, 1) != CLOSED + 1)
		return;
	if (p->calls->done(p->ctx, &f->source, f->start, f->packed, f->crc))
		stop(p, PL_STOPPED, 0);
	f->open = false;
}

static forceinline bool can_commit(struct pipe *p)
{
	const u32 k = p->committed;

	return k != p->units && p->unit[k % p->ahead].parsed_all;
}

static noinline bool try_commit(struct pipe *p)
{
	bool did = false;

	if (!can_commit(p) || !take(&p->committing))
		return false;
	while (can_commit(p) && p->jobs + p->batch + 1 - p->retired <= JOBS &&
	       p->npieces + p->batch - p->pieces_free <= PIECES &&
	       p->ntokens - p->tokens_free + p->batch * TOKENS <= p->ring) {
		struct unit *u = &p->unit[p->committed % p->ahead];
		struct file *f = u->file;
		commit(p, u);
		p->epochs_ready = p->epochs;
		p->committed++;
		release(p, f);
		did = true;
	}
	give(&p->committing);
	return did;
}

/* What a thread needs if most of what it writes has no matches. */
struct photos { u8 *buffer; int seen; };

static noinline bool try_write(struct pipe *p, struct photos *photos)
{
	u8 buffer[8192];	/* any more, and stacks take another page */
	struct output o = { .next = buffer, .start = buffer, .end = buffer + sizeof(buffer), .fd = p->fd };
	u32 number = p->writing;

	do
		if (number == p->jobs)
			return false;
	while (!atomic_compare_exchange_weak(&p->writing, &number, number + 1));
	struct job *j = &p->job[number % JOBS];
	o.at = j->at;
	o.bits = j->bits;
	o.nbits = j->nbits;
	/* Photos leave the processor little to do, so many small writes would show. */
	photos->seen += j->ntokens ? -(photos->seen > 0) : 1;
	if (photos->seen > 8 && !photos->buffer) {
		void *m = mmap(NULL, WIDE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
		photos->buffer = m == MAP_FAILED ? NULL : m;
	}
	if (photos->seen > 8 && photos->buffer) {
		o.next = o.start = photos->buffer;
		o.end = photos->buffer + WIDE;
	}
	write_block(&o, &j->plan, &(struct span){
		.pieces = p->piece, .first = j->first, .npieces = j->npieces, .max_pieces = PIECES,
		.tokens = p->tokens, .token = j->token, .max_tokens = p->ring });
	flush(&o);
	int bad = p->calls->progress(p->ctx, j->bytes);
	if (o.error)
		stop(p, PL_WRITE, o.error);
	else if (bad)
		stop(p, PL_STOPPED, 0);
	for (u32 k = 0; k < j->npieces; k++)
		leave(p->piece[(j->first + k) % PIECES].slot);
	struct file *f = j->file;
	j->done = true;
	release(p, f);
	return true;
}

/* Space is given back in the order it was taken. */
static noinline bool try_retire(struct pipe *p)
{
	bool did = false;

	if (!p->job[p->retired % JOBS].done || !take(&p->retiring))
		return false;
	while (p->retired != p->writing && p->job[p->retired % JOBS].done) {
		struct job *old = &p->job[p->retired % JOBS];
		old->done = false;
		p->tokens_free += old->ntokens;
		p->pieces_free += old->npieces;
		p->retired++;
		did = true;
	}
	give(&p->retiring);
	return did;
}

static noinline void plan_flat(struct unit *u)
{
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
}

static void parse_unit(struct pipe *p, struct unit *u)
{
	const size_t first = (u - p->unit) * (size_t)p->batch;

	if (u->flat) {
		plan_flat(u);
		return;
	}
	for (u32 k = 0, at = 0; at < u->n; k++, at += PIECE) {
		const u32 n = MIN(u->n - at, PIECE), back = MIN(u->back + at, WINDOW), epoch = (u->number + k) / p->epoch;
		struct parsed *r = &u->parsed[k];
		u32 *token = p->scratch + (first + k) * FEW, *more = p->more + (first + k) * (TOKENS - FEW);
		#define PARSE(how, ...) how(&p->index, u->threes, u->at + at, u->in + at, n, back, __VA_ARGS__ token, more, &r->counts)
		r->ntokens = p->fast ? ((u->at + at) % p->index.nfour < back ? PARSE(parse_fast_wrapped, ) : PARSE(parse_fast, )) : epoch < 2 ? PARSE(parse_blind, ) : PARSE(parse, &p->prices[epoch % 3], );
	}
}

static noinline bool try_parse(struct pipe *p)
{
	u32 number = p->parsing;
	struct unit *u;

	do {
		if (number == p->units)
			return false;
		u = &p->unit[number % p->ahead];
		if ((s32)(p->epochs_ready - atomic_load_explicit(&u->needs, memory_order_relaxed)) < 0)
			return false;
	} while (!atomic_compare_exchange_weak(&p->parsing, &number, number + 1));
	parse_unit(p, u);
	u->parsed_all = true;
	return true;
}

static void *pipe_thread(void *arg)
{
	struct pipe *p = arg;
	struct photos photos = { NULL, 0 };

	pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
	while (!p->status) {
		/* Read first, so that nothing that happens from here on is missed. */
		const u32 seen = p->events;
		if (p->drained && p->committed == p->units && p->retired == p->jobs)
			break;
		const bool builder = pthread_equal(pthread_self(), p->builder), alone = p->alone;
		if ((builder && try_build(p)) || try_retire(p) || try_commit(p) || ((!builder || alone) && (try_write(p, &photos) ||
		    try_parse(p)))) {
			p->events++;
			if (p->sleeping)
				/* Only one thread builds, so it may have to be woken with the others. */
				(p->builder_sleeps ? os_sync_wake_by_address_all : os_sync_wake_by_address_any)(&p->events, 4, OS_SYNC_WAKE_BY_ADDRESS_NONE);
			continue;
		}
		/* Work usually turns up within microseconds, and sleeping costs more than that. */
		for (int i = 0; i < SPIN && p->events == seen; i++)
			__asm__ volatile("yield");
		if (p->events == seen) {
			if (builder)
				p->builder_sleeps = true;
			p->sleeping++;
			os_sync_wait_on_address(&p->events, seen, 4, OS_SYNC_WAIT_ON_ADDRESS_NONE);
			p->sleeping--;
			if (builder)
				p->builder_sleeps = false;
		}
	}
	p->events++;
	os_sync_wake_by_address_all(&p->events, 4, OS_SYNC_WAKE_BY_ADDRESS_NONE);
	if (photos.buffer)
		munmap(photos.buffer, WIDE);
	return NULL;
}

enum pl_status pl_deflate_files(const struct pl_callbacks *calls, void *ctx, int fd, uint64_t *at, int threads, bool fast, int *error)
{
	const u32 batch = fast ? 4 : 1;	/* that many files need fewer turns */
	const u32 ahead = MIN(MAX(threads * 3, 3), MAX_AHEAD), room = ahead * batch;
	const u32 ring = 3 * MAX_TOKENS / 2 + batch * TOKENS;
	const size_t own = sizeof(struct pipe), units = (ahead * sizeof(struct unit) + room * sizeof(struct parsed) + 63) & ~63ul;
	const size_t four = (WINDOW + room * PIECE) * 2, three = room * PIECE * 2;
	const size_t bytes = own + units + four + three + (2u << BITS4) + (2u << BITS3) + (room * TOKENS + ring) * 4;
	const size_t maps = (size_t)SLOTS(ahead) * SLOT_BYTES;
	pthread_t thread[64];
	pthread_attr_t attr;
	int started = 0;
	/* Lined up with what one page table covers. The maps share it, and what comes after them.
	 * That starts at an odd page: from an even one, everything measures 10% slower on an M5. */
	const size_t table = 32u << 20;
	u8 *space = mmap(NULL, maps + 16384 + bytes + table, PROT_NONE, MAP_ANON | MAP_PRIVATE, -1, 0);
	u8 *first = (u8 *)(((uintptr_t)space + table - 1) & ~(table - 1)), *memory = first + maps + 16384;

	if (space == MAP_FAILED)
		return PL_NOMEM;
	if (mprotect(memory, bytes, PROT_READ | PROT_WRITE)) {
		munmap(space, maps + 16384 + bytes + table);
		return PL_NOMEM;
	}
	u8 *next = memory;
	#define TAKE(n) (next += (n), (void *)(next - (n)))
	struct pipe *p = TAKE(own);
	p->ahead = ahead;
	p->batch = batch;
	p->fast = fast;
	p->epoch = EPOCH * batch;
	p->ring = ring;
	p->unit = TAKE(units);
	for (u32 i = 0; i < ahead; i++)
		p->unit[i].parsed = (struct parsed *)(p->unit + ahead) + i * batch;
	p->index = (struct index){ .nfour = WINDOW + room * PIECE, .nthree = room * PIECE };
	p->index.four = TAKE(four);
	p->heads4 = TAKE(2u << BITS4);
	p->scratch = TAKE(room * FEW * 4);
	p->tokens = TAKE(ring * 4);
	/* Last, since text leaves them untouched. */
	p->more = TAKE(room * (TOKENS - FEW) * 4);
	p->index.three = TAKE(three);
	p->heads3 = TAKE(2u << BITS3);
	p->maps = first;
	p->builder = pthread_self();
	p->alone = threads < 4;
	p->calls = calls;
	p->ctx = ctx;
	p->fd = fd;
	p->at = *at;
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 128 << 10);
	while (started < MIN(threads, 64) - 1 && !pthread_create(&thread[started], &attr, pipe_thread, p))
		started++;
	pipe_thread(p);
	for (int i = 0; i < started; i++)
		pthread_join(thread[i], NULL);
	pthread_attr_destroy(&attr);

	enum pl_status status = p->status;
	*error = p->error;
	*at = p->at;
	for (int i = 0; i < FILES(p->ahead); i++)
		if (p->files[i].open)
			calls->drop(ctx, &p->files[i].source);
	munmap(space, maps + 16384 + bytes + table);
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
	struct counts counts;
	struct plan plan;
	u32 ntokens = 0;
	u64 bytes = 0;

	if (!n || n > PL_SMALL || cap < 16)
		return 0;
	memset(s->heads4, 0, 2u << bits);
	memset(s->heads3, 0, 2u << bits);
	add_to_index(&x, s->heads4, bits, 0, in, n, n);
	add_threes(&x, s->heads3, bits, 0, in, n, n);
	for (u32 at = 0, k = 0; at < n; k++) {
		const u32 size = MIN(n - at, PIECE);
		const u32 made = parse_fast(&x, true, at, in + at, size, at, s->token + ntokens, s->token + ntokens + FEW, &counts);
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
	}
	make_plan(&plan, tally.n, bytes, true);
	write_block(&o, &plan, &span);
	return o.error ? 0 : o.next - o.start;
}

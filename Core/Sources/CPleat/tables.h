/*
 * Tables for decoding DEFLATE blocks, and how they are made.
 *
 * One look at the next 12 bits gives a whole step: one or two literals, or a match with
 * its length and offset when both codes fit. Literals and matches are carried out by the
 * same instructions, so a processor has nothing to guess. The idea is from the decoder in
 * the standard library of Blood (https://github.com/anomalyco/blood).
 */
#define MAIN_BITS	12
#define BACK_BITS	10
#define SPLIT		128	/* a total from here on: a length, with its offset still to come */
#define AWAY		128	/* where literals "copy" from, a place nobody writes to */
#define SHORT		32	/* the longest match that is one step */

struct step {
	u16 low;		/* two literals, or a mask for the extra bits of `base` */
	u16 base;		/* offset, or length of a split match */
	u8 before;		/* bits before the extra ones */
	u8 count, run;		/* literals, and bytes to copy */
	u8 unused;
};

struct canon {
	u32 used[16];		/* code space up to each length, out of 1 << 15 */
	u16 first[17], sorted[288], words[288];
	unsigned longest;
};

struct decoder {
	/* Bits each step takes. SPLIT for what is in no step. Behind the main table comes one for offsets. */
	u8 totals[(1 << MAIN_BITS) + (1 << BACK_BITS)];
	struct step steps[(1 << MAIN_BITS) + (1 << BACK_BITS)];
	struct canon litlen, offset;
	u8 lens[288 + 32 + 138];
	bool fixed;		/* the tables are those of a fixed block */
};

static const u16 length_base[29] = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
static const u8 length_extra[29] = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
static const u16 offset_base[30] = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
static const u8 offset_extra[30] = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };

static forceinline u32 reversed(u32 code, unsigned len) { return __builtin_bitreverse32(code) >> (32 - len); }

/* Sorts out a code. False if the lengths make none: too many codewords, or too few (one of
 * a single bit is fine, and so are no offsets at all). */
static bool make_canon(struct canon *c, const u8 *lens, unsigned n, bool offsets)
{
	u32 count[16] = { 0 }, next[16], space = 0, symbols = 0;

	for (unsigned i = 0; i < n; i++)
		count[lens[i]]++;
	count[0] = 0;
	c->longest = 0;
	c->used[0] = 0;
	c->first[0] = c->first[1] = 0;
	for (unsigned l = 1; l < 16; l++) {
		if (count[l])
			c->longest = l;
		space += count[l] << (15 - l);
		if (space > 1 << 15)
			return false;
		c->used[l] = space;
		next[l] = symbols;
		symbols += count[l];
		c->first[l + 1] = symbols;
	}
	if (space != 1 << 15 && !(space == 1 << 14 && count[1] == 1) && !(offsets && !space))
		return false;
	for (unsigned i = 0; i < n; i++)
		if (lens[i]) {
			const unsigned l = lens[i], k = next[l]++;
			c->sorted[k] = i;
			c->words[k] = reversed((c->used[l - 1] >> (15 - l)) + k - c->first[l], l);
		}
	return true;
}

/* A code longer than the tables take: its length and symbol << 8, or 0. */
static noinline u32 look_up(const struct canon *c, u64 bits)
{
	const u32 code = reversed(bits & 0x7FFF, 15);
	unsigned l = 1;

	if (code >= c->used[15])
		return 0;
	while (code >= c->used[l])
		l++;
	return l | (u32)c->sorted[c->first[l] + ((code - c->used[l - 1]) >> (15 - l))] << 8;
}

static noinline void make_offset_table(struct decoder *d)
{
	const struct canon *c = &d->offset;
	u8 *totals = d->totals + (1 << MAIN_BITS);
	struct step *steps = d->steps + (1 << MAIN_BITS);
	unsigned size = 1;

	totals[0] = SPLIT;
	for (unsigned l = 1; l <= BACK_BITS; l++) {
		memcpy(totals + size, totals, size);
		memcpy(steps + size, steps, size * sizeof(*steps));
		size *= 2;
		for (unsigned k = c->first[l]; k < c->first[l + 1]; k++) {
			const unsigned s = c->sorted[k];
			if (s >= 30)
				continue;
			totals[c->words[k]] = l + offset_extra[s];
			steps[c->words[k]] = (struct step){ BITMASK(offset_extra[s]), offset_base[s], l };
		}
	}
}

/* Grows the table bit by bit. What ends in a bit goes into both halves of all that follow. */
static noinline void make_main_table(struct decoder *d)
{
	const struct canon *c = &d->litlen, *o = &d->offset;
	u8 *const totals = d->totals;
	struct step *const steps = d->steps;
	/* Literals by length of their code, and short matches. */
	struct { u16 word; u8 symbol; } literal[256];
	struct { u16 word; u8 len, extra, base; } match[16];
	u16 literals_from[17] = { 0 };
	unsigned nliterals = 0, nmatches = 0, shortest = 16, size = 1;

	totals[0] = SPLIT;
	for (unsigned l = 1; l <= MAIN_BITS; l++) {
		memcpy(totals + size, totals, size);
		memcpy(steps + size, steps, size * sizeof(*steps));
		size *= 2;

		literals_from[l] = nliterals;
		for (unsigned k = c->first[l]; k < c->first[l + 1]; k++) {
			const unsigned s = c->sorted[k], word = c->words[k];
			if (s < 256) {
				shortest = MIN(shortest, l);
				literal[nliterals].word = word;
				literal[nliterals++].symbol = s;
				totals[word] = l;
				steps[word] = (struct step){ s, AWAY, 63, 1, 0 };
			} else if (s > 256 && s < 286) {
				const unsigned extra = length_extra[s - 257], base = length_base[s - 257];
				totals[word] = SPLIT + l + extra;
				steps[word] = (struct step){ BITMASK(extra), base, l };
				if (base <= SHORT && l + extra < MAIN_BITS) {
					match[nmatches].word = word;
					match[nmatches].len = l;
					match[nmatches].extra = extra;
					match[nmatches++].base = base;
				}
			}
		}
		literals_from[l + 1] = nliterals;

		/* Two literals that take l bits together. */
		for (unsigned a = shortest; a + shortest <= l; a++) {
			const unsigned b = l - a;
			for (unsigned j = literals_from[b]; j < literals_from[b + 1]; j++) {
				const u32 word = literal[j].word << a, low = literal[j].symbol << 8;
				for (unsigned i = literals_from[a]; i < literals_from[a + 1]; i++) {
					totals[word | literal[i].word] = l;
					steps[word | literal[i].word] = (struct step){ low | literal[i].symbol, AWAY, 63, 2, 0 };
				}
			}
		}
		/* A match that takes l bits, without the extra ones of its offset. */
		for (unsigned m = 0; m < nmatches; m++) {
			const unsigned before = match[m].len + match[m].extra;
			if (before >= l)
				continue;
			for (unsigned k = o->first[l - before]; k < o->first[l - before + 1]; k++) {
				const unsigned s = o->sorted[k];
				if (s >= 30)
					continue;
				for (unsigned e = 0; e < 1u << match[m].extra; e++) {
					const unsigned length = match[m].base + e;
					/* Not when it would copy what it writes. */
					if (length > SHORT || length > offset_base[s])
						break;
					const u32 word = match[m].word | e << match[m].len | o->words[k] << before;
					totals[word] = l + offset_extra[s];
					steps[word] = (struct step){ BITMASK(offset_extra[s]), offset_base[s], l, 0, length };
				}
			}
		}
	}
}

static bool make_tables(struct decoder *d, unsigned nlitlen, unsigned noffset)
{
	if (!make_canon(&d->litlen, d->lens, nlitlen, false) || !make_canon(&d->offset, d->lens + nlitlen, noffset, true))
		return false;
	make_offset_table(d);
	make_main_table(d);
	return true;
}

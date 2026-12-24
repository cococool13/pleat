/*
 * Decodes blocks from any bit on until one that starts at `stop_bit` or later. Reads history
 * from before the output, writes bytes or 16-bit symbols, and hands on the output whenever
 * the buffer is full (see pinflate.c).
 */
static enum pi_stop
FUNCNAME(struct decoder * restrict d, const u8 * restrict input, size_t input_size, u64 *bitpos, u64 stop_bit, struct out *o)
{
	const ELEM *hist = (ELEM *)o->base + WINDOW - o->history;
	ELEM *out = (ELEM *)o->base + WINDOW;
	ELEM *const out_end = (ELEM *)o->base + o->room - SLACK;
	u64 pos = *bitpos;

	/* `count` bits are in `bits`. What is above them is the start of what `in` points to. */
	const u8 *from = input, *in = input + (pos >> 3), *end = input + input_size;
	const u8 *safe = input_size >= 8 ? end - 8 : input - 1;	/* 8 bytes can be read up to here */
	u64 passed = 0, bits = 0, count = 0;	/* passed: bytes of the input before `from` */
	u8 tail[80];			/* the last bytes and zeros after them */
	bool final;

#define REFILL() do {									\
	if (unlikely(in > safe)) {							\
		if (from == tail)							\
			return PI_BAD;			\
		const size_t left = end - in;						\
		memset(tail, 0, sizeof(tail));						\
		memcpy(tail, in, left);							\
		passed = in - from;							\
		in = from = tail;							\
		end = tail + left;							\
		safe = tail + sizeof(tail) - 8;						\
	}										\
	bits |= load64(in) << count;							\
	in += (63 ^ count) >> 3;							\
	count |= 56;									\
} while (0)
#define TAKE(n) (bits >>= (n), count -= (n))
#define POSITION() (8 * (passed + (in - from)) - count)

	if (in >= end)
		return PI_BAD;
	REFILL();
	TAKE(pos & 7);
	for (;;) {
		/* The start of a block, where a run may stop. */
		if (pos >= stop_bit) {
			*bitpos = pos;
			SPILL();
			return PI_BOUNDARY;
		}
		REFILL();
		final = bits & 1;
		const unsigned type = bits >> 1 & 3;
		TAKE(3);
		if (type == 0) {
			in -= count >> 3;
			bits = count = 0;
			PI_CHECK(end - in >= 4);
			size_t left = load32(in) & 0xFFFF;
			PI_CHECK((load32(in) >> 16 ^ left) == 0xFFFF);
			in += 4;
			PI_CHECK((ptrdiff_t)left <= end - in);
			while (left) {
				const size_t n = MIN(left, (size_t)(out_end - out));
				COPY_LITERALS(out, in, n);
				in += n;
				out += n;
				left -= n;
				if (out == out_end)
					SPILL();
			}
			goto block_done;
		}
		PI_CHECK(type != 3);
		unsigned nlitlen = 288, noffset = 32;
		if (type == 2) {
			nlitlen = 257 + (bits & 31);
			noffset = 1 + (bits >> 5 & 31);
			const unsigned nprecode = 4 + (bits >> 10 & 15);
			static const u8 order[19] = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
			u8 lens[19] = { 0 }, symbol[128], length[128];

			TAKE(14);
			REFILL();
			for (unsigned i = 0; i < nprecode; i++) {
				if (i == 16)
					REFILL();
				lens[order[i]] = bits & 7;
				TAKE(3);
			}
			unsigned space = 0;
			for (unsigned l = 1, code = 0; l < 8; l++, code <<= 1)
				for (unsigned s = 0; s < 19; s++) {
					if (lens[s] != l)
						continue;
					space += 128 >> l;
					PI_CHECK(space <= 128);
					for (unsigned i = reversed(code, l); i < 128; i += 1 << l) {
						symbol[i] = s;
						length[i] = l;
					}
					code++;
				}
			PI_CHECK(space == 128);
			d->fixed = false;
			for (unsigned i = 0; i < nlitlen + noffset; ) {
				if (count < 14)
					REFILL();
				const unsigned s = symbol[bits & 127], l = length[bits & 127];
				TAKE(l);
				if (s < 16) {
					d->lens[i++] = s;
					continue;
				}
				unsigned times, extra = s == 16 ? 2 : s == 17 ? 3 : 7;
				PI_CHECK(s != 16 || i);
				times = (s == 18 ? 11 : 3) + (bits & BITMASK(extra));
				TAKE(extra);
				memset(d->lens + i, s == 16 ? d->lens[i - 1] : 0, times);
				i += times;
				PI_CHECK(i <= nlitlen + noffset);
			}
			/* Like zlib, reject a block that could never end. */
			PI_CHECK(d->lens[256]);
			PI_CHECK(make_tables(d, nlitlen, noffset));
		} else if (!d->fixed) {
			memset(d->lens, 8, 144);
			memset(d->lens + 144, 9, 112);
			memset(d->lens + 256, 7, 24);
			memset(d->lens + 280, 8, 8);
			memset(d->lens + 288, 5, 32);
			make_tables(d, nlitlen, noffset);
			d->fixed = true;
		}

		const u8 *const totals = d->totals;
		const struct step *const steps = d->steps;
		const u64 mask = BITMASK(MAIN_BITS);
		if (count < MAIN_BITS)
			REFILL();
		u64 at = bits & mask, total = totals[at];
		for (;;) {
			const bool few = count < MAIN_BITS;
			if (unlikely(out >= out_end))
				SPILL();
			REFILL();
			if (few) {
				at = bits & mask;
				total = totals[at];
			}
			if (likely(total < SPLIT)) {
				/* One step, and mostly another. Bits for them and to find the third are there. */
				#define STEP() do {								\
					const struct step s = steps[at];					\
					const u64 offset = s.base + (bits >> s.before & s.low);			\
					bits >>= total;								\
					count -= total;								\
					at = bits & mask;							\
					total = totals[at];							\
					if (unlikely(offset > (size_t)(out + s.count - hist)) && s.run)		\
						return PI_BAD;			\
					PUT_TWO(out, s.low);							\
					out += s.count;								\
					COPY_SHORT(out, out - offset);						\
					out += s.run;								\
				} while (0)
				STEP();
				if (likely(total < SPLIT))
					STEP();
				continue;
			}
			unsigned length;
			if (likely(total > SPLIT)) {
				const struct step s = steps[at];
				length = s.base + (bits >> s.before & s.low);
				total -= SPLIT;
				bits >>= total;
				count -= total;
			} else {
				const u32 found = look_up(&d->litlen, bits);
				const unsigned symbol = found >> 8;
				PI_CHECK(found);
				TAKE(found & 255);
				if (symbol <= 256) {
					if (symbol == 256)
						break;
					*out++ = symbol;
					at = bits & mask;
					total = totals[at];
					continue;
				}
				PI_CHECK(symbol < 286);
				length = length_base[symbol - 257] + (bits & BITMASK(length_extra[symbol - 257]));
				TAKE(length_extra[symbol - 257]);
			}
			u64 offset;
			at = (1 << MAIN_BITS) + (bits & BITMASK(BACK_BITS));
			total = totals[at];
			if (likely(total < SPLIT)) {
				const struct step s = steps[at];
				offset = s.base + (bits >> s.before & s.low);
				bits >>= total;
				count -= total;
			} else {
				const u32 found = look_up(&d->offset, bits);
				const unsigned symbol = found >> 8;
				PI_CHECK(found && symbol < 30);
				TAKE(found & 255);
				offset = offset_base[symbol] + (bits & BITMASK(offset_extra[symbol]));
				TAKE(offset_extra[symbol]);
			}
			at = bits & mask;
			total = totals[at];
			PI_CHECK(offset <= (size_t)(out - hist));

			/* Copies may run over by up to SLACK elements. */
			const ELEM *src = out - offset;
			ELEM *dst = out;
			out += length;
			if (likely(offset * sizeof(ELEM) >= 32)) {
				do {
					vst1q_u8_x2((u8 *)dst, vld1q_u8_x2((const u8 *)src));
					vst1q_u8_x2((u8 *)dst + 32, vld1q_u8_x2((const u8 *)src + 32));
					src += 64 / sizeof(ELEM);
					dst += 64 / sizeof(ELEM);
				} while (dst < out);
			} else if (offset == 1) {
				const SPLAT_T v = SPLAT(src[0]);
				do {
					vst1q_u8((u8 *)dst, v);
					vst1q_u8((u8 *)dst + 16, v);
					dst += 32 / sizeof(ELEM);
				} while (dst < out);
			} else if (offset * sizeof(ELEM) >= 16) {
				do {
					vst1q_u8((u8 *)dst, vld1q_u8((const u8 *)src));
					src += 16 / sizeof(ELEM);
					dst += 16 / sizeof(ELEM);
				} while (dst < out);
			} else {
				/* Each round makes `offset` more elements valid. */
				do {
					vst1q_u8((u8 *)dst, vld1q_u8((const u8 *)src));
					src += offset;
					dst += offset;
				} while (dst < out);
			}
		}
block_done:
		pos = POSITION();
		PI_CHECK(pos <= 8 * (u64)input_size);
		if (final) {
			*bitpos = pos;
			SPILL();
			return PI_FINAL;
		}
	}
}

#undef REFILL
#undef TAKE
#undef POSITION
#undef STEP
#undef FUNCNAME
#undef ELEM
#undef COPY_LITERALS
#undef COPY_SHORT
#undef PUT_TWO
#undef SPLAT
#undef SPLAT_T

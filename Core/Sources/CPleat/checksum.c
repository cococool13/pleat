/*
 * CRC-32 by folding (Gopal et al., "Fast CRC Computation Using PCLMULQDQ", 2009), 256 bytes
 * at a time. Apple's processors carry out a multiplication and the exclusive or after it as
 * one, but only when they are neighbors, which compilers do not guarantee.
 */
#include <arm_acle.h>
#include <arm_neon.h>
#include <zlib.h>
#include "common.h"

/* Moves `v` ahead by the distance that `by` stands for, onto `next`. */
static forceinline uint8x16_t fold(uint8x16_t v, uint8x16_t next, poly64x2_t by)
{
	uint8x16_t low, sum;

	__asm__("pmull	%0.1q, %2.1d, %3.1d\n"
		"eor	%0.16b, %0.16b, %4.16b\n"
		"pmull2	%1.1q, %2.2d, %3.2d\n"
		"eor	%1.16b, %1.16b, %0.16b"
		: "=&w"(low), "=&w"(sum) : "w"(v), "w"(by), "w"(next));
	return sum;
}

uint32_t pl_crc32(uint32_t crc, const void *data, size_t n)
{
	const u8 *p = data;

	crc = ~crc;
	if (n >= 512) {
		/* x^(d + 31) and x^(d - 33) modulo the polynomial, for a distance of d bits. */
		const poly64x2_t by256 = { 0xce3371cb, 0xe95c1271 }, by128 = { 0x33fff533, 0x910eeec1 },
			by64 = { 0x8f352d95, 0x1d9513d7 }, by32 = { 0xf1da05aa, 0x81256527 }, by16 = { 0xae689191, 0xccaa009e };
		uint8x16_t v[16];

		for (int i = 0; i < 16; i++)
			v[i] = vld1q_u8(p + 16 * i);
		v[0] = veorq_u8(v[0], vreinterpretq_u8_u32((uint32x4_t){ crc }));
		for (p += 256, n -= 256; n >= 256; p += 256, n -= 256)
			for (int i = 0; i < 16; i++)
				v[i] = fold(v[i], vld1q_u8(p + 16 * i), by256);
		for (int i = 0; i < 8; i++)
			v[i] = fold(v[i], v[i + 8], by128);
		for (int i = 0; i < 4; i++)
			v[i] = fold(v[i], v[i + 4], by64);
		v[0] = fold(v[0], v[2], by32);
		v[1] = fold(v[1], v[3], by32);
		const uint64x2_t last = vreinterpretq_u64_u8(fold(v[0], v[1], by16));
		crc = __crc32d(__crc32d(0, last[0]), last[1]);
	}
	for (; n >= 8; p += 8, n -= 8)
		crc = __crc32d(crc, load64(p));
	while (n--)
		crc = __crc32b(crc, *p++);
	return ~crc;
}

uint32_t pl_crc32_combine(uint32_t a, uint32_t b, uint64_t len_b)
{
	return (uint32_t)crc32_combine(a, b, (z_off_t)len_b);
}

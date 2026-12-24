/* What every part of the engine uses. It is built for Apple silicon only. */
#ifndef PLEAT_COMMON_H
#define PLEAT_COMMON_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "include/CPleat.h"

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int32_t s32;
typedef int64_t s64;

#define likely(x)	__builtin_expect(!!(x), 1)
#define unlikely(x)	__builtin_expect(!!(x), 0)
#define forceinline	inline __attribute__((always_inline))
#define noinline	__attribute__((noinline))
#define MIN(a, b)	((a) <= (b) ? (a) : (b))
#define MAX(a, b)	((a) >= (b) ? (a) : (b))
#define DIV_ROUND_UP(n, d) (((n) + (d) - 1) / (d))
#define BITMASK(n)	(((u64)1 << (n)) - 1)
#define STATIC_ASSERT(x) _Static_assert(x, #x)
#define ASSERT(x)	((void)0)

static forceinline u32 load32(const u8 *p) { u32 v; memcpy(&v, p, 4); return v; }
static forceinline u64 load64(const u8 *p) { u64 v; memcpy(&v, p, 8); return v; }
#endif

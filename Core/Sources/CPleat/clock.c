/*
 * ZIP dates are in local time. The system's own conversion spends 100 KB on reading the
 * time zone, so this looks the offset up in the mapped zone file.
 */
#include <fcntl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "include/CPleat.h"

/* The times when the offset changed, big-endian, then the kind of time each began. */
static const uint8_t *times, *kinds, *offsets;
static uint32_t ntimes, nkinds;

static uint32_t be32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return __builtin_bswap32(v); }
static int64_t be64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return (int64_t)__builtin_bswap64(v); }

/* The size of what follows a header (RFC 8536) whose times take `width` bytes. */
static uint64_t body(const uint8_t *h, unsigned width)
{
	return (uint64_t)be32(h + 32) * (width + 1) + (uint64_t)be32(h + 36) * 6 + be32(h + 40) +
	       (uint64_t)be32(h + 28) * (width + 4) + be32(h + 24) + be32(h + 20);
}

static void open_zone(void)
{
	struct stat info;
	const int fd = getenv("TZ") ? -1 : open("/etc/localtime", O_RDONLY | O_CLOEXEC);

	if (fd < 0)
		return;
	if (!fstat(fd, &info) && info.st_size > 88) {
		const uint64_t size = info.st_size;
		const uint8_t *map = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
		if (map != MAP_FAILED && !memcmp(map, "TZif", 4) && map[4] >= '2') {
			const uint64_t second = 44 + body(map, 4);
			const uint8_t *h = map + second;
			if (second + 44 <= size && !memcmp(h, "TZif", 4) && second + 44 + body(h, 8) <= size) {
				nkinds = be32(h + 36);
				times = h + 44;
				kinds = times + 8ull * be32(h + 32);
				offsets = kinds + be32(h + 32);
				ntimes = be32(h + 32);
			}
		}
	}
	close(fd);
}

/* Seconds east of Greenwich at a moment. */
static int64_t offset_at(int64_t t)
{
	static pthread_once_t once = PTHREAD_ONCE_INIT;

	pthread_once(&once, open_zone);
	if (ntimes && t >= be64(times) && t < be64(times + 8 * (ntimes - 1))) {
		uint32_t low = 0, high = ntimes - 1;
		while (high - low > 1) {
			const uint32_t middle = (low + high) / 2;
			if (be64(times + 8 * middle) <= t)
				low = middle;
			else
				high = middle;
		}
		if (kinds[low] < nkinds)
			return (int32_t)be32(offsets + 6 * kinds[low]);
	}
	/* Outside what the file lists, rules apply that the system knows. */
	const time_t moment = t;
	struct tm parts;
	return localtime_r(&moment, &parts) ? parts.tm_gmtoff : 0;
}

/* Days since 1970 of a date, and back (Howard Hinnant's algorithms). */
static int64_t days_from_date(int64_t y, unsigned m, unsigned d)
{
	y -= m <= 2;
	const int64_t era = (y >= 0 ? y : y - 399) / 400;
	const unsigned yoe = (unsigned)(y - era * 400), doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1;
	return era * 146097 + (int64_t)(yoe * 365 + yoe / 4 - yoe / 100 + doy) - 719468;
}

uint32_t pl_to_dos(int64_t t)
{
	const int64_t local = t + offset_at(t);
	const int64_t days = (local >= 0 ? local : local - 86399) / 86400 + 719468;
	const unsigned second = (unsigned)(local - (days - 719468) * 86400);
	const int64_t era = (days >= 0 ? days : days - 146096) / 146097;
	const unsigned doe = (unsigned)(days - era * 146097);
	const unsigned yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
	const unsigned doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153;
	const unsigned day = doy - (153 * mp + 2) / 5 + 1, month = mp < 10 ? mp + 3 : mp - 9;
	const int64_t year = yoe + era * 400 + (month <= 2);

	if (year < 1980)
		return 0x21u << 16;
	return (uint32_t)(year > 2107 ? 127 : year - 1980) << 25 | month << 21 | day << 16 |
	       second / 3600 << 11 | second / 60 % 60 << 5 | second % 60 / 2;
}

int64_t pl_from_dos(uint32_t dos)
{
	const unsigned month = dos >> 21 & 15, day = dos >> 16 & 31;
	const int64_t local = days_from_date(1980 + (dos >> 25), month ? month : 1, day ? day : 1) * 86400 +
			      (dos >> 11 & 31) * 3600 + (dos >> 5 & 63) * 60 + (dos & 31) * 2;

	return local - offset_at(local - offset_at(local));
}

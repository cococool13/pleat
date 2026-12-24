/*
 * The few things only Foundation knows. Linking it would add half a megabyte of memory
 * to every run, and hardly any run needs it, so it is loaded on first use.
 */
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#include "include/CPleat.h"

extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);

#define SEND(type, ...) ((type (*)(id, SEL, ##__VA_ARGS__))objc_msgSend)

static void *foundation(void)
{
	return dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_LAZY);
}

static id class(const char *name) { return (id)objc_getClass(name); }

static id string(const void *bytes, size_t n, unsigned long encoding)
{
	id made = SEND(id)(class("NSString"), sel_registerName("alloc"));
	made = SEND(id, const void *, unsigned long, unsigned long)
		(made, sel_registerName("initWithBytes:length:encoding:"), bytes, n, encoding);
	return made ? SEND(id)(made, sel_registerName("autorelease")) : NULL;
}

static char *utf8(id string)
{
	const char *text = string ? SEND(const char *)(string, sel_registerName("UTF8String")) : NULL;
	return text ? strdup(text) : NULL;
}

char *pl_compose(const char *text)
{
	if (!foundation())
		return NULL;
	void *pool = objc_autoreleasePoolPush();
	id s = string(text, strlen(text), 4);
	char *out = utf8(s ? SEND(id)(s, sel_registerName("precomposedStringWithCanonicalMapping")) : NULL);
	objc_autoreleasePoolPop(pool);
	return out;
}

char *pl_decode_text(const void *bytes, size_t n, unsigned long encoding)
{
	if (!foundation())
		return NULL;
	void *pool = objc_autoreleasePoolPush();
	char *out = utf8(string(bytes, n, encoding));
	objc_autoreleasePoolPop(pool);
	return out;
}

unsigned long pl_guess_encoding(const void *bytes, size_t n)
{
	/* Shift JIS, GB 18030, Big 5, DOS Japanese, EUC-KR, DOS Russian */
	static const unsigned candidates[] = { 0x0A01, 0x0632, 0x0A03, 0x0420, 0x0940, 0x0419 };
	void *library = foundation();
	unsigned long (*convert)(unsigned) = library ? dlsym(library, "CFStringConvertEncodingToNSStringEncoding") : NULL;

	if (!convert)
		return 0;
	void *pool = objc_autoreleasePoolPush();
	id list = SEND(id)(class("NSMutableArray"), sel_registerName("array"));
	id options = SEND(id)(class("NSMutableDictionary"), sel_registerName("dictionary"));
	for (int i = 0; i < 6; i++) {
		id number = SEND(id, unsigned long)(class("NSNumber"), sel_registerName("numberWithUnsignedLong:"), convert(candidates[i]));
		SEND(void, id)(list, sel_registerName("addObject:"), number);
	}
	id data = SEND(id, const void *, unsigned long)(class("NSData"), sel_registerName("dataWithBytes:length:"), bytes, n);
	id no = SEND(id, signed char)(class("NSNumber"), sel_registerName("numberWithBool:"), 0);
	SEL set = sel_registerName("setObject:forKey:");
	id *suggested = dlsym(library, "NSStringEncodingDetectionSuggestedEncodingsKey");
	id *lossy = dlsym(library, "NSStringEncodingDetectionAllowLossyKey");
	if (suggested && lossy) {
		SEND(void, id, id)(options, set, list, *suggested);
		SEND(void, id, id)(options, set, no, *lossy);
	}
	unsigned long found = SEND(unsigned long, id, id, id *, signed char *)
		(class("NSString"), sel_registerName("stringEncodingForData:encodingOptions:convertedString:usedLossyConversion:"),
		 data, options, NULL, NULL);
	objc_autoreleasePoolPop(pool);
	return found ? found : convert(0x0400);	/* DOS Latin */
}

uint64_t pl_free_space(const char *path)
{
	void *library = foundation();
	id *key = library ? dlsym(library, "NSURLVolumeAvailableCapacityForImportantUsageKey") : NULL;
	uint64_t space = 0;

	if (!key)
		return 0;
	void *pool = objc_autoreleasePoolPush();
	id url = SEND(id, id)(class("NSURL"), sel_registerName("fileURLWithPath:"), string(path, strlen(path), 4)), value = NULL;
	if (SEND(signed char, id *, id, id *)(url, sel_registerName("getResourceValue:forKey:error:"), &value, *key, NULL) && value)
		space = SEND(unsigned long long)(value, sel_registerName("unsignedLongLongValue"));
	objc_autoreleasePoolPop(pool);
	return space;
}

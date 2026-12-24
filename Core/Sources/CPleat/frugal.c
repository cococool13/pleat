/*
 * macOS's malloc sets aside memory for every processor core before a program starts: over
 * 400 KB here. Pleat asks for memory a few times and then never again, so one share is
 * plenty. malloc reads that from the environment, and only at the start.
 */
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <sys/param.h>
#include <unistd.h>
#include "include/CPleat.h"

void pl_be_frugal(char **arguments)
{
	char path[MAXPATHLEN];
	uint32_t size = sizeof(path);

	if (getenv("MallocMaxMagazines") || _NSGetExecutablePath(path, &size))
		return;
	setenv("MallocMaxMagazines", "1", 1);
	setenv("MallocLargeCache", "0", 0);
	execv(path, arguments);
}

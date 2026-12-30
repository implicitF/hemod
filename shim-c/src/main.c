/* hemocc / hemocc++: run the real compiler with exactly the arguments given.
 *
 * Milestone 1: no index exists yet, so every call is passed through.
 *
 * The real compiler comes from HEMOD_REAL_CC or HEMOD_REAL_CXX, by default
 * "clang" or "clang++". A plain name is looked up in PATH, which is how
 * Portage puts ccache in front of the compiler, so ccache keeps working. */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static bool is_program(const char *path)
{
	struct stat st;
	return stat(path, &st) == 0 && S_ISREG(st.st_mode) && access(path, X_OK) == 0;
}

/* True if path is this program, under any name. Running it would loop forever. */
static bool is_self(const char *path)
{
	struct stat self, st;
	return stat("/proc/self/exe", &self) == 0 && stat(path, &st) == 0 &&
	       self.st_dev == st.st_dev && self.st_ino == st.st_ino;
}

/* Like the shell's lookup, but skips this program and empty PATH entries. */
static bool find_in_path(const char *name, char out[PATH_MAX])
{
	const char *p = getenv("PATH");
	while (p && *p) {
		size_t len = strcspn(p, ":");
		int n = len ? snprintf(out, PATH_MAX, "%.*s/%s", (int)len, p, name) : -1;
		if (n > 0 && n < PATH_MAX && is_program(out) && !is_self(out))
			return true;
		p += len;
		p += *p == ':';
	}
	return false;
}

int main(int argc, char **argv)
{
	const char *slash = argc > 0 ? strrchr(argv[0], '/') : NULL;
	const char *me = slash ? slash + 1 : argc > 0 ? argv[0] : "hemocc";
	bool cxx = strcmp(me, "hemocc++") == 0;
	const char *var = cxx ? "HEMOD_REAL_CXX" : "HEMOD_REAL_CC";
	const char *real = getenv(var);
	char found[PATH_MAX];

	if (!cxx && strcmp(me, "hemocc") != 0) {
		fprintf(stderr, "hemocc: called as \"%s\", but it only works as hemocc or hemocc++\n", me);
		return 1;
	}
	if (!real || !*real)
		real = cxx ? "clang++" : "clang";

	if (strchr(real, '/')) {
		if (!is_program(real)) {
			fprintf(stderr, "%s: %s is set to %s, which isn't a program\n", me, var, real);
			return 1;
		}
		if (is_self(real)) {
			fprintf(stderr, "%s: %s points back to %s itself\n", me, var, me);
			return 1;
		}
		if (snprintf(found, sizeof found, "%s", real) >= (int)sizeof found) {
			fprintf(stderr, "%s: %s is too long\n", me, var);
			return 1;
		}
	} else if (!find_in_path(real, found)) {
		fprintf(stderr, "%s: can't find the real compiler \"%s\" in PATH; set %s\n", me, real, var);
		return 1;
	}

	/* Same argv[0] as a shell would pass: clang and ccache both read it. */
	argv[0] = (char *)real;
	execv(found, argv);
	fprintf(stderr, "%s: can't run %s: %s\n", me, found, strerror(errno));
	return 1;
}

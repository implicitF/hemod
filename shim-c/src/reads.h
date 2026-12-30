/* What a compile read, apart from the files in its PCH, as one checksum. A record
 * has it for each compile that was compared, and hemocc++ works it out again after
 * each compile with a PCH. Both must use this code, never a copy of it. */
#ifndef HEMOD_READS_H
#define HEMOD_READS_H
#include <stdbool.h>
#include <stddef.h>

/* The package's work directory. It is called WORK in names and in the contents of the
 * package's own files, because a package is compared in another place than it is
 * installed from. */
struct hemod_work {
	const char *given; /* as hemod-plan got it */
	const char *real;  /* with links resolved */
	const char *now;   /* where its files are now, if that is somewhere else, or NULL */
};

struct hemod_files {
	char **path; /* absolute, without "." and ".." */
	size_t n, room;
};

/* Adds a file, given relative to the directory cwd or not. */
bool hemod_add(struct hemod_files *f, const char *cwd, const char *path);
/* Adds the files in a dependency list that Clang wrote for make. */
bool hemod_add_list(struct hemod_files *f, const char *cwd, const char *list);
void hemod_free(struct hemod_files *f);

/* The checksum of these lines, sorted and without repeats, each with a line break:
 *   "SHA-256 WORK/PATH" for a file in the work directory
 *   "- PATH" for any other. The planner has checked its contents already.
 * Files in pch are left out. Returns the lines, or NULL if a file can't be read. Then
 * failed is its path, if it isn't NULL. */
char *hemod_reads(const struct hemod_files *read, struct hemod_files *pch, const struct hemod_work *w, char sum[65], const char **failed);
#endif

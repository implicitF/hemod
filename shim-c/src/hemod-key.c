/* hemod-key [-C DIR] -- hemocc++ ARGS...
 *
 * Prints "KEY<TAB>SOURCE" for a compile that may use a PCH, and "-<TAB>REASON"
 * for any other. Exits with 0, or with 2 if it couldn't answer at all.
 * This is how the planner gets keys, so it can't disagree with the wrapper. */
#define _GNU_SOURCE
#include "key.h"

#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	struct hemod_key k;
	char cwd[PATH_MAX];
	int i = 1;

	if (i + 1 < argc && strcmp(argv[i], "-C") == 0) {
		if (chdir(argv[i + 1])) {
			perror(argv[i + 1]);
			return 2;
		}
		i += 2;
	}
	if (i + 1 >= argc || strcmp(argv[i], "--") != 0) {
		fprintf(stderr, "usage: hemod-key [-C DIR] -- hemocc++ ARGS...\n");
		return 2;
	}
	i++;
	if (!getcwd(cwd, sizeof cwd)) {
		perror("getcwd");
		return 2;
	}
	hemod_key(argc - i, argv + i, cwd, &k);
	if (k.reason) {
		printf("-\t%s%s", k.reason, k.option ? ": " : "");
		for (const char *c = k.option; c && *c; c++)
			putchar((unsigned char)*c < ' ' ? '?' : *c); /* always one line */
		putchar('\n');
	} else {
		printf("%s\t%s\n", k.key, k.source);
	}
	return ferror(stdout) || fflush(stdout) ? 2 : 0;
}

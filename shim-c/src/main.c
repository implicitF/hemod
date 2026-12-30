/* hemocc / hemocc++: run the real compiler with exactly the arguments given.
 *
 * If HEMOD_DIR has an index that lists this compile, hemocc++ adds the PCH that
 * was built for its key. If the compile then fails, it runs again without the
 * PCH, so a problem with a PCH can never break a build.
 *
 * The real compiler comes from HEMOD_REAL_CC or HEMOD_REAL_CXX, by default
 * "clang" or "clang++". A plain name is looked up in PATH, which is how
 * Portage puts ccache in front of the compiler, so ccache keeps working. Only
 * compiles with a PCH go past it. */
#define _GNU_SOURCE
#include "key.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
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

/* The index is one header line and then "KEY<TAB>SOURCE" lines. It is complete
 * from the moment it exists, and never changes. */
static bool in_index(const char *path, const struct hemod_key *k)
{
	static const char header[] = "hemod-index-1\n";
	char line[PATH_MAX + 80];
	struct stat st;
	bool found = false;
	int n = snprintf(line, sizeof line, "\n%s\t%s\n", k->key, k->source);
	int fd = open(path, O_RDONLY | O_CLOEXEC);

	if (fd < 0)
		return false;
	if (n > 0 && n < (int)sizeof line && fstat(fd, &st) == 0 && st.st_size > 0) {
		char *text = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
		if (text != MAP_FAILED)
			found = (size_t)st.st_size >= sizeof header - 1 && memcmp(text, header, sizeof header - 1) == 0 &&
				memmem(text, (size_t)st.st_size, line, (size_t)n) != NULL;
	}
	close(fd);
	return found;
}

/* The planner runs next to the first build steps and holds a lock on
 * "planning". Wait for it, so which compiles use a PCH doesn't depend on timing.
 * The kernel frees the lock however the planner ends. The alarm is only there so
 * that nothing can hold up a build for good. */
#define LONGEST_WAIT 120 /* seconds */

static void stop_waiting(int sig)
{
	(void)sig;
}

static void wait_for_plan(const char *dir)
{
	char path[PATH_MAX];
	const char *longest = getenv("HEMOD_LONGEST_WAIT"); /* for the tests */
	int fd;

	if (snprintf(path, sizeof path, "%s/planning", dir) >= (int)sizeof path ||
	    (fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)) < 0)
		return;
	if (flock(fd, LOCK_SH | LOCK_NB) != 0) {
		struct sigaction wake = { .sa_handler = stop_waiting }, before; /* no SA_RESTART */
		sigaction(SIGALRM, &wake, &before);
		alarm(longest ? (unsigned)atoi(longest) : LONGEST_WAIT);
		if (flock(fd, LOCK_SH) != 0)
			fprintf(stderr, "hemocc++: hemod-plan takes too long, going on without a PCH\n");
		alarm(0);
		sigaction(SIGALRM, &before, NULL);
	}
	close(fd);
}

/* Finds the PCH for this compile, if there is one. */
static bool find_pch(int argc, char **argv, const char *dir, struct hemod_key *k, char pch[PATH_MAX])
{
	char cwd[PATH_MAX], index[PATH_MAX];

	if (snprintf(index, sizeof index, "%s/index", dir) >= (int)sizeof index || !getcwd(cwd, sizeof cwd))
		return false;
	hemod_key(argc, argv, cwd, k, NULL);
	if (k->reason)
		return false;
	wait_for_plan(dir);
	return in_index(index, k) && snprintf(pch, PATH_MAX, "%s/%s.pch", dir, k->key) < PATH_MAX;
}

/* One line per failed PCH compile, for the build's summary. */
static void note_failure(const char *dir, const char *source, int errors)
{
	char path[PATH_MAX], text[4096] = "", line[PATH_MAX + 600];
	ssize_t got = pread(errors, text, sizeof text - 1, 0);
	const char *error = got > 0 ? strstr(text, "error: ") : NULL;
	int fd, n = snprintf(line, sizeof line, "%s\t%.*s\n", source, error ? (int)strcspn(error, "\n") % 500 : 0, error ? error : "");

	if (n <= 0 || n >= (int)sizeof line || snprintf(path, sizeof path, "%s/failed", dir) >= (int)sizeof path)
		return;
	if ((fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600)) >= 0) {
		if (write(fd, line, (size_t)n) < 0)
			perror("hemocc++: note_failure");
		close(fd);
	}
}

/* Runs the compile with the PCH. Returns only if it has to be done again without it. */
static void compile_with_pch(const char *real, int argc, char **argv, const char *dir, const char *source, char *pch)
{
	char **with = calloc((size_t)argc + 3, sizeof *with), buf[65536];
	int errors = memfd_create("hemocc-errors", MFD_CLOEXEC), status;
	pid_t pid;

	if (!with || errors < 0)
		return;
	memcpy(with, argv, (size_t)argc * sizeof *with);
	with[argc] = (char *)"-include-pch";
	with[argc + 1] = pch;
	if ((pid = fork()) < 0)
		return;
	if (pid == 0) {
		/* A PCH differs in a few bytes each time it is built, so ccache could
		 * never reuse the result and would only fill up. All other compiles,
		 * also the repeat without the PCH, keep using it. */
		setenv("CCACHE_DISABLE", "1", 1);
		unsetenv("CCACHE_NODISABLE"); /* would win over CCACHE_DISABLE */
		if (dup2(errors, STDERR_FILENO) >= 0)
			execv(real, with);
		_exit(127);
	}
	while (waitpid(pid, &status, 0) < 0)
		if (errno != EINTR)
			return;
	if (WIFEXITED(status) && WEXITSTATUS(status) != 0) {
		/* The second run prints the same errors if they aren't about the PCH. */
		note_failure(dir, source, errors);
		return;
	}
	lseek(errors, 0, SEEK_SET);
	for (ssize_t n; (n = read(errors, buf, sizeof buf)) > 0;)
		for (ssize_t done = 0, w; done < n; done += w)
			if ((w = write(STDERR_FILENO, buf + done, (size_t)(n - done))) <= 0)
				break;
	if (WIFSIGNALED(status)) { /* end the same way, for example when out of memory */
		signal(WTERMSIG(status), SIG_DFL);
		raise(WTERMSIG(status));
	}
	exit(WIFEXITED(status) ? 0 : 1);
}

int main(int argc, char **argv)
{
	const char *slash = argc > 0 ? strrchr(argv[0], '/') : NULL;
	const char *me = slash ? slash + 1 : argc > 0 ? argv[0] : "hemocc";
	bool cxx = strcmp(me, "hemocc++") == 0;
	const char *var = cxx ? "HEMOD_REAL_CXX" : "HEMOD_REAL_CC";
	const char *real = getenv(var);
	const char *dir = getenv("HEMOD_DIR");
	char found[PATH_MAX], pch[PATH_MAX];
	struct hemod_key k;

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

	bool hit = cxx && dir && *dir && find_pch(argc, argv, dir, &k, pch);
	/* Same argv[0] as a shell would pass: clang and ccache both read it. */
	argv[0] = (char *)real;
	if (hit)
		compile_with_pch(found, argc, argv, dir, k.source, pch);
	execv(found, argv);
	fprintf(stderr, "%s: can't run %s: %s\n", me, found, strerror(errno));
	return 1;
}

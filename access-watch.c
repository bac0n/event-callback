/*
 * access-watch - print "<file> <epoch.usec>" each time a file is read
 *
 * Output is flushed after every batch of events, and the program exits
 * with status 0 as soon as the reader of its stdout goes away.
 *
 * Build: cc -O2 -Wall -Wextra -o access-watch access-watch.c
 * Usage: access-watch FILE...
 */
#define _GNU_SOURCE
#include <err.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/inotify.h>
#include <time.h>
#include <unistd.h>

struct watch {
	int wd;
	const char *path;
};

static struct watch *find(struct watch *w, int n, int wd)
{
	for (int i = 0; i < n; i++)
		if (w[i].wd == wd)
			return &w[i];
	return NULL;
}

/* Flush stdout; a closed pipe is a normal way to end, not an error. */
static void flush_out(void)
{
	if (fflush(stdout) == 0 && !ferror(stdout))
		return;
	if (errno == EPIPE)
		_exit(0);
	err(1, "stdout");
}

int main(int argc, char **argv)
{
	char buf[64 * 1024]
		__attribute__((aligned(__alignof__(struct inotify_event))));
	int n = 0, active = 0;

	if (argc < 2) {
		fprintf(stderr, "usage: %s FILE...\n", argv[0]);
		return 2;
	}

	struct watch *w = calloc(argc - 1, sizeof(*w));
	if (!w)
		err(1, "calloc");

	int fd = inotify_init1(IN_CLOEXEC);
	if (fd < 0)
		err(1, "inotify_init1");

	for (int i = 1; i < argc; i++) {
		int wd = inotify_add_watch(fd, argv[i], IN_ACCESS);
		if (wd < 0)
			err(1, "%s", argv[i]);
		if (find(w, n, wd))	/* same inode given twice */
			continue;
		w[n++] = (struct watch){ .wd = wd, .path = argv[i] };
		active++;
	}

	/* Get EPIPE from write() instead of being killed. */
	signal(SIGPIPE, SIG_IGN);

	/* events = 0: only POLLERR/POLLHUP, i.e. the pipe reader is gone. */
	struct pollfd pfd[2] = {
		{ .fd = fd, .events = POLLIN },
		{ .fd = STDOUT_FILENO, .events = 0 },
	};

	while (active > 0) {
		struct timespec ts;

		if (poll(pfd, 2, -1) < 0) {
			if (errno == EINTR)
				continue;
			err(1, "poll");
		}
		if (pfd[1].revents & (POLLERR | POLLHUP))
			return 0;
		if (!(pfd[0].revents & POLLIN))
			continue;

		ssize_t len = read(fd, buf, sizeof(buf));

		/* Take the time first, before any other work. */
		clock_gettime(CLOCK_REALTIME, &ts);

		if (len < 0) {
			if (errno == EINTR)
				continue;
			err(1, "read");
		}

		for (char *p = buf; p < buf + len;) {
			const struct inotify_event *ev = (const void *)p;
			p += sizeof(*ev) + ev->len;

			if (ev->mask & IN_Q_OVERFLOW) {
				warnx("queue overflow, events lost");
				continue;
			}

			struct watch *e = find(w, n, ev->wd);
			if (!e)
				continue;

			if (ev->mask & IN_IGNORED) {
				warnx("%s: deleted or unmounted, no longer watched",
				      e->path);
				e->wd = -1;
				active--;
			} else if (ev->mask & IN_ACCESS) {
				printf("%s %lld.%06ld\n", e->path,
				       (long long)ts.tv_sec,
				       ts.tv_nsec / 1000);
			}
		}
		flush_out();
	}

	return 1;
}

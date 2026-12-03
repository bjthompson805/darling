/*
 * inotify on kqueue, for a kernel with Darwin's ABI (FreeBSD with
 * darwin.ko), where FSEventsImpl.m has no Linux inotify. It gives
 * FSEventsImpl.m the inotify it was written against, so the stream logic
 * (delivery, latency, the macOS quirks) stays as it is:
 *
 * - inotify_init1() is a kqueue; each watch is an EVFILT_VNODE watch on an
 *   open descriptor (fflags NOTE_DELETE, WRITE, EXTEND, ATTRIB, LINK,
 *   RENAME and REVOKE, the same values on both systems).
 * - A watched directory keeps a snapshot of its entries (name, inode,
 *   type). When it changes, it is read again and the difference becomes
 *   IN_CREATE, IN_DELETE, or IN_MOVED_FROM + IN_MOVED_TO (same inode under a
 *   new name, in the same directory; a move between directories reads as a
 *   delete and a create).
 * - The regular files of a watched directory have watches of their own, so
 *   a write or an attribute change reports IN_MODIFY / IN_ATTRIB with the
 *   file's name, as inotify does for a directory watch. At most
 *   NI_MAX_FILE_WATCHES per inotify instance (my choice: descriptors are
 *   limited); files beyond that are seen only through their directory.
 * - native_inotify_read() turns pending kevents into inotify_event records,
 *   non-blocking (EAGAIN when there are none), as read() on a non-blocking
 *   inotify descriptor does. The kqueue descriptor is readable when events
 *   are pending, so FSEventsImpl.m's dispatch read source works unchanged.
 */

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <darling/emulation/linux_premigration/ext/sys/inotify.h>

#include "native_inotify.h"

#define	NI_MAX_FILE_WATCHES	1024
#define	NI_VNODE_FFLAGS		(NOTE_DELETE | NOTE_WRITE | NOTE_EXTEND | \
				 NOTE_ATTRIB | NOTE_LINK | NOTE_RENAME | \
				 NOTE_REVOKE)

struct ni_entry {
	char		*name;
	ino_t		ino;
	bool		isdir;
	int		fd;		/* file watch, or -1 */
};

struct ni_watch {
	int		wd;		/* 0: free */
	int		fd;
	bool		isdir;
	char		*path;
	struct ni_entry	*ents;
	size_t		nents;
};

/* kevent udata: a watch, or one of its directory's file entries */
#define	NI_UDATA(wd, idx)	((void *)(uintptr_t)(((uint64_t)(wd) << 32) | \
				    (uint32_t)((idx) + 1)))
#define	NI_UDATA_WD(u)		((int)((uintptr_t)(u) >> 32))
#define	NI_UDATA_IDX(u)		((long)(uint32_t)(uintptr_t)(u) - 1)

struct ni_inst {
	int		kq;
	struct ni_watch	*watches;
	int		nwatches;
	int		nextwd;
	int		nfilewatches;
	uint32_t	cookie;
	char		*pend;		/* records not yet read */
	size_t		pendlen, pendcap;
	struct ni_inst	*next;
};

static pthread_mutex_t ni_lock = PTHREAD_MUTEX_INITIALIZER;
static struct ni_inst *ni_list;

static struct ni_inst *
ni_find(int kq)
{
	struct ni_inst *in;

	for (in = ni_list; in != NULL; in = in->next)
		if (in->kq == kq)
			return (in);
	return (NULL);
}

static struct ni_watch *
ni_watch(struct ni_inst *in, int wd)
{
	int i;

	for (i = 0; i < in->nwatches; i++)
		if (in->watches[i].wd == wd)
			return (&in->watches[i]);
	return (NULL);
}

static int
ni_vnode(struct ni_inst *in, int fd, void *udata, bool add)
{
	struct kevent kev;

	EV_SET(&kev, fd, EVFILT_VNODE, add ? (EV_ADD | EV_CLEAR) : EV_DELETE,
	    NI_VNODE_FFLAGS, 0, udata);
	return (kevent(in->kq, &kev, 1, NULL, 0, NULL));
}

/* Queue one inotify_event record (name may be NULL). */
static void
ni_emit(struct ni_inst *in, int wd, uint32_t mask, uint32_t cookie,
    const char *name)
{
	size_t nlen = name ? strlen(name) + 1 : 0;
	size_t len, rec;
	struct inotify_event ev;

	/* inotify pads the name to keep records aligned */
	len = nlen ? (nlen + sizeof(struct inotify_event) - 1) &
	    ~(sizeof(struct inotify_event) - 1) : 0;
	rec = sizeof(ev) + len;
	if (in->pendlen + rec > in->pendcap) {
		size_t cap = in->pendcap ? in->pendcap * 2 : 4096;
		char *p;

		while (cap < in->pendlen + rec)
			cap *= 2;
		if ((p = realloc(in->pend, cap)) == NULL)
			return;
		in->pend = p;
		in->pendcap = cap;
	}
	ev.wd = wd;
	ev.mask = mask;
	ev.cookie = cookie;
	ev.len = (uint32_t)len;
	memcpy(in->pend + in->pendlen, &ev, sizeof(ev));
	memset(in->pend + in->pendlen + sizeof(ev), 0, len);
	if (nlen)
		memcpy(in->pend + in->pendlen + sizeof(ev), name, nlen);
	in->pendlen += rec;
}

static void
ni_entry_unwatch(struct ni_inst *in, struct ni_entry *e)
{

	if (e->fd >= 0) {
		close(e->fd);		/* also drops its knote */
		e->fd = -1;
		in->nfilewatches--;
	}
}

static void
ni_free_entries(struct ni_inst *in, struct ni_watch *w)
{
	size_t i;

	for (i = 0; i < w->nents; i++) {
		ni_entry_unwatch(in, &w->ents[i]);
		free(w->ents[i].name);
	}
	free(w->ents);
	w->ents = NULL;
	w->nents = 0;
}

/* Read a directory's entries (no "." or ".."). */
static int
ni_scan(const char *path, struct ni_entry **entsp, size_t *np)
{
	struct ni_entry *ents = NULL;
	size_t n = 0, cap = 0;
	struct dirent *de;
	struct stat st;
	DIR *d;
	int dfd;

	if ((d = opendir(path)) == NULL)
		return (-1);
	dfd = dirfd(d);
	while ((de = readdir(d)) != NULL) {
		if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0)
			continue;
		if (n == cap) {
			cap = cap ? cap * 2 : 32;
			ents = realloc(ents, cap * sizeof(*ents));
			if (ents == NULL) {
				closedir(d);
				return (-1);
			}
		}
		ents[n].name = strdup(de->d_name);
		ents[n].ino = de->d_ino;
		ents[n].isdir = de->d_type == DT_DIR;
		if (de->d_type == DT_UNKNOWN &&
		    fstatat(dfd, de->d_name, &st, AT_SYMLINK_NOFOLLOW) == 0)
			ents[n].isdir = S_ISDIR(st.st_mode);
		ents[n].fd = -1;
		n++;
	}
	closedir(d);
	*entsp = ents;
	*np = n;
	return (0);
}

/* Watch a directory entry's file for writes and attribute changes. */
static void
ni_entry_watch(struct ni_inst *in, struct ni_watch *w, size_t idx)
{
	struct ni_entry *e = &w->ents[idx];
	char path[PATH_MAX];
	struct stat st;

	if (e->isdir || e->fd >= 0 || in->nfilewatches >= NI_MAX_FILE_WATCHES)
		return;
	if (snprintf(path, sizeof(path), "%s/%s", w->path, e->name) >=
	    (int)sizeof(path))
		return;
	e->fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
	if (e->fd < 0)
		return;
	if (fstat(e->fd, &st) != 0 || !S_ISREG(st.st_mode) ||
	    ni_vnode(in, e->fd, NI_UDATA(w->wd, idx), true) != 0) {
		close(e->fd);
		e->fd = -1;
		return;
	}
	in->nfilewatches++;
}

static void
ni_watch_files(struct ni_inst *in, struct ni_watch *w)
{
	size_t i;

	for (i = 0; i < w->nents; i++)
		ni_entry_watch(in, w, i);
}

static struct ni_entry *
ni_lookup(struct ni_entry *ents, size_t n, const char *name)
{
	size_t i;

	for (i = 0; i < n; i++)
		if (strcmp(ents[i].name, name) == 0)
			return (&ents[i]);
	return (NULL);
}

/* The directory changed: compare its entries with the snapshot. */
static void
ni_rescan(struct ni_inst *in, struct ni_watch *w)
{
	struct ni_entry *now, *old, *e;
	size_t nnow, i, j;
	uint32_t isdir;

	if (ni_scan(w->path, &now, &nnow) != 0)
		return;
	/* gone: renamed (same inode under a new name) or deleted */
	for (i = 0; i < w->nents; i++) {
		old = &w->ents[i];
		e = ni_lookup(now, nnow, old->name);
		if (e != NULL && e->ino == old->ino)
			continue;
		isdir = old->isdir ? IN_ISDIR : 0;
		for (j = 0; j < nnow; j++)
			if (now[j].ino == old->ino &&
			    ni_lookup(w->ents, w->nents, now[j].name) == NULL)
				break;
		if (j < nnow) {
			in->cookie++;
			ni_emit(in, w->wd, IN_MOVED_FROM | isdir, in->cookie,
			    old->name);
			ni_emit(in, w->wd, IN_MOVED_TO | isdir, in->cookie,
			    now[j].name);
			now[j].fd = old->fd;	/* the file keeps its watch */
			old->fd = -1;
			if (now[j].fd >= 0)
				ni_vnode(in, now[j].fd, NI_UDATA(w->wd, j),
				    true);
		} else
			ni_emit(in, w->wd, IN_DELETE | isdir, 0, old->name);
	}
	/* new names */
	for (j = 0; j < nnow; j++) {
		e = ni_lookup(w->ents, w->nents, now[j].name);
		if (e != NULL && e->ino == now[j].ino)
			continue;
		for (i = 0; i < w->nents; i++)
			if (w->ents[i].ino == now[j].ino &&
			    ni_lookup(now, nnow, w->ents[i].name) == NULL)
				break;
		if (i < w->nents)
			continue;		/* the IN_MOVED_TO above */
		ni_emit(in, w->wd, IN_CREATE | (now[j].isdir ? IN_ISDIR : 0),
		    0, now[j].name);
	}
	/* entries that stay keep their file watch */
	for (j = 0; j < nnow; j++) {
		e = ni_lookup(w->ents, w->nents, now[j].name);
		if (e != NULL && e->ino == now[j].ino && now[j].fd < 0 &&
		    e->fd >= 0) {
			now[j].fd = e->fd;
			e->fd = -1;
			ni_vnode(in, now[j].fd, NI_UDATA(w->wd, j), true);
		}
	}
	ni_free_entries(in, w);
	w->ents = now;
	w->nents = nnow;
	ni_watch_files(in, w);
}

static void
ni_remove(struct ni_inst *in, struct ni_watch *w)
{

	ni_free_entries(in, w);
	if (w->fd >= 0)
		close(w->fd);
	free(w->path);
	memset(w, 0, sizeof(*w));
	w->fd = -1;
}

static void
ni_event(struct ni_inst *in, const struct kevent *kev)
{
	struct ni_watch *w = ni_watch(in, NI_UDATA_WD(kev->udata));
	long idx = NI_UDATA_IDX(kev->udata);
	uint32_t fl = kev->fflags;

	if (w == NULL)
		return;
	if (idx >= 0) {			/* a file in a watched directory */
		if ((size_t)idx >= w->nents || w->ents[idx].fd != (int)kev->ident)
			return;
		if (fl & (NOTE_WRITE | NOTE_EXTEND))
			ni_emit(in, w->wd, IN_MODIFY, 0, w->ents[idx].name);
		if (fl & (NOTE_ATTRIB | NOTE_LINK))
			ni_emit(in, w->wd, IN_ATTRIB, 0, w->ents[idx].name);
		if (fl & (NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE))
			ni_rescan(in, w);
		return;
	}
	if (w->isdir && (fl & (NOTE_WRITE | NOTE_EXTEND | NOTE_LINK)))
		ni_rescan(in, w);
	else if (!w->isdir && (fl & (NOTE_WRITE | NOTE_EXTEND)))
		ni_emit(in, w->wd, IN_MODIFY, 0, NULL);
	if (fl & NOTE_ATTRIB)
		ni_emit(in, w->wd, IN_ATTRIB | (w->isdir ? IN_ISDIR : 0), 0,
		    NULL);
	if (fl & NOTE_RENAME)
		ni_emit(in, w->wd, IN_MOVE_SELF, 0, NULL);
	if (fl & (NOTE_DELETE | NOTE_REVOKE)) {
		ni_emit(in, w->wd, IN_DELETE_SELF, 0, NULL);
		ni_emit(in, w->wd, IN_IGNORED, 0, NULL);
		ni_remove(in, w);
	}
}

int
__linux_inotify_init1(int flags)
{
	struct ni_inst *in;

	(void)flags;			/* the read is always non-blocking */
	if ((in = calloc(1, sizeof(*in))) == NULL)
		return (-1);
	if ((in->kq = kqueue()) < 0) {
		free(in);
		return (-1);
	}
	pthread_mutex_lock(&ni_lock);
	in->next = ni_list;
	ni_list = in;
	pthread_mutex_unlock(&ni_lock);
	return (in->kq);
}

int
__linux_inotify_init(void)
{

	return (__linux_inotify_init1(0));
}

int
__linux_inotify_add_watch(int kq, const char *path, uint32_t mask)
{
	struct ni_inst *in;
	struct ni_watch *w;
	struct stat st;
	int fd, i, wd = -1, oflags;

	oflags = O_RDONLY | O_NONBLOCK | O_CLOEXEC;
	if (mask & IN_DONT_FOLLOW)
		oflags |= O_NOFOLLOW;
	if ((fd = open(path, oflags)) < 0)
		return (-1);
	if (fstat(fd, &st) != 0 ||
	    ((mask & IN_ONLYDIR) && !S_ISDIR(st.st_mode))) {
		close(fd);
		errno = ENOTDIR;
		return (-1);
	}
	pthread_mutex_lock(&ni_lock);
	if ((in = ni_find(kq)) == NULL) {
		pthread_mutex_unlock(&ni_lock);
		close(fd);
		errno = EINVAL;
		return (-1);
	}
	for (i = 0; i < in->nwatches; i++)
		if (in->watches[i].wd == 0)
			break;
	if (i == in->nwatches) {
		w = realloc(in->watches, (i + 1) * sizeof(*w));
		if (w == NULL)
			goto fail;
		in->watches = w;
		in->nwatches++;
	}
	w = &in->watches[i];
	memset(w, 0, sizeof(*w));
	w->wd = ++in->nextwd;
	w->fd = fd;
	w->isdir = S_ISDIR(st.st_mode);
	w->path = strdup(path);
	if (w->isdir)
		ni_scan(path, &w->ents, &w->nents);
	if (ni_vnode(in, fd, NI_UDATA(w->wd, -1), true) != 0) {
		ni_remove(in, w);
		goto fail;
	}
	if (w->isdir)
		ni_watch_files(in, w);
	wd = w->wd;
	pthread_mutex_unlock(&ni_lock);
	return (wd);
fail:
	pthread_mutex_unlock(&ni_lock);
	close(fd);
	return (-1);
}

int
__linux_inotify_rm_watch(int kq, int wd)
{
	struct ni_inst *in;
	struct ni_watch *w;

	pthread_mutex_lock(&ni_lock);
	if ((in = ni_find(kq)) == NULL || (w = ni_watch(in, wd)) == NULL) {
		pthread_mutex_unlock(&ni_lock);
		errno = EINVAL;
		return (-1);
	}
	ni_remove(in, w);
	pthread_mutex_unlock(&ni_lock);
	return (0);
}

ssize_t
native_inotify_read(int kq, void *buf, size_t size)
{
	static const struct timespec zero = { 0, 0 };
	struct kevent kevs[32];
	struct ni_inst *in;
	size_t take, rec;
	ssize_t ret;
	int i, n;

	pthread_mutex_lock(&ni_lock);
	if ((in = ni_find(kq)) == NULL) {
		pthread_mutex_unlock(&ni_lock);
		errno = EBADF;
		return (-1);
	}
	while ((n = kevent(kq, NULL, 0, kevs, 32, &zero)) > 0)
		for (i = 0; i < n; i++)
			ni_event(in, &kevs[i]);
	/* whole records only, as inotify's read() */
	take = 0;
	while (take < in->pendlen) {
		const struct inotify_event *ev =
		    (const struct inotify_event *)(in->pend + take);

		rec = sizeof(*ev) + ev->len;
		if (take + rec > size)
			break;
		take += rec;
	}
	if (take == 0) {
		ret = -1;
		errno = in->pendlen ? EINVAL : EAGAIN;
	} else {
		memcpy(buf, in->pend, take);
		memmove(in->pend, in->pend + take, in->pendlen - take);
		in->pendlen -= take;
		ret = (ssize_t)take;
	}
	pthread_mutex_unlock(&ni_lock);
	return (ret);
}

void
native_inotify_close(int kq)
{
	struct ni_inst **pp, *in;
	int i;

	pthread_mutex_lock(&ni_lock);
	for (pp = &ni_list; (in = *pp) != NULL; pp = &in->next)
		if (in->kq == kq)
			break;
	if (in != NULL) {
		*pp = in->next;
		for (i = 0; i < in->nwatches; i++)
			if (in->watches[i].wd != 0)
				ni_remove(in, &in->watches[i]);
		free(in->watches);
		free(in->pend);
		free(in);
	}
	pthread_mutex_unlock(&ni_lock);
	close(kq);
}

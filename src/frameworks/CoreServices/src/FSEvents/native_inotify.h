/*
 * inotify on kqueue for a kernel with Darwin's ABI (native_inotify.c).
 * inotify_init1/add_watch/rm_watch keep their names from Darling's
 * inotify.h; reading and closing the descriptor go through these.
 */
#ifndef NATIVE_INOTIFY_H
#define NATIVE_INOTIFY_H

#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

ssize_t native_inotify_read(int fd, void *buf, size_t size);
void native_inotify_close(int fd);

#ifdef __cplusplus
}
#endif

#endif /* NATIVE_INOTIFY_H */

/* Helpers for HurdProbe.hs: a Unix socketpair, a monotonic clock, and
   fcntl record locks.  Plain POSIX; no platform conditionals. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

int probe_socketpair(int fds[2]) {
  return socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
}

long probe_monotonic_ns(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return -1;
  return (long)ts.tv_sec * 1000000000L + ts.tv_nsec;
}

/* Take an exclusive record lock and keep the fd open for the life of the
   process (the probe intentionally never unlocks).  0 on success. */
int probe_lock_hold(const char *path) {
  int fd = open(path, O_RDWR | O_CREAT, 0600);
  if (fd < 0) return -1;
  struct flock lock;
  memset(&lock, 0, sizeof lock);
  lock.l_type = F_WRLCK;
  lock.l_whence = SEEK_SET;
  while (fcntl(fd, F_SETLKW, &lock) < 0) {
    if (errno != EINTR) { close(fd); return -1; }
  }
  return 0; /* fd intentionally leaked: the lock must stay held */
}

/* 0 = lock acquired, 1 = refused (would block), -1 = other error. */
int probe_lock_try(const char *path) {
  int fd = open(path, O_RDWR | O_CREAT, 0600);
  if (fd < 0) return -1;
  struct flock lock;
  memset(&lock, 0, sizeof lock);
  lock.l_type = F_WRLCK;
  lock.l_whence = SEEK_SET;
  int rc = fcntl(fd, F_SETLK, &lock);
  if (rc == 0) { close(fd); return 0; }
  int saved = errno;
  close(fd);
  return (saved == EACCES || saved == EAGAIN) ? 1 : -1;
}

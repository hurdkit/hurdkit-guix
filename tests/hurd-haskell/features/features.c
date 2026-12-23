/* The C halves of the feature checks. */
#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

/* How the last blocking call ended: 0 with what it waited for, 1 cut short
   by a signal, 2 another error.  Kept here because the caller may get an
   exception instead of the result. */
static _Atomic int rc_outcome = -1;

int rc_last_outcome(void) { return atomic_load(&rc_outcome); }
void rc_reset_outcome(void) { atomic_store(&rc_outcome, -1); }

static int rc_end(int outcome)
{
  atomic_store(&rc_outcome, outcome);
  return outcome;
}

int rc_block_read(int fd)
{
  char c;
  if (read(fd, &c, 1) == 1)
    return rc_end(0);
  return rc_end(errno == EINTR ? 1 : 2);
}

int rc_block_sleep(int seconds)
{
  struct timespec t = { seconds, 0 };
  if (nanosleep(&t, 0) == 0)
    return rc_end(0);
  return rc_end(errno == EINTR ? 1 : 2);
}

/* The calling thread's CPUs among the first 64, or errno. */
int rc_affinity(unsigned long long *mask)
{
  cpu_set_t set;
  if (sched_getaffinity(0, sizeof set, &set) != 0)
    return errno;
  *mask = 0;
  for (int i = 0; i < 64; i++)
    if (CPU_ISSET(i, &set))
      *mask |= 1ULL << i;
  return 0;
}

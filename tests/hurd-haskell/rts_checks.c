/* Helpers for TickerEintr.hs and RtsChecks.hs.  Plain POSIX; no platform
   conditionals. */
#define _XOPEN_SOURCE 700
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

static long rc_now_us(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000000L + ts.tv_nsec / 1000;
}

/* Sleep ms milliseconds once, in nanosleep (kind 0) or poll (kind 1),
   without restarting.  Returns 0 or errno, and the time spent in the call
   in *slept_us. */
int rc_sleep_once(int kind, int ms, long *slept_us)
{
  long start = rc_now_us();
  int err = 0;
  if (kind == 0) {
    struct timespec req = { ms / 1000, (ms % 1000) * 1000000L };
    if (nanosleep(&req, 0) != 0)
      err = errno;
  } else if (poll(0, 0, ms) < 0) {
    err = errno;
  }
  *slept_us = rc_now_us() - start;
  return err;
}

/* One side of a barrier of n threads that spins without ever yielding: with
   a CPU each, a round takes well under a microsecond; sharing one, a round
   waits for the kernel to preempt the spinner.  Gives up after deadline_ms
   and returns the number of rounds completed. */
static _Atomic long rc_round[64];

long rc_spin_barrier(int id, int n, long rounds, int deadline_ms)
{
  long start = rc_now_us();
  for (long r = 1; r <= rounds; r++) {
    atomic_store(&rc_round[id], r);
    for (int other = 0; other < n; other++) {
      unsigned long spins = 0;
      while (atomic_load(&rc_round[other]) < r)
        if ((++spins & 0xffff) == 0
            && rc_now_us() - start > deadline_ms * 1000L)
          return r - 1;
    }
  }
  return rounds;
}

/* The same barrier between n plain threads: what the system can do without
   the Haskell runtime.  Returns the rounds the slowest thread completed, or
   -1. */
struct rc_plain {
  pthread_t thread;
  int id, n, deadline_ms;
  long rounds, done;
};

static void *rc_plain_thread(void *arg)
{
  struct rc_plain *p = arg;
  p->done = rc_spin_barrier(p->id, p->n, p->rounds, p->deadline_ms);
  return 0;
}

long rc_plain_barrier(int n, long rounds, int deadline_ms)
{
  struct rc_plain p[64];
  long done = rounds;
  if (n > 64)
    return -1;
  for (int i = 0; i < n; i++)
    atomic_store(&rc_round[i], 0);
  for (int i = 0; i < n; i++) {
    p[i] = (struct rc_plain) { .id = i, .n = n, .rounds = rounds,
                               .deadline_ms = deadline_ms };
    if (pthread_create(&p[i].thread, 0, rc_plain_thread, &p[i]) != 0)
      return -1;
  }
  for (int i = 0; i < n; i++) {
    pthread_join(p[i].thread, 0);
    if (p[i].done < done)
      done = p[i].done;
  }
  for (int i = 0; i < n; i++)
    atomic_store(&rc_round[i], 0);
  return done;
}

static void rc_nap(int ms)
{
  struct timespec req = { ms / 1000, (ms % 1000) * 1000000L };
  nanosleep(&req, 0);
}

/* A flag one Haskell thread sets while another waits for it inside a
   foreign call. */
static _Atomic int rc_flag;

void rc_set_flag(void)
{
  atomic_store(&rc_flag, 1);
}

int rc_wait_flag(int deadline_ms)
{
  long start = rc_now_us();
  while (!atomic_load(&rc_flag)) {
    if (rc_now_us() - start > deadline_ms * 1000L)
      return 0;
    rc_nap(1);
  }
  return 1;
}

/* A thread outside the Haskell runtime that sends this process a signal and
   waits for the Haskell handler to call rc_ack, count times over. */
static _Atomic int rc_acks;
static _Atomic int rc_pinged = -1;
static int rc_ping_signal, rc_ping_count, rc_ping_wait_ms;

void rc_ack(void)
{
  atomic_fetch_add(&rc_acks, 1);
}

static void *rc_pinger(void *arg)
{
  sigset_t block;
  int done = 0;
  (void) arg;
  sigemptyset(&block);
  sigaddset(&block, rc_ping_signal);
  pthread_sigmask(SIG_BLOCK, &block, 0);
  for (; done < rc_ping_count; done++) {
    if (kill(getpid(), rc_ping_signal) != 0)
      break;
    long start = rc_now_us();
    while (atomic_load(&rc_acks) <= done
           && rc_now_us() - start <= rc_ping_wait_ms * 1000L)
      rc_nap(1);
    if (atomic_load(&rc_acks) <= done)
      break;
  }
  atomic_store(&rc_pinged, done);
  return 0;
}

int rc_start_pinger(int sig, int count, int wait_ms)
{
  pthread_t thread;
  rc_ping_signal = sig;
  rc_ping_count = count;
  rc_ping_wait_ms = wait_ms;
  int err = pthread_create(&thread, 0, rc_pinger, 0);
  if (err == 0)
    pthread_detach(thread);
  return err;
}

/* -1 while the pinger runs, then the number of signals acknowledged. */
int rc_pinger_result(void)
{
  return atomic_load(&rc_pinged);
}

/* Processor time of the whole process so far, user and system, all threads. */
long rc_cpu_us(void)
{
  struct rusage use;
  if (getrusage(RUSAGE_SELF, &use) != 0)
    return -1;
  return (use.ru_utime.tv_sec + use.ru_stime.tv_sec) * 1000000L
         + use.ru_utime.tv_usec + use.ru_stime.tv_usec;
}

/* Whether poll reports a number which is no descriptor.  */
int rc_poll_reports_closed(void)
{
    int ends[2];
    struct pollfd closed = { .events = POLLIN };

    if (pipe(ends) != 0)
        return 0;
    close(ends[0]);
    close(ends[1]);
    closed.fd = ends[0];
    return poll(&closed, 1, 0) == 1 && (closed.revents & POLLNVAL) != 0;
}

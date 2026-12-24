/* Helpers for WaitChurn.hs: progress counters, a watchdog outside the
   Haskell runtime, and memory mapped and unmapped. */
#define _DEFAULT_SOURCE
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define KINDS 6
static const char *const names[KINDS] =
  { "mvar", "stm", "call", "large", "map", "gc" };
static _Atomic long counts[KINDS];
static _Atomic int finished;
static int stall_seconds;

void wc_count(int kind)
{
  atomic_fetch_add_explicit(&counts[kind], 1, memory_order_relaxed);
}

long wc_total(int kind)
{
  return atomic_load(&counts[kind]);
}

void wc_nap(int ms)
{
  struct timespec req = { ms / 1000, (ms % 1000) * 1000000L };
  nanosleep(&req, 0);
}

static char *map_touched(size_t bytes)
{
  char *p = mmap(0, bytes, PROT_READ | PROT_WRITE,
                 MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
  if (p == MAP_FAILED)
    return 0;
  for (size_t i = 0; i < bytes; i += 4096)
    p[i] = 1;
  return p;
}

/* Map, write and unmap.  0 or errno. */
int wc_remap(size_t bytes)
{
  char *p = map_touched(bytes);
  if (p == 0 || munmap(p, bytes) != 0)
    return errno;
  return 0;
}

/* Memory written once and held, to leave the system short of it. */
int wc_ballast(size_t mib)
{
  return mib == 0 || map_touched(mib << 20) ? 0 : errno;
}

/* The machine's free memory, so that a run that eats it shows. */
long wc_free_mib(void)
{
  return sysconf(_SC_AVPHYS_PAGES) / (1024 * 1024 / sysconf(_SC_PAGESIZE));
}

/* The watchdog formats its own lines: it takes no lock and allocates
   nothing, so it can speak while everything else stands still. */
static char line[512];
static size_t used;

static void add(const char *s)
{
  while (*s && used < sizeof line)
    line[used++] = *s++;
}

static void add_number(long n)
{
  char digits[24];
  int i = sizeof digits;
  digits[--i] = 0;
  do
    digits[--i] = '0' + n % 10;
  while ((n /= 10) > 0);
  add(digits + i);
}

static void say(long at, const char *what, const char *kind)
{
  used = 0;
  add(what);
  add(kind);
  add(" at-s=");
  add_number(at);
  for (int k = 0; k < KINDS; k++) {
    add(" ");
    add(names[k]);
    add("=");
    add_number(atomic_load(&counts[k]));
  }
  add(" free-mib=");
  add_number(wc_free_mib());
  add("\n");
  if (write(1, line, used) < 0)
    return;
}

static void *watchdog(void *arg)
{
  long last[KINDS] = { 0 };
  int still[KINDS] = { 0 };
  sigset_t all;
  (void) arg;
  sigfillset(&all);
  pthread_sigmask(SIG_BLOCK, &all, 0);
  for (long at = 1; !atomic_load(&finished); at++) {
    wc_nap(1000);
    for (int k = 0; k < KINDS; k++) {
      long now = atomic_load(&counts[k]);
      still[k] = now == last[k] ? still[k] + 1 : 0;
      last[k] = now;
      if (still[k] >= stall_seconds && !atomic_load(&finished)) {
        say(at, "RTS threaded wait-churn FAIL stopped: ", names[k]);
        _exit(3);
      }
    }
    if (at % 10 == 0)
      say(at, "  progress", "");
  }
  return 0;
}

/* Start the watchdog; it ends the program when a counter has not moved for
   seconds. */
int wc_watch(int seconds)
{
  pthread_t thread;
  stall_seconds = seconds;
  int err = pthread_create(&thread, 0, watchdog, 0);
  if (err == 0)
    pthread_detach(thread);
  return err;
}

void wc_finish(void)
{
  atomic_store(&finished, 1);
}

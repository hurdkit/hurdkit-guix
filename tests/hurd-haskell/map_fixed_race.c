/* Reproducer: does mmap(MAP_FIXED) replace a mapping in one step?
 *
 * GHC's runtime reserves one range and commits parts of it with
 * mmap(MAP_FIXED).  POSIX replaces what is mapped there at once.  A C
 * library that unmaps first and maps second leaves a hole in between, in
 * which another thread's mmap (a malloc arena, a thread stack) can land:
 * then the replacing mmap fails, or the owner of the range later maps over
 * the other thread's memory.
 *
 * One thread maps over the slots of a reserved range in a loop; others map
 * and unmap anonymous memory of the slot size and smaller.  It counts the
 * replacements that failed and the addresses inside the reserved range that
 * another thread was given.  Both must be none.
 *
 * Build: cc -O2 -pthread -o map_fixed_race map_fixed_race.c
 * With -DWITH_MPROTECT the slots are committed and released by changing
 * their protection instead, which leaves no hole.  With -DUNMAP_FIRST on
 * Linux the replacement is made in two steps, to see that the program
 * notices.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define SLOT (1UL << 20)
#define SLOTS 64
#define RANGE (SLOT * SLOTS)
#define OTHERS 3
#define KEPT 32
#define SECONDS 20
#define ENOUGH 100

static char *range;
static atomic_int stop, first_error;
static atomic_long replaced, failed, intruded, others_mapped;

static void replace(char *at, int prot, int flags)
{
  flags |= MAP_ANON | MAP_PRIVATE;
#ifdef WITH_MPROTECT
  if (mprotect(at, SLOT, prot) != 0) {
#else
# ifdef UNMAP_FIRST
  munmap(at, SLOT);
  flags |= MAP_FIXED_NOREPLACE;
# else
  flags |= MAP_FIXED;
# endif
  if (mmap(at, SLOT, prot, flags, -1, 0) == MAP_FAILED) {
#endif
    int none = 0;
    atomic_compare_exchange_strong(&first_error, &none, errno);
    atomic_fetch_add(&failed, 1);
  } else
    atomic_fetch_add(&replaced, 1);
}

static void *replacer(void *arg)
{
  (void) arg;
  for (size_t i = 0; !atomic_load(&stop); i++) {
    char *at = range + (i % SLOTS) * SLOT;
    replace(at, PROT_READ | PROT_WRITE, 0);
    replace(at, PROT_NONE, MAP_NORESERVE);
  }
  return 0;
}

static void *other(void *arg)
{
  static const size_t sizes[] = { SLOT, SLOT / 2, SLOT, SLOT / 4 };
  char *kept[KEPT] = { 0 };
  size_t size_of[KEPT] = { 0 };

  for (uintptr_t i = (uintptr_t) arg; !atomic_load(&stop); i++) {
    unsigned k = i % KEPT;
    if (kept[k] != NULL)
      munmap(kept[k], size_of[k]);
    kept[k] = NULL;
    size_t size = sizes[i % 4];
    char *p = mmap(NULL, size, PROT_READ | PROT_WRITE,
                   MAP_ANON | MAP_PRIVATE, -1, 0);
    if (p == MAP_FAILED)
      continue;
    atomic_fetch_add(&others_mapped, 1);
    if (p < range + RANGE && p + size > range) {
      /* leave it alone: touching or unmapping it would change the range */
      atomic_fetch_add(&intruded, 1);
      continue;
    }
    p[0] = 1;
    kept[k] = p;
    size_of[k] = size;
  }
  return 0;
}

int main(void)
{
  /* Linux searches downwards, so a hole in a range it placed by itself is
     found first.  GNU Mach takes the first hole in the address space that
     fits, or else the smallest one: there the range goes low and the free
     space below it is filled. */
  void *hint = NULL;
#ifdef __GNU__
  hint = (void *) 0x20000000;
#endif
  range = mmap(hint, RANGE, PROT_NONE,
               MAP_NORESERVE | MAP_ANON | MAP_PRIVATE, -1, 0);
  if (range == MAP_FAILED) {
    printf("RTS c map-fixed-race FAIL cannot reserve: %s\n", strerror(errno));
    return 1;
  }
#ifdef __GNU__
  for (int i = 0; i < 4096; i++) {
    char *p = mmap(NULL, SLOT / 4, PROT_NONE,
                   MAP_NORESERVE | MAP_ANON | MAP_PRIVATE, -1, 0);
    if (p == MAP_FAILED || p > range)
      break;
  }
#endif

  pthread_t threads[OTHERS + 1];
  int started = 0;
  if (pthread_create(&threads[started], 0, replacer, 0) == 0)
    started++;
  for (uintptr_t i = 0; i < OTHERS; i++)
    if (pthread_create(&threads[started], 0, other, (void *) (i * 7)) == 0)
      started++;

  struct timespec begin, now, nap = { 0, 100000000 };
  clock_gettime(CLOCK_MONOTONIC, &begin);
  do {
    nanosleep(&nap, 0);
    clock_gettime(CLOCK_MONOTONIC, &now);
  } while (now.tv_sec - begin.tv_sec < SECONDS
           && atomic_load(&failed) + atomic_load(&intruded) < ENOUGH);
  atomic_store(&stop, 1);
  for (int i = 0; i < started; i++)
    pthread_join(threads[i], 0);

  long bad = atomic_load(&failed), taken = atomic_load(&intruded);
  int ok = started == OTHERS + 1 && atomic_load(&replaced) > 0
           && atomic_load(&others_mapped) > 0 && bad == 0 && taken == 0;
  printf("RTS c map-fixed-race %s replaced=%ld failed=%ld intruded=%ld"
         " others-mapped=%ld seconds=%ld cpus=%ld range=%p%s%s\n",
         ok ? "PASS" : "FAIL", atomic_load(&replaced), bad, taken,
         atomic_load(&others_mapped), (long) (now.tv_sec - begin.tv_sec),
         sysconf(_SC_NPROCESSORS_ONLN), (void *) range,
         bad ? " first-error=" : "",
         bad ? strerror(atomic_load(&first_error)) : "");
  return ok ? 0 : 1;
}

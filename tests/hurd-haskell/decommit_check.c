/* Reproducer: can a program give freed memory back to the system and keep
 * its addresses?
 *
 * GHC's runtime (rts/posix/OSMem.c, "large address space") reserves one range
 * with mmap(PROT_NONE, MAP_NORESERVE), commits parts of it with
 * mmap(MAP_FIXED, PROT_READ|PROT_WRITE), releases them after a collection
 * with madvise(MADV_FREE), falling back to madvise(MADV_DONTNEED), and
 * commits them again with mmap(MAP_FIXED) before reuse.  This program makes
 * the same calls and reads its resident size from /proc/self/statm after
 * each.  It then tries the other way to release: fresh PROT_NONE memory
 * mapped over the range.
 *
 * The verdict is about madvise(MADV_DONTNEED): without it a long-running
 * Haskell program keeps its peak memory.  MADV_FREE, where it exists, only
 * marks the pages, so its resident size is reported and not judged.
 *
 * With the argument "partial" it releases the middle of a committed region
 * by mapping PROT_NONE memory over it, and with "recommit" it commits the
 * middle again while it is still committed, as the runtime does when nothing
 * was released.  On the Hurd both are judged by the machine's free memory:
 * pages can leave the process and stay allocated, which the resident size
 * does not show.
 *
 * Build: cc -O2 -o decommit_check decommit_check.c
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define MIB (1024L * 1024L)
#define RESERVED (256 * MIB)
#define USED (128 * MIB)
#define REGION (512 * MIB)

static long resident_mib(void)
{
  long size, resident;
  FILE *f = fopen("/proc/self/statm", "r");
  if (f == NULL)
    return -1;
  int n = fscanf(f, "%ld %ld", &size, &resident);
  fclose(f);
  return n == 2 ? resident * (sysconf(_SC_PAGESIZE) / 1024) / 1024 : -1;
}

static long free_mib(void)
{
  long pages = sysconf(_SC_AVPHYS_PAGES);
  return pages < 0 ? -1 : pages / (MIB / sysconf(_SC_PAGESIZE));
}

/* One attempt: commit a region, map new memory with protection PROT over
   its middle, write to it if it can be written, and report by how much the
   free memory rose and the resident size fell. */
static int over_middle(int prot, long *rose, long *fell)
{
  int anon = MAP_ANON | MAP_PRIVATE;
  int flags = MAP_FIXED | anon | (prot == PROT_NONE ? MAP_NORESERVE : 0);
  char *at = mmap(NULL, REGION, PROT_NONE, MAP_NORESERVE | anon, -1, 0);
  if (at == MAP_FAILED
      || mmap(at, REGION, PROT_READ | PROT_WRITE, MAP_FIXED | anon, -1, 0)
         == MAP_FAILED)
    return -1;
  memset(at, 1, REGION);
  long free_before = free_mib(), resident_before = resident_mib();
  if (mmap(at + REGION / 4, REGION / 2, prot, flags, -1, 0) == MAP_FAILED)
    return -1;
  if (prot & PROT_WRITE)
    memset(at + REGION / 4, 2, REGION / 2);
  *rose = free_mib() - free_before;
  *fell = resident_before - resident_mib();
  return free_before < 0 || munmap(at, REGION) != 0 ? -1 : 0;
}

/* Mapping over part of a committed region, as releasing and reusing heap
   blocks does.  On Linux the pages of private memory that leave the process
   are free.  On GNU Mach they can leave it and stay allocated, so there the
   machine's free memory is the measure; others use memory at the same time,
   so the best of three attempts counts.  The check passes when the measure
   is at least WANTED MiB. */
static int partial(const char *name, int prot, long wanted)
{
  long best = 0, fell = 0, measure = 0;
  for (int attempt = 0; attempt < 3; attempt++) {
    long rose;
    if (over_middle(prot, &rose, &fell) != 0) {
      printf("RTS c %s FAIL cannot measure: %s\n", name, strerror(errno));
      return 1;
    }
    printf("  attempt %d: free memory rose %ld MiB, resident fell %ld MiB\n",
           attempt + 1, rose, fell);
    if (attempt == 0 || rose > best)
      best = rose;
#ifdef __GNU__
    measure = best;
#else
    measure = fell;
#endif
    if (measure >= wanted)
      break;
  }
  printf("RTS c %s %s part-mib=%ld free-memory-rose-mib=%ld"
         " resident-fell-mib=%ld judged-by=%s\n",
         name, measure >= wanted ? "PASS" : "FAIL", REGION / 2 / MIB, best,
         fell,
#ifdef __GNU__
         "free-memory"
#else
         "resident-size"
#endif
         );
  return measure >= wanted ? 0 : 1;
}

static void step(const char *what, int failed, int error)
{
  printf("  %-24s %s, resident %ld MiB\n", what,
         failed ? strerror(error) : "ok", resident_mib());
}

static int commit(char *at)
{
  if (mmap(at, USED, PROT_READ | PROT_WRITE,
           MAP_FIXED | MAP_ANON | MAP_PRIVATE, -1, 0) == MAP_FAILED)
    return -1;
  memset(at, 1, USED);
  return 0;
}

int main(int argc, char **argv)
{
  /* released: at least three quarters of the part; reused: at most a
     quarter of it more than before */
  if (argc > 1 && strcmp(argv[1], "partial") == 0)
    return partial("partial-release", PROT_NONE, REGION / 2 / MIB * 3 / 4);
  if (argc > 1 && strcmp(argv[1], "recommit") == 0)
    return partial("recommit", PROT_READ | PROT_WRITE, -REGION / 2 / MIB / 4);
  char *at = mmap(NULL, RESERVED, PROT_NONE,
                  MAP_NORESERVE | MAP_ANON | MAP_PRIVATE, -1, 0);
  if (at == MAP_FAILED) {
    printf("RTS c memory-return FAIL cannot reserve: %s\n", strerror(errno));
    return 1;
  }
  step("reserve", 0, 0);
  long before = resident_mib();
  if (commit(at) != 0) {
    printf("RTS c memory-return FAIL cannot commit: %s\n", strerror(errno));
    return 1;
  }
  step("commit and touch", 0, 0);
  long used = resident_mib();

#ifdef MADV_FREE
  int r = madvise(at, USED, MADV_FREE);
  step("madvise(MADV_FREE)", r != 0, errno);
#else
  printf("  madvise(MADV_FREE)       not defined\n");
#endif
  int d = madvise(at, USED, MADV_DONTNEED);
  int error = d != 0 ? errno : 0;
  step("madvise(MADV_DONTNEED)", d != 0, error);
  long after = resident_mib();

  int c = commit(at);
  step("commit again", c != 0, errno);
  void *m = mmap(at, USED, PROT_NONE,
                 MAP_FIXED | MAP_NORESERVE | MAP_ANON | MAP_PRIVATE, -1, 0);
  step("map PROT_NONE over it", m == MAP_FAILED, errno);
  long remapped = resident_mib();
  int zeroed = 0;
  if (mmap(at, USED, PROT_READ | PROT_WRITE,
           MAP_FIXED | MAP_ANON | MAP_PRIVATE, -1, 0) != MAP_FAILED)
    zeroed = at[0] == 0 && at[USED - 1] == 0;

  /* released: at least three quarters of what the commit added */
  int measured = before >= 0 && used - before >= USED / MIB * 3 / 4;
  int released = measured && used - after >= USED / MIB * 3 / 4;
  int by_remap = measured && used - remapped >= USED / MIB * 3 / 4;
  printf("RTS c memory-return %s madvise=%s remap-releases=%s"
         " recommit-zeroed=%s measured=%s\n",
         released ? "PASS" : "FAIL",
         d != 0 ? strerror(error) : released ? "releases" : "keeps",
         by_remap ? "yes" : "no", zeroed ? "yes" : "no",
         measured ? "yes" : "no");
  return released ? 0 : 1;
}

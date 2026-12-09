/* Stage HS-9 stage-3b reproducer: does madvise() work on this system?
 *
 * GHC's RTS (rts/posix/OSMem.c, osDecommitMemory) calls
 * madvise(addr, size, MADV_FREE) first and madvise(addr, size,
 * MADV_DONTNEED) second to hand freed heap pages back to the OS, and
 * prints "unable to decommit memory" when either fails with an errno
 * other than the handled cases.  On GNU/Hurd every GHC-built program
 * prints that line (seen at link time by ghc itself and at exit by the
 * probe in the Debian guest, boot13).
 *
 * This program isolates the fault below GHC: it mmaps a private
 * anonymous region, touches it, then calls madvise with each advice
 * the RTS uses and reports the result and errno for each.  It also
 * reads back a page after MADV_DONTNEED to show whether the advice had
 * its documented effect (zero-filled on Linux) or was a no-op.
 *
 * Expected on Linux: all advices return 0; the page reads back zeroed
 * after MADV_DONTNEED.  Expected on GNU/Hurd (glibc's stub madvise
 * returns ENOSYS): every call returns -1 with errno ENOSYS (38,
 * "Function not implemented") — exactly the RTS message's strerror.
 *
 * Build: cc -O2 -o madvise_probe madvise_probe.c
 * Exit status: 0 always (it is a probe, not a test); the verdict is
 * in the printed lines, one per advice.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static void probe(const char *name, int advice)
{
    long ps = sysconf(_SC_PAGESIZE);
    char *p = mmap(NULL, 2 * (size_t)ps, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) {
        printf("MADVISE %s FAIL mmap errno=%d (%s)\n", name, errno,
               strerror(errno));
        return;
    }
    p[0] = 42;
    p[(size_t)ps] = 7;
    errno = 0;
    int r = madvise(p, (size_t)ps, advice);
    int e = errno;
    unsigned char after = (unsigned char)p[0];
    printf("MADVISE %s %s errno=%d (%s) first-byte-after=%u\n", name,
           r == 0 ? "PASS" : "FAIL", r == 0 ? 0 : e,
           r == 0 ? "ok" : strerror(e), after);
    munmap(p, 2 * (size_t)ps);
}

int main(void)
{
    printf("MADVISE-BEGIN pagesize=%ld\n", sysconf(_SC_PAGESIZE));
#ifdef MADV_DONTNEED
    probe("MADV_DONTNEED", MADV_DONTNEED);
#else
    printf("MADVISE MADV_DONTNEED FAIL not-defined\n");
#endif
#ifdef MADV_FREE
    probe("MADV_FREE", MADV_FREE);
#else
    printf("MADVISE MADV_FREE FAIL not-defined\n");
#endif
#ifdef MADV_WILLNEED
    probe("MADV_WILLNEED", MADV_WILLNEED);
#endif
#ifdef MADV_DONTNEED
    /* The exact RTS sequence: MADV_FREE failing (non-EINVAL) prints
       once, then MADV_DONTNEED failing prints again.  On Hurd both
       fail ENOSYS, hence two lines per decommit — matching boot13's
       repeated pairs. */
    probe("MADV_DONTNEED-again", MADV_DONTNEED);
#endif
    printf("MADVISE-DONE\n");
    return 0;
}

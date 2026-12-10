/* Guest check for the Mach per-task VM size limit and
 * RLIMIT_AS: print both, then try to reserve more address
 * space than this guest has RAM.  Exit 0 when the reservation
 * succeeds, 1 when it fails.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <mach.h>
#include <mach/gnumach.h>
#include <errno.h>

int main(void)
{
    vm_size_t cur = 0, max = 0;
    kern_return_t kr = __vm_get_size_limit(mach_task_self(), &cur, &max);
    printf("LIMITS vm_get_size_limit kr=%d cur=%llu max=%llu\n", (int)kr,
           (unsigned long long)cur, (unsigned long long)max);

    struct rlimit rl;
    if (getrlimit(RLIMIT_AS, &rl) == 0)
        printf("LIMITS RLIMIT_AS cur=%llu max=%llu\n",
               (unsigned long long)rl.rlim_cur,
               (unsigned long long)rl.rlim_max);

    size_t want = (size_t)3 << 30;
    void *p = mmap(NULL, want, PROT_NONE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) {
        printf("LIMITS reserve-3GiB FAIL errno=%d (%s)\n",
               errno, strerror(errno));
        return 1;
    }
    printf("LIMITS reserve-3GiB ok at %p\n", p);
    munmap(p, want);
    return 0;
}

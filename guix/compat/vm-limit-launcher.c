/* vm-limit-launcher LIMIT PROG [ARG...]
 *
 * Raise this task's GNU Mach virtual-memory size limit and
 * RLIMIT_AS to LIMIT bytes, then exec PROG with the remaining
 * arguments.
 *
 * GNU Mach caps every user task's committed address space at
 * the physical memory size by default (vm/vm_map.c:
 * size_cur_limit = size_max_limit = vm_page_mem_size());
 * mappings whose max protection is not VM_PROT_NONE count
 * against it.  A program that reserves large address ranges
 * (the GHC runtime reserves 2/3 of RLIMIT_AS) therefore needs
 * the limit raised first.  Raising it takes the host
 * privileged port (vm_set_size_limit); only root gets one.
 * glibc's setrlimit(RLIMIT_AS) on the Hurd only stores the
 * value - it never calls vm_set_size_limit - and the exec'd
 * program does not see it: it keeps the default RLIMIT_AS.
 * The Mach raise is the fix.  A consumer that sizes a heap
 * reservation from RLIMIT_AS (the GHC runtime reserves 2/3
 * of it) therefore reserves against the default, and that
 * fits under the raised Mach limit.
 *
 * LIMIT is a byte count, with an optional K/M/G suffix
 * (powers of 1024).  The limit is only ever raised: if it is
 * already at least LIMIT, the Mach call is skipped.
 * Exits non-zero, printing the kern_return_t, when the Mach
 * call fails.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/resource.h>
#include <mach.h>
#include <mach/gnumach.h>
#include <hurd.h>

static int parse_limit(const char *s, unsigned long long *out)
{
    char *end = NULL;
    unsigned long long v = strtoull(s, &end, 0);
    if (end == s)
        return -1;
    unsigned long long mult = 1;
    if (*end) {
        if (end[1] != '\0')
            return -1;
        switch (*end) {
        case 'K': case 'k': mult = 1ULL << 10; break;
        case 'M': case 'm': mult = 1ULL << 20; break;
        case 'G': case 'g': mult = 1ULL << 30; break;
        default: return -1;
        }
    }
    if (v == 0 || v > ~0ULL / mult)
        return -1;              /* zero, or the multiply overflows */
    *out = v * mult;
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr,
                "usage: vm-limit-launcher LIMIT PROG [ARG...]\n"
                "  LIMIT: bytes, optionally suffixed K/M/G\n");
        return 2;
    }
    unsigned long long limit = 0;
    if (parse_limit(argv[1], &limit) != 0) {
        fprintf(stderr, "vm-limit-launcher: bad LIMIT '%s'\n", argv[1]);
        return 2;
    }

    /* Mach per-task limit: raise only. */
    vm_size_t cur = 0, max = 0;
    kern_return_t kr = __vm_get_size_limit(mach_task_self(), &cur, &max);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "vm-limit-launcher: vm_get_size_limit kr=%d\n",
                (int)kr);
        return 1;
    }
    if (limit > (unsigned long long)cur) {
        mach_port_t host_priv = MACH_PORT_NULL, dev_master = MACH_PORT_NULL;
        kr = get_privileged_ports(&host_priv, &dev_master);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr,
                    "vm-limit-launcher: get_privileged_ports kr=%d\n",
                    (int)kr);
            return 1;
        }
        /* Raise only: never lower the max either. */
        vm_size_t new_max = limit > (unsigned long long)max
                            ? (vm_size_t)limit : max;
        kr = vm_set_size_limit(host_priv, mach_task_self(),
                               (vm_size_t)limit, new_max);
        if (kr != KERN_SUCCESS) {
            fprintf(stderr,
                    "vm-limit-launcher: vm_set_size_limit(%llu) kr=%d\n",
                    limit, (int)kr);
            return 1;
        }
    }

    /* RLIMIT_AS up to the same value (raise only).  On the Hurd
     * the exec'd program does not see this value (see the header
     * comment); the call is kept so the raise is complete if
     * rlimits ever cross exec. */
    struct rlimit rl;
    if (getrlimit(RLIMIT_AS, &rl) != 0) {
        perror("vm-limit-launcher: getrlimit(RLIMIT_AS)");
        return 1;
    }
    if (rl.rlim_cur < (rlim_t)limit || rl.rlim_max < (rlim_t)limit) {
        if (rl.rlim_cur < (rlim_t)limit)
            rl.rlim_cur = (rlim_t)limit;
        if (rl.rlim_max < (rlim_t)limit)
            rl.rlim_max = (rlim_t)limit;
        if (setrlimit(RLIMIT_AS, &rl) != 0) {
            perror("vm-limit-launcher: setrlimit(RLIMIT_AS)");
            return 1;
        }
    }

    execvp(argv[2], &argv[2]);
    perror("vm-limit-launcher: execvp");
    return 1;
}

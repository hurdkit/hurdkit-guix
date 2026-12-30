#include <HsFFI.h>
#include <errno.h>
#include <stddef.h>
#include <sys/mman.h>

/* Two views of the same regular file. Map again after changing the page
   protection so the final read uses a distinct address. */
int rc_views(int fd, int private_view)
{
    size_t size = 65536;
    unsigned char *a, *b;
    int result = 0;
    a = mmap(NULL, size, PROT_READ | PROT_WRITE,
             private_view ? MAP_PRIVATE : MAP_SHARED, fd, 0);
    if (a == MAP_FAILED)
        return -errno;
    a[0] = 17;
    a[size - 1] = 25;
    if (mprotect(a, size, PROT_READ) || msync(a, size, MS_SYNC)) {
        result = -errno;
    } else {
        b = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
        if (b == MAP_FAILED) {
            result = -errno;
        } else {
            result = b[0] + b[size - 1];
            if (munmap(b, size))
                result = -errno;
        }
    }
    if (munmap(a, size))
        result = -errno;
    return result;
}

void rc_release(HsStablePtr *items, int count)
{
    hs_lock_stable_ptr_table();
    for (int i = 0; i < count; ++i)
        hs_free_stable_ptr_unsafe(items[i]);
    hs_unlock_stable_ptr_table();
}

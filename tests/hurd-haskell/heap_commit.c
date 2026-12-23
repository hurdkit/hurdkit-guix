/* The C side of HeapCommit.hs.
 *
 * Mapper threads stand for any other thread of a program which maps memory:
 * each maps a megabyte, keeps it only if it lies inside the runtime's heap
 * reservation, and unmaps it otherwise.  On GNU Mach a new mapping takes the
 * first free range which fits, else the smallest one, so hc_fill_below_heap
 * fills the free ranges under the heap first: the smallest range for a
 * megabyte is then one the runtime leaves inside its heap.
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef __GNU__
#include <mach.h>
#endif
#if defined(__x86_64__) || defined(__i386__)
#include <cpuid.h>
#endif

#define MIB ((size_t) 1 << 20)
/* Where the runtime reserves its heap by default.  The reservation's end is
   read from the kernel on GNU Mach, and taken to be a terabyte elsewhere.  */
#define HEAP ((uintptr_t) 0x4200000000)
static uintptr_t heap_end = HEAP + ((uintptr_t) 1 << 40);
#define MAPPERS 4

static atomic_int stop;
static atomic_long intruded, mapped;
static pthread_t mappers[MAPPERS];
static int started;

/* The processors this program's threads have run on, by APIC id.  The number
   of processors of the system says nothing about which of them a program
   gets.  */
static atomic_char on_cpu[256];

void hc_note_cpu(void)
{
#if defined(__x86_64__) || defined(__i386__)
  unsigned a, b, c, d;
  __cpuid(1, a, b, c, d);
  atomic_store(&on_cpu[b >> 24], 1);
#endif
}

int hc_cpus_seen(void)
{
  int i, seen = 0;
  for (i = 0; i < 256; i++)
    seen += atomic_load(&on_cpu[i]);
  return seen;
}

long hc_free_mib(void)
{
  long pages = sysconf(_SC_AVPHYS_PAGES);
  return pages < 0 ? -1 : pages / (long) (MIB / sysconf(_SC_PAGESIZE));
}

#ifdef __GNU__
/* The mapped range which contains `at', or the next one: 0, or -1 if there is
   none.  */
static int region_from(uintptr_t at, uintptr_t *start, uintptr_t *end)
{
  vm_address_t address = at;
  vm_size_t size;
  vm_prot_t protection, max_protection;
  vm_inherit_t inheritance;
  boolean_t shared;
  mach_port_t name = MACH_PORT_NULL;
  vm_offset_t offset;

  if (vm_region(mach_task_self(), &address, &size, &protection,
                &max_protection, &inheritance, &shared, &name, &offset))
    return -1;
  if (MACH_PORT_VALID(name))
    mach_port_deallocate(mach_task_self(), name);
  *start = address;
  *end = address + size;
  return 0;
}
#endif

/* The number of ranges filled, or -1.  */
int hc_fill_below_heap(void)
{
  int filled = 0;
#ifdef __GNU__
  uintptr_t at, start, end;

  /* the reservation: what is mapped without a gap from the heap's start */
  if (region_from(HEAP, &start, &end) || start > HEAP)
    return -1;
  do
    heap_end = end;
  while (!region_from(heap_end, &start, &end) && start == heap_end);

  for (at = 0x10000; at < HEAP; at = end) {
    if (region_from(at, &start, &end))
      return -1;
    if (start > HEAP)
      start = HEAP;
    if (start > at && start - at >= MIB) {
      if (mmap((void *) at, start - at, PROT_NONE,
               MAP_NORESERVE | MAP_ANON | MAP_PRIVATE, -1, 0) != (void *) at)
        return -1;
      filled++;
    }
  }
#endif
  return filled;
}

static void *mapper(void *arg)
{
  (void) arg;
  while (!atomic_load(&stop)) {
    hc_note_cpu();
    char *p = mmap(NULL, MIB, PROT_READ | PROT_WRITE,
                   MAP_ANON | MAP_PRIVATE, -1, 0);
    if (p == MAP_FAILED)
      continue;
    atomic_fetch_add(&mapped, 1);
    if ((uintptr_t) p >= HEAP && (uintptr_t) p < heap_end)
      atomic_fetch_add(&intruded, 1);   /* leave it there */
    else
      munmap(p, MIB);
  }
  return NULL;
}

int hc_start_mappers(int n)
{
  while (started < n && started < MAPPERS
         && pthread_create(&mappers[started], NULL, mapper, NULL) == 0)
    started++;
  return started;
}

long hc_stop_mappers(long *mappings)
{
  atomic_store(&stop, 1);
  while (started > 0)
    pthread_join(mappers[--started], NULL);
  *mappings = atomic_load(&mapped);
  return atomic_load(&intruded);
}

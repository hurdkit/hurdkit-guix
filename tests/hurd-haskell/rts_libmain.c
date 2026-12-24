/* A C program that starts the Haskell runtime, calls into a Haskell shared
   library from several of its own threads at once, and stops it again.  It
   allows all runtime options: with hs_init, +RTS -N above the number of
   processors is refused, and the check also has to run on one. */
#include <Rts.h>
#include <pthread.h>
#include <stdio.h>

#include "RtsLib_stub.h"

#define THREADS 4
#define CALLS 20

static void *caller(void *arg)
{
  long good = 0;
  (void) arg;
  for (int i = 0; i < CALLS; i++)
    good += rc_lib_sum(100) == 5050;
  return (void *) good;
}

int main(int argc, char **argv)
{
  pthread_t threads[THREADS];
  long good = 0;
  int created = 0;

  RtsConfig config = defaultRtsConfig;
  config.rts_opts_enabled = RtsOptsAll;
  hs_init_ghc(&argc, &argv, config);
  for (; created < THREADS; created++)
    if (pthread_create(&threads[created], 0, caller, 0) != 0)
      break;
  for (int i = 0; i < created; i++) {
    void *result = 0;
    if (pthread_join(threads[i], &result) == 0)
      good += (long) result;
  }
  hs_exit();
  int ok = good == THREADS * CALLS;
  printf("RTS threaded shared-library %s calls=%ld/%d\n",
         ok ? "PASS" : "FAIL", good, THREADS * CALLS);
  return ok ? 0 : 1;
}

/* A C program which starts and stops the Haskell runtime itself.

     init-check c-callers|init-twice|reinit [mutant]

   c-callers: eight C threads call into Haskell at once, which calls back
   into C, which calls Haskell again.  init-twice: hs_init counts, so the
   runtime stays up until the second hs_exit.  reinit: starting it again
   after that is refused with a message, not a crash. */
#include <Rts.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#include "InitLib_stub.h"

#define THREADS 8
#define CALLS 200

static int mutant;

static void start(int *argc, char ***argv)
{
  RtsConfig conf = defaultRtsConfig;
  conf.rts_opts_enabled = RtsOptsAll;
  conf.rts_opts = "-N4";
  hs_init_ghc(argc, argv, conf);
}

static HsInt32 again(HsInt32 n) { return rc_threads(n); }

static void *caller(void *arg)
{
  long id = (long) arg;
  long good = 0;
  for (int k = 0; k < CALLS; k++) {
    int n = 20 + (int) ((id + k) % 30);
    int want = n * (n + 1) / 2 + n;
    if (mutant && id == 3 && k == 100)
      want++;
    good += rc_through_c(n, (HsFunPtr) again) == want;
  }
  return (void *) good;
}

static int verdict(const char *name, int ok, const char *detail)
{
  printf("RTS threaded %s %s %s\n", name, ok ? "PASS" : "FAIL", detail);
  return ok ? 0 : 1;
}

static int c_callers(int argc, char **argv)
{
  pthread_t threads[THREADS];
  long good = 0;
  char detail[64];

  start(&argc, &argv);
  for (long i = 0; i < THREADS; i++)
    if (pthread_create(&threads[i], 0, caller, (void *) i) != 0)
      return verdict("c-callers", 0, "pthread_create failed");
  for (int i = 0; i < THREADS; i++) {
    void *result = 0;
    pthread_join(threads[i], &result);
    good += (long) result;
  }
  hs_exit();
  snprintf(detail, sizeof detail, "calls=%ld/%d", good, THREADS * CALLS);
  return verdict("c-callers", good == THREADS * CALLS, detail);
}

/* In a child: the broken case takes the runtime down under its caller. */
static int init_twice(int argc, char **argv)
{
  fflush(stdout);
  pid_t pid = fork();
  if (pid == 0) {
    start(&argc, &argv);
    if (!mutant)
      hs_init(&argc, &argv);
    int first = rc_threads(100) == 5050;
    hs_exit();
    int second = rc_threads(100) == 5050;
    hs_exit();
    _exit(first && second ? 0 : 1);
  }
  int status = 0;
  if (pid < 0 || waitpid(pid, &status, 0) != pid)
    return verdict("init-twice", 0, "no child");
  char detail[96];
  snprintf(detail, sizeof detail,
           "status=%d, called before and after the first hs_exit", status);
  return verdict("init-twice", WIFEXITED(status) && WEXITSTATUS(status) == 0,
                 detail);
}

static int reinit(int argc, char **argv)
{
  int fds[2];
  if (pipe(fds) != 0)
    return verdict("reinit", 0, "pipe failed");
  fflush(stdout);
  pid_t pid = fork();
  if (pid == 0) {
    dup2(fds[1], 2);
    close(fds[0]);
    start(&argc, &argv);
    if (!mutant)
      hs_exit();
    start(&argc, &argv);
    _exit(0);
  }
  close(fds[1]);
  char said[512] = "";
  size_t have = 0;
  ssize_t n;
  while (have < sizeof said - 1
         && (n = read(fds[0], said + have, sizeof said - 1 - have)) > 0)
    have += n;
  int status = 0;
  if (pid < 0 || waitpid(pid, &status, 0) != pid)
    return verdict("reinit", 0, "no child");
  int ok = WIFEXITED(status) && WEXITSTATUS(status) == 1
    && strstr(said, "reinitializing the RTS after shutdown") != 0;
  char detail[128];
  snprintf(detail, sizeof detail, "status=%d message=%s", status,
           ok ? "refused" : "missing");
  return verdict("reinit", ok, detail);
}

int main(int argc, char **argv)
{
  if (argc < 2) {
    fprintf(stderr, "usage: init-check c-callers|init-twice|reinit [mutant]\n");
    return 2;
  }
  const char *name = argv[1];
  mutant = argc > 2 && strcmp(argv[2], "mutant") == 0;
  alarm(60);
  int runtime_argc = 1;
  if (strcmp(name, "c-callers") == 0)
    return c_callers(runtime_argc, argv);
  if (strcmp(name, "init-twice") == 0)
    return init_twice(runtime_argc, argv);
  if (strcmp(name, "reinit") == 0)
    return reinit(runtime_argc, argv);
  return 2;
}

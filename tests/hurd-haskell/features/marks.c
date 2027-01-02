/* Marks.hs: hold the thread of the non-moving collector where another
   thread can get in its way, as if it had lost its processor there.

   At the end of a mark that thread looks whether the program is ending, reads
   the clock with a lock held, and then stops all capabilities.  If another
   thread is stopping them already, it waits on a condition variable until that
   is over.  The runtime in this program calls the functions below for that.
   It reads the clock at the beginning of a mark as well.

   With RC_HOLD_START=MILLISECONDS that thread begins to run later.  */

#define _GNU_SOURCE
#include "Rts.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int after_clock, before_wait;    /* milliseconds */
static int reading = 2;                 /* of the clock, in a mark */
static atomic_int armed, held, busy;
static _Thread_local int collector, counting, reads, hold;

static void rest(int ms)
{
    struct timespec t = { ms / 1000, ms % 1000 * 1000000L };
    nanosleep(&t, NULL);
}

/* The runtime gives each new thread its name before the thread does anything
   else.  */
int pthread_setname_np(pthread_t thread, const char *name)
{
    static int (*_Atomic next)(pthread_t, const char *);
    const char *ms = getenv("RC_HOLD_START");

    if (!next)
        next = (int (*)(pthread_t, const char *))
            dlsym(RTLD_NEXT, "pthread_setname_np");
    if (strcmp(name, "nonmoving-mark") == 0) {
        collector = 1;
        if (ms)
            rest(atoi(ms));
    }
    return next(thread, name);
}

int clock_gettime(clockid_t clock, struct timespec *t)
{
    static int (*_Atomic next)(clockid_t, struct timespec *);

    if (!next)
        next = (int (*)(clockid_t, struct timespec *))
            dlsym(RTLD_NEXT, "clock_gettime");
    if (counting && !held && clock == CLOCK_MONOTONIC && ++reads == reading)
        hold = 1;
    return next(clock, t);
}

/* Other threads need the lock, so hold the thread when it has given it back. */
int pthread_mutex_unlock(pthread_mutex_t *mutex)
{
    static int (*_Atomic next)(pthread_mutex_t *);
    int err;

    if (!next)
        next = (int (*)(pthread_mutex_t *))
            dlsym(RTLD_NEXT, "pthread_mutex_unlock");
    err = next(mutex);
    if (hold) {
        hold = 0;
        held = 1;
        rest(after_clock);
    }
    return err;
}

int pthread_cond_wait(pthread_cond_t *cond, pthread_mutex_t *mutex)
{
    static int (*_Atomic next)(pthread_cond_t *, pthread_mutex_t *);
    int err;

    if (!next)
        next = (int (*)(pthread_cond_t *, pthread_mutex_t *))
            dlsym(RTLD_NEXT, "pthread_cond_wait");
    if (collector && held)
        rest(before_wait);
    err = next(cond, mutex);
    /* That thread has waited for a request to mark.  A mark that had begun
       before rc_hold_collector does not count.  */
    if (collector && !held) {
        counting = armed;
        reads = 0;
    }
    return err;
}

/* Called by the main thread.  The program is not to stand for ever.  */
void rc_hold_collector(int clock_ms, int wait_ms)
{
    after_clock = clock_ms;
    before_wait = wait_ms;
    alarm(20);
    armed = 1;
}

/* The same, at the beginning of a mark.  */
void rc_hold_mark(int ms)
{
    reading = 1;
    rc_hold_collector(ms, 0);
}

/* Is the collector's thread held?  Wait for it, but not for long.  */
int rc_collector_held(void)
{
    for (int i = 0; i < 10 && !held; i++)
        rest(10);
    return held;
}

/* Keep the capability of the caller, which has to be an unsafe call.  */
void rc_keep_capability(int ms)
{
    busy = 1;
    rest(ms);
}

int rc_capability_kept(void)
{
    for (int i = 0; i < 1000 && !busy; i++)
        rest(10);
    return busy;
}

/* Called by a safe call: stop and resume the whole runtime.  */
int rc_pause_often(int times, int resume)
{
    for (int i = 0; i < times; i++) {
        PauseToken *token = rts_pause();
        if (resume)
            rts_resume(token);
        usleep(200);
    }
    return times;
}

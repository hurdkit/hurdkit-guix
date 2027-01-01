/* Stops.hs: a thread which is not one of Haskell's pauses and resumes the
   runtime again and again.  */

#include "Rts.h"
#include <pthread.h>
#include <unistd.h>

static pthread_t thread;
static volatile int stop;

static void *pause_again(void *unused)
{
    while (!stop) {
        rts_resume(rts_pause());
        usleep(50);
    }
    return unused;
}

void rc_pause_again(void)
{
    pthread_create(&thread, NULL, pause_again, NULL);
}

/* Called by a safe call: that thread may have to wait for the caller.  */
void rc_pause_no_more(void)
{
    stop = 1;
    pthread_join(thread, NULL);
}

/* A finalizer.  At the end of the program it is called when the runtime has
   taken all capabilities for good.  If that thread waits for them now, then it
   waits until the process is gone.  If not, it may not call rts_pause any more,
   and has to see that before there is no runtime.  */
void rc_pause_finalizer(void *unused)
{
    (void) unused;
    stop = 1;
    usleep(1000);
}

/* Called by an unsafe call: keep the capability of the caller.  */
void rc_keep_for_ever(void)
{
    for (;;)
        pause();
}

static void *too_late(void *unused)
{
    static const char text[] = "a child has not ended\n";

    sleep(10);
    if (write(1, text, sizeof text - 1) < 0)
        _exit(2);
    _exit(1);
    return unused;
}

static void watch(void)
{
    pthread_t watcher;
    pthread_create(&watcher, NULL, too_late, NULL);
}

/* From now on each child ends after ten seconds at the latest, and says so.
   Its runtime may not get as far as to run any Haskell code.  */
void rc_watch_children(void)
{
    pthread_atfork(NULL, NULL, watch);
}

#include "Rts.h"
#include <pthread.h>

struct census {
    StgWord64 target;
    StgPtr root;
    int seen;
};

static void see_thread(void *arg, StgTSO *tso)
{
    struct census *s = arg;
    if (rts_getThreadId((StgPtr)tso) == s->target)
        s->seen |= 1;
}

static void see_root(void *arg, StgClosure *root)
{
    struct census *s = arg;
    if ((StgPtr)root == s->root)
        s->seen |= 2;
}

/* Called by a safe foreign call. The addresses are valid only until resume. */
int rc_census(StgWord64 target, HsStablePtr ref, int omit_roots)
{
    PauseToken *token = rts_pause();
    struct census s = { target, deRefStablePtr(ref), 0 };
    rts_listThreads(see_thread, &s);
    if (!omit_roots)
        rts_listMiscRoots(see_root, &s);
    rts_resume(token);
    return s.seen;
}

struct exchange {
    ThreadLocalKey key;
    Mutex mutex;
    Condition changed;
    int ready, proceed, ok;
};

static void *worker(void *arg)
{
    struct exchange *e = arg;
    int marker;
    setThreadLocalVar(&e->key, &marker);
    OS_ACQUIRE_LOCK(&e->mutex);
    e->ready = 1;
    signalCondition(&e->changed);
    while (!e->proceed)
        timedWaitCondition(&e->changed, &e->mutex, SecondsToTime(1));
    e->ok = getThreadLocalVar(&e->key) == &marker;
    setThreadLocalVar(&e->key, NULL);
    OS_RELEASE_LOCK(&e->mutex);
    return NULL;
}

int rc_exchange(int broken)
{
    struct exchange e = {0};
    OSThreadId child;
    initMutex(&e.mutex);
    initCondition(&e.changed);
    newThreadLocalKey(&e.key);
    setThreadLocalVar(&e.key, &e);
    int err = createAttachedOSThread(&child, "exchange", worker, &e);
    if (!err) {
        OS_ACQUIRE_LOCK(&e.mutex);
        while (!e.ready)
            waitCondition(&e.changed, &e.mutex);
        if (broken)
            setThreadLocalVar(&e.key, NULL);
        e.proceed = 1;
        signalCondition(&e.changed);
        OS_RELEASE_LOCK(&e.mutex);
        joinOSThread(child);
        if (!e.ok || getThreadLocalVar(&e.key) != &e)
            err = -1;
    }
    freeThreadLocalKey(&e.key);
    closeCondition(&e.changed);
    closeMutex(&e.mutex);
    return err;
}

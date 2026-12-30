/* Check the callbacks made to an embedding program, including eventlog
   shutdown. The writer may run on several threads. */
#include <Rts.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

static atomic_int defaults, exits, collections, starts, headers, flushes, stops;

static void set_defaults(void) { ++defaults; }
static void at_exit(void) { ++exits; }
static void collection(const struct GCDetails_ *details)
{
    if (details != NULL)
        ++collections;
}
static void start(void) { ++starts; }
static void flush(void) { ++flushes; }
static void stop(void) { ++stops; }
static bool write_events(void *data, size_t size)
{
    if (size >= 4 && !memcmp(data, "hdrb", 4))
        ++headers;
    return true;
}
static const EventLogWriter writer = {start, write_events, flush, stop};

int main(int argc, char **argv)
{
    if (argc < 2 || strcmp(argv[1], "embed-hooks"))
        return 2;
    int broken = argc > 2 && !strcmp(argv[2], "mutant");
    int initial = argc;
    RtsConfig conf = defaultRtsConfig;
    conf.rts_opts_enabled = RtsOptsAll;
    conf.eventlog_writer = &writer;
    conf.defaultsHook = set_defaults;
    conf.onExitHook = at_exit;
    if (!broken)
        conf.gcDoneHook = collection;
    hs_init_ghc(&argc, &argv, conf);
    int full = 0, prog = 0;
    char **args, **orig;
    getProgArgv(&prog, &args);
    getFullProgArgv(&full, &orig);
    int options = prog == 2 + broken && full == initial && full > prog
        && !strcmp(args[1], "embed-hooks") && !strcmp(orig[prog], "+RTS");
    int running = rts_isThreaded() && rts_isTracing()
        && eventLogStatus() == EVENTLOG_RUNNING;
    performBlockingMajorGC();
    flushEventLog(NULL);
    hs_exit_nowait();
    int ok = options && running && defaults == 1 && exits == 1
        && collections > 0 && starts == 1 && headers == 1 && flushes > 0 && stops == 1;
    printf("RTS threaded embed-hooks %s args,active,defaults,exit,gc,start,header,flush,stop: "
           "got %d,%d,%d,%d,%d,%d,%d,%d,%d expected 1,1,1,1,>0,1,1,>0,1\n",
           ok ? "PASS" : "FAIL", options, running, (int)defaults, (int)exits,
           (int)collections, (int)starts, (int)headers, (int)flushes, (int)stops);
    return ok ? 0 : 1;
}

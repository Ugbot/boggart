/* obsring.h -- always-on observation rings, one per thread (BSWARM-94).
 *
 * Any thread (the main Lua thread, every lworker thread) can record a small
 * observation -- a log line, a metric, a span edge -- without waiting on
 * anything slow. Each thread writes into its OWN bounded ring, allocated on
 * first use and found again through a thread-local pointer. The journal writer
 * thread (jwriter.c) drains every ring into the `obs` table off the emitting
 * thread's path; obs.drain() lets the main thread pull them instead when there
 * is no journal writer (no store, tests).
 *
 * A full ring drops its OLDEST record and counts the drop: an observer that
 * has fallen behind should lose stale history, not stall the thread it is
 * observing, and the newest records are the ones that explain what happened.
 * This is the opposite policy to the journal, which blocks rather than lose a
 * durable row.
 */
#ifndef BOGGART_OBSRING_H
#define BOGGART_OBSRING_H

#include <stdint.h>

#define OBS_KIND_MAX 16
#define OBS_NAME_MAX 64
#define OBS_TEXT_MAX 192
#define OBS_THREAD_MAX 32

/* A plain-old-data record: copied in and out by value, so nothing in a ring
 * owns heap memory and dropping one is just overwriting it. */
typedef struct {
  uint64_t seq;               /* per-ring, from 1; a gap is a drop */
  int64_t ts_ms;              /* wall clock, ms */
  double value;
  int has_value;
  char kind[OBS_KIND_MAX];
  char name[OBS_NAME_MAX];
  char text[OBS_TEXT_MAX];    /* truncated, not refused */
  char thread[OBS_THREAD_MAX];
} obs_rec;

/* Record on the calling thread's ring, creating it on first use. Never blocks
 * on a consumer. Returns 0, or -1 when the ring could not be allocated. */
int obs_emit(const char *kind, const char *name, int has_value, double value,
             const char *text);

/* Label the calling thread's ring ("main", "worker-3"). Creates the ring. */
void obs_set_thread(const char *name);

/* The calling thread is exiting: its ring is retired and freed once drained. */
void obs_thread_exit(void);

/* Take up to `max` records, oldest first, across every ring; calls `fn` once
 * per record. Returns how many were taken. Safe from any thread: the jwriter
 * thread and a main-thread obs.drain() may both drain. */
typedef void (*obs_sink)(const obs_rec *r, void *ud);
int obs_drain(obs_sink fn, void *ud, int max);

/* Totals across live and retired rings. */
typedef struct { uint64_t pushed, dropped, drained; int rings; uint64_t pending; } obs_totals;
void obs_stats(obs_totals *out);

#endif

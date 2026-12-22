/* lwork.h -- run a piece of C work on libuv's threadpool and hand its result
 * back to Lua as a job (src/lwork.c). Shared by sys.work and the git
 * capability (src/lgit.c). */
#ifndef BOG_LWORK_H
#define BOG_LWORK_H
#include "lua.h"

/* run: on a pool thread. Must not touch any lua_State.
 * push: on the loop thread, from job:result() (or at once for a sync call);
 *       pushes the results and returns how many.
 * release: frees ctx. Called exactly once, whatever happens to the job. */
typedef void (*bogjob_run_fn)(void *ctx);
typedef int  (*bogjob_push_fn)(lua_State *L, void *ctx);
typedef void (*bogjob_free_fn)(void *ctx);

/* async: queue ctx on the loop's threadpool and push a job userdata (1
 * result). Otherwise run it here, on the caller's thread, and push its results
 * directly -- the same values a job's :result() would give. */
int bogjob_call(lua_State *L, int async, void *ctx,
                bogjob_run_fn run, bogjob_push_fn push, bogjob_free_fn release);

#endif
